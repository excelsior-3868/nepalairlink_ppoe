#!/usr/bin/env bash
# Build the Golden images on THIS server (the VPS), stamp the version into them and push them to the private
# registry on THIS server (127.0.0.1:5000, never public). Then copy the compose files to the Local server
# (deploy/sync-local-compose.sh: files only). Nothing on Local is pulled, started or restarted: it pulls itself.
#
#   ./build-push.sh                                   # asks: first release v1.0.1, then Patch / Minor / Major
#   deploy/build-push.sh --version v1.2.0             # no questions: tag the commit v1.2.0 in git, build, push
#   deploy/build-push.sh --dry-run                    # print what would run, change nothing (asks too)
#   deploy/build-push.sh --no-sync                    # skip copying the compose files to Local
#
# Then on the Local server, in /data/golden_billing/.env:   IMAGE_VERSION=v1.2.0
# and `docker compose up -d` pulls that version through the golden-link tunnel (REGISTRY=127.0.0.1:5001).
# Roll back the same way: set the previous IMAGE_VERSION and `docker compose up -d`.
# If the compose copy fails (Local unreachable), the images are still pushed: exit 3, rerun
# deploy/sync-local-compose.sh on its own.
#
# Versions are vMAJOR.MINOR.PATCH, higher than the last v-tag. The same version again is allowed only on the
# commit it already tags (a re-push after a failed push). The working tree must be clean: the version must
# name exactly the code in the images.
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="${BUILD_PUSH_ROOT:-$(cd "$HERE/.." && pwd)}"
cd "$ROOT"

REG="127.0.0.1:5000"                                  # the registry, as this server sees it
REG_DIR="${REGISTRY_DIR:-/var/lib/golden-registry}"   # its storage on this server
REGISTRY_IMAGE="registry:2"
SERVICES=(app nms web freeradius golden-jobs)         # compose services; golden-jobs is image golden/jobs
COMPOSE="docker compose -f docker-compose.local.yml -f docker-compose.nexus.yml"

VERSION="" DRY=0 SYNC=1
while [ $# -gt 0 ]; do
  case "$1" in
    --version) [ $# -ge 2 ] || { echo "--version needs a value" >&2; exit 1; }; VERSION="$2"; shift ;;
    --dry-run) DRY=1 ;;
    --no-sync) SYNC=0 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

die()  { echo "build-push: $*" >&2; exit 1; }
run()  { echo "+ $*"; [ "$DRY" = 1 ] || "$@"; }
step() { printf '\n== %s\n' "$*"; }

[ -z "$(git status --porcelain)" ] || die "uncommitted changes: commit them first (the version must name exactly this code)"
LAST="$(git tag -l 'v[0-9]*.[0-9]*.[0-9]*' | sort -V | tail -n1)"

# No --version: ask. Answers come from stdin (a terminal, or piped by a test).
ask() { local a; printf '%s ' "$1" >&2; IFS= read -r a || die "no answer: give --version vX.Y.Z to run without questions"; printf '%s' "$a"; }
yes_or_stop() { case "$(ask "$1 [y/N]")" in y|Y|yes|YES) ;; *) die "cancelled, nothing changed" ;; esac; }
if [ -z "$VERSION" ]; then
  HERE_TAG="$(git tag -l 'v[0-9]*.[0-9]*.[0-9]*' --points-at HEAD | sort -V | tail -n1)"
  if [ -n "$HERE_TAG" ]; then
    echo "This commit is already $HERE_TAG." >&2
    yes_or_stop "Build and push $HERE_TAG again?"
    VERSION="$HERE_TAG"
  elif [ -z "$LAST" ]; then
    echo "No version yet: the first one is v1.0.1." >&2
    yes_or_stop "Build and push v1.0.1?"
    VERSION="v1.0.1"
  else
    IFS=. read -r MA MI PA <<<"${LAST#v}"
    cat >&2 <<EOT
Last version: $LAST. What kind of release is this?
  1) Patch  - bug fix or small change        -> v$MA.$MI.$((PA + 1))
  2) Minor  - new feature                    -> v$MA.$((MI + 1)).0
  3) Major  - big or incompatible change     -> v$((MA + 1)).0.0
EOT
    case "$(ask "Choose 1, 2 or 3:")" in
      1) VERSION="v$MA.$MI.$((PA + 1))" ;;
      2) VERSION="v$MA.$((MI + 1)).0" ;;
      3) VERSION="v$((MA + 1)).0.0" ;;
      *) die "no such choice, nothing changed" ;;
    esac
    yes_or_stop "Build and push $VERSION?"
  fi
fi
[[ "$VERSION" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] \
  || die "version must look like v1.2.0 (no leading zeros): '$VERSION'"

COMMIT="$(git rev-parse --short=10 HEAD)"
TAG_NEW=1
if git rev-parse -q --verify "refs/tags/$VERSION" >/dev/null; then
  [ "$(git rev-list -n1 "$VERSION")" = "$(git rev-parse HEAD)" ] \
    || die "$VERSION already exists on another commit ($(git rev-list -n1 --abbrev-commit "$VERSION")): pick a higher version"
  TAG_NEW=0
else
  if [ -n "$LAST" ] && [ "$(printf '%s\n%s\n' "$LAST" "$VERSION" | sort -V | tail -n1)" != "$VERSION" ]; then
    die "$VERSION is not higher than the last version $LAST"
  fi
fi

step "1/5 Version $VERSION on commit $COMMIT"
if [ "$TAG_NEW" = 1 ]; then run git tag -a "$VERSION" -m "Release $VERSION"
else echo "$VERSION already tagged on this commit: re-push"; fi

step "2/5 Registry on this server ($REG only)"
if [ "$DRY" = 1 ] || [ "$(docker inspect -f '{{.State.Running}}' golden-registry 2>/dev/null)" != true ]; then
  run docker rm -f golden-registry || true     # absent the first time
  run docker run -d --name golden-registry --restart unless-stopped -p "$REG:5000" -v "$REG_DIR:/var/lib/registry" "$REGISTRY_IMAGE"
else
  echo "golden-registry running"
fi

step "3/5 Build (IMAGE_VERSION=$VERSION, APP_COMMIT=$COMMIT)"
run env REGISTRY="$REG" IMAGE_VERSION="$VERSION" APP_COMMIT="$COMMIT" DOCKER_BUILDKIT=1 $COMPOSE build "${SERVICES[@]}"

step "4/5 Push to $REG"
for s in "${SERVICES[@]}"; do run docker push "$REG/golden/${s#golden-}:$VERSION"; done

step "5/5 Copy the compose files to the Local server (files only, nothing is started)"
SYNC_RC=0
if [ "$SYNC" = 1 ]; then
  SARGS=(); [ "$DRY" = 1 ] && SARGS=(--dry-run)
  SYNC_QUIET=1 bash "$HERE/sync-local-compose.sh" "${SARGS[@]}" || SYNC_RC=$?
else
  echo "skipped (--no-sync)"
fi

printf '\nPushed %s. On the Local server: set IMAGE_VERSION=%s in /data/golden_billing/.env, then\n' "$VERSION" "$VERSION"
printf '  docker compose pull app nms web freeradius && docker compose up -d --no-deps app nms web freeradius\n'
if [ "$SYNC_RC" != 0 ]; then
  echo "WARNING: the images are pushed, but copying the compose files to Local failed (is golden-link up?)." >&2
  echo "         Fix that, then run: deploy/sync-local-compose.sh" >&2
  exit 3
fi
