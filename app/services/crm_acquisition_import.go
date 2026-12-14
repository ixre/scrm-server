package services

import (
	"context"
	"core/app/models"
	q "core/app/requests"
	"encoding/json"
	"errors"
	"fmt"
	"gorm.io/gorm"
	"strings"
	"time"
)

type AcquisitionImportRowResult struct {
	RowNumber int    `json:"row_number"`
	Status    string `json:"status"`
	TargetID  string `json:"target_id,omitempty"`
	Message   string `json:"message,omitempty"`
}
type AcquisitionImportResult struct {
	Rows []AcquisitionImportRowResult `json:"rows"`
}

func (s *AcquisitionService) ImportRows(ctx context.Context, in q.AcquisitionImportRequest) (out AcquisitionImportResult, err error) {
	raw, _ := json.Marshal(in)
	if len(in.Rows) == 0 || len(in.Rows) > 200 || len(raw) > 1<<20 {
		return out, errors.New("每批1至200行，且不超过1 MiB")
	}
	err = acquisitionWrite(ctx, in.RequestKey, "import", in, &out, func(tx *gorm.DB) (any, error) {
		return acquisitionImportTx(ctx, tx, in, "import", nil, "")
	})
	return
}

func acquisitionImportTx(ctx context.Context, tx *gorm.DB, in q.AcquisitionImportRequest, source string, evidence map[string][]models.AcquisitionEvidence, jobID string) (any, error) {
	p, e := acqPlan(ctx, tx, in.PlanID, true)
	if e != nil {
		return nil, e
	}
	result := AcquisitionImportResult{Rows: []AcquisitionImportRowResult{}}
	for i, row := range in.Rows {
		r := AcquisitionImportRowResult{RowNumber: i + 1}
		row.Name = strings.TrimSpace(row.Name)
		row.Address = strings.TrimSpace(row.Address)
		row.Phone = strings.TrimSpace(row.Phone)
		if row.Name == "" || (row.Address == "" && row.SourceID == "") || len(row.Name) > 255 || len(row.Address) > 512 || len(row.Phone) > 64 || len(row.SourceID) > 128 {
			r.Status = "failed"
			r.Message = "请提供名称和地址或稳定来源ID"
			result.Rows = append(result.Rows, r)
			continue
		}
		if row.EntityKind == "" {
			row.EntityKind = "store"
		}
		if row.EntityKind != "company" && row.EntityKind != "store" && row.EntityKind != "sole_trader" && row.EntityKind != "studio" {
			r.Status = "failed"
			r.Message = "经营主体类型无效"
			result.Rows = append(result.Rows, r)
			continue
		}
		sourceID := row.SourceID
		if sourceID == "" {
			sourceID = acquisitionHash([]string{strings.TrimSpace(p.City), row.EntityKind, strings.ToLower(strings.Join(strings.Fields(row.Name), "")), strings.ToLower(strings.Join(strings.Fields(row.Address), ""))})
		}
		var subject models.CrmAcquisitionProspect
		dbErr := acqDB(ctx, tx).Where("source=? AND source_id=?", source, sourceID).First(&subject).Error
		r.Status = "reused"
		if errors.Is(dbErr, gorm.ErrRecordNotFound) {
			count, reserved, e := acquisitionQuotaUsage(ctx, tx, jobID)
			if e != nil {
				return nil, e
			}
			if count+reserved >= 100 {
				r.Status = "failed"
				r.Message = "quota_exceeded"
				result.Rows = append(result.Rows, r)
				continue
			}
			// A hint is about public entity facts only; never disclose another target/contact/owner ID.
			var similar int64
			normalizedName := strings.Join(strings.Fields(row.Name), "")
			normalizedAddress := strings.Join(strings.Fields(row.Address), "")
			if normalizedAddress != "" && len([]rune(normalizedName)) >= 2 {
				if e = acqDB(ctx, tx).Model(&models.CrmAcquisitionProspect{}).Where("city=? AND regexp_replace(address,'[[:space:]]','','g')=? AND (regexp_replace(name,'[[:space:]]','','g') ILIKE ? OR ? ILIKE '%'||regexp_replace(name,'[[:space:]]','','g')||'%')", p.City, normalizedAddress, "%"+normalizedName+"%", normalizedName).Count(&similar).Error; e != nil {
					return nil, e
				}
			}
			subject = models.CrmAcquisitionProspect{AcquisitionBase: acquisitionBase(ctx), Source: source, SourceID: sourceID, EntityKind: row.EntityKind, Name: row.Name, Address: row.Address, City: p.City, Category: p.Category, OperatingStatus: "unknown", Endpoints: []models.AcquisitionEndpoint{}, Evidence: []models.AcquisitionEvidence{{ID: "import:" + in.RequestKey + ":" + fmt.Sprint(i+1), Source: "import", Text: "导入名单第" + fmt.Sprint(i+1) + "行", CapturedAt: time.Now()}}}
			if ev, ok := evidence[sourceID]; ok {
				subject.Evidence = ev
			}
			if row.Phone != "" {
				subject.Endpoints = append(subject.Endpoints, models.AcquisitionEndpoint{Type: "business_phone", Value: row.Phone, Validity: "unknown", Source: "import"})
			}
			if e = createCRM(tx, &subject); e != nil {
				return nil, e
			}
			r.Status = "created"
			if similar > 0 {
				r.Status = "conflict"
				r.Message = "存在名称和地址近似的经营主体，请人工核实；未合并联系人"
			}
		} else if dbErr != nil {
			return nil, dbErr
		}
		var t models.CrmAcquisitionTarget
		e = acqDB(ctx, tx).Where("plan_id=? AND prospect_id=?", p.ID, subject.ID).First(&t).Error
		if errors.Is(e, gorm.ErrRecordNotFound) {
			t = models.CrmAcquisitionTarget{AcquisitionBase: acquisitionBase(ctx), PlanID: p.ID, ProspectID: subject.ID, Purpose: p.Purpose, Status: "pending"}
			if e = createCRM(tx, &t); e != nil {
				return nil, e
			}
		} else if e != nil {
			return nil, e
		}
		r.TargetID = t.ID
		result.Rows = append(result.Rows, r)
	}
	return result, nil
}
