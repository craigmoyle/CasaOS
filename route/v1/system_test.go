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

	"github.com/IceWhaleTech/CasaOS-Common/utils/jwt"
	"github.com/IceWhaleTech/CasaOS/common"
	"github.com/IceWhaleTech/CasaOS/model"
	"github.com/IceWhaleTech/CasaOS/pkg/config"
	"github.com/IceWhaleTech/CasaOS/pkg/sqlite"
	"github.com/IceWhaleTech/CasaOS/service"
	"github.com/labstack/echo/v4"
)

func do(t *testing.T, method, path string, h echo.HandlerFunc, setup ...func(echo.Context)) *httptest.ResponseRecorder {
	t.Helper()
	e := echo.New()
	rec := httptest.NewRecorder()
	c := e.NewContext(httptest.NewRequest(method, path, nil), rec)
	for _, s := range setup {
		s(c)
	}
	if err := h(c); err != nil {
		t.Fatal(err)
	}
	return rec
}

type seams struct {
	admin, running bool
	adminErr       error
	runErr         error
	latest         string
	latestErr      error
	startErr       error
	started        int
}

// stub replaces every seam of SystemUpdate; nothing touches systemd or the network.
func stub(t *testing.T, s *seams) {
	oa, or, ol, os_ := updateIsAdmin, updateRunning, updateLatest, updateStart
	t.Cleanup(func() { updateIsAdmin, updateRunning, updateLatest, updateStart = oa, or, ol, os_ })
	updateIsAdmin = func(echo.Context) (bool, error) { return s.admin, s.adminErr }
	updateRunning = func() (bool, error) { return s.running, s.runErr }
	updateLatest = func() (model.Version, error) { return model.Version{Version: s.latest}, s.latestErr }
	updateStart = func() error { s.started++; return s.startErr }
}

func TestSystemUpdate(t *testing.T) {
	newer := "99.0.0"
	cases := []struct {
		name    string
		s       seams
		code    int
		msg     string
		started int
	}{
		{"admin, newer set: starts", seams{admin: true, latest: newer}, 200, "Update started", 1},
		{"non-admin", seams{admin: false, latest: newer}, 403, "administrator", 0},
		{"role lookup failed", seams{adminErr: errors.New("boom"), latest: newer}, 503, "verify your role", 0},
		{"already running", seams{admin: true, running: true, latest: newer}, 409, "already running", 0},
		{"lost the race to another request", seams{admin: true, latest: newer, startErr: service.ErrUpdateRunning}, 409, "already running", 1},
		{"up to date: nothing started", seams{admin: true, latest: common.VERSION}, 200, "Already up to date", 0},
		{"older published set: nothing started", seams{admin: true, latest: "0.0.1"}, 200, "Already up to date", 0},
		{"check failed: nothing started", seams{admin: true, latestErr: errors.New("offline")}, 502, "offline", 0},
		{"launch failed", seams{admin: true, latest: newer, startErr: errors.New("no systemd")}, 500, "no systemd", 1},
		{"non-admin while running is still 403", seams{admin: false, running: true, latest: newer}, 403, "administrator", 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := tc.s
			stub(t, &s)
			rec := do(t, http.MethodPost, "/v1/sys/update?x=$(id)", SystemUpdate)
			var res model.Result
			if err := json.Unmarshal(rec.Body.Bytes(), &res); err != nil {
				t.Fatal(err)
			}
			if rec.Code != tc.code || res.Success != tc.code || !strings.Contains(res.Message, tc.msg) || s.started != tc.started {
				t.Fatalf("got %d %q started=%d; want %d %q started=%d", rec.Code, res.Message, s.started, tc.code, tc.msg, tc.started)
			}
		})
	}
}

// Requests that skipped JWT (loopback, no token) have no claims and must not be able to update.
func TestSystemUpdateWithoutClaimsIsForbidden(t *testing.T) {
	s := seams{latest: "99.0.0"}
	stub(t, &s)
	updateIsAdmin = callerIsAdmin
	rec := do(t, http.MethodPost, "/v1/sys/update", SystemUpdate)
	if rec.Code != 403 || s.started != 0 {
		t.Fatalf("got %d started=%d: %s", rec.Code, s.started, rec.Body)
	}
	// a spoofed user_id header changes nothing
	rec = do(t, http.MethodPost, "/v1/sys/update", SystemUpdate, func(c echo.Context) { c.Request().Header.Set("user_id", "1") })
	if rec.Code != 403 || s.started != 0 {
		t.Fatalf("got %d started=%d", rec.Code, s.started)
	}
}

func TestCallerIsAdmin(t *testing.T) {
	var gotAuth, gotUID string
	role, id := "admin", 7
	us := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth, gotUID = r.Header.Get("Authorization"), r.Header.Get("user_id")
		if r.URL.Path != "/v1/users/current" {
			http.NotFound(w, r)
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"success": 200, "data": map[string]any{"id": id, "role": role}})
	}))
	defer us.Close()
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "user-service.url"), []byte(us.URL+"\n"), 0o600)
	old := config.CommonInfo
	config.CommonInfo = &model.CommonModel{RuntimePath: dir}
	defer func() { config.CommonInfo = old }()

	withClaims := func(c echo.Context) {
		c.Set("user", &jwt.Claims{ID: 7, Username: "craig"})
		c.Request().Header.Set("Authorization", "tok")
	}
	call := func() (bool, error) {
		e := echo.New()
		c := e.NewContext(httptest.NewRequest(http.MethodPost, "/", nil), httptest.NewRecorder())
		withClaims(c)
		return callerIsAdmin(c)
	}

	if ok, err := call(); !ok || err != nil || gotAuth != "tok" || gotUID != "7" {
		t.Fatalf("admin: %v %v auth=%q uid=%q", ok, err, gotAuth, gotUID)
	}
	role = "user"
	if ok, err := call(); ok || err != nil {
		t.Fatalf("non-admin: %v %v", ok, err)
	}
	role, id = "admin", 8 // user-service answered about someone else
	if ok, _ := call(); ok {
		t.Fatal("id mismatch must not be admin")
	}
	us.Close()
	if ok, err := call(); ok || err == nil {
		t.Fatalf("unreachable user-service must be an error, got %v %v", ok, err)
	}
}

func TestVersionCheckResponse(t *testing.T) {
	set := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "json") {
			w.Write([]byte(`{"components":[{"key":"casaos","tag":"v99.0.0"}]}`))
			return
		}
		w.Write([]byte("## [99.0.0] - 2030-01-01\n\n- shiny\n"))
	}))
	defer set.Close()
	oldS, oldC := service.ReleaseSetURL, service.ChangelogURL
	service.ReleaseSetURL, service.ChangelogURL = set.URL+"/release-set.json", set.URL+"/CHANGELOG.md"
	defer func() { service.ReleaseSetURL, service.ChangelogURL = oldS, oldC; service.ResetReleaseCache() }()
	service.ResetReleaseCache()
	service.MyService = service.NewService(sqlite.GetDb(t.TempDir()), "") // a newer set also records a notification

	type resp struct {
		Success int
		Data    struct {
			NeedUpdate     bool   `json:"need_update"`
			CurrentVersion string `json:"current_version"`
			CheckError     string `json:"check_error"`
			Version        struct {
				Version   string
				ChangeLog string `json:"change_log"`
			}
		}
	}
	get := func() resp {
		var r resp
		rec := do(t, http.MethodGet, "/v1/sys/version/check", GetSystemCheckVersion)
		if rec.Code != 200 || json.Unmarshal(rec.Body.Bytes(), &r) != nil {
			t.Fatalf("%d: %s", rec.Code, rec.Body)
		}
		return r
	}

	r := get()
	if !r.Data.NeedUpdate || r.Data.Version.Version != "99.0.0" || !strings.Contains(r.Data.Version.ChangeLog, "shiny") || r.Data.CurrentVersion != common.VERSION || r.Data.CheckError != "" {
		t.Fatalf("unexpected: %+v", r)
	}
}

func TestVersionCheckOffline(t *testing.T) {
	oldS := service.ReleaseSetURL
	service.ReleaseSetURL = "http://127.0.0.1:1/release-set.json"
	defer func() { service.ReleaseSetURL = oldS; service.ResetReleaseCache() }()
	service.ResetReleaseCache()
	service.MyService = service.NewService(nil, "")

	rec := do(t, http.MethodGet, "/v1/sys/version/check", GetSystemCheckVersion)
	var res struct {
		Success int
		Data    struct {
			NeedUpdate bool   `json:"need_update"`
			CheckError string `json:"check_error"`
			Version    struct{ Version string }
		}
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &res); err != nil {
		t.Fatal(err)
	}
	if rec.Code != 200 || res.Data.NeedUpdate || res.Data.Version.Version != common.VERSION || !strings.Contains(res.Data.CheckError, "Could not check") {
		t.Fatalf("unexpected response %d: %s", rec.Code, rec.Body)
	}
}
