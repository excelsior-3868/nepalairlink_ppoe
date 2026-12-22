#!/usr/bin/env bash
# Freeze / unfreeze the VPS (runbook T+0 and its reversal). VPS only, marker primary. Run by ha-agent.sh
# for a "freeze" / "unfreeze" request, or by hand.
# Usage: freeze-vps.sh --freeze|--unfreeze [--dry-run]
#   --freeze
#     1 HA_DIR/frozen flag (the staff UI goes read-only first); its content records the guard timer's state
#       before the freeze: "guard_timer_was=enabled|disabled|unknown" (unknown is restored as enabled)
#     2 systemctl disable --now golden-role-guard.timer (with the marker primary it would restart step 3)
#     3 compose stop queue scheduler nms golden-jobs (nms carries the OLT VPN)
#     4 the cron lines for ovpn-health, correlate_cpe_serials and sync_ont_optical get a "#FREEZE " prefix:
#       root crontab (one read, one sed pass, one write) and /etc/cron.d/golden-ha when present (temp + mv)
#     5 verify: none of the four services running, timer not enabled, no matching cron line left active,
#       flag present
#   --unfreeze
#     1 "#FREEZE " prefixes removed (nothing else); 2 flag removed; 3 systemctl enable --now
#     golden-role-guard.timer, only when the flag says it was enabled before the freeze (no or unreadable
#     record = enabled); the guard, marker primary, then starts the services: reported, not awaited;
#     4 verify: no "#FREEZE " line left, timer enabled (when restored), flag gone
# Never touches RADIUS, the MikroTik, an OLT or the database read_only flag.
# Holds lock "switch" (and, for a freeze, "role-guard") for the whole run. Writes ha-status.json and
# ha-history.log like the planned switches. No undo: a failed freeze leaves the flag, so Unfreeze reverts
# whatever was done; a failed unfreeze puts the flag back, so it can be retried.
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

usage() { echo "usage: freeze-vps.sh --freeze|--unfreeze [--dry-run]" >&2; exit 2; }
SW_DRY=0 DIR=""
for a in "$@"; do
  case "$a" in
    --freeze|--unfreeze) [ -z "$DIR" ] || usage; DIR="${a#--}" ;;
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

refuse() { sw_status failed 0 "$DIR refused: $*"; exit 1; }
fail() { # <step> <message> [hint]
  local hint="${3:-the VPS is partly frozen: use Unfreeze to revert}"
  [ -z "${3:-}" ] && [ "$DIR" = unfreeze ] && hint="the VPS stays frozen: retry Unfreeze"
  sw_alert crit "$DIR failed at step $1 ($2): $hint"
  sw_status failed "$1" "$DIR failed at step $1: $2; $hint"
  exit 2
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
[ "$(ha_role_get)" = primary ] || refuse "the VPS role is '$(ha_role_get)', not primary"
# Lock order as in the switches and the guard: role-guard, then switch.
if [ "$DIR" = freeze ]; then
  # A guard run in flight could restart what step 3 stops; held for the whole freeze, so deploy-up.sh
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
  # unknown (no answer from systemctl) is restored as enabled, like a missing record
  case "$(timer_state)" in enabled|enabled-runtime) guard_was=enabled ;; "") guard_was=unknown ;; *) guard_was=disabled ;; esac
  sw_act write_flag "guard_timer_was=$guard_was" || fail 1 "cannot create $FLAG" "nothing changed"

  sw_status running 2 "role guard timer disabled"
  sw_act systemctl disable --now "$TIMER" || fail 2 "systemctl disable --now $TIMER failed"

  sw_status running 3 "stopping $JOBS"
  # shellcheck disable=SC2086
  sw_act ha_compose --profile jobs stop $JOBS || fail 3 "compose stop $JOBS failed"

  sw_status running 4 "commenting the ovpn-health, CPE correlate and ONT optical cron lines"
  cron_edit freeze || fail 4 "the cron lines could not be commented (crontab unreadable or not written)"
  if [ "$CRON_N" -gt 0 ]; then
    cron_msg="$CRON_N cron line(s) commented with '#FREEZE'"
  else
    cron_msg="no matching cron lines found (ovpn-health, correlate_cpe_serials, sync_ont_optical) in the root crontab${CRON_D:+ or $CRON_D}: none commented"
    ha_log "WARN: $cron_msg"
  fi
  [ "$SW_DRY" = 1 ] && cron_msg="${cron_msg/commented/to comment}"

  if [ "$SW_DRY" = 1 ]; then
    sw_status done 5 "dry run complete: $cron_msg"
    exit 0
  fi
  sw_status running 5 "verifying"
  running="$(ha_compose --profile jobs ps --status running --services 2>/dev/null)" \
    || fail 5 "compose ps failed: cannot confirm the services are stopped"
  left=""
  for s in $JOBS; do grep -qxF "$s" <<<"$running" && left="$left $s"; done
  [ -z "$left" ] || fail 5 "still running:$left"
  ts="$(timer_state)"
  case "$ts" in enabled|enabled-runtime) fail 5 "$TIMER is still $ts" ;; esac
  act="$(cron_count active)" || fail 5 "cannot read the root crontab"
  [ "$act" = 0 ] || fail 5 "$act matching cron line(s) still active"
  [ -e "$FLAG" ] || fail 5 "$FLAG is missing"
  sw_status done 5 "VPS frozen: staff UI read-only, $TIMER disabled, $JOBS stopped; $cron_msg"
  exit 0
fi

# --- unfreeze ----------------------------------------------------------------------------------------
# The record of the guard timer before the freeze; kept so a failed unfreeze can put the flag back as it was.
FLAG_CONTENT="$(cat "$FLAG" 2>/dev/null)" || FLAG_CONTENT=""
guard_was="$(sed -n 's/^guard_timer_was=//p' <<<"$FLAG_CONTENT" | tail -n1)"
[ "$guard_was" = disabled ] || guard_was=enabled
FLAG_MTIME="$(stat -c %Y "$FLAG" 2>/dev/null)" || FLAG_MTIME=""
restore_flag() { # content and mtime (frozen_at) as before
  write_flag "$FLAG_CONTENT" 2>/dev/null || touch "$FLAG" 2>/dev/null || true
  [ -z "$FLAG_MTIME" ] || touch -d "@$FLAG_MTIME" "$FLAG" 2>/dev/null || true
}

sw_status running 1 "unfreezing the VPS: restoring the cron lines"
cron_edit thaw || fail 1 "the cron lines could not be restored (crontab unreadable or not written)"
cron_msg="$CRON_N cron line(s) restored"

sw_status running 2 "staff UI back to normal"
sw_act rm -f "$FLAG" || fail 2 "cannot remove $FLAG"

if [ "$guard_was" = enabled ]; then
  sw_status running 3 "role guard timer enabled (the guard starts the services)"
  if ! sw_act systemctl enable --now "$TIMER"; then
    restore_flag
    fail 3 "systemctl enable --now $TIMER failed"
  fi
  guard_msg="$TIMER enabled; the role guard starts $JOBS"
else
  sw_status running 3 "role guard timer left disabled (it was disabled before the freeze)"
  ha_log "WARN: $TIMER was disabled before the freeze: left disabled, $JOBS stay stopped until it is enabled"
  guard_msg="$TIMER left disabled as before the freeze: $JOBS stay stopped"
fi

if [ "$SW_DRY" = 1 ]; then
  sw_status done 4 "dry run complete: ${cron_msg/restored/to restore}"
  exit 0
fi
sw_status running 4 "verifying"
marked="$(cron_count marked)" || { restore_flag; fail 4 "cannot read the root crontab"; }
[ "$marked" = 0 ] || { restore_flag; fail 4 "$marked '#FREEZE' cron line(s) left"; }
if [ "$guard_was" = enabled ]; then
  ts="$(timer_state)"
  [ "$ts" = enabled ] || { restore_flag; fail 4 "$TIMER is '${ts:-unknown}', not enabled"; }
fi
[ ! -e "$FLAG" ] || fail 4 "$FLAG is still present"
sw_status done 4 "VPS unfrozen: $cron_msg, $guard_msg"
exit 0
