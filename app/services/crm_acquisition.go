package services

import (
	"context"
	"core/app/models"
	q "core/app/requests"
	"core/common/id_generator"
	"core/common/identity"
	"core/conf"
	a "core/pkg/acquisition"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
	"strconv"
	"strings"
	"time"
)

type AcquisitionService struct {
	Source         a.SourceAdapter
	Researcher     a.Researcher
	ReservationFen int64
	ConfigVersion  string
}

func NewAcquisition() *AcquisitionService {
	s := &AcquisitionService{}
	if conf.Settings != nil {
		c := conf.Settings.Acquisition
		s.ReservationFen = c.MaxRequestCostFen
		s.ConfigVersion = c.ConfigVersion
		if c.Enabled && c.MaxRequestCostFen > 0 {
			r, err := a.NewRuntime(context.Background(), a.ModelConfig{Enabled: true, BaseURL: c.ModelBaseURL, APIKeyEnv: c.ModelAPIKeyEnv, Model: c.Model, Version: c.ConfigVersion, WebSearchURL: c.WebSearchURL})
			if err == nil {
				s.Researcher = r
			}
		}
	}
	return s
}

var errAcquisition = errors.New("记录不存在或无权操作")
var errAcquisitionConflict = errors.New("记录已变化，请刷新后重试")

func acquisitionPurpose(s string) bool {
	return s == "business_purchase" || s == "personal_visit" || s == "group_service"
}
func acquisitionHash(v any) string {
	b, _ := json.Marshal(v)
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}
func acquisitionBase(ctx context.Context) models.AcquisitionBase {
	return models.AcquisitionBase{Model: models.Model{ID: id_generator.StringID()}, TenantID: identity.TenantID(ctx), Version: 1}
}
func requireAcquisition(ctx context.Context, write bool) error {
	if identity.IsPlatform(ctx) {
		return errAcquisition
	}
	if _, _, err := customerActor(ctx, models.DB); err != nil {
		return err
	}
	mode := "read"
	if write {
		mode = "manage"
	}
	if err := RequireCRMPermission(ctx, "crm:acquisition:"+mode); err != nil {
		return err
	}
	return models.RequirePlanModules(models.DB.WithContext(ctx), identity.TenantID(ctx), "lead")
}
func acqManager(ctx context.Context) bool { return HasCRMDataAccess(ctx) }
func acqDB(ctx context.Context, tx *gorm.DB) *gorm.DB {
	return tx.WithContext(ctx).Where("tenant_id = ?", identity.TenantID(ctx))
}
func acquisitionLock(ctx context.Context, tx *gorm.DB) error {
	return tx.Exec("SELECT pg_advisory_xact_lock(hashtextextended(?,0))", "acquisition:"+identity.TenantID(ctx)).Error
}

// All mutations serialize briefly per tenant. No external I/O is executed under this lock.
func acquisitionWrite(ctx context.Context, key, kind string, input, out any, fn func(*gorm.DB) (any, error)) error {
	if err := requireAcquisition(ctx, true); err != nil {
		return err
	}
	if len(key) < 1 || len(key) > 128 {
		return errors.New("缺少有效请求标识")
	}
	hash := acquisitionHash(input)
	return models.DB.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if err := acquisitionLock(ctx, tx); err != nil {
			return err
		}
		if err := requireAcquisition(ctx, true); err != nil {
			return err
		}
		// Replays must respect current ownership, not just the original actor/key.
		rawInput, _ := json.Marshal(input)
		var scope struct {
			TargetID string `json:"target_id"`
			PlanID   string `json:"plan_id"`
		}
		_ = json.Unmarshal(rawInput, &scope)
		if scope.TargetID != "" {
			if _, err := acqTarget(ctx, tx, scope.TargetID, true); err != nil {
				return err
			}
		}
		if scope.PlanID != "" {
			if _, err := acqPlan(ctx, tx, scope.PlanID, true); err != nil {
				return err
			}
		}
		var old models.CrmAcquisitionEvent
		err := acqDB(ctx, tx).Where("actor_id = ? AND kind = ? AND request_key = ?", identity.UserID(ctx), "request:"+kind, key).First(&old).Error
		if err == nil {
			if old.InputHash != hash {
				return errors.New("请求标识已用于其他内容")
			}
			return acquisitionResponse(ctx, tx, old.Payload, out)
		}
		if !errors.Is(err, gorm.ErrRecordNotFound) {
			return err
		}
		result, err := fn(tx)
		if err != nil {
			return err
		}
		raw, err := json.Marshal(result)
		if err != nil {
			return err
		}
		e := models.CrmAcquisitionEvent{AcquisitionBase: acquisitionBase(ctx), ActorID: identity.UserID(ctx), Kind: "request:" + kind, RequestKey: key, InputHash: hash, Payload: raw, OccurredAt: time.Now()}
		if err = createCRM(tx, &e); err != nil {
			return err
		}
		return acquisitionResponse(ctx, tx, raw, out)
	})
}

// Shared free-form analysis cannot be safely split by recommendation. Its immutable
// input scope must remain readable, including when returning an idempotent receipt.
func acquisitionReadableAnalysis(ctx context.Context, tx *gorm.DB, raw json.RawMessage) json.RawMessage {
	var scope struct {
		TargetIDs []string `json:"target_ids"`
	}
	if json.Unmarshal(raw, &scope) != nil || len(scope.TargetIDs) == 0 || len(scope.TargetIDs) > 10 {
		return nil // Legacy results without an input scope require fresh research.
	}
	for _, id := range scope.TargetIDs {
		if _, err := acqTarget(ctx, tx, id, false); err != nil {
			return nil
		}
	}
	return raw
}

func acquisitionResponse(ctx context.Context, tx *gorm.DB, raw json.RawMessage, out any) error {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil {
		return err
	}
	if analysis, ok := fields["analysis"]; ok {
		if acquisitionReadableAnalysis(ctx, tx, analysis) == nil {
			delete(fields, "analysis")
		}
	}
	if target, ok := fields["target"]; ok {
		var filtered json.RawMessage
		if err := acquisitionResponse(ctx, tx, target, &filtered); err != nil {
			return err
		}
		fields["target"] = filtered
	}
	filtered, err := json.Marshal(fields)
	if err != nil {
		return err
	}
	return json.Unmarshal(filtered, out)
}
func acqPlan(ctx context.Context, tx *gorm.DB, id string, write bool) (models.CrmAcquisitionPlan, error) {
	var p models.CrmAcquisitionPlan
	err := acqDB(ctx, tx).Where("id = ?", id).First(&p).Error
	if err != nil {
		return p, errAcquisition
	}
	if !acqManager(ctx) && p.CreatorUserID != identity.UserID(ctx) {
		if write {
			return p, errAcquisition
		}
		var n int64
		if err := acqDB(ctx, tx).Model(&models.CrmAcquisitionTarget{}).Where("plan_id=? AND owner_user_id=?", id, identity.UserID(ctx)).Count(&n).Error; err != nil || n == 0 {
			return p, errAcquisition
		}
	}
	return p, nil
}
func acqTarget(ctx context.Context, tx *gorm.DB, id string, write bool) (models.CrmAcquisitionTarget, error) {
	var t models.CrmAcquisitionTarget
	err := acqDB(ctx, tx).Clauses(clause.Locking{Strength: "UPDATE"}).Where("id=?", id).First(&t).Error
	if err != nil {
		return t, errAcquisition
	}
	if acqManager(ctx) || t.OwnerUserID == identity.UserID(ctx) {
		return t, nil
	}
	p, err := acqPlan(ctx, tx, t.PlanID, true)
	if err == nil && p.CreatorUserID == identity.UserID(ctx) && t.OwnerUserID == "" {
		return t, nil
	}
	return t, errAcquisition
}
func acqVersion(t models.CrmAcquisitionTarget, v int64) error {
	if t.Version != v {
		return errAcquisitionConflict
	}
	return nil
}
func nullableID(s string) any {
	if s == "" {
		return nil
	}
	return s
}
func saveAcqTarget(ctx context.Context, tx *gorm.DB, t *models.CrmAcquisitionTarget) error {
	t.Version++
	return acqDB(ctx, tx).Model(t).Updates(map[string]any{"version": t.Version, "status": t.Status, "owner_user_id": nullableID(t.OwnerUserID), "contact_id": nullableID(t.ContactID), "lead_id": nullableID(t.LeadID), "customer_id": nullableID(t.CustomerID), "canonical_target_id": nullableID(t.CanonicalTargetID), "appointment_id": nullableID(t.AppointmentID), "appointment_at": t.AppointmentAt, "appointment_status": t.AppointmentStatus}).Error
}
func (s *AcquisitionService) CreatePlan(ctx context.Context, in q.AcquisitionPlanRequest) (out models.CrmAcquisitionPlan, err error) {
	err = acquisitionWrite(ctx, in.RequestKey, "plan_create", in, &out, func(tx *gorm.DB) (any, error) {
		if !acquisitionPurpose(in.Purpose) || strings.TrimSpace(in.Name) == "" || strings.TrimSpace(in.City) == "" || strings.TrimSpace(in.Product) == "" || len(in.Product) > 4000 || len(in.Name) > 128 || len(in.City) > 64 || len(in.Category) > 128 || len(in.District) > 128 || in.BudgetFen < 0 {
			return nil, errors.New("请填写有效名称、获客目的、城市和产品说明")
		}
		if in.Limit == 0 {
			in.Limit = 20
		}
		if in.Limit < 1 || in.Limit > 50 {
			return nil, errors.New("发现数量须为1至50")
		}
		p := models.CrmAcquisitionPlan{AcquisitionBase: acquisitionBase(ctx), CreatorUserID: identity.UserID(ctx), Name: in.Name, Purpose: in.Purpose, City: in.City, District: in.District, Category: in.Category, Product: in.Product, Limit: in.Limit, BudgetFen: in.BudgetFen}
		return p, createCRM(tx, &p)
	})
	return
}
func (s *AcquisitionService) UpdatePlan(ctx context.Context, in q.AcquisitionPlanRequest) (out models.CrmAcquisitionPlan, err error) {
	err = acquisitionWrite(ctx, in.RequestKey, "plan_update", in, &out, func(tx *gorm.DB) (any, error) {
		p, err := acqPlan(ctx, tx, in.ID, true)
		if err != nil {
			return nil, err
		}
		if p.Version != in.Version {
			return nil, errAcquisitionConflict
		}
		if p.Purpose != in.Purpose {
			return nil, errors.New("已有计划不能更改获客目的，请新建计划")
		}
		if in.Name == "" || in.City == "" || in.Product == "" || len(in.Product) > 4000 || in.Limit < 1 || in.Limit > 50 || in.BudgetFen < 0 {
			return nil, errors.New("计划参数无效")
		}
		p.Name, p.City, p.District, p.Category, p.Product, p.Limit, p.BudgetFen = in.Name, in.City, in.District, in.Category, in.Product, in.Limit, in.BudgetFen
		p.Version++
		return p, acqDB(ctx, tx).Save(&p).Error
	})
	return
}
func (s *AcquisitionService) GetPlan(ctx context.Context, id string) (models.CrmAcquisitionPlan, error) {
	if err := requireAcquisition(ctx, false); err != nil {
		return models.CrmAcquisitionPlan{}, err
	}
	return acqPlan(ctx, models.DB, id, false)
}

type AcquisitionPage struct {
	Items      any    `json:"items"`
	NextCursor string `json:"next_cursor"`
	HasMore    bool   `json:"has_more"`
}

func acquisitionCursor(ctx context.Context, in q.AcquisitionQuery) (string, int, error) {
	limit := in.PageSize
	if limit <= 0 {
		limit = 20
	}
	if limit > 100 {
		return "", 0, errors.New("每页最多100条")
	}
	if in.Cursor == "" {
		return "", limit, nil
	}
	raw, err := base64.RawURLEncoding.DecodeString(in.Cursor)
	parts := strings.Split(string(raw), ":")
	cpy := in
	cpy.Cursor = ""
	if err != nil || len(parts) != 3 || parts[0] != identity.TenantID(ctx) || parts[1] != acquisitionHash(cpy) {
		return "", 0, errors.New("无效游标")
	}
	if _, err := strconv.ParseInt(parts[2], 10, 64); err != nil {
		return "", 0, errors.New("无效游标")
	}
	return parts[2], limit, nil
}
func acqNext(ctx context.Context, in q.AcquisitionQuery, id string) string {
	in.Cursor = ""
	return base64.RawURLEncoding.EncodeToString([]byte(identity.TenantID(ctx) + ":" + acquisitionHash(in) + ":" + id))
}
func (s *AcquisitionService) ListPlans(ctx context.Context, in q.AcquisitionQuery) (AcquisitionPage, error) {
	if err := requireAcquisition(ctx, false); err != nil {
		return AcquisitionPage{}, err
	}
	cursor, limit, err := acquisitionCursor(ctx, in)
	if err != nil {
		return AcquisitionPage{}, err
	}
	db := acqDB(ctx, models.DB).Model(&models.CrmAcquisitionPlan{})
	if !acqManager(ctx) {
		db = db.Where("creator_user_id = ? OR id IN (SELECT plan_id FROM crm_acquisition_target WHERE tenant_id=? AND owner_user_id=? AND deleted_at IS NULL)", identity.UserID(ctx), identity.TenantID(ctx), identity.UserID(ctx))
	}
	if cursor != "" {
		db = db.Where("id < ?", cursor)
	}
	rows := []models.CrmAcquisitionPlan{}
	err = db.Order("id desc").Limit(limit + 1).Find(&rows).Error
	out := AcquisitionPage{Items: rows}
	if len(rows) > limit {
		rows = rows[:limit]
		out.Items = rows
		out.HasMore = true
		out.NextCursor = acqNext(ctx, in, rows[len(rows)-1].ID)
	}
	return out, err
}

type AcquisitionTargetDetail struct {
	Target        models.CrmAcquisitionTarget   `json:"target"`
	Prospect      models.CrmAcquisitionProspect `json:"prospect"`
	Contact       *models.CrmAcquisitionContact `json:"contact,omitempty"`
	Role          string                        `json:"role"`
	AnalysisStale bool                          `json:"analysis_stale"`
	Permission    ContactDecision               `json:"permission"`
}

func (s *AcquisitionService) GetTarget(ctx context.Context, id string) (AcquisitionTargetDetail, error) {
	var out AcquisitionTargetDetail
	if err := requireAcquisition(ctx, false); err != nil {
		return out, err
	}
	t, err := acqTarget(ctx, models.DB, id, false)
	if err != nil {
		return out, err
	}
	out.Target = t
	out.Target.Analysis = acquisitionReadableAnalysis(ctx, models.DB, t.Analysis)
	if err = acqDB(ctx, models.DB).Where("id=?", t.ProspectID).First(&out.Prospect).Error; err != nil {
		return out, err
	}
	endpoint := ""
	if len(out.Prospect.Endpoints) > 0 {
		endpoint = out.Prospect.Endpoints[0].Value
	}
	if t.ContactID != "" {
		var c models.CrmAcquisitionContact
		if err = acqDB(ctx, models.DB).Where("id=?", t.ContactID).First(&c).Error; err != nil {
			return out, err
		}
		out.Contact = &c
		var link models.CrmAcquisitionContactLink
		if err = acqDB(ctx, models.DB).First(&link, "contact_id=? AND prospect_id=?", c.ID, t.ProspectID).Error; err != nil {
			return out, err
		}
		out.Role = link.Role
		if c.Phone != "" {
			endpoint = c.Phone
		}
	}
	if len(t.Analysis) > 0 {
		var latest models.CrmAcquisitionJob
		e := acqDB(ctx, models.DB).Where("plan_id=? AND kind='research' AND status='succeeded'", t.PlanID).Order("id desc").First(&latest).Error
		if e == nil {
			var input acquisitionJobInput
			_ = json.Unmarshal(latest.Input, &input)
			out.AnalysisStale = len(out.Target.Analysis) == 0 || input.Versions[t.ID] != t.Version
			p, e := acqPlan(ctx, models.DB, t.PlanID, false)
			out.AnalysisStale = out.AnalysisStale || e != nil || p.Version != input.Request.ExpectedPlanVersion || input.ConfigVersion != s.ConfigVersion
		} else {
			out.AnalysisStale = true
		}
	}
	out.Permission, err = acqCanContact(ctx, models.DB, t, endpoint, "phone")
	return out, err
}
func (s *AcquisitionService) ListTargets(ctx context.Context, in q.AcquisitionQuery) (AcquisitionPage, error) {
	if err := requireAcquisition(ctx, false); err != nil {
		return AcquisitionPage{}, err
	}
	cursor, limit, err := acquisitionCursor(ctx, in)
	if err != nil {
		return AcquisitionPage{}, err
	}
	db := acqDB(ctx, models.DB).Model(&models.CrmAcquisitionTarget{})
	if !acqManager(ctx) {
		db = db.Where("owner_user_id=? OR (owner_user_id IS NULL AND plan_id IN (SELECT id FROM crm_acquisition_plan WHERE tenant_id=? AND creator_user_id=? AND deleted_at IS NULL))", identity.UserID(ctx), identity.TenantID(ctx), identity.UserID(ctx))
	}
	if in.PlanID != "" {
		db = db.Where("plan_id=?", in.PlanID)
	}
	if in.Mine {
		db = db.Where("owner_user_id=?", identity.UserID(ctx))
	}
	if in.Status != "" {
		db = db.Where("status=?", in.Status)
	}
	if cursor != "" {
		db = db.Where("id < ?", cursor)
	}
	if in.Keyword != "" {
		db = db.Where("prospect_id IN (SELECT id FROM crm_acquisition_prospect WHERE tenant_id=? AND name ILIKE ? AND deleted_at IS NULL)", identity.TenantID(ctx), "%"+in.Keyword+"%")
	}
	var rows []models.CrmAcquisitionTarget
	if err = db.Order("id desc").Limit(limit + 1).Find(&rows).Error; err != nil {
		return AcquisitionPage{}, err
	}
	out := AcquisitionPage{HasMore: len(rows) > limit}
	if out.HasMore {
		rows = rows[:limit]
		out.NextCursor = acqNext(ctx, in, rows[len(rows)-1].ID)
	}
	items := []AcquisitionTargetDetail{}
	for _, t := range rows {
		d, e := s.GetTarget(ctx, t.ID)
		if e != nil {
			return out, e
		}
		items = append(items, d)
	}
	out.Items = items
	return out, nil
}
func (s *AcquisitionService) ClaimTarget(ctx context.Context, in q.AcquisitionActionRequest) (out models.CrmAcquisitionTarget, err error) {
	err = acquisitionWrite(ctx, in.RequestKey, "claim", in, &out, func(tx *gorm.DB) (any, error) {
		t, err := acqTarget(ctx, tx, in.TargetID, true)
		if err != nil {
			return nil, err
		}
		if err = acqVersion(t, in.Version); err != nil {
			return nil, err
		}
		if t.Status != "pending" || t.OwnerUserID != "" {
			return nil, errors.New("已领取或不可领取")
		}
		t.OwnerUserID = identity.UserID(ctx)
		t.Status = "claimed"
		err = saveAcqTarget(ctx, tx, &t)
		return t, err
	})
	return
}
func (s *AcquisitionService) AssignTarget(ctx context.Context, in q.AcquisitionActionRequest) (out models.CrmAcquisitionTarget, err error) {
	err = acquisitionWrite(ctx, in.RequestKey, "assign", in, &out, func(tx *gorm.DB) (any, error) {
		if !acqManager(ctx) {
			return nil, errAcquisition
		}
		t, err := acqTarget(ctx, tx, in.TargetID, true)
		if err != nil {
			return nil, err
		}
		if err = acqVersion(t, in.Version); err != nil {
			return nil, err
		}
		if err = validateCustomerOwner(ctx, tx, in.OwnerUserID); err != nil {
			return nil, err
		}
		if in.OwnerUserID == "" {
			return nil, errors.New("请选择负责人")
		}
		t.OwnerUserID = in.OwnerUserID
		if t.Status == "pending" {
			t.Status = "claimed"
		}
		err = saveAcqTarget(ctx, tx, &t)
		return t, err
	})
	return
}
func (s *AcquisitionService) IgnoreTarget(ctx context.Context, in q.AcquisitionActionRequest) (out models.CrmAcquisitionTarget, err error) {
	err = acquisitionWrite(ctx, in.RequestKey, "ignore", in, &out, func(tx *gorm.DB) (any, error) {
		t, err := acqTarget(ctx, tx, in.TargetID, true)
		if err != nil {
			return nil, err
		}
		if err = acqVersion(t, in.Version); err != nil {
			return nil, err
		}
		if t.Status == "linked" {
			return nil, errors.New("已关联CRM，请在CRM处理")
		}
		t.Status = "ignored"
		err = saveAcqTarget(ctx, tx, &t)
		return t, err
	})
	return
}
func acquisitionEvent(ctx context.Context, tx *gorm.DB, t models.CrmAcquisitionTarget, kind string, payload any) (models.CrmAcquisitionEvent, error) {
	raw, err := json.Marshal(payload)
	if err != nil {
		return models.CrmAcquisitionEvent{}, err
	}
	e := models.CrmAcquisitionEvent{AcquisitionBase: acquisitionBase(ctx), ActorID: identity.UserID(ctx), PlanID: t.PlanID, TargetID: t.ID, ContactID: t.ContactID, Purpose: t.Purpose, Kind: kind, Payload: raw, OccurredAt: time.Now()}
	return e, createCRM(tx, &e)
}

var _ = fmt.Sprint

type AcquisitionCapabilities struct {
	Discover       bool   `json:"discover"`
	Research       bool   `json:"research"`
	Reason         string `json:"reason"`
	CanManage      bool   `json:"can_manage"`
	CanAssign      bool   `json:"can_assign"`
	ReservationFen int64  `json:"reservation_fen"`
}

func (s *AcquisitionService) GetCapabilities(ctx context.Context) (AcquisitionCapabilities, error) {
	if err := requireAcquisition(ctx, false); err != nil {
		return AcquisitionCapabilities{}, err
	}
	reason := "尚未配置授权数据源和模型，当前可导入名单并人工核实跟进"
	if s.Researcher != nil {
		reason = "可研究已导入的公开资料；在线发现仍须接入授权数据源"
	}
	if s.Source != nil {
		reason = "已配置授权数据源；外部调用前请确认范围和预算"
	}
	return AcquisitionCapabilities{ReservationFen: s.ReservationFen, Discover: s.Source != nil, Research: s.Researcher != nil, Reason: reason, CanManage: RequireCRMPermission(ctx, "crm:acquisition:manage") == nil, CanAssign: acqManager(ctx)}, nil
}
