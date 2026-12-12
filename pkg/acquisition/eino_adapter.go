package acquisition

import (
	"context"
	"errors"
	"github.com/cloudwego/eino-ext/components/model/openai"
	"net/http"
	"net/url"
	"os"
	"time"
)

type ModelConfig struct {
	Enabled      bool
	BaseURL      string
	APIKeyEnv    string
	Model        string
	Version      string
	WebSearchURL string
}

func NewRuntime(ctx context.Context, c ModelConfig) (*Runtime, error) {
	if !c.Enabled {
		return nil, nil
	}
	key := os.Getenv(c.APIKeyEnv)
	if key == "" || c.Model == "" || c.Version == "" {
		return nil, errors.New("模型配置不完整")
	}
	u, err := url.Parse(c.BaseURL)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil {
		return nil, errors.New("模型服务须配置HTTPS地址")
	}
	tokens := 4096
	// Operator-owned model endpoint; no tenant supplied URLs, proxies or redirects.
	client := &http.Client{Timeout: 30 * time.Second, Transport: &http.Transport{Proxy: nil}, CheckRedirect: func(*http.Request, []*http.Request) error { return errors.New("模型服务不接受重定向") }}
	cm, err := openai.NewChatModel(ctx, &openai.ChatModelConfig{APIKey: key, BaseURL: c.BaseURL, Model: c.Model, MaxTokens: &tokens, HTTPClient: client})
	if err != nil {
		return nil, errors.New("无法初始化模型适配器")
	}
	r := &Runtime{Model: cm, ModelVersion: c.Model + ":" + c.Version}
	if c.WebSearchURL != "" {
		r.Search = &WebSearch{BaseURL: c.WebSearchURL}
	}
	return r, nil
}
