# Scenario fakes for the planned-switch and host-agent tests. Sourced by t_ha_agent.sh and
# t_ha_failback.sh (not a t_*.sh file itself, so run.sh does not source it directly).
#
# _fakes_install <mt-first local|vps> [dns-address]
#   $TMP/bin/docker  routes each call to a target (local-sql, peer-sql, radmin, compose) and answers
#                    from $TMP/db.rules; every call is one line in $TMP/order.log ("[maint]" appended
#                    while $HA_DIR/maintenance exists).
#   $TMP/bin/curl    a stateful MikroTik: $TMP/mt.first (local|vps) and $TMP/mt.dns, changed by
#                    POST radius/move and PATCH ip/dns/static/*A. $TMP/mt.rules injects answers,
#                    $TMP/mt.down makes every call fail (exit 28), $TMP/mt.on-move = error|lost|down.
#   Crash: $TMP/crash-on holds a substring; the first docker/curl call whose order.log line contains it
#   kills its whole session (run the script under `setsid -w`; `timeout` makes process groups of its own),
#   the session leader (the switch script) first so it cannot run on, right after the call took effect.
#   FAKE_LOG / FAKE_DB_RULES override order.log / db.rules (a second site's guard in the same test).
#   "[role=X]" is appended to docker lines while $HA_DIR/role exists.
#   $TMP/bin/sleep   instant; with $TMP/run-guard-in-sleep it runs the real role guard once and
#                    records its exit code and the number of calls it made (guard-during.*).
# _rule <file> <count|*> <glob> <rc> [output]: append a rule; the LAST matching rule wins, a counted
#   rule disappears after <count> matches. Output understands \n and \t.

_fakes_install() {
  mkdir -p "$TMP/bin"
  echo "$1" > "$TMP/mt.first"
  echo "${2:-169.58.174.21}" > "$TMP/mt.dns"
  : > "$TMP/order.log"
  cat > "$TMP/bin/fake-answer" <<'EOT'
#!/usr/bin/env python3
import fnmatch, sys
path, key = sys.argv[1], sys.argv[2]
try:
    lines = [l for l in open(path).read().split('\n') if l]
except FileNotFoundError:
    sys.exit(99)
for i in range(len(lines) - 1, -1, -1):
    cnt, glob, rc, out = (lines[i].split('\t', 3) + [''])[:4]
    if fnmatch.fnmatchcase(key, glob):
        if cnt != '*':
            n = int(cnt) - 1
            if n <= 0:
                del lines[i]
            else:
                lines[i] = '\t'.join([str(n), glob, rc, out])
            with open(path, 'w') as f:
                f.write('\n'.join(lines) + ('\n' if lines else ''))
        out = out.encode().decode('unicode_escape')
        if out and not out.endswith('\n'):
            out += '\n'
        sys.stdout.write(out)
        sys.exit(int(rc))
sys.exit(99)
EOT
  # Kills the session only when its leader is a switch script started by a test under setsid.
  cat > "$TMP/bin/fake-crash" <<'EOT'
#!/usr/bin/env bash
sid="$(ps -o sid= -p $$ | tr -d ' ')"
case "$(tr '\0' ' ' < "/proc/$sid/cmdline" 2>/dev/null)" in
  *failback-to-local.sh*|*takeover-planned.sh*) kill -KILL "$sid"; pkill -KILL -s "$sid" ;;
  *) echo "fake-crash: session leader is not a switch script, not killing" >&2; exit 1 ;;
esac
EOT
  cat > "$TMP/bin/docker" <<'EOT'
#!/usr/bin/env bash
echo "docker $*" >> "$TMP/calls.log"
sql=""
case " $* " in *" -i "*) [ -t 0 ] || sql="$(cat)" ;; esac
tgt=local
case " $* " in *" -h "*) tgt=peer ;; esac
case " $* " in *" radmin "*) tgt=radmin ;; *" compose "*) tgt=compose ;; esac
if [ -n "$sql" ]; then key="$tgt-sql: $(printf '%s' "$sql" | tr '\n' ' ')"; else key="$tgt: $*"; fi
m=""; [ -e "$HA_DIR/maintenance" ] && m=" [maint]"
[ -e "$HA_DIR/role" ] && m="$m [role=$(cat "$HA_DIR/role")]"
echo "$key$m" >> "${FAKE_LOG:-$TMP/order.log}"
out="$(fake-answer "${FAKE_DB_RULES:-$TMP/db.rules}" "$key")"; rc=$?
[ "$rc" = 99 ] && rc=0
[ -n "$out" ] && printf '%s\n' "$out"
if [ -f "$TMP/crash-on" ] && [ ! -e "$TMP/crashed" ]; then
  case "$key" in *"$(cat "$TMP/crash-on")"*) echo "$key" > "$TMP/crashed"; echo "CRASH" >> "${FAKE_LOG:-$TMP/order.log}"; fake-crash ;; esac
fi
exit "$rc"
EOT
  cat > "$TMP/bin/curl" <<'EOT'
#!/usr/bin/env bash
echo "$*" >> "$TMP/curl.args"
[ -t 0 ] || cat > /dev/null
m=GET d="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) m="$2"; shift 2 ;;
    -d) d="$2"; shift 2 ;;
    -H|-m|-K|--pinnedpubkey) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
p="${url#*/rest/}"; key="$m $p"
line="mt: $key${d:+ $d}"
echo "$line" >> "${FAKE_LOG:-$TMP/order.log}"
crash_check() {
  if [ -f "$TMP/crash-on" ] && [ ! -e "$TMP/crashed" ]; then
    case "$line" in *"$(cat "$TMP/crash-on")"*) echo "$line" > "$TMP/crashed"; echo "CRASH" >> "${FAKE_LOG:-$TMP/order.log}"; fake-crash ;; esac
  fi
}
trap crash_check EXIT
[ -e "$TMP/mt.down" ] && exit 28
out="$(fake-answer "$TMP/mt.rules" "$key")"; rc=$?
if [ "$rc" != 99 ]; then printf '%s\n' "$out"; exit "$rc"; fi
L='{".id":"*L","address":"172.16.17.17","service":"ppp"}'
V='{".id":"*V","address":"169.58.174.21","service":"ppp"}'
case "$key" in
  "GET radius")
    if [ "$(cat "$TMP/mt.first")" = local ]; then echo "[$L,$V]"; else echo "[$V,$L]"; fi ;;
  "POST radius/move")
    mode="$(cat "$TMP/mt.on-move" 2>/dev/null)"
    case "$mode" in
      error) echo '{"error":400,"message":"failure"}'; exit 0 ;;
      down) touch "$TMP/mt.down"; exit 28 ;;
    esac
    case "$d" in *'"*L"'*) echo local > "$TMP/mt.first" ;; *'"*V"'*) echo vps > "$TMP/mt.first" ;; esac
    [ "$mode" = lost ] && exit 28
    echo '[]' ;;
  "GET ip/dns/static")
    echo "[{\".id\":\"*A\",\"name\":\"golden-disabled.nepalairlink.com\",\"address\":\"$(cat "$TMP/mt.dns")\"}]" ;;
  "PATCH ip/dns/static/*A")
    python3 -c 'import json,sys; print(json.loads(sys.argv[1])["address"])' "$d" > "$TMP/mt.dns"; echo '{}' ;;
  "POST export") echo '# export' ;;
  *) echo '[]' ;;
esac
exit 0
EOT
  cat > "$TMP/bin/sleep" <<'EOT'
#!/usr/bin/env bash
if [ -f "$TMP/run-guard-in-sleep" ] && [ ! -f "$TMP/guard-during.rc" ]; then
  before=$(wc -l < "$TMP/order.log")
  bash "$REPO_ROOT/deploy/ha/role-guard.sh" > "$TMP/guard-during.out" 2>&1
  echo $? > "$TMP/guard-during.rc"
  echo $(( $(wc -l < "$TMP/order.log") - before )) > "$TMP/guard-during.calls"
fi
exit 0
EOT
  # A fake guard for the post-switch run (the real guard is exercised by the in-sleep run).
  cat > "$TMP/bin/fake-guard" <<'EOT'
#!/usr/bin/env bash
echo "fake-guard role=$(cat "$HA_DIR/role")" >> "$TMP/order.log"
EOT
  chmod +x "$TMP/bin/fake-crash" "$TMP/bin/fake-answer" "$TMP/bin/docker" "$TMP/bin/curl" "$TMP/bin/sleep" "$TMP/bin/fake-guard"
  export PATH="$TMP/bin:$PATH" HA_GUARD_CMD="$TMP/bin/fake-guard"
}

_rule() { # file count glob rc [output]
  printf '%s\t%s\t%s\t%s\n' "$2" "$3" "$4" "${5:-}" >> "$TMP/$1"
}

# _ha_test_env <site> <marker>: ha.env for the switch tests (fast polls, no waiting anywhere).
_ha_test_env() {
  export HA_DIR="$TMP/ha"; mkdir -p "$HA_DIR/requests"
  cat > "$TMP/ha.env" <<EOT
HA_SITE=$1
HA_DIR=$HA_DIR
COMPOSE_DIR=$TMP/compose
DB_CONTAINER=golden-db
RADIUS_CONTAINER=golden-radius
RADIUS_VIRTUAL_SERVER=allinone
MT_URL=https://10.0.0.1
MT_USER=ha
MT_PASS=secret
MT_PINNED_KEY=abc123
HA_ADMIN_PASSWORD=adminpw
REPL_GOLDEN_PASSWORD=replpw
HA_AGENT_ACTIONS=all
EOT
  _ha_compose_fixture
  export HA_ENV="$TMP/ha.env" HA_POLL=0 HA_GUARD_LOCK_WAIT=0
  [ -n "$2" ] && echo "$2" > "$HA_DIR/role"
  return 0
}

_SLAVE_OK=' Slave_IO_Running: Yes\n Slave_SQL_Running: Yes\n Seconds_Behind_Master: 0'
_slave_status() { printf ' Slave_IO_Running: %s\\n Slave_SQL_Running: %s\\n Seconds_Behind_Master: %s' "$1" "$2" "$3"; }

_ol() { cat "$TMP/order.log" 2>/dev/null || true; }
# _at <needle>: first order.log line containing it (empty if absent)
_at() { grep -n -F -- "$1" "$TMP/order.log" | head -n1 | cut -d: -f1; }
# _last <needle>: last order.log line containing it
_last() { grep -n -F -- "$1" "$TMP/order.log" | tail -n1 | cut -d: -f1; }
# _before <a> <b>: both present and the first <a> precedes the first <b>
_before() {
  local a b; a="$(_at "$1")"; b="$(_at "$2")"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] || { echo "    expected [$1]($a) before [$2]($b)"; return 1; }
}
_status_field() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$HA_DIR/ha-status.json" "$1"; }
_alerts() { cat "$HA_DIR/ha-alerts.log" 2>/dev/null || true; }
