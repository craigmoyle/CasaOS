#!/usr/bin/env bash
# Offline unit tests for update.sh: no root, no systemd, no network. Needs bash >= 4.4 and python3 (or jq).
#   docker run --rm -v "$PWD:/r" -w /r python:3-slim bash release/test/unit.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# shellcheck source=release/test/lib.sh
source release/test/lib.sh
# shellcheck source=update.sh
CASAOS_UPDATE_SOURCE_ONLY=1 source ./update.sh
set +e
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# --- version helpers
eq "norm strips v" "$(norm v0.4.18)" 0.4.18
eq "norm strips CR/space" "$(norm $' v1.3.3\r')" 1.3.3
ok "ver_gt 0.4.19 > 0.4.18" ver_gt v0.4.19 v0.4.18
ok "ver_gt 1.3.3 > 0.4.26" ver_gt 1.3.3 0.4.26
ok "ver_gt 0.4.18 > 0.4.4" ver_gt 0.4.18 0.4.4
no "ver_gt equal is false" ver_gt v0.4.18 0.4.18
no "ver_gt smaller is false" ver_gt 0.4.8 v0.4.18

# --- manifest in sync with the table embedded in update.sh
if command -v python3 >/dev/null; then
    want=$(python3 - <<'PY'
import json
d = json.load(open("release/release-set.json"))
for c in d["components"]:
    print("|".join([c["key"], c["repo"], c["tag"], c["asset"]]))
PY
)
    got=$(printf '%s\n' "${COMPONENTS[@]}")
    eq "release-set.json components == update.sh COMPONENTS" "$got" "$want"
    svc=$(python3 -c 'import json;print("\n".join(json.load(open("release/release-set.json"))["serviceStartOrder"]))')
    eq "release-set.json serviceStartOrder == update.sh SERVICES" "$(printf '%s\n' "${SERVICES[@]}")" "$svc"
    eq "release-set.json baseUrl == default release URL" "$(python3 -c 'import json;print(json.load(open("release/release-set.json"))["baseUrl"])')" "https://github.com/craigmoyle"
else
    fail "python3 needed for manifest check"
fi
# no hashes pinned in the manifest
no "manifest has no pinned sha256" grep -Eq '[0-9a-f]{64}' release/release-set.json
# every asset name embeds its own tag and the amd64/all convention
for c in "${COMPONENTS[@]}"; do
    k=$(comp_field "$c" 0) tag=$(comp_field "$c" 2) asset=$(comp_field "$c" 3)
    has "asset of $k contains its tag" "$asset" "-$tag.tar.gz"
    if [[ $asset == linux-amd64-* || $asset == linux-all-* ]]; then pass "asset of $k arch prefix"; else fail "asset of $k arch prefix" "$asset"; fi
done
eq "comp_target casaos" "$(comp_target casaos)" v0.4.28
eq "comp_target app-management" "$(comp_target app-management)" v1.3.10
eq "comp_target ui" "$(comp_target ui)" v0.4.32

eq "comp_target user-service" "$(comp_target user-service)" v0.4.19
eq "comp_target local-storage" "$(comp_target local-storage)" v0.4.20

# --- sha256 verification
printf 'hello\n' >"$T/a.tar.gz"
h=$(sha256sum "$T/a.tar.gz" | awk '{print $1}')
echo "$h  a.tar.gz" >"$T/a.tar.gz.sha256"
ok "verify_sha256 accepts a good file" verify_sha256 "$T/a.tar.gz"
echo "${h^^}  a.tar.gz" >"$T/a.tar.gz.sha256"
ok "verify_sha256 accepts upper-case hex" verify_sha256 "$T/a.tar.gz"
echo "${h:0:63}0  a.tar.gz" >"$T/a.tar.gz.sha256"
no "verify_sha256 rejects a wrong hash" verify_sha256 "$T/a.tar.gz"
echo "garbage" >"$T/a.tar.gz.sha256"
no "verify_sha256 rejects a malformed checksum file" verify_sha256 "$T/a.tar.gz"
: >"$T/a.tar.gz.sha256"
no "verify_sha256 rejects an empty checksum file" verify_sha256 "$T/a.tar.gz"
no "verify_sha256 rejects a missing checksum file" verify_sha256 "$T/none.tar.gz"

# --- state file
# STATE_FILE is readonly in update.sh; exercise state_get through a subshell using a patched copy
sed "s#^readonly STATE_FILE=.*#STATE_FILE=$T/state#" update.sh >"$T/u.sh"
printf 'ui=v0.4.26\nappstore=v0.4.5\n' >"$T/state"
out=$(CASAOS_UPDATE_SOURCE_ONLY=1 bash -c "source $T/u.sh; state_get ui; state_get appstore; state_get nothing")
eq "state_get reads keys" "$out" $'v0.4.26\nv0.4.5'

# --- app store switch (APPSTORE_CONF is readonly in update.sh: run a patched copy against a temp conf)
sed "s#^readonly APPSTORE_CONF=.*#APPSTORE_CONF=$T/am.conf#; s#^Show() {#Show() { :; }; Show_() {#" update.sh >"$T/s.sh"
NEW=https://craigmoyle.github.io/MyCasa-AppStore/store/main.zip
INTERIM=https://craigmoyle.github.io/CasaOS-AppStore/store/main.zip
sw() { CASAOS_UPDATE_SOURCE_ONLY=1 bash -c "source $T/s.sh; switch_appstore"; }
printf '[server]\nappstore = https://casaos.app/store/main.zip\nappstore = https://example.org/mine.zip' >"$T/am.conf" # no trailing newline, like the installer's
sw
eq "store switch: replaces the casaos.app entry, keeps the user's, keeps missing final newline" "$(cat "$T/am.conf"; echo .)" $'[server]\nappstore = '"$NEW"$'\nappstore = https://example.org/mine.zip.'
cp "$T/am.conf" "$T/before"; sw
eq "store switch: idempotent" "$(cat "$T/am.conf")" "$(cat "$T/before")"
printf '[server]\nAppStore=https://casaos.app/store/main.zip  \nappstore = %s\n' "$NEW" >"$T/am.conf"; sw
eq "store switch: no duplicate when the new URL is already listed (also odd spacing/case)" "$(cat "$T/am.conf")" $'[server]\nappstore = '"$NEW"
printf '[server]\nappstore = https://casaos.app/store/main.zip.evil\n#appstore = https://casaos.app/store/main.zip\n' >"$T/am.conf"; cp "$T/am.conf" "$T/before"; sw
eq "store switch: leaves lookalike and commented lines alone" "$(cat "$T/am.conf")" "$(cat "$T/before")"
printf '[server]\nappstore = %s\nappstore = https://example.org/mine.zip\n' "$INTERIM" >"$T/am.conf"; sw
eq "store switch: migrates the interim CasaOS-AppStore Pages URL, keeps the user's entry" "$(cat "$T/am.conf")" $'[server]\nappstore = '"$NEW"$'\nappstore = https://example.org/mine.zip'
cp "$T/am.conf" "$T/before"; sw
eq "store switch: interim migration is idempotent" "$(cat "$T/am.conf")" "$(cat "$T/before")"
printf '[server]\nappstore = %s\nappstore = %s\n' "$INTERIM" "$NEW" >"$T/am.conf"; sw
eq "store switch: interim line dropped when the new URL is already listed" "$(cat "$T/am.conf")" $'[server]\nappstore = '"$NEW"
printf '[server]\nappstore = https://casaos.app/store/main.zip\nappstore = %s\n' "$INTERIM" >"$T/am.conf"; sw
eq "store switch: casaos.app + interim together give exactly one new line" "$(cat "$T/am.conf")" $'[server]\nappstore = '"$NEW"
printf '[server]\nAppStore=%s  \nappstore = %s.evil\n' "$INTERIM" "$INTERIM" >"$T/am.conf"; sw
eq "store switch: interim with odd spacing/case migrates, lookalike stays" "$(cat "$T/am.conf")" $'[server]\nappstore = '"$NEW"$'\nappstore = '"$INTERIM"'.evil'
printf '[app]\nLogPath = /x\n' >"$T/am.conf"; cp "$T/am.conf" "$T/before"; sw
eq "store switch: no appstore line -> file untouched" "$(cat "$T/am.conf")" "$(cat "$T/before")"
rm -f "$T/am.conf"; ok "store switch: missing file is fine" sw

# --- CLI behaviour that needs no privileges
out=$(bash ./update.sh --help 2>&1); rc=$?
eq "--help exits 0" "$rc" 0
has "--help documents --rollback" "$out" "--rollback"
out=$(bash ./update.sh --bogus 2>&1); rc=$?
eq "unknown flag exits 2" "$rc" 2
out=$(uname() { if [[ ${1:-} == -m ]]; then echo aarch64; else echo Linux; fi; }; preflight_common 2>&1); rc=$?
eq "non-amd64 is refused (exit 1)" "$rc" 1
has "non-amd64 message" "$out" "amd64 (x86_64) only"
if ((EUID != 0)); then
    out=$(bash ./update.sh --yes 2>&1); rc=$?
    eq "update without root is refused" "$rc" 1
    has "update without root says so" "$out" "Run as root"
fi
# update.sh must not mention endpoints we promised not to call
no "no IceWhale/casaos.io endpoints are fetched" grep -Eq 'curl[^#]*(casaos\.io|icewhale\.(org|io))' update.sh
no "no 'curl | bash' of other scripts" grep -Eq '\|[[:space:]]*(sudo[[:space:]]+)?(ba)?sh' update.sh

summary
