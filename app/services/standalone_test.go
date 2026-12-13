package services

import (
	"core/app/models"
	"golang.org/x/crypto/bcrypt"
	"testing"
)

func TestStandaloneBootstrap(t *testing.T) {
	db := regressionDB(t)
	t.Setenv("SCRM_EDITION", "standalone")
	t.Setenv("SCRM_TENANT_CODE", " ")
	t.Setenv("SCRM_STANDALONE_ADMIN_PASSWORD", "")
	if EnsureStandaloneTenant() == nil {
		t.Fatal("empty tenant code accepted")
	}
	t.Setenv("SCRM_TENANT_CODE", "acme")
	if EnsureStandaloneTenant() == nil {
		t.Fatal("missing password accepted")
	}
	t.Setenv("SCRM_STANDALONE_ADMIN_PASSWORD", "weak")
	if EnsureStandaloneTenant() == nil {
		t.Fatal("weak password accepted")
	}
	var count int64
	requireNoError(t, db.Model(&models.Tenant{}).Count(&count).Error)
	if count != 0 {
		t.Fatal("failed bootstrap left tenant")
	}
	const password = "ExamplePass987"
	t.Setenv("SCRM_STANDALONE_ADMIN_PASSWORD", password)
	errs := make(chan error, 2)
	for i := 0; i < 2; i++ {
		go func() { errs <- EnsureStandaloneTenant() }()
	}
	for i := 0; i < 2; i++ {
		requireNoError(t, <-errs)
	}
	var tenant models.Tenant
	requireNoError(t, db.Where("code=?", "acme").First(&tenant).Error)
	if tenant.Plan != "" {
		t.Fatal("standalone tenant has plan")
	}
	t.Setenv("SCRM_STANDALONE_ADMIN_PASSWORD", "")
	requireNoError(t, EnsureStandaloneTenant())
	t.Setenv("SCRM_STANDALONE_ADMIN_PASSWORD", "OtherPassword987")
	requireNoError(t, EnsureStandaloneTenant())
	var users []models.User
	requireNoError(t, db.Where("tenant_id=?", tenant.ID).Find(&users).Error)
	if len(users) != 1 || users[0].Username != "admin" {
		t.Fatal("expected one admin")
	}
	requireNoError(t, bcrypt.CompareHashAndPassword([]byte(users[0].Password), []byte(password)))
	t.Setenv("SCRM_TENANT_CODE", "other")
	if EnsureStandaloneTenant() == nil {
		t.Fatal("wrong tenant allowed")
	}
	t.Setenv("SCRM_TENANT_CODE", "acme")
	mustCreate(t, db, &models.Tenant{Model: models.Model{ID: "2"}, Code: "second", Status: 1})
	if EnsureStandaloneTenant() == nil {
		t.Fatal("multi-tenant database allowed")
	}
}
