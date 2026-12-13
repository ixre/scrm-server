package services

import (
	"context"
	"core/app/models"
	"core/common/id_generator"
	"core/common/identity"
	"encoding/json"
	"errors"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
	"slices"
	"strings"
	"time"
)

type MobileCustomer struct {
	ID      string              `json:"id"`
	Company string              `json:"company_name"`
	Mobile  string              `json:"phone"`
	Profile models.SalesProfile `json:"profile"`
	Kind    string              `json:"pool_kind"`
	Stage   int                 `json:"stage"`
	Fields  map[string]string   `json:"custom_fields"`
}
type MobileImport struct {
	CSV  string           `json:"csv"`
	Rows []MobileCustomer `json:"rows"`
}

func maskPoolContact(c *models.CrmCustomer) {
	c.Mobile = ""
	c.Email = ""
	c.Profile.Wechat = ""
	c.Profile.KPPhone = ""
	c.Profile.KPWechat = ""
	c.ExtCustomerID = ""
	c.Remark = ""
}

func (r *MobileCustomer) normalize() {
	r.Company = strings.TrimSpace(r.Company)
	r.Mobile = strings.TrimSpace(r.Mobile)
	r.Profile.Wechat = strings.TrimSpace(r.Profile.Wechat)
	r.Profile.Shop = strings.TrimSpace(r.Profile.Shop)
	r.Profile.Brand = strings.TrimSpace(r.Profile.Brand)
}

func duplicates(tx *gorm.DB, tenant string, r MobileCustomer) ([]models.CrmCustomer, error) {
	r.normalize()
	q := tx.Model(&models.CrmCustomer{}).Where("tenant_id=?", tenant)
	if r.ID != "" {
		q = q.Where("id<>?", r.ID)
	}
	cond := tx.Session(&gorm.Session{NewDB: true}).Where("FALSE")
	if r.Mobile != "" {
		cond = cond.Or("trim(mobile)=?", r.Mobile)
	}
	if r.Profile.Wechat != "" {
		cond = cond.Or("profile->>'wechat'=?", r.Profile.Wechat)
	}
	if r.Company != "" {
		cond = cond.Or("trim(company)=? AND coalesce(profile->>'shop_name','')=? AND coalesce(profile->>'brand_name','')=?", r.Company, r.Profile.Shop, r.Profile.Brand)
	}
	var rows []models.CrmCustomer
	err := q.Where(cond).Select("id,company,owner_user_id,pool_status,pool_kind,stage").Limit(20).Find(&rows).Error
	return rows, err
}

func CheckMobile(ctx context.Context, r MobileCustomer) ([]models.CrmCustomer, error) {
	a, _, err := customerActor(ctx, models.DB)
	if err != nil {
		return nil, err
	}
	return duplicates(models.DB.WithContext(ctx), a.TenantID, r)
}

func validateProfile(tx *gorm.DB, tenant string, r MobileCustomer) error {
	if r.Company == "" || strings.TrimSpace(r.Profile.HireAddress) == "" {
		return errors.New("公司名称、招聘地址必填")
	}
	for _, p := range []*models.SalesPoint{r.Profile.RegPoint, r.Profile.HirePoint} {
		if p != nil && (p.Lat > 90 || p.Lat < -90 || p.Lng > 180 || p.Lng < -180) {
			return errors.New("地址坐标无效")
		}
	}
	var defs []models.CrmFieldDef
	if err := tx.Where("tenant_id=? AND entity_type='customer' AND status='active'", tenant).Find(&defs).Error; err != nil {
		return err
	}
	known := map[string]bool{}
	for _, d := range defs {
		known[d.FieldKey] = true
		v := strings.TrimSpace(r.Fields[d.FieldKey])
		if v == "" {
			if d.IsRequired {
				return errors.New(d.FieldLabel + "必填")
			}
			continue
		}
		if d.FieldType == "select" && !slices.Contains(d.Options, v) {
			return errors.New("单选值无效")
		}
		if d.FieldType == "multiselect" {
			var vs []string
			if json.Unmarshal([]byte(v), &vs) != nil || len(vs) == 0 {
				return errors.New("多选值无效")
			}
			for _, x := range vs {
				if !slices.Contains(d.Options, x) {
					return errors.New("多选项无效")
				}
			}
		}
	}
	for k := range r.Fields {
		if !known[k] {
			return errors.New("未知扩展字段")
		}
	}
	return nil
}

func saveMobile(ctx context.Context, r MobileCustomer, importing bool) (models.CrmCustomer, error) {
	var c models.CrmCustomer
	r.normalize()
	if r.Profile.CustomerType == "" {
		r.Profile.CustomerType = "货架电商为主"
	}
	if r.Profile.Demand == "" {
		r.Profile.Demand = "图片为主"
	}
	err := models.DB.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		a, _, err := customerActor(ctx, tx)
		if err != nil {
			return err
		}
		if err = validateProfile(tx, a.TenantID, r); err != nil {
			return err
		}
		// Serialize duplicate check and persistence across employees and import jobs.
		if err = tx.Exec("SELECT pg_advisory_xact_lock(hashtextextended(?,0))", "mobile-customer:"+a.TenantID).Error; err != nil {
			return err
		}
		if _, err = lockTenantUser(ctx, tx, a.ID); err != nil {
			return err
		}
		if importing {
			r.ID = ""
		}
		if r.ID != "" {
			if err = tx.Clauses(clause.Locking{Strength: "UPDATE"}).Where("tenant_id=? AND id=? AND owner_user_id=? AND pool_kind IN ('private','protected') AND reassign_status=0", a.TenantID, r.ID, a.ID).First(&c).Error; err != nil {
				return ErrCustomerAccess
			}
		}
		dup, err := duplicates(tx, a.TenantID, r)
		if err != nil {
			return err
		}
		if len(dup) > 0 {
			return errors.New("已有重复客户")
		}
		now := time.Now()
		action := "edit"
		c.Company = r.Company
		c.Name = r.Company
		c.Mobile = r.Mobile
		c.Profile = r.Profile
		c.Address = r.Profile.HireAddress
		if r.ID == "" {
			action = "create"
			if r.Stage == 0 {
				r.Stage = 1
			}
			if r.Stage < 1 || r.Stage > 7 {
				return errors.New("阶段无效")
			}
			c.ID = id_generator.StringID()
			c.TenantID = a.TenantID
			c.Stage = r.Stage
			c.LastFollowAt = &now
			if importing {
				action = "import"
				c.Source = "import"
				c.PoolStatus = 1
				c.PoolAt = &now
				c.PoolKind = models.PoolSea
			} else {
				if r.Kind != models.PoolPrivate && r.Kind != models.PoolProtected {
					return errors.New("请选择私海或保护库")
				}
				c.OwnerUserID = a.ID
				c.PoolKind = r.Kind
				c.Source = "manual"
			}
			if err = createCRM(tx, &c); err != nil {
				return err
			}
			if !importing {
				if err = checkCapacity(tx, a.TenantID, a.ID); err != nil {
					return err
				}
			}
		} else if err = tx.Model(&c).Select("Company", "Name", "Mobile", "Profile", "Address").Updates(&c).Error; err != nil {
			return err
		}
		if len(r.Fields) > 0 {
			if err = persistFieldValues(ctx, tx, "customer", c.ID, r.Fields); err != nil {
				return err
			}
		}
		return poolLog(tx, a.TenantID, c, action, a, "", "客户资料")
	})
	if err != nil {
		return models.CrmCustomer{}, err
	}
	return c, nil
}

func SaveMobile(ctx context.Context, r MobileCustomer) (models.CrmCustomer, error) {
	return saveMobile(ctx, r, false)
}

func ImportMobile(ctx context.Context, r MobileImport) ([]string, error) {
	if r.CSV != "" {
		if len(r.Rows) > 0 {
			return nil, errors.New("请只提供 rows 或 csv")
		}
		rows, err := parseMobileCSV(r.CSV)
		if err != nil {
			return nil, err
		}
		r.Rows = rows
	}
	if len(r.Rows) == 0 || len(r.Rows) > 500 {
		return nil, errors.New("每批导入 1 至 500 条")
	}
	result := make([]string, len(r.Rows))
	for i, row := range r.Rows {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if _, err := saveMobile(ctx, row, true); err != nil {
			result[i] = err.Error()
		}
	}
	return result, nil
}

func requirePoolAdmin(ctx context.Context, tx *gorm.DB) error {
	a, manager, err := customerActor(ctx, tx)
	if err == nil && !manager {
		return ErrCustomerAccess
	}
	if err != nil {
		return err
	}
	var role models.CrmRole
	if tx.WithContext(ctx).Where("tenant_id=? AND id=? AND code='admin'", a.TenantID, a.RoleID).First(&role).Error != nil {
		return ErrCustomerAccess
	}
	return nil
}

func ExportMobile(ctx context.Context, _ struct{}) ([]models.CrmCustomer, error) {
	if err := requirePoolAdmin(ctx, models.DB); err != nil {
		return nil, err
	}
	var rows []models.CrmCustomer
	err := models.DB.WithContext(ctx).Where("tenant_id=?", identity.TenantID(ctx)).Order("id").Find(&rows).Error
	return rows, err
}
