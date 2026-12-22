# Tests for deploy/ha/repl-seed.sh and repl-monitor.sh.
_repl_env() { # [site]
  export HA_DIR="$TMP/ha"; mkdir -p "$HA_DIR"
  cat > "$TMP/ha.env" <<EOT
HA_SITE=${1:-vps}
HA_DIR=$HA_DIR
COMPOSE_DIR=$TMP/compose
DB_CONTAINER=golden-db
RADIUS_CONTAINER=golden-radius
MT_URL=https://10.0.0.1
MT_USER=ha
MT_PASS=secret
MT_PINNED_KEY=abc123
HA_ADMIN_PASSWORD=adminpw
REPL_GOLDEN_PASSWORD=replpw
RESYNC_GOLDEN_PASSWORD=resyncpw
EOT
  _ha_compose_fixture
  export HA_ENV="$TMP/ha.env"
}
_status() { # io sql lag
  printf '*************************** 1. row ***************************\n Slave_IO_Running: %s\n Slave_SQL_Running: %s\n Seconds_Behind_Master: %s\n' "$1" "$2" "$3" > "$TMP/stub.docker.out"
}
# 1st docker call = peer pre-check (read_only, gtid, server_id 10), 2nd = local @@server_id (20)
_peer_ok() { printf '0\t\t10\n' > "$TMP/stub.docker.out.1"; echo 20 > "$TMP/stub.docker.out.2"; }
SEED="$REPO_ROOT/deploy/ha/repl-seed.sh"
MON="$REPO_ROOT/deploy/ha/repl-monitor.sh"

test_seed_refuses_when_role_primary() {
  _repl_env; use_stubs; echo primary > "$HA_DIR/role"
  rc=0; out="$(bash "$SEED" --from-peer 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "refusing to overwrite a primary"
  [ ! -e "$TMP/calls.log" ]
  assert_eq "$(cat "$HA_DIR/role")" primary
}
test_seed_change_master_uses_gtid_and_ssl() {
  _repl_env vps; use_stubs; echo fenced > "$HA_DIR/role"
  out="$(bash "$SEED" --from-peer --dry-run 2>&1)"
  assert_contains "$out" "CHANGE MASTER TO"
  assert_contains "$out" "MASTER_HOST='172.30.0.1'"
  assert_contains "$out" "MASTER_PORT=3307"
  assert_contains "$out" "MASTER_USER='repl_golden'"
  assert_contains "$out" "MASTER_USE_GTID=slave_pos"
  assert_contains "$out" "MASTER_SSL=1"
  assert_contains "$out" "START SLAVE"
  assert_contains "$out" "--single-transaction --gtid --master-data=1 --routines --triggers --events --databases airlink_golden"
  assert_contains "$out" "RESET MASTER"
  assert_not_contains "$out" replpw
  assert_not_contains "$out" resyncpw
  [ ! -e "$TMP/calls.log" ]
  assert_eq "$(cat "$HA_DIR/role")" fenced
}
test_seed_dry_run_uses_peer_override_and_local_default() {
  _repl_env local; use_stubs; echo standby > "$HA_DIR/role"
  out="$(bash "$SEED" --from-peer --dry-run 2>&1)"
  assert_contains "$out" "MASTER_HOST='172.21.0.1'"
  assert_contains "$out" "MASTER_PORT=3308"
  out="$(PEER_DB_HOST=pri PEER_DB_PORT=3306 bash "$SEED" --from-peer --dry-run 2>&1)"
  assert_contains "$out" "MASTER_HOST='pri'"
  assert_contains "$out" "MASTER_PORT=3306"
}
test_seed_runs_and_sets_role() {
  _repl_env vps; use_stubs; echo fenced > "$HA_DIR/role"
  _status Yes Yes 0; _peer_ok
  SEED_POLL=0 bash "$SEED" --from-peer >/dev/null 2>&1
  assert_eq "$(cat "$HA_DIR/role")" secondary
  c="$(cat "$TMP/calls.log")"
  assert_contains "$c" "mariadb-dump"
  assert_not_contains "$c" resyncpw
  assert_not_contains "$c" replpw
}
test_seed_failure_alerts_and_keeps_role() {
  _repl_env vps; use_stubs; echo fenced > "$HA_DIR/role"
  _status Yes No 5; _peer_ok
  rc=0; SEED_TIMEOUT=0 SEED_POLL=0 bash "$SEED" --from-peer >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" crit
}

test_seed_refuses_unknown_role_without_initial() {
  _repl_env; use_stubs
  rc=0; out="$(bash "$SEED" --from-peer 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "--initial"
  [ ! -e "$TMP/calls.log" ]
}
test_seed_allows_unknown_with_initial() {
  _repl_env; use_stubs; _status Yes Yes 0; _peer_ok
  SEED_POLL=0 bash "$SEED" --from-peer --initial >/dev/null 2>&1
  assert_eq "$(cat "$HA_DIR/role")" secondary
}
test_seed_refuses_primary_even_with_initial() {
  _repl_env; use_stubs; echo primary > "$HA_DIR/role"
  rc=0; out="$(bash "$SEED" --from-peer --initial 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "refusing to overwrite a primary"
  [ ! -e "$TMP/calls.log" ]
}
test_seed_aborts_before_reset_when_peer_unreachable() {
  _repl_env; use_stubs; echo fenced > "$HA_DIR/role"
  echo 1 > "$TMP/stub.docker.rc.1"
  rc=0; bash "$SEED" --from-peer >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(wc -l < "$TMP/calls.log")" 1
  assert_not_contains "$(cat "$TMP/docker.stdin")" "RESET MASTER"
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" crit
  assert_eq "$(cat "$HA_DIR/role")" fenced
}
test_seed_aborts_when_peer_read_only() {
  _repl_env; use_stubs; echo fenced > "$HA_DIR/role"
  printf '1\t\n' > "$TMP/stub.docker.out.1"
  rc=0; bash "$SEED" --from-peer >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(wc -l < "$TMP/calls.log")" 1
  assert_not_contains "$(cat "$TMP/docker.stdin")" "RESET MASTER"
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" crit
}

test_monitor_alerts_after_five_bad_runs_only() {
  _repl_env; use_stubs; echo standby > "$HA_DIR/role"
  _status Yes No 0
  for i in 1 2 3 4; do bash "$MON" >/dev/null 2>&1; done
  [ ! -s "$HA_DIR/ha-alerts.log" ]
  bash "$MON" >/dev/null 2>&1
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" crit
  assert_eq "$(cat "$HA_DIR/repl-monitor.count")" 5
}
test_monitor_lag_over_300_and_null_are_bad() {
  _repl_env; use_stubs; echo secondary > "$HA_DIR/role"
  _status Yes Yes 301; bash "$MON" >/dev/null 2>&1
  assert_eq "$(cat "$HA_DIR/repl-monitor.count")" 1
  _status Yes Yes NULL; bash "$MON" >/dev/null 2>&1
  assert_eq "$(cat "$HA_DIR/repl-monitor.count")" 2
  _status Yes Yes 300; bash "$MON" >/dev/null 2>&1
  assert_eq "$(cat "$HA_DIR/repl-monitor.count")" 0
}
test_monitor_resets_counter_on_good_run() {
  _repl_env; use_stubs; echo secondary > "$HA_DIR/role"
  _status No Yes 0
  for i in 1 2 3 4; do bash "$MON" >/dev/null 2>&1; done
  _status Yes Yes 2
  bash "$MON" >/dev/null 2>&1
  assert_eq "$(cat "$HA_DIR/repl-monitor.count")" 0
  _status No Yes 0
  bash "$MON" >/dev/null 2>&1
  [ ! -s "$HA_DIR/ha-alerts.log" ]
}
test_monitor_writes_repl_json() {
  _repl_env; use_stubs; echo secondary > "$HA_DIR/role"
  _status Yes Yes 7
  bash "$MON" >/dev/null 2>&1
  source "$REPO_ROOT/deploy/ha/lib/ha.sh"
  assert_eq "$(ha_json_get "$HA_DIR/repl.json" lag_s)" 7
  assert_eq "$(ha_json_get "$HA_DIR/repl.json" io)" Yes
  assert_eq "$(ha_json_get "$HA_DIR/repl.json" sql)" Yes
  [ -n "$(ha_json_get "$HA_DIR/repl.json" checked_at)" ]
  ls "$HA_DIR" | grep -q 'repl.json.tmp' && return 1
  return 0
}
test_monitor_silent_when_not_a_replica() {
  _repl_env; use_stubs; echo primary > "$HA_DIR/role"; echo 3 > "$HA_DIR/repl-monitor.count"
  _status No No NULL
  out="$(bash "$MON" 2>&1)"
  assert_eq "$out" ""
  assert_eq "$(cat "$HA_DIR/repl-monitor.count")" 0
  [ ! -e "$TMP/calls.log" ]
}
test_install_registers_repl_monitor_units() {
  for s in local vps; do
    out="$(bash "$REPO_ROOT/deploy/ha/install-ha.sh" --site $s --dry-run --enable 2>&1)"
    assert_contains "$out" "/etc/systemd/system/golden-repl-monitor.timer"
    assert_contains "$out" "+ systemctl enable --now golden-repl-monitor.timer"
  done
  u="$REPO_ROOT/deploy/ha/systemd"
  grep -qF 'ExecStart=/opt/golden-ha/deploy/ha/repl-monitor.sh' "$u/golden-repl-monitor.service"
  grep -qF 'OnUnitActiveSec=60s' "$u/golden-repl-monitor.timer"
  grep -qF 'OnBootSec=60s' "$u/golden-repl-monitor.timer"
}

test_seed_refuses_same_server_id_before_reset() {
  # Both servers booted golden-primary.cnf (server_id=10): START SLAVE would fail 1593 after the wipe.
  _repl_env vps; use_stubs; echo fenced > "$HA_DIR/role"
  printf '0\t\t10\n' > "$TMP/stub.docker.out.1"; echo 10 > "$TMP/stub.docker.out.2"
  rc=0; out="$(bash "$SEED" --from-peer 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "both have server_id=10"
  assert_contains "$out" "GOLDEN_DB_CNF"
  assert_eq "$(wc -l < "$TMP/calls.log")" 2
  assert_not_contains "$(cat "$TMP/docker.stdin.all")" "RESET MASTER"
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" crit
}
test_seed_refuses_unreadable_server_id() {
  _repl_env vps; use_stubs; echo fenced > "$HA_DIR/role"
  printf '0\t\t\n' > "$TMP/stub.docker.out.1"; echo 20 > "$TMP/stub.docker.out.2"
  rc=0; out="$(bash "$SEED" --from-peer 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "cannot read server_id"
  assert_not_contains "$(cat "$TMP/docker.stdin.all")" "RESET MASTER"
}
test_seed_peer_precheck_asks_server_id() {
  _repl_env vps; use_stubs; echo fenced > "$HA_DIR/role"
  _status Yes Yes 0; _peer_ok
  SEED_POLL=0 bash "$SEED" --from-peer >/dev/null 2>&1
  assert_contains "$(head -1 "$TMP/docker.stdin.all")" "@@server_id"
  assert_contains "$(bash "$SEED" --from-peer --dry-run 2>&1)" "must differ from the peer's"
}
