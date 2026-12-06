# Restoring the Golden database from a mariadb-dump (.sql or .sql.gz).

DB_CONTAINER="airlink-mariadb-golden"

# validate_dump FILE -> 0 if FILE looks like a usable SQL dump, else 1 (with a reason on stderr).
validate_dump() {
  local f="$1" sample
  [ -f "$f" ] || { log "dump not found: $f"; return 1; }
  [ "$(stat -c %s "$f")" -gt 1024 ] || { log "dump is empty or too small (<1 KB): $f"; return 1; }
  case "$f" in
    *.gz)
      gzip -t "$f" 2>/dev/null || { log "dump is not a valid gzip (truncated?): $f"; return 1; }
      sample="$(gzip -dc "$f" 2>/dev/null | head -c 1048576 || true)" ;;
    *) sample="$(head -c 1048576 "$f" || true)" ;;
  esac
  grep -aqE 'CREATE TABLE|INSERT INTO' <<<"$sample" || { log "dump has no CREATE TABLE / INSERT INTO: not a SQL dump: $f"; return 1; }
}

# fetch_dump_from_drive -> prints the local path of the newest Golden dump on Drive.
fetch_dump_from_drive() {
  local remote="${RCLONE_REMOTE:-gdrive}" dir="${DRIVE_DIR:-airlink-backups/golden}" newest dest
  [ -n "$RCLONE_CONF" ] && export RCLONE_CONFIG="$RCLONE_CONF"
  newest="$(rclone lsf "${remote}:${dir}" --include 'airlink_golden_[0-9]*.sql.gz' | sort | tail -1)"
  [ -n "$newest" ] || die "no airlink_golden_*.sql.gz found at ${remote}:${dir}"
  dest="$(umask 077; mktemp -d)/$newest"
  rclone copyto "${remote}:${dir}/${newest}" "$dest" >&2 || die "download of $newest failed"
  echo "$dest"
}

_db_table_count() {
  docker exec "$DB_CONTAINER" sh -c \
    'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=\"airlink_golden\""' 2>/dev/null
}

restore_db() {
  if [ -z "$DB_DUMP" ] && [ "$DB_FROM_DRIVE" != 1 ]; then
    log "no dump given (--db-dump / --db-from-drive): skipping restore, database left as is"; return 0
  fi
  if [ "$DRY_RUN" = 1 ]; then
    echo "+ validate dump ${DB_DUMP:-<newest from Drive>}"
    echo "+ restore into $DB_CONTAINER (only if airlink_golden has no tables, or --force-restore)"
    return 0
  fi
  [ -n "$DB_DUMP" ] || DB_DUMP="$(fetch_dump_from_drive)"
  validate_dump "$DB_DUMP" || die "refusing to restore: $DB_DUMP failed validation; database untouched"

  local marker="$INSTALL_DIR/.restore-in-progress"
  if [ -e "$marker" ] && [ "$FORCE_RESTORE" != 1 ]; then
    die "a previous restore was incomplete ($marker exists): the database may be half-restored; re-run with --force-restore to restore again"
  fi
  if [ "$FORCE_RESTORE" != 1 ]; then
    local tables
    tables="$(_db_table_count)" || die "cannot query the database to decide whether to restore: is $DB_CONTAINER running and healthy?"
    if [ "${tables:-0}" -gt 0 ]; then
      log "airlink_golden already has $tables tables: not restoring (use --force-restore to overwrite)"; return 0
    fi
  fi

  log "restoring $DB_DUMP into $DB_CONTAINER"
  # Root password is read inside the container from its own env: never on a command line.
  local reader=(cat "$DB_DUMP"); case "$DB_DUMP" in *.gz) reader=(gzip -dc "$DB_DUMP");; esac
  touch "$marker"   # cleared only after a complete restore
  "${reader[@]}" | docker exec -i "$DB_CONTAINER" sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"' \
    || die "restore failed: database may be partially restored; fix the cause and re-run with --force-restore"
  rm -f "$marker"

  # If the app is already up (re-run / forced restore) bring the schema up to this repo's version.
  if [ -n "$(docker compose -f "$INSTALL_DIR/docker-compose.local.yml" --project-directory "$INSTALL_DIR" \
        --env-file "$INSTALL_DIR/.env" ps --status running -q app 2>/dev/null)" ]; then
    docker compose -f "$INSTALL_DIR/docker-compose.local.yml" --project-directory "$INSTALL_DIR" \
      --env-file "$INSTALL_DIR/.env" exec -T app php artisan migrate --force
  fi
  log "restore complete"
}
