package models

import (
	"encoding/json"
	"time"
)

type AcquisitionBase struct {
	Model
	Timestamp
	TenantID string `gorm:"type:bigint;not null;index" json:"-"`
	Version  int64  `gorm:"not null;default:1" json:"version"`
}
type AcquisitionEndpoint struct {
	Type     string `json:"type"`
	Value    string `json:"value"`
	Validity string `json:"validity"`
	Source   string `json:"source"`
}
type AcquisitionEvidence struct {
	ID         string    `json:"id"`
	Source     string    `json:"source"`
	URL        string    `json:"url,omitempty"`
	Text       string    `json:"text"`
	CapturedAt time.Time `json:"captured_at"`
}
type CrmAcquisitionPlan struct {
	AcquisitionBase
	CreatorUserID string `gorm:"type:bigint;not null" json:"creator_user_id"`
	Name          string `gorm:"size:128;not null" json:"name"`
	Purpose       string `gorm:"size:32;not null" json:"purpose"`
	City          string `gorm:"size:64" json:"city"`
	District      string `gorm:"size:128" json:"district"`
	Category      string `gorm:"size:128" json:"category"`
	Product       string `gorm:"size:4000" json:"product"`
	Limit         int    `json:"limit"`
	BudgetFen     int64  `json:"budget_fen"`
}
type CrmAcquisitionProspect struct {
	AcquisitionBase
	Source          string                `gorm:"size:64;not null" json:"source"`
	SourceID        string                `gorm:"size:128;not null" json:"source_id"`
	EntityKind      string                `gorm:"size:32" json:"entity_kind"`
	Name            string                `gorm:"size:255" json:"name"`
	Address         string                `gorm:"size:512" json:"address"`
	City            string                `gorm:"size:64" json:"city"`
	Category        string                `gorm:"size:128" json:"category"`
	OperatingStatus string                `gorm:"size:16" json:"operating_status"`
	Endpoints       []AcquisitionEndpoint `gorm:"serializer:json;type:jsonb" json:"endpoints"`
	Evidence        []AcquisitionEvidence `gorm:"serializer:json;type:jsonb" json:"evidence"`
}
type CrmAcquisitionContact struct {
	AcquisitionBase
	CreatorUserID string    `gorm:"type:bigint;not null" json:"-"`
	Name          string    `gorm:"size:128" json:"name"`
	Phone         string    `gorm:"size:64" json:"phone"`
	EndpointType  string    `gorm:"size:32" json:"endpoint_type"`
	CustomerID    string    `gorm:"type:bigint" json:"customer_id,omitempty"`
	VerifiedAt    time.Time `json:"verified_at"`
	Basis         string    `gorm:"size:512" json:"basis"`
}
type CrmAcquisitionContactLink struct {
	AcquisitionBase
	ProspectID string    `gorm:"type:bigint;not null" json:"prospect_id"`
	ContactID  string    `gorm:"type:bigint;not null" json:"contact_id"`
	Role       string    `gorm:"size:16" json:"role"`
	VerifiedAt time.Time `json:"verified_at"`
}
type CrmAcquisitionTarget struct {
	AcquisitionBase
	PlanID            string          `gorm:"type:bigint;not null;index" json:"plan_id"`
	ProspectID        string          `gorm:"type:bigint;not null" json:"prospect_id"`
	ContactID         string          `gorm:"type:bigint" json:"contact_id,omitempty"`
	Purpose           string          `gorm:"size:32;not null" json:"purpose"`
	OwnerUserID       string          `gorm:"type:bigint" json:"owner_user_id,omitempty"`
	Status            string          `gorm:"size:16;not null" json:"status"`
	LeadID            string          `gorm:"type:bigint" json:"lead_id,omitempty"`
	CustomerID        string          `gorm:"type:bigint" json:"customer_id,omitempty"`
	CanonicalTargetID string          `gorm:"type:bigint" json:"canonical_target_id,omitempty"`
	Analysis          json.RawMessage `gorm:"type:jsonb" json:"analysis,omitempty"`
	AnalysisKey       string          `gorm:"size:64" json:"analysis_key,omitempty"`
	AppointmentID     string          `gorm:"type:bigint" json:"appointment_id,omitempty"`
	AppointmentAt     *time.Time      `json:"appointment_at,omitempty"`
	AppointmentStatus string          `gorm:"size:16" json:"appointment_status,omitempty"`
}
type CrmAcquisitionJob struct {
	AcquisitionBase
	PlanID             string          `gorm:"type:bigint;not null" json:"plan_id"`
	UserID             string          `gorm:"type:bigint;not null" json:"-"`
	Kind               string          `gorm:"size:16" json:"kind"`
	Status             string          `gorm:"size:16;not null;index" json:"status"`
	Input              json.RawMessage `gorm:"type:jsonb" json:"-"`
	Result             json.RawMessage `gorm:"type:jsonb" json:"result,omitempty"`
	Error              string          `gorm:"size:512" json:"error,omitempty"`
	LeaseToken         string          `gorm:"size:64" json:"-"`
	LeaseUntil         *time.Time      `json:"-"`
	CancelRequested    bool            `json:"cancel_requested"`
	ReservedFen        int64           `json:"reserved_fen"`
	CostFen            int64           `json:"cost_fen"`
	CostKnown          bool            `json:"cost_known"`
	CallStartedAt      *time.Time      `json:"-"`
	ReservedCandidates int             `json:"reserved_candidates"`
	CallStarted        bool            `json:"-"`
}
type CrmAcquisitionEvent struct {
	AcquisitionBase
	ActorID          string          `gorm:"type:bigint;not null" json:"actor_id"`
	PlanID           string          `gorm:"type:bigint" json:"plan_id,omitempty"`
	TargetID         string          `gorm:"type:bigint" json:"target_id,omitempty"`
	ContactID        string          `gorm:"type:bigint" json:"contact_id,omitempty"`
	Kind             string          `gorm:"size:64;not null" json:"kind"`
	RequestKey       string          `gorm:"size:128" json:"-"`
	InputHash        string          `gorm:"size:64" json:"-"`
	Payload          json.RawMessage `gorm:"type:jsonb" json:"payload"`
	OccurredAt       time.Time       `gorm:"index" json:"occurred_at"`
	EndpointKey      string          `gorm:"size:64;index" json:"-"`
	Channel          string          `gorm:"size:16" json:"channel,omitempty"`
	Purpose          string          `gorm:"size:32" json:"purpose,omitempty"`
	PermissionStatus string          `gorm:"size:16" json:"permission_status,omitempty"`
	RelatedEventID   string          `gorm:"type:bigint" json:"related_event_id,omitempty"`
	OrderID          string          `gorm:"type:bigint" json:"order_id,omitempty"`
	AmountFen        int64           `json:"amount_fen,omitempty"`
	Reversed         bool            `json:"reversed"`
}
