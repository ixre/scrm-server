package acquisition

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"time"
)

// BaseURL is set only by the operator, and can point at their own SearXNG instance.
type WebSearch struct{ BaseURL string }

func (w *WebSearch) Search(ctx context.Context, publicQuery string) ([]Evidence, error) {
	if len(publicQuery) == 0 || len(publicQuery) > 512 {
		return nil, errors.New("公开查询词无效")
	}
	u, err := url.Parse(w.BaseURL)
	if err != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") || u.User != nil {
		return nil, errors.New("搜索服务未配置")
	}
	query := u.Query()
	query.Set("q", publicQuery)
	query.Set("format", "json")
	u.RawQuery = query.Encode()
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	client := &http.Client{Transport: &http.Transport{Proxy: nil}, CheckRedirect: func(*http.Request, []*http.Request) error { return errors.New("搜索服务禁止重定向") }}
	req, err := http.NewRequestWithContext(ctx, "GET", u.String(), nil)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, errors.New("公开搜索不可用")
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, errors.New("公开搜索返回失败")
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, (1<<20)+1))
	if err != nil {
		return nil, err
	}
	if len(body) > 1<<20 {
		return nil, errBudget
	}
	var data struct {
		Results []struct {
			Title   string `json:"title"`
			Content string `json:"content"`
			URL     string `json:"url"`
		} `json:"results"`
	}
	if err = json.Unmarshal(body, &data); err != nil {
		return nil, errors.New("公开搜索格式错误")
	}
	out := []Evidence{}
	for _, r := range data.Results {
		if _, err := publicURL(r.URL); err != nil {
			continue
		}
		text := r.Title + " " + r.Content
		if len(text) > 2000 {
			text = text[:2000]
		}
		hash := sha256.Sum256([]byte(r.URL))
		out = append(out, Evidence{ID: "web:" + hex.EncodeToString(hash[:]), Source: "public_search", URL: r.URL, Text: text, CapturedAt: time.Now()})
		if len(out) == 5 {
			break
		}
	}
	return out, nil
}
