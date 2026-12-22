package service

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/IceWhaleTech/CasaOS/common"
)

func TestVersionValidator(t *testing.T) {
	for _, v := range []string{"v0.4.22", "0.4.22", "1.2", "v1.2.3.4"} {
		if !versionRe.MatchString(v) {
			t.Errorf("%q should be valid", v)
		}
	}
	for _, v := range []string{"", "v", "1", "1.2.3.4.5", "0.4.22-rc1", " 0.4.22", "0.4.22\n", "0.4.22\n## x", "<b>1.2</b>", "v0.4.x", "$(id)"} {
		if versionRe.MatchString(v) {
			t.Errorf("%q should be rejected", v)
		}
	}
}

func setJSON(core string) string {
	return `{"components":[{"key":"gateway","tag":"v9.9.9"},{"key":"casaos","tag":"` + core + `"}]}`
}

// mirror serves the three files and counts requests; it overrides the source vars for the test.
func mirror(t *testing.T, set, changelog string) (hits *atomic.Int32) {
	t.Helper()
	hits = new(atomic.Int32)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		switch r.URL.Path {
		case "/release-set.json":
			w.Write([]byte(set))
		case "/CHANGELOG.md":
			w.Write([]byte(changelog))
		default:
			http.NotFound(w, r)
		}
	}))
	oldS, oldC := ReleaseSetURL, ChangelogURL
	ReleaseSetURL, ChangelogURL = srv.URL+"/release-set.json", srv.URL+"/CHANGELOG.md"
	ResetReleaseCache()
	t.Cleanup(func() { srv.Close(); ReleaseSetURL, ChangelogURL = oldS, oldC; ResetReleaseCache() })
	return hits
}

const sampleChangelog = "# Changelog\n\n## [Unreleased]\n\n## [0.4.99] - 2026-01-01\n\nNew stuff.\n\n### Fixed\n\n- a thing\n\n## [0.4.98] - 2025-01-01\n\nOld.\n"

func TestLatestReleaseAndCache(t *testing.T) {
	hits := mirror(t, setJSON("v0.4.99"), sampleChangelog)
	for i := 0; i < 3; i++ {
		v, err := latestRelease()
		if err != nil || v.Version != "0.4.99" {
			t.Fatalf("got %+v, %v", v, err)
		}
		if !strings.Contains(v.ChangeLog, "New stuff.") || !strings.Contains(v.ChangeLog, "a thing") || strings.Contains(v.ChangeLog, "Old.") {
			t.Fatalf("wrong changelog section: %q", v.ChangeLog)
		}
	}
	if n := hits.Load(); n != 2 { // release-set + changelog, once
		t.Fatalf("expected the result to be cached (2 requests), got %d", n)
	}
	ResetReleaseCache()
	latestRelease()
	if n := hits.Load(); n != 4 {
		t.Fatalf("expected a refetch after the TTL, got %d requests", n)
	}
}

func TestLatestReleaseChangelogFallback(t *testing.T) {
	mirror(t, setJSON("0.4.99"), "# Changelog\n\n## [0.1.0]\n")
	v, err := latestRelease()
	if err != nil || v.Version != "0.4.99" || !strings.Contains(v.ChangeLog, "0.4.99") || strings.Contains(v.ChangeLog, "\n") {
		t.Fatalf("got %+v, %v", v, err)
	}
}

func TestLatestReleaseFailuresAreCachedBriefly(t *testing.T) {
	for name, set := range map[string]string{
		"bad version": setJSON("0.4.99\n## evil"),
		"no core":     `{"components":[]}`,
		"not json":    `<html>`,
	} {
		t.Run(name, func(t *testing.T) {
			hits := mirror(t, set, sampleChangelog)
			for i := 0; i < 2; i++ {
				v, err := latestRelease()
				if err == nil || v.Version != common.VERSION {
					t.Fatalf("want error and the running version, got %+v, %v", v, err)
				}
			}
			if n := hits.Load(); n != 1 {
				t.Fatalf("failure must be cached, got %d requests", n)
			}
		})
	}
}

func TestLatestReleaseNotFoundAndOffline(t *testing.T) {
	mirror(t, "", "")
	ReleaseSetURL += "-missing"
	if _, err := latestRelease(); err == nil || !strings.Contains(err.Error(), "404") {
		t.Fatalf("want HTTP 404 error, got %v", err)
	}
	ResetReleaseCache()
	ReleaseSetURL = "http://127.0.0.1:1/x" // closed port
	if v, err := latestRelease(); err == nil || v.Version != common.VERSION {
		t.Fatalf("offline: want error + running version, got %+v, %v", v, err)
	}
}

func TestLatestReleaseTimeout(t *testing.T) {
	block := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { <-block }))
	defer srv.Close()
	defer close(block)
	old, oldT := ReleaseSetURL, checkTimeout
	ReleaseSetURL, checkTimeout = srv.URL, 300*time.Millisecond
	defer func() { ReleaseSetURL, checkTimeout = old, oldT; ResetReleaseCache() }()
	ResetReleaseCache()

	start := time.Now()
	v, err := latestRelease()
	if err == nil || v.Version != common.VERSION || time.Since(start) > 3*time.Second {
		t.Fatalf("want a quick error, got %+v, %v after %v", v, err, time.Since(start))
	}
}

func TestLatestReleaseBodyCap(t *testing.T) {
	big := setJSON("0.4.99") + strings.Repeat(" ", int(checkMaxBody))
	mirror(t, big, sampleChangelog)
	if _, err := latestRelease(); err == nil || !strings.Contains(err.Error(), "too large") {
		t.Fatalf("want too-large error, got %v", err)
	}
	// a huge changelog is not an error, just the fallback text
	mirror(t, setJSON("0.4.99"), "## [0.4.99]\n"+strings.Repeat("x", int(checkMaxBody)))
	if v, err := latestRelease(); err != nil || !strings.Contains(v.ChangeLog, "See https://") {
		t.Fatalf("got %+v, %v", v, err)
	}
}

func TestNoRedirects(t *testing.T) {
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write([]byte(setJSON("0.4.99"))) }))
	defer target.Close()
	srv := httptest.NewServer(http.RedirectHandler(target.URL, http.StatusFound))
	defer srv.Close()
	old := ReleaseSetURL
	ReleaseSetURL = srv.URL
	defer func() { ReleaseSetURL = old; ResetReleaseCache() }()
	ResetReleaseCache()
	if _, err := latestRelease(); err == nil {
		t.Fatal("redirects must not be followed")
	}
}

func TestChangelogSectionCap(t *testing.T) {
	old := maxChangelog
	maxChangelog = 50
	defer func() { maxChangelog = old }()
	got := changelogSection("## [1.2.3]\n"+strings.Repeat("é", 100), "1.2.3")
	if len(got) > 60 || !strings.HasPrefix(got, "## [1.2.3]") {
		t.Fatalf("unexpected: %q", got)
	}
}
