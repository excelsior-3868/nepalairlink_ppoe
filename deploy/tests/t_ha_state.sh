# Tests for deploy/ha/ha-state.sh (collector + standby page) and the finished install-ha.sh.
. "$REPO_ROOT/deploy/tests/ha_fakes.sh"
STATE="$REPO_ROOT/deploy/ha/ha-state.sh"

# _state_setup <site> <role> [mt-first]: fakes, env, a stub systemctl, a recording peer launcher, standby dir.
_state_setup() {
  _fakes_install "${3:-local}"; _ha_test_env "$1" "$2"
  export HA_STANDBY_DIR="$TMP/standby" HA_PEER_LAUNCH="$TMP/bin/fake-launch" HA_PEER_TIMEOUT=5
  mkdir -p "$HA_STANDBY_DIR"
  printf '#!/usr/bin/env bash\necho launched >> "$TMP/launch.log"\n' > "$TMP/bin/fake-launch"
  printf '#!/usr/bin/env bash\necho "systemctl $*" >> "$TMP/sys.log"\n[ "$1" = is-active ] && [ -e "$TMP/peer-unit-active" ] && exit 0\n[ "$1" = is-active ] && exit 3\nexit 0\n' > "$TMP/bin/systemctl"
  printf '#!/usr/bin/env bash\necho "systemd-run $*" >> "$TMP/sys.log"\n' > "$TMP/bin/systemd-run"
  chmod +x "$TMP/bin/fake-launch" "$TMP/bin/systemctl" "$TMP/bin/systemd-run"
  : > "$TMP/db.rules"
}
_state_peer_ok() { _rule db.rules '*' 'peer-sql*SELECT role*' 0 "$1"; }
_state_json() { python3 -c 'import json,sys;print(json.dumps(json.load(open(sys.argv[1]))[sys.argv[2]]))' "$HA_DIR/ha-state.json" "$1"; }

test_state_json_has_all_keys() {
  _state_setup local primary local
  _state_peer_ok secondary
  _rule db.rules '*' 'local-sql*updated_at*' 0 '1766300000'
  _rule db.rules '*' 'peer-sql*takeovers*' 0 '1766000000\tauto'
  _rule db.rules '*' 'peer-sql*orphans*' 0 'a.sql\t-\nb.sql\t+admin'
  _rule db.rules '*' 'local-sql: SHOW SLAVE*' 0 "$(printf ' Slave_IO_Running: Yes\\n Slave_SQL_Running: Yes\\n Seconds_Behind_Master: 4')"
  bash "$STATE" </dev/null
  python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
for k in "site role peer_role primary since replication tunnel_up mikrotik last_takeover orphans generated_at".split():
    assert k in d, k
assert d["site"]=="local" and d["role"]=="primary" and d["peer_role"]=="secondary"
assert d["primary"]=="local" and d["tunnel_up"] is True
assert d["mikrotik"]=={"configured":True,"reachable":True,"radius_order":["local","vps"]}, d["mikrotik"]
assert d["last_takeover"]["reason"]=="auto" and d["last_takeover"]["at"].endswith("Z")
assert d["orphans"]==[{"name":"a.sql","reviewed_by":None},{"name":"b.sql","reviewed_by":"admin"}], d["orphans"]
assert d["since"].endswith("Z")
' "$HA_DIR/ha-state.json"
}
test_state_replication_filled_on_secondary() {
  _state_setup vps secondary local
  _state_peer_ok primary
  _rule db.rules '*' 'local-sql: SHOW SLAVE*' 0 "$(printf ' Slave_IO_Running: Yes\\n Slave_SQL_Running: Yes\\n Seconds_Behind_Master: 7')"
  bash "$STATE" </dev/null
  assert_eq "$(_state_json replication)" '{"lag_s": 7, "io": "Yes", "sql": "Yes"}'
  assert_eq "$(_state_json primary)" '"local"'
}
test_state_peer_unknown_when_tunnel_down() {
  _state_setup local primary local
  _rule db.rules '*' 'peer-sql*' 1
  _rule db.rules '*' 'local-sql*updated_at*' 0 '1766300000'
  bash "$STATE" </dev/null
  assert_eq "$(_state_json peer_role)" '"unknown"'
  assert_eq "$(_state_json tunnel_up)" false
  assert_eq "$(_state_json role)" '"primary"'
  assert_eq "$(_state_json primary)" '"local"'
  assert_eq "$(_state_json orphans)" '[]'
  assert_eq "$(_state_json last_takeover)" null
  assert_eq "$(_state_json mikrotik)" '{"configured": true, "reachable": true, "radius_order": ["local", "vps"]}'
}
test_state_primary_unknown_when_order_and_roles_disagree() {
  _state_setup local primary vps      # MikroTik says vps first, this node thinks it is primary
  _state_peer_ok secondary
  bash "$STATE" </dev/null
  assert_eq "$(_state_json primary)" '"unknown"'
}
test_state_mikrotik_down() {
  _state_setup local primary local
  _state_peer_ok secondary; touch "$TMP/mt.down"
  bash "$STATE" </dev/null
  assert_eq "$(_state_json mikrotik)" '{"configured": true, "reachable": false, "radius_order": []}'
  assert_eq "$(_state_json primary)" '"unknown"'
}
test_state_never_writes_db_or_alerts() {
  _state_setup local primary local; _state_peer_ok secondary
  bash "$STATE" </dev/null
  ! grep -Eiq 'insert|update |delete|alter|set global|read_only|start slave|stop slave' "$TMP/order.log"
  [ ! -s "$HA_DIR/ha-alerts.log" ]
}
test_state_write_is_atomic_and_group_readable() {
  _state_setup local primary local; _state_peer_ok secondary
  echo '{"old":true}' > "$HA_DIR/ha-state.json"
  bash "$STATE" </dev/null
  ! ls "$HA_DIR" | grep -q 'tmp'
  assert_eq "$(stat -c %a "$HA_DIR/ha-state.json")" 640
  grep -q 'mv ' "$STATE"
  ! grep -Eq '> *"?\$HA_DIR/ha-state.json"?($| )' "$STATE"
}
test_state_renders_standby_page_on_vps_only() {
  _state_setup vps secondary vps; _state_peer_ok primary
  _rule db.rules '*' 'local-sql: SHOW SLAVE*' 0 "$(printf ' Slave_IO_Running: Yes\\n Slave_SQL_Running: Yes\\n Seconds_Behind_Master: 9')"
  bash "$STATE" </dev/null
  page="$(cat "$HA_STANDBY_DIR/index.html")"
  assert_contains "$page" "Golden is running on the Local server: open http://172.16.17.17 from the office network"
  assert_contains "$page" "9 s"
  assert_not_contains "$page" "@"
  assert_not_contains "$page" "src="
  rm -rf "$HA_STANDBY_DIR"; mkdir -p "$HA_STANDBY_DIR"
  _state_setup local primary local; _state_peer_ok secondary
  bash "$STATE" </dev/null
  [ ! -e "$HA_STANDBY_DIR/index.html" ]
}
test_state_standby_page_escapes_html() {
  _state_setup vps secondary vps; _state_peer_ok primary
  _rule db.rules '*' 'local-sql: SHOW SLAVE*' 0 "$(printf ' Slave_IO_Running: <script>alert(1)</script>\\n Slave_SQL_Running: Yes\\n Seconds_Behind_Master: 9')"
  bash "$STATE" </dev/null
  page="$(cat "$HA_STANDBY_DIR/index.html")"
  assert_not_contains "$page" "<script>"
  assert_contains "$page" "&lt;script&gt;"
  ! ls "$HA_STANDBY_DIR" | grep -q tmp
}
test_state_standby_page_without_replication_data() {
  _state_setup vps secondary vps; _state_peer_ok primary
  bash "$STATE" </dev/null
  assert_contains "$(cat "$HA_STANDBY_DIR/index.html")" "unknown"
}
test_state_launches_peer_requests_unless_unit_active() {
  _state_setup local primary local; _state_peer_ok secondary
  bash "$STATE" </dev/null
  assert_eq "$(cat "$TMP/launch.log")" launched
  rm "$TMP/launch.log"; touch "$TMP/peer-unit-active"
  bash "$STATE" </dev/null
  [ ! -e "$TMP/launch.log" ]
  [ -f "$HA_DIR/ha-state.json" ]
}
test_state_default_launch_resets_failed_unit_and_collects() {
  _state_setup local primary local; _state_peer_ok secondary
  unset HA_PEER_LAUNCH
  bash "$STATE" </dev/null
  log="$(cat "$TMP/sys.log")"
  assert_contains "$log" "systemd-run --collect --no-block --unit=golden-ha-peer"
  assert_contains "$log" "ha-agent.sh --peer-requests"
  # a failed transient unit would block every later launch: reset-failed comes first
  a="$(grep -n 'reset-failed golden-ha-peer' "$TMP/sys.log" | head -1 | cut -d: -f1)"
  b="$(grep -n '^systemd-run' "$TMP/sys.log" | head -1 | cut -d: -f1)"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
  # still not launched while the unit is active
  : > "$TMP/sys.log"; touch "$TMP/peer-unit-active"
  bash "$STATE" </dev/null
  ! grep -q '^systemd-run' "$TMP/sys.log"
}
test_state_hung_local_db_still_launches_and_writes_degraded_state() {
  _state_setup vps secondary vps; _state_peer_ok primary
  mv "$TMP/bin/docker" "$TMP/bin/docker.real"
  cat > "$TMP/bin/docker" <<'EOT'
#!/usr/bin/env bash
case " $* " in *" -h "*) exec "$TMP/bin/docker.real" "$@" ;; esac
exec sleep 60
EOT
  chmod +x "$TMP/bin/docker"
  export HA_LOCAL_TIMEOUT=1
  SECONDS=0; bash "$STATE" </dev/null; took=$SECONDS
  [ "$took" -lt 20 ]
  assert_eq "$(cat "$TMP/launch.log")" launched
  assert_eq "$(_state_json since)" null
  assert_eq "$(_state_json replication)" null
  assert_eq "$(_state_json role)" '"secondary"'
  assert_eq "$(_state_json peer_role)" '"primary"'
}
test_state_skips_when_locked() {
  _state_setup local primary local; _state_peer_ok secondary
  ( . "$REPO_ROOT/deploy/ha/lib/ha.sh"; ha_lock ha-state; bash "$STATE" </dev/null )
  [ ! -e "$HA_DIR/ha-state.json" ]
}
test_state_bounded_peer_timeout() {
  grep -q 'HA_PEER_TIMEOUT=5' "$STATE"
}
test_mt_radius_order_lists_ppp_entries() {
  _mt_setup
  echo '[{".id":"*9","address":"1.1.1.1","service":"hotspot"},{".id":"*1","address":"169.58.174.21","service":"ppp"},{".id":"*2","address":"172.16.17.17","service":"ppp"},{".id":"*3","address":"10.9.9.9","service":"ppp"}]' > "$TMP/stub.curl.out"
  assert_eq "$(mt_radius_order)" "vps local other"
}
test_mt_radius_order_unreachable() {
  _mt_setup; echo 28 > "$TMP/stub.curl.rc"
  rc=0; mt_radius_order >/dev/null || rc=$?
  assert_eq "$rc" 2
}

# ---- installer -------------------------------------------------------------------------------
_inst() { bash "$INSTALL_HA" --dry-run "$@" 2>&1; }

test_install_dry_run_lists_all_units_for_site() {
  out="$(_inst --site local --enable)"
  for u in golden-link golden-role-guard.timer golden-repl-monitor.timer golden-ha-agent.path golden-ha-agent.service \
           golden-ha-state.timer golden-ha-state.service; do
    assert_contains "$out" "$u"
  done
  assert_contains "$out" "+ systemctl enable --now golden-role-guard.timer"
  assert_contains "$out" "+ systemctl enable --now golden-repl-monitor.timer"
  assert_contains "$out" "+ systemctl enable --now golden-ha-agent.path"
  assert_contains "$out" "+ systemctl enable --now golden-ha-state.timer"
  assert_not_contains "$out" "golden-ha-watch"
  assert_not_contains "$out" "golden-standby"
  assert_not_contains "$out" "nginx"
  assert_contains "$out" "install -d -m 2750 -o root -g www-data /data/golden_billing/ha"
  assert_contains "$out" "install -d -m 2770 -o root -g www-data /data/golden_billing/ha/requests"
  out="$(_inst --site vps --enable)"
  for u in golden-link golden-role-guard.timer golden-repl-monitor.timer golden-ha-agent.path golden-ha-state.timer \
           golden-ha-watch.timer golden-ha-watch.service; do
    assert_contains "$out" "$u"
  done
  assert_contains "$out" "+ systemctl enable --now golden-ha-watch.timer"
  assert_contains "$out" "/var/www/golden-standby"
  assert_contains "$out" "nginx-golden-standby.conf"
  assert_not_contains "$out" "reload nginx"
  assert_not_contains "$out" "nginx -s"
  assert_not_contains "$out" "restart nginx"
}
test_install_default_enables_nothing() {
  for site in local vps; do
    out="$(_inst --site $site)"
    assert_not_contains "$out" "+ systemctl enable"
    assert_not_contains "$out" "systemctl start"
    assert_not_contains "$out" "write_file /etc/cron.d"
    assert_not_contains "$out" "crontab: comment out"
    assert_contains "$out" "not enabled without --enable"
    assert_contains "$out" "/etc/systemd/system/golden-role-guard.timer"   # units are still installed
  done
  # staged real run: units and env installed, no cron.d entry, root crontab untouched
  _cron_stub "$_OLD"
  bash "$INSTALL_HA" --site local >/dev/null 2>&1
  [ -f "$HA_INSTALL_ROOT/etc/systemd/system/golden-role-guard.timer" ]
  [ -f "$HA_INSTALL_ROOT/etc/golden-ha/ha.env" ]
  [ ! -e "$HA_INSTALL_ROOT/etc/cron.d/golden-ha" ]
  assert_eq "$(cat "$TMP/crontab.txt")" "$_OLD"
}
test_install_copies_whole_ha_tree() {
  out="$(_inst --site local)"
  assert_contains "$out" "/opt/golden-ha/deploy/ha"
  assert_contains "$out" "cp -a"
}
test_install_cron_logrotate_and_ha_dir() {
  out="$(_inst --site local --enable)"
  assert_contains "$out" "/etc/cron.d/golden-ha"
  assert_contains "$out" "/etc/logrotate.d/golden-freeradius"
  assert_contains "$out" "/etc/logrotate.d/golden-ha"
  assert_contains "$out" "/data/golden_billing/ha"
  assert_contains "$out" "www-data"
  out="$(_inst --site vps)"
  assert_contains "$out" "/var/lib/golden-ha"
  assert_not_contains "$out" "/data/golden_billing/ha"
}
test_install_ha_dir_is_overridable() {
  out="$(HA_DIR_OVERRIDE=/srv/x/ha _inst --site local)"
  assert_contains "$out" "/srv/x/ha"
  assert_not_contains "$out" "/data/golden_billing/ha"
}
test_install_renders_cron() {
  out="$(bash "$INSTALL_HA" --site local --render cron)"
  assert_contains "$out" "*/2 * * * * root /usr/bin/flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 /opt/golden-ha/deploy/ha/ovpn-health.sh >> /var/log/ovpn_health.log 2>&1"
  assert_contains "$out" "30 4 * * * root /opt/golden-ha/deploy/ha/radacct-retention.sh"
  assert_contains "$out" "SHELL=/bin/bash"
  # never on the VPS: its radacct volume belongs to the shared airlink-prod-freeradius
  out="$(bash "$INSTALL_HA" --site vps --render cron)"
  assert_contains "$out" "ovpn-health.sh"
  assert_not_contains "$out" "radacct-retention"
}

# ---- per-site compose .env and ha.env values (C1, I1, I2) -------------------------------------------
_staged_install() { # <site> [--enable]: staged real install under its own root; prints that root
  local root="$TMP/root-$1${2:-}"
  echo 'ssh-ed25519 AAAA k' > "$TMP/k.pub"
  if [ "$1" = vps ]; then
    HA_INSTALL_ROOT="$root" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" ${2:-} >/dev/null 2>&1
  else
    HA_INSTALL_ROOT="$root" bash "$INSTALL_HA" --site local ${2:-} >/dev/null 2>&1
  fi
  echo "$root"
}
test_install_writes_golden_db_cnf_per_site() {
  # Two machines, two server_ids: the VPS mounts golden-replica.cnf (20), Local golden-primary.cnf (10).
  r="$(_staged_install vps)"
  assert_eq "$(grep '^GOLDEN_DB_CNF=' "$r$REPO_ROOT/.env")" "GOLDEN_DB_CNF=golden-replica.cnf"
  r="$(_staged_install local)"
  assert_eq "$(grep '^GOLDEN_DB_CNF=' "$r$REPO_ROOT/.env")" "GOLDEN_DB_CNF=golden-primary.cnf"
  # the files those names point at
  grep -q '^server_id=20$' "$REPO_ROOT/docker/mariadb/conf.d/golden-replica.cnf"
  grep -q '^read_only=ON$' "$REPO_ROOT/docker/mariadb/conf.d/golden-replica.cnf"
  grep -q '^server_id=10$' "$REPO_ROOT/docker/mariadb/conf.d/golden-primary.cnf"
  # idempotent, and a default (non --enable) install already writes it (a file write, not an enable)
  r="$(_staged_install vps)"; HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" >/dev/null 2>&1
  assert_eq "$(grep -c '^GOLDEN_DB_CNF=' "$r$REPO_ROOT/.env")" 1
  assert_contains "$(_inst --site vps)" "+ set GOLDEN_DB_CNF=golden-replica.cnf in"
}
test_install_ha_env_compose_file_and_guard_jobs() {
  out="$(bash "$INSTALL_HA" --site vps --render ha-env)"
  assert_contains "$out" "COMPOSE_FILE=docker-compose.golden.yml"
  assert_contains "$out" "HA_GUARD_JOBS=0"
  assert_not_contains "$out" "@COMPOSE_FILE_LINE@"
  out="$(bash "$INSTALL_HA" --site local --render ha-env)"
  assert_not_contains "$out" $'\nCOMPOSE_FILE='
  assert_contains "$out" "# COMPOSE_FILE="
  # default install: HA_GUARD_JOBS stays 0; --enable (cut-over) writes 1
  r="$(_staged_install vps)"
  assert_eq "$(grep '^HA_GUARD_JOBS=' "$r/etc/golden-ha/ha.env")" "HA_GUARD_JOBS=0"
  grep -q '^COMPOSE_FILE=docker-compose.golden.yml$' "$r/etc/golden-ha/ha.env"
  _mt_seed "$r"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" --enable >/dev/null 2>&1
  assert_eq "$(grep '^HA_GUARD_JOBS=' "$r/etc/golden-ha/ha.env")" "HA_GUARD_JOBS=1"
  assert_eq "$(stat -c %a "$r/etc/golden-ha/ha.env")" 600
  assert_contains "$(_inst --site local --enable)" "+ set HA_GUARD_JOBS=1 in"
  assert_not_contains "$(_inst --site local)" "HA_GUARD_JOBS=1"
  # an existing VPS ha.env without COMPOSE_FILE gets it; an existing value is kept
  sed -i '/^COMPOSE_FILE=/d' "$r/etc/golden-ha/ha.env"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" >/dev/null 2>&1
  grep -q '^COMPOSE_FILE=docker-compose.golden.yml$' "$r/etc/golden-ha/ha.env"
  sed -i 's/^COMPOSE_FILE=.*/COMPOSE_FILE=x.yml/' "$r/etc/golden-ha/ha.env"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" >/dev/null 2>&1
  grep -q '^COMPOSE_FILE=x.yml$' "$r/etc/golden-ha/ha.env"
}
test_install_renders_agent_path_with_ha_dir() {
  out="$(bash "$INSTALL_HA" --site local --render agent-path)"
  assert_contains "$out" "PathChanged=/data/golden_billing/ha/requests/ha-request.json"
  assert_not_contains "$out" "/var/lib/golden-ha"
  out="$(bash "$INSTALL_HA" --site vps --render agent-path)"
  assert_contains "$out" "PathChanged=/var/lib/golden-ha/requests/ha-request.json"
  out="$(HA_DIR_OVERRIDE=/srv/x/ha bash "$INSTALL_HA" --site vps --render agent-path)"
  assert_contains "$out" "PathChanged=/srv/x/ha/requests/ha-request.json"
}
test_install_ha_env_example_is_placeholder_only() {
  ex="$REPO_ROOT/deploy/ha/ha.env.example"
  for k in HA_SITE HA_DIR COMPOSE_DIR DB_CONTAINER RADIUS_CONTAINER MT_URL MT_USER MT_PASS MT_PINNED_KEY \
           HA_ADMIN_PASSWORD REPL_GOLDEN_PASSWORD RESYNC_GOLDEN_PASSWORD HA_ALERT_WEBHOOK; do
    grep -q "^$k=" "$ex" || { echo "missing $k"; return 1; }
  done
  grep -q '^HA_SITE=@HA_SITE@' "$ex"
  grep -q '^HA_DIR=@HA_DIR@' "$ex"
  grep -qx 'MT_PASS=' "$ex"; grep -qx 'MT_URL=' "$ex"; grep -qx 'HA_ADMIN_PASSWORD=' "$ex"
  # no secret placeholder (they would make ha_load_env die): only the installer-rendered keys keep @...@
  ! grep -Ev '^(HA_SITE|HA_DIR|COMPOSE_DIR|DB_CONTAINER|RADIUS_CONTAINER)=' "$ex" | grep -Eq '^[A-Z_]+=.*@[A-Z_]+@'
  grep -q '^DB_CONTAINER=@DB_CONTAINER@$' "$ex"; grep -q '^RADIUS_CONTAINER=@RADIUS_CONTAINER@$' "$ex"
  grep -q '^@COMPOSE_FILE_LINE@$' "$ex"
  grep -q '^HA_GUARD_JOBS=0$' "$ex"
}
test_install_renders_ha_env_for_site() {
  out="$(bash "$INSTALL_HA" --site vps --render ha-env)"
  assert_contains "$out" "HA_SITE=vps"
  assert_contains "$out" "HA_DIR=/var/lib/golden-ha"
  assert_not_contains "$out" "@HA_SITE@"; assert_not_contains "$out" "@HA_DIR@"
}
test_install_ha_env_is_mode_600() {
  out="$(_inst --site local)"
  assert_contains "$out" "/etc/golden-ha/ha.env (mode 600)"
  E="$HA_INSTALL_ROOT/etc/golden-ha/ha.env"
  ( . "$INSTALL_HA"; DRY_RUN=0; SITE=local; ha_env_write )
  assert_eq "$(stat -c %a "$E")" 600
  grep -q '^HA_DIR=/data/golden_billing/ha' "$E"
  # an existing file keeps its secrets, HA_DIR is updated in place, mode goes back to 600
  sed -i 's/^MT_PASS=.*/MT_PASS=keepme/' "$E"; chmod 644 "$E"
  ( . "$INSTALL_HA"; DRY_RUN=0; SITE=local; HA_DIR_OVERRIDE=/srv/x/ha; ha_env_write )
  grep -q '^MT_PASS=keepme' "$E"
  grep -q '^HA_DIR=/srv/x/ha$' "$E"
  assert_eq "$(grep -c '^HA_DIR=' "$E")" 1
  assert_eq "$(stat -c %a "$E")" 600
}
test_install_sets_compose_env_idempotently() {
  mkdir -p "$HA_INSTALL_ROOT"; C="$HA_INSTALL_ROOT/c.env"; N="$HA_INSTALL_ROOT/n.env"
  printf 'FOO=1\nHA_DIR=/old\nBAR=2\n' > "$C"
  ( . "$INSTALL_HA"; DRY_RUN=0; set_env_var "$C" HA_DIR /data/golden_billing/ha; set_env_var "$C" HA_DIR /data/golden_billing/ha )
  assert_eq "$(grep -c '^HA_DIR=' "$C")" 1
  grep -q '^HA_DIR=/data/golden_billing/ha$' "$C"
  grep -q '^FOO=1$' "$C"; grep -q '^BAR=2$' "$C"
  : > "$N"
  ( . "$INSTALL_HA"; DRY_RUN=0; set_env_var "$N" HA_DIR /x )
  assert_eq "$(cat "$N")" "HA_DIR=/x"
  out="$(_inst --site local)"
  assert_contains "$out" "HA_DIR=/data/golden_billing/ha"
}
test_standby_nginx_snippet_matches_brief() {
  f="$REPO_ROOT/deploy/ha/vps/nginx-golden-standby.conf"
  # no interception of app responses: the maintenance 503 and API 5xx pass through
  ! grep -Eq '^[^#]*proxy_intercept_errors' "$f"
  ! grep -Eq '^[^#]*error_page[^;]*503' "$f"
  grep -q '^error_page 502 504 @standby;' "$f"
  grep -q 'location @standby' "$f"
  grep -q 'Cache-Control "no-store"' "$f"
  grep -q 'default_type text/html;' "$f"
  grep -q 'default_type application/json;' "$f"
  grep -q 'golden-standby' "$f"
  grep -q '\^/api/' "$f"
}
# Behaviour, with a throwaway nginx on loopback ports under $TMP (skipped where nginx or root is missing).
test_standby_nginx_snippet_behaviour() {
  # Tests that start real services run only on Local (it/web.sh covers this snippet there); this host is the
  # live VPS, so opt in explicitly with HA_NGINX_BEHAVIOUR=1.
  [ "${HA_NGINX_BEHAVIOUR:-}" = 1 ] || { echo "SKIP: set HA_NGINX_BEHAVIOUR=1 to start a throwaway nginx (covered by it/web.sh on Local)"; return 0; }
  command -v nginx >/dev/null 2>&1 && [ "$(id -u)" = 0 ] || { echo "skip: needs nginx and root"; return 0; }
  local S="$TMP/ngx" p1 p2 p3
  read -r p1 p2 p3 < <(python3 -c 'import socket
s=[socket.socket() for _ in range(3)]
[x.bind(("127.0.0.1",0)) for x in s]
print(*[x.getsockname()[1] for x in s])')
  mkdir -p "$S/www" "$S/logs"; echo STANDBY-PAGE > "$S/www/index.html"
  sed "s|/var/www/golden-standby|$S/www|" "$REPO_ROOT/deploy/ha/vps/nginx-golden-standby.conf" > "$S/snip.conf"
  cat > "$S/nginx.conf" <<EOT
user root; worker_processes 1; pid $S/nginx.pid; error_log $S/logs/error.log; daemon on;
events {}
http {
  access_log off; client_body_temp_path $S/cb; proxy_temp_path $S/pt; fastcgi_temp_path $S/ft; uwsgi_temp_path $S/ut; scgi_temp_path $S/st;
  # golden web down: p3 was only reserved and released, nothing listens there
  server { listen 127.0.0.1:$p1; location / { proxy_pass http://127.0.0.1:$p3; } include $S/snip.conf; }
  # golden web up, answering the maintenance 503 and an API 500
  server { listen 127.0.0.1:$p2; location / { proxy_pass http://127.0.0.1:$p2/_app\$request_uri; }
           location /_app/ { return 503 'MAINTENANCE'; } location /_app/api/ { return 500 '{"error":1}'; }
           include $S/snip.conf; }
}
EOT
  nginx -t -q -p "$S" -c "$S/nginx.conf" -e "$S/logs/error.log"
  # the stop is bound now (expanded paths): it runs even when an assertion below ends the test
  trap "nginx -p '$S' -c '$S/nginx.conf' -e '$S/logs/error.log' -s stop 2>/dev/null; sleep 0.3" EXIT
  nginx -p "$S" -c "$S/nginx.conf" -e "$S/logs/error.log"
  local i; for i in $(seq 1 50); do [ -s "$S/nginx.pid" ] && break; sleep 0.1; done
  _get() { curl -s -o "$S/body" -w '%{http_code}' "http://127.0.0.1:$1$2"; }
  assert_eq "$(_get "$p1" /)" 502;            assert_eq "$(cat "$S/body")" STANDBY-PAGE
  assert_eq "$(_get "$p1" /api/x)" 502;       assert_contains "$(cat "$S/body")" '"message"'
  assert_eq "$(_get "$p2" /)" 503;            assert_eq "$(cat "$S/body")" MAINTENANCE
  assert_eq "$(_get "$p2" /api/x)" 500;       assert_eq "$(cat "$S/body")" '{"error":1}'
  assert_contains "$(curl -sI "http://127.0.0.1:$p1/")" "no-store"
  assert_contains "$(curl -sI "http://127.0.0.1:$p1/api/x")" "application/json"
}
test_ha_state_units() {
  u="$REPO_ROOT/deploy/ha/systemd"
  grep -q 'ExecStart=/opt/golden-ha/deploy/ha/ha-state.sh' "$u/golden-ha-state.service"
  grep -q 'OnUnitActiveSec=30s' "$u/golden-ha-state.timer"
}

# ---- nothing outside $TMP: the installer must never touch the host it is tested on -------------
_host_snapshot() {
  ls -d /opt/golden-ha /etc/golden-ha /var/lib/golden-ha /var/www/golden-standby /data/golden_billing/ha \
        /etc/cron.d/golden-ha /etc/logrotate.d/golden-ha /etc/nginx/golden-standby.conf \
        /etc/systemd/system/golden-ha-* /etc/systemd/system/golden-link.service 2>/dev/null || true
}
test_install_tests_run_with_a_staging_root() {
  [ -n "${HA_INSTALL_ROOT:-}" ]
  case "$HA_INSTALL_ROOT" in "$TMP"/*) ;; *) echo "root not under TMP: $HA_INSTALL_ROOT"; return 1 ;; esac
}
test_install_never_touches_the_host() {
  before="$(_host_snapshot)"
  for site in local vps; do
    bash "$INSTALL_HA" --site "$site" --dry-run >/dev/null 2>&1
    bash "$INSTALL_HA" --site "$site" --render cron >/dev/null
    HA_ENV=/nonexistent bash "$REPO_ROOT/deploy/ha/ha-state.sh" </dev/null >/dev/null 2>&1 || true
  done
  # real (non-dry-run) paths: argument errors must happen before any change, a staged install stays in $TMP
  bash "$INSTALL_HA" --site vps --pubkey-file /dev/null >/dev/null 2>&1 || true
  bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 >/dev/null 2>&1 || true
  [ ! -e "$HA_INSTALL_ROOT/opt" ]            # validation died before install_tree copied anything
  echo 'ssh-ed25519 AAAA k' > "$TMP/k.pub"
  bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" >/dev/null 2>&1
  bash "$INSTALL_HA" --site local >/dev/null 2>&1
  [ -x "$HA_INSTALL_ROOT/opt/golden-ha/deploy/ha/ha-state.sh" ]
  assert_eq "$(stat -c %a "$HA_INSTALL_ROOT/etc/golden-ha/ha.env")" 600
  [ -f "$HA_INSTALL_ROOT/etc/nginx/golden-standby.conf" ]
  [ -f "$HA_INSTALL_ROOT/opt/golden-ha/deploy/lib/common.sh" ]
  grep -q 'PathChanged=/data/golden_billing/ha/requests/ha-request.json' "$HA_INSTALL_ROOT/etc/systemd/system/golden-ha-agent.path"
  # HA_DIR is not app-writable; only the requests drop dir is
  assert_eq "$(stat -c %a "$HA_INSTALL_ROOT/data/golden_billing/ha")" 2750
  assert_eq "$(stat -c %a "$HA_INSTALL_ROOT/data/golden_billing/ha/requests")" 2770
  assert_eq "$(_host_snapshot)" "$before"
}

# ---- hard guards ---------------------------------------------------------------------------------
test_install_rootless_call_in_test_context_dies_before_any_write() {
  before="$(_host_snapshot)"
  rc=0; ( . "$INSTALL_HA"; DRY_RUN=0; HA_INSTALL_ROOT=""; SITE=local; ha_paths; ha_env_write ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]
  rc=0; ( . "$INSTALL_HA"; DRY_RUN=0; HA_INSTALL_ROOT=""; SITE=local; ha_paths; set_env_var /etc/golden-ha-x.env K V ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]
  assert_eq "$(_host_snapshot)" "$before"
  [ ! -e /etc/golden-ha-x.env ]
  # and the whole script, not only its functions
  rc=0; HA_INSTALL_ROOT="" bash "$INSTALL_HA" --site local >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]
  assert_eq "$(_host_snapshot)" "$before"
}
test_install_refuses_targets_outside_the_staging_root() {
  mkdir -p "$HA_INSTALL_ROOT"
  rc=0; ( . "$INSTALL_HA"; DRY_RUN=0; set_env_var "$TMP/outside.env" K V ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]; [ ! -e "$TMP/outside.env" ]
  rc=0; HA_COMPOSE_ENV="$TMP/outside.env" bash "$INSTALL_HA" --site local >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]; [ ! -e "$TMP/outside.env" ]
  rc=0; ( . "$INSTALL_HA"; DRY_RUN=0; echo x | write_file "$TMP/outside.txt" 644 ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]; [ ! -e "$TMP/outside.txt" ]
}
test_install_real_run_requires_root_and_prints_targets() {
  # ha_preflight only checks and prints: safe to call directly with a faked id
  rc=0; out="$( . "$INSTALL_HA"; DRY_RUN=0; R=""; SITE=vps; ha_paths; R=""; id() { echo 1000; }; ha_preflight 2>&1 )" || rc=$?
  [ "$rc" -ne 0 ]; assert_contains "$out" "must run as root"
  out="$( . "$INSTALL_HA"; DRY_RUN=0; SITE=vps; HA_INSTALL_ROOT=""; ha_paths; id() { echo 0; }; ha_preflight 2>&1 )"
  assert_contains "$out" "REAL install on this host"
  assert_contains "$out" "/opt/golden-ha"; assert_contains "$out" "/etc/golden-ha"; assert_contains "$out" "/var/lib/golden-ha"
}

# ---- the old root-crontab ovpn-health line is replaced, not duplicated ------------------------------
_cron_stub() { # content of the fake root crontab
  printf '%s\n' "$1" > "$TMP/crontab.txt"
  printf '#!/usr/bin/env bash\nif [ "$1" = -l ]; then cat "$TMP/crontab.txt"; else cat > "$TMP/crontab.txt"; fi\n' > "$TMP/bin-crontab"
  chmod +x "$TMP/bin-crontab"; export HA_CRONTAB="$TMP/bin-crontab"
}
# _mt_seed [root]: MikroTik login filled in root's ha.env (default $HA_INSTALL_ROOT), as before a real --enable.
_mt_seed() {
  local e="${1:-$HA_INSTALL_ROOT}/etc/golden-ha/ha.env"
  mkdir -p "$(dirname "$e")"; touch "$e"
  sed -i '/^MT_\(URL\|USER\|PASS\|PINNED_KEY\)=/d' "$e"
  printf 'MT_URL=https://10.0.0.1\nMT_USER=ha\nMT_PASS=s\nMT_PINNED_KEY=sha256//abc=\n' >> "$e"
}
_OLD='*/2 * * * * /usr/bin/flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 /usr/local/sbin/ovpn-health.sh >> /var/log/ovpn_health.log 2>&1'
test_install_replaces_old_root_crontab_ovpn_line_once() {
  _cron_stub "$(printf '0 3 * * * /usr/local/bin/other.sh\n%s\n5 5 * * * /bin/true' "$_OLD")"; _mt_seed
  bash "$INSTALL_HA" --site local --enable >/dev/null 2>&1
  [ "$(grep -c '^[^#].*ovpn-health.sh' "$TMP/crontab.txt")" = 0 ]
  [ "$(grep -c '^# replaced by /etc/cron.d/golden-ha: .*ovpn-health.sh' "$TMP/crontab.txt")" = 1 ]
  grep -q 'other.sh' "$TMP/crontab.txt"; grep -q '/bin/true' "$TMP/crontab.txt"
  # the cron.d entry keeps flock, timeout 90 and the log name
  c="$(cat "$HA_INSTALL_ROOT/etc/cron.d/golden-ha")"
  assert_contains "$c" "flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 /opt/golden-ha/deploy/ha/ovpn-health.sh >> /var/log/ovpn_health.log"
  [ "$(grep -c 'ovpn-health.sh' "$HA_INSTALL_ROOT/etc/cron.d/golden-ha")" = 1 ]
}
test_install_ovpn_cron_replacement_is_idempotent() {
  _cron_stub "$_OLD"; _mt_seed
  bash "$INSTALL_HA" --site local --enable >/dev/null 2>&1
  cp "$TMP/crontab.txt" "$TMP/after1"
  bash "$INSTALL_HA" --site local --enable >/dev/null 2>&1
  cmp "$TMP/crontab.txt" "$TMP/after1"
  [ "$(grep -c 'replaced by' "$TMP/crontab.txt")" = 1 ]
}
test_install_dry_run_lists_the_crontab_replacement() {
  out="$(_inst --site local --enable)"
  assert_contains "$out" "crontab: comment out the existing root-crontab ovpn-health.sh line"
}
test_install_staged_run_never_touches_real_crontab() {
  unset HA_CRONTAB; _mt_seed
  out="$(bash "$INSTALL_HA" --site local --enable 2>&1)"
  assert_contains "$out" "root crontab not touched"
}

# ---- pre-deploy: --no-link, --compose-dir, site container names --------------------------------------------
test_install_no_link_skips_the_link_on_the_vps() {
  local r="$TMP/root-nolink" out
  out="$(HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --no-link 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "link: skipped (--no-link)"
  [ ! -e "$r/home/golden-link/.ssh/authorized_keys" ] || { echo "    authorized_keys written"; return 1; }
  [ ! -e "$r/etc/ssh/sshd_config.d/golden-link.conf" ] || { echo "    sshd snippet written"; return 1; }
  assert_not_contains "$out" "ufw allow from 172.30.0.0/16"
  assert_not_contains "$out" "useradd"
  assert_not_contains "$out" "reload ssh"
  # the rest is installed as usual
  [ -x "$r/opt/golden-ha/deploy/ha/role-guard.sh" ] && [ -e "$r/etc/golden-ha/ha.env" ] && [ -e "$r/etc/systemd/system/golden-role-guard.timer" ]
  # dry run, no --egress-ip / --pubkey-file needed
  out="$(_inst --site vps --no-link)"
  assert_contains "$out" "+ link: skipped (--no-link)"
  assert_not_contains "$out" "authorized_keys line"
  assert_not_contains "$out" "sshd -t"
  # without --no-link the dry run lists the link again, and a real run without the values still dies
  assert_contains "$(_inst --site vps)" "authorized_keys line"
  local rc=0; HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  # a later run without --no-link installs the link
  echo 'ssh-ed25519 AAAA k' > "$TMP/k.pub"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" >/dev/null 2>&1
  assert_file "$r/home/golden-link/.ssh/authorized_keys"
  assert_file "$r/etc/ssh/sshd_config.d/golden-link.conf"
  # Local: refused (the flag is VPS only)
  rc=0; out="$(bash "$INSTALL_HA" --site local --no-link --dry-run 2>&1)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "--no-link is for --site vps only"
}
test_install_compose_dir_sets_ha_env_and_compose_env() {
  local cd="$TMP/golden" r="$TMP/root-cd" out rc
  mkdir -p "$cd"; : > "$cd/docker-compose.golden.yml"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --no-link --compose-dir "$cd/" >/dev/null 2>&1
  assert_eq "$(grep '^COMPOSE_DIR=' "$r/etc/golden-ha/ha.env")" "COMPOSE_DIR=$cd"
  assert_eq "$(grep '^HA_DIR=' "$r$cd/.env")" "HA_DIR=/var/lib/golden-ha"
  assert_eq "$(grep '^GOLDEN_DB_CNF=' "$r$cd/.env")" "GOLDEN_DB_CNF=golden-replica.cnf"
  # an existing value is kept without --compose-dir, replaced with it
  sed -i 's|^COMPOSE_DIR=.*|COMPOSE_DIR=/srv/other|' "$r/etc/golden-ha/ha.env"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --no-link >/dev/null 2>&1
  assert_eq "$(grep '^COMPOSE_DIR=' "$r/etc/golden-ha/ha.env")" "COMPOSE_DIR=/srv/other"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --no-link --compose-dir "$cd" >/dev/null 2>&1
  assert_eq "$(grep -c '^COMPOSE_DIR=' "$r/etc/golden-ha/ha.env")" 1
  assert_eq "$(grep '^COMPOSE_DIR=' "$r/etc/golden-ha/ha.env")" "COMPOSE_DIR=$cd"
  # dry run shows it
  assert_contains "$(_inst --site vps --no-link --compose-dir "$cd")" "COMPOSE_DIR=$cd"
  # bad dirs: nothing changed
  for bad in "$TMP/missing" "$TMP" relative/dir; do
    rc=0; out="$(HA_INSTALL_ROOT="$TMP/root-bad" bash "$INSTALL_HA" --site vps --no-link --compose-dir "$bad" 2>&1)" || rc=$?
    assert_eq "$rc" 1 "($bad)"
    assert_contains "$out" "--compose-dir"
    [ ! -e "$TMP/root-bad" ] || { echo "    ($bad) the installer wrote files"; return 1; }
  done
  # Local needs docker-compose.yml or docker-compose.local.yml
  mkdir -p "$TMP/loc"; : > "$TMP/loc/docker-compose.golden.yml"
  rc=0; HA_INSTALL_ROOT="$TMP/root-loc" bash "$INSTALL_HA" --site local --compose-dir "$TMP/loc" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  : > "$TMP/loc/docker-compose.yml"
  HA_INSTALL_ROOT="$TMP/root-loc" bash "$INSTALL_HA" --site local --compose-dir "$TMP/loc" >/dev/null 2>&1
  assert_eq "$(grep '^COMPOSE_DIR=' "$TMP/root-loc/etc/golden-ha/ha.env")" "COMPOSE_DIR=$TMP/loc"
}
test_install_site_container_defaults() {
  # the names match the compose files
  grep -q 'container_name: airlink-mariadb-golden' "$REPO_ROOT/docker-compose.golden.yml"
  grep -q 'container_name: airlink-mariadb-golden' "$REPO_ROOT/docker-compose.local.yml"
  grep -q 'container_name: airlink-golden-freeradius' "$REPO_ROOT/docker-compose.local.yml"
  out="$(bash "$INSTALL_HA" --site vps --render ha-env)"
  assert_contains "$out" $'\nDB_CONTAINER=airlink-mariadb-golden\n'
  assert_contains "$out" $'\nRADIUS_CONTAINER=airlink-prod-freeradius\n'
  assert_contains "$out" "COMPOSE_FILE=docker-compose.golden.yml"
  out="$(bash "$INSTALL_HA" --site local --render ha-env)"
  assert_contains "$out" $'\nDB_CONTAINER=airlink-mariadb-golden\n'
  assert_contains "$out" $'\nRADIUS_CONTAINER=airlink-golden-freeradius\n'
  assert_not_contains "$out" "@DB_CONTAINER@"
  # an existing ha.env: missing or empty keys get the site default, existing values are kept
  local r="$TMP/root-ct" E
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --no-link >/dev/null 2>&1
  E="$r/etc/golden-ha/ha.env"
  sed -i -e '/^DB_CONTAINER=/d' -e 's/^RADIUS_CONTAINER=.*/RADIUS_CONTAINER=/' "$E"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --no-link >/dev/null 2>&1
  assert_eq "$(grep '^DB_CONTAINER=' "$E")" "DB_CONTAINER=airlink-mariadb-golden"
  assert_eq "$(grep '^RADIUS_CONTAINER=' "$E")" "RADIUS_CONTAINER=airlink-prod-freeradius"
  sed -i 's/^DB_CONTAINER=.*/DB_CONTAINER=custom-db/' "$E"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --no-link >/dev/null 2>&1
  assert_eq "$(grep '^DB_CONTAINER=' "$E")" "DB_CONTAINER=custom-db"
  assert_eq "$(stat -c %a "$E")" 600
}
# Pre-migration mode (runbook 1.15): a default re-install on Local keeps GOLDEN_DB_CNF=golden-local-precutover.cnf
# (writable); --enable (the cut-over) switches it to golden-primary.cnf. The VPS is never set to it.
test_install_keeps_local_precutover_cnf_until_enable() {
  local r; r="$(_staged_install local)"
  sed -i 's/^GOLDEN_DB_CNF=.*/GOLDEN_DB_CNF=golden-local-precutover.cnf/' "$r$REPO_ROOT/.env"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site local >/dev/null 2>&1
  assert_eq "$(grep '^GOLDEN_DB_CNF=' "$r$REPO_ROOT/.env")" "GOLDEN_DB_CNF=golden-local-precutover.cnf"
  assert_contains "$(_inst --site local)" "golden-local-precutover.cnf"
  local k; for k in MT_URL=https://192.0.2.1 MT_USER=u MT_PASS=p MT_PINNED_KEY=sha256//x; do
    sed -i "s|^${k%%=*}=.*|$k|" "$r/etc/golden-ha/ha.env"; done
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site local --enable >"$TMP/en.out" 2>&1 || { cat "$TMP/en.out"; return 1; }
  assert_eq "$(grep '^GOLDEN_DB_CNF=' "$r$REPO_ROOT/.env")" "GOLDEN_DB_CNF=golden-primary.cnf"
}
