#!/usr/bin/env bash
#
# Nightly backup and restore of a MyCasa/CasaOS box to a folder on a NAS (NFS or SMB mount).
#
#   sudo bash backup.sh install /mnt/nas/backup [--notify URL]   then: sudo mycasa-backup plan|run|list|restore
#
# Backs up /etc/casaos, /var/lib/casaos and /DATA/AppData. Apps are stopped one at a time, only while their
# folder is archived to local disk; the NAS is written after they are running again. See release/BACKUP.md.

set -uo pipefail
umask 077
export LC_ALL=C
# tests put stub commands on PATH and redirect every path under MYCASA_BACKUP_ROOT (sudo and systemd pass neither)
[[ -n ${MYCASA_BACKUP_TEST:-} ]] || export PATH=/usr/sbin:/sbin:/usr/bin:/bin

R=${MYCASA_BACKUP_ROOT:-}
APPDATA=$R/DATA/AppData
CONF=$R/etc/mycasa-backup.conf
STATE=$R/var/lib/mycasa-backup
JOURNAL=$STATE/stopped # "c <container id>" / "s <unit>": stopped by us, not yet seen running again
SWAPLOG=$STATE/swap    # "<path>\t<moved aside to>": a restore is between the two renames
BIN=$R/usr/local/sbin/mycasa-backup
UNITS=$R/etc/systemd/system
MOUNTS=${MYCASA_BACKUP_MOUNTS:-/proc/self/mounts}
NAS_TIMEOUT=${MYCASA_BACKUP_NAS_TIMEOUT:-60}
COPY_TIMEOUT=${MYCASA_BACKUP_COPY_TIMEOUT:-3600}
SETTLE=${MYCASA_BACKUP_SETTLE:-5}
KEEP=7
MAX_AGE_H=36
NOTICE_ID=42042042 # the disk "serial" of our dashboard notice; a number, so the card lists it first

# Regenerable content, relative to /DATA/AppData. The folder itself is kept, what is in it is not.
readonly EXCLUDES=(
    "jellyfin/config/cache"
    "jellyfin/config/data/transcodes"
    "plex/config/Library/Application Support/Plex Media Server/Cache"
    "plex/config/Library/Application Support/Plex Media Server/Crash Reports"
    "tautulli/config/cache"
)
# Parts of /var/lib/casaos that belong to the installed software: a restore keeps the current ones.
readonly KEEP_CURRENT=(www manifest release-set.installed)
readonly SERVICES=(casaos-gateway casaos-message-bus casaos-user-service casaos-local-storage casaos-app-management rclone casaos)

DEST="" NOTIFY_URL="" WORK="" WHY="" YES=0 TRUST=0 RUNNING_CMD="" FAIL_MSG="" LOCKED=0 STAGES=()

say() { echo "$*" 2>/dev/null || true; }
die() {
    FAIL_MSG=$1
    say "ERROR: $1" >&2
    exit "${2:-1}"
}
need_root() { [[ -n ${MYCASA_BACKUP_TEST:-} ]] || ((EUID == 0)) || die "Run as root (sudo)."; }

# Every access to the NAS goes through these: a hard NFS mount otherwise blocks forever. The lock descriptors are
# closed because a killed process can stay stuck in the kernel until the server returns, still holding them.
nas() { timeout -k 10 "$NAS_TIMEOUT" "$@" 8>&- 9>&-; }
nas_copy() { timeout -k 10 "$COPY_TIMEOUT" dd bs=4M status=none "$@" 8>&- 9>&-; }

conf_get() { sed -n "s/^$1=//p" "$CONF" 2>/dev/null | tail -n 1; }
load_conf() {
    [[ -f $CONF ]] || die "Not installed ($CONF is missing). Run: sudo bash backup.sh install /path/on/nas"
    DEST=$(conf_get DEST)
    NOTIFY_URL=$(conf_get NOTIFY_URL)
    [[ $DEST == /?* ]] || die "Bad DEST in $CONF"
}

# Filesystem type of the mount that holds a path, read from the mount table (never touches the path).
mount_fstype() {
    local path=$1 target type best="" fstype=""
    while read -r _ target type _; do
        printf -v target '%b' "$target"
        if [[ $target == / || $path == "$target" || $path == "$target"/* ]] && ((${#target} >= ${#best})); then
            best=$target fstype=$type
        fi
    done <"$MOUNTS"
    echo "$fstype"
}

check_network_mount() { # path
    nas stat -- "$(dirname "$1")" >/dev/null 2>&1 || die "The NAS does not answer (or $(dirname "$1") does not exist)."
    case $(mount_fstype "$1") in
    nfs | nfs4 | cifs | smb3) ;;
    *) die "$1 is not on a mounted network filesystem; refusing to write there. Is the NAS mounted?" ;;
    esac
}

check_dest() {
    check_network_mount "$DEST"
    nas test -d "$DEST" || die "Backup folder $DEST is missing or the NAS does not answer."
    # symlinks on an NFS share are followed by the client: one planted there could point anywhere on this box
    [[ $(nas realpath -e -- "$DEST" 2>/dev/null) == "$DEST" ]] || die "$DEST is, or goes through, a symlink; refusing."
}

acquire_locks() {
    mkdir -p "$R/run"
    exec 9>"$R/run/mycasa-backup.lock"
    flock -n 9 || die "Another backup or restore is running."
    exec 8>"$R/run/casaos-update.lock"
    flock -n 8 || die "update.sh is running."
    LOCKED=1
    # staging left by a run that was killed; holding the lock, nobody is using it
    rm -rf "$R"/var/tmp/mycasa-backup.?????? "$R"/var/lib/.mycasa-restore-* "$R"/DATA/.mycasa-restore-*
}

# ---------------------------------------------------------------------------
# Containers and services
# ---------------------------------------------------------------------------
# one line per mount: id, type, rw, source, volume name
container_mounts() { # ids...
    (($#)) || return 0
    timeout 60 docker inspect -f '{{range .Mounts}}{{$.Id}}{{"\t"}}{{.Type}}{{"\t"}}{{.RW}}{{"\t"}}{{.Source}}{{"\t"}}{{if eq .Type "volume"}}{{.Name}}{{end}}{{"\n"}}{{end}}' "$@"
}
cname() { local n; n=$(timeout 30 docker inspect -f '{{.Name}}' "$1" 2>/dev/null) && echo "${n#/}" || echo "$1"; }

# Running containers that can write into a folder: a read-write bind of it, of something inside it, or of a parent.
users_of() { # dir
    local ids id type rw src rest
    ids=$(timeout 60 docker ps -q --no-trunc) || return 1
    # shellcheck disable=SC2086
    container_mounts $ids | while IFS=$'\t' read -r id type rw src rest; do
        [[ $type == bind && $rw == true && -n $src ]] || continue
        src=${src%/}
        if [[ $src == "$1" || $src == "$1"/* || $1 == "$src"/* || -z $src ]]; then echo "$id"; fi
    done | awk '!seen[$0]++'
}

journal_add() { # "c id" / "s unit" lines
    mkdir -p "$STATE"
    printf '%s\n' "$@" >>"$JOURNAL"
    sync "$JOURNAL" 2>/dev/null || true
}

container_up() { [[ $(timeout 30 docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null) == true ]]; }

# Start everything in the journal: services in start order, then containers (reverse of `docker ps` order, so
# the older ones, usually the databases, come first). What does not come up stays in the journal.
start_stopped() {
    [[ -s $JOURNAL ]] || return 0
    local kind name left=() svcs=() ids=() i try u
    while read -r kind name; do
        case $kind in
        s) svcs+=("$name") ;;
        c) ids+=("$name") ;;
        esac
    done <"$JOURNAL"
    for u in "${SERVICES[@]}"; do
        [[ " ${svcs[*]} " == *" $u "* ]] || continue
        if ! timeout 180 systemctl start "$u" || [[ $(systemctl is-active "$u") != active ]]; then
            left+=("s $u")
            say "  $u did not start"
        fi
    done
    # A run killed during `docker stop` leaves the daemon still stopping: the container looks running, `start` would do
    # nothing, and it would die afterwards. Stopping it again waits until that is over.
    for i in "${ids[@]}"; do
        if container_up "$i"; then timeout 300 docker stop -t 60 "$i" >/dev/null 2>&1 || true; fi
    done
    for ((i = ${#ids[@]} - 1; i >= 0; i--)); do
        for try in 1 2 3; do
            timeout 120 docker start "${ids[i]}" >/dev/null && break
            sleep "$SETTLE"
        done
    done
    ((${#ids[@]})) && sleep "$SETTLE"
    for ((i = ${#ids[@]} - 1; i >= 0; i--)); do
        if container_up "${ids[i]}"; then
            say "  running again: $(cname "${ids[i]}")"
        elif timeout 30 docker inspect -f '{{.Name}}' "${ids[i]}" >/dev/null 2>&1; then
            left+=("c ${ids[i]}")
            say "  NOT running: $(cname "${ids[i]}")"
        fi
    done
    if ((${#left[@]})); then
        printf '%s\n' "${left[@]}" >"$JOURNAL"
        return 1
    fi
    rm -f "$JOURNAL"
}

stop_containers() { # ids...
    (($#)) || return 0
    local id lines=()
    for id in "$@"; do
        # stopping a --rm container deletes it
        [[ $(timeout 30 docker inspect -f '{{.HostConfig.AutoRemove}}' "$id") == false ]] || { WHY="$(cname "$id") is a --rm container and cannot be stopped safely"; return 1; }
        lines+=("c $id")
    done
    journal_add "${lines[@]}"
    say "  stopping: $(for id in "$@"; do cname "$id"; done | tr '\n' ' ')"
    timeout 300 docker stop -t 60 "$@" >/dev/null || return 1
    for id in "$@"; do container_up "$id" && return 1; done
    return 0
}

finish_swaps() { # a restore died between "move aside" and "move in": put the old directory back
    [[ -s $SWAPLOG ]] || return 0
    local cur aside
    while IFS=$'\t' read -r cur aside; do
        [[ -e $cur || -L $cur ]] || { [[ -e $aside || -L $aside ]] && mv -T -- "$aside" "$cur" && say "  put back $cur"; }
    done <"$SWAPLOG"
    rm -f "$SWAPLOG"
}

# ---------------------------------------------------------------------------
# Status and alerts
# ---------------------------------------------------------------------------
status_get() { sed -n "s/^$1=//p" "$STATE/STATUS" 2>/dev/null | tail -n 1; }
status_write() { # result message
    mkdir -p "$STATE"
    chmod 755 "$STATE"
    local now ok installed
    now=$(date +%s)
    ok=$(status_get last_ok)
    installed=$(status_get installed)
    [[ $1 == ok ]] && ok=$now
    {
        echo "last_result=$1"
        echo "last_run=$now"
        echo "last_run_utc=$(date -u -d "@$now" +%FT%TZ)"
        echo "last_ok=$ok"
        [[ -n $ok ]] && echo "last_ok_utc=$(date -u -d "@$ok" +%FT%TZ)"
        echo "installed=${installed:-$now}"
        echo "message=$2"
    } >"$STATE/STATUS.tmp" && chmod 644 "$STATE/STATUS.tmp" && mv -f "$STATE/STATUS.tmp" "$STATE/STATUS"
}

gateway_url() {
    local p
    p=$(sed -n 's/^[[:space:]]*port[[:space:]]*=[[:space:]]*\([0-9]*\).*/\1/p' "$R/etc/casaos/gateway.ini" 2>/dev/null | tail -n 1)
    echo "http://127.0.0.1:${p:-80}"
}

# The dashboard only keeps one kind of notification: local-storage disk events (user-service stores them, the UI
# shows a card headed "Found a new drive" whose one line is our text). Old ones with our serial are removed first.
dashboard_clear() { curl -s -m 10 -o /dev/null -X DELETE "$(gateway_url)/v2/users/event/local_storage/$NOTICE_ID" || true; }
dashboard_notice() { # short text, our own strings only
    dashboard_clear
    curl -s -m 10 -o /dev/null -X POST -H 'Content-Type: application/json' \
        -d "{\"serial\":\"$NOTICE_ID\",\"model\":\"$1\",\"size\":\"1\",\"avail\":\"1\",\"tran\":\"backup\"}" \
        "$(gateway_url)/v2/message_bus/event/local-storage/local-storage:disk:added" || true
}

alert() { # short text, detail
    say "ALERT: $1: $2"
    dashboard_notice "$1"
    if [[ -n $NOTIFY_URL ]]; then
        curl -fsS -m 20 -o /dev/null -H "Title: $1" --data-raw "$(hostname): $2" -- "$NOTIFY_URL" || say "  (notification to the --notify URL failed)"
    fi
}

cleanup() {
    local rc=$?
    set +e
    trap '' INT TERM HUP
    if ((LOCKED)); then # never touch what another, running backup has stopped
        finish_swaps
        start_stopped || say "ERROR: something could not be restarted; check: docker ps -a"
    fi
    [[ -n $WORK ]] && rm -rf "$WORK"
    ((${#STAGES[@]})) && rm -rf "${STAGES[@]}"
    if [[ $RUNNING_CMD == run ]] && ((rc != 0)); then
        status_write failed "${FAIL_MSG:-stopped before it finished (exit $rc)}"
        local why=${FAIL_MSG:-stopped before it finished (exit $rc)}
        alert "MyCasa backup FAILED" "${why%.}. See: journalctl -u mycasa-backup"
    fi
    exit "$rc"
}

# ---------------------------------------------------------------------------
# Backup
# ---------------------------------------------------------------------------
free_kb() { df -Pk "$1" | awk 'NR==2{print $4}'; }
used_kb() { du -sxk -- "$@" 2>/dev/null | awk '{s+=$1} END{print s+0}'; }
new_workdir() {
    mkdir -p "$R/var/tmp"
    WORK=$(mktemp -d "$R/var/tmp/mycasa-backup.XXXXXX") || die "Cannot create a staging directory."
}

# one path component, and nothing that would break a line in the manifest
safe_app_name() { [[ -n $1 && $1 != . && $1 != .. && $1 != */* && $1 != *[[:cntrl:]]* ]]; }

tar_create() { # out root members... (options first is fine for GNU tar)
    local out=$1 root=$2 e excl=()
    shift 2
    for e in "${EXCLUDES[@]}"; do excl+=("--exclude=DATA/AppData/$e/*"); done
    tar -C "$root/" --numeric-owner --xattrs --xattrs-include='*' --acls --one-file-system --anchored --wildcards \
        "${excl[@]}" --no-unquote -cf - -- "$@" | zstd -q -T0 -3 -o "$out"
}

archive_core() {
    local s=$WORK/core try db out
    for try in 1 2 3; do
        rm -rf "$s"
        mkdir -p "$s/etc" "$s/var/lib"
        cp -a "$R/etc/casaos" "$s/etc/" && cp -a "$R/var/lib/casaos" "$s/var/lib/" && break
        ((try < 3)) || return 1
        sleep "$SETTLE"
    done
    # SQLite's online backup gives a consistent copy while the CasaOS services keep running.
    for db in "$R"/var/lib/casaos/db/*.db; do
        [[ -f $db && ! -L $db ]] || continue
        out=$s/var/lib/casaos/db/${db##*/}
        rm -f "$out" "$out-wal" "$out-shm" "$out-journal"
        timeout 300 python3 - "$db" "$out" <<'PY' || return 1
import sqlite3, sys
src = sqlite3.connect(sys.argv[1], timeout=60)
dst = sqlite3.connect(sys.argv[2])
with dst:
    src.backup(dst)
if dst.execute("pragma quick_check").fetchone()[0] != "ok":
    sys.exit("database is damaged: " + sys.argv[1])
dst.execute("pragma journal_mode=delete")
dst.close()
PY
        chmod --reference="$db" "$out" && touch -r "$db" "$out" || return 1
        ((EUID != 0)) || chown --reference="$db" "$out" || return 1
    done
    tar_create "$WORK/core.tar.zst" "$s" etc/casaos var/lib/casaos || return 1
    rm -rf "$s"
}

archive_app() { # name; returns 1 with WHY set
    local dir=$APPDATA/$1 need ids=() out=$WORK/app-$1.tar.zst rc=0 users
    need=$(($(used_kb "$dir") + 524288))
    (($(free_kb "$WORK") >= need)) || { WHY="not enough free space in $R/var/tmp"; return 1; }
    users=$(users_of "$dir") || { WHY="docker did not answer"; return 1; }
    [[ -n $users ]] && mapfile -t ids <<<"$users"
    if stop_containers ${ids[@]+"${ids[@]}"}; then
        tar_create "$out" "$R" "DATA/AppData/$1" || { rc=1 WHY="archiving failed"; }
    else
        rc=1 WHY=${WHY:-"could not stop its containers"}
    fi
    start_stopped || { rc=1 WHY="its containers could not be restarted"; }
    ((rc == 0)) || rm -f "$out"
    return "$rc"
}

write_record() { # id status : manifest of the archives in $WORK (also the local record that restores are checked against)
    local f
    {
        echo "mycasa-backup 1"
        echo "status $2"
        echo "host $(hostname)"
        echo "date $(date -u +%FT%TZ)"
        for f in "$WORK"/*.tar.zst; do
            [[ -f $f ]] && echo "F $(sha256sum <"$f" | cut -d' ' -f1) $(stat -c %s "$f") ${f##*/}"
        done
    } >"$WORK/MANIFEST"
    mkdir -p "$STATE/sums" && chmod 700 "$STATE/sums" && cp "$WORK/MANIFEST" "$STATE/sums/$1"
}

# sha256 as the server has it: read around the page cache where the filesystem allows that
nas_sha() {
    { nas_copy if="$1" iflag=direct 2>/dev/null || nas_copy if="$1"; } | sha256sum | cut -d' ' -f1
}

nas_put() { # local-file remote-file
    nas_copy if="$1" of="$2.tmp" conv=fsync || { WHY="copying ${1##*/} to the NAS failed or timed out"; return 1; }
    nas mv -f -- "$2.tmp" "$2" || { WHY="renaming ${1##*/} on the NAS failed"; return 1; }
    [[ $(nas_sha "$2") == "$(sha256sum <"$1" | cut -d' ' -f1)" ]] || { WHY="verification of ${1##*/} on the NAS failed"; return 1; }
}

upload() { # id
    local dir=$DEST/$1.partial f
    check_dest
    # no -p: if the share vanished, the parent is missing and nothing gets created on local disk
    nas mkdir -- "$dir" || die "Cannot create $dir."
    for f in "$WORK"/*.tar.zst "$WORK/MANIFEST"; do
        [[ -f $f ]] || continue
        say "  copying ${f##*/} ($(($(stat -c %s "$f") / 1048576)) MB)"
        nas_put "$f" "$dir/${f##*/}" || die "$WHY"
    done
}

# Only runs this box made (it has their record) are ever deleted; the newest KEEP complete ones stay.
prune() { # current-id
    local rec recs=() id kept=0
    mapfile -t recs < <(find "$STATE/sums" -type f -name 'mycasa-*' | sort -r)
    for rec in "${recs[@]}"; do
        id=${rec##*/}
        [[ $id =~ ^mycasa-[0-9]{8}T[0-9]{6}Z$ ]] || continue
        if [[ $id == "$1" ]] || nas test -f "$DEST/$id/MANIFEST"; then
            kept=$((kept + 1))
            ((kept > KEEP)) || continue
            say "  removing old backup $id"
            nas test ! -L "$DEST/$id" || continue
            nas rm -rf -- "${DEST:?}/$id" || continue
        else # an unfinished or partial run; this one succeeded, so it can go
            nas test ! -L "$DEST/$id.partial" || continue
            nas rm -rf -- "${DEST:?}/$id.partial" || continue
            nas test ! -e "$DEST/$id" || continue
        fi
        rm -f "$rec"
    done
}

cmd_run() {
    need_root
    acquire_locks
    RUNNING_CMD=run
    load_conf
    finish_swaps
    start_stopped || say "Could not restart everything left stopped by an earlier run."
    check_dest
    timeout 60 docker info >/dev/null 2>&1 || die "Docker is not running."
    [[ -d $APPDATA && -d $R/etc/casaos && -d $R/var/lib/casaos ]] || die "$APPDATA, /etc/casaos or /var/lib/casaos is missing: restore them first."
    new_workdir
    local id name path paths=() failed=() loose=() need
    id=mycasa-$(date -u +%Y%m%dT%H%M%SZ)
    [[ ! -e $STATE/sums/$id ]] || die "A backup with id $id already exists."
    need=$(($(used_kb "$R/etc/casaos" "$R/var/lib/casaos") * 3 + 524288))
    (($(free_kb "$WORK") >= need)) || die "Not enough free space in $R/var/tmp."
    say "Backup $id"
    say "- CasaOS settings and databases"
    archive_core || failed+=("CasaOS settings/databases")
    mapfile -t -d '' paths < <(find "$APPDATA" -mindepth 1 -maxdepth 1 -print0 | sort -z)
    for path in ${paths[@]+"${paths[@]}"}; do
        name=${path##*/}
        if [[ -L $path || ! -d $path ]]; then
            loose+=("DATA/AppData/$name")
        elif safe_app_name "$name"; then
            say "- $name"
            WHY=""
            archive_app "$name" || { failed+=("$name: $WHY"); say "  FAILED: $WHY"; }
        else
            failed+=("unsupported folder name in AppData")
        fi
    done
    if ((${#loose[@]})); then
        tar_create "$WORK/appdata-files.tar.zst" "$R" "${loose[@]}" || failed+=("loose files in AppData")
    fi
    local state=complete
    ((${#failed[@]})) && state=partial
    write_record "$id" "$state" || die "Cannot write the local record."
    say "- copying to $DEST"
    upload "$id"
    ((${#failed[@]} == 0)) || die "Incomplete (kept as $id.partial): $(printf '%s; ' "${failed[@]}")"
    nas mv -T -- "$DEST/$id.partial" "$DEST/$id" || die "Could not finish the run on the NAS."
    prune "$id"
    status_write ok "$id"
    dashboard_clear
    say "Backup $id complete."
}

# ---------------------------------------------------------------------------
# plan / list / check / recover
# ---------------------------------------------------------------------------
cmd_plan() {
    need_root
    DEST=$(conf_get DEST)
    local path name e ids users all id type rw src vol
    say "Destination: ${DEST:-(not installed yet)}${DEST:+ ($(mount_fstype "$DEST"))}"
    say "CasaOS settings and databases (no app is stopped): /etc/casaos, /var/lib/casaos  $(($(used_kb "$R/etc/casaos" "$R/var/lib/casaos") / 1024)) MB"
    say "Apps (/DATA/AppData), one at a time:"
    while IFS= read -r -d '' path; do
        name=${path##*/}
        [[ -d $path && ! -L $path ]] || { say "  $name: file or link, copied as is (a link's target is NOT backed up)"; continue; }
        users=$(users_of "$path") || die "docker did not answer"
        ids=$(for id in $users; do cname "$id"; done | tr '\n' ' ')
        say "  $name: $(($(used_kb "$path") / 1024)) MB; stops: ${ids:-nothing (no running container writes to it)}"
        for e in "${EXCLUDES[@]}"; do
            [[ $e == "$name"/* && -d $APPDATA/$e ]] && say "      left out (regenerated by the app): $APPDATA/$e  $(($(used_kb "$APPDATA/$e") / 1024)) MB"
        done
        awk -v p="$path/" 'index($2,p)==1{print "      mounted inside, NOT backed up: "$2}' "$MOUNTS"
    done < <(find "$APPDATA" -mindepth 1 -maxdepth 1 -print0 | sort -z)
    say "NOT backed up, container data outside these folders:"
    all=$(timeout 60 docker ps -aq --no-trunc) || die "docker did not answer"
    # shellcheck disable=SC2086
    container_mounts $all | while IFS=$'\t' read -r id type rw src vol; do
        [[ $type == bind && ($src == "$APPDATA" || $src == "$APPDATA"/*) ]] && continue
        case $type in
        volume) say "  $(cname "$id"): named volume $vol" ;;
        bind) say "  $(cname "$id"): $src" ;;
        esac
    done
    say "NOT backed up either: the operating system and its users, /etc/fstab, Samba/rclone system files, Docker images,"
    say "anything else under /DATA (media, downloads, documents) and other disks."
}

cmd_list() {
    need_root
    load_conf
    check_dest
    local id m note size
    printf '  %-34s %-9s %-9s %s\n' ID STATE SIZE CHECKED-AGAINST
    while IFS= read -r id; do
        [[ $id =~ ^mycasa-[0-9]{8}T[0-9]{6}Z(\.partial)?$ ]] || continue
        m=$(nas cat -- "$DEST/$id/MANIFEST" 2>/dev/null)
        note=$(sed -n 's/^status //p' <<<"$m")
        size=$(awk '$1=="F"{s+=$3} END{printf "%dMB", s/1048576}' <<<"$m")
        printf '  %-34s %-9s %-9s %s\n' "$id" "${note:-unfinished}" "$size" \
            "$([[ -f $STATE/sums/${id%.partial} ]] && echo 'local record' || echo 'NAS only')"
    done < <(nas find "$DEST" -mindepth 1 -maxdepth 1 -type d -name 'mycasa-*' -printf '%f\n' | sort)
}

cmd_check() {
    need_root
    exec 9>"$R/run/mycasa-backup.lock"
    flock -n 9 || { say "A backup or restore is running."; return 0; }
    LOCKED=1
    load_conf
    finish_swaps
    start_stopped || alert "MyCasa: apps left stopped" "containers stopped for a backup could not be restarted"
    local ok since result now age
    ok=$(status_get last_ok)
    since=${ok:-$(status_get installed)}
    result=$(status_get last_result)
    now=$(date +%s)
    age=$(((now - ${since:-0}) / 3600))
    if ((age >= MAX_AGE_H)); then
        alert "MyCasa backups are STALE" "no successful backup for ${age}h. $(status_get message)"
        return 1
    fi
    if [[ $result == failed ]]; then
        alert "MyCasa backup FAILED" "$(status_get message)"
        return 1
    fi
    dashboard_clear
    say "OK: last successful backup ${ok:+$(date -u -d "@$ok" +%FT%TZ)}"
}

cmd_recover() { # ExecStopPost: whatever happened to the run, apps must not stay stopped
    need_root
    exec 9>"$R/run/mycasa-backup.lock"
    flock -n 9 || return 0
    LOCKED=1
    finish_swaps
    start_stopped
}

# ---------------------------------------------------------------------------
# Restore
# ---------------------------------------------------------------------------
# Refuses anything that could land outside the expected folders. (Extraction also happens into an empty
# directory, so GNU tar itself cannot write elsewhere; only the expected folders are moved out of it.)
validate_archive() { # file kind(core|misc|app) [app]
    zstd -dcq -- "$1" | python3 -c '
import sys, tarfile
kind, app = sys.argv[1], sys.argv[2]
roots = ["etc/casaos", "var/lib/casaos"] if kind == "core" else ["DATA/AppData/" + app] if kind == "app" else []
def bad(why, name): sys.exit("unsafe archive: %s: %r" % (why, name))
def parts(name):
    p = name.rstrip("/").split("/")
    if name.startswith("/") or any(x in ("", ".", "..") for x in p): bad("path", name)
    return p
def inside(name):
    p = parts(name)
    if kind == "misc": return len(p) == 3 and p[:2] == ["DATA", "AppData"]
    return any(name.rstrip("/") == r or name.startswith(r + "/") for r in roots)
links, files, names, size = set(), set(), [], 0
with tarfile.open(fileobj=sys.stdin.buffer, mode="r|", ignore_zeros=True) as t:
    for m in t:
        n = m.name.rstrip("/")
        if not inside(n): bad("outside the expected folder", m.name)
        if not (m.isreg() or m.isdir() or m.issym() or m.islnk() or m.isfifo()): bad("device", m.name)
        if n in roots and not m.isdir(): bad("top folder is not a folder", m.name)
        if kind == "misc" and m.isdir(): bad("folder", m.name)
        if m.islnk() and m.linkname not in files: bad("hard link", m.name)
        if m.issym(): links.add(n)
        if m.isreg() or m.islnk(): files.add(n)
        names.append(n)
        size += m.size
for n in names:
    p = n.split("/")
    if any("/".join(p[:i]) in links for i in range(1, len(p))): bad("goes through a symlink", n)
sys.stdin.buffer.read()
print(size // 1024)
' "$2" "${3:-}"
}

confirm() { # prompt
    ((YES == 1)) && return 0
    local ans=""
    { : </dev/tty; } 2>/dev/null || die "No terminal to ask for confirmation; re-run with --yes."
    read -r -p "$1 [y/N] " ans </dev/tty || ans=""
    [[ $ans == [yY] || $ans == [yY][eE][sS] ]] || { say "Cancelled; nothing was changed."; exit 0; }
}

swap_in() { # staged target aside
    if [[ -e $2 || -L $2 ]]; then
        mkdir -p "$(dirname "$3")" || return 1
        printf '%s\t%s\n' "$2" "$3" >>"$SWAPLOG"
        mv -T -- "$2" "$3" || return 1
    fi
    (umask 022 && mkdir -p "$(dirname "$2")") && mv -T -- "$1" "$2"
}

extract() { # archive staging-dir
    mkdir -p "$2" && chmod 700 "$2" &&
        zstd -dcq -- "$1" | tar -C "$2" --numeric-owner --xattrs --xattrs-include='*' --acls -xpf -
}

# What CasaOS does to an app before it creates containers, and plain `docker compose up` does not: leave out devices
# this box lacks, add the global env (/etc/casaos/env) to the apps it manages. (Missing bind folders: compose makes them.)
# Reads `docker compose config --format json`; prints the changed model, or nothing when nothing needs changing.
PREPARE_APP=$(
    cat <<'EOF'
import json, os, sys

model = json.load(sys.stdin)
shared = {}
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        for line in f:
            key, eq, value = line.rstrip("\r\n").partition("=")
            if eq and key:
                shared[key] = value.replace("$", "$$")
except FileNotFoundError:
    pass
if "x-casaos" not in model:
    shared = {}

def host(path):  # the model writes a literal $ as $$
    return path.replace("$$", "$")

changed = False
for service in model.get("services", {}).values():
    kept = []
    for device in service.get("devices") or []:
        source = host(device["source"] if isinstance(device, dict) else device.split(":")[0])
        if os.path.exists(source):
            kept.append(device)
        else:
            print(f"  device {source} is not on this box: left out", file=sys.stderr)
            changed = True
    if service.get("devices"):
        service["devices"] = kept
    for key, value in shared.items():
        environment = service.get("environment") or {}
        if environment.get(key) is None:
            environment[key] = value
            service["environment"] = environment
            changed = True

if changed:
    json.dump(model, sys.stdout, ensure_ascii=False)
EOF
)
readonly PREPARE_APP

app_up() ( # name compose-file timezone: create and start the app's containers the way CasaOS would
    name=$1 f=$2
    export AppID=$name PUID=1000 PGID=1000 TZ=$3 DefaultUserName=admin DefaultPassword=casaos
    compose=(timeout 1800 docker compose -p "$name" --project-directory "$(dirname "$f")" -f "$f")
    prepared=$WORK/$name.compose.json
    "${compose[@]}" config --format json | python3 -c "$PREPARE_APP" "$R/etc/casaos/env" >"$prepared" ||
        say "  could not prepare $name; trying its compose file as it is"
    if [[ -s $prepared ]]; then
        # CasaOS finds an app by the compose path in its containers' labels, and the stored file stays as written:
        # the prepared copy is mounted over that path in a private mount namespace, for this one command.
        unshare -m sh -c 'mount --bind "$1" "$2" && shift 2 && exec "$@"' sh "$prepared" "$f" "${compose[@]}" up -d
    else
        "${compose[@]}" up -d
    fi
)

recreate_apps() { # apps restored without containers (rebuilt box): start them the way CasaOS loads their files
    local f name tz
    tz=$(cat "$R/etc/timezone" 2>/dev/null || echo UTC)
    for f in "$R"/var/lib/casaos/apps/*/docker-compose.yml; do
        [[ -f $f ]] || continue
        name=$(basename "$(dirname "$f")")
        [[ -z $(timeout 60 docker ps -aq --filter "label=com.docker.compose.project=$name") ]] || continue
        say "- creating the containers of $name (may download images)"
        app_up "$name" "$f" "$tz" || say "  could not create $name; install/start it from the dashboard"
    done
}

cmd_restore() { # id [app|--core]
    need_root
    local id=${1:-} what=${2:-}
    [[ $id =~ ^mycasa-[0-9]{8}T[0-9]{6}Z(\.partial)?$ ]] || die "Usage: restore <ID> [app | --core]   (IDs: mycasa-backup list)"
    [[ -z $what || $what == --core ]] || safe_app_name "$what" || die "Bad app name."
    acquire_locks
    RUNNING_CMD=restore
    load_conf
    finish_swaps
    start_stopped || say "Could not restart everything left stopped by an earlier run."
    check_dest
    new_workdir

    local tag sha bytes file manifest total=0 files=() sums=() record=$STATE/sums/${1%.partial} unverified=0
    manifest=$(nas cat -- "$DEST/$id/MANIFEST") || die "Cannot read the manifest of $id."
    [[ $(head -n 1 <<<"$manifest") == "mycasa-backup 1" ]] || die "Unknown manifest format."
    grep -qx 'status partial' <<<"$manifest" && say "NOTE: $id is incomplete: some folders are missing from it."
    while read -r tag sha bytes file; do
        [[ $tag == F ]] || continue
        [[ $sha =~ ^[0-9a-f]{64}$ && $bytes =~ ^[0-9]+$ ]] || die "Bad manifest line."
        [[ $file == core.tar.zst || $file == appdata-files.tar.zst ]] ||
            { [[ $file == app-*.tar.zst ]] && safe_app_name "${file:4:-8}"; } || die "Bad file name in the manifest."
        case $what in
        "") ;;
        --core) [[ $file == core.tar.zst ]] || continue ;;
        *) [[ $file == "app-$what.tar.zst" ]] || continue ;;
        esac
        files+=("$file") sums+=("$sha") total=$((total + bytes / 1024))
    done <<<"$manifest"
    ((${#files[@]})) || die "Nothing to restore: ${what:-that run} is not in $id."
    (($(free_kb "$WORK") > total + 262144)) || die "Not enough free space in $R/var/tmp for $((total / 1024)) MB of archives."

    local i kind app kb need_data=0 need_core=0 have
    for i in "${!files[@]}"; do
        file=${files[i]}
        say "Fetching $file..."
        nas_copy if="$DEST/$id/$file" of="$WORK/$file" || die "Could not read $file from the NAS."
        have=$(sha256sum <"$WORK/$file" | cut -d' ' -f1)
        [[ $have == "${sums[i]}" ]] || die "$file is damaged (checksum differs from the manifest)."
        if [[ -f $record ]]; then
            F_NAME=$file awk -v s="$have" 'BEGIN{r=1} $1=="F" && $2==s { n=$0; sub(/^F [^ ]+ [0-9]+ /, "", n); if (n == ENVIRON["F_NAME"]) r=0 } END{exit r}' "$record" || die "$file does not match what this box wrote (tampered or replaced?). Refusing."
        else
            unverified=1
        fi
    done
    if ((unverified)); then
        say "WARNING: this box has no record of $id, so nothing proves these archives are the ones that were written."
        say "Anyone able to write to the NAS folder could have replaced them, and a restore runs as root."
        if ((TRUST == 0)); then
            local ans=""
            { : </dev/tty; } 2>/dev/null && read -r -p "Type 'trust' to restore anyway: " ans </dev/tty
            [[ $ans == trust ]] || die "Not restored. To accept unverified archives add --trust-unverified."
        fi
    fi
    for file in "${files[@]}"; do
        case $file in
        core.tar.zst) kind=core app="" ;;
        appdata-files.tar.zst) kind=misc app="" ;;
        *) kind=app app=${file:4:-8} ;;
        esac
        kb=$(validate_archive "$WORK/$file" "$kind" "$app") || die "$file is unsafe or unreadable; nothing was changed."
        if [[ $kind == core ]]; then need_core=$kb; else need_data=$((need_data + kb)); fi
    done
    (umask 022 && mkdir -p "$APPDATA" "$R/var/lib" "$R/etc") || die "Cannot create the target folders."
    (($(free_kb "$APPDATA") > need_data + need_core + 262144 && $(free_kb "$R/var/lib") > need_core + 262144)) ||
        die "Not enough free space to restore ($(((need_data + need_core) / 1024)) MB needed)."

    say "Restore ${what:-everything} from $id. Current data is moved aside, never deleted."
    [[ $what == "" || $what == --core ]] && say "Changes to CasaOS (users, settings, installed apps) made after that backup are reverted."
    confirm "Restore now?"

    # extract next to the targets first: a bad or half archive changes nothing
    local stamp stage_data stage_core items=() apps=() core=0 entry entries=()
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    stage_data=$R/DATA/.mycasa-restore-$stamp
    stage_core=$R/var/lib/.mycasa-restore-$stamp
    STAGES=("$stage_data" "$stage_core")
    for file in "${files[@]}"; do
        if [[ $file == core.tar.zst ]]; then
            extract "$WORK/$file" "$stage_core" || die "Extracting $file failed; nothing was changed."
            [[ -d $stage_core/var/lib/casaos && ! -L $stage_core/var/lib/casaos && -d $stage_core/etc/casaos && ! -L $stage_core/etc/casaos ]] ||
                die "$file does not contain CasaOS; nothing was changed."
            core=1
        else
            extract "$WORK/$file" "$stage_data" || die "Extracting $file failed; nothing was changed."
        fi
        rm -f "$WORK/$file"
    done
    if [[ -d $stage_data/DATA/AppData ]]; then
        mapfile -t -d '' entries < <(find "$stage_data/DATA/AppData" -mindepth 1 -maxdepth 1 -print0 | sort -z)
        for entry in ${entries[@]+"${entries[@]}"}; do
            items+=("${entry##*/}")
            if [[ -d $entry && ! -L $entry ]]; then apps+=("${entry##*/}"); fi
        done
    fi

    local ids=() u users name unhealthy=0
    if ((core)); then
        for ((i = ${#SERVICES[@]} - 1; i >= 0; i--)); do
            u=${SERVICES[i]}
            [[ $(systemctl is-active "$u" 2>/dev/null) == active ]] || continue
            journal_add "s $u"
            timeout 120 systemctl stop "$u" || die "Could not stop $u; no data was changed."
        done
    fi
    for name in ${apps[@]+"${apps[@]}"}; do
        users=$(users_of "$APPDATA/$name") || die "docker did not answer; nothing was changed."
        for u in $users; do [[ " ${ids[*]-} " == *" $u "* ]] || ids+=("$u"); done
    done
    stop_containers ${ids[@]+"${ids[@]}"} || die "Could not stop the containers${WHY:+ ($WHY)}; no data was changed."

    for name in ${items[@]+"${items[@]}"}; do
        swap_in "$stage_data/DATA/AppData/$name" "$APPDATA/$name" "$APPDATA.pre-restore-$stamp/$name" || die "Could not put $name in place."
        say "  restored $APPDATA/$name"
    done
    if ((core)); then
        local aside=$R/var/lib/casaos.pre-restore-$stamp
        swap_in "$stage_core/var/lib/casaos" "$R/var/lib/casaos" "$aside" || die "Could not put /var/lib/casaos in place."
        swap_in "$stage_core/etc/casaos" "$R/etc/casaos" "$R/etc/casaos.pre-restore-$stamp" || die "Could not put /etc/casaos in place."
        for name in "${KEEP_CURRENT[@]}"; do
            [[ -e $aside/$name ]] && rm -rf "$R/var/lib/casaos/$name" && cp -a "$aside/$name" "$R/var/lib/casaos/$name"
        done
        say "  restored /etc/casaos and /var/lib/casaos"
    fi
    rm -f "$SWAPLOG"
    rm -rf "$stage_data" "$stage_core"

    start_stopped || unhealthy=1
    if ((core)); then
        local path code deadline
        for path in /ping /v1/users/status; do
            deadline=$((SECONDS + 120)) code=""
            while ((SECONDS < deadline)); do
                code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$(gateway_url)$path") && [[ $code == 200 ]] && break
                sleep 2
            done
            [[ $code == 200 ]] || { say "Health check failed: GET $path gave ${code:-nothing}"; unhealthy=1; }
        done
        [[ -z $what ]] && recreate_apps
        dashboard_clear # the restored user database may hold an old one
    fi
    ((unhealthy == 0)) || die "Data was restored, but not everything is healthy (see above). Replaced data: *.pre-restore-$stamp"
    say "Restore complete. Containers that were not running were not started: check the dashboard."
    say "The replaced data is in *.pre-restore-$stamp next to the originals; delete it when you are satisfied."
}

# ---------------------------------------------------------------------------
# install / uninstall
# ---------------------------------------------------------------------------
cmd_install() { # folder [--notify url]
    need_root
    local dest=${1:-} src=${BASH_SOURCE[0]} cmd probe
    [[ $dest == /?* && $dest != *$'\n'* ]] || die "Usage: sudo bash backup.sh install /path/on/the/nas [--notify URL]"
    while [[ $dest == */ ]]; do dest=${dest%/}; done
    [[ -z $NOTIFY_URL || $NOTIFY_URL =~ ^https?://[^[:space:]]+$ ]] || die "--notify needs an http(s) URL."
    [[ -f $src ]] || die "Download backup.sh to a file first, then run: sudo bash backup.sh install $dest"
    for cmd in docker zstd tar python3 flock sha256sum timeout curl realpath; do
        command -v "$cmd" >/dev/null || die "Missing command: $cmd (sudo apt install $cmd)"
    done
    NOTIFY_URL=${NOTIFY_URL:-$(conf_get NOTIFY_URL)}
    DEST=$dest
    check_network_mount "$DEST"
    nas test -d "$DEST" || nas mkdir -- "$DEST" || die "Cannot create $DEST."
    check_dest
    nas chmod 700 "$DEST" || say "NOTICE: the NAS does not let us restrict $DEST."
    probe=$DEST/.mycasa-write-test
    nas touch -- "$probe" || die "Cannot write to $DEST as root (check the NFS export/squash settings)."
    [[ $(nas stat -c %u "$probe") == 0 ]] || say "NOTICE: the NAS maps root to uid $(nas stat -c %u "$probe") (root squash). Backups work; see release/BACKUP.md."
    nas rm -f -- "$probe"

    mkdir -p "$(dirname "$CONF")" "$(dirname "$BIN")" "$UNITS" "$STATE/sums"
    chmod 755 "$STATE"
    chmod 700 "$STATE/sums"
    { printf 'DEST=%s\nNOTIFY_URL=%s\n' "$DEST" "$NOTIFY_URL" >"$CONF" && chmod 600 "$CONF"; } || die "Cannot write $CONF"
    { cp -- "$src" "$BIN.tmp" && chmod 755 "$BIN.tmp" && mv -f "$BIN.tmp" "$BIN"; } || die "Cannot install $BIN"
    cat >"$UNITS/mycasa-backup.service" <<'EOF'
[Unit]
Description=MyCasa backup to the NAS
After=docker.service remote-fs.target casaos-gateway.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/mycasa-backup run
ExecStopPost=/usr/local/sbin/mycasa-backup recover
TimeoutStartSec=6h
TimeoutStopSec=15min
EOF
    cat >"$UNITS/mycasa-backup.timer" <<'EOF'
[Unit]
Description=Nightly MyCasa backup

[Timer]
OnCalendar=*-*-* 03:30
Persistent=true

[Install]
WantedBy=timers.target
EOF
    cat >"$UNITS/mycasa-backup-check.service" <<'EOF'
[Unit]
Description=MyCasa backup check (restarts apps left stopped, reports failed or stale backups)
After=docker.service casaos-gateway.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/mycasa-backup check
TimeoutStartSec=20min
EOF
    cat >"$UNITS/mycasa-backup-check.timer" <<'EOF'
[Unit]
Description=Daily MyCasa backup check

[Timer]
OnBootSec=3min
OnCalendar=*-*-* 12:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
    chmod 644 "$UNITS"/mycasa-backup*
    [[ -n $(status_get installed) ]] || status_write installed "no backup has run yet"
    systemctl daemon-reload || die "systemctl daemon-reload failed."
    systemctl enable --now mycasa-backup.timer mycasa-backup-check.timer || die "Could not enable the timers."
    say "Installed. Nightly at 03:30 to $DEST."
    say "Next: sudo mycasa-backup plan   then the first backup: sudo systemctl start mycasa-backup"
}

cmd_uninstall() {
    need_root
    acquire_locks
    start_stopped || die "Containers are still stopped; fix that first."
    systemctl disable --now mycasa-backup.timer mycasa-backup-check.timer 2>/dev/null
    rm -f "$UNITS"/mycasa-backup.{service,timer} "$UNITS"/mycasa-backup-check.{service,timer} "$CONF" "$BIN"
    systemctl daemon-reload
    say "Removed. Backups on the NAS are kept, and so is $STATE (the checksums restores are verified against)."
}

usage() {
    cat <<'EOF'
Usage (as root): mycasa-backup <command>
  install <folder on the NAS> [--notify URL]   install, nightly at 03:30
  plan                  what is backed up, which containers stop, what is not covered
  run                   back up now
  list                  backups on the NAS
  check                 report failed or stale backups
  restore <ID> [app | --core] [--yes] [--trust-unverified]
  recover               restart anything a killed run left stopped
  uninstall             remove the timers and the script (backups are kept)
EOF
}

main() {
    local args=()
    while (($#)); do
        case $1 in
        --yes | -y) YES=1 ;;
        --trust-unverified) TRUST=1 ;;
        --notify)
            NOTIFY_URL=${2:-}
            [[ -n $NOTIFY_URL ]] || { usage; exit 1; }
            shift
            ;;
        -h | --help) usage; exit 0 ;;
        *) args+=("$1") ;;
        esac
        shift
    done
    set -- ${args[@]+"${args[@]}"}
    local cmd=${1:-}
    (($#)) && shift
    trap '' PIPE # a dropped SSH session must not interrupt a restart
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    case $cmd in
    install) cmd_install "$@" ;;
    uninstall) cmd_uninstall ;;
    plan) cmd_plan ;;
    run) cmd_run ;;
    list) cmd_list ;;
    check) cmd_check ;;
    recover) cmd_recover ;;
    restore) cmd_restore "$@" ;;
    *) usage; exit 2 ;;
    esac
}

main "$@"
