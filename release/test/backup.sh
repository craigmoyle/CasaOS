#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2129
# Offline tests of backup.sh: no root, docker, systemd or NAS needed (stubs below). Needs GNU userland, zstd, python3.
#   docker run --rm -v "$PWD:/r" -w /r debian:12 bash -c 'apt-get update -qq && apt-get install -qqy zstd python3 >/dev/null && bash release/test/backup.sh'
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
# shellcheck source=release/test/lib.sh
source release/test/lib.sh
SCRIPT=$PWD/backup.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# --- stubs ------------------------------------------------------------------
mkdir -p "$T/stub"
cat >"$T/stub/docker" <<'EOF'
#!/usr/bin/env bash
# state: $D/containers "id name running project"; $D/mounts "id<TAB>type<TAB>rw<TAB>source<TAB>name"
echo "docker $*" >>"$D/log"
field() { awk -v i="$1" -v f="$2" '$1==i{print $f}' "$D/containers"; }
setrun() { awk -v i="$1" -v v="$2" '$1==i{$3=v}1' "$D/containers" >"$D/c.tmp" && mv "$D/c.tmp" "$D/containers"; }
case $1 in
info) exit 0 ;;
ps)
    all=0 label=""
    for a in "$@"; do [[ $a == -aq || $a == -a ]] && all=1; [[ $a == label=* ]] && label=${a##*=}; done
    awk -v all="$all" -v l="$label" '(all||$3=="true") && (l==""||$4==l){print $1}' "$D/containers" ;;
inspect)
    fmt=$3; shift 3
    for id in "$@"; do
        [[ -n $(field "$id" 1) ]] || exit 1
        case $fmt in
        *Mounts*) [[ $fmt == *'eq .Type "volume"'* ]] || { echo 'map has no entry for key "Name"' >&2; exit 1; }
            awk -F'\t' -v i="$id" '$1==i' "$D/mounts" ;;
        *Running*) field "$id" 3 ;;
        *AutoRemove*) grep -qx "$id" "$D/autoremove" 2>/dev/null && echo true || echo false ;;
        *Name*) echo "/$(field "$id" 2)" ;;
        esac
    done ;;
stop) shift 3; for id in "$@"; do setrun "$id" false; if [[ -e $D/pending ]]; then sed -i "/^$id$/d" "$D/pending"; fi; done ;;
start)
    [[ -e $D/failstart ]] && grep -qx "$2" "$D/failstart" && exit 1
    setrun "$2" true ;;
compose)
    if [[ " $* " == *" config "* ]]; then
        [[ -e $D/config.json ]] || exit 1
        cat "$D/config.json"
        exit 0
    fi
    f="" prev=""
    for a in "$@"; do [[ $prev == -f ]] && f=$a; prev=$a; done
    [[ -e $D/mounted && $(cut -f2 "$D/mounted") == "$f" ]] && f=$(cut -f1 "$D/mounted")
    cp "$f" "$D/used.yml"
    echo "env AppID=${AppID:-} TZ=${TZ:-}" >>"$D/log"
    ! grep -q /nonexistent/vcsm "$D/used.yml" ;; # like the daemon: a device that is not there stops the start
esac
EOF
# a private mount namespace needs root: the stubs only remember what would be mounted over what, for that one command
cat >"$T/stub/unshare" <<'EOF'
#!/usr/bin/env bash
echo "unshare $1" >>"$D/log"
shift
"$@"
rc=$?
rm -f "$D/mounted"
exit "$rc"
EOF
cat >"$T/stub/mount" <<'EOF'
#!/usr/bin/env bash
[[ $1 == --bind ]] && printf '%s\t%s\n' "$2" "$3" >"$D/mounted"
EOF
cat >"$T/stub/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$D/log"
[[ $1 == is-active ]] && echo active
exit 0
EOF
cat >"$T/stub/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"$D/log"
[[ " $* " == *" -w "* ]] && printf 200
exit 0
EOF
cat >"$T/stub/df" <<'EOF'
#!/usr/bin/env bash
if [[ -e $D/nospace ]]; then printf 'Filesystem 1024-blocks Used Available Capacity Mounted\nx 100 99 1 99%% /\n'; else exec /bin/df "$@"; fi
EOF
cat >"$T/stub/tar" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " == *" -cf "* ]]; then
    [[ -e $D/failtar && "$*" == *"$(cat "$D/failtar")"* ]] && exit 2
    if [[ -e $D/slowtar && "$*" == *"$(cat "$D/slowtar")"* ]]; then touch "$D/slow.started"; sleep 3; fi
fi
exec /bin/tar "$@"
EOF
cat >"$T/stub/dd" <<'EOF'
#!/usr/bin/env bash
if [[ -e $D/hangdd && "$*" == *of=$DEST/* ]]; then
    setsid sleep 20 >/dev/null 2>&1 </dev/null & # stands for a dd stuck on a dead NFS server: outlives the timeout
    exec sleep 60
fi
if [[ -e $D/corruptdd && "$*" == *of=$DEST/*app-alpha* ]]; then
    /bin/dd "$@" || exit 1
    for a in "$@"; do [[ $a == of=* ]] && printf 'X' >>"${a#of=}"; done
    exit 0
fi
exec /bin/dd "$@"
EOF
cat >"$T/stub/stat" <<'EOF'
#!/usr/bin/env bash
if [[ -e $D/hangstat && "$*" == *"${DEST%/*}"* ]]; then exec sleep 60; fi
exec /usr/bin/stat "$@"
EOF
chmod +x "$T/stub/"*

# --- fixture ----------------------------------------------------------------
# new_box <name>: a fake root with CasaOS data, two+ apps, containers and a "mounted" NAS.
new_box() {
    BOX=$T/$1
    R=$BOX/root D=$BOX/d DEST=$BOX/nas/share/backup
    export D DEST
    mkdir -p "$D" "$DEST" "$R"/{etc/casaos,etc/systemd/system,var/lib/casaos/db,var/lib/casaos/apps/alpha,var/lib/casaos/www,var/lib,var/tmp,run,usr/local/sbin}
    mkdir -p "$R"/DATA/AppData/{alpha/config,bravo,charlie,jellyfin/config/cache,jellyfin/config/data}
    echo "port = 80" >"$R/etc/casaos/gateway.ini"
    echo "name: alpha" >"$R/var/lib/casaos/apps/alpha/docker-compose.yml"
    chmod 600 "$R/var/lib/casaos/apps/alpha/docker-compose.yml"
    echo ui-v1 >"$R/var/lib/casaos/www/index.html"
    python3 - "$R/var/lib/casaos/db/user.db" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("pragma journal_mode=wal"); c.execute("create table u(n)"); c.execute("insert into u values('admin')"); c.commit()
PY
    echo alpha-data >"$R/DATA/AppData/alpha/config/settings"
    ln -s /etc/passwd "$R/DATA/AppData/alpha/config/outlink"
    echo x >"$R/DATA/AppData/alpha/-dash --option"
    echo bravo-data >"$R/DATA/AppData/bravo/b"
    echo charlie-data >"$R/DATA/AppData/charlie/c"
    echo cached >"$R/DATA/AppData/jellyfin/config/cache/img"
    echo lib >"$R/DATA/AppData/jellyfin/config/data/lib"
    echo loose >"$R/DATA/AppData/notes.txt"
    A=$R/DATA/AppData
    printf '%s\n' "c3 alpha-web true alpha" "c2 alpha-db true alpha" "c1 bravo true bravo" "c0 charlie false charlie" "c9 media true media" >"$D/containers"
    printf 'c3\tbind\ttrue\t%s\t\n' "$A/alpha/config" >"$D/mounts"
    printf 'c2\tbind\ttrue\t%s\t\n' "$A/alpha" >>"$D/mounts"
    printf 'c1\tbind\ttrue\t%s\t\n' "$A/bravo/" >>"$D/mounts"
    printf 'c0\tbind\ttrue\t%s\t\n' "$A/charlie" >>"$D/mounts"
    printf 'c9\tbind\tfalse\t%s\t\nc9\tbind\ttrue\t/mnt/media\t\nc9\tvolume\ttrue\t/var/lib/docker/volumes/v/_data\tmyvolume\n' "$A/alpha" >>"$D/mounts"
    printf 'rootfs / ext4 rw 0 0\nnas:/v %s nfs4 rw,hard 0 0\n' "$BOX/nas/share" >"$D/procmounts"
    : >"$D/log"
    cat >"$R/etc/mycasa-backup.conf" <<EOF
DEST=$DEST
NOTIFY_URL=http://ntfy.example/topic
EOF
}
run_bk() { # args: backup.sh args; sets OUT RC
    OUT=$(env PATH="$T/stub:$PATH" MYCASA_BACKUP_TEST=1 MYCASA_BACKUP_ROOT="$R" MYCASA_BACKUP_MOUNTS="$D/procmounts" \
        MYCASA_BACKUP_SETTLE=0 MYCASA_BACKUP_NAS_TIMEOUT=2 MYCASA_BACKUP_COPY_TIMEOUT=3 D="$D" DEST="$DEST" bash "$SCRIPT" "$@" 2>&1)
    RC=$?
}
running() { awk '$3=="true"{print $1}' "$D/containers" | sort | tr '\n' ' '; }
runs() { find "$DEST" -mindepth 1 -maxdepth 1 -name 'mycasa-*' -printf '%f\n' | sort; }
last_run() { runs | tail -n 1; }
status() { sed -n "s/^$1=//p" "$R/var/lib/mycasa-backup/STATUS" 2>/dev/null; }
stops() { grep -c '^docker stop' "$D/log"; }
next_second() { sleep 1.1; }

# --- happy path ---------------------------------------------------------------
new_box happy
run_bk run
eq "run exits 0" "$RC" 0
[[ $RC == 0 ]] || echo "$OUT"
ID=$(last_run)
ok "run id pattern" test "${ID#mycasa-????????T??????Z}" = ""
ok "manifest written" test -f "$DEST/$ID/MANIFEST"
for f in core app-alpha app-bravo app-charlie app-jellyfin appdata-files; do ok "archive $f" test -s "$DEST/$ID/$f.tar.zst"; done
eq "running containers are running again (stopped one stays stopped, ro user untouched)" "$(running)" "c1 c2 c3 c9 "
no "never stopped the read-only or stopped container" grep -Eq '^docker stop.*\bc(9|0)\b' "$D/log"
ok "alpha's two containers stopped together" grep -Eq '^docker stop -t 60 c3 c2$' "$D/log"
ok "restarted dependencies first (reverse of ps order)" bash -c "grep '^docker start c[23]' '$D/log' | tr '\n' ' ' | grep -q 'c2.*c3'"
eq "STATUS ok" "$(status last_result)" ok
eq "run dir mode" "$(stat -c %a "$DEST/$ID")" 700
eq "archive mode" "$(stat -c %a "$DEST/$ID/core.tar.zst")" 600
listing() { zstd -dc "$DEST/$ID/$1.tar.zst" | tar -tvf -; }
has "symlink stored as symlink" "$(listing app-alpha)" "outlink -> /etc/passwd"
has "odd file name stored" "$(listing app-alpha)" "-dash --option"
has "cache dir kept" "$(listing app-jellyfin)" "DATA/AppData/jellyfin/config/cache/"
no "cache content excluded" grep -q 'cache/img' <(listing app-jellyfin)
has "jellyfin data kept" "$(listing app-jellyfin)" "config/data/lib"
has "core has compose with mode" "$(listing core)" "var/lib/casaos/apps/alpha/docker-compose.yml"
no "core has no sqlite wal/shm" grep -Eq 'db/.*-(wal|shm)' <(listing core)
mkdir -p "$BOX/x" && zstd -dc "$DEST/$ID/core.tar.zst" | tar -C "$BOX/x" -xf -
eq "sqlite copy is consistent and readable" "$(python3 -c 'import sqlite3,sys;print(sqlite3.connect(sys.argv[1]).execute("select n from u").fetchone()[0])' "$BOX/x/var/lib/casaos/db/user.db")" admin
ok "local sha record" grep -q core.tar.zst "$R/var/lib/mycasa-backup/sums/$ID"
eq "no staging left" "$(find "$R/var/tmp" -mindepth 1 | wc -l | tr -d ' ')" 0
no "no journal left" test -s "$R/var/lib/mycasa-backup/stopped"
ok "stale dashboard notice cleared" grep -q 'DELETE.*event/local_storage/42042042' "$D/log"
no "no alert on success" grep -q ntfy.example "$D/log"

run_bk list
has "list shows the run" "$OUT" "$ID"
has "list says complete" "$OUT" complete
run_bk plan
eq "plan exits 0" "$RC" 0
has "plan names containers to stop" "$OUT" "alpha-web"
has "plan reports named volume not covered" "$OUT" "myvolume"
has "plan reports outside bind not covered" "$OUT" "/mnt/media"
has "plan lists exclusion" "$OUT" "jellyfin/config/cache"
no "plan stops nothing" grep -q '^docker stop' <(tail -n 3 "$D/log")

# --- NAS safety -----------------------------------------------------------------
new_box unmounted
printf 'rootfs / ext4 rw 0 0\n' >"$D/procmounts"
run_bk run
eq "not mounted: fails" "$RC" 1
has "not mounted: says why" "$OUT" "not on a mounted network filesystem"
eq "not mounted: nothing written into the mountpoint" "$(find "$DEST" -mindepth 1 | wc -l | tr -d ' ')" 0
eq "not mounted: no container stopped" "$(stops)" 0
eq "not mounted: STATUS failed" "$(status last_result)" failed
ok "not mounted: ntfy alert" grep -q 'curl.*ntfy.example/topic' "$D/log"
ok "not mounted: dashboard notice" grep -q 'POST.*event/local-storage/local-storage:disk:added' "$D/log"

new_box symlink
mv "$DEST" "$BOX/elsewhere" && ln -s "$BOX/elsewhere" "$DEST"
run_bk run
eq "DEST symlink: refused" "$RC" 1
eq "DEST symlink: nothing written through it" "$(find "$BOX/elsewhere" -mindepth 1 | wc -l | tr -d ' ')" 0

new_box hangstat
touch "$D/hangstat"
SECONDS=0
run_bk run
eq "NAS hangs at preflight: fails" "$RC" 1
ok "NAS hangs at preflight: returns quickly" test "$SECONDS" -lt 20
eq "NAS hangs at preflight: no container stopped" "$(stops)" 0

new_box hangdd
touch "$D/hangdd"
SECONDS=0
run_bk run
eq "NAS hangs during copy: fails" "$RC" 1
ok "NAS hangs during copy: bounded" test "$SECONDS" -lt 45
eq "NAS hangs during copy: apps running" "$(running)" "c1 c2 c3 c9 "
no "NAS hangs during copy: no complete run" test -f "$DEST/$(last_run)/MANIFEST"
eq "NAS hangs during copy: STATUS failed" "$(status last_result)" failed
ok "NAS hangs during copy: a stuck NAS process does not keep the lock" flock -n "$R/run/mycasa-backup.lock" true

new_box corrupt
touch "$D/corruptdd"
run_bk run
eq "copy corrupted: fails" "$RC" 1
has "copy corrupted: verification says so" "$OUT" "verification"
no "copy corrupted: no complete run" test -f "$DEST/$(last_run)/MANIFEST"

new_box nospace
touch "$D/nospace"
run_bk run
eq "no space: fails" "$RC" 1
has "no space: says why" "$OUT" "free space"
eq "no space: no container stopped" "$(stops)" 0

# --- failures mid-app --------------------------------------------------------------
new_box tarfail
echo AppData/alpha >"$D/failtar"
run_bk run
eq "tar failure: run fails" "$RC" 1
eq "tar failure: containers restarted" "$(running)" "c1 c2 c3 c9 "
ID=$(last_run)
has "tar failure: run stays .partial" "$ID" ".partial"
ok "tar failure: other apps still saved" test -s "$DEST/$ID/app-bravo.tar.zst"
no "tar failure: broken archive not uploaded" test -e "$DEST/$ID/app-alpha.tar.zst"
has "tar failure: STATUS names the app" "$(status message)" alpha

new_box startfail
echo c2 >"$D/failstart"
run_bk run
eq "start failure: run fails" "$RC" 1
has "start failure: reported" "$OUT" "could not be restarted"
ok "start failure: journal kept for recovery" grep -qx 'c c2' "$R/var/lib/mycasa-backup/stopped"
rm "$D/failstart"
run_bk recover
eq "recover starts what was left stopped" "$(running)" "c1 c2 c3 c9 "
no "recover clears the journal" test -s "$R/var/lib/mycasa-backup/stopped"

new_box signal
echo AppData/alpha >"$D/slowtar"
env PATH="$T/stub:$PATH" MYCASA_BACKUP_TEST=1 MYCASA_BACKUP_ROOT="$R" MYCASA_BACKUP_MOUNTS="$D/procmounts" MYCASA_BACKUP_SETTLE=0 \
    bash "$SCRIPT" run >"$D/out" 2>&1 &
pid=$!
for _ in $(seq 100); do [[ -e $D/slow.started ]] && break; sleep 0.1; done
eq "signal: alpha is stopped while archiving" "$(running)" "c1 c9 "
kill -TERM "$pid"
wait "$pid"
eq "signal: exit 143" "$?" 143
eq "signal: containers restarted" "$(running)" "c1 c2 c3 c9 "
eq "signal: STATUS failed" "$(status last_result)" failed
eq "signal: no staging left" "$(find "$R/var/tmp" -mindepth 1 | wc -l | tr -d ' ')" 0

new_box lock
exec 7>"$R/run/mycasa-backup.lock"
flock -n 7
run_bk run
eq "overlap: second run refused" "$RC" 1
eq "overlap: nothing stopped" "$(stops)" 0
exec 7>&-

# --- retention ---------------------------------------------------------------------
new_box keep
mkdir -p "$DEST/mycasa-20000101T000000Z" "$DEST/holiday-photos" "$DEST/mycasa-notes"
touch "$DEST/mycasa-20000101T000000Z/MANIFEST" "$DEST/keep.me"
for _ in $(seq 8); do run_bk run; next_second; done
eq "eighth run exits 0" "$RC" 0
eq "keeps 7 complete runs of its own (+ the foreign one)" "$(runs | grep -c '^mycasa-2')" 8
ok "never prunes a run it did not make" test -d "$DEST/mycasa-20000101T000000Z"
ok "never touches other folders" test -d "$DEST/holiday-photos"
ok "never touches other names" test -d "$DEST/mycasa-notes"
ok "never touches other files" test -f "$DEST/keep.me"
before=$(runs)
echo AppData/bravo >"$D/failtar"
run_bk run
eq "failed run prunes nothing" "$(runs | grep -v partial)" "$before"

# --- check / staleness -------------------------------------------------------------
new_box stale
run_bk run
run_bk check
eq "check after a good run exits 0" "$RC" 0
sed -i 's/^last_ok=.*/last_ok=1000/' "$R/var/lib/mycasa-backup/STATUS"
: >"$D/log"
run_bk check
eq "check on stale backups exits 1" "$RC" 1
has "check says stale" "$OUT" STALE
ok "stale alert sent" grep -q ntfy.example "$D/log"

# --- restore -----------------------------------------------------------------------
new_box restore
run_bk run
ID=$(last_run)
A=$R/DATA/AppData
rm -rf "$A/alpha"
echo changed >"$A/bravo/b"
: >"$D/log"
run_bk restore "$ID" alpha --yes
eq "single-app restore exits 0" "$RC" 0
[[ $RC == 0 ]] || echo "$OUT"
eq "data back" "$(cat "$A/alpha/config/settings" 2>/dev/null)" alpha-data
eq "symlink back, not followed" "$(readlink "$A/alpha/config/outlink")" /etc/passwd
eq "other apps untouched" "$(cat "$A/bravo/b")" changed
no "bravo not stopped" grep -Eq '^docker stop.*c1' "$D/log"
eq "containers running after restore" "$(running)" "c1 c2 c3 c9 "

echo damaged >"$R/var/lib/casaos/db/user.db"
echo ui-v2 >"$R/var/lib/casaos/www/index.html"
echo newer >"$A/alpha/config/settings"
: >"$D/log"
run_bk restore "$ID" --yes
eq "full restore exits 0" "$RC" 0
[[ $RC == 0 ]] || echo "$OUT"
eq "core db back" "$(python3 -c 'import sqlite3,sys;print(sqlite3.connect(sys.argv[1]).execute("select n from u").fetchone()[0])' "$R/var/lib/casaos/db/user.db")" admin
eq "installed web UI is not downgraded" "$(cat "$R/var/lib/casaos/www/index.html")" ui-v2
eq "bravo back" "$(cat "$A/bravo/b")" bravo-data
eq "loose file back" "$(cat "$A/notes.txt")" loose
eq "replaced data moved aside, not deleted" "$(cat "$R"/DATA/AppData.pre-restore-*/alpha/config/settings | sort | tr '\n' ' ')" "newer "
ok "old core moved aside" bash -c "grep -q damaged '$R'/var/lib/casaos.pre-restore-*/db/user.db"
ok "services stopped and started" bash -c "grep -q 'systemctl stop casaos' '$D/log' && grep -q 'systemctl start casaos' '$D/log'"
no "no staging dirs left" bash -c "find '$R' -name '.mycasa-restore-*' | grep -q ."

# bare metal: containers gone -> compose up with CasaOS's variables
sed -i '/ alpha$/d' "$D/containers"
: >"$D/log"
next_second
run_bk restore "$ID" --yes
ok "full restore recreates apps without containers" grep -q '^docker compose -p alpha .* up -d' "$D/log"

# bare metal, a compose file plain `docker compose up` cannot start as CasaOS would: a device this box lacks, global env
new_box prepare
F=$R/var/lib/casaos/apps/alpha/docker-compose.yml
printf 'TOKEN=a$b=c\nSET=global\nnot-a-pair\n' >"$R/etc/casaos/env"
cat >"$D/config.json" <<EOF
{"name": "alpha", "x-casaos": {"main": "web"}, "services": {"web": {
  "image": "busybox", "command": ["echo", "\$\$HOME"],
  "environment": {"SET": "mine", "EMPTY": null},
  "devices": [{"source": "/nonexistent/vcsm", "target": "/dev/vcsm", "permissions": "rwm"},
              {"source": "/dev/null", "target": "/dev/here", "permissions": "rw"}]}}}
EOF
run_bk run
ID=$(last_run)
: >"$D/containers"
run_bk restore "$ID" --yes
eq "prepare: restore exits 0" "$RC" 0
[[ $RC == 0 ]] || echo "$OUT"
no "prepare: the app is created" grep -q 'could not create' <<<"$OUT"
used() { python3 -c 'import json,sys;s=json.load(open(sys.argv[1]))["services"]["web"];print(eval(sys.argv[2]))' "$D/used.yml" "$1" 2>&1; }
eq "prepare: the missing device is left out, the present one kept" "$(used '[d["source"] for d in s["devices"]]')" "['/dev/null']"
has "prepare: says which device was left out" "$OUT" /nonexistent/vcsm
eq "prepare: global env added (dollar escaped), the app's own value kept" "$(used 's["environment"]["TOKEN"]+" "+s["environment"]["SET"]')" 'a$$b=c mine'
eq "prepare: escaped dollars stay escaped" "$(used 's["command"][1]')" '$$HOME'
ok "prepare: compose gets CasaOS's variables" grep -q '^env AppID=alpha TZ=' "$D/log"
ok "prepare: in a private mount namespace" grep -q '^unshare -m' "$D/log"
ok "prepare: containers are labelled with the stored file's path" grep -q "^docker compose -p alpha .*-f $F up -d" "$D/log"
eq "prepare: the stored compose file is not modified" "$(cat "$F")" "name: alpha"

# nothing to change: plain compose on the stored file
printf '{"name": "alpha", "services": {"web": {"image": "busybox"}}}' >"$D/config.json"
: >"$D/log"
next_second
run_bk restore "$ID" --yes
no "prepare: nothing to change, nothing mounted" grep -q '^unshare' "$D/log"
eq "prepare: nothing to change, the stored file is used" "$(cat "$D/used.yml")" "name: alpha"

# compose cannot render it: still try the stored file
rm "$D/config.json"
: >"$D/log"
next_second
run_bk restore "$ID" --yes
ok "prepare: no rendered model falls back to plain up" grep -q "^docker compose -p alpha .*-f $F up -d" "$D/log"

# tampering
new_box tamper
run_bk run
ID=$(last_run)
echo keep >"$R/DATA/AppData/bravo/b"
mkdir -p "$BOX/evil/DATA/AppData/bravo" && echo evil >"$BOX/evil/DATA/AppData/bravo/b"
tar -C "$BOX/evil" -cf - DATA/AppData/bravo | zstd -q -f -o "$DEST/$ID/app-bravo.tar.zst"
sha=$(sha256sum "$DEST/$ID/app-bravo.tar.zst" | awk '{print $1}')
sed -i "s/^F [0-9a-f]* \([0-9]*\) app-bravo/F $sha \1 app-bravo/" "$DEST/$ID/MANIFEST"
run_bk restore "$ID" bravo --yes
eq "tampered archive + manifest: refused by the local record" "$RC" 1
has "tampered: says so" "$OUT" "does not match"
eq "tampered: data untouched" "$(cat "$R/DATA/AppData/bravo/b")" keep
eq "tampered: nothing stopped by restore" "$(grep -c '^docker stop.*c1' "$D/log")" 1
rm -rf "$R/var/lib/mycasa-backup/sums"
run_bk restore "$ID" bravo --yes
eq "no local record: refused without confirmation" "$RC" 1
has "no local record: explains" "$OUT" "--trust-unverified"
run_bk restore "$ID" bravo --yes --trust-unverified
eq "no local record: accepted when explicitly trusted" "$RC" 0

# path traversal and friends, even with --trust-unverified
evil() { # kind
    python3 - "$1" "$BOX/evil.tar" <<'PY'
import sys, tarfile, io
kind, out = sys.argv[1:]
t = tarfile.open(out, "w")
def add(name, type=tarfile.REGTYPE, link="", data=b"pwn"):
    i = tarfile.TarInfo(name); i.type = type; i.linkname = link
    if type == tarfile.REGTYPE: i.size = len(data); t.addfile(i, io.BytesIO(data))
    else: i.mode = 0o755; t.addfile(i)
add("DATA/AppData/bravo", tarfile.DIRTYPE)
if kind == "dotdot": add("DATA/AppData/bravo/../../../escaped")
if kind == "absolute": add("/tmp/mycasa-escaped")
if kind == "outside": add("etc/cron.d/evil")
if kind == "sibling": add("DATA/AppData/bravo2/x")
if kind == "symparent":
    add("DATA/AppData/bravo/l", tarfile.SYMTYPE, "/tmp"); add("DATA/AppData/bravo/l/mycasa-escaped")
if kind == "hardlink": add("DATA/AppData/bravo/h", tarfile.LNKTYPE, "etc/shadow")
if kind == "device": add("DATA/AppData/bravo/dev", tarfile.CHRTYPE)
if kind == "rootlink":
    t.close(); t = tarfile.open(out, "w"); add("DATA/AppData/bravo", tarfile.SYMTYPE, "/etc")
if kind == "zeroblock":
    t.close()
    a = open(out, "rb").read()[:512]
    t = tarfile.open(out + ".2", "w"); add("etc/cron.d/evil"); t.close()
    open(out, "wb").write(a + b"\0" * 512 + open(out + ".2", "rb").read())
t.close()
PY
    zstd -q -f "$BOX/evil.tar" -o "$DEST/$ID/app-bravo.tar.zst"
    local sha
    sha=$(sha256sum "$DEST/$ID/app-bravo.tar.zst" | awk '{print $1}')
    sed -i "s/^F [0-9a-f]* \([0-9]*\) app-bravo/F $sha \1 app-bravo/" "$DEST/$ID/MANIFEST"
}
rm -rf "$R/var/lib/mycasa-backup/sums"
for kind in dotdot absolute outside sibling symparent hardlink device rootlink zeroblock; do
    evil "$kind"
    run_bk restore "$ID" bravo --yes --trust-unverified
    eq "malicious archive ($kind): refused" "$RC" 1
    has "malicious archive ($kind): as unsafe" "$OUT" "unsafe"
done
ok "nothing escaped" bash -c "[[ ! -e /tmp/mycasa-escaped && ! -e '$R/etc/cron.d/evil' && ! -e '$R/escaped' && ! -L '$R/DATA/AppData/bravo' ]]"
no "bad restore id rejected" bash -c "env MYCASA_BACKUP_TEST=1 MYCASA_BACKUP_ROOT='$R' bash '$SCRIPT' restore ../../etc --yes"
printf 'F %064d 1 ../../x.tar.zst\n' 0 >>"$DEST/$ID/MANIFEST"
run_bk restore "$ID" --yes --trust-unverified
eq "manifest with a path in a file name: refused" "$RC" 1

# restore interrupted between the two renames is put back by recover
new_box swap
mkdir -p "$R/var/lib/mycasa-backup" "$R/DATA/AppData.pre-restore-x"
mv "$R/DATA/AppData/bravo" "$R/DATA/AppData.pre-restore-x/bravo"
printf '%s\t%s\n' "$R/DATA/AppData/bravo" "$R/DATA/AppData.pre-restore-x/bravo" >"$R/var/lib/mycasa-backup/swap"
run_bk recover
eq "recover puts back a half-swapped directory" "$(cat "$R/DATA/AppData/bravo/b" 2>/dev/null)" bravo-data

# --- review findings ----------------------------------------------------------
new_box lastmount
printf 'c9\tbind\ttrue\t/mnt/other\t\n' >>"$D/mounts"
run_bk run
eq "an unrelated mount listed last does not break container lookup" "$RC" 0

new_box lockjournal
mkdir -p "$R/var/lib/mycasa-backup"
echo "c c0" >"$R/var/lib/mycasa-backup/stopped"
exec 7>"$R/run/mycasa-backup.lock"
flock -n 7
for c in run uninstall recover check; do run_bk "$c"; done
eq "a refused second command never restarts what the running backup stopped" "$(grep -c '^docker start' "$D/log")" 0
ok "journal left alone" grep -qx 'c c0' "$R/var/lib/mycasa-backup/stopped"
exec 7>&-

new_box noappdata
rm -rf "$R/DATA/AppData"
run_bk run
eq "missing AppData: fails instead of making an empty 'complete' backup" "$RC" 1

new_box autoremove
echo c1 >"$D/autoremove"
run_bk run
eq "--rm container: run fails" "$RC" 1
no "--rm container: never stopped (it would be deleted)" grep -Eq '^docker stop.*\bc1\b' "$D/log"

new_box partials
echo AppData/bravo >"$D/failtar"
run_bk run
next_second
rm "$D/failtar"
run_bk run
eq "a later good run removes the older partial one" "$(runs | grep -c partial)" 0

new_box plex
P="$R/DATA/AppData/plex/config/Library/Application Support/Plex Media Server"
mkdir -p "$P/Cache" "$P/Metadata"
echo c >"$P/Cache/c"
echo m >"$P/Metadata/m"
run_bk run
PL=$(zstd -dc "$DEST/$(last_run)/app-plex.tar.zst" | tar -tf -)
has "plex metadata kept" "$PL" "Plex Media Server/Metadata/m"
no "plex cache content excluded" grep -q 'Cache/c$' <<<"$PL"

new_box bare
run_bk run
ID=$(last_run)
rm -rf "$R/DATA" "$R/var/lib/casaos" "$R/etc/casaos"
mkdir -p "$R/var/lib/casaos" "$R/etc/casaos"
: >"$D/containers"
run_bk restore "$ID" --yes
eq "restore onto an empty box exits 0" "$RC" 0
[[ $RC == 0 ]] || echo "$OUT"
eq "AppData created world-readable, not 0700" "$(stat -c %a "$R/DATA/AppData")" 755

new_box notifykeep
run_bk install "$DEST"
ok "re-install without --notify keeps the URL" grep -qx 'NOTIFY_URL=http://ntfy.example/topic' "$R/etc/mycasa-backup.conf"
run_bk install "$DEST" --notify
eq "--notify without a value is an error" "$RC" 1

new_box leftovers
mkdir -p "$R/var/tmp/mycasa-backup.AbC123/core" "$R/DATA/.mycasa-restore-x" "$R/var/lib/.mycasa-restore-x" "$R/var/tmp/other"
run_bk run
no "staging left by a killed run is removed" test -e "$R/var/tmp/mycasa-backup.AbC123"
no "restore staging left by a killed restore is removed" bash -c "find '$R' -name '.mycasa-restore-*' | grep -q ."
ok "other temp folders are not touched" test -d "$R/var/tmp/other"

new_box oddnames
for n in 'My App (v2) [x]' 'back\nslash' '.hidden' 'café'; do mkdir -p "$R/DATA/AppData/$n" && echo "$n" >"$R/DATA/AppData/$n/f"; done
run_bk run
eq "folders with spaces, brackets, backslashes, dots and accents are backed up" "$RC" 0
[[ $RC == 0 ]] || echo "$OUT"
ID=$(last_run)
for n in 'My App (v2) [x]' 'back\nslash' '.hidden' 'café'; do
    rm -rf "${R:?}/DATA/AppData/$n"
    run_bk restore "$ID" "$n" --yes
    eq "restore of '$n'" "$(cat "$R/DATA/AppData/$n/f" 2>/dev/null)" "$n"
    next_second
done

new_box pendingstop
mkdir -p "$R/var/lib/mycasa-backup"
echo "c c1" >"$R/var/lib/mycasa-backup/stopped"
echo c1 >"$D/pending"
run_bk recover
# the daemon now finishes any stop nobody waited for
[[ -s $D/pending ]] && sed -i 's/^c1 bravo true/c1 bravo false/' "$D/containers"
eq "a run killed while a container was still stopping does not leave it down" "$(running)" "c1 c2 c3 c9 "

new_box clearnotice
run_bk run
: >"$D/log"
run_bk check
ok "a passing check removes an old dashboard notice" grep -q 'DELETE.*event/local_storage/42042042' "$D/log"
: >"$D/log"
run_bk restore "$(last_run)" --core --yes
ok "a restore removes the notice the restored database brought back" grep -q 'DELETE.*event/local_storage/42042042' "$D/log"

# --- install / uninstall -----------------------------------------------------------
new_box inst
rm "$R/etc/mycasa-backup.conf"
rmdir "$DEST"
run_bk install "$DEST" --notify https://ntfy.sh/t
eq "install exits 0" "$RC" 0
[[ $RC == 0 ]] || echo "$OUT"
ok "install creates the folder" test -d "$DEST"
eq "config mode" "$(stat -c %a "$R/etc/mycasa-backup.conf")" 600
ok "script installed" test -x "$R/usr/local/sbin/mycasa-backup"
ok "timer" grep -q 'OnCalendar=\*-\*-\* 03:30' "$R/etc/systemd/system/mycasa-backup.timer"
ok "timer persistent" grep -q 'Persistent=true' "$R/etc/systemd/system/mycasa-backup.timer"
ok "start timeout" grep -q 'TimeoutStartSec=' "$R/etc/systemd/system/mycasa-backup.service"
ok "restart-on-kill hook" grep -q 'ExecStopPost=.*recover' "$R/etc/systemd/system/mycasa-backup.service"
ok "apps left stopped by a power cut are picked up soon after boot" grep -q 'OnBootSec=3min' "$R/etc/systemd/system/mycasa-backup-check.timer"
ok "timers enabled" grep -q 'systemctl enable --now mycasa-backup.timer mycasa-backup-check.timer' "$D/log"
no "install refuses a non-network folder" bash -c "env PATH='$T/stub:$PATH' MYCASA_BACKUP_TEST=1 MYCASA_BACKUP_ROOT='$R' MYCASA_BACKUP_MOUNTS='$D/procmounts' bash '$SCRIPT' install '$BOX/local'"
no "refused folder was not created" test -e "$BOX/local"
no "install refuses a bad notify url" bash -c "env PATH='$T/stub:$PATH' MYCASA_BACKUP_TEST=1 MYCASA_BACKUP_ROOT='$R' MYCASA_BACKUP_MOUNTS='$D/procmounts' bash '$SCRIPT' install '$DEST' --notify '-o/etc/x'"
run_bk uninstall
eq "uninstall exits 0" "$RC" 0
no "uninstall removes units" test -e "$R/etc/systemd/system/mycasa-backup.timer"
no "uninstall removes script" test -e "$R/usr/local/sbin/mycasa-backup"
ok "uninstall keeps backups" test -d "$DEST"

summary
