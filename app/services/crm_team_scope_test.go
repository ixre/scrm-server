package services

import (
	"core/app/models"
	"testing"
)

func TestMobileTeam(t *testing.T) {
	regressionDB(t)
	admin, boss, sales := testIdentity("1", "12"), testIdentity("1", "11"), testIdentity("1", "10")
	v := VisitInput{Kind: "cold", Content: "陌拜", RequestID: "test", Point: &models.SalesPoint{Lat: 30, Lng: 120}}
	id, err := RecordVisit(sales, v)
	requireNoError(t, err)
	r := Discussion{Kind: "signin", ID: id, Content: "情况如何"}
	if err = CommentVisit(boss, r); err == nil {
		t.Fatal("peer access")
	}
	parent := "11"
	requireNoError(t, SetPoolMember(admin, models.CrmPoolMember{UserID: parent, Level: 2}))
	requireNoError(t, SetPoolMember(admin, models.CrmPoolMember{UserID: "10", Level: 1, ParentID: &parent}))
	requireNoError(t, CommentVisit(boss, r))
	unread, err := UnreadComments(sales, struct{}{})
	requireNoError(t, err)
	if len(unread) != 1 {
		t.Fatal(unread)
	}
	comments, err := ReadDiscussion(sales, r)
	requireNoError(t, err)
	if len(comments) != 1 || comments[0].ReadAt != nil {
		t.Fatal(comments)
	}
	comments, err = ReadDiscussion(sales, r)
	requireNoError(t, err)
	if comments[0].ReadAt == nil {
		t.Fatal("still unread")
	}
	if _, err = ReadDiscussion(testIdentity("2", "20"), r); err == nil {
		t.Fatal("foreign access")
	}
	if err = SetPoolMember(admin, models.CrmPoolMember{UserID: parent, Level: 1}); err == nil {
		t.Fatal("invalid rank")
	}
}

func TestMobileHandover(t *testing.T) {
	db := regressionDB(t)
	seedRecycleBatch(t, db, 1)
	admin := testIdentity("1", "12")
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_kind='protected' WHERE id IN (100,1000)").Error)
	disabled := 2
	if err := (UserService{}).Update(admin, "10", UserUpdateReq{Status: &disabled}); err == nil {
		t.Fatal("disabled without handover")
	}
	requireNoError(t, MovePool(testIdentity("1", "10"), PoolMove{Action: "stage", Stage: 5, IDs: []string{"100", "1000"}}))
	requireNoError(t, MovePool(admin, PoolMove{Action: "handover", From: "10", Target: "11"}))
	var n int64
	requireNoError(t, db.Model(&models.CrmCustomer{}).Where("stage=5 AND owner_user_id=11").Count(&n).Error)
	if n != 2 {
		t.Fatal(n)
	}
	requireNoError(t, (UserService{}).Update(admin, "10", UserUpdateReq{Status: &disabled}))
}

func TestMobileIndirectTeam(t *testing.T) {
	db := regressionDB(t)
	admin := testIdentity("1", "12")
	mustCreate(t, db, &models.CrmRole{Model: models.Model{ID: "301"}, TenantID: "1", Code: "manager", Perms: defaultRoles[1].Perms})
	mustCreate(t, db, &models.User{Model: models.Model{ID: "31"}, TenantID: "1", RoleID: "301", Username: "leader", Status: 1})
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_kind='private' WHERE id=100").Error)
	leader := testIdentity("1", "31")
	if _, err := NewCrmCustomer().Get(leader, "100"); err == nil {
		t.Error("unrelated manager saw private customer")
	}
	high, mid := "31", "11"
	for _, m := range []models.CrmPoolMember{{UserID: high, Level: 3}, {UserID: mid, Level: 2, ParentID: &high}, {UserID: "10", Level: 1, ParentID: &mid}} {
		requireNoError(t, SetPoolMember(admin, m))
	}
	page, err := TeamRecords(leader, TeamQuery{UserID: "10"})
	requireNoError(t, err)
	if len(page.Customers) != 1 {
		t.Fatal(page)
	}
}
