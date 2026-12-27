package core

import (
	"errors"
	"net/http"
	"net/url"
	"strings"
	"sync"
)

// 手动过 Cloudflare 验证后回传的 Cookie（cf_clearance 等）：
// 按站点主域名保存，模块请求（指纹/普通两路）自动带上，
// 否则用户在 WebView 点完验证，核心请求还是「新访客」照样 403。
var verifiedCookies = struct {
	sync.Mutex
	byDomain map[string]map[string]string
}{byDomain: map[string]map[string]string{}}

// verifiedDomain 主域名粗判：最后两段（与 sameSiteHost 同口径）。
func verifiedDomain(hostname string) string {
	hostname = strings.ToLower(strings.TrimSuffix(strings.TrimSpace(hostname), "."))
	parts := strings.Split(hostname, ".")
	if len(parts) < 2 {
		return hostname
	}
	return parts[len(parts)-2] + "." + parts[len(parts)-1]
}

func setVerifiedCookies(rawURL, cookieHeader string) error {
	parsed, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || parsed.Hostname() == "" ||
		(parsed.Scheme != "https" && parsed.Scheme != "http") {
		return errors.New("验证地址无效")
	}
	if len(cookieHeader) > 8192 {
		return errors.New("验证 Cookie 过长")
	}
	domain := verifiedDomain(parsed.Hostname())
	verifiedCookies.Lock()
	defer verifiedCookies.Unlock()
	jar := verifiedCookies.byDomain[domain]
	if jar == nil {
		jar = map[string]string{}
		verifiedCookies.byDomain[domain] = jar
	}
	for _, pair := range strings.Split(cookieHeader, ";") {
		name, value, ok := strings.Cut(strings.TrimSpace(pair), "=")
		if ok && name != "" && value != "" && len(name) <= 128 {
			jar[name] = value
		}
	}
	if len(jar) == 0 {
		delete(verifiedCookies.byDomain, domain)
	}
	return nil
}

// verifiedCookieHeader 返回该主机应带的验证 Cookie；
// 与请求自带 Cookie 合并时同名以验证 Cookie 为准（cf_clearance
// 必须是刚过验证的那份）。
func verifiedCookieHeader(hostname string) string {
	verifiedCookies.Lock()
	defer verifiedCookies.Unlock()
	jar := verifiedCookies.byDomain[verifiedDomain(hostname)]
	if len(jar) == 0 {
		return ""
	}
	pairs := make([]string, 0, len(jar))
	for name, value := range jar {
		pairs = append(pairs, name+"="+value)
	}
	return strings.Join(pairs, "; ")
}

func mergeVerifiedCookies(existing, hostname string) string {
	verified := verifiedCookieHeader(hostname)
	if verified == "" {
		return existing
	}
	seen := map[string]bool{}
	merged := []string{}
	for _, pair := range strings.Split(verified, ";") {
		pair = strings.TrimSpace(pair)
		if name, _, ok := strings.Cut(pair, "="); ok {
			seen[name] = true
			merged = append(merged, pair)
		}
	}
	for _, pair := range strings.Split(existing, ";") {
		pair = strings.TrimSpace(pair)
		if pair == "" {
			continue
		}
		if name, _, ok := strings.Cut(pair, "="); ok && seen[name] {
			continue
		}
		merged = append(merged, pair)
	}
	return strings.Join(merged, "; ")
}

// applyVerifiedCookies 给普通路请求克隆一份带验证 Cookie 的副本。
func applyVerifiedCookies(request *http.Request) *http.Request {
	merged := mergeVerifiedCookies(request.Header.Get("Cookie"), request.URL.Hostname())
	if merged == request.Header.Get("Cookie") {
		return request
	}
	clone := request.Clone(request.Context())
	clone.Header.Set("Cookie", merged)
	return clone
}
