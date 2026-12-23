# Tests for deploy/ha/promote-vps.sh (stubs only; promote must never run outside the harness).
PROMOTE="$REPO_ROOT/deploy/ha/promote-vps.sh"
_P_LOCAL_FIRST='[{".id":"*1","address":"172.16.17.17","service":"ppp"},{".id":"*2","address":"169.58.174.21","service":"ppp"}]'
_P_VPS_FIRST='[{".id":"*1","address":"169.58.174.21","service":"ppp"},{".id":"*2","address":"172.16.17.17","service":"ppp"}]'
_P_DNS='[{".id":"*A","name":"golden-disabled.nepalairlink.com"}]'

_promote_env() { # site marker
  export HA_DIR="$TMP/ha"; mkdir -p "$HA_DIR"
  cat > "$TMP/ha.env" <<EOT
HA_SITE=$1
HA_DIR=$HA_DIR
COMPOSE_DIR=$TMP/compose
DB_CONTAINER=golden-db
RADIUS_CONTAINER=golden-radius
RADIUS_VIRTUAL_SERVER=allinone
MT_URL=https://10.0.0.1
MT_USER=ha
MT_PASS=secret
MT_PINNED_KEY=abc123
EOT
  _ha_compose_fixture
  export HA_ENV="$TMP/ha.env" HA_RETRY_SLEEP=0 HA_RETRY_MAX=3
  echo 1 > "$TMP/stub.docker.out"                     # read_only=1, no replication lines unless out.1 sets them
  [ -n "$2" ] && echo "$2" > "$HA_DIR/role"
  use_stubs
}
# Happy-path router: call 1 export (text), 2 GET radius, 3 move, 4 GET radius, 5 GET dns, 6 PATCH.
_promote_router_ok() {
  echo '# jan/01/2026 export' > "$TMP/stub.curl.out.1"
  echo "$_P_LOCAL_FIRST" > "$TMP/stub.curl.out.2"; echo '[]' > "$TMP/stub.curl.out.3"
  echo "$_P_VPS_FIRST" > "$TMP/stub.curl.out.4"
  echo "$_P_DNS" > "$TMP/stub.curl.out.5"; echo '{}' > "$TMP/stub.curl.out.6"
}
_promote_run() { bash "$PROMOTE" "$@" >"$TMP/promote.out" 2>&1; }
_pcalls() { cat "$TMP/order.log" 2>/dev/null || true; }
# _pos <needle>: line number of the first order.log line (docker/curl calls plus SQL text) containing it (empty if absent)
_pos() { grep -n -F -- "$1" "$TMP/order.log" | head -n1 | cut -d: -f1; }

test_promote_refuses_on_local() {
  _promote_env local secondary
  local rc=0; _promote_run --reason manual || rc=$?
  assert_eq "$rc" 1
  [ ! -e "$TMP/order.log" ]
  assert_eq "$(cat "$HA_DIR/role")" secondary
}
test_promote_requires_valid_reason() {
  _promote_env vps secondary
  local rc=0; _promote_run --reason bogus || rc=$?
  assert_eq "$rc" 2
  rc=0; _promote_run || rc=$?
  assert_eq "$rc" 2
  [ ! -e "$TMP/order.log" ]
}
test_promote_order_of_operations() {
  _promote_env vps secondary; _promote_router_ok
  echo "Slave_IO_Running: Yes" > "$TMP/stub.docker.out.1"
  _promote_run --reason auto
  local e t r o m u v
  e="$(_pos 'rest/export')"; t="$(_pos 'INSERT INTO golden_ha.takeovers')"
  r="$(_pos 'RESET SLAVE')"; o="$(_pos 'read_only=OFF')"
  m="$(_pos 'golden_buffered fail')"; u="$(_pos 'up -d')"; v="$(_pos 'radius/move')"
  for x in "$e" "$t" "$r" "$o" "$m" "$u" "$v"; do [ -n "$x" ] || { echo "    missing step in order.log"; cat "$TMP/order.log"; return 1; }; done
  [ "$e" -lt "$t" ] && [ "$t" -lt "$r" ] && [ "$r" -lt "$o" ] && [ "$o" -lt "$m" ] && [ "$m" -lt "$u" ] && [ "$u" -lt "$v" ] \
    || { echo "    wrong order: $e $t $r $o $m $u $v"; return 1; }
  assert_contains "$(_pcalls)" "sql_allinone_primary dead"
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "Golden is now running on the VPS"
  assert_contains "$(cat "$TMP/curl.args")" "ip/dns/static/*A"
  ls "$HA_DIR"/mikrotik-export-*.rsc >/dev/null
  assert_contains "$(cat "$HA_DIR"/mikrotik-export-*.rsc)" "jan/01/2026"
}
test_promote_records_gtid_positions() {
  _promote_env vps secondary; _promote_router_ok
  echo "Slave_IO_Running: Yes" > "$TMP/stub.docker.out.1"
  _promote_run --reason planned
  s="$(cat "$TMP/docker.stdin.all")"
  assert_contains "$s" "INSERT INTO golden_ha.takeovers"
  assert_contains "$s" "@@gtid_slave_pos"
  assert_contains "$s" "@@gtid_binlog_pos"
  assert_contains "$s" "'planned'"
  assert_contains "$s" "sql_log_bin=0"
  assert_eq "$(grep -c 'INSERT INTO golden_ha.takeovers' "$TMP/docker.stdin.all")" 1
}
test_promote_second_run_is_noop_except_mikrotik_check() {
  _promote_env vps primary
  echo 0 > "$TMP/stub.docker.out"                     # no replica, read_only=0
  echo "$_P_VPS_FIRST" > "$TMP/stub.curl.out.1"; echo "$_P_DNS" > "$TMP/stub.curl.out.2"; echo '{}' > "$TMP/stub.curl.out.3"
  _promote_run --reason auto
  c="$(_pcalls)"
  assert_not_contains "$c" "rest/export"
  assert_not_contains "$c" "takeovers"
  assert_not_contains "$c" "RESET SLAVE"
  assert_not_contains "$c" "up -d"
  assert_not_contains "$c" "radmin"
  assert_not_contains "$c" "radius/move"
  assert_contains "$c" "rest/radius"
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "Golden is now running on the VPS"
}
test_promote_already_promoted_db_not_redone_or_rerecorded() {
  _promote_env vps secondary; _promote_router_ok
  echo 0 > "$TMP/stub.docker.out"                     # marker lagging behind a finished DB promotion
  _promote_run --reason auto
  c="$(_pcalls)"
  assert_not_contains "$c" "takeovers"
  assert_not_contains "$c" "RESET SLAVE"
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$c" "up -d"
}
test_promote_mikrotik_down_still_promotes_db_and_alerts() {
  _promote_env vps secondary
  echo 28 > "$TMP/stub.curl.rc"
  local rc=0; _promote_run --reason auto || rc=$?
  assert_eq "$rc" 0
  c="$(_pcalls)"
  assert_contains "$c" "read_only=OFF"
  assert_contains "$c" "up -d"
  assert_eq "$(cat "$HA_DIR/role")" primary
  a="$(cat "$HA_DIR/ha-alerts.log")"
  assert_contains "$a" "Golden is now running on the VPS"
  assert_contains "$a" "MikroTik still not updated"
  # export + 3 attempts of GET radius (retry cap honoured, no real sleeping)
  assert_eq "$(cat "$TMP/curl.count")" 4
}
test_promote_mikrotik_retry_succeeds() {
  _promote_env vps secondary
  echo '# export' > "$TMP/stub.curl.out.1"
  echo 28 > "$TMP/stub.curl.rc.2"                      # first radius attempt: unreachable
  echo "$_P_LOCAL_FIRST" > "$TMP/stub.curl.out.3"; echo '[]' > "$TMP/stub.curl.out.4"
  echo "$_P_VPS_FIRST" > "$TMP/stub.curl.out.5"
  echo "$_P_DNS" > "$TMP/stub.curl.out.6"; echo '{}' > "$TMP/stub.curl.out.7"
  _promote_run --reason auto
  assert_contains "$(_pcalls)" "radius/move"
  assert_not_contains "$(cat "$HA_DIR/ha-alerts.log")" "MikroTik still not updated"
}
test_promote_db_failure_alerts_and_keeps_marker() {
  _promote_env vps secondary; _promote_router_ok
  echo "Slave_IO_Running: Yes" > "$TMP/stub.docker.out.1"
  echo 1 > "$TMP/stub.docker.rc.5"                      # 1 status 2 ro 3 insert 4 STOP SLAVE 5 RESET SLAVE
  local rc=0; _promote_run --reason auto || rc=$?
  [ "$rc" -ne 0 ] || { echo "    expected non-zero exit"; return 1; }
  assert_eq "$(cat "$HA_DIR/role")" secondary
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" crit
  c="$(_pcalls)"
  assert_not_contains "$c" "read_only=OFF"
  assert_not_contains "$c" "up -d"
  assert_not_contains "$c" "radius/move"
}
test_promote_radmin_failure_alerts_but_continues() {
  _promote_env vps secondary; _promote_router_ok
  echo "Slave_IO_Running: Yes" > "$TMP/stub.docker.out.1"
  echo 1 > "$TMP/stub.docker.rc.7"                      # 6 SET read_only=OFF, 7 first radmin
  _promote_run --reason auto
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "radmin"
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(_pcalls)" "up -d"
}
test_promote_uses_guard_cmd_after_marker() {
  _promote_env vps secondary; _promote_router_ok
  cat > "$TMP/fake-guard" <<EOT
#!/usr/bin/env bash
echo "guard role=\$(cat $HA_DIR/role)" >> "$TMP/guard.log"
EOT
  chmod +x "$TMP/fake-guard"; export HA_GUARD_CMD="$TMP/fake-guard"
  _promote_run --reason auto
  assert_eq "$(cat "$TMP/guard.log")" "guard role=primary"
}
test_promote_lock_held_exits_zero() {
  _promote_env vps secondary
  exec 8>"$HA_DIR/promote.lock"; flock -n 8
  local rc=0; _promote_run --reason auto || rc=$?
  exec 8>&-
  assert_eq "$rc" 0
  [ ! -e "$TMP/order.log" ]
  assert_contains "$(cat "$TMP/promote.out")" "another promote"
}
test_promote_dry_run_changes_nothing() {
  _promote_env vps secondary
  echo "Slave_IO_Running: Yes" > "$TMP/stub.docker.out.1"
  echo "HA_ALERT_WEBHOOK=https://hook.invalid/x" >> "$TMP/ha.env"
  _promote_run --reason manual --dry-run
  c="$(_pcalls)"
  assert_not_contains "$c" "RESET SLAVE"
  assert_not_contains "$c" "up -d"
  assert_not_contains "$c" "radmin"
  assert_not_contains "$c" "rest/"
  assert_eq "$(cat "$HA_DIR/role")" secondary
  assert_contains "$(cat "$TMP/promote.out")" DRY
  assert_contains "$(cat "$TMP/promote.out")" "DRY: alert crit Golden is now running"
  [ ! -s "$HA_DIR/ha-alerts.log" ] || { echo "    dry-run wrote ha-alerts.log"; return 1; }
  [ ! -e "$TMP/curl.args" ] || { echo "    dry-run called curl"; return 1; }
}
test_promote_crashed_after_reset_converges() {
  # no replication, read_only=1, marker still secondary (guard re-fenced after a crash)
  _promote_env vps secondary; _promote_router_ok
  echo 1 > "$TMP/stub.docker.out"
  _promote_run --reason auto
  c="$(_pcalls)"
  assert_not_contains "$c" "STOP SLAVE"
  assert_not_contains "$c" "RESET SLAVE"
  assert_not_contains "$c" "golden_ha.takeovers"
  assert_contains "$c" "read_only=OFF"
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$c" "up -d"
}
test_promote_read_only_failure_keeps_marker() {
  _promote_env vps secondary; _promote_router_ok
  echo "Slave_IO_Running: Yes" > "$TMP/stub.docker.out.1"
  echo 1 > "$TMP/stub.docker.rc.6"                      # 6 SET read_only=OFF
  local rc=0; _promote_run --reason auto || rc=$?
  [ "$rc" -ne 0 ] || { echo "    expected non-zero exit"; return 1; }
  assert_eq "$(cat "$HA_DIR/role")" secondary
  assert_not_contains "$(_pcalls)" "up -d"
}
test_promote_waits_for_role_guard_lock_and_refuses_when_busy() {
  _promote_env vps secondary; _promote_router_ok
  exec 8>"$HA_DIR/role-guard.lock"; flock -n 8
  local rc=0; HA_GUARD_LOCK_WAIT=0 _promote_run --reason auto || rc=$?
  exec 8>&-
  assert_eq "$rc" 1
  [ ! -e "$TMP/order.log" ]                                  # no export, no SQL, no radmin
  assert_eq "$(cat "$HA_DIR/role")" secondary
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "role guard is busy"
}
test_promote_holds_role_guard_lock_until_the_guard_runs() {
  _promote_env vps secondary; _promote_router_ok
  # the fake guard checks the lock is free again when promote hands over to it
  cat > "$TMP/fake-guard" <<EOT
#!/usr/bin/env bash
if flock -n "$HA_DIR/role-guard.lock" true; then echo free > "$TMP/guard.lock-state"; else echo held > "$TMP/guard.lock-state"; fi
EOT
  chmod +x "$TMP/fake-guard"; export HA_GUARD_CMD="$TMP/fake-guard"
  # every docker call of the DB steps (status, read_only, STOP/RESET SLAVE, read_only=OFF) sees it held
  mkdir -p "$TMP/bin"
  cat > "$TMP/bin/docker" <<EOT
#!/usr/bin/env bash
if flock -n "$HA_DIR/role-guard.lock" true; then echo free >> "$TMP/docker.lock-state"; else echo held >> "$TMP/docker.lock-state"; fi
exec "$TESTS_DIR/stubs/docker" "\$@"
EOT
  chmod +x "$TMP/bin/docker"; export PATH="$TMP/bin:$PATH"
  echo "Slave_IO_Running: Yes" > "$TMP/stub.docker.out.1"
  _promote_run --reason auto
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_eq "$(sort -u "$TMP/docker.lock-state")" held
  assert_eq "$(cat "$TMP/guard.lock-state")" free
}
test_promote_mikrotik_export_is_mode_600() {
  _promote_env vps secondary; _promote_router_ok
  ( umask 022; _promote_run --reason auto )
  f="$(ls "$HA_DIR"/mikrotik-export-*.rsc)"
  assert_eq "$(stat -c %a "$f")" 600
}
test_ha_watch_unit_timeout_covers_promote() {
  # promote worst case: guard lock wait 120 s + guard + 20 MikroTik retries x 30 s
  grep -q '^TimeoutStartSec=1800$' "$REPO_ROOT/deploy/ha/systemd/golden-ha-watch.service"
}
