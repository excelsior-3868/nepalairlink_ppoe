# End-of-install verification: one PASS/FAIL line per check; non-zero exit if any FAIL.

FAILS=0
_pass() { echo "PASS  $*"; }
_fail() { echo "FAIL  $*"; FAILS=$((FAILS + 1)); }
_check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then _pass "$name"; else _fail "$name"; fi; }

_container_ok() { # running, and healthy if it has a healthcheck
  local s; s="$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null)" || return 1
  case "$s" in "running healthy"|"running ") return 0;; *) return 1;; esac
}

verify_stack() {
  if [ "$DRY_RUN" = 1 ]; then
    echo "+ verify: containers, web, /api/nms, UDP 1812, freeradius -Cx, radius settings, radclient probe, row counts, jobs state"; return 0
  fi
  FAILS=0
  local port; port="$(grep -E '^GOLDEN_WEB_PORT=' "$INSTALL_DIR/.env" 2>/dev/null | cut -d= -f2- || true)"; port="${port:-80}"
  local secret; secret="$(grep -E '^RADIUS_DOCKER_NETWORKS_SECRET=' "$INSTALL_DIR/.env" 2>/dev/null | cut -d= -f2- || true)"
  local fr=airlink-golden-freeradius c vserver; vserver="$(env_need RADIUS_VIRTUAL_SERVER)"

  for c in airlink-mariadb-golden $fr airlink-backend-golden airlink-nms-golden airlink-frontend-golden; do
    _check "container $c running/healthy" _container_ok "$c"
  done

  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/" 2>/dev/null || true)"
  [ "$code" = 200 ] && _pass "web UI http://127.0.0.1:${port}/ → 200" || _fail "web UI http://127.0.0.1:${port}/ → ${code:-no response}"
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/api/nms/" 2>/dev/null || true)"
  case "$code" in 502|503|504|000|"") _fail "NMS via nginx /api/nms/ → ${code:-no response}";; *) _pass "NMS via nginx /api/nms/ → $code";; esac

  local listing; listing="$("${SS_CMD:-ss}" -lnu 2>/dev/null || true)"
  grep -Eq '[:.]1812[[:space:]]' <<<"$listing" && _pass "UDP 1812 listening" || _fail "UDP 1812 not listening"

  # --- RADIUS configuration ---
  _check "freeradius config check (freeradius -Cx)" docker exec "$fr" freeradius -Cx -lstdout
  _check "radius settings: reject_delay=0, Expire-After, sql_${vserver} + ${vserver} site enabled" docker exec "$fr" sh -c \
    'v="$1"; grep -Eq "^[[:space:]]*reject_delay[[:space:]]*=[[:space:]]*0" /etc/freeradius/radiusd.conf &&
     grep -q "Expire-After" /etc/freeradius/dictionary &&
     test -e "/etc/freeradius/mods-enabled/sql_$v" && test -e "/etc/freeradius/sites-enabled/$v"' sh "$vserver"
  # Probe from the container's own golden_link address: source IP matches the tenant docker
  # client (172.30.0.0/16), so this exercises the tenant virtual server and its SQL module.
  # An Access-Reject for an unknown probe user proves the whole path; no reply is a failure.
  local ip out
  ip="$(docker inspect -f '{{(index .NetworkSettings.Networks "airlink_golden_local_net").IPAddress}}' "$fr" 2>/dev/null || true)"
  out="$(printf 'User-Name=verify-probe,User-Password=x,Message-Authenticator=0x00\n' | \
        docker exec -i "$fr" radclient -t 3 -r 1 "${ip:-127.0.0.1}:1812" auth "$secret" 2>&1 || true)"
  case "$out" in *"Received Access-"*) _pass "radclient probe → ${out##*Received }";; *) _fail "radclient probe got no reply (${out:-no output})";; esac

  # --- data ---
  local t n
  for t in users radcheck; do
    n="$(docker exec airlink-mariadb-golden sh -c "mariadb -uroot -p\"\$MARIADB_ROOT_PASSWORD\" -N -e 'SELECT COUNT(*) FROM airlink_golden.$t'" 2>/dev/null)" \
      && _pass "table $t: $n rows" || _fail "table $t not readable"
  done

  for c in airlink-queue-golden airlink-scheduler-golden; do
    if docker inspect -f '{{.State.Status}}' "$c" >/dev/null 2>&1; then echo "INFO  $c running"
    else echo "INFO  $c off (expected) — start with --enable-jobs"; fi
  done

  echo "--- verify: $FAILS failed"
  [ "$FAILS" -eq 0 ]
}
