package route

import (
	"net/http"
	"net/http/httptest"
	"os/exec"
	"sync"
	"testing"
)

// Regression for upstream #2606: a failed WebSocket upgrade must end the request (400 written by the
// upgrader). It used to continue with a nil conn and crash the whole process in the pump goroutines.
// Run with -race: the handlers used to share a package-level conn/err between requests.
func TestWebSocketHandlersRejectPlainHTTP(t *testing.T) {
	h := InitV1Router()
	for _, path := range []string{"/v1/file/ws", "/v1/sys/wsssh"} {
		t.Run(path, func(t *testing.T) {
			if _, err := exec.LookPath("ssh"); err != nil && path == "/v1/sys/wsssh" {
				t.Skip("WsSsh answers before upgrading when ssh is not installed")
			}
			var wg sync.WaitGroup
			for i := 0; i < 2; i++ {
				wg.Add(1)
				go func() {
					defer wg.Done()
					req := httptest.NewRequest(http.MethodGet, path+"?peer=x", nil)
					req.RemoteAddr = "127.0.0.1:1234"
					rec := httptest.NewRecorder()
					h.ServeHTTP(rec, req)
					if rec.Code != http.StatusBadRequest {
						t.Errorf("want 400, got %d: %s", rec.Code, rec.Body.String())
					}
				}()
			}
			wg.Wait()
		})
	}
}

// Regression: a v2 request without a Content-Type header panicked in the validator skipper (gateway 502).
func TestV2RequestWithoutContentType(t *testing.T) {
	h := InitV2Router()
	for _, url := range []string{"/file/upload?path=p&relativePath=r&filename=f&chunkNumber=1&totalChunks=2&identifier=x", "/nope"} {
		req := httptest.NewRequest(http.MethodGet, V2APIPath+url, nil)
		req.RemoteAddr = "127.0.0.1:1234"
		if _, ok := req.Header["Content-Type"]; ok {
			t.Fatal("test needs a request without Content-Type")
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req) // must not panic
		want := http.StatusNoContent
		if url == "/nope" {
			want = http.StatusBadRequest
		}
		if rec.Code != want {
			t.Errorf("%s: want %d, got %d: %s", url, want, rec.Code, rec.Body.String())
		}
	}
}
