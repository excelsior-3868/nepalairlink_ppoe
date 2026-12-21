#!/usr/bin/env bash
# Takeover watcher, run every 30 s by golden-ha-watch.timer on the VPS (secondary) only.
# Promotes only after 180 s of confirmed-down: the peer DB probe fails AND the MikroTik also sees
# Local down. If the MikroTik is unreachable or sees Local alive, the counter resets: never promote.
# Skipped entirely while a planned switch holds lock "switch".
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=ha-watch.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"
# shellcheck disable=SC1091
. "$HA_HERE/lib/mikrotik.sh"
ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1

TICK=30
THRESHOLD=180
WARN_EVERY=1800

STALE_AFTER=90   # three tick periods: an older counter is not "consecutive" any more

if [ "$(ha_role_get)" != secondary ]; then
  rm -f "$HA_DIR/watch.count" "$HA_DIR/watch.count.ts"   # a later return to secondary starts from 0
  exit 0
fi
ha_lock watch || exit 0
# A planned switch (failback-to-local.sh / takeover-planned.sh) holds lock "switch" for its whole run and
# moves the VPS marker itself: skip the whole tick (no probe, no counter change, no promote). A crashed
# switch frees the lock, and the watcher then works as usual (promotes only on MikroTik-confirmed down).
if ! ha_lock switch; then
  ha_log "planned switch running: watcher tick skipped"
  exit 0
fi
ha_unlock switch

COUNT_FILE="$HA_DIR/watch.count"
WARN_FILE="$HA_DIR/watch.warn.ts"
now() { echo "${HA_NOW:-$(date +%s)}"; }

TS_FILE="$COUNT_FILE.ts"
save_count() {
  echo "$(now)" > "$TS_FILE.tmp.$$" && mv "$TS_FILE.tmp.$$" "$TS_FILE"
  echo "$1" > "$COUNT_FILE.tmp.$$" && mv "$COUNT_FILE.tmp.$$" "$COUNT_FILE"
}

warn_throttled() {
  local last t
  t="$(now)"
  last="$(cat "$WARN_FILE" 2>/dev/null)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  if [ $((t - last)) -ge "$WARN_EVERY" ]; then
    ha_alert warn "$1"
    echo "$t" > "$WARN_FILE.tmp.$$" && mv "$WARN_FILE.tmp.$$" "$WARN_FILE"
  fi
}

count="$(cat "$COUNT_FILE" 2>/dev/null)"
[[ "$count" =~ ^[0-9]+$ ]] || count=0
last="$(cat "$TS_FILE" 2>/dev/null)"
# Missing/garbled timestamp or one older than STALE_AFTER: the run of down ticks was broken.
if ! [[ "$last" =~ ^[0-9]+$ ]] || [ $(( $(now) - last )) -gt "$STALE_AFTER" ]; then count=0; fi

if HA_PEER_TIMEOUT=5 ha_peer_sql "SELECT 1" >/dev/null 2>&1; then
  save_count 0
  exit 0
fi

rc=0
mt_local_seen || rc=$?
case "$rc" in
  1) count=$((count + TICK)) ;;
  0) count=0; warn_throttled "link down, Local alive" ;;
  *) count=0; warn_throttled "link down, MikroTik unreachable: not promoting" ;;
esac
ha_log "peer probe failed, MikroTik verdict $rc, confirmed-down ${count}s"

if [ "$count" -ge "$THRESHOLD" ]; then
  ha_alert crit "Local confirmed down for ${count}s (tunnel down, MikroTik agrees): promoting the VPS"
  prc=0
  "${HA_PROMOTE_CMD:-$HA_HERE/promote-vps.sh}" --reason auto || prc=$?
  [ "$prc" -eq 0 ] || ha_alert crit "promote-vps.sh failed (exit $prc)"
  count=0
fi
save_count "$count"
exit 0
