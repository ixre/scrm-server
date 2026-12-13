package services

import (
	"context"
	"core/app/models"
	"core/common/id_generator"
	"core/common/identity"
	"errors"
	"gorm.io/gorm"
	"slices"
	"strings"
	"time"
)

type TeamQuery struct {
	UserID string `json:"user_id"`
	Before string `json:"before"`
}
type TeamPage struct {
	Customers []models.CrmCustomer `json:"customers"`
	Visits    []models.CrmSignin   `json:"visits"`
	Followups []models.CrmFollowup `json:"followups"`
}

func visibleMembers(ctx context.Context) ([]string, error) {
	a, _, err := customerActor(ctx, models.DB)
	if err != nil {
		return nil, err
	}
	tx := models.DB.WithContext(ctx)
	ids := []string{a.ID}
	if requirePoolAdmin(ctx, tx) == nil {
		err = tx.Model(&models.User{}).Where("tenant_id=? AND status=1", a.TenantID).Pluck("id", &ids).Error
		return ids, err
	}
	frontier := ids
	for depth := 0; depth < 4 && len(frontier) > 0; depth++ {
		var children []string
		if err = tx.Model(&models.CrmPoolMember{}).Where("tenant_id=? AND parent_id IN ?", a.TenantID, frontier).Pluck("user_id", &children).Error; err != nil {
			return nil, err
		}
		ids = append(ids, children...)
		frontier = children
	}
	return ids, nil
}

func teamDB(ctx context.Context, user string) (*gorm.DB, error) {
	ids, err := visibleMembers(ctx)
	if err != nil {
		return nil, err
	}
	if !slices.Contains(ids, user) {
		return nil, ErrCustomerAccess
	}
	return models.DB.WithContext(ctx).Where("tenant_id=?", identity.TenantID(ctx)), nil
}

func ListMobileTeam(ctx context.Context, _ struct{}) ([]models.CrmPoolMember, error) {
	ids, err := visibleMembers(ctx)
	if err != nil {
		return nil, err
	}
	var rows []models.CrmPoolMember
	err = models.MustFor(ctx).Where("user_id IN ?", ids).Find(&rows).Error
	if err != nil {
		return nil, err
	}
	seen := map[string]bool{}
	for _, m := range rows {
		seen[m.UserID] = true
	}
	for _, id := range ids {
		if !seen[id] {
			rows = append(rows, defaultPoolMember(identity.TenantID(ctx), id))
		}
	}
	return rows, nil
}

func TeamRecords(ctx context.Context, r TeamQuery) (TeamPage, error) {
	var out TeamPage
	q, err := teamDB(ctx, r.UserID)
	if err != nil {
		return out, err
	}
	if r.Before != "" {
		q = q.Where("id<?", r.Before)
	}
	q = q.Order("id DESC").Limit(100).Session(&gorm.Session{})
	if err = q.Where("owner_user_id=? AND pool_kind<>'legacy'", r.UserID).Find(&out.Customers).Error; err != nil {
		return out, err
	}
	if err = q.Where("user_id=? AND visit_kind IN ('visit','cold')", r.UserID).Find(&out.Visits).Error; err != nil {
		return out, err
	}
	err = q.Where("user_id=? AND stage_after>0", r.UserID).Find(&out.Followups).Error
	return out, err
}

type Discussion struct {
	Kind    string `json:"kind"`
	ID      string `json:"id"`
	Content string `json:"content"`
	ReplyTo string `json:"reply_to"`
}

func recordOwner(ctx context.Context, r Discussion) (string, error) {
	var owner string
	q := models.MustFor(ctx).Where("id=?", r.ID)
	switch r.Kind {
	case "signin":
		q = q.Model(&models.CrmSignin{}).Where("visit_kind IN ('visit','cold')")
	case "followup":
		q = q.Model(&models.CrmFollowup{}).Where("stage_after>0")
	default:
		return "", ErrCustomerAccess
	}
	if err := q.Pluck("user_id", &owner).Error; err != nil || owner == "" {
		return "", ErrCustomerAccess
	}
	_, err := teamDB(ctx, owner)
	return owner, err
}

func CommentVisit(ctx context.Context, r Discussion) error {
	owner, err := recordOwner(ctx, r)
	if err != nil {
		return err
	}
	uid := identity.UserID(ctx)
	if strings.TrimSpace(r.Content) == "" {
		return errors.New("请输入评论")
	}
	if owner == uid {
		var parent models.CrmVisitComment
		if r.ReplyTo == "" || models.MustFor(ctx).Where("id=? AND kind=? AND record_id=? AND recipient_id=?", r.ReplyTo, r.Kind, r.ID, uid).First(&parent).Error != nil {
			return ErrCustomerAccess
		}
		owner = parent.UserID
	}
	m := models.CrmVisitComment{Model: models.Model{ID: id_generator.StringID()}, TenantID: identity.TenantID(ctx), UserID: uid, RecipientID: owner, Kind: r.Kind, RecordID: r.ID, Content: r.Content}
	return models.DB.WithContext(ctx).Create(&m).Error
}

func ReadDiscussion(ctx context.Context, r Discussion) ([]models.CrmVisitComment, error) {
	if _, err := recordOwner(ctx, r); err != nil {
		return nil, err
	}
	var rows []models.CrmVisitComment
	if err := models.MustFor(ctx).Where("kind=? AND record_id=?", r.Kind, r.ID).Order("id").Find(&rows).Error; err != nil {
		return nil, err
	}
	var ids []string
	for _, m := range rows {
		if m.RecipientID == identity.UserID(ctx) && m.ReadAt == nil {
			ids = append(ids, m.ID)
		}
	}
	if len(ids) > 0 {
		if err := models.MustFor(ctx).Model(&models.CrmVisitComment{}).Where("id IN ? AND recipient_id=?", ids, identity.UserID(ctx)).Update("read_at", time.Now()).Error; err != nil {
			return nil, err
		}
	}
	return rows, nil
}

func UnreadComments(ctx context.Context, _ struct{}) ([]models.CrmVisitComment, error) {
	var rows []models.CrmVisitComment
	a, _, err := customerActor(ctx, models.DB)
	if err != nil {
		return nil, err
	}
	err = models.MustFor(ctx).Select("id,kind,record_id,created_at").Where("recipient_id=? AND read_at IS NULL", a.ID).Order("id DESC").Limit(100).Find(&rows).Error
	return rows, err
}

func VisitPhoto(ctx context.Context, r Discussion) ([]byte, error) {
	var p models.CrmVisitPhoto
	if err := models.MustFor(ctx).Select("id,signin_id").Where("id=?", r.ID).First(&p).Error; err != nil {
		return nil, ErrCustomerAccess
	}
	if _, err := recordOwner(ctx, Discussion{Kind: "signin", ID: p.SigninID}); err != nil {
		return nil, err
	}
	err := models.MustFor(ctx).Where("id=?", p.ID).First(&p).Error
	return p.Content, err
}
