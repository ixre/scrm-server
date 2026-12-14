package requests

import "time"

type AcquisitionPlanRequest struct {
	ID         string `json:"id"`
	Version    int64  `json:"version"`
	RequestKey string `json:"request_key"`
	Name       string `json:"name"`
	Purpose    string `json:"purpose"`
	City       string `json:"city"`
	District   string `json:"district"`
	Category   string `json:"category"`
	Product    string `json:"product"`
	Limit      int    `json:"limit"`
	BudgetFen  int64  `json:"budget_fen"`
}
type AcquisitionImportRow struct {
	Name       string `json:"name"`
	Address    string `json:"address"`
	EntityKind string `json:"entity_kind"`
	Phone      string `json:"phone"`
	SourceID   string `json:"source_id"`
	City       string `json:"city"`
	Category   string `json:"category"`
}
type AcquisitionImportRequest struct {
	PlanID     string                 `json:"plan_id"`
	RequestKey string                 `json:"request_key"`
	Rows       []AcquisitionImportRow `json:"rows"`
}
type AcquisitionActionRequest struct {
	TargetID    string `json:"target_id"`
	Version     int64  `json:"version"`
	RequestKey  string `json:"request_key"`
	OwnerUserID string `json:"owner_user_id"`
}
type AcquisitionContactRequest struct {
	AcquisitionActionRequest
	ContactID    string `json:"contact_id"`
	Name         string `json:"name"`
	Role         string `json:"role"`
	Phone        string `json:"phone"`
	EndpointType string `json:"endpoint_type"`
	Basis        string `json:"basis"`
}
type AcquisitionPermissionRequest struct {
	AcquisitionActionRequest
	Endpoint string `json:"endpoint"`
	Channel  string `json:"channel"`
	Purpose  string `json:"purpose"`
	Status   string `json:"status"`
	Basis    string `json:"basis"`
}
type AcquisitionCRMRequest struct {
	AcquisitionActionRequest
	Mode     string `json:"mode"`
	RecordID string `json:"record_id"`
}
type AcquisitionQuery struct {
	PlanID      string `json:"plan_id"`
	Source      string `json:"source"`
	OwnerUserID string `json:"owner_user_id"`
	Cursor      string `json:"cursor"`
	PageSize    int    `json:"page_size"`
	Keyword     string `json:"keyword"`
	Status      string `json:"status"`
	Mine        bool   `json:"mine"`
	From        string `json:"from"`
	To          string `json:"to"`
}
type AcquisitionOutcomeRequest struct {
	AcquisitionActionRequest
	Kind           string     `json:"kind"`
	OccurredAt     *time.Time `json:"occurred_at"`
	AppointmentAt  *time.Time `json:"appointment_at"`
	AppointmentID  string     `json:"appointment_id"`
	RelatedEventID string     `json:"related_event_id"`
	OrderID        string     `json:"order_id"`
	AmountFen      int64      `json:"amount_fen"`
	Note           string     `json:"note"`
}
type AcquisitionJobRequest struct {
	PlanID              string   `json:"plan_id"`
	Kind                string   `json:"kind"`
	TargetIDs           []string `json:"target_ids"`
	ExpectedPlanVersion int64    `json:"expected_plan_version"`
	RequestKey          string   `json:"request_key"`
	ConfirmedLimit      int      `json:"confirmed_limit"`
	ConfirmedBudgetFen  int64    `json:"confirmed_budget_fen"`
	JobID               string   `json:"job_id"`
}

type AcquisitionFileRequest struct {
	FileName   string `json:"file_name"`
	DataBase64 string `json:"data_base64"`
}
