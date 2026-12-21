# Tests for deploy/ha/resync-local.sh (stubs only; resync must never run outside the harness).
RESYNC="$REPO_ROOT/deploy/ha/resync-local.sh"

# docker call order in a run with orphans:
#   1 VPS takeover position   2 local @@gtid_binlog_pos   3 binlog dir + SHOW BINARY LOGS
#   4 mariadb-binlog          5 VPS insert + sha check     (then the seed command)
_resync_env() { # role
  export HA_DIR="$TMP/ha"; mkdir -p "$HA_DIR"
  cat > "$TMP/ha.env" <<EOT
HA_SITE=local
HA_DIR=$HA_DIR
COMPOSE_DIR=$TMP/compose
DB_CONTAINER=golden-db
RADIUS_CONTAINER=golden-radius
MT_URL=https://10.0.0.1
MT_USER=ha
MT_PASS=secret
MT_PINNED_KEY=abc123
HA_ADMIN_PASSWORD=adminpw
BACKUP_DIR=$TMP/backups
EOT
  export HA_ENV="$TMP/ha.env"
  [ -n "$1" ] && echo "$1" > "$HA_DIR/role"
  cat > "$TMP/fake-seed" <<EOT
#!/usr/bin/env bash
echo "fake-seed \$* role=\$(cat $HA_DIR/role)" >> "$TMP/order.log"
[ -f "$TMP/seed.rc" ] && exit "\$(cat $TMP/seed.rc)"
echo standby > "$HA_DIR/role"
EOT
  chmod +x "$TMP/fake-seed"; export HA_SEED_CMD="$TMP/fake-seed"
  use_stubs
}
_resync_positions() { # takeover-pos local-pos
  echo "$1" > "$TMP/stub.docker.out.1"
  echo "$2" > "$TMP/stub.docker.out.2"
}
_resync_orphans_ok() { # binlog body for 0-10-120 .. 0-10-123
  printf '/var/lib/mysql/golden-bin\ngolden-bin.000001\t517\ngolden-bin.000002\t2125\n' > "$TMP/stub.docker.out.3"
  cat > "$TMP/stub.docker.out.4" <<'EOT'
#261221 21:07:46 server id 10  end_log_pos 1265 CRC32 0xe7282828 	GTID 0-10-121 trans thread_id=8
### INSERT INTO `airlink_golden`.`t`
#261221 21:07:46 server id 10  end_log_pos 1486 CRC32 0x1290f4dc 	GTID 0-10-122 trans thread_id=9
### INSERT INTO `airlink_golden`.`t`
#261221 21:07:46 server id 10  end_log_pos 1931 CRC32 0x20c42c4e 	GTID 0-10-123 trans thread_id=11
### INSERT INTO `airlink_golden`.`t`
EOT
  echo 1 > "$TMP/stub.docker.out.5"
}
_resync_run() { bash "$RESYNC" "$@" >"$TMP/resync.out" 2>&1; }
_rlog() { cat "$TMP/order.log" 2>/dev/null || true; }
_ralerts() { cat "$HA_DIR/ha-alerts.log" 2>/dev/null || true; }
_rpos() { grep -n -F -- "$1" "$TMP/order.log" | head -n1 | cut -d: -f1; }

test_resync_only_when_fenced() {
  for r in primary standby secondary ""; do
    rm -rf "$TMP/ha" "$TMP/order.log"
    _resync_env "$r"
    local rc=0; _resync_run || rc=$?
    [ "$rc" -ne 0 ] || { echo "    role '$r': expected refusal"; return 1; }
    [ ! -e "$TMP/order.log" ] || { echo "    role '$r': made calls"; cat "$TMP/order.log"; return 1; }
    if [ -n "$r" ]; then assert_eq "$(cat "$HA_DIR/role")" "$r"; else [ ! -e "$HA_DIR/role" ]; fi
  done
}
test_resync_refuses_on_vps() {
  _resync_env fenced
  sed -i 's/^HA_SITE=local/HA_SITE=vps/' "$TMP/ha.env"
  local rc=0; _resync_run || rc=$?
  [ "$rc" -ne 0 ]; [ ! -e "$TMP/order.log" ]
  assert_eq "$(cat "$HA_DIR/role")" fenced
}
test_resync_no_orphans_no_file_no_alert() {
  for pos in 0-10-123 0-10-125; do        # local M equal to, or behind, the takeover position N
    rm -rf "$TMP/ha" "$TMP/order.log" "$TMP/docker.count" "$TMP/docker.stdin.all" "$TMP/backups"
    _resync_env fenced; _resync_positions "$pos" 0-10-123
    _resync_run
    [ ! -e "$TMP/backups" ] || [ -z "$(ls -A "$TMP/backups")" ] || { echo "    orphan file written"; return 1; }
    assert_eq "$(_ralerts)" ""
    assert_not_contains "$(cat "$TMP/docker.stdin.all")" "golden_ha.orphans"
    assert_not_contains "$(_rlog)" "mariadb-binlog"
    assert_contains "$(_rlog)" "fake-seed --from-peer role=resyncing"
    assert_eq "$(cat "$HA_DIR/role")" standby
  done
}
test_resync_empty_local_binlog_is_no_orphans() {
  _resync_env fenced; _resync_positions 0-10-123 ""
  _resync_run
  assert_not_contains "$(_rlog)" "mariadb-binlog"
  assert_eq "$(cat "$HA_DIR/role")" standby
}
test_resync_orphan_range_uses_takeover_position() {
  _resync_env fenced; _resync_positions "1-7-55,0-10-120" "0-10-123,1-7-55"
  echo "HA_ALERT_WEBHOOK=https://hook.invalid/x" >> "$TMP/ha.env"
  _resync_run --dry-run
  o="$(cat "$TMP/resync.out")"
  assert_contains "$o" "--start-position=0-10-120 --stop-position=0-10-123"
  assert_contains "$o" "--database=airlink_golden"
  assert_contains "$o" "DRY: alert crit orphaned writes saved: orphaned-"
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_not_contains "$(_rlog)" "fake-seed"
  assert_not_contains "$(_rlog)" "mariadb-binlog"
  assert_not_contains "$(cat "$TMP/docker.stdin.all")" "INSERT"
  [ ! -e "$TMP/backups" ] || [ -z "$(ls -A "$TMP/backups")" ]
  [ ! -s "$HA_DIR/ha-alerts.log" ]; [ ! -e "$TMP/curl.args" ]
}
test_resync_orphan_row_inserted_on_vps() {
  _resync_env fenced; _resync_positions 0-10-120 0-10-123; _resync_orphans_ok
  _resync_run
  f="$(ls "$TMP"/backups/orphaned-*.sql)"
  name="$(basename "$f")"
  [[ "$name" =~ ^orphaned-[0-9]{8}-[0-9]{4}\.sql$ ]] || { echo "    bad name $name"; return 1; }
  assert_eq "$(stat -c %a "$f")" 600
  c="$(cat "$f")"
  assert_contains "$c" "0-10-120"; assert_contains "$c" "0-10-123"
  assert_contains "$c" "GTID 0-10-122 trans"
  body_sha="$(sed '1,/^-- end of header$/d' "$f" | sha256sum | cut -d' ' -f1)"
  assert_contains "$c" "sha256 $body_sha"
  # mariadb-binlog ran inside the DB container over its own binlogs.
  b="$(grep 'mariadb-binlog' "$TMP/order.log")"
  assert_contains "$b" "exec golden-db mariadb-binlog"
  assert_contains "$b" "--database=airlink_golden"
  assert_contains "$b" "--start-position=0-10-120 --stop-position=0-10-123"
  assert_contains "$b" "/var/lib/mysql/golden-bin.000001 /var/lib/mysql/golden-bin.000002"
  # Row on the VPS (peer, ha_admin, no binlog), content identical to the file.
  s="$(cat "$TMP/docker.stdin.all")"
  assert_contains "$s" "sql_log_bin=0; INSERT IGNORE INTO golden_ha.orphans (name, content) VALUES ('$name'"
  b64="$(sed -n "s/.*INSERT IGNORE INTO golden_ha.orphans (name, content) VALUES ('$name', CONVERT(FROM_BASE64('\([A-Za-z0-9+/=]*\)').*/\1/p" "$TMP/docker.stdin.all")"
  assert_eq "$(printf '%s' "$b64" | base64 -d | sha256sum)" "$(sha256sum < "$f")"
  assert_contains "$(_rlog)" "-h 172.21.0.1 -P 3308 -uha_admin"
  assert_contains "$(_ralerts)" "crit orphaned writes saved: $name"
  i="$(_rpos 'golden_ha.orphans')"; sd="$(_rpos 'fake-seed')"
  [ -n "$i" ] && [ -n "$sd" ] && [ "$i" -lt "$sd" ] || { echo "    insert must precede seed ($i/$sd)"; return 1; }
  assert_eq "$(cat "$HA_DIR/role")" standby
}
test_resync_failure_leaves_role_fenced_or_resyncing_and_alerts() {
  # (a) VPS insert fails: fenced, crit, no seed, no file left behind as if saved
  _resync_env fenced; _resync_positions 0-10-120 0-10-123; _resync_orphans_ok
  echo 1 > "$TMP/stub.docker.rc.5"
  local rc=0; _resync_run || rc=$?
  [ "$rc" -ne 0 ]
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_contains "$(_ralerts)" crit
  assert_not_contains "$(_rlog)" "fake-seed"
  # (b) extraction fails
  rm -rf "$TMP/ha" "$TMP/order.log" "$TMP/docker.count" "$TMP"/stub.docker.rc.* "$TMP/backups"
  _resync_env fenced; _resync_positions 0-10-120 0-10-123; _resync_orphans_ok
  echo 1 > "$TMP/stub.docker.rc.4"
  rc=0; _resync_run || rc=$?
  [ "$rc" -ne 0 ]
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_contains "$(_ralerts)" crit
  assert_not_contains "$(_rlog)" "golden_ha.orphans"
  assert_not_contains "$(_rlog)" "fake-seed"
  # (c) seed fails after the orphans are saved: resyncing, crit
  rm -rf "$TMP/ha" "$TMP/order.log" "$TMP/docker.count" "$TMP"/stub.docker.rc.* "$TMP/backups"
  _resync_env fenced; _resync_positions 0-10-120 0-10-123; _resync_orphans_ok
  echo 1 > "$TMP/seed.rc"
  rc=0; _resync_run || rc=$?
  [ "$rc" -ne 0 ]
  assert_eq "$(cat "$HA_DIR/role")" resyncing
  assert_contains "$(_ralerts)" "crit resync: repl-seed failed"
}
test_resync_sha_mismatch_on_vps_stops() {
  _resync_env fenced; _resync_positions 0-10-120 0-10-123; _resync_orphans_ok
  echo 0 > "$TMP/stub.docker.out.5"
  local rc=0; _resync_run || rc=$?
  [ "$rc" -ne 0 ]
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_contains "$(_ralerts)" crit
  assert_not_contains "$(_rlog)" "fake-seed"
}
test_resync_incomplete_extraction_stops() {
  # The first orphan GTID (0-10-121) is missing, e.g. its binlog was purged.
  _resync_env fenced; _resync_positions 0-10-120 0-10-123; _resync_orphans_ok
  sed -i '/GTID 0-10-121 /d' "$TMP/stub.docker.out.4"
  local rc=0; _resync_run || rc=$?
  [ "$rc" -ne 0 ]
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_contains "$(_ralerts)" crit
  assert_not_contains "$(cat "$TMP/docker.stdin.all")" "golden_ha.orphans"
  assert_not_contains "$(_rlog)" "fake-seed"
}
test_resync_takeover_missing_or_unparsable_stops() {
  for t in "" "NULL" "garbage" "0-30-120" "1-10-120" "0-10-x" "0-10-5,0-20-6"; do
    rm -rf "$TMP/ha" "$TMP/order.log" "$TMP/docker.count"
    _resync_env fenced; _resync_positions "$t" 0-10-123
    local rc=0; _resync_run || rc=$?
    [ "$rc" -ne 0 ] || { echo "    takeover '$t': expected failure"; return 1; }
    assert_eq "$(cat "$HA_DIR/role")" fenced
    assert_contains "$(_ralerts)" "crit resync: "
    assert_not_contains "$(_rlog)" "fake-seed"
    assert_not_contains "$(_rlog)" "mariadb-binlog"
  done
}
test_resync_peer_unreachable_stops() {
  _resync_env fenced; _resync_positions 0-10-120 0-10-123
  echo 1 > "$TMP/stub.docker.rc.1"
  local rc=0; _resync_run || rc=$?
  [ "$rc" -ne 0 ]
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_contains "$(_ralerts)" crit
  assert_not_contains "$(_rlog)" "fake-seed"
}
test_resync_local_position_from_other_server_stops() {
  _resync_env fenced; _resync_positions 0-10-120 0-30-130
  local rc=0; _resync_run || rc=$?
  [ "$rc" -ne 0 ]
  assert_eq "$(cat "$HA_DIR/role")" fenced
  assert_contains "$(_ralerts)" crit
  assert_not_contains "$(_rlog)" "fake-seed"
}
test_resync_failure_alert_deduped() {
  _resync_env fenced; _resync_positions "" 0-10-123
  _resync_run || true
  rm -f "$TMP/docker.count"; _resync_run || true
  assert_eq "$(grep -c 'crit resync: ' "$HA_DIR/ha-alerts.log")" 1
}
test_resync_rerun_after_seed_failure_only_reseeds() {
  _resync_env fenced; _resync_positions 0-10-120 0-10-123; _resync_orphans_ok
  echo 1 > "$TMP/seed.rc"
  _resync_run || true                      # orphans saved, seed failed: role resyncing
  assert_eq "$(cat "$HA_DIR/role")" resyncing
  rm -f "$TMP/seed.rc" "$TMP/docker.count" "$TMP/order.log" "$TMP/docker.stdin.all"
  _resync_run
  assert_eq "$(_rlog)" "fake-seed --from-peer role=resyncing"   # no docker call at all: straight to the seed
  assert_eq "$(grep -c 'orphaned writes saved' "$HA_DIR/ha-alerts.log")" 1
  assert_eq "$(ls "$TMP"/backups/orphaned-*.sql | wc -l)" 1
  assert_eq "$(cat "$HA_DIR/role")" standby
}
test_resync_from_resyncing_skips_orphans_even_if_local_ahead() {
  # After repl-seed's RESET MASTER / replicated VPS events the local position means nothing.
  _resync_env resyncing; _resync_positions 0-10-120 0-10-200; _resync_orphans_ok
  _resync_run
  assert_not_contains "$(_rlog)" "mariadb-binlog"
  assert_not_contains "$(cat "$TMP/docker.stdin.all" 2>/dev/null)" "golden_ha.orphans"
  assert_contains "$(_rlog)" "fake-seed --from-peer role=resyncing"
  [ ! -e "$TMP/backups" ] || [ -z "$(ls -A "$TMP/backups")" ]
  assert_eq "$(_ralerts)" ""
  assert_eq "$(cat "$HA_DIR/role")" standby
}
test_resync_lock_held_exits_zero() {
  _resync_env fenced
  exec 8>"$HA_DIR/resync.lock"; flock -n 8
  local rc=0; _resync_run || rc=$?
  exec 8>&-
  assert_eq "$rc" 0
  [ ! -e "$TMP/order.log" ]
}

# Revised ruling 3: domain-0 sequence numbers compared whatever the server id (10 or 20).
test_resync_takeover_from_vps_server_after_failback() {
  # Right after a fail-back the VPS last replicated one of its own transactions (0-20-N).
  _resync_env fenced; _resync_positions 0-20-120 0-10-123
  _resync_run --dry-run
  assert_contains "$(cat "$TMP/resync.out")" "--start-position=0-20-120 --stop-position=0-10-123"
  assert_eq "$(cat "$HA_DIR/role")" fenced
  rm -f "$TMP/docker.count" "$TMP/order.log"
  _resync_orphans_ok
  _resync_run
  assert_contains "$(grep mariadb-binlog "$TMP/order.log")" "--start-position=0-20-120 --stop-position=0-10-123"
  f="$(ls "$TMP"/backups/orphaned-*.sql)"
  assert_contains "$(_ralerts)" "crit orphaned writes saved: $(basename "$f")"
  assert_eq "$(cat "$HA_DIR/role")" standby
}
test_resync_failback_position_no_orphans_when_local_not_ahead() {
  _resync_env fenced; _resync_positions 0-20-123 0-10-123
  _resync_run
  assert_not_contains "$(_rlog)" "mariadb-binlog"
  assert_eq "$(_ralerts)" ""
  assert_eq "$(cat "$HA_DIR/role")" standby
}
# Concern 4: the insert committed on the VPS but the client timed out.
test_resync_insert_committed_but_timed_out_is_treated_as_saved() {
  _resync_env fenced; _resync_positions 0-10-120 0-10-123; _resync_orphans_ok
  echo 124 > "$TMP/stub.docker.rc.5"                 # timeout(1) exit after the commit
  local rc=0; _resync_run || rc=$?
  [ "$rc" -ne 0 ]; assert_eq "$(cat "$HA_DIR/role")" fenced
  name="$(basename "$(ls "$TMP"/backups/orphaned-*.sql)")"
  rm -f "$TMP/docker.count" "$TMP"/stub.docker.out.[345] "$TMP"/stub.docker.rc.* "$TMP/order.log" "$TMP/docker.stdin.all"
  echo 1 > "$TMP/stub.docker.out.3"                 # 3 = VPS: row with that name and sha exists
  _resync_run
  assert_contains "$(cat "$TMP/docker.stdin.all")" "WHERE name='$name' AND SHA2(content,256)="
  assert_not_contains "$(cat "$TMP/docker.stdin.all")" "INTO golden_ha.orphans"
  assert_not_contains "$(_rlog)" "mariadb-binlog"
  assert_eq "$(grep -c "orphaned writes saved: $name" "$HA_DIR/ha-alerts.log")" 1
  assert_eq "$(ls "$TMP"/backups/orphaned-*.sql | wc -l)" 1
  assert_eq "$(cat "$HA_DIR/role")" standby
}
test_resync_insert_retry_reuses_name_with_insert_ignore() {
  _resync_env fenced; _resync_positions 0-10-120 0-10-123; _resync_orphans_ok
  echo 1 > "$TMP/stub.docker.rc.5"                  # insert failed, nothing committed
  _resync_run || true
  name="$(basename "$(ls "$TMP"/backups/orphaned-*.sql)")"
  sed -i "s/ orphaned-[0-9-]*\.sql / orphaned-20000101-0000.sql /" "$HA_DIR/resync.orphans"   # a later minute
  name=orphaned-20000101-0000.sql
  rm -f "$TMP/docker.count" "$TMP"/stub.docker.rc.* "$TMP/order.log" "$TMP/docker.stdin.all"
  # 1 takeover 2 local 3 count=0 4 binlog list 5 mariadb-binlog 6 insert+sha
  mv "$TMP/stub.docker.out.5" "$TMP/stub.docker.out.6"; mv "$TMP/stub.docker.out.4" "$TMP/stub.docker.out.5"
  mv "$TMP/stub.docker.out.3" "$TMP/stub.docker.out.4"; echo 0 > "$TMP/stub.docker.out.3"
  _resync_run
  assert_contains "$(cat "$TMP/docker.stdin.all")" "INSERT IGNORE INTO golden_ha.orphans (name, content) VALUES ('$name'"
  assert_contains "$(_ralerts)" "orphaned writes saved: $name"
  assert_file "$TMP/backups/$name"
  assert_eq "$(cat "$HA_DIR/role")" standby
}
