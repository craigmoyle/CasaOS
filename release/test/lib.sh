#!/usr/bin/env bash
# Tiny test helpers shared by release/test/*.sh. Source it; do not run it.
PASSES=0 FAILS=0
pass() { PASSES=$((PASSES + 1)); echo "PASS $1"; }
fail() { FAILS=$((FAILS + 1)); echo "FAIL $1${2:+ :: $2}"; }
# ok <name> <cmd...>: PASS when the command exits 0.
ok() { local n=$1; shift; if "$@" >/dev/null 2>&1; then pass "$n"; else fail "$n" "$*"; fi; }
# no <name> <cmd...>: PASS when the command exits non-zero.
no() { local n=$1; shift; if "$@" >/dev/null 2>&1; then fail "$n" "unexpectedly succeeded: $*"; else pass "$n"; fi; }
# eq <name> <got> <want>
eq() { if [[ $2 == "$3" ]]; then pass "$1"; else fail "$1" "got '$2' want '$3'"; fi; }
# has <name> <haystack> <needle>
has() { if [[ $2 == *"$3"* ]]; then pass "$1"; else fail "$1" "missing '$3'"; fi; }
summary() { echo "--- $PASSES passed, $FAILS failed"; ((FAILS == 0)); }
