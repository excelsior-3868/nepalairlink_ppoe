#!/usr/bin/env bash
# Integration test for deploy/ha/acct-catchup.sh. Runs on the Local server via run-on-local.sh (never on the VPS).
# Two throwaway MariaDB containers: "src" plays the frozen VPS, "dst" plays Local after the MikroTik switch.
# Both run at +05:45 (Nepal) so the TIMESTAMP column radpostauth.authdate is checked across the export/import.
set -euo pipefail
ITEST_DIR="${ITEST_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
RUN_ID="${RUN_ID:-manual$$}"
IMAGE="${IT_MARIADB_IMAGE:-mariadb:11}"
NET="ha-itest-$RUN_ID"
SRC="ha-itest-$RUN_ID-acsrc"
DST="ha-itest-$RUN_ID-acdst"
ROOT_PW=itest-root
CU="$ITEST_DIR/deploy/ha/acct-catchup.sh"
OUT="$(mktemp -d)"

cleanup() {
  docker rm -f -v "$SRC" "$DST" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$OUT"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
eq()   { [ "$1" = "$2" ] || fail "$3: expected [$2] got [$1]"; echo "ok   $3"; }
has()  { case "$1" in *"$2"*) echo "ok   $3";; *) fail "$3: [$2] not in [$1]";; esac; }
q()    { docker exec -i "$1" mariadb -h127.0.0.1 -uroot -p"$ROOT_PW" -N -B airlink_golden -e "$2"; }
start() {
  docker run -d --name "$1" --network "$NET" -e MARIADB_ROOT_PASSWORD="$ROOT_PW" -e MARIADB_DATABASE=airlink_golden \
    "$IMAGE" --default-time-zone=+05:45 >/dev/null
}
wait_ready() {
  local i
  for i in $(seq 1 90); do q "$1" 'select 1' >/dev/null 2>&1 && return 0; sleep 2; done
  docker logs "$1" 2>&1 | tail -30 >&2; fail "$1 not ready"
}

# Production schema (SHOW CREATE TABLE on the VPS, 2026-12-22).
SCHEMA="
CREATE TABLE radacct (
  radacctid bigint(20) unsigned NOT NULL AUTO_INCREMENT,
  acctsessionid varchar(64) NOT NULL DEFAULT '', acctuniqueid varchar(32) NOT NULL DEFAULT '',
  username varchar(64) NOT NULL DEFAULT '', realm varchar(64) DEFAULT '', nasipaddress varchar(15) NOT NULL DEFAULT '',
  nasportid varchar(32) DEFAULT NULL, nasporttype varchar(32) DEFAULT NULL,
  acctstarttime datetime DEFAULT NULL, acctupdatetime datetime DEFAULT NULL, acctstoptime datetime DEFAULT NULL,
  acctinterval int(11) DEFAULT NULL, acctsessiontime int(10) unsigned DEFAULT NULL, acctauthentic varchar(32) DEFAULT NULL,
  connectinfo_start varchar(128) DEFAULT NULL, connectinfo_stop varchar(128) DEFAULT NULL,
  acctinputoctets bigint(20) DEFAULT NULL, acctoutputoctets bigint(20) DEFAULT NULL,
  calledstationid varchar(50) NOT NULL DEFAULT '', callingstationid varchar(50) NOT NULL DEFAULT '',
  acctterminatecause varchar(32) NOT NULL DEFAULT '', servicetype varchar(32) DEFAULT NULL,
  framedprotocol varchar(32) DEFAULT NULL, framedipaddress varchar(15) NOT NULL DEFAULT '',
  framedipv6address varchar(45) NOT NULL DEFAULT '', framedipv6prefix varchar(45) NOT NULL DEFAULT '',
  framedinterfaceid varchar(44) NOT NULL DEFAULT '', delegatedipv6prefix varchar(45) NOT NULL DEFAULT '',
  class varchar(64) DEFAULT NULL,
  PRIMARY KEY (radacctid), UNIQUE KEY radacct_acctuniqueid_unique (acctuniqueid)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
CREATE TABLE radpostauth (
  id int(10) unsigned NOT NULL AUTO_INCREMENT, username varchar(64) NOT NULL DEFAULT '',
  pass varchar(64) NOT NULL DEFAULT '', reply varchar(32) NOT NULL DEFAULT '',
  authdate timestamp NOT NULL DEFAULT current_timestamp(), class varchar(64) DEFAULT NULL, PRIMARY KEY (id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;"

# The dump was taken at 10:00 (database local time). The gap runs 10:00-10:30; Local is live from 10:30.
ACOLS="radacctid,acctsessionid,acctuniqueid,username,nasipaddress,acctstarttime,acctupdatetime,acctstoptime,acctsessiontime,acctinputoctets,acctoutputoctets,acctterminatecause,framedipaddress"
# Rows both sides had at dump time (ids 1-5), as they were then.
BASE="
INSERT INTO radacct ($ACOLS) VALUES
 (1,'s0','u0','old','10.0.0.1','2026-12-20 08:00:00','2026-12-20 09:00:00','2026-12-20 09:00:00',3600,1,1,'User-Request',''),
 (2,'s1','u1','ram','10.0.0.1','2026-12-22 09:00:00','2026-12-22 09:55:00',NULL,3300,100,200,'','100.64.0.1'),
 (3,'s4','u4','sita','10.0.0.1','2026-12-22 09:10:00','2026-12-22 09:55:00',NULL,2700,10,20,'','100.64.0.4'),
 (4,'s5','u5','hari','10.0.0.1','2026-12-22 09:20:00','2026-12-22 09:55:00',NULL,2100,30,40,'','100.64.0.5');
INSERT INTO radpostauth (id,username,pass,reply,authdate) VALUES (1,'ram','','Access-Accept','2026-12-22 09:00:00');"

docker network create "$NET" >/dev/null
start "$SRC"; start "$DST"
wait_ready "$SRC"; wait_ready "$DST"
for c in "$SRC" "$DST"; do q "$c" "$SCHEMA"; q "$c" "$BASE"; done

# VPS during the gap (10:00-10:30): s1 interim, s4 stopped, s5 interim, s2 and s6 new sessions, two logins.
q "$SRC" "
UPDATE radacct SET acctupdatetime='2026-12-22 10:20:00', acctsessiontime=4500, acctinputoctets=500, acctoutputoctets=900 WHERE acctuniqueid='u1';
UPDATE radacct SET acctstoptime='2026-12-22 10:15:00', acctupdatetime='2026-12-22 10:15:00', acctsessiontime=3900, acctinputoctets=60, acctoutputoctets=70, acctterminatecause='Lost-Carrier', connectinfo_stop='stop-from-vps' WHERE acctuniqueid='u4';
UPDATE radacct SET acctupdatetime='2026-12-22 10:20:00', acctsessiontime=3600, acctinputoctets=50, acctoutputoctets=60 WHERE acctuniqueid='u5';
INSERT INTO radacct ($ACOLS) VALUES
 (5,'s2','u2','gita','10.0.0.1','2026-12-22 10:05:00','2026-12-22 10:25:00',NULL,1200,7,8,'','100.64.0.2'),
 (6,'s6','u6','shyam','10.0.0.1','2026-12-22 10:10:00','2026-12-22 10:25:00',NULL,900,11,12,'','100.64.0.6'),
 (7,'s7','u7','o\\'brien\\\\स','10.0.0.1','2026-12-22 10:12:00','2026-12-22 10:25:00',NULL,780,1,2,'','100.64.0.7');
INSERT INTO radpostauth (id,username,pass,reply,authdate) VALUES
 (2,'gita','','Access-Accept','2026-12-22 10:05:00'), (3,'shyam','','Access-Accept','2026-12-22 10:10:00');"

# Local after the switch (from 10:30): s5 stopped there with higher counters; a new Local session s3 took id 5
# (the id s2 has on the VPS); s6 reached Local only as an interim update (no start seen); one Local login.
q "$DST" "
UPDATE radacct SET acctstoptime='2026-12-22 10:40:00', acctupdatetime='2026-12-22 10:40:00', acctsessiontime=4800, acctinputoctets=90, acctoutputoctets=95, acctterminatecause='User-Request' WHERE acctuniqueid='u5';
INSERT INTO radacct ($ACOLS) VALUES
 (5,'s3','u3','mohan','10.0.0.1','2026-12-22 10:35:00','2026-12-22 10:45:00',NULL,600,3,4,'','100.64.0.3'),
 (6,'s6','u6','shyam','10.0.0.1','2026-12-22 10:20:00','2026-12-22 10:40:00',NULL,1800,40,41,'','');
INSERT INTO radpostauth (id,username,pass,reply,authdate) VALUES (2,'mohan','','Access-Accept','2026-12-22 10:35:00');"

echo "== export (VPS side)"
DB_CONTAINER="$SRC" bash "$CU" --export --since '2026-12-22 10:00:00' > "$OUT/gap.sql"
has "$(head -3 "$OUT/gap.sql")" "since=2026-12-22 10:00:00" "export header names --since"
eq "$(grep -c "'u0'" "$OUT/gap.sql" || true)" 0 "rows untouched since the dump are not exported"
eq "$(grep -c "'u1'" "$OUT/gap.sql")" 1 "gap interim exported"
eq "$(grep -c "'ram'" "$OUT/gap.sql" | head -1)" 1 "pre-gap login not exported (only s1's radacct row names ram)"

rc=0; DB_CONTAINER="$SRC" bash "$CU" --export >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] || fail "export without --since must fail"; echo "ok   export refuses a missing --since"
rc=0; DB_CONTAINER="$SRC" bash "$CU" --export --since 'yesterday' >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] || fail "export with a bad --since must fail"; echo "ok   export refuses a malformed --since"

snap() { q "$DST" "select acctuniqueid,radacctid,acctstarttime,acctupdatetime,ifnull(acctstoptime,'-'),acctsessiontime,acctinputoctets,acctoutputoctets,acctterminatecause,ifnull(connectinfo_stop,'-'),framedipaddress from radacct order by acctuniqueid; select username,authdate,reply from radpostauth order by authdate,username"; }

echo "== dry run changes nothing"
before="$(snap)"
out="$(DB_CONTAINER="$DST" bash "$CU" --import "$OUT/gap.sql" --dry-run)"
has "$out" "dry run" "dry run says so"
has "$out" "radacct inserted=2" "dry run counts the new sessions"
eq "$(snap)" "$before" "dry run left Local unchanged"

echo "== import (Local side)"
out="$(DB_CONTAINER="$DST" bash "$CU" --import "$OUT/gap.sql")"
has "$out" "radacct inserted=2" "the gap-only sessions inserted (s2, s7)"
has "$out" "radpostauth inserted=2" "two gap logins inserted"
row() { q "$DST" "select acctstarttime,acctupdatetime,ifnull(acctstoptime,'-'),acctsessiontime,acctinputoctets,acctoutputoctets,acctterminatecause,ifnull(connectinfo_stop,'-'),framedipaddress from radacct where acctuniqueid='$1'"; }
T=$'\t'
eq "$(row u1)" "2026-12-22 09:00:00${T}2026-12-22 10:20:00${T}-${T}4500${T}500${T}900${T}${T}-${T}100.64.0.1" "s1 takes the VPS gap interim"
eq "$(row u4)" "2026-12-22 09:10:00${T}2026-12-22 10:15:00${T}2026-12-22 10:15:00${T}3900${T}60${T}70${T}Lost-Carrier${T}stop-from-vps${T}100.64.0.4" "s4 stop from the VPS applied"
eq "$(row u5)" "2026-12-22 09:20:00${T}2026-12-22 10:40:00${T}2026-12-22 10:40:00${T}4800${T}90${T}95${T}User-Request${T}-${T}100.64.0.5" "s5 keeps Local's later stop and counters"
eq "$(row u6)" "2026-12-22 10:10:00${T}2026-12-22 10:40:00${T}-${T}1800${T}40${T}41${T}${T}-${T}100.64.0.6" "s6: VPS start time and IP, Local's higher counters"
eq "$(row u2)" "2026-12-22 10:05:00${T}2026-12-22 10:25:00${T}-${T}1200${T}7${T}8${T}${T}-${T}100.64.0.2" "s2 inserted from the VPS"
eq "$(q "$DST" "select radacctid from radacct where acctuniqueid='u3'")" 5 "Local's own session s3 keeps id 5"
[ "$(q "$DST" "select radacctid from radacct where acctuniqueid='u2'")" != 5 ] || fail "s2 must get a new id"; echo "ok   s2 got a new id"
eq "$(q "$DST" "select count(*) from radacct where acctuniqueid='u0'")" 1 "old closed session untouched"
u7() { q "$1" "select hex(username) from radacct where acctuniqueid='u7'"; }
eq "$(u7 "$DST")" "$(u7 "$SRC")" "quote, backslash and Devanagari in a username survive"
has "$(q "$DST" "select username from radacct where acctuniqueid='u7'")" "o'brien\\" "u7 username reads o'brien with its backslash"
eq "$(q "$DST" "select group_concat(concat(username,'@',authdate) order by authdate) from radpostauth")" \
  "ram@2026-12-22 09:00:00,gita@2026-12-22 10:05:00,shyam@2026-12-22 10:10:00,mohan@2026-12-22 10:35:00" "logins: gap rows with their source times"

echo "== import again changes nothing"
after="$(snap)"
out="$(DB_CONTAINER="$DST" bash "$CU" --import "$OUT/gap.sql")"
has "$out" "radacct inserted=0" "second import inserts no session"
has "$out" "radpostauth inserted=0" "second import inserts no login"
eq "$(snap)" "$after" "second import left Local unchanged"

echo "== import refuses anything but the export's rows"
{ cat "$OUT/gap.sql"; echo 'DROP TABLE radacct;'; } > "$OUT/bad.sql"
rc=0; DB_CONTAINER="$DST" bash "$CU" --import "$OUT/bad.sql" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] || fail "import of a file with a foreign statement must fail"
eq "$(snap)" "$after" "refused file changed nothing"
head -n -1 "$OUT/gap.sql" > "$OUT/cut.sql"
rc=0; out="$(DB_CONTAINER="$DST" bash "$CU" --import "$OUT/cut.sql" 2>&1)" || rc=$?
[ "$rc" -ne 0 ] || fail "import of a cut-short file must fail"; has "$out" "incomplete" "cut-short file refused"
eq "$(snap)" "$after" "cut-short file changed nothing"
echo "== reading from stdin"
out="$(DB_CONTAINER="$DST" bash "$CU" --import - --dry-run < "$OUT/gap.sql")"
has "$out" "radacct inserted=0" "import - reads stdin"

echo "PASS acct-catchup"
