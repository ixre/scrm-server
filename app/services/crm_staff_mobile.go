package services

import (
	"context"
	"core/app/models"
	"core/common/id_generator"
	"core/common/identity"
	"errors"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
	"strings"
	"time"
)

// Account edits never overwrite the separately managed pool quotas.
type StaffProfile struct {
	Level              int     `json:"level"`
	ParentID           *string `json:"parent_id"`
	City               string  `json:"city"`
	Region             string  `json:"region"`
	ClaimCooldownHours *int    `json:"claim_cooldown_hours"`
}

func saveStaffProfile(ctx context.Context, tx *gorm.DB, id string, p *StaffProfile) error {
	if p == nil {
		return nil
	}
	if err := models.RequirePlanModules(tx, identity.TenantID(ctx), "customer"); err != nil {
		return err
	}
	if err := validateHours(p.ClaimCooldownHours); err != nil {
		return err
	}
	m, err := poolMember(tx, identity.TenantID(ctx), id)
	if err != nil {
		return err
	}
	m.Level, m.ParentID, m.City, m.Region, m.ClaimCooldownHours = p.Level, p.ParentID, strings.TrimSpace(p.City), strings.TrimSpace(p.Region), p.ClaimCooldownHours
	return savePoolMember(ctx, tx, m, true)
}

// Index zero is the tenant default. A nil entry at levels 1–5 inherits it.
type CooldownSettings struct {
	Hours []*int `json:"hours"`
}

func validateHours(h *int) error {
	if h != nil && (*h < 0 || *h > 876000) {
		return errors.New("冷却期应为 0 至 876000 小时")
	}
	return nil
}

func SetCooldown(ctx context.Context, r CooldownSettings) error {
	if err := requirePoolAdmin(ctx, models.DB); err != nil {
		return err
	}
	if len(r.Hours) != 6 || r.Hours[0] == nil {
		return errors.New("请设置全局和五个岗位的领取冷却期")
	}
	for _, h := range r.Hours {
		if err := validateHours(h); err != nil {
			return err
		}
	}
	rule := models.CrmPoolRule{Model: models.Model{ID: id_generator.StringID()}, TenantID: identity.TenantID(ctx), CooldownHours: r.Hours}
	return models.DB.WithContext(ctx).Clauses(clause.OnConflict{Columns: []clause.Column{{Name: "tenant_id"}}, DoUpdates: clause.AssignmentColumns([]string{"cooldown_hours"})}).Create(&rule).Error
}

func claimDelay(rule models.CrmPoolRule, m models.CrmPoolMember) time.Duration {
	if m.ClaimCooldownHours != nil {
		return time.Duration(*m.ClaimCooldownHours) * time.Hour
	}
	for _, i := range []int{m.Level, 0} {
		if i >= 0 && i < len(rule.CooldownHours) && rule.CooldownHours[i] != nil {
			return time.Duration(*rule.CooldownHours[i]) * time.Hour
		}
	}
	return 0
}
