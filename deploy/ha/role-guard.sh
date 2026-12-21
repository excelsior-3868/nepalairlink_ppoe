#!/usr/bin/env bash
# Role guard, run every minute by golden-role-guard.timer on both servers.
# The only place that starts/stops the guarded services and flips read_only. Never promotes on its
# own: a standby becomes primary only when golden_ha.node_state.desired_role='primary'.
# Usage: role-guard.sh [--dry-run]
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=role-guard.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"
# shellcheck disable=SC1091
. "$HA_HERE/lib/mikrotik.sh"
ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

ha_lock role-guard || exit 0

# The VPS shares airlink-prod-freeradius with other tenants: it is never stopped or started here
# (its mode changes via radmin). Local owns its freeradius service.
if [ "$HA_SITE" = local ]; then
  GUARDED="app web queue scheduler nms freeradius golden-jobs"
else
  GUARDED="app web queue scheduler nms golden-jobs"
fi

act() { # run a command, or only say so under --dry-run
  if [ "$DRY" = 1 ]; then ha_log "DRY: $*"; else "$@"; fi
}
# --no-deps: never wait on health checks (app has a 600s start_period) while holding the lock.
stack_up()   { act ha_compose --profile jobs up -d --no-deps $GUARDED || ha_log "WARN: compose up failed"; }
stack_stop() { act ha_compose --profile jobs stop $GUARDED || ha_log "WARN: compose stop failed"; }
read_only() {
  act ha_sql_nolog "SET GLOBAL read_only=$1;" && return 0
  if [ "$1" = ON ]; then ha_alert crit "SET GLOBAL read_only=ON failed: DB may still accept writes"
  else ha_log "WARN: SET GLOBAL read_only=$1 failed"; fi
}
write_state() { # <role> [clear-desired]
  local extra=""
  [ "${2:-}" = clear ] && extra=", desired_role=NULL"
  act ha_sql_nolog "INSERT INTO golden_ha.node_state (id, role) VALUES (1, '$1') ON DUPLICATE KEY UPDATE role=VALUES(role)$extra, updated_at=NOW();" \
    || ha_log "WARN: golden_ha.node_state write failed (role $1)"
}
set_role() { [ "$DRY" = 1 ] || ha_role_set "$1"; }

enforce_primary() { read_only OFF; stack_up; }
enforce_down()    { stack_stop; read_only ON; }

marker="$(ha_role_get)"

if [ "$HA_SITE" = vps ]; then
  if [ "$marker" = primary ]; then
    enforce_primary
    act ha_radmin "set module status golden_buffered fail"
    write_state primary
  else
    enforce_down
    act ha_radmin "set module status golden_buffered alive"
    write_state "$([ "$marker" = unknown ] && echo secondary || echo "$marker")"
  fi
  exit 0
fi

# --- Local ---
case "$marker" in
  unknown|resyncing)
    # Never start anything; a resync hook (Task 12) owns the resyncing role.
    read_only ON
    write_state "$marker"
    exit 0 ;;
esac

rc=0
first="$(mt_radius_first)" || rc=$?
if [ "$rc" -ne 0 ]; then
  ha_log "MikroTik unreachable (exit $rc): enforcing marker role '$marker'"
  first=unreachable
fi

ALERT_STATE="$HA_DIR/role-guard.alert"
cond=""
case "$first:$marker" in
  local:primary)
    # The ovpn watchdog (ovpn-health.sh) follows the role marker by itself; nothing to do here.
    enforce_primary; write_state primary ;;
  local:standby|local:fenced|local:secondary)
    drc=0
    desired="$(ha_sql "SELECT desired_role FROM golden_ha.node_state WHERE id=1;" 2>/dev/null | head -n1; exit "${PIPESTATUS[0]}")" || drc=$?
    if [ "$drc" -ne 0 ]; then
      ha_log "WARN: desired_role read failed (exit $drc); staying $marker"
      cond="$(cat "$ALERT_STATE" 2>/dev/null)"   # unknown condition: keep the dedupe state as it is
      enforce_down; write_state "$marker"
    elif [ "$desired" = primary ]; then
      ha_log "fail-back requested and MikroTik lists Local first: becoming primary"
      enforce_primary; set_role primary; write_state primary clear
    else
      cond="failback-not-requested:$marker"
      if [ "$(cat "$ALERT_STATE" 2>/dev/null)" != "$cond" ]; then
        ha_alert crit "MikroTik lists Local first but no fail-back was requested"
        echo "$cond" > "$ALERT_STATE"
      fi
      enforce_down; write_state "$marker"
    fi ;;
  vps:primary)
    enforce_down; set_role fenced; write_state fenced
    ha_alert crit "MikroTik lists the VPS first while Local was primary: fenced Local" ;;
  *:primary)
    enforce_primary; write_state primary ;;
  *)
    enforce_down; write_state "$marker" ;;
esac
[ -n "$cond" ] || rm -f "$ALERT_STATE"   # condition ended: the next occurrence alerts again
exit 0
