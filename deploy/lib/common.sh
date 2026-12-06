# Shared helpers for deploy/install.sh. Sourced, never executed.

# Repo root = two levels above deploy/lib (resolved through symlinks).
INSTALL_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." && pwd)"

DRY_RUN=0; ENABLE_JOBS=0; FORCE_RESTORE=0; DB_DUMP=""; DB_FROM_DRIVE=0
SECRETS_FILE=""; VPN_FILE=""; RADIUS_CLIENTS_FILE=""; RCLONE_CONF=""; ONLY=""

log() { echo "[$(date '+%F %T')] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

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
  --radius-clients FILE     clients-golden.conf exported from the live server
  --rclone-conf FILE        rclone.conf for Drive backups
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
      --db-dump|--secrets|--vpn-file|--radius-clients|--rclone-conf|--only)
        [ $# -ge 2 ] || die "$1 needs a value"
        case "$1" in
          --db-dump) DB_DUMP="$2" ;; --secrets) SECRETS_FILE="$2" ;;
          --vpn-file) VPN_FILE="$2" ;; --radius-clients) RADIUS_CLIENTS_FILE="$2" ;;
          --rclone-conf) RCLONE_CONF="$2" ;; --only) ONLY="$2" ;;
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

  [ -f "$INSTALL_DIR/docker-compose.local.yml" ] \
    || die "docker-compose.local.yml not found in $INSTALL_DIR: run install.sh from the cloned repo"

  local free_gb
  free_gb="$(df -Pk "$INSTALL_DIR" | awk 'NR==2{printf "%d", $4/1024/1024}')"
  [ "${free_gb:-0}" -ge "$min_gb" ] || die "not enough disk: ${free_gb} GB free in $INSTALL_DIR, need ${min_gb} GB"

  local listing; listing="$("$ss" -lntuH 2>/dev/null || "$ss" -lntu 2>/dev/null || true)"
  local spec port proto
  for spec in tcp:80 udp:1812 udp:1813; do
    proto="${spec%%:*}"; port="${spec##*:}"
    if echo "$listing" | awk -v p="$proto" '$1==p' | grep -Eq "[:.]${port}[[:space:]]"; then
      die "port ${port}/${proto} is already in use: stop whatever is listening before installing"
    fi
  done
  log "preflight ok"
}

# write_file PATH MODE  — content on stdin. Dry-run only reports.
write_file() {
  local path="$1" mode="$2"
  if [ "$DRY_RUN" = 1 ]; then cat >/dev/null; echo "+ write $path (mode $mode)"; return 0; fi
  local tmp; tmp="$(umask 077; mktemp "$path.XXXXXX")"
  cat > "$tmp"; chmod "$mode" "$tmp"; mv "$tmp" "$path"
}
