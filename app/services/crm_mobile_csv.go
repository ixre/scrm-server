package services

import (
	"encoding/csv"
	"errors"
	"io"
	"slices"
	"strings"

	"core/app/models"
)

var mobileStages = []string{"还没见过客户", "已经对接上客户", "已经演示了系统", "逼单阶段", "已经成交", "客户表示暂时不会合作", "客户明确不会合作"}

func parseMobileCSV(input string) ([]MobileCustomer, error) {
	reader := csv.NewReader(strings.NewReader(strings.TrimPrefix(input, "\ufeff")))
	reader.FieldsPerRecord = 14
	header, err := reader.Read()
	if err != nil || strings.TrimSuffix(header[0], "*") != "公司名" || strings.TrimSuffix(header[13], "*") != "招聘地址" {
		return nil, errors.New("请使用14列客户导入模板")
	}
	var rows []MobileCustomer
	for {
		row, err := reader.Read()
		if err == io.EOF {
			return rows, nil
		}
		if err != nil {
			return nil, err
		}
		if len(rows) >= 500 {
			return nil, errors.New("每批最多导入500条")
		}
		for i := range row {
			row[i] = strings.TrimSpace(row[i])
		}
		stage := slices.Index(mobileStages, row[9]) + 1
		if stage == 0 && row[9] != "" {
			stage = -1
		}
		rows = append(rows, MobileCustomer{Company: row[0], Mobile: row[4], Stage: stage, Profile: models.SalesProfile{
			Shop: row[1], Brand: row[2], Boss: row[3], Wechat: row[5], KPName: row[6], KPPhone: row[7], KPWechat: row[8],
			CustomerType: row[10], Demand: row[11], RegAddress: row[12], HireAddress: row[13],
		}})
	}
}
