# _ha_compose_fixture [env file]: compose files for ha_compose's project check in $TMP/compose
# (docker-compose.yml = the Local project, docker-compose.golden.yml = the VPS project); a VPS env file
# gets COMPOSE_FILE=docker-compose.golden.yml (required there).
_ha_compose_fixture() {
  local f="${1:-$TMP/ha.env}"
  mkdir -p "$TMP/compose"
  echo "name: airlink3-golden-local" > "$TMP/compose/docker-compose.yml"
  echo "name: airlink3-golden" > "$TMP/compose/docker-compose.golden.yml"
  if grep -q '^HA_SITE=vps' "$f" && ! grep -q '^COMPOSE_FILE=' "$f"; then
    echo "COMPOSE_FILE=docker-compose.golden.yml" >> "$f"
  fi
  return 0
}
# _ha_set_site <local|vps> [env file]: switch HA_SITE in an env file, COMPOSE_FILE following it.
_ha_set_site() {
  local f="${2:-$TMP/ha.env}"
  sed -i -e "s/^HA_SITE=.*/HA_SITE=$1/" -e '/^COMPOSE_FILE=/d' "$f"
  _ha_compose_fixture "$f"
}
_ha_env() {
  export HA_DIR="$TMP/ha"; mkdir -p "$HA_DIR"
  cat > "$TMP/ha.env" <<EOF
HA_SITE=local
HA_DIR=$HA_DIR
COMPOSE_DIR=$TMP/compose
DB_CONTAINER=golden-db
RADIUS_CONTAINER=golden-radius
MT_URL=https://10.0.0.1
MT_USER=ha
MT_PASS=secret
MT_PINNED_KEY=abc123
HA_ALERT_WEBHOOK=${1-}
DB_ROOT_PASSWORD=rootpw
HA_ADMIN_PASSWORD=adminpw
EOF
  _ha_compose_fixture
  source "$REPO_ROOT/deploy/ha/lib/ha.sh"
  ha_load_env "$TMP/ha.env"
}

test_ha_load_env_missing_key_names_it() {
  source "$REPO_ROOT/deploy/ha/lib/ha.sh"
  printf 'HA_SITE=local\nHA_DIR=%s\n' "$TMP" > "$TMP/ha.env"
  out="$( (ha_load_env "$TMP/ha.env") 2>&1 )" && return 1
  assert_contains "$out" "COMPOSE_DIR"
}
test_ha_load_env_exports_values() {
  _ha_env
  assert_eq "$HA_SITE" local; assert_eq "$DB_CONTAINER" golden-db
  assert_eq "$LOCAL_IP" 172.16.17.17; assert_eq "$VPS_IP" 169.58.174.21
  assert_eq "$DB_ROOT_PASSWORD" rootpw
}
test_ha_role_set_rejects_unknown_role() {
  _ha_env
  assert_fails ha_role_set leader
}
test_ha_role_roundtrip() {
  _ha_env
  ha_role_set fenced; assert_eq "$(ha_role_get)" fenced
  ha_role_set primary; assert_eq "$(ha_role_get)" primary
}
test_ha_role_get_unknown_when_absent() {
  _ha_env
  assert_eq "$(ha_role_get)" unknown
}
test_ha_alert_writes_alert_log_and_posts_webhook() {
  _ha_env http://hook.test/x; use_stubs
  ha_alert crit "db down" 2>/dev/null
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "db down"
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "db down"
  assert_contains "$(cat "$TMP/curl.args")" '"severity":"crit"'
  assert_contains "$(cat "$TMP/curl.args")" "-m 10"
}
test_ha_alert_no_webhook_no_curl() {
  _ha_env ""; use_stubs
  ha_alert warn "x" 2>/dev/null
  [ ! -e "$TMP/curl.args" ]
}
test_ha_alert_webhook_failure_is_ignored() {
  _ha_env http://hook.test/x; use_stubs
  echo 7 > "$TMP/stub.curl.rc"
  ha_alert crit "boom" 2>/dev/null
  assert_contains "$(cat "$TMP/curl.args")" "http://hook.test/x"
}
test_ha_lock_second_holder_fails() {
  _ha_env
  exec 9>"$HA_DIR/sync.lock"; flock -n 9
  assert_fails bash -c 'source "$1"; HA_DIR="$2"; ha_lock sync' _ "$REPO_ROOT/deploy/ha/lib/ha.sh" "$HA_DIR"
  exec 9>&-
  bash -c 'source "$1"; HA_DIR="$2"; ha_lock sync' _ "$REPO_ROOT/deploy/ha/lib/ha.sh" "$HA_DIR"
}
test_ha_sql_uses_db_container() {
  _ha_env; use_stubs
  ha_sql "select 1"
  c="$(cat "$TMP/calls.log")"
  assert_contains "$c" "exec -i golden-db sh -c"
  assert_contains "$c" 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -N -B'
  assert_not_contains "$c" rootpw
  assert_not_contains "$c" "select 1"
  assert_eq "$(cat "$TMP/docker.stdin")" "select 1"
}
test_ha_sql_nolog_prefixes_sql_log_bin() {
  _ha_env; use_stubs
  ha_sql_nolog "select 1"
  assert_eq "$(cat "$TMP/docker.stdin")" "SET SESSION sql_log_bin=0; select 1"
  assert_not_contains "$(cat "$TMP/calls.log")" "select 1"
}
test_ha_peer_sql_targets_vps_from_local() {
  _ha_env; use_stubs
  ha_peer_sql "select 2"
  c="$(cat "$TMP/calls.log")"
  assert_contains "$c" "exec -i -e MYSQL_PWD golden-db mariadb"
  assert_contains "$c" "-h 172.21.0.1 -P 3308"
  assert_contains "$c" "-uha_admin"
  assert_contains "$c" "--connect-timeout=5"
  assert_not_contains "$c" adminpw
  assert_not_contains "$c" "select 2"
  assert_eq "$(cat "$TMP/docker.stdin")" "select 2"
  assert_eq "$(cat "$TMP/docker.env")" "MYSQL_PWD=adminpw"
}
test_ha_peer_sql_nolog_prefixes() {
  _ha_env; use_stubs
  ha_peer_sql_nolog "select 3"
  assert_eq "$(cat "$TMP/docker.stdin")" "SET SESSION sql_log_bin=0; select 3"
  assert_eq "$(cat "$TMP/docker.env")" "MYSQL_PWD=adminpw"
}
test_ha_compose_and_radmin() {
  _ha_env; use_stubs
  ha_compose ps; ha_radmin "show client list"
  c="$(cat "$TMP/calls.log")"
  assert_contains "$c" "compose --project-directory $TMP/compose ps"
  assert_contains "$c" "exec golden-radius radmin -e show client list"
}
test_ha_load_env_vps_requires_compose_file() {
  _ha_env
  sed -i 's/^HA_SITE=local/HA_SITE=vps/' "$TMP/ha.env"
  out="$( (ha_load_env "$TMP/ha.env") 2>&1 )" && return 1
  assert_contains "$out" "COMPOSE_FILE"
  echo "COMPOSE_FILE=docker-compose.golden.yml" >> "$TMP/ha.env"
  ( unset COMPOSE_FILE; ha_load_env "$TMP/ha.env" )
}
test_ha_load_env_refuses_placeholders_in_secrets() {
  _ha_env
  for kv in MT_PASS=@MT_PASS@ MT_USER=@MT_USER@ MT_PINNED_KEY=@MT_PINNED_KEY@ HA_ADMIN_PASSWORD=@HA_ADMIN_PASSWORD@ \
            REPL_GOLDEN_PASSWORD=@REPL_GOLDEN_PASSWORD@ RESYNC_GOLDEN_PASSWORD=@RESYNC_GOLDEN_PASSWORD@ \
            MT_URL=https://@MIKROTIK_ADDRESS@; do
    cp "$TMP/ha.env" "$TMP/p.env"; echo "$kv" >> "$TMP/p.env"
    out="$( (ha_load_env "$TMP/p.env") 2>&1 )" && { echo "    accepted $kv"; return 1; }
    assert_contains "$out" "placeholder" "($kv)"
  done
  # an @ inside a real value is fine
  cp "$TMP/ha.env" "$TMP/p.env"; echo "MT_PASS=a@b@c" >> "$TMP/p.env"
  ( ha_load_env "$TMP/p.env" )
}
test_ha_compose_asserts_project_per_site() {
  _ha_env; use_stubs
  # Local: docker-compose.yml (+ override by docker's own lookup), project airlink3-golden-local
  assert_eq "$(ha_compose_project)" airlink3-golden-local
  ha_compose ps
  assert_contains "$(cat "$TMP/calls.log")" "compose --project-directory $TMP/compose ps"
  # VPS: COMPOSE_FILE is passed explicitly as -f, project airlink3-golden
  rm -f "$TMP/calls.log"
  HA_SITE=vps COMPOSE_FILE=docker-compose.golden.yml ha_compose ps
  assert_contains "$(cat "$TMP/calls.log")" "compose --project-directory $TMP/compose -f $TMP/compose/docker-compose.golden.yml ps"
  # VPS without COMPOSE_FILE would drive docker-compose.yml: another project, refused, docker never called
  rm -f "$TMP/calls.log"
  echo "name: airlink3" > "$TMP/compose/docker-compose.yml"
  rc=0; out="$(HA_SITE=vps COMPOSE_FILE= ha_compose up -d 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "is 'airlink3', expected 'airlink3-golden'"
  [ ! -e "$TMP/calls.log" ]
  # Local pointed at the VPS file: refused too
  rc=0; HA_SITE=local COMPOSE_FILE=docker-compose.golden.yml ha_compose ps >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  # COMPOSE_PROJECT_NAME in the compose .env wins over name: (as in docker compose)
  echo "name: airlink3-golden-local" > "$TMP/compose/docker-compose.yml"
  echo 'COMPOSE_PROJECT_NAME="other"' > "$TMP/compose/.env"
  rc=0; ha_compose ps >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  # no compose file at all: refused
  rm -f "$TMP/compose/.env" "$TMP/compose/"*.yml
  rc=0; ha_compose ps >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  [ ! -e "$TMP/calls.log" ]
}
test_ha_json_get() {
  _ha_env
  echo '{"a":"x","n":3}' > "$TMP/j.json"
  assert_eq "$(ha_json_get "$TMP/j.json" a)" x
  assert_eq "$(ha_json_get "$TMP/j.json" n)" 3
}
test_ha_peer_sql_fails_without_password() {
  _ha_env; use_stubs; unset HA_ADMIN_PASSWORD
  out="$( (ha_peer_sql "select 1") 2>&1 )" && return 1
  assert_contains "$out" "HA_ADMIN_PASSWORD"
  [ ! -e "$TMP/calls.log" ]
}
test_ha_json_get_bool_and_null() {
  _ha_env
  echo '{"t":true,"f":false,"z":null,"o":{"a":1},"l":[1,2]}' > "$TMP/j.json"
  assert_eq "$(ha_json_get "$TMP/j.json" t)" true
  assert_eq "$(ha_json_get "$TMP/j.json" f)" false
  assert_eq "$(ha_json_get "$TMP/j.json" z)" null
  assert_eq "$(ha_json_get "$TMP/j.json" o)" '{"a":1}'
  assert_eq "$(ha_json_get "$TMP/j.json" l)" '[1,2]'
}
test_ha_json_get_missing_key_exits_1() {
  _ha_env
  echo '{"a":1}' > "$TMP/j.json"
  rc=0; out="$(ha_json_get "$TMP/j.json" nope 2>&1)" || rc=$?
  assert_eq "$rc" 1; assert_eq "$out" ""
  rc=0; out="$(ha_json_get "$TMP/absent.json" a 2>&1)" || rc=$?
  assert_eq "$rc" 1; assert_eq "$out" ""
}
test_ha_peer_sql_honours_endpoint_override() {
  _ha_env; use_stubs
  PEER_DB_HOST=ha-itest-primary PEER_DB_PORT=3306 ha_peer_sql "select 4"
  assert_contains "$(cat "$TMP/calls.log")" "-h ha-itest-primary -P 3306"
  PEER_DB_HOST= PEER_DB_PORT= ha_peer_sql "select 5"
  assert_contains "$(tail -1 "$TMP/calls.log")" "-h 172.21.0.1 -P 3308"
}
test_ha_peer_endpoint_local_honours_link_bind() {
  _ha_env
  HA_SITE=local HA_LINK_BIND=172.21.128.0 PEER_DB_HOST= PEER_DB_PORT= ha_peer_endpoint
  assert_eq "$PEER_HOST:$PEER_PORT" "172.21.128.0:3308"
  HA_SITE=local HA_LINK_BIND= PEER_DB_HOST= PEER_DB_PORT= ha_peer_endpoint
  assert_eq "$PEER_HOST:$PEER_PORT" "172.21.0.1:3308"
  HA_SITE=vps HA_LINK_BIND=172.21.128.0 PEER_DB_HOST= PEER_DB_PORT= ha_peer_endpoint
  assert_eq "$PEER_HOST:$PEER_PORT" "172.30.0.1:3307"
}
test_ha_peer_sql_has_wall_clock_timeout() {
  _ha_env; use_stubs
  timeout() { echo "$1" > "$TMP/timeout.arg"; shift; "$@"; }
  ha_peer_sql "select 1"
  assert_eq "$(cat "$TMP/timeout.arg")" 10
  HA_PEER_TIMEOUT=5 ha_peer_sql "select 1"
  assert_eq "$(cat "$TMP/timeout.arg")" 5
  assert_eq "$(cat "$TMP/docker.stdin")" "select 1"
}
test_ha_change_master_quotes_password_and_uses_peer_endpoint() {
  _ha_env
  out="$(ha_change_master "a'b\\c")"
  assert_eq "$out" "CHANGE MASTER TO MASTER_HOST='172.21.0.1', MASTER_PORT=3308, MASTER_USER='repl_golden', MASTER_PASSWORD='a\\'b\\\\c', MASTER_USE_GTID=slave_pos, MASTER_SSL=1;"
  HA_SITE=vps
  assert_contains "$(ha_change_master x)" "MASTER_HOST='172.30.0.1', MASTER_PORT=3307"
}
test_ha_unlock_releases_lock() {
  _ha_env
  ha_lock demo
  if (flock -n 9) 9>"$HA_DIR/demo.lock"; then echo "    lock not held"; return 1; fi
  ha_unlock demo
  (flock -n 9) 9>"$HA_DIR/demo.lock" || { echo "    lock not released"; return 1; }
  ha_unlock demo   # second unlock is harmless
}
test_ha_lock_wait_gives_up() {
  _ha_env
  exec 8>"$HA_DIR/demo.lock"; flock -n 8
  rc=0; ( ha_lock_wait demo 0 ) || rc=$?
  exec 8>&-
  assert_eq "$rc" 1
  ha_lock_wait demo 0
}
test_ha_peer_slave_status_keeps_column_names() {
  _ha_env; use_stubs
  ha_peer_slave_status >/dev/null
  c="$(cat "$TMP/calls.log")"
  assert_contains "$c" "-h 172.21.0.1 -P 3308 -uha_admin"
  assert_not_contains "$c" " -N"
  assert_contains "$(cat "$TMP/docker.stdin")" 'SHOW SLAVE STATUS\G'
  assert_eq "$(cat "$TMP/docker.env")" "MYSQL_PWD=adminpw"
}

# ---- test fence: under HA_TESTING=1 nothing outside the test temp dir is ever loaded or written ----------
_fence_env() { # <ha_dir>: an otherwise valid ha.env in $TMP
  cat > "$TMP/fence.env" <<EOT
HA_SITE=local
HA_DIR=$1
COMPOSE_DIR=$TMP/compose
DB_CONTAINER=golden-db
RADIUS_CONTAINER=golden-radius
MT_URL=https://10.0.0.1
MT_USER=ha
MT_PASS=secret
MT_PINNED_KEY=abc123
EOT
}
test_lib_fence_refuses_real_ha_dir_and_env_before_any_change() {
  [ "$HA_TESTING" = 1 ]
  local d rc out before
  before="$(git -C "$REPO_ROOT" status --porcelain deploy/ha)"
  for d in /var/lib/golden-ha /data/golden_billing/ha "$REPO_ROOT/deploy/ha" / "" "$TMP/../elsewhere"; do
    _fence_env "$d"
    rc=0; out="$(bash -c '. "$1/deploy/ha/lib/ha.sh"; ha_load_env "$2"; echo LOADED; ha_role_set primary; echo WROTE' _ "$REPO_ROOT" "$TMP/fence.env" 2>&1)" || rc=$?
    assert_eq "$rc" 1 "(HA_DIR=$d)"
    assert_contains "$out" "test context (HA_TESTING=1)" "(HA_DIR=$d)"
    assert_not_contains "$out" "LOADED"
  done
  # helpers that write HA_DIR directly are fenced too (no ha_load_env in between)
  for f in "ha_role_set primary" "ha_lock agent"; do
    rc=0; out="$(HA_DIR=/var/lib/golden-ha bash -c '. "$1/deploy/ha/lib/ha.sh"; '"$f"'; echo WROTE' _ "$REPO_ROOT" 2>&1)" || rc=$?
    assert_eq "$rc" 1 "($f)"; assert_not_contains "$out" WROTE
    rc=0; out="$(HA_DIR="$REPO_ROOT/deploy/ha" bash -c '. "$1/deploy/ha/lib/ha.sh"; '"$f"'; echo WROTE' _ "$REPO_ROOT" 2>&1)" || rc=$?
    assert_eq "$rc" 1 "($f repo)"; assert_not_contains "$out" WROTE
  done
  # the real env file is never read, even when it exists
  rc=0; out="$(bash -c '. "$1/deploy/ha/lib/ha.sh"; ha_load_env /etc/golden-ha/ha.env; echo LOADED' _ "$REPO_ROOT" 2>&1)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "env file /etc/golden-ha/ha.env is outside the test root"
  # a whole script stops there too
  _fence_env /var/lib/golden-ha
  rc=0; HA_ENV="$TMP/fence.env" bash "$REPO_ROOT/deploy/ha/role-guard.sh" >"$TMP/g.out" 2>&1 || rc=$?
  assert_eq "$rc" 1; assert_contains "$(cat "$TMP/g.out")" "test context"
  [ ! -e "$REPO_ROOT/deploy/ha/role" ] && [ ! -e "$REPO_ROOT/deploy/ha/agent.lock" ]
  assert_eq "$(git -C "$REPO_ROOT" status --porcelain deploy/ha)" "$before"
  # inside the temp dir it works
  mkdir -p "$TMP/ha"; _fence_env "$TMP/ha"
  out="$(bash -c '. "$1/deploy/ha/lib/ha.sh"; ha_load_env "$2" && ha_role_set primary && echo OK' _ "$REPO_ROOT" "$TMP/fence.env" 2>&1)"
  assert_contains "$out" OK; assert_eq "$(cat "$TMP/ha/role")" primary
}
test_run_sh_drops_inherited_ha_env() {
  # the harness itself: HA_* from the calling shell never reaches a test
  [ -z "${HA_DIR:-}" ] || { echo "    HA_DIR leaked: $HA_DIR"; return 1; }
  [ -z "${HA_ENV_FILE:-}" ]
  assert_eq "$HA_ENV" "$TMP/ha.env"
  assert_eq "$HA_TESTING" 1
  [ -z "${HA_SRC_DIR:-}" ] || [ "$HA_SRC_DIR" = "$REPO_ROOT/deploy/ha" ]
}
