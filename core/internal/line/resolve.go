package line

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"time"
)

// Keep DNS in the same routing domain as HTTPS. Never call the default
// resolver, including for the DNS server itself.
func (w WiFi) Resolve(ctx context.Context, host string) ([]netip.Addr, error) {
	if !validName(host) {
		return nil, errors.New("无效域名")
	}
	transport := &http.Transport{
		Proxy: nil, DisableKeepAlives: true,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return w.Dial(ctx, Target)
		},
		TLSClientConfig:        &tls.Config{ServerName: "cloudflare-dns.com", MinVersion: tls.VersionTLS12},
		MaxResponseHeaderBytes: 16384,
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 4 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	req, err := http.NewRequestWithContext(ctx, "GET", "https://cloudflare-dns.com/dns-query?type=A&name="+url.QueryEscape(host), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/dns-json")
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, errors.New("DNS 服务不可用")
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, 65537))
	if err != nil || len(data) > 65536 {
		return nil, errors.New("DNS 响应无效")
	}
	return parseAnswers(host, data)
}

func validName(s string) bool {
	if len(s) > 253 || !strings.Contains(s, ".") || strings.HasSuffix(s, ".local") || strings.HasSuffix(s, ".localhost") {
		return false
	}
	for _, part := range strings.Split(s, ".") {
		if len(part) == 0 || len(part) > 63 || part[0] == '-' || part[len(part)-1] == '-' {
			return false
		}
		for _, c := range part {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
				return false
			}
		}
	}
	return true
}

var reserved = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"), netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"), netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("192.88.99.0/24"), netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"), netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"),
}

func Public(ip netip.Addr) bool {
	if !ip.Is4() || !ip.IsGlobalUnicast() || ip.IsPrivate() {
		return false
	}
	for _, block := range reserved {
		if block.Contains(ip) {
			return false
		}
	}
	return true
}

func parseAnswers(host string, raw []byte) ([]netip.Addr, error) {
	type record struct {
		Name string
		Type int
		Data string
	}
	var r struct {
		Status           *int
		TC               bool
		Question, Answer []record
	}
	if json.Unmarshal(raw, &r) != nil || r.Status == nil || *r.Status != 0 || r.TC || len(r.Question) != 1 || r.Question[0].Type != 1 ||
		!strings.EqualFold(strings.TrimSuffix(r.Question[0].Name, "."), host) {
		return nil, errors.New("DNS 查询不匹配")
	}
	var addresses []netip.Addr
	for _, ans := range r.Answer {
		if ans.Type != 1 {
			continue
		}
		ip, err := netip.ParseAddr(ans.Data)
		if err != nil || !Public(ip) {
			return nil, errors.New("拒绝非公网目标")
		}
		addresses = append(addresses, ip)
	}
	if len(addresses) == 0 {
		return nil, errors.New("域名无可用 IPv4")
	}
	return addresses, nil
}

func HTTPSAddress(target string) (string, error) {
	host, p, err := net.SplitHostPort(target)
	if err != nil || p != "443" {
		return "", errors.New("仅允许 HTTPS 443")
	}
	host = strings.ToLower(host)
	if ip, e := netip.ParseAddr(host); e == nil {
		if !Public(ip) {
			return "", errors.New("拒绝非公网目标")
		}
	} else if !validName(host) {
		return "", errors.New("无效目标")
	}
	return host, nil
}

func (w WiFi) DialHTTPS(ctx context.Context, target string) (net.Conn, error) {
	host, err := HTTPSAddress(target)
	if err != nil {
		return nil, err
	}
	if ip, e := netip.ParseAddr(host); e == nil {
		return w.Dial(ctx, net.JoinHostPort(ip.String(), "443"))
	}
	addresses, err := w.Resolve(ctx, host)
	if err != nil {
		return nil, err
	}
	for _, ip := range addresses {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		var c net.Conn
		c, err = w.Dial(ctx, net.JoinHostPort(ip.String(), "443"))
		if err == nil {
			return c, nil
		}
	}
	return nil, err
}
