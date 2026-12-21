#!/usr/bin/env bash
# Backend (Laravel/PHPUnit) tests on the Local server, against a throwaway MariaDB.
#   bash deploy/ha/it/run-on-local.sh deploy/ha/it/backend-tests.sh \
#     --image golden-ha-itest/backend-test:<tag> [-- <phpunit --filter value>]
# Image under test: IT_BACKEND_IMAGE, else the --image ref containing "backend-test" (IT_IMAGES).
# Build it with docker/backend/Dockerfile.test. Containers ha-itest-<run-id>-*; own network, no
# published ports; removed by trap. Never touches the Golden database.
set -euo pipefail
RUN_ID="${RUN_ID:-manual$$}"
FILTER="${1:-}"
IMG="${IT_BACKEND_IMAGE:-}"
if [ -z "$IMG" ]; then for i in ${IT_IMAGES:-}; do case "$i" in *backend-test*) IMG="$i"; break;; esac; done; fi
[ -n "$IMG" ] || { echo "no backend test image (set IT_BACKEND_IMAGE or pass --image)" >&2; exit 2; }
DB_IMAGE="${IT_DB_IMAGE:-mariadb:11}"
NET="ha-itest-$RUN_ID"
DB="ha-itest-$RUN_ID-db"
PW="itest-$RANDOM$RANDOM"

cleanup() {
  docker rm -f -v "$DB" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker network create "$NET" >/dev/null
docker run -d --name "$DB" --network "$NET" -e MARIADB_ROOT_PASSWORD="$PW" "$DB_IMAGE" >/dev/null
for i in $(seq 1 60); do
  docker exec "$DB" mariadb -uroot -p"$PW" -e 'SELECT 1' >/dev/null 2>&1 && break
  [ "$i" = 60 ] && { echo "FAIL: throwaway DB did not come up" >&2; docker logs "$DB" 2>&1 | tail -5 >&2; exit 1; }
  sleep 1
done
docker exec "$DB" mariadb -uroot -p"$PW" -e \
  'CREATE DATABASE airlink_test CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci; CREATE DATABASE airlink_golden_legacy CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci'

args=(test)
[ -n "$FILTER" ] && args+=("--filter=$FILTER")
rc=0
# .env is gitignored and not in the image; some artisan paths read it, so seed it from .env.example
# (the compose environment below still wins for every value that matters).
docker run --rm --network "$NET" --entrypoint sh \
  -e DB_HOST="$DB" -e DB_PORT=3306 -e DB_USERNAME=root -e DB_PASSWORD="$PW" \
  -e TEST_DB_DATABASE=airlink_test -e APP_ENV=testing \
  -e APP_KEY="base64:$(head -c 32 /dev/urandom | base64)" \
  "$IMG" -c 'cp -n .env.example .env; exec php artisan "$@"' sh "${args[@]}" || rc=$?
exit "$rc"
