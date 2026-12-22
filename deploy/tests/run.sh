#!/usr/bin/env bash
# Test harness for deploy/. Sources deploy/tests/t_*.sh and runs every
# function named test_*, each in its own subshell with a fresh temp dir.
# Usage: bash deploy/tests/run.sh [name-filter]
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TESTS_DIR/../.." && pwd)"
export REPO_ROOT TESTS_DIR
# Nothing from the calling shell may point a test at a real node: drop every HA_* variable (HA_DIR, HA_ENV,
# HA_ENV_FILE, ...) and the other ha.env keys before any test file is sourced. Each test then gets
# HA_TESTING=1 (lib/ha.sh refuses an env file or HA_DIR outside its temp dir) and HA_ENV under its temp dir.
for _v in $(compgen -v | grep -E '^(HA_|MT_|PEER_DB_|COMPOSE_(DIR|FILE|PROJECT_NAME)$|DB_CONTAINER$|RADIUS_CONTAINER$|REPL_GOLDEN_|RESYNC_GOLDEN_)'); do
  unset "$_v"
done
unset _v

assert_eq()       { [ "$1" = "$2" ] || { echo "    assert_eq failed: expected [$2] got [$1] ${3:-}"; return 1; }; }
assert_contains() { case "$1" in *"$2"*) ;; *) echo "    assert_contains failed: [$2] not in output ${3:-}"; return 1;; esac; }
assert_not_contains() { case "$1" in *"$2"*) echo "    assert_not_contains failed: [$2] found ${3:-}"; return 1;; *) ;; esac; }
assert_fails()    { if ( "$@" ) >/dev/null 2>&1; then echo "    assert_fails failed: command succeeded: $*"; return 1; fi; }
assert_file()     { [ -e "$1" ] || { echo "    assert_file failed: $1 missing"; return 1; }; }
# Opt-in: a test calls use_stubs to put deploy/tests/stubs (docker, curl, ssh) first in PATH.
use_stubs()       { export PATH="$TESTS_DIR/stubs:$PATH"; }
export -f assert_eq assert_contains assert_not_contains assert_fails assert_file use_stubs

for f in "$TESTS_DIR"/t_*.sh; do [ -e "$f" ] && source "$f"; done

filter="${1:-}"; pass=0; fail=0; failed=()
for t in $(declare -F | awk '{print $3}' | grep '^test_' | sort); do
  [ -n "$filter" ] && [[ "$t" != *"$filter"* ]] && continue
  tmp="$(mktemp -d)"
  # errexit is ignored inside an `if (...)` condition, so run the subshell as a
  # plain command and inspect $? afterwards: every failing assertion must count.
  ( cd "$tmp"; export TMP="$tmp" HA_INSTALL_ROOT="$tmp/root" HA_TESTING=1 HA_ENV="$tmp/ha.env"; set -e; "$t" </dev/null ) >"$tmp/out" 2>&1; rc=$?
  if [ "$rc" -eq 0 ]; then
    pass=$((pass+1)); echo "PASS $t"
  else
    fail=$((fail+1)); failed+=("$t"); echo "FAIL $t"; sed 's/^/    /' "$tmp/out" | tail -15
  fi
  rm -rf "$tmp"
done
echo "---"; echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
