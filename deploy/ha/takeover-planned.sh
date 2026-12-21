#!/usr/bin/env bash
# Planned takeover by the VPS ("Take over now", spec 6e), e.g. for Local maintenance. Local only. Run by
# ha-agent.sh for a "take_over" request (the agent does the preflight), or by hand.
# Usage: takeover-planned.sh [--dry-run]
#   1 maintenance flag (the Local web answers 503)
#   2 Local read_only=ON, checked
#   3 wait until the VPS replica is current: both threads Yes, lag 0 and VPS gtid_slave_pos = Local
#     gtid_binlog_pos (every HA_POLL=5 s, up to HA_LAG_TIMEOUT=300 s; undo on timeout)
#   4 VPS peer request promote (the VPS agent runs promote-vps.sh --reason planned)
#   5 wait for the VPS to be writable (VPS @@read_only=0); then Local marker fenced, guard lock released,
#     guard run (stops the Local stack), maintenance flag removed. The guard keeps Local fenced and
#     re-syncs it from the VPS once the MikroTik lists the VPS first.
# The role-guard lock is held from the start until the VPS is seen writable: the minute guard would
# otherwise put read_only=OFF back on Local's primary marker (two writers).
# Undo: before the promote request (steps 1-3) the normal reverse. After it only when the VPS request is
# done with a non-ok result AND the VPS is read-only. Otherwise, after HA_PROMOTE_BUDGET (900 s), a crit
# alert and Local stays read-only in maintenance with the marker fenced: no writer is safer than two.
# Exit 0 done; 1 refused or undone (Local still primary); 3 stopped with Local read-only, VPS unknown.
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=takeover-planned.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"
# shellcheck disable=SC1091
. "$HA_HERE/lib/mikrotik.sh"
# shellcheck disable=SC1091
. "$HA_HERE/lib/switch.sh"

SW_DRY=0
for a in "$@"; do
  case "$a" in
    --dry-run) SW_DRY=1 ;;
    *) echo "usage: takeover-planned.sh [--dry-run]" >&2; exit 2 ;;
  esac
done
ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1

POLL="${HA_POLL:-5}"
GUARD="${HA_GUARD_CMD:-$HA_HERE/role-guard.sh}"

refuse() { sw_status failed 0 "planned takeover refused: $*"; exit 1; }

[ "$HA_SITE" = local ] || refuse "HA_SITE=$HA_SITE (Local only)"
[ "$(ha_role_get)" = primary ] || refuse "the Local role is '$(ha_role_get)', not primary"
ha_lock_wait role-guard "${HA_GUARD_LOCK_WAIT:-30}" || refuse "the role guard is busy"
[ "$(ha_role_get)" = primary ] || refuse "the Local role is '$(ha_role_get)', not primary"

D_MAINT=0 D_RO=0

# fence_local: Local must stay read-only once this script lets go of the guard lock. A missing marker
# is also never opened by the guard.
fence_local() {
  [ "$SW_DRY" = 1 ] && { ha_log "DRY: ha_role_set fenced"; return 0; }
  ha_role_set fenced || rm -f "$HA_DIR/role" \
    || sw_alert crit "planned takeover: cannot write the Local role marker: stop the Local role guard by hand"
}

# undo <step> <message>: Local was never released to the VPS: back to a writable Local primary.
undo() {
  ha_log "step $1 failed: $2"
  if [ "$D_RO" = 1 ]; then
    sw_act ha_sql_nolog "SET GLOBAL read_only=OFF;" >/dev/null \
      || sw_alert crit "planned takeover undo: SET GLOBAL read_only=OFF failed on Local; the role guard retries every minute"
  fi
  [ "$D_MAINT" = 1 ] && sw_act rm -f "$HA_DIR/maintenance"
  ha_unlock role-guard
  sw_alert crit "planned takeover failed at step $1 ($2): undone, Local is still primary"
  sw_status failed "$1" "planned takeover failed at step $1: $2; undone, Local is still primary"
  exit 1
}

sw_status running 1 "maintenance page on"
D_MAINT=1; sw_act touch "$HA_DIR/maintenance" || undo 1 "cannot create the maintenance flag"

sw_status running 2 "Local database read-only"
D_RO=1
sw_act ha_sql_nolog "SET GLOBAL read_only=ON;" >/dev/null || undo 2 "SET GLOBAL read_only=ON failed"
if [ "$SW_DRY" = 0 ]; then
  ro="$(ha_sql "SELECT @@read_only;" 2>/dev/null | head -n1 | tr -d '[:space:]')" || ro=""
  [ "$ro" = 1 ] || undo 2 "the Local read_only is '$ro' after SET GLOBAL read_only=ON"
fi

sw_status running 3 "waiting for the VPS replica to apply every change (up to ${HA_LAG_TIMEOUT:-300}s)"
if [ "$SW_DRY" = 1 ]; then
  ha_log "DRY: wait for the VPS replica: lag 0 and gtid_slave_pos = Local gtid_binlog_pos"
else
  end=$((SECONDS + ${HA_LAG_TIMEOUT:-300}))
  while :; do
    if st="$(ha_peer_slave_status 2>/dev/null)"; then
      if sw_repl_current "$st"; then
        vp="$(ha_peer_sql "SELECT @@gtid_slave_pos;" 2>/dev/null | head -n1)" || vp="?"
        lp="$(ha_sql "SELECT @@gtid_binlog_pos;" 2>/dev/null | head -n1)" || lp="?"
        if [ "$vp" != "?" ] && [ "$lp" != "?" ] && [ "$(sw_gtid_norm "$vp")" = "$(sw_gtid_norm "$lp")" ]; then
          ha_log "the VPS replica caught up at $lp"; break
        fi
        why="GTID VPS $vp, Local $lp"
      else
        why="$SW_REPL_DESC"
      fi
    else
      why="the VPS is not answering"
    fi
    [ "$SECONDS" -ge "$end" ] && undo 3 "the VPS replica did not catch up within ${HA_LAG_TIMEOUT:-300}s ($why)"
    sleep "$POLL"
  done
fi

# --- Point of no automatic return: from the insert on, the VPS may promote itself at any moment. -----
BUDGET="${HA_PROMOTE_BUDGET:-900}"
sw_status running 4 "asking the VPS to take over"
TOKEN="$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"
if [ "$SW_DRY" = 1 ]; then
  ha_log "DRY: peer request promote; wait up to ${BUDGET}s for the VPS @@read_only=0"
  ha_log "DRY: ha_role_set fenced; release the role-guard lock; $GUARD; rm -f $HA_DIR/maintenance"
  sw_status done 5 "dry run complete"
  exit 0
fi
sw_peer_send promote "$TOKEN" || ha_log "promote request: insert failed, will look for the row"

sw_status running 5 "waiting for the VPS to become writable (up to ${BUDGET}s)"
end=$((SECONDS + BUDGET))
while :; do
  vro="$(ha_peer_sql "SELECT @@read_only;" 2>/dev/null | head -n1 | tr -d '[:space:]')" || vro=""
  if [ "$vro" = 0 ]; then
    ha_log "the VPS is writable: fencing Local"
    fence_local
    ha_unlock role-guard
    "$GUARD" || ha_log "WARN: role guard failed; the next run retries"
    rm -f "$HA_DIR/maintenance"
    sw_status done 5 "the VPS is primary; Local is fenced and re-syncs from the VPS"
    exit 0
  fi
  r="$(sw_peer_result promote "$TOKEN")" || r=unknown
  case "$r" in
    none) sw_peer_send promote "$TOKEN" || true ;;   # same token: still one logical request
    pending|ok|unknown) ;;
    *)
      if [ "$vro" = 1 ]; then
        undo 5 "the VPS promote request ended '$r' and the VPS is read-only (it may no longer replicate from Local: check repl-monitor)"
      fi ;;
  esac
  if [ "$SECONDS" -ge "$end" ]; then
    fence_local
    ha_unlock role-guard
    sw_alert crit "planned takeover: the VPS did not become writable within ${BUDGET}s (request '$r', VPS read_only '${vro:-?}'). Local is read-only in maintenance (marker fenced) and NO Golden database is writable; manual action needed: promote the VPS (promote-vps.sh --reason manual) or, if it is certainly read-only, set Local back to primary"
    sw_status failed 5 "the VPS did not become writable within ${BUDGET}s; Local left read-only in maintenance; manual action needed"
    exit 3
  fi
  sleep "$POLL"
done
