package migrate

import (
	"core/app/models"
	"core/migrations"
	"encoding/json"
	"testing"
	"time"
)

const acquisitionVersion = "0043_ai_acquisition.sql"

func TestAcquisitionSchemaWithoutModelSync(t *testing.T) {
	for _, syncFirst := range []bool{false, true} {
		name := "sql_only"
		if syncFirst {
			name = "existing_model_tables"
		}
		t.Run(name, func(t *testing.T) {
			db := legacyTestDB(t)
			entities := []any{&models.CrmAcquisitionPlan{}, &models.CrmAcquisitionProspect{}, &models.CrmAcquisitionContact{}, &models.CrmAcquisitionContactLink{}, &models.CrmAcquisitionTarget{}, &models.CrmAcquisitionJob{}, &models.CrmAcquisitionEvent{}}
			if syncFirst {
				if err := db.AutoMigrate(entities...); err != nil {
					t.Fatal(err)
				}
			}
			if err := runFile(db, migrations.Files, acquisitionVersion); err != nil {
				t.Fatalf("SQL migration must create acquisition tables without AutoMigrate: %v", err)
			}
			now := time.Now()
			base := func(id string) models.AcquisitionBase {
				return models.AcquisitionBase{Model: models.Model{ID: id}, TenantID: "1", Version: 1}
			}
			rows := []any{
				&models.CrmAcquisitionPlan{AcquisitionBase: base("1"), CreatorUserID: "10", Name: "门店试点", Purpose: "personal_visit", Limit: 20, BudgetFen: 100},
				&models.CrmAcquisitionProspect{AcquisitionBase: base("2"), Source: "import", SourceID: "fixture", Name: "工作室", Endpoints: []models.AcquisitionEndpoint{{Type: "business_phone", Value: "01012345678"}}, Evidence: []models.AcquisitionEvidence{{ID: "row:1", Text: "导入", CapturedAt: now}}},
				&models.CrmAcquisitionContact{AcquisitionBase: base("3"), CreatorUserID: "10", Name: "员工", Phone: "13800138000", VerifiedAt: now},
				&models.CrmAcquisitionContactLink{AcquisitionBase: base("4"), ProspectID: "2", ContactID: "3", Role: "employee", VerifiedAt: now},
				&models.CrmAcquisitionTarget{AcquisitionBase: base("5"), PlanID: "1", ProspectID: "2", ContactID: "3", Purpose: "personal_visit", Status: "pending", Analysis: json.RawMessage(`{"target_ids":["5"]}`)},
				&models.CrmAcquisitionJob{AcquisitionBase: base("6"), PlanID: "1", UserID: "10", Kind: "research", Status: "queued", Input: json.RawMessage(`{}`), ReservedFen: 10, ReservedCandidates: 20, LeaseUntil: &now},
				&models.CrmAcquisitionEvent{AcquisitionBase: base("7"), ActorID: "10", PlanID: "1", TargetID: "5", ContactID: "3", Kind: "visit_confirmed", Payload: json.RawMessage(`{}`), OccurredAt: now},
			}
			for _, row := range rows {
				if err := db.Omit("CustomerID", "LeadID", "OwnerUserID", "CanonicalTargetID", "AppointmentID", "RelatedEventID", "OrderID").Create(row).Error; err != nil {
					t.Fatalf("migrated schema rejects %T: %v", row, err)
				}
			}
			ddl, err := migrations.Files.ReadFile(acquisitionVersion)
			if err != nil {
				t.Fatal(err)
			}
			if err := db.Exec(string(ddl)).Error; err != nil {
				t.Fatalf("migration is not idempotent: %v", err)
			}
			if err := db.AutoMigrate(entities...); err != nil {
				t.Fatalf("SQL schema incompatible with model sync: %v", err)
			}
			var contact models.CrmAcquisitionContact
			if err := db.First(&contact, "id=3").Error; err != nil || contact.Name != "员工" {
				t.Fatalf("migration lost contact: %+v %v", contact, err)
			}
			duplicate := models.CrmAcquisitionProspect{AcquisitionBase: base("8"), Source: "import", SourceID: "fixture"}
			if err := db.Create(&duplicate).Error; err == nil {
				t.Fatal("stable source uniqueness was lost")
			}
		})
	}
}

func TestAcquisitionMigrationRequiredBeforeStartup(t *testing.T) {
	db := legacyTestDB(t)
	for _, version := range []string{baseline, "0041_standalone_quota.sql", "0042_mobile_staff.sql"} {
		if err := db.Exec("INSERT INTO schema_migrations(version) VALUES (?)", version).Error; err != nil {
			t.Fatal(err)
		}
	}
	if VerifyBackendPolicies(db) == nil {
		t.Fatal("startup accepted schema without acquisition tables and indexes")
	}
	if err := runFile(db, migrations.Files, acquisitionVersion); err != nil {
		t.Fatal(err)
	}
	if err := VerifyBackendPolicies(db); err != nil {
		t.Fatal(err)
	}
}
