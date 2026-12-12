package services

import (
	"bytes"
	"context"
	"core/app/models"
	q "core/app/requests"
	a "core/pkg/acquisition"
	"encoding/json"
	"errors"
	"testing"
	"time"
)

type auditResearcher struct{}

func (auditResearcher) Run(ctx context.Context, in a.AgentInput) (a.Analysis, error) {
	out := a.Analysis{CostKnown: true, CostFen: 1}
	for _, c := range in.Candidates {
		out.Recommendations = append(out.Recommendations, a.Recommendation{TargetID: c.ID, Reason: c.Name + "-PRIVATE-ANALYSIS"})
	}
	return out, nil
}
func TestAcquisitionRegressionGroupedAnalysisIsolation(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	requireNoError(t, db.Model(&p).Update("budget_fen", 100).Error)
	s := &AcquisitionService{Researcher: auditResearcher{}, ReservationFen: 10, ConfigVersion: "audit"}
	res, err := s.ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "audit-import", Rows: []q.AcquisitionImportRow{{Name: "PRIVATE-ALPHA", Address: "1号"}, {Name: "PRIVATE-BETA", Address: "2号"}}})
	requireNoError(t, err)
	ids := []string{res.Rows[0].TargetID, res.Rows[1].TargetID}
	j, err := s.StartJob(ctx, q.AcquisitionJobRequest{PlanID: p.ID, Kind: "research", TargetIDs: ids, ExpectedPlanVersion: 1, ConfirmedLimit: p.Limit, ConfirmedBudgetFen: 100, RequestKey: "audit-research"})
	requireNoError(t, err)
	requireNoError(t, s.ProcessAcquisitionJobs(context.Background(), 2))
	done, err := s.GetJob(ctx, j.ID)
	requireNoError(t, err)
	if done.Status != "succeeded" {
		t.Fatalf("job failed: %+v", done)
	}
	initial, err := s.GetTarget(ctx, ids[0])
	requireNoError(t, err)
	if len(initial.Target.Analysis) == 0 {
		t.Fatal("analysis missing before reassignment")
	}
	claimReq := q.AcquisitionActionRequest{TargetID: ids[0], Version: 1, RequestKey: "audit-claim-replay"}
	_, err = s.ClaimTarget(ctx, claimReq)
	requireNoError(t, err)
	_, err = s.AssignTarget(testIdentity("1", "12"), q.AcquisitionActionRequest{TargetID: ids[1], Version: 1, OwnerUserID: "11", RequestKey: "audit-assign"})
	requireNoError(t, err)
	if _, err = s.GetTarget(testIdentity("1", "11"), ids[0]); err == nil {
		t.Fatal("fixture invalid: user11 can read ALPHA")
	}
	own, err := s.GetTarget(testIdentity("1", "11"), ids[1])
	requireNoError(t, err)
	if bytes.Contains(own.Target.Analysis, []byte("PRIVATE-ALPHA")) {
		t.Errorf("PRIVATE ALPHA analysis leaked to BETA-only owner: %s", own.Target.Analysis)
	}
	remaining, err := s.GetTarget(ctx, ids[0])
	requireNoError(t, err)
	if bytes.Contains(remaining.Target.Analysis, []byte("PRIVATE-BETA")) {
		t.Error("assigned-away BETA analysis leaked through remaining target")
	}
	replay, err := s.ClaimTarget(ctx, claimReq)
	requireNoError(t, err)
	if bytes.Contains(replay.Analysis, []byte("PRIVATE-BETA")) {
		t.Error("idempotent receipt leaks assigned-away analysis")
	}
	listed, err := s.ListTargets(testIdentity("1", "11"), q.AcquisitionQuery{PlanID: p.ID})
	requireNoError(t, err)
	raw, _ := json.Marshal(listed)
	if bytes.Contains(raw, []byte("PRIVATE-ALPHA")) {
		t.Error("list leaks other candidate analysis")
	}
}
func TestAcquisitionRegressionVisitReversalResetsAppointment(t *testing.T) {
	acquisitionDB(t)
	ctx := testIdentity("1", "10")
	s := NewAcquisition()
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	at := time.Now().Add(time.Hour)
	ap, err := s.RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: 1, RequestKey: "audit-book"}, Kind: "appointment_created", AppointmentAt: &at})
	requireNoError(t, err)
	d, err := s.GetTarget(ctx, target.ID)
	requireNoError(t, err)
	visit, err := s.RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: d.Target.Version, RequestKey: "audit-visit"}, Kind: "visit_confirmed", AppointmentID: ap.ID})
	requireNoError(t, err)
	d, err = s.GetTarget(ctx, target.ID)
	requireNoError(t, err)
	_, err = s.RecordOutcome(ctx, q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: d.Target.Version, RequestKey: "audit-reverse"}, Kind: "reversal", RelatedEventID: visit.ID, Note: "误记到店，应仍为待到店"})
	requireNoError(t, err)
	d, err = s.GetTarget(ctx, target.ID)
	requireNoError(t, err)
	if d.Target.AppointmentStatus != "scheduled" {
		t.Fatalf("visit reversed but appointment stuck %s", d.Target.AppointmentStatus)
	}
}

func TestAcquisitionRegressionLinkedTargetContactReplacement(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	s := NewAcquisition()
	p := acquisitionPlan(t, ctx)
	target := acquisitionTarget(t, ctx, p)
	claimed, err := s.ClaimTarget(ctx, q.AcquisitionActionRequest{TargetID: target.ID, Version: 1, RequestKey: "audit-claim"})
	requireNoError(t, err)
	first, err := s.VerifyContact(ctx, q.AcquisitionContactRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: claimed.Version, RequestKey: "audit-first"}, Name: "员工甲", Phone: "13800138001", EndpointType: "personal_phone", Role: "employee", Basis: "本人确认"})
	requireNoError(t, err)
	linked, err := s.LinkCRM(ctx, q.AcquisitionCRMRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: first.Target.Version, RequestKey: "audit-crm"}, Mode: "create_lead"})
	requireNoError(t, err)
	changed, err := s.VerifyContact(ctx, q.AcquisitionContactRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: linked.Target.Version, RequestKey: "audit-second"}, Name: "员工乙", Phone: "13800138002", EndpointType: "personal_phone", Role: "employee", Basis: "另一位员工本人确认"})
	if err != nil {
		var count int64
		requireNoError(t, db.Model(&models.CrmAcquisitionContact{}).Count(&count).Error)
		if count != 1 {
			t.Fatalf("rejected replacement left orphan contacts: %d", count)
		}
		d, e := s.GetTarget(ctx, target.ID)
		requireNoError(t, e)
		if d.Target.ContactID != first.ContactID || d.Target.LeadID != linked.LeadID {
			t.Fatal("rejected replacement changed CRM identity")
		}
		_, e = s.VerifyContact(ctx, q.AcquisitionContactRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: target.ID, Version: d.Target.Version, RequestKey: "audit-same-person"}, ContactID: first.ContactID, EndpointType: "personal_phone", Role: "operator", Basis: "核实同一个人的角色"})
		requireNoError(t, e)
		return
	}
	var lead models.CrmLead
	requireNoError(t, db.First(&lead, "id=?", changed.Target.LeadID).Error)
	if changed.ContactID != first.ContactID && lead.Name == "员工甲" {
		t.Fatalf("target switched to employee B while CRM still belongs to employee A: contact=%s lead=%s", changed.ContactID, lead.Name)
	}
}

type auditErrorSource struct{}

func (auditErrorSource) Search(context.Context, a.SourceQuery) (a.SourcePage, error) {
	return a.SourcePage{CallID: "vendor-billed-request-123"}, errors.New("response lost after billing")
}
func TestAcquisitionRegressionAmbiguousCallIDPreserved(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	p := acquisitionPlan(t, ctx)
	requireNoError(t, db.Model(&p).Update("budget_fen", 100).Error)
	s := &AcquisitionService{Source: auditErrorSource{}, ReservationFen: 10, ConfigVersion: "audit"}
	job, err := s.StartJob(ctx, q.AcquisitionJobRequest{PlanID: p.ID, Kind: "discover", ExpectedPlanVersion: 1, ConfirmedLimit: p.Limit, ConfirmedBudgetFen: 100, RequestKey: "audit-ambiguous"})
	requireNoError(t, err)
	requireNoError(t, s.ProcessAcquisitionJobs(context.Background(), 2))
	got, err := s.GetJob(ctx, job.ID)
	requireNoError(t, err)
	var result map[string]any
	requireNoError(t, json.Unmarshal(got.Result, &result))
	if got.Status != "needs_reconcile" || result["call_id"] != "vendor-billed-request-123" {
		t.Fatalf("billing reconciliation loses provider call identity: status=%s result=%s", got.Status, got.Result)
	}
}

func TestAcquisitionRegressionEffectDimensionsRespectScope(t *testing.T) {
	db := acquisitionDB(t)
	ctx := testIdentity("1", "10")
	admin := testIdentity("1", "12")
	s := NewAcquisition()
	p := acquisitionPlan(t, ctx)
	rows, err := s.ImportRows(ctx, q.AcquisitionImportRequest{PlanID: p.ID, RequestKey: "dimensions", Rows: []q.AcquisitionImportRow{{Name: "进口来源", Address: "1号"}, {Name: "供应商乙", Address: "2号"}, {Name: "供应商甲", Address: "3号"}}})
	requireNoError(t, err)
	for i, r := range rows.Rows {
		d, err := s.GetTarget(ctx, r.TargetID)
		requireNoError(t, err)
		if i > 0 {
			requireNoError(t, db.Model(&models.CrmAcquisitionProspect{}).Where("id=?", d.Prospect.ID).Update("source", "licensed_vendor").Error)
		}
		owner := "10"
		if i == 1 {
			owner = "11"
		}
		assigned, err := s.AssignTarget(admin, q.AcquisitionActionRequest{TargetID: r.TargetID, Version: 1, OwnerUserID: owner, RequestKey: "assign-" + r.TargetID})
		requireNoError(t, err)
		_, err = s.RecordOutcome(testIdentity("1", owner), q.AcquisitionOutcomeRequest{AcquisitionActionRequest: q.AcquisitionActionRequest{TargetID: r.TargetID, Version: assigned.Version, RequestKey: "contact-" + r.TargetID}, Kind: "contacted"})
		requireNoError(t, err)
	}
	var query q.AcquisitionQuery
	raw, _ := json.Marshal(map[string]string{"plan_id": p.ID, "source": "licensed_vendor", "owner_user_id": "10"})
	requireNoError(t, json.Unmarshal(raw, &query))
	m, err := s.GetMetrics(admin, query)
	requireNoError(t, err)
	if !m.CostIncomplete || m.CostPerVisitorFen != nil {
		t.Error("unallocated dimension costs must not imply a free conversion")
	}
	if m.Candidates != 1 || m.Contacted != 1 {
		t.Errorf("dimension filters ignored: %+v", m)
	}
	events, err := s.ListEvents(admin, query)
	requireNoError(t, err)
	raw, _ = json.Marshal(events.Items)
	var eventRows []models.CrmAcquisitionEvent
	requireNoError(t, json.Unmarshal(raw, &eventRows))
	for _, ev := range eventRows {
		if ev.TargetID != rows.Rows[2].TargetID {
			t.Errorf("unfiltered event %s", ev.TargetID)
		}
	}
	raw, _ = json.Marshal(map[string]string{"plan_id": p.ID, "source": "licensed_vendor", "owner_user_id": "11"})
	requireNoError(t, json.Unmarshal(raw, &query))
	m, err = s.GetMetrics(ctx, query)
	requireNoError(t, err)
	if m.Candidates != 0 || m.Contacted != 0 {
		t.Errorf("owner filter bypasses private scope: %+v", m)
	}
}
