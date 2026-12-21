#!/usr/bin/env bash
# golden-jobs image check on the Local server (host Python 3.14 has no telnetlib; the image must).
#   bash deploy/ha/it/run-on-local.sh deploy/ha/it/jobs-image.sh --image golden-ha-itest/jobs:<tag>
set -euo pipefail
IMG="${IT_JOBS_IMAGE:-}"
if [ -z "$IMG" ]; then for i in ${IT_IMAGES:-}; do case "$i" in *jobs*) IMG="$i"; break;; esac; done; fi
[ -n "$IMG" ] || { echo "no jobs image (set IT_JOBS_IMAGE or pass --image)" >&2; exit 2; }
docker run --rm "$IMG" python -W ignore -c "import pymysql, cryptography, telnetlib; print('imports ok')"
docker run --rm "$IMG" supercronic -test /jobs/crontab
echo "ALL OK"
