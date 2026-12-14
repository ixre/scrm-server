package services

import (
	"context"
	"core/app/models"
	"gorm.io/gorm"
	"time"
)

func acquisitionDay(now time.Time) time.Time {
	zone := time.FixedZone("Asia/Shanghai", 8*3600)
	now = now.In(zone)
	return time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, zone)
}

// Call under acquisitionLock: imports and discovery reservations consume the same quota.
func acquisitionQuotaUsage(ctx context.Context, tx *gorm.DB, excludeJob string) (used, reserved int64, err error) {
	day := acquisitionDay(time.Now())
	err = acqDB(ctx, tx).Model(&models.CrmAcquisitionProspect{}).Where("created_at>=? AND created_at<?", day, day.AddDate(0, 0, 1)).Count(&used).Error
	if err != nil {
		return
	}
	jobs := acqDB(ctx, tx).Model(&models.CrmAcquisitionJob{}).Where("created_at>=? AND created_at<? AND status IN ('queued','running','needs_reconcile')", day, day.AddDate(0, 0, 1))
	if excludeJob != "" {
		jobs = jobs.Where("id<>?", excludeJob)
	}
	err = jobs.Select("coalesce(sum(reserved_candidates),0)").Scan(&reserved).Error
	return
}
