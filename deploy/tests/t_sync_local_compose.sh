# deploy/sync-local-compose.sh: copy the compose files and the MariaDB config to the Local server.
SLC="$REPO_ROOT/deploy/sync-local-compose.sh"
test_sync_local_compose_dry_run_copies_the_four_paths() {
  printf 'LOCAL_HOST=h\nLOCAL_USER=u\nLOCAL_PORT=2223\nLOCAL_DIR=/data/x\n' > "$TMP/local.env"
  out="$(LOCAL_ENV="$TMP/local.env" bash "$SLC" --dry-run 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "docker-compose.local.yml u@h:/data/x/docker-compose.yml"
  assert_contains "$out" "docker-compose.nexus.yml u@h:/data/x/docker-compose.override.yml"
  assert_contains "$out" "docker/mariadb/initdb.local u@h:/data/x/docker/mariadb/"
  assert_contains "$out" "docker/mariadb/conf.d u@h:/data/x/docker/mariadb/"
  assert_contains "$out" "ssh -p 2223"
  assert_not_contains "$out" "docker push"
  cmds="$(printf '%s\n' "$out" | grep '^+ ' || true)"
  assert_not_contains "$cmds" "up -d"                # copying files starts nothing
}
test_sync_local_compose_needs_its_settings() {
  assert_fails env LOCAL_ENV="$TMP/absent.env" bash "$SLC" --dry-run
  printf 'LOCAL_HOST=h\n' > "$TMP/local.env"
  assert_fails env LOCAL_ENV="$TMP/local.env" bash "$SLC" --dry-run
}
