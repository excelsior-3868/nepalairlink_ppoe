#!/usr/bin/env bash
# Build the Golden images on THIS server and ship them to the Local server.
# The Local server gets images + compose files only, never the source code.
#
#   deploy/ship-images.sh                 # build, copy, load, start
#   deploy/ship-images.sh --skip-build    # ship the images already built for this commit
#   deploy/ship-images.sh --tag abc1234   # re-ship (or roll back to) an older tag
#   deploy/ship-images.sh --enable-jobs   # also start queue + scheduler (cutover only)
#   deploy/ship-images.sh --dry-run       # print what would run, change nothing
#
# Target settings come from deploy/ship.env (copy deploy/ship.env.example).
# Connect the VPN to the Local server before running this.
set -euo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
cd "$ROOT"

CONF="${SHIP_ENV:-$ROOT/deploy/ship.env}"
[ -f "$CONF" ] || { echo "Missing $CONF (copy deploy/ship.env.example and fill it in)" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONF"
: "${LOCAL_HOST:?set LOCAL_HOST in ship.env}" "${LOCAL_USER:?set LOCAL_USER in ship.env}"
LOCAL_PORT="${LOCAL_PORT:-22}"
LOCAL_DIR="${LOCAL_DIR:-/opt/golden}"
REGISTRY="${REGISTRY:-airlink}"          # name prefix only; nothing is pushed anywhere

BUILD=1 DRY=0 JOBS=0 TAG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --skip-build)  BUILD=0 ;;
    --tag)         TAG="$2"; BUILD=0; shift ;;
    --enable-jobs) JOBS=1 ;;
    --dry-run)     DRY=1 ;;
    -h|--help)     sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done
TAG="${TAG:-$(git rev-parse --short=10 HEAD)}"
export REGISTRY TAG

SSH=(ssh -p "$LOCAL_PORT" -o ConnectTimeout=10 "$LOCAL_USER@$LOCAL_HOST")
SCP=(scp -P "$LOCAL_PORT" -o ConnectTimeout=10)
COMPOSE="docker compose -f docker-compose.local.yml -f docker-compose.nexus.yml"
IMAGES=(
  "$REGISTRY/golden/app:$TAG" "$REGISTRY/golden/nms:$TAG"
  "$REGISTRY/golden/web:$TAG" "$REGISTRY/golden/freeradius:$TAG"
  mariadb:11 tecnativa/docker-socket-proxy:latest
)
BUNDLE="golden-images-$TAG.tar.gz"
OUT="${SHIP_WORKDIR:-/var/tmp}/$BUNDLE"

run() { echo "+ $*"; [ "$DRY" = 1 ] || "$@"; }
step() { printf '\n== %s\n' "$*"; }

step "1/6 Reach $LOCAL_USER@$LOCAL_HOST:$LOCAL_PORT (VPN must be up)"
run "${SSH[@]}" "docker compose version >/dev/null && mkdir -p '$LOCAL_DIR/docker/mariadb' '$LOCAL_DIR/vpn' && echo ok"

if [ "$BUILD" = 1 ]; then
  [ -z "$(git status --porcelain)" ] || echo "WARNING: uncommitted changes will be baked into tag $TAG"
  step "2/6 Build images (tag $TAG)"
  run env DOCKER_BUILDKIT=1 $COMPOSE build app nms web freeradius
  run docker pull mariadb:11
  run docker pull tecnativa/docker-socket-proxy:latest
else
  step "2/6 Build skipped, using tag $TAG"
fi

step "3/6 Save images to $OUT"
if [ "$DRY" = 1 ]; then echo "+ docker save ${IMAGES[*]} | gzip > $OUT"
else docker save "${IMAGES[@]}" | gzip > "$OUT"; ls -lh "$OUT"; fi

step "4/6 Copy images + compose files"
run "${SCP[@]}" "$OUT" docker-compose.local.yml docker-compose.nexus.yml "$LOCAL_USER@$LOCAL_HOST:$LOCAL_DIR/"
run "${SCP[@]}" -r docker/mariadb/initdb.local "$LOCAL_USER@$LOCAL_HOST:$LOCAL_DIR/docker/mariadb/"

step "5/6 Load and start on the Local server"
PROFILE=""; [ "$JOBS" = 1 ] && PROFILE="--profile jobs"
run "${SSH[@]}" "set -e; cd '$LOCAL_DIR'
  [ -f .env ] || { echo 'No .env in $LOCAL_DIR: copy it there first (see the Deployment Guide)' >&2; exit 1; }
  gunzip -c '$BUNDLE' | docker load
  REGISTRY='$REGISTRY' TAG='$TAG' $COMPOSE $PROFILE up -d --no-build --remove-orphans
  rm -f '$BUNDLE'"

step "6/6 Wait for the app to be healthy"
if [ "$DRY" = 1 ]; then echo "+ (poll airlink-backend-golden health)"; exit 0; fi
for _ in $(seq 1 40); do
  s=$("${SSH[@]}" "docker inspect -f '{{.State.Health.Status}}' airlink-backend-golden 2>/dev/null" || true)
  if [ "$s" = healthy ]; then
    PREV=$("${SSH[@]}" "cat '$LOCAL_DIR/.deployed_tag' 2>/dev/null || echo none")
    "${SSH[@]}" "echo '$TAG' > '$LOCAL_DIR/.deployed_tag'"
    rm -f "$OUT"
    echo "Deployed $TAG (previous: $PREV). Roll back with: deploy/ship-images.sh --tag $PREV"
    exit 0
  fi
  sleep 5
done
echo "App not healthy after 200s. Check: ssh to the server, cd $LOCAL_DIR, docker logs airlink-backend-golden" >&2
exit 1
