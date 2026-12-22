package route

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

// Regression: Echo >= 4.16 ignores X-Forwarded-For unless IPExtractor is set, which made every
// request proxied by the gateway (peer 127.0.0.1) look like loopback and skip JWT.
func TestLoopbackJWTSkipper(t *testing.T) {
	routers := map[string]struct {
		h    http.Handler
		path string
	}{
		"v1": {InitV1Router(), "/v1/no-such-route"},
		"v2": {InitV2Router(), V2APIPath + "/no-such-route"},
	}

	cases := []struct {
		name       string
		remoteAddr string
		xff        string
		wantAuth   bool // true: JWT enforced (401), false: JWT skipped (reaches routing, 404)
	}{
		{"proxied LAN client via gateway", "127.0.0.1:5000", "192.168.1.50", true},
		{"proxied LAN client, spoofed loopback first", "127.0.0.1:5000", "127.0.0.1, 192.168.1.50", true},
		{"local service forwarding loopback", "127.0.0.1:5000", "127.0.0.1", false},
		{"local service forwarding ipv6 loopback", "[::1]:5000", "::1", false},
		{"local service without XFF", "127.0.0.1:5000", "", false},
		{"LAN peer spoofing loopback XFF", "192.168.1.50:5000", "127.0.0.1", true},
		{"LAN peer without XFF", "192.168.1.50:5000", "", true},
		{"public peer spoofing loopback XFF", "203.0.113.9:5000", "127.0.0.1", true},
	}

	for rn, r := range routers {
		for _, c := range cases {
			t.Run(rn+"/"+c.name, func(t *testing.T) {
				req := httptest.NewRequest(http.MethodGet, r.path, nil)
				req.RemoteAddr = c.remoteAddr
				req.Header.Set("Content-Type", "application/json") // v2 validator skipper indexes this header unconditionally
				if c.xff != "" {
					req.Header.Set("X-Forwarded-For", c.xff)
				}
				rec := httptest.NewRecorder()
				r.h.ServeHTTP(rec, req)

				if c.wantAuth && rec.Code != http.StatusUnauthorized {
					t.Fatalf("want 401, got %d", rec.Code)
				}
				if !c.wantAuth && rec.Code == http.StatusUnauthorized {
					t.Fatalf("JWT must be skipped for loopback, got 401")
				}
			})
		}
	}
}

// POST /v1/sys/update starts a root action: no token from the LAN is 401 and, even where JWT is skipped
// (loopback, no claims), the handler refuses because the caller cannot be shown to be an admin.
func TestSystemUpdateAuth(t *testing.T) {
	h := InitV1Router()
	for _, tc := range []struct {
		name, remote, xff string
		want              int
	}{
		{"LAN client without token", "192.168.1.50:5000", "", http.StatusUnauthorized},
		{"proxied LAN client without token", "127.0.0.1:5000", "192.168.1.50", http.StatusUnauthorized},
		{"local process without token", "127.0.0.1:5000", "", http.StatusForbidden},
	} {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodPost, "/v1/sys/update", nil)
			req.RemoteAddr = tc.remote
			if tc.xff != "" {
				req.Header.Set("X-Forwarded-For", tc.xff)
			}
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			if rec.Code != tc.want {
				t.Fatalf("want %d, got %d: %s", tc.want, rec.Code, rec.Body)
			}
		})
	}
}
