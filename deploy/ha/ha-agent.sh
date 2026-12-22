#!/usr/bin/env bash
# Golden HA host agent (spec 6d), both servers, root.
#   ha-agent.sh [--dry-run]
#     Carries out HA_DIR/requests/ha-request.json (written by the web UI; started by golden-ha-agent.path):
#     {"action":"switch_to_local"|"take_over"|"freeze"|"unfreeze","requested_by":..,"requested_at":"<ISO8601>",
#      "nonce":"<uuid>"}
#     The file is moved to ha-request.last.json first. Rejected (reason in ha-status.json, state failed)
#     when malformed, older than 120 s, its nonce is in HA_DIR/nonces.log, the action is unknown, not in
#     HA_AGENT_ACTIONS ("available after cut-over"; the default install allows only freeze,unfreeze,
#     `install-ha.sh --enable` writes all), not valid here (switch_to_local, freeze, unfreeze: VPS primary;
#     take_over: Local primary), or the preflight fails (switch_to_local also: not while the VPS is frozen). Otherwise the nonce is recorded and failback-to-local.sh / takeover-planned.sh /
#     freeze-vps.sh --freeze|--unfreeze runs (freeze-vps.sh does its own preflight: frozen state, locks).
#   ha-agent.sh --peer-requests [--dry-run]
#     Runs the pending rows of this server's golden_ha.peer_requests, oldest first, one at a time
#     (called on every golden-ha-state tick). Rows older than 120 s are marked 'expired' and not run.
#     Actions: become_primary, read_only_on, resume_replica (Local); promote (VPS).
#     Only with HA_AGENT_ACTIONS=all (after the cut-over); otherwise a no-op (exit 0, logged once).
# Runs under lock "agent": one request at a time. Every event is a line in HA_DIR/ha-history.log.
# Env (tests): HA_FAILBACK_CMD, HA_TAKEOVER_CMD, HA_FREEZE_CMD, HA_PROMOTE_CMD, HA_NOW, HA_AGENT_LOCK_WAIT (30 s),
# HA_GUARD_LOCK_WAIT (30 s).
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=ha-agent.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"
# shellcheck disable=SC1091
. "$HA_HERE/lib/mikrotik.sh"
# shellcheck disable=SC1091
. "$HA_HERE/lib/switch.sh"

MODE=request SW_DRY=0
for a in "$@"; do
  case "$a" in
    --peer-requests) MODE=peer ;;
    --dry-run) SW_DRY=1 ;;
    *) echo "usage: ha-agent.sh [--peer-requests] [--dry-run]" >&2; exit 2 ;;
  esac
done
ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1

MAX_AGE=120

# ====================================================================================================
# Peer requests
# ====================================================================================================
PR_RESULT=""
pr_become_primary() { # Local: stop replicating and ask the guard to promote (it waits for the MikroTik)
  local role st
  role="$(ha_role_get)"
  case "$role" in
    primary) PR_RESULT=ok; ha_log "become_primary: already primary"; return ;;
    standby) ;;
    *) PR_RESULT="refused: role is $role"; return ;;
  esac
  st="$(ha_slave_status 2>/dev/null)" || { PR_RESULT="error: cannot read replication status"; return; }
  if grep -q '^ *Slave_IO_Running:' <<<"$st"; then
    ha_sql "STOP SLAVE; RESET SLAVE ALL;" >/dev/null || { PR_RESULT="error: STOP SLAVE/RESET SLAVE ALL failed"; return; }
  fi
  ha_sql_nolog "UPDATE golden_ha.node_state SET desired_role='primary', desired_at=NOW() WHERE id=1;" >/dev/null \
    || { PR_RESULT="error: desired_role update failed"; return; }
  rm -f "$HA_DIR/maintenance"   # left by a planned takeover; the guard starts the web next
  ha_log "become_primary: replication stopped, desired_role=primary"
  PR_RESULT=ok
}

pr_read_only_on() {
  ha_sql_nolog "SET GLOBAL read_only=ON;" >/dev/null && PR_RESULT=ok || PR_RESULT="error: SET GLOBAL read_only=ON failed"
}

# Local, undo of a fail-back: under the role-guard lock (so the guard cannot promote in between) clear
# desired_role and, on a standby, replicate from the VPS again (no re-seed: Local wrote nothing).
pr_resume_replica() {
  local role st
  ha_lock_wait role-guard "${HA_GUARD_LOCK_WAIT:-30}" || { PR_RESULT="error: role guard busy"; return; }
  role="$(ha_role_get)"
  if [ "$role" = primary ]; then ha_unlock role-guard; PR_RESULT="refused: local is primary"; return; fi
  if ! ha_sql_nolog "UPDATE golden_ha.node_state SET desired_role=NULL, desired_at=NULL WHERE id=1;" >/dev/null; then
    ha_unlock role-guard; PR_RESULT="error: desired_role update failed"; return
  fi
  ha_sql_nolog "SET GLOBAL read_only=ON;" >/dev/null || ha_log "WARN: SET GLOBAL read_only=ON failed"
  if [ "$role" = standby ]; then
    if [ -z "${REPL_GOLDEN_PASSWORD:-}" ]; then ha_unlock role-guard; PR_RESULT="error: REPL_GOLDEN_PASSWORD is not set"; return; fi
    st="$(ha_slave_status 2>/dev/null)" || st=""
    if grep -q '^ *Slave_IO_Running:' <<<"$st"; then ha_sql "STOP SLAVE; RESET SLAVE ALL;" >/dev/null || true; fi
    if ! ha_sql "$(ha_change_master "$REPL_GOLDEN_PASSWORD") START SLAVE;" >/dev/null; then
      ha_unlock role-guard; PR_RESULT="error: CHANGE MASTER/START SLAVE failed"; return
    fi
    ha_log "resume_replica: desired_role cleared, replicating from the VPS again"
  else
    ha_log "resume_replica: desired_role cleared; role $role, replication left to the resync"
  fi
  ha_unlock role-guard
  PR_RESULT=ok
}

pr_promote() {
  local rc=0
  "${HA_PROMOTE_CMD:-$HA_HERE/promote-vps.sh}" --reason planned || rc=$?
  if [ "$rc" = 0 ]; then PR_RESULT=ok; else PR_RESULT="error: promote-vps exit $rc"; fi
}

run_peer_action() { # <action>
  local site=""
  case "$1" in
    become_primary|read_only_on|resume_replica) site=local ;;
    promote) site=vps ;;
    *) PR_RESULT="error: unknown action"; return ;;
  esac
  [ "$HA_SITE" = "$site" ] || { PR_RESULT="error: $1 is not valid on $HA_SITE"; return; }
  "pr_$1"
}

peer_requests() {
  # Before the cut-over (restricted agent) no peer request runs: they act on the database roles and the
  # router. Logged once (not on every 30 s tick); the note is removed once the agent is unrestricted.
  local note="$HA_DIR/agent-restricted.logged"
  if ! ha_agent_full; then
    if [ ! -e "$note" ]; then
      ha_log "peer requests not run: agent restricted to '$(ha_agent_actions | paste -sd, -)' until the cut-over (HA_AGENT_ACTIONS=all)"
      [ "$SW_DRY" = 1 ] || : > "$note"
    fi
    exit 0
  fi
  rm -f "$note"
  ha_lock agent || exit 0   # a request or the previous tick is running; the next tick retries
  local n=0 row id action age res
  while [ "$n" -lt "${HA_PEER_MAX:-20}" ]; do
    row="$(ha_sql "SELECT id, action, TIMESTAMPDIFF(SECOND, created_at, NOW()) FROM golden_ha.peer_requests WHERE done_at IS NULL ORDER BY id LIMIT 1;" 2>/dev/null | head -n1)" \
      || { ha_log "WARN: cannot read golden_ha.peer_requests"; exit 1; }
    [ -n "$row" ] || break
    IFS=$'\t' read -r id action age <<<"$row"
    [[ "$id" =~ ^[0-9]+$ ]] || { ha_log "WARN: unexpected peer_requests row '$row'"; exit 1; }
    if ! [[ "$age" =~ ^-?[0-9]+$ ]] || [ "$age" -gt "$MAX_AGE" ]; then
      PR_RESULT=expired
      ha_log "peer request $id ($action) is ${age}s old: expired, not run"
    elif [ "$SW_DRY" = 1 ]; then
      ha_log "DRY: peer request $id: run $action, then mark it done"
      break   # nothing is marked under --dry-run, so the same row would come back
    else
      ha_log "peer request $id: $action"
      run_peer_action "$action"
      ha_log "peer request $id ($action): $PR_RESULT"
    fi
    if [ "$SW_DRY" = 1 ]; then ha_log "DRY: mark peer request $id '$PR_RESULT'"; break; fi
    res="$(printf '%s' "$PR_RESULT" | tr -d '\r\n' | cut -c1-200)"
    ha_sql_nolog "UPDATE golden_ha.peer_requests SET done_at=NOW(), result='$(ha_sql_quote "$res")' WHERE id=$id AND done_at IS NULL;" >/dev/null \
      || { ha_log "WARN: cannot mark peer request $id done"; exit 1; }
    n=$((n + 1))
  done
  exit 0
}

[ "$MODE" = peer ] && peer_requests

# ====================================================================================================
# Request file
# ====================================================================================================
# The drop dir is the only place the web app can write (HA_DIR itself is not app-writable); the file is
# moved into the root-owned HA_DIR before it is parsed.
REQ="$HA_DIR/requests/ha-request.json"
LAST="$HA_DIR/ha-request.last.json"
[ -e "$REQ" ] || [ -L "$REQ" ] || exit 0

if ! ha_lock_wait agent "${HA_AGENT_LOCK_WAIT:-30}"; then
  # Another switch runs (the UI refuses new requests while ha-status.json says running): its status
  # is left alone.
  ha_log "request ignored: another HA operation is running (agent busy)"
  [ "$SW_DRY" = 1 ] || mv -f "$REQ" "$LAST" || true
  exit 0
fi
[ -e "$REQ" ] || [ -L "$REQ" ] || exit 0

reject() {
  ha_log "request rejected: $1"
  sw_status failed 0 "request rejected: $1"
  exit 0
}
# The app owns the drop dir: only a plain regular file is ever read (never a symlink, directory or device).
_not_plain() { [ -L "$1" ] || [ ! -f "$1" ]; }
if _not_plain "$REQ"; then
  if [ "$SW_DRY" = 0 ]; then rm -f -- "$REQ" 2>/dev/null || true; fi
  HA_NONCE=""; reject "request is not a regular file"
fi
src="$REQ"
if [ "$SW_DRY" = 0 ]; then
  mv -f "$REQ" "$LAST" || exit 1; src="$LAST"   # so the path unit cannot loop
  # the app could swap the name between the check and the move: check what actually landed
  if _not_plain "$LAST"; then rm -f -- "$LAST" 2>/dev/null || true; HA_NONCE=""; reject "request is not a regular file"; fi
fi

# action, requested_by, age in seconds, nonce (tab-separated); exit 1 when malformed.
parsed="$(python3 -c 'import datetime,json,re,sys,time
try:
    d=json.load(open(sys.argv[1]))
    a,by,at,n=(d[k] for k in ("action","requested_by","requested_at","nonce"))
    assert all(isinstance(v,str) for v in (a,by,at,n))
    t=datetime.datetime.fromisoformat(at.replace("Z","+00:00"))
    assert t.tzinfo is not None
    assert re.fullmatch(r"[A-Za-z0-9-]{8,64}",n)
    now=float(sys.argv[2]) if sys.argv[2] else time.time()
except Exception:
    sys.exit(1)
c=lambda s: re.sub(r"[^A-Za-z0-9_.@+-]","?",s)[:64]
print("\t".join([c(a),c(by),str(int(now-t.timestamp())),n]))' "$src" "${HA_NOW:-}" 2>/dev/null)" \
  || { HA_NONCE=""; reject "malformed request file"; }
IFS=$'\t' read -r ACTION BY AGE NONCE <<<"$parsed"
export HA_NONCE="$NONCE"

[ "$AGE" -le "$MAX_AGE" ] || reject "request is ${AGE}s old (older than ${MAX_AGE}s)"
[ "$AGE" -ge -30 ] || reject "requested_at is $((-AGE))s in the future"
if [ -f "$HA_DIR/nonces.log" ] && grep -qxF -- "$NONCE" "$HA_DIR/nonces.log"; then
  reject "nonce already used"
fi
if [ "$SW_DRY" = 1 ]; then ha_log "DRY: record nonce $NONCE"; else echo "$NONCE" >> "$HA_DIR/nonces.log"; fi

role="$(ha_role_get)"
args=()
case "$ACTION" in
  switch_to_local) want_site=vps; CMD="${HA_FAILBACK_CMD:-$HA_HERE/failback-to-local.sh}" ;;
  take_over)       want_site=local; CMD="${HA_TAKEOVER_CMD:-$HA_HERE/takeover-planned.sh}" ;;
  freeze|unfreeze) want_site=vps; CMD="${HA_FREEZE_CMD:-$HA_HERE/freeze-vps.sh}"; args+=("--$ACTION") ;;
  *) reject "unknown action '$ACTION'" ;;
esac
ha_agent_allows "$ACTION" \
  || reject "$ACTION is available after cut-over (this agent allows: $(ha_agent_actions | paste -sd, -))"
[ "$HA_SITE" = "$want_site" ] && [ "$role" = primary ] \
  || reject "$ACTION is not valid on this site ($HA_SITE, role $role): it needs the $want_site server as primary"

# --- Preflight (the same conditions the UI shows, re-evaluated here) ---------------------------------
if [ "$ACTION" = freeze ] || [ "$ACTION" = unfreeze ]; then
  :   # freeze-vps.sh checks the frozen state and the locks itself (refusal = exit 1 with the reason)
elif [ "$ACTION" = switch_to_local ]; then
  # A frozen VPS would stay frozen as the standby (and as primary again after a takeover): never from here.
  [ ! -e "$HA_DIR/frozen" ] || reject "preflight: the VPS is frozen: Unfreeze first, or use the runbook"
  lr="$(ha_peer_sql "SELECT role FROM golden_ha.node_state WHERE id=1;" 2>/dev/null | head -n1)" \
    || reject "preflight: the Local database is not reachable through the tunnel"
  [ "$lr" = standby ] || reject "preflight: the Local role is '$lr', not standby"
  st="$(ha_peer_slave_status 2>/dev/null)" || reject "preflight: the Local database is not reachable through the tunnel"
  sw_repl_current "$st" || reject "preflight: Local replication is not current ($SW_REPL_DESC); lag must be 0"
  rc=0; first="$(mt_radius_first)" || rc=$?
  [ "$rc" = 0 ] || reject "preflight: the MikroTik is unreachable"
  [ "$first" = vps ] || reject "preflight: the MikroTik lists '$first' first, expected the VPS"
  orph="$(ha_sql "SELECT COUNT(*) FROM golden_ha.orphans WHERE reviewed_at IS NULL;" 2>/dev/null | head -n1)" \
    || reject "preflight: cannot read golden_ha.orphans"
  [ "$orph" = 0 ] || reject "preflight: ${orph:-?} orphaned-write file(s) not marked reviewed"
else
  st="$(ha_peer_slave_status 2>/dev/null)" || reject "preflight: the VPS database is not reachable through the tunnel"
  sw_repl_current "$st" || reject "preflight: the VPS replica is not current ($SW_REPL_DESC)"
fi

# --- Run -------------------------------------------------------------------------------------------
ha_log "$ACTION requested by $BY (nonce $NONCE): starting $(basename "$CMD")"
sw_status running 0 "$ACTION accepted (requested by $BY)"
[ "$SW_DRY" = 1 ] && args+=(--dry-run)
rc=0
"$CMD" "${args[@]}" || rc=$?
ha_log "$ACTION finished with exit $rc"
[ "$SW_DRY" = 1 ] && exit 0
# 0 done, 1 refused or undone: the script reported it. Anything else (3 = stopped with no writer, or a
# crash/kill) may have left maintenance on or no writable database.
case "$ACTION:$rc" in
  *:0|*:1) ;;
  freeze:2|unfreeze:2) ;;   # a failed step: freeze-vps.sh alerted and wrote the status itself
  *) ha_alert crit "$ACTION ended abnormally (exit $rc): check ha-status.json, ha-history.log, the role markers and the maintenance flag on both servers" ;;
esac
# The script normally writes the final state itself; fill it in if it did not (crash, refusal by hand).
state="$(ha_json_get "$HA_DIR/ha-status.json" state)" || state=""
snonce="$(ha_json_get "$HA_DIR/ha-status.json" nonce)" || snonce=""
if [ "$snonce" != "$NONCE" ] || [ "$state" = running ] || [ -z "$state" ]; then
  case "$rc" in
    0) sw_status done - "$ACTION completed" ;;
    3) sw_status failed - "$ACTION stopped with no writable database; manual action needed (see ha-history.log)" ;;
    *) sw_status failed - "$ACTION failed (exit $rc); see ha-history.log" ;;
  esac
fi
exit 0
