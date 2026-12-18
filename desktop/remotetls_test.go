package main

import (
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
