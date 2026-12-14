package services

import (
	"context"
	"core/app/models"
	q "core/app/requests"
	"core/migrations"
	a "core/pkg/acquisition"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/xuri/excelize/v2"
	"gorm.io/gorm"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func acquisitionDB(t *testing.T) *gorm.DB {
	db := leadFollowupDB(t)
	mustCreate(t, db, &models.Tenant{Model: models.Model{ID: "1"}, Name: "Test", Plan: "free", Status: 1})
	for _, m := range []any{&models.CrmAcquisitionPlan{}, &models.CrmAcquisitionProspect{}, &models.CrmAcquisitionContact{}, &models.CrmAcquisitionContactLink{}, &models.CrmAcquisitionTarget{}, &models.CrmAcquisitionJob{}, &models.CrmAcquisitionEvent{}} {
		requireNoError(t, db.AutoMigrate(m))
	}
	ddl, err := migrations.Files.ReadFile("0043_ai_acquisition.sql")
	requireNoError(t, err)
	requireNoError(t, db.Exec(string(ddl)).Error)
	requireNoError(t, db.Exec(string(ddl)).Error)
	requireNoError(t, db.Exec(`UPDATE crm_role SET perms='["crm:acquisition:read","crm:acquisition:manage","crm:lead:full","crm:customer:full","crm:order:full"]'::jsonb WHERE id=1`).Error)
	return db
}
func acquisitionPlan(t *testing.T, ctx context.Context) models.CrmAcquisitionPlan {
	t.Helper()
	p, err := NewAcquisition().CreatePlan(ctx, q.AcquisitionPlanRequest{Name: "附近商家", Purpose: "personal_visit", City: "杭州", Product: "美容体验", RequestKey: "plan-1"})
	requireNoError(t, err)
	return p
}
func acquisitionTarget(t *testing.T, ctx context.Context, p models.CrmAcquisitionPlan) models.CrmAcquisitionTarget {
	t.Helper()
	res, err := NewAcquisition().ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "import-1", Rows: []q.AcquisitionImportRow{{Name: "测试工作室", Address: "朝阳路1号", EntityKind: "studio", Phone: "057100000001"}}})
	requireNoError(t, err)
	if len(res.Rows) != 1 || res.Rows[0].TargetID == "" {
		t.Fatalf("import: %+v", res)
	}
	target, err := NewAcquisition().GetTarget(ctx, res.Rows[0].TargetID)
	requireNoError(t, err)
	return target.Target
}
func TestAcquisitionTenantAndOwnerIsolation(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	if _, err := NewAcquisition().GetTarget(testIdentity("2", "20"), target.ID); err == nil {
		t.Fatal("cross tenant read")
	}
	if _, err := NewAcquisition().GetTarget(testIdentity("1", "11"), target.ID); err == nil {
		t.Fatal("private read")
	}
	if _, err := NewAcquisition().CreatePlan(context.Background(), q.AcquisitionPlanRequest{}); err == nil {
		t.Fatal("anonymous write")
	}
}
func TestAcquisitionImportIdempotencyAndSharedPhone(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	r := q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "batch", Rows: []q.AcquisitionImportRow{{Name: "连锁店", Address: "1号", Phone: "01012345678"}, {Name: "连锁店", Address: "2号", Phone: "01012345678"}}}
	a, err := NewAcquisition().ImportRows(ctx, r)
	requireNoError(t, err)
	b, err := NewAcquisition().ImportRows(ctx, r)
	requireNoError(t, err)
	if len(a.Rows) != 2 || a.Rows[0].TargetID == a.Rows[1].TargetID || b.Rows[0].TargetID != a.Rows[0].TargetID {
		t.Fatal("wrong dedup", a, b)
	}
	r.RequestKey = "another-batch"
	c, err := NewAcquisition().ImportRows(ctx, r)
	requireNoError(t, err)
	if c.Rows[0].TargetID != a.Rows[0].TargetID {
		t.Fatal("cross batch duplicate")
	}
	r.Rows[0].Name = "changed"
	if _, err := NewAcquisition().ImportRows(ctx, r); err == nil {
		t.Fatal("key reused with new body")
	}
}
func TestAcquisitionClaimRace(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	var wg sync.WaitGroup
	var mu sync.Mutex
	wins := 0
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, err := NewAcquisition().ClaimTarget(ctx, q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: time.Now().String()})
			if err == nil {
				mu.Lock()
				wins++
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	if wins != 1 {
		t.Fatalf("wins=%d", wins)
	}
}
func TestAcquisitionEmployeePersonalVisit(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	c, err := NewAcquisition().VerifyContact(ctx, q.AcquisitionContactRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "verify"}, Name: "小李", Role: "employee", Phone: "13800000001", EndpointType: "personal_phone", Basis: "本人说明"})
	requireNoError(t, err)
	if c.Role != "employee" || c.ContactID == "" {
		t.Fatal(c)
	}
	d, err := NewAcquisition().GetTarget(ctx, target.ID)
	requireNoError(t, err)
	if d.Contact == nil || d.Prospect.EntityKind != "studio" {
		t.Fatal(d)
	}
}
func TestAcquisitionRefusalAcrossPlans(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	_, err := NewAcquisition().RecordPermission(ctx, q.AcquisitionPermissionRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "refuse"}, Endpoint: "057100000001", Channel: "phone", Purpose: "all", Status: "refused", Basis: "明确拒绝"})
	requireNoError(t, err)
	d, err := NewAcquisition().CanContact(ctx, target.ID, "057100000001", "phone")
	requireNoError(t, err)
	if d.Allowed || d.Status != "refused" {
		t.Fatal(d)
	}
	p2, err := NewAcquisition().CreatePlan(ctx, q.AcquisitionPlanRequest{Name: "新计划", Purpose: "personal_visit", City: "杭州", Product: "体验", RequestKey: "plan2"})
	requireNoError(t, err)
	res, err := NewAcquisition().ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p2.ID, RequestKey: "newbatch", Rows: []q.AcquisitionImportRow{{Name: "测试工作室", Address: "朝阳路1号", EntityKind: "studio", Phone: "057100000001"}}})
	requireNoError(t, err)
	d, err = NewAcquisition().CanContact(ctx, res.Rows[0].TargetID, "057100000001", "phone")
	requireNoError(t, err)
	if d.Allowed || d.Status != "refused" {
		t.Fatal("refusal lost", d)
	}
}

func TestAcquisitionCRMBridgeAtomic(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	target, err := NewAcquisition().ClaimTarget(ctx, q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "claim"})
	requireNoError(t, err)
	in := q.AcquisitionCRMRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "bridge"}, Mode: "create_lead"}
	a, err := NewAcquisition().LinkCRM(ctx, in)
	requireNoError(t, err)
	b, err := NewAcquisition().LinkCRM(ctx, in)
	requireNoError(t, err)
	if a.LeadID == "" || a.LeadID != b.LeadID {
		t.Fatal("not idempotent")
	}
	var lead models.CrmLead
	requireNoError(t, db.First(&lead, "id=?", a.LeadID).Error)
	if lead.Mobile != "" {
		t.Fatal("business endpoint became personal mobile")
	}
}
func TestAcquisitionCRMBridgeNoPrivateLeak(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	_, err := NewAcquisition().LinkCRM(ctx, q.AcquisitionCRMRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: 1, RequestKey: "bridge"}, Mode: "link_customer", RecordID: "101"})
	if err == nil {
		t.Fatal("linked private customer")
	}
}

func TestAcquisitionAppointmentVisitMetrics(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	date := time.Now().Add(time.Hour)
	event, err := NewAcquisition().RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "book"}, Kind: "appointment_created", AppointmentAt: &date})
	requireNoError(t, err)
	d, err := NewAcquisition().GetTarget(ctx, target.ID)
	requireNoError(t, err)
	_, err = NewAcquisition().RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: d.Target.Version, RequestKey: "cancel"}, Kind: "appointment_cancelled", AppointmentID: event.ID})
	requireNoError(t, err)
	metrics, err := NewAcquisition().GetMetrics(ctx, q.AcquisitionQuery{PlanID: p.ID})
	requireNoError(t, err)
	if metrics.Visits != 0 || metrics.Appointments != 0 {
		t.Fatalf("cancel counted: %+v", metrics)
	}
}

func TestAcquisitionPermissionsAndEntitlement(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	requireNoError(t, db.Exec(`UPDATE crm_role SET perms='["crm:acquisition:read"]'::jsonb WHERE id=1`).Error)
	if _, err := NewAcquisition().CreatePlan(ctx, q.AcquisitionPlanRequest{RequestKey: "a"}); err == nil {
		t.Fatal("write without manage")
	}
	requireNoError(t, db.Exec(`UPDATE crm_role SET perms='["crm:acquisition:full"]'::jsonb WHERE id=1`).Error)
	requireNoError(t, db.Model(&models.User{}).Where("id=10").Update("status", 0).Error)
	if _, err := NewAcquisition().ListPlans(ctx, q.AcquisitionQuery{}); err == nil {
		t.Fatal("disabled actor")
	}
	requireNoError(t, db.Model(&models.User{}).Where("id=10").Update("status", 1).Error)
	requireNoError(t, db.Model(&models.Plan{}).Where("code='free'").Update("modules", "[]").Error)
	if _, err := NewAcquisition().ListPlans(ctx, q.AcquisitionQuery{}); err == nil {
		t.Fatal("missing entitlement")
	}
}
func TestAcquisitionOrderAttributionAndReversal(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	requireNoError(t, db.Model(&target).Updates(map[string]any{"customer_id": "100"}).Error)
	mustCreate(t, db, &models.CrmOrder{Model: models.Model{ID: "500"}, TenantID: "1", CustomerID: "100", UserID: "10", OrderNo: "ACQ1", Status: "signed", Amount: 100, PaidAmount: 40})
	req := q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: 1, RequestKey: "order"}, Kind: "order_linked", OrderID: "500"}
	_, err := NewAcquisition().RecordOutcome(ctx, req)
	requireNoError(t, err)
	m, err := NewAcquisition().GetMetrics(ctx, q.AcquisitionQuery{PlanID: p.ID})
	requireNoError(t, err)
	if m.Orders != 1 || m.RevenueFen != 4000 {
		t.Fatalf("bad receipt metric %+v", m)
	}
	req.RequestKey = "second"
	req.Version = 2
	if _, err = NewAcquisition().RecordOutcome(ctx, req); err == nil {
		t.Fatal("duplicate attribution")
	}
	requireNoError(t, db.Model(&models.CrmOrder{}).Where("id=500").Update("status", "cancelled").Error)
	m, err = NewAcquisition().GetMetrics(ctx, q.AcquisitionQuery{PlanID: p.ID})
	requireNoError(t, err)
	if m.RevenueFen != 0 {
		t.Fatal("cancelled revenue")
	}
}
func TestAcquisitionUnknownIdentityAndCost(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	_, err := NewAcquisition().RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: 1, RequestKey: "visit"}, Kind: "visit_confirmed"})
	requireNoError(t, err)
	m, err := NewAcquisition().GetMetrics(ctx, q.AcquisitionQuery{PlanID: p.ID})
	requireNoError(t, err)
	if m.Visitors != 0 || m.UnknownVisits != 1 || m.Visits != 1 || m.VisitRate != nil {
		t.Fatalf("unknown counted as person %+v", m)
	}
}

func TestAcquisitionJobLeaseAndCancel(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	s := NewAcquisition()
	if _, err := s.StartJob(ctx, q.AcquisitionJobRequest{PlanID: p.ID, Kind: "discover", ExpectedPlanVersion: p.Version, ConfirmedLimit: 20, RequestKey: "disabled"}); err == nil {
		t.Fatal("unconfigured source enabled")
	}
	job := models.CrmAcquisitionJob{AcquisitionBase: acquisitionBase(ctx), PlanID: p.ID, UserID: "10", Kind: "discover", Status: "queued", Input: []byte(`{}`)}
	requireNoError(t, createCRM(models.DB.WithContext(ctx), &job))
	cancelled, err := s.CancelJob(ctx, job.ID)
	requireNoError(t, err)
	if cancelled.Status != "cancelled" {
		t.Fatal("queue cancel ineffective")
	}
	if _, err = s.GetJob(testIdentity("1", "11"), job.ID); err == nil {
		t.Fatal("private job leaked")
	}
}

type acquisitionTestSource struct {
	calls atomic.Int64
	fail  bool
}

func (s *acquisitionTestSource) Search(ctx context.Context, in a.SourceQuery) (a.SourcePage, error) {
	s.calls.Add(1)
	if s.fail {
		return a.SourcePage{}, errors.New("ambiguous upstream timeout")
	}
	return a.SourcePage{Items: []a.SourceItem{{Source: "test_licensed", SourceID: "123", Name: "公开商家", Address: "测试路1号", EntityKind: "store", Evidence: []a.Evidence{{ID: "vendor:123", Source: "test_licensed", Text: "授权测试样本", CapturedAt: time.Now()}}}}, CallID: "fixture-call", CostKnown: true, CostFen: 1}, nil
}
func TestAcquisitionPaidCallAmbiguity(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	p.BudgetFen = 100
	requireNoError(t, db.Model(&p).Update("budget_fen", 100).Error)
	source := &acquisitionTestSource{fail: true}
	s := &AcquisitionService{Source: source, ReservationFen: 10, ConfigVersion: "test"}
	j, err := s.StartJob(ctx, q.AcquisitionJobRequest{PlanID: p.ID, Kind: "discover", ExpectedPlanVersion: p.Version, ConfirmedLimit: p.Limit, ConfirmedBudgetFen: 100, RequestKey: "paid"})
	requireNoError(t, err)
	requireNoError(t, s.ProcessAcquisitionJobs(context.Background(), 2))
	requireNoError(t, s.ProcessAcquisitionJobs(context.Background(), 2))
	got, err := s.GetJob(ctx, j.ID)
	requireNoError(t, err)
	if source.calls.Load() != 1 || got.Status != "needs_reconcile" || got.CostKnown {
		t.Fatalf("unsafe retry %+v calls%d", got, source.calls.Load())
	}
}
func TestAcquisitionJobConcurrentWorkers(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	p.BudgetFen = 100
	requireNoError(t, db.Model(&p).Update("budget_fen", 100).Error)
	source := &acquisitionTestSource{}
	s := &AcquisitionService{Source: source, ReservationFen: 10, ConfigVersion: "test"}
	j, err := s.StartJob(ctx, q.AcquisitionJobRequest{PlanID: p.ID, Kind: "discover", ExpectedPlanVersion: 1, ConfirmedLimit: p.Limit, ConfirmedBudgetFen: 100, RequestKey: "discover"})
	requireNoError(t, err)
	var wg sync.WaitGroup
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if e := s.ProcessAcquisitionJobs(context.Background(), 2); e != nil {
				t.Error(e)
			}
		}()
	}
	wg.Wait()
	got, err := s.GetJob(ctx, j.ID)
	requireNoError(t, err)
	if source.calls.Load() != 1 || got.Status != "succeeded" {
		t.Fatalf("worker %+v calls%d", got, source.calls.Load())
	}
	var count int64
	requireNoError(t, db.Model(&models.CrmAcquisitionProspect{}).Where("source='test_licensed'").Count(&count).Error)
	if count != 1 {
		t.Fatal("no imported source", string(got.Result))
	}
	// A stale lease holder cannot overwrite the terminal result.
	if err = finishAcquisitionJob(ctx, j, "succeeded", nil, true, 0, nil); err == nil {
		t.Fatal("stale token committed")
	}
}

func TestAcquisitionTenantQuotaRace(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	rows := []q.AcquisitionImportRow{}
	for i := 0; i < 99; i++ {
		rows = append(rows, q.AcquisitionImportRow{Name: fmt.Sprint("店", i), Address: fmt.Sprint("路", i)})
	}
	_, err := NewAcquisition().ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "initial99", Rows: rows})
	requireNoError(t, err)
	var wg sync.WaitGroup
	var added atomic.Int64
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			r, e := NewAcquisition().ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: fmt.Sprint("quota", i), Rows: []q.AcquisitionImportRow{{Name: fmt.Sprint("额外", i), Address: "新地址"}}})
			if e != nil {
				t.Error(e)
				return
			}
			if r.Rows[0].Status == "created" {
				added.Add(1)
			}
		}(i)
	}
	wg.Wait()
	if added.Load() != 1 {
		t.Fatal("quota race", added.Load())
	}
}
func TestAcquisitionExpiredPaidLeaseCannotRequeue(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	expired := time.Now().Add(-time.Second)
	job := models.CrmAcquisitionJob{AcquisitionBase: acquisitionBase(ctx), PlanID: p.ID, UserID: "10", Kind: "discover", Status: "running", Input: []byte(`{}`), LeaseToken: "old", LeaseUntil: &expired, CallStarted: true}
	mustCreate(t, db, &job)
	_, claimed, err := claimAcquisitionJob(ctx, job.ID)
	requireNoError(t, err)
	if claimed {
		t.Fatal("paid lease retried")
	}
	got, err := NewAcquisition().GetJob(ctx, job.ID)
	requireNoError(t, err)
	if got.Status != "needs_reconcile" {
		t.Fatal(got.Status)
	}
}
func TestAcquisitionListAndCursorIsolation(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	acquisitionTarget(t, ctx, p)
	page, err := NewAcquisition().ListTargets(testIdentity("1", "11"), q.AcquisitionQuery{})
	requireNoError(t, err)
	if len(page.Items.([]AcquisitionTargetDetail)) != 0 {
		t.Fatal("private list")
	}
	token := acqNext(ctx, q.AcquisitionQuery{}, "1")
	if _, _, err = acquisitionCursor(testIdentity("2", "20"), q.AcquisitionQuery{Cursor: token}); err == nil {
		t.Fatal("tenant cursor reused")
	}
}

func TestAcquisitionEmployeeFullFunnel(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	s := NewAcquisition()
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	target, err := s.ClaimTarget(ctx, q.AcquisitionActionRequest{TargetID: target.ID, Version: 1, RequestKey: "claim"})
	requireNoError(t, err)
	contact, err := s.VerifyContact(ctx, q.AcquisitionContactRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "verify"}, Name: "职员", Role: "employee", Phone: "13800138000", EndpointType: "personal_phone", Basis: "本人确认"})
	requireNoError(t, err)
	target = contact.Target
	_, err = s.RecordPermission(ctx, q.AcquisitionPermissionRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "allow"}, Endpoint: "13800138000", Channel: "phone", Purpose: "personal_visit", Status: "allowed", Basis: "本人同意到店邀约"})
	requireNoError(t, err)
	detail, err := s.GetTarget(ctx, target.ID)
	requireNoError(t, err)
	target = detail.Target
	linked, err := s.LinkCRM(ctx, q.AcquisitionCRMRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "lead"}, Mode: "create_lead"})
	requireNoError(t, err)
	target = linked.Target
	// Existing lead conversion lifecycle supplies the exact customer chosen by the operator.
	customer, err := NewCrmLeadExt().ConvertToCustomer(ctx, "10", linked.LeadID, "10", "确认消费客户")
	requireNoError(t, err)
	linked, err = s.LinkCRM(ctx, q.AcquisitionCRMRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "customer"}, Mode: "link_customer", RecordID: customer.ID})
	requireNoError(t, err)
	target = linked.Target
	date := time.Now().Add(time.Hour)
	booked, err := s.RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "book"}, Kind: "appointment_created", AppointmentAt: &date})
	requireNoError(t, err)
	detail, err = s.GetTarget(ctx, target.ID)
	requireNoError(t, err)
	target = detail.Target
	_, err = s.RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "visit"}, Kind: "visit_confirmed", AppointmentID: booked.ID})
	requireNoError(t, err)
	mustCreate(t, db, &models.CrmOrder{Model: models.Model{ID: "500"}, TenantID: "1", CustomerID: customer.ID, UserID: "10", OrderNo: "FUNNEL", Status: "signed", Amount: 100, PaidAmount: 100})
	detail, err = s.GetTarget(ctx, target.ID)
	requireNoError(t, err)
	_, err = s.RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: detail.Target.Version, RequestKey: "sale"}, Kind: "order_linked", OrderID: "500"})
	requireNoError(t, err)
	m, err := s.GetMetrics(ctx, q.AcquisitionQuery{PlanID: p.ID})
	requireNoError(t, err)
	if m.Visitors != 1 || m.Visits != 1 || m.Orders != 1 || m.RevenueFen != 10000 {
		t.Fatalf("wrong funnel %+v", m)
	}
}

func TestAcquisitionReviewAssignedPrivacy(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	assigned, err := NewAcquisition().AssignTarget(testIdentity("1", "12"), q.AcquisitionActionRequest{TargetID: target.ID, Version: 1, OwnerUserID: "11", RequestKey: "assign"})
	requireNoError(t, err)
	private, err := NewAcquisition().VerifyContact(testIdentity("1", "11"), q.AcquisitionContactRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: assigned.Version, RequestKey: "private"}, Name: "私有联系人", Phone: "13800138000", Role: "employee", EndpointType: "personal_phone", Basis: "本人确认"})
	requireNoError(t, err)
	if _, err = NewAcquisition().GetTarget(ctx, target.ID); err == nil {
		t.Error("creator reads assigned-away contact")
	}
	rows, err := NewAcquisition().ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "other", Rows: []q.AcquisitionImportRow{{Name: "另一家", Address: "2号"}}})
	requireNoError(t, err)
	_, err = NewAcquisition().VerifyContact(ctx, q.AcquisitionContactRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: rows.Rows[0].TargetID, Version: 1, RequestKey: "reuse-private"}, ContactID: private.ContactID, Role: "employee", EndpointType: "unknown", Basis: "误用ID"})
	if err == nil {
		t.Error("reused assigned-away private contact")
	}
	input, _ := json.Marshal(acquisitionJobInput{Request: q.AcquisitionJobRequest{PlanID: p.ID, TargetIDs: []string{target.ID}}, Versions: map[string]int64{target.ID: 1}})
	job := models.CrmAcquisitionJob{AcquisitionBase: acquisitionBase(ctx), PlanID: p.ID, UserID: "10", Kind: "research", Status: "succeeded", Input: input, Result: []byte(`{"analysis":{"draft":"私有结果"}}`)}
	mustCreate(t, db, &job)
	if _, err = NewAcquisition().GetJob(ctx, job.ID); err == nil {
		t.Error("old research result leaks after reassignment")
	}
}
func TestAcquisitionReviewRefusalScopeAndCountryCode(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	rows, err := NewAcquisition().ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "mobile", Rows: []q.AcquisitionImportRow{{Name: "商家1", Address: "1号", Phone: "13800138000"}, {Name: "商家2", Address: "2号", Phone: "+86 13800138000"}}})
	requireNoError(t, err)
	_, err = NewAcquisition().RecordPermission(ctx, q.AcquisitionPermissionRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: rows.Rows[0].TargetID, Version: 1, RequestKey: "refuse"}, Endpoint: "13800138000", Channel: "all", Purpose: "all", Status: "refused", Basis: "本人拒绝"})
	requireNoError(t, err)
	d, err := NewAcquisition().CanContact(ctx, rows.Rows[1].TargetID, "+86 13800138000", "phone")
	requireNoError(t, err)
	if d.Status != "refused" {
		t.Error("country prefix bypasses refusal")
	}
	_, err = NewAcquisition().RecordPermission(ctx, q.AcquisitionPermissionRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: rows.Rows[0].TargetID, Version: 2, RequestKey: "new-consent"}, Endpoint: "13800138000", Channel: "phone", Purpose: "personal_visit", Status: "allowed", Basis: "本人重新同意仅电话到店邀约"})
	requireNoError(t, err)
	d, err = NewAcquisition().CanContact(ctx, rows.Rows[0].TargetID, "13800138000", "phone")
	requireNoError(t, err)
	if !d.Allowed {
		t.Error("narrow new consent cannot override old broad refusal")
	}
	if endpointKey("0086-13800138000") != endpointKey("13800138000") {
		t.Error("0086 normalization")
	}
}
func TestAcquisitionReviewEmptyIdentity(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	_, err := NewAcquisition().VerifyContact(ctx, q.AcquisitionContactRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: 1, RequestKey: "empty"}, Role: "unknown", EndpointType: "unknown", Basis: "不知道是谁"})
	if err == nil {
		t.Fatal("empty person verified")
	}
}
func TestAcquisitionReviewDiscoveryQuotaReservation(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	p.BudgetFen = 100
	requireNoError(t, db.Model(&p).Update("budget_fen", 100).Error)
	rows := []q.AcquisitionImportRow{}
	for i := 0; i < 99; i++ {
		rows = append(rows, q.AcquisitionImportRow{Name: fmt.Sprint("已有", i), Address: fmt.Sprint("路", i)})
	}
	_, err := NewAcquisition().ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "99", Rows: rows})
	requireNoError(t, err)
	source := &acquisitionTestSource{}
	s := &AcquisitionService{Source: source, ReservationFen: 10, ConfigVersion: "test"}
	_, err = s.StartJob(ctx, q.AcquisitionJobRequest{PlanID: p.ID, Kind: "discover", ExpectedPlanVersion: 1, ConfirmedLimit: p.Limit, ConfirmedBudgetFen: 100, RequestKey: "reserve-last"})
	requireNoError(t, err)
	imported, err := s.ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "compete", Rows: []q.AcquisitionImportRow{{Name: "手工新增", Address: "新路1号"}}})
	requireNoError(t, err)
	if imported.Rows[0].Status != "failed" {
		t.Error("import consumed reserved discovery capacity")
	}
	if _, err = s.StartJob(ctx, q.AcquisitionJobRequest{PlanID: p.ID, Kind: "discover", ExpectedPlanVersion: 1, ConfirmedLimit: p.Limit, ConfirmedBudgetFen: 100, RequestKey: "overbook"}); err == nil {
		t.Error("quota overbooked before paid call")
	}
}
func TestAcquisitionReviewMetricsWindowAndAppointment(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	c, err := NewAcquisition().VerifyContact(ctx, q.AcquisitionContactRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: 1, RequestKey: "person"}, Name: "员工", Phone: "13800138000", Role: "employee", EndpointType: "personal_phone", Basis: "本人确认"})
	requireNoError(t, err)
	at := time.Now().Add(time.Hour)
	book, err := NewAcquisition().RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: c.Target.Version, RequestKey: "book"}, Kind: "appointment_created", AppointmentAt: &at})
	requireNoError(t, err)
	_, err = NewAcquisition().RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: c.Target.Version + 1, RequestKey: "visit"}, Kind: "visit_confirmed", AppointmentID: book.ID})
	requireNoError(t, err)
	m, err := NewAcquisition().GetMetrics(ctx, q.AcquisitionQuery{PlanID: p.ID})
	requireNoError(t, err)
	if m.Appointments != 1 {
		t.Error("visit erased historical appointment funnel")
	}
	emptyPlan, err := NewAcquisition().CreatePlan(ctx, q.AcquisitionPlanRequest{Name: "空计划", Purpose: "personal_visit", City: "杭州", Product: "美容", RequestKey: "empty-plan"})
	requireNoError(t, err)
	job := models.CrmAcquisitionJob{AcquisitionBase: acquisitionBase(ctx), PlanID: emptyPlan.ID, UserID: "10", Kind: "discover", Status: "failed", Input: []byte(`{}`), CallStarted: true, CostKnown: true, CostFen: 9}
	mustCreate(t, db, &job)
	m, err = NewAcquisition().GetMetrics(ctx, q.AcquisitionQuery{PlanID: emptyPlan.ID})
	requireNoError(t, err)
	if m.CostFen != 9 {
		t.Error("cost disappeared on plan without targets")
	}
	m, err = NewAcquisition().GetMetrics(ctx, q.AcquisitionQuery{PlanID: emptyPlan.ID, From: time.Now().Add(-48 * time.Hour).Format(time.RFC3339), To: time.Now().Add(-24 * time.Hour).Format(time.RFC3339)})
	requireNoError(t, err)
	if m.CostFen != 0 {
		t.Error("cost ignores window")
	}
}
func TestAcquisitionReviewCrossSourceConflict(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	requireNoError(t, db.Model(&models.CrmAcquisitionProspect{}).Where("id=?", target.ProspectID).Update("source", "licensed").Error)
	imported, err := NewAcquisition().ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "same-other-source", Rows: []q.AcquisitionImportRow{{Name: "测试工作室", Address: "朝阳路1号", EntityKind: "studio"}}})
	requireNoError(t, err)
	if imported.Rows[0].Status != "conflict" || imported.Rows[0].TargetID == target.ID {
		t.Fatal("no hint or silently merged", imported)
	}
}

func TestAcquisitionReviewCSVAndXLSXImport(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	csv := []byte("名称,地址,电话\n\"工作室,一店\",测试路1号,0100123456\n")
	parsed, err := NewAcquisition().ParseImportFile(ctx, q.AcquisitionFileRequest{FileName: "商家.csv", DataBase64: base64.StdEncoding.EncodeToString(csv)})
	requireNoError(t, err)
	if len(parsed.Rows) != 1 || parsed.Rows[0].Phone != "0100123456" || parsed.Rows[0].Name != "工作室,一店" {
		t.Fatal("CSV values lost", parsed)
	}
	file := excelize.NewFile()
	defer file.Close()
	requireNoError(t, file.SetSheetRow("Sheet1", "A1", &[]string{"名称", "地址", "电话"}))
	requireNoError(t, file.SetSheetRow("Sheet1", "A2", &[]string{"美容商家", "2号", "0012345678"}))
	buffer, err := file.WriteToBuffer()
	requireNoError(t, err)
	parsed, err = NewAcquisition().ParseImportFile(ctx, q.AcquisitionFileRequest{FileName: "商家.xlsx", DataBase64: base64.StdEncoding.EncodeToString(buffer.Bytes())})
	requireNoError(t, err)
	if len(parsed.Rows) != 1 || parsed.Rows[0].Phone != "0012345678" {
		t.Fatal("XLSX text phone lost", parsed)
	}
}

func TestAcquisitionCRMBridgeRollbackAndRace(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	target, err := NewAcquisition().ClaimTarget(ctx, q.AcquisitionActionRequest{TargetID: target.ID, Version: 1, RequestKey: "claim"})
	requireNoError(t, err)
	requireNoError(t, db.Exec(`CREATE FUNCTION reject_acq_bridge() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN IF NEW.lead_id IS NOT NULL THEN RAISE EXCEPTION 'test_target_write_failure'; END IF; RETURN NEW; END $$; CREATE TRIGGER reject_bridge BEFORE UPDATE ON crm_acquisition_target FOR EACH ROW EXECUTE FUNCTION reject_acq_bridge()`).Error)
	in := q.AcquisitionCRMRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: target.Version, RequestKey: "rollback"}, Mode: "create_lead"}
	if _, err = NewAcquisition().LinkCRM(ctx, in); err == nil {
		t.Fatal("injected target failure not propagated")
	}
	var count int64
	requireNoError(t, db.Model(&models.CrmLead{}).Count(&count).Error)
	if count != 0 {
		t.Fatal("orphan lead survived rollback")
	}
	requireNoError(t, db.Exec(`DROP TRIGGER reject_bridge ON crm_acquisition_target`).Error)
	var wins atomic.Int64
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			attempt := in
			attempt.RequestKey = fmt.Sprint("race", i)
			if _, e := NewAcquisition().LinkCRM(ctx, attempt); e == nil {
				wins.Add(1)
			}
		}(i)
	}
	wg.Wait()
	requireNoError(t, db.Model(&models.CrmLead{}).Count(&count).Error)
	if count != 1 || wins.Load() != 1 {
		t.Fatal("duplicate bridge", count, wins.Load())
	}
}
