#!/usr/bin/env bash
# acct-catchup.sh: carry the cut-over gap's RADIUS accounting from the frozen VPS into Local.
#
#   VPS:   acct-catchup.sh --export --since 'YYYY-MM-DD HH:MM:SS' > gap.sql
#   Local: acct-catchup.sh --import gap.sql [--dry-run]          (gap.sql may be - for stdin)
#
# Between the final dump (T+10) and the MikroTik switch, connected subscribers keep sending accounting to
# the VPS. Run the export after the switch, when the VPS gets no more accounting. --since is the start of
# the final dump in the VPS DATABASE clock (`SELECT NOW()` there: UTC on the VPS); earlier is safe, the
# import is idempotent.
#
# Export: radacct rows started, updated or stopped since then and radpostauth rows since then, as plain
# INSERTs into staging tables (cu_radacct, cu_radpostauth); TIMESTAMPs in UTC.
# Import, in one transaction (--dry-run rolls it back and only prints the counts):
#   - a session (acctuniqueid) Local does not have is inserted with a new radacctid (ids are not copied:
#     Local has issued the same ids to its own sessions since the switch);
#   - a session both have keeps the higher counters and the later update time, the earlier start time,
#     the VPS stop time and cause only when Local has no stop of its own, and the VPS address when Local's is empty;
#   - a login (radpostauth) is inserted unless Local has the same user, time and reply.
# The import refuses a file holding anything but the export's own lines, or one cut short.
#
# DB_CONTAINER (default airlink-mariadb-golden) and DB_NAME (default airlink_golden) select the database;
# root's password comes from the container's MARIADB_ROOT_PASSWORD.
set -euo pipefail
DB_CONTAINER="${DB_CONTAINER:-airlink-mariadb-golden}"
DB_NAME="${DB_NAME:-airlink_golden}"

die()   { echo "acct-catchup: $*" >&2; exit 1; }
usage() { echo "usage: acct-catchup.sh --export --since 'YYYY-MM-DD HH:MM:SS' | --import FILE|- [--dry-run]" >&2; }

# db: SQL on stdin, tab-separated rows out, no column names.
db() { docker exec -i "$DB_CONTAINER" sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -N -B "$1"' sh "$DB_NAME"; }

MODE=""; SINCE=""; FILE=""; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --export) MODE=export ;;
    --import) [ $# -ge 2 ] || { usage; die "--import needs a file (or -)"; }; MODE=import; FILE="$2"; shift ;;
    --since)  [ $# -ge 2 ] || { usage; die "--since needs a value"; }; SINCE="$2"; shift ;;
    --dry-run) DRY=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown option: $1" ;;
  esac
  shift
done

HEADER='-- acct-catchup export'
END='-- acct-catchup end'

# dump_rows <table> <where>: the table's matching rows, one INSERT per row and line, into cu_<table>;
# fails on any other INSERT line (e.g. a multi-line one).
dump_rows() {
  docker exec "$DB_CONTAINER" sh -c 'exec mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction --skip-extended-insert \
      --no-create-info --skip-triggers --skip-add-locks --skip-disable-keys --skip-comments --tz-utc \
      --where="$3" "$1" "$2"' sh "$DB_NAME" "$1" "$2" \
    | T="$1" awk 'BEGIN { p = "INSERT INTO `" ENVIRON["T"] "` VALUES (" }
        index($0, p) == 1 && /\);$/ { print "INSERT INTO `cu_" ENVIRON["T"] "` VALUES (" substr($0, length(p) + 1); next }
        /^INSERT/ { bad = 1 }
        END { if (bad) exit 3 }'
}

do_export() {
  [ -n "$SINCE" ] || { usage; die "--export needs --since"; }
  [[ "$SINCE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] \
    || die "--since must be 'YYYY-MM-DD HH:MM:SS' (database clock): '$SINCE'"
  local epoch
  epoch="$(printf "SELECT UNIX_TIMESTAMP('%s');\n" "$SINCE" | db)" || die "cannot read the database"
  epoch="${epoch%%.*}"
  [[ "$epoch" =~ ^[0-9]+$ ]] && [ "$epoch" -gt 0 ] || die "--since is not a valid time: '$SINCE'"
  echo "$HEADER: since=$SINCE (database clock) db=$DB_NAME at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "SET NAMES utf8mb4;"
  echo "SET time_zone='+00:00';"
  # radacct: DATETIME columns, compared as written. radpostauth: TIMESTAMP, compared in the dump's UTC session.
  dump_rows radacct "acctstarttime >= '$SINCE' OR acctupdatetime >= '$SINCE' OR acctstoptime >= '$SINCE'" \
    || die "export of radacct failed"
  dump_rows radpostauth "authdate >= FROM_UNIXTIME($epoch)" || die "export of radpostauth failed"
  echo "$END"
}

# gr <column>: the higher of Local's (l) and the VPS's (c) value, NULL only when both are NULL.
gr() { echo "GREATEST(COALESCE(l.$1,c.$1),COALESCE(c.$1,l.$1))"; }

# cols <table> <skip>: the table's columns but <skip>, comma-separated, in table order.
cols() {
  printf "SELECT GROUP_CONCAT(CONCAT('\`',column_name,'\`') ORDER BY ordinal_position) FROM information_schema.columns
          WHERE table_schema=DATABASE() AND table_name='%s' AND column_name<>'%s';\n" "$1" "$2" | db
}

do_import() {
  tmp="$(mktemp)"; trap 'rm -f "${tmp:-}"' EXIT
  if [ "$FILE" = - ]; then cat > "$tmp"; else [ -r "$FILE" ] || die "cannot read $FILE"; cat "$FILE" > "$tmp"; fi
  head -n1 "$tmp" | grep -q "^$HEADER: since=" || die "not an acct-catchup export (no header line)"
  [ "$(tail -n1 "$tmp")" = "$END" ] || die "export is incomplete (no end line): copy it again"
  local bad
  bad="$(grep -nvE "^(-- acct-catchup (export|end).*|SET NAMES utf8mb4;|SET time_zone='\+00:00';|INSERT INTO \`cu_(radacct|radpostauth)\` VALUES \(.*\);)$" "$tmp" | head -n3 || true)"
  [ -z "$bad" ] || die "refusing the file: unexpected line(s): ${bad:0:200}"

  local ac pc
  ac="$(cols radacct radacctid)"; pc="$(cols radpostauth id)"
  [ -n "$ac" ] && [ -n "$pc" ] || die "radacct or radpostauth not found in $DB_NAME"
  local end; if [ "$DRY" = 1 ]; then end=ROLLBACK; else end=COMMIT; fi
  {
    echo "SET NAMES utf8mb4; SET time_zone='+00:00';"
    echo "START TRANSACTION;"
    echo "CREATE TEMPORARY TABLE cu_radacct LIKE radacct; CREATE TEMPORARY TABLE cu_radpostauth LIKE radpostauth;"
    grep '^INSERT INTO' "$tmp"
    # Every assignment reads c and the row's old values or tests only what it sets, so the order MariaDB
    # applies multi-table assignments in does not matter.
    echo "UPDATE radacct l JOIN cu_radacct c ON c.acctuniqueid = l.acctuniqueid SET
      l.acctstarttime  = LEAST(COALESCE(l.acctstarttime,c.acctstarttime),COALESCE(c.acctstarttime,l.acctstarttime)),
      l.acctupdatetime = $(gr acctupdatetime),
      l.acctsessiontime = $(gr acctsessiontime),
      l.acctinputoctets = $(gr acctinputoctets),
      l.acctoutputoctets = $(gr acctoutputoctets),
      l.acctterminatecause = IF(c.acctstoptime IS NOT NULL AND (l.acctstoptime IS NULL OR l.acctstoptime = c.acctstoptime), c.acctterminatecause, l.acctterminatecause),
      l.connectinfo_stop   = IF(c.acctstoptime IS NOT NULL AND (l.acctstoptime IS NULL OR l.acctstoptime = c.acctstoptime), c.connectinfo_stop, l.connectinfo_stop),
      l.acctstoptime = COALESCE(l.acctstoptime, c.acctstoptime),
      l.framedipaddress = IF(l.framedipaddress = '', c.framedipaddress, l.framedipaddress);
      SET @upd = ROW_COUNT();"
    echo "INSERT INTO radacct ($ac) SELECT $ac FROM cu_radacct c
      WHERE NOT EXISTS (SELECT 1 FROM radacct l WHERE l.acctuniqueid = c.acctuniqueid); SET @ins = ROW_COUNT();"
    echo "INSERT INTO radpostauth ($pc) SELECT $pc FROM cu_radpostauth c
      WHERE NOT EXISTS (SELECT 1 FROM radpostauth l WHERE l.username = c.username AND l.authdate = c.authdate AND l.reply = c.reply);
      SET @pa = ROW_COUNT();"
    echo "SELECT CONCAT('exported radacct=', (SELECT COUNT(*) FROM cu_radacct), ' radpostauth=', (SELECT COUNT(*) FROM cu_radpostauth),
      '; radacct inserted=', @ins, ' updated=', @upd, ' radpostauth inserted=', @pa);"
    echo "$end;"
  } | db || die "import failed: nothing was changed (one transaction)"
  [ "$DRY" = 1 ] && echo "dry run: rolled back, nothing changed"
  return 0
}

case "$MODE" in
  export) [ "$DRY" = 0 ] || die "--dry-run is for --import"; do_export ;;
  import) [ -z "$SINCE" ] || die "--since is for --export"; do_import ;;
  *) usage; exit 2 ;;
esac
