package services

import (
	"core/app/models"
	"testing"
)

func TestMobileImport(t *testing.T) {
	db := regressionDB(t)
	requireNoError(t, db.AutoMigrate(&models.CrmFieldDef{}, &models.CrmFieldValue{}))
	ctx := testIdentity("1", "10")
	row := MobileCustomer{Company: "甲", Mobile: "123", Profile: models.SalesProfile{HireAddress: "杭州", Wechat: "xx"}}
	b := row
	b.Mobile = ""
	b.Company = "乙"
	c := row
	c.Mobile = ""
	c.Profile.Wechat = ""
	result, err := ImportMobile(ctx, MobileImport{Rows: []MobileCustomer{row, b, c, {}}})
	requireNoError(t, err)
	if len(result) != 4 || result[0] != "" || result[1] == "" || result[2] == "" || result[3] == "" {
		t.Fatal(result)
	}
	rows, n, err := NewCrmPool().ListPool(ctx, "甲", nil)
	requireNoError(t, err)
	if n != 1 || rows[0].Mobile != "" || rows[0].Profile.Wechat != "" {
		t.Fatal("contact leak", rows)
	}
	if _, err = ExportMobile(ctx, struct{}{}); err == nil {
		t.Fatal("export by sales")
	}
}

func TestMobileImportFields(t *testing.T) {
	db := regressionDB(t)
	requireNoError(t, db.AutoMigrate(&models.CrmFieldDef{}, &models.CrmFieldValue{}))
	mustCreate(t, db, &models.CrmFieldDef{Model: models.Model{ID: "333"}, TenantID: "1", FieldKey: "ext", EntityType: "customer", FieldType: "text", IsRequired: true})
	row := MobileCustomer{Company: "公司", Profile: models.SalesProfile{HireAddress: "地址"}}
	complete := row
	complete.Fields = map[string]string{"ext": "value"}
	results, err := ImportMobile(testIdentity("1", "10"), MobileImport{Rows: []MobileCustomer{row, complete}})
	requireNoError(t, err)
	if results[0] == "" || results[1] != "" {
		t.Fatal(results)
	}
}

func TestMobileCSV(t *testing.T) {
	db := regressionDB(t)
	requireNoError(t, db.AutoMigrate(&models.CrmFieldDef{}))
	csv := "\ufeff公司名*,店铺名,品牌名,老板姓名,电话号码,微信号,KP名字,KP电话,KP微信号,跟进阶段,客户类型,客户需求,注册地址,招聘地址*\r\n\"甲,乙\",店,牌,老板,0123,微信,联系人,456,账号,已经成交,直播电商为主,视频为主,杭州,上海\r\n"
	results, err := ImportMobile(testIdentity("1", "10"), MobileImport{CSV: csv})
	requireNoError(t, err)
	if len(results) != 1 || results[0] != "" {
		t.Fatal(results)
	}
	var c models.CrmCustomer
	requireNoError(t, db.Where("company=?", "甲,乙").First(&c).Error)
	if c.Stage != 5 || c.Profile.KPWechat != "账号" || c.Mobile != "0123" || c.PoolKind != models.PoolSea {
		t.Fatal(c)
	}
}

func TestMobileConcurrentDedup(t *testing.T) {
	db := regressionDB(t)
	requireNoError(t, db.AutoMigrate(&models.CrmFieldDef{}))
	results := make(chan error, 2)
	for _, u := range []string{"10", "11"} {
		go func(user string) {
			_, err := SaveMobile(testIdentity("1", user), MobileCustomer{Company: user, Kind: "private", Mobile: "1234", Profile: models.SalesProfile{HireAddress: "地址"}})
			results <- err
		}(u)
	}
	a, b := <-results, <-results
	if (a == nil) == (b == nil) {
		t.Fatal(a, b)
	}
	var n int64
	requireNoError(t, db.Model(&models.CrmCustomer{}).Where("mobile='1234'").Count(&n).Error)
	if n != 1 {
		t.Fatal(n)
	}
}
