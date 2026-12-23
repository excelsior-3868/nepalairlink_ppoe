_load_stack() {
  source "$REPO_ROOT/deploy/lib/common.sh"; source "$REPO_ROOT/deploy/lib/stack.sh"
  INSTALL_DIR="$TMP/repo"; mkdir -p "$INSTALL_DIR"
  printf "RADIUS_DOCKER_NETWORKS_SECRET=envsecret\nRADIUS_VIRTUAL_SERVER=allinone\nRADIUS_CLIENTS_CONF_NAME=clients-allinone.conf\n" > "$INSTALL_DIR/.env"
  mkdir -p "$TMP/bin"
  cat > "$TMP/bin/docker" <<'D'
#!/bin/sh
echo "$*" >> "$TMP/docker.log"
case "$*" in *"test -f"*) [ "${FAKE_EXISTS:-0}" = 1 ] && exit 0 || exit 1;; esac
exit 0
D
  chmod +x "$TMP/bin/docker"; export PATH="$TMP/bin:$PATH"
}
_good_clients() {
  cat > "$TMP/clients.conf" <<'C'
# client commented_out { no virtual_server here }
client allinone_docker {
	ipaddr = 172.30.0.0/16
	secret = "testing123"
	require_message_authenticator = yes
	virtual_server = allinone
}
client gol_5 {
	ipaddr = 10.0.0.1
	secret = nassecret
	virtual_server = allinone
}
C
}

test_clients_prepare_rewrites_allinone_docker_secret() {
  _load_stack; _good_clients
  prepare_radius_clients "$TMP/clients.conf" "$TMP/out.conf" envsecret allinone
  assert_contains "$(cat "$TMP/out.conf")" 'secret = "envsecret"'
  assert_contains "$(cat "$TMP/out.conf")" 'secret = nassecret'
  assert_not_contains "$(cat "$TMP/out.conf")" testing123
}
test_clients_prepare_rejects_block_without_virtual_server() {
  _load_stack; _good_clients
  printf 'client gol_9 {\n\tipaddr = 10.0.0.9\n\tsecret = x\n}\n' >> "$TMP/clients.conf"
  out="$( (prepare_radius_clients "$TMP/clients.conf" "$TMP/out.conf" s allinone) 2>&1 )" && return 1
  assert_contains "$out" gol_9
}
test_clients_prepare_rejects_wrong_virtual_server() {
  _load_stack; _good_clients
  printf 'client m_1 {\n\tipaddr = 10.0.0.9\n\tvirtual_server = mera\n}\n' >> "$TMP/clients.conf"
  out="$( (prepare_radius_clients "$TMP/clients.conf" "$TMP/out.conf" s allinone) 2>&1 )" && return 1
  assert_contains "$out" m_1
}
test_clients_missing_file_warns_not_fails() {
  _load_stack; DRY_RUN=0; RADIUS_CLIENTS_FILE=""
  assert_contains "$(place_radius_clients 2>&1)" "NAS"
}
test_clients_unreadable_file_fails() {
  _load_stack; DRY_RUN=0; RADIUS_CLIENTS_FILE="$TMP/nope"
  assert_fails place_radius_clients
}
test_clients_not_overwritten_without_force() {
  _load_stack; _good_clients; DRY_RUN=0; RADIUS_CLIENTS_FILE="$TMP/clients.conf"; FORCE_RESTORE=0
  FAKE_EXISTS=1 place_radius_clients
  ! grep -q "cp " "$TMP/docker.log" 2>/dev/null
  assert_not_contains "$(cat "$TMP/docker.log")" "clients-allinone.conf:"
}
test_clients_overwritten_with_force() {
  _load_stack; _good_clients; DRY_RUN=0; RADIUS_CLIENTS_FILE="$TMP/clients.conf"; FORCE_RESTORE=1
  FAKE_EXISTS=1 place_radius_clients
  assert_contains "$(cat "$TMP/docker.log")" "airlink3-golden-local_radius_shared"
}
test_clients_placed_when_absent() {
  _load_stack; _good_clients; DRY_RUN=0; RADIUS_CLIENTS_FILE="$TMP/clients.conf"
  FAKE_EXISTS=0 place_radius_clients
  assert_contains "$(cat "$TMP/docker.log")" "volume create airlink3-golden-local_radius_shared"
  assert_contains "$(cat "$TMP/docker.log")" "clients-allinone.conf"
}
test_vpn_missing_warns_not_fails() {
  _load_stack; DRY_RUN=0; VPN_FILE=""
  assert_contains "$(place_vpn 2>&1)" "tunnel"
}
test_vpn_given_but_unreadable_fails() {
  _load_stack; DRY_RUN=0; VPN_FILE="$TMP/nope.ovpn"; assert_fails place_vpn
}
test_vpn_mode_600() {
  _load_stack; DRY_RUN=0; echo "client" > "$TMP/o.ovpn"; VPN_FILE="$TMP/o.ovpn"; place_vpn
  assert_eq "$(stat -c %a "$INSTALL_DIR/vpn/olt.ovpn")" 600
  assert_eq "$(cat "$INSTALL_DIR/vpn/olt.ovpn")" client
}
test_stack_up_default_excludes_jobs() {
  _load_stack; DRY_RUN=1; ENABLE_JOBS=0
  out="$(stack_up)"
  assert_contains "$out" "up -d --build"; assert_not_contains "$out" "--profile jobs"
  assert_contains "$out" "docker-compose.local.yml"
}
test_stack_up_with_jobs_adds_profile() {
  _load_stack; DRY_RUN=1; ENABLE_JOBS=1
  assert_contains "$(stack_up)" "--profile jobs"
}

test_clients_dry_run_without_env_ok() {
  _load_stack; DRY_RUN=1; rm -f "$INSTALL_DIR/.env"; _good_clients; RADIUS_CLIENTS_FILE="$TMP/clients.conf"
  place_radius_clients
}

test_clients_prepare_follows_the_tenant_not_a_fixed_name() {
  _load_stack
  printf 'client golden_docker {\n\tipaddr = 172.30.0.0/16\n\tsecret = "old"\n\tvirtual_server = golden\n}\nclient gol_1 {\n\tipaddr = 10.0.0.1\n\tsecret = x\n\tvirtual_server = golden\n}\n' > "$TMP/clients.conf"
  prepare_radius_clients "$TMP/clients.conf" "$TMP/out.conf" newsecret golden
  assert_contains "$(cat "$TMP/out.conf")" 'secret = "newsecret"'
  out="$( (prepare_radius_clients "$TMP/clients.conf" "$TMP/out2.conf" s allinone) 2>&1 )" && return 1
  assert_contains "$out" "virtual_server = allinone"
}
test_clients_placed_under_the_configured_name() {
  _load_stack; DRY_RUN=0; FORCE_RESTORE=0
  printf 'RADIUS_VIRTUAL_SERVER=golden\nRADIUS_CLIENTS_CONF_NAME=clients-golden.conf\nRADIUS_DOCKER_NETWORKS_SECRET=s\n' > "$INSTALL_DIR/.env"
  printf 'client golden_docker {\n\tsecret = "x"\n\tvirtual_server = golden\n}\n' > "$TMP/clients.conf"; RADIUS_CLIENTS_FILE="$TMP/clients.conf"
  place_radius_clients
  assert_contains "$(cat "$TMP/docker.log")" "clients-golden.conf"
  assert_not_contains "$(cat "$TMP/docker.log")" "clients-allinone.conf"
}
test_clients_missing_tenant_setting_stops_with_its_name() {
  _load_stack; DRY_RUN=0; _good_clients; RADIUS_CLIENTS_FILE="$TMP/clients.conf"
  printf 'RADIUS_DOCKER_NETWORKS_SECRET=s\n' > "$INSTALL_DIR/.env"
  out="$( (place_radius_clients) 2>&1 )" && return 1
  assert_contains "$out" RADIUS_CLIENTS_CONF_NAME
}
