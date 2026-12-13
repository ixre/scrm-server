package models

type SalesPoint struct {
	Lat float64 `json:"lat"`
	Lng float64 `json:"lng"`
}
type SalesProfile struct {
	Shop         string      `json:"shop_name"`
	Brand        string      `json:"brand_name"`
	Boss         string      `json:"boss_name"`
	Wechat       string      `json:"wechat"`
	KPName       string      `json:"kp_name"`
	KPPhone      string      `json:"kp_phone"`
	KPWechat     string      `json:"kp_wechat"`
	CustomerType string      `json:"customer_type"`
	Demand       string      `json:"demand"`
	RegAddress   string      `json:"reg_address"`
	HireAddress  string      `json:"hire_address"`
	RegPoint     *SalesPoint `json:"reg_point"`
	HirePoint    *SalesPoint `json:"hire_point"`
}

type CrmVisitReceipt struct {
	TenantID  string `gorm:"primaryKey;type:bigint"`
	UserID    string `gorm:"primaryKey;type:bigint"`
	RequestID string `gorm:"primaryKey"`
	RecordID  string `gorm:"type:bigint;not null"`
	Digest    string `gorm:"not null"`
}
type CrmVisitPhoto struct {
	Model
	TenantID string `gorm:"type:bigint;not null"`
	SigninID string `gorm:"type:bigint;not null"`
	Content  []byte `gorm:"type:bytea;not null"`
}
