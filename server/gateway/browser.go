package gateway

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/m-ice/NewIM/server/auth/bearerhttp"
	"github.com/m-ice/NewIM/server/auth/session"
	"github.com/m-ice/NewIM/server/credentialfile"
)

const (
	BrowserGrantRoute  = "/api/v1/browser/gateway-grant"
	browserSocketRoute = "/api/v1/browser/gateway/"
	browserCookie      = "__Secure-newim-ws"
	browserGrantTTL    = 30 * time.Second
	browserGrantDomain = "newim.browser-gateway.v1"
	browserGrantBytes  = 8 + session.RawTokenLen
)

var errBrowserConfig = errors.New("invalid browser gateway configuration")

type browserGrantStore interface {
	BrowserGatewayTime(context.Context) (time.Time, error)
	ReserveBrowserGatewayGrant(context.Context, session.BearerSession, [32]byte, time.Time) (bool, error)
}

// BrowserConfig keeps the exact browser origin and the current and optional previous grant keys.
// BrowserConfig 保存浏览器同源地址和当前及可选的上一把凭据密钥。
type BrowserConfig struct {
	origin string
	host   string
	keys   []cipher.AEAD
}

func (*BrowserConfig) String() string     { return "BROWSER_GATEWAY_CONFIG_REDACTED" }
func (b *BrowserConfig) GoString() string { return b.String() }

// LoadBrowserConfig reads dedicated 32-byte, owner-only AES keys.
// LoadBrowserConfig 从仅属主可读的文件载入专用 32 字节 AES 密钥。
func LoadBrowserConfig(origin, currentFile, previousFile string) (*BrowserConfig, error) {
	host, ok := originHost(origin)
	if !ok {
		return nil, errBrowserConfig
	}
	current, err := readBrowserKey(currentFile)
	if err != nil {
		return nil, err
	}
	config := &BrowserConfig{origin: origin, host: host, keys: []cipher.AEAD{current}}
	if previousFile != "" {
		previous, err := readBrowserKey(previousFile)
		if err != nil {
			return nil, err
		}
		config.keys = append(config.keys, previous)
	}
	return config, nil
}

func readBrowserKey(path string) (cipher.AEAD, error) {
	key, err := credentialfile.Read(path, 32, 32)
	if err != nil {
		return nil, errBrowserConfig
	}
	defer clear(key)
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, errBrowserConfig
	}
	return cipher.NewGCMWithRandomNonce(block)
}

func originHost(origin string) (string, bool) {
	u, err := url.Parse(origin)
	if err != nil || u.Host == "" || origin != "https://"+u.Host ||
		u.Host != strings.ToLower(u.Host) || len(u.Host) > 259 {
		return "", false
	}
	host := u.Hostname()
	authority := host
	if ip, err := netip.ParseAddr(host); err == nil {
		if ip.Zone() != "" || ip.String() != host {
			return "", false
		}
		if ip.Is6() {
			authority = "[" + host + "]"
		}
	} else {
		for label := range strings.SplitSeq(strings.TrimSuffix(host, "."), ".") {
			if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
				return "", false
			}
			for _, c := range label {
				if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
					return "", false
				}
			}
		}
	}
	if port := u.Port(); port != "" {
		number, err := strconv.Atoi(port)
		if err != nil || number < 1 || number > 65535 || number == 443 || strconv.Itoa(number) != port {
			return "", false
		}
		authority = net.JoinHostPort(host, port)
	}
	return authority, u.Host == authority
}

func (b *BrowserConfig) accepts(r *http.Request) bool {
	return r.TLS != nil && r.Host == b.host && headerEquals(r.Header, "Origin", b.origin)
}

func (b *BrowserConfig) associatedData(id string) []byte {
	return []byte(browserGrantDomain + "\x00" + b.origin + "\x00" + id)
}

func browserGrantID(path string) (string, bool) {
	id, ok := strings.CutPrefix(path, browserSocketRoute)
	if !ok || len(id) != 32 {
		return "", false
	}
	for _, c := range id {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return "", false
		}
	}
	return id, true
}

func (b *BrowserConfig) seal(id, rawToken string, expiry time.Time) string {
	var plain [browserGrantBytes]byte
	binary.BigEndian.PutUint64(plain[:8], uint64(expiry.UnixMilli()))
	copy(plain[8:], rawToken)
	sealed := b.keys[0].Seal(nil, nil, plain[:], b.associatedData(id))
	clear(plain[:])
	return base64.RawURLEncoding.EncodeToString(sealed)
}

func (b *BrowserConfig) open(id, encoded string) (string, time.Time, bool) {
	size := browserGrantBytes + b.keys[0].Overhead()
	if len(encoded) != base64.RawURLEncoding.EncodedLen(size) {
		return "", time.Time{}, false
	}
	sealed, err := base64.RawURLEncoding.Strict().DecodeString(encoded)
	if err != nil || len(sealed) != size {
		return "", time.Time{}, false
	}
	for _, key := range b.keys {
		plain, err := key.Open(nil, nil, sealed, b.associatedData(id))
		if err != nil {
			continue
		}
		expiry := time.UnixMilli(int64(binary.BigEndian.Uint64(plain[:8])))
		if expiry.UnixMilli() <= 0 {
			clear(plain)
			return "", time.Time{}, false
		}
		raw := string(plain[8:])
		clear(plain)
		return raw, expiry, true
	}
	return "", time.Time{}, false
}

func (g *Gateway) serveBrowserGrant(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		reject(w, http.StatusMethodNotAllowed)
		return
	}
	if !g.config.Browser.accepts(r) || !emptyRequest(r) {
		reject(w, http.StatusBadRequest)
		return
	}
	addr, err := netip.ParseAddrPort(r.RemoteAddr)
	if err != nil {
		reject(w, http.StatusBadRequest)
		return
	}
	if status := g.allowGrant(addr.Addr().Unmap()); status != 0 {
		reject(w, status)
		return
	}
	raw, ok := bearerhttp.ParseBearerHeader(r.Header.Values("Authorization"))
	if !ok {
		reject(w, http.StatusUnauthorized)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), handshakeLimit)
	defer cancel()
	bearer, status := g.authenticateDevice(ctx, raw, &g.grants)
	if status != 0 {
		reject(w, status)
		return
	}
	now, err := g.browserStore.BrowserGatewayTime(ctx)
	if err != nil || g.isDraining() {
		reject(w, http.StatusServiceUnavailable)
		return
	}
	expiry := now.Add(browserGrantTTL)
	if tokenExpiry := bearer.ExpiresAt(); tokenExpiry.Before(expiry) {
		expiry = tokenExpiry
	}
	expiry = expiry.Truncate(time.Millisecond)
	maxAge := int(expiry.Sub(now) / time.Second)
	if maxAge < 1 {
		reject(w, http.StatusUnauthorized)
		return
	}
	var idBytes [16]byte
	rand.Read(idBytes[:])
	id := hex.EncodeToString(idBytes[:])
	path := browserSocketRoute + id
	http.SetCookie(w, &http.Cookie{
		Name: browserCookie, Value: g.config.Browser.seal(id, raw, expiry),
		Path: path, Expires: expiry, MaxAge: maxAge,
		Secure: true, HttpOnly: true, SameSite: http.SameSiteStrictMode,
	})
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusCreated)
	_ = json.NewEncoder(w).Encode(struct {
		Path string `json:"path"`
	}{Path: path})
}

func (g *Gateway) authenticateDevice(ctx context.Context, raw string, budget *attemptBudget) (session.BearerSession, int) {
	bearer, err := g.auth.AuthenticateBearer(ctx, raw)
	if err != nil {
		status, _ := bearerhttp.MapAuthenticationError(err)
		return session.BearerSession{}, status
	}
	if !g.allowDevice(budget, deviceKey{user: bearer.UserID(), device: bearer.DeviceID()}) {
		return session.BearerSession{}, http.StatusTooManyRequests
	}
	return bearer, 0
}

func (g *Gateway) authorizeBrowserUpgrade(ctx context.Context, r *http.Request, id string) (string, session.ConnectionIdentity, int) {
	cookies := r.CookiesNamed(browserCookie)
	if len(cookies) != 1 || len(r.Header.Values("Authorization")) != 0 {
		return "", session.ConnectionIdentity{}, http.StatusUnauthorized
	}
	raw, expiry, ok := g.config.Browser.open(id, cookies[0].Value)
	if !ok {
		return "", session.ConnectionIdentity{}, http.StatusUnauthorized
	}
	bearer, identity, status := g.authorizeToken(ctx, raw)
	if status != 0 {
		return "", session.ConnectionIdentity{}, status
	}
	hash := sha256.Sum256([]byte(browserGrantDomain + "\x00" + id))
	reserved, err := g.browserStore.ReserveBrowserGatewayGrant(ctx, bearer, hash, expiry)
	if err != nil {
		status, _ := bearerhttp.MapAuthenticationError(err)
		return "", session.ConnectionIdentity{}, status
	}
	if !reserved {
		return "", session.ConnectionIdentity{}, http.StatusConflict
	}
	return raw, identity, 0
}
