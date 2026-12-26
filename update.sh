#!/usr/bin/env bash
#
# CasaOS release-set updater (craigmoyle forks)
#
#   Updates an existing, officially installed CasaOS (amd64, Debian/Ubuntu, systemd)
#   to the release set pinned below, applying each release tarball the same way
#   IceWhale's installer does (extract -> migration scripts -> copy sysroot -> setup
#   scripts -> start services), with a full backup first and automatic rollback.
#
#   Usage: sudo bash update.sh [--check | --rollback [ID] | --list-backups] [--yes] [--force]
#   See release/UPDATING.md. Never touches Docker, containers or /DATA.

set -euo pipefail
umask 022
export PATH=/usr/sbin:/sbin:/usr/bin:/bin:${PATH:-}
export LC_ALL=C

# ---------------------------------------------------------------------------
# The release set. Keep in sync with release/release-set.json (release/test/unit.sh checks).
# key|repo|tag|asset
# ---------------------------------------------------------------------------
readonly COMPONENTS=(
    "gateway|MyCasa-Gateway|v0.4.18|linux-amd64-casaos-gateway-v0.4.18.tar.gz"
    "message-bus|MyCasa-MessageBus|v0.4.18|linux-amd64-casaos-message-bus-v0.4.18.tar.gz"
    "user-service|MyCasa-UserService|v0.4.19|linux-amd64-casaos-user-service-v0.4.19.tar.gz"
    "local-storage|MyCasa-LocalStorage|v0.4.20|linux-amd64-casaos-local-storage-v0.4.20.tar.gz"
    "app-management|MyCasa-AppManagement|v1.3.10|linux-amd64-casaos-app-management-v1.3.10.tar.gz"
    "casaos|MyCasa|v0.4.28|linux-amd64-casaos-v0.4.28.tar.gz"
    "cli|MyCasa-CLI|v0.4.19|linux-amd64-casaos-cli-v0.4.19.tar.gz"
    "ui|MyCasa-UI|v0.4.32|linux-all-casaos-v0.4.32.tar.gz"
    "appstore|MyCasa-AppStore|v0.4.5|linux-all-appstore-v0.4.5.tar.gz"
)

# Same order as the official installer's CASA_SERVICES (start order); stop is the reverse.
readonly SERVICES=(
    casaos-gateway.service
    casaos-message-bus.service
    casaos-user-service.service
    casaos-local-storage.service
    casaos-app-management.service
    rclone.service
    casaos.service
)

readonly LOG_FILE=${CASAOS_UPDATE_LOG:-/var/log/casaos-update.log}
readonly BACKUP_ROOT=${CASAOS_BACKUP_ROOT:-/var/backups/casaos}
readonly BACKUP_KEEP=${CASAOS_BACKUP_KEEP:-5}
readonly BASE_URL=${CASAOS_RELEASE_BASE_URL:-https://github.com/craigmoyle}
readonly LOCAL_ASSETS=${CASAOS_LOCAL_ASSETS:-}
readonly STATE_FILE=/var/lib/casaos/release-set.installed
readonly LOCK_FILE=/run/casaos-update.lock
readonly START_TIMEOUT=${CASAOS_START_TIMEOUT:-180}
readonly HEALTH_TIMEOUT=${CASAOS_HEALTH_TIMEOUT:-120}
# App store source (see MyCasa-AppStore release/STORE.md): upstream's default entry (and the interim pre-rename Pages URL) is replaced in app-management.conf.
readonly APPSTORE_CONF=/etc/casaos/app-management.conf
readonly APPSTORE_OLD=https://casaos.app/store/main.zip
readonly APPSTORE_INTERIM=https://craigmoyle.github.io/CasaOS-AppStore/store/main.zip # Pages URL before the repo was renamed (now 404)
readonly APPSTORE_NEW=https://craigmoyle.github.io/MyCasa-AppStore/store/main.zip
# Directories restored wholesale on rollback.
readonly DATA_DIRS=(etc/casaos var/lib/casaos usr/share/casaos)

# ---------------------------------------------------------------------------
# Output (same look as the official installer's Show)
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_RESET='\e[0m' C_GREEN='\e[38;5;154m' C_GREY='\e[90m' C_RED='\e[91m' C_YELLOW='\e[33m'
else
    C_RESET='' C_GREEN='' C_GREY='' C_RED='' C_YELLOW=''
fi

# Show <0 OK|1 FAILED|2 INFO|3 NOTICE> <message>; FAILED does not exit, use die.
Show() {
    case $1 in
    0) echo -e "${C_GREY}[${C_RESET}${C_GREEN}  OK  ${C_RESET}${C_GREY}]${C_RESET} $2" ;;
    1) echo -e "${C_GREY}[${C_RESET}${C_RED}FAILED${C_RESET}${C_GREY}]${C_RESET} $2" ;;
    2) echo -e "${C_GREY}[${C_RESET}${C_GREEN} INFO ${C_RESET}${C_GREY}]${C_RESET} $2" ;;
    3) echo -e "${C_GREY}[${C_RESET}${C_YELLOW}NOTICE${C_RESET}${C_GREY}]${C_RESET} $2" ;;
    esac
}
die() {
    Show 1 "$1"
    exit "${2:-1}"
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
WORK=""            # temp dir (downloads + extracted tarballs)
CRIT=0             # 1 while the system is being modified: any failure triggers rollback
CUR_BACKUP=""      # backup dir of the running update
YES=0 FORCE=0 MODE=update ROLLBACK_ID=""

norm() { local v=${1//$'\r'/}; v=${v##[[:space:]]}; v=${v%%[[:space:]]}; echo "${v#v}"; }
ver_gt() { [[ $(norm "$1") != "$(norm "$2")" && $(printf '%s\n%s\n' "$(norm "$1")" "$(norm "$2")" | sort -V | tail -n 1) == "$(norm "$1")" ]]; }
comp_field() { local IFS='|'; local -a f; read -ra f <<<"$1"; echo "${f[$2]}"; } # 0 key 1 repo 2 tag 3 asset
comp_target() { local c; for c in "${COMPONENTS[@]}"; do [[ $(comp_field "$c" 0) == "$1" ]] && comp_field "$c" 2; done; }
state_get() { [[ -f $STATE_FILE ]] && sed -n "s/^$1=//p" "$STATE_FILE" | tail -n 1 || true; }

# Installed version of a component ("" if not installed / unknown).
installed_version() {
    local out="" first
    case $1 in
    casaos) out=$(/usr/bin/casaos -v 2>/dev/null) || out="" ;;
    cli) out=$(/usr/bin/casaos-cli version 2>/dev/null) || out="" ;;
    ui | appstore) out=$(state_get "$1") ;;
    *) out=$("/usr/bin/casaos-$1" -v 2>/dev/null) || out="" ;;
    esac
    first=${out%%$'\n'*}
    norm "$first"
}

# Version reported by a binary inside the extracted tarballs.
staged_version() {
    local out="" first
    case $1 in
    cli) out=$("$WORK/stage/build/sysroot/usr/bin/casaos-cli" version 2>/dev/null) || out="" ;;
    casaos) out=$("$WORK/stage/build/sysroot/usr/bin/casaos" -v 2>/dev/null) || out="" ;;
    *) out=$("$WORK/stage/build/sysroot/usr/bin/casaos-$1" -v 2>/dev/null) || out="" ;;
    esac
    first=${out%%$'\n'*}
    norm "$first"
}

gateway_port() {
    local p
    p=$(sed -n 's/^[[:space:]]*port[[:space:]]*=[[:space:]]*\([0-9]*\).*/\1/p' /etc/casaos/gateway.ini 2>/dev/null | tail -n 1) || p=""
    echo "${p:-80}"
}

# Matches an `appstore = <url>` line for any of the given URLs (key case-insensitive, like the ini parser the service uses).
appstore_line_re() {
    local u r=""
    for u in "$@"; do r+=${r:+|}${u//./\\.}; done
    printf '^[[:space:]]*appstore[[:space:]]*=[[:space:]]*(%s)[[:space:]]*$' "$r"
}
appstore_legacy_re() { appstore_line_re "$APPSTORE_OLD" "$APPSTORE_INTERIM"; }
appstore_needs_switch() { [[ -f $APPSTORE_CONF ]] && grep -Eiq "$(appstore_legacy_re)" "$APPSTORE_CONF"; }

# Replace upstream's store entry (and the interim pre-rename URL) with the fork's. Other appstore lines (user additions) stay;
# no duplicates; no-op when no such line exists or the file does not exist. /etc/casaos is part of every backup, so rollback restores it.
switch_appstore() {
    appstore_needs_switch || return 0
    local re
    re=$(appstore_legacy_re)
    # First legacy line becomes the new URL (unless it is already listed), any further legacy lines are dropped.
    grep -Eiq "$(appstore_line_re "$APPSTORE_NEW")" "$APPSTORE_CONF" || sed -i -E "0,\\#$re#I s#$re#appstore = $APPSTORE_NEW#I" "$APPSTORE_CONF"
    sed -i -E "\\#$re#Id" "$APPSTORE_CONF"
    Show 0 "App store source in $APPSTORE_CONF switched to $APPSTORE_NEW (other entries kept)."
}

docker_ids() { docker ps -q --no-trunc 2>/dev/null | sort || true; }

service_is_active() { [[ $(systemctl is-active "$1" 2>/dev/null || true) == active ]]; }

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
preflight_common() {
    [[ $(uname -s) == Linux ]] || die "This updater only supports Linux."
    [[ $(uname -m) == x86_64 ]] || die "Unsupported architecture: $(uname -m). This release set is amd64 (x86_64) only."
}

require_installed() {
    if [[ ! -x /usr/bin/casaos ]]; then
        Show 1 "CasaOS is not installed (/usr/bin/casaos is missing)."
        echo "       This script only UPDATES an existing installation. Install the official CasaOS first"
        echo "       (see https://github.com/IceWhaleTech/CasaOS#installation), then run this script."
        exit 1
    fi
}

preflight_update() {
    local id_like="" cmd free_kb need_kb
    # shellcheck source=/dev/null
    id_like=$(. /etc/os-release && echo "${ID:-} ${ID_LIKE:-}")
    [[ $id_like == *debian* || $id_like == *ubuntu* ]] || die "Only Debian/Ubuntu are supported (found: $id_like)."
    [[ -d /run/systemd/system ]] || die "systemd is not running; this updater requires systemd."
    for cmd in curl tar gzip flock sha256sum systemctl docker find sort awk sed; do
        command -v "$cmd" >/dev/null || die "Required command not found: $cmd"
    done
    local u
    for u in "${SERVICES[@]}"; do
        systemctl cat "$u" >/dev/null 2>&1 || die "Unit $u is not installed; this does not look like an official CasaOS install."
    done
    # Docker must be running: CasaOS apps are Docker containers and the health checks need
    # app-management to talk to Docker. We refuse rather than update blind.
    if ! timeout 30 docker info >/dev/null 2>&1; then
        die "Docker is not running. Start it (systemctl start docker) and run this script again."
    fi
    # Disk space: backup needs roughly the size of /etc/casaos + /var/lib/casaos + /usr/share/casaos, x2 for slack;
    # the work dir needs the tarballs plus their extraction (~3x).
    mkdir -p "$BACKUP_ROOT"
    chmod 700 "$BACKUP_ROOT"
    need_kb=$(($(du -sk /etc/casaos /var/lib/casaos /usr/share/casaos 2>/dev/null | awk '{s+=$1} END{print s+0}') * 2 + 262144))
    free_kb=$(df -Pk "$BACKUP_ROOT" | awk 'NR==2{print $4}')
    ((free_kb >= need_kb)) || die "Not enough free space in $BACKUP_ROOT: need $((need_kb / 1024)) MB, have $((free_kb / 1024)) MB."
    free_kb=$(df -Pk /var/tmp | awk 'NR==2{print $4}')
    ((free_kb >= 1048576)) || die "Not enough free space in /var/tmp: need 1024 MB, have $((free_kb / 1024)) MB."
    for u in "${SERVICES[@]}"; do
        service_is_active "$u" || Show 3 "$u is not running now; the update will start it."
    done
    Show 0 "Preflight passed (amd64, systemd, Docker running, disk space)."
}

# ---------------------------------------------------------------------------
# Download + verify + stage
# ---------------------------------------------------------------------------
verify_sha256() { # file  (expects file.sha256 next to it)
    local want got
    want=$(awk 'NR==1{print $1}' "$1.sha256" 2>/dev/null || true)
    [[ $want =~ ^[0-9a-fA-F]{64}$ ]] || { Show 1 "Malformed checksum file for $(basename "$1")"; return 1; }
    got=$(sha256sum "$1" | awk '{print $1}')
    [[ ${want,,} == "$got" ]] || { Show 1 "Checksum mismatch for $(basename "$1")"; return 1; }
}

fetch_assets() {
    local c key repo tag asset url src prog=(-sS)
    mkdir -p "$WORK/assets"
    [[ -t 1 ]] && prog=(--progress-bar)
    for c in "${COMPONENTS[@]}"; do
        key=$(comp_field "$c" 0) repo=$(comp_field "$c" 1) tag=$(comp_field "$c" 2) asset=$(comp_field "$c" 3)
        if [[ -n $LOCAL_ASSETS ]]; then
            src=$LOCAL_ASSETS/$asset
            [[ -f $src && -f $src.sha256 ]] || die "Local asset or checksum missing: $src(.sha256)"
            Show 2 "Using local asset $asset"
            cp "$src" "$src.sha256" "$WORK/assets/"
        else
            url=$BASE_URL/$repo/releases/download/$tag/$asset
            Show 2 "Downloading $key $tag ..."
            curl -fL "${prog[@]}" --retry 3 --retry-connrefused --connect-timeout 20 --speed-limit 1024 --speed-time 60 -o "$WORK/assets/$asset" "$url" ||
                die "Download failed: $url (is the release published?)"
            curl -fsSL --retry 3 --connect-timeout 20 -o "$WORK/assets/$asset.sha256" "$url.sha256" ||
                die "Download failed: $url.sha256"
        fi
        verify_sha256 "$WORK/assets/$asset" || die "Aborting: nothing has been changed."
    done
    Show 0 "All ${#COMPONENTS[@]} assets downloaded and verified (sha256)."
}

# Extract every tarball into ONE tree, like the installer (all land in the same build/ dir).
stage_assets() {
    local c asset
    mkdir -p "$WORK/stage"
    for c in "${COMPONENTS[@]}"; do
        asset=$(comp_field "$c" 3)
        # Refuse absolute paths and ".." members (the checksum only protects against corruption).
        tar -tzf "$WORK/assets/$asset" >"$WORK/members.txt" || die "Cannot read $asset"
        if grep -qE '(^/|(^|/)\.\.(/|$))' "$WORK/members.txt"; then
            die "Unsafe path inside $asset; aborting (nothing changed)."
        fi
        tar -xzf "$WORK/assets/$asset" --no-same-owner -C "$WORK/stage" || die "Failed to extract $asset"
    done
    [[ -d $WORK/stage/build/sysroot && -d $WORK/stage/build/scripts/setup/script.d && -d $WORK/stage/build/scripts/migration/script.d ]] ||
        die "Unexpected tarball layout (build/sysroot or build/scripts missing)."
    local k want got
    for c in "${COMPONENTS[@]}"; do
        k=$(comp_field "$c" 0)
        [[ $k == ui || $k == appstore ]] && continue
        want=$(norm "$(comp_field "$c" 2)")
        got=$(staged_version "$k")
        [[ $got == "$want" ]] || die "Asset for $k reports version '${got:-none}', expected $want; aborting (nothing changed)."
    done
    Show 0 "Release set extracted and versions match the manifest."
}

# ---------------------------------------------------------------------------
# Services
# ---------------------------------------------------------------------------
stop_services() {
    local i u
    for ((i = ${#SERVICES[@]} - 1; i >= 0; i--)); do
        u=${SERVICES[i]}
        if service_is_active "$u"; then
            Show 2 "Stopping $u..."
            timeout 120 systemctl stop "$u" || { Show 1 "Could not stop $u"; return 1; }
        fi
    done
}

start_services() {
    local u
    for u in "${SERVICES[@]}"; do
        Show 2 "Starting $u..."
        timeout "$START_TIMEOUT" systemctl start "$u" || { Show 1 "$u failed to start"; return 1; }
    done
}

http_check() { # path expected-status [expected-body]
    local deadline=$((SECONDS + HEALTH_TIMEOUT)) port body code
    port=$(gateway_port)
    while ((SECONDS < deadline)); do
        body=$(curl -s -m 5 -w '\n%{http_code}' "http://127.0.0.1:$port$1" 2>/dev/null) || body=""
        code=${body##*$'\n'}
        body=${body%$'\n'*}
        if [[ $code == "$2" && ( -z ${3:-} || $(norm "$body") == "$3" ) ]]; then
            return 0
        fi
        sleep 2
    done
    Show 1 "HTTP check failed: GET $1 (wanted $2${3:+ body $3}, last status ${code:-none})"
    return 1
}

health_check() { # [expected casaos version]
    local u bad=0 n
    for u in "${SERVICES[@]}"; do
        local deadline=$((SECONDS + HEALTH_TIMEOUT))
        until service_is_active "$u" || ((SECONDS >= deadline)); do sleep 1; done
        if service_is_active "$u"; then Show 0 "$u is active"; else Show 1 "$u is not active"; bad=1; fi
    done
    ((bad == 0)) || return 1
    sleep 5 # catch crash loops: Restart=always units look 'active' only between restarts
    for u in "${SERVICES[@]}"; do
        service_is_active "$u" || { Show 1 "$u stopped again after starting"; return 1; }
        n=$(systemctl show -p NRestarts --value "$u" 2>/dev/null || echo 0)
        [[ ${n:-0} =~ ^[0-9]+$ ]] || n=0
        ((n == 0)) || { Show 1 "$u restarted $n time(s) right after starting (crash loop)"; return 1; }
    done
    http_check /ping 200 || return 1
    http_check /v1/sys/version/current 200 "${1:-}" || return 1
    http_check /v1/users/status 200 || return 1
    http_check /v2/message_bus/event_type 200 || return 1
    http_check /v2/app_management/apps 200 || return 1
    Show 0 "Gateway answers /ping and the user, message-bus, app-management and casaos routes."
}

# ---------------------------------------------------------------------------
# Backup / restore
# ---------------------------------------------------------------------------
write_phase() { printf '%s\n' "$2" >"$1/PHASE.tmp" && mv -f "$1/PHASE.tmp" "$1/PHASE"; }

write_versions() { # backup-dir : installed versions right now
    local c k
    : >"$1/versions.txt"
    for c in "${COMPONENTS[@]}"; do
        k=$(comp_field "$c" 0)
        echo "$k=$(installed_version "$k")" >>"$1/versions.txt"
    done
}

# Writes <dir>/paths.list (existing paths to save) and <dir>/new.list (files the release adds).
make_path_lists() { # backup-dir
    local d=$1 p dd skip
    : >"$d/paths.list"
    : >"$d/new.list"
    while IFS= read -r p; do
        skip=0
        for dd in "${DATA_DIRS[@]}"; do [[ $p == "$dd"/* ]] && skip=1; done
        ((skip == 1)) && continue
        if [[ -e /$p || -L /$p ]]; then echo "$p" >>"$d/paths.list"; else echo "$p" >>"$d/new.list"; fi
    done < <(cd "$WORK/stage/build/sysroot" && find . \( -type f -o -type l \) | sed 's#^\./##' | sort)
    local f
    for f in /usr/bin/casaos*; do [[ -e $f ]] && echo "${f#/}" >>"$d/paths.list"; done
    for dd in "${DATA_DIRS[@]}"; do [[ -d /$dd ]] && echo "$dd" >>"$d/paths.list"; done
    sort -u -o "$d/paths.list" "$d/paths.list"
}

snapshot_tar() { # backup-dir (paths.list must exist)
    local d=$1
    tar -C / -czpf "$d/files.tar.gz" --files-from="$d/paths.list" || return 1
    tar -tzf "$d/files.tar.gz" >/dev/null || return 1
    (cd "$d" && sha256sum files.tar.gz >files.tar.gz.sha256)
}

record_enabled() { # backup-dir
    local u
    : >"$1/enabled.txt"
    for u in "${SERVICES[@]}"; do echo "$u=$(systemctl is-enabled "$u" 2>/dev/null || true)" >>"$1/enabled.txt"; done
}

restore_backup() { # backup-dir
    local d=$1 phase p dd line u state
    phase=$(<"$d/PHASE")
    stop_services || return 1
    if [[ $phase == backup ]]; then
        Show 2 "Backup $(basename "$d") was never completed: nothing had been modified."
    else
        [[ -f $d/files.tar.gz ]] || { Show 1 "Backup archive missing in $d"; return 1; }
        (cd "$d" && sha256sum -c --status files.tar.gz.sha256) || { Show 1 "Backup archive is corrupt (checksum), refusing to restore"; return 1; }
        tar -tzf "$d/files.tar.gz" >/dev/null || { Show 1 "Backup archive unreadable"; return 1; }
        Show 2 "Restoring files from $(basename "$d")..."
        while IFS= read -r p; do [[ -n $p ]] && rm -f "/$p"; done <"$d/new.list"
        for dd in "${DATA_DIRS[@]}"; do rm -rf "/${dd:?}"; done
        tar -C / -xzpf "$d/files.tar.gz" || { Show 1 "Extraction of the backup failed; it is still intact in $d"; return 1; }
        systemctl daemon-reload
        while IFS= read -r line; do
            u=${line%%=*} state=${line#*=}
            [[ $state == enabled ]] && systemctl enable --no-ask-password "$u" >/dev/null 2>&1 || true
        done <"$d/enabled.txt"
    fi
    start_services || return 1
    health_check "$(norm "$(sed -n 's/^casaos=//p' "$d/versions.txt")")" || return 1
    return 0
}

prune_backups() {
    local ids i
    mapfile -t ids < <(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '2*' | sort)
    for ((i = 0; i < ${#ids[@]} - BACKUP_KEEP; i++)); do
        Show 2 "Pruning old backup $(basename "${ids[i]}")"
        rm -rf "${ids[i]}"
    done
}

latest_backup_id() { # newest regular backup (excludes -pre-rollback safety copies)
    [[ -d $BACKUP_ROOT ]] || return 0
    find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '2*' ! -name '*-pre-rollback' -printf '%f\n' 2>/dev/null | sort | tail -n 1
}

# ---------------------------------------------------------------------------
# Failure handling
# ---------------------------------------------------------------------------
cleanup() {
    local rc=$?
    set +e
    trap '' INT TERM
    if ((CRIT == 1 && rc != 0)); then
        CRIT=0
        echo
        Show 1 "Update failed (exit $rc). Rolling back to the backup taken before the update..."
        if restore_backup "$CUR_BACKUP"; then
            write_phase "$CUR_BACKUP" rolledback
            rm -f "$BACKUP_ROOT/.in-progress"
            Show 0 "Rolled back: CasaOS is running its previous versions again. Nothing was lost."
            echo "       Details are in $LOG_FILE. Backup kept: $CUR_BACKUP"
        else
            Show 1 "AUTOMATIC ROLLBACK FAILED. Your backup is intact at: $CUR_BACKUP"
            echo "       Fix the problem shown above, then run: sudo bash update.sh --rollback $(basename "$CUR_BACKUP")"
        fi
    fi
    [[ -n $WORK && -d $WORK ]] && rm -rf "$WORK"
    sleep 0.3 # let the log tee flush
    exit "$rc"
}

setup_logging() {
    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE" && chmod 600 "$LOG_FILE"
    # Terminal keeps colours; the log gets plain text.
    exec > >(tee >(sed -u 's/\x1b\[[0-9;]*m//g' >>"$LOG_FILE")) 2>&1
    echo "=== casaos update.sh $(date -u +%Y-%m-%dT%H:%M:%SZ) args: $* ==="
}

acquire_lock() {
    exec 9>"$LOCK_FILE"
    flock -n 9 || die "Another update/rollback is already running."
    # Leftovers of a run that was killed (SIGKILL cannot clean up after itself).
    find /var/tmp -maxdepth 1 -name 'casaos-update.*' -exec rm -rf {} + 2>/dev/null || true
}

confirm() { # prompt
    ((YES == 1)) && return 0
    local ans=""
    if [[ -r /dev/tty ]] && { : </dev/tty; } 2>/dev/null; then
        read -r -p "$1 [y/N] " ans </dev/tty || ans=""
    else
        die "No terminal to ask for confirmation; re-run with --yes."
    fi
    if [[ $ans != [yY] && $ans != [yY][eE][sS] ]]; then
        Show 3 "Cancelled; nothing was changed."
        exit 0
    fi
}

# ---------------------------------------------------------------------------
# Modes
# ---------------------------------------------------------------------------
print_table() { # sets NEED_UPDATE=1/0, REFUSE_DOWNGRADE=1/0
    local c k tgt inst act
    NEED_UPDATE=0 REFUSE_DOWNGRADE=0
    printf '  %-16s %-14s %-14s %s\n' COMPONENT INSTALLED TARGET ACTION
    for c in "${COMPONENTS[@]}"; do
        k=$(comp_field "$c" 0) tgt=$(comp_field "$c" 2)
        inst=$(installed_version "$k")
        if [[ -z $inst ]]; then
            act="install/update"
            NEED_UPDATE=1
            if [[ $k == ui || $k == appstore ]]; then inst="(unknown)"; else inst="(none)"; fi
        elif [[ $inst == "$(norm "$tgt")" ]]; then
            act="up to date"
        elif ver_gt "$inst" "$tgt"; then
            act="NEWER than target - refusing"
            REFUSE_DOWNGRADE=1
        else
            act="update"
            NEED_UPDATE=1
        fi
        [[ $inst == \(* ]] || inst="v$inst"
        printf '  %-16s %-14s %-14s %s\n' "$k" "$inst" "$tgt" "$act"
    done
}

cmd_check() {
    require_installed
    Show 2 "Release set (amd64), installed vs target:"
    print_table
    echo
    if [[ -f $BACKUP_ROOT/.in-progress ]]; then
        Show 3 "A previous update was interrupted (backup $(<"$BACKUP_ROOT/.in-progress")). Run: sudo bash update.sh --rollback"
    fi
    local c asset url code
    if [[ -n $LOCAL_ASSETS ]]; then
        Show 2 "Assets come from local directory $LOCAL_ASSETS"
    else
        for c in "${COMPONENTS[@]}"; do
            asset=$(comp_field "$c" 3)
            url=$BASE_URL/$(comp_field "$c" 1)/releases/download/$(comp_field "$c" 2)/$asset
            code=$(curl -sIL -o /dev/null -m 15 -w '%{http_code}' "$url" 2>/dev/null) || code=000
            if [[ $code == 200 ]]; then Show 0 "published: $asset"; else Show 3 "NOT available (HTTP $code): $url"; fi
        done
    fi
    echo
    if appstore_needs_switch; then
        Show 2 "App store: an update would replace $APPSTORE_OLD / $APPSTORE_INTERIM with $APPSTORE_NEW in $APPSTORE_CONF (other entries kept)."
    else
        Show 2 "App store: $APPSTORE_CONF has no $APPSTORE_OLD / $APPSTORE_INTERIM entry (left as is)."
    fi
    if ((REFUSE_DOWNGRADE == 1)); then
        Show 3 "Would refuse: an installed component is newer than this release set."
    elif ((NEED_UPDATE == 0)); then
        Show 0 "Everything is already at the target versions: an update would do nothing."
    else
        Show 2 "An update would: download + verify all assets; back up to $BACKUP_ROOT/<timestamp>;"
        Show 2 "stop the 7 CasaOS services; apply the tarballs (migration scripts, files, setup scripts);"
        Show 2 "start and health-check them; roll back automatically on any failure."
        Show 2 "Docker, containers, apps and /DATA are not touched. Everyone must log in again afterwards."
    fi
    Show 2 "(--check changed nothing.)"
}

cmd_list_backups() {
    local d id phase cv
    [[ -d $BACKUP_ROOT ]] || { echo "No backups ($BACKUP_ROOT does not exist)."; return 0; }
    printf '  %-28s %-12s %-12s %s\n' ID PHASE "CASAOS(was)" SIZE
    while IFS= read -r d; do
        id=$(basename "$d")
        phase=$(cat "$d/PHASE" 2>/dev/null) || phase=unknown
        cv=$(sed -n 's/^casaos=//p' "$d/versions.txt" 2>/dev/null) || cv=""
        printf '  %-28s %-12s %-12s %s\n' "$id" "$phase" "${cv:-?}" "$(du -sh "$d" | awk '{print $1}')"
    done < <(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '2*' | sort)
    [[ -f $BACKUP_ROOT/.in-progress ]] && Show 3 "Interrupted update marker present: $(<"$BACKUP_ROOT/.in-progress")"
    return 0
}

cmd_rollback() {
    local id=${ROLLBACK_ID:-} d phase
    [[ -n $id ]] || id=$(latest_backup_id)
    [[ -n $id ]] || die "No backups found in $BACKUP_ROOT."
    d=$BACKUP_ROOT/$id
    [[ $id != */* && -d $d && -f $d/PHASE ]] || die "Backup '$id' not found (see --list-backups)."
    phase=$(<"$d/PHASE")
    Show 2 "Rolling back to backup $id (state: $phase; taken before the update; versions: $(tr '\n' ' ' <"$d/versions.txt" 2>/dev/null))"
    Show 3 "Changes made since this backup (users, settings, apps installed through CasaOS) are reverted. Docker containers are not touched."
    confirm "Restore this backup now?"
    CUR_BACKUP=$d
    CRIT=0
    if [[ $phase == "done" || $phase == rolledback ]]; then
        # Safety copy of the current state so a rollback can itself be undone.
        local safe
        safe=$BACKUP_ROOT/$(date -u +%Y%m%dT%H%M%SZ)-pre-rollback
        mkdir -p "$safe"
        write_phase "$safe" backup
        stop_services || die "Could not stop services."
        cp "$d/enabled.txt" "$d/paths.list" "$d/new.list" "$safe/"
        # Also save files the update added, so undoing the rollback restores them.
        while IFS= read -r p; do [[ -e /$p || -L /$p ]] && echo "$p" >>"$safe/paths.list"; done <"$d/new.list"
        sort -u -o "$safe/paths.list" "$safe/paths.list"
        : >"$safe/new.list"
        write_versions "$safe"
        snapshot_tar "$safe" || die "Could not create the safety backup $safe; nothing was changed."
        write_phase "$safe" "done"
        Show 0 "Safety copy of the current state saved as $(basename "$safe") (rollback to it to undo)."
    fi
    echo "$id" >"$BACKUP_ROOT/.in-progress"
    restore_backup "$d" || die "Rollback failed. Backup is intact in $d."
    write_phase "$d" rolledback
    rm -f "$BACKUP_ROOT/.in-progress"
    Show 0 "Rollback complete. Installed versions:"
    local c k
    for c in "${COMPONENTS[@]}"; do k=$(comp_field "$c" 0); echo "       $k: $(installed_version "$k" | sed 's/^$/(unknown)/')"; done
    echo "       Log in again and hard-refresh the browser (Ctrl+Shift+R)."
}

# run_logged <label> <cmd...>: output goes to the log only; shown on the terminal if the command fails.
run_logged() {
    local label=$1 out=$WORK/step.out rc=0
    shift
    "$@" >"$out" 2>&1 || rc=$?
    { echo "--- $label (exit $rc)"; cat "$out"; } >>"$LOG_FILE" 2>/dev/null || true
    if ((rc != 0)); then
        Show 1 "$label failed (exit $rc). Last output:"
        tail -n 25 "$out" | sed 's/^/       | /'
        return 1
    fi
}

run_migrations() {
    # The shipped migration scripts probe ipconfig.io/ifconfig.io for the user's country and may download
    # migration tools from IceWhale. Shim curl/wget so they run offline: a migration that is actually
    # needed (installs older than 0.4.x) fails here and triggers the rollback instead of phoning out.
    local shim=$WORK/nonet s
    mkdir -p "$shim"
    printf '#!/bin/sh\nexit 7\n' >"$shim/curl"
    cp "$shim/curl" "$shim/wget"
    chmod +x "$shim/curl" "$shim/wget"
    for s in "$WORK"/stage/build/scripts/migration/script.d/*.sh; do
        Show 2 "Running migration $(basename "$s")..."
        PATH="$shim:$PATH" run_logged "migration $(basename "$s")" bash "$s" || return 1
    done
}

apply_release() {
    local sysroot=$WORK/stage/build/sysroot s
    run_migrations || return 1

    Show 2 "Installing CasaOS files..."
    # Installer parity: manifest of installed files (used by the official uninstaller).
    touch "$sysroot/var/lib/casaos/manifest"
    (cd "$sysroot" && find . -type f -printf '%P\n' | sort >"$sysroot/var/lib/casaos/manifest")
    # Keep a user-edited /etc/casaos/env (the tarball only ships a placeholder).
    [[ -f /etc/casaos/env ]] && rm -f "$sysroot/etc/casaos/env"
    # The UI is a static tree owned by the UI tarball: replace it instead of mixing in stale old bundles.
    rm -rf /var/lib/casaos/www
    cp -Rf "$sysroot"/* / || { Show 1 "Copying files failed"; return 1; }

    for s in "$WORK"/stage/build/scripts/setup/script.d/*.sh; do
        Show 2 "Running setup $(basename "$s")..."
        run_logged "setup $(basename "$s")" bash "$s" || return 1
    done
    [[ -f /etc/casaos/start.d/register-ui-events.sh ]] && chmod +x /etc/casaos/start.d/register-ui-events.sh
    switch_appstore

    {
        echo "# written by update.sh; UI and AppStore have no version of their own on disk"
        echo "ui=$(comp_target ui)"
        echo "appstore=$(comp_target appstore)"
        echo "updated=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } >"$STATE_FILE"
}

cmd_update() {
    local ts before after
    require_installed
    Show 2 "Checking installed versions..."
    print_table
    if ((REFUSE_DOWNGRADE == 1)); then die "An installed component is newer than this release set; refusing to downgrade."; fi
    if ((NEED_UPDATE == 0 && FORCE == 0)); then
        Show 0 "CasaOS is already up to date. Nothing to do. (Use --force to re-apply anyway.)"
        return 0
    fi
    if [[ -f $BACKUP_ROOT/.in-progress ]]; then
        die "A previous update was interrupted (backup $(<"$BACKUP_ROOT/.in-progress")). Run 'sudo bash update.sh --rollback' first."
    fi
    preflight_update

    WORK=$(mktemp -d /var/tmp/casaos-update.XXXXXX)
    fetch_assets
    stage_assets
    confirm "Update CasaOS now? Services will be stopped for a few minutes."

    before=$(docker_ids)
    ts=$(date -u +%Y%m%dT%H%M%SZ)
    CUR_BACKUP=$BACKUP_ROOT/$ts
    mkdir -p "$CUR_BACKUP"
    chmod 700 "$CUR_BACKUP"
    write_phase "$CUR_BACKUP" backup
    echo "$ts" >"$BACKUP_ROOT/.in-progress"
    CRIT=1 # from here on any failure rolls back

    write_versions "$CUR_BACKUP"
    record_enabled "$CUR_BACKUP"
    make_path_lists "$CUR_BACKUP"
    stop_services || die "Could not stop all services."
    Show 2 "Backing up to $CUR_BACKUP (services are stopped, so SQLite files are consistent)..."
    snapshot_tar "$CUR_BACKUP" || die "Backup failed."
    write_phase "$CUR_BACKUP" applying
    Show 0 "Backup complete ($(du -sh "$CUR_BACKUP" | awk '{print $1}'))."

    apply_release || die "Applying the release failed."
    start_services || die "Services failed to start."
    health_check "$(norm "$(comp_target casaos)")" || die "Health checks failed."

    after=$(docker_ids)
    if [[ $before == "$after" ]]; then
        Show 0 "Docker containers unchanged ($(echo -n "$after" | grep -c . || true) running)."
    else
        Show 3 "The set of running containers differs from before the update; check 'docker ps'."
    fi

    CRIT=0
    write_phase "$CUR_BACKUP" "done"
    rm -f "$BACKUP_ROOT/.in-progress"
    prune_backups

    echo
    Show 0 "CasaOS update complete. Installed versions:"
    local c k
    for c in "${COMPONENTS[@]}"; do k=$(comp_field "$c" 0); echo "       $k: $(installed_version "$k" | sed 's/^$/(unknown)/')"; done
    echo
    if appstore_needs_switch; then Show 3 "App store: $APPSTORE_CONF still lists an old store URL (not switched)."
    elif grep -Eiq "$(appstore_line_re "$APPSTORE_NEW")" "$APPSTORE_CONF" 2>/dev/null; then Show 2 "App store source: $APPSTORE_NEW"; fi
    Show 3 "Everyone must log in again: the user-service signing key is regenerated on restart, so old sessions are invalid."
    Show 3 "Hard-refresh the browser (Ctrl+Shift+R) so it loads the new UI."
    Show 2 "Backup: $CUR_BACKUP   Undo with: sudo bash update.sh --rollback $ts"
}

usage() {
    cat <<'EOF'
Usage: sudo bash update.sh [options]
  (no option)         update CasaOS to the pinned release set
  --check             show installed vs target versions and what would happen; changes nothing
  --rollback [ID]     restore the latest (or the named) backup
  --list-backups      list backups in /var/backups/casaos
  --yes, -y           do not ask for confirmation
  --force             re-apply even if already up to date
  -h, --help          this help
Environment: CASAOS_LOCAL_ASSETS=/dir (use local tarballs + .sha256 instead of downloading),
             CASAOS_RELEASE_BASE_URL=https://github.com/<user> (default craigmoyle)
EOF
}

main() {
    trap '' HUP PIPE # an SSH drop must not kill a half-applied update
    while (($#)); do
        case $1 in
        --check) MODE=check ;;
        --list-backups) MODE=list ;;
        --rollback)
            MODE=rollback
            if (($# > 1)) && [[ $2 != -* ]]; then ROLLBACK_ID=$2; shift; fi
            ;;
        --yes | -y) YES=1 ;;
        --force) FORCE=1 ;;
        -h | --help) usage; exit 0 ;;
        *) usage; die "Unknown option: $1" 2 ;;
        esac
        shift
    done
    preflight_common
    if [[ $MODE != check ]] && ((EUID != 0)); then die "Run as root (sudo bash update.sh ...)."; fi
    if ((EUID == 0)); then setup_logging "$@"; fi
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    case $MODE in
    check) cmd_check ;;
    list) cmd_list_backups ;;
    rollback) acquire_lock; cmd_rollback ;;
    update) acquire_lock; cmd_update ;;
    esac
}

# CASAOS_UPDATE_SOURCE_ONLY lets release/test/unit.sh source the functions without running anything.
if [[ -z ${CASAOS_UPDATE_SOURCE_ONLY:-} ]]; then
    main "$@"
fi
