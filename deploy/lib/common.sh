# Shared helpers for deploy/install.sh. Sourced, never executed.

# Repo root = two levels above deploy/lib (resolved through symlinks).
INSTALL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." && pwd)"

DRY_RUN=0; ENABLE_JOBS=0; FORCE_RESTORE=0; DB_DUMP=""; DB_FROM_DRIVE=0
SECRETS_FILE=""; VPN_FILE=""; RADIUS_CLIENTS_FILE=""; RCLONE_CONF=""; ONLY=""; RCLONE_REMOTE=""

log() { echo "[$(date '+%F %T')] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# env_get KEY: value of KEY in $INSTALL_DIR/.env (empty if unset).
env_get() { grep -E "^$1=" "$INSTALL_DIR/.env" 2>/dev/null | head -1 | cut -d= -f2- || true; }
# env_need KEY: same, but stops naming the setting when it is missing. Tenant names are never guessed.
env_need() {
  local v; v="$(env_get "$1")"
  [ -n "$v" ] || die "missing setting $1 in $INSTALL_DIR/.env: add it to the --secrets file (see deploy/env-examples/)"
  printf '%s' "$v"
}

# Every side-effecting command goes through run so --dry-run can print it.
run() {
  if [ "$DRY_RUN" = 1 ]; then echo "+ $*"; return 0; fi
  "$@"
}

usage() {
  cat <<'U'
Usage: deploy/install.sh [options]
  --dry-run                 print what would run, change nothing
  --secrets FILE            .env values (see deploy/secrets.example.env)
  --db-dump FILE            restore this .sql / .sql.gz dump
  --db-from-drive           restore newest dump from Google Drive (rclone)
  --force-restore           restore even if the database already has data
  --vpn-file FILE           OpenVPN profile for NMS -> vpn/olt.ovpn
  --radius-clients FILE     the tenant clients file (RADIUS_CLIENTS_CONF_NAME) exported from the live server
  --rclone-conf FILE        rclone.conf for Drive backups
  --rclone-remote NAME      rclone remote for backups / --db-from-drive (default gdrive)
  --enable-jobs             also start queue + scheduler and the NMS OpenVPN tunnel
  --only STEP[,STEP]        run only the named steps
U
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --enable-jobs) ENABLE_JOBS=1 ;;
      --force-restore) FORCE_RESTORE=1 ;;
      --db-from-drive) DB_FROM_DRIVE=1 ;;
      --db-dump|--secrets|--vpn-file|--radius-clients|--rclone-conf|--rclone-remote|--only)
        [ $# -ge 2 ] || die "$1 needs a value"
        case "$1" in
          --db-dump) DB_DUMP="$2" ;; --secrets) SECRETS_FILE="$2" ;;
          --vpn-file) VPN_FILE="$2" ;; --radius-clients) RADIUS_CLIENTS_FILE="$2" ;;
          --rclone-conf) RCLONE_CONF="$2" ;; --rclone-remote) RCLONE_REMOTE="$2" ;; --only) ONLY="$2" ;;
        esac
        shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "unknown option: $1" ;;
    esac
    shift
  done
}

show_context() {
  log "INSTALL_DIR=$INSTALL_DIR DRY_RUN=$DRY_RUN ENABLE_JOBS=$ENABLE_JOBS"
}

preflight() {
  local euid="${PREFLIGHT_EUID:-$EUID}" osr="${OS_RELEASE_FILE:-/etc/os-release}"
  local ss="${SS_CMD:-ss}" min_gb="${PREFLIGHT_MIN_GB:-10}"

  if [ "$euid" != 0 ]; then
    if [ "$DRY_RUN" = 1 ]; then log "warning: not root (fine for --dry-run)"; else die "must run as root"; fi
  fi

  local id="" ver=""
  if [ -r "$osr" ]; then id="$(. "$osr"; echo "${ID:-}")"; ver="$(. "$osr"; echo "${VERSION_ID:-}")"; fi
  case "$id:$ver" in
    ubuntu:22.04|ubuntu:24.04) ;;
    *) die "unsupported OS '${id:-unknown} ${ver}': Ubuntu 22.04 or 24.04 required" ;;
  esac

  _foreign_stack_guard
  local_compose_files >/dev/null \
    || die "docker-compose.local.yml not found in $INSTALL_DIR (nor a docker-compose.yml of project $LOCAL_PROJECT, as deploy/sync-local-compose.sh leaves it): run install.sh from the cloned repo or the Local compose directory"

  local free_gb
  free_gb="$(df -Pk "$INSTALL_DIR" | awk 'NR==2{printf "%d", $4/1024/1024}')"
  [ "${free_gb:-0}" -ge "$min_gb" ] || die "not enough disk: ${free_gb} GB free in $INSTALL_DIR, need ${min_gb} GB"

  if _own_stack_running; then
    log "this host's Golden stack is already running: skipping the free-port check (re-run)"
  else
    local listing; listing="$("$ss" -lntuH 2>/dev/null || "$ss" -lntu 2>/dev/null || true)"
    local spec port proto rows
    for spec in tcp:80 udp:1812 udp:1813; do
      proto="${spec%%:*}"; port="${spec##*:}"
      rows="$(awk -v p="$proto" '$1==p' <<<"$listing")"   # no pipe into grep -q: SIGPIPE + pipefail
      if grep -Eq "[:.]${port}[[:space:]]" <<<"$rows"; then
        die "port ${port}/${proto} is already in use: stop whatever is listening before installing"
      fi
    done
  fi
  log "preflight ok"
}

# write_file PATH MODE  — content on stdin. Dry-run only reports.
write_file() {
  local path="$1" mode="$2"
  if [ "$DRY_RUN" = 1 ]; then cat >/dev/null; echo "+ write $path (mode $mode)"; return 0; fi
  local tmp; tmp="$(umask 077; mktemp "$path.XXXXXX")"
  cat > "$tmp"; chmod "$mode" "$tmp"; mv "$tmp" "$path"
}

LOCAL_PROJECT="airlink3-golden-local"

# local_compose_files: the Local stack's compose files, one absolute path per line.
#  - a cloned repo: docker-compose.local.yml;
#  - a server fed by deploy/sync-local-compose.sh: that file renamed to docker-compose.yml (+ docker-compose.override.yml),
#    accepted only when its top-level name is $LOCAL_PROJECT (the repo's own docker-compose.yml is another stack).
# Exit 1 when neither is there (the docker-compose.local.yml path is still printed, for dry-run output).
local_compose_files() {
  if [ -f "$INSTALL_DIR/docker-compose.local.yml" ]; then echo "$INSTALL_DIR/docker-compose.local.yml"; return 0; fi
  local f="$INSTALL_DIR/docker-compose.yml"
  if [ -f "$f" ] && grep -Eq "^name:[[:space:]]*['\"]?$LOCAL_PROJECT['\"]?[[:space:]]*(#.*)?$" "$f"; then
    echo "$f"
    [ -f "$INSTALL_DIR/docker-compose.override.yml" ] && echo "$INSTALL_DIR/docker-compose.override.yml"
    return 0
  fi
  echo "$INSTALL_DIR/docker-compose.local.yml"
  return 1
}

# local_compose_args: "-f FILE" pairs for local_compose_files, as one line (paths have no spaces here).
local_compose_args() {
  local f out=""
  while IFS= read -r f; do out="$out -f $f"; done < <(local_compose_files || true)
  echo "${out# }"
}

_own_stack_running() {
  command -v docker >/dev/null 2>&1 || return 1
  [ -n "$(docker ps -q --filter "label=com.docker.compose.project=$LOCAL_PROJECT" 2>/dev/null)" ]
}

# The Local stack reuses the live server's container names. If one of them exists but was
# not created by this stack, this is probably the live host: refuse before touching anything.
_foreign_stack_guard() {
  command -v docker >/dev/null 2>&1 || return 0
  local c proj
  for c in airlink-mariadb-golden airlink-backend-golden airlink-nms-golden airlink-frontend-golden; do
    proj="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c" 2>/dev/null)" || continue
    [ "$proj" = "$LOCAL_PROJECT" ] || die "container $c already exists and belongs to another stack (compose project '${proj:-none}'): this looks like the live server, refusing to continue"
  done
}
