#!/usr/bin/env bash
# VPS takeover: make this VPS the writable Golden primary when Local is gone. Idempotent.
# Usage: promote-vps.sh --reason <auto|planned|manual> [--dry-run]
# The DB promotion and stack start (steps 2-6) never wait on the MikroTik; only then is the router
# updated, with retries (HA_RETRY_SLEEP seconds apart, HA_RETRY_MAX attempts; default 30 s x 20).
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=promote-vps.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"
# shellcheck disable=SC1091
. "$HA_HERE/lib/mikrotik.sh"
ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1
PRIMARY_MOD="$(ha_primary_module)" || exit 1

REASON="" DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --reason) REASON="${2:-}"; shift 2 || break ;;
    --dry-run) DRY=1; shift ;;
    *) echo "usage: promote-vps.sh --reason <auto|planned|manual> [--dry-run]" >&2; exit 2 ;;
  esac
done
case "$REASON" in auto|planned|manual) ;; *) echo "promote-vps.sh: --reason must be auto|planned|manual" >&2; exit 2 ;; esac

if [ "$HA_SITE" != vps ]; then ha_log "refusing to promote: HA_SITE=$HA_SITE (VPS only)"; exit 1; fi
if ! ha_mt_configured; then
  m="promote refused: MikroTik not configured (MT_URL, MT_USER, MT_PASS, MT_PINNED_KEY empty in ha.env): VPS NOT promoted"
  if [ "$DRY" = 1 ]; then ha_log "DRY: alert crit $m"; else ha_alert crit "$m"; fi
  exit 1
fi
ha_lock promote || { ha_log "another promote is running; nothing to do"; exit 0; }

act() { if [ "$DRY" = 1 ]; then ha_log "DRY: $*"; else "$@"; fi; }
DNS_NAME=golden-disabled.nepalairlink.com
ha_alert_real() { # under --dry-run nothing is written or posted
  if [ "$DRY" = 1 ]; then ha_log "DRY: alert $*"; else ha_alert "$@"; fi
}

mt_update() { # radius order, then the disabled-page DNS name
  act mt_radius_make_first vps && act mt_dns_set "$DNS_NAME" "$VPS_IP"
}

# A frozen flag left behind (a freeze not cleared at the cut-over): the guard would keep queue, scheduler,
# nms and golden-jobs stopped and nginx would answer 503 to the staff API on the new primary. Never blocks
# a takeover: alert and continue.
if [ -e "$HA_DIR/frozen" ]; then
  ha_alert_real crit "frozen flag present during takeover ($HA_DIR/frozen) — run freeze-vps.sh --clear (the staff API stays 503 and the jobs stay stopped until then)"
fi

# Like the switch scripts: no role-guard run may interleave with the marker/DB change (steps 1-4). Held
# until just before step 6, which runs the guard itself.
if ! ha_lock_wait role-guard "${HA_GUARD_LOCK_WAIT:-120}"; then
  ha_alert_real crit "promote: the role guard is busy (lock not free after ${HA_GUARD_LOCK_WAIT:-120}s): VPS NOT promoted"
  exit 1
fi

marker="$(ha_role_get)"

if [ "$marker" != primary ]; then
  # 1. MikroTik export (best effort: the router may be why we are here). Holds the router config: mode 600.
  out="$HA_DIR/mikrotik-export-$(date +%Y%m%d-%H%M%S).rsc"
  if [ "$DRY" = 1 ]; then ha_log "DRY: mt_export $out"
  elif ! (umask 077; mt_export "$out"); then ha_log "WARN: MikroTik export failed, continuing"; rm -f "$out"; fi

  # Is the DB already promoted (no replication configured and writable)?
  st="$(ha_slave_status 2>/dev/null)" || { ha_alert_real crit "promote: cannot read replication status, not promoting"; exit 1; }
  ro="$(ha_sql "SELECT @@read_only;" 2>/dev/null | tr -d '[:space:]')" || ro=""
  case "$ro" in 0|1) ;; *) ha_alert_real crit "promote: cannot read read_only, not promoting"; exit 1 ;; esac
  # Each sub-step is decided on its own so a rerun after a crash converges.
  repl=0
  grep -q '^ *Slave_IO_Running:' <<<"$st" && repl=1

  # 2. Record the takeover, only when this run is the one breaking replication.
  if [ "$repl" = 1 ]; then
    act ha_sql_nolog "INSERT INTO golden_ha.takeovers (gtid_slave_pos, gtid_binlog_pos, reason) VALUES (@@gtid_slave_pos, @@gtid_binlog_pos, '$REASON');" \
      || ha_log "WARN: takeover record failed"
    # 3a. Break replication first (single writer: read_only stays ON until it is gone).
    for sql in "STOP SLAVE;" "RESET SLAVE ALL;"; do
      act ha_sql_nolog "$sql" || { ha_alert_real crit "promote failed at '$sql': VPS NOT promoted"; exit 1; }
    done
  else
    ha_log "replication already removed, skipping takeover record and STOP/RESET SLAVE"
  fi
  # 3b. Always open the database; a failure leaves the marker alone.
  act ha_sql_nolog "SET GLOBAL read_only=OFF;" || { ha_alert_real crit "promote failed at 'SET GLOBAL read_only=OFF': VPS NOT promoted"; exit 1; }

  # 4. Marker.
  [ "$DRY" = 1 ] || ha_role_set primary

  # 5. RADIUS direct mode, replay paused-state released into the local sql_<tenant>.
  for cmd in "set module status golden_buffered fail" "set module status ${PRIMARY_MOD} dead"; do
    act ha_radmin "$cmd" || ha_alert_real crit "radmin '$cmd' failed: RADIUS may still buffer"
  done

  # 6. Start the stack via the role guard (the only starter of guarded services).
  ha_unlock role-guard
  if [ "$DRY" = 1 ]; then ha_log "DRY: ${HA_GUARD_CMD:-$HA_HERE/role-guard.sh} --dry-run"
  else "${HA_GUARD_CMD:-$HA_HERE/role-guard.sh}" || ha_log "WARN: role guard failed; the next run retries"; fi
else
  ha_unlock role-guard
  ha_log "marker already primary: only checking the MikroTik"
fi

# 7. MikroTik: one attempt now, retries after the alert.
mt_ok=0
mt_update && mt_ok=1

# 8. Alert, before any retry wait so staff are told immediately.
ha_alert_real crit "Golden is now running on the VPS: use https://golden.nepalairlink.com"

if [ "$mt_ok" = 0 ]; then
  attempt=1
  while [ "$attempt" -lt "${HA_RETRY_MAX:-20}" ]; do
    sleep "${HA_RETRY_SLEEP:-30}"
    attempt=$((attempt+1))
    ha_log "MikroTik update retry $attempt"
    if mt_update; then mt_ok=1; break; fi
  done
  [ "$mt_ok" = 1 ] || ha_alert_real crit "promote: MikroTik still not updated after $attempt attempts: move radius/DNS by hand"
fi
exit 0
