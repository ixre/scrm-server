package acquisition

import (
	"context"
	"github.com/cloudwego/eino/components/model"
	"github.com/cloudwego/eino/schema"
	"testing"
)

type fakeModel struct {
	calls  int
	result *schema.Message
}

func (f *fakeModel) Generate(ctx context.Context, _ []*schema.Message, _ ...model.Option) (*schema.Message, error) {
	f.calls++
	return f.result, ctx.Err()
}
func (f *fakeModel) Stream(context.Context, []*schema.Message, ...model.Option) (*schema.StreamReader[*schema.Message], error) {
	panic("stream not allowed")
}
func (f *fakeModel) WithTools([]*schema.ToolInfo) (model.ToolCallingChatModel, error) { return f, nil }
func TestAnalysisRequiresKnownEvidence(t *testing.T) {
	f := &fakeModel{result: &schema.Message{Role: schema.Assistant, Content: `{"recommendations":[{"target_id":"1","reason":"适合员工到店","evidence_ids":["invented"]}],"evidence_ids":["invented"]}`, ResponseMeta: &schema.ResponseMeta{FinishReason: "stop"}}}
	r := &Runtime{Model: f}
	_, err := r.Run(context.Background(), AgentInput{Purpose: "personal_visit", Candidates: []Candidate{{ID: "1", Evidence: []Evidence{{ID: "e1", Text: "公开资料"}}}}})
	if err == nil {
		t.Fatal("invented source accepted")
	}
}
func TestRuntimeBudgetsAndCancellation(t *testing.T) {
	f := &fakeModel{result: &schema.Message{Role: schema.Assistant, ToolCalls: []schema.ToolCall{{ID: "t", Function: schema.FunctionCall{Name: "get_prospect_evidence", Arguments: `{"id":"1"}`}}}}}
	r := &Runtime{Model: f}
	_, err := r.Run(context.Background(), AgentInput{Candidates: []Candidate{{ID: "1"}}})
	if err == nil || f.calls > 3 {
		t.Fatal("unbounded loop", f.calls, err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err = r.Run(ctx, AgentInput{}); err == nil {
		t.Fatal("cancel ignored")
	}
}

func TestRuntimeNoWriteCapabilities(t *testing.T) {
	f := &fakeModel{result: &schema.Message{Role: schema.Assistant, ToolCalls: []schema.ToolCall{{ID: "t", Function: schema.FunctionCall{Name: "create_lead", Arguments: `{}`}}}}}
	_, err := (&Runtime{Model: f}).Run(context.Background(), AgentInput{})
	if err == nil {
		t.Fatal("write tool accepted")
	}
}
func TestRuntimeRejectsTruncationAndInventedPhone(t *testing.T) {
	for _, msg := range []*schema.Message{
		{Content: `{"recommendations":[]}`, ResponseMeta: &schema.ResponseMeta{FinishReason: "length"}},
		{Content: `{"recommendations":[]}`},
		{Content: `{"recommendations":[],"draft":"联系13800138000"}`, ResponseMeta: &schema.ResponseMeta{FinishReason: "stop"}},
	} {
		_, err := (&Runtime{Model: &fakeModel{result: msg}}).Run(context.Background(), AgentInput{})
		if err == nil {
			t.Fatal("unsafe output", msg)
		}
	}
}
