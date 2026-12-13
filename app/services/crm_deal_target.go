package services

import (
	"context"
	"core/app/models"
	"core/common/identity"
	"errors"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
	"time"
)

type DealRequest struct {
	Month  string `json:"year_month"`
	UserID string `json:"user_id"`
	Target int    `json:"target"`
}
type DealCount struct {
	UserID string  `json:"user_id,omitempty"`
	Target int     `json:"target"`
	Actual int     `json:"actual"`
	Rate   float64 `json:"rate"`
}
type DealSummary struct {
	DealCount
	Members []DealCount `json:"members"`
}

func SetDealTarget(ctx context.Context, r DealRequest) error {
	if err := requirePoolAdmin(ctx, models.DB); err != nil {
		return err
	}
	if _, _, valid := monthRange(r.Month); !valid || r.Target < 0 {
		return errors.New("月份或目标单数无效")
	}
	return models.DB.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if _, err := lockTenantUser(ctx, tx, r.UserID); err != nil {
			return err
		}
		row := models.CrmDealTarget{TenantID: identity.TenantID(ctx), UserID: r.UserID, Month: r.Month, Target: r.Target}
		return tx.Clauses(clause.OnConflict{UpdateAll: true}).Create(&row).Error
	})
}

func DealBoard(ctx context.Context, r DealRequest) (DealSummary, error) {
	var out DealSummary
	start, err := time.ParseInLocation("2006-01", r.Month, time.FixedZone("CST", 8*3600))
	if err != nil {
		return out, err
	}
	ids, err := visibleMembers(ctx)
	if err != nil {
		return out, err
	}
	var targets []models.CrmDealTarget
	if err = models.MustFor(ctx).Where("user_id IN ? AND month=?", ids, r.Month).Find(&targets).Error; err != nil {
		return out, err
	}
	var counts []DealCount
	if err = models.MustFor(ctx).Model(&models.CrmFollowup{}).Select("user_id,count(distinct customer_id) AS actual").Where("user_id IN ? AND created_at>=? AND created_at<? AND stage_after=5", ids, start, start.AddDate(0, 1, 0)).Group("user_id").Scan(&counts).Error; err != nil {
		return out, err
	}
	goals := map[string]int{}
	actual := map[string]int{}
	for _, t := range targets {
		goals[t.UserID] = t.Target
	}
	for _, c := range counts {
		actual[c.UserID] = c.Actual
	}
	for _, id := range ids {
		row := DealCount{UserID: id, Target: goals[id], Actual: actual[id], Rate: calcAchievement(float64(goals[id]), float64(actual[id]))}
		out.Members = append(out.Members, row)
		out.Target += row.Target
		out.Actual += row.Actual
	}
	out.Rate = calcAchievement(float64(out.Target), float64(out.Actual))
	return out, nil
}
