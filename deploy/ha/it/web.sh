#!/usr/bin/env bash
# Web container integration test. Runs on the Local server via run-on-local.sh:
#   bash deploy/ha/it/run-on-local.sh deploy/ha/it/web.sh \
#     --image golden-ha-itest/web:<tag> --image php:8.3-fpm-alpine --image curlimages/curl
# IT_WEB_IMAGE (default golden-ha-itest/web:current) is the web image under test.
# Containers ha-itest-<run-id>-*; own network, no published ports; removed by trap.
# A real php-fpm answers as the `app` upstream (and, only so nginx can resolve it, as `nms`) and echoes the portal $_SERVER values.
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
W="$ITEST_DIR/web-it"
SECRET=itest-secret
PORTAL_HOST=golden-disabled.nepalairlink.com

cleanup() {
  docker rm -f -v "$PHP" "$WEB" "$WEB2" >/dev/null 2>&1 || true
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
docker run -d --name "$PHP" --network "$NET" --network-alias app --network-alias nms \
  -v "$W/php/index.php:/var/www/html/public/index.php:ro" "$PHP_IMAGE" >/dev/null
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

echo "ALL OK"
