_load_restore() {
  source "$REPO_ROOT/deploy/lib/common.sh"; source "$REPO_ROOT/deploy/lib/stack.sh"; source "$REPO_ROOT/deploy/lib/restore.sh"
  INSTALL_DIR="$TMP/repo"; mkdir -p "$INSTALL_DIR" "$TMP/bin"; touch "$INSTALL_DIR/.env"
  DRY_RUN=0; FORCE_RESTORE=0; DB_DUMP=""; DB_FROM_DRIVE=0; RCLONE_CONF=""
  cat > "$TMP/bin/docker" <<'D'
#!/bin/sh
echo "$*" >> "$TMP/docker.log"
case "$*" in
  *"exec -i"*) cat > "$TMP/restored.sql"; exit 0;;
  *information_schema*) echo "${FAKE_TABLES:-0}"; exit 0;;
  *"ps -q app"*|*"ps --status running -q app"*) [ "${FAKE_APP_RUNNING:-0}" = 1 ] && echo abc123; exit 0;;
esac
exit 0
D
  chmod +x "$TMP/bin/docker"; export PATH="$TMP/bin:$PATH"
}
_good_dump() { { echo "-- $(head -c 3000 /dev/urandom | base64 -w0)"; echo 'CREATE TABLE t (a int);'; for i in $(seq 1 200); do echo "INSERT INTO t VALUES ($i);"; done; } > "$TMP/d.sql"; gzip -kf "$TMP/d.sql"; DB_DUMP="$TMP/d.sql.gz"; }

test_validate_rejects_empty()       { _load_restore; : > "$TMP/e.sql.gz"; assert_fails validate_dump "$TMP/e.sql.gz"; }
test_validate_rejects_missing()     { _load_restore; assert_fails validate_dump "$TMP/none.sql.gz"; }
test_validate_rejects_truncated_gz() { _load_restore; _good_dump; head -c 100 "$TMP/d.sql.gz" > "$TMP/t.sql.gz"; assert_fails validate_dump "$TMP/t.sql.gz"; }
test_validate_rejects_non_sql() {
  _load_restore; head -c 5000 /dev/urandom | base64 > "$TMP/x.txt"; gzip -kf "$TMP/x.txt"
  assert_fails validate_dump "$TMP/x.txt.gz"
}
test_validate_accepts_good_gz()     { _load_restore; _good_dump; validate_dump "$DB_DUMP"; }
test_validate_accepts_plain_sql()   { _load_restore; _good_dump; validate_dump "$TMP/d.sql"; }

test_restore_noop_without_dump() {
  _load_restore; assert_contains "$(restore_db 2>&1)" "no dump"; [ ! -e "$TMP/docker.log" ]
}
test_restore_aborts_before_db_on_bad_dump() {
  _load_restore; : > "$TMP/e.sql.gz"; DB_DUMP="$TMP/e.sql.gz"
  out="$( (restore_db) 2>&1 )" && return 1
  assert_contains "$out" "dump"; [ ! -e "$TMP/docker.log" ]
}
test_restore_skipped_when_db_populated() {
  _load_restore; _good_dump; FAKE_TABLES=5 restore_db
  [ ! -e "$TMP/restored.sql" ]
}
test_restore_runs_on_empty_db() {
  _load_restore; _good_dump; FAKE_TABLES=0 restore_db
  assert_contains "$(cat "$TMP/restored.sql")" "CREATE TABLE t"
}
test_restore_runs_when_forced() {
  _load_restore; _good_dump; FORCE_RESTORE=1; FAKE_TABLES=5 restore_db
  assert_file "$TMP/restored.sql"
}
test_restore_plain_sql() {
  _load_restore; _good_dump; DB_DUMP="$TMP/d.sql"; restore_db
  assert_contains "$(cat "$TMP/restored.sql")" "INSERT INTO t"
}
test_restore_password_not_in_args() {
  _load_restore; _good_dump; echo "DB_ROOT_PASSWORD=hunter2" > "$INSTALL_DIR/.env"; restore_db
  assert_not_contains "$(cat "$TMP/docker.log")" hunter2
  assert_contains "$(cat "$TMP/docker.log")" 'MARIADB_ROOT_PASSWORD'
}
test_restore_migrates_when_app_running() {
  _load_restore; _good_dump; FORCE_RESTORE=1 FAKE_APP_RUNNING=1 restore_db
  assert_contains "$(cat "$TMP/docker.log")" "artisan migrate --force"
}
test_restore_no_migrate_when_app_down() {
  _load_restore; _good_dump; restore_db
  assert_not_contains "$(cat "$TMP/docker.log")" "artisan migrate"
}
test_restore_dry_run_touches_nothing() {
  _load_restore; _good_dump; DRY_RUN=1; out="$(restore_db)"
  assert_contains "$out" "+ "; [ ! -e "$TMP/restored.sql" ]
}
test_drive_fetch_picks_newest() {
  _load_restore
  cat > "$TMP/bin/rclone" <<'R'
#!/bin/sh
case "$1" in
  lsf) printf 'airlink_golden_2026-12-01_2300.sql.gz\nairlink_golden_2026-12-05_2300.sql.gz\nairlink_golden_2026-12-03_2300.sql.gz\n';;
  copyto) echo "$2 -> $3" >> "$TMP/rclone.log"; { head -c 3000 /dev/urandom | base64 -w0 | sed 's/^/-- /'; echo; echo 'CREATE TABLE t (a int);'; seq 1 300 | sed 's/.*/INSERT INTO t VALUES (&);/'; } | gzip > "$3";;
esac
R
  chmod +x "$TMP/bin/rclone"
  p="$(fetch_dump_from_drive)"
  assert_contains "$(cat "$TMP/rclone.log")" "2026-12-05_2300"; assert_file "$p"
}
test_drive_fetch_fails_when_none() {
  _load_restore; printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/rclone"; chmod +x "$TMP/bin/rclone"
  assert_fails fetch_dump_from_drive
}

test_restore_fails_closed_on_count_error() {
  _load_restore; _good_dump
  cat > "$TMP/bin/docker" <<'D'
#!/bin/sh
case "$*" in *information_schema*) exit 1;; *"exec -i"*) cat > "$TMP/restored.sql";; esac
exit 0
D
  out="$( (restore_db) 2>&1 )" && return 1
  assert_contains "$out" "database"; [ ! -e "$TMP/restored.sql" ]
}
test_restore_refuses_after_incomplete_previous_restore() {
  _load_restore; _good_dump; touch "$INSTALL_DIR/.restore-in-progress"
  out="$( (FAKE_TABLES=0 restore_db) 2>&1 )" && return 1
  assert_contains "$out" "incomplete"; [ ! -e "$TMP/restored.sql" ]
}
test_restore_force_overrides_incomplete_marker_and_clears_it() {
  _load_restore; _good_dump; touch "$INSTALL_DIR/.restore-in-progress"; FORCE_RESTORE=1
  restore_db; assert_file "$TMP/restored.sql"; [ ! -e "$INSTALL_DIR/.restore-in-progress" ]
}
test_restore_marker_left_when_restore_fails() {
  _load_restore; _good_dump
  printf '#!/bin/sh\ncase "$*" in *information_schema*) echo 0;; *"exec -i"*) cat >/dev/null; exit 1;; esac\nexit 0\n' > "$TMP/bin/docker"
  ( restore_db ) >/dev/null 2>&1 && return 1
  assert_file "$INSTALL_DIR/.restore-in-progress"
}

# A Local server fed by sync-local-compose.sh has docker-compose.yml (+ override), not docker-compose.local.yml.
test_restore_uses_shipped_compose_files() {
  _load_restore; _good_dump
  printf 'name: airlink3-golden-local\nservices: {}\n' > "$INSTALL_DIR/docker-compose.yml"
  echo 'services: {}' > "$INSTALL_DIR/docker-compose.override.yml"
  FORCE_RESTORE=1 FAKE_APP_RUNNING=1 restore_db
  l="$(cat "$TMP/docker.log")"
  assert_contains "$l" "compose -f $INSTALL_DIR/docker-compose.yml -f $INSTALL_DIR/docker-compose.override.yml --project-directory $INSTALL_DIR --env-file $INSTALL_DIR/.env ps --status running -q app"
  assert_contains "$l" "-f $INSTALL_DIR/docker-compose.override.yml --project-directory $INSTALL_DIR --env-file $INSTALL_DIR/.env exec -T app php artisan migrate --force"
  # a clone's docker-compose.local.yml still wins
  : > "$TMP/docker.log"; echo 'name: airlink3-golden-local' > "$INSTALL_DIR/docker-compose.local.yml"
  FORCE_RESTORE=1 FAKE_APP_RUNNING=1 restore_db
  assert_contains "$(cat "$TMP/docker.log")" "compose -f $INSTALL_DIR/docker-compose.local.yml --project-directory"
}
