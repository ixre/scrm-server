package services

import (
	"core/app/models"
	"sync"
	"testing"
	"time"
)

func TestStagePools(t *testing.T) {
	db := regressionDB(t)
	seedRecycleBatch(t, db, 1)
	admin, sales := testIdentity("1", "12"), testIdentity("1", "10")
	requireNoError(t, SetPoolMember(admin, models.CrmPoolMember{UserID: "10", PrivateLimit: 1, ProtectLimit: 1, LockLimit: 1, Level: 1}))
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_status=1,owner_user_id=NULL WHERE id IN (100,101)").Error)
	var wg sync.WaitGroup
	for _, id := range []string{"100", "101"} {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_ = MovePool(sales, PoolMove{IDs: []string{id}, Action: "claim", Kind: "private"})
		}()
	}
	wg.Wait()
	var c models.CrmCustomer
	requireNoError(t, db.Where("pool_kind='private'").First(&c).Error)
	var n int64
	requireNoError(t, db.Model(&models.CrmCustomer{}).Where("pool_kind='private'").Count(&n).Error)
	if n != 1 {
		t.Fatal(n)
	}
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_kind='protected',stage=7,last_follow_at=now() WHERE id=1000").Error)
	move := func(a string) error { return MovePool(sales, PoolMove{IDs: []string{"1000"}, Action: a}) }
	requireNoError(t, move("archive"))
	requireNoError(t, move("reactivate"))
	requireNoError(t, move("lock"))
	requireNoError(t, db.Exec("UPDATE crm_customer SET stage=1,last_follow_at=? WHERE owner_user_id=10", time.Now().AddDate(0, 0, -20)).Error)
	count, err := NewCrmPool().AutoRecycle(admin)
	requireNoError(t, err)
	if count != 0 {
		t.Fatal(count)
	}
	requireNoError(t, move("unlock"))
	count, err = NewCrmPool().AutoRecycle(admin)
	requireNoError(t, err)
	if count != 1 {
		t.Fatal(count)
	}
}

func TestMobileLegacyLimits(t *testing.T) {
	db := regressionDB(t)
	ctx := testIdentity("1", "10")
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_kind='private' WHERE id=100").Error)
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_status=1,pool_at=now(),prev_owner_user_id=10,owner_user_id=NULL WHERE id=101").Error)
	mustCreate(t, db, &models.CrmPoolRule{Model: models.Model{ID: "511"}, TenantID: "1", ClaimLimit: 1, ClaimCooldownDays: 2})
	if MovePool(ctx, PoolMove{Action: "claim", IDs: []string{"101"}, Kind: "private"}) == nil {
		t.Error("ignored cooldown")
	}
	requireNoError(t, db.Exec("UPDATE crm_customer SET pool_status=1,pool_kind='legacy',pool_at=now()-interval '3 day',owner_user_id=NULL WHERE id=101").Error)
	if _, err := NewCrmPool().Claim(ctx, "10", []string{"101"}); err != nil {
		t.Error(err)
	}
	if n, _ := NewCrmCustomer().Delete(ctx, []string{"100"}); n != 0 {
		t.Error("pool customer deleted")
	}
}
