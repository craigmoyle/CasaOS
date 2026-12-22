#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2015,SC2034,SC2164,SC2001,SC2086
# End-to-end tests of update.sh on OrbStack Debian machines (run from the Mac; not for CI).
#
#   release/test/e2e-orbstack.sh [seed] [main] [inject] [misc]      (default: main inject misc)
#
# Machines:
#   casaos-replica        real released CasaOS (baseline). NEVER modified: it is only cloned by `seed`.
#   casaos-update-seeded  stopped clone of the replica with a user, an app (busybox), /DATA file and custom config
#   casaos-update-test    working clone of -seeded, recreated at the start of every scenario
# Env: ASSETS=dir with the 9 release tarballs + .sha256 (default /tmp/upd/assets), NODE_IMAGE for the UI smoke test.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
REPO=$PWD
# shellcheck source=release/test/lib.sh
source release/test/lib.sh

REPLICA=${REPLICA:-casaos-replica}
SEED=${SEED:-casaos-update-seeded}
M=${M:-casaos-update-test}
ASSETS=${ASSETS:-/tmp/upd/assets}
WORKDIR=${WORKDIR:-/tmp/upd/e2e}
PW_NODE_MODULES=${PW_NODE_MODULES:-/tmp/pw/node_modules}
PLAYWRIGHT_IMAGE=${PLAYWRIGHT_IMAGE:-mcr.microsoft.com/playwright:v1.49.0-jammy}
USER_NAME=testadmin
USER_PASS='BaselinePass-123'
UI_OLD_BUNDLE=app.15331e6e.js
UI_NEW_BUNDLE=$(tar -tzf "$ASSETS"/linux-all-casaos-*.tar.gz | grep -o 'app\.[0-9a-f]*\.js' | head -n 1)
WS_HDRS=(-H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==')
SERVICES=(casaos-gateway casaos-message-bus casaos-user-service casaos-local-storage casaos-app-management rclone casaos)
mkdir -p "$WORKDIR"

section() { echo; echo "=== $*"; }
vm() { orb -m "$M" sudo bash -c "$1"; }
vm_ip() { orbctl list | awk -v m="$M" '$1==m{print $NF}'; }
# Run a vm-checks.sh function inside the machine; fold its PASS/FAIL lines into our totals.
vmx() { # function label [args]
    local out
    out=$(orb -m "$M" sudo bash /home/craig/vm-checks.sh "$@" 2>&1)
    echo "$out" | grep -E '^(PASS|FAIL|INFO)' || echo "$out"
    PASSES=$((PASSES + $(echo "$out" | grep -c '^PASS')))
    FAILS=$((FAILS + $(echo "$out" | grep -c '^FAIL')))
}
snap() { vm "bash /home/craig/vm-checks.sh snap $1"; }
code() { curl -s -m 8 -o /dev/null -w '%{http_code}' "$@" || true; }
wscode() { curl -s -m 5 -o /dev/null -w '%{http_code}' "${WS_HDRS[@]}" "$@" 2>/dev/null || true; }

wait_ready() { # all 7 units active, container running, gateway up
    local i
    for i in $(seq 1 90); do
        if vm 'for u in casaos-gateway casaos-message-bus casaos-user-service casaos-local-storage casaos-app-management rclone casaos; do systemctl is-active --quiet $u || exit 1; done; docker inspect -f "{{.State.Running}}" updatetest-app 2>/dev/null | grep -q true && curl -sf -m 3 http://127.0.0.1/ping >/dev/null' 2>/dev/null; then
            return 0
        fi
        sleep 4
    done
    return 1
}

fresh() { # recreate the working machine from the seeded snapshot
    section "fresh machine $M from $SEED"
    orbctl delete -f "$M" >/dev/null 2>&1 || true
    orbctl clone "$SEED" "$M" >/dev/null 2>&1 || { fail "clone $SEED -> $M"; return 1; }
    orbctl start "$M" >/dev/null 2>&1
    wait_ready && pass "machine ready (7 units active, container running)" || { fail "machine ready"; return 1; }
    IP=$(vm_ip)
    echo "INFO machine ip $IP"
    orb -m "$M" rm -rf /home/craig/assets >/dev/null 2>&1 # the seeded clone still holds older tarballs
    orb -m "$M" mkdir -p /home/craig/assets >/dev/null
    orb push -m "$M" "$ASSETS"/* /home/craig/assets/ >/dev/null 2>&1
    orb push -m "$M" "$REPO/update.sh" "$REPO/release/test/vm-checks.sh" /home/craig/ >/dev/null 2>&1
    # a token issued BEFORE the update, to prove it stops working afterwards
    vm 'source <(sed -n "/^login()/p;/^tokof()/p" /home/craig/vm-checks.sh); USER_NAME=testadmin; USER_PASS=BaselinePass-123; login | tokof > /root/state/tok-pre'
    vm 'cp -n /etc/casaos/app-management.conf /root/state/conf.base' # baseline conf (seeded clones predate this file)
    snap pre
}

expected_versions() { python3 - <<PY
import json
d=json.load(open("$REPO/release/release-set.json"))
for c in d["components"]: print(c["key"], c["tag"].lstrip("v"))
PY
}

run_update() { # extra env/args; output saved to $WORKDIR/last.out; echoes exit code
    local args=${2:-}
    orb -m "$M" sudo bash -c "env ${1:-CASAOS_LOCAL_ASSETS=/home/craig/assets} bash /home/craig/update.sh --yes $args" >"$WORKDIR/last.out" 2>&1
    echo $?
}

verify_baseline_restored() { # label
    vmx v_baseline "$1"
    eq "$1: UI bundle is the baseline's" "$(curl -s "http://$IP/" | grep -o 'app\.[0-9a-f]*\.js')" "$UI_OLD_BUNDLE"
    eq "$1: tokenless WebSocket upgrade is 101 again (baseline behaviour)" "$(wscode "http://$IP/v2/message_bus/event/casaos")" 101
}

verify_updated() { # label
    local old new
    vmx v_updated "$1" "$(expected_versions | tr '\n' ';')"
    old=$(vm 'cat /root/state/tok-pre')
    new=$(vm 'cat /root/state/tok-now')
    eq "$1: OLD token is rejected remotely (signing key regenerated)" "$(code -H "Authorization: $old" "http://$IP/v2/app_management/compose")" 401
    eq "$1: NEW token is accepted remotely" "$(code -H "Authorization: $new" "http://$IP/v2/app_management/compose")" 200
    # (from the Mac: a request from the machine itself is loopback and is not asked for a token)
    eq "$1: GET /v2/app_management/compose/updates with the new token -> 200" "$(code -H "Authorization: $new" "http://$IP/v2/app_management/compose/updates")" 200
    for p in /v2/app_management/compose/updates /v2/app_management/compose /v1/sys/hardware /v1/users/current /v1/disks /v2/app_management/apps; do
        eq "$1: tokenless GET $p from the Mac -> 401" "$(code "http://$IP$p")" 401
    done
    eq "$1: tokenless message-bus WebSocket upgrade -> 401 (was 101 on the baseline)" "$(wscode "http://$IP/v2/message_bus/event/casaos")" 401
    eq "$1: WebSocket upgrade with ?token= -> 101" "$(wscode "http://$IP/v2/message_bus/event/casaos?token=$new")" 101
    eq "$1: UI index serves the new bundle" "$(curl -s "http://$IP/" | grep -o 'app\.[0-9a-f]*\.js')" "$UI_NEW_BUNDLE"
}

ui_smoke() { # label
    if [[ ! -d $PW_NODE_MODULES ]]; then fail "$1: ui smoke (playwright node_modules missing at $PW_NODE_MODULES)"; return; fi
    local out
    out=$(docker run --rm --platform linux/amd64 --ipc=host -v "$PW_NODE_MODULES:/work/node_modules:ro" \
        -v "$REPO/release/test/ui-smoke.js:/work/ui-smoke.js:ro" -w /work -e BASE="http://$IP" -e CASA_USER="$USER_NAME" \
        -e CASA_PASS="$USER_PASS" "$PLAYWRIGHT_IMAGE" node ui-smoke.js 2>&1)
    echo "$out" | sed "s/^/  [ui-smoke] /"
    PASSES=$((PASSES + $(echo "$out" | grep -c '^PASS')))
    FAILS=$((FAILS + $(echo "$out" | grep -c '^FAIL')))
    [[ -n $out ]] || fail "$1: ui smoke produced no output"
}

# Build a copy of the assets with one file inside one tarball replaced; recompute that tarball's .sha256.
tamper() { # outdir asset member contentfile [mode]
    rm -rf "$1"
    mkdir -p "$1"
    cp "$ASSETS"/* "$1/"
    python3 - "$1" "$2" "$3" "$4" "${5:-755}" <<'PY'
import sys, tarfile, hashlib, shutil, io
out, asset, member, content, mode = sys.argv[1:6]
src = f"{out}/{asset}"
shutil.move(src, src + ".orig")
data = open(content, "rb").read()
with tarfile.open(src + ".orig") as tin, tarfile.open(src, "w:gz") as tout:
    for m in tin.getmembers():
        if m.name.lstrip("./") == member:
            m.size = len(data); m.mode = int(mode, 8)
            tout.addfile(m, io.BytesIO(data))
        else:
            tout.addfile(m, tin.extractfile(m) if m.isfile() else None)
import os; os.remove(src + ".orig")
h = hashlib.sha256(open(src, "rb").read()).hexdigest()
open(src + ".sha256", "w").write(f"{h}  {asset}\n")
PY
}

push_assets() { # dir -> /home/craig/<name>
    orb -m "$M" rm -rf "/home/craig/$2" >/dev/null 2>&1
    orb -m "$M" mkdir -p "/home/craig/$2" >/dev/null
    orb push -m "$M" "$1"/* "/home/craig/$2/" >/dev/null 2>&1
}

# SIGKILL the running update when the log shows <pattern>, then recover with --rollback.
kill_recover() { # label pattern
    local l=$1 pat=$2 out rc
    fresh || return
    section "inject $l: SIGKILL when the log shows '$pat' -> --rollback recovers"
    vm "rm -f /var/log/casaos-update.log
CASAOS_LOCAL_ASSETS=/home/craig/assets bash /home/craig/update.sh --yes >/root/kill.out 2>&1 &
pid=\$!
for i in \$(seq 1 6000); do grep -q '$pat' /var/log/casaos-update.log 2>/dev/null && break; sleep 0.02; done
kill -9 \$pid; pkill -9 -x cp; sleep 1
echo killed pid \$pid" 2>/dev/null
    sleep 2
    vmx v_interrupted "$l"
    out=$(vm 'bash /home/craig/update.sh --yes 2>&1; echo rc=$?'); echo "$out" | tail -4 | sed 's/^/  | /'
    has "$l a new update refuses and points at --rollback" "$out" "interrupted"
    has "$l refuses with non-zero exit" "$out" "rc=1"
    out=$(vm 'bash /home/craig/update.sh --check 2>&1 | grep -i interrupted')
    has "$l --check warns about the interrupted update" "$out" "interrupted"
    rc=$(run_update "CASAOS_LOCAL_ASSETS=/home/craig/assets" "--rollback")
    sed 's/^/  | /' "$WORKDIR/last.out" | tail -4
    eq "$l rollback exit code" "$rc" 0
    wait_ready && pass "$l all services and container back" || fail "$l all services back"
    verify_baseline_restored "$l after --rollback"
}

# ---------------------------------------------------------------------------
scenario_seed() {
    section "seed: clone $REPLICA (read-only use) -> $SEED with a user, app, /DATA file, custom config"
    orbctl delete -f "$M" >/dev/null 2>&1; orbctl delete -f "$SEED" >/dev/null 2>&1
    orbctl clone "$REPLICA" "$M" >/dev/null && orbctl start "$M" && sleep 45
    vm '
mkdir -p /root/state; B=http://127.0.0.1
key=$(curl -s $B/v1/users/status | sed -n "s/.*\"key\":\"\([^\"]*\)\".*/\1/p")
curl -s -X POST $B/v1/users/register -H "Content-Type: application/json" -d "{\"username\":\"'"$USER_NAME"'\",\"password\":\"'"$USER_PASS"'\",\"key\":\"$key\"}"; echo
curl -s -X POST $B/v1/users/login -H "Content-Type: application/json" -d "{\"username\":\"'"$USER_NAME"'\",\"password\":\"'"$USER_PASS"'\"}" | python3 -c "import json,sys;print(json.load(sys.stdin)[\"data\"][\"token\"][\"access_token\"])" > /root/state/token
T=$(cat /root/state/token)
curl -s -X POST $B/v1/users/current/custom/updatetest -H "Authorization: $T" -d "{\"marker\":\"custom-config-v1\",\"n\":42}"; echo
docker pull busybox >/dev/null 2>&1
cat > /root/state/app.yaml <<Y
name: updatetest-app
services:
  app:
    image: busybox:latest
    command: ["sleep","infinity"]
    container_name: updatetest-app
    restart: unless-stopped
    x-casaos:
      ports: []
x-casaos:
  architectures: [amd64]
  main: app
  title:
    en_us: Update Test App
  icon: https://example.invalid/icon.png
  category: Test
  description:
    en_us: busybox for update tests
  tagline:
    en_us: test
  index: /
  port_map: "0"
Y
curl -s -m 120 -X POST "$B/v2/app_management/compose" -H "Authorization: $T" -H "Content-Type: application/yaml" --data-binary @/root/state/app.yaml; echo; sleep 10
echo "payload preserve-me" > /DATA/update-test-file.txt; sha256sum /DATA/update-test-file.txt > /root/state/data.sha
(cd /usr/bin && sha256sum casaos*) > /dev/null
sha256sum /usr/bin/casaos* /usr/lib/systemd/system/*casaos* /usr/lib/systemd/system/rclone.service /usr/share/casaos/shell/* /usr/local/bin/mergerfs.ctl /etc/bash_completion.d/casaos* 2>/dev/null > /root/state/baseline.sha
cp /etc/casaos/app-management.conf /root/state/conf.base
(cd /etc/casaos && find . -type f -exec sha256sum {} \; | sort -k2) > /root/state/etc.sha
(cd /var/lib/casaos/www && find . -type f -exec sha256sum {} \; | sort -k2) | sha256sum > /root/state/www.sha
docker ps --format "{{.ID}} {{.Names}} {{.Status}}"; sync'
    orbctl stop "$M" && orbctl clone "$M" "$SEED" && orbctl delete -f "$M" >/dev/null 2>&1
    orbctl list
}

scenario_main() {
    fresh || return
    section "main 1/9: --check changes nothing"
    out=$(vm 'bash /home/craig/update.sh --check; echo rc=$?'); echo "$out" | sed 's/^/  | /' | grep -v 'NOT available'
    has "check prints the installed->target table" "$out" "COMPONENT"
    has "check says update needed" "$out" "update"
    has "check ends rc=0" "$out" "rc=0"
    snap post-check
    eq "check: binaries, /etc/casaos, units, container untouched" "$(vm 'diff -r /root/snap/pre /root/snap/post-check >/dev/null && echo same || echo DIFF')" same
    eq "check: no backup directory created" "$(vm 'ls -d /var/backups/casaos/2* 2>/dev/null | wc -l | tr -d " "')" 0
    eq "baseline: tokenless WebSocket upgrade is 101 (the hole being fixed)" "$(wscode "http://$IP/v2/message_bus/event/casaos")" 101

    section "main 2/9: real update, assets DOWNLOADED over HTTP from a local release mirror, sha256 verified"
    rm -rf "$WORKDIR/www"
    python3 - "$ASSETS" "$WORKDIR/www" <<'PY'
import json, os, sys
assets, root = sys.argv[1:3]
d = json.load(open("release/release-set.json"))
for c in d["components"]:
    dst = f"{root}/{c['repo']}/releases/download/{c['tag']}"
    os.makedirs(dst, exist_ok=True)
    for suffix in ("", ".sha256"):
        os.symlink(f"{assets}/{c['asset']}{suffix}", f"{dst}/{c['asset']}{suffix}")
PY
    (cd "$WORKDIR/www" && python3 -m http.server 8099 --bind 0.0.0.0 >"$WORKDIR/http.log" 2>&1 &)
    sleep 1
    MACIP=${MAC_IP:-$(ifconfig | awk '/inet 192\.168\.139\./{print $2; exit}')}
    echo "INFO release mirror http://$MACIP:8099"
    snap pre-update
    start=$SECONDS
    rc=$(run_update "CASAOS_RELEASE_BASE_URL=http://$MACIP:8099")
    echo "INFO update took $((SECONDS - start))s"
    eq "update exit code" "$rc" 0
    sed 's/^/  | /' "$WORKDIR/last.out" | grep -v 'NOT available' | tail -60
    has "update output mentions re-login" "$(cat "$WORKDIR/last.out")" "log in again"
    has "update output mentions hard refresh" "$(cat "$WORKDIR/last.out")" "Hard-refresh"
    has "assets were downloaded (not local)" "$(grep -c 'Downloading' "$WORKDIR/last.out")" "9"
    pkill -f 'http.server 8099' || true

    section "main 3/9: verification after update"
    verify_updated "post-update"

    section "main 4/9: headless-browser smoke test of the NEW UI against the NEW message bus"
    ui_smoke "post-update"

    section "main 5/9: reboot (orbctl restart) -> everything returns by itself"
    orbctl restart "$M" >/dev/null 2>&1
    sleep 20
    wait_ready && pass "after reboot: all 7 units active, container running, gateway up" || fail "after reboot: machine ready"
    IP=$(vm_ip)
    vmx v_reboot "after reboot"
    eq "after reboot: tokenless WebSocket upgrade still 401" "$(wscode "http://$IP/v2/message_bus/event/casaos")" 401
    snap post-reboot

    section "main 6/9: --rollback restores the baseline exactly"
    start=$SECONDS
    rc=$(run_update "CASAOS_LOCAL_ASSETS=/home/craig/assets" "--rollback")
    # run_update passes --yes first; --rollback with no ID = latest backup
    echo "INFO rollback took $((SECONDS - start))s"
    eq "rollback exit code" "$rc" 0
    sed 's/^/  | /' "$WORKDIR/last.out" | tail -25
    verify_baseline_restored "after rollback"
    eq "after rollback: container StartedAt not reset by the rollback" "$(vm "docker inspect -f '{{.State.StartedAt}}' updatetest-app")" "$(vm "cut -d' ' -f2 /root/snap/post-reboot/container")"
    has "list-backups shows the rolled-back backup and the safety copy" "$(vm 'bash /home/craig/update.sh --list-backups')" "pre-rollback"

    section "main 7/9: update again after the rollback (also tests backup retention: 6 fake old backups present)"
    vm 'for i in 1 2 3 4 5 6; do d=/var/backups/casaos/2020010100000${i}Z; mkdir -p $d; echo done > $d/PHASE; done'
    snap pre-update
    rc=$(run_update "CASAOS_LOCAL_ASSETS=/home/craig/assets")
    eq "second update exit code" "$rc" 0
    verify_updated "re-update"
    eq "retention: only the newest 5 backups are kept" "$(vm 'ls -d /var/backups/casaos/2* | wc -l | tr -d " "')" 5
    eq "retention: the oldest fake backups were pruned" "$(vm 'ls -d /var/backups/casaos/20200101000001Z /var/backups/casaos/20200101000002Z 2>/dev/null | wc -l | tr -d " "')" 0

    section "main 8/9: idempotency: update when already up to date"
    snap before-noop
    rc=$(run_update "CASAOS_LOCAL_ASSETS=/home/craig/assets")
    eq "no-op update exit code" "$rc" 0
    has "no-op says already up to date" "$(cat "$WORKDIR/last.out")" "already up to date"
    snap after-noop
    eq "no-op: nothing restarted or changed (invocation ids, binaries)" "$(vm 'diff /root/snap/before-noop/invocations /root/snap/after-noop/invocations >/dev/null && diff /root/snap/before-noop/bins /root/snap/after-noop/bins >/dev/null && echo same || echo DIFF')" same
    eq "--check when up to date says so (rc 0)" "$(vm 'bash /home/craig/update.sh --check | grep -c "already at the target"')" 1

    section "main 9/9: final UI smoke"
    ui_smoke "final"
}

# The REAL path: update.sh fetched from GitHub raw, no CASAOS_* overrides, so it downloads the published releases.
# ASSETS must hold the published tarballs (only the UI one is read, for the bundle name).
scenario_real() {
    fresh || return
    section "real: update.sh from raw.githubusercontent.com, assets downloaded from the published GitHub releases"
    vm 'curl -fsSL https://raw.githubusercontent.com/craigmoyle/CasaOS/release/craig/update.sh -o /home/craig/update-raw.sh && sha256sum /home/craig/update-raw.sh'
    snap pre-update
    orb -m "$M" sudo bash -c 'bash /home/craig/update-raw.sh --check' >"$WORKDIR/last.out" 2>&1
    has "real: --check says all assets are published" "$(grep -c 'published:' "$WORKDIR/last.out")" 9
    orb -m "$M" sudo bash -c 'bash /home/craig/update-raw.sh --yes' >"$WORKDIR/last.out" 2>&1
    eq "real: update exit code" "$?" 0
    sed 's/^/  | /' "$WORKDIR/last.out" | tail -30
    has "real: assets were downloaded (not local)" "$(grep -c 'Downloading' "$WORKDIR/last.out")" 9
    verify_updated "real"
}

scenario_inject() {
    local snapdiff rc
    # (a) corrupted checksum
    fresh || return
    section "inject (a): corrupted sha256 -> abort before touching anything"
    rm -rf "$WORKDIR/bad-sha"; mkdir -p "$WORKDIR/bad-sha"; cp "$ASSETS"/* "$WORKDIR/bad-sha/"
    f=$(ls "$WORKDIR"/bad-sha/linux-amd64-casaos-local-storage-*.sha256)
    python3 - "$f" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
open(p, "w").write(("0" if s[0] != "0" else "1") + s[1:])
PY
    push_assets "$WORKDIR/bad-sha" bad-sha
    rc=$(run_update "CASAOS_LOCAL_ASSETS=/home/craig/bad-sha")
    sed 's/^/  | /' "$WORKDIR/last.out" | tail -8
    [[ $rc != 0 ]] && pass "(a) exit code is non-zero ($rc)" || fail "(a) exit code is non-zero"
    has "(a) says checksum mismatch" "$(cat "$WORKDIR/last.out")" "Checksum mismatch"
    has "(a) says nothing was changed" "$(cat "$WORKDIR/last.out")" "nothing has been changed"
    snap post-a
    eq "(a) binaries, units, /etc/casaos, UI, container, DATA identical" "$(vm 'bash /home/craig/vm-checks.sh same pre post-a bins etc www container data')" same
    eq "(a) no service was restarted (invocation ids unchanged)" "$(vm 'cmp -s /root/snap/pre/invocations /root/snap/post-a/invocations && echo same || echo DIFF')" same
    eq "(a) no backup directory, no marker" "$(vm 'ls -d /var/backups/casaos/2* /var/backups/casaos/.in-progress 2>/dev/null | wc -l | tr -d " "')" 0

    # (a2) release not published (HTTP 404)
    section "inject (a2): asset missing on the release server (404) -> abort cleanly"
    MACIP=${MAC_IP:-$(ifconfig | awk '/inet 192\.168\.139\./{print $2; exit}')}
    rm -rf "$WORKDIR/www404"; mkdir -p "$WORKDIR/www404"
    (cd "$WORKDIR/www404" && python3 -m http.server 8098 --bind 0.0.0.0 >"$WORKDIR/http404.log" 2>&1 &)
    sleep 1
    rc=$(run_update "CASAOS_RELEASE_BASE_URL=http://$MACIP:8098")
    pkill -f 'http.server 8098' || true
    sed 's/^/  | /' "$WORKDIR/last.out" | tail -4
    [[ $rc != 0 ]] && pass "(a2) exit code is non-zero ($rc)" || fail "(a2) exit code non-zero"
    has "(a2) says download failed" "$(cat "$WORKDIR/last.out")" "Download failed"
    snap post-a2
    eq "(a2) nothing changed" "$(vm 'for x in bins etc www container; do cmp -s /root/snap/pre/$x /root/snap/post-a2/$x || echo "DIFF:$x"; done; cmp -s /root/snap/pre/invocations /root/snap/post-a2/invocations || echo DIFF:inv; echo end')" end

    # (b) a service that fails to start after the update
    section "inject (b): user-service binary that exits 1 -> automatic rollback"
    printf '#!/bin/sh\ncase "$1" in -v) echo v0.4.18; exit 0;; esac\necho broken >&2\nexit 1\n' >"$WORKDIR/broken-bin"
    tamper "$WORKDIR/bad-svc" linux-amd64-casaos-user-service-v0.4.18.tar.gz build/sysroot/usr/bin/casaos-user-service "$WORKDIR/broken-bin"
    push_assets "$WORKDIR/bad-svc" bad-svc
    rc=$(run_update "CASAOS_LOCAL_ASSETS=/home/craig/bad-svc")
    sed 's/^/  | /' "$WORKDIR/last.out" | tail -30
    [[ $rc != 0 ]] && pass "(b) update reports failure ($rc)" || fail "(b) update reports failure"
    has "(b) announces automatic rollback" "$(cat "$WORKDIR/last.out")" "Rolling back"
    has "(b) confirms rollback" "$(cat "$WORKDIR/last.out")" "Rolled back"
    verify_baseline_restored "(b) after auto-rollback"
    eq "(b) backup phase recorded as rolledback" "$(vm 'cat /var/backups/casaos/2*/PHASE | tr "\n" " "')" "rolledback "

    # (b2) setup script fails after the files were copied
    section "inject (b2): a setup script fails after files were copied -> automatic rollback (incl. removal of new files)"
    printf '#!/bin/bash\necho "simulated setup failure"\nexit 1\n' >"$WORKDIR/bad-setup.sh"
    tamper "$WORKDIR/bad-setup" linux-amd64-casaos-v0.4.19.tar.gz build/scripts/setup/script.d/03-setup-casaos.sh "$WORKDIR/bad-setup.sh"
    push_assets "$WORKDIR/bad-setup" bad-setup
    rc=$(run_update "CASAOS_LOCAL_ASSETS=/home/craig/bad-setup")
    sed 's/^/  | /' "$WORKDIR/last.out" | tail -14
    [[ $rc != 0 ]] && pass "(b2) update reports failure ($rc)" || fail "(b2) update reports failure"
    has "(b2) shows the failing script output" "$(cat "$WORKDIR/last.out")" "simulated setup failure"
    has "(b2) confirms rollback" "$(cat "$WORKDIR/last.out")" "Rolled back"
    verify_baseline_restored "(b2) after auto-rollback"
    eq "(b2) files added by the update were removed (e.g. /usr/bin/appfile2compose, .buildroot unit)" "$(vm 'ls /usr/bin/appfile2compose /usr/lib/systemd/system/casaos-gateway.service.buildroot 2>&1 | grep -c "No such"')" "0"

    scenario_kill

    # (c2) SIGTERM midway: the script itself rolls back
    fresh || return
    section "inject (c2): SIGTERM during the file copy -> the script rolls itself back"
    vm 'rm -f /var/log/casaos-update.log
CASAOS_LOCAL_ASSETS=/home/craig/assets bash /home/craig/update.sh --yes >/root/term.out 2>&1 &
pid=$!
for i in $(seq 1 6000); do grep -q "Installing CasaOS files" /var/log/casaos-update.log 2>/dev/null && break; sleep 0.02; done
kill -TERM $pid; wait $pid; echo "script exit=$?" > /root/term.rc' 2>/dev/null
    out=$(vm 'cat /root/term.rc; grep -E "Rolling back|Rolled back" /root/term.out')
    echo "$out" | sed 's/^/  | /'
    has "(c2) script exited 143 (SIGTERM)" "$out" "script exit=143"
    has "(c2) rolled itself back" "$out" "Rolled back"
    verify_baseline_restored "(c2) after SIGTERM auto-rollback"

    # (d) docker stopped
    fresh || return
    section "inject (d): Docker stopped -> preflight refuses before touching anything"
    vm 'systemctl stop docker.socket docker; systemctl is-active docker || true; for u in casaos-gateway casaos-message-bus casaos-user-service casaos-local-storage casaos-app-management rclone casaos; do echo "$u $(systemctl show -p InvocationID --value $u)"; done > /root/snap/pre/invocations; (cd /usr/bin && sha256sum casaos*) > /root/snap/pre/bins2'
    rc=$(run_update)
    sed 's/^/  | /' "$WORKDIR/last.out" | tail -3
    [[ $rc != 0 ]] && pass "(d) exit code is non-zero ($rc)" || fail "(d) exit code non-zero"
    has "(d) message says Docker is not running" "$(cat "$WORKDIR/last.out")" "Docker is not running"
    eq "(d) nothing changed (binaries, no backup, services not restarted)" "$(vm '(cd /usr/bin && sha256sum casaos*) | cmp -s - /root/snap/pre/bins2 || echo DIFF; for u in casaos-gateway casaos-message-bus casaos-user-service casaos-local-storage casaos-app-management rclone casaos; do echo "$u $(systemctl show -p InvocationID --value $u)"; done | cmp -s - /root/snap/pre/invocations || echo DIFFINV; ls -d /var/backups/casaos/2* 2>/dev/null; echo end')" end
    vm 'systemctl start docker' >/dev/null 2>&1
}

scenario_kill() {
    kill_recover "(c)" "Installing CasaOS files"
    kill_recover "(c3)" "Running setup 03-setup-casaos.sh"
}

scenario_misc() {
    fresh || return
    section "misc: argument, privilege, environment guards"
    out=$(orb -m "$M" bash -c 'bash /home/craig/update.sh --yes 2>&1; echo rc=$?')
    has "non-root update refused" "$out" "Run as root"
    out=$(orb -m "$M" bash -c 'bash /home/craig/update.sh --check 2>&1; echo rc=$?')
    has "non-root --check works" "$out" "COMPONENT"
    has "non-root --check rc=0" "$out" "rc=0"
    out=$(vm 'bash /home/craig/update.sh --bogus 2>&1; echo rc=$?'); has "unknown flag rc=2" "$out" "rc=2"
    out=$(vm 'mv /usr/bin/casaos /usr/bin/casaos.x; bash /home/craig/update.sh --check 2>&1; echo rc=$?; mv /usr/bin/casaos.x /usr/bin/casaos')
    has "CasaOS not installed: refused with install hint" "$out" "CasaOS is not installed"
    has "CasaOS not installed: rc=1" "$out" "rc=1"
    out=$(vm 'bash /home/craig/update.sh --rollback --yes 2>&1; echo rc=$?'); has "rollback with no backups: clear error" "$out" "No backups found"
    out=$(vm 'bash /home/craig/update.sh --list-backups 2>&1; echo rc=$?'); has "list-backups with no backups rc=0" "$out" "rc=0"
    # concurrency: hold the lock, then try to update
    out=$(vm 'exec 9>/run/casaos-update.lock; flock -n 9; bash /home/craig/update.sh --yes 2>&1; echo rc=$?')
    has "concurrent run refused by the lock" "$out" "Another update/rollback is already running"
    out=$(vm 'CASAOS_LOCAL_ASSETS=/nonexistent bash /home/craig/update.sh --yes 2>&1; echo rc=$?')
    has "missing local assets: clear error" "$out" "Local asset or checksum missing"
    snap post-misc
    eq "misc: nothing changed" "$(vm 'for x in bins etc www container; do cmp -s /root/snap/pre/$x /root/snap/post-misc/$x || echo DIFF:$x; done; cmp -s /root/snap/pre/invocations /root/snap/post-misc/invocations || echo DIFFINV; echo end')" end
}

main() {
    local sc
    local -a list=("$@")
    ((${#list[@]})) || list=(main inject misc)
    for sc in "${list[@]}"; do
        "scenario_$sc"
    done
    section "SUMMARY"
    summary
}
main "$@"
