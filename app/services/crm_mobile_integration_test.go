package services

import (
	"core/app/models"
	"core/internal/testschema"
	"core/migrations"
	"io/fs"
	"testing"
	"time"
)

func TestMobileUpgrade(t *testing.T) {
	db := regressionDB(t)
	for _, name := range []string{"0035_customer_pool_kind", "0036_pool_stage", "0037_customer_profile", "0038_customer_visit", "0039_visit_discussion", "0040_deal_target", "0042_mobile_staff"} {
		var files fs.FS = testschema.Files
		if name == "0042_mobile_staff" {
			files = migrations.Files
		}
		sql, err := fs.ReadFile(files, name+".sql")
		requireNoError(t, err)
		for i := 0; i < 2; i++ {
			requireNoError(t, db.Exec(string(sql)).Error)
		}
	}
	admin, ctx := testIdentity("1", "12"), testIdentity("1", "10")
	requireNoError(t, db.AutoMigrate(&models.CrmFieldDef{}, &models.CrmFieldValue{}))
	p := &models.SalesPoint{Lat: 30, Lng: 120}
	r := MobileCustomer{Kind: "protected", Company: "公司", Profile: models.SalesProfile{HireAddress: "地址", HirePoint: p}}
	c, err := SaveMobile(ctx, r)
	requireNoError(t, err)
	r.ID = c.ID
	r.Profile.Boss = "编辑"
	_, err = SaveMobile(ctx, r)
	requireNoError(t, err)
	rows, err := Nearby(ctx, NearbyRequest{Point: p, Radius: 100})
	requireNoError(t, err)
	if len(rows) != 1 || rows[0].Profile.Boss != "编辑" {
		t.Fatal(rows)
	}
	requireNoError(t, SetStageDays(admin, StageSettings{Days: []int{3, 4, 5, 6, 0, 7, 0}}))
	requireNoError(t, db.Model(&c).Update("last_follow_at", time.Now().AddDate(0, 0, -1)).Error)
	due, err := PoolReminders(ctx)
	requireNoError(t, err)
	if len(due) != 1 {
		t.Fatal(due)
	}
	if _, _, err = NewCrmCustomer().Export(ctx, ""); err == nil {
		t.Fatal("non-admin exported")
	}
}
func TestMobileVisitRollback(t *testing.T) {
	db := regressionDB(t)
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_kind='protected' WHERE id=100").Error)
	requireNoError(t, db.Exec("ALTER TABLE crm_signin ADD CONSTRAINT fail_signin CHECK (visit_kind <> 'visit')").Error)
	_, err := RecordVisit(testIdentity("1", "10"), VisitInput{Kind: "visit", CustomerID: "100", Stage: 5, Point: &models.SalesPoint{Lat: 30, Lng: 120}, Content: "现场", RequestID: "fail"})
	if err == nil {
		t.Fatal("accepted failed signin")
	}
	var c models.CrmCustomer
	requireNoError(t, db.First(&c, 100).Error)
	if c.Stage != 1 || c.LastFollowAt != nil {
		t.Fatal("stage committed")
	}
	for _, m := range []any{&models.CrmFollowup{}, &models.CrmPoolLog{}, &models.CrmVisitReceipt{}} {
		var n int64
		requireNoError(t, db.Model(m).Count(&n).Error)
		if n != 0 {
			t.Fatal("partial write")
		}
	}
}
