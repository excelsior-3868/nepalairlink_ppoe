# Scheduled jobs: nightly DB backup (always) and the OLT/CPE sync scripts (jobs only).

install_cron() {
  local d="${CRON_DIR:-/etc/cron.d}" off="#"
  [ "$ENABLE_JOBS" = 1 ] && off=""

  write_file "$d/airlink-golden" 644 <<CRON
# Managed by deploy/install.sh — Golden. Server time zone: Asia/Kathmandu.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CRON_TZ=Asia/Kathmandu
${RCLONE_REMOTE:+RCLONE_REMOTE=$RCLONE_REMOTE}

# Nightly database backup: local copy + Google Drive (rclone), 7-day retention.
0 23 * * * root $INSTALL_DIR/deploy/backup-golden-db.sh >> /var/log/golden_db_backup.log 2>&1

# These act on live OLTs through the NMS VPN and write to the database: they run
# only after install.sh --enable-jobs (the cutover), never on a validation copy.
${off}*/5 * * * * root /usr/bin/python3 $INSTALL_DIR/correlate_cpe_serials.py >> /var/log/cpe_correlate.log 2>&1
${off}0 * * * * root /usr/bin/python3 $INSTALL_DIR/scripts/sync_ont_optical.py >> /var/log/ont_optical_sync.log 2>&1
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
