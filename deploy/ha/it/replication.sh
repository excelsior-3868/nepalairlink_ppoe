#!/usr/bin/env bash
# Replication integration test. Runs on the Local server via run-on-local.sh (never on the VPS).
#   PHASE=pre   (default) everything that needs no seeding: cnf, read_only, golden_ha.sql, grants
#   PHASE=full  also the seeded replication assertions (needs deploy/ha/repl-seed.sh, Task 5)
# Containers: ha-itest-<run-id>-{primary,replica} on network ha-itest-<run-id>; no published ports;
# removed (with their anonymous volumes) by trap.
set -euo pipefail
ITEST_DIR="${ITEST_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
RUN_ID="${RUN_ID:-manual$$}"
PHASE="${PHASE:-pre}"
IMAGE="${IT_MARIADB_IMAGE:-mariadb:11}"
NET="ha-itest-$RUN_ID"
PRI="ha-itest-$RUN_ID-primary"
REP="ha-itest-$RUN_ID-replica"
CNF="$ITEST_DIR/docker/mariadb/conf.d"
ROOT_PW=itest-root; APP_PW=itest-app
export REPL_GOLDEN_PASSWORD=itest-repl HA_ADMIN_PASSWORD=itest-admin RESYNC_GOLDEN_PASSWORD=itest-resync
export DB_ROOT_PASSWORD="$ROOT_PW"

cleanup() {
  docker rm -f -v "$PRI" "$REP" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
eq()   { [ "$1" = "$2" ] || fail "$3: expected [$2] got [$1]"; echo "ok   $3"; }
has()  { case "$1" in *"$2"*) echo "ok   $3";; *) fail "$3: [$2] not in [$1]";; esac; }
q()    { docker exec -i "$1" mariadb -h127.0.0.1 -uroot -p"$ROOT_PW" -N -B -e "$2"; }
start() { # <container> <cnf>
  docker run -d --name "$1" --network "$NET" \
    -e MARIADB_ROOT_PASSWORD="$ROOT_PW" -e MARIADB_DATABASE=airlink_golden \
    -e MARIADB_USER=airlink -e MARIADB_PASSWORD="$APP_PW" \
    -v "$CNF/$2:/etc/mysql/conf.d/zz-golden-ha.cnf:ro" "$IMAGE" >/dev/null
}
wait_ready() {
  local i
  for i in $(seq 1 90); do
    q "$1" 'select 1' >/dev/null 2>&1 && return 0
    sleep 2
  done
  docker logs "$1" 2>&1 | tail -30 >&2; fail "$1 not ready"
}
apply_sql() { DB_CONTAINER="$1" bash "$ITEST_DIR/deploy/ha/apply-golden-ha-sql.sh"; }

docker network create "$NET" >/dev/null
start "$PRI" golden-primary.cnf
start "$REP" golden-replica.cnf
wait_ready "$PRI"; wait_ready "$REP"

echo "== cnf applied"
eq "$(q "$PRI" 'select @@server_id')" 10 "primary server_id"
eq "$(q "$REP" 'select @@server_id')" 20 "replica server_id"
for c in "$PRI" "$REP"; do
  eq "$(q "$c" 'select @@log_bin')" 1 "$c log_bin"
  eq "$(q "$c" 'select @@gtid_strict_mode')" 1 "$c gtid_strict_mode"
  eq "$(q "$c" 'select @@binlog_format')" ROW "$c binlog_format"
  eq "$(q "$c" 'select @@sync_binlog')" 1 "$c sync_binlog"
  eq "$(q "$c" 'select @@binlog_expire_logs_seconds')" 604800 "$c binlog_expire_logs_seconds"
  eq "$(q "$c" 'select @@log_slave_updates')" 1 "$c log_slave_updates"
  eq "$(q "$c" 'select @@slave_compressed_protocol')" 1 "$c slave_compressed_protocol"
done

echo "== read_only at boot and after restart"
eq "$(q "$PRI" 'select @@read_only')" 1 "primary read_only at boot"
eq "$(q "$REP" 'select @@read_only')" 1 "replica read_only at boot"
docker restart "$PRI" >/dev/null; wait_ready "$PRI"
eq "$(q "$PRI" 'select @@read_only')" 1 "primary read_only after restart"

echo "== golden_ha.sql idempotent"
apply_sql "$PRI" >/dev/null; apply_sql "$PRI" >/dev/null; apply_sql "$REP" >/dev/null
echo "ok   golden_ha.sql applied twice on primary, once on replica"
eq "$(q "$PRI" "select count(*) from information_schema.tables where table_schema='golden_ha'")" 4 "golden_ha tables"
eq "$(q "$PRI" "select count(*) from mysql.user where user in ('repl_golden','ha_admin','resync_golden')")" 3 "HA users exist"
g="$(q "$PRI" "show grants for 'repl_golden'@'%'")"
has "$g" "REPLICATION SLAVE ON *.*" "repl_golden grant"; has "$g" "REQUIRE SSL" "repl_golden REQUIRE SSL"
g="$(q "$PRI" "show grants for 'ha_admin'@'172.%'")"
for p in "SLAVE MONITOR" "REPLICATION SLAVE ADMIN" "READ_ONLY ADMIN" "BINLOG ADMIN" "SELECT, INSERT, UPDATE ON \`golden_ha\`.*"; do has "$g" "$p" "ha_admin $p"; done
case "$g" in *"REQUIRE SSL"*) fail "ha_admin must not require SSL";; esac
g="$(q "$PRI" "show grants for 'resync_golden'@'%'")"
for p in SELECT "SHOW VIEW" TRIGGER EVENT "LOCK TABLES" RELOAD "BINLOG MONITOR"; do has "$g" "$p" "resync_golden $p"; done
case "$g" in *"REQUIRE SSL"*) fail "resync_golden must not require SSL";; esac
g="$(q "$PRI" "show grants for 'airlink'@'%'")"
has "$g" "SELECT ON \`golden_ha\`.*" "airlink select golden_ha"
has "$g" "UPDATE (\`reviewed_at\`, \`reviewed_by\`) ON \`golden_ha\`.\`orphans\`" "airlink update orphans review columns"

echo "== airlink cannot write on a read_only server"
err="$(docker exec -i "$REP" mariadb -h127.0.0.1 -uairlink -p"$APP_PW" airlink_golden -e 'create table itest_t (i int)' 2>&1 || true)"
has "$err" "ERROR 1290" "airlink write refused with 1290"

echo "== ha_admin writes golden_ha on a read_only server without binlogging"
# Same mechanics as ha_peer_sql_nolog (MYSQL_PWD via exec env, SQL on stdin), from the primary container to the replica over the bridge (ha_admin is 172.% only).
before="$(q "$REP" 'select @@gtid_binlog_pos')"
printf '%s\n' "SET SESSION sql_log_bin=0; INSERT INTO golden_ha.peer_requests (action) VALUES ('itest')" \
  | MYSQL_PWD="$HA_ADMIN_PASSWORD" docker exec -i -e MYSQL_PWD "$PRI" mariadb -h "$REP" -uha_admin -N -B
eq "$(q "$REP" "select count(*) from golden_ha.peer_requests where action='itest'")" 1 "ha_admin insert on read_only replica"
eq "$(q "$REP" 'select @@gtid_binlog_pos')" "$before" "gtid_binlog_pos unchanged"

echo "== golden_ha excluded from replication"
eq "$(q "$REP" 'select @@replicate_do_db')" airlink_golden "replica replicate_do_db"

if [ "$PHASE" = full ]; then
  echo "== seeded replication (repl-seed.sh on the replica, peer = primary container)"
  [ -f "$ITEST_DIR/deploy/ha/repl-seed.sh" ] || fail "PHASE=full requires deploy/ha/repl-seed.sh"
  HA_TMP="$(mktemp -d "$ITEST_DIR/ha-state.XXXXXX")"
  trap 'rm -rf "$HA_TMP"; cleanup' EXIT
  cat > "$HA_TMP/ha.env" <<EOF_ENV
HA_SITE=vps
HA_DIR=$HA_TMP
COMPOSE_DIR=$HA_TMP
COMPOSE_FILE=docker-compose.golden.yml
DB_CONTAINER=$REP
RADIUS_CONTAINER=none
MT_URL=https://127.0.0.1
MT_USER=none
MT_PASS=none
MT_PINNED_KEY=none
PEER_DB_HOST=$PRI
PEER_DB_PORT=3306
REPL_GOLDEN_PASSWORD=$REPL_GOLDEN_PASSWORD
HA_ADMIN_PASSWORD=$HA_ADMIN_PASSWORD
RESYNC_GOLDEN_PASSWORD=$RESYNC_GOLDEN_PASSWORD
EOF_ENV
  # A row that exists before seeding must arrive through the dump.
  q "$PRI" "set global read_only=0"
  q "$PRI" "create table airlink_golden.itest_pre (i int primary key)"; q "$PRI" "insert into airlink_golden.itest_pre values (1)"
  echo fenced > "$HA_TMP/role"
  HA_ENV="$HA_TMP/ha.env" bash "$ITEST_DIR/deploy/ha/repl-seed.sh" --from-peer
  eq "$(cat "$HA_TMP/role")" secondary "role file"
  eq "$(q "$REP" 'select count(*) from airlink_golden.itest_pre')" 1 "dumped row present"
  q "$PRI" "set global read_only=0"
  q "$PRI" "use airlink_golden; create table itest_r (i int primary key); insert into itest_r values (1)"  # default db set: replicate_do_db filters DDL by it
  # golden_ha writes on the primary the way HA code does them: nolog.
  (. "$ITEST_DIR/deploy/ha/lib/ha.sh"; HA_DIR="$HA_TMP"; DB_CONTAINER="$PRI"
   ha_sql_nolog "insert into golden_ha.takeovers (reason) values ('itest')" >/dev/null)
  eq "$(q "$PRI" 'select count(*) from golden_ha.takeovers')" 1 "golden_ha row written on primary"
  for _ in $(seq 1 5); do [ "$(q "$REP" 'select count(*) from airlink_golden.itest_r' 2>/dev/null)" = 1 ] && break; sleep 1; done
  eq "$(q "$REP" 'select count(*) from airlink_golden.itest_r')" 1 "insert replicated within 5s"
  eq "$(q "$REP" 'select count(*) from golden_ha.takeovers')" 0 "golden_ha rows do not replicate"
  err="$(docker exec -i "$REP" mariadb -h127.0.0.1 -uairlink -p"$APP_PW" airlink_golden -e 'insert into itest_r values (2)' 2>&1 || true)"
  has "$err" "ERROR 1290" "airlink refused on the replica"
  case "$(q "$REP" 'select @@gtid_binlog_pos')" in *"0-20-"*) fail "replica has local 0-20- GTIDs";; *) echo "ok   no 0-20- GTIDs on replica";; esac
  st="$(docker exec -i "$REP" mariadb -h127.0.0.1 -uroot -p"$ROOT_PW" -e 'show slave status\G')"
  has "$st" "Master_SSL_Allowed: Yes" "Master_SSL_Allowed"
  has "$st" "Slave_IO_Running: Yes" "IO thread"; has "$st" "Slave_SQL_Running: Yes" "SQL thread"
  # repl_golden is REQUIRE SSL, so a running IO thread proves the link is TLS.

  echo "== orphaned writes and resync (resync-local.sh on the old primary, peer = promoted replica)"
  [ -f "$ITEST_DIR/deploy/ha/resync-local.sh" ] || fail "PHASE=full requires deploy/ha/resync-local.sh"
  # The link drops: replication stops, the old primary keeps taking 3 writes the replica never sees.
  q "$REP" "stop slave"
  for v in 11 12 13; do q "$PRI" "use airlink_golden; insert into itest_r values ($v)"; done
  # Takeover on the replica, as promote-vps.sh does it (no MikroTik/compose here).
  q "$REP" "set session sql_log_bin=0; insert into golden_ha.takeovers (gtid_slave_pos, gtid_binlog_pos, reason) values (@@gtid_slave_pos, @@gtid_binlog_pos, 'itest')"
  q "$REP" "reset slave all; set global read_only=0"
  tk="$(q "$REP" 'select gtid_slave_pos from golden_ha.takeovers order by id desc limit 1')"
  lp="$(q "$PRI" 'select @@gtid_binlog_pos')"
  echo "     takeover position $tk, old primary at $lp"
  # The new primary takes a write of its own; the old primary is fenced.
  q "$REP" "use airlink_golden; insert into itest_r values (20)"
  q "$PRI" "set global read_only=1"
  HA_L="$(mktemp -d "$ITEST_DIR/ha-local.XXXXXX")"
  trap 'rm -rf "$HA_TMP" "$HA_L"; cleanup' EXIT
  sed -e "s|^HA_SITE=.*|HA_SITE=local|" -e "s|^HA_DIR=.*|HA_DIR=$HA_L|" -e "s|^DB_CONTAINER=.*|DB_CONTAINER=$PRI|" \
      -e "s|^PEER_DB_HOST=.*|PEER_DB_HOST=$REP|" "$HA_TMP/ha.env" > "$HA_L/ha.env"
  echo "BACKUP_DIR=$HA_L/backups" >> "$HA_L/ha.env"
  echo fenced > "$HA_L/role"
  HA_ENV="$HA_L/ha.env" bash "$ITEST_DIR/deploy/ha/resync-local.sh"
  f="$(ls "$HA_L"/backups/orphaned-*.sql)"
  eq "$(stat -c %a "$f")" 600 "orphan file mode"
  eq "$(grep -c '^### INSERT INTO `airlink_golden`.`itest_r`' "$f")" 3 "orphan file: 3 inserts"
  eq "$(grep -cE '^### (INSERT|UPDATE|DELETE)' "$f")" 3 "orphan file: no other row events"
  eq "$(grep -E '^###   @1=' "$f" | tr '\n' ' ')" "###   @1=11 ###   @1=12 ###   @1=13 " "orphan file: exactly rows 11 12 13"
  eq "$(q "$REP" "select count(*) from golden_ha.orphans where name='$(basename "$f")'")" 1 "orphan row on the new primary"
  eq "$(q "$REP" "select sha2(content,256) from golden_ha.orphans")" "$(sha256sum < "$f" | cut -d' ' -f1)" "orphan row content = file"
  has "$(cat "$HA_L/ha-alerts.log")" "orphaned writes saved: $(basename "$f")" "crit alert names the file"
  eq "$(cat "$HA_L/role")" standby "old primary role"
  st="$(docker exec -i "$PRI" mariadb -h127.0.0.1 -uroot -p"$ROOT_PW" -e 'show slave status\G')"
  has "$st" "Slave_IO_Running: Yes" "old primary IO thread"; has "$st" "Slave_SQL_Running: Yes" "old primary SQL thread"
  has "$st" "Seconds_Behind_Master: 0" "old primary lag 0"
  eq "$(q "$PRI" 'select group_concat(i order by i) from airlink_golden.itest_r')" "1,20" "old primary data = new primary data (orphans gone)"
  q "$REP" "use airlink_golden; insert into itest_r values (21)"
  for _ in $(seq 1 5); do [ "$(q "$PRI" 'select count(*) from airlink_golden.itest_r where i=21')" = 1 ] && break; sleep 1; done
  eq "$(q "$PRI" 'select count(*) from airlink_golden.itest_r where i=21')" 1 "new write replicated to the old primary"
  eq "$(q "$PRI" 'select @@read_only')" 1 "old primary still read_only"
fi
echo "ALL OK"
