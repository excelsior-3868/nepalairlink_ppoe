#!/bin/bash
# Isolated multi-tenant FreeRADIUS test. Creates only envtest-* resources (own
# network 10.201.77.0/24, no published ports, test data only) and removes them on exit.
#   docker/freeradius/tests/test-tenants.sh [IMAGE]    (default: builds envtest-test/freeradius:local)
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
IMG="${1:-}"; [ -n "$IMG" ] || { IMG=envtest-test/freeradius:local; docker build -q -t "$IMG" "$HERE" >/dev/null || exit 1; }
P=envtest; NET=$P-net; SUBNET=10.201.77.0/24; RAD_IP=10.201.77.200; NAS_A=10.201.77.11; NAS_B=10.201.77.12
SECRET=envtest-secret; VOL=$P-shared
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  PASS  $1"; }
bad() { fail=$((fail+1)); echo "  FAIL  $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

cleanup() {
  docker rm -fv $P-db-alpha $P-db-beta $P-radius $P-radius-restart $P-nas-a $P-nas-b >/dev/null 2>&1
  docker volume rm -f $VOL >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1
}
trap cleanup EXIT; cleanup
docker network create --subnet $SUBNET $NET >/dev/null || exit 1
docker volume create $VOL >/dev/null

for t in alpha beta; do
  docker run -d --name $P-db-$t --network $NET \
    -e MARIADB_ROOT_PASSWORD=rootx -e MARIADB_DATABASE=airlink_$t -e MARIADB_USER=airlink -e MARIADB_PASSWORD=dbpass-$t \
    mariadb:11 >/dev/null
done
wait_db() { for i in $(seq 1 60); do docker exec $P-db-$1 healthcheck.sh --connect --innodb_initialized >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
wait_db alpha && wait_db beta || { echo "databases did not start"; exit 1; }

SCHEMA="$(docker run --rm --entrypoint cat "$IMG" /etc/freeradius/mods-config/sql/main/mysql/schema.sql)"
STUBS="CREATE TABLE vouchers (username VARCHAR(64), status VARCHAR(16), data_gb DOUBLE NULL, daily_data_gb DOUBLE NULL, daily_used_bytes BIGINT DEFAULT 0, daily_reset_date DATE NULL, expires_at DATETIME NULL, nas_ip VARCHAR(45) NULL, mac_bind TINYINT DEFAULT 0, mac_address VARCHAR(32) NULL, activated_at DATETIME NULL, validity_days INT DEFAULT 1);
CREATE TABLE pppoe_customers (username VARCHAR(64), status VARCHAR(16), expires_at DATETIME NULL, nas_ip VARCHAR(45) NULL, mac_bind TINYINT DEFAULT 0, mac_address VARCHAR(32) NULL);"
sql() { docker exec -i $P-db-$1 mariadb -uroot -prootx "airlink_$1" 2>&1; }
for t in alpha beta; do printf '%s\n%s\n' "$SCHEMA" "$STUBS" | sql $t >/dev/null; done
# Same username 'alice' in both tenants with DIFFERENT passwords; 'bob' only in beta.
echo "INSERT INTO radcheck (username,attribute,op,value) VALUES ('alice','Cleartext-Password',':=','alpha-pass');" | sql alpha
echo "INSERT INTO radcheck (username,attribute,op,value) VALUES ('alice','Cleartext-Password',':=','beta-alice-pass'),('bob','Cleartext-Password',':=','beta-pass');" | sql beta

radius_env=(-e RADIUS_TENANTS=alpha,beta
  -e TENANT_ALPHA_DB_HOST=$P-db-alpha -e TENANT_ALPHA_DB_NAME=airlink_alpha -e TENANT_ALPHA_DB_USER=airlink -e TENANT_ALPHA_DB_PASS=dbpass-alpha
  -e TENANT_ALPHA_CLIENTS_CONF_NAME=clients-alpha.conf -e TENANT_ALPHA_DOCKER_SUBNET=$NAS_A/32 -e TENANT_ALPHA_DOCKER_SECRET=$SECRET
  -e TENANT_BETA_DB_HOST=$P-db-beta -e TENANT_BETA_DB_NAME=airlink_beta -e TENANT_BETA_DB_USER=airlink -e TENANT_BETA_DB_PASS=dbpass-beta
  -e TENANT_BETA_CLIENTS_CONF_NAME=clients-beta.conf -e TENANT_BETA_DOCKER_SUBNET=$NAS_B/32 -e TENANT_BETA_DOCKER_SECRET=$SECRET)
start_radius() { docker run -d --name "$1" --network $NET ${2:+--ip $2} -v $VOL:/var/lib/airlink-radius "${radius_env[@]}" "$IMG" >/dev/null; }
wait_radius() { for i in $(seq 1 30); do docker exec "$1" pgrep -x freeradius >/dev/null 2>&1 && sleep 2 && docker exec "$1" pgrep -x freeradius >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

echo "== two tenants on one FreeRADIUS"
start_radius $P-radius $RAD_IP
check "FreeRADIUS starts with two tenants" "wait_radius $P-radius"
docker run -d --name $P-nas-a --network $NET --ip $NAS_A --entrypoint sleep "$IMG" 3600 >/dev/null
docker run -d --name $P-nas-b --network $NET --ip $NAS_B --entrypoint sleep "$IMG" 3600 >/dev/null
auth() { # nas user pass -> prints reply line
  docker exec $1 sh -c "echo 'User-Name=$2,User-Password=$3,NAS-IP-Address=$4' | radclient -t 3 -r 1 $RAD_IP:1812 auth $SECRET 2>&1" | grep -oE 'Received Access-(Accept|Reject)|No reply' | sed 's/^Received //' | head -1; }
acct() { # nas user sessionid
  docker exec $1 sh -c "printf 'User-Name=$2,Acct-Status-Type=Start,Acct-Session-Id=$3,NAS-IP-Address=$4,NAS-Port=1,Framed-IP-Address=10.9.9.9\n' | radclient -t 3 -r 1 $RAD_IP:1813 acct $SECRET 2>&1" | grep -oE 'Received Accounting-Response|No reply' | sed 's/^Received //' | head -1; }
count() { echo "SELECT COUNT(*) FROM $2 WHERE username='$3' ${4:+AND $4};" | docker exec -i $P-db-$1 mariadb -uroot -prootx -N "airlink_$1" 2>/dev/null; }

check "alpha NAS: alice + correct (alpha) password accepted"   '[ "$(auth $P-nas-a alice alpha-pass $NAS_A)" = Access-Accept ]'
check "alpha NAS: alice + wrong password rejected"             '[ "$(auth $P-nas-a alice wrong $NAS_A)" = Access-Reject ]'
check "alpha NAS: alice + beta password rejected"              '[ "$(auth $P-nas-a alice beta-alice-pass $NAS_A)" = Access-Reject ]'
check "alpha NAS: bob (beta-only user) rejected"               '[ "$(auth $P-nas-a bob beta-pass $NAS_A)" = Access-Reject ]'
check "beta NAS: alice + beta password accepted"               '[ "$(auth $P-nas-b alice beta-alice-pass $NAS_B)" = Access-Accept ]'
check "beta NAS: alice + alpha password rejected"              '[ "$(auth $P-nas-b alice alpha-pass $NAS_B)" = Access-Reject ]'
check "beta NAS: bob accepted"                                 '[ "$(auth $P-nas-b bob beta-pass $NAS_B)" = Access-Accept ]'
echo "== accounting and post-auth reach only the right database"
check "alpha NAS accounting start answered"  '[ "$(acct $P-nas-a alice sess-A1 $NAS_A)" = Accounting-Response ]'
check "beta NAS accounting start answered"   '[ "$(acct $P-nas-b bob sess-B1 $NAS_B)" = Accounting-Response ]'
check "radacct: alice session only in alpha DB"  '[ "$(count alpha radacct alice)" = 1 ] && [ "$(count beta radacct alice)" = 0 ]'
check "radacct: bob session only in beta DB"     '[ "$(count beta radacct bob)" = 1 ] && [ "$(count alpha radacct bob)" = 0 ]'
check "radpostauth: bob's ACCEPTED login only in beta DB" '[ "$(count beta radpostauth bob "reply=\"Access-Accept\"")" -ge 1 ] && [ "$(count alpha radpostauth bob "reply=\"Access-Accept\"")" = 0 ]'
check "radpostauth: alice rows in both (each NAS its own DB)" '[ "$(count alpha radpostauth alice)" -ge 1 ] && [ "$(count beta radpostauth alice)" -ge 1 ]'

echo "== one tenant database down"
docker stop $P-db-alpha >/dev/null
check "alpha DB down: beta still authenticates"  '[ "$(auth $P-nas-b bob beta-pass $NAS_B)" = Access-Accept ]'
check "alpha DB down: alpha login is not accepted" '[ "$(auth $P-nas-a alice alpha-pass $NAS_A)" != Access-Accept ]'
echo "== FreeRADIUS (re)starts while alpha's database is down"
docker rm -f $P-radius >/dev/null; start_radius $P-radius-restart $RAD_IP
check "starts with alpha DB stopped" "wait_radius $P-radius-restart"
check "beta authenticates after that restart" '[ "$(auth $P-nas-b bob beta-pass $NAS_B)" = Access-Accept ]'
docker start $P-db-alpha >/dev/null; wait_db alpha
sleep 35  # pool retry_delay is 30s
check "alpha recovers once its DB is back" '[ "$(auth $P-nas-a alice alpha-pass $NAS_A)" = Access-Accept ]'

echo "== existing clients file is never overwritten"
docker run --rm -v $VOL:/v alpine sh -c 'echo "# SENTINEL keep me" > /v/clients-alpha.conf'
docker rm -f $P-radius-restart >/dev/null; start_radius $P-radius $RAD_IP; wait_radius $P-radius
check "clients-alpha.conf untouched after restart" '[ "$(docker run --rm -v $VOL:/v alpine cat /v/clients-alpha.conf)" = "# SENTINEL keep me" ]'

echo "== missing settings stop startup with a clear error"
run_bad() { docker run --rm "${@:2}" "$IMG" 2>&1; echo "rc=$?"; }
out="$(docker run --rm -v $VOL:/v2 -e RADIUS_SHARED_DIR=/v2 "${radius_env[@]}" -e TENANT_BETA_DB_PASS= "$IMG" 2>&1; echo "rc=$?")"
check "missing TENANT_BETA_DB_PASS: exits non-zero and names it" 'echo "$out" | grep -q "TENANT_BETA_DB_PASS" && ! echo "$out" | grep -q "rc=0"'
out="$(docker run --rm -e RADIUS_SHARED_DIR=/tmp/x "$IMG" 2>&1; echo "rc=$?")"
check "no tenant configured: exits non-zero with message" 'echo "$out" | grep -q "no tenant is configured" && ! echo "$out" | grep -q "rc=0"'
out="$(docker run --rm -e RADIUS_SHARED_DIR=/tmp/x -e RADIUS_VIRTUAL_SERVER=solo -e TENANT_DB_HOST=h "$IMG" 2>&1; echo "rc=$?")"
check "single tenant, several settings missing: all reported" 'echo "$out" | grep -q "TENANT_DB_NAME" && echo "$out" | grep -q "RADIUS_CLIENTS_CONF_NAME"'
echo "$out" | grep -i 'ERROR' | sed 's/^/        /' | head -4

echo; echo "RESULT: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
