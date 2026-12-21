#!/usr/bin/env bash
# Health check for the NMS -> OLT OpenVPN tunnel. Run from cron every 2 minutes.
# Healthy = tun0 exists in the NMS container netns AND at least one OLT answers ping.
# On failure: re-apply the MSS clamp rules; after FAILS_BEFORE_RESTART consecutive failures
# restart the NMS container (at most once per RESTART_COOLDOWN seconds).
# Acts only on the HA primary: on any other role (or an unreadable HA env) it does nothing.
# Env: NMS_CONTAINER, OLT_IPS, HA_ENV (default /etc/golden-ha/ha.env), STATE_DIR, MSS_CLAMP_SCRIPT.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/ha.sh
. "$HERE/lib/ha.sh"
ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 0
[ "$(ha_role_get)" = primary ] || exit 0

C="${NMS_CONTAINER:-airlink-nms-golden}"
OLTS="${OLT_IPS:-172.16.16.3 172.16.16.4 172.16.16.5 172.16.16.7 172.16.16.8 172.16.16.11}"
STATE="${STATE_DIR:-/var/lib/ovpn-health}"
CLAMP="${MSS_CLAMP_SCRIPT:-/usr/local/sbin/ovpn-mss-clamp.sh}"
FAILS_BEFORE_RESTART=4      # 4 x 2 min = 8 min (OpenVPN's own retry pause is 5 min)
RESTART_COOLDOWN=1800
mkdir -p "$STATE"
log() { echo "$(date '+%F %T') $*"; logger -t ovpn-health "$*"; }

pid=$(docker inspect "$C" --format '{{.State.Pid}}' 2>/dev/null)
[ -n "$pid" ] && [ "$pid" != 0 ] || { log "container $C not running; skipping"; exit 0; }

ok=0
if nsenter -t "$pid" -n ip link show tun0 >/dev/null 2>&1; then
  for ip in $OLTS; do
    nsenter -t "$pid" -n ping -c1 -W2 "$ip" >/dev/null 2>&1 && { ok=1; break; }
  done
fi

if [ "$ok" = 1 ]; then
  prev=$(cat "$STATE/fails" 2>/dev/null || echo 0)
  [ "$prev" -gt 0 ] && log "tunnel recovered after $prev failed check(s)"
  echo 0 > "$STATE/fails"; exit 0
fi

n=$(( $(cat "$STATE/fails" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STATE/fails"
log "tunnel DOWN (check $n): no tun0 or no OLT reachable; re-applying MSS clamp"
"$CLAMP" 2>&1 | while read -r l; do log "clamp: $l"; done

if [ "$n" -ge "$FAILS_BEFORE_RESTART" ]; then
  last=$(cat "$STATE/last_restart" 2>/dev/null || echo 0); now=$(date +%s)
  if [ $((now - last)) -ge "$RESTART_COOLDOWN" ]; then
    log "restarting $C after $n failed checks"
    echo "$now" > "$STATE/last_restart"; echo 0 > "$STATE/fails"
    docker restart "$C" >/dev/null 2>&1
  else
    log "restart suppressed (cooldown)"
  fi
fi
exit 0
