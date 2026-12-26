package extsource

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	DefaultMaxFeedBytes     = 4 * 1024 * 1024
	DefaultMaxCoverBytes    = 2 * 1024 * 1024
	DefaultMaxDownloadBytes = 50_000_000
	UserAgent               = "TokenLibrary/1.0 (+https://github.com/liuzeyu4201/TokenLibrary)"
)

var (
	prefixCGNAT      = netip.MustParsePrefix("100.64.0.0/10")
	prefixBenchmark  = netip.MustParsePrefix("198.18.0.0/15")
	prefixThisNet    = netip.MustParsePrefix("0.0.0.0/8")
	prefixReservedV4 = netip.MustParsePrefix("240.0.0.0/4")

	streamBufPool = sync.Pool{
		New: func() any {
			b := make([]byte, 64*1024)
			return &b
		},
	}
)

type HTTPPolicy struct {
	AllowLANCIDRs    []netip.Prefix
	ProxyURL         *url.URL
	MaxFeedBytes     int64
	MaxCoverBytes    int64
	MaxDownloadBytes int64
	HeaderTimeout    time.Duration
	DownloadTimeout  time.Duration
	IdleReadTimeout  time.Duration
}

func ParsePolicy(allowCIDRs []string, proxyRaw string, maxDownload int64) (HTTPPolicy, error) {
	p := HTTPPolicy{
		MaxFeedBytes:     DefaultMaxFeedBytes,
		MaxCoverBytes:    DefaultMaxCoverBytes,
		MaxDownloadBytes: maxDownload,
		HeaderTimeout:    30 * time.Second,
		DownloadTimeout:  15 * time.Minute,
		IdleReadTimeout:  60 * time.Second,
	}
	if p.MaxDownloadBytes <= 0 {
		p.MaxDownloadBytes = DefaultMaxDownloadBytes
	}
	for _, raw := range allowCIDRs {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			continue
		}
		if strings.Contains(raw, "/") {
			pfx, err := netip.ParsePrefix(raw)
			if err != nil {
				return p, fmt.Errorf("invalid allow CIDR %q: %w", raw, err)
			}
			p.AllowLANCIDRs = append(p.AllowLANCIDRs, pfx)
		} else {
			addr, err := netip.ParseAddr(raw)
			if err != nil {
				return p, fmt.Errorf("invalid allow IP %q: %w", raw, err)
			}
			addr = addr.Unmap()
			bits := 128
			if addr.Is4() {
				bits = 32
			}
			p.AllowLANCIDRs = append(p.AllowLANCIDRs, netip.PrefixFrom(addr, bits))
		}
	}
	if strings.TrimSpace(proxyRaw) != "" {
		u, err := url.Parse(strings.TrimSpace(proxyRaw))
		if err != nil || u.Host == "" {
			return p, fmt.Errorf("invalid proxy URL")
		}
		p.ProxyURL = u
	}
	return p, nil
}

type SafeClient struct {
	Policy    HTTPPolicy
	direct    *http.Client
	proxied   *http.Client
	rawDialer *net.Dialer
}

func NewSafeClient(policy HTTPPolicy) *SafeClient {
	if policy.MaxFeedBytes <= 0 {
		policy.MaxFeedBytes = DefaultMaxFeedBytes
	}
	if policy.MaxCoverBytes <= 0 {
		policy.MaxCoverBytes = DefaultMaxCoverBytes
	}
	if policy.MaxDownloadBytes <= 0 {
		policy.MaxDownloadBytes = DefaultMaxDownloadBytes
	}
	if policy.HeaderTimeout <= 0 {
		policy.HeaderTimeout = 30 * time.Second
	}
	if policy.DownloadTimeout <= 0 {
		policy.DownloadTimeout = 15 * time.Minute
	}
	sc := &SafeClient{
		Policy:    policy,
		rawDialer: &net.Dialer{Timeout: 15 * time.Second, KeepAlive: 30 * time.Second},
	}
	directTransport := &http.Transport{
		DialContext:           sc.safeDialContext,
		ForceAttemptHTTP2:     true,
		MaxIdleConns:          16,
		IdleConnTimeout:       60 * time.Second,
		TLSHandshakeTimeout:   15 * time.Second,
		ResponseHeaderTimeout: policy.HeaderTimeout,
		ExpectContinueTimeout: 2 * time.Second,
	}
	sc.direct = &http.Client{
		Transport:     directTransport,
		CheckRedirect: sc.checkRedirect,
	}
	if policy.ProxyURL != nil {
		proxiedTransport := &http.Transport{
			Proxy:                 http.ProxyURL(policy.ProxyURL),
			DialContext:           sc.rawDialer.DialContext,
			ForceAttemptHTTP2:     true,
			MaxIdleConns:          16,
			IdleConnTimeout:       60 * time.Second,
			TLSHandshakeTimeout:   15 * time.Second,
			ResponseHeaderTimeout: policy.HeaderTimeout,
			ExpectContinueTimeout: 2 * time.Second,
		}
		sc.proxied = &http.Client{
			Transport:     proxiedTransport,
			CheckRedirect: sc.checkRedirect,
		}
	}
	return sc
}

func (c *SafeClient) isExplicitlyAllowed(addr netip.Addr) bool {
	addr = addr.Unmap()
	for _, pfx := range c.Policy.AllowLANCIDRs {
		if pfx.Contains(addr) {
			return true
		}
	}
	return false
}

func isBlockedAddr(addr netip.Addr) bool {
	addr = addr.Unmap()
	if !addr.IsValid() {
		return true
	}
	if addr.IsLoopback() || addr.IsPrivate() || addr.IsLinkLocalUnicast() ||
		addr.IsLinkLocalMulticast() || addr.IsMulticast() || addr.IsUnspecified() ||
		addr.IsInterfaceLocalMulticast() {
		return true
	}
	if addr.Is4() {
		if prefixCGNAT.Contains(addr) || prefixBenchmark.Contains(addr) ||
			prefixThisNet.Contains(addr) || prefixReservedV4.Contains(addr) {
			return true
		}
	}
	return false
}

func (c *SafeClient) isAllowedAddr(addr netip.Addr) bool {
	addr = addr.Unmap()
	if !addr.IsValid() {
		return false
	}
	if c.isExplicitlyAllowed(addr) {
		return true
	}
	return !isBlockedAddr(addr)
}

// ValidateURL performs static scheme/host validation before issuing requests or saving sources.
func (c *SafeClient) ValidateURL(raw string, allowHTTP bool) (*url.URL, error) {
	raw = strings.TrimSpace(raw)
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return nil, NewError(422, "INVALID_URL", "无效的书源地址", false, err)
	}
	if u.User != nil {
		return nil, NewError(422, "INVALID_URL", "书源地址不能内嵌用户名或密码，请使用认证字段填写", false, nil)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return nil, NewError(422, "INVALID_URL", "仅支持 http 或 https 书源地址", false, nil)
	}
	host := strings.TrimSpace(u.Hostname())
	if host == "" {
		return nil, NewError(422, "INVALID_URL", "无效的书源主机名", false, nil)
	}
	addr, err := netip.ParseAddr(host)
	isAllowedLAN := err == nil && c.isExplicitlyAllowed(addr)
	if scheme == "http" && !allowHTTP && !isAllowedLAN {
		return nil, NewError(422, "HTTPS_REQUIRED", "默认要求使用 HTTPS 书源；如需连接 HTTP 书源请在选项中显式开启允许 HTTP", false, nil)
	}
	if err == nil {
		if !c.isAllowedAddr(addr) {
			return nil, NewError(422, "SSRF_BLOCKED", "目标地址属于受限内网或回环地址，已被安全策略拦截", false, nil)
		}
	} else {
		lower := strings.ToLower(host)
		if lower == "localhost" || strings.HasSuffix(lower, ".localhost") || strings.HasSuffix(lower, ".internal") {
			// Only allow localhost if loopback is explicitly allowlisted (e.g. local LAN or test CIDR).
			if !c.isExplicitlyAllowed(netip.MustParseAddr("127.0.0.1")) {
				return nil, NewError(422, "SSRF_BLOCKED", "禁止访问本机回环或内部保留域名", false, nil)
			}
		}
	}
	return u, nil
}

func (c *SafeClient) verifyProxyTarget(ctx context.Context, u *url.URL) error {
	if c.proxied == nil || c.clientFor(u) != c.proxied {
		return nil
	}
	host := strings.TrimSpace(u.Hostname())
	if addr, err := netip.ParseAddr(host); err == nil {
		if !c.isAllowedAddr(addr) {
			return NewError(403, "SSRF_BLOCKED", "目标地址被安全策略拦截", false, nil)
		}
		return nil
	}
	// Best-effort local DNS check before handing CONNECT to an outbound proxy:
	// if local DNS resolves any blocked/internal IP, reject immediately.
	lookupCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	if ips, err := net.DefaultResolver.LookupNetIP(lookupCtx, "ip", host); err == nil {
		for _, ip := range ips {
			if !c.isAllowedAddr(ip) {
				return NewError(403, "SSRF_BLOCKED", "书源域名解析到受限内网地址，已被安全策略拦截", false, nil)
			}
		}
	}
	return nil
}

func (c *SafeClient) safeDialContext(ctx context.Context, network, address string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	if addr, parseErr := netip.ParseAddr(host); parseErr == nil {
		if !c.isAllowedAddr(addr) {
			return nil, NewError(403, "SSRF_BLOCKED", "目标地址被安全策略拦截", false, nil)
		}
		return c.rawDialer.DialContext(ctx, network, net.JoinHostPort(addr.Unmap().String(), port))
	}
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if err != nil {
		return nil, NewError(502, "UNREACHABLE", "无法解析书源域名", true, err)
	}
	if len(ips) == 0 {
		return nil, NewError(502, "UNREACHABLE", "书源域名无解析记录", true, nil)
	}
	// Reject if ANY resolved address is blocked (prevents dual-record / rebinding tricks).
	for _, ip := range ips {
		if !c.isAllowedAddr(ip) {
			return nil, NewError(403, "SSRF_BLOCKED", "书源域名解析到受限内网地址，已被安全策略拦截", false, nil)
		}
	}
	var lastErr error
	for _, ip := range ips {
		conn, dialErr := c.rawDialer.DialContext(ctx, network, net.JoinHostPort(ip.Unmap().String(), port))
		if dialErr == nil {
			return conn, nil
		}
		lastErr = dialErr
	}
	return nil, NewError(502, "UNREACHABLE", "连接外部书源失败", true, lastErr)
}

type redirectCtxKey struct{}

type redirectPolicy struct {
	allowHTTP bool
}

func (c *SafeClient) checkRedirect(req *http.Request, via []*http.Request) error {
	if len(via) >= 5 {
		return NewError(502, "TOO_MANY_REDIRECTS", "外部书源重定向次数过多", false, nil)
	}
	allowHTTP := false
	if rp, ok := req.Context().Value(redirectCtxKey{}).(redirectPolicy); ok {
		allowHTTP = rp.allowHTTP
	}
	if _, err := c.ValidateURL(req.URL.String(), allowHTTP); err != nil {
		return err
	}
	orig := via[0].URL
	if !strings.EqualFold(req.URL.Scheme, orig.Scheme) || !strings.EqualFold(req.URL.Host, orig.Host) {
		req.Header.Del("Authorization")
		req.Header.Del("Cookie")
	}
	return nil
}

func (c *SafeClient) clientFor(u *url.URL) *http.Client {
	if c.proxied == nil {
		return c.direct
	}
	// Keep allowlisted LAN hosts direct even when an outbound proxy is configured.
	host := u.Hostname()
	if addr, err := netip.ParseAddr(host); err == nil && c.isExplicitlyAllowed(addr) {
		return c.direct
	}
	if strings.HasSuffix(strings.ToLower(host), ".local") {
		return c.direct
	}
	return c.proxied
}

func applyAuth(req *http.Request, authType string, creds *Credentials) {
	if creds == nil {
		return
	}
	switch authType {
	case AuthBasic:
		if creds.Username != "" || creds.Password != "" {
			req.SetBasicAuth(creds.Username, creds.Password)
		}
	case AuthBearer:
		if strings.TrimSpace(creds.Token) != "" {
			req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(creds.Token))
		}
	}
}

type FetchResponse struct {
	Body        []byte
	ContentType string
	FinalURL    string
	StatusCode  int
}

func (c *SafeClient) FetchBytes(ctx context.Context, rawURL string, src Source, accept string, maxBytes int64) (FetchResponse, error) {
	u, err := c.ValidateURL(rawURL, src.Options.AllowHTTP)
	if err != nil {
		return FetchResponse{}, err
	}
	if err := c.verifyProxyTarget(ctx, u); err != nil {
		return FetchResponse{}, err
	}
	if maxBytes <= 0 {
		maxBytes = c.Policy.MaxFeedBytes
	}
	reqCtx := context.WithValue(ctx, redirectCtxKey{}, redirectPolicy{allowHTTP: src.Options.AllowHTTP})
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, u.String(), nil)
	if err != nil {
		return FetchResponse{}, NewError(422, "INVALID_URL", "构造请求失败", false, err)
	}
	req.Header.Set("User-Agent", UserAgent)
	if accept != "" {
		req.Header.Set("Accept", accept)
	}
	applyAuth(req, src.AuthType, src.Creds)

	resp, err := c.clientFor(u).Do(req)
	if err != nil {
		return FetchResponse{}, classifyNetError(err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
		return FetchResponse{}, NewError(502, "UNAUTHORIZED_SOURCE", "外部书源拒绝访问，请检查书源认证信息", false, nil)
	}
	if resp.StatusCode == http.StatusTooManyRequests {
		return FetchResponse{}, NewError(502, "RATE_LIMITED", "外部书源请求过于频繁，请稍后再试", true, nil)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return FetchResponse{}, NewError(502, "UPSTREAM_ERROR", fmt.Sprintf("外部书源返回 HTTP %d", resp.StatusCode), resp.StatusCode >= 500, nil)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
	if err != nil {
		return FetchResponse{}, classifyNetError(err)
	}
	if int64(len(data)) > maxBytes {
		return FetchResponse{}, NewError(502, "TOO_LARGE", "外部书源响应体超过安全上限", false, nil)
	}
	finalURL := u.String()
	if resp.Request != nil && resp.Request.URL != nil {
		finalURL = resp.Request.URL.String()
	}
	return FetchResponse{
		Body:        data,
		ContentType: resp.Header.Get("Content-Type"),
		FinalURL:    finalURL,
		StatusCode:  resp.StatusCode,
	}, nil
}

type StreamResult struct {
	Size        int64
	SHA256      [32]byte
	ContentType string
	FinalURL    string
}

type ProgressFunc func(downloaded int64, total *int64)

func (c *SafeClient) DownloadToFile(ctx context.Context, rawURL string, src Source, destPath string, maxBytes int64, onProgress ProgressFunc) (StreamResult, error) {
	u, err := c.ValidateURL(rawURL, src.Options.AllowHTTP)
	if err != nil {
		return StreamResult{}, err
	}
	if err := c.verifyProxyTarget(ctx, u); err != nil {
		return StreamResult{}, err
	}
	if maxBytes <= 0 {
		maxBytes = c.Policy.MaxDownloadBytes
	}
	dlCtx, cancel := context.WithTimeout(ctx, c.Policy.DownloadTimeout)
	defer cancel()
	reqCtx := context.WithValue(dlCtx, redirectCtxKey{}, redirectPolicy{allowHTTP: src.Options.AllowHTTP})
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, u.String(), nil)
	if err != nil {
		return StreamResult{}, NewError(422, "INVALID_URL", "无效的下载地址", false, err)
	}
	req.Header.Set("User-Agent", UserAgent)
	req.Header.Set("Accept-Encoding", "identity")
	applyAuth(req, src.AuthType, src.Creds)

	resp, err := c.clientFor(u).Do(req)
	if err != nil {
		return StreamResult{}, classifyNetError(err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
		return StreamResult{}, NewError(502, "UNAUTHORIZED_SOURCE", "外部书源拒绝下载，请检查书源认证信息", false, nil)
	}
	if resp.StatusCode == http.StatusTooManyRequests {
		return StreamResult{}, NewError(502, "RATE_LIMITED", "外部书源限流，请稍后重试", true, nil)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return StreamResult{}, NewError(502, "UPSTREAM_ERROR", fmt.Sprintf("下载失败（HTTP %d）", resp.StatusCode), resp.StatusCode >= 500, nil)
	}
	var total *int64
	if resp.ContentLength > 0 {
		if resp.ContentLength > maxBytes {
			return StreamResult{}, NewError(413, "TOO_LARGE", fmt.Sprintf("文件超过大小上限（最大 %d MB）", maxBytes/1_000_000), false, nil)
		}
		v := resp.ContentLength
		total = &v
	}

	f, err := os.OpenFile(destPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0640)
	if err != nil {
		return StreamResult{}, NewError(500, "STORAGE_ERROR", "无法创建临时下载文件", true, err)
	}
	defer f.Close()

	hasher := sha256.New()
	bufPtr := streamBufPool.Get().(*[]byte)
	defer streamBufPool.Put(bufPtr)
	buf := *bufPtr

	var written int64
	lastReport := time.Time{}
	var lastBytes int64
	if onProgress != nil {
		onProgress(0, total)
	}

	var idleTimer *time.Timer
	idleTimedOut := false
	if c.Policy.IdleReadTimeout > 0 {
		idleTimer = time.AfterFunc(c.Policy.IdleReadTimeout, func() {
			idleTimedOut = true
			cancel()
		})
		defer idleTimer.Stop()
	}

	reader := io.LimitReader(resp.Body, maxBytes+1)
	for {
		n, readErr := reader.Read(buf)
		if n > 0 {
			if idleTimer != nil {
				idleTimer.Reset(c.Policy.IdleReadTimeout)
			}
			written += int64(n)
			if written > maxBytes {
				return StreamResult{}, NewError(413, "TOO_LARGE", fmt.Sprintf("文件超过大小上限（最大 %d MB）", maxBytes/1_000_000), false, nil)
			}
			if _, werr := f.Write(buf[:n]); werr != nil {
				return StreamResult{}, NewError(500, "STORAGE_ERROR", "写入临时下载文件失败", true, werr)
			}
			_, _ = hasher.Write(buf[:n])
			if onProgress != nil && (written-lastBytes >= 256*1024 || time.Since(lastReport) >= 500*time.Millisecond) {
				onProgress(written, total)
				lastReport = time.Now()
				lastBytes = written
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			if idleTimedOut {
				return StreamResult{}, NewError(504, "TIMEOUT", "下载连接长时间无数据传输，已自动中断", true, readErr)
			}
			return StreamResult{}, classifyNetError(readErr)
		}
	}
	if written == 0 {
		return StreamResult{}, NewError(502, "EMPTY_FILE", "外部书源返回了空文件", true, nil)
	}
	if err := f.Sync(); err != nil {
		return StreamResult{}, NewError(500, "STORAGE_ERROR", "落盘同步失败", true, err)
	}
	if onProgress != nil {
		onProgress(written, total)
	}
	var sum [32]byte
	copy(sum[:], hasher.Sum(nil))
	finalURL := u.String()
	if resp.Request != nil && resp.Request.URL != nil {
		finalURL = resp.Request.URL.String()
	}
	return StreamResult{
		Size:        written,
		SHA256:      sum,
		ContentType: resp.Header.Get("Content-Type"),
		FinalURL:    finalURL,
	}, nil
}

func classifyNetError(err error) error {
	var te *TypedError
	if errors.As(err, &te) {
		return te
	}
	if errors.Is(err, context.Canceled) {
		return NewError(499, "CANCELLED", "下载已取消", false, err)
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return NewError(504, "TIMEOUT", "连接外部书源超时", true, err)
	}
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		return NewError(504, "TIMEOUT", "外部书源响应超时", true, err)
	}
	return NewError(502, "UNREACHABLE", "无法连接外部书源", true, err)
}
