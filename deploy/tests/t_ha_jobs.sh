# Tests for Task 7: ovpn-health.sh, backup without rclone, golden-jobs crontab, Local cron, python env handling.
HEALTH="$REPO_ROOT/deploy/ha/ovpn-health.sh"

_health_env() { # role
  export HA_DIR="$TMP/ha"; mkdir -p "$HA_DIR" "$TMP/bin" "$TMP/state"
  cat > "$TMP/ha.env" <<EOT
HA_SITE=vps
HA_DIR=$HA_DIR
COMPOSE_DIR=$TMP/compose
DB_CONTAINER=golden-db
RADIUS_CONTAINER=golden-radius
MT_URL=https://10.0.0.1
MT_USER=ha
MT_PASS=secret
MT_PINNED_KEY=abc123
EOT
  _ha_compose_fixture
  [ -n "${1:-}" ] && echo "$1" > "$HA_DIR/role"
  export HA_ENV="$TMP/ha.env" STATE_DIR="$TMP/state" MSS_CLAMP_SCRIPT="$TMP/bin/clamp.sh"
  printf '#!/bin/sh\necho clamp >> "$TMP/clamp.log"\n' > "$TMP/bin/clamp.sh"; chmod +x "$TMP/bin/clamp.sh"
  # nsenter stub: `ip link show tun0` succeeds; every ping is recorded and fails.
  cat > "$TMP/bin/nsenter" <<'EOT'
#!/bin/sh
echo "$*" >> "$TMP/nsenter.log"
case "$*" in *ping*) exit 1;; esac
exit 0
EOT
  printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/logger"; chmod +x "$TMP/bin/nsenter" "$TMP/bin/logger"
  echo 4242 > "$TMP/stub.docker.out"
  export PATH="$TMP/bin:$PATH"; use_stubs
}

test_ovpn_health_noop_when_not_primary() {
  _health_env secondary
  bash "$HEALTH"
  [ ! -e "$TMP/calls.log" ] && [ ! -e "$TMP/nsenter.log" ]
}
test_ovpn_health_noop_when_role_unknown() {
  _health_env ""
  bash "$HEALTH"
  [ ! -e "$TMP/calls.log" ] && [ ! -e "$TMP/nsenter.log" ]
}
test_ovpn_health_pings_all_configured_olts() {
  _health_env primary
  bash "$HEALTH"
  assert_eq "$(grep -c ping "$TMP/nsenter.log")" 6
  for ip in 172.16.16.3 172.16.16.4 172.16.16.5 172.16.16.7 172.16.16.8 172.16.16.11; do
    assert_contains "$(cat "$TMP/nsenter.log")" "$ip"
  done
  assert_eq "$(cat "$TMP/state/fails")" 1
  assert_contains "$(cat "$TMP/clamp.log")" clamp
}
test_ovpn_health_honours_olt_ips_and_container() {
  _health_env primary
  OLT_IPS="10.9.9.9" NMS_CONTAINER=my-nms bash "$HEALTH"
  assert_eq "$(grep -c ping "$TMP/nsenter.log")" 1
  assert_contains "$(cat "$TMP/calls.log")" "inspect my-nms"
}
test_ovpn_health_restarts_after_4_failures_then_cooldown() {
  _health_env primary
  echo 3 > "$TMP/state/fails"
  bash "$HEALTH"
  assert_contains "$(cat "$TMP/calls.log")" "restart airlink-nms-golden"
  echo 3 > "$TMP/state/fails"; : > "$TMP/calls.log"
  bash "$HEALTH"
  assert_not_contains "$(cat "$TMP/calls.log")" "restart airlink-nms-golden"
}
test_ovpn_health_ok_resets_fails() {
  _health_env primary
  printf '#!/bin/sh\ncase "$*" in *ping*) exit 0;; esac\nexit 0\n' > "$TMP/bin/nsenter"
  echo 2 > "$TMP/state/fails"
  bash "$HEALTH"
  assert_eq "$(cat "$TMP/state/fails")" 0
}

test_backup_without_rclone_exits_zero() {
  (
    mkdir -p "$TMP/bin"; export BACKUP_DIR="$TMP/bk" PATH="$TMP/bin:$PATH"
    printf '#!/bin/sh\nhead -c 4000 /dev/urandom | base64\n' > "$TMP/bin/docker"; chmod +x "$TMP/bin/docker"
    printf '#!/bin/sh\necho rclone-called >> "$TMP/rclone.log"\nexit 0\n' > "$TMP/bin/rclone"; chmod +x "$TMP/bin/rclone"
    TMP="$TMP" RCLONE_REMOTE="" RETENTION_DAYS=14 bash "$REPO_ROOT/deploy/backup-golden-db.sh"
    ls "$TMP/bk"/airlink_golden_*.sql.gz >/dev/null
    [ ! -e "$TMP/rclone.log" ]
  )
}

test_jobs_crontab_has_both_jobs_in_kathmandu() {
  c="$(cat "$REPO_ROOT/docker/jobs/crontab")"
  assert_contains "$c" "CRON_TZ=Asia/Kathmandu"
  assert_contains "$c" "*/5 * * * * python /jobs/correlate_cpe_serials.py"
  assert_contains "$c" "0 * * * * python /jobs/sync_ont_optical.py"
}
test_jobs_dockerfile_pins_supercronic_by_sha() {
  d="$(cat "$REPO_ROOT/docker/jobs/Dockerfile")"
  assert_contains "$d" "FROM python:3.12-slim"
  assert_contains "$d" "SUPERCRONIC_SHA256="
  assert_contains "$d" "sha256sum -c"
  grep -qE '^pymysql==' "$REPO_ROOT/docker/jobs/requirements.txt"
  grep -qE '^cryptography==' "$REPO_ROOT/docker/jobs/requirements.txt"
}

test_cron_local_has_no_host_python_jobs() {
  _load_ops; ENABLE_JOBS=1; export CRON_DIR="$TMP"; DRY_RUN=0; install_cron
  assert_eq "$(grep -c 'python' "$TMP/airlink-golden")" 0
  c="$(cat "$TMP/airlink-golden")"
  assert_contains "$c" "BACKUP_DIR=/data/backups/golden RETENTION_DAYS=14"
}

# --- python job env handling (fake pymysql/cryptography; no network, no OLT) ---
_py_stub() {
  mkdir -p "$TMP/py/cryptography/hazmat/primitives/ciphers" "$TMP/bin"
  : > "$TMP/py/cryptography/__init__.py"; : > "$TMP/py/cryptography/hazmat/__init__.py"
  : > "$TMP/py/cryptography/hazmat/primitives/__init__.py"; : > "$TMP/py/cryptography/hazmat/primitives/ciphers/__init__.py"
  echo "class AESGCM: pass" > "$TMP/py/cryptography/hazmat/primitives/ciphers/aead.py"
  cat > "$TMP/py/pymysql.py" <<'EOT'
import os
class cursors: DictCursor = object
def connect(**kw):
    open(os.environ["TMP"] + "/connect.log", "a").write(kw["host"] + "\n")
    raise SystemExit(0)
EOT
  printf '#!/bin/sh\necho docker >> "$TMP/docker.called"\nexit 1\n' > "$TMP/bin/docker"; chmod +x "$TMP/bin/docker"
}
_run_job() { # script [env...]
  local s="$1"; shift
  ( cd "$TMP" && env -i PATH="$TMP/bin:/usr/bin:/bin" TMP="$TMP" PYTHONPATH="$TMP/py" GOLDEN_JOBS_IN_NMS_NETNS=1 "$@" \
      python3 -I -c "import sys,runpy; sys.path.insert(0,'$TMP/py'); sys.argv=['$s']; runpy.run_path('$REPO_ROOT/$s', run_name='__main__')" )
}
test_jobs_python_uses_goldendb_host_and_skips_nsenter() {
  _py_stub
  for s in correlate_cpe_serials.py scripts/sync_ont_optical.py; do
    rm -f "$TMP/connect.log"
    _run_job "$s" GOLDEN_DB_HOST=10.1.2.3
    assert_eq "$(head -1 "$TMP/connect.log")" 10.1.2.3 "($s)"
  done
  [ ! -e "$TMP/docker.called" ]
}
test_jobs_python_default_db_host() {
  _py_stub
  for s in correlate_cpe_serials.py scripts/sync_ont_optical.py; do
    rm -f "$TMP/connect.log"
    _run_job "$s"
    assert_eq "$(head -1 "$TMP/connect.log")" 172.21.0.2 "($s)"
  done
}

test_compose_golden_jobs_service() {
  _dummy_env
  for f in docker-compose.local.yml docker-compose.golden.yml; do
    out="$(docker compose -f "$REPO_ROOT/$f" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" --profile jobs config)"
    j="$(sed -n '/^  golden-jobs:/,/^  [a-z-]*:$/p' <<<"$out")"
    assert_contains "$j" "network_mode: service:nms" "($f)"
    assert_contains "$j" "restart: \"no\"" "($f)"
    assert_contains "$j" 'GOLDEN_JOBS_IN_NMS_NETNS: "1"' "($f)"
    assert_not_contains "$(docker compose -f "$REPO_ROOT/$f" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" config --services)" golden-jobs "($f)"
  done
}

# --- radacct-retention.sh: detail files are one per day per NAS, so gzip + age out instead of logrotate ---
RET="$REPO_ROOT/deploy/ha/radacct-retention.sh"
_radacct_tree() {
  export HA_ENV="$TMP/no-ha.env"          # never the host's /etc/golden-ha/ha.env
  export RADACCT_DIR="$TMP/radacct"
  mkdir -p "$RADACCT_DIR"/{10.0.0.1,192.168.5.9,golden-buffer,notanip}
  for d in 10.0.0.1 192.168.5.9 golden-buffer notanip; do
    echo n > "$RADACCT_DIR/$d/detail-new"
    echo o > "$RADACCT_DIR/$d/detail-old"; touch -d '3 days ago' "$RADACCT_DIR/$d/detail-old"
    echo v > "$RADACCT_DIR/$d/detail-ancient"; touch -d '40 days ago' "$RADACCT_DIR/$d/detail-ancient"
    echo z | gzip > "$RADACCT_DIR/$d/detail-oldgz.gz"; touch -d '45 days ago' "$RADACCT_DIR/$d/detail-oldgz.gz"
  done
}
test_radacct_gzips_files_older_than_a_day() {
  _radacct_tree; bash "$RET"
  [ -f "$RADACCT_DIR/10.0.0.1/detail-old.gz" ] && [ ! -e "$RADACCT_DIR/10.0.0.1/detail-old" ]
  [ -f "$RADACCT_DIR/10.0.0.1/detail-new" ]
  assert_eq "$(zcat "$RADACCT_DIR/10.0.0.1/detail-old.gz")" o
}
test_radacct_deletes_older_than_retention() {
  _radacct_tree; bash "$RET"
  [ ! -e "$RADACCT_DIR/10.0.0.1/detail-ancient" ] && [ ! -e "$RADACCT_DIR/10.0.0.1/detail-ancient.gz" ]
  [ ! -e "$RADACCT_DIR/192.168.5.9/detail-oldgz.gz" ]
  [ -f "$RADACCT_DIR/192.168.5.9/detail-old.gz" ]
  RETENTION_DAYS=2 bash "$RET"; [ ! -e "$RADACCT_DIR/10.0.0.1/detail-old.gz" ]
}
test_radacct_never_touches_golden_buffer() {
  _radacct_tree; bash "$RET"
  for f in detail-new detail-old detail-ancient detail-oldgz.gz; do [ -f "$RADACCT_DIR/golden-buffer/$f" ]; done
}
test_radacct_skips_non_ip_dirs() {
  _radacct_tree; bash "$RET"
  for f in detail-new detail-old detail-ancient detail-oldgz.gz; do [ -f "$RADACCT_DIR/notanip/$f" ]; done
}
test_radacct_idempotent() {
  _radacct_tree; bash "$RET"
  before="$(cd "$RADACCT_DIR" && find . -type f | sort)"; out="$(bash "$RET")"
  assert_eq "$(cd "$RADACCT_DIR" && find . -type f | sort)" "$before"
  assert_contains "$out" "gzipped 0"; assert_contains "$out" "deleted 0"
}
test_radacct_refuses_on_vps() {
  _radacct_tree
  printf 'HA_SITE=vps\n' > "$TMP/vps.env"
  rc=0; out="$(HA_ENV="$TMP/vps.env" bash "$RET" 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "refusing"
  [ -f "$RADACCT_DIR/10.0.0.1/detail-ancient" ] && [ -f "$RADACCT_DIR/10.0.0.1/detail-old" ]
}
test_radacct_default_dir_is_the_local_radius_logs_volume() {
  export HA_ENV="$TMP/no-ha.env"; unset RADACCT_DIR
  mkdir -p "$TMP/vol/radacct/10.0.0.1" "$TMP/bin"
  echo v > "$TMP/vol/radacct/10.0.0.1/detail-ancient"; touch -d '40 days ago' "$TMP/vol/radacct/10.0.0.1/detail-ancient"
  printf '#!/usr/bin/env bash\necho "docker $*" >> "$TMP/calls.log"\n[ "$*" = "volume inspect -f {{.Mountpoint}} airlink3-golden-local_radius_logs" ] && echo "$TMP/vol"\nexit 0\n' > "$TMP/bin/docker"
  chmod +x "$TMP/bin/docker"
  out="$(PATH="$TMP/bin:$PATH" bash "$RET")"
  assert_contains "$out" "dir $TMP/vol/radacct"
  [ ! -e "$TMP/vol/radacct/10.0.0.1/detail-ancient" ]
  # no such volume (e.g. the VPS): nothing to do
  out="$(PATH="$TMP/bin:$PATH" RADACCT_VOLUME=missing bash "$RET")"
  assert_contains "$out" "volume missing not found"
  # the volume is the Local stack's radius_logs, mounted at /var/log/freeradius in its freeradius
  grep -q -- '- radius_logs:/var/log/freeradius' "$REPO_ROOT/docker-compose.local.yml"
  grep -q '^name: airlink3-golden-local' "$REPO_ROOT/docker-compose.local.yml"
}
