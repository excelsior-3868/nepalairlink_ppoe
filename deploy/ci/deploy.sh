#!/usr/bin/env bash
# Runs ON the local server (called by the Jenkins Deploy stage).
# Needs: REGISTRY, TAG in env; a one-time `docker login $REGISTRY` as the deploy user;
# .env (from deploy/install.sh) in this directory.
set -euo pipefail
cd "$(dirname "$0")"
: "${REGISTRY:?}" "${TAG:?}"
export REGISTRY TAG
C="docker compose -f docker-compose.local.yml -f docker-compose.nexus.yml"
PREV=$(cat .deployed_tag 2>/dev/null || echo none)
$C pull app nms web freeradius
$C up -d --no-build --remove-orphans
for i in $(seq 1 30); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' airlink-backend-golden 2>/dev/null)" = healthy ] && { echo "$TAG" > .deployed_tag; echo "deployed $TAG (was $PREV)"; exit 0; }
  sleep 5
done
echo "app not healthy after deploy of $TAG; previous was $PREV. Roll back: REGISTRY=$REGISTRY TAG=$PREV bash deploy.sh" >&2
exit 1
