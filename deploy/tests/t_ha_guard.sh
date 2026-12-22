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
HA_ADMIN_PASSWORD=adminpw
EOT
  _ha_compose_fixture
  export HA_ENV="$TMP/ha.env"
  [ -n "$2" ] && echo "$2" > "$HA_DIR/role"
  # systemctl/systemd-run stubs: the resync hook must never reach the real systemd from a test.
  mkdir -p "$TMP/bin"
  cat > "$TMP/bin/systemctl" <<EOT
#!/usr/bin/env bash
echo "systemctl \$*" >> "$TMP/order.log"
if [ -f "$TMP/resync.active" ]; then echo active; exit 0; fi
echo inactive; exit 3
EOT
  cat > "$TMP/bin/systemd-run" <<EOT
#!/usr/bin/env bash
echo "systemd-run \$*" >> "$TMP/launch.log"
[ -f "$TMP/launch.rc" ] && exit "\$(cat $TMP/launch.rc)"
exit 0
EOT
  chmod +x "$TMP/bin/systemctl" "$TMP/bin/systemd-run"
  case "$3" in
    local) echo "$_G_LOCAL_FIRST" > "$TMP/stub.curl.out" ;;
    vps)   echo "$_G_VPS_FIRST" > "$TMP/stub.curl.out" ;;
    down)  echo 28 > "$TMP/stub.curl.rc" ;;
  esac
  # docker stub: every `exec -i` SQL read (desired_role) answers this.
  # primary = a fresh fail-back request (desired_at within 10 min), stale = primary older than that.
  case "${4:-NULL}" in
    primary) printf 'primary\t1\n' > "$TMP/stub.docker.out" ;;
    stale)   printf 'primary\t0\n' > "$TMP/stub.docker.out" ;;
    *)       echo "${4:-NULL}" > "$TMP/stub.docker.out" ;;
  esac
  use_stubs
  export PATH="$TMP/bin:$PATH"
}
_guard_run() { bash "$GUARD" "$@" >"$TMP/guard.out" 2>&1; }
_calls() { cat "$TMP/calls.log" 2>/dev/null || true; }
_sql() { cat "$TMP/docker.stdin" 2>/dev/null || true; }

test_guard_local_primary_keeps_primary() {
  _guard_env local primary local
  _guard_run
  c="$(_calls)"
  assert_contains "$c" "compose --project-directory $TMP/compose --profile jobs up -d"
  assert_contains "$c" "up -d --no-deps --no-build app web queue scheduler nms freeradius"
  assert_not_contains "$c" "golden-jobs"            # HA_GUARD_JOBS unset: the guard never starts it
  assert_contains "$(_sql)" "role"
  assert_eq "$(cat "$HA_DIR/role")" primary
}
test_guard_starts_golden_jobs_only_with_ha_guard_jobs() {
  for site in local vps; do
    rm -rf "$TMP/ha" "$TMP/calls.log" "$TMP/docker.count" "$TMP/stub.curl.rc" "$TMP/stub.curl.out"
    _guard_env "$site" primary "$site"
    echo "HA_GUARD_JOBS=0" >> "$TMP/ha.env"
    _guard_run
    assert_not_contains "$(grep -- ' up -d ' "$TMP/calls.log")" golden-jobs "($site, 0)"
    echo "HA_GUARD_JOBS=1" >> "$TMP/ha.env"; rm -f "$TMP/calls.log"
    _guard_run
    assert_contains "$(grep -- ' up -d ' "$TMP/calls.log")" " golden-jobs" "($site, 1)"
  done
  # stopping always includes golden-jobs (never doubles anything)
  rm -rf "$TMP/ha" "$TMP/calls.log" "$TMP/docker.count"
  _guard_env vps secondary local
  _guard_run
  assert_contains "$(_calls)" "stop app web queue scheduler nms golden-jobs"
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
test_guard_resyncing_stops_services() {
  # A deploy may have started services on a resyncing node: the guard stops them, never starts any.
  _guard_env local resyncing local primary
  _guard_run
  c="$(_calls)"
  assert_not_contains "$c" "up -d"
  assert_contains "$c" "--profile jobs stop app web queue scheduler nms freeradius golden-jobs"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
  assert_eq "$(cat "$HA_DIR/role")" resyncing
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
  assert_contains "$c" "--profile jobs up -d --no-deps --no-build app web queue scheduler nms"
  assert_not_contains "$c" "golden-jobs"
  assert_contains "$c" "radmin -e set module status golden_buffered fail"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=OFF"
  # RADIUS direct mode before the (possibly slow or failing) compose up
  r="$(grep -n 'golden_buffered fail' "$TMP/calls.log" | cut -d: -f1)"; u="$(grep -n ' up -d ' "$TMP/calls.log" | cut -d: -f1)"
  [ "$r" -lt "$u" ] || { echo "    radmin ($r) not before compose up ($u)"; return 1; }
}
test_guard_vps_radmin_applied_even_when_compose_up_fails() {
  _guard_env vps primary vps
  printf '#!/usr/bin/env bash\necho "docker $*" >> "$TMP/calls.log"\ncase "$*" in *" up -d "*) exit 1 ;; esac\nexit 0\n' > "$TMP/bin/docker"
  chmod +x "$TMP/bin/docker"
  _guard_run
  assert_contains "$(_calls)" "golden_buffered fail"
  assert_contains "$(cat "$TMP/guard.out")" "WARN: compose up failed"
}
test_guard_refuses_wrong_compose_project() {
  # VPS env pointing at the checkout's other stack: ha_compose refuses, nothing is started or stopped.
  _guard_env vps primary vps
  echo "name: airlink3" > "$TMP/compose/docker-compose.yml"
  sed -i 's/^COMPOSE_FILE=.*/COMPOSE_FILE=docker-compose.yml/' "$TMP/ha.env"
  _guard_run
  assert_not_contains "$(_calls)" "compose"
  assert_contains "$(cat "$TMP/guard.out")" "ha_compose refused: compose project in $TMP/compose is 'airlink3', expected 'airlink3-golden'"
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

# --- resync hook (Task 12). Local docker calls with marker fenced and the VPS first:
#     1 compose stop, 2 read_only=ON, 3 node_state, 4 peer probe (SELECT 1 via 172.21.0.1:3308).
_launches() { cat "$TMP/launch.log" 2>/dev/null || true; }
test_guard_fenced_vps_first_peer_ok_launches_resync() {
  _guard_env local fenced vps
  _guard_run
  assert_contains "$(_launches)" "systemd-run --no-block --collect --unit=golden-ha-resync"
  assert_contains "$(_launches)" "$REPO_ROOT/deploy/ha/resync-local.sh"
  assert_contains "$(cat "$TMP/order.log")" "systemctl is-active --quiet golden-ha-resync"
  assert_contains "$(cat "$TMP/order.log")" "-h 172.21.0.1 -P 3308 -uha_admin"
  assert_contains "$(cat "$TMP/docker.stdin")" "SELECT 1"
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_not_contains "$(_calls)" "up -d"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
}
test_guard_resync_launch_overridable() {
  _guard_env local fenced vps
  printf '#!/usr/bin/env bash\necho "launch $*" >> "%s/custom.log"\n' "$TMP" > "$TMP/custom-launch"
  chmod +x "$TMP/custom-launch"; export HA_RESYNC_LAUNCH="$TMP/custom-launch"
  _guard_run
  assert_contains "$(cat "$TMP/custom.log")" "launch"
  assert_eq "$(_launches)" ""
}
test_guard_fenced_peer_down_no_resync() {
  _guard_env local fenced vps
  echo 1 > "$TMP/stub.docker.rc.4"
  _guard_run
  assert_eq "$(_launches)" ""
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_not_contains "$(cat "$HA_DIR/ha-alerts.log" 2>/dev/null)" resync
}
test_guard_fenced_local_first_no_resync() {
  _guard_env local fenced local NULL
  _guard_run
  assert_eq "$(_launches)" ""
  assert_not_contains "$(cat "$TMP/order.log")" "-uha_admin"
}
test_guard_fenced_mikrotik_down_no_resync() {
  _guard_env local fenced down
  _guard_run
  assert_eq "$(_launches)" ""
  assert_not_contains "$(cat "$TMP/order.log")" "-uha_admin"
}
test_guard_resync_already_active_no_launch() {
  _guard_env local fenced vps
  touch "$TMP/resync.active"
  _guard_run
  assert_eq "$(_launches)" ""
}
test_guard_other_markers_with_vps_first_no_resync() {
  for r in standby secondary; do              # resyncing relaunches: see test_guard_resyncing_*
    rm -rf "$TMP/ha" "$TMP/launch.log" "$TMP/docker.count"
    _guard_env local "$r" vps
    _guard_run
    assert_eq "$(_launches)" ""
  done
}
test_guard_resync_launch_failure_alert_deduped() {
  _guard_env local fenced vps
  echo 1 > "$TMP/launch.rc"
  _guard_run; rm -f "$TMP/docker.count"; _guard_run
  assert_eq "$(grep -c 'resync launch failed' "$HA_DIR/ha-alerts.log")" 1
  rm -f "$TMP/launch.rc" "$TMP/docker.count"; _guard_run          # launch works: condition ends
  echo 1 > "$TMP/launch.rc"; rm -f "$TMP/docker.count"; _guard_run
  assert_eq "$(grep -c 'resync launch failed' "$HA_DIR/ha-alerts.log")" 2
}
test_guard_dry_run_does_not_launch_resync() {
  _guard_env local fenced vps
  _guard_run --dry-run
  assert_eq "$(_launches)" ""
  assert_contains "$(cat "$TMP/guard.out")" "DRY: launch resync"
}

# --- resync relaunch from resyncing (fix round 1). Local docker calls with marker resyncing and the
#     VPS first: 1 compose stop, 2 read_only=ON, 3 node_state, 4 peer probe. Services stopped.
test_guard_resyncing_vps_first_relaunches_resync() {
  _guard_env local resyncing vps
  _guard_run
  assert_contains "$(_launches)" "systemd-run --no-block --collect --unit=golden-ha-resync"
  assert_contains "$(cat "$TMP/order.log")" "systemctl is-active --quiet golden-ha-resync"
  assert_not_contains "$(_calls)" "up -d"
  assert_contains "$(_calls)" " stop app web"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
  assert_eq "$(cat "$HA_DIR/role")" resyncing
  assert_eq "$(cat "$HA_DIR/ha-alerts.log" 2>/dev/null)" ""
}
test_guard_resyncing_unit_active_no_launch() {
  _guard_env local resyncing vps
  touch "$TMP/resync.active"
  _guard_run
  assert_eq "$(_launches)" ""
  assert_eq "$(cat "$HA_DIR/ha-alerts.log" 2>/dev/null)" ""
}
test_guard_resyncing_peer_down_alerts_once() {
  _guard_env local resyncing vps
  echo 1 > "$TMP/stub.docker.rc.4"     # 1 compose stop, 2 read_only=ON, 3 node_state, 4 peer probe
  _guard_run; rm -f "$TMP/docker.count"; _guard_run
  assert_eq "$(_launches)" ""
  assert_eq "$(grep -c 'crit Local stuck in resyncing: VPS database not reachable' "$HA_DIR/ha-alerts.log")" 1
  assert_eq "$(cat "$HA_DIR/role")" resyncing
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
}
test_guard_resyncing_launch_failure_alerts_stuck() {
  _guard_env local resyncing vps
  echo 1 > "$TMP/launch.rc"
  _guard_run; rm -f "$TMP/docker.count"; _guard_run
  assert_eq "$(grep -c 'crit Local stuck in resyncing: resync launch failed' "$HA_DIR/ha-alerts.log")" 1
}
test_guard_resyncing_local_first_or_mikrotik_down_no_launch() {
  for mt in local down; do
    rm -rf "$TMP/ha" "$TMP/launch.log" "$TMP/order.log" "$TMP/docker.count" "$TMP/stub.curl.rc" "$TMP/stub.curl.out"
    _guard_env local resyncing "$mt" primary
    _guard_run
    assert_eq "$(_launches)" ""
    assert_not_contains "$(cat "$TMP/order.log")" "-uha_admin"
    assert_not_contains "$(_calls)" "up -d"
    assert_eq "$(cat "$HA_DIR/role")" resyncing
    assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
  done
}
test_guard_unknown_marker_never_resyncs() {
  _guard_env local "" vps
  _guard_run
  assert_eq "$(_launches)" ""
  assert_not_contains "$(cat "$TMP/order.log" 2>/dev/null)" "-uha_admin"
}

# --- desired_at freshness (Task 13 fix) --------------------------------------------------------------
test_guard_stale_desired_role_not_honoured_and_cleared() {
  _guard_env local standby local stale
  _guard_run
  assert_not_contains "$(_calls)" "up -d"
  assert_eq "$(cat "$HA_DIR/role")" standby
  s="$(cat "$TMP/docker.stdin.all")"
  assert_contains "$s" "desired_at > NOW() - INTERVAL 10 MINUTE"
  assert_contains "$s" "SET SESSION sql_log_bin=0; UPDATE golden_ha.node_state SET desired_role=NULL, desired_at=NULL WHERE id=1;"
  assert_not_contains "$s" "read_only=OFF"
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "crit stale fail-back request cleared"
}
test_guard_fresh_desired_role_honoured_and_cleared() {
  _guard_env local fenced local primary
  _guard_run
  assert_contains "$(_calls)" "up -d"
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(cat "$TMP/docker.stdin.all")" "desired_role=NULL, desired_at=NULL"
  assert_not_contains "$(cat "$HA_DIR/ha-alerts.log" 2>/dev/null)" "stale"
}

# --- interrupted switch (switch-intent) ----------------------------------------------------------------
test_guard_interrupted_switch_marker_primary_resumes_primary() {
  _guard_env vps primary vps
  echo "failback-to-local.sh 2 2026-12-22T10:00:00Z" > "$HA_DIR/switch-intent"
  touch "$HA_DIR/maintenance"
  _guard_run
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "crit switch interrupted: failback-to-local.sh at step 2"
  [ ! -e "$HA_DIR/maintenance" ]; [ ! -e "$HA_DIR/switch-intent" ]
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=OFF"
  assert_contains "$(_calls)" "golden_buffered fail"
  assert_contains "$(_calls)" "up -d"
}
test_guard_interrupted_switch_marker_not_primary_holds() {
  _guard_env vps secondary local
  echo "failback-to-local.sh 5 2026-12-22T10:00:00Z" > "$HA_DIR/switch-intent"
  touch "$HA_DIR/maintenance"
  _guard_run; _guard_run
  assert_eq "$(grep -c "switch interrupted" "$HA_DIR/ha-alerts.log")" 1    # deduped
  assert_file "$HA_DIR/maintenance"; assert_file "$HA_DIR/switch-intent"
  assert_not_contains "$(cat "$TMP/docker.stdin.all")" "read_only=OFF"
  assert_not_contains "$(_calls)" "up -d"
}
test_guard_running_switch_is_not_interrupted() {
  _guard_env vps secondary local
  echo "failback-to-local.sh 6 2026-12-22T10:00:00Z" > "$HA_DIR/switch-intent"
  exec 8>"$HA_DIR/switch.lock"; flock -n 8
  _guard_run
  exec 8>&-
  assert_not_contains "$(cat "$HA_DIR/ha-alerts.log" 2>/dev/null)" "switch interrupted"
  assert_file "$HA_DIR/switch-intent"
}

# ---- frozen VPS (freeze-vps.sh): the frozen services are never started ---------------------------------
test_guard_frozen_vps_primary_leaves_services_stopped() {
  _guard_env vps primary vps
  echo "HA_GUARD_JOBS=1" >> "$TMP/ha.env"
  echo frozen_at=2026-12-22T01:00:00Z > "$HA_DIR/frozen"
  _guard_run
  c="$(_calls)"
  # only the staff UI (read-only through nginx) is kept up
  assert_contains "$c" "--profile jobs up -d --no-deps --no-build app web"
  for s in queue scheduler nms golden-jobs; do
    assert_not_contains "$(grep ' up -d ' "$TMP/calls.log")" " $s" "($s)"
  done
  # database open as on an unfrozen primary; the RADIUS mode is left as the runbook set it (T+5 buffered)
  assert_not_contains "$c" "radmin"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=OFF"
  assert_eq "$(grep -c 'frozen: services left stopped' "$TMP/guard.out")" 1
  assert_contains "$(cat "$TMP/guard.out")" "RADIUS mode (golden_buffered) left as it is"
  assert_eq "$(grep -c 'frozen' "$HA_DIR/ha-history.log")" 1
  [ ! -s "$HA_DIR/ha-alerts.log" ]
  # a second tick: one more log line, still no alert
  _guard_run
  assert_eq "$(grep -c 'frozen: services left stopped' "$HA_DIR/ha-history.log")" 2
  [ ! -s "$HA_DIR/ha-alerts.log" ]
}
test_guard_frozen_secondary_still_stops_and_buffers() {
  _guard_env vps secondary local
  touch "$HA_DIR/frozen"
  _guard_run
  c="$(_calls)"
  assert_contains "$c" "--profile jobs stop app web queue scheduler nms golden-jobs"
  assert_contains "$c" "golden_buffered alive"
  assert_not_contains "$c" " up -d "
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
}
test_guard_unfrozen_starts_everything_again() {
  _guard_env vps primary vps
  _guard_run
  assert_contains "$(_calls)" "up -d --no-deps --no-build app web queue scheduler nms"
  assert_not_contains "$(cat "$TMP/guard.out")" "frozen"
}
test_guard_frozen_vps_fenced_stops_everything_and_buffers() {
  # runbook T+55: the VPS marker goes fenced while still frozen
  _guard_env vps fenced local
  touch "$HA_DIR/frozen"
  _guard_run
  c="$(_calls)"
  assert_contains "$c" "--profile jobs stop app web queue scheduler nms golden-jobs"
  assert_contains "$c" "radmin -e set module status golden_buffered alive"
  assert_not_contains "$c" "golden_buffered fail"
  assert_not_contains "$c" " up -d "
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=ON"
  assert_not_contains "$(cat "$TMP/docker.stdin.all")" "read_only=OFF"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "role=VALUES(role)"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "'fenced'"
}
test_guard_unfrozen_primary_sets_radius_direct_again() {
  _guard_env vps primary vps
  _guard_run
  assert_contains "$(_calls)" "radmin -e set module status golden_buffered fail"
}
# ---- primary that cannot open its database: crit, deduplicated (pre-deploy ruling) ---------------------
test_guard_primary_read_only_off_failure_alerts_crit_once() {
  for site in vps local; do
    rm -rf "$TMP/ha" "$TMP/calls.log" "$TMP/order.log" "$TMP/docker.count" "$TMP"/stub.docker.rc.*
    if [ "$site" = vps ]; then _guard_env vps primary vps; else _guard_env local primary local; fi
    echo 1 > "$TMP/stub.docker.rc.1"   # call 1: SET GLOBAL read_only=OFF
    _guard_run
    assert_eq "$(grep -c 'crit SET GLOBAL read_only=OFF failed on the '"$site"' primary' "$HA_DIR/ha-alerts.log")" 1 "($site)"
    assert_file "$HA_DIR/role-guard.ro.alert"
    # still failing: no second alert, a log line instead
    rm -f "$TMP/docker.count"; _guard_run
    assert_eq "$(grep -c 'read_only=OFF failed' "$HA_DIR/ha-alerts.log")" 1 "($site)"
    assert_contains "$(cat "$HA_DIR/ha-history.log")" "read_only=OFF failed again (alerted already)"
    # recovered: the dedupe resets, so the next failure alerts again
    rm -f "$TMP/docker.count" "$TMP/stub.docker.rc.1"; _guard_run
    [ ! -e "$HA_DIR/role-guard.ro.alert" ]
    echo 1 > "$TMP/stub.docker.rc.1"; rm -f "$TMP/docker.count"; _guard_run
    assert_eq "$(grep -c 'read_only=OFF failed on the' "$HA_DIR/ha-alerts.log")" 2 "($site)"
    assert_eq "$(cat "$HA_DIR/role")" primary
  done
  # --dry-run never alerts or writes the dedupe file
  rm -rf "$TMP/ha" "$TMP/docker.count"; _guard_env vps primary vps
  _guard_run --dry-run
  [ ! -s "$HA_DIR/ha-alerts.log" ] && [ ! -e "$HA_DIR/role-guard.ro.alert" ]
}
