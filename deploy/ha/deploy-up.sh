#!/usr/bin/env bash
# Start the Golden stack after a deploy without bypassing the role guard. Run as root, from the installed
# copy (/opt/golden-ha/deploy/ha/deploy-up.sh), AFTER the new images are pulled (Local) or built (VPS).
#   deploy-up.sh [--jobs] [--expect-dir DIR] [--dry-run]
# Used on Local after `IMAGE_VERSION` is changed in .env (runbook 1.12), by deploy/ci/deploy.sh, and by the VPS deploy.
#   1. allinone-mariadb up alone (--no-deps --no-build) and wait until healthy (DEPLOY_DB_WAIT s, 300):
#      the HA MariaDB config boots read_only=ON, only the role guard opens it.
#   2. role marker primary: role-guard.sh once (read_only=OFF, guarded services up from the new images),
#      then, only when SELECT @@read_only = 0 (else exit 1), `up -d --no-build --remove-orphans` for the
#      rest (with --profile jobs when --jobs).
#      any other role: nothing else is started; role-guard.sh runs once only when golden-role-guard.timer
#      is enabled (the HA is live on this node), so a not-yet-cut-over node is never touched by the guard.
#   frozen (HA_DIR/frozen, freeze-vps.sh) primary: the guard still runs (it honours the flag: read_only OFF,
#      only app and web) and read_only must be 0, but the full `up -d` is skipped: exit 4.
#   The flag is checked, and the full `up -d` run, under lock "role-guard" (freeze-vps.sh holds it for a
#   whole freeze), so a freeze can never start between the check and the start. Wait HA_DEPLOY_LOCK_WAIT
#   (120 s), else exit 1.
# Exit: 0 stack started (primary); 3 no HA config/role marker here (pre-HA: the caller starts the stack as
# before); 4 not primary or frozen (database only, the caller must not wait for the app); 1 error.
set -uo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
HA_SCRIPT=deploy-up.sh
# shellcheck disable=SC1091
. "$HA_HERE/lib/ha.sh"

JOBS=0 DRY=0 EXPECT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --jobs) JOBS=1 ;;
    --dry-run) DRY=1 ;;
    --expect-dir) EXPECT="${2:-}"; shift ;;
    *) echo "usage: deploy-up.sh [--jobs] [--expect-dir DIR] [--dry-run]" >&2; exit 1 ;;
  esac
  shift
done

ENVF="${HA_ENV:-/etc/golden-ha/ha.env}"
if [ ! -e "$ENVF" ]; then echo "deploy-up: no $ENVF: not an HA node, start the stack as before"; exit 3; fi
ha_load_env "$ENVF" || exit 1
if [ ! -f "$HA_DIR/role" ]; then echo "deploy-up: no role marker in $HA_DIR: start the stack as before"; exit 3; fi
if [ -n "$EXPECT" ] && [ "$(readlink -f "$EXPECT")" != "$(readlink -f "$COMPOSE_DIR")" ]; then
  echo "deploy-up: refusing: deploy directory $EXPECT is not COMPOSE_DIR $COMPOSE_DIR of $ENVF" >&2; exit 1
fi
role="$(ha_role_get)"

act() { if [ "$DRY" = 1 ]; then echo "+ $*"; else "$@"; fi; }
GUARD="${HA_GUARD_CMD:-$HA_HERE/role-guard.sh}"

act ha_compose up -d --no-deps --no-build allinone-mariadb || { ha_log "deploy-up: allinone-mariadb did not start"; exit 1; }
if [ "$DRY" != 1 ]; then
  end=$((SECONDS + ${DEPLOY_DB_WAIT:-300}))
  until [ "$(docker inspect -f '{{.State.Health.Status}}' "$DB_CONTAINER" 2>/dev/null)" = healthy ]; do
    [ "$SECONDS" -lt "$end" ] || { ha_log "deploy-up: $DB_CONTAINER not healthy after ${DEPLOY_DB_WAIT:-300}s"; exit 1; }
    sleep "${DEPLOY_POLL:-2}"
  done
fi

if [ "$role" = primary ]; then
  ha_log "deploy-up: role primary: role guard, then the rest of the stack"
  # The guard takes lock role-guard itself: not held here while it runs.
  act "$GUARD" || ha_log "WARN: deploy-up: role guard run failed"
  # The guard skips its run when its lock is busy, so it may not have opened the database: never start
  # the app on a read-only primary.
  if [ "$DRY" = 1 ]; then
    echo "+ check ha_sql 'SELECT @@read_only' = 0"
  else
    ro="$(ha_sql "SELECT @@read_only;" 2>/dev/null | head -n1 | tr -d '[:space:]')" || ro=""
    if [ "$ro" != 0 ]; then
      ha_log "deploy-up: the database is not writable (read_only='${ro:-unreadable}') after the role guard run: rest of the stack not started; run role-guard.sh, check SELECT @@read_only = 0, then rerun deploy-up.sh"
      exit 1
    fi
  fi
  # From here to the full start under lock role-guard: no freeze (and no guard run) in between.
  if [ "$DRY" = 1 ]; then
    echo "+ lock role-guard (wait ${HA_DEPLOY_LOCK_WAIT:-120}s); exit 4 if $HA_DIR/frozen"
  else
    ha_lock_wait role-guard "${HA_DEPLOY_LOCK_WAIT:-120}" \
      || { ha_log "deploy-up: lock role-guard busy for ${HA_DEPLOY_LOCK_WAIT:-120}s (a freeze or switch running?): rest of the stack not started"; exit 1; }
  fi
  if [ -e "$HA_DIR/frozen" ]; then
    ha_log "deploy-up: frozen: database open, app and web left to the guard; nothing else started (unfreeze first)"
    exit 4
  fi
  profile=(); [ "$JOBS" = 1 ] && profile=(--profile jobs)
  act ha_compose "${profile[@]}" up -d --no-build --remove-orphans || { ha_log "deploy-up: compose up failed"; exit 1; }
  exit 0
fi

ha_log "deploy-up: role '$role' (not primary): only allinone-mariadb started"
if systemctl is-enabled --quiet golden-role-guard.timer 2>/dev/null; then
  act "$GUARD" || ha_log "WARN: deploy-up: role guard run failed (its timer retries)"
else
  ha_log "deploy-up: golden-role-guard.timer not enabled: role guard not run"
fi
exit 4
