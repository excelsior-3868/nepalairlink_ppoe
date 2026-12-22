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

test_compose_golden_mariadb_pinned_on_golden_link() {
  # The golden-link tunnel forwards to 172.30.0.2:3306 (sshd PermitOpen, golden-link.service): pinned.
  _dummy_env
  docker compose -f "$REPO_ROOT/docker-compose.golden.yml" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" \
    config --format json | python3 -c '
import json, sys
c = json.load(sys.stdin)
n = c["services"]["golden-mariadb"]["networks"]
assert n["golden_link"]["ipv4_address"] == "172.30.0.2", n
assert "default" in n, n
assert c["networks"]["golden_link"]["name"] == "airlink_golden_link", c["networks"]
'
  grep -q 'PermitOpen 172.30.0.2:3306' "$REPO_ROOT/deploy/ha/vps/sshd-golden-link.conf"
  grep -q ':172.30.0.2:3306' "$REPO_ROOT/deploy/ha/systemd/golden-link.service"
}

# --- ship-images.sh step 6 against a fake Local server (ssh runs the remote command locally) ---------
_ship_fake() { # <role or "none"> [deploy-up present: 1|0]
  mkdir -p "$TMP/bin" "$TMP/local" "$TMP/ha"
  printf 'TAG=old\n' > "$TMP/local/.env"
  printf 'LOCAL_HOST=h\nLOCAL_USER=u\nLOCAL_DIR=%s\nHA_DEPLOY_UP=%s\n' "$TMP/local" "$TMP/deploy-up" > "$TMP/ship.env"
  cat > "$TMP/bin/ssh" <<'EOT'
#!/usr/bin/env bash
# fake ssh: control-socket calls succeed, the remote command (last argument) runs here
for a in "$@"; do case "$a" in -O) exit 0 ;; esac; done
echo "ssh-cmd: ${!#}" >> "$TMP/ssh.log"
exec bash -c "${!#}"
EOT
  cat > "$TMP/bin/docker" <<'EOT'
#!/usr/bin/env bash
echo "docker $*" >> "$TMP/remote.log"
case "$*" in "inspect -f {{.State.Health.Status}} airlink-backend-golden") echo healthy ;; esac
exit 0
EOT
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/rsync"
  printf '#!/usr/bin/env bash\necho "sudo $*" >> "$TMP/remote.log"; exec "$@"\n' > "$TMP/bin/sudo"
  chmod +x "$TMP/bin/ssh" "$TMP/bin/docker" "$TMP/bin/rsync" "$TMP/bin/sudo"
  if [ "${2:-1}" = 1 ]; then
    cat > "$TMP/deploy-up" <<EOT
#!/usr/bin/env bash
echo "deploy-up \$*" >> "$TMP/remote.log"
case "$1" in none) exit 3 ;; primary) exit 0 ;; fail) exit 1 ;; *) exit 4 ;; esac
EOT
    chmod +x "$TMP/deploy-up"
  fi
  export PATH="$TMP/bin:$PATH"
}
_ship() { SHIP_ENV="$TMP/ship.env" bash "$REPO_ROOT/deploy/ship-images.sh" --tag t1 "$@" >"$TMP/ship.out" 2>&1; }

test_ship_images_non_primary_starts_database_only() {
  _ship_fake standby
  local rc=0; _ship || rc=$?
  assert_eq "$rc" 0
  r="$(cat "$TMP/remote.log")"
  assert_contains "$r" "deploy-up --expect-dir $TMP/local"
  assert_not_contains "$r" " up -d"                       # only deploy-up (DB + guard) started anything
  assert_not_contains "$r" "airlink-backend-golden"       # no wait for an app that must stay stopped
  assert_eq "$(cat "$TMP/local/.deployed_tag")" t1
  assert_contains "$(cat "$TMP/ship.out")" "not primary"
}
test_ship_images_primary_delegates_and_waits_for_health() {
  _ship_fake primary
  local rc=0; _ship --enable-jobs || rc=$?
  assert_eq "$rc" 0
  r="$(cat "$TMP/remote.log")"
  assert_contains "$r" "deploy-up --jobs --expect-dir $TMP/local"
  assert_not_contains "$r" " up -d"
  assert_contains "$r" "inspect -f {{.State.Health.Status}} airlink-backend-golden"
  assert_contains "$(cat "$TMP/ship.out")" "Deployed t1"
}
test_ship_images_pre_ha_keeps_todays_start() {
  for v in none absent; do
    rm -rf "$TMP/local" "$TMP/remote.log" "$TMP/deploy-up"
    if [ "$v" = none ]; then _ship_fake none 1; else _ship_fake none 0; fi
    local rc=0; _ship || rc=$?
    assert_eq "$rc" 0 "($v)"
    assert_contains "$(cat "$TMP/remote.log")" "docker compose up -d --no-build --pull never --remove-orphans" "($v)"
  done
}
test_ship_images_deploy_up_failure_stops_the_deploy() {
  _ship_fake fail
  local rc=0; _ship || rc=$?
  [ "$rc" -ne 0 ]
  assert_not_contains "$(cat "$TMP/remote.log")" " up -d"
  [ ! -e "$TMP/local/.deployed_tag" ]
}
# radacct DATETIMEs are written by FreeRADIUS with FROM_UNIXTIME(), i.e. in the database's time zone. The VPS
# database runs on UTC (no TZ), so Local's must too: else sessions after the cut-over are 5:45 h off the history.
test_compose_golden_mariadb_runs_on_utc_like_the_vps() {
  local tz
  tz="$(_cfg config --format json | python3 -I -c 'import json,sys; print((json.load(sys.stdin)["services"]["golden-mariadb"].get("environment") or {}).get("TZ",""))')"
  case "$tz" in ""|UTC|Etc/UTC) ;; *) echo "    Local golden-mariadb TZ=$tz (VPS: UTC)"; return 1 ;; esac
  tz="$(docker compose -f "$REPO_ROOT/docker-compose.golden.yml" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" config --format json 2>/dev/null \
        | python3 -I -c 'import json,sys; print((json.load(sys.stdin)["services"]["golden-mariadb"].get("environment") or {}).get("TZ",""))')"
  case "$tz" in ""|UTC|Etc/UTC) ;; *) echo "    VPS golden-mariadb TZ=$tz"; return 1 ;; esac
}
# Before the migration Local is not run by HA: HA_DEPLOY_UP=off in ship.env starts it as before (plain up -d,
# no sudo, no deploy-up), even though deploy-up.sh is installed there.
test_ship_images_deploy_up_off_starts_as_before() {
  _ship_fake primary
  sed -i 's/^HA_DEPLOY_UP=.*/HA_DEPLOY_UP=off/' "$TMP/ship.env"
  local rc=0; _ship || rc=$?
  assert_eq "$rc" 0
  r="$(cat "$TMP/remote.log")"
  assert_contains "$r" "docker compose up -d --no-build --pull never --remove-orphans"
  assert_not_contains "$r" "deploy-up"
  assert_not_contains "$r" "sudo"
  assert_contains "$(cat "$TMP/ship.out")" "pre-migration"
  assert_eq "$(cat "$TMP/local/.deployed_tag")" t1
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
