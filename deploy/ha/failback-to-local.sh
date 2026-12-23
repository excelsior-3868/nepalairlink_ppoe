#!/usr/bin/env bash
# Planned fail-back to the Local server (spec 6c). VPS only. Run by ha-agent.sh for a "switch_to_local"
# request (the agent does the preflight), or by hand.
# Usage: failback-to-local.sh [--dry-run]
#   1 maintenance page on; queue, scheduler, nms, golden-jobs stopped
#   2 RADIUS buffered (golden_buffered alive), replay paused (sql_<tenant>_primary dead)
#   3 VPS read_only=ON, checked: from here the VPS is never writable unless the switch is undone
#   4 wait for Local: both threads Yes, lag 0, Local gtid_slave_pos = VPS gtid_binlog_pos
#     (every HA_POLL=5 s, up to HA_LAG_TIMEOUT=300 s)
#   5 Local peer request become_primary (HA_PEER_WAIT=60 s for its result); the VPS replicates from
#     Local; MikroTik DNS back to Local; MikroTik radius Local first LAST (an error counts as done when
#     the MikroTik then lists Local first)
#   6 marker secondary, buffered accounting replays into Local (sql_<tenant>_primary alive), guard lock
#     released and the guard run (stops the VPS stack), maintenance flag removed
#   7 best-effort check that Local reports node_state.role=primary (HA_CHECK_TIMEOUT=120 s); recorded only
# The role-guard lock is held from the start until step 6 (or the end of an undo), lock "switch" for the whole run,
# and HA_DIR/switch-intent records the step (role-guard.sh alerts on a dead switch). The VPS marker is
# set to secondary before step 3, so a crash from there on never reopens the VPS; undo restores primary.
# A failure in steps 1-5 undoes what was done (undo below). Exit 0 done; 1 refused, or failed and undone
# (VPS still primary); 3 stopped with no writable database (VPS marker secondary): manual action needed.
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=failback-to-local.sh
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
    *) echo "usage: failback-to-local.sh [--dry-run]" >&2; exit 2 ;;
  esac
done
ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1
PRIMARY_MOD="$(ha_primary_module)" || exit 1

JOBS="queue scheduler nms golden-jobs"
DNS_NAME=golden-disabled.nepalairlink.com
POLL="${HA_POLL:-5}"
GUARD="${HA_GUARD_CMD:-$HA_HERE/role-guard.sh}"

refuse() { sw_status failed 0 "fail-back refused: $*"; exit 1; }

[ "$HA_SITE" = vps ] || refuse "HA_SITE=$HA_SITE (VPS only)"
[ "$(ha_role_get)" = primary ] || refuse "the VPS role is '$(ha_role_get)', not primary"
[ -n "${REPL_GOLDEN_PASSWORD:-}" ] || refuse "REPL_GOLDEN_PASSWORD is not set"
ha_mt_configured || refuse "MikroTik not configured (MT_URL, MT_USER, MT_PASS, MT_PINNED_KEY empty in ha.env)"
ha_lock_wait role-guard "${HA_GUARD_LOCK_WAIT:-30}" || refuse "the role guard is busy"
ha_lock switch || refuse "another switch is running"
[ "$(ha_role_get)" = primary ] || refuse "the VPS role is '$(ha_role_get)', not primary"
# Local's guard promotes it as soon as the MikroTik lists it first and desired_role=primary: it must
# list the VPS first until the very last action of step 5.
rc=0; first="$(mt_radius_first)" || rc=$?
[ "$rc" = 0 ] || refuse "the MikroTik is unreachable"
[ "$first" = vps ] || refuse "the MikroTik lists '$first' first, expected the VPS"

# What has been done (set before each action, so a half-done action is undone too).
D_MAINT=0 D_JOBS=0 D_BUF=0 D_MARK=0 D_RO=0 BP_SENT=0 D_REPL=0 D_DNS=0 D_MOVE=0 MOVE_FIRST=""
FAIL_STEP="" FAIL_MSG=""

start_replication() { # the VPS becomes a replica of Local; histories are equal (step 4), no re-seed
  if [ "$SW_DRY" = 1 ]; then
    ha_log "DRY: ha_sql SET GLOBAL gtid_slave_pos=@@gtid_binlog_pos; $(ha_change_master '***') START SLAVE;"
    return 0
  fi
  # RESET SLAVE ALL (promote) keeps the old gtid_slave_pos; start from what the VPS itself last wrote.
  ha_sql "SET GLOBAL gtid_slave_pos=@@gtid_binlog_pos;" >/dev/null \
    && ha_sql "$(ha_change_master "$REPL_GOLDEN_PASSWORD") START SLAVE;" >/dev/null
}

# --- Completion (steps 6 and 7) ----------------------------------------------------------------------
finish() {
  sw_status running 6 "the VPS becomes secondary; buffered accounting replays into Local"
  if [ "$SW_DRY" = 0 ]; then
    # A marker left at primary would let the guard reopen the VPS. No marker = secondary for the guard.
    ha_role_set secondary || rm -f "$HA_DIR/role" \
      || sw_alert crit "fail-back: cannot write the VPS role marker: stop the role guard on the VPS by hand"
  fi
  sw_act ha_radmin "set module status ${PRIMARY_MOD} alive" >/dev/null \
    || sw_alert crit "fail-back: radmin 'set module status ${PRIMARY_MOD} alive' failed: buffered accounting stays on the VPS until it is run by hand"
  ha_unlock role-guard
  if [ "$SW_DRY" = 1 ]; then ha_log "DRY: $GUARD"; else "$GUARD" || ha_log "WARN: role guard failed; the next run retries"; fi
  sw_act rm -f "$HA_DIR/maintenance"

  sw_status running 7 "checking that Local reports primary"
  if [ "$SW_DRY" = 1 ]; then
    ha_log "DRY: wait up to ${HA_CHECK_TIMEOUT:-120}s for Local node_state.role=primary"
    sw_intent_clear
    sw_status done 7 "dry run complete"
    exit 0
  fi
  local end=$((SECONDS + ${HA_CHECK_TIMEOUT:-120})) lr=""
  while :; do
    lr="$(ha_peer_sql "SELECT role FROM golden_ha.node_state WHERE id=1;" 2>/dev/null | head -n1)" || lr="unreachable"
    [ "$lr" = primary ] && break
    [ "$SECONDS" -ge "$end" ] && break
    sleep "$POLL"
  done
  sw_intent_clear
  if [ "$lr" = primary ]; then
    ha_log "check: Local reports primary"
    sw_alert warn "Golden is back on the Local server (planned fail-back): use http://172.16.17.17"
    sw_status done 7 "fail-back complete: Local reports primary, the VPS is secondary${1:+ ($1)}"
  else
    sw_alert crit "fail-back: Local has not reported primary within ${HA_CHECK_TIMEOUT:-120}s (role '${lr:-?}'): check the Local role guard"
    sw_status done 7 "fail-back done on the VPS, but Local has not reported primary within ${HA_CHECK_TIMEOUT:-120}s (role '${lr:-?}')${1:+; $1}"
  fi
  exit 0
}

# --- Failure handling ----------------------------------------------------------------------------------
fail() { # <step> <message>
  FAIL_STEP="$1" FAIL_MSG="$2"
  ha_log "step $1 failed: $2"
  sw_status running "$1" "fail-back failed at step $1 ($2): undoing"
  undo
}

undo() {
  local local_safe=0 r=""
  if [ "$BP_SENT" = 1 ]; then
    # Local stopped replicating (or may have): tell it to clear desired_role and replicate again.
    # It answers under its own role-guard lock, so its guard cannot promote it in between.
    sw_peer_request resume_replica "${HA_PEER_WAIT:-60}"; r="$SW_PEER_RESULT"
    case "$r" in
      ok) local_safe=1 ;;
      "refused: local is primary") roll_forward ;;
    esac
  else
    local_safe=1
  fi
  if [ "$local_safe" = 0 ] && { [ "$D_MOVE" = 0 ] || [ "$MOVE_FIRST" = vps ]; }; then
    # The MikroTik never listed Local first, so Local's guard cannot have promoted it.
    local_safe=1
    sw_alert crit "fail-back undo: Local did not confirm resume_replica ($r): it may still have desired_role=primary and replication stopped; fix that before the MikroTik lists Local first"
  fi
  [ "$local_safe" = 1 ] || stuck "$r"
  reopen
}

# reopen: inverse of steps 5..1; the VPS ends primary and writable.
reopen() {
  if [ "$D_REPL" = 1 ]; then
    sw_act ha_sql "STOP SLAVE; RESET SLAVE ALL;" >/dev/null || ha_log "WARN: STOP SLAVE/RESET SLAVE ALL failed on the VPS"
  fi
  if [ "$D_MOVE" = 1 ] && [ "$MOVE_FIRST" != vps ]; then
    sw_act mt_radius_make_first vps || sw_alert crit "fail-back undo: could not put the VPS first in the MikroTik /radius list: do it by hand"
  fi
  if [ "$D_DNS" = 1 ]; then
    sw_act mt_dns_set "$DNS_NAME" "$VPS_IP" || sw_alert crit "fail-back undo: could not set MikroTik DNS $DNS_NAME back to $VPS_IP"
  fi
  # Back to primary before the database opens: a crash from here on resumes the VPS as primary (guard).
  if [ "$D_MARK" = 1 ] && [ "$SW_DRY" = 0 ]; then
    ha_role_set primary || sw_alert crit "fail-back undo: cannot restore the VPS role marker to primary: the VPS stays read-only until it is set by hand"
  fi
  if [ "$D_RO" = 1 ]; then
    sw_act ha_sql_nolog "SET GLOBAL read_only=OFF;" >/dev/null \
      || sw_alert crit "fail-back undo: SET GLOBAL read_only=OFF failed on the VPS; the role guard retries every minute"
  fi
  if [ "$D_BUF" = 1 ]; then
    for cmd in "set module status golden_buffered fail" "set module status ${PRIMARY_MOD} dead"; do
      sw_act ha_radmin "$cmd" >/dev/null || sw_alert crit "fail-back undo: radmin '$cmd' failed"
    done
  fi
  if [ "$D_JOBS" = 1 ]; then
    # shellcheck disable=SC2086
    sw_act ha_compose --profile jobs up -d --no-deps $JOBS || ha_log "WARN: compose up of $JOBS failed; the role guard retries"
  fi
  [ "$D_MAINT" = 1 ] && sw_act rm -f "$HA_DIR/maintenance"
  sw_intent_clear
  ha_unlock role-guard
  sw_alert crit "fail-back to Local failed at step $FAIL_STEP ($FAIL_MSG): undone, the VPS is still primary"
  sw_status failed "$FAIL_STEP" "fail-back failed at step $FAIL_STEP: $FAIL_MSG; undone, the VPS is still primary"
  exit 1
}

# stuck: Local did not answer and the MikroTik may list it first, so Local may be writable. Opening the
# VPS could make two writers; no writer is the safer failure.
stuck() {
  if [ "$SW_DRY" = 0 ]; then ha_role_set secondary || rm -f "$HA_DIR/role"; fi
  ha_unlock role-guard   # the guard now keeps the VPS read-only (marker secondary)
  sw_alert crit "fail-back stopped at step $FAIL_STEP ($FAIL_MSG) with NO writable Golden database: Local did not confirm resume_replica (${1:-no answer}) and the MikroTik order is unknown; manual action needed: check which server the MikroTik lists first and that server's read_only"
  sw_status failed "$FAIL_STEP" "fail-back stopped at step $FAIL_STEP ($FAIL_MSG) with no writable database; manual action needed"
  exit 3
}

# roll_forward: Local reports it is already primary (its guard saw the MikroTik move): finishing is the
# single-writer outcome, undoing would make two writers.
roll_forward() {
  sw_alert crit "fail-back: step $FAIL_STEP failed ($FAIL_MSG) but Local is already primary: completing the fail-back instead of undoing it"
  if [ "$D_REPL" = 0 ]; then
    D_REPL=1
    start_replication || sw_alert crit "fail-back: the VPS could not start replicating from Local: re-seed it (repl-seed.sh --from-peer)"
  fi
  if [ "$D_DNS" = 0 ]; then
    sw_act mt_dns_set "$DNS_NAME" "$LOCAL_IP" || sw_alert crit "fail-back: could not set MikroTik DNS $DNS_NAME to $LOCAL_IP"
  fi
  finish "completed after a step $FAIL_STEP error: $FAIL_MSG"
}

# --- Steps 1-5 -------------------------------------------------------------------------------------------
sw_intent_start
sw_status running 1 "maintenance page on, VPS jobs stopped"
D_MAINT=1; sw_act touch "$HA_DIR/maintenance" || fail 1 "cannot create the maintenance flag"
# shellcheck disable=SC2086
D_JOBS=1; sw_act ha_compose --profile jobs stop $JOBS || fail 1 "could not stop $JOBS"

sw_status running 2 "RADIUS buffered on the VPS, replay paused"
D_BUF=1
for cmd in "set module status golden_buffered alive" "set module status ${PRIMARY_MOD} dead"; do
  sw_act ha_radmin "$cmd" >/dev/null || fail 2 "radmin '$cmd' failed"
done

sw_status running 3 "VPS database read-only"
# The marker goes to secondary BEFORE anything irreversible: if this process dies from here on, the
# VPS guard keeps the VPS read-only instead of reopening it next to a promoted Local.
D_MARK=1
if [ "$SW_DRY" = 1 ]; then ha_log "DRY: ha_role_set secondary"
else ha_role_set secondary || fail 3 "cannot set the VPS role marker to secondary"; fi
D_RO=1
sw_act ha_sql_nolog "SET GLOBAL read_only=ON;" >/dev/null || fail 3 "SET GLOBAL read_only=ON failed"
if [ "$SW_DRY" = 0 ]; then
  ro="$(ha_sql "SELECT @@read_only;" 2>/dev/null | head -n1 | tr -d '[:space:]')" || ro=""
  [ "$ro" = 1 ] || fail 3 "the VPS read_only is '$ro' after SET GLOBAL read_only=ON"
fi

sw_status running 4 "waiting for Local to apply every change (up to ${HA_LAG_TIMEOUT:-300}s)"
if [ "$SW_DRY" = 1 ]; then
  ha_log "DRY: wait for Local lag 0 and gtid_slave_pos = VPS gtid_binlog_pos"
else
  end=$((SECONDS + ${HA_LAG_TIMEOUT:-300}))
  while :; do
    if st="$(ha_peer_slave_status 2>/dev/null)"; then
      if sw_repl_current "$st"; then
        lp="$(ha_peer_sql "SELECT @@gtid_slave_pos;" 2>/dev/null | head -n1)" || lp="?"
        vp="$(ha_sql "SELECT @@gtid_binlog_pos;" 2>/dev/null | head -n1)" || vp="?"
        if [ "$lp" != "?" ] && [ "$vp" != "?" ] && [ "$(sw_gtid_norm "$lp")" = "$(sw_gtid_norm "$vp")" ]; then
          ha_log "Local caught up at $vp"; break
        fi
        why="GTID Local $lp, VPS $vp"
      else
        why="$SW_REPL_DESC"
      fi
    else
      why="Local not answering"
    fi
    [ "$SECONDS" -ge "$end" ] && fail 4 "Local did not catch up within ${HA_LAG_TIMEOUT:-300}s ($why)"
    sleep "$POLL"
  done
fi

sw_status running 5 "Local becomes primary; the VPS replicates from Local; MikroTik back to Local"
BP_SENT=1
sw_peer_request become_primary "${HA_PEER_WAIT:-60}" || fail 5 "Local did not confirm become_primary ($SW_PEER_RESULT)"
D_REPL=1
start_replication || fail 5 "the VPS could not start replicating from Local"
D_DNS=1
sw_act mt_dns_set "$DNS_NAME" "$LOCAL_IP" || fail 5 "MikroTik DNS $DNS_NAME could not be set to $LOCAL_IP"
D_MOVE=1
if ! sw_act mt_radius_make_first local; then
  rc=0; MOVE_FIRST="$(mt_radius_first)" || rc=$?
  [ "$rc" = 0 ] || MOVE_FIRST=unknown
  if [ "$MOVE_FIRST" = local ]; then
    ha_log "the radius move reported an error but the MikroTik lists Local first: counted as done"
  else
    fail 5 "MikroTik radius move to Local failed (first is now ${MOVE_FIRST:-unknown})"
  fi
fi
MOVE_FIRST=local
finish
