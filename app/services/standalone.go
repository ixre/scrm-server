package services

import (
	"errors"
	"os"

	"core/app/models"
	"core/conf"

	"gorm.io/gorm"
)

// EnsureStandaloneTenant serializes first boot across replicas. Existing accounts
// and their passwords are never reset by the bootstrap environment.
func EnsureStandaloneTenant() error {
	code := conf.StandaloneTenantCode()
	if !conf.Standalone() || code == "" {
		return errors.New("standalone requires SCRM_TENANT_CODE")
	}
	return models.DB.Transaction(func(tx *gorm.DB) error {
		if err := tx.Exec("SELECT pg_advisory_xact_lock(hashtext('scrm:standalone:bootstrap'))").Error; err != nil {
			return err
		}
		var tenants []models.Tenant
		if err := tx.Select("code").Limit(2).Find(&tenants).Error; err != nil {
			return err
		}
		if len(tenants) > 0 {
			if len(tenants) != 1 || tenants[0].Code != code {
				return errors.New("standalone requires an empty database or exactly one matching tenant")
			}
			return nil
		}
		password := os.Getenv("SCRM_STANDALONE_ADMIN_PASSWORD")
		if password == "" {
			return errors.New("set SCRM_STANDALONE_ADMIN_PASSWORD to initialize the standalone admin")
		}
		_, err := createTenant(tx, TenantCreateReq{Name: code, Code: code, AdminUsername: "admin", AdminName: "管理员", AdminPassword: password})
		return err
	})
}
