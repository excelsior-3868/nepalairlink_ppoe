# Tests for deploy/ha/deploy-up.sh (stubs only): a deploy never starts the stack past the role guard.
DEPLOY_UP="$REPO_ROOT/deploy/ha/deploy-up.sh"

_dup_env() { # <site> <role or ""> [timer enabled 1|0]
  export HA_DIR="$TMP/ha"; mkdir -p "$HA_DIR" "$TMP/bin"
  cat > "$TMP/ha.env" <<EOT
HA_SITE=$1
HA_DIR=$HA_DIR
COMPOSE_DIR=$TMP/compose
DB_CONTAINER=golden-db
RADIUS_CONTAINER=golden-radius
MT_URL=https://10.0.0.1
MT_USER=ha
MT_PASS=secret
MT_PINNED_KEY=abc123
EOT
  _ha_compose_fixture
  export HA_ENV="$TMP/ha.env" DEPLOY_POLL=0
  [ -n "$2" ] && echo "$2" > "$HA_DIR/role"
  cat > "$TMP/bin/docker" <<'EOT'
#!/usr/bin/env bash
echo "docker $*" >> "$TMP/order.log"
case "$*" in "inspect -f {{.State.Health.Status}} golden-db") cat "$TMP/db.health" 2>/dev/null || echo healthy ;; esac
case "$*" in "exec -i golden-db "*) sql="$(cat)"; echo "docker-sql: $sql" >> "$TMP/order.log"
  case "$sql" in *@@read_only*) [ -e "$TMP/db.ro.rc" ] && exit "$(cat "$TMP/db.ro.rc")"; cat "$TMP/db.ro" 2>/dev/null || echo 0 ;; esac ;; esac
exit 0
EOT
  cat > "$TMP/bin/systemctl" <<EOT
#!/usr/bin/env bash
echo "systemctl \$*" >> "$TMP/order.log"
[ "${3:-0}" = 1 ]
EOT
  cat > "$TMP/fake-guard" <<'EOT'
#!/usr/bin/env bash
echo "guard role=$(cat "$HA_DIR/role")" >> "$TMP/order.log"
EOT
  chmod +x "$TMP/bin/docker" "$TMP/bin/systemctl" "$TMP/fake-guard"
  export PATH="$TMP/bin:$PATH" HA_GUARD_CMD="$TMP/fake-guard"
}
_dup() { bash "$DEPLOY_UP" "$@" >"$TMP/dup.out" 2>&1; }
_dol() { cat "$TMP/order.log" 2>/dev/null || true; }
_line() { grep -n -F -- "$1" "$TMP/order.log" | head -n1 | cut -d: -f1; }

test_deploy_up_pre_ha_exits_3_without_touching_anything() {
  _dup_env local primary
  local rc=0; HA_ENV="$TMP/none.env" _dup || rc=$?
  assert_eq "$rc" 3
  rm "$HA_DIR/role"
  rc=0; _dup || rc=$?
  assert_eq "$rc" 3
  [ ! -e "$TMP/order.log" ]
}
test_deploy_up_primary_db_then_guard_then_rest() {
  for site in local vps; do
    rm -rf "$TMP/ha" "$TMP/order.log"
    _dup_env "$site" primary
    local rc=0; _dup --expect-dir "$TMP/compose" || rc=$?
    assert_eq "$rc" 0 "($site)"
    local d h g u
    d="$(_line 'up -d --no-deps --no-build allinone-mariadb')"; h="$(_line 'State.Health.Status}} golden-db')"
    g="$(_line 'guard role=primary')"; u="$(_line 'up -d --no-build --remove-orphans')"
    [ -n "$d" ] && [ -n "$h" ] && [ -n "$g" ] && [ -n "$u" ] && [ "$d" -lt "$h" ] && [ "$h" -lt "$g" ] && [ "$g" -lt "$u" ] \
      || { echo "    ($site) order: db=$d health=$h guard=$g up=$u"; _dol; return 1; }
    assert_not_contains "$(_dol)" "--profile jobs"
  done
  assert_contains "$(_dol)" "-f $TMP/compose/docker-compose.golden.yml up -d --no-deps --no-build allinone-mariadb"
  rm -f "$TMP/order.log"; _dup --jobs
  assert_contains "$(_dol)" "--profile jobs up -d --no-build --remove-orphans"
}
test_deploy_up_primary_refuses_full_start_while_db_read_only() {
  # The guard can skip opening the DB (its lock busy): never start the app on a read-only primary.
  for ro in 1 error; do
    rm -rf "$TMP/ha" "$TMP/order.log" "$TMP/db.ro" "$TMP/db.ro.rc"
    _dup_env vps primary
    if [ "$ro" = error ]; then echo 1 > "$TMP/db.ro.rc"; else echo 1 > "$TMP/db.ro"; fi
    local rc=0; _dup --jobs || rc=$?
    assert_eq "$rc" 1 "($ro)"
    _before_line() { [ "$(_line "$1")" -lt "$(_line "$2")" ]; }
    _before_line 'guard role=primary' 'docker-sql: SELECT @@read_only'
    assert_eq "$(grep -c ' up -d' "$TMP/order.log")" 1 "($ro)"
    assert_contains "$(cat "$TMP/dup.out")" "read_only"
    assert_contains "$(cat "$TMP/dup.out")" "not started"
  done
}
test_deploy_up_frozen_primary_opens_db_but_starts_nothing_else() {
  # the DB restart boots read_only=ON: the guard must still run (it opens the DB), then exit 4
  for timer in 0 1; do
    rm -rf "$TMP/ha" "$TMP/order.log" "$TMP/db.ro"
    _dup_env vps primary "$timer"
    echo frozen_at=2026-12-22T01:00:00Z > "$HA_DIR/frozen"
    local rc=0; _dup --jobs || rc=$?
    assert_eq "$rc" 4 "(timer $timer)"
    assert_eq "$(grep -c ' up -d' "$TMP/order.log")" 1 "(timer $timer)"
    [ "$(_line 'up -d --no-deps --no-build allinone-mariadb')" -lt "$(_line 'guard role=primary')" ]
    [ "$(_line 'guard role=primary')" -lt "$(_line 'docker-sql: SELECT @@read_only')" ]
    assert_contains "$(cat "$TMP/dup.out")" "frozen: database open"
  done
  # the guard could not open it (read_only still 1): an error, not "images only"
  rm -rf "$TMP/ha" "$TMP/order.log"; _dup_env vps primary; touch "$HA_DIR/frozen"; echo 1 > "$TMP/db.ro"
  rc=0; _dup || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(grep -c ' up -d' "$TMP/order.log")" 1
  # a frozen node that is not primary: the non-primary path (database only, exit 4)
  rm -rf "$TMP/ha" "$TMP/order.log" "$TMP/db.ro"; _dup_env vps secondary; touch "$HA_DIR/frozen"
  rc=0; _dup || rc=$?
  assert_eq "$rc" 4
  assert_eq "$(grep -c ' up -d' "$TMP/order.log")" 1
  # the callers take exit 4 as "images only", not as a failure
  assert_contains "$(grep -n '4)' "$REPO_ROOT/deploy/ci/deploy.sh")" "exit 0"
}
test_deploy_up_freeze_starting_during_the_guard_run_is_honoured() {
  _dup_env vps primary
  # a freeze lands while the guard runs: the flag is re-checked under the lock, the full start skipped
  cat > "$TMP/fake-guard" <<'EOT'
#!/usr/bin/env bash
echo "guard role=$(cat "$HA_DIR/role")" >> "$TMP/order.log"
echo frozen_at=2026-12-22T01:00:00Z > "$HA_DIR/frozen"
EOT
  local rc=0; _dup --jobs || rc=$?
  assert_eq "$rc" 4
  assert_eq "$(grep -c ' up -d' "$TMP/order.log")" 1
  assert_not_contains "$(_dol)" "--remove-orphans"
}
test_deploy_up_waits_for_the_role_guard_lock_before_the_full_start() {
  _dup_env vps primary
  exec 7>"$HA_DIR/role-guard.lock"; flock -n 7   # a freeze (or guard run) holds it
  local rc=0; HA_DEPLOY_LOCK_WAIT=0 _dup || rc=$?
  assert_eq "$rc" 1
  assert_contains "$(cat "$TMP/dup.out")" "lock role-guard busy"
  assert_not_contains "$(_dol)" "--remove-orphans"
  exec 7>&-
  rc=0; HA_DEPLOY_LOCK_WAIT=0 _dup || rc=$?
  assert_eq "$rc" 0
  assert_contains "$(_dol)" "up -d --no-build --remove-orphans"
}
test_deploy_up_non_primary_starts_only_the_database() {
  for r in standby secondary fenced resyncing; do
    for timer in 0 1; do
      rm -rf "$TMP/ha" "$TMP/order.log"
      _dup_env local "$r" "$timer"
      local rc=0; _dup --jobs || rc=$?
      assert_eq "$rc" 4 "($r, timer $timer)"
      assert_eq "$(grep -c ' up -d' "$TMP/order.log")" 1 "($r, timer $timer)"
      assert_contains "$(_dol)" "up -d --no-deps --no-build allinone-mariadb"
      if [ "$timer" = 1 ]; then assert_contains "$(_dol)" "guard role=$r"
      else assert_not_contains "$(_dol)" "guard role="; fi
    done
  done
}
test_deploy_up_unhealthy_database_stops_before_the_guard() {
  _dup_env vps primary
  echo starting > "$TMP/db.health"
  local rc=0; DEPLOY_DB_WAIT=0 _dup || rc=$?
  assert_eq "$rc" 1
  assert_not_contains "$(_dol)" "guard role="
  assert_eq "$(grep -c ' up -d' "$TMP/order.log")" 1
}
test_deploy_up_refuses_other_dir_or_project() {
  _dup_env local primary
  local rc=0; _dup --expect-dir "$TMP/elsewhere" || rc=$?
  assert_eq "$rc" 1
  [ ! -e "$TMP/order.log" ]
  echo "name: airlink3" > "$TMP/compose/docker-compose.yml"
  rc=0; _dup || rc=$?
  assert_eq "$rc" 1
  assert_not_contains "$(_dol)" "compose"
  assert_contains "$(cat "$TMP/dup.out")" "ha_compose refused"
}
test_deploy_up_dry_run_changes_nothing() {
  _dup_env vps primary
  _dup --dry-run
  [ ! -e "$TMP/order.log" ]
  assert_contains "$(cat "$TMP/dup.out")" "+ ha_compose up -d --no-deps --no-build allinone-mariadb"
}
test_ci_deploy_delegates_to_deploy_up() {
  c="$(cat "$REPO_ROOT/deploy/ci/deploy.sh")"
  assert_contains "$c" 'deploy-up.sh'
  assert_contains "$c" '--expect-dir'
  assert_contains "$c" 'IMAGE_VERSION:?'      # the version the compose override pulls
  # the old unconditional start is only the pre-HA branch (exit 3)
  assert_contains "$(grep -n 'up -d --no-build --remove-orphans' "$REPO_ROOT/deploy/ci/deploy.sh")" '3) $C up -d'
}
