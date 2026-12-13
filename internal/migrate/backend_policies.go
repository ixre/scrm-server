package migrate

import (
	"fmt"
	"gorm.io/gorm"
)

// AutoMigrate does not install quota/session triggers or migrate permission
// grants. Never start business traffic with only the new Go structs installed.
func VerifyBackendPolicies(db *gorm.DB) error {
	versions := []string{"0031_plan_entitlement_quotas.sql", "0032_crm_permission_points.sql", "0033_account_session_versions.sql", "0034_platform_permission_points.sql"}
	var ready bool
	if err := db.Raw("SELECT count(*) FILTER (WHERE version = ?) = 1 OR count(*) FILTER (WHERE version IN ?) = ? FROM schema_migrations", baseline, versions, len(versions)).Scan(&ready).Error; err != nil || !ready {
		return fmt.Errorf("schema baseline or legacy policy migrations 0031–0034 required; run go run ./cmd/migrate -schema-only")
	}
	return nil
}
