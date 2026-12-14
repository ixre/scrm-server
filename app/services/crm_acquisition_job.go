package services

import (
	"context"
	"core/app/models"
	q "core/app/requests"
	"core/common/id_generator"
	"core/common/identity"
	a "core/pkg/acquisition"
	"encoding/json"
	"errors"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
	"sync"
	"time"
)

type acquisitionJobInput struct {
	Request       q.AcquisitionJobRequest `json:"request"`
	Versions      map[string]int64        `json:"versions"`
	ConfigVersion string                  `json:"config_version"`
}

var acquisitionSlots = make(chan struct{}, 2)

func (s *AcquisitionService) StartJob(ctx context.Context, in q.AcquisitionJobRequest) (out models.CrmAcquisitionJob, err error) {
	if (in.Kind != "discover" && in.Kind != "research") || (in.Kind == "discover" && s.Source == nil) || (in.Kind == "research" && s.Researcher == nil) {
		return out, errors.New("在线能力未配置或未通过授权核验")
	}
	err = acquisitionWrite(ctx, in.RequestKey, "job_start", in, &out, func(tx *gorm.DB) (any, error) {
		p, e := acqPlan(ctx, tx, in.PlanID, true)
		if e != nil {
			return nil, e
		}
		if p.Version != in.ExpectedPlanVersion || p.Limit != in.ConfirmedLimit || p.BudgetFen != in.ConfirmedBudgetFen {
			return nil, errors.New("计划已变化，请重新确认范围和预算")
		}
		if s.ReservationFen <= 0 || s.ReservationFen > p.BudgetFen {
			return nil, errors.New("请先配置调用费用上限和足够预算")
		}
		var queued int64
		if e = acqDB(ctx, tx).Model(&models.CrmAcquisitionJob{}).Where("status IN ('queued','running')").Count(&queued).Error; e != nil {
			return nil, e
		}
		if queued >= 10 {
			return nil, errors.New("等待中的任务过多")
		}
		var reserved int64
		if e = acqDB(ctx, tx).Model(&models.CrmAcquisitionJob{}).Where("plan_id=?", p.ID).Select("coalesce(sum(CASE WHEN cost_known THEN cost_fen ELSE reserved_fen END),0)").Scan(&reserved).Error; e != nil {
			return nil, e
		}
		if reserved+s.ReservationFen > p.BudgetFen {
			return nil, errors.New("计划预算不足，未知费用须先对账")
		}
		reservedCandidates := 0
		if in.Kind == "discover" {
			used, reserved, e := acquisitionQuotaUsage(ctx, tx, "")
			if e != nil {
				return nil, e
			}
			remaining := 100 - used - reserved
			if remaining <= 0 {
				return nil, errors.New("当日新增额度已用完或已预留")
			}
			reservedCandidates = p.Limit
			if int64(reservedCandidates) > remaining {
				reservedCandidates = int(remaining)
			}
		}
		input := acquisitionJobInput{Request: in, Versions: map[string]int64{}, ConfigVersion: s.ConfigVersion}
		if in.Kind == "research" {
			if len(in.TargetIDs) == 0 || len(in.TargetIDs) > 10 {
				return nil, errors.New("每次研究1至10个候选")
			}
			for _, id := range in.TargetIDs {
				t, e := acqTarget(ctx, tx, id, true)
				if e != nil {
					return nil, e
				}
				if t.PlanID != p.ID || t.Status == "duplicate" || t.Status == "ignored" {
					return nil, errors.New("候选不属于当前计划或不可研究")
				}
				input.Versions[id] = t.Version
			}
		}
		raw, _ := json.Marshal(input)
		job := models.CrmAcquisitionJob{AcquisitionBase: acquisitionBase(ctx), PlanID: p.ID, UserID: identity.UserID(ctx), Kind: in.Kind, Status: "queued", Input: raw, ReservedFen: s.ReservationFen, ReservedCandidates: reservedCandidates}
		if e = createCRM(tx, &job); e != nil {
			return nil, e
		}
		return job, nil
	})
	return
}
func (s *AcquisitionService) GetJob(ctx context.Context, id string) (out models.CrmAcquisitionJob, err error) {
	if err = requireAcquisition(ctx, false); err != nil {
		return
	}
	db := acqDB(ctx, models.DB)
	if !acqManager(ctx) {
		db = db.Where("user_id=?", identity.UserID(ctx))
	}
	err = db.First(&out, "id=?", id).Error
	if err != nil {
		err = errAcquisition
	}
	if err == nil {
		if _, e := acqPlan(ctx, models.DB, out.PlanID, false); e != nil {
			return models.CrmAcquisitionJob{}, errAcquisition
		}
		if out.Kind == "research" {
			var input acquisitionJobInput
			if json.Unmarshal(out.Input, &input) != nil {
				return models.CrmAcquisitionJob{}, errAcquisition
			}
			ids := map[string]bool{}
			for _, id := range input.Request.TargetIDs {
				ids[id] = true
			}
			for id := range input.Versions {
				ids[id] = true
			}
			if len(ids) == 0 {
				return models.CrmAcquisitionJob{}, errAcquisition
			}
			for id := range ids {
				if _, e := acqTarget(ctx, models.DB, id, false); e != nil {
					return models.CrmAcquisitionJob{}, errAcquisition
				}
			}
		}
	}
	return
}
func (s *AcquisitionService) CancelJob(ctx context.Context, id string) (out models.CrmAcquisitionJob, err error) {
	if err = requireAcquisition(ctx, true); err != nil {
		return
	}
	err = models.DB.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if e := acquisitionLock(ctx, tx); e != nil {
			return e
		}
		db := acqDB(ctx, tx)
		if !acqManager(ctx) {
			db = db.Where("user_id=?", identity.UserID(ctx))
		}
		if e := db.Clauses(clause.Locking{Strength: "UPDATE"}).First(&out, "id=?", id).Error; e != nil {
			return errAcquisition
		}
		if out.Status != "queued" && out.Status != "running" {
			return nil
		}
		out.CancelRequested = true
		changes := map[string]any{"cancel_requested": true, "version": out.Version + 1}
		if out.Status == "queued" {
			out.Status = "cancelled"
			out.CostKnown = true
			out.ReservedFen = 0
			changes["status"] = "cancelled"
			changes["cost_known"] = true
			changes["reserved_fen"] = 0
			changes["reserved_candidates"] = 0
		}
		return acqDB(ctx, tx).Model(&out).Updates(changes).Error
	})
	return
}
func acquisitionJobContext(parent context.Context, j models.CrmAcquisitionJob) context.Context {
	return identity.WithIdentity(parent, identity.Identity{TenantID: j.TenantID, UserID: j.UserID})
}
func claimAcquisitionJob(ctx context.Context, id string) (job models.CrmAcquisitionJob, claimed bool, err error) {
	err = models.DB.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if e := acquisitionLock(ctx, tx); e != nil {
			return e
		}
		if e := acqDB(ctx, tx).Clauses(clause.Locking{Strength: "UPDATE"}).First(&job, "id=?", id).Error; e != nil {
			return e
		}
		now := time.Now()
		if job.Status == "running" && job.LeaseUntil != nil && job.LeaseUntil.Before(now) {
			status := "queued"
			if job.CallStarted {
				status = "needs_reconcile"
			}
			if e := acqDB(ctx, tx).Model(&job).Updates(map[string]any{"status": status, "error": "执行租约失效；已发出的调用不能自动重试"}).Error; e != nil {
				return e
			}
			job.Status = status
		}
		if job.Status != "queued" || job.CancelRequested {
			return nil
		}
		var running int64
		if e := acqDB(ctx, tx).Model(&models.CrmAcquisitionJob{}).Where("status='running'").Count(&running).Error; e != nil {
			return e
		}
		if running > 0 {
			return nil
		}
		job.Status = "running"
		job.LeaseToken = id_generator.StringID()
		until := now.Add(120 * time.Second)
		job.LeaseUntil = &until
		if e := acqDB(ctx, tx).Model(&job).Updates(map[string]any{"status": job.Status, "lease_token": job.LeaseToken, "lease_until": until}).Error; e != nil {
			return e
		}
		claimed = true
		return nil
	})
	return
}
func acquisitionJobGate(ctx context.Context, j models.CrmAcquisitionJob, renew bool) error {
	if e := requireAcquisition(ctx, true); e != nil {
		return e
	}
	var current models.CrmAcquisitionJob
	if e := acqDB(ctx, models.DB).First(&current, "id=? AND lease_token=? AND status='running' AND lease_until>? AND cancel_requested=false", j.ID, j.LeaseToken, time.Now()).Error; e != nil {
		return errors.New("任务已取消或租约失效")
	}
	if j.Kind == "discover" && j.CreatedAt.Before(acquisitionDay(time.Now())) {
		return errors.New("发现任务跨日，请重新确认当日额度")
	}
	var input acquisitionJobInput
	if json.Unmarshal(j.Input, &input) != nil {
		return errors.New("任务输入损坏")
	}
	p, e := acqPlan(ctx, models.DB, j.PlanID, true)
	if e != nil {
		return e
	}
	if p.Version != input.Request.ExpectedPlanVersion {
		return errors.New("计划已变化")
	}
	for id, version := range input.Versions {
		t, e := acqTarget(ctx, models.DB, id, true)
		if e != nil {
			return e
		}
		if t.Version != version {
			return errors.New("候选已变化")
		}
		if j.Kind == "research" {
			detail, e := (&AcquisitionService{}).GetTarget(ctx, id)
			if e != nil {
				return e
			}
			if detail.Permission.Status == "refused" {
				return errors.New("联系人已拒绝联系")
			}
		}

	}
	if renew {
		return acqDB(ctx, models.DB).Model(&models.CrmAcquisitionJob{}).Where("id=? AND lease_token=? AND status='running' AND cancel_requested=false", j.ID, j.LeaseToken).Update("lease_until", time.Now().Add(120*time.Second)).Error
	}
	return nil
}
func finishAcquisitionJob(ctx context.Context, j models.CrmAcquisitionJob, status string, result any, costKnown bool, costFen int64, apply func(*gorm.DB) error) error {
	return models.DB.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if e := acquisitionLock(ctx, tx); e != nil {
			return e
		}
		var current models.CrmAcquisitionJob
		if e := acqDB(ctx, tx).Clauses(clause.Locking{Strength: "UPDATE"}).First(&current, "id=? AND lease_token=? AND status='running' AND lease_until>?", j.ID, j.LeaseToken, time.Now()).Error; e != nil {
			return e
		}
		if current.CancelRequested {
			status = "cancelled"
			apply = nil
		}
		if status == "succeeded" || status == "partial" {
			if e := acquisitionJobGate(ctx, j, false); e != nil {
				status = "failed"
				apply = nil
			}
		}
		if apply != nil {
			if e := apply(tx); e != nil {
				return e
			}
		}
		if values, ok := result.(map[string]any); ok && values["partial"] == true && status == "succeeded" {
			status = "partial"
		}
		raw, _ := json.Marshal(result)
		changes := map[string]any{"status": status, "result": raw, "cost_known": costKnown, "cost_fen": costFen, "lease_until": nil}
		if status != "needs_reconcile" {
			changes["reserved_candidates"] = 0
		}
		if costKnown && costFen == 0 {
			changes["reserved_fen"] = 0
		}
		return acqDB(ctx, tx).Model(&current).Updates(changes).Error
	})
}

// ProcessAcquisitionJobs bounds process concurrency and uses PostgreSQL leases across replicas.
func (s *AcquisitionService) ProcessAcquisitionJobs(ctx context.Context, limit int) error {
	if limit < 1 || limit > 2 {
		limit = 2
	}
	var candidates []models.CrmAcquisitionJob
	err := models.CrossTenantDB(models.DB.WithContext(ctx)).Where("status='queued' OR (status='running' AND lease_until<?)", time.Now()).Order("id").Limit(20).Find(&candidates).Error
	if err != nil {
		return err
	}
	var wg sync.WaitGroup
	for _, j := range candidates {
		if limit <= 0 {
			break
		}
		select {
		case acquisitionSlots <- struct{}{}:
		default:
			continue
		}
		actorCtx := acquisitionJobContext(ctx, j)
		job, ok, e := claimAcquisitionJob(actorCtx, j.ID)
		if e != nil || !ok {
			<-acquisitionSlots
			continue
		}
		limit--
		wg.Add(1)
		go func() { defer wg.Done(); defer func() { <-acquisitionSlots }(); s.runAcquisitionJob(actorCtx, job) }()
	}
	wg.Wait()
	return nil
}
func ProcessAcquisitionJobs(ctx context.Context, limit int) error {
	return NewAcquisition().ProcessAcquisitionJobs(ctx, limit)
}

func (s *AcquisitionService) runAcquisitionJob(parent context.Context, j models.CrmAcquisitionJob) {
	ctx, cancel := context.WithTimeout(parent, 90*time.Second)
	defer cancel()
	callID := ""
	defer func() {
		if recover() != nil {
			_ = finishAcquisitionJob(context.WithoutCancel(parent), j, "needs_reconcile", map[string]string{"message": "执行中断，请核对调用费用", "call_id": callID}, false, 0, nil)
		}
	}()
	var input acquisitionJobInput
	if json.Unmarshal(j.Input, &input) != nil {
		_ = finishAcquisitionJob(parent, j, "failed", map[string]string{"message": "任务输入损坏"}, true, 0, nil)
		return
	}
	fail := func(message string, called bool) {
		status := "failed"
		if called {
			status = "needs_reconcile"
		}
		_ = finishAcquisitionJob(context.WithoutCancel(parent), j, status, map[string]string{"message": message, "call_id": callID}, !called, 0, nil)
	}
	if input.ConfigVersion != s.ConfigVersion {
		fail("配置已变化，请重新提交", false)
		return
	}
	if e := acquisitionJobGate(ctx, j, false); e != nil {
		fail("权限、计划或候选状态已变化", false)
		return
	}
	done := make(chan struct{})
	defer close(done)
	go func() {
		ticker := time.NewTicker(15 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-done:
				return
			case <-ctx.Done():
				return
			case <-ticker.C:
				if acquisitionJobGate(ctx, j, true) != nil {
					cancel()
					return
				}
			}
		}
	}()
	p, e := acqPlan(ctx, models.DB, j.PlanID, true)
	if e != nil {
		fail("计划不可用", false)
		return
	}
	beginCall := func() error {
		if e := acquisitionJobGate(ctx, j, false); e != nil {
			return e
		}
		result := acqDB(ctx, models.DB).Model(&models.CrmAcquisitionJob{}).Where("id=? AND lease_token=? AND status='running' AND cancel_requested=false AND lease_until>?", j.ID, j.LeaseToken, time.Now()).Updates(map[string]any{"call_started": true, "call_started_at": time.Now()})
		if result.Error != nil {
			return result.Error
		}
		if result.RowsAffected != 1 {
			return errors.New("任务失效")
		}
		return nil
	}
	if j.Kind == "discover" {
		if s.Source == nil {
			fail("授权来源未配置", false)
			return
		}
		if e = beginCall(); e != nil {
			fail("任务已取消或权限变化", false)
			return
		}
		page, e := s.Source.Search(ctx, a.SourceQuery{City: p.City, Districts: []string{p.District}, Categories: []string{p.Category}, Limit: j.ReservedCandidates})
		callID = page.CallID
		if e != nil || ctx.Err() != nil {
			fail("来源调用结果未知，请对账后重新确认", true)
			return
		}
		if len(page.Items) > j.ReservedCandidates || page.CostFen < 0 || (page.CostKnown && page.CostFen > j.ReservedFen) {
			fail("来源返回超出确认范围或费用上限", true)
			return
		}
		rows := []q.AcquisitionImportRow{}
		evidence := map[string][]models.AcquisitionEvidence{}
		source := ""
		for _, item := range page.Items {
			if item.Source == "" || item.SourceID == "" || len(item.Source) > 64 || len(item.SourceID) > 128 {
				fail("来源缺少稳定标识", true)
				return
			}
			if source == "" {
				source = item.Source
			}
			if source != item.Source {
				fail("来源标识不一致", true)
				return
			}
			phone := ""
			for _, ep := range item.Endpoints {
				if ep.Type == "business_phone" {
					phone = ep.Value
					break
				}
			}
			rows = append(rows, q.AcquisitionImportRow{Name: item.Name, Address: item.Address, Phone: phone, SourceID: item.SourceID, EntityKind: item.EntityKind})
			ev := []models.AcquisitionEvidence{}
			for _, v := range item.Evidence {
				if v.ID == "" || len(v.Text) > 12000 {
					continue
				}
				ev = append(ev, models.AcquisitionEvidence{ID: v.ID, Source: v.Source, URL: v.URL, Text: v.Text, CapturedAt: v.CapturedAt})
			}
			evidence[item.SourceID] = ev
		}
		if len(rows) == 0 {
			_ = finishAcquisitionJob(parent, j, "succeeded", map[string]any{"rows": []any{}, "call_id": page.CallID}, page.CostKnown, page.CostFen, nil)
			return
		}
		// Only the current lease holder can commit imported entities and the result in one transaction.
		output := map[string]any{"call_id": page.CallID, "has_more": page.HasMore, "next_cursor": page.NextCursor}
		e = finishAcquisitionJob(parent, j, "succeeded", output, page.CostKnown, page.CostFen, func(tx *gorm.DB) error {
			result, e := acquisitionImportTx(ctx, tx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "job:" + j.ID, Rows: rows}, source, evidence, j.ID)
			if e != nil {
				return e
			}
			output["import"] = result
			if imported, ok := result.(AcquisitionImportResult); ok {
				for _, row := range imported.Rows {
					if row.Status == "failed" {
						output["partial"] = true
					}
				}
			}
			return nil
		})
		if e != nil {
			fail("来源已返回，保存失败，请核对后处理", true)
		}
		return
	}
	if s.Researcher == nil {
		fail("研究模型未配置", false)
		return
	}
	agentInput := a.AgentInput{PublicQuery: p.City + " " + p.Category, Purpose: p.Purpose, ProductDescription: p.Product, ConfigVersion: s.ConfigVersion, DraftAllowed: true, Candidates: []a.Candidate{}}
	agentInput.DraftAllowed = true
	for _, id := range input.Request.TargetIDs {
		detail, e := s.GetTarget(ctx, id)
		if e != nil {
			fail("候选访问权限变化", false)
			return
		}
		if !detail.Permission.Allowed {
			agentInput.DraftAllowed = false
		}
		candidate := a.Candidate{ID: id, Name: detail.Prospect.Name, Address: detail.Prospect.Address, EntityKind: detail.Prospect.EntityKind, Evidence: []a.Evidence{}}
		for _, v := range detail.Prospect.Evidence {
			candidate.Evidence = append(candidate.Evidence, a.Evidence{ID: v.ID, Source: v.Source, URL: v.URL, Text: v.Text, CapturedAt: v.CapturedAt})
		}
		agentInput.Candidates = append(agentInput.Candidates, candidate)
	}
	key := acquisitionHash(agentInput)
	cached := true
	var analysis json.RawMessage
	for _, id := range input.Request.TargetIDs {
		var t models.CrmAcquisitionTarget
		if acqDB(ctx, models.DB).First(&t, "id=?", id).Error != nil || t.AnalysisKey != key || acquisitionReadableAnalysis(ctx, models.DB, t.Analysis) == nil {
			cached = false
			break
		}
		analysis = t.Analysis
	}
	if cached {
		_ = finishAcquisitionJob(parent, j, "succeeded", map[string]any{"analysis": analysis, "cache_hit": true}, true, 0, nil)
		return
	}
	rawInput, _ := json.Marshal(agentInput)
	if len(rawInput) > 4000 {
		fail("研究资料超过4000字节，请减少候选或精简计划说明", false)
		return
	}
	if r, ok := s.Researcher.(*a.Runtime); ok {
		copyRuntime := *r
		copyRuntime.Gate = func(ctx context.Context) error { return acquisitionJobGate(ctx, j, false) }
		sCopy := *s
		sCopy.Researcher = &copyRuntime
		s = &sCopy
	}
	if e = beginCall(); e != nil {
		fail("任务已取消或权限变化", false)
		return
	}
	result, e := s.Researcher.Run(ctx, agentInput)
	if e != nil || ctx.Err() != nil {
		fail("研究未确认完成，请核对调用费用；不会自动重发", true)
		return
	}
	raw, _ := json.Marshal(struct {
		a.Analysis
		TargetIDs []string `json:"target_ids"`
	}{Analysis: result, TargetIDs: input.Request.TargetIDs})
	e = finishAcquisitionJob(parent, j, "succeeded", map[string]any{"analysis": result}, result.CostKnown, result.CostFen, func(tx *gorm.DB) error {
		for id, version := range input.Versions {
			t, e := acqTarget(ctx, tx, id, true)
			if e != nil {
				return e
			}
			if t.Version != version {
				return errAcquisitionConflict
			}
			if e = acqDB(ctx, tx).Model(&t).Updates(map[string]any{"analysis": raw, "analysis_key": key}).Error; e != nil {
				return e
			}
		}
		return nil
	})
	if e != nil {
		fail("模型已返回，保存失败，请核对后处理", true)
	}
}
