#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2015,SC2034,SC2164,SC2001,SC2086
# Runs INSIDE the OrbStack test machine (as root), driven by e2e-orbstack.sh:  vm-checks.sh <function> <label> [args]
# Prints PASS/FAIL lines. Never prints tokens or passwords.
set -uo pipefail
USER_NAME=testadmin
USER_PASS='BaselinePass-123'
SERVICES=(casaos-gateway casaos-message-bus casaos-user-service casaos-local-storage casaos-app-management rclone casaos)
SNAP=/root/snap
STATE=/root/state
OLD_BUNDLE=app.15331e6e.js
NEW_BUNDLE=$(tar -tzf /home/craig/assets/linux-all-casaos-*.tar.gz 2>/dev/null | grep -o 'app\.[0-9a-f]*\.js' | head -n 1) # the bundle name depends on the build

p() { echo "PASS $1"; }
f() { echo "FAIL $1${2:+ :: $2}"; }
chk() { local n=$1; shift; if "$@" >/dev/null 2>&1; then p "$n"; else f "$n"; fi; }
eqv() { if [[ $2 == "$3" ]]; then p "$1"; else f "$1" "got [$2] want [$3]"; fi; }
login() { curl -s -m 15 -X POST http://127.0.0.1/v1/users/login -H 'Content-Type: application/json' -d "{\"username\":\"$USER_NAME\",\"password\":\"$USER_PASS\"}"; }
tokof() { python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["token"]["access_token"])' 2>/dev/null; }
running() { [[ $(docker inspect -f '{{.State.Running}}' updatetest-app 2>/dev/null) == true ]]; }

# snap <name>: everything compared before/after
snap() {
    local d=$SNAP/$1 u
    mkdir -p "$d"
    (cd /usr/bin && sha256sum casaos*) >"$d/bins"
    sha256sum /usr/lib/systemd/system/*casaos* /usr/lib/systemd/system/rclone.service /usr/share/casaos/shell/* /usr/local/bin/mergerfs.ctl /etc/bash_completion.d/casaos* >>"$d/bins" 2>/dev/null
    (cd /etc/casaos && find . -type f -exec sha256sum {} \; | sort -k2) >"$d/etc"
    (cd /var/lib/casaos/www && find . -type f -exec sha256sum {} \; | sort -k2) | sha256sum >"$d/www"
    docker inspect updatetest-app --format '{{.Id}} {{.State.StartedAt}} {{.State.Running}}' >"$d/container"
    for u in "${SERVICES[@]}"; do echo "$u $(systemctl show -p InvocationID --value "$u")"; done >"$d/invocations"
    sha256sum /DATA/update-test-file.txt >"$d/data"
}

# same <a> <b> <what...>: snapshots equal on the listed items
same() {
    local a=$1 b=$2 x diffs=""
    shift 2
    for x in "$@"; do cmp -s "$SNAP/$a/$x" "$SNAP/$b/$x" || diffs+=" $x"; done
    echo "${diffs:-same}"
}

common_data_checks() { # label
    local T
    chk "$1: /DATA file intact" sha256sum -c --status $STATE/data.sha
    T=$(login | tokof)
    chk "$1: login with the same password works" test -n "$T"
    echo "$T" >$STATE/tok-now
    eqv "$1: custom user config kept" "$(curl -s 127.0.0.1/v1/users/current/custom/updatetest -H "Authorization: $T" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["marker"])' 2>/dev/null)" custom-config-v1
    chk "$1: app still listed through the API" sh -c "curl -s 127.0.0.1/v2/app_management/compose -H 'Authorization: $T' | grep -q updatetest-app"
    eqv "$1: container id unchanged" "$(docker inspect -f '{{.Id}}' updatetest-app)" "$(cut -d' ' -f1 $SNAP/pre/container)"
    chk "$1: container running" running
}

v_baseline() {
    local l=$1 u
    chk "$l: binaries, units, shell scripts identical to the baseline (sha256)" sha256sum -c --quiet $STATE/baseline.sha
    (cd /etc/casaos && find . -type f -exec sha256sum {} \; | sort -k2) | diff -q - $STATE/etc.sha >/dev/null && p "$l: /etc/casaos identical to baseline" || f "$l: /etc/casaos differs"
    (cd /var/lib/casaos/www && find . -type f -exec sha256sum {} \; | sort -k2) | sha256sum | diff -q - $STATE/www.sha >/dev/null && p "$l: UI tree identical to baseline" || f "$l: UI tree differs"
    for u in "${SERVICES[@]}"; do chk "$l: $u active" systemctl is-active --quiet "$u"; done
    eqv "$l: casaos -v" "$(casaos -v)" v0.4.15
    chk "$l: app-management.conf has the original casaos.app store line (rollback restored it)" grep -qx 'appstore = https://casaos.app/store/main.zip' /etc/casaos/app-management.conf
    chk "$l: app-management.conf has no fork store URL" sh -c '! grep -q craigmoyle /etc/casaos/app-management.conf'
    eqv "$l: gateway -v" "$(casaos-gateway -v)" v0.4.8
    eqv "$l: API version" "$(curl -s 127.0.0.1/v1/sys/version/current)" 0.4.15
    common_data_checks "$l"
    chk "$l: no release-set state file left over" test ! -e /var/lib/casaos/release-set.installed
    chk "$l: no interrupted-update marker" test ! -e /var/backups/casaos/.in-progress
    chk "$l: no work dirs left in /var/tmp" sh -c '! ls /var/tmp | grep -q casaos-update'
}

get_version() {
    case $1 in
    casaos) casaos -v ;;
    cli) casaos-cli version | sed -n 1p ;;
    ui | appstore) sed -n "s/^$1=//p" /var/lib/casaos/release-set.installed ;;
    *) "casaos-$1" -v ;;
    esac
}

v_updated() { # label "key ver;key ver;..."
    local l=$1 e k v u
    IFS=';' read -ra A <<<"$2"
    for u in "${SERVICES[@]}"; do chk "$l: $u active" systemctl is-active --quiet "$u"; done
    for u in "${SERVICES[@]}"; do chk "$l: $u enabled" systemctl is-enabled --quiet "$u"; done
    for e in "${A[@]}"; do
        k=${e%% *} v=${e#* }
        [[ -n $k ]] || continue
        eqv "$l: $k version" "$(get_version "$k" | sed 's/^v//')" "$v"
        [[ $k == ui ]] && chk "$l: UI app bundle reports version v$v" grep -qF "\"npm_package_version\":\"v$v\"" /var/lib/casaos/www/$NEW_BUNDLE
    done
    eqv "$l: API /v1/sys/version/current" "$(curl -s 127.0.0.1/v1/sys/version/current)" 0.4.27
    eqv "$l: container StartedAt unchanged (uptime not reset)" "$(docker inspect -f '{{.State.StartedAt}}' updatetest-app)" "$(cut -d' ' -f2 $SNAP/pre-update/container)"
    common_data_checks "$l"
    chk "$l: new UI bundle is served" sh -c "curl -s 127.0.0.1/ | grep -q $NEW_BUNDLE"
    chk "$l: stale old UI bundle removed" test ! -e /var/lib/casaos/www/$OLD_BUNDLE
    chk "$l: /var/lib/casaos/manifest lists the new files" grep -q usr/bin/casaos-gateway /var/lib/casaos/manifest
    chk "$l: installed files are owned by root" sh -c '! find /usr/bin/casaos* /etc/casaos /usr/lib/systemd/system/casaos* /var/lib/casaos/www ! -user root | grep -q .'
    # user config files are kept exactly (only *.sample / env / start.d are shipped by the tarballs)
    (cd /etc/casaos && for x in *.conf gateway.ini; do [ "$x" = app-management.conf ] || sha256sum "$x" | sed 's#  #  ./#'; done) >/tmp/cur.etc
    eqv "$l: /etc/casaos *.conf (except app-management.conf) and gateway.ini unchanged" "$(grep -Fxvc -f $SNAP/pre/etc /tmp/cur.etc || true)" 0
    v_features "$l"
    v_fixes "$l"
    v_tokens "$l"
    v_values "$l"
    chk "$l: a complete backup exists" sh -c 'for d in /var/backups/casaos/2*; do [ "$(cat $d/PHASE)" = done ] && [ -s $d/files.tar.gz ] && exit 0; done; exit 1'
    chk "$l: log file written" test -s /var/log/casaos-update.log
    chk "$l: no interrupted-update marker" test ! -e /var/backups/casaos/.in-progress
    chk "$l: no work dirs left in /var/tmp" sh -c '! ls /var/tmp | grep -q casaos-update'
}

# New in this set: store switch, image-update API, crash fixes. Needs /root/state/conf.base (the baseline app-management.conf).
v_features() {
    local l=$1 T pid0 pid1 c
    local NEW=https://craigmoyle.github.io/MyCasa-AppStore/store/main.zip
    eqv "$l: app-management.conf: only the casaos.app line changed (store switched, big-bear line kept)" "$(diff <(sed "s#^appstore = https://casaos.app/store/main.zip#appstore = $NEW#" $STATE/conf.base) /etc/casaos/app-management.conf >/dev/null && echo same || echo DIFF)" same
    eqv "$l: app-management.conf lists the new store once and no casaos.app" "$(grep -c "^appstore = $NEW$" /etc/casaos/app-management.conf)/$(grep -Fc 'casaos.app/' /etc/casaos/app-management.conf)" 1/0
    chk "$l: update summary mentioned the store switch" grep -q 'App store source' /var/log/casaos-update.log
    T=$(cat $STATE/tok-now)
    c=$(curl -s -m 8 -o /dev/null -w '%{http_code}' 127.0.0.1/v2/app_management/compose/updates -H "Authorization: $T")
    eqv "$l: GET /v2/app_management/compose/updates with token via gateway" "$c" 200
    chk "$l: updates body is JSON with data" sh -c "curl -s -m 8 127.0.0.1/v2/app_management/compose/updates -H 'Authorization: $T' | python3 -c 'import json,sys;d=json.load(sys.stdin);assert isinstance(d,dict)'"
    pid0=$(systemctl show -p MainPID --value casaos)
    for _ in 1 2 3; do
        c=$(curl -s -m 8 -o /dev/null -w '%{http_code}' 127.0.0.1/v1/file/ws -H "Authorization: $T")
    done
    eqv "$l: plain GET /v1/file/ws (token, via gateway) -> 400" "$c" 400
    sleep 1
    pid1=$(systemctl show -p MainPID --value casaos)
    eqv "$l: casaos kept its PID after the bad WebSocket GETs (no crash)" "$pid1" "$pid0"
    eqv "$l: casaos NRestarts still 0" "$(systemctl show -p NRestarts --value casaos)" 0
    chk "$l: no panic in the casaos journal" sh -c '! journalctl -u casaos --no-pager -n 200 | grep -qiE "panic|nil pointer"'
}

# v0.4.23 set: no secrets in the request log, a rejected file move keeps its source, /v1/disks still works.
v_fixes() {
    local l=$1 T since out dst
    T=$(cat $STATE/tok-now)
    since=$(date '+%Y-%m-%d %H:%M:%S')
    # the requests a browser makes with the token (and the terminal password) in the URL; none must reach the journal
    curl -s -m 3 -o /dev/null "http://127.0.0.1/v2/message_bus/event/casaos?token=$T" -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='
    curl -s -m 5 -o /dev/null "http://127.0.0.1/v1/file/ws?token=$T"
    curl -s -m 8 -o /dev/null "http://127.0.0.1/v1/sys/wsssh?token=$T&username=root&password=canary-pw-9f3&port=22" -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='
    curl -s -m 5 -o /dev/null "http://127.0.0.1/v1/container/nonexistent/terminal?token=$T" -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='
    sleep 2
    out=$(journalctl -u casaos --since "$since" --no-pager)
    eqv "$l: casaos journal logged the requests (path only)" "$([[ $out == *'"path":"/v1/'* ]] && echo yes)" yes
    eqv "$l: no 'token=' in journalctl -u casaos after websocket connects with ?token=" "$(echo "$out" | grep -c 'token=')" 0
    eqv "$l: no terminal password in journalctl -u casaos" "$(echo "$out" | grep -c 'canary-pw-9f3')" 0
    eqv "$l: no 'token=' in journalctl -u casaos-app-management (container terminal)" "$(journalctl -u casaos-app-management --since "$since" --no-pager | grep -c 'token=')" 0
    # a move into a missing folder is refused and the source stays
    dst=/DATA/movereject-missing-$$
    echo move-reject-test >/DATA/movereject.txt
    out=$(curl -s -m 10 -X POST http://127.0.0.1/v1/batch/task -H "Authorization: $T" -H 'Content-Type: application/json' -d "{\"type\":\"move\",\"to\":\"$dst\",\"style\":\"overwrite\",\"item\":[{\"from\":\"/DATA/movereject.txt\"}]}")
    sleep 4
    eqv "$l: move into a missing folder is rejected (success != 200)" "$(echo "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["success"] != 200)' 2>/dev/null)" True
    eqv "$l: the source of the rejected move is intact" "$(cat /DATA/movereject.txt 2>/dev/null)" move-reject-test
    chk "$l: no folder was created at the destination" test ! -e $dst
    rm -f /DATA/movereject.txt
    eqv "$l: GET /v1/disks with token via gateway -> 200" "$(curl -s -m 8 -o /dev/null -w '%{http_code}' 127.0.0.1/v1/disks -H "Authorization: $T")" 200
}

# v0.4.25 set: user-service and local-storage keep tokens out of the journal.
v_tokens() {
    local l=$1 T since u path
    T=$(cat $STATE/tok-now)
    since=$(date '+%Y-%m-%d %H:%M:%S')
    curl -s -m 8 -o /dev/null "http://127.0.0.1/v1/users/current?token=$T"
    curl -s -m 8 -o /dev/null "http://127.0.0.1/v2/local_storage/mount?token=$T"
    sleep 2
    for u in user-service:/v1/users/current local-storage:/v2/local_storage/mount; do
        path=${u#*:} u=casaos-${u%%:*}
        chk "$l: $u journal logged the tokened request" sh -c "journalctl -u $u --since '$since' --no-pager | grep -q '$path'"
        eqv "$l: no 'token=' in journalctl -u $u" "$(journalctl -u "$u" --since "$since" --no-pager | grep -c 'token=')" 0
    done
}

# v0.4.25 set: env values with $ = and quotes survive install and Settings saves (GET yaml, PUT it back, as the UI does).
v_values() {
    T=$(cat $STATE/tok-now) python3 - "$1" <<'PY'
import json, os, re, subprocess, sys, time, urllib.request
label, T, app = sys.argv[1], os.environ["T"], "roundtrip-app"
want = {"V_DOLLAR": "pa$word$$2$", "V_EQUALS": "abc=def==", "V_QUOTES": 'say "hi" it\'s', "V_HEX": "0123456789012345678901234567"}
def api(method, path, body=None, yaml=True):
    h = {"Authorization": T}
    if yaml:
        h["Accept"] = h["Content-Type"] = "application/yaml"
    req = urllib.request.Request("http://127.0.0.1/v2/app_management/compose" + path, data=body and body.encode(), headers=h, method=method)
    with urllib.request.urlopen(req, timeout=120) as r:
        return r.read().decode()
def env():
    out = subprocess.run(["docker", "inspect", "-f", "{{json .Config.Env}}", app], capture_output=True, text=True).stdout
    e = dict(x.split("=", 1) for x in json.loads(out.strip() or "[]"))
    return {k: e[k] for k in e if k in want or k == "TOUCH"}
def check(name, expect):
    for _ in range(60):
        if env() == expect:
            break
        time.sleep(1)
    got = env()
    print("PASS %s: %s" % (label, name) if got == expect else "FAIL %s: %s :: got %r" % (label, name, got))
# a compose file writes a literal $ as $$ (the UI install form does the same)
environment = "".join("      %s: %s\n" % (k, json.dumps(v.replace("$", "$$"))) for k, v in want.items())
doc = """name: %s
services:
  app:
    image: busybox:latest
    command: ["sleep","infinity"]
    container_name: %s
    environment:
%sx-casaos:
  main: app
  title:
    en_us: roundtrip
""" % (app, app, environment)
try:
    api("POST", "", doc)
    check("install keeps env values with $ = and quotes", want)
    api("PUT", "/" + app, api("GET", "/" + app))
    time.sleep(8)
    check("GET + save keeps the env values", want)
    saved = api("GET", "/" + app)
    touched, n = re.subn(r"(?m)^(\s*)environment:\n(\s+)", lambda m: '%senvironment:\n%sTOUCH: "1"\n%s' % (m[1], m[2], m[2]), saved)
    api("PUT", "/" + app, touched)
    check("second save (one value added, container recreated) keeps the env values", dict(want, TOUCH="1") if n == 1 else None)
except Exception as e:
    print("FAIL %s: env round trip through the compose API :: %r" % (label, e))
finally:
    try:
        api("DELETE", "/" + app, yaml=False)
    except Exception as e:
        print("INFO cleanup:", e)
    for _ in range(30):
        if subprocess.run(["docker", "inspect", app], capture_output=True).returncode:
            break
        time.sleep(1)
PY
}

v_reboot() {
    local l=$1 u T
    for u in "${SERVICES[@]}"; do chk "$l: $u active" systemctl is-active --quiet "$u"; done
    eqv "$l: container id" "$(docker inspect -f '{{.Id}}' updatetest-app)" "$(cut -d' ' -f1 $SNAP/pre/container)"
    chk "$l: container running (Docker restart policy unless-stopped)" running
    eqv "$l: casaos -v" "$(casaos -v)" v0.4.27
    eqv "$l: units started in dependency order" "$(journalctl -b -o short-monotonic -u casaos-gateway -u casaos-message-bus -u casaos-user-service -u casaos-local-storage -u casaos-app-management --no-pager | grep -E 'systemd\[1\]: Started' | sed -E 's/.*Started (casaos-[a-z-]+)\.service.*/\1/' | paste -sd' ' -)" 'casaos-gateway casaos-message-bus casaos-user-service casaos-local-storage casaos-app-management'
    T=$(login | tokof)
    chk "$l: login works" test -n "$T"
    echo "INFO container StartedAt after reboot: $(docker inspect -f '{{.State.StartedAt}}' updatetest-app)"
}

v_interrupted() {
    local l=$1 n=0 u
    chk "$l: interrupted marker exists" test -e /var/backups/casaos/.in-progress
    eqv "$l: backup phase is 'applying'" "$(cat /var/backups/casaos/2*/PHASE)" applying
    for u in "${SERVICES[@]}"; do systemctl is-active --quiet "$u" && n=$((n + 1)); done
    eqv "$l: services are down (half-updated system)" "$n" 0
    echo "INFO state at kill: casaos -v=$(casaos -v 2>&1) gateway -v=$(casaos-gateway -v 2>&1) new-ui=$(test -e /var/lib/casaos/www/$NEW_BUNDLE && echo yes || echo no) setup-ran=$(test -e /var/lib/casaos/release-set.installed && echo yes || echo no)"
}

"$@"
