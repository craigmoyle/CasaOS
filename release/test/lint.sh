#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2015,SC2034,SC2164,SC2001,SC2086
# Lint: syntax, static analysis and JSON validity. Uses a local shellcheck or the koalaman image.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# shellcheck source=release/test/lib.sh
source release/test/lib.sh
files=(update.sh backup.sh release/test/lib.sh release/test/unit.sh release/test/backup.sh release/test/lint.sh release/test/vm-checks.sh release/test/e2e-orbstack.sh)
for f in "${files[@]}"; do ok "bash -n $f" bash -n "$f"; done
if command -v shellcheck >/dev/null; then
    sc() { shellcheck -x "$@"; }
else
    sc() { docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x "$@"; }
fi
for f in "${files[@]}"; do ok "shellcheck $f" sc "$f"; done
ok "release-set.json is valid JSON" python3 -c 'import json;json.load(open("release/release-set.json"))'
summary
