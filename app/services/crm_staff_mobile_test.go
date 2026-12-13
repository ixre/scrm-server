package services

import (
	"core/app/models"
	"testing"
)

func TestMobileStaffLifecycle(t *testing.T) {
	db := regressionDB(t)
	requireNoError(t, db.AutoMigrate(&models.CrmTransferLog{}))
	mustCreate(t, db, &models.Tenant{Model: models.Model{ID: "1"}, Code: "demo", Status: 1})
	admin, sales := testIdentity("1", "12"), testIdentity("1", "10")
	parent := "20"
	req := UserCreateReq{Username: "new_staff", Name: "小吴", Password: "Password123", Member: &StaffProfile{Level: 1, ParentID: &parent, City: "北京"}}
	if _, _, err := NewUser().Create(sales, req); err == nil {
		t.Fatal("sales created account")
	}
	if _, _, err := NewUser().Create(admin, req); err == nil {
		t.Fatal("foreign parent allowed")
	}
	req.Member.ParentID = nil
	u, _, err := NewUser().Create(admin, req)
	requireNoError(t, err)
	m, err := poolMember(db, "1", u.ID)
	requireNoError(t, err)
	if m.City != "北京" || m.PrivateLimit != 1000 {
		t.Fatal(m)
	}
	name := "小王"
	requireNoError(t, NewUser().Update(admin, u.ID, UserUpdateReq{Name: &name, Member: &StaffProfile{Level: 2, Region: "华北"}}))
	m, err = poolMember(db, "1", u.ID)
	requireNoError(t, err)
	if m.Region != "华北" || m.Level != 2 || m.PrivateLimit != 1000 {
		t.Fatal(m)
	}
	requireNoError(t, NewCrmAuth().SetPassword(admin, u.ID, "NewPassword123"))
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_kind='private',owner_user_id=? WHERE id=100", u.ID).Error)
	off, on := 2, 1
	if err := NewUser().Update(admin, u.ID, UserUpdateReq{Status: &off, HandoverTo: "20"}); err == nil {
		t.Fatal("cross tenant handover")
	}
	receiver := defaultPoolMember("1", "10")
	receiver.PrivateLimit = 0
	requireNoError(t, SetPoolMember(admin, receiver))
	if NewUser().Update(admin, u.ID, UserUpdateReq{Status: &off, HandoverTo: "10"}) == nil {
		t.Fatal("exceeded capacity")
	}
	if _, err := ValidateBusinessSession(testIdentity("1", u.ID), false); err != nil {
		t.Fatal("failed handover disabled account")
	}
	var remaining int64
	requireNoError(t, db.Model(&models.CrmCustomer{}).Where("owner_user_id=?", u.ID).Count(&remaining).Error)
	if remaining != 1 {
		t.Fatal("failed handover changed ownership")
	}
	receiver.PrivateLimit = 1
	requireNoError(t, SetPoolMember(admin, receiver))
	requireNoError(t, NewUser().Update(admin, u.ID, UserUpdateReq{Status: &off, HandoverTo: "10"}))
	var c models.CrmCustomer
	requireNoError(t, db.First(&c, 100).Error)
	if c.OwnerUserID != "10" || c.PoolKind != "private" {
		t.Fatal(c)
	}
	if _, err := ValidateBusinessSession(testIdentity("1", u.ID), false); err == nil {
		t.Fatal("disabled account allowed")
	}
	requireNoError(t, NewUser().Update(admin, u.ID, UserUpdateReq{Status: &on}))
}

func TestStaffCooldown(t *testing.T) {
	db := regressionDB(t)
	admin, sales := testIdentity("1", "12"), testIdentity("1", "10")
	global, role, zero := 4, 2, 0
	settings := CooldownSettings{Hours: []*int{&global, nil, nil, nil, nil, nil}}
	if SetCooldown(sales, settings) == nil {
		t.Fatal("sales changed cooldown")
	}
	requireNoError(t, SetCooldown(admin, settings))
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_status=1,pool_kind='sea',pool_at=now()-interval '3 hours',owner_user_id=NULL WHERE id=101").Error)
	claim := PoolMove{Action: "claim", IDs: []string{"101"}, Kind: "private"}
	if MovePool(sales, claim) == nil {
		t.Fatal("global cooldown ignored")
	}
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_kind='legacy' WHERE id=101").Error)
	if _, err := NewCrmPool().Claim(sales, "10", []string{"101"}); err == nil {
		t.Fatal("CRM claim bypassed cooldown")
	}
	settings.Hours[1] = &role
	requireNoError(t, SetCooldown(admin, settings))
	requireNoError(t, MovePool(sales, claim))
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_status=1,pool_kind='sea',pool_at=now(),owner_user_id=NULL WHERE id=101").Error)
	if MovePool(sales, claim) == nil {
		t.Fatal("role cooldown ignored")
	}
	m := defaultPoolMember("1", "10")
	m.ClaimCooldownHours = &zero
	mustCreate(t, db, &m)
	requireNoError(t, MovePool(sales, claim))
}
