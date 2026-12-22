#!/usr/bin/env bash
# Runs ON the local server (called by the Jenkins Deploy stage).
# Needs: REGISTRY, IMAGE_VERSION in env; a one-time `docker login $REGISTRY` as the deploy user;
# .env (from deploy/install.sh) in this directory.
set -euo pipefail
cd "$(dirname "$0")"
: "${REGISTRY:?}" "${IMAGE_VERSION:?}"
export REGISTRY IMAGE_VERSION
TAG="$IMAGE_VERSION"
C="docker compose -f docker-compose.local.yml -f docker-compose.nexus.yml"
PREV=$(cat .deployed_tag 2>/dev/null || echo none)
$C pull app nms web freeradius
# With the HA tooling installed, deploy-up.sh starts the stack (database first, then the role guard; a node
# that is not primary, or is frozen, gets only its database: exit 4). Exit 3 = pre-HA: start as before.
HA_UP="${HA_DEPLOY_UP:-/opt/golden-ha/deploy/ha/deploy-up.sh}"
up=3
if [ -e "$HA_UP" ]; then
  S=""; [ "$(id -u)" = 0 ] || S="sudo -n"
  up=0; $S "$HA_UP" --expect-dir "$(pwd)" || up=$?
fi
case "$up" in
  0) ;;
  3) $C up -d --no-build --remove-orphans ;;
  4) echo "$TAG" > .deployed_tag; echo "deployed $TAG (images only: this node is not primary or is frozen, the app is not started)"; exit 0 ;;
  *) echo "deploy-up.sh failed (exit $up): stack not started" >&2; exit 1 ;;
esac
for i in $(seq 1 30); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' airlink-backend-golden 2>/dev/null)" = healthy ] && { echo "$TAG" > .deployed_tag; echo "deployed $TAG (was $PREV)"; exit 0; }
  sleep 5
done
echo "app not healthy after deploy of $TAG; previous was $PREV. Roll back: REGISTRY=$REGISTRY IMAGE_VERSION=$PREV bash deploy.sh" >&2
exit 1
