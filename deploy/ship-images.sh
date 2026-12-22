#!/usr/bin/env bash
# Build the Golden images on THIS server and ship them to the Local server
# through a private registry that runs ON the Local server. Only layers the
# Local server does not already have travel over the (slow) VPN, so after the
# first deploy an ordinary code change ships in a few MB. The Local server
# never gets source code and needs no internet access.
#
#   deploy/ship-images.sh                 # build, push changed layers, start
#   deploy/ship-images.sh --skip-build    # push + start what is already built for this commit
#   deploy/ship-images.sh --tag abc1234   # roll back / forward to a tag already in the registry
#   deploy/ship-images.sh --enable-jobs   # also start queue + scheduler (cutover only)
#   deploy/ship-images.sh --dry-run       # print what would run, change nothing
#
# Target settings come from deploy/ship.env (copy deploy/ship.env.example).
# The VPN to the Local server must be up (systemd: openvpn-client@goldenhub).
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
TUNNEL_PORT="${TUNNEL_PORT:-15000}"   # this server's end of the SSH tunnel to the registry
REMOTE_REG="127.0.0.1:5000"           # the registry as the Local server itself sees it
PUSH_REG="localhost:$TUNNEL_PORT"     # the same registry as seen from here, via the tunnel
REGISTRY_IMAGE="registry:2"
BASE_IMAGES=(mariadb:11 tecnativa/docker-socket-proxy:latest)
SERVICES=(app nms web freeradius golden-jobs)   # compose service names; image of golden-jobs is golden/jobs

BUILD=1 PUSH=1 DRY=0 JOBS=0 TAG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --skip-build)  BUILD=0 ;;
    --tag)         TAG="$2"; BUILD=0; PUSH=0; shift ;;
    --enable-jobs) JOBS=1 ;;
    --dry-run)     DRY=1 ;;
    -h|--help)     sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done
TAG="${TAG:-$(git rev-parse --short=10 HEAD)}"

CTL="/tmp/ship-golden-$$.sock"
SSH=(ssh -p "$LOCAL_PORT" -o ConnectTimeout=15 -o ServerAliveInterval=30
     -o ControlMaster=auto -o ControlPath="$CTL" -o ControlPersist=10m "$LOCAL_USER@$LOCAL_HOST")
COMPOSE="docker compose -f docker-compose.local.yml -f docker-compose.nexus.yml"

run()  { echo "+ $*"; [ "$DRY" = 1 ] || "$@"; }
rsh()  { echo "+ [local server] $1"; [ "$DRY" = 1 ] || "${SSH[@]}" "$1"; }
step() { printf '\n== %s\n' "$*"; }
cleanup() { "${SSH[@]}" -O exit >/dev/null 2>&1 || true; }
trap cleanup EXIT

step "1/7 Reach $LOCAL_USER@$LOCAL_HOST (VPN must be up)"
rsh "docker info >/dev/null && mkdir -p '$LOCAL_DIR/docker/mariadb' '$LOCAL_DIR/vpn' '$LOCAL_DIR/registry' && echo ok"

step "2/7 Registry on the Local server (127.0.0.1:5000 only)"
if [ "$DRY" = 1 ] || ! "${SSH[@]}" "docker image inspect $REGISTRY_IMAGE >/dev/null 2>&1"; then
  echo "+ docker save $REGISTRY_IMAGE | gzip | ssh ... docker load   (first time only, ~10 MB)"
  if [ "$DRY" != 1 ]; then
    docker image inspect "$REGISTRY_IMAGE" >/dev/null 2>&1 || docker pull -q "$REGISTRY_IMAGE"
    docker save "$REGISTRY_IMAGE" | gzip | "${SSH[@]}" "gunzip | docker load"
  fi
fi
rsh "docker inspect -f '{{.State.Running}}' golden-registry 2>/dev/null | grep -q true || \
  { docker rm -f golden-registry >/dev/null 2>&1; docker run -d --name golden-registry --restart unless-stopped \
      -p 127.0.0.1:5000:5000 -v '$LOCAL_DIR/registry':/var/lib/registry $REGISTRY_IMAGE >/dev/null; }; echo registry up"

if [ "$BUILD" = 1 ]; then
  [ -z "$(git status --porcelain)" ] || echo "WARNING: uncommitted changes will be baked into tag $TAG"
  step "3/7 Build images (tag $TAG)"
  run env REGISTRY="$PUSH_REG" TAG="$TAG" DOCKER_BUILDKIT=1 $COMPOSE build "${SERVICES[@]}"
else
  step "3/7 Build skipped (tag $TAG)"
fi

if [ "$PUSH" = 1 ]; then
  step "4/7 Push changed layers through an SSH tunnel ($PUSH_REG -> $REMOTE_REG)"
  run "${SSH[@]}" -O forward -L "127.0.0.1:$TUNNEL_PORT:$REMOTE_REG"
  for s in "${SERVICES[@]}"; do
    img="$PUSH_REG/golden/${s#golden-}:$TAG"
    [ "$DRY" = 1 ] || docker image inspect "$img" >/dev/null 2>&1 \
      || { echo "Image $img not built (run without --skip-build)" >&2; exit 1; }
    run docker push -q "$img"
  done
  for b in "${BASE_IMAGES[@]}"; do          # unchanged base images: pushed once, then only checked
    [ "$DRY" = 1 ] || docker image inspect "$b" >/dev/null 2>&1 || docker pull -q "$b"
    run docker tag "$b" "$PUSH_REG/base/$b"
    run docker push -q "$PUSH_REG/base/$b"
  done
  run "${SSH[@]}" -O cancel -L "127.0.0.1:$TUNNEL_PORT:$REMOTE_REG"
else
  step "4/7 Push skipped: using tag $TAG already in the Local registry"
fi

step "5/7 Copy compose files"
# On the Local server they become docker-compose.yml + docker-compose.override.yml,
# the two names `docker compose` reads by itself, so plain `docker compose ps`,
# `logs`, `restart` work there with no -f flags.
run rsync -a -e "ssh -p $LOCAL_PORT -o ControlPath=$CTL" \
  docker-compose.local.yml "$LOCAL_USER@$LOCAL_HOST:$LOCAL_DIR/docker-compose.yml"
run rsync -a -e "ssh -p $LOCAL_PORT -o ControlPath=$CTL" \
  docker-compose.nexus.yml "$LOCAL_USER@$LOCAL_HOST:$LOCAL_DIR/docker-compose.override.yml"
run rsync -a -e "ssh -p $LOCAL_PORT -o ControlPath=$CTL" \
  --chmod=Da+rx,Fa+r docker/mariadb/initdb.local "$LOCAL_USER@$LOCAL_HOST:$LOCAL_DIR/docker/mariadb/"
run rsync -a -e "ssh -p $LOCAL_PORT -o ControlPath=$CTL" \
  --chmod=Da+rx,Fa+r docker/mariadb/conf.d "$LOCAL_USER@$LOCAL_HOST:$LOCAL_DIR/docker/mariadb/"

step "6/7 Pull from the Local registry and start"
PROFILE=""; [ "$JOBS" = 1 ] && PROFILE="--profile jobs"
UPFLAGS=""; [ "$JOBS" = 1 ] && UPFLAGS="--jobs"
RETAG=""; for b in "${BASE_IMAGES[@]}"; do
  RETAG+="docker image inspect $b >/dev/null 2>&1 || { docker pull -q $REMOTE_REG/base/$b && docker tag $REMOTE_REG/base/$b $b; }; "
done
# Once the HA tooling is installed on the Local server, its deploy-up.sh starts the stack: database first,
# then the role guard decides (a node that is not primary, or is frozen, gets only its database; exit 4). Without it
# (pre-HA, exit 3) the stack starts as before. Runs as root (sudo -n for a non-root LOCAL_USER).
# Before the migration Local is not run by HA: HA_DEPLOY_UP=off in ship.env starts it as before (runbook 1.15).
HA_UP="${HA_DEPLOY_UP:-/opt/golden-ha/deploy/ha/deploy-up.sh}"
if [ "$HA_UP" = off ]; then echo "pre-migration: HA_DEPLOY_UP=off, starting the Local stack as before (no deploy-up.sh)"; HA_UP=""; fi
rc=0
rsh "set -e; cd '$LOCAL_DIR'
  [ -f .env ] || { echo 'No .env in $LOCAL_DIR: copy it there first (see the Deployment Guide)' >&2; exit 1; }
  $RETAG
  rm -f docker-compose.local.yml docker-compose.nexus.yml
  # Pin the running tag in .env so manual docker compose commands use it too.
  sed -i -E '/^(REGISTRY|TAG)=/d' .env
  printf 'REGISTRY=%s\\nTAG=%s\\n' '$REMOTE_REG' '$TAG' >> .env
  docker compose $PROFILE pull -q ${SERVICES[*]}
  up=3
  if [ -n '$HA_UP' ] && [ -e '$HA_UP' ]; then
    S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n'
    up=0; \$S '$HA_UP' $UPFLAGS --expect-dir '$LOCAL_DIR' || up=\$?
  fi
  case \$up in
    0) ;;
    3) docker compose $PROFILE up -d --no-build --pull never --remove-orphans ;;
    4) echo 'HA role is not primary on the Local server (or it is frozen): only its database was started'; exit 10 ;;
    *) echo \"deploy-up.sh failed (exit \$up): stack not started\" >&2; exit 1 ;;
  esac" || rc=$?
if [ "$rc" = 10 ]; then
  "${SSH[@]}" "echo '$TAG' > '$LOCAL_DIR/.deployed_tag'"
  echo "Deployed $TAG (images only: the Local server is not primary or is frozen, the app is not started)."
  exit 0
fi
[ "$rc" = 0 ] || exit "$rc"

step "7/7 Wait for the app to be healthy"
if [ "$DRY" = 1 ]; then echo "+ (poll airlink-backend-golden health)"; exit 0; fi
for _ in $(seq 1 120); do
  s=$("${SSH[@]}" "docker inspect -f '{{.State.Health.Status}}' airlink-backend-golden 2>/dev/null" || true)
  if [ "$s" = healthy ]; then
    PREV=$("${SSH[@]}" "cat '$LOCAL_DIR/.deployed_tag' 2>/dev/null || echo none")
    "${SSH[@]}" "echo '$TAG' > '$LOCAL_DIR/.deployed_tag'"
    if [ "$PREV" = none ] || [ "$PREV" = "$TAG" ]; then echo "Deployed $TAG."
    else echo "Deployed $TAG (previous: $PREV). Roll back with: deploy/ship-images.sh --tag $PREV"; fi
    exit 0
  fi
  sleep 5
done
echo "App not healthy after 10 minutes. On the Local server: cd $LOCAL_DIR && docker logs airlink-backend-golden" >&2
exit 1
