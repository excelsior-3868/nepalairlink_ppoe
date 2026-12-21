#!/usr/bin/env bash
# Nightly backup of the Golden database -> local dir + Google Drive (rclone).
# Cron: 0 23 * * *  (server time Asia/Kathmandu). Keeps RETENTION_DAYS days.
# Drive upload needs an rclone remote (default name "gdrive"); override with
# RCLONE_REMOTE / DRIVE_DIR. Exit 2 = local backup OK but Drive upload failed.
set -euo pipefail

CONTAINER="${CONTAINER:-airlink-mariadb-golden}"
DATABASES="${DATABASES:-airlink_golden}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/airlink-golden}"
RETENTION_DAYS="${RETENTION_DAYS:-7}"
# Set but empty (RCLONE_REMOTE="") = local copy only: no upload, exit 0 (the Local server).
RCLONE_REMOTE="${RCLONE_REMOTE-gdrive}"
# Deliberately NOT the live server's airlink-backups/golden, and host-tagged file names:
# a copy must never overwrite or be mistaken for the live server's nightly backups.
DRIVE_DIR="${DRIVE_DIR:-airlink-backups/golden-local}"
HOST_TAG="$(hostname -s)"

log() { echo "[$(date '+%F %T')] $*"; }

mkdir -p "$BACKUP_DIR"
umask 077
stamp="$(date +%F_%H%M)"
file="$BACKUP_DIR/airlink_golden_${HOST_TAG}_${stamp}.sql.gz"
tmp="$file.partial"
trap 'rm -f "$tmp"' EXIT

log "dumping $DATABASES from $CONTAINER"
# Root password is read from the container's own env, so it is never stored here.
# --single-transaction: consistent InnoDB snapshot without locking the live app.
docker exec "$CONTAINER" sh -c \
  'exec mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction \
     --routines --triggers --events --databases '"$DATABASES" \
  | gzip -9 > "$tmp"

# Reject an empty/truncated dump before it can rotate out a good one.
gzip -t "$tmp"
[ "$(stat -c %s "$tmp")" -gt 1024 ] || { log "dump suspiciously small"; exit 1; }
mv "$tmp" "$file"
log "wrote $file ($(du -h "$file" | cut -f1))"

find "$BACKUP_DIR" -name "airlink_golden_*.sql.gz" -mtime +"$((RETENTION_DAYS - 1))" -delete

if [ -z "$RCLONE_REMOTE" ]; then log "RCLONE_REMOTE empty: local backup only; done"; exit 0; fi
if ! command -v rclone >/dev/null; then log "ERROR: rclone not installed; local backup only"; exit 2; fi
remotes="$(rclone listremotes || true)"   # no pipe into grep -q: SIGPIPE + pipefail
if ! grep -qx "${RCLONE_REMOTE}:" <<<"$remotes"; then
  log "ERROR: rclone remote '${RCLONE_REMOTE}' not configured; local backup only"; exit 2
fi
rclone copy "$file" "${RCLONE_REMOTE}:${DRIVE_DIR}" --retries 3
rclone delete "${RCLONE_REMOTE}:${DRIVE_DIR}" --min-age "${RETENTION_DAYS}d" --include "airlink_golden_${HOST_TAG}_*.sql.gz"
log "uploaded to ${RCLONE_REMOTE}:${DRIVE_DIR}; done"
