package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"sync"
	"time"

	"desktop/core"
)

const (
	remoteTLSCertFile    = "remote_tls.crt"
	remoteTLSKeyFile     = "remote_tls.key"
	remoteTLSValidYears  = 10
	remoteTLSRenewBefore = 30 * 24 * time.Hour
	dualPeekTimeout      = 2 * time.Second
)

// remoteTLS 持有桌面端遥控服务持久化的自签名 TLS 证书及其 SHA-256 指纹。
// 客户端（iOS App / 小组件 / 快捷指令）通过证书指纹钉扎校验身份，因此 Mac 切换局域网 IP
// 或经 Tailscale 访问时无需重新签发证书。
type remoteTLS struct {
	cert        tls.Certificate
	fingerprint string // 叶证书 DER 的 SHA-256（64 位小写 hex）
}

// loadOrCreateRemoteTLS 从 dir 读取已持久化的自签名证书；不存在、损坏或即将过期时重新生成并原子落盘。
// dir 为空或 "." 时仅在内存中生成（用于无落盘测试）。
func loadOrCreateRemoteTLS(dir string) (*remoteTLS, error) {
	now := time.Now()
	if dir != "" && dir != "." {
		certPath := filepath.Join(dir, remoteTLSCertFile)
		keyPath := filepath.Join(dir, remoteTLSKeyFile)
		if rt, err := loadRemoteTLSFiles(certPath, keyPath, now); err == nil {
			return rt, nil
		}
	}
	rt, certPEM, keyPEM, err := generateRemoteTLS(now)
	if err != nil {
		return nil, err
	}
	if dir != "" && dir != "." {
		_ = core.WriteFileAtomic(filepath.Join(dir, remoteTLSCertFile), certPEM, 0o600)
		_ = core.WriteFileAtomic(filepath.Join(dir, remoteTLSKeyFile), keyPEM, 0o600)
	}
	return rt, nil
}

func loadRemoteTLSFiles(certPath, keyPath string, now time.Time) (*remoteTLS, error) {
	certPEM, err := os.ReadFile(certPath)
	if err != nil {
		return nil, err
	}
	keyPEM, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, err
	}
	cert, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil || len(cert.Certificate) == 0 {
		return nil, errors.New("invalid keypair")
	}
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		return nil, err
	}
	if now.Before(leaf.NotBefore) || now.Add(remoteTLSRenewBefore).After(leaf.NotAfter) {
		return nil, errors.New("certificate expired or expiring soon")
	}
	cert.Leaf = leaf
	return &remoteTLS{cert: cert, fingerprint: certFingerprintSHA256(cert.Certificate[0])}, nil
}

func generateRemoteTLS(now time.Time) (*remoteTLS, []byte, []byte, error) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, nil, err
	}
	serialLimit := new(big.Int).Lsh(big.NewInt(1), 128)
	serial, err := rand.Int(rand.Reader, serialLimit)
	if err != nil {
		return nil, nil, nil, err
	}
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   "ShiJing Remote",
			Organization: []string{"ShiJing"},
		},
		NotBefore:             now.Add(-5 * time.Minute),
		NotAfter:              now.AddDate(remoteTLSValidYears, 0, 0),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		DNSNames:              []string{"localhost", "shijing.local"},
		IPAddresses:           []net.IP{net.IPv4(127, 0, 0, 1), net.IPv6loopback},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		return nil, nil, nil, err
	}
	keyDER, err := x509.MarshalECPrivateKey(priv)
	if err != nil {
		return nil, nil, nil, err
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
	cert, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return nil, nil, nil, err
	}
	leaf, _ := x509.ParseCertificate(der)
	cert.Leaf = leaf
	return &remoteTLS{cert: cert, fingerprint: certFingerprintSHA256(der)}, certPEM, keyPEM, nil
}

func certFingerprintSHA256(der []byte) string {
	sum := sha256.Sum256(der)
	return hex.EncodeToString(sum[:])
}

func (rt *remoteTLS) serverConfig() *tls.Config {
	return &tls.Config{
		Certificates: []tls.Certificate{rt.cert},
		MinVersion:   tls.VersionTLS12,
		NextProtos:   []string{"h2", "http/1.1"},
	}
}

// dualListener 在同一端口上同时接收 TLS（HTTPS + HTTP/2）与明文 HTTP/1.1 连接：
// 对每条新连接异步嗅探首字节（0x16 为 TLS ClientHello），避免慢连接阻塞 Accept 循环，
// 既保障新版客户端全程加密与 HTTP/2 多路复用，又让旧版已配对设备能无感升级获取证书指纹。
type dualListener struct {
	base   net.Listener
	tlsCfg *tls.Config
	ready  chan net.Conn
	done   chan struct{}
	once   sync.Once
}

func newDualListener(base net.Listener, tlsCfg *tls.Config) *dualListener {
	dl := &dualListener{
		base:   base,
		tlsCfg: tlsCfg,
		ready:  make(chan net.Conn, 64),
		done:   make(chan struct{}),
	}
	go dl.acceptLoop()
	return dl
}

func (dl *dualListener) acceptLoop() {
	for {
		raw, err := dl.base.Accept()
		if err != nil {
			dl.closeDone()
			return
		}
		go dl.sniff(raw)
	}
}

func (dl *dualListener) sniff(raw net.Conn) {
	var b [1]byte
	_ = raw.SetReadDeadline(time.Now().Add(dualPeekTimeout))
	n, err := io.ReadFull(raw, b[:])
	if err != nil || n != 1 {
		_ = raw.Close()
		return
	}
	_ = raw.SetReadDeadline(time.Time{})

	var c net.Conn = &peekConn{Conn: raw, first: b[0], hasFirst: true}
	if b[0] == 0x16 { // TLS Record ContentType = Handshake
		c = tls.Server(c, dl.tlsCfg)
	}
	select {
	case dl.ready <- c:
	case <-dl.done:
		_ = c.Close()
	}
}

func (dl *dualListener) Accept() (net.Conn, error) {
	select {
	case c := <-dl.ready:
		return c, nil
	case <-dl.done:
		return nil, net.ErrClosed
	}
}

func (dl *dualListener) Close() error {
	dl.closeDone()
	return dl.base.Close()
}

func (dl *dualListener) Addr() net.Addr {
	return dl.base.Addr()
}

func (dl *dualListener) closeDone() {
	dl.once.Do(func() { close(dl.done) })
}

// peekConn 把嗅探读出的首字节原样放回流开头，其余调用直接透传给底层 net.Conn。
type peekConn struct {
	net.Conn
	first    byte
	hasFirst bool
}

func (c *peekConn) Read(p []byte) (int, error) {
	if c.hasFirst {
		if len(p) == 0 {
			return 0, nil
		}
		p[0] = c.first
		c.hasFirst = false
		return 1, nil
	}
	return c.Conn.Read(p)
}
