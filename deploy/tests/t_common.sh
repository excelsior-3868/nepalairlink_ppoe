_load_common() { source "$REPO_ROOT/deploy/lib/common.sh"; }

test_args_defaults() {
  _load_common; parse_args
  assert_eq "$DRY_RUN" 0; assert_eq "$ENABLE_JOBS" 0; assert_eq "$FORCE_RESTORE" 0
  assert_eq "$DB_DUMP" ""; assert_eq "$DB_FROM_DRIVE" 0; assert_eq "$ONLY" ""
}
test_args_parse_all() {
  _load_common
  parse_args --dry-run --enable-jobs --force-restore --db-dump /d.sql.gz --secrets /s.env \
    --vpn-file /o.ovpn --radius-clients /c.conf --rclone-conf /r.conf --only a,b
  assert_eq "$DRY_RUN" 1; assert_eq "$ENABLE_JOBS" 1; assert_eq "$FORCE_RESTORE" 1
  assert_eq "$DB_DUMP" /d.sql.gz; assert_eq "$SECRETS_FILE" /s.env; assert_eq "$VPN_FILE" /o.ovpn
  assert_eq "$RADIUS_CLIENTS_FILE" /c.conf; assert_eq "$RCLONE_CONF" /r.conf; assert_eq "$ONLY" a,b
  parse_args --db-from-drive; assert_eq "$DB_FROM_DRIVE" 1
}
test_args_unknown_flag_fails() {
  _load_common
  out="$( (parse_args --bogus) 2>&1 )" && return 1
  assert_contains "$out" "--bogus"
}
test_args_missing_value_fails() {
  _load_common
  assert_fails parse_args --db-dump
}
test_install_dir_resolved_from_other_cwd() {
  _ok_preflight_env
  ln -s "$REPO_ROOT/deploy/install.sh" "$TMP/link-install.sh"
  out="$(cd / && bash "$TMP/link-install.sh" --dry-run --only show_context 2>&1)"
  assert_contains "$out" "INSTALL_DIR=$REPO_ROOT"
}
test_run_dry_run_prints_and_skips() {
  _load_common; DRY_RUN=1
  out="$(run touch "$TMP/marker")"
  assert_contains "$out" "+ touch $TMP/marker"
  [ ! -e "$TMP/marker" ]
}
test_run_executes_when_not_dry() {
  _load_common; DRY_RUN=0; run touch "$TMP/marker"; assert_file "$TMP/marker"
}
_ok_preflight_env() {
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' > "$TMP/os-release"
  export OS_RELEASE_FILE="$TMP/os-release" PREFLIGHT_EUID=0 PREFLIGHT_MIN_GB=0
  printf '#!/bin/sh\necho "State Recv-Q Send-Q Local Address:Port"\n' > "$TMP/ss"; chmod +x "$TMP/ss"
  export SS_CMD="$TMP/ss"
  mkdir -p "$TMP/bin"; printf '#!/bin/sh\ncase "$1" in ps) [ -n "$FAKE_OWN_STACK" ] && echo abc;; inspect) [ -n "$FAKE_FOREIGN" ] && echo "$FAKE_FOREIGN" || exit 1;; esac\nexit 0\n' > "$TMP/bin/docker"
  chmod +x "$TMP/bin/docker"; export PATH="$TMP/bin:$PATH"
  INSTALL_DIR="$REPO_ROOT"
}
test_preflight_ok() { _load_common; _ok_preflight_env; DRY_RUN=0; preflight; }
test_preflight_rejects_non_root() {
  _load_common; _ok_preflight_env; DRY_RUN=0; PREFLIGHT_EUID=1000
  out="$( (preflight) 2>&1 )" && return 1; assert_contains "$out" "root"
}
test_preflight_dry_run_allows_non_root() {
  _load_common; _ok_preflight_env; DRY_RUN=1; PREFLIGHT_EUID=1000; preflight
}
test_preflight_rejects_wrong_os() {
  _load_common; _ok_preflight_env; DRY_RUN=0
  printf 'ID=debian\nVERSION_ID="12"\n' > "$OS_RELEASE_FILE"
  out="$( (preflight) 2>&1 )" && return 1; assert_contains "$out" "Ubuntu"
}
test_preflight_rejects_busy_port() {
  _load_common; _ok_preflight_env; DRY_RUN=0
  printf '#!/bin/sh\necho "tcp LISTEN 0 511 0.0.0.0:80 0.0.0.0:*"\n' > "$SS_CMD"
  out="$( (preflight) 2>&1 )" && return 1; assert_contains "$out" "80"
}
test_preflight_rejects_busy_radius_udp() {
  _load_common; _ok_preflight_env; DRY_RUN=0
  printf '#!/bin/sh\necho "udp UNCONN 0 0 0.0.0.0:1812 0.0.0.0:*"\n' > "$SS_CMD"
  out="$( (preflight) 2>&1 )" && return 1; assert_contains "$out" "1812"
}
test_preflight_rejects_missing_compose_file() {
  _load_common; _ok_preflight_env; DRY_RUN=0; INSTALL_DIR="$TMP"
  out="$( (preflight) 2>&1 )" && return 1; assert_contains "$out" "docker-compose.local.yml"
}
test_preflight_rejects_low_disk() {
  _load_common; _ok_preflight_env; DRY_RUN=0; PREFLIGHT_MIN_GB=99999999
  out="$( (preflight) 2>&1 )" && return 1; assert_contains "$out" "disk"
}

test_args_rclone_remote() { _load_common; parse_args --rclone-remote gdrive-x; assert_eq "$RCLONE_REMOTE" gdrive-x; }

test_preflight_allows_busy_ports_when_own_stack_running() {
  _load_common; _ok_preflight_env; DRY_RUN=0; export FAKE_OWN_STACK=1
  printf '#!/bin/sh\necho "tcp LISTEN 0 511 0.0.0.0:80 0.0.0.0:*"\necho "udp UNCONN 0 0 0.0.0.0:1812 0.0.0.0:*"\n' > "$SS_CMD"
  preflight
}
test_preflight_rejects_foreign_golden_container() {
  _load_common; _ok_preflight_env; DRY_RUN=0; export FAKE_FOREIGN=airlink3-golden
  out="$( (preflight) 2>&1 )" && return 1
  assert_contains "$out" "airlink3-golden"; assert_contains "$out" "another"
}
test_only_still_runs_preflight() {
  _ok_preflight_env; export FAKE_FOREIGN=airlink3-golden
  out="$(bash "$REPO_ROOT/deploy/install.sh" --dry-run --only restore_db 2>&1)" && return 1
  assert_contains "$out" "another"
}
test_only_unknown_step_fails() {
  _ok_preflight_env
  out="$(bash "$REPO_ROOT/deploy/install.sh" --dry-run --only restor_db 2>&1)" && return 1
  assert_contains "$out" "restor_db"
}
test_preflight_accepts_shipped_local_compose_file() {
  # sync-local-compose.sh renames docker-compose.local.yml to docker-compose.yml on the Local server
  _load_common; _ok_preflight_env; DRY_RUN=0; INSTALL_DIR="$TMP"
  printf 'name: airlink3-golden-local\nservices: {}\n' > "$TMP/docker-compose.yml"
  preflight
  assert_eq "$(local_compose_files)" "$TMP/docker-compose.yml"
  echo 'services: {}' > "$TMP/docker-compose.override.yml"
  assert_eq "$(local_compose_args)" "-f $TMP/docker-compose.yml -f $TMP/docker-compose.override.yml"
}
test_preflight_rejects_foreign_docker_compose_yml() {
  # the repo's own docker-compose.yml (or any other stack's) is not the Local stack
  _load_common; _ok_preflight_env; DRY_RUN=0; INSTALL_DIR="$TMP"
  printf 'name: airlink3\nservices: {}\n' > "$TMP/docker-compose.yml"
  out="$( (preflight) 2>&1 )" && return 1; assert_contains "$out" "docker-compose.local.yml"
  rc=0; local_compose_files >/dev/null || rc=$?
  assert_eq "$rc" 1
}
