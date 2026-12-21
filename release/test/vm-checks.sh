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
NEW_BUNDLE=app.253e87ef.js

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
    done
    eqv "$l: API /v1/sys/version/current" "$(curl -s 127.0.0.1/v1/sys/version/current)" 0.4.18
    eqv "$l: container StartedAt unchanged (uptime not reset)" "$(docker inspect -f '{{.State.StartedAt}}' updatetest-app)" "$(cut -d' ' -f2 $SNAP/pre-update/container)"
    common_data_checks "$l"
    chk "$l: new UI bundle is served" sh -c "curl -s 127.0.0.1/ | grep -q $NEW_BUNDLE"
    chk "$l: stale old UI bundle removed" test ! -e /var/lib/casaos/www/$OLD_BUNDLE
    chk "$l: /var/lib/casaos/manifest lists the new files" grep -q usr/bin/casaos-gateway /var/lib/casaos/manifest
    chk "$l: installed files are owned by root" sh -c '! find /usr/bin/casaos* /etc/casaos /usr/lib/systemd/system/casaos* /var/lib/casaos/www ! -user root | grep -q .'
    # user config files are kept exactly (only *.sample / env / start.d are shipped by the tarballs)
    (cd /etc/casaos && for x in *.conf gateway.ini; do sha256sum "$x" | sed 's#  #  ./#'; done) >/tmp/cur.etc
    eqv "$l: /etc/casaos *.conf and gateway.ini unchanged" "$(grep -Fxvc -f $SNAP/pre/etc /tmp/cur.etc || true)" 0
    chk "$l: a complete backup exists" sh -c 'for d in /var/backups/casaos/2*; do [ "$(cat $d/PHASE)" = done ] && [ -s $d/files.tar.gz ] && exit 0; done; exit 1'
    chk "$l: log file written" test -s /var/log/casaos-update.log
    chk "$l: no interrupted-update marker" test ! -e /var/backups/casaos/.in-progress
    chk "$l: no work dirs left in /var/tmp" sh -c '! ls /var/tmp | grep -q casaos-update'
}

v_reboot() {
    local l=$1 u T
    for u in "${SERVICES[@]}"; do chk "$l: $u active" systemctl is-active --quiet "$u"; done
    eqv "$l: container id" "$(docker inspect -f '{{.Id}}' updatetest-app)" "$(cut -d' ' -f1 $SNAP/pre/container)"
    chk "$l: container running (Docker restart policy unless-stopped)" running
    eqv "$l: casaos -v" "$(casaos -v)" v0.4.18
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
