# Shared helpers for the Golden HA scripts. Sourced, never executed.

LOCAL_IP=172.16.17.17
VPS_IP=169.58.174.21
export LOCAL_IP VPS_IP

_HA_REQUIRED_KEYS="HA_SITE HA_DIR COMPOSE_DIR DB_CONTAINER RADIUS_CONTAINER MT_URL MT_USER MT_PASS MT_PINNED_KEY"

# ha_load_env [file]: load the HA env file and export its values; fails naming the first missing key.
ha_load_env() {
  local file="${1:-/etc/golden-ha/ha.env}" k
  [ -r "$file" ] || { echo "ha: cannot read env file $file" >&2; return 1; }
  set -a; . "$file"; set +a
  for k in $_HA_REQUIRED_KEYS; do
    [ -n "${!k:-}" ] || { echo "ha: missing key $k in $file" >&2; return 1; }
  done
  export HA_ALERT_WEBHOOK="${HA_ALERT_WEBHOOK:-}"
}

ha_log() {
  local line
  line="$(date '+%F %T') ${HA_SCRIPT:-$(basename "$0")} $*"
  echo "$line" >&2
  echo "$line" >> "$HA_DIR/ha-history.log"
}

# ha_alert <warn|crit> <msg>
ha_alert() {
  local sev="$1"; shift
  local msg="$*"
  ha_log "ALERT[$sev] $msg"
  echo "$(date '+%F %T') $sev $msg" >> "$HA_DIR/ha-alerts.log"
  if [ -n "${HA_ALERT_WEBHOOK:-}" ]; then
    local body
    body="$(HA_SEV="$sev" HA_MSG="$msg" python3 -c 'import json,os,time
print(json.dumps({"site":os.environ["HA_SITE"],"severity":os.environ["HA_SEV"],"message":os.environ["HA_MSG"],"at":time.strftime("%Y-%m-%dT%H:%M:%S%z")},separators=(",",":")))')"
    curl -sS -m 10 -X POST -H 'Content-Type: application/json' -d "$body" "$HA_ALERT_WEBHOOK" >/dev/null 2>&1 || true
  fi
  return 0
}

ha_role_get() {
  if [ -f "$HA_DIR/role" ]; then cat "$HA_DIR/role"; else echo unknown; fi
}

ha_role_set() {
  case "$1" in
    primary|secondary|fenced|resyncing|standby) ;;
    *) echo "ha: invalid role '$1'" >&2; return 1 ;;
  esac
  local tmp="$HA_DIR/role.tmp.$$"
  echo "$1" > "$tmp" && mv "$tmp" "$HA_DIR/role"
}

# ha_lock <name>: non-blocking lock held for the life of the calling shell (or until ha_unlock).
ha_lock() {
  local fd
  exec {fd}>"$HA_DIR/$1.lock" || return 1
  flock -n "$fd" || { exec {fd}>&-; return 1; }
  printf -v "_HA_LOCK_FD_${1//[^A-Za-z0-9_]/_}" '%s' "$fd"
}

# ha_unlock <name>: release a lock taken by ha_lock in this shell; no-op when not held.
ha_unlock() {
  local v="_HA_LOCK_FD_${1//[^A-Za-z0-9_]/_}" fd
  fd="${!v:-}"
  [ -n "$fd" ] || return 0
  exec {fd}>&-
  unset "$v"
}

# ha_lock_wait <name> <seconds>: ha_lock, retried once a second for up to <seconds>.
ha_lock_wait() {
  local end=$((SECONDS + ${2:-0}))
  while :; do
    ha_lock "$1" && return 0
    [ "$SECONDS" -ge "$end" ] && return 1
    sleep 1
  done
}

# ha_sql <sql>: run SQL as root on the local DB container. The SQL travels on stdin and the root
# password is read inside the container, so no secret reaches the host process list.
ha_sql() {
  printf '%s\n' "$1" | docker exec -i "$DB_CONTAINER" sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -N -B'
}

# ha_slave_status: SHOW SLAVE STATUS\G as "Name: value" lines (ha_sql's -N would drop the names).
ha_slave_status() {
  printf '%s\n' 'SHOW SLAVE STATUS\G' | docker exec -i "$DB_CONTAINER" sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"'
}

# Same, but nothing is binlogged (golden_ha state must never carry GTIDs of its own).
ha_sql_nolog() { ha_sql "SET SESSION sql_log_bin=0; $1"; }

# ha_peer_endpoint: set PEER_HOST/PEER_PORT. Per-site defaults; PEER_DB_HOST / PEER_DB_PORT override (tests).
ha_peer_endpoint() {
  PEER_HOST=172.21.0.1; PEER_PORT=3308
  [ "$HA_SITE" = vps ] && { PEER_HOST=172.30.0.1; PEER_PORT=3307; }
  PEER_HOST="${PEER_DB_HOST:-$PEER_HOST}"; PEER_PORT="${PEER_DB_PORT:-$PEER_PORT}"
}

# _ha_peer_mariadb <sql> [mariadb options]: SQL on stdin to the peer as ha_admin (password via MYSQL_PWD).
# Hard wall-clock limit HA_PEER_TIMEOUT seconds (default 10), on top of mariadb's connect timeout.
_ha_peer_mariadb() {
  [ -n "${HA_ADMIN_PASSWORD:-}" ] || { echo "ha: HA_ADMIN_PASSWORD is not set" >&2; return 1; }
  local sql="$1" host port; shift
  ha_peer_endpoint
  host="$PEER_HOST"; port="$PEER_PORT"
  printf '%s\n' "$sql" | MYSQL_PWD="$HA_ADMIN_PASSWORD" timeout "${HA_PEER_TIMEOUT:-10}" docker exec -i -e MYSQL_PWD "$DB_CONTAINER" \
    mariadb -h "$host" -P "$port" -uha_admin --connect-timeout=5 "$@"
}

# ha_peer_sql <sql>: run SQL on the peer as ha_admin, tab-separated output without column names.
ha_peer_sql() { _ha_peer_mariadb "$1" -N -B; }

# ha_peer_slave_status: the peer's SHOW SLAVE STATUS\G as "Name: value" lines.
ha_peer_slave_status() { _ha_peer_mariadb 'SHOW SLAVE STATUS\G'; }

ha_peer_sql_nolog() { ha_peer_sql "SET SESSION sql_log_bin=0; $1"; }

# ha_sql_quote <text>: escaped for use inside a single-quoted SQL string literal.
ha_sql_quote() { local s="${1//\\/\\\\}"; printf '%s' "${s//\'/\\\'}"; }

# ha_change_master <password>: CHANGE MASTER TO this site's peer endpoint (ha_peer_endpoint: from the VPS
# 172.30.0.1:3307 = Local, from Local 172.21.0.1:3308 = VPS) as repl_golden, GTID slave_pos, TLS.
# The password is embedded quoted: send the statement on stdin (ha_sql), never on argv.
ha_change_master() {
  ha_peer_endpoint
  printf "CHANGE MASTER TO MASTER_HOST='%s', MASTER_PORT=%s, MASTER_USER='repl_golden', MASTER_PASSWORD='%s', MASTER_USE_GTID=slave_pos, MASTER_SSL=1;" \
    "$PEER_HOST" "$PEER_PORT" "$(ha_sql_quote "$1")"
}

ha_compose() { docker compose --project-directory "$COMPOSE_DIR" "$@"; }

ha_radmin() { docker exec "$RADIUS_CONTAINER" radmin -e "$1"; }

# ha_json_get <file> <key>: top-level key as JSON-style scalar; missing key/unreadable file -> no output, exit 1.
ha_json_get() {
  python3 -c 'import json,sys
try:
    v=json.load(open(sys.argv[1]))[sys.argv[2]]
except Exception:
    sys.exit(1)
print(v if isinstance(v,str) else json.dumps(v,separators=(",",":")))' "$1" "$2" 2>/dev/null
}
