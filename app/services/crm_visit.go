package services

import (
	"context"
	"core/app/models"
	"core/common/id_generator"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
	"math"
	"net/http"
	"strings"
	"time"
)

type VisitInput struct {
	RequestID  string             `json:"request_id"`
	CustomerID string             `json:"customer_id"`
	Kind       string             `json:"kind"`
	Content    string             `json:"content"`
	Stage      int                `json:"stage"`
	Point      *models.SalesPoint `json:"point"`
	Address    string             `json:"address"`
	Photos     [][]byte           `json:"photos"`
}

func validPoint(p *models.SalesPoint) bool {
	return p != nil && math.Abs(p.Lat) <= 90 && math.Abs(p.Lng) <= 180
}

func RecordVisit(ctx context.Context, r VisitInput) (string, error) {
	if strings.TrimSpace(r.RequestID) == "" || len(r.RequestID) > 128 || strings.TrimSpace(r.Content) == "" || len(r.Photos) > 4 {
		return "", errors.New("需请求标识、记录内容且照片不超过四张")
	}
	if r.Kind != "visit" && r.Kind != "cold" && r.Kind != "follow" {
		return "", errors.New("无效类型")
	}
	if r.Kind != "follow" && !validPoint(r.Point) {
		return "", errors.New("定位无效")
	}
	if r.Kind == "follow" && len(r.Photos) > 0 {
		return "", errors.New("普通跟进不支持签到照片")
	}
	if r.Kind == "cold" {
		if r.CustomerID != "" || r.Stage != 0 {
			return "", ErrCustomerAccess
		}
	} else if r.CustomerID == "" || r.Stage < 1 || r.Stage > 7 {
		return "", errors.New("请选择客户和阶段")
	}
	for _, photo := range r.Photos {
		mime := http.DetectContentType(photo)
		if len(photo) > 512*1024 || (mime != "image/jpeg" && mime != "image/png" && mime != "image/webp") {
			return "", errors.New("请使用不超过512KB的 JPEG、PNG 或 WebP")
		}
	}
	data, err := json.Marshal(r)
	if err != nil {
		return "", err
	}
	digest := fmt.Sprintf("%x", sha256.Sum256(data))
	var id string
	err = models.DB.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		a, _, err := customerActor(ctx, tx)
		if err != nil {
			return err
		}
		if _, err = lockTenantUser(ctx, tx, a.ID); err != nil {
			return err
		}
		var prev models.CrmVisitReceipt
		err = tx.Where("tenant_id=? AND user_id=? AND request_id=?", a.TenantID, a.ID, r.RequestID).First(&prev).Error
		if err == nil {
			if prev.Digest != digest {
				return errors.New("请求标识重复且内容不同")
			}
			id = prev.RecordID
			return nil
		}
		if !errors.Is(err, gorm.ErrRecordNotFound) {
			return err
		}
		id = id_generator.StringID()
		if r.Kind != "cold" {
			var c models.CrmCustomer
			if err = tx.Clauses(clause.Locking{Strength: "UPDATE"}).Where("tenant_id=? AND owner_user_id=? AND id=? AND pool_kind IN ('private','protected') AND pool_status=0 AND reassign_status=0", a.TenantID, a.ID, r.CustomerID).First(&c).Error; err != nil {
				return ErrCustomerAccess
			}
			if err = tx.Model(&c).Updates(map[string]any{"stage": r.Stage, "last_follow_at": time.Now()}).Error; err != nil {
				return err
			}
			if err = checkCapacity(tx, a.TenantID, a.ID); err != nil {
				return err
			}
			f := models.CrmFollowup{Model: models.Model{ID: id}, TenantID: a.TenantID, UserID: a.ID, CustomerID: c.ID, StageAfter: r.Stage, Content: r.Content, Type: "other", Location: r.Address}
			if r.Kind == "visit" {
				f.Type = "visit"
				f.ID = id_generator.StringID()
			}
			if err = createCRM(tx, &f); err != nil {
				return err
			}
			if err = poolLog(tx, a.TenantID, c, r.Kind, a, "", fmt.Sprintf("阶段 %d", r.Stage)); err != nil {
				return err
			}
		}
		if r.Kind != "follow" {
			v := models.CrmSignin{Model: models.Model{ID: id}, TenantID: a.TenantID, UserID: a.ID, CustomerID: r.CustomerID, VisitKind: r.Kind, StageAfter: r.Stage, Remark: r.Content, Latitude: r.Point.Lat, Longitude: r.Point.Lng, Address: r.Address}
			for _, b := range r.Photos {
				p := models.CrmVisitPhoto{Model: models.Model{ID: id_generator.StringID()}, TenantID: a.TenantID, SigninID: id, Content: b}
				if err = tx.Create(&p).Error; err != nil {
					return err
				}
				v.Photos = append(v.Photos, p.ID)
			}
			if err = createCRM(tx, &v); err != nil {
				return err
			}
		}
		return tx.Create(&models.CrmVisitReceipt{TenantID: a.TenantID, UserID: a.ID, RequestID: r.RequestID, RecordID: id, Digest: digest}).Error
	})
	if err != nil {
		return "", err
	}
	return id, nil
}

type NearbyRequest struct {
	Point  *models.SalesPoint `json:"point"`
	Radius int                `json:"radius_m"`
}

func Nearby(ctx context.Context, r NearbyRequest) ([]models.CrmCustomer, error) {
	if !validPoint(r.Point) || r.Radius < 1 || r.Radius > 100000 {
		return nil, errors.New("查询范围无效")
	}
	a, _, err := customerActor(ctx, models.DB)
	if err != nil {
		return nil, err
	}
	q := models.DB.WithContext(ctx).Where("tenant_id=? AND owner_user_id=? AND pool_kind IN ('private','protected')", a.TenantID, a.ID)
	cond := models.DB.Session(&gorm.Session{NewDB: true}).Where("FALSE")
	for _, key := range []string{"reg_point", "hire_point"} {
		lat := "(profile->'" + key + "'->>'lat')::float8"
		lng := "(profile->'" + key + "'->>'lng')::float8"
		cond = cond.Or("sin(radians("+lat+"-?)/2)^2 + cos(radians(?))*cos(radians("+lat+"))*sin(radians("+lng+"-?)/2)^2 <= ?", r.Point.Lat, r.Point.Lat, r.Point.Lng, math.Pow(math.Sin(float64(r.Radius)/12742000), 2))
	}
	var rows []models.CrmCustomer
	err = q.Where(cond).Order("id").Limit(500).Find(&rows).Error
	return rows, err
}
