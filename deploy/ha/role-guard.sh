#!/usr/bin/env bash
# Role guard, run every minute by golden-role-guard.timer on both servers.
# The only place that starts/stops the guarded services and flips read_only. Never promotes on its
# own: a standby becomes primary only when golden_ha.node_state.desired_role='primary' (set in the
# last 10 minutes, desired_at).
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
  GUARDED="app web queue scheduler nms freeradius"
else
  GUARDED="app web queue scheduler nms"
fi
# golden-jobs (CPE correlate, ONT optical) is started only once HA_GUARD_JOBS=1, which only
# `install-ha.sh --enable` (cut-over) writes: before that the VPS host cron still runs those jobs and a
# second copy would double the OLT traffic. Stopping it is always allowed.
UP_SET="$GUARDED"
[ "${HA_GUARD_JOBS:-0}" = 1 ] && UP_SET="$UP_SET golden-jobs"
STOP_SET="$GUARDED golden-jobs"

act() { # run a command, or only say so under --dry-run
  if [ "$DRY" = 1 ]; then ha_log "DRY: $*"; else "$@"; fi
}
# --no-deps: never wait on health checks (app has a 600s start_period) while holding the lock.
# --no-build: never build while holding the lock (a deploy builds/pulls images first).
# Frozen (HA_DIR/frozen, freeze-vps.sh): the services the freeze stopped are never started; app and web
# (the read-only staff UI with the HA page, needed to unfreeze) are still kept up. Logged once per run,
# never alerted. Stopping and read_only follow the role as usual. RADIUS: on a frozen VPS primary the
# golden_buffered mode is left as it is (the runbook switches it to buffered at T+5, during the freeze, and
# back to direct in a rollback); every other role sets it as usual (fenced/secondary: buffered).
FROZEN_SET="queue scheduler nms golden-jobs"
FROZEN_NOTE=""
stack_up() {
  local set="$UP_SET" s keep=""
  if [ -e "$HA_DIR/frozen" ]; then
    for s in $UP_SET; do case " $FROZEN_SET " in *" $s "*) ;; *) keep="$keep $s" ;; esac; done
    set="${keep# }"
    ha_log "frozen: services left stopped ($FROZEN_SET)$FROZEN_NOTE"
    [ -n "$set" ] || return 0
  fi
  act ha_compose --profile jobs up -d --no-deps --no-build $set || ha_log "WARN: compose up failed"
}
stack_stop() { act ha_compose --profile jobs stop $STOP_SET || ha_log "WARN: compose stop failed"; }
# read_only OFF is only ever set on a primary: a failure there leaves the writer read-only (every write fails),
# so it is a crit alert, deduplicated (HA_DIR/role-guard.ro.alert) until a later run succeeds.
RO_ALERT="$HA_DIR/role-guard.ro.alert"
read_only() {
  if act ha_sql_nolog "SET GLOBAL read_only=$1;"; then
    [ "$1" != OFF ] || [ "$DRY" = 1 ] || rm -f "$RO_ALERT"
    return 0
  fi
  if [ "$1" = ON ]; then ha_alert crit "SET GLOBAL read_only=ON failed: DB may still accept writes"
  elif [ ! -e "$RO_ALERT" ]; then
    ha_alert crit "SET GLOBAL read_only=OFF failed on the $HA_SITE primary: the database stays read-only (writes fail)"
    : > "$RO_ALERT"
  else
    ha_log "WARN: SET GLOBAL read_only=OFF failed again (alerted already)"
  fi
}
write_state() { # <role> [clear-desired]
  local extra=""
  [ "${2:-}" = clear ] && extra=", desired_role=NULL, desired_at=NULL"
  act ha_sql_nolog "INSERT INTO golden_ha.node_state (id, role) VALUES (1, '$1') ON DUPLICATE KEY UPDATE role=VALUES(role)$extra, updated_at=NOW();" \
    || ha_log "WARN: golden_ha.node_state write failed (role $1)"
}
set_role() { [ "$DRY" = 1 ] || ha_role_set "$1"; }

enforce_primary() { read_only OFF; stack_up; }
enforce_down()    { stack_stop; read_only ON; }

# maybe_resync <fenced|resyncing>: only called on Local while MikroTik lists the VPS first. If the
# VPS database answers on the 3308 forward and golden-ha-resync is not running, start resync-local.sh
# as that transient unit (a child of this oneshot unit would be killed when the guard exits).
# resyncing = a resync that failed or crashed mid-seed: relaunched the same way (it only re-seeds),
# and a peer that is down or a failed launch is a crit "stuck" alert. Sets cond for the dedupe.
_resync_alert() { # <cond> <msg>
  cond="$1"
  if [ "$(cat "$ALERT_STATE" 2>/dev/null)" != "$cond" ]; then
    ha_alert crit "$2"
    echo "$cond" > "$ALERT_STATE"
  fi
}
maybe_resync() {
  local m="$1"
  if ! HA_PEER_TIMEOUT=5 ha_peer_sql "SELECT 1" >/dev/null 2>&1; then
    ha_log "$m; VPS database not reachable via the 3308 forward: no resync yet"
    [ "$m" = resyncing ] && _resync_alert resyncing-stuck:peer-down \
      "Local stuck in resyncing: VPS database not reachable via the 3308 forward"
    return 0
  fi
  if systemctl is-active --quiet golden-ha-resync; then
    ha_log "$m; resync already running"
    return 0
  fi
  if [ "$DRY" = 1 ]; then ha_log "DRY: launch resync ($HA_HERE/resync-local.sh)"; return 0; fi
  local launch
  if [ -n "${HA_RESYNC_LAUNCH:-}" ]; then
    read -r -a launch <<<"$HA_RESYNC_LAUNCH"
  else
    launch=(systemd-run --no-block --collect --unit=golden-ha-resync
            "--setenv=HA_ENV=${HA_ENV:-/etc/golden-ha/ha.env}" "$HA_HERE/resync-local.sh")
  fi
  ha_log "$m and the VPS answers: launching resync"
  if ! "${launch[@]}"; then
    if [ "$m" = resyncing ]; then _resync_alert resyncing-stuck:launch-failed "Local stuck in resyncing: resync launch failed"
    else _resync_alert resync-launch-failed "resync launch failed: Local stays fenced"; fi
  fi
}

marker="$(ha_role_get)"

# Interrupted planned switch (failback-to-local.sh / takeover-planned.sh write HA_DIR/switch-intent and
# hold lock "switch" for their whole run). Intent present + switch lock free = the switch process died.
# The switch scripts move the marker off primary before their first irreversible step, so:
#   marker primary -> nothing irreversible happened: maintenance off, intent removed, primary enforced below;
#   anything else  -> enforced as the marker says (no writer here), intent kept for a human.
INTENT="$HA_DIR/switch-intent"
INTENT_ALERT="$HA_DIR/role-guard.intent.alert"
if [ -f "$INTENT" ]; then
  if ha_lock switch; then
    ha_unlock switch
    read -r i_script i_step i_started < "$INTENT" || true
    i_msg="switch interrupted: ${i_script:-?} at step ${i_step:-?} (started ${i_started:-?})"
    if [ "$marker" = primary ]; then i_msg="$i_msg; marker still primary: resuming as primary"
    else i_msg="$i_msg; marker '$marker': held as is for a human (remove $INTENT when resolved)"; fi
    if [ "$(cat "$INTENT_ALERT" 2>/dev/null)" != "$(cat "$INTENT")" ]; then
      ha_alert crit "$i_msg"
      cat "$INTENT" > "$INTENT_ALERT"
    else
      ha_log "$i_msg"
    fi
    if [ "$marker" = primary ]; then
      act rm -f "$HA_DIR/maintenance" "$INTENT" "$INTENT_ALERT"
    fi
  fi
else
  rm -f "$INTENT_ALERT"
fi

if [ "$HA_SITE" = vps ]; then
  if [ "$marker" = primary ]; then
    # RADIUS mode before the stack: a slow or failing compose up must not leave RADIUS buffering.
    read_only OFF
    if [ -e "$HA_DIR/frozen" ]; then
      FROZEN_NOTE="; RADIUS mode (golden_buffered) left as it is"   # logged by stack_up, one line per run
    else
      act ha_radmin "set module status golden_buffered fail"
    fi
    stack_up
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
  unknown)
    # No role file: never start anything and never resync; a human decides.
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
    drc=0 fresh=0
    # desired_role=primary is honoured only when set (become_primary) within the last 10 minutes.
    dline="$(ha_sql "SELECT desired_role, IF(desired_at IS NOT NULL AND desired_at > NOW() - INTERVAL 10 MINUTE, 1, 0) FROM golden_ha.node_state WHERE id=1;" 2>/dev/null | head -n1; exit "${PIPESTATUS[0]}")" || drc=$?
    IFS=$'\t' read -r desired fresh <<<"$dline"
    if [ "$drc" -eq 0 ] && [ "$desired" = primary ] && [ "$fresh" != 1 ]; then
      if act ha_sql_nolog "UPDATE golden_ha.node_state SET desired_role=NULL, desired_at=NULL WHERE id=1;"; then
        ha_alert crit "stale fail-back request cleared: desired_role=primary was older than 10 minutes (or had no time); Local not promoted"
      else
        ha_log "WARN: clearing the stale desired_role failed; it is not honoured"
      fi
      desired=stale
    fi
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
  vps:fenced)
    enforce_down; write_state fenced
    maybe_resync fenced ;;
  *:resyncing)
    # resync-local.sh owns this role: services stay stopped (a deploy may have started them), never
    # promoted (data may be half-seeded). Relaunched only while MikroTik lists the VPS first.
    enforce_down; write_state resyncing
    [ "$first" = vps ] && maybe_resync resyncing ;;
  *:primary)
    enforce_primary; write_state primary ;;
  *)
    enforce_down; write_state "$marker" ;;
esac
[ -n "$cond" ] || rm -f "$ALERT_STATE"   # condition ended: the next occurrence alerts again
exit 0
