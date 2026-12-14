package migrate

import (
	"fmt"
	"os"
	"testing"
	"time"

	"gorm.io/driver/postgres"
	"gorm.io/gorm"
)

func TestEmptySchemaBaseline(t *testing.T) {
	dsn := os.Getenv("SCRM_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("set SCRM_TEST_DATABASE_URL to an isolated PostgreSQL database")
	}
	db, err := gorm.Open(postgres.Open(dsn), &gorm.Config{})
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.DB()
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	var available bool
	if err := db.Raw("SELECT EXISTS (SELECT 1 FROM pg_available_extensions WHERE name='zhparser')").Scan(&available).Error; err != nil {
		t.Fatal(err)
	}
	if !available {
		t.Skip("baseline requires zhparser")
	}
	tx := db.Begin()
	defer tx.Rollback()
	name := fmt.Sprintf("baseline_%d", time.Now().UnixNano())
	for _, stmt := range []string{"CREATE SCHEMA " + name, "SET LOCAL search_path TO " + name + ",public"} {
		if err := tx.Exec(stmt).Error; err != nil {
			t.Fatal(err)
		}
	}
	if err := apply(tx, func(*gorm.DB) error { return fmt.Errorf("model sync preceded baseline") }); err != nil {
		t.Fatal(err)
	}
	if err := Apply(tx); err != nil {
		t.Fatal(err)
	}
	if err := VerifyBackendPolicies(tx); err != nil {
		t.Fatal(err)
	}
	versions, err := appliedVersions(tx)
	if err != nil || !versions[baseline] || !versions["0041_standalone_quota.sql"] || !versions["0042_mobile_staff.sql"] || !versions["0043_ai_acquisition.sql"] || versions["0040_deal_target.sql"] {
		t.Fatalf("unexpected baseline versions %v: %v", versions, err)
	}
	for _, trigger := range []string{"enforce_user_plan_quota", "invalidate_staff_sessions", "protect_mapped_tenant"} {
		var present bool
		if err := tx.Raw(`SELECT EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
    WHERE c.relnamespace=current_schema()::regnamespace AND t.tgname=?)`, trigger).Scan(&present).Error; err != nil || !present {
			t.Fatalf("missing trigger %s: %v", trigger, err)
		}
	}
}

func TestAdoptOnlyCompleteHistory(t *testing.T) {
	db := legacyTestDB(t)
	markOtherVersionsApplied(t, db, "0040_deal_target.sql")
	if err := Apply(db); err == nil {
		t.Fatal("incomplete history was accepted")
	}
	versions, err := appliedVersions(db)
	if err != nil || versions[baseline] {
		t.Fatalf("premature baseline: %v", err)
	}
	markOtherVersionsApplied(t, db)
	// Supply the pre-0041 tables targeted by the post-baseline migrations.
	if err := db.Exec("CREATE TABLE tenant(id bigint); CREATE TABLE plan(id bigint); CREATE TABLE crm_pool_member(user_id bigint); CREATE TABLE crm_pool_rule(id bigint)").Error; err != nil {
		t.Fatal(err)
	}
	if err := Apply(db); err != nil {
		t.Fatal(err)
	}
	versions, err = appliedVersions(db)
	if err != nil || !versions[baseline] || !completedOldSchema(versions) {
		t.Fatalf("legacy history lost: %v", err)
	}
}
