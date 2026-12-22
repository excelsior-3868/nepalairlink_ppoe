#!/usr/bin/env bash
# FreeRADIUS detail files: one file per day per NAS (<radacct>/<NAS IP>/detail-YYYYMMDD), so
# logrotate is the wrong tool (it would re-rotate its own .1/.gz outputs). Instead: gzip files
# older than 1 day, delete files older than RETENTION_DAYS (default 30).
# Only directories whose name starts with a digit (NAS IPs) are touched: never golden-buffer/
# (the replay listener's spool) or anything else.
# LOCAL SERVER ONLY. On the VPS the radacct tree belongs to the shared airlink-prod-freeradius (other
# tenants): this script refuses to run there (HA_SITE=vps in $HA_ENV).
# Env: RADACCT_DIR (default: <mountpoint of volume RADACCT_VOLUME>/radacct; the volume is the Local
#      stack's radius_logs, mounted at /var/log/freeradius in airlink-golden-freeradius),
#      RADACCT_VOLUME (default airlink3-golden-local_radius_logs), RETENTION_DAYS (default 30),
#      HA_ENV (default /etc/golden-ha/ha.env).
# Cron (Local only, written by install-ha.sh --site local --enable):
#   30 4 * * * root /opt/golden-ha/deploy/ha/radacct-retention.sh >> /var/log/radacct-retention.log 2>&1
set -euo pipefail
ENVF="${HA_ENV:-/etc/golden-ha/ha.env}"
if [ -r "$ENVF" ] && grep -q '^HA_SITE=vps' "$ENVF"; then
  echo "radacct-retention: HA_SITE=vps in $ENVF: refusing (the VPS radacct volume is shared with other tenants)" >&2
  exit 1
fi
DIR="${RADACCT_DIR:-}"
if [ -z "$DIR" ]; then
  VOL="${RADACCT_VOLUME:-airlink3-golden-local_radius_logs}"
  mp="$(docker volume inspect -f '{{.Mountpoint}}' "$VOL" 2>/dev/null || true)"
  [ -n "$mp" ] || { echo "radacct-retention: volume $VOL not found; nothing to do"; exit 0; }
  DIR="$mp/radacct"
fi
KEEP="${RETENTION_DAYS:-30}"
[ -d "$DIR" ] || { echo "radacct dir $DIR missing; nothing to do"; exit 0; }

zipped=0 deleted=0
for d in "$DIR"/[0-9]*/; do
  [ -d "$d" ] || continue
  while IFS= read -r -d '' f; do rm -f -- "$f"; deleted=$((deleted+1)); done \
    < <(find "$d" -maxdepth 1 -type f -name 'detail-*' -mtime +"$((KEEP - 1))" -print0)
  while IFS= read -r -d '' f; do gzip -f -- "$f" && zipped=$((zipped+1)); done \
    < <(find "$d" -maxdepth 1 -type f -name 'detail-*' ! -name '*.gz' -mtime +0 -print0)
done
echo "$(date '+%F %T') radacct-retention: gzipped $zipped, deleted $deleted (dir $DIR, keep ${KEEP}d)"
