package dispatch

import (
	"context"
	q "core/app/requests"
	"core/app/services"
	"encoding/json"
)

func acquisitionHandler[I, O any](fn func(*services.AcquisitionService, context.Context, I) (O, error)) Adapter {
	return func(ctx context.Context, _, _ string, params json.RawMessage) (any, error) {
		if _, err := requireIdentity(ctx); err != nil {
			return nil, err
		}
		var in I
		if err := Bind(params, &in); err != nil {
			return nil, err
		}
		return fn(services.NewAcquisition(), ctx, in)
	}
}
func init() {
	Reg.Register("crm_acquisition", "GetCapabilities", acquisitionHandler(func(s *services.AcquisitionService, ctx context.Context, _ struct{}) (any, error) {
		return s.GetCapabilities(ctx)
	}))
	Reg.Register("crm_acquisition", "StartJob", acquisitionHandler((*services.AcquisitionService).StartJob))
	Reg.Register("crm_acquisition", "GetJob", acquisitionHandler(func(s *services.AcquisitionService, ctx context.Context, in struct {
		ID string `json:"id"`
	}) (any, error) {
		return s.GetJob(ctx, in.ID)
	}))
	Reg.Register("crm_acquisition", "CancelJob", acquisitionHandler(func(s *services.AcquisitionService, ctx context.Context, in struct {
		ID string `json:"id"`
	}) (any, error) {
		return s.CancelJob(ctx, in.ID)
	}))
	Reg.Register("crm_acquisition", "CreatePlan", acquisitionHandler((*services.AcquisitionService).CreatePlan))
	Reg.Register("crm_acquisition", "UpdatePlan", acquisitionHandler((*services.AcquisitionService).UpdatePlan))
	Reg.Register("crm_acquisition", "ListPlans", acquisitionHandler((*services.AcquisitionService).ListPlans))
	Reg.Register("crm_acquisition", "GetPlan", acquisitionHandler(func(s *services.AcquisitionService, ctx context.Context, in struct {
		ID string `json:"id"`
	}) (any, error) {
		return s.GetPlan(ctx, in.ID)
	}))
	Reg.Register("crm_acquisition", "ParseImportFile", acquisitionHandler((*services.AcquisitionService).ParseImportFile))
	Reg.Register("crm_acquisition", "ImportRows", acquisitionHandler((*services.AcquisitionService).ImportRows))
	Reg.Register("crm_acquisition", "ListTargets", acquisitionHandler((*services.AcquisitionService).ListTargets))
	Reg.Register("crm_acquisition", "GetTarget", acquisitionHandler(func(s *services.AcquisitionService, ctx context.Context, in struct {
		ID string `json:"id"`
	}) (any, error) {
		return s.GetTarget(ctx, in.ID)
	}))
	Reg.Register("crm_acquisition", "ClaimTarget", acquisitionHandler((*services.AcquisitionService).ClaimTarget))
	Reg.Register("crm_acquisition", "AssignTarget", acquisitionHandler((*services.AcquisitionService).AssignTarget))
	Reg.Register("crm_acquisition", "IgnoreTarget", acquisitionHandler((*services.AcquisitionService).IgnoreTarget))
	Reg.Register("crm_acquisition", "VerifyContact", acquisitionHandler((*services.AcquisitionService).VerifyContact))
	Reg.Register("crm_acquisition", "RecordPermission", acquisitionHandler((*services.AcquisitionService).RecordPermission))
	Reg.Register("crm_acquisition", "LinkCRM", acquisitionHandler((*services.AcquisitionService).LinkCRM))
	Reg.Register("crm_acquisition", "RecordOutcome", acquisitionHandler((*services.AcquisitionService).RecordOutcome))
	Reg.Register("crm_acquisition", "RecordContactResult", acquisitionHandler(func(s *services.AcquisitionService, ctx context.Context, in q.AcquisitionOutcomeRequest) (any, error) {
		return s.RecordOutcome(ctx, in)
	}))
	Reg.Register("crm_acquisition", "ListEvents", acquisitionHandler((*services.AcquisitionService).ListEvents))
	Reg.Register("crm_acquisition", "GetMetrics", acquisitionHandler((*services.AcquisitionService).GetMetrics))
}
