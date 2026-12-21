package route

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// Guards the kin-openapi / oapi-codegen request validator behaviour across dependency bumps.
func TestV2RequestValidation(t *testing.T) {
	h := InitV2Router()
	const q = "path=/DATA/a.log&relativePath=a.log&filename=a.log&chunkNumber=1&totalChunks=2"

	cases := []struct {
		name, method, url, contentType, body string
		want                                 int
	}{
		{"valid query reaches handler", http.MethodGet, "/file/upload?" + q + "&identifier=x", "application/json", "", http.StatusNoContent},
		{"missing required query param", http.MethodGet, "/file/upload?path=/DATA/a.log", "application/json", "", http.StatusBadRequest},
		{"wrong type for integer param", http.MethodGet, "/file/upload?path=p&relativePath=r&filename=f&chunkNumber=1&totalChunks=abc", "application/json", "", http.StatusBadRequest},
		{"unknown route", http.MethodGet, "/nope", "application/json", "", http.StatusBadRequest},
		{"multipart skips validation, reaches handler", http.MethodPost, "/file/upload", "multipart/form-data; boundary=x", "--x--\r\n", http.StatusBadRequest},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			req := httptest.NewRequest(c.method, V2APIPath+c.url, strings.NewReader(c.body))
			req.RemoteAddr = "127.0.0.1:1234"
			req.Header.Set("Content-Type", c.contentType)
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			if rec.Code != c.want {
				t.Fatalf("want %d, got %d: %s", c.want, rec.Code, rec.Body.String())
			}
		})
	}
}
