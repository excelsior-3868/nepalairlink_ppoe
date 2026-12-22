#!/usr/bin/env bash
# State collector, run every 30 s by golden-ha-state.timer.
#   - writes HA_DIR/ha-state.json (atomic, group www-data readable) for the HA page, including
#     actions_allowed (the request actions HA_AGENT_ACTIONS lets the agent run here)
#   - on the VPS also renders the standby page (HA_STANDBY_DIR, default /var/www/golden-standby)
#   - then starts `ha-agent.sh --peer-requests` detached (never blocks this run)
# Read-only: never changes a role or any DB state and never raises an alert. Every remote call is
# bounded (HA_PEER_TIMEOUT=5, curl -m 5), so a dead tunnel or router cannot stall the tick.
# Env: HA_ENV, HA_LOCAL_TIMEOUT (default 5), HA_STANDBY_DIR, HA_STATE_GROUP (default www-data), HA_PEER_LAUNCH (test override).
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=ha-state.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"
# shellcheck disable=SC1091
. "$HA_HERE/lib/mikrotik.sh"
ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1
export HA_PEER_TIMEOUT=5
GROUP="${HA_STATE_GROUP:-www-data}"
LOCAL_T="${HA_LOCAL_TIMEOUT:-5}"
# Local DB calls are bounded too (ha_sql / ha_slave_status are shell functions: run them in a child bash).
export -f ha_sql ha_slave_status
local_sql() { timeout -k 1 "$LOCAL_T" bash -c 'ha_sql "$1"' _ "$1"; }
local_slave() { timeout -k 1 "$LOCAL_T" bash -c 'ha_slave_status'; }
STANDBY_DIR="${HA_STANDBY_DIR:-/var/www/golden-standby}"

ha_lock ha-state || exit 0

# Group-readable result files without being root-only: best effort chgrp, then mode 640.
_publish() { # tmpfile dest mode
  chgrp "$GROUP" "$1" 2>/dev/null || true
  chmod "$3" "$1" && mv -f "$1" "$2"
}

# --- peer requests first, so a hung local DB can never keep them from running. Detached and one at a
# time (a promote can run 15 minutes). A failed transient unit stays loaded and would make systemd-run
# fail with "already loaded" forever: reset-failed before launching, and --collect so failures vanish.
if ! systemctl is-active --quiet golden-ha-peer 2>/dev/null; then
  if [ -n "${HA_PEER_LAUNCH:-}" ]; then
    "$HA_PEER_LAUNCH" >/dev/null 2>&1 || true
  else
    systemctl reset-failed golden-ha-peer >/dev/null 2>&1 || true
    systemd-run --collect --no-block --unit=golden-ha-peer "$HA_HERE/ha-agent.sh" --peer-requests >/dev/null 2>&1 \
      || ha_log "ha-state: could not start golden-ha-peer"
  fi
fi

role="$(ha_role_get)"

# --- peer (role first: when that fails the tunnel is down and the other peer queries are skipped) ---
peer_role=unknown; tunnel_up=false
out="$(ha_peer_sql "SELECT role FROM golden_ha.node_state WHERE id=1" 2>/dev/null)" && [ -n "$out" ] && {
  peer_role="$(head -n1 <<<"$out")"; tunnel_up=true; }

# VPS DB: orphans and takeovers live there (local query on the VPS, via the peer on Local).
vps_sql() { if [ "$HA_SITE" = vps ]; then local_sql "$1"; else ha_peer_sql "$1"; fi; }
takeover="" orphans="" have_vps_db=0
if [ "$HA_SITE" = vps ] || [ "$tunnel_up" = true ]; then
  have_vps_db=1
  takeover="$(vps_sql "SELECT UNIX_TIMESTAMP(taken_over_at), reason FROM golden_ha.takeovers ORDER BY id DESC LIMIT 1" 2>/dev/null)" || takeover=""
  orphans="$(vps_sql "SELECT name, IF(reviewed_by IS NULL,'-',CONCAT('+',reviewed_by)) FROM golden_ha.orphans ORDER BY id" 2>/dev/null)" || orphans=""
fi

since="$(local_sql "SELECT UNIX_TIMESTAMP(updated_at) FROM golden_ha.node_state WHERE id=1" 2>/dev/null | head -n1)" || since=""

# --- replication (only a replica has a slave status) ---
st="$(local_slave 2>/dev/null || true)"
io="$(sed -n 's/^ *Slave_IO_Running: //p' <<<"$st" | head -1)"
sq="$(sed -n 's/^ *Slave_SQL_Running: //p' <<<"$st" | head -1)"
lag="$(sed -n 's/^ *Seconds_Behind_Master: //p' <<<"$st" | head -1)"

# --- MikroTik ---
mt_reach=false; mt_order=""; mt_conf=false
ha_mt_configured && mt_conf=true   # not configured: mt_* answer unreachable without a call
if order="$(mt_radius_order 2>/dev/null)"; then mt_reach=true; mt_order="$order"; fi

# --- frozen flag (freeze-vps.sh): its mtime is when the VPS was frozen ---
frozen_at=""
[ -e "$HA_DIR/frozen" ] && { frozen_at="$(stat -c %Y "$HA_DIR/frozen" 2>/dev/null)" || frozen_at=now; }

# --- request actions this node's agent carries out (HA_AGENT_ACTIONS; the page blocks the others) ---
actions="$(ha_agent_actions | paste -sd' ' -)"

tmp="$HA_DIR/ha-state.json.tmp.$$"
if ! ACTIONS="$actions" FROZEN_AT="$frozen_at" SITE="$HA_SITE" ROLE="$role" PEER_ROLE="$peer_role" TUNNEL_UP="$tunnel_up" SINCE="$since" \
     IO="$io" SQ="$sq" LAG="$lag" MT_REACH="$mt_reach" MT_ORDER="$mt_order" MT_CONF="$mt_conf" \
     TAKEOVER="$takeover" ORPHANS="$orphans" python3 -c '
import json, os, time
E = os.environ
def iso(ts):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(int(ts)))
site, role, peer_role = E["SITE"], E["ROLE"], E["PEER_ROLE"]
order = E["MT_ORDER"].split()
since = iso(E["SINCE"]) if E["SINCE"].isdigit() else None
repl = None
if E["IO"] or E["SQ"]:
    repl = {"lag_s": int(E["LAG"]) if E["LAG"].isdigit() else None, "io": E["IO"], "sql": E["SQ"]}
last = None
parts = E["TAKEOVER"].split("\n")[0].split("\t", 1)
if len(parts) == 2 and parts[0].isdigit():
    last = {"at": iso(parts[0]), "reason": parts[1]}
orphans = []
for line in E["ORPHANS"].split("\n"):
    if not line:
        continue
    name, _, rev = line.rpartition("\t")
    orphans.append({"name": name, "reviewed_by": rev[1:] if rev.startswith("+") else None})

# primary: first /radius entry, but only when the roles agree with it.
other = "vps" if site == "local" else "local"
primary = "unknown"
if order and order[0] in ("local", "vps"):
    first = order[0]
    roles = {site: role, other: peer_role}
    ok = True
    for s, r in roles.items():
        if r == "unknown":
            continue
        if (s == first) != (r == "primary"):
            ok = False
    if ok:
        primary = first
d = {"site": site, "role": role, "peer_role": peer_role, "primary": primary, "since": since,
     "replication": repl, "tunnel_up": E["TUNNEL_UP"] == "true",
     "mikrotik": {"configured": E["MT_CONF"] == "true", "reachable": E["MT_REACH"] == "true", "radius_order": order},
     "last_takeover": last, "orphans": orphans,
     "actions_allowed": E["ACTIONS"].split(),
     "frozen": E["FROZEN_AT"] != "",
     "frozen_at": iso(time.time() if E["FROZEN_AT"] == "now" else E["FROZEN_AT"]) if E["FROZEN_AT"] else None,
     "generated_at": iso(time.time())}
print(json.dumps(d, separators=(",", ":")))
' > "$tmp"; then
  rm -f "$tmp"; ha_log "ha-state: could not build ha-state.json"; exit 1
fi
_publish "$tmp" "$HA_DIR/ha-state.json" 640

# --- standby page (VPS only) ---
if [ "$HA_SITE" = vps ] && [ -d "$STANDBY_DIR" ]; then
  page="$STANDBY_DIR/index.html.tmp.$$"
  if python3 -I -c '
import html, json, sys, time
tmpl, state = sys.argv[1], sys.argv[2]
d = json.load(open(state))
r = d.get("replication") or {}
lag = r.get("lag_s")
def iso_to_epoch(s):
    return time.mktime(time.strptime(s, "%Y-%m-%dT%H:%M:%SZ")) - time.timezone
gen = d["generated_at"]
if isinstance(lag, int):
    lag_txt = "%d s" % lag
    last_sync = time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime(iso_to_epoch(gen) - lag))
else:
    lag_txt = "unknown"; last_sync = "unknown"
repl_txt = ("IO %s, SQL %s" % (r.get("io",""), r.get("sql",""))) if r else "unknown"
vals = {"@REPL@": repl_txt, "@LAG@": lag_txt, "@LAST_SYNC@": last_sync, "@GENERATED_AT@": gen}
page = open(tmpl).read()
for k, v in vals.items():
    page = page.replace(k, html.escape(str(v), quote=True))
sys.stdout.write(page)
' "$HA_HERE/standby.html.tmpl" "$HA_DIR/ha-state.json" > "$page"; then
    chmod 644 "$page" && mv -f "$page" "$STANDBY_DIR/index.html"
  else
    rm -f "$page"; ha_log "ha-state: could not render the standby page"
  fi
fi

exit 0
