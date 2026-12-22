COMPOSE="$REPO_ROOT/docker-compose.local.yml"
_dummy_env() {
  cat > "$TMP/.env" <<E
APP_KEY=base64:dGVzdA==
DB_ROOT_PASSWORD=r
DB_PASSWORD=airlink_pass
NMS_SECRET_KEY=n
RADIUS_DOCKER_NETWORKS_SECRET=testing123
E
}
_cfg() { _dummy_env; docker compose -f "$COMPOSE" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" "$@"; }

test_compose_valid()          { _cfg config -q; }
test_compose_no_mera_refs() {
  ! grep -nE 'airlink_golden_link|airlink3-prod_radius_shared|airlink3-prod_radius_logs|airlink-prod-freeradius' "$COMPOSE"
}
test_compose_jobs_profile() {
  assert_contains "$(_cfg config --profiles)" jobs
  svc="$(_cfg config --services)"
  for s in golden-mariadb freeradius app nms web docker-proxy; do assert_contains "$svc" "$s"; done
  assert_not_contains "$svc" queue; assert_not_contains "$svc" scheduler
  assert_contains "$(_cfg --profile jobs config --services)" scheduler
}
test_compose_subnet()         { assert_contains "$(_cfg config)" 172.30.0.0/16; }
test_compose_nms_vpn_gated() {
  assert_not_contains "$(_cfg config)" /vpn/olt.ovpn
  echo "NMS_VPN_CONFIG=/vpn/olt.ovpn" >> "$TMP/.env"
  assert_contains "$(docker compose -f "$COMPOSE" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" config)" /vpn/olt.ovpn
}

test_compose_local_app_has_portal_env() {
  _dummy_env
  printf '%s\n' PORTAL_SECRET=abc123 PORTAL_TRUSTED_PEERS=1.2.3.4 PORTAL_CLIENT_CIDRS=10.9.0.0/16 \
    "PORTAL_COMPANY_NAME=Acme" >> "$TMP/.env"
  docker compose -f "$COMPOSE" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" \
    config --format json | python3 -c '
import json, sys
svc = json.load(sys.stdin)["services"]
want = {"PORTAL_SECRET": "abc123", "PORTAL_TRUSTED_PEERS": "1.2.3.4",
        "PORTAL_CLIENT_CIDRS": "10.9.0.0/16", "PORTAL_COMPANY_NAME": "Acme"}
for k, v in want.items():
    got = svc["app"]["environment"].get(k)
    assert got == v, "app %s: %r" % (k, got)
assert svc["web"]["environment"].get("PORTAL_SECRET") == "abc123", "web PORTAL_SECRET"
'
}

test_compose_default_network_pinned_for_cron_scripts() {
  out="$(_cfg config)"
  assert_contains "$out" 172.21.0.0/16; assert_contains "$out" 172.21.0.2
}

_mariadb_cnf_source() { # <compose file> <cnf name or empty>
  _dummy_env
  local out
  out="$(GOLDEN_DB_CNF="$2" docker compose -f "$REPO_ROOT/$1" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" config --format json)"
  python3 -c '
import json,sys
v=json.load(sys.stdin)["services"]["golden-mariadb"]["volumes"]
m=[x for x in v if x.get("target")=="/etc/mysql/conf.d/zz-golden-ha.cnf"]
assert m, "no ha cnf mount"
assert m[0].get("read_only") is True, "not read-only"
print(m[0]["source"])' <<<"$out"
}
test_compose_golden_mariadb_mounts_ha_cnf() {
  src="$(_mariadb_cnf_source docker-compose.golden.yml golden-replica.cnf)"
  case "$src" in */golden-replica.cnf) ;; *) echo "bad source $src"; return 1;; esac
  src="$(_mariadb_cnf_source docker-compose.golden.yml "")"
  case "$src" in */golden-primary.cnf) ;; *) echo "bad default $src"; return 1;; esac
}
test_compose_local_mariadb_mounts_ha_cnf() {
  src="$(_mariadb_cnf_source docker-compose.local.yml golden-replica.cnf)"
  case "$src" in */golden-replica.cnf) ;; *) echo "bad source $src"; return 1;; esac
  src="$(_mariadb_cnf_source docker-compose.local.yml "")"
  case "$src" in */golden-primary.cnf) ;; *) echo "bad default $src"; return 1;; esac
}
test_ship_images_syncs_conf_d() {
  printf 'LOCAL_HOST=h\nLOCAL_USER=u\n' > "$TMP/ship.env"
  out="$(SHIP_ENV="$TMP/ship.env" bash "$REPO_ROOT/deploy/ship-images.sh" --dry-run --skip-build 2>&1)"
  assert_contains "$out" "docker/mariadb/conf.d"
}
test_ha_cnf_files_have_required_options() {
  for f in primary replica; do
    c="$(cat "$REPO_ROOT/docker/mariadb/conf.d/golden-$f.cnf")"
    for o in read_only=ON log_bin=golden-bin binlog_format=ROW gtid_strict_mode=ON sync_binlog=1 \
             binlog_expire_logs_seconds=604800 log_slave_updates=ON replicate_do_db=airlink_golden slave_compressed_protocol=1; do
      assert_contains "$c" "$o" "($f)"
    done
  done
  assert_contains "$(cat "$REPO_ROOT/docker/mariadb/conf.d/golden-primary.cnf")" server_id=10
  assert_contains "$(cat "$REPO_ROOT/docker/mariadb/conf.d/golden-replica.cnf")" server_id=20
}

test_compose_app_ha_dir_readonly_with_requests_drop_dir() {
  for f in docker-compose.local.yml docker-compose.golden.yml; do
    assert_contains "$(cat "$REPO_ROOT/$f")" '- ${HA_DIR:-./ha}:/var/lib/golden-ha:ro'
    assert_contains "$(cat "$REPO_ROOT/$f")" '- ${HA_DIR:-./ha}/requests:/var/lib/golden-ha/requests'
    assert_contains "$(cat "$REPO_ROOT/$f")" 'GOLDEN_HA_DIR: /var/lib/golden-ha'
    assert_not_contains "$(cat "$REPO_ROOT/$f")" '${HA_DIR:-./ha}:/var/lib/golden-ha
'
  done
}
