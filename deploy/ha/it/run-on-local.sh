#!/usr/bin/env bash
# Run an integration script on the Local server (never on the VPS).
#   run-on-local.sh <it-script> [--image <ref>]... [-- <script-arg>...]
# Copies deploy/ha/ and docker/mariadb/conf.d/ (plus any path the script declares with a
# "# IT_COPY: <repo-relative path>" line) to /data/golden_itest/<run-id>/ on `golden-local`,
# loads missing images, runs `bash <it-script>` there with RUN_ID and ITEST_DIR set, streams the
# output (script args after "--" are passed to it; the --image refs are exported as IT_IMAGES), removes the run directory afterwards and exits with the script's status.
set -euo pipefail
HOST="${IT_HOST:-golden-local}"
BASE=/data/golden_itest
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$ROOT"

[ $# -ge 1 ] || { echo "usage: $0 <it-script> [--image <ref>]... [-- <script-arg>...]" >&2; exit 2; }
SCRIPT="$1"; shift
IMAGES=(); ARGS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --image) [ $# -ge 2 ] || { echo "--image needs a value" >&2; exit 2; }; IMAGES+=("$2"); shift ;;
    --) shift; for a in "$@"; do ARGS+=" $(printf '%q' "$a")"; done; break ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
[ -f "$SCRIPT" ] || { echo "no such it-script: $SCRIPT" >&2; exit 2; }
SCRIPT="$(realpath --relative-to="$ROOT" "$SCRIPT")"
case "$SCRIPT" in ../*) echo "it-script must be inside the repo" >&2; exit 2 ;; esac

COPY=(deploy/ha docker/mariadb/conf.d)
while IFS= read -r p; do
  case "$p" in
    ""|/*|*..*|backend*|frontend*) echo "refusing IT_COPY path '$p'" >&2; exit 2 ;;
  esac
  COPY+=("$p")
done < <(sed -n 's/^# IT_COPY: *//p' "$SCRIPT")

RUN_ID="$(date +%s)-$$"
DIR="$BASE/$RUN_ID"
cleanup() { ssh "$HOST" "rm -rf '$DIR'" >/dev/null 2>&1 || true; }
trap cleanup EXIT

ssh "$HOST" "mkdir -p '$DIR'"
tar -c "${COPY[@]}" | ssh "$HOST" "tar -x -C '$DIR' && chmod -R a+rX '$DIR'"

for img in "${IMAGES[@]}"; do
  if ssh "$HOST" "docker image inspect '$img' >/dev/null 2>&1"; then
    echo "image $img already on $HOST"
  else
    echo "shipping image $img to $HOST"
    docker save "$img" | gzip | ssh "$HOST" "gunzip | docker load"
  fi
done

rc=0
ssh "$HOST" "cd '$DIR' && RUN_ID='$RUN_ID' ITEST_DIR='$DIR' PHASE='${PHASE:-pre}' IT_IMAGES='${IMAGES[*]:-}' bash '$SCRIPT'$ARGS" || rc=$?
exit "$rc"
