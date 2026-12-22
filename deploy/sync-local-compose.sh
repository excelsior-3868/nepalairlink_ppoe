#!/usr/bin/env bash
# Copy the compose files and the MariaDB config from this checkout to the
# Local server. deploy/build-push.sh runs this as its last step. Images do not travel this way: build them with
# deploy/build-push.sh, then set IMAGE_VERSION in the Local server's .env and
# run `docker compose up -d` there (it pulls from this server's registry
# through the golden-link tunnel).
#
#   deploy/sync-local-compose.sh            # copy, change nothing else
#   deploy/sync-local-compose.sh --dry-run  # print what would be copied
#
# Target settings come from deploy/local.env (copy deploy/local.env.example);
# an older deploy/ship.env is still read if local.env does not exist.
# Copying starts and restarts nothing on the Local server.
set -euo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
cd "$ROOT"

CONF="${LOCAL_ENV:-}"
if [ -z "$CONF" ]; then
  CONF="$ROOT/deploy/local.env"
  [ -f "$CONF" ] || [ ! -f "$ROOT/deploy/ship.env" ] || CONF="$ROOT/deploy/ship.env"
fi
[ -f "$CONF" ] || { echo "Missing $CONF (copy deploy/local.env.example and fill it in)" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONF"
: "${LOCAL_HOST:?set LOCAL_HOST in $CONF}" "${LOCAL_USER:?set LOCAL_USER in $CONF}"
LOCAL_PORT="${LOCAL_PORT:-22}"
LOCAL_DIR="${LOCAL_DIR:-/data/golden_billing}"

DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

DEST="$LOCAL_USER@$LOCAL_HOST"
RSH="ssh -p $LOCAL_PORT -o ConnectTimeout=15"
run() { echo "+ $*"; [ "$DRY" = 1 ] || "$@"; }

run $RSH "$DEST" "mkdir -p '$LOCAL_DIR/docker/mariadb'"
run rsync -e "$RSH" -a docker-compose.local.yml "$DEST:$LOCAL_DIR/docker-compose.yml"
run rsync -e "$RSH" -a docker-compose.nexus.yml "$DEST:$LOCAL_DIR/docker-compose.override.yml"
run rsync -e "$RSH" -a --chmod=Da+rx,Fa+r docker/mariadb/initdb.local "$DEST:$LOCAL_DIR/docker/mariadb/"
run rsync -e "$RSH" -a --chmod=Da+rx,Fa+r docker/mariadb/conf.d "$DEST:$LOCAL_DIR/docker/mariadb/"

[ -n "${SYNC_QUIET:-}" ] && exit 0
echo
echo "Copied. On the Local server: set IMAGE_VERSION in $LOCAL_DIR/.env, then"
echo "  cd $LOCAL_DIR && docker compose pull app nms web freeradius && docker compose up -d --no-deps app nms web freeradius"
