_load_verify() {
  source "$REPO_ROOT/deploy/lib/common.sh"; source "$REPO_ROOT/deploy/lib/stack.sh"; source "$REPO_ROOT/deploy/lib/verify.sh"
  INSTALL_DIR="$TMP/repo"; mkdir -p "$INSTALL_DIR" "$TMP/bin"; printf "GOLDEN_WEB_PORT=8080\nRADIUS_VIRTUAL_SERVER=allinone\nRADIUS_CLIENTS_CONF_NAME=clients-allinone.conf\n" > "$INSTALL_DIR/.env"
  DRY_RUN=0; ENABLE_JOBS=0
  cat > "$TMP/bin/docker" <<'D'
#!/bin/sh
last=""; for a; do last="$a"; done
case "$*" in
  *State.Status*)
    case "$last" in airlink-queue-golden|airlink-scheduler-golden)
      [ "${FAKE_JOBS:-0}" = 1 ] && { echo "running "; exit 0; } || exit 1;; esac
    if echo " ${FAKE_DOWN:-} " | grep -q " $last "; then echo "exited "; else echo "running healthy"; fi ;;
  *NetworkSettings*) echo 172.30.0.5 ;;
  *radclient*) [ "${FAKE_RADIUS:-ok}" = none ] && echo "radclient: no response from server" || echo "Received Access-Reject Id 1" ;;
  *freeradius*" -Cx"*) exit "${FAKE_CFG_RC:-0}" ;;
  *"COUNT(*)"*) echo 7 ;;
  *) exit "${FAKE_DEFAULT_RC:-0}" ;;
esac
D
  printf '#!/bin/sh\necho "${FAKE_HTTP:-200}"\n' > "$TMP/bin/curl"
  printf '#!/bin/sh\necho "udp UNCONN 0 0 0.0.0.0:1812 0.0.0.0:*"\n' > "$TMP/bin/ss"
  chmod +x "$TMP/bin/"*; export PATH="$TMP/bin:$PATH" SS_CMD="$TMP/bin/ss"
}
test_verify_ok() { _load_verify; out="$(verify_stack 2>&1)"; assert_contains "$out" "PASS"; assert_not_contains "$out" "FAIL"; }
test_verify_fails_when_container_down() {
  _load_verify; FAKE_DOWN="airlink-nms-golden"; export FAKE_DOWN
  out="$(verify_stack 2>&1)" && return 1; assert_contains "$out" "FAIL"; assert_contains "$out" "airlink-nms-golden"
}
test_verify_fails_on_bad_http() { _load_verify; export FAKE_HTTP=502; ! verify_stack >/dev/null 2>&1; }
test_verify_fails_on_radius_config_error() { _load_verify; export FAKE_CFG_RC=1; out="$(verify_stack 2>&1)" && return 1; assert_contains "$out" "FAIL"; }
test_verify_fails_when_radius_silent() { _load_verify; export FAKE_RADIUS=none; out="$(verify_stack 2>&1)" && return 1; assert_contains "$out" "radclient"; }
test_verify_reports_jobs_off() { _load_verify; assert_contains "$(verify_stack 2>&1)" "off (expected)"; }
test_verify_reports_jobs_running() { _load_verify; export FAKE_JOBS=1; assert_contains "$(verify_stack 2>&1)" "running"; }
test_verify_uses_web_port_from_env() {
  _load_verify; printf '#!/bin/sh\necho "$@" >> "$TMP/curl.log"; echo 200\n' > "$TMP/bin/curl"
  TMP="$TMP" verify_stack >/dev/null 2>&1; assert_contains "$(cat "$TMP/curl.log")" "127.0.0.1:8080"
}
test_verify_dry_run() { _load_verify; DRY_RUN=1; assert_contains "$(verify_stack)" "+ "; }

test_full_dry_run_order() {
  _ok_preflight_env
  # A real .env may already exist at the repo root (the live checkout has one): the
  # dry-run must neither create nor modify it.
  before="$(stat -c '%Y %s' "$REPO_ROOT/.env" 2>/dev/null || echo none)"
  printf 'RADIUS_DOCKER_NETWORKS_SECRET=s\nTENANT_DB_HOST=allinone-mariadb\nRADIUS_VIRTUAL_SERVER=allinone\nRADIUS_CLIENTS_CONF_NAME=clients-allinone.conf\n' > "$TMP/s.env"
  head -c 3000 /dev/urandom | base64 > "$TMP/d.sql"; echo 'CREATE TABLE t(a int);' >> "$TMP/d.sql"
  out="$(bash "$REPO_ROOT/deploy/install.sh" --dry-run --secrets "$TMP/s.env" --db-dump "$TMP/d.sql" --only show_context,preflight,install_packages,write_env,place_vpn,place_radius_clients,db_up,restore_db,stack_up,setup_firewall,install_cron,verify_stack 2>&1)"
  last=0
  for step in show_context preflight install_packages write_env place_vpn place_radius_clients db_up restore_db stack_up setup_firewall install_cron verify_stack; do
    n="$(grep -n -- "== $step" <<<"$out" | head -1 | cut -d: -f1)"
    [ -n "$n" ] && [ "$n" -gt "$last" ] || { echo "step $step out of order or missing"; return 1; }
    last="$n"
  done
  after="$(stat -c '%Y %s' "$REPO_ROOT/.env" 2>/dev/null || echo none)"
  [ "$before" = "$after" ] || { echo ".env changed during dry-run ($before -> $after)"; return 1; }
}
