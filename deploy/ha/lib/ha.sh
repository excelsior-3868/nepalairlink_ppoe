# Shared helpers for the Golden HA scripts. Sourced, never executed.

LOCAL_IP=172.16.17.17
VPS_IP=169.58.174.21
export LOCAL_IP VPS_IP

_HA_REQUIRED_KEYS="HA_SITE HA_DIR COMPOSE_DIR DB_CONTAINER RADIUS_CONTAINER"

# ha_primary_module: name of the FreeRADIUS SQL module that writes to the local primary,
# sql_<RADIUS_VIRTUAL_SERVER>_primary (RADIUS_VIRTUAL_SERVER is set in ha.env: golden on the Golden
# server). Never guessed: empty setting = error.
ha_primary_module() {
  [ -n "${RADIUS_VIRTUAL_SERVER:-}" ] || { echo "ha: missing key RADIUS_VIRTUAL_SERVER in ha.env (the tenant's FreeRADIUS virtual server, e.g. golden)" >&2; return 1; }
  echo "sql_${RADIUS_VIRTUAL_SERVER}_primary"
}
# MikroTik REST access: required only with HA_AGENT_ACTIONS=all (after the cut-over). Before that they may be
# empty (the golden-ha router user does not exist yet): every mt_* call then answers "unreachable" (exit 2)
# without contacting the router, and the scripts that change the router refuse (ha_require_mt).
_HA_MT_KEYS="MT_URL MT_USER MT_PASS MT_PINNED_KEY"

# Keys whose installer placeholder (@NAME@) must have been replaced by a real value before any script runs.
_HA_SECRET_KEYS="MT_USER MT_PASS MT_PINNED_KEY HA_ADMIN_PASSWORD REPL_GOLDEN_PASSWORD RESYNC_GOLDEN_PASSWORD"

# Test fence (HA_TESTING=1, set by deploy/tests/run.sh): the env file and HA_DIR must lie under the test's
# temp root ($TMP, else ${TMPDIR:-/tmp}); never /etc/golden-ha, /var/lib/golden-ha, /data/... or the repo.
# Every script loads its env through ha_load_env, so a stray HA_DIR or ha.env fails before any change.
_ha_test_root() { realpath -m "${TMP:-${TMPDIR:-/tmp}}"; }
# _ha_test_fence <what> <path>: under HA_TESTING=1, exit 1 unless <path> is a non-root path under the test root.
_ha_test_fence() {
  [ "${HA_TESTING:-}" = 1 ] || return 0
  local root p
  root="$(_ha_test_root)"
  case "$2" in ""|/) echo "ha: test context (HA_TESTING=1): $1 is '${2}': refusing" >&2; exit 1 ;; esac
  p="$(realpath -m "$2")"
  case "$p" in
    "$root"|"$root"/*) [ "$root" != / ] && return 0 ;;   # the test's own temp dir, or below it
  esac
  echo "ha: test context (HA_TESTING=1): $1 $2 is outside the test root $root: refusing" >&2
  exit 1
}

# ha_load_env [file]: load the HA env file and export its values; fails naming the first missing key,
# an unfilled @PLACEHOLDER@, or (VPS) a missing COMPOSE_FILE.
ha_load_env() {
  local file="${1:-/etc/golden-ha/ha.env}" k
  _ha_test_fence "env file" "$file"
  [ -r "$file" ] || { echo "ha: cannot read env file $file" >&2; return 1; }
  set -a; . "$file"; set +a
  _ha_test_fence HA_DIR "${HA_DIR:-}"
  for k in $_HA_REQUIRED_KEYS; do
    [ -n "${!k:-}" ] || { echo "ha: missing key $k in $file" >&2; return 1; }
  done
  if ha_agent_full; then
    for k in $_HA_MT_KEYS; do
      [ -n "${!k:-}" ] || { echo "ha: missing key $k in $file (required with HA_AGENT_ACTIONS=all: MikroTik access)" >&2; return 1; }
    done
  fi
  for k in $_HA_SECRET_KEYS; do
    [[ "${!k:-}" =~ ^@.*@$ ]] && { echo "ha: key $k in $file is still the placeholder ${!k}: fill it in" >&2; return 1; }
  done
  case "${MT_URL:-}" in *@MIKROTIK_ADDRESS@*) echo "ha: key MT_URL in $file is still the placeholder: fill it in" >&2; return 1 ;; esac
  # The VPS checkout holds several compose files (docker-compose.yml is another stack): never guess.
  if [ "$HA_SITE" = vps ] && [ -z "${COMPOSE_FILE:-}" ]; then
    echo "ha: missing key COMPOSE_FILE in $file (VPS: docker-compose.golden.yml)" >&2; return 1
  fi
  export HA_ALERT_WEBHOOK="${HA_ALERT_WEBHOOK:-}"
}

# ha_mt_configured: all four MikroTik keys set (empty = not configured yet, allowed before the cut-over).
ha_mt_configured() {
  local k
  for k in $_HA_MT_KEYS; do [ -n "${!k:-}" ] || return 1; done
}
# ha_require_mt <what>: exit status 1 with a clear message when the MikroTik is not configured.
ha_require_mt() {
  ha_mt_configured && return 0
  echo "ha: $1 refused: MikroTik not configured (MT_URL, MT_USER, MT_PASS, MT_PINNED_KEY empty in ha.env): fill them in first" >&2
  return 1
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
  _ha_test_fence HA_DIR "${HA_DIR:-}"
  case "$1" in
    primary|secondary|fenced|resyncing|standby) ;;
    *) echo "ha: invalid role '$1'" >&2; return 1 ;;
  esac
  local tmp="$HA_DIR/role.tmp.$$"
  echo "$1" > "$tmp" && mv "$tmp" "$HA_DIR/role"
}

# ha_lock <name>: non-blocking lock held for the life of the calling shell (or until ha_unlock).
ha_lock() {
  _ha_test_fence HA_DIR "${HA_DIR:-}"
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

# ha_peer_endpoint: set PEER_HOST/PEER_PORT. Per-site defaults (Local: HA_LINK_BIND, the 3308 forward's
# address, default 172.21.0.1); PEER_DB_HOST / PEER_DB_PORT override (tests).
ha_peer_endpoint() {
  PEER_HOST="${HA_LINK_BIND:-172.21.0.1}"; PEER_PORT=3308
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
# 172.30.0.1:3307 = Local, from Local HA_LINK_BIND:3308 = VPS) as repl_golden, GTID slave_pos, TLS.
# The password is embedded quoted: send the statement on stdin (ha_sql), never on argv.
ha_change_master() {
  ha_peer_endpoint
  printf "CHANGE MASTER TO MASTER_HOST='%s', MASTER_PORT=%s, MASTER_USER='repl_golden', MASTER_PASSWORD='%s', MASTER_USE_GTID=slave_pos, MASTER_SSL=1;" \
    "$PEER_HOST" "$PEER_PORT" "$(ha_sql_quote "$1")"
}

# The compose project each site's scripts may drive. Anything else (e.g. the VPS's airlink3 stack in the
# same checkout) is refused by ha_compose.
ha_compose_expected_project() {
  case "$HA_SITE" in vps) echo airlink3-golden ;; local) echo airlink3-golden-local ;; *) return 1 ;; esac
}

# _ha_compose_dotenv <KEY>: KEY's value in COMPOSE_DIR/.env (docker compose reads COMPOSE_* from there too).
_ha_compose_dotenv() {
  [ -r "$COMPOSE_DIR/.env" ] || return 0
  sed -n "s/^$1=//p" "$COMPOSE_DIR/.env" | tail -n1 | sed -e 's/^["'\'']//' -e 's/["'\'']$//'
}

# ha_compose_files: the compose files ha_compose passes with -f, one per line (absolute paths).
# COMPOSE_FILE (ha.env, else the compose .env; colon-separated, relative to COMPOSE_DIR); empty output =
# docker compose's own default lookup in COMPOSE_DIR.
ha_compose_files() {
  local list="${COMPOSE_FILE:-}" f
  [ -n "$list" ] || list="$(_ha_compose_dotenv COMPOSE_FILE)"
  [ -n "$list" ] || return 0
  local IFS=:
  for f in $list; do
    [ -n "$f" ] || continue
    case "$f" in /*) echo "$f" ;; *) echo "$COMPOSE_DIR/$f" ;; esac
  done
}

# ha_compose_project: the project name docker compose will use for COMPOSE_DIR (COMPOSE_PROJECT_NAME from
# the environment or the compose .env, else the top-level `name:` of the first compose file, else the
# directory name). Empty when no compose file is found.
ha_compose_project() {
  local p="${COMPOSE_PROJECT_NAME:-}" first c
  [ -n "$p" ] || p="$(_ha_compose_dotenv COMPOSE_PROJECT_NAME)"
  if [ -n "$p" ]; then echo "$p"; return 0; fi
  first="$(ha_compose_files | head -n1)"
  if [ -z "$first" ]; then
    for c in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do
      [ -f "$COMPOSE_DIR/$c" ] && { first="$COMPOSE_DIR/$c"; break; }
    done
  fi
  [ -n "$first" ] && [ -r "$first" ] || return 0
  p="$(sed -n -E "s/^name:[[:space:]]*['\"]?([^'\"[:space:]#]+)['\"]?.*$/\1/p" "$first" | head -n1)"
  [ -n "$p" ] || p="$(basename "$COMPOSE_DIR")"
  echo "$p"
}

# ha_compose <args>: docker compose on this site's Golden stack only. Refuses (exit 1, nothing run) when the
# resolved project is not airlink3-golden (VPS) / airlink3-golden-local (Local).
ha_compose() {
  local want got f args=()
  want="$(ha_compose_expected_project)" || { ha_log "ERROR: ha_compose: unknown HA_SITE '$HA_SITE'"; return 1; }
  got="$(ha_compose_project)"
  if [ "$got" != "$want" ]; then
    ha_log "ERROR: ha_compose refused: compose project in $COMPOSE_DIR is '${got:-none found}', expected '$want' (check COMPOSE_DIR/COMPOSE_FILE in ha.env)"
    return 1
  fi
  while IFS= read -r f; do args+=(-f "$f"); done < <(ha_compose_files)
  docker compose --project-directory "$COMPOSE_DIR" "${args[@]}" "$@"
}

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

# Agent actions (HA_AGENT_ACTIONS in ha.env, comma list or "all"). The default install writes
# "freeze,unfreeze" (before the cut-over only the freeze can be requested from the HA page; nothing that
# changes the router); `install-ha.sh --enable` writes "all". Missing or empty = freeze,unfreeze.
HA_APP_ACTIONS="switch_to_local take_over freeze unfreeze"
# ha_agent_actions: the allowed request actions, one per line, in HA_APP_ACTIONS order.
ha_agent_actions() {
  local v="${HA_AGENT_ACTIONS:-freeze,unfreeze}" a
  v="${v//[[:space:]]/}"
  for a in $HA_APP_ACTIONS; do
    if [ "$v" = all ] || [[ ",$v," == *",$a,"* ]]; then echo "$a"; fi
  done
}
ha_agent_allows() { ha_agent_actions | grep -qxF -- "$1"; }
# ha_agent_full: "all" = after the cut-over (peer requests run too).
ha_agent_full() { local v="${HA_AGENT_ACTIONS:-}"; [ "${v//[[:space:]]/}" = all ]; }
