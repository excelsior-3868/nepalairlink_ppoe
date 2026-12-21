#!/usr/bin/env bash
# FreeRADIUS detail files: one file per day per NAS (<radacct>/<NAS IP>/detail-YYYYMMDD), so
# logrotate is the wrong tool (it would re-rotate its own .1/.gz outputs). Instead: gzip files
# older than 1 day, delete files older than RETENTION_DAYS (default 30).
# Only directories whose name starts with a digit (NAS IPs) are touched: never golden-buffer/
# (the replay listener's spool) or anything else.
# Env: RADACCT_DIR (default /var/log/freeradius/radacct, i.e. the radius_logs volume path on the host),
#      RETENTION_DAYS (default 30).
# Cron (installed by Task 14):  30 4 * * * root /opt/golden/deploy/ha/radacct-retention.sh >> /var/log/radacct-retention.log 2>&1
set -euo pipefail
DIR="${RADACCT_DIR:-/var/log/freeradius/radacct}"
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
