package service

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// Where the updater comes from and where its progress goes. Variables only for tests and `-ldflags -X`
// (see update_check.go); nothing here is ever taken from a request.
var (
	UpdateScriptURL = "https://raw.githubusercontent.com/craigmoyle/MyCasa/main/update.sh"
	UpgradeLogPath  = "/var/log/casaos/upgrade.log" // the UI polls this file through the file API

	systemdRun   = "/usr/bin/systemd-run"
	systemctlBin = "/usr/bin/systemctl"
)

const UpdateUnit = "mycasa-update.service"

// UpdateWrapper runs under systemd-run as `bash -c "$UpdateWrapper" mycasa-update <script url> <log file>`.
// No ${...} in it: systemd expands those in the command line of a unit before bash sees them.
// Lines end in two spaces: the UI renders the log as Markdown, where that is a line break.
// It is passed as a string (not installed as a file) because update.sh replaces /usr/share/casaos while it runs, and
// bash reads script files incrementally. The UI looks for the two marker lines; they are written last, after
// update.sh has finished (and health-checked the services it restarted).
const UpdateWrapper = `url=$1 log=$2
say() { printf '%s  \n' "$*" >>"$log"; }
fail() { say "$*"; say "CasaOS upgrade failed"; exit 1; }
tmp=$(mktemp) || fail "Cannot create a temporary file."
trap 'rm -f "$tmp"' EXIT
say "Downloading the updater ..."
curl -fsSL --connect-timeout 15 --max-time 120 --max-filesize 2097152 -o "$tmp" "$url" 2>>"$log" || fail "Could not download the updater."
[ "$(head -c 2 "$tmp")" = '#!' ] || fail "The downloaded updater is not a script."
set -o pipefail
bash "$tmp" --yes 2>&1 | sed -u 's/$/  /' >>"$log"
rc=$?
if [ "$rc" -eq 0 ]; then
  say "CasaOS upgrade successfully"
else
  say "update.sh exited with status $rc. It restores the previous version automatically (details: /var/log/casaos-update.log)."
  say "CasaOS upgrade failed"
  exit 1
fi
`

// UpdateRunning reports whether the transient update unit is running. A Type=oneshot unit is "activating" while it
// runs, which is why this is not `systemctl is-active`.
func UpdateRunning() (bool, error) {
	out, err := exec.Command(systemctlBin, "show", "-p", "ActiveState", "--value", UpdateUnit).Output()
	if err != nil {
		return false, fmt.Errorf("systemctl: %w", err)
	}
	switch strings.TrimSpace(string(out)) {
	case "", "inactive", "failed":
		return false, nil
	}
	return true, nil
}

// StartUpdate resets the progress log and starts the updater detached from casaos.service (its own transient unit,
// so update.sh stopping casaos does not kill it). Returns immediately. All arguments are constants.
func StartUpdate() error {
	startMu.Lock() // serialises the check-then-truncate-then-start sequence between concurrent requests
	defer startMu.Unlock()
	if running, err := UpdateRunning(); err != nil {
		return err
	} else if running {
		return ErrUpdateRunning
	}
	if err := os.MkdirAll(filepath.Dir(UpgradeLogPath), 0o755); err != nil {
		return err
	}
	// Truncated here, not in the wrapper: the UI starts polling right away and must not see the previous run's marker.
	if err := os.WriteFile(UpgradeLogPath, []byte("Update requested "+time.Now().UTC().Format(time.RFC3339)+"  \n"), 0o640); err != nil {
		return err
	}
	_ = os.Chmod(UpgradeLogPath, 0o640)

	out, err := exec.Command(systemdRun, "--unit=mycasa-update", "--collect", "--no-block",
		"--description=MyCasa update", "--property=Type=oneshot", "--property=TimeoutStartSec=2h",
		"/bin/bash", "-c", UpdateWrapper, "mycasa-update", UpdateScriptURL, UpgradeLogPath).CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		_ = os.WriteFile(UpgradeLogPath, []byte("Could not start the updater: "+msg+"  \nCasaOS upgrade failed  \n"), 0o640)
		return fmt.Errorf("systemd-run: %w: %s", err, msg)
	}
	return nil
}

var startMu sync.Mutex

var ErrUpdateRunning = errors.New("an update is already running")
