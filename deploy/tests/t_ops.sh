_load_ops() {
  source "$REPO_ROOT/deploy/lib/common.sh"; source "$REPO_ROOT/deploy/lib/firewall.sh"; source "$REPO_ROOT/deploy/lib/cron.sh"
  INSTALL_DIR="/opt/airlink"; DRY_RUN=1; ENABLE_JOBS=0; RCLONE_CONF=""
}
_line_no() { grep -n -F -- "$2" <<<"$1" | head -1 | cut -d: -f1; }

test_firewall_order_ssh_before_enable() {
  _load_ops; out="$(setup_firewall)"
  a="$(_line_no "$out" 'ufw limit 22/tcp')"; b="$(_line_no "$out" 'ufw --force enable')"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}
test_firewall_rules_exact() {
  _load_ops; out="$(setup_firewall)"
  for r in 'ufw limit 22/tcp' 'ufw allow 80/tcp' 'ufw allow 443/tcp' 'ufw allow 1812/udp' 'ufw allow 1813/udp' \
           'ufw default deny incoming' 'ufw default allow outgoing'; do assert_contains "$out" "$r"; done
  assert_contains "$out" "fail2ban"
}
test_firewall_no_3306() { _load_ops; out="$(setup_firewall)"; assert_not_contains "$out" 3306; assert_not_contains "$out" 3310; }

test_cron_entries_exact_with_jobs() {
  _load_ops; ENABLE_JOBS=1; export CRON_DIR="$TMP"; DRY_RUN=0; install_cron
  c="$(cat "$TMP/airlink-golden")"
  assert_contains "$c" "CRON_TZ=Asia/Kathmandu"
  assert_contains "$c" "0 23 * * * root /opt/airlink/deploy/backup-golden-db.sh >> /var/log/golden_db_backup.log 2>&1"
  assert_contains "$c" "*/5 * * * * root /usr/bin/python3 /opt/airlink/correlate_cpe_serials.py >> /var/log/cpe_correlate.log 2>&1"
  assert_contains "$c" "0 * * * * root /usr/bin/python3 /opt/airlink/scripts/sync_ont_optical.py >> /var/log/ont_optical_sync.log 2>&1"
  assert_eq "$(grep -c '^[^#].*python3' "$TMP/airlink-golden")" 2
}
test_cron_jobs_commented_without_enable_jobs() {
  _load_ops; export CRON_DIR="$TMP"; DRY_RUN=0; install_cron
  c="$(cat "$TMP/airlink-golden")"
  assert_contains "$c" "0 23 * * * root /opt/airlink/deploy/backup-golden-db.sh"
  assert_eq "$(grep -c '^[^#].*python3' "$TMP/airlink-golden")" 0
  assert_contains "$c" "#*/5 * * * * root /usr/bin/python3"
}
test_cron_file_mode() {
  _load_ops; export CRON_DIR="$TMP"; DRY_RUN=0; install_cron; assert_eq "$(stat -c %a "$TMP/airlink-golden")" 644
}
test_cron_installs_rclone_conf() {
  _load_ops; export CRON_DIR="$TMP" RCLONE_CONF_DEST="$TMP/rc/rclone.conf"; DRY_RUN=0
  echo "[gdrive]" > "$TMP/in.conf"; RCLONE_CONF="$TMP/in.conf"; install_cron
  assert_eq "$(stat -c %a "$TMP/rc/rclone.conf")" 600; assert_eq "$(cat "$TMP/rc/rclone.conf")" "[gdrive]"
}
test_cron_dry_run_writes_nothing() {
  _load_ops; export CRON_DIR="$TMP"; DRY_RUN=1; out="$(install_cron)"
  assert_contains "$out" "+ write"; [ ! -e "$TMP/airlink-golden" ]
}

_backup_env() {
  mkdir -p "$TMP/bin"; export BACKUP_DIR="$TMP/bk" PATH="$TMP/bin:$PATH"
  printf '#!/bin/sh\n%s\n' "$1" > "$TMP/bin/docker"; chmod +x "$TMP/bin/docker"
}
test_backup_script_rejects_tiny_dump() {
  _backup_env 'exit 0'
  ! bash "$REPO_ROOT/deploy/backup-golden-db.sh"
  [ -z "$(ls "$TMP/bk"/*.sql.gz 2>/dev/null)" ]; [ -z "$(ls "$TMP/bk"/*.partial 2>/dev/null)" ]
}
test_backup_script_writes_and_keeps_local_when_rclone_missing() {
  _backup_env 'head -c 4000 /dev/urandom | base64'
  printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/rclone"; chmod +x "$TMP/bin/rclone"
  rc=0; bash "$REPO_ROOT/deploy/backup-golden-db.sh" || rc=$?
  assert_eq "$rc" 2
  [ -n "$(ls "$TMP/bk"/airlink_golden_*.sql.gz)" ]
}
test_backup_script_uploads_with_rclone() {
  _backup_env 'head -c 4000 /dev/urandom | base64'
  printf '#!/bin/sh\necho "$@" >> "$TMP/rclone.log"\n[ "$1" = listremotes ] && echo "gdrive:"\nexit 0\n' > "$TMP/bin/rclone"; chmod +x "$TMP/bin/rclone"
  TMP="$TMP" bash "$REPO_ROOT/deploy/backup-golden-db.sh"
  assert_contains "$(cat "$TMP/rclone.log")" "copy"
}
test_backup_script_rotates_old_local_files() {
  _backup_env 'head -c 4000 /dev/urandom | base64'; mkdir -p "$TMP/bk"
  touch -d '30 days ago' "$TMP/bk/airlink_golden_old.sql.gz"
  printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/rclone"; chmod +x "$TMP/bin/rclone"
  bash "$REPO_ROOT/deploy/backup-golden-db.sh" || true
  [ ! -e "$TMP/bk/airlink_golden_old.sql.gz" ]
}
