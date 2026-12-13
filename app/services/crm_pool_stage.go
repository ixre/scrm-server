package services

import (
	"context"
	"core/app/constants"
	"core/app/models"
	"core/common/id_generator"
	"core/common/identity"
	"errors"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
	"time"
)

type PoolMove struct {
	Stage  int      `json:"stage"`
	From   string   `json:"from_user_id"`
	IDs    []string `json:"ids"`
	Action string   `json:"action"`
	Kind   string   `json:"pool_kind"`
	Target string   `json:"target_user_id"`
}

func defaultPoolMember(tenant, user string) models.CrmPoolMember {
	return models.CrmPoolMember{TenantID: tenant, UserID: user, Level: 1, PrivateLimit: 1000, ProtectLimit: 200, LockLimit: 50}
}

func poolMember(tx *gorm.DB, tenant, user string) (models.CrmPoolMember, error) {
	var m models.CrmPoolMember
	err := tx.Where("tenant_id=? AND user_id=?", tenant, user).First(&m).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return defaultPoolMember(tenant, user), nil
	}
	return m, err
}

func SetPoolMember(ctx context.Context, m models.CrmPoolMember) error {
	return models.DB.WithContext(ctx).Transaction(func(tx *gorm.DB) error { return savePoolMember(ctx, tx, m, false) })
}

func savePoolMember(ctx context.Context, tx *gorm.DB, m models.CrmPoolMember, profile bool) error {
	if m.Level < 1 || m.Level > 5 || m.PrivateLimit < 0 || m.ProtectLimit < 0 || m.LockLimit < 0 {
		return errors.New("层级或配额无效")
	}
	m.TenantID = identity.TenantID(ctx)

	if err := requirePoolAdmin(ctx, tx); err != nil {
		return err
	}
	if err := tx.Exec("SELECT pg_advisory_xact_lock(hashtextextended(?,0))", "pool-team:"+m.TenantID).Error; err != nil {
		return err
	}
	if _, err := lockTenantUser(ctx, tx, m.UserID); err != nil {
		return err
	}
	if m.ParentID != nil {
		if *m.ParentID == m.UserID {
			return ErrCustomerAccess
		}
		if _, err := lockTenantUser(ctx, tx, *m.ParentID); err != nil {
			return err
		}
		parent, err := poolMember(tx, m.TenantID, *m.ParentID)
		if err != nil {
			return err
		}
		if parent.Level <= m.Level {
			return errors.New("上级层级无效")
		}
	}
	var n int64
	if err := tx.Model(&models.CrmPoolMember{}).Where("tenant_id=? AND parent_id=? AND level>=?", m.TenantID, m.UserID, m.Level).Count(&n).Error; err != nil {
		return err
	}
	if n > 0 {
		return errors.New("请先调整下属层级")
	}
	cols := []string{"parent_id", "level"}
	if profile {
		cols = append(cols, "city", "region", "claim_cooldown_hours")
	} else {
		cols = append(cols, "private_limit", "protect_limit", "lock_limit")
		m.City, m.Region, m.ClaimCooldownHours = "", "", nil
	}
	return tx.Clauses(clause.OnConflict{Columns: []clause.Column{{Name: "tenant_id"}, {Name: "user_id"}}, DoUpdates: clause.AssignmentColumns(cols)}).Create(&m).Error
}

// The caller holds the destination user lock. Check the post-write totals before commit.
func checkCapacity(tx *gorm.DB, tenant, user string) error {
	m, err := poolMember(tx, tenant, user)
	if err != nil {
		return err
	}
	var totals struct{ Private, Protected, Locked int }
	err = tx.Model(&models.CrmCustomer{}).Where("tenant_id=? AND owner_user_id=? AND pool_status=0", tenant, user).Select("count(*) filter(where pool_kind='private') AS private,count(*) filter(where pool_kind='protected' AND stage<>5) AS protected,count(*) filter(where pool_kind='protected' AND is_locked) AS locked").Scan(&totals).Error
	if err != nil {
		return err
	}
	if totals.Private > m.PrivateLimit || totals.Protected > m.ProtectLimit || totals.Locked > m.LockLimit {
		return errors.New("超出私海、保护或锁库配额")
	}
	return nil
}

func MovePool(ctx context.Context, r PoolMove) error {
	return models.DB.WithContext(ctx).Transaction(func(tx *gorm.DB) error { return movePoolTx(ctx, tx, r) })
}

func movePoolTx(ctx context.Context, tx *gorm.DB, r PoolMove) error {
	ids, err := workflowIDs(r.IDs)
	if err != nil && r.Action != "handover" {
		return err
	}

	a, _, err := customerActor(ctx, tx)
	if err != nil {
		return err
	}
	target := a.ID
	if r.Action == "transfer" || r.Action == "handover" {
		if requirePoolAdmin(ctx, tx) != nil {
			return ErrCustomerAccess
		}
		target = r.Target
	}
	if _, err = lockTenantUser(ctx, tx, target); err != nil {
		return err
	}
	if r.Action == "handover" {
		if r.From == target || r.From == "" {
			return ErrCustomerAccess
		}
		if err = tx.Model(&models.CrmCustomer{}).Where("tenant_id=? AND owner_user_id=? AND pool_kind IN ('private','protected','archive')", a.TenantID, r.From).Pluck("id", &ids).Error; err != nil {
			return err
		}
		if len(ids) == 0 {
			return nil
		}
	}
	var cs []models.CrmCustomer
	if err = tx.Clauses(clause.Locking{Strength: "UPDATE"}).Where("tenant_id=? AND id IN ?", a.TenantID, ids).Order("id").Find(&cs).Error; err != nil {
		return err
	}
	if len(cs) != len(ids) {
		return ErrCustomerAccess
	}
	var delay time.Duration
	var rule models.CrmPoolRule
	if r.Action == "claim" {
		m, err := poolMember(tx, a.TenantID, target)
		if err != nil {
			return err
		}
		if err := tx.Where("tenant_id=?", a.TenantID).First(&rule).Error; err != nil && !errors.Is(err, gorm.ErrRecordNotFound) {
			return err
		}
		delay = claimDelay(rule, m)
	}
	now := time.Now()
	for _, c := range cs {
		if c.IsReassigning() || (r.Action == "handover" && c.OwnerUserID != r.From) {
			return ErrCustomerAccess
		}
		if r.Action != "claim" && (c.InPool() || c.PoolKind == models.PoolLegacy || (r.Action != "transfer" && r.Action != "handover" && c.OwnerUserID != a.ID)) {
			return ErrCustomerAccess
		}
		patch := map[string]any{}
		switch r.Action {
		case "claim":
			if delay > 0 && c.PoolAt != nil && c.PoolAt.Add(delay).After(now) {
				return errors.New("客户仍处于公海领取冷却期")
			}
			if c.PoolKind == models.PoolLegacy && rule.ClaimCooldownDays > 0 && c.PrevOwnerUserID == target && c.PoolAt != nil && c.PoolAt.AddDate(0, 0, rule.ClaimCooldownDays).After(now) {
				return errors.New("客户仍处于前负责人领取冷却期")
			}
			if !c.InPool() || (c.PoolKind != models.PoolLegacy && c.PoolKind != models.PoolSea) || c.IsBlacklist || c.IsLocked || (r.Kind != models.PoolPrivate && r.Kind != models.PoolProtected) {
				return ErrCustomerAccess
			}
			patch = map[string]any{"pool_kind": r.Kind, "shared_staff_ids": constants.StringArrayField{}, "pool_status": 0, "pool_at": nil, "claimed_at": now, "last_follow_at": now, "owner_user_id": target}
		case "archive":
			if c.PoolKind != models.PoolProtected || c.Stage != 7 {
				return ErrCustomerAccess
			}
			patch = map[string]any{"pool_kind": models.PoolArchive, "is_locked": false, "lock_at": nil, "lock_reason": ""}
		case "reactivate":
			if c.PoolKind != models.PoolArchive {
				return ErrCustomerAccess
			}
			patch = map[string]any{"pool_kind": models.PoolProtected, "last_follow_at": now}
		case "lock", "unlock":
			if c.PoolKind != models.PoolProtected {
				return ErrCustomerAccess
			}
			patch = map[string]any{"is_locked": r.Action == "lock", "lock_at": nil, "lock_reason": ""}
			if r.Action == "lock" {
				patch["lock_at"] = now
			}
		case "stage":
			if c.PoolKind == models.PoolArchive || r.Stage < 1 || r.Stage > 7 {
				return errors.New("阶段无效")
			}
			patch["stage"] = r.Stage
		case "transfer", "handover":
			if err := createCRM(tx, &models.CrmTransferLog{Model: models.Model{ID: id_generator.StringID()}, TenantID: a.TenantID, CustomerID: c.ID, FromUserID: c.OwnerUserID, ToUserID: target, OperatorUserID: a.ID, Reason: "分池客户交接"}); err != nil {
				return err
			}
			patch["owner_user_id"] = target
		default:
			return errors.New("无效客户池操作")
		}
		if err = tx.Model(&c).Updates(patch).Error; err != nil {
			return err
		}
		if err = poolLog(tx, a.TenantID, c, r.Action, a, target, "客户池流转"); err != nil {
			return err
		}
	}
	if r.Action == "archive" || r.Action == "unlock" {
		return nil
	}
	return checkCapacity(tx, a.TenantID, target)
}

type StageSettings struct {
	Days []int `json:"days"`
}

func SetStageDays(ctx context.Context, r StageSettings) error {
	if err := requirePoolAdmin(ctx, models.DB); err != nil {
		return err
	}
	if len(r.Days) != 7 || r.Days[4] != 0 || r.Days[6] != 0 {
		return errors.New("需要七个阶段，成交和明确拒绝不掉落")
	}
	for _, v := range r.Days {
		if v < 0 || v > 36500 {
			return errors.New("无效天数")
		}
	}
	rule := models.CrmPoolRule{Model: models.Model{ID: id_generator.StringID()}, TenantID: identity.TenantID(ctx), StageDays: r.Days}
	return models.DB.WithContext(ctx).Clauses(clause.OnConflict{Columns: []clause.Column{{Name: "tenant_id"}}, DoUpdates: clause.AssignmentColumns([]string{"stage_days"})}).Create(&rule).Error
}

func defaultStageDays() []int { return []int{15, 10, 7, 5, 0, 30, 0} }

func stageDays(tx *gorm.DB, tenant string) ([]int, error) {
	var rule models.CrmPoolRule
	err := tx.Where("tenant_id=?", tenant).First(&rule).Error
	if err != nil && !errors.Is(err, gorm.ErrRecordNotFound) {
		return nil, err
	}
	if len(rule.StageDays) != 7 {
		return defaultStageDays(), nil
	}
	return rule.StageDays, nil
}

func dueQuery(tx *gorm.DB, tenant string, days []int, at time.Time) *gorm.DB {
	q := tx.Model(&models.CrmCustomer{}).Where("tenant_id=? AND pool_status=0 AND owner_user_id IS NOT NULL AND reassign_status=0 AND stage NOT IN (5,7)", tenant)
	cond := tx.Session(&gorm.Session{NewDB: true}).Where("FALSE")
	for i, d := range days {
		if d > 0 {
			cond = cond.Or("stage=? AND last_follow_at < ?", i+1, at.AddDate(0, 0, -d))
		}
	}
	return q.Where(cond)
}

func PoolReminders(ctx context.Context) ([]models.CrmCustomer, error) {
	a, _, err := customerActor(ctx, models.DB)
	if err != nil {
		return nil, err
	}
	tx := models.DB.WithContext(ctx)
	days, err := stageDays(tx, a.TenantID)
	if err != nil {
		return nil, err
	}
	var rows []models.CrmCustomer
	err = dueQuery(tx, a.TenantID, days, time.Now().AddDate(0, 0, 3)).Where("owner_user_id=? AND (pool_kind='private' OR (pool_kind='protected' AND NOT is_locked))", a.ID).Order("last_follow_at,id").Find(&rows).Error
	return rows, err
}

func recycleProtected(ctx context.Context, tenant string) (int64, error) {
	var n int64
	for {
		var cs []models.CrmCustomer
		err := models.DB.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
			if err := requireEntityModule(ctx, tx, "customer"); err != nil {
				return err
			}
			days, err := stageDays(tx, tenant)
			if err != nil {
				return err
			}
			now := time.Now()
			if err = dueQuery(tx, tenant, days, now).Where("pool_kind='protected' AND NOT is_locked").Order("id").Limit(poolRecycleBatchSize).Clauses(clause.Locking{Strength: "UPDATE", Options: "SKIP LOCKED"}).Find(&cs).Error; err != nil {
				return err
			}
			for _, c := range cs {
				patch := recycledCustomerChanges(c, now)
				patch["pool_kind"] = models.PoolSea
				if err = tx.Model(&c).Updates(patch).Error; err != nil {
					return err
				}
				if err = poolLog(tx, tenant, c, "recycle", models.User{Name: "系统自动回收"}, "", "阶段到期"); err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			return n, err
		}
		n += int64(len(cs))
		if len(cs) < poolRecycleBatchSize {
			return n, nil
		}
	}
}
