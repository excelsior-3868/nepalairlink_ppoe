COMPOSE="$REPO_ROOT/docker-compose.local.yml"
_dummy_env() {
  cat > "$TMP/.env" <<E
APP_KEY=base64:dGVzdA==
DB_ROOT_PASSWORD=r
DB_PASSWORD=airlink_pass
NMS_SECRET_KEY=n
RADIUS_DOCKER_NETWORKS_SECRET=testing123
TENANT_DB_HOST=allinone-mariadb
RADIUS_VIRTUAL_SERVER=allinone
RADIUS_CLIENTS_CONF_NAME=clients-allinone.conf
TENANT_DB_NAME=airlink_golden
TENANT_DB_USER=airlink
TENANT_DB_PASS=airlink_pass
RADIUS_SHARED_VOLUME=allinonehost_radius_shared
RADIUS_LOGS_VOLUME=allinonehost_radius_logs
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
  for s in allinone-mariadb freeradius app nms web docker-proxy; do assert_contains "$svc" "$s"; done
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
v=json.load(sys.stdin)["services"]["allinone-mariadb"]["volumes"]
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

test_compose_golden_mariadb_pinned_on_golden_link() {
  # The golden-link tunnel forwards to 172.30.0.2:3306 (sshd PermitOpen, golden-link.service): pinned.
  _dummy_env
  docker compose -f "$REPO_ROOT/docker-compose.golden.yml" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" \
    config --format json | python3 -c '
import json, sys
c = json.load(sys.stdin)
n = c["services"]["allinone-mariadb"]["networks"]
assert n["golden_link"]["ipv4_address"] == "172.30.0.2", n
assert "default" in n, n
assert c["networks"]["golden_link"]["name"] == "airlink_golden_link", c["networks"]
'
  grep -q 'PermitOpen 172.30.0.2:3306' "$REPO_ROOT/deploy/ha/vps/sshd-golden-link.conf"
  grep -q ':172.30.0.2:3306' "$REPO_ROOT/deploy/ha/systemd/golden-link.service"
}

# radacct DATETIMEs are written by FreeRADIUS with FROM_UNIXTIME(), i.e. in the database's time zone. The VPS
# database runs on UTC (no TZ), so Local's must too: else sessions after the cut-over are 5:45 h off the history.
test_compose_golden_mariadb_runs_on_utc_like_the_vps() {
  local tz
  tz="$(_cfg config --format json | python3 -I -c 'import json,sys; print((json.load(sys.stdin)["services"]["allinone-mariadb"].get("environment") or {}).get("TZ",""))')"
  case "$tz" in ""|UTC|Etc/UTC) ;; *) echo "    Local allinone-mariadb TZ=$tz (VPS: UTC)"; return 1 ;; esac
  tz="$(docker compose -f "$REPO_ROOT/docker-compose.golden.yml" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" config --format json 2>/dev/null \
        | python3 -I -c 'import json,sys; print((json.load(sys.stdin)["services"]["allinone-mariadb"].get("environment") or {}).get("TZ",""))')"
  case "$tz" in ""|UTC|Etc/UTC) ;; *) echo "    VPS allinone-mariadb TZ=$tz"; return 1 ;; esac
}
# The pre-migration database config for Local: the primary's settings, but writable.
test_ha_precutover_cnf_is_the_primary_but_writable() {
  local p="$REPO_ROOT/docker/mariadb/conf.d/golden-primary.cnf" c="$REPO_ROOT/docker/mariadb/conf.d/golden-local-precutover.cnf"
  assert_file "$c"
  assert_contains "$(cat "$c")" "read_only=OFF"
  assert_not_contains "$(cat "$c")" "read_only=ON"
  assert_eq "$(grep -v '^#' "$c" | grep -v read_only)" "$(grep -v '^#' "$p" | grep -v read_only)"
  src="$(_mariadb_cnf_source docker-compose.local.yml golden-local-precutover.cnf)"
  case "$src" in */golden-local-precutover.cnf) ;; *) echo "bad source $src"; return 1;; esac
}
# --- versioned images (deploy/build-push.sh -> VPS registry; Local pulls IMAGE_VERSION) ----------------
_ov() { # <IMAGE_VERSION or empty>: config of local + override as the Local server runs it
  _dummy_env; printf 'REGISTRY=127.0.0.1:5001\n' >> "$TMP/.env"; [ -z "$1" ] || printf 'IMAGE_VERSION=%s\n' "$1" >> "$TMP/.env"
  docker compose -f "$COMPOSE" -f "$REPO_ROOT/docker-compose.nexus.yml" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" --profile jobs config --format json
}
test_compose_override_images_follow_image_version() {
  local j; j="$(_ov v1.2.0)"
  for s in app:app queue:app scheduler:app nms:nms web:web freeradius:freeradius; do
    assert_eq "$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["services"][sys.argv[1]]["image"])' "${s%%:*}" <<<"$j")" \
      "127.0.0.1:5001/golden/${s#*:}:v1.2.0" "(${s%%:*})"
  done
  assert_eq "$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["services"]["app"].get("pull_policy",""))' <<<"$j")" missing
}
test_compose_override_needs_image_version() {
  if _ov "" >/dev/null 2>&1; then echo "    config succeeded without IMAGE_VERSION"; return 1; fi
}
test_compose_app_build_carries_the_version() {
  local j; j="$(_ov v1.2.0)"
  for s in app queue scheduler; do
    assert_eq "$(python3 -I -c 'import json,sys; a=json.load(sys.stdin)["services"][sys.argv[1]]["build"]["args"]; print(a["APP_VERSION"])' "$s" <<<"$j")" v1.2.0 "($s)"
  done
  grep -q '^ARG APP_VERSION' "$REPO_ROOT/docker/backend/Dockerfile.prod"
  grep -q '^ENV APP_VERSION=\$APP_VERSION APP_COMMIT=\$APP_COMMIT' "$REPO_ROOT/docker/backend/Dockerfile.prod"
}
