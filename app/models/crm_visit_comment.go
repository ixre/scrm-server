package models

import "time"

type CrmVisitComment struct {
	Model
	TenantID    string     `gorm:"type:bigint;not null;index:idx_visit_thread" json:"tenant_id"`
	UserID      string     `gorm:"type:bigint;not null" json:"user_id"`
	RecipientID string     `gorm:"type:bigint;not null" json:"recipient_id"`
	Kind        string     `gorm:"not null;index:idx_visit_thread" json:"kind"`
	RecordID    string     `gorm:"type:bigint;not null;index:idx_visit_thread" json:"record_id"`
	Content     string     `gorm:"not null" json:"content"`
	CreatedAt   time.Time  `json:"created_at"`
	ReadAt      *time.Time `json:"read_at"`
}
