#!/usr/bin/env bash
# Web container integration test. Runs on the Local server via run-on-local.sh:
#   bash deploy/ha/it/run-on-local.sh deploy/ha/it/web.sh \
#     --image golden-ha-itest/web:<tag> --image php:8.3-fpm-alpine --image curlimages/curl
# IT_WEB_IMAGE (default golden-ha-itest/web:current) is the web image under test.
# Containers ha-itest-<run-id>-*; own network, no published ports; removed by trap.
# A tiny nginx answers as the `nms` http upstream (echoes REQUEST_URI). A real php-fpm answers as the `app` upstream and echoes the portal $_SERVER values.
set -euo pipefail
ITEST_DIR="${ITEST_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
RUN_ID="${RUN_ID:-manual$$}"
WEB_IMAGE="${IT_WEB_IMAGE:-golden-ha-itest/web:current}"
PHP_IMAGE="${IT_PHP_IMAGE:-php:8.3-fpm-alpine}"
CURL_IMAGE="${IT_CURL_IMAGE:-curlimages/curl}"
NET="ha-itest-$RUN_ID"
PHP="ha-itest-$RUN_ID-app"
WEB="ha-itest-$RUN_ID-web"
WEB2="ha-itest-$RUN_ID-web-nosecret"
SB="ha-itest-$RUN_ID-standby"
NMS="ha-itest-$RUN_ID-nms"
W="$ITEST_DIR/web-it"
SECRET=itest-secret
PORTAL_HOST=golden-disabled.nepalairlink.com

cleanup() {
  docker rm -f -v "$PHP" "$WEB" "$WEB2" "$SB" "$NMS" "ha-itest-$RUN_ID-web-nonms" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
eq()   { [ "$1" = "$2" ] || fail "$3: expected [$2] got [$1]"; echo "ok   $3"; }
has()  { case "$1" in *"$2"*) echo "ok   $3";; *) fail "$3: [$2] not in [$1]";; esac; }
hasnt() { case "$1" in *"$2"*) fail "$3: [$2] found in [$1]";; *) echo "ok   $3";; esac; }
# c <target> curl args... ; target is a container name
c() { local t="$1"; shift; docker run --rm --network "$NET" --entrypoint curl "$CURL_IMAGE" -s "$@" | cat; }
code() { local t="$1"; shift; docker run --rm --network "$NET" --entrypoint curl "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' "$@"; }
wait_web() {
  local i
  for i in $(seq 1 30); do
    [ "$(code x "http://$1/healthz-none")" != "000" ] && return 0
    sleep 1
  done
  docker logs "$1" 2>&1 | tail -20 >&2; fail "$1 not up"
}

mkdir -p "$W/ha" "$W/php"
chmod -R a+rwx "$W"
cat > "$W/php/index.php" <<'PHP'
<?php
header('Content-Type: text/plain');
foreach (['REQUEST_URI', 'HTTP_X_PORTAL_SECRET', 'HTTP_X_PORTAL_PEER', 'HTTP_X_PORTAL_XFF', 'HTTP_HOST'] as $k) {
    echo $k, '=', $_SERVER[$k] ?? '<unset>', "\n";
}
PHP
chmod a+r "$W/php/index.php"

docker network create "$NET" >/dev/null
docker run -d --name "$PHP" --network "$NET" --network-alias app \
  -v "$W/php/index.php:/var/www/html/public/index.php:ro" "$PHP_IMAGE" >/dev/null
mkdir -p "$W/nms"
cat > "$W/nms/nginx.conf" <<'EOT'
events {}
http { access_log off; server { listen 8080; location / { default_type text/plain; return 200 "REQUEST_URI=$request_uri\n"; } } }
EOT
chmod -R a+rX "$W/nms"
docker run -d --name "$NMS" --network "$NET" --network-alias nms --entrypoint nginx -v "$W/nms:/n:ro" "$WEB_IMAGE" \
  -c /n/nginx.conf -g 'daemon off;' >/dev/null
sleep 2
docker run -d --name "$WEB" --network "$NET" -e PORTAL_SECRET="$SECRET" \
  -v "$W/ha:/ha:ro" "$WEB_IMAGE" >/dev/null
wait_web "$WEB"

echo "== rendered config"
T="$(docker exec "$WEB" nginx -T 2>&1)"
has "$T" "fastcgi_param HTTP_X_PORTAL_SECRET \"$SECRET\"" "secret rendered into fastcgi_param"
has "$T" 'fastcgi_param REQUEST_URI /api/portal/expired' "portal REQUEST_URI"
has "$T" 'fastcgi_param HTTP_X_PORTAL_PEER $remote_addr' "nginx variables untouched"

echo "== portal vhost"
H=(-H "Host: $PORTAL_HOST")
R="$(docker run --rm --network "$NET" --entrypoint curl "$CURL_IMAGE" -s -i "${H[@]}" "http://$WEB/anything")"
has "$R" ' 302 ' "other path -> 302"
has "$R" "ocation: http://$PORTAL_HOST/expired" "302 points at /expired"
B="$(c x "${H[@]}" -H 'X-Forwarded-For: 10.100.32.9' "http://$WEB/expired")"
has "$B" 'REQUEST_URI=/api/portal/expired' "FastCGI REQUEST_URI"
has "$B" "HTTP_X_PORTAL_SECRET=$SECRET" "FastCGI secret is env value"
has "$B" 'HTTP_X_PORTAL_XFF=10.100.32.9' "FastCGI XFF"
P="$(printf '%s\n' "$B" | sed -n 's/^HTTP_X_PORTAL_PEER=//p')"
case "$P" in [0-9]*.[0-9]*.[0-9]*.[0-9]*) echo "ok   FastCGI peer is client ip ($P)";; *) fail "peer [$P]";; esac
B="$(c x "${H[@]}" -H 'X-Portal-Secret: evil' -H 'X-Portal-Peer: 6.6.6.6' -H 'X-Portal-XFF: 7.7.7.7' -H 'X-Forwarded-For: 10.100.32.9' "http://$WEB/expired")"
has "$B" "HTTP_X_PORTAL_SECRET=$SECRET" "client secret does not override"
hasnt "$B" evil "no evil value anywhere"
hasnt "$B" "$SECRET,"  "no comma-joined secret"
hasnt "$B" "6.6.6.6" "client peer not echoed"
hasnt "$B" "7.7.7.7" "client xff not echoed"
has "$B" 'HTTP_X_PORTAL_XFF=10.100.32.9' "XFF is the real header"

echo "== main server unchanged"
R="$(docker run --rm --network "$NET" --entrypoint curl "$CURL_IMAGE" -s -i "http://$WEB/")"
has "$R" ' 200 ' "SPA / is 200"
has "$R" 'X-Frame-Options: DENY' "security headers kept"
has "$(c x "http://$WEB/api/me")" 'REQUEST_URI=/api/me' "/api -> php"

echo "== empty PORTAL_SECRET -> portal 503"
docker run -d --name "$WEB2" --network "$NET" -e PORTAL_SECRET= -v "$W/ha:/ha:ro" "$WEB_IMAGE" >/dev/null
wait_web "$WEB2"
eq "$(code x "${H[@]}" "http://$WEB2/expired")" 503 "empty secret -> 503"
hasnt "$(c x "${H[@]}" "http://$WEB2/expired")" REQUEST_URI "empty secret never reaches php"
docker rm -f -v "$WEB2" >/dev/null

echo "== maintenance switch"
touch "$W/ha/maintenance"
for p in / /api/me /some/spa/route; do
  eq "$(code x "http://$WEB$p")" 503 "maintenance $p -> 503"
done
has "$(c x "http://$WEB/api/me")" 'maintenance' "maintenance page text"
eq "$(code x "${H[@]}" "http://$WEB/expired")" 503 "maintenance portal /expired -> 503"
eq "$(code x "${H[@]}" "http://$WEB/x")" 503 "maintenance portal other -> 503"
rm -f "$W/ha/maintenance"
for p in / /api/me; do
  [ "$(code x "http://$WEB$p")" != 503 ] || fail "$p still 503 after removing file"
  echo "ok   $p back"
done
eq "$(code x "${H[@]}" "http://$WEB/expired")" 200 "portal /expired back"

echo "== frozen switch"
ctype() { docker run --rm --network "$NET" --entrypoint curl "$CURL_IMAGE" -s -o /dev/null -w '%{content_type}' "$@"; }
FROZEN_MSG='{"message":"VPS frozen for migration"}'
# reaches(): the FastCGI echo answered (REQUEST_URI echoed back)
reaches() { has "$(c x "${@:2}" "http://$WEB$1")" "REQUEST_URI=$1" "reaches upstream: $1"; }
ALLOWED=(/api/ha/state /api/ha/requests /api/ha/orphans/x /api/login /api/login/2fa/setup /api/login/2fa/verify
         /api/auth/recaptcha-config /api/settings/branding /api/me /api/logout)
BLOCKED=(/api/pppoe/customers /api/nms/olts /api/dashboard /api/wallet/load /api/login/x /api/me/x /api/ha /api/hax/state
         /api/login/2fa /api/loginx)
for p in "${ALLOWED[@]}" "${BLOCKED[@]}"; do reaches "$p"; done
touch "$W/ha/frozen"
for p in "${BLOCKED[@]}"; do
  eq "$(code x "http://$WEB$p")" 503 "frozen $p -> 503"
done
eq "$(c x "http://$WEB/api/pppoe/customers")" "$FROZEN_MSG" "frozen JSON body"
eq "$(c x -X POST "http://$WEB/api/wallet/load")" "$FROZEN_MSG" "frozen POST body"
eq "$(c x "http://$WEB/api/nms/olts")" "$FROZEN_MSG" "frozen nms body"
eq "$(ctype "http://$WEB/api/pppoe/customers")" "application/json" "frozen content-type"
eq "$(ctype "http://$WEB/api/nms/olts")" "application/json" "frozen nms content-type"
hasnt "$(c x "http://$WEB/api/pppoe/customers")" maintenance "frozen body is not the maintenance page"
for p in "${ALLOWED[@]}"; do reaches "$p"; done
reaches "/api/me?x=1"
echo "-- frozen: normalisation / bypass attempts (raw paths)"
pcode() { code x --path-as-is "http://$WEB$1"; }
for p in /api/ha/../pppoe/customers /api//pppoe/customers /api/ha/%2e%2e/pppoe/customers; do
  eq "$(pcode "$p")" 503 "frozen bypass $p -> 503"
done
for p in /api/%68a/state //api//ha/state; do
  has "$(c x --path-as-is "http://$WEB$p")" 'REQUEST_URI=' "frozen exempt after normalising $p reaches upstream"
done
eq "$(code x "http://$WEB/")" 200 "frozen: / served"
eq "$(code x "http://$WEB/some/spa/route")" 200 "frozen: SPA route served"
eq "$(code x "http://$WEB/index.html")" 200 "frozen: static asset served"
eq "$(code x "${H[@]}" "http://$WEB/expired")" 200 "frozen: portal /expired unaffected"
eq "$(code x "${H[@]}" "http://$WEB/x")" 302 "frozen: portal other unaffected"
R="$(docker run --rm --network "$NET" --entrypoint curl "$CURL_IMAGE" -s -i "http://$WEB/api/pppoe/customers")"
has "$R" 'X-Frame-Options: DENY' "frozen 503 keeps security headers"
echo "-- frozen + maintenance: maintenance wins"
touch "$W/ha/maintenance"
eq "$(code x "http://$WEB/api/ha/state")" 503 "both flags: allowed path -> maintenance 503"
has "$(c x "http://$WEB/api/pppoe/customers")" 'maintenance' "both flags: maintenance page"
hasnt "$(c x "http://$WEB/api/pppoe/customers")" "VPS frozen" "both flags: not the frozen JSON"
rm -f "$W/ha/maintenance"
rm -f "$W/ha/frozen"
for p in "${ALLOWED[@]}" "${BLOCKED[@]}"; do reaches "$p"; done

echo "== nms upstream resolved per request (variable proxy_pass)"
T="$(docker exec "$WEB" nginx -T 2>&1)"
has "$T" 'resolver 127.0.0.11 valid=10s ipv6=off;' "resolver rendered"
has "$T" 'proxy_pass $nms_upstream;' "variable nms upstream"
eq "$(c x "http://$WEB/api/nms/olts")" 'REQUEST_URI=/api/nms/olts' "nms path forwarded as is"
eq "$(c x "http://$WEB/api/nms/olts/3/onus?page=2&q=a%20b")" 'REQUEST_URI=/api/nms/olts/3/onus?page=2&q=a%20b' "nms path + query forwarded as is"
eq "$(c x "http://$WEB/api/nms")" 'REQUEST_URI=/api/nms' "nms bare prefix forwarded"
echo "-- web started while no nms container exists"
docker rm -f -v "$NMS" >/dev/null
WEB3="ha-itest-$RUN_ID-web-nonms"
docker run -d --name "$WEB3" --network "$NET" -e PORTAL_SECRET="$SECRET" -v "$W/ha:/ha:ro" "$WEB_IMAGE" >/dev/null
wait_web "$WEB3"
eq "$(docker inspect -f '{{.State.Running}}' "$WEB3")" true "web runs without nms"
eq "$(code x "http://$WEB3/")" 200 "no nms: / served"
eq "$(code x "http://$WEB3/some/spa/route")" 200 "no nms: SPA route served"
has "$(c x "http://$WEB3/api/me")" 'REQUEST_URI=/api/me' "no nms: /api still reaches app"
NC="$(code x "http://$WEB3/api/nms/olts")"
case "$NC" in 502|503) echo "ok   no nms, unfrozen: /api/nms -> $NC";; *) fail "no nms: /api/nms -> [$NC], expected 502/503";; esac
touch "$W/ha/frozen"
eq "$(c x "http://$WEB3/api/nms/olts")" "$FROZEN_MSG" "no nms, frozen: /api/nms frozen JSON"
eq "$(code x "http://$WEB3/api/ha/state")" 200 "no nms, frozen: /api/ha reaches app"
rm -f "$W/ha/frozen"
echo "-- nms comes back: served again without restarting web"
docker run -d --name "$NMS" --network "$NET" --network-alias nms --entrypoint nginx -v "$W/nms:/n:ro" "$WEB_IMAGE" \
  -c /n/nginx.conf -g 'daemon off;' >/dev/null
ok=0
for i in $(seq 1 20); do
  [ "$(c x "http://$WEB3/api/nms/olts")" = 'REQUEST_URI=/api/nms/olts' ] && { ok=1; break; }
  sleep 1
done
[ "$ok" = 1 ] || fail "nms back: /api/nms not served again within 20 s"
echo "ok   nms back: /api/nms served again (no web restart)"
docker rm -f -v "$WEB3" >/dev/null

echo "== standby snippet: JSON 502 for /api, HTML for pages"
mkdir -p "$W/sb/www"; echo STANDBY-PAGE > "$W/sb/www/index.html"
sed "s|/var/www/golden-standby|/sb/www|" "$ITEST_DIR/deploy/ha/vps/nginx-golden-standby.conf" > "$W/sb/snip.conf"
cat > "$W/sb/nginx.conf" <<'EOT'
events {}
http {
  access_log off;
  server { listen 80; location / { proxy_pass http://127.0.0.1:9; } include /sb/snip.conf; }
}
EOT
chmod -R a+rX "$W/sb"
docker run -d --name "$SB" --network "$NET" --entrypoint nginx -v "$W/sb:/sb:ro" "$WEB_IMAGE" \
  -c /sb/nginx.conf -g 'daemon off;' >/dev/null
wait_web "$SB"
eq "$(code x "http://$SB/api/x")" 502 "standby /api -> 502"
eq "$(c x "http://$SB/api/x")" '{"message":"Golden is not served from this server right now."}' "standby /api JSON body"
eq "$(ctype "http://$SB/api/x")" "application/json" "standby /api content-type json"
eq "$(c x "http://$SB/")" STANDBY-PAGE "standby page body"
has "$(ctype "http://$SB/")" "text/html" "standby page content-type html"
has "$(docker run --rm --network "$NET" --entrypoint curl "$CURL_IMAGE" -sI "http://$SB/api/x")" 'no-store' "standby /api no-store"

echo "ALL OK"
