package services

import (
	"context"
	"core/app/models"
	q "core/app/requests"
	"core/common/identity"
	"errors"
	"gorm.io/gorm"
	"strings"
	"time"
	"unicode"
)

type ContactDecision struct {
	Allowed bool   `json:"allowed"`
	Status  string `json:"status"`
	Reason  string `json:"reason"`
}

func endpointKey(s string) string {
	s = strings.Map(func(r rune) rune {
		if r >= '０' && r <= '９' {
			r = r - '０' + '0'
		}
		if unicode.IsSpace(r) || r == '-' || r == '(' || r == ')' {
			return -1
		}
		return unicode.ToLower(r)
	}, s)
	international := false
	for _, prefix := range []string{"+86", "0086"} {
		if strings.HasPrefix(s, prefix) {
			s = strings.TrimPrefix(s, prefix)
			international = true
			break
		}
	}
	if international && len(s) >= 10 && !strings.HasPrefix(s, "0") && !strings.HasPrefix(s, "1") {
		s = "0" + s
	}
	return acquisitionHash(s)
}
func acqEndpoint(t models.CrmAcquisitionTarget, p models.CrmAcquisitionProspect, c *models.CrmAcquisitionContact) string {
	if c != nil && c.Phone != "" {
		return c.Phone
	}
	if len(p.Endpoints) > 0 {
		return p.Endpoints[0].Value
	}
	return ""
}
func acqCanContact(ctx context.Context, tx *gorm.DB, t models.CrmAcquisitionTarget, endpoint, channel string) (ContactDecision, error) {
	out := ContactDecision{Status: "unknown", Reason: "尚未核实联系条件"}
	if endpoint == "" {
		return out, nil
	}
	var event models.CrmAcquisitionEvent
	db := acqDB(ctx, tx).Where("kind='permission' AND (endpoint_key=? OR (contact_id=? AND permission_status='refused')) AND (channel=? OR channel='all') AND (purpose=? OR purpose='all')", endpointKey(endpoint), nullableID(t.ContactID), channel, t.Purpose)
	err := db.Order("id desc").First(&event).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return out, nil
	}
	if err != nil {
		return out, err
	}
	if event.PermissionStatus == "refused" {
		return ContactDecision{Status: "refused", Reason: "已明确拒绝联系"}, nil
	}
	if event.PermissionStatus == "allowed" {
		return ContactDecision{Allowed: true, Status: "allowed", Reason: "已记录联系依据"}, nil
	}
	return out, nil
}
func (s *AcquisitionService) CanContact(ctx context.Context, targetID, endpoint, channel string) (ContactDecision, error) {
	if err := requireAcquisition(ctx, false); err != nil {
		return ContactDecision{}, err
	}
	t, err := acqTarget(ctx, models.DB, targetID, false)
	if err != nil {
		return ContactDecision{}, err
	}
	return acqCanContact(ctx, models.DB, t, endpoint, channel)
}

type AcquisitionContactResult struct {
	ContactID string                      `json:"contact_id"`
	Role      string                      `json:"role"`
	Target    models.CrmAcquisitionTarget `json:"target"`
}

func (s *AcquisitionService) VerifyContact(ctx context.Context, in q.AcquisitionContactRequest) (out AcquisitionContactResult, err error) {
	err = acquisitionWrite(ctx, in.RequestKey, "verify_contact", in, &out, func(tx *gorm.DB) (any, error) {
		t, e := acqTarget(ctx, tx, in.TargetID, true)
		if e != nil {
			return nil, e
		}
		if e = acqVersion(t, in.Version); e != nil {
			return nil, e
		}
		if in.Role != "unknown" && in.Role != "operator" && in.Role != "employee" && in.Role != "other" {
			return nil, errors.New("联系人角色无效")
		}
		if strings.TrimSpace(in.Basis) == "" || len(in.Basis) > 512 || len(in.Name) > 128 || len(in.Phone) > 64 {
			return nil, errors.New("请填写核实依据，且信息不能过长")
		}
		if in.EndpointType != "personal_phone" && in.EndpointType != "business_phone" && in.EndpointType != "unknown" {
			return nil, errors.New("联系方式类型无效")
		}
		var c models.CrmAcquisitionContact
		if in.ContactID != "" {
			var other models.CrmAcquisitionTarget
			if err := acqVisibleTargets(ctx, tx, q.AcquisitionQuery{}).Where("contact_id=?", in.ContactID).First(&other).Error; err != nil && !acqManager(ctx) {
				return nil, errAcquisition
			}
			if e = acqDB(ctx, tx).Where("id=?", in.ContactID).First(&c).Error; e != nil {
				return nil, errAcquisition
			}
		} else {
			if strings.TrimSpace(in.Name) == "" && strings.TrimSpace(in.Phone) == "" {
				return nil, errors.New("至少核实姓名或个人联系信息；完全未知时保留业务入口即可")
			}
			c = models.CrmAcquisitionContact{AcquisitionBase: acquisitionBase(ctx), CreatorUserID: identity.UserID(ctx), Name: strings.TrimSpace(in.Name), Phone: strings.TrimSpace(in.Phone), EndpointType: in.EndpointType, VerifiedAt: time.Now(), Basis: in.Basis}
			if e = createCRM(tx, &c); e != nil {
				return nil, e
			}
		}
		var prior models.CrmAcquisitionTarget
		e = acqDB(ctx, tx).Where("contact_id=? AND purpose=? AND id<>? AND status NOT IN ('ignored','duplicate')", c.ID, t.Purpose, t.ID).First(&prior).Error
		if e == nil {
			if _, err := acqTarget(ctx, tx, prior.ID, false); err != nil {
				return nil, errors.New("该联系人已有跟进，请联系管理员核实")
			}
			t.Status = "duplicate"
			t.CanonicalTargetID = prior.ID
		} else if !errors.Is(e, gorm.ErrRecordNotFound) {
			return nil, e
		}
		if t.ContactID != "" && t.ContactID != c.ID {
			var outcomes int64
			if e = acqDB(ctx, tx).Model(&models.CrmAcquisitionEvent{}).Where("target_id=? AND kind IN ('contacted','need_confirmed','visit_confirmed','manual_order','order_linked')", t.ID).Count(&outcomes).Error; e != nil {
				return nil, e
			}
			if t.LeadID != "" || t.CustomerID != "" || t.AppointmentID != "" || outcomes > 0 {
				return nil, errors.New("该联系人已有CRM、预约或跟进记录，不能直接换人；请为另一联系人建立独立跟进计划")
			}
		}
		t.ContactID = c.ID
		link := models.CrmAcquisitionContactLink{AcquisitionBase: acquisitionBase(ctx), ProspectID: t.ProspectID, ContactID: c.ID, Role: in.Role, VerifiedAt: time.Now()}
		var old models.CrmAcquisitionContactLink
		e = acqDB(ctx, tx).Where("prospect_id=? AND contact_id=?", t.ProspectID, c.ID).First(&old).Error
		if errors.Is(e, gorm.ErrRecordNotFound) {
			e = createCRM(tx, &link)
		} else if e == nil {
			e = acqDB(ctx, tx).Model(&old).Updates(map[string]any{"role": in.Role, "verified_at": time.Now(), "version": old.Version + 1}).Error
		}
		if e != nil {
			return nil, e
		}
		if e = saveAcqTarget(ctx, tx, &t); e != nil {
			return nil, e
		}
		if _, e = acquisitionEvent(ctx, tx, t, "contact_verified", map[string]any{"contact_id": c.ID, "role": in.Role, "basis": in.Basis}); e != nil {
			return nil, e
		}
		return AcquisitionContactResult{ContactID: c.ID, Role: in.Role, Target: t}, nil
	})
	return
}
func (s *AcquisitionService) RecordPermission(ctx context.Context, in q.AcquisitionPermissionRequest) (out models.CrmAcquisitionEvent, err error) {
	err = acquisitionWrite(ctx, in.RequestKey, "permission", in, &out, func(tx *gorm.DB) (any, error) {
		t, e := acqTarget(ctx, tx, in.TargetID, true)
		if e != nil {
			return nil, e
		}
		if e = acqVersion(t, in.Version); e != nil {
			return nil, e
		}
		if in.Endpoint == "" || len(in.Endpoint) > 128 || strings.TrimSpace(in.Basis) == "" || len(in.Basis) > 512 || (in.Status != "allowed" && in.Status != "refused") || (in.Channel != "phone" && in.Channel != "email" && in.Channel != "other" && in.Channel != "all") || (in.Purpose != "all" && !acquisitionPurpose(in.Purpose)) {
			return nil, errors.New("请填写有效渠道、用途、意愿及依据")
		}
		var prospect models.CrmAcquisitionProspect
		if e = acqDB(ctx, tx).First(&prospect, "id=?", t.ProspectID).Error; e != nil {
			return nil, e
		}
		matched := false
		for _, ep := range prospect.Endpoints {
			if endpointKey(ep.Value) == endpointKey(in.Endpoint) {
				matched = true
			}
		}
		if t.ContactID != "" {
			var contact models.CrmAcquisitionContact
			if e = acqDB(ctx, tx).First(&contact, "id=?", t.ContactID).Error; e != nil {
				return nil, e
			}
			matched = matched || endpointKey(contact.Phone) == endpointKey(in.Endpoint)
		}
		if !matched {
			return nil, errors.New("联系方式不属于当前候选")
		}
		event, e := acquisitionEvent(ctx, tx, t, "permission", map[string]string{"basis": in.Basis})
		if e != nil {
			return nil, e
		}
		event.EndpointKey = endpointKey(in.Endpoint)
		event.Channel = in.Channel
		event.Purpose = in.Purpose
		event.PermissionStatus = in.Status
		if e = acqDB(ctx, tx).Model(&event).Updates(map[string]any{"endpoint_key": event.EndpointKey, "channel": event.Channel, "purpose": event.Purpose, "permission_status": event.PermissionStatus}).Error; e != nil {
			return nil, e
		}
		if e = saveAcqTarget(ctx, tx, &t); e != nil {
			return nil, e
		}
		return event, nil
	})
	return
}
