package services

import (
	"context"
	"core/app/models"
	q "core/app/requests"
	"core/common/identity"
	"encoding/json"
	"errors"
	"gorm.io/gorm"
	"math"
	"time"
)

func (s *AcquisitionService) RecordOutcome(ctx context.Context, in q.AcquisitionOutcomeRequest) (out models.CrmAcquisitionEvent, err error) {
	err = acquisitionWrite(ctx, in.RequestKey, "outcome", in, &out, func(tx *gorm.DB) (any, error) {
		t, e := acqTarget(ctx, tx, in.TargetID, true)
		if e != nil {
			return nil, e
		}
		if e = acqVersion(t, in.Version); e != nil {
			return nil, e
		}
		if len(in.Note) > 4000 {
			return nil, errors.New("备注过长")
		}
		at := time.Now()
		if in.OccurredAt != nil {
			at = *in.OccurredAt
		}
		if at.After(time.Now().Add(time.Minute)) || at.Before(time.Now().AddDate(-2, 0, 0)) {
			return nil, errors.New("发生时间无效")
		}
		payload, _ := json.Marshal(in)
		ev := models.CrmAcquisitionEvent{AcquisitionBase: acquisitionBase(ctx), ActorID: identity.UserID(ctx), PlanID: t.PlanID, TargetID: t.ID, ContactID: t.ContactID, Kind: in.Kind, Payload: payload, OccurredAt: at}
		switch in.Kind {
		case "contacted", "need_confirmed":
			var p models.CrmAcquisitionProspect
			var c *models.CrmAcquisitionContact
			if e = acqDB(ctx, tx).First(&p, "id=?", t.ProspectID).Error; e != nil {
				return nil, e
			}
			if t.ContactID != "" {
				c = &models.CrmAcquisitionContact{}
				if e = acqDB(ctx, tx).First(c, "id=?", t.ContactID).Error; e != nil {
					return nil, e
				}
			}
			decision, e := acqCanContact(ctx, tx, t, acqEndpoint(t, p, c), "phone")
			if e != nil {
				return nil, e
			}
			if decision.Status == "refused" {
				return nil, errors.New("已拒绝联系")
			}
		case "appointment_created":
			if in.AppointmentAt == nil {
				return nil, errors.New("请选择预约时间")
			}
			if t.AppointmentStatus == "scheduled" {
				return nil, errors.New("已有预约，请改期或取消")
			}
			t.AppointmentID = ev.ID
			t.AppointmentAt = in.AppointmentAt
			t.AppointmentStatus = "scheduled"
		case "appointment_rescheduled", "appointment_cancelled", "appointment_no_show":
			if in.AppointmentID == "" || in.AppointmentID != t.AppointmentID || t.AppointmentStatus != "scheduled" {
				return nil, errors.New("预约状态已变化")
			}
			ev.RelatedEventID = in.AppointmentID
			if in.Kind == "appointment_rescheduled" {
				if in.AppointmentAt == nil {
					return nil, errors.New("请选择改期时间")
				}
				t.AppointmentAt = in.AppointmentAt
			} else if in.Kind == "appointment_cancelled" {
				t.AppointmentStatus = "cancelled"
			} else {
				t.AppointmentStatus = "no_show"
			}
		case "visit_confirmed":
			if in.AppointmentID != "" {
				if in.AppointmentID != t.AppointmentID || t.AppointmentStatus != "scheduled" {
					return nil, errors.New("预约状态已变化")
				}
				ev.RelatedEventID = in.AppointmentID
				t.AppointmentStatus = "visited"
			}
		case "manual_order":
			if in.AmountFen < 0 {
				return nil, errors.New("金额不能为负")
			}
			ev.AmountFen = in.AmountFen
		case "order_linked":
			if e = RequireCRMPermission(ctx, "crm:order:read"); e != nil {
				return nil, e
			}
			if e = models.RequirePlanModules(tx.WithContext(ctx), identity.TenantID(ctx), "order"); e != nil {
				return nil, e
			}
			var order models.CrmOrder
			db := acqDB(ctx, tx)
			if !acqManager(ctx) {
				db = db.Where("user_id=?", identity.UserID(ctx))
			}
			if e = db.First(&order, "id=?", in.OrderID).Error; e != nil {
				return nil, errAcquisition
			}
			if t.CustomerID == "" || t.CustomerID != order.CustomerID {
				return nil, errors.New("请先关联该订单的客户")
			}
			if order.Status != "signed" && order.Status != "completed" {
				return nil, errors.New("只能关联有效合同")
			}
			ev.OrderID = order.ID
			ev.AmountFen = int64(math.Round(order.PaidAmount * 100))
		case "reversal":
			var old models.CrmAcquisitionEvent
			if e = acqDB(ctx, tx).First(&old, "id=? AND target_id=? AND kind NOT LIKE 'request:%%'", in.RelatedEventID, t.ID).Error; e != nil {
				return nil, errAcquisition
			}
			if old.Reversed || old.Kind == "permission" || old.Kind == "reversal" || old.Kind == "contact_verified" || old.Kind == "crm_linked" {
				return nil, errors.New("该记录不能冲正")
			}
			if in.Note == "" {
				return nil, errors.New("请填写冲正原因")
			}
			if old.Kind == "appointment_created" || old.Kind == "appointment_rescheduled" || old.Kind == "appointment_cancelled" || old.Kind == "appointment_no_show" {
				return nil, errors.New("预约使用改期、取消操作修正")
			}
			if e = acqDB(ctx, tx).Model(&old).Update("reversed", true).Error; e != nil {
				return nil, e
			}
			if old.Kind == "visit_confirmed" && old.RelatedEventID != "" && t.AppointmentID == old.RelatedEventID && t.AppointmentStatus == "visited" {
				var remaining int64
				if e = acqDB(ctx, tx).Model(&models.CrmAcquisitionEvent{}).Where("target_id=? AND related_event_id=? AND kind='visit_confirmed' AND reversed=false", t.ID, t.AppointmentID).Count(&remaining).Error; e != nil {
					return nil, e
				}
				if remaining == 0 {
					t.AppointmentStatus = "scheduled"
				}
			}
			ev.RelatedEventID = old.ID
		default:
			return nil, errors.New("不支持的效果事件")
		}
		if e = createCRM(tx, &ev); e != nil {
			return nil, e
		}
		if e = saveAcqTarget(ctx, tx, &t); e != nil {
			return nil, e
		}
		return ev, nil
	})
	return
}

func (s *AcquisitionService) ListEvents(ctx context.Context, in q.AcquisitionQuery) (AcquisitionPage, error) {
	if e := requireAcquisition(ctx, false); e != nil {
		return AcquisitionPage{}, e
	}
	cursor, limit, e := acquisitionCursor(ctx, in)
	if e != nil {
		return AcquisitionPage{}, e
	}
	targets := acqVisibleTargets(ctx, models.DB, in)
	db := acqDB(ctx, models.DB).Where("target_id IN (?) AND kind NOT LIKE 'request:%%'", targets.Select("id"))
	if cursor != "" {
		db = db.Where("id<?", cursor)
	}
	for _, bound := range []struct{ value, op string }{{in.From, ">="}, {in.To, "<"}} {
		if bound.value != "" {
			at, e := time.Parse(time.RFC3339, bound.value)
			if e != nil {
				return AcquisitionPage{}, errors.New("时间范围须为带时区的RFC3339")
			}
			db = db.Where("occurred_at "+bound.op+" ?", at)
		}
	}
	rows := []models.CrmAcquisitionEvent{}
	if e = db.Order("id desc").Limit(limit + 1).Find(&rows).Error; e != nil {
		return AcquisitionPage{}, e
	}
	out := AcquisitionPage{HasMore: len(rows) > limit}
	if out.HasMore {
		rows = rows[:limit]
		out.NextCursor = acqNext(ctx, in, rows[len(rows)-1].ID)
	}
	out.Items = rows
	return out, nil
}

func acqVisibleTargets(ctx context.Context, tx *gorm.DB, in q.AcquisitionQuery) *gorm.DB {
	db := acqDB(ctx, tx).Model(&models.CrmAcquisitionTarget{})
	if !acqManager(ctx) {
		db = db.Where("owner_user_id=? OR (owner_user_id IS NULL AND plan_id IN (SELECT id FROM crm_acquisition_plan WHERE tenant_id=? AND creator_user_id=? AND deleted_at IS NULL))", identity.UserID(ctx), identity.TenantID(ctx), identity.UserID(ctx))
	}
	if in.PlanID != "" {
		db = db.Where("plan_id=?", in.PlanID)
	}
	if in.Source != "" {
		db = db.Where("prospect_id IN (SELECT id FROM crm_acquisition_prospect WHERE tenant_id=? AND source=? AND deleted_at IS NULL)", identity.TenantID(ctx), in.Source)
	}
	if in.OwnerUserID != "" {
		db = db.Where("owner_user_id=?", in.OwnerUserID)
	}
	return db
}
