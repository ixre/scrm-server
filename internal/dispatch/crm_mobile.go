package dispatch

import (
	"context"
	"core/app/services"
	"encoding/json"
)

func mobileAction[T, R any](f func(context.Context, T) (R, error)) Adapter {
	return func(ctx context.Context, _, _ string, p json.RawMessage) (any, error) {
		if _, err := requireIdentity(ctx); err != nil {
			return nil, err
		}
		var req T
		if err := Bind(p, &req); err != nil {
			return nil, err
		}
		return f(ctx, req)
	}
}

func mobileWrite[T any](f func(context.Context, T) error) Adapter {
	return mobileAction(func(ctx context.Context, r T) (any, error) { return ok, f(ctx, r) })
}

func init() {
	Reg.Register("crm_pool", "Move", mobileWrite(services.MovePool))
	Reg.Register("crm_pool", "SetCooldown", mobileWrite(services.SetCooldown))
	Reg.Register("crm_pool", "SetMember", mobileWrite(services.SetPoolMember))
	Reg.Register("crm_pool", "SetStageDays", mobileWrite(services.SetStageDays))
	Reg.Register("crm_pool", "ListDue", mobileAction(func(ctx context.Context, _ struct{}) (any, error) { return services.PoolReminders(ctx) }))

	Reg.Register("crm_customer", "SaveMobile", mobileAction(services.SaveMobile))
	Reg.Register("crm_customer", "CheckMobile", mobileAction(services.CheckMobile))
	Reg.Register("crm_customer", "ImportMobile", mobileAction(services.ImportMobile))
	Reg.Register("crm_customer", "ExportMobile", mobileAction(services.ExportMobile))

	Reg.Register("crm_followup", "RecordVisit", mobileAction(services.RecordVisit))
	Reg.Register("crm_customer", "ListNearby", mobileAction(services.Nearby))

	Reg.Register("crm_pool", "ListMembers", mobileAction(services.ListMobileTeam))
	Reg.Register("crm_customer", "ListTeamRecords", mobileAction(services.TeamRecords))
	Reg.Register("crm_followup", "GetVisitPhoto", mobileAction(services.VisitPhoto))
	Reg.Register("crm_followup", "CommentVisit", mobileWrite(services.CommentVisit))
	Reg.Register("crm_followup", "ListUnreadComments", mobileAction(services.UnreadComments))
	Reg.Register("crm_followup", "ListDiscussion", mobileAction(services.ReadDiscussion))

	Reg.Register("crm_quota", "SetDealTarget", mobileWrite(services.SetDealTarget))
	Reg.Register("crm_followup", "StatsDealBoard", mobileAction(services.DealBoard))
}
