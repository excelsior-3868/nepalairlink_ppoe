# Tests for deploy/ha/failback-to-local.sh (VPS) and deploy/ha/takeover-planned.sh (Local).
# Fakes only (ha_fakes.sh): these scripts must never run outside the harness.
. "$TESTS_DIR/ha_fakes.sh"
FAILBACK="$REPO_ROOT/deploy/ha/failback-to-local.sh"
TAKEOVER="$REPO_ROOT/deploy/ha/takeover-planned.sh"

# VPS primary, Local a current standby, MikroTik lists the VPS first: every step succeeds.
_fb_env() {
  _ha_test_env vps primary
  _fakes_install vps
  export HA_LAG_TIMEOUT=0 HA_PEER_WAIT=0 HA_CHECK_TIMEOUT=0
  _rule db.rules '*' 'local-sql: *SELECT @@read_only;*' 0 1
  _rule db.rules '*' 'local-sql: *@@gtid_binlog_pos*' 0 '0-20-500'
  _rule db.rules '*' 'peer-sql: SHOW SLAVE STATUS*' 0 "$_SLAVE_OK"
  _rule db.rules '*' 'peer-sql: *SELECT @@gtid_slave_pos*' 0 '0-20-500'
  _rule db.rules '*' 'peer-sql: *INSERT INTO golden_ha.peer_requests*' 0 7
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*become_primary*' 0 ok
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*resume_replica*' 0 ok
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.node_state*' 0 primary
}
_fb_run() { local rc=0; bash "$FAILBACK" "$@" >"$TMP/fb.out" 2>&1 </dev/null || rc=$?; echo "$rc" > "$TMP/fb.rc"; return 0; }
_fb_rc() { cat "$TMP/fb.rc"; }

# The undone fail-back: VPS writable primary in direct mode, jobs and UI back.
_assert_vps_restored() {
  assert_eq "$(cat "$HA_DIR/role")" primary
  [ "$(_last 'SET GLOBAL read_only=OFF')" -gt "$(_last 'SET GLOBAL read_only=ON')" ] \
    || { echo "    read_only=OFF must be the last read_only change"; _ol; return 1; }
  [ "$(_last 'golden_buffered fail')" -gt "$(_last 'golden_buffered alive')" ] || { echo "    not back in direct mode"; return 1; }
  [ "$(_last 'sql_allinone_primary dead')" -gt 0 ]
  assert_contains "$(_ol)" "up -d --no-deps queue scheduler nms golden-jobs"
  [ ! -e "$HA_DIR/maintenance" ] || { echo "    maintenance file left behind"; return 1; }
  assert_eq "$(cat "$TMP/mt.first")" vps
  assert_eq "$(cat "$TMP/mt.dns")" 169.58.174.21
  assert_eq "$(_status_field state)" failed
  assert_contains "$(_alerts)" "fail-back"
}

test_failback_happy_path_order() {
  _fb_env
  _fb_run
  assert_eq "$(_fb_rc)" 0
  _before "compose: compose --project-directory $TMP/compose -f $TMP/compose/docker-compose.golden.yml --profile jobs stop queue scheduler nms golden-jobs [maint]" 'golden_buffered alive'
  _before 'golden_buffered alive' 'sql_allinone_primary dead'
  _before 'sql_allinone_primary dead' 'SET GLOBAL read_only=ON'
  _before 'SET GLOBAL read_only=ON' 'peer-sql: SHOW SLAVE STATUS'
  _before 'peer-sql: SHOW SLAVE STATUS' "VALUES ('become_primary'"
  _before "VALUES ('become_primary'" 'SET GLOBAL gtid_slave_pos=@@gtid_binlog_pos'
  _before 'SET GLOBAL gtid_slave_pos=@@gtid_binlog_pos' 'CHANGE MASTER TO'
  _before 'CHANGE MASTER TO' 'mt: PATCH ip/dns/static/*A'
  _before 'mt: PATCH ip/dns/static/*A' 'mt: POST radius/move'
  _before 'mt: POST radius/move' 'fake-guard role=secondary'
  _before 'sql_allinone_primary alive' 'fake-guard role=secondary'
  _before 'fake-guard role=secondary' 'peer-sql: SELECT role FROM golden_ha.node_state'
  c="$(grep 'CHANGE MASTER' "$TMP/order.log")"
  assert_contains "$c" "MASTER_HOST='172.30.0.1', MASTER_PORT=3307"
  assert_contains "$c" "MASTER_USE_GTID=slave_pos, MASTER_SSL=1; START SLAVE;"
  assert_not_contains "$(cat "$TMP/calls.log")" replpw
  assert_contains "$(grep "become_primary" "$TMP/order.log" | head -n1)" "sql_log_bin=0"
  assert_eq "$(cat "$HA_DIR/role")" secondary
  assert_eq "$(cat "$TMP/mt.first")" local
  assert_eq "$(cat "$TMP/mt.dns")" 172.16.17.17
  [ ! -e "$HA_DIR/maintenance" ]
  assert_eq "$(_status_field state)" done
  assert_not_contains "$(_ol)" 'SET GLOBAL read_only=OFF'
  assert_not_contains "$(_ol)" resume_replica
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "Local reports primary"
}
test_failback_vps_read_only_before_wait() {
  _fb_env
  _fb_run
  ro="$(_at 'local-sql: SET SESSION sql_log_bin=0; SET GLOBAL read_only=ON;')"
  w="$(_at 'peer-sql: SHOW SLAVE STATUS')"
  [ -n "$ro" ] && [ -n "$w" ] && [ "$ro" -lt "$w" ] || { echo "    read_only=ON ($ro) must precede the wait ($w)"; return 1; }
  # Every line of the wait runs with the UI in maintenance.
  assert_contains "$(sed -n "${w}p" "$TMP/order.log")" "[maint]"
  _before 'local-sql: SELECT @@read_only;' 'peer-sql: SHOW SLAVE STATUS'
}
test_failback_undo_when_lag_never_reaches_zero() {
  _fb_env
  _rule db.rules '*' 'peer-sql: SHOW SLAVE STATUS*' 0 "$(_slave_status Yes Yes 5)"
  _fb_run
  assert_eq "$(_fb_rc)" 1
  _assert_vps_restored
  assert_not_contains "$(_ol)" "peer_requests"
  assert_not_contains "$(_ol)" "radius/move"
  assert_not_contains "$(_ol)" "CHANGE MASTER"
  assert_contains "$(_status_field message)" "did not catch up"
}
test_failback_undo_when_gtid_differs() {
  _fb_env
  _rule db.rules '*' 'peer-sql: *SELECT @@gtid_slave_pos*' 0 '0-20-499'
  _fb_run
  assert_eq "$(_fb_rc)" 1
  _assert_vps_restored
  assert_not_contains "$(_ol)" "peer_requests"
}
test_failback_waits_for_lag() {
  _fb_env; export HA_LAG_TIMEOUT=300
  _rule db.rules 2 'peer-sql: SHOW SLAVE STATUS*' 0 "$(_slave_status Yes Yes 3)"
  _fb_run
  assert_eq "$(_fb_rc)" 0
  assert_eq "$(grep -c 'peer-sql: SHOW SLAVE STATUS' "$TMP/order.log")" 3
}
test_failback_undo_when_mikrotik_move_fails() {
  _fb_env
  echo error > "$TMP/mt.on-move"
  _fb_run
  assert_eq "$(_fb_rc)" 1
  _assert_vps_restored
  # Local already ran become_primary: it is told to resume replicating, the VPS stops replicating.
  _before 'mt: POST radius/move' "VALUES ('resume_replica'"
  _before "VALUES ('resume_replica'" 'local-sql: STOP SLAVE; RESET SLAVE ALL;'
  _before 'local-sql: STOP SLAVE; RESET SLAVE ALL;' 'SET GLOBAL read_only=OFF'
  _before "mt: PATCH ip/dns/static/*A {\"address\":\"169.58.174.21\"}" 'SET GLOBAL read_only=OFF'
  assert_contains "$(_status_field message)" "radius"
}
test_failback_move_error_but_local_first_counts_as_done() {
  _fb_env
  echo lost > "$TMP/mt.on-move"            # the move lands, the answer is lost
  _fb_run
  assert_eq "$(_fb_rc)" 0
  assert_eq "$(cat "$HA_DIR/role")" secondary
  assert_not_contains "$(_ol)" resume_replica
  assert_not_contains "$(_ol)" 'SET GLOBAL read_only=OFF'
  assert_eq "$(_status_field state)" done
}
test_failback_move_unknown_and_local_primary_rolls_forward() {
  _fb_env
  echo down > "$TMP/mt.on-move"            # MikroTik gone right at the move: order unknown
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*resume_replica*' 0 'refused: local is primary'
  _fb_run
  assert_eq "$(_fb_rc)" 0
  assert_eq "$(cat "$HA_DIR/role")" secondary
  assert_not_contains "$(_ol)" 'SET GLOBAL read_only=OFF'
  assert_not_contains "$(_ol)" 'RESET SLAVE ALL'
  assert_contains "$(_alerts)" "Local is already primary"
}
test_failback_move_unknown_and_local_unknown_leaves_no_writer() {
  _fb_env
  echo down > "$TMP/mt.on-move"
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*resume_replica*' 0 pending
  _fb_run
  assert_eq "$(_fb_rc)" 3
  assert_eq "$(cat "$HA_DIR/role")" secondary   # the guard keeps the VPS read-only
  assert_not_contains "$(_ol)" 'SET GLOBAL read_only=OFF'
  assert_contains "$(_alerts)" crit
  assert_contains "$(_alerts)" "manual"
  assert_eq "$(_status_field state)" failed
}
test_failback_become_primary_not_confirmed_undoes() {
  _fb_env
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*become_primary*' 0 pending
  _fb_run
  assert_eq "$(_fb_rc)" 1
  _assert_vps_restored
  # MikroTik was never touched, so Local cannot have been promoted; it is still told to resume.
  assert_not_contains "$(_ol)" "radius/move"
  assert_contains "$(_ol)" "VALUES ('resume_replica'"
  assert_not_contains "$(_ol)" "CHANGE MASTER"
}
test_failback_resume_failure_before_move_still_reopens_vps() {
  _fb_env
  _rule db.rules '*' 'local-sql: *CHANGE MASTER*' 1 ''
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*resume_replica*' 0 pending
  _fb_run
  assert_eq "$(_fb_rc)" 1
  _assert_vps_restored
  assert_contains "$(_alerts)" "desired_role"
}
test_failback_guard_noop_during_switch() {
  _fb_env; export HA_LAG_TIMEOUT=300
  _rule db.rules 1 'peer-sql: SHOW SLAVE STATUS*' 0 "$(_slave_status Yes Yes 3)"
  touch "$TMP/run-guard-in-sleep"
  _fb_run
  assert_eq "$(_fb_rc)" 0
  assert_eq "$(cat "$TMP/guard-during.rc")" 0
  assert_eq "$(cat "$TMP/guard-during.calls")" 0
  # Released at the end: the guard acts again.
  before=$(wc -l < "$TMP/order.log")
  bash "$REPO_ROOT/deploy/ha/role-guard.sh" >/dev/null 2>&1
  [ "$(wc -l < "$TMP/order.log")" -gt "$before" ] || { echo "    guard still locked out after the switch"; return 1; }
}
test_failback_refuses_when_guard_lock_held() {
  _fb_env
  exec 8>"$HA_DIR/role-guard.lock"; flock -n 8
  _fb_run
  exec 8>&-
  assert_eq "$(_fb_rc)" 1
  assert_eq "$(_ol)" ""
  assert_eq "$(cat "$HA_DIR/role")" primary
  [ ! -e "$HA_DIR/maintenance" ]
}
test_failback_refuses_unless_vps_primary_and_vps_first() {
  _fb_env; echo secondary > "$HA_DIR/role"
  _fb_run; assert_eq "$(_fb_rc)" 1; assert_eq "$(_ol)" ""
  rm -rf "$TMP/ha" "$TMP/bin"; _fb_env; echo local > "$TMP/mt.first"
  _fb_run; assert_eq "$(_fb_rc)" 1
  assert_not_contains "$(_ol)" "docker"
  assert_not_contains "$(_ol)" "compose"
  [ ! -e "$HA_DIR/maintenance" ]
  rm -rf "$TMP/ha" "$TMP/bin"; _fb_env; _ha_set_site local
  _fb_run; assert_eq "$(_fb_rc)" 1; assert_eq "$(_ol)" ""
}
test_failback_step7_local_not_primary_is_recorded() {
  _fb_env
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.node_state*' 0 standby
  _fb_run
  assert_eq "$(_fb_rc)" 0
  assert_eq "$(cat "$HA_DIR/role")" secondary
  assert_eq "$(_status_field state)" done
  assert_contains "$(_status_field message)" "not reported primary"
  assert_contains "$(_alerts)" "not reported primary"
  assert_not_contains "$(_ol)" 'SET GLOBAL read_only=OFF'
}
test_failback_writes_status_per_step() {
  _fb_env
  export HA_NONCE=abc-123
  _fb_run
  h="$(cat "$HA_DIR/ha-history.log")"
  for s in "step 1" "step 2" "step 3" "step 4" "step 5" "step 6" "step 7"; do assert_contains "$h" "$s"; done
  assert_eq "$(_status_field nonce)" abc-123
  assert_eq "$(_status_field step)" 7
  _status_field updated_at | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T'
}
test_failback_dry_run_changes_nothing() {
  _fb_env
  echo "HA_ALERT_WEBHOOK=https://hook.invalid/x" >> "$TMP/ha.env"
  _fb_run --dry-run
  assert_eq "$(_fb_rc)" 0
  o="$(_ol)"
  for x in "read_only=" radmin compose "peer_requests" "CHANGE MASTER" "radius/move" "PATCH"; do assert_not_contains "$o" "$x"; done
  assert_eq "$(cat "$HA_DIR/role")" primary
  [ ! -e "$HA_DIR/maintenance" ]
  [ ! -e "$HA_DIR/ha-status.json" ]
  assert_contains "$(cat "$TMP/fb.out")" "DRY"
  [ ! -s "$HA_DIR/ha-alerts.log" ]
}

# --- Planned takeover (Local) ----------------------------------------------------------------------
_to_env() {
  _ha_test_env local primary
  _fakes_install local 172.16.17.17
  export HA_LAG_TIMEOUT=0 HA_PROMOTE_BUDGET=0
  _rule db.rules '*' 'local-sql: *SELECT @@read_only;*' 0 1
  _rule db.rules '*' 'local-sql: *@@gtid_binlog_pos*' 0 '0-10-900'
  _rule db.rules '*' 'peer-sql: SHOW SLAVE STATUS*' 0 "$_SLAVE_OK"
  _rule db.rules '*' 'peer-sql: *SELECT @@gtid_slave_pos*' 0 '0-10-900'
  _rule db.rules '*' 'peer-sql: *INSERT INTO golden_ha.peer_requests*' 0 11
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*promote*' 0 pending
  _rule db.rules '*' 'peer-sql: SELECT @@read_only;*' 0 0
}
_to_run() { local rc=0; bash "$TAKEOVER" "$@" >"$TMP/to.out" 2>&1 </dev/null || rc=$?; echo "$rc" > "$TMP/to.rc"; return 0; }
_to_rc() { cat "$TMP/to.rc"; }

test_planned_takeover_sets_local_read_only_before_promote_request() {
  _to_env
  _to_run
  assert_eq "$(_to_rc)" 0
  ro="$(_at 'local-sql: SET SESSION sql_log_bin=0; SET GLOBAL read_only=ON;')"
  assert_contains "$(sed -n "${ro}p" "$TMP/order.log")" "[maint]"
  _before 'SET GLOBAL read_only=ON' 'peer-sql: SHOW SLAVE STATUS'
  _before 'peer-sql: SHOW SLAVE STATUS' "VALUES ('promote'"
  _before 'local-sql: SELECT @@read_only;' "VALUES ('promote'"
  _before "VALUES ('promote'" 'peer-sql: SELECT @@read_only;'
  _before 'peer-sql: SELECT @@read_only;' 'fake-guard role=fenced'
  assert_contains "$(grep "VALUES ('promote'" "$TMP/order.log")" "sql_log_bin=0"
  assert_not_contains "$(_ol)" 'SET GLOBAL read_only=OFF'
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_eq "$(_status_field state)" done
}
test_planned_takeover_undo_on_lag_timeout() {
  _to_env
  _rule db.rules '*' 'peer-sql: *SELECT @@gtid_slave_pos*' 0 '0-10-899'
  _to_run
  assert_eq "$(_to_rc)" 1
  assert_not_contains "$(_ol)" "peer_requests"
  [ "$(_last 'SET GLOBAL read_only=OFF')" -gt "$(_last 'SET GLOBAL read_only=ON')" ]
  [ ! -e "$HA_DIR/maintenance" ]
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_eq "$(_status_field state)" failed
}
test_planned_takeover_no_undo_while_vps_state_unknown() {
  _to_env
  _rule db.rules '*' 'peer-sql: SELECT @@read_only;*' 0 1     # VPS not promoted (yet)
  _to_run
  assert_eq "$(_to_rc)" 3
  assert_not_contains "$(_ol)" 'SET GLOBAL read_only=OFF'
  assert_file "$HA_DIR/maintenance"
  assert_eq "$(cat "$HA_DIR/role")" fenced   # the guard will not reopen Local
  assert_contains "$(_alerts)" crit
  assert_eq "$(_status_field state)" failed
}
test_planned_takeover_no_undo_when_vps_unreachable() {
  _to_env
  _rule db.rules '*' 'peer-sql: SELECT @@read_only;*' 1 ''
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*promote*' 1 ''
  _to_run
  assert_eq "$(_to_rc)" 3
  assert_not_contains "$(_ol)" 'SET GLOBAL read_only=OFF'
  assert_file "$HA_DIR/maintenance"
}
test_planned_takeover_no_undo_when_vps_failed_but_writable() {
  _to_env
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*promote*' 0 'error: promote exit 1'
  _to_run
  assert_eq "$(_to_rc)" 0
  assert_not_contains "$(_ol)" 'SET GLOBAL read_only=OFF'
  assert_eq "$(cat "$HA_DIR/role")" fenced
}
test_planned_takeover_undo_when_vps_request_failed_and_read_only() {
  _to_env
  _rule db.rules '*' 'peer-sql: SELECT @@read_only;*' 0 1
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*promote*' 0 'expired'
  export HA_PROMOTE_BUDGET=900
  _to_run
  assert_eq "$(_to_rc)" 1
  [ "$(_last 'SET GLOBAL read_only=OFF')" -gt "$(_last 'SET GLOBAL read_only=ON')" ]
  [ ! -e "$HA_DIR/maintenance" ]
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(_alerts)" "planned takeover"
}
test_planned_takeover_resends_promote_until_the_row_exists() {
  _to_env
  _rule db.rules 1 'peer-sql: *INSERT INTO golden_ha.peer_requests*' 1 ''
  _rule db.rules 1 'peer-sql: *FROM golden_ha.peer_requests*promote*' 0 ''      # first lookup: no row
  _rule db.rules 1 'peer-sql: SELECT @@read_only;*' 0 1
  export HA_PROMOTE_BUDGET=900
  _to_run
  assert_eq "$(_to_rc)" 0
  assert_eq "$(grep -c "VALUES ('promote'" "$TMP/order.log")" 2
  t1="$(grep -o "JSON_OBJECT('token','[0-9a-f]*'" "$TMP/order.log" | sort -u | wc -l)"
  assert_eq "$t1" 1                                   # same token: one logical request
  assert_not_contains "$(_ol)" 'SET GLOBAL read_only=OFF'
}
test_planned_takeover_guard_noop_during_switch() {
  _to_env; export HA_LAG_TIMEOUT=300
  _rule db.rules 1 'peer-sql: *SELECT @@gtid_slave_pos*' 0 '0-10-899'
  touch "$TMP/run-guard-in-sleep"
  _to_run
  assert_eq "$(_to_rc)" 0
  assert_eq "$(cat "$TMP/guard-during.rc")" 0
  assert_eq "$(cat "$TMP/guard-during.calls")" 0
}
test_planned_takeover_holds_guard_until_vps_writable() {
  _to_env; export HA_PROMOTE_BUDGET=900
  _rule db.rules 2 'peer-sql: SELECT @@read_only;*' 0 1     # two polls before the VPS opens
  touch "$TMP/run-guard-in-sleep"
  rm -f "$TMP/guard-during.rc"
  _to_run
  assert_eq "$(_to_rc)" 0
  assert_eq "$(cat "$TMP/guard-during.calls")" 0
  assert_eq "$(grep -c 'peer-sql: SELECT @@read_only;' "$TMP/order.log")" 3
}
test_planned_takeover_refuses_unless_local_primary() {
  _to_env; echo standby > "$HA_DIR/role"
  _to_run; assert_eq "$(_to_rc)" 1; assert_eq "$(_ol)" ""
  rm -rf "$TMP/ha"; _to_env; _ha_set_site vps
  _to_run; assert_eq "$(_to_rc)" 1; assert_eq "$(_ol)" ""
}
test_planned_takeover_dry_run_changes_nothing() {
  _to_env
  _to_run --dry-run
  assert_eq "$(_to_rc)" 0
  o="$(_ol)"
  for x in "read_only=" "peer_requests" compose; do assert_not_contains "$o" "$x"; done
  [ ! -e "$HA_DIR/maintenance" ]
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(cat "$TMP/to.out")" DRY
}

# --- Task 13 fix round 1: markers move before the irreversible steps; crash-safety ------------------
test_failback_marker_secondary_before_read_only_on_and_restored_by_undo() {
  _fb_env
  _fb_run
  assert_contains "$(grep 'SET GLOBAL read_only=ON' "$TMP/order.log" | head -n1)" "[role=secondary]"
  assert_contains "$(grep 'golden_buffered alive' "$TMP/order.log" | head -n1)" "[role=primary]"
  rm -rf "$TMP/ha" "$TMP/bin"; _fb_env
  _rule db.rules '*' 'peer-sql: SHOW SLAVE STATUS*' 0 "$(_slave_status Yes Yes 5)"
  _fb_run
  assert_contains "$(grep 'SET GLOBAL read_only=OFF' "$TMP/order.log" | tail -n1)" "[role=primary]"
}
test_failback_intent_written_and_removed() {
  _fb_env
  _fb_run
  [ ! -e "$HA_DIR/switch-intent" ]
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "step 5"
  rm -rf "$TMP/ha" "$TMP/bin"; _fb_env
  _rule db.rules '*' 'peer-sql: SHOW SLAVE STATUS*' 0 "$(_slave_status Yes Yes 5)"
  _fb_run
  [ ! -e "$HA_DIR/switch-intent" ]                     # undo completed
  rm -rf "$TMP/ha" "$TMP/bin"; _fb_env
  echo down > "$TMP/mt.on-move"
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*resume_replica*' 0 pending
  _fb_run
  assert_eq "$(_fb_rc)" 3
  assert_eq "$(cut -d' ' -f1,2 "$HA_DIR/switch-intent")" "failback-to-local.sh 5"   # kept for a human
}
test_planned_takeover_marker_fenced_before_promote_request() {
  _to_env
  _to_run
  assert_contains "$(grep "VALUES ('promote'" "$TMP/order.log" | head -n1)" "[role=fenced]"
  assert_contains "$(grep 'peer-sql: SHOW SLAVE STATUS' "$TMP/order.log" | head -n1)" "[role=primary]"
  [ ! -e "$HA_DIR/switch-intent" ]
  rm -rf "$TMP/ha" "$TMP/bin"; _to_env
  _rule db.rules '*' 'peer-sql: SELECT @@read_only;*' 0 1
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*promote*' 0 'error: promote-vps exit 1'
  _to_run
  assert_eq "$(_to_rc)" 1
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(grep 'SET GLOBAL read_only=OFF' "$TMP/order.log" | tail -n1)" "[role=primary]"
  [ ! -e "$HA_DIR/switch-intent" ]
}
test_planned_takeover_clears_desired_role_at_start() {
  _to_env
  _to_run
  _before 'local-sql: SET SESSION sql_log_bin=0; UPDATE golden_ha.node_state SET desired_role=NULL, desired_at=NULL WHERE id=1;' 'SET GLOBAL read_only=ON'
  rm -rf "$TMP/ha" "$TMP/bin"; _to_env
  _rule db.rules '*' 'local-sql: *desired_role=NULL*' 1 ''
  _to_run
  assert_eq "$(_to_rc)" 1
  assert_not_contains "$(_ol)" 'read_only=ON'
  [ ! -e "$HA_DIR/maintenance" ]; [ ! -e "$HA_DIR/switch-intent" ]
}

# Crash matrix. _writable <log> <default 0|1>: 1 when the last SET GLOBAL read_only on that site's own DB
# (local-sql lines) is OFF; <default> when it never changed.
_writable() {
  local l; l="$(grep '^local-sql: .*SET GLOBAL read_only=' "$1" 2>/dev/null | tail -n1)"
  case "$l" in *read_only=OFF*) echo 1 ;; *read_only=ON*) echo 0 ;; *) echo "$2" ;; esac
}
GUARD_SH="$REPO_ROOT/deploy/ha/role-guard.sh"
# After the crash the leader is dead at once, but its killed children (which inherited the lock fds)
# may need a moment to exit: wait until both locks are free, as they are once a real crash is over.
_locks_free() {
  local l
  for l in role-guard switch; do
    flock -w 10 "$HA_DIR/$l.lock" true || { echo "    $l lock still held 10 s after the crash"; return 1; }
  done
}

# _fb_crash <crash-substring> [setup]: run the fail-back until the fake kills it there, then the real
# guards of both sites. Local is modelled with its own HA_DIR/log: standby, and a fresh
# desired_role=primary once become_primary was sent (worst case: it ran).
_fb_crash() {
  rm -rf "$TMP/ha" "$TMP/bin" "$TMP/local" "$TMP"/crash* "$TMP/order.log" "$TMP"/*.rules "$TMP/mt."*
  _fb_env; export HA_LAG_TIMEOUT=0
  [ -n "${2:-}" ] && eval "$2"
  echo "$1" > "$TMP/crash-on"
  setsid -w bash "$FAILBACK" >"$TMP/fb.out" 2>&1 </dev/null || true
  [ -e "$TMP/crashed" ] || { echo "    [$1] the switch never reached the crash point"; tail -5 "$TMP/fb.out"; return 1; }
  rm -f "$TMP/crash-on"; _locks_free
  bash "$GUARD_SH" >"$TMP/guard-vps.out" 2>&1 </dev/null
  mkdir -p "$TMP/local/ha"; echo standby > "$TMP/local/ha/role"
  sed -e 's/^HA_SITE=.*/HA_SITE=local/' -e '/^COMPOSE_FILE=/d' -e "s|^HA_DIR=.*|HA_DIR=$TMP/local/ha|" "$TMP/ha.env" > "$TMP/local.env"
  : > "$TMP/local.rules"
  grep -q "VALUES ('become_primary'" "$TMP/order.log" && _rule local.rules '*' 'local-sql: *desired_role, IF(desired_at*' 0 'primary\t1'
  HA_ENV="$TMP/local.env" FAKE_LOG="$TMP/local.log" FAKE_DB_RULES="$TMP/local.rules" bash "$GUARD_SH" >"$TMP/guard-local.out" 2>&1 </dev/null
  local v l; v="$(_writable "$TMP/order.log" 1)"; l="$(_writable "$TMP/local.log" 0)"
  [ $((v + l)) -le 1 ] || { echo "    [$1] two writers: VPS=$v Local=$l (MikroTik first=$(cat "$TMP/mt.first"), VPS role $(cat "$HA_DIR/role"))"; return 1; }
  assert_contains "$(_alerts)" "crit switch interrupted: failback-to-local.sh at step" "[$1]"
  echo "    [$1] VPS=$v Local=$l role=$(cat "$HA_DIR/role") mt=$(cat "$TMP/mt.first")" >> "$TMP/matrix.log"
}
test_failback_crash_at_every_step_never_two_writers() {
  local lag="_rule db.rules '*' 'peer-sql: SHOW SLAVE STATUS*' 0 \"\$(_slave_status Yes Yes 5)\""
  local moveerr="echo error > \"\$TMP/mt.on-move\""
  _fb_crash "--profile jobs stop"
  _fb_crash "golden_buffered alive"
  _fb_crash "SET GLOBAL read_only=ON"
  _fb_crash "peer-sql: SHOW SLAVE STATUS"
  _fb_crash "VALUES ('become_primary'"
  _fb_crash "CHANGE MASTER"
  _fb_crash "mt: PATCH ip/dns/static"
  _fb_crash "mt: POST radius/move"
  _fb_crash "sql_allinone_primary alive"
  _fb_crash "peer-sql: SELECT role FROM golden_ha.node_state"
  # inside the undo
  _fb_crash "golden_buffered fail" "$lag"
  _fb_crash "SET GLOBAL read_only=OFF" "$lag"
  _fb_crash "VALUES ('resume_replica'" "$moveerr"
  _fb_crash "local-sql: STOP SLAVE; RESET SLAVE ALL;" "$moveerr"
  _fb_crash "mt: PATCH ip/dns/static/*A {\"address\":\"169.58.174.21\"}" "$moveerr"
  cat "$TMP/matrix.log" >> "${HA_MATRIX_OUT:-/dev/null}"
}
test_failback_crash_before_marker_moves_resumes_vps_primary() {
  _fb_crash "golden_buffered alive"
  assert_eq "$(cat "$HA_DIR/role")" primary
  [ ! -e "$HA_DIR/maintenance" ]; [ ! -e "$HA_DIR/switch-intent" ]
  assert_eq "$(_writable "$TMP/order.log" 1)" 1
  assert_contains "$(sed '1,/^CRASH$/d' "$TMP/order.log")" "golden_buffered fail"
}
test_failback_crash_after_move_leaves_local_only_writer() {
  _fb_crash "mt: POST radius/move"
  assert_eq "$(_writable "$TMP/order.log" 1)" 0
  assert_eq "$(_writable "$TMP/local.log" 0)" 1
  assert_file "$HA_DIR/switch-intent"
}

# _to_crash <crash-substring> [setup]: the planned takeover until the crash, then the real Local guard
# with the MikroTik still listing Local first (promote-vps has not moved it). The VPS is modelled as
# writable once the promote request exists, unless the scenario marks it failed ($TMP/vps-failed).
_to_crash() {
  rm -rf "$TMP/ha" "$TMP/bin" "$TMP"/crash* "$TMP/order.log" "$TMP"/*.rules "$TMP/mt."* "$TMP/vps-failed"
  _to_env
  [ -n "${2:-}" ] && eval "$2"
  echo "$1" > "$TMP/crash-on"
  setsid -w bash "$TAKEOVER" >"$TMP/to.out" 2>&1 </dev/null || true
  [ -e "$TMP/crashed" ] || { echo "    [$1] the switch never reached the crash point"; tail -5 "$TMP/to.out"; return 1; }
  rm -f "$TMP/crash-on"; _locks_free
  bash "$GUARD_SH" >"$TMP/guard-local.out" 2>&1 </dev/null
  local v=0 l; l="$(_writable "$TMP/order.log" 1)"
  grep -q "VALUES ('promote'" "$TMP/order.log" && [ ! -e "$TMP/vps-failed" ] && v=1
  [ $((v + l)) -le 1 ] || { echo "    [$1] two writers: VPS=$v Local=$l (Local role $(cat "$HA_DIR/role"))"; return 1; }
  assert_contains "$(_alerts)" "crit switch interrupted: takeover-planned.sh at step" "[$1]"
  echo "    [$1] VPS=$v Local=$l role=$(cat "$HA_DIR/role")" >> "$TMP/matrix.log"
}
test_planned_takeover_crash_at_every_step_never_two_writers() {
  local lag="_rule db.rules '*' 'peer-sql: *SELECT @@gtid_slave_pos*' 0 '0-10-899'"
  local failed="touch \"\$TMP/vps-failed\"; _rule db.rules '*' 'peer-sql: SELECT @@read_only;*' 0 1; _rule db.rules '*' 'peer-sql: *FROM golden_ha.peer_requests*promote*' 0 'error: x'"
  _to_crash "SET GLOBAL read_only=ON"
  _to_crash "local-sql: SELECT @@read_only;"
  _to_crash "peer-sql: SHOW SLAVE STATUS"
  _to_crash "local-sql: SELECT @@gtid_binlog_pos"
  _to_crash "VALUES ('promote'"
  _to_crash "peer-sql: SELECT @@read_only;"
  # inside the undo
  _to_crash "SET GLOBAL read_only=OFF" "$lag"
  _to_crash "SET GLOBAL read_only=OFF" "$failed"
  cat "$TMP/matrix.log" >> "${HA_MATRIX_OUT:-/dev/null}"
}
test_planned_takeover_crash_after_request_keeps_local_down() {
  _to_crash "VALUES ('promote'"
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_eq "$(_writable "$TMP/order.log" 1)" 0
  assert_file "$HA_DIR/switch-intent"; assert_file "$HA_DIR/maintenance"
}
test_planned_takeover_crash_before_fence_resumes_local_primary() {
  _to_crash "peer-sql: SHOW SLAVE STATUS"
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_eq "$(_writable "$TMP/order.log" 1)" 1
  [ ! -e "$HA_DIR/maintenance" ]; [ ! -e "$HA_DIR/switch-intent" ]
}
