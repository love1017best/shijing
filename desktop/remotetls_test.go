package main

import (
	"bufio"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestRemoteTLSPersistenceAndRotation(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	rt1, err := loadOrCreateRemoteTLS(dir)
	if err != nil {
		t.Fatalf("首次生成证书失败: %v", err)
	}
	if len(rt1.fingerprint) != 64 {
		t.Fatalf("指纹长度异常: %q", rt1.fingerprint)
	}
	rt2, err := loadOrCreateRemoteTLS(dir)
	if err != nil {
		t.Fatalf("二次加载证书失败: %v", err)
	}
	if rt1.fingerprint != rt2.fingerprint {
		t.Fatalf("同一数据目录重启后指纹变化: %s != %s", rt1.fingerprint, rt2.fingerprint)
	}
	// 证书损坏时应自动重新签发
	if err := os.WriteFile(filepath.Join(dir, remoteTLSCertFile), []byte("corrupt"), 0o600); err != nil {
		t.Fatal(err)
	}
	rt3, err := loadOrCreateRemoteTLS(dir)
	if err != nil {
		t.Fatalf("损坏后重建证书失败: %v", err)
	}
	if rt3.fingerprint == rt1.fingerprint || len(rt3.fingerprint) != 64 {
		t.Fatalf("损坏后未重新生成有效证书: %q", rt3.fingerprint)
	}
}

func TestRemoteDualProtocolHTTPSAndHTTP2(t *testing.T) {
	h := newRemoteHarness(t)
	fp := h.remote.tlsFingerprint()
	if len(fp) != 64 {
		t.Fatalf("remoteServer 未生成 TLS 指纹: %q", fp)
	}

	// 1. 同一端口下明文 HTTP 兼容（旧版客户端与首次迁移）
	code, info := h.do(t, "GET", "/api/info", "", nil)
	if code != 200 {
		t.Fatalf("HTTP /api/info 状态码 = %d", code)
	}
	if got, _ := info["tls_fp"].(string); got != fp {
		t.Fatalf("HTTP /api/info tls_fp = %q, want %q", got, fp)
	}

	// 2. 同一端口下 HTTPS + 证书指纹钉扎 + HTTP/2 自动协商
	httpsClient := &http.Client{
		Timeout: 5 * time.Second,
		Transport: &http.Transport{
			ForceAttemptHTTP2: true,
			TLSClientConfig: &tls.Config{
				InsecureSkipVerify: true, // 由下方 VerifyConnection 严格校验叶证书 SHA-256 指纹
				VerifyConnection: func(cs tls.ConnectionState) error {
					if len(cs.PeerCertificates) == 0 {
						return errors.New("missing peer cert")
					}
					if got := certFingerprintSHA256(cs.PeerCertificates[0].Raw); got != fp {
						return fmt.Errorf("fingerprint mismatch: %s != %s", got, fp)
					}
					return nil
				},
			},
		},
	}
	httpsBase := strings.Replace(h.base, "http://", "https://", 1)
	resp, err := httpsClient.Get(httpsBase + "/api/info")
	if err != nil {
		t.Fatalf("HTTPS /api/info 失败: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("HTTPS /api/info 状态码 = %d", resp.StatusCode)
	}
	if resp.Proto != "HTTP/2.0" {
		t.Fatalf("HTTPS 未协商 HTTP/2，实际协议 = %s", resp.Proto)
	}
	var body map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		t.Fatalf("解析 HTTPS 响应失败: %v", err)
	}
	if got, _ := body["tls_fp"].(string); got != fp {
		t.Fatalf("HTTPS /api/info tls_fp = %q, want %q", got, fp)
	}

	// 3. 慢连接不阻塞其他正常连接
	addr := strings.TrimPrefix(h.base, "http://")
	slow, err := net.DialTimeout("tcp", addr, time.Second)
	if err != nil {
		t.Fatalf("建立慢连接失败: %v", err)
	}
	defer slow.Close()
	resp2, err := httpsClient.Get(httpsBase + "/api/info")
	if err != nil {
		t.Fatalf("存在慢连接时正常 HTTPS 请求被阻塞: %v", err)
	}
	_ = resp2.Body.Close()
}

// TestRemoteHTTP2SSEKeepAliveDoesNotTimeout 验证 HTTP/2 下的 SSE 长连接在写超时小于保活间隔时不会被服务端流级写超时掐断。
func TestRemoteHTTP2SSEKeepAliveDoesNotTimeout(t *testing.T) {
	h := newRemoteHarness(t)
	h.remote.mu.Lock()
	h.remote.sseWriteTimeout = 100 * time.Millisecond
	h.remote.sseKeepAlive = 260 * time.Millisecond
	h.remote.mu.Unlock()

	token := h.pair(t, "测试机")
	fp := h.remote.tlsFingerprint()
	httpsClient := &http.Client{
		Transport: &http.Transport{
			ForceAttemptHTTP2: true,
			TLSClientConfig: &tls.Config{
				InsecureSkipVerify: true,
				VerifyConnection: func(cs tls.ConnectionState) error {
					if len(cs.PeerCertificates) == 0 {
						return errors.New("missing peer cert")
					}
					if got := certFingerprintSHA256(cs.PeerCertificates[0].Raw); got != fp {
						return fmt.Errorf("fingerprint mismatch: %s != %s", got, fp)
					}
					return nil
				},
			},
		},
	}
	httpsBase := strings.Replace(h.base, "http://", "https://", 1)
	req, err := http.NewRequest("GET", httpsBase+"/api/events", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := httpsClient.Do(req)
	if err != nil {
		t.Fatalf("HTTPS /api/events 连接失败: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("HTTPS /api/events 状态码 = %d", resp.StatusCode)
	}
	if resp.Proto != "HTTP/2.0" {
		t.Fatalf("HTTPS /api/events 未协商 HTTP/2，实际协议 = %s", resp.Proto)
	}

	lines := make(chan string, 16)
	readErr := make(chan error, 1)
	go func() {
		sc := bufio.NewScanner(resp.Body)
		for sc.Scan() {
			if txt := sc.Text(); txt != "" {
				lines <- txt
			}
		}
		readErr <- sc.Err()
	}()

	waitLine := func(prefix, desc string) string {
		t.Helper()
		timer := time.NewTimer(2 * time.Second)
		defer timer.Stop()
		for {
			select {
			case line := <-lines:
				if strings.HasPrefix(line, prefix) {
					return line
				}
			case err := <-readErr:
				t.Fatalf("等待%s时 SSE 连接意外断开: err=%v", desc, err)
			case <-timer.C:
				t.Fatalf("等待%s超时", desc)
			}
		}
	}

	// 1. 首帧状态
	waitLine("data: ", "首帧状态")
	// 2. 跨过 sseWriteTimeout(100ms) 收到保活心跳，再跨过一次收到第二次心跳
	waitLine(": ping", "第 1 次保活心跳")
	waitLine(": ping", "第 2 次保活心跳")
	// 3. 随后主动推一次新状态，仍应在同一条 HTTP/2 流上正常送达
	h.remote.publish([]byte(`{"version":"next"}`))
	got := waitLine("data: ", "后续状态更新")
	if !strings.Contains(got, `"next"`) {
		t.Fatalf("未收到预期的后续状态帧: %q", got)
	}
	_ = resp.Body.Close()
	httpsClient.CloseIdleConnections()
}

func TestRemoteHTTPErrorFilter(t *testing.T) {
	t.Parallel()
	benign := []string{
		"http: TLS handshake error from 10.7.1.118:62275: EOF",
		"http: TLS handshake error from 10.7.2.68:57268: read tcp 10.7.1.2:52819->10.7.2.68:57268: read: connection reset by peer",
		"http: TLS handshake error from 10.7.2.68:57269: write: broken pipe",
		"http: TLS handshake error from [::1]:54321: use of closed network connection",
	}
	for _, msg := range benign {
		if !isBenignRemoteHTTPError(msg) {
			t.Errorf("预期过滤正常断连噪声，但被判定为异常: %q", msg)
		}
	}

	actionable := []string{
		"http: TLS handshake error from 10.7.1.118:62275: tls: client offered only unsupported versions",
		"http: TLS handshake error from 10.7.1.118:62275: remote error: tls: bad certificate",
		"http: panic serving 10.7.1.118:62275: runtime error: invalid memory address",
		"http2: server: error reading preface from client: bogus",
	}
	for _, msg := range actionable {
		if isBenignRemoteHTTPError(msg) {
			t.Errorf("真实异常日志不应被过滤: %q", msg)
		}
	}

	var kept []string
	logger := newRemoteHTTPErrorLoggerWithSink(func(msg string) {
		kept = append(kept, msg)
	})
	for _, msg := range benign {
		logger.Print(msg)
	}
	for _, msg := range actionable {
		logger.Print(msg)
	}
	if len(kept) != len(actionable) {
		t.Fatalf("保留日志条数 = %d, want %d; got=%v", len(kept), len(actionable), kept)
	}
	for i, want := range actionable {
		if kept[i] != want {
			t.Errorf("kept[%d] = %q, want %q", i, kept[i], want)
		}
	}
}
