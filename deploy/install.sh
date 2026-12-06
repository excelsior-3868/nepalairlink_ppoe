#!/usr/bin/env bash
# Airlink Golden — one-command installer for an on-prem Ubuntu server.
# Run from inside the cloned repo:  sudo deploy/install.sh --help
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
for lib in "$SCRIPT_DIR"/lib/*.sh; do . "$lib"; done

STEPS=(show_context preflight install_packages write_env place_vpn place_radius_clients
       db_up restore_db stack_up setup_firewall install_cron verify_stack)

parse_args "$@"

# These two always run, even with --only: they are the guard against pointing the installer
# at the wrong host.
ALWAYS=" show_context preflight "
if [ -n "$ONLY" ]; then
  IFS=, read -ra _req <<<"$ONLY"
  for _n in "${_req[@]}"; do
    [[ " ${STEPS[*]} " == *" $_n "* ]] || die "unknown step '$_n' in --only (steps: ${STEPS[*]})"
  done
fi
want() { [[ "$ALWAYS" == *" $1 "* ]] && return 0; [ -z "$ONLY" ] || [[ ",$ONLY," == *",$1,"* ]]; }
for step in "${STEPS[@]}"; do
  want "$step" || continue
  if declare -F "$step" >/dev/null; then
    log "== $step"; "$step"
  else
    log "== $step (not implemented yet)"
  fi
done
log "done"
