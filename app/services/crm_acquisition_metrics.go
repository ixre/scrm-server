package services

import (
	"context"
	"core/app/models"
	q "core/app/requests"
	"core/common/identity"
	"errors"
	"gorm.io/gorm"
	"time"
)

type AcquisitionMetrics struct {
	Candidates          int64    `json:"candidates"`
	Claimed             int64    `json:"claimed"`
	Contacts            int64    `json:"contacts"`
	Contacted           int64    `json:"contacted"`
	NeedsConfirmed      int64    `json:"needs_confirmed"`
	Appointments        int64    `json:"appointments"`
	AppointmentPeople   int64    `json:"appointment_people"`
	UnknownAppointments int64    `json:"unknown_appointments"`
	Scheduled           int64    `json:"scheduled"`
	Visits              int64    `json:"visits"`
	Visitors            int64    `json:"visitors"`
	UnknownVisits       int64    `json:"unknown_visits"`
	Orders              int64    `json:"orders"`
	RevenueFen          int64    `json:"revenue_fen"`
	ManualAmountFen     int64    `json:"manual_amount_fen"`
	CostFen             int64    `json:"cost_fen"`
	CostIncomplete      bool     `json:"cost_incomplete"`
	CostPerVisitorFen   *float64 `json:"cost_per_visitor_fen"`
	VisitRate           *float64 `json:"visit_rate"`
}

func acquisitionWindow(in q.AcquisitionQuery) (func(*gorm.DB, string) *gorm.DB, error) {
	type bound struct {
		at time.Time
		op string
	}
	bounds := []bound{}
	for _, b := range []struct{ value, op string }{{in.From, ">="}, {in.To, "<"}} {
		if b.value != "" {
			at, e := time.Parse(time.RFC3339, b.value)
			if e != nil {
				return nil, errors.New("时间范围须为带时区的RFC3339")
			}
			bounds = append(bounds, bound{at, b.op})
		}
	}
	if len(bounds) == 2 && !bounds[0].at.Before(bounds[1].at) {
		return nil, errors.New("结束时间须晚于开始时间")
	}
	return func(db *gorm.DB, column string) *gorm.DB {
		for _, b := range bounds {
			db = db.Where(column+" "+b.op+" ?", b.at)
		}
		return db
	}, nil
}
func (s *AcquisitionService) GetMetrics(ctx context.Context, in q.AcquisitionQuery) (out AcquisitionMetrics, err error) {
	if err = requireAcquisition(ctx, false); err != nil {
		return
	}
	window, err := acquisitionWindow(in)
	if err != nil {
		return out, err
	}
	if err = acqVisibleTargets(ctx, models.DB, in).Count(&out.Candidates).Error; err != nil {
		return
	}
	if err = acqVisibleTargets(ctx, models.DB, in).Where("owner_user_id IS NOT NULL").Count(&out.Claimed).Error; err != nil {
		return
	}
	if err = acqVisibleTargets(ctx, models.DB, in).Where("contact_id IS NOT NULL").Distinct("contact_id").Count(&out.Contacts).Error; err != nil {
		return
	}
	if err = acqVisibleTargets(ctx, models.DB, in).Where("appointment_status='scheduled'").Count(&out.Scheduled).Error; err != nil {
		return
	}
	events := window(acqDB(ctx, models.DB).Model(&models.CrmAcquisitionEvent{}).Where("target_id IN (?) AND reversed=false", acqVisibleTargets(ctx, models.DB, in).Select("id")), "occurred_at")
	type stats struct{ Contacted, NeedsConfirmed, Visits, Visitors, UnknownVisits, ManualAmountFen int64 }
	var st stats
	err = events.Session(&gorm.Session{}).Select("count(distinct target_id) filter (where kind='contacted') as contacted,count(distinct target_id) filter (where kind='need_confirmed') as needs_confirmed,count(*) filter (where kind='visit_confirmed') as visits,count(distinct contact_id) filter (where kind='visit_confirmed') as visitors,count(*) filter (where kind='visit_confirmed' AND contact_id IS NULL) as unknown_visits,coalesce(sum(amount_fen) filter (where kind='manual_order'),0) as manual_amount_fen").Scan(&st).Error
	if err != nil {
		return
	}
	out.Contacted, out.NeedsConfirmed, out.Visits, out.Visitors, out.UnknownVisits, out.ManualAmountFen = st.Contacted, st.NeedsConfirmed, st.Visits, st.Visitors, st.UnknownVisits, st.ManualAmountFen
	appointments := events.Session(&gorm.Session{}).Where("kind='appointment_created' AND NOT EXISTS (SELECT 1 FROM crm_acquisition_event cancelled WHERE cancelled.tenant_id=? AND cancelled.related_event_id=crm_acquisition_event.id AND cancelled.kind='appointment_cancelled' AND cancelled.reversed=false AND cancelled.deleted_at IS NULL)", identity.TenantID(ctx))
	var booked struct{ Appointments, People, Unknown int64 }
	err = appointments.Select("count(*) as appointments,count(distinct contact_id) as people,count(*) filter (where contact_id IS NULL) as unknown").Scan(&booked).Error
	if err != nil {
		return
	}
	out.Appointments, out.AppointmentPeople, out.UnknownAppointments = booked.Appointments, booked.People, booked.Unknown
	if RequireCRMPermission(ctx, "crm:order:read") == nil && models.RequirePlanModules(models.DB.WithContext(ctx), identity.TenantID(ctx), "order") == nil {
		orders := acqDB(ctx, models.DB).Model(&models.CrmOrder{}).Where("id IN (?) AND status IN ('signed','completed') AND revoke_at IS NULL", events.Session(&gorm.Session{}).Select("order_id").Where("kind='order_linked'"))
		if !acqManager(ctx) {
			orders = orders.Where("user_id=?", identity.UserID(ctx))
		}
		var r struct{ Orders, RevenueFen int64 }
		if err = orders.Select("count(*) as orders,coalesce(sum(round(paid_amount*100)),0) as revenue_fen").Scan(&r).Error; err != nil {
			return
		}
		out.Orders, out.RevenueFen = r.Orders, r.RevenueFen
	}
	// Calls can span multiple sources/owners. Do not present unallocated shared
	// plan costs as this dimension's spend or a misleading zero-cost conversion.
	if in.Source != "" || in.OwnerUserID != "" {
		out.CostIncomplete = true
		return out, nil
	}
	// Include costs even when a paid call produced no candidates. Scope by plans and current actor.
	plans := acqDB(ctx, models.DB).Model(&models.CrmAcquisitionPlan{})
	if !acqManager(ctx) {
		plans = plans.Where("creator_user_id=? OR id IN (?)", identity.UserID(ctx), acqVisibleTargets(ctx, models.DB, in).Select("plan_id"))
	}
	if in.PlanID != "" {
		plans = plans.Where("id=?", in.PlanID)
	}
	jobs := window(acqDB(ctx, models.DB).Model(&models.CrmAcquisitionJob{}).Where("plan_id IN (?)", plans.Select("id")), "coalesce(call_started_at,created_at)")
	if !acqManager(ctx) {
		jobs = jobs.Where("user_id=?", identity.UserID(ctx))
	}
	var cost struct{ CostFen, Unknown int64 }
	err = jobs.Select("coalesce(sum(cost_fen) filter (where cost_known=true),0) as cost_fen,count(*) filter (where call_started=true AND cost_known=false) as unknown").Scan(&cost).Error
	out.CostFen, out.CostIncomplete = cost.CostFen, cost.Unknown > 0
	if !out.CostIncomplete && out.Visitors > 0 {
		average := float64(out.CostFen) / float64(out.Visitors)
		out.CostPerVisitorFen = &average
	}
	return
}
