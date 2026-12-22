# RouterOS v7 REST client for the Golden HA scripts. Sourced after ha.sh, never executed.
# Needs MT_URL MT_USER MT_PASS MT_PINNED_KEY (ha_load_env) and LOCAL_IP/VPS_IP (ha.sh). With any of them
# empty (not configured, allowed before the cut-over) every call answers "unreachable" (exit 2) without
# running curl; "MikroTik not configured" is logged once (note HA_DIR/mikrotik-unconfigured.logged).

# _mt_curl <method> <path> [json]: raw body on stdout. Exit 0 ok, 2 on refused TLS pin or curl failure.
_mt_curl() {
  local method="$1" path="$2" data="${3:-}" cred rc=0 note="$HA_DIR/mikrotik-unconfigured.logged"
  if ! ha_mt_configured; then
    if [ ! -e "$note" ]; then
      ha_log "mikrotik: MikroTik not configured (MT_URL/MT_USER/MT_PASS/MT_PINNED_KEY empty): treated as unreachable, no call made"
      : > "$note" 2>/dev/null || true
    fi
    return 2
  fi
  rm -f "$note" 2>/dev/null || true
  local args=(-sS -m 5 -k --pinnedpubkey "$MT_PINNED_KEY" -K - -X "$method")
  [ -n "$data" ] && args+=(-H 'Content-Type: application/json' -d "$data")
  # Credentials go via a curl config on stdin so the password never appears on argv.
  cred="$(MT_USER="$MT_USER" MT_PASS="$MT_PASS" python3 -c 'import os
q=lambda v:v.replace("\\","\\\\").replace("\"","\\\"")
print("user = \"%s:%s\""%(q(os.environ["MT_USER"]),q(os.environ["MT_PASS"])))')"
  printf '%s\n' "$cred" | curl "${args[@]}" "$MT_URL/rest/$path" 2>/dev/null || rc=$?
  if [ "$rc" -ne 0 ]; then ha_log "mikrotik: curl exit $rc for $method $path"; return 2; fi
}

# mt_export <outfile>: POST /export; RouterOS answers plain text, not JSON. Exit 0 only for a non-empty body.
mt_export() {
  local out="$1" body rc=0
  body="$(_mt_curl POST export)" || rc=$?
  [ "$rc" -eq 0 ] || return 2
  [ -n "$body" ] || { ha_log "mikrotik: export returned an empty body"; return 2; }
  printf '%s\n' "$body" > "$out" || return 2
}

# mt_call <GET|POST|PATCH> <path> [json]: body on stdout.
# Exit 0 ok; 1 RouterOS REST error object; 2 unreachable (curl failure, empty or non-JSON body).
mt_call() {
  local body rc=0
  body="$(_mt_curl "$@")" || rc=$?
  [ "$rc" -eq 0 ] || return 2
  printf '%s' "$body" | python3 -c 'import json,sys
raw=sys.stdin.read()
try:
    d=json.loads(raw)
except Exception:
    sys.exit(2)
sys.exit(1 if isinstance(d,dict) and "error" in d else 0)'
  rc=$?
  printf '%s\n' "$body"
  [ "$rc" -eq 0 ] && return 0
  [ "$rc" -eq 2 ] && return 2
  return 1
}

# _mt_ppp <json-list> -> "<id> <address>" for each service=ppp entry, in order.
_mt_ppp() {
  printf '%s' "$1" | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(2)
if not isinstance(d,list):
    sys.exit(2)
for e in d:
    if isinstance(e,dict) and e.get("service")=="ppp":
        print(e.get(".id",""),e.get("address",""))'
}

_mt_role_ip() {
  case "$1" in
    local) echo "$LOCAL_IP" ;;
    vps)   echo "$VPS_IP" ;;
    *) return 1 ;;
  esac
}

# mt_radius_first: prints local|vps|other for the first service=ppp entry; exit 2 when unreachable.
mt_radius_first() {
  local body rc=0 ppp addr
  body="$(mt_call GET radius)" || rc=$?
  [ "$rc" -eq 0 ] || return 2
  ppp="$(_mt_ppp "$body")" || return 2
  [ -n "$ppp" ] || return 2
  addr="$(printf '%s\n' "$ppp" | head -n1 | cut -d' ' -f2)"
  case "$addr" in
    "$LOCAL_IP") echo local ;;
    "$VPS_IP")   echo vps ;;
    *)           echo other ;;
  esac
}

# mt_radius_order: the service=ppp entries in /radius order as "local vps other ..." (one word each);
# exit 2 when unreachable or no ppp entry.
mt_radius_order() {
  local body rc=0 ppp line addr out=""
  body="$(mt_call GET radius)" || rc=$?
  [ "$rc" -eq 0 ] || return 2
  ppp="$(_mt_ppp "$body")" || return 2
  [ -n "$ppp" ] || return 2
  while IFS= read -r line; do
    addr="${line#* }"
    case "$addr" in
      "$LOCAL_IP") out="$out local" ;;
      "$VPS_IP")   out="$out vps" ;;
      *)           out="$out other" ;;
    esac
  done <<<"$ppp"
  printf '%s\n' "${out# }"
}

# mt_radius_make_first <local|vps>: move that site's ppp entry to the top; idempotent, verified.
mt_radius_make_first() {
  local want ip body rc=0 first_id target_id ppp payload
  ip="$(_mt_role_ip "$1")" || { echo "mt: bad site '$1' (local|vps)" >&2; return 1; }
  body="$(mt_call GET radius)" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  ppp="$(_mt_ppp "$body")" || return 2
  first_id="$(printf '%s\n' "$ppp" | head -n1 | cut -d' ' -f1)"
  target_id="$(printf '%s\n' "$ppp" | awk -v ip="$ip" '$2==ip {print $1; exit}')"
  [ -n "$first_id" ] && [ -n "$target_id" ] || { ha_log "mikrotik: no ppp radius entry for $1 ($ip)"; return 1; }
  [ "$first_id" = "$target_id" ] && return 0
  ha_log "mikrotik write: radius move $target_id before $first_id ($1 first)"
  payload="$(python3 -c 'import json,sys
print(json.dumps({"numbers":sys.argv[1],"destination":sys.argv[2]},separators=(",",":")))' "$target_id" "$first_id")"
  mt_call POST radius/move "$payload" >/dev/null || return $?
  want="$(mt_radius_first)" || return $?
  [ "$want" = "$1" ] || { ha_log "mikrotik: radius order check failed, first is $want not $1"; return 1; }
}

# mt_dns_set <name> <ip>: PATCH the /ip/dns/static entry named <name>; fails if absent.
mt_dns_set() {
  local name="$1" ip="$2" body rc=0 id payload
  python3 -c 'import ipaddress,sys
ipaddress.IPv4Address(sys.argv[1])' "$ip" 2>/dev/null || { echo "mt: not an IPv4 address '$ip'" >&2; return 1; }
  body="$(mt_call GET ip/dns/static)" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  id="$(printf '%s' "$body" | python3 -c 'import json,sys
for e in json.load(sys.stdin):
    if e.get("name")==sys.argv[1]:
        print(e[".id"]); break' "$name")"
  [ -n "$id" ] || { ha_log "mikrotik: dns static entry '$name' not found"; return 1; }
  ha_log "mikrotik write: dns $name -> $ip ($id)"
  payload="$(python3 -c 'import json,sys
print(json.dumps({"address":sys.argv[1]},separators=(",",":")))' "$ip")"
  mt_call PATCH "ip/dns/static/$id" "$payload" >/dev/null
}

# mt_local_seen: 0 when netwatch comment=golden-local is up, 1 when down, 2 when unreachable/unknown.
mt_local_seen() {
  local body rc=0 st
  body="$(mt_call GET tool/netwatch)" || rc=$?
  [ "$rc" -eq 0 ] || return 2
  st="$(printf '%s' "$body" | python3 -c 'import json,sys
for e in json.load(sys.stdin):
    if e.get("comment")=="golden-local":
        print(e.get("status","")); break')"
  case "$st" in up) return 0 ;; down) return 1 ;; *) return 2 ;; esac
}
