# Tests for deploy/ha/role-guard.sh (stubs only; the guard must never run outside the harness).
GUARD="$REPO_ROOT/deploy/ha/role-guard.sh"
_G_LOCAL_FIRST='[{".id":"*1","address":"172.16.17.17","service":"ppp"},{".id":"*2","address":"169.58.174.21","service":"ppp"}]'
_G_VPS_FIRST='[{".id":"*1","address":"169.58.174.21","service":"ppp"},{".id":"*2","address":"172.16.17.17","service":"ppp"}]'

_guard_env() { # site marker mt(local|vps|down) [desired_role]
  export HA_DIR="$TMP/ha"; mkdir -p "$HA_DIR"
  cat > "$TMP/ha.env" <<EOT
HA_SITE=$1
HA_DIR=$HA_DIR
COMPOSE_DIR=$TMP/compose
DB_CONTAINER=golden-db
RADIUS_CONTAINER=golden-radius
MT_URL=https://10.0.0.1
MT_USER=ha
MT_PASS=secret
MT_PINNED_KEY=abc123
EOT
  export HA_ENV="$TMP/ha.env"
  [ -n "$2" ] && echo "$2" > "$HA_DIR/role"
  case "$3" in
    local) echo "$_G_LOCAL_FIRST" > "$TMP/stub.curl.out" ;;
    vps)   echo "$_G_VPS_FIRST" > "$TMP/stub.curl.out" ;;
    down)  echo 28 > "$TMP/stub.curl.rc" ;;
  esac
  # docker stub: every `exec -i` SQL read (desired_role) answers this.
  echo "${4:-NULL}" > "$TMP/stub.docker.out"
  use_stubs
}
_guard_run() { bash "$GUARD" "$@" >"$TMP/guard.out" 2>&1; }
_calls() { cat "$TMP/calls.log" 2>/dev/null || true; }
_sql() { cat "$TMP/docker.stdin" 2>/dev/null || true; }

test_guard_local_primary_keeps_primary() {
  _guard_env local primary local
  _guard_run
  c="$(_calls)"
  assert_contains "$c" "compose --project-directory $TMP/compose --profile jobs up -d"
  assert_contains "$c" "up -d --no-deps app web queue scheduler nms freeradius golden-jobs"
  assert_contains "$(_sql)" "role"
  assert_eq "$(cat "$HA_DIR/role")" primary
}
test_guard_local_primary_sets_read_only_off() {
  _guard_env local primary local
  _guard_run
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=OFF"
}
test_guard_local_standby_with_desired_primary_promotes() {
  _guard_env local standby local primary
  _guard_run
  assert_contains "$(_calls)" "up -d"
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(cat "$TMP/docker.stdin.all")" "desired_role=NULL"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=OFF"
}
test_guard_local_fenced_with_desired_primary_promotes() {
  _guard_env local fenced local primary
  _guard_run
  assert_contains "$(_calls)" "up -d"
  assert_eq "$(cat "$HA_DIR/role")" primary
}
test_guard_local_standby_without_desired_stays_and_alerts() {
  _guard_env local standby local NULL
  _guard_run
  assert_not_contains "$(_calls)" "up -d"
  assert_eq "$(cat "$HA_DIR/role")" standby
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "MikroTik lists Local first but no fail-back was requested"
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" crit
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
}
test_guard_local_primary_with_vps_first_fences() {
  _guard_env local primary vps
  _guard_run
  c="$(_calls)"
  assert_contains "$c" "--profile jobs stop app web queue scheduler nms freeradius golden-jobs"
  assert_not_contains "$c" "up -d"
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" crit
}
test_guard_local_fenced_resyncing_standby_stay_stopped_with_vps_first() {
  for r in fenced resyncing standby; do
    rm -rf "$TMP/ha" "$TMP/calls.log" "$TMP/docker.stdin.all" "$TMP/docker.count" "$TMP/stub.curl.rc"
    _guard_env local "$r" vps
    _guard_run
    assert_not_contains "$(_calls)" "up -d"
    assert_eq "$(cat "$HA_DIR/role")" "$r"
    assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
  done
}
test_guard_resyncing_takes_no_service_action() {
  _guard_env local resyncing local primary
  _guard_run
  c="$(_calls)"
  assert_not_contains "$c" "up -d"
  assert_not_contains "$c" " stop "
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
}
test_guard_local_unknown_marker_never_starts() {
  _guard_env local "" local primary
  _guard_run
  assert_not_contains "$(_calls)" "up -d"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
}
test_guard_unreachable_never_promotes() {
  _guard_env local fenced down primary
  _guard_run
  assert_not_contains "$(_calls)" "up -d"
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
}
test_guard_unreachable_enforces_primary() {
  _guard_env local primary down
  _guard_run
  assert_contains "$(_calls)" "up -d"
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=OFF"
}
test_guard_fenced_does_not_start_stack() {
  # Host/docker restart on a fenced Local: MikroTik says Local first, marker fenced, no desired_role.
  _guard_env local fenced local NULL
  _guard_run
  assert_not_contains "$(_calls)" "up -d"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
}
test_guard_vps_secondary_sets_buffered() {
  _guard_env vps secondary local
  _guard_run
  c="$(_calls)"
  assert_contains "$c" "--profile jobs stop app web queue scheduler nms golden-jobs"
  assert_contains "$c" "radmin -e set module status golden_buffered alive"
  assert_not_contains "$c" "up -d"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
  assert_not_contains "$(cat "$TMP/curl.args" 2>/dev/null)" rest/radius
}
test_guard_vps_primary_sets_direct() {
  _guard_env vps primary vps
  _guard_run
  c="$(_calls)"
  assert_contains "$c" "--profile jobs up -d --no-deps app web queue scheduler nms golden-jobs"
  assert_contains "$c" "radmin -e set module status golden_buffered fail"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=OFF"
}
test_guard_vps_unknown_marker_is_secondary() {
  _guard_env vps "" vps
  _guard_run
  assert_contains "$(_calls)" "golden_buffered alive"
  assert_not_contains "$(_calls)" "up -d"
}
test_guard_vps_never_touches_shared_freeradius() {
  for r in primary secondary ""; do
    rm -f "$TMP/calls.log" "$TMP/docker.count" "$TMP/stub.curl.rc"
    _guard_env vps "$r" down
    _guard_run
    assert_not_contains "$(grep -E 'compose' "$TMP/calls.log")" freeradius
  done
}
test_guard_writes_node_state() {
  _guard_env vps secondary local
  _guard_run
  assert_contains "$(cat "$TMP/docker.stdin.all")" "golden_ha.node_state"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "updated_at"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "sql_log_bin=0"
}
test_guard_dry_run_changes_nothing() {
  _guard_env local primary vps
  _guard_run --dry-run
  assert_not_contains "$(_calls)" " stop "
  assert_not_contains "$(_calls)" "up -d"
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(cat "$TMP/guard.out")" "DRY"
}
test_guard_holds_lock() {
  _guard_env local primary local
  exec 8>"$HA_DIR/role-guard.lock"; flock -n 8
  rc=0; _guard_run || rc=$?
  exec 8>&-
  assert_eq "$rc" 0
  [ ! -e "$TMP/calls.log" ]
}
test_guard_alert_deduped_per_state() {
  _guard_env local standby local NULL
  _guard_run; _guard_run
  assert_eq "$(grep -c "no fail-back" "$HA_DIR/ha-alerts.log")" 1
  # condition ends (MikroTik lists the VPS first), then returns: alerts again
  echo "$_G_VPS_FIRST" > "$TMP/stub.curl.out"; _guard_run
  echo "$_G_LOCAL_FIRST" > "$TMP/stub.curl.out"; _guard_run
  assert_eq "$(grep -c "no fail-back" "$HA_DIR/ha-alerts.log")" 2
}
test_guard_desired_role_read_failure_does_not_alert() {
  _guard_env local standby local NULL
  echo 1 > "$TMP/stub.docker.rc.1"
  _guard_run
  assert_not_contains "$(cat "$HA_DIR/ha-alerts.log" 2>/dev/null)" "no fail-back"
  assert_contains "$(cat "$TMP/guard.out")" "desired_role read failed"
  assert_not_contains "$(_calls)" "up -d"
}
test_guard_read_only_failure_alerts_and_continues() {
  _guard_env vps secondary local
  echo 1 > "$TMP/stub.docker.rc.2"   # call 1 compose stop, call 2 SET GLOBAL read_only=ON
  _guard_run
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "read_only=ON failed"
  assert_contains "$(_calls)" "golden_buffered alive"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "golden_ha.node_state"
}
test_guard_unit_has_start_timeout() {
  grep -q '^TimeoutStartSec=120' "$REPO_ROOT/deploy/ha/systemd/golden-role-guard.service"
}
