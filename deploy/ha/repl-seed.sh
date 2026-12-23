#!/usr/bin/env bash
# Seed this server as a replica of the peer and start GTID replication.
#   repl-seed.sh --from-peer [--initial] [--dry-run]
# Allowed roles: fenced, resyncing, secondary, standby. 'unknown' (no role file) needs --initial; primary is always refused.
# Env (ha.env, path in $HA_ENV): REPL_GOLDEN_PASSWORD, RESYNC_GOLDEN_PASSWORD, HA_ADMIN_PASSWORD;
# optional PEER_DB_HOST/PEER_DB_PORT (endpoint override), SEED_TIMEOUT (600), SEED_POLL (5).
set -euo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=repl-seed.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"

FROM_PEER=0; DRY=0; INITIAL=0
for a in "$@"; do
  case "$a" in
    --from-peer) FROM_PEER=1 ;;
    --dry-run) DRY=1 ;;
    --initial) INITIAL=1 ;;
    *) echo "usage: repl-seed.sh --from-peer [--initial] [--dry-run]" >&2; exit 2 ;;
  esac
done
[ "$FROM_PEER" = 1 ] || { echo "usage: repl-seed.sh --from-peer [--initial] [--dry-run]" >&2; exit 2; }

ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1
mkdir -p "$HA_DIR"
role="$(ha_role_get)"
case "$role" in
  fenced|resyncing|secondary|standby) ;;
  primary) echo "repl-seed: refusing to overwrite a primary (role is primary)" >&2; exit 1 ;;
  *) if [ "$INITIAL" != 1 ]; then
       echo "repl-seed: role is '$role'; refusing to overwrite without --initial" >&2; exit 1
     fi ;;
esac
ha_peer_endpoint
TIMEOUT="${SEED_TIMEOUT:-600}"; POLL="${SEED_POLL:-5}"
NEW_ROLE=standby; [ "$HA_SITE" = vps ] && NEW_ROLE=secondary

DUMP_SH='exec mariadb-dump -h "$0" -P "$1" -uresync_golden --single-transaction --gtid --master-data=1 --routines --triggers --events --databases airlink_golden'

if [ "$DRY" = 1 ]; then
  echo "+ ha_lock seed"
  echo "+ peer pre-check via $PEER_HOST:$PEER_PORT: SELECT @@read_only, @@gtid_binlog_pos, @@server_id (must answer, read_only must be 0)"
  echo "+ local SELECT @@server_id: must differ from the peer's (GOLDEN_DB_CNF: Local golden-primary.cnf=10, VPS golden-replica.cnf=20)"
  echo "+ SQL (local, root): STOP SLAVE; RESET SLAVE ALL; RESET MASTER;"
  echo "+ MYSQL_PWD=<resync_golden> docker exec -i -e MYSQL_PWD $DB_CONTAINER sh -c '$DUMP_SH' $PEER_HOST $PEER_PORT"
  echo "+   | { echo 'SET SESSION sql_log_bin=0;'; cat; } | docker exec -i $DB_CONTAINER mariadb -uroot (root password read inside the container)"
  echo "+ verify @@gtid_slave_pos equals the dump position"
  echo "+ SQL (local, root): $(ha_change_master '***') START SLAVE;"
  echo "+ poll SHOW SLAVE STATUS every ${POLL}s up to ${TIMEOUT}s until both threads Yes and Seconds_Behind_Master=0"
  echo "+ ha_role_set $NEW_ROLE"
  exit 0
fi

die() { ha_alert crit "repl-seed failed: $*"; exit 1; }
for k in REPL_GOLDEN_PASSWORD RESYNC_GOLDEN_PASSWORD; do
  [ -n "${!k:-}" ] || die "$k is not set"
done
ha_lock seed || die "another seed is running"

# Nothing is wiped unless the peer answers and is the writable primary.
pre="$(ha_peer_sql "SELECT @@read_only, @@gtid_binlog_pos, @@server_id" 2>/dev/null)" || die "peer $PEER_HOST:$PEER_PORT unreachable; nothing changed"
ro="$(printf '%s\n' "$pre" | head -1 | cut -f1)"
[ "$ro" = 0 ] || die "peer $PEER_HOST:$PEER_PORT is not a writable primary (read_only='$ro'); nothing changed"
# Two servers with one server_id cannot replicate (START SLAVE fails with 1593): the VPS must mount
# golden-replica.cnf (GOLDEN_DB_CNF in its compose .env), Local golden-primary.cnf.
peer_sid="$(printf '%s\n' "$pre" | head -1 | cut -f3 | tr -d '[:space:]')"
my_sid="$(ha_sql "SELECT @@server_id" 2>/dev/null | head -1 | tr -d '[:space:]')" || my_sid=""
[[ "$peer_sid" =~ ^[0-9]+$ ]] && [[ "$my_sid" =~ ^[0-9]+$ ]] \
  || die "cannot read server_id (local '$my_sid', peer '$peer_sid'); nothing changed"
[ "$my_sid" != "$peer_sid" ] \
  || die "local and peer both have server_id=$my_sid: set GOLDEN_DB_CNF (VPS golden-replica.cnf, Local golden-primary.cnf) in the compose .env and recreate allinone-mariadb; nothing changed"

ha_log "seeding from $PEER_HOST:$PEER_PORT as $HA_SITE"
ha_sql "STOP SLAVE; RESET SLAVE ALL; RESET MASTER;" >/dev/null || die "cannot reset local replication state"

ha_log "streaming dump"
set +e
{ echo 'SET SESSION sql_log_bin=0;'
  MYSQL_PWD="$RESYNC_GOLDEN_PASSWORD" docker exec -i -e MYSQL_PWD "$DB_CONTAINER" sh -c "$DUMP_SH" "$PEER_HOST" "$PEER_PORT"
} | docker exec -i "$DB_CONTAINER" sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"'
rcs=("${PIPESTATUS[@]}")
set -e
[ "${rcs[0]}" = 0 ] && [ "${rcs[1]}" = 0 ] || die "dump/import failed (rc ${rcs[0]}/${rcs[1]})"

# --gtid --master-data=1 sets gtid_slave_pos in the dump; confirm it took.
pos="$(ha_sql "SELECT @@gtid_slave_pos" | tr -d '[:space:]')"
if [ -z "$pos" ]; then
  peerpos="$(ha_peer_sql "SELECT @@gtid_binlog_pos" | tr -d '[:space:]')" || die "cannot read peer gtid position"
  [ -z "$peerpos" ] || die "dump did not set gtid_slave_pos but the peer is at $peerpos"
fi

ha_sql "$(ha_change_master "$REPL_GOLDEN_PASSWORD") START SLAVE;" >/dev/null || die "CHANGE MASTER/START SLAVE failed"

deadline=$(( $(date +%s) + TIMEOUT ))
while :; do
  st="$(ha_slave_status 2>/dev/null || true)"
  io="$(sed -n 's/^ *Slave_IO_Running: //p' <<<"$st")"
  sq="$(sed -n 's/^ *Slave_SQL_Running: //p' <<<"$st")"
  lag="$(sed -n 's/^ *Seconds_Behind_Master: //p' <<<"$st")"
  if [ "$io" = Yes ] && [ "$sq" = Yes ] && [ "$lag" = 0 ]; then break; fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    err="$(sed -n 's/^ *Last_\(IO\|SQL\)_Error: \(.\+\)$/\2/p' <<<"$st" | head -1)"
    die "replica not caught up within ${TIMEOUT}s (io=$io sql=$sq lag=$lag ${err:+err: $err})"
  fi
  sleep "$POLL"
done

ha_role_set "$NEW_ROLE"
ha_log "seeded; role=$NEW_ROLE"
