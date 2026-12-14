package services

import (
	"bytes"
	"context"
	q "core/app/requests"
	"encoding/base64"
	"encoding/csv"
	"encoding/json"
	"errors"
	"github.com/xuri/excelize/v2"
	"golang.org/x/text/encoding/simplifiedchinese"
	"io"
	"path/filepath"
	"strings"
	"unicode/utf8"
)

type AcquisitionFileResult struct {
	Rows []q.AcquisitionImportRow `json:"rows"`
}

func (s *AcquisitionService) ParseImportFile(ctx context.Context, in q.AcquisitionFileRequest) (out AcquisitionFileResult, err error) {
	if err = requireAcquisition(ctx, true); err != nil {
		return
	}
	if len(in.DataBase64) > base64.StdEncoding.EncodedLen(1<<20) || len(in.FileName) > 255 {
		return out, errors.New("文件不能超过1 MiB")
	}
	data, err := base64.StdEncoding.DecodeString(in.DataBase64)
	if err != nil || len(data) > 1<<20 {
		return out, errors.New("文件内容无效或过大")
	}
	records := [][]string{}
	switch strings.ToLower(filepath.Ext(in.FileName)) {
	case ".csv":
		if !utf8.Valid(data) {
			data, err = simplifiedchinese.GB18030.NewDecoder().Bytes(data)
			if err != nil {
				return out, errors.New("CSV编码无效")
			}
		}
		reader := csv.NewReader(bytes.NewReader(data))
		reader.FieldsPerRecord = -1
		for {
			row, e := reader.Read()
			if e == io.EOF {
				break
			}
			if e != nil {
				return out, errors.New("CSV格式无效，请检查引号和分隔符")
			}
			records = append(records, row)
			if len(records) > 201 {
				return out, errors.New("每批最多200行数据")
			}
		}
	case ".xlsx":
		book, e := excelize.OpenReader(bytes.NewReader(data), excelize.Options{UnzipSizeLimit: 5 << 20, UnzipXMLSizeLimit: 2 << 20})
		if e != nil {
			return out, errors.New("XLSX无效或解压内容过大")
		}
		defer book.Close()
		sheets := book.GetSheetList()
		if len(sheets) == 0 {
			return out, errors.New("工作簿没有数据表")
		}
		rows, e := book.Rows(sheets[0])
		if e != nil {
			return out, errors.New("工作表不可读取")
		}
		defer rows.Close()
		for rows.Next() {
			values, e := rows.Columns(excelize.Options{RawCellValue: true})
			if e != nil {
				return out, errors.New("单元格不可读取")
			}
			records = append(records, values)
			if len(records) > 201 {
				return out, errors.New("每批最多200行数据")
			}
		}
		if e = rows.Error(); e != nil {
			return out, errors.New("工作表读取失败")
		}
	default:
		return out, errors.New("请选择CSV或XLSX文件")
	}
	nonempty := [][]string{}
	for _, record := range records {
		if strings.TrimSpace(strings.Join(record, "")) != "" {
			nonempty = append(nonempty, record)
		}
	}
	records = nonempty
	if len(records) == 0 {
		return out, errors.New("文件没有数据")
	}
	positions := map[string]int{"name": 0, "address": 1, "phone": 2, "entity_kind": 3, "source_id": 4}
	aliases := map[string]string{"名称": "name", "企业名称": "name", "商家名称": "name", "name": "name", "地址": "address", "经营地址": "address", "address": "address", "电话": "phone", "联系电话": "phone", "手机号": "phone", "phone": "phone", "类型": "entity_kind", "主体类型": "entity_kind", "entity_kind": "entity_kind", "来源ID": "source_id", "来源编号": "source_id", "source_id": "source_id"}
	first := strings.TrimSpace(strings.TrimPrefix(records[0][0], "\ufeff"))
	if aliases[first] == "name" {
		positions = map[string]int{}
		for i, v := range records[0] {
			if key := aliases[strings.TrimSpace(strings.TrimPrefix(v, "\ufeff"))]; key != "" {
				positions[key] = i
			}
		}
		records = records[1:]
	}
	out.Rows = []q.AcquisitionImportRow{}
	for _, record := range records {
		if strings.TrimSpace(strings.Join(record, "")) == "" {
			continue
		}
		value := func(key string) string {
			position, ok := positions[key]
			if !ok || position >= len(record) {
				return ""
			}
			return strings.TrimSpace(record[position])
		}
		row := q.AcquisitionImportRow{Name: value("name"), Address: value("address"), Phone: value("phone"), EntityKind: value("entity_kind"), SourceID: value("source_id")}
		out.Rows = append(out.Rows, row)
	}
	if len(out.Rows) < 1 || len(out.Rows) > 200 {
		return out, errors.New("每批1至200行")
	}
	raw, _ := json.Marshal(out.Rows)
	if len(raw) > 1<<20 {
		return AcquisitionFileResult{}, errors.New("解析后的数据不能超过1 MiB")
	}
	return out, ctx.Err()
}
