#!/usr/bin/env bash
# Run on the CURRENT (live) Golden server. Read-only: only `docker exec` (dump, tar)
# and `docker cp` out of containers; nothing is changed or restarted.
#
# Writes OUT_DIR/golden-state-<timestamp>/ with:
#   airlink_golden.sql.gz   consistent dump of the Golden database
#   <RADIUS_CLIENTS_CONF_NAME>  the NAS/router list (lives in the RADIUS volume, not the DB)
#   freeradius-etc.tar.gz   the effective /etc/freeradius, to diff against the Local server
#   MANIFEST.txt            sha256 of each file
# Deliberately NOT included: .env and the .ovpn (you carry those yourself).
# The bundle holds customer data and NAS secrets: keep it private.
#
#   Usage: export-golden-state.sh [OUT_DIR]     (default ./golden-export)
set -euo pipefail

OUT_DIR="${1:-./golden-export}"
DB_CONTAINER="${DB_CONTAINER:-airlink-mariadb-golden}"
RADIUS_CONTAINER="${RADIUS_CONTAINER:-airlink-prod-freeradius}"
CLIENTS_NAME="${RADIUS_CLIENTS_CONF_NAME:-$(basename "${RADIUS_CLIENTS_PATH:-}")}"
[ -n "$CLIENTS_NAME" ] && [ "$CLIENTS_NAME" != . ] || { echo "export-golden-state: set RADIUS_CLIENTS_CONF_NAME (e.g. clients-golden.conf on the Golden server)" >&2; exit 1; }
RADIUS_CLIENTS_PATH="${RADIUS_CLIENTS_PATH:-/var/lib/airlink-radius/$CLIENTS_NAME}"

log() { echo "[$(date '+%F %T')] $*" >&2; }
umask 077

bundle="$OUT_DIR/golden-state-$(date +%Y%m%d_%H%M%S)"
mkdir -p "$bundle"; chmod 700 "$bundle"
trap 'rc=$?; [ $rc -ne 0 ] && { log "FAILED: removing partial bundle $bundle"; rm -rf "$bundle"; }; exit $rc' EXIT

log "dumping airlink_golden from $DB_CONTAINER"
docker exec "$DB_CONTAINER" sh -c \
  'exec mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction \
     --routines --triggers --events --databases airlink_golden' \
  | gzip -9 > "$bundle/airlink_golden.sql.gz"
gzip -t "$bundle/airlink_golden.sql.gz"
[ "$(stat -c %s "$bundle/airlink_golden.sql.gz")" -gt 1024 ] || { log "dump suspiciously small"; exit 1; }

log "copying NAS clients from $RADIUS_CONTAINER"
docker cp "$RADIUS_CONTAINER:$RADIUS_CLIENTS_PATH" "$bundle/$CLIENTS_NAME"

log "archiving effective FreeRADIUS config"
docker exec "$RADIUS_CONTAINER" tar czf - -C /etc freeradius > "$bundle/freeradius-etc.tar.gz"

(cd "$bundle" && sha256sum airlink_golden.sql.gz "$CLIENTS_NAME" freeradius-etc.tar.gz > MANIFEST.txt)
trap - EXIT
log "bundle ready: $bundle"

cat >&2 <<MSG

Next, copy it to the Local server:
  scp -r $bundle root@<LOCAL_IP>:/root/export/

Then, on the Local server, from the cloned repo:
  sudo deploy/install.sh --secrets /root/golden-secrets.env \\
    --db-dump /root/export/$(basename "$bundle")/airlink_golden.sql.gz \\
    --radius-clients /root/export/$(basename "$bundle")/$CLIENTS_NAME \\
    --vpn-file /root/olt.ovpn
MSG
