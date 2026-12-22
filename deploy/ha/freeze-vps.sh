#!/usr/bin/env bash
# Freeze / unfreeze the VPS (runbook T+0 and its reversal). Run by ha-agent.sh for a "freeze" / "unfreeze"
# request, or by hand; --clear is CLI/runbook only (never an agent action).
# Usage: freeze-vps.sh --freeze|--unfreeze|--clear [--dry-run]
#   --freeze (VPS, marker primary)
#     1 HA_DIR/frozen flag (the staff UI goes read-only first; content "frozen_at=<UTC>")
#     2 compose stop queue scheduler nms golden-jobs (nms carries the OLT VPN)
#     3 the cron lines for ovpn-health, correlate_cpe_serials and sync_ont_optical get a "#FREEZE " prefix:
#       root crontab (one read, one sed pass, one write) and /etc/cron.d/golden-ha when present (temp + mv)
#     4 verify: none of the four services running, no matching cron line left active, flag present
#     The role guard timer is left as it is: the guard honours the flag (database open, app and web kept,
#     the four services never started, RADIUS mode left alone on a frozen primary), so a reboot while
#     frozen still brings back the read-only staff UI with the Unfreeze button.
#   --unfreeze (VPS, marker primary)
#     1 "#FREEZE " prefixes removed (nothing else); 2 flag removed: the role guard (marker primary) starts
#     the services within a minute (reported, not awaited); 3 verify: no "#FREEZE " line left, flag gone;
#     a golden-role-guard.timer that is not enabled is a warning in the status (nothing starts the services).
#   --clear (VPS, any role; the flag must exist)
#     Removes only the flag. The "#FREEZE " cron lines stay commented: after the cut-over those jobs belong to
#     Local (or to golden-jobs under the guard). Runbook T+60 (VPS fenced), and after a takeover that found
#     the flag (promote-vps.sh alerts).
# Never touches RADIUS, the MikroTik, an OLT or the database read_only flag.
# Holds lock "switch" (and, for a freeze, "role-guard") for the whole run. Writes ha-status.json and
# ha-history.log like the planned switches, then asks for an immediate ha-state refresh
# (systemctl start --no-block golden-ha-state.service), so a CLI run shows on the HA page too.
# No undo: a failed freeze leaves the flag, so Unfreeze reverts whatever was done; a failed unfreeze puts
# the flag back, so it can be retried.
# Exit 0 done; 1 refused (nothing changed); 2 a step failed (status/history name the step).
# Env (tests): HA_CRONTAB (crontab command), HA_CRON_D_FILE (default /etc/cron.d/golden-ha),
# HA_GUARD_LOCK_WAIT (30 s). Under HA_TESTING=1 both HA_CRONTAB and HA_CRON_D_FILE must be set.
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=freeze-vps.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"
# shellcheck disable=SC1091
. "$HA_HERE/lib/switch.sh"

usage() { echo "usage: freeze-vps.sh --freeze|--unfreeze|--clear [--dry-run]" >&2; exit 2; }
SW_DRY=0 DIR=""
for a in "$@"; do
  case "$a" in
    --freeze|--unfreeze|--clear) [ -z "$DIR" ] || usage; DIR="${a#--}" ;;
    --dry-run) SW_DRY=1 ;;
    *) usage ;;
  esac
done
[ -n "$DIR" ] || usage
ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1

JOBS="queue scheduler nms golden-jobs"
TIMER=golden-role-guard.timer
FLAG="$HA_DIR/frozen"
CRON_RE='ovpn-health|correlate_cpe_serials|sync_ont_optical'
MARK='#FREEZE '
CRONTAB="${HA_CRONTAB:-crontab}"
CRON_D="${HA_CRON_D_FILE-/etc/cron.d/golden-ha}"
# A symlinked cron.d entry is edited at its target (the temp + mv must not replace the link).
if [ -n "$CRON_D" ] && [ -L "$CRON_D" ]; then CRON_D="$(readlink -f "$CRON_D")"; fi

# refresh_state: ha-state.json rebuilt now (not on the next 30 s tick), so the HA page and the frozen
# screen follow a CLI run too. Best effort, never waited for.
refresh_state() {
  [ "$SW_DRY" = 1 ] && return 0
  systemctl start --no-block golden-ha-state.service >/dev/null 2>&1 \
    || ha_log "WARN: could not start golden-ha-state.service (the HA page updates on its next tick)"
}
refuse() { sw_status failed 0 "$DIR refused: $*"; exit 1; }
FAIL_HINT=""   # set by a step whose failure needs a different hint than the default
fail() { # <step> <message> [hint]
  local hint="${3:-${FAIL_HINT:-the VPS is partly frozen: use Unfreeze to revert}}"
  [ -z "${3:-}" ] && [ -z "$FAIL_HINT" ] && [ "$DIR" = unfreeze ] && hint="the VPS stays frozen: retry Unfreeze"
  sw_alert crit "$DIR failed at step $1 ($2): $hint"
  sw_status failed "$1" "$DIR failed at step $1: $2; $hint"
  refresh_state
  exit 2
}
done_() { # <step> <message>
  sw_status done "$1" "$2"
  refresh_state
  exit 0
}

# Never the real crontab or cron.d from a test.
if [ "${HA_TESTING:-}" = 1 ] && { [ -z "${HA_CRONTAB:-}" ] || [ -z "${HA_CRON_D_FILE:-}" ]; }; then
  echo "freeze-vps: test context (HA_TESTING=1) without HA_CRONTAB and HA_CRON_D_FILE: refusing" >&2; exit 1
fi

# --- cron helpers ------------------------------------------------------------------------------------
# Lines a freeze comments: active (not a comment) and matching CRON_RE.
cron_freeze_sed() { sed -E "/^[[:space:]]*#/! s/^(.*($CRON_RE).*)\$/$MARK\\1/"; }
cron_thaw_sed()   { sed "s/^$MARK//"; }
cron_active_count() { grep -Ev '^[[:space:]]*#' | grep -Ec "$CRON_RE" || true; }
cron_marked_count() { grep -c "^$MARK" || true; }

# crontab_read: root crontab on stdout; "no crontab" = empty. Exit 1 when it cannot be read.
crontab_read() {
  local out err rc=0
  err="$(mktemp)"
  out="$("$CRONTAB" -l 2>"$err")" || rc=$?
  if [ "$rc" != 0 ]; then
    if grep -qi 'no crontab' "$err"; then rm -f "$err"; return 0; fi
    ha_log "crontab -l failed (exit $rc): $(head -c 200 "$err")"; rm -f "$err"; return 1
  fi
  rm -f "$err"
  printf '%s' "$out"
}

# cron_edit <freeze|thaw>: one pass over the root crontab and one over the cron.d file. Sets CRON_N (lines
# changed). Exit 1 on an error (nothing half-written: each file is replaced whole or not at all).
CRON_N=0
cron_edit() {
  local f="cron_$1_sed" cur new n
  cur="$(crontab_read)" || return 1
  if [ -n "$cur" ]; then
    new="$(printf '%s\n' "$cur" | "$f")" || return 1
    n="$(diff <(printf '%s\n' "$cur") <(printf '%s\n' "$new") | grep -c '^>' || true)"
    if [ "$n" -gt 0 ]; then
      CRON_N=$((CRON_N + n))
      if [ "$SW_DRY" = 1 ]; then
        ha_log "DRY: root crontab: $n line(s) to change"
      else
        printf '%s\n' "$new" | "$CRONTAB" - || { ha_log "crontab write failed"; return 1; }
        [ "$(crontab_read)" = "$new" ] || { ha_log "root crontab does not read back as written"; return 1; }
        ha_log "root crontab: $n line(s) changed ($1)"
      fi
    fi
  fi
  if [ -n "$CRON_D" ] && [ -f "$CRON_D" ]; then
    new="$("$f" < "$CRON_D")" || return 1
    n="$(diff "$CRON_D" <(printf '%s\n' "$new") | grep -c '^>' || true)"
    if [ "$n" -gt 0 ]; then
      CRON_N=$((CRON_N + n))
      if [ "$SW_DRY" = 1 ]; then
        ha_log "DRY: $CRON_D: $n line(s) to change"
      else
        # temp file in the same dir (a dotted name cron ignores), same mode/owner, then one rename
        local tmp; tmp="$(mktemp "$(dirname "$CRON_D")/.golden-ha.freeze.XXXXXX")" || return 1
        if printf '%s\n' "$new" > "$tmp" && chmod --reference="$CRON_D" "$tmp" \
           && { chown --reference="$CRON_D" "$tmp" 2>/dev/null || true; } && mv -f "$tmp" "$CRON_D"; then
          ha_log "$CRON_D: $n line(s) changed ($1)"
        else
          rm -f "$tmp"; ha_log "$CRON_D could not be rewritten"; return 1
        fi
      fi
    fi
  fi
  return 0
}

# cron_count <active|marked>: matching lines over both files.
cron_count() {
  local f="cron_$1_count" a b=0
  a="$(crontab_read | "$f")" || return 1
  [ -n "$CRON_D" ] && [ -f "$CRON_D" ] && b="$("$f" < "$CRON_D")"
  echo $((a + b))
}

timer_state() { systemctl is-enabled "$TIMER" 2>/dev/null | head -n1; }

# write_flag <content>: the flag, written whole (temp + mv), mode 644 (ha-state and the web read it).
write_flag() {
  local tmp="$FLAG.tmp.$$"
  printf '%s\n' "$1" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$FLAG" || { rm -f "$tmp"; return 1; }
}

# --- preflight ---------------------------------------------------------------------------------------
[ "$HA_SITE" = vps ] || refuse "HA_SITE=$HA_SITE (VPS only)"
if [ "$DIR" = clear ]; then
  # Any role: the flag is cleared where Unfreeze cannot run (marker fenced/secondary, or a takeover).
  ha_lock switch || refuse "another switch is running"
  [ -e "$FLAG" ] || refuse "the VPS is not frozen (no $FLAG)"
  role="$(ha_role_get)"
  sw_status running 1 "clearing the frozen flag (role $role); the #FREEZE cron lines stay commented"
  sw_act rm -f "$FLAG" || fail 1 "cannot remove $FLAG" "the flag is still present: retry --clear"
  marked="$(cron_count marked)" || marked="?"
  msg="frozen flag cleared (role $role): staff UI no longer frozen; $marked '#FREEZE' cron line(s) kept commented (those jobs now belong to Local / the role guard)"
  if [ "$SW_DRY" = 1 ]; then done_ 1 "dry run complete: $msg"; fi
  [ ! -e "$FLAG" ] || fail 1 "$FLAG is still present" "retry --clear"
  done_ 1 "$msg"
fi
[ "$(ha_role_get)" = primary ] || refuse "the VPS role is '$(ha_role_get)', not primary"
# Lock order as in the switches and the guard: role-guard, then switch.
if [ "$DIR" = freeze ]; then
  # A guard run in flight could restart what step 2 stops; held for the whole freeze, so deploy-up.sh
  # cannot start the stack between its frozen check and its full start either.
  ha_lock_wait role-guard "${HA_GUARD_LOCK_WAIT:-30}" || refuse "the role guard is busy"
fi
ha_lock switch || refuse "another switch is running"
[ "$(ha_role_get)" = primary ] || refuse "the VPS role is '$(ha_role_get)', not primary"
if [ "$DIR" = freeze ]; then
  [ -e "$FLAG" ] && refuse "the VPS is already frozen (since $(date -r "$FLAG" '+%F %T %z'))"
else
  [ -e "$FLAG" ] || refuse "the VPS is not frozen"
fi

# --- freeze ------------------------------------------------------------------------------------------
if [ "$DIR" = freeze ]; then
  sw_status running 1 "freezing the VPS: staff UI read-only"
  sw_act write_flag "frozen_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" || fail 1 "cannot create $FLAG" "nothing changed"

  sw_status running 2 "stopping $JOBS"
  # shellcheck disable=SC2086
  sw_act ha_compose --profile jobs stop $JOBS || fail 2 "compose stop $JOBS failed"

  sw_status running 3 "commenting the ovpn-health, CPE correlate and ONT optical cron lines"
  cron_edit freeze || fail 3 "the cron lines could not be commented (crontab unreadable or not written)"
  if [ "$CRON_N" -gt 0 ]; then
    cron_msg="$CRON_N cron line(s) commented with '#FREEZE'"
  else
    cron_msg="no matching cron lines found (ovpn-health, correlate_cpe_serials, sync_ont_optical) in the root crontab${CRON_D:+ or $CRON_D}: none commented"
    ha_log "WARN: $cron_msg"
  fi
  [ "$SW_DRY" = 1 ] && cron_msg="${cron_msg/commented/to comment}"

  if [ "$SW_DRY" = 1 ]; then done_ 4 "dry run complete: $cron_msg"; fi
  sw_status running 4 "verifying"
  running="$(ha_compose --profile jobs ps --status running --services 2>/dev/null)" \
    || fail 4 "compose ps failed: cannot confirm the services are stopped"
  left=""
  for s in $JOBS; do grep -qxF "$s" <<<"$running" && left="$left $s"; done
  [ -z "$left" ] || fail 4 "still running:$left"
  act="$(cron_count active)" || fail 4 "cannot read the root crontab"
  [ "$act" = 0 ] || fail 4 "$act matching cron line(s) still active"
  [ -e "$FLAG" ] || fail 4 "$FLAG is missing"
  done_ 4 "VPS frozen: staff UI read-only, $JOBS stopped (the role guard keeps them stopped); $cron_msg"
fi

# --- unfreeze ----------------------------------------------------------------------------------------
# Kept so a failed unfreeze can put the flag back as it was (content and frozen_at).
FLAG_CONTENT="$(cat "$FLAG" 2>/dev/null)" || FLAG_CONTENT=""
FLAG_MTIME="$(stat -c %Y "$FLAG" 2>/dev/null)" || FLAG_MTIME=""
restore_flag() {
  write_flag "$FLAG_CONTENT" 2>/dev/null || touch "$FLAG" 2>/dev/null || true
  [ -z "$FLAG_MTIME" ] || touch -d "@$FLAG_MTIME" "$FLAG" 2>/dev/null || true
}

sw_status running 1 "unfreezing the VPS: restoring the cron lines"
cron_edit thaw || fail 1 "the cron lines could not be restored (crontab unreadable or not written)"
cron_msg="$CRON_N cron line(s) restored"

sw_status running 2 "staff UI back to normal; the role guard starts $JOBS"
sw_act rm -f "$FLAG" || fail 2 "cannot remove $FLAG"

if [ "$SW_DRY" = 1 ]; then done_ 3 "dry run complete: ${cron_msg/restored/to restore}"; fi
# From here the flag was off for a while: a guard tick may already have started services.
FAIL_HINT="the flag is put back (the VPS stays frozen), but the role guard may already have started some of $JOBS while it was off: check docker ps, then retry Unfreeze"
sw_status running 3 "verifying"
marked="$(cron_count marked)" || { restore_flag; fail 3 "cannot read the root crontab"; }
[ "$marked" = 0 ] || { restore_flag; fail 3 "$marked '#FREEZE' cron line(s) left"; }
[ ! -e "$FLAG" ] || { FAIL_HINT="retry Unfreeze"; fail 3 "$FLAG is still present"; }
ts="$(timer_state)"
case "$ts" in
  enabled|enabled-runtime)
    done_ 3 "VPS unfrozen: $cron_msg; the role guard starts $JOBS within a minute" ;;
  *)
    ha_log "WARN: $TIMER is '${ts:-unknown}', not enabled: nothing starts $JOBS"
    done_ 3 "VPS unfrozen: $cron_msg; WARNING: $TIMER is '${ts:-unknown}', not enabled, so $JOBS stay stopped: systemctl enable --now $TIMER (or run role-guard.sh)" ;;
esac
