package service

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// runWrapper executes the real wrapper script the way systemd-run does (bash -c SCRIPT name url log).
func runWrapper(t *testing.T, updateSh string, status int) string {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(status)
		w.Write([]byte(updateSh))
	}))
	defer srv.Close()
	log := filepath.Join(t.TempDir(), "upgrade.log")
	out, err := exec.Command("bash", "-c", UpdateWrapper, "mycasa-update", srv.URL+"/update.sh", log).CombinedOutput()
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) { // a failed update exits 1; only a failure to run bash is a test error
		t.Fatalf("wrapper did not run: %v\n%s", err, out)
	}
	b, _ := os.ReadFile(log)
	return string(b)
}

func TestWrapperSurvivesSystemd(t *testing.T) {
	// systemd substitutes ${VAR} in unit command lines (found on a real VM: ${PIPESTATUS[0]} came out empty)
	if strings.Contains(UpdateWrapper, "${") {
		t.Fatal("UpdateWrapper must not contain ${...}")
	}
}

func TestWrapperSuccess(t *testing.T) {
	log := runWrapper(t, "#!/usr/bin/env bash\necho \"args: $*\"\necho doing it\n", 200)
	if !strings.Contains(log, "args: --yes") || !strings.Contains(log, "doing it") {
		t.Fatalf("update.sh output missing:\n%s", log)
	}
	if !strings.HasSuffix(log, "CasaOS upgrade successfully  \n") || strings.Contains(log, "upgrade failed") {
		t.Fatalf("want the success marker last:\n%s", log)
	}
}

func TestWrapperUpdateFails(t *testing.T) {
	log := runWrapper(t, "#!/bin/bash\necho half done\nexit 3\n", 200)
	if !strings.Contains(log, "half done") || !strings.Contains(log, "status 3") || !strings.Contains(log, "restores the previous version") {
		t.Fatalf("missing details:\n%s", log)
	}
	if !strings.HasSuffix(log, "CasaOS upgrade failed  \n") || strings.Contains(log, "upgrade successfully") {
		t.Fatalf("want the failure marker last:\n%s", log)
	}
}

func TestWrapperDownloadFails(t *testing.T) {
	for name, tc := range map[string]struct {
		body   string
		status int
	}{"404": {"Not Found", 404}, "not a script": {"<html>hi</html>", 200}} {
		t.Run(name, func(t *testing.T) {
			log := runWrapper(t, tc.body, tc.status)
			if !strings.HasSuffix(log, "CasaOS upgrade failed  \n") || strings.Contains(log, "upgrade successfully") {
				t.Fatalf("want failure:\n%s", log)
			}
		})
	}
}

func TestWrapperMarkerNotEmittedByUpdateSh(t *testing.T) {
	// whatever update.sh prints, the marker lines come from the wrapper, after it ended
	log := runWrapper(t, "#!/bin/bash\necho first\nsleep 1\necho last\n", 200)
	if i, j := strings.Index(log, "last"), strings.Index(log, "CasaOS upgrade successfully"); i < 0 || j < i {
		t.Fatalf("marker before the end of update.sh:\n%s", log)
	}
}

// fakeBin installs a shell script that records its arguments and exits with code.
func fakeBin(t *testing.T, dir, name string, code int, stdout string) string {
	t.Helper()
	p := filepath.Join(dir, name)
	script := "#!/bin/sh\nprintf '%s\\n' \"$@\" > " + p + ".args\nprintf '%s' '" + stdout + "'\nexit " + strconv.Itoa(code) + "\n"
	if err := os.WriteFile(p, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

func setupUpdater(t *testing.T, state string, runCode int) (dir string) {
	dir = t.TempDir()
	oldRun, oldCtl, oldLog, oldURL := systemdRun, systemctlBin, UpgradeLogPath, UpdateScriptURL
	systemdRun = fakeBin(t, dir, "systemd-run", runCode, "unit failed")
	systemctlBin = fakeBin(t, dir, "systemctl", 0, state)
	UpgradeLogPath = filepath.Join(dir, "log", "upgrade.log")
	UpdateScriptURL = "https://example.invalid/update.sh"
	t.Cleanup(func() { systemdRun, systemctlBin, UpgradeLogPath, UpdateScriptURL = oldRun, oldCtl, oldLog, oldURL })
	return dir
}

func TestStartUpdateArgumentsAreConstants(t *testing.T) {
	dir := setupUpdater(t, "inactive", 0)
	os.MkdirAll(filepath.Dir(UpgradeLogPath), 0o755)
	os.WriteFile(UpgradeLogPath, []byte("old\nCasaOS upgrade successfully\n"), 0o640)

	if err := StartUpdate(); err != nil {
		t.Fatal(err)
	}
	args, _ := os.ReadFile(filepath.Join(dir, "systemd-run.args"))
	want := strings.Join([]string{"--unit=mycasa-update", "--collect", "--no-block", "--description=MyCasa update", "--property=Type=oneshot",
		"--property=TimeoutStartSec=2h", "/bin/bash", "-c", UpdateWrapper, "mycasa-update", UpdateScriptURL, UpgradeLogPath}, "\n") + "\n"
	if string(args) != want {
		t.Fatalf("unexpected systemd-run arguments:\n%s", args)
	}
	log, _ := os.ReadFile(UpgradeLogPath)
	if strings.Contains(string(log), "upgrade successfully") || !strings.HasPrefix(string(log), "Update requested") {
		t.Fatalf("log must be reset before the UI starts polling: %q", log)
	}
	if fi, _ := os.Stat(UpgradeLogPath); fi.Mode().Perm() != 0o640 {
		t.Fatalf("log mode %v", fi.Mode())
	}
}

func TestStartUpdateWhileRunningTouchesNothing(t *testing.T) {
	for _, state := range []string{"active", "activating", "deactivating"} {
		dir := setupUpdater(t, state, 0)
		os.MkdirAll(filepath.Dir(UpgradeLogPath), 0o755)
		os.WriteFile(UpgradeLogPath, []byte("in progress\n"), 0o640)
		if err := StartUpdate(); !errors.Is(err, ErrUpdateRunning) {
			t.Fatalf("%s: want ErrUpdateRunning, got %v", state, err)
		}
		if b, _ := os.ReadFile(UpgradeLogPath); string(b) != "in progress\n" {
			t.Fatalf("%s: log was modified: %q", state, b)
		}
		if _, err := os.Stat(filepath.Join(dir, "systemd-run.args")); err == nil {
			t.Fatalf("%s: systemd-run was called", state)
		}
	}
}

func TestStartUpdateLaunchFailureWritesMarker(t *testing.T) {
	setupUpdater(t, "inactive", 1)
	if err := StartUpdate(); err == nil || errors.Is(err, ErrUpdateRunning) {
		t.Fatalf("want a launch error, got %v", err)
	}
	if b, _ := os.ReadFile(UpgradeLogPath); !strings.Contains(string(b), "unit failed") || !strings.HasSuffix(string(b), "CasaOS upgrade failed  \n") {
		t.Fatalf("log: %q", b)
	}
}

func TestUpdateRunningStates(t *testing.T) {
	for state, want := range map[string]bool{"inactive": false, "failed": false, "": false, "active": true, "activating": true} {
		setupUpdater(t, state, 0)
		if got, err := UpdateRunning(); err != nil || got != want {
			t.Errorf("%q: got %v, %v", state, got, err)
		}
	}
}
