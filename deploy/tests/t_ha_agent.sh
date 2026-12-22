# Tests for deploy/ha/ha-agent.sh (request file and peer requests). Fakes only.
. "$TESTS_DIR/ha_fakes.sh"
AGENT="$REPO_ROOT/deploy/ha/ha-agent.sh"
_NONCE=6f1c2a8e-3b4d-4e5f-9a0b-1c2d3e4f5a6b

# _agent_env <site> <marker>: fake switch scripts record their args and the nonce they were given.
_agent_env() {
  _ha_test_env "$1" "$2"
  if [ "$1" = vps ]; then _fakes_install vps; else _fakes_install local 172.16.17.17; fi
  for s in failback takeover promote; do
    cat > "$TMP/bin/fake-$s" <<EOT
#!/usr/bin/env bash
echo "fake-$s \$* nonce=\${HA_NONCE:-}" >> "$TMP/order.log"
exit \$(cat "$TMP/$s.rc" 2>/dev/null || echo 0)
EOT
    chmod +x "$TMP/bin/fake-$s"
  done
  export HA_FAILBACK_CMD="$TMP/bin/fake-failback" HA_TAKEOVER_CMD="$TMP/bin/fake-takeover" \
         HA_PROMOTE_CMD="$TMP/bin/fake-promote" HA_AGENT_LOCK_WAIT=0
  # Preflight answers: everything ready.
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.node_state*' 0 standby
  _rule db.rules '*' 'peer-sql: SHOW SLAVE STATUS*' 0 "$_SLAVE_OK"
  _rule db.rules '*' 'local-sql: *FROM golden_ha.orphans WHERE reviewed_at IS NULL*' 0 0
}
# _req <action> [age-seconds] [nonce]
_req() {
  local at; at="$(date -u -d "-${2:-5} seconds" +%Y-%m-%dT%H:%M:%SZ)"
  printf '{"action":"%s","requested_by":"admin","requested_at":"%s","nonce":"%s"}\n' "$1" "$at" "${3:-$_NONCE}" \
    > "$HA_DIR/requests/ha-request.json"
}
_agent_run() { local rc=0; bash "$AGENT" "$@" >"$TMP/agent.out" 2>&1 </dev/null || rc=$?; echo "$rc" > "$TMP/agent.rc"; return 0; }
# A rejected request: status failed with the reason, nothing run, request file moved aside.
_assert_rejected() { # reason-substring
  assert_eq "$(_status_field state)" failed
  assert_contains "$(_status_field message)" "$1"
  assert_not_contains "$(_ol)" "fake-"
  [ ! -e "$HA_DIR/requests/ha-request.json" ] || { echo "    request file left in place"; return 1; }
  assert_file "$HA_DIR/ha-request.last.json"
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "rejected"
}

test_agent_rejects_old_request() {
  _agent_env vps primary; _req switch_to_local 300
  _agent_run
  _assert_rejected "older than 120"
  assert_eq "$(_status_field nonce)" "$_NONCE"
}
test_agent_rejects_reused_nonce() {
  _agent_env vps primary; _req switch_to_local
  echo "$_NONCE" > "$HA_DIR/nonces.log"
  _agent_run
  _assert_rejected "nonce already used"
}
test_agent_rejects_unknown_action() {
  _agent_env vps primary; _req reboot_everything
  _agent_run
  _assert_rejected "unknown action"
}
test_agent_rejects_malformed_request() {
  _agent_env vps primary
  echo 'not json' > "$HA_DIR/requests/ha-request.json"
  _agent_run
  _assert_rejected "malformed"
}
test_agent_rejects_symlink_request() {
  _agent_env vps primary
  echo 'secret' > "$TMP/target.json"
  ln -s "$TMP/target.json" "$HA_DIR/requests/ha-request.json"
  _agent_run
  assert_eq "$(_status_field state)" failed
  assert_contains "$(_status_field message)" "not a regular file"
  assert_not_contains "$(_ol)" "fake-"
  [ ! -e "$HA_DIR/requests/ha-request.json" ] && [ ! -L "$HA_DIR/requests/ha-request.json" ]
  assert_eq "$(cat "$TMP/target.json")" secret
}
test_agent_rejects_directory_request() {
  _agent_env vps primary
  mkdir "$HA_DIR/requests/ha-request.json"
  _agent_run
  assert_contains "$(_status_field message)" "not a regular file"
  rmdir "$HA_DIR/requests/ha-request.json" 2>/dev/null || true
}
test_agent_rejects_switch_to_local_on_local_site() {
  _agent_env local primary; _req switch_to_local
  _agent_run
  _assert_rejected "not valid on this site"
}
test_agent_rejects_take_over_on_vps_and_when_not_primary() {
  _agent_env vps primary; _req take_over
  _agent_run
  _assert_rejected "not valid on this site"
  rm -rf "$TMP/ha" "$TMP/bin"; _agent_env vps secondary; _req switch_to_local
  _agent_run
  _assert_rejected "not valid on this site"
}
test_agent_preflight_requires_reviewed_orphans() {
  _agent_env vps primary; _req switch_to_local
  _rule db.rules '*' 'local-sql: *FROM golden_ha.orphans WHERE reviewed_at IS NULL*' 0 2
  _agent_run
  _assert_rejected "orphan"
}
test_agent_preflight_requires_local_standby_lag0_and_mikrotik() {
  _agent_env vps primary; _req switch_to_local
  _rule db.rules '*' 'peer-sql: *FROM golden_ha.node_state*' 0 fenced
  _agent_run; _assert_rejected "standby"
  rm -rf "$TMP/ha" "$TMP/bin"; _agent_env vps primary; _req switch_to_local
  _rule db.rules '*' 'peer-sql: SHOW SLAVE STATUS*' 0 "$(_slave_status Yes Yes 4)"
  _agent_run; _assert_rejected "lag"
  rm -rf "$TMP/ha" "$TMP/bin"; _agent_env vps primary; _req switch_to_local
  _rule db.rules '*' 'peer-sql: *' 1 ''
  _agent_run; _assert_rejected "Local"
  rm -rf "$TMP/ha" "$TMP/bin"; _agent_env vps primary; _req switch_to_local
  touch "$TMP/mt.down"
  _agent_run; _assert_rejected "MikroTik"
  rm -rf "$TMP/ha" "$TMP/bin"; _agent_env vps primary; _req switch_to_local
  echo local > "$TMP/mt.first"
  _agent_run; _assert_rejected "MikroTik"
}
test_agent_runs_failback_and_records_nonce() {
  _agent_env vps primary; _req switch_to_local
  _agent_run
  assert_contains "$(_ol)" "fake-failback  nonce=$_NONCE"
  assert_eq "$(cat "$HA_DIR/nonces.log")" "$_NONCE"
  assert_eq "$(_status_field state)" done
  [ ! -e "$HA_DIR/requests/ha-request.json" ]
  assert_file "$HA_DIR/ha-request.last.json"
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "switch_to_local requested by admin"
  # The same file again: rejected as a replay.
  mv "$HA_DIR/ha-request.last.json" "$HA_DIR/requests/ha-request.json"
  _agent_run
  assert_contains "$(_status_field message)" "nonce already used"
  assert_eq "$(grep -c fake-failback "$TMP/order.log")" 1
}
test_agent_switch_failure_is_reported() {
  _agent_env vps primary; _req switch_to_local
  echo 1 > "$TMP/failback.rc"
  _agent_run
  assert_eq "$(_status_field state)" failed
  rm -rf "$TMP/ha" "$TMP/bin"; _agent_env vps primary; _req switch_to_local
  echo 3 > "$TMP/failback.rc"
  _agent_run
  assert_eq "$(_status_field state)" failed
  assert_contains "$(_status_field message)" "manual"
}
test_agent_abnormal_exit_alerts_crit() {
  for rc in 3 137; do
    rm -rf "$TMP/ha" "$TMP/bin"; _agent_env vps primary; _req switch_to_local
    echo "$rc" > "$TMP/failback.rc"
    _agent_run
    assert_contains "$(_alerts)" "crit switch_to_local ended abnormally (exit $rc)"
    assert_eq "$(_status_field state)" failed
  done
  rm -rf "$TMP/ha" "$TMP/bin"; _agent_env vps primary; _req switch_to_local
  echo 1 > "$TMP/failback.rc"
  _agent_run
  assert_not_contains "$(_alerts)" "abnormally"
}
test_agent_take_over_preflight_requires_current_vps_replica() {
  _agent_env local primary; _req take_over
  _rule db.rules '*' 'peer-sql: SHOW SLAVE STATUS*' 0 "$(_slave_status Yes No 0)"
  _agent_run
  _assert_rejected "VPS replica"
}
test_agent_runs_take_over() {
  _agent_env local primary; _req take_over
  _agent_run
  assert_contains "$(_ol)" "fake-takeover  nonce=$_NONCE"
  assert_eq "$(_status_field state)" done
}
test_agent_no_request_file_is_noop() {
  _agent_env vps primary
  _agent_run
  assert_eq "$(cat "$TMP/agent.rc")" 0
  [ ! -e "$HA_DIR/ha-status.json" ]
}
test_agent_busy_lock_leaves_status_alone() {
  _agent_env vps primary; _req switch_to_local
  echo '{"state":"running","step":"4","message":"x","nonce":"other","updated_at":"t"}' > "$HA_DIR/ha-status.json"
  exec 8>"$HA_DIR/agent.lock"; flock -n 8
  _agent_run
  exec 8>&-
  assert_eq "$(_status_field nonce)" other
  assert_not_contains "$(_ol)" "fake-"
  [ ! -e "$HA_DIR/requests/ha-request.json" ]
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "busy"
}
test_agent_dry_run_runs_script_dry_and_records_nothing() {
  _agent_env vps primary; _req switch_to_local
  _agent_run --dry-run
  assert_contains "$(_ol)" "fake-failback --dry-run"
  [ ! -e "$HA_DIR/nonces.log" ]
  [ ! -e "$HA_DIR/ha-status.json" ]
  assert_file "$HA_DIR/requests/ha-request.json"
  assert_contains "$(cat "$TMP/agent.out")" DRY
}

# --- Peer requests ---------------------------------------------------------------------------------
# _pending <id> <action> <age-seconds>: the next SELECT of a pending row answers it once.
_pending() { _rule db.rules 1 'local-sql: *FROM golden_ha.peer_requests WHERE done_at IS NULL*' 0 "$1\\t$2\\t$3"; }
_sqlall() { grep -- '-sql: ' "$TMP/order.log" || true; }

test_peer_request_become_primary_sets_desired_role() {
  _agent_env local standby
  _rule db.rules '*' 'local-sql: SHOW SLAVE STATUS*' 0 "$_SLAVE_OK"
  touch "$HA_DIR/maintenance"
  _pending 5 become_primary 3
  _agent_run --peer-requests
  _before 'local-sql: STOP SLAVE; RESET SLAVE ALL;' "UPDATE golden_ha.node_state SET desired_role='primary'"
  _before "UPDATE golden_ha.node_state SET desired_role='primary', desired_at=NOW() WHERE id=1;" "done_at=NOW(), result='ok' WHERE id=5"
  assert_contains "$(grep "desired_role='primary'" "$TMP/order.log")" "sql_log_bin=0"
  assert_contains "$(grep "WHERE id=5" "$TMP/order.log")" "sql_log_bin=0"
  assert_not_contains "$(_ol)" "read_only=OFF"
  [ ! -e "$HA_DIR/maintenance" ]
  assert_eq "$(cat "$HA_DIR/role")" standby          # the guard does the rest
}
test_peer_request_become_primary_refused_unless_standby() {
  _agent_env local fenced
  _pending 5 become_primary 3
  _agent_run --peer-requests
  assert_not_contains "$(_ol)" "STOP SLAVE"
  assert_not_contains "$(_ol)" "desired_role='primary'"
  assert_contains "$(grep 'WHERE id=5' "$TMP/order.log")" "result='refused: role is fenced'"
}
test_peer_request_expired_is_not_run() {
  _agent_env local standby
  _pending 9 become_primary 121
  _agent_run --peer-requests
  assert_contains "$(grep 'WHERE id=9' "$TMP/order.log")" "result='expired'"
  assert_not_contains "$(_ol)" "STOP SLAVE"
  assert_not_contains "$(_ol)" "desired_role"
}
test_peer_request_resume_replica() {
  _agent_env local standby
  _pending 6 resume_replica 2
  _agent_run --peer-requests
  _before "desired_role=NULL, desired_at=NULL" 'CHANGE MASTER TO'
  _before 'SET GLOBAL read_only=ON' 'CHANGE MASTER TO'
  _before 'CHANGE MASTER TO' "result='ok' WHERE id=6"
  c="$(grep 'CHANGE MASTER' "$TMP/order.log")"
  assert_contains "$c" "MASTER_HOST='172.21.0.1', MASTER_PORT=3308"
  assert_contains "$c" "MASTER_USE_GTID=slave_pos, MASTER_SSL=1"
  assert_contains "$c" "START SLAVE"
  assert_not_contains "$(cat "$TMP/calls.log")" replpw
  # The guard lock was released afterwards: the guard acts again.
  before=$(wc -l < "$TMP/order.log")
  bash "$REPO_ROOT/deploy/ha/role-guard.sh" >/dev/null 2>&1
  [ "$(wc -l < "$TMP/order.log")" -gt "$before" ] || { echo "    guard still locked out"; return 1; }
}
test_peer_request_resume_replica_refuses_when_local_primary() {
  _agent_env local primary
  _pending 6 resume_replica 2
  _agent_run --peer-requests
  assert_not_contains "$(_ol)" "CHANGE MASTER"
  assert_contains "$(grep 'WHERE id=6' "$TMP/order.log")" "result='refused: local is primary'"
}
test_peer_request_resume_replica_waits_for_guard_lock() {
  _agent_env local standby
  _pending 6 resume_replica 2
  exec 8>"$HA_DIR/role-guard.lock"; flock -n 8
  _agent_run --peer-requests
  exec 8>&-
  assert_not_contains "$(_ol)" "CHANGE MASTER"
  assert_not_contains "$(_ol)" "desired_role"
  assert_contains "$(grep 'WHERE id=6' "$TMP/order.log")" "result='error: role guard busy'"
}
test_peer_request_read_only_on() {
  _agent_env local primary
  _pending 4 read_only_on 1
  _agent_run --peer-requests
  _before 'SET GLOBAL read_only=ON' "result='ok' WHERE id=4"
}
test_peer_request_promote_runs_promote_vps() {
  _agent_env vps secondary
  _pending 11 promote 10
  _agent_run --peer-requests
  _before 'fake-promote --reason planned' "result='ok' WHERE id=11"
  rm -rf "$TMP/ha" "$TMP/bin"; _agent_env vps secondary; echo 1 > "$TMP/promote.rc"
  _pending 11 promote 10
  _agent_run --peer-requests
  assert_contains "$(grep 'WHERE id=11' "$TMP/order.log")" "result='error: promote-vps exit 1'"
}
test_peer_request_wrong_site_or_unknown_action() {
  _agent_env vps secondary
  _pending 3 become_primary 1
  _pending 4 drop_database 1
  _agent_run --peer-requests
  assert_contains "$(grep 'WHERE id=3' "$TMP/order.log")" "result='error: become_primary is not valid on vps'"
  assert_contains "$(grep 'WHERE id=4' "$TMP/order.log")" "result='error: unknown action'"
  assert_not_contains "$(_ol)" "STOP SLAVE"
}
test_peer_requests_oldest_first_one_at_a_time() {
  _agent_env local standby
  _rule db.rules '*' 'local-sql: SHOW SLAVE STATUS*' 0 "$_SLAVE_OK"
  _pending 8 read_only_on 1
  _pending 7 become_primary 2     # the last rule wins first: id 7 is answered first
  _agent_run --peer-requests
  assert_contains "$(grep 'WHERE done_at IS NULL' "$TMP/order.log" | head -n1)" "ORDER BY id LIMIT 1"
  _before "WHERE id=7" "WHERE id=8"
  _before "result='ok' WHERE id=7" 'SET GLOBAL read_only=ON'
}
test_peer_requests_lock_held_is_noop() {
  _agent_env local standby
  _pending 5 become_primary 3
  exec 8>"$HA_DIR/agent.lock"; flock -n 8
  _agent_run --peer-requests
  exec 8>&-
  assert_eq "$(cat "$TMP/agent.rc")" 0
  assert_eq "$(_ol)" ""
}
test_peer_requests_dry_run_changes_nothing() {
  _agent_env local standby
  _pending 5 become_primary 3
  _agent_run --peer-requests --dry-run
  assert_not_contains "$(_ol)" "UPDATE"
  assert_not_contains "$(_ol)" "STOP SLAVE"
  assert_contains "$(cat "$TMP/agent.out")" "DRY"
}
test_agent_units() {
  p="$REPO_ROOT/deploy/ha/systemd/golden-ha-agent.path"; s="$REPO_ROOT/deploy/ha/systemd/golden-ha-agent.service"
  assert_contains "$(cat "$p")" "PathChanged=/var/lib/golden-ha/requests/ha-request.json"
  assert_contains "$(cat "$p")" "Unit=golden-ha-agent.service"
  assert_contains "$(cat "$s")" "Type=oneshot"
  assert_contains "$(cat "$s")" "ExecStart=/opt/golden-ha/deploy/ha/ha-agent.sh"
  t="$(sed -n 's/^TimeoutStartSec=//p' "$s")"
  [ "$t" -ge 1500 ] || { echo "    TimeoutStartSec $t too short for a planned takeover"; return 1; }
}
test_peer_request_late_become_primary_after_resume_expires() {
  # Undone fail-back: resume_replica ran; a become_primary row that only arrives now is too old to run.
  _agent_env local standby
  _pending 12 become_primary 130
  _agent_run --peer-requests
  assert_contains "$(grep 'WHERE id=12' "$TMP/order.log")" "result='expired'"
  assert_not_contains "$(_ol)" "desired_role='primary'"
  assert_not_contains "$(_ol)" "STOP SLAVE"
}
