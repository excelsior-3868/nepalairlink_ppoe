# Scheduled host jobs: the nightly DB backup. (The OLT/CPE sync scripts run in golden-jobs.)

install_cron() {
  local d="${CRON_DIR:-/etc/cron.d}"

  # The OLT/CPE sync jobs (correlate_cpe_serials.py, sync_ont_optical.py) are no longer run
  # from the host: they live in the golden-jobs container (compose profile `jobs`, started by
  # --enable-jobs), which shares the NMS network namespace. Only the backup stays on the host.
  write_file "$d/airlink-golden" 644 <<CRON
# Managed by deploy/install.sh — Golden. Server time zone: Asia/Kathmandu.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CRON_TZ=Asia/Kathmandu
RCLONE_REMOTE=${RCLONE_REMOTE:-}

# Nightly database backup: local copy only unless RCLONE_REMOTE is set (then also uploaded), 14-day retention.
0 23 * * * root BACKUP_DIR=/data/backups/golden RETENTION_DAYS=14 $INSTALL_DIR/deploy/backup-golden-db.sh >> /var/log/golden_db_backup.log 2>&1
CRON

  if [ -n "$RCLONE_CONF" ]; then
    [ -r "$RCLONE_CONF" ] || die "cannot read rclone config $RCLONE_CONF"
    local dest="${RCLONE_CONF_DEST:-/root/.config/rclone/rclone.conf}"
    run install -d -m 700 "$(dirname "$dest")"
    run install -m 600 "$RCLONE_CONF" "$dest"
  else
    log "note: no --rclone-conf: configure Drive with 'rclone config' (remote name gdrive) or backups stay local"
  fi
}
