#!/usr/bin/env bash
# Replica health check, run every minute by golden-repl-monitor.timer.
# Alerts (crit) on the 5th consecutive bad run; writes HA_DIR/repl.json.
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=repl-monitor.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"
ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1
COUNT="$HA_DIR/repl-monitor.count"

case "$(ha_role_get)" in
  secondary|standby) ;;
  *) echo 0 > "$COUNT"; exit 0 ;;
esac

st="$(ha_slave_status 2>/dev/null || true)"
io="$(sed -n 's/^ *Slave_IO_Running: //p' <<<"$st" | head -1)"
sq="$(sed -n 's/^ *Slave_SQL_Running: //p' <<<"$st" | head -1)"
lag="$(sed -n 's/^ *Seconds_Behind_Master: //p' <<<"$st" | head -1)"
io="${io:-unknown}"; sq="${sq:-unknown}"

bad=0
[ "$io" = Yes ] && [ "$sq" = Yes ] || bad=1
if [[ "$lag" =~ ^[0-9]+$ ]]; then [ "$lag" -le 300 ] || bad=1; else bad=1; fi

tmp="$HA_DIR/repl.json.tmp.$$"
IO="$io" SQ="$sq" LAG="$lag" python3 -c 'import json,os,time
lag=os.environ["LAG"]
print(json.dumps({"lag_s":int(lag) if lag.isdigit() else None,"io":os.environ["IO"],"sql":os.environ["SQ"],"checked_at":time.strftime("%Y-%m-%dT%H:%M:%S%z")},separators=(",",":")))' > "$tmp" \
  && mv "$tmp" "$HA_DIR/repl.json"

if [ "$bad" = 0 ]; then echo 0 > "$COUNT"; exit 0; fi
n=$(( $(cat "$COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$COUNT"
if [ "$n" -eq 5 ]; then
  ha_alert crit "replication unhealthy for 5 consecutive checks (io=$io sql=$sq lag=${lag:-NULL})"
fi
exit 0
