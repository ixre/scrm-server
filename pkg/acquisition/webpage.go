package acquisition

import (
	"context"
	"errors"
	"golang.org/x/net/html"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"
)

func publicIP(ip net.IP) bool {
	if ip == nil || !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast() {
		return false
	}
	for _, cidr := range []string{"0.0.0.0/8", "100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4", "2001:db8::/32", "2001::/32", "2002::/16", "64:ff9b::/96"} {
		_, block, _ := net.ParseCIDR(cidr)
		if block.Contains(ip) {
			return false
		}
	}
	return true
}
func validateAddresses(addresses []net.IPAddr) error {
	if len(addresses) == 0 {
		return errors.New("无公开IP")
	}
	for _, a := range addresses {
		if !publicIP(a.IP) {
			return errors.New("禁止访问非公开地址")
		}
	}
	return nil
}
func publicURL(address string) (*url.URL, error) {
	u, err := url.Parse(address)
	if err != nil || u.Hostname() == "" || u.User != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Opaque != "" {
		return nil, errors.New("仅支持公开HTTP(S)网页")
	}
	if p := u.Port(); p != "" && !(u.Scheme == "https" && p == "443") && !(u.Scheme == "http" && p == "80") {
		return nil, errors.New("禁止非标准端口")
	}
	if ip := net.ParseIP(u.Hostname()); ip != nil && !publicIP(ip) {
		return nil, errors.New("禁止非公开地址")
	}
	return u, nil
}
func ReadWebpage(ctx context.Context, address string) (string, error) {
	u, err := publicURL(address)
	if err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	transport := &http.Transport{Proxy: nil, DisableKeepAlives: true, DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
		host, port, err := net.SplitHostPort(addr)
		if err != nil {
			return nil, err
		}
		addresses, err := net.DefaultResolver.LookupIPAddr(ctx, host)
		if err != nil {
			return nil, err
		}
		if err = validateAddresses(addresses); err != nil {
			return nil, err
		}
		// Pin the validated resolution to the socket. Never resolve the hostname again.
		return (&net.Dialer{Timeout: 8 * time.Second}).DialContext(ctx, "tcp", net.JoinHostPort(addresses[0].IP.String(), port))
	}}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) > 2 {
			return errors.New("重定向超过2次")
		}
		_, err := publicURL(req.URL.String())
		return err
	}}
	req, err := http.NewRequestWithContext(ctx, "GET", u.String(), nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "SCRM-PublicResearch/1.0")
	req.Header.Set("Accept", "text/html,text/plain")
	resp, err := client.Do(req)
	if err != nil {
		return "", errors.New("公开网页读取失败")
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return "", errors.New("公开网页未成功返回")
	}
	typ := strings.ToLower(resp.Header.Get("Content-Type"))
	if !strings.HasPrefix(typ, "text/html") && !strings.HasPrefix(typ, "text/plain") {
		return "", errors.New("不支持的网页格式")
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, (1<<20)+1))
	if err != nil {
		return "", err
	}
	if len(body) > 1<<20 {
		return "", errors.New("网页超过1 MiB")
	}
	text := string(body)
	if strings.HasPrefix(typ, "text/html") {
		var b strings.Builder
		tokenizer := html.NewTokenizer(strings.NewReader(text))
		blocked := 0
		for {
			kind := tokenizer.Next()
			if kind == html.ErrorToken {
				if tokenizer.Err() != io.EOF {
					return "", tokenizer.Err()
				}
				break
			}
			token := tokenizer.Token()
			if kind == html.StartTagToken && (token.Data == "script" || token.Data == "style" || token.Data == "noscript") {
				blocked++
			}
			if kind == html.EndTagToken && (token.Data == "script" || token.Data == "style" || token.Data == "noscript") && blocked > 0 {
				blocked--
			}
			if kind == html.TextToken && blocked == 0 {
				b.WriteString(token.Data)
				b.WriteByte(' ')
			}
		}
		text = b.String()
	}
	text = strings.Join(strings.Fields(text), " ")
	if len(text) > 12000 {
		text = text[:12000]
		for !utf8.ValidString(text) {
			text = text[:len(text)-1]
		}
	}
	return text, ctx.Err()
}
