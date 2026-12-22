package service

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/IceWhaleTech/CasaOS/common"
	"github.com/IceWhaleTech/CasaOS/model"
)

// The update source. Production values are the https URLs below; they are package variables only so that tests
// and `go build -ldflags "-X ..."` can point at a local server. They are never read from config or from a request.
var (
	ReleaseSetURL = "https://raw.githubusercontent.com/craigmoyle/MyCasa/main/release/release-set.json"
	ChangelogURL  = "https://raw.githubusercontent.com/craigmoyle/MyCasa/main/CHANGELOG.md"
)

const changelogPage = "https://github.com/craigmoyle/MyCasa/blob/main/CHANGELOG.md"

var (
	checkTimeout   = 10 * time.Second // total budget for the check, both downloads together
	checkMaxBody   = int64(256 << 10)
	checkOKTTL     = time.Hour
	checkFailedTTL = 5 * time.Minute
	maxChangelog   = 16 << 10
)

var versionRe = regexp.MustCompile(`^v?\d+(\.\d+){1,3}$`)

var releaseCache struct {
	mu      sync.Mutex
	until   time.Time
	version model.Version
	err     error
}

// latestRelease fetches (at most once per checkOKTTL, failures once per checkFailedTTL) the version of the core in
// the published release set. It never returns an empty version: on error it is the running version.
func latestRelease() (model.Version, error) {
	c := &releaseCache
	c.mu.Lock()
	defer c.mu.Unlock()
	if time.Now().Before(c.until) {
		return c.version, c.err
	}

	v, err := fetchRelease()
	if err != nil {
		v, c.until = model.Version{Version: common.VERSION}, time.Now().Add(checkFailedTTL)
	} else {
		c.until = time.Now().Add(checkOKTTL)
	}
	c.version, c.err = v, err
	return v, err
}

// ResetReleaseCache is for tests.
func ResetReleaseCache() {
	releaseCache.mu.Lock()
	releaseCache.until = time.Time{}
	releaseCache.mu.Unlock()
}

func fetchRelease() (model.Version, error) {
	deadline := time.Now().Add(checkTimeout)
	body, err := httpGetCapped(ReleaseSetURL, deadline)
	if err != nil {
		return model.Version{}, fmt.Errorf("release set: %w", err)
	}
	ver, err := coreVersionFromSet(body)
	if err != nil {
		return model.Version{}, fmt.Errorf("release set: %w", err)
	}

	log := "New release " + ver + " is available. See " + changelogPage
	if md, err := httpGetCapped(ChangelogURL, deadline); err == nil {
		if sec := changelogSection(string(md), ver); sec != "" {
			log = sec
		}
	}
	return model.Version{Version: ver, ChangeLog: log}, nil
}

// coreVersionFromSet returns the validated core version (no leading "v") from release-set.json.
func coreVersionFromSet(b []byte) (string, error) {
	var set struct {
		Components []struct{ Key, Tag string } `json:"components"`
	}
	if err := json.Unmarshal(b, &set); err != nil {
		return "", errors.New("not valid JSON")
	}
	for _, c := range set.Components {
		if c.Key == "casaos" {
			if !versionRe.MatchString(c.Tag) {
				return "", errors.New("invalid core version")
			}
			return strings.TrimPrefix(c.Tag, "v"), nil
		}
	}
	return "", errors.New("no core component")
}

// changelogSection returns the "## ...ver..." section of a Keep-a-Changelog file, heading included.
func changelogSection(md, ver string) string {
	heading := regexp.MustCompile(`(?m)^## .*\b` + regexp.QuoteMeta(ver) + `\b.*$`)
	loc := heading.FindStringIndex(md)
	if loc == nil {
		return ""
	}
	rest := md[loc[0]:]
	if i := strings.Index(rest[loc[1]-loc[0]:], "\n## "); i >= 0 {
		rest = rest[:loc[1]-loc[0]+i]
	}
	if len(rest) > maxChangelog {
		rest = strings.ToValidUTF8(rest[:maxChangelog], "") + "\n\n…"
	}
	return strings.TrimSpace(rest)
}

// httpGetCapped GETs rawurl with TLS verification (default transport), no redirects, until deadline, reading at most
// checkMaxBody bytes (larger bodies are an error, not truncated).
func httpGetCapped(rawurl string, deadline time.Time) ([]byte, error) {
	remaining := time.Until(deadline)
	if remaining <= 0 { // a zero Client.Timeout would mean "no timeout"
		return nil, errors.New("request failed (offline or timed out)")
	}
	client := &http.Client{
		Timeout:       remaining,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	resp, err := client.Get(rawurl)
	if err != nil {
		return nil, errors.New("request failed (offline or timed out)")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, checkMaxBody+1))
	if err != nil {
		return nil, errors.New("read failed")
	}
	if int64(len(b)) > checkMaxBody {
		return nil, errors.New("response too large")
	}
	return b, nil
}
