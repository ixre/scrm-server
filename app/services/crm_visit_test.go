package services

import (
	"core/app/models"
	"testing"
)

func TestMobileVisit(t *testing.T) {
	db := regressionDB(t)
	ctx := testIdentity("1", "10")
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_kind='protected' WHERE id=100").Error)
	v := VisitInput{RequestID: "abc", Kind: "visit", Content: "拜访", Stage: 5, Point: &models.SalesPoint{Lat: 30, Lng: 120}}
	if _, err := RecordVisit(ctx, v); err == nil {
		t.Fatal("missing customer")
	}
	v.CustomerID = "100"
	id, err := RecordVisit(ctx, v)
	requireNoError(t, err)
	id2, err := RecordVisit(ctx, v)
	requireNoError(t, err)
	if id != id2 {
		t.Fatal("duplicate")
	}
	var n int64
	requireNoError(t, db.Model(&models.CrmFollowup{}).Where("stage_after=5").Count(&n).Error)
	if n != 1 {
		t.Fatal(n)
	}
	v.Kind = "cold"
	v.RequestID = "def"
	v.CustomerID = ""
	v.Stage = 0
	_, err = RecordVisit(ctx, v)
	requireNoError(t, err)
	v.Point.Lat = 91
	if _, err = RecordVisit(ctx, v); err == nil {
		t.Fatal("bad point")
	}
}

func TestMobileVisitLegacyGuards(t *testing.T) {
	db := regressionDB(t)
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_kind='protected' WHERE id=100").Error)
	ctx := testIdentity("1", "10")
	id, err := RecordVisit(ctx, VisitInput{Kind: "visit", CustomerID: "100", Stage: 5, Point: &models.SalesPoint{Lat: 30, Lng: 120}, Content: "现场", RequestID: "ok"})
	requireNoError(t, err)
	var f models.CrmFollowup
	requireNoError(t, db.Where("customer_id=100").First(&f).Error)
	if n, _ := NewCrmFollowup().Delete(ctx, []string{f.ID}); n != 0 {
		t.Error("stage history deleted")
	}
	requireNoError(t, MovePool(testIdentity("1", "12"), PoolMove{Action: "transfer", IDs: []string{"100"}, Target: "11"}))
	visits, err := NewCrmSigninService().ListByCustomer(testIdentity("1", "11"), "100")
	requireNoError(t, err)
	if len(visits) > 0 {
		t.Error("former owner location leaked")
	}
	if n, _ := NewCrmSigninService().Delete(ctx, "10", []string{id}); n != 0 {
		t.Error("visit deleted")
	}
}
