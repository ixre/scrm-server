package services

import (
	"context"
	"core/app/models"
	q "core/app/requests"
	"core/common/identity"
	"errors"
	"gorm.io/gorm"
)

type AcquisitionCRMReference struct {
	TargetID   string                      `json:"target_id"`
	LeadID     string                      `json:"lead_id,omitempty"`
	CustomerID string                      `json:"customer_id,omitempty"`
	Target     models.CrmAcquisitionTarget `json:"target"`
}

func (s *AcquisitionService) LinkCRM(ctx context.Context, in q.AcquisitionCRMRequest) (out AcquisitionCRMReference, err error) {
	err = acquisitionWrite(ctx, in.RequestKey, "link_crm", in, &out, func(tx *gorm.DB) (any, error) {
		t, e := acqTarget(ctx, tx, in.TargetID, true)
		if e != nil {
			return nil, e
		}
		if e = acqVersion(t, in.Version); e != nil {
			return nil, e
		}
		if t.Status == "duplicate" || t.Status == "ignored" || t.OwnerUserID == "" {
			return nil, errors.New("请先领取有效候选")
		}
		if t.CustomerID != "" || (t.LeadID != "" && in.Mode != "link_customer") {
			return nil, errors.New("已关联CRM，请刷新查看")
		}
		var p models.CrmAcquisitionProspect
		if e = acqDB(ctx, tx).First(&p, "id=?", t.ProspectID).Error; e != nil {
			return nil, e
		}
		var c *models.CrmAcquisitionContact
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
			return nil, errors.New("已拒绝联系，不能新增营销跟进")
		}
		switch in.Mode {
		case "create_lead":
			if e = RequireCRMPermission(ctx, "crm:lead:write"); e != nil {
				return nil, e
			}
			lead := models.CrmLead{Title: p.Name, Company: p.Name, Address: p.Address, City: p.City, Source: "acquisition", OwnerUserID: t.OwnerUserID, Remark: "获客候选 " + t.ID + "；业务电话保留在获客主体资料中"}
			if c != nil {
				lead.Name = c.Name
				if c.EndpointType == "personal_phone" {
					lead.Mobile = c.Phone
				}
			}
			created, e := createLeadTx(ctx, tx, identity.UserID(ctx), lead)
			if e != nil {
				return nil, e
			}
			t.LeadID = created.ID
		case "link_lead":
			if e = RequireCRMPermission(ctx, "crm:lead:read"); e != nil {
				return nil, e
			}
			lead, e := lockSalesRecord[models.CrmLead](ctx, tx, in.RecordID, false)
			if e != nil {
				return nil, errAcquisition
			}
			if !lead.Followable() || lead.InPool() {
				return nil, errors.New("请选择正在跟进的线索")
			}
			t.LeadID = lead.ID
		case "link_customer":
			if t.LeadID != "" {
				if e = RequireCRMPermission(ctx, "crm:lead:read"); e != nil {
					return nil, e
				}
				lead, e := lockSalesRecord[models.CrmLead](ctx, tx, t.LeadID, false)
				if e != nil {
					return nil, errAcquisition
				}
				if !lead.IsConverted() || lead.ConvertCustomerID != in.RecordID {
					return nil, errors.New("请选择该线索已转化的客户")
				}
			}
			if e = RequireCRMPermission(ctx, "crm:customer:read"); e != nil {
				return nil, e
			}
			if e = models.RequirePlanModules(tx.WithContext(ctx), identity.TenantID(ctx), "customer"); e != nil {
				return nil, e
			}
			customer, e := activeSalesCustomer(ctx, tx, in.RecordID)
			if e != nil {
				return nil, errAcquisition
			}
			t.CustomerID = customer.ID
		default:
			return nil, errors.New("CRM关联方式无效")
		}
		t.Status = "linked"
		if e = saveAcqTarget(ctx, tx, &t); e != nil {
			return nil, e
		}
		if _, e = acquisitionEvent(ctx, tx, t, "crm_linked", map[string]string{"lead_id": t.LeadID, "customer_id": t.CustomerID}); e != nil {
			return nil, e
		}
		return AcquisitionCRMReference{TargetID: t.ID, LeadID: t.LeadID, CustomerID: t.CustomerID, Target: t}, nil
	})
	return
}
