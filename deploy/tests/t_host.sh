_load_host() { source "$REPO_ROOT/deploy/lib/common.sh"; source "$REPO_ROOT/deploy/lib/host.sh"; INSTALL_DIR="$TMP/repo"; mkdir -p "$INSTALL_DIR"; }
_secrets() { printf '%s\n' TENANT_DB_HOST=allinone-mariadb RADIUS_VIRTUAL_SERVER=allinone RADIUS_CLIENTS_CONF_NAME=clients-allinone.conf "$@" > "$TMP/secrets.env"; SECRETS_FILE="$TMP/secrets.env"; }
_getenv() { grep -E "^$1=" "$INSTALL_DIR/.env" | head -1 | cut -d= -f2-; }

test_env_generates_app_key_once() {
  _load_host; DRY_RUN=0; _secrets RADIUS_DOCKER_NETWORKS_SECRET=s3cret
  write_env; k1="$(_getenv APP_KEY)"; r1="$(_getenv DB_ROOT_PASSWORD)"
  case "$k1" in base64:*) ;; *) echo "bad key $k1"; return 1;; esac
  write_env; assert_eq "$(_getenv APP_KEY)" "$k1"; assert_eq "$(_getenv DB_ROOT_PASSWORD)" "$r1"
}
test_env_keeps_existing_app_and_nms_keys() {
  _load_host; DRY_RUN=0
  printf 'APP_KEY=base64:OLD\nNMS_SECRET_KEY=oldnms\n' > "$INSTALL_DIR/.env"
  _secrets RADIUS_DOCKER_NETWORKS_SECRET=s APP_KEY=base64:NEW NMS_SECRET_KEY=newnms
  write_env
  assert_eq "$(_getenv APP_KEY)" base64:OLD; assert_eq "$(_getenv NMS_SECRET_KEY)" oldnms
}
test_env_uses_secrets_file_keys_on_first_run() {
  _load_host; DRY_RUN=0
  _secrets RADIUS_DOCKER_NETWORKS_SECRET=s APP_KEY=base64:LIVE NMS_SECRET_KEY=livenms 'TOTP_ISSUER=Golden Billing Login' 'X=a=b'
  write_env
  assert_eq "$(_getenv APP_KEY)" base64:LIVE; assert_eq "$(_getenv NMS_SECRET_KEY)" livenms
  assert_eq "$(_getenv TOTP_ISSUER)" "Golden Billing Login"; assert_eq "$(_getenv X)" "a=b"
}
test_env_mode_600() {
  _load_host; DRY_RUN=0; _secrets RADIUS_DOCKER_NETWORKS_SECRET=s; write_env
  assert_eq "$(stat -c %a "$INSTALL_DIR/.env")" 600
}
test_env_forces_db_password() {
  _load_host; DRY_RUN=0; _secrets RADIUS_DOCKER_NETWORKS_SECRET=s DB_PASSWORD=other; write_env
  assert_eq "$(_getenv DB_PASSWORD)" airlink_pass
}
test_env_vpn_only_with_jobs() {
  _load_host; DRY_RUN=0; _secrets RADIUS_DOCKER_NETWORKS_SECRET=s
  ENABLE_JOBS=0; write_env; assert_eq "$(_getenv NMS_VPN_CONFIG)" ""
  ENABLE_JOBS=1; write_env; assert_eq "$(_getenv NMS_VPN_CONFIG)" /vpn/olt.ovpn
  ENABLE_JOBS=0; write_env; assert_eq "$(_getenv NMS_VPN_CONFIG)" ""
}
test_env_missing_required_fails_noninteractive() {
  _load_host; DRY_RUN=0; SECRETS_FILE=""
  out="$( (write_env) 2>&1 </dev/null )" && return 1
  assert_contains "$out" RADIUS_DOCKER_NETWORKS_SECRET
}
test_env_warns_without_nms_key() {
  _load_host; DRY_RUN=0; _secrets RADIUS_DOCKER_NETWORKS_SECRET=s
  assert_contains "$(write_env 2>&1)" NMS_SECRET_KEY
}
test_env_dry_run_writes_nothing() {
  _load_host; DRY_RUN=1; _secrets RADIUS_DOCKER_NETWORKS_SECRET=s; write_env
  [ ! -e "$INSTALL_DIR/.env" ]
}
test_env_does_not_echo_secrets() {
  _load_host; DRY_RUN=0; _secrets RADIUS_DOCKER_NETWORKS_SECRET=TOPSECRETVALUE
  assert_not_contains "$(write_env 2>&1)" TOPSECRETVALUE
}
test_packages_dry_run_lists_commands() {
  _load_host; DRY_RUN=1
  mkdir -p "$TMP/bin"; printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/docker"; chmod +x "$TMP/bin/docker"
  export PATH="$TMP/bin:/usr/bin:/bin"   # `docker compose version` fails => docker repo step included
  out="$(install_packages)"
  assert_contains "$out" "apt-get"; assert_contains "$out" docker-ce; assert_contains "$out" python3-pymysql
  assert_contains "$out" python3-cryptography; assert_contains "$out" rclone; assert_contains "$out" Asia/Kathmandu
}
test_packages_skip_docker_repo_if_present() {
  _load_host; DRY_RUN=1
  mkdir -p "$TMP/bin"; printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/docker"; chmod +x "$TMP/bin/docker"
  export PATH="$TMP/bin:/usr/bin:/bin"
  assert_not_contains "$(install_packages)" docker-ce
}

test_env_strips_inline_comments_and_quotes() {
  _load_host; DRY_RUN=0
  _secrets 'RADIUS_DOCKER_NETWORKS_SECRET="quoted s3"   # note' 'GOLDEN_WEB_PORT=8080   # port' 'NMS_SECRET_KEY=abc'
  write_env
  assert_eq "$(_getenv RADIUS_DOCKER_NETWORKS_SECRET)" "quoted s3"
  assert_eq "$(_getenv GOLDEN_WEB_PORT)" 8080; assert_eq "$(_getenv NMS_SECRET_KEY)" abc
}
test_env_empty_value_is_generated() {
  _load_host; DRY_RUN=0
  _secrets RADIUS_DOCKER_NETWORKS_SECRET=s 'DB_ROOT_PASSWORD=     # generated if empty' 'APP_KEY='
  write_env
  v="$(_getenv DB_ROOT_PASSWORD)"; assert_eq "${#v}" 32
  case "$(_getenv APP_KEY)" in base64:?*) ;; *) return 1;; esac
}
test_env_rejects_placeholders() {
  _load_host; DRY_RUN=0; _secrets RADIUS_DOCKER_NETWORKS_SECRET=CHANGE_ME
  out="$( (write_env) 2>&1 )" && return 1; assert_contains "$out" RADIUS_DOCKER_NETWORKS_SECRET
  _secrets RADIUS_DOCKER_NETWORKS_SECRET=ok APP_KEY=base64:CHANGE_ME_same_as_live_server
  out="$( (write_env) 2>&1 )" && return 1; assert_contains "$out" APP_KEY
}
test_secrets_template_has_no_inline_comments() {
  ! grep -E '^[A-Z_]+=.*[[:space:]]#' "$REPO_ROOT/deploy/secrets.example.env"
}

test_env_requires_tenant_settings_and_names_the_missing_one() {
  _load_host; DRY_RUN=0
  for k in TENANT_DB_HOST RADIUS_VIRTUAL_SERVER RADIUS_CLIENTS_CONF_NAME; do
    printf '%s\n' TENANT_DB_HOST=h RADIUS_VIRTUAL_SERVER=v RADIUS_CLIENTS_CONF_NAME=c.conf RADIUS_DOCKER_NETWORKS_SECRET=s | grep -v "^$k=" > "$TMP/secrets.env"; SECRETS_FILE="$TMP/secrets.env"
    out="$( (write_env) 2>&1 )" && { echo "write_env succeeded without $k"; return 1; }
    assert_contains "$out" "$k" || return 1
  done
}
test_env_writes_tenant_settings_for_the_radius_container() {
  _load_host; DRY_RUN=0
  printf '%s\n' TENANT_DB_HOST=golden-mariadb RADIUS_VIRTUAL_SERVER=golden RADIUS_CLIENTS_CONF_NAME=clients-golden.conf RADIUS_DOCKER_NETWORKS_SECRET=dsec > "$TMP/secrets.env"; SECRETS_FILE="$TMP/secrets.env"
  write_env
  assert_eq "$(_getenv TENANT_DB_HOST)" golden-mariadb; assert_eq "$(_getenv RADIUS_VIRTUAL_SERVER)" golden
  assert_eq "$(_getenv RADIUS_CLIENTS_CONF_NAME)" clients-golden.conf
  assert_eq "$(_getenv TENANT_DB_NAME)" airlink_golden; assert_eq "$(_getenv TENANT_DB_USER)" airlink
  assert_eq "$(_getenv TENANT_DB_PASS)" airlink_pass; assert_eq "$(_getenv TENANT_DOCKER_SECRET)" dsec
}
