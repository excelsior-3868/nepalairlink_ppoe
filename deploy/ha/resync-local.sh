#!/usr/bin/env bash
# Local comes back after a VPS takeover: save the orphaned writes, then re-seed Local from the VPS.
# Started by the role guard (marker fenced, MikroTik lists the VPS first, VPS DB answers on
# 172.21.0.1:3308) as the transient unit golden-ha-resync. Local only.
# Usage: resync-local.sh [--dry-run]
#   1. Orphans: Local writes after the VPS's last replicated position (golden_ha.takeovers on the VPS,
#      domain-0 entry 0-S-N) up to the local @@gtid_binlog_pos (0-S-M), S = 10 or 20 (gtid_strict_mode
#      keeps domain-0 sequence numbers monotonic whatever the server). If M > N they are extracted
#      with mariadb-binlog into ${BACKUP_DIR}/orphaned-<YYYYmmdd-HHMM>.sql (mode 600) and stored in the
#      VPS golden_ha.orphans; nothing is seeded unless that row is confirmed (sha256) on the VPS.
#   2. role resyncing; repl-seed.sh --from-peer; the role ends at standby.
# Failures alert crit (deduped) and stop: before step 2 the role stays fenced, after it resyncing.
# Started with the marker already resyncing (a retry, relaunched by the guard), step 1 is skipped.
# Env: HA_ENV, BACKUP_DIR (/data/backups/golden), HA_SEED_CMD (tests), HA_ORPHAN_TIMEOUT (120 s).
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=resync-local.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"

DRY=0
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    *) echo "usage: resync-local.sh [--dry-run]" >&2; exit 2 ;;
  esac
done

ha_load_env "${HA_ENV:-/etc/golden-ha/ha.env}" || exit 1
if [ "$HA_SITE" != local ]; then ha_log "refusing to resync: HA_SITE=$HA_SITE (Local only)"; exit 1; fi
ha_lock resync || { ha_log "another resync is running; nothing to do"; exit 0; }

role="$(ha_role_get)"
case "$role" in
  fenced|resyncing) ;;   # resyncing: a previous run saved the orphans, then the seed failed or crashed
  *) ha_log "refusing to resync: role is '$role' (needs fenced)"; exit 1 ;;
esac

BACKUP_DIR="${BACKUP_DIR:-/data/backups/golden}"
SEED_CMD="${HA_SEED_CMD:-$HA_HERE/repl-seed.sh}"
ALERT_STATE="$HA_DIR/resync.alert"
SAVED_STATE="$HA_DIR/resync.orphans"

alert_real() { # under --dry-run nothing is written or posted
  if [ "$DRY" = 1 ]; then ha_log "DRY: alert $*"; else ha_alert "$@"; fi
}
# fail <msg>: crit alert (once per distinct failure), role untouched, exit 1.
fail() {
  local msg="resync: $*"
  if [ "$DRY" = 1 ]; then ha_log "DRY: alert crit $msg"
  elif [ "$(cat "$ALERT_STATE" 2>/dev/null)" != "$msg" ]; then
    ha_alert crit "$msg"; echo "$msg" > "$ALERT_STATE"
  else ha_log "still failing (alert already sent): $msg"; fi
  exit 1
}
# domain0_gtid <gtid-list>: the domain-0 entry verbatim, from server 10 (Local) or 20 (VPS).
# Empty list -> empty output. Anything else -> exit 1.
domain0_gtid() {
  local list="${1//[[:space:]]/}" e found=""
  [ -n "$list" ] || return 0
  IFS=, read -r -a _ents <<<"$list"
  for e in "${_ents[@]}"; do
    [[ "$e" =~ ^[0-9]+-[0-9]+-[0-9]+$ ]] || return 1
    case "$e" in 0-*) [ -z "$found" ] || return 1; found="$e" ;; esac
  done
  [[ "$found" =~ ^0-(10|20)-[0-9]+$ ]] || return 1
  echo "$found"
}

if [ "$role" = resyncing ]; then
  # The orphans were confirmed on the VPS before this marker was ever set, and repl-seed may already
  # have reset the local binlogs (or replicated VPS events into them): never rescue again, only re-seed.
  ha_log "marker resyncing: orphans already saved, re-seeding only"
else
  # --- 1. Positions -----------------------------------------------------------------------------
  tk="$(ha_peer_sql "SELECT gtid_slave_pos FROM golden_ha.takeovers ORDER BY id DESC LIMIT 1;" 2>/dev/null)" \
    || fail "cannot read the takeover position from the VPS; Local stays fenced"
  tk="$(printf '%s' "$tk" | head -n1)"
  [ -n "${tk//[[:space:]]/}" ] && [ "$tk" != NULL ] || fail "no takeover position recorded on the VPS; Local stays fenced"
  START="$(domain0_gtid "$tk")" && [ -n "$START" ] \
    || fail "takeover position '$tk' has no domain-0 GTID from server 10 or 20; Local stays fenced"

  lp="$(ha_sql "SELECT @@gtid_binlog_pos;" 2>/dev/null)" || fail "cannot read the local gtid_binlog_pos; Local stays fenced"
  lp="$(printf '%s' "$lp" | head -n1)"
  STOP="$(domain0_gtid "$lp")" || fail "local gtid_binlog_pos '$lp' has no valid domain-0 GTID from server 10 or 20; Local stays fenced"
  N="${START##*-}"; M="${STOP##*-}"; M="${M:-0}"
  ha_log "takeover position $START, local binlog position ${STOP:-(empty)}"

  # --- 2. Orphans -------------------------------------------------------------------------------
  if [ "$M" -gt "$N" ]; then
    range="$START $STOP"
    saved=0 name=""
    if [ -f "$SAVED_STATE" ] && [ "$(cut -d' ' -f1,2 "$SAVED_STATE")" = "$range" ]; then
      read -r _ _ sname ssha salerted < "$SAVED_STATE"
      [[ "$sname" =~ ^orphaned-[0-9]{8}-[0-9]{4}\.sql$ && "$ssha" =~ ^[0-9a-f]{64}$ ]] || { sname=x; ssha=x; }
      cnt="$(ha_peer_sql "SELECT COUNT(*) FROM golden_ha.orphans WHERE name='$sname' AND SHA2(content,256)='$ssha';" 2>/dev/null | head -n1)" || cnt=""
      if [ "$cnt" = 1 ]; then
        saved=1; ha_log "orphans $START..$STOP already saved on the VPS as $sname"
        if [ "${salerted:-}" != alerted ] && [ "$DRY" = 0 ]; then   # the saving run never got its confirmation
          ha_alert crit "orphaned writes saved: $sname"; echo "$range $sname $ssha alerted" > "$SAVED_STATE"
        fi
      elif [ "$sname" != x ]; then name="$sname"; fi   # retry: same range, same name (no duplicate row)
    fi

    if [ "$saved" = 0 ]; then
      name="${name:-orphaned-$(date +%Y%m%d-%H%M).sql}"
      file="$BACKUP_DIR/$name"
      BINLOG_ARGS="--database=airlink_golden --start-position=$START --stop-position=$STOP --verbose"
      if [ "$DRY" = 1 ]; then
        echo "+ SQL (local, root): SELECT @@log_bin_basename; SHOW BINARY LOGS;"
        echo "+ docker exec $DB_CONTAINER mariadb-binlog $BINLOG_ARGS <binlog files> > $file (mode 600)"
        echo "+ check GTID 0-{10,20}-$((N+1)) and GTID $STOP are in the output"
        echo "+ VPS (ha_admin, sql_log_bin=0): INSERT IGNORE INTO golden_ha.orphans (name, content) VALUES ('$name', <file>); verify SHA2(content,256)"
        alert_real crit "orphaned writes saved: $name"
      else
        bl="$(ha_sql "SELECT @@log_bin_basename; SHOW BINARY LOGS;" 2>/dev/null)" || fail "cannot list the local binlogs; Local stays fenced"
        bdir="$(dirname "$(printf '%s\n' "$bl" | head -n1)")"
        files=()
        while IFS=$'\t' read -r f _; do
          [[ "$f" =~ ^[A-Za-z0-9._-]+$ ]] && files+=("$bdir/$f")
        done < <(printf '%s\n' "$bl" | tail -n +2)
        [ "${#files[@]}" -gt 0 ] || fail "no local binlogs listed; Local stays fenced"

        mkdir -p "$BACKUP_DIR" || fail "cannot create $BACKUP_DIR; Local stays fenced"
        body="$(umask 077; mktemp "$BACKUP_DIR/.orphaned-body.XXXXXX")" || fail "cannot write in $BACKUP_DIR; Local stays fenced"
        trap 'rm -f "$body"' EXIT
        # shellcheck disable=SC2086
        docker exec "$DB_CONTAINER" mariadb-binlog $BINLOG_ARGS "${files[@]}" > "$body" 2>>"$HA_DIR/ha-history.log" \
          || { rm -f "$body"; fail "mariadb-binlog failed for $START..$STOP; Local stays fenced"; }
        # Completeness: the first and the last orphan transaction must both be in the output (a purged
        # binlog would silently start later). GTID headers survive the --database filter.
        for g in "0-(10|20)-$((N+1))" "$STOP"; do
          grep -qE "GTID $g( |$)" "$body" || { rm -f "$body"; fail "orphan extraction incomplete: GTID $g not found; Local stays fenced"; }
        done
        sha="$(sha256sum < "$body" | cut -d' ' -f1)"
        ( umask 077
          { echo "-- Golden HA orphaned writes: Local transactions the VPS never received before the takeover."
            echo "-- GTID range: after $START up to and including $STOP (mariadb-binlog, database airlink_golden)"
            echo "-- body sha256 $sha (everything below the 'end of header' line)"
            echo "-- Review before replaying anything: the VPS has taken writes of its own since."
            echo "-- end of header"
            cat "$body"
          } > "$file" ) || { rm -f "$file" "$body"; fail "cannot write $file; Local stays fenced"; }
        rm -f "$body"; trap - EXIT
        chmod 600 "$file"
        fsha="$(sha256sum < "$file" | cut -d' ' -f1)"
        # Recorded before the insert: if the insert commits but the client times out, the next run finds
        # the row (name + sha) and carries on. INSERT IGNORE: an existing row of that name is kept and the
        # sha check decides (same content = already saved, different = stop).
        echo "$range $name $fsha" > "$SAVED_STATE"
        ok="$(HA_PEER_TIMEOUT="${HA_ORPHAN_TIMEOUT:-120}" ha_peer_sql_nolog "INSERT IGNORE INTO golden_ha.orphans (name, content) VALUES ('$name', CONVERT(FROM_BASE64('$(base64 -w0 < "$file")') USING utf8mb4)); SELECT SHA2(content,256)='$fsha' FROM golden_ha.orphans WHERE name='$name';" 2>>"$HA_DIR/ha-history.log" | tail -n1)" \
          || fail "could not store $name on the VPS (local binlogs still hold the writes); Local stays fenced"
        [ "$ok" = 1 ] || fail "VPS copy of $name does not match (sha256); Local stays fenced"
        echo "$range $name $fsha alerted" > "$SAVED_STATE"
        ha_alert crit "orphaned writes saved: $name"
      fi
    fi
  else
    ha_log "no orphaned writes (local ${STOP:-empty} <= takeover $START by sequence number)"
  fi
fi

# --- 3. Re-seed from the VPS ------------------------------------------------------------------
if [ "$DRY" = 1 ]; then
  echo "+ ha_role_set resyncing"
  echo "+ $SEED_CMD --from-peer   (VPS via 172.21.0.1:3308; role ends at standby)"
  exit 0
fi
ha_role_set resyncing || fail "cannot set role resyncing"
ha_log "re-seeding Local from the VPS"
"$SEED_CMD" --from-peer || fail "repl-seed failed; Local left resyncing (run resync-local.sh again once the cause is fixed)"
role="$(ha_role_get)"
[ "$role" = standby ] || fail "repl-seed finished but the role is '$role', not standby"
rm -f "$ALERT_STATE" "$SAVED_STATE"
ha_log "resync done; Local is standby"
exit 0
