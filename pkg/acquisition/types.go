package acquisition

import (
	"context"
	"time"
)

type SourceQuery struct {
	City       string   `json:"city"`
	Districts  []string `json:"districts"`
	Categories []string `json:"categories"`
	Cursor     string   `json:"cursor"`
	Limit      int      `json:"limit"`
}
type Endpoint struct {
	Type  string `json:"type"`
	Value string `json:"value"`
}
type Evidence struct {
	ID         string    `json:"id"`
	Source     string    `json:"source"`
	URL        string    `json:"url,omitempty"`
	Text       string    `json:"text"`
	CapturedAt time.Time `json:"captured_at"`
}
type SourceItem struct {
	Source     string
	SourceID   string
	EntityKind string
	Name       string
	Address    string
	City       string
	Endpoints  []Endpoint
	Evidence   []Evidence
}
type SourcePage struct {
	Items      []SourceItem
	NextCursor string
	HasMore    bool
	CallID     string
	CostKnown  bool
	CostFen    int64
}
type SourceAdapter interface {
	Search(context.Context, SourceQuery) (SourcePage, error)
}
type Candidate struct {
	ID         string     `json:"id"`
	Name       string     `json:"name"`
	Address    string     `json:"address"`
	EntityKind string     `json:"entity_kind"`
	Evidence   []Evidence `json:"evidence"`
}
type AgentInput struct {
	DraftAllowed       bool        `json:"draft_allowed"`
	PublicQuery        string      `json:"public_query"`
	Purpose            string      `json:"purpose"`
	ProductDescription string      `json:"product_description"`
	Candidates         []Candidate `json:"candidates"`
	ConfigVersion      string      `json:"config_version"`
}
type Recommendation struct {
	TargetID    string   `json:"target_id"`
	Reason      string   `json:"reason"`
	EvidenceIDs []string `json:"evidence_ids"`
}
type Analysis struct {
	Sources         []Evidence       `json:"sources,omitempty"`
	Recommendations []Recommendation `json:"recommendations"`
	Unknowns        []string         `json:"unknowns"`
	Draft           string           `json:"draft"`
	EvidenceIDs     []string         `json:"evidence_ids"`
	ModelVersion    string           `json:"model_version"`
	PromptVersion   string           `json:"prompt_version"`
	InputTokens     int64            `json:"input_tokens"`
	OutputTokens    int64            `json:"output_tokens"`
	CostKnown       bool             `json:"cost_known"`
	CostFen         int64            `json:"cost_fen"`
}
type Researcher interface {
	Run(context.Context, AgentInput) (Analysis, error)
}
