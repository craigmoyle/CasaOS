package v1

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/IceWhaleTech/CasaOS/common"
	"github.com/IceWhaleTech/CasaOS/pkg/config"
	"github.com/IceWhaleTech/CasaOS/service"
	"github.com/labstack/echo/v4"
)

type failTransport struct{ t *testing.T }

func (f failTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	f.t.Errorf("unexpected outbound request to %s", r.URL)
	return nil, errors.New("outbound requests are forbidden")
}

func do(t *testing.T, method, path string, h echo.HandlerFunc) *httptest.ResponseRecorder {
	t.Helper()
	e := echo.New()
	rec := httptest.NewRecorder()
	if err := h(e.NewContext(httptest.NewRequest(method, path, nil), rec)); err != nil {
		t.Fatal(err)
	}
	return rec
}

func TestSystemUpdateIsDisabledAndExecsNothing(t *testing.T) {
	dir := t.TempDir()
	marker := filepath.Join(dir, "executed")
	// any shell/curl started by the handler would leave a marker
	for _, name := range []string{"curl", "bash", "sh"} {
		script := "#!/bin/sh\necho " + name + " >> " + marker + "\n"
		if err := os.WriteFile(filepath.Join(dir, name), []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", dir)
	config.AppInfo.LogPath = dir
	config.ServerInfo = nil // the old code read config.ServerInfo.UpdateUrl; must not be needed any more

	old := http.DefaultTransport
	http.DefaultTransport = failTransport{t}
	defer func() { http.DefaultTransport = old }()

	rec := do(t, http.MethodPost, "/v1/sys/update", SystemUpdate)

	if rec.Code != http.StatusNotImplemented {
		t.Fatalf("want 501, got %d", rec.Code)
	}
	var res struct {
		Success int
		Message string
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &res); err != nil {
		t.Fatal(err)
	}
	if res.Success != http.StatusNotImplemented || !strings.Contains(res.Message, "craigmoyle/CasaOS/release/craig/update.sh") {
		t.Fatalf("unexpected body: %s", rec.Body.String())
	}
	if _, err := os.Stat(marker); err == nil {
		t.Fatal("handler executed an external command")
	}
	if _, err := os.Stat(filepath.Join(dir, "upgrade.log")); err == nil {
		t.Fatal("handler touched upgrade.log")
	}
}

func TestVersionCheckMakesNoOutboundRequest(t *testing.T) {
	old := http.DefaultTransport
	http.DefaultTransport = failTransport{t}
	defer func() { http.DefaultTransport = old }()
	oldClient := http.DefaultClient.Transport
	http.DefaultClient.Transport = failTransport{t}
	defer func() { http.DefaultClient.Transport = oldClient }()

	service.MyService = service.NewService(nil, "")

	rec := do(t, http.MethodGet, "/v1/sys/version/check", GetSystemCheckVersion)

	var res struct {
		Success int
		Data    struct {
			NeedUpdate     bool   `json:"need_update"`
			CurrentVersion string `json:"current_version"`
			Version        struct{ Version string }
		}
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &res); err != nil {
		t.Fatal(err)
	}
	if rec.Code != 200 || res.Data.NeedUpdate || res.Data.CurrentVersion != common.VERSION || res.Data.Version.Version != common.VERSION {
		t.Fatalf("unexpected response %d: %s", rec.Code, rec.Body.String())
	}
}
