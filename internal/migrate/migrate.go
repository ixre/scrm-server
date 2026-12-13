// Package migrate 执行手工 SQL 迁移（AutoMigrate 覆盖不了的"改列定义"类 DDL）。
//
// 幂等机制：以文件名作为版本号记录进 schema_migrations 表，
// 已记录的文件重复运行直接跳过；未记录的文件在事务内执行后写入记录。
package migrate

import (
	"fmt"
	"io/fs"
	"strings"

	"core/app/models"
	"core/migrations"

	"gorm.io/gorm"
)

const schemaMigrationsTable = "schema_migrations"

const baseline = migrations.Baseline
const migrationLock = "SELECT pg_advisory_xact_lock(7362726)"

// ApplySchema runs the CLI migration path. Existing installations retain
// their configured model sync. Fresh databases already have the final DDL.
func ApplySchema(db *gorm.DB) error {
	return apply(db, models.AutoMigrate)
}

// Apply applies SQL only, for callers that already manage their models.
func Apply(db *gorm.DB) error { return apply(db, nil) }

func apply(db *gorm.DB, syncModels func(*gorm.DB) error) error {
	fresh, err := ensureBaseline(db)
	if err != nil {
		return err
	}
	if !fresh && syncModels != nil {
		if err := syncModels(db); err != nil {
			return err
		}
	}
	applied, err := appliedVersions(db)
	if err != nil {
		return err
	}
	return applyPending(db, migrations.Files, applied)
}

// Keep empty-schema detection, DDL and the version record in one transaction.
// Send the snapshot as one PostgreSQL batch to preserve PL/pgSQL bodies.
func ensureBaseline(db *gorm.DB) (bool, error) {
	fresh := false
	err := db.Transaction(func(tx *gorm.DB) error {
		if err := tx.Exec(migrationLock).Error; err != nil {
			return err
		}
		if err := ensureTable(tx); err != nil {
			return err
		}
		versions, err := appliedVersions(tx)
		if err != nil {
			return err
		}
		if versions[baseline] {
			return nil
		}
		var hasTables bool
		if err := tx.Raw(`SELECT EXISTS (SELECT 1 FROM pg_class
  WHERE relnamespace = current_schema()::regnamespace
  AND relkind IN ('r','p','f') AND relname <> 'schema_migrations')`).Scan(&hasTables).Error; err != nil {
			return err
		}
		if hasTables || len(versions) > 0 {
			if !hasTables || !completedOldSchema(versions) {
				return fmt.Errorf("unrecognized or incomplete schema: upgrade with the previous release through 0040 before adopting %s", baseline)
			}
			return tx.Exec("INSERT INTO schema_migrations(version) VALUES (?)", baseline).Error
		}
		sql, err := migrations.Files.ReadFile(baseline)
		if err != nil {
			return err
		}
		if err := tx.Exec(string(sql)).Error; err != nil {
			return fmt.Errorf("migration %s: %w", baseline, err)
		}
		fresh = true
		return tx.Exec("INSERT INTO schema_migrations(version) VALUES (?)", baseline).Error
	})
	if err == nil && fresh {
		fmt.Printf("applied: %s\n", baseline)
	}
	return fresh, err
}

func applyPending(db *gorm.DB, files fs.FS, applied map[string]bool) error {
	// embed.FS returns entries in filename order.
	entries, err := fs.ReadDir(files, ".")
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() || !strings.HasSuffix(name, ".sql") || name == baseline || applied[name] {
			continue
		}
		if err := runFile(db, files, name); err != nil {
			return fmt.Errorf("migration %s failed: %w", name, err)
		}
		fmt.Printf("applied: %s\n", name)
	}
	return nil
}

func ensureTable(db *gorm.DB) error {
	return db.Exec(fmt.Sprintf(
		"CREATE TABLE IF NOT EXISTS %s (version VARCHAR(255) PRIMARY KEY, applied_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP)",
		schemaMigrationsTable)).Error
}

func appliedVersions(db *gorm.DB) (map[string]bool, error) {
	var versions []string
	if err := db.Table(schemaMigrationsTable).Pluck("version", &versions).Error; err != nil {
		return nil, err
	}
	set := make(map[string]bool, len(versions))
	for _, v := range versions {
		set[v] = true
	}
	return set, nil
}

func runFile(db *gorm.DB, files fs.FS, name string) error {
	content, err := fs.ReadFile(files, name)
	if err != nil {
		return err
	}

	tx := db.Begin()
	if tx.Error != nil {
		return tx.Error
	}
	defer tx.Rollback()

	// Multiple deployment processes may read the same pending version list.
	// Share the lock with manual migration scripts and recheck after acquiring it.
	if err := tx.Exec(migrationLock).Error; err != nil {
		return err
	}
	var count int64
	if err := tx.Table(schemaMigrationsTable).Where("version = ?", name).Count(&count).Error; err != nil {
		return err
	}
	if count > 0 {
		return tx.Commit().Error
	}

	for _, stmt := range splitStatements(string(content)) {
		if stmt == "" {
			continue
		}
		if err := tx.Exec(stmt).Error; err != nil {
			return fmt.Errorf("statement [%s]: %w", stmt, err)
		}
	}

	if err := tx.Exec(fmt.Sprintf("INSERT INTO %s (version) VALUES (?)", schemaMigrationsTable), name).Error; err != nil {
		return err
	}
	return tx.Commit().Error
}

// Function/DO migrations use explicit line boundaries, preserving body semicolons.
// Older plain DDL files retain their original semicolon format.
func splitStatements(s string) []string {
	delimiter := ";"
	if strings.HasPrefix(s, "-- migrate:statement\n") {
		s = strings.TrimPrefix(s, "-- migrate:statement\n")
		delimiter = "\n-- migrate:statement\n"
	}
	raw := strings.Split(s, delimiter)
	out := make([]string, 0, len(raw))
	for _, stmt := range raw {
		out = append(out, strings.TrimSpace(stmt))
	}
	return out
}
