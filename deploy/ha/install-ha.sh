#!/usr/bin/env bash
# Golden HA installer. Dispatches over component functions; later tasks add more.
#   install-ha.sh --site local|vps [--dry-run] [--enable]
#     Default: installs files, units, env and logrotate ONLY. Nothing is enabled or started, no /etc/cron.d
#     entry is written, the old root-crontab ovpn-health line is kept; ha.env gets HA_AGENT_ACTIONS=freeze,unfreeze
#     when the key is missing (restricted agent). --enable also does exactly those (systemctl enable --now,
#     cron.d, crontab retirement, HA_GUARD_JOBS=1, HA_AGENT_ACTIONS=all): the cut-over step.
#     VPS also needs: --egress-ip IP --pubkey-file FILE   (placeholders are printed in --dry-run), unless
#     --no-link (VPS): the golden-link part (user, authorized_keys, sshd snippet + reload, ufw) is skipped;
#       a later run without --no-link installs it.
#   --compose-dir DIR   COMPOSE_DIR in ha.env (overrides an existing value) and DIR/.env as the compose .env;
#     DIR must hold the site's compose file (VPS docker-compose.golden.yml; Local docker-compose.yml or
#     docker-compose.local.yml), else nothing is changed.
#   ha.env keys rendered per site when missing (existing values kept): DB_CONTAINER, RADIUS_CONTAINER and,
#     on the VPS, COMPOSE_FILE.
#     Local optional: --key-file FILE --known-hosts-file FILE
#   --print-authorized-keys   print the rendered authorized_keys line and exit
#   --render cron|agent-path|ha-env|logrotate   print that rendered file for --site and exit
# Env overrides (tests, unusual layouts): HA_DIR_OVERRIDE (HA state dir), HA_COMPOSE_ENV (compose .env).
set -euo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck disable=SC1091
. "$HA_HERE/../lib/common.sh"
eval "_common_write_file() $(declare -f write_file | tail -n +2)"

# _ha_safe_target <path>: every writer calls this before touching a path (no-op under --dry-run).
#  - test context (HA_TESTING=1 from run.sh, or TMP set) without HA_INSTALL_ROOT: die, never write the host.
#  - staged install: the path must lie under HA_INSTALL_ROOT.
_ha_safe_target() {
  [ "$DRY_RUN" != 1 ] || return 0
  if [ -z "$R" ]; then
    if [ "${HA_TESTING:-}" = 1 ] || [ -n "${TMP:-}" ]; then
      die "refusing to write $1: test context (HA_TESTING/TMP set) without HA_INSTALL_ROOT"
    fi
    return 0
  fi
  case "$1" in "$R"/*) ;; *) die "refusing to write $1: outside HA_INSTALL_ROOT $R" ;; esac
}

# write_file PATH MODE  (content on stdin): common.sh's version behind the target check.
write_file() { _ha_safe_target "$1"; _common_write_file "$@"; }

# run: print under --dry-run; in a staged install (HA_INSTALL_ROOT) skip system-wide commands and drop
# owner options of install (the users may not exist); otherwise execute.
run() {
  if [ "$DRY_RUN" = 1 ]; then echo "+ $*"; return 0; fi
  case "$1" in install|cp|chmod|chgrp|mv|rm) _ha_safe_target "${!#}" ;; esac
  if [ -n "$R" ]; then
    case "$1" in
      systemctl|ufw|useradd|chown|chgrp|sshd) echo "+ [staged: skipped] $*"; return 0 ;;
      install)
        local a=() skip=0 x
        for x in "$@"; do
          if [ "$skip" = 1 ]; then skip=0; continue; fi
          case "$x" in -o|-g) skip=1 ;; *) a+=("$x") ;; esac
        done
        "${a[@]}"; return ;;
    esac
  fi
  "$@"
}

SITE=""; EGRESS_IP=""; PUBKEY_FILE=""; KEY_FILE=""; KNOWN_HOSTS_FILE=""; PRINT_AK=0; ENABLE=0; NO_LINK=0; COMPOSE_DIR_ARG=""; LINK_BIND_ARG=""
# HA_INSTALL_ROOT stages the whole install under another directory (tests, rehearsals): every file path
# below gets that prefix, and commands with system-wide effect (systemctl, ufw, useradd, chown, chgrp,
# sshd) are skipped. Empty (default) = the real system. The tests always set it to a $TMP directory.
# --dry-run writes nothing, so it lists the real paths (root ignored).
DEST_REAL=/opt/golden-ha          # where the units and cron entries point at run time
ha_paths() {
  R="${HA_INSTALL_ROOT:-}"; R="${R%/}"
  [ "$DRY_RUN" != 1 ] || R=""
  CONF_DIR="$R/etc/golden-ha"
  HA_ENV_FILE="$CONF_DIR/ha.env"
  DEST="$R$DEST_REAL"
  UNIT_DIR="$R/etc/systemd/system"
  STANDBY_DIR="$R/var/www/golden-standby"
}
ha_paths
RENDER=""

ha_usage() {
  echo "Usage: install-ha.sh --site local|vps [--dry-run] [--enable] [--no-link | --egress-ip IP --pubkey-file FILE] [--compose-dir DIR]" \
       "[--key-file FILE] [--known-hosts-file FILE] [--link-bind IP] [--print-authorized-keys] [--render WHAT]" >&2
}

ha_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --enable) ENABLE=1 ;;
      --no-link) NO_LINK=1 ;;
      --print-authorized-keys) PRINT_AK=1 ;;
      --site|--egress-ip|--pubkey-file|--key-file|--known-hosts-file|--render|--compose-dir|--link-bind)
        [ $# -ge 2 ] || die "$1 needs a value"
        case "$1" in
          --site) SITE="$2" ;; --egress-ip) EGRESS_IP="$2" ;; --pubkey-file) PUBKEY_FILE="$2" ;;
          --render) RENDER="$2" ;; --compose-dir) COMPOSE_DIR_ARG="$2" ;; --link-bind) LINK_BIND_ARG="$2" ;;
          --key-file) KEY_FILE="$2" ;; --known-hosts-file) KNOWN_HOSTS_FILE="$2" ;;
        esac
        shift ;;
      -h|--help) ha_usage; exit 0 ;;
      *) ha_usage; die "unknown option: $1" ;;
    esac
    shift
  done
}

# Render authorized_keys.golden-link. Real runs need both values; dry-run keeps placeholders.
render_authorized_keys() {
  local ip="$EGRESS_IP" key=""
  if [ -n "$PUBKEY_FILE" ]; then
    [ -r "$PUBKEY_FILE" ] || die "cannot read --pubkey-file $PUBKEY_FILE"
    key="$(head -n1 "$PUBKEY_FILE")"
  fi
  if [ "$DRY_RUN" != 1 ]; then
    [ -n "$ip" ] || die "--egress-ip is required for --site vps"
    [ -n "$key" ] || die "--pubkey-file is required for --site vps"
  fi
  if [ -n "$EGRESS_IP" ]; then
    python3 -I -c 'import sys,ipaddress,re
v=sys.argv[1]
if not re.fullmatch(r"[0-9./]+",v): sys.exit(1)
ipaddress.IPv4Network(v,strict=False)
if "/" not in v and not isinstance(ipaddress.ip_address(v),ipaddress.IPv4Address): sys.exit(1)' "$EGRESS_IP" 2>/dev/null \
      || die "--egress-ip must be an IPv4 address or IPv4/CIDR: '$EGRESS_IP'"
  fi
  if [ -n "$PUBKEY_FILE" ]; then
    [[ "$key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))\ [A-Za-z0-9+/=]+(\ [^\"]*)?$ ]] \
      || die "--pubkey-file must hold a plain public key (no options) on its first line"
  fi
  [ -n "$ip" ] || ip='@SITE_EGRESS_IP@'
  [ -n "$key" ] || key='@GOLDEN_LINK_PUBKEY@'
  # Pure bash substitution: the key is never interpreted by sed/awk.
  local line; line="$(cat "$HA_HERE/vps/authorized_keys.golden-link")"
  line="${line//@SITE_EGRESS_IP@/$ip}"
  line="${line//@GOLDEN_LINK_PUBKEY@/$key}"
  printf '%s\n' "$line"
}

install_link_local() {
  run install -d -m 750 -o golden -g golden "$CONF_DIR"
  run install -m 644 "$HA_HERE/systemd/golden-link.service" $UNIT_DIR/golden-link.service
  if [ -n "$KEY_FILE" ]; then
    run install -m 600 -o golden -g golden "$KEY_FILE" "$CONF_DIR/golden-link.key"
  else
    log "note: place the private key at $CONF_DIR/golden-link.key (mode 600, owner golden)"
  fi
  if [ -n "$KNOWN_HOSTS_FILE" ]; then
    run install -m 644 "$KNOWN_HOSTS_FILE" "$CONF_DIR/known_hosts"
  else
    log "note: place the pinned VPS host key at $CONF_DIR/known_hosts"
  fi
  # The 3308 forward's address: --link-bind, else HA_LINK_BIND kept in ha.env, else 172.21.0.1.
  local bind="$LINK_BIND_ARG"
  if [ -z "$bind" ] && [ -r "$HA_ENV_FILE" ]; then bind="$(sed -n 's/^HA_LINK_BIND=//p' "$HA_ENV_FILE" | tail -n1)"; fi
  bind="${bind:-172.21.0.1}"
  [ -z "$LINK_BIND_ARG" ] || set_env_var "$HA_ENV_FILE" HA_LINK_BIND "$bind"
  [ "$DRY_RUN" = 1 ] || [ ! -e "$HA_ENV_FILE" ] || chmod 600 "$HA_ENV_FILE"
  run install -d -m 755 "$UNIT_DIR/golden-link.service.d"
  if [ "$DRY_RUN" = 1 ]; then echo "+ Environment=HA_LINK_BIND=$bind -> $UNIT_DIR/golden-link.service.d/link-bind.conf"; fi
  printf '[Service]\nEnvironment=HA_LINK_BIND=%s\n' "$bind" | write_file "$UNIT_DIR/golden-link.service.d/link-bind.conf" 644
  run ufw allow from 172.21.0.0/16 to "$bind" port 3308 proto tcp
  run systemctl daemon-reload
  ha_enable golden-link
}

install_link_vps() {
  local ak="${AK_LINE:-}"; [ -n "$ak" ] || ak="$(render_authorized_keys)"
  id golden-link >/dev/null 2>&1 && [ "$DRY_RUN" != 1 ] || run useradd -r -m -s /usr/sbin/nologin golden-link
  run install -d -m 700 -o golden-link -g golden-link $R/home/golden-link/.ssh
  if [ "$DRY_RUN" = 1 ]; then echo "+ authorized_keys line: $ak"; fi
  printf '%s\n' "$ak" | write_file $R/home/golden-link/.ssh/authorized_keys 600
  run chown golden-link:golden-link $R/home/golden-link/.ssh/authorized_keys
  local snip="$R/etc/ssh/sshd_config.d/golden-link.conf"
  if [ "$DRY_RUN" = 1 ]; then echo "+ [ -e $snip ] && cp -p $snip $snip.bak"
  elif [ -e "$snip" ]; then cp -p "$snip" "$snip.bak"; fi
  run install -m 644 "$HA_HERE/vps/sshd-golden-link.conf" "$snip"
  if [ "$DRY_RUN" = 1 ]; then
    echo "+ sshd -t || { restore previous $snip (or remove it); die; }"
  else
    if [ -n "$R" ]; then :
    elif ! sshd -t; then
      if [ -e "$snip.bak" ]; then mv -f "$snip.bak" "$snip"; else rm -f "$snip"; fi
      die "sshd -t failed: golden-link.conf rolled back"
    fi
    rm -f "$snip.bak"
  fi
  run systemctl reload ssh
  local ipbase="${EGRESS_IP%%/*}"; ipbase="${ipbase:-@SITE_EGRESS_IP@}"
  if [ "$DRY_RUN" = 1 ]; then
    echo "+ sshd -T -C user=golden-link,host=x,addr=$ipbase | grep -qi 'permitlisten 172.30.0.1:3307'"
  else
    [ -n "$R" ] || sshd -T -C "user=golden-link,host=x,addr=$ipbase" | grep -qi 'permitlisten 172.30.0.1:3307' \
      || die "sshd_config does not Include sshd_config.d"
  fi
  run ufw allow from 172.30.0.0/16 to 172.30.0.1 port 3307 proto tcp
}

install_repl_monitor() {
  run install -m 644 "$HA_HERE/systemd/golden-repl-monitor.service" $UNIT_DIR/golden-repl-monitor.service
  run install -m 644 "$HA_HERE/systemd/golden-repl-monitor.timer" $UNIT_DIR/golden-repl-monitor.timer
  run systemctl daemon-reload
  ha_enable golden-repl-monitor.timer
}

# ---- HA state dir, env file, units, cron, logrotate, standby page ----------------------------------

ha_dir_for_site() {
  if [ -n "${HA_DIR_OVERRIDE:-}" ]; then echo "$HA_DIR_OVERRIDE"; return; fi
  case "$SITE" in local) echo /data/golden_billing/ha ;; vps) echo /var/lib/golden-ha ;; *) return 1 ;; esac
}

# set_env_var <file> <KEY> <value>: set KEY=value, replacing an existing line, else appending. Idempotent.
set_env_var() {
  local file="$1" key="$2" val="$3" tmp
  if [ "$DRY_RUN" = 1 ]; then echo "+ set $key=$val in $file"; return 0; fi
  _ha_safe_target "$file"
  tmp="$(umask 077; mktemp "$file.XXXXXX")"
  K="$key" V="$val" awk 'BEGIN{k=ENVIRON["K"]; v=ENVIRON["V"]}
    index($0,k"=")==1 { if(!d){print k"="v; d=1}; next }
    { print }
    END { if(!d) print k"="v }' "$file" > "$tmp" 2>/dev/null || awk -v k="$key" -v v="$val" 'BEGIN{print k"="v}' > "$tmp"
  cat "$tmp" > "$file"; rm -f "$tmp"
}

render_ha_env() {
  local line; line="$(cat "$HA_HERE/ha.env.example")"
  line="${line//@HA_SITE@/$SITE}"
  line="${line//@HA_DIR@/$(ha_dir_for_site)}"
  line="${line//@COMPOSE_DIR@/${COMPOSE_DIR_ARG:-$INSTALL_DIR}}"
  line="${line//@DB_CONTAINER@/$(site_default DB_CONTAINER)}"
  line="${line//@RADIUS_CONTAINER@/$(site_default RADIUS_CONTAINER)}"
  line="${line//@COMPOSE_FILE_LINE@/$(compose_file_line)}"
  printf '%s\n' "$line"
}

# site_default <KEY>: the container names of this site's compose files (docker-compose.golden.yml on the VPS,
# whose RADIUS is the shared airlink-prod-freeradius of the other stack; docker-compose.local.yml on Local).
site_default() {
  case "$SITE:$1" in
    *:DB_CONTAINER) echo airlink-mariadb-golden ;;
    vps:RADIUS_CONTAINER) echo airlink-prod-freeradius ;;
    local:RADIUS_CONTAINER) echo airlink-golden-freeradius ;;
  esac
}

# The VPS checkout holds several compose files: COMPOSE_FILE is required there (ha_load_env checks it).
compose_file_line() {
  if [ "$SITE" = vps ]; then echo "COMPOSE_FILE=docker-compose.golden.yml"; else echo "# COMPOSE_FILE="; fi
}

# MariaDB HA config per machine (server_id stays with the machine): Local mounts golden-primary.cnf
# (server_id=10), the VPS golden-replica.cnf (server_id=20). Both boot read_only=ON.
db_cnf_for_site() {
  case "$SITE" in vps) echo golden-replica.cnf ;; *) echo golden-primary.cnf ;; esac
}

# ha.env: rendered from ha.env.example when absent (placeholders for secrets). An existing file keeps its
# secrets; only HA_SITE and HA_DIR are set in place. Always mode 600.
ha_env_write() {
  local dir; dir="$(ha_dir_for_site)"
  run install -d -m 750 "$CONF_DIR"
  if [ "$DRY_RUN" != 1 ] && [ -e "$HA_ENV_FILE" ]; then
    set_env_var "$HA_ENV_FILE" HA_SITE "$SITE"
    set_env_var "$HA_ENV_FILE" HA_DIR "$dir"
    if [ "$SITE" = vps ] && ! grep -q '^COMPOSE_FILE=.' "$HA_ENV_FILE"; then
      set_env_var "$HA_ENV_FILE" COMPOSE_FILE docker-compose.golden.yml
    fi
    local k
    for k in DB_CONTAINER RADIUS_CONTAINER; do
      grep -q "^$k=." "$HA_ENV_FILE" || set_env_var "$HA_ENV_FILE" "$k" "$(site_default "$k")"
    done
    [ -z "$COMPOSE_DIR_ARG" ] || set_env_var "$HA_ENV_FILE" COMPOSE_DIR "$COMPOSE_DIR_ARG"
    chmod 600 "$HA_ENV_FILE"
  else
    [ "$DRY_RUN" = 1 ] && echo "+ note: an existing $HA_ENV_FILE is kept (secrets untouched); only HA_SITE and HA_DIR=$dir are set in place (VPS: COMPOSE_FILE when missing; DB_CONTAINER=$(site_default DB_CONTAINER), RADIUS_CONTAINER=$(site_default RADIUS_CONTAINER) when missing${COMPOSE_DIR_ARG:+; COMPOSE_DIR=$COMPOSE_DIR_ARG})"
    render_ha_env | write_file "$HA_ENV_FILE" 600
    [ "$DRY_RUN" = 1 ] || log "note: fill in the empty secrets in $HA_ENV_FILE: the DB passwords before apply-golden-ha-sql.sh, MT_URL/MT_USER/MT_PASS/MT_PINNED_KEY before --enable"
  fi
  # Cut-over: the guard now owns golden-jobs too (the host cron lines are retired at the same time), and
  # the agent carries out every HA page action and the peer requests.
  if [ "$ENABLE" = 1 ]; then
    set_env_var "$HA_ENV_FILE" HA_GUARD_JOBS 1
    set_env_var "$HA_ENV_FILE" HA_AGENT_ACTIONS all
    [ "$DRY_RUN" = 1 ] || chmod 600 "$HA_ENV_FILE"
  elif [ "$DRY_RUN" = 1 ]; then
    echo "+ set HA_AGENT_ACTIONS=freeze,unfreeze in $HA_ENV_FILE (when the key is missing; an existing value is kept)"
  elif ! grep -q '^HA_AGENT_ACTIONS=' "$HA_ENV_FILE"; then
    # Before the cut-over the agent only freezes/unfreezes (no action that changes the router). An existing
    # value is kept: a later default re-install never takes "all" away again.
    set_env_var "$HA_ENV_FILE" HA_AGENT_ACTIONS freeze,unfreeze
    chmod 600 "$HA_ENV_FILE"
  fi
}

render_agent_path() {
  sed "s|^PathChanged=.*|PathChanged=$(ha_dir_for_site)/requests/ha-request.json|" "$HA_HERE/systemd/golden-ha-agent.path"
}

render_cron() {
  cat <<EOT
# Golden HA host jobs (installed by deploy/ha/install-ha.sh).
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
*/2 * * * * root /usr/bin/flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 $DEST_REAL/deploy/ha/ovpn-health.sh >> /var/log/ovpn_health.log 2>&1
EOT
  # Local only: its own FreeRADIUS writes the detail files into the airlink3-golden-local_radius_logs
  # volume. Never on the VPS: there the radacct tree belongs to the shared airlink-prod-freeradius.
  if [ "$SITE" = local ]; then
    echo "30 4 * * * root $DEST_REAL/deploy/ha/radacct-retention.sh >> /var/log/radacct-retention.log 2>&1"
  fi
}

# The live hosts already run ovpn-health from the root crontab (vpn-mss-clamp/install.sh). This installer's
# /etc/cron.d entry replaces it: comment the old line out (idempotent) so the watchdog never runs twice.
# Staged installs touch no real crontab unless HA_CRONTAB names a stub.
retire_old_ovpn_cron() {
  local cmd="${HA_CRONTAB:-}"
  if [ "$DRY_RUN" = 1 ]; then
    echo "+ crontab: comment out the existing root-crontab ovpn-health.sh line (replaced by /etc/cron.d/golden-ha)"
    return 0
  fi
  if [ -z "$cmd" ]; then
    [ -z "$R" ] || { log "staged install: root crontab not touched"; return 0; }
    cmd=crontab
  fi
  local cur new
  cur="$("$cmd" -l 2>/dev/null || true)"
  new="$(printf '%s\n' "$cur" | awk '/ovpn-health\.sh/ && $0 !~ /^[ \t]*#/ { print "# replaced by /etc/cron.d/golden-ha: " $0; next } { print }')"
  [ -n "$cur" ] || return 0
  if [ "$new" != "$cur" ]; then
    printf '%s\n' "$new" | "$cmd" -
    log "root crontab: old ovpn-health.sh line commented out (now in /etc/cron.d/golden-ha)"
  fi
}

render_logrotate() {
  local t; t="$(cat "$HA_HERE/logrotate/golden-ha")"
  printf '%s\n' "${t//@HA_DIR@/$(ha_dir_for_site)}"
}

# ha_enable <unit>...: systemctl enable --now, only with --enable. The default install enables nothing.
ha_enable() {
  if [ "$ENABLE" = 1 ]; then run systemctl enable --now "$@"
  elif [ "$DRY_RUN" = 1 ]; then echo "+ (not enabled without --enable) systemctl enable --now $*"
  else log "not enabling $* (pass --enable at cut-over)"; fi
}

# install_unit <file> [enable]: copy a unit; "enable" also enables and starts it.
install_unit() {
  run install -m 644 "$HA_HERE/systemd/$1" "$UNIT_DIR/$1"
}

install_tree() {
  if [ -n "$R" ]; then   # staged: the directories a real system already has
    local d
    for d in /etc/systemd/system /etc/cron.d /etc/logrotate.d /etc/nginx /etc/ssh/sshd_config.d /home/golden-link; do
      run install -d -m 755 "$R$d"
    done
  fi
  run install -d -m 755 "$DEST/deploy"
  run install -d -m 755 "$DEST/deploy/ha"
  # Running the installer from the installed copy: nothing to copy (cp would refuse the same file).
  if [ "$HA_HERE" = "$DEST/deploy/ha" ]; then
    log "already running from $DEST/deploy/ha; not copying"
  else
    run cp -a "$HA_HERE/." "$DEST/deploy/ha/"
    # install-ha.sh sources ../lib/common.sh: the installed copy must be re-runnable.
    run install -d -m 755 "$DEST/deploy/lib"
    run install -m 644 "$HA_HERE/../lib/common.sh" "$DEST/deploy/lib/common.sh"
  fi
}

install_ha_dir() {
  local dir; dir="$(ha_dir_for_site)"
  # setgid + group www-data: files created later by the scripts stay readable by the app mount.
  run install -d -m 2750 -o root -g www-data "$R$dir"
  run chgrp -R www-data "$R$dir"
  run chmod -R g+rX "$R$dir"
  # The one app-writable place: the web UI drops ha-request.json here (HA_DIR itself stays 2750, so a
  # compromised app cannot touch the role marker, locks, nonces or switch state).
  run install -d -m 2770 -o root -g www-data "$R$dir/requests"
  # Compose project: HA_COMPOSE_ENV, else COMPOSE_DIR of an existing ha.env (this script may run from the
  # installed copy), else the checkout this script belongs to. A staged install keeps it under the root.
  local cdir=""
  if [ -n "$COMPOSE_DIR_ARG" ]; then cdir="$COMPOSE_DIR_ARG"
  elif [ -r "$HA_ENV_FILE" ]; then cdir="$(sed -n 's/^COMPOSE_DIR=//p' "$HA_ENV_FILE" | head -n1)"; fi
  local cenv="${HA_COMPOSE_ENV:-$R${cdir:-$INSTALL_DIR}/.env}"
  [ -z "$R" ] || run install -d -m 755 "$(dirname "$cenv")"
  set_env_var "$cenv" HA_DIR "$dir"
  # Pre-migration mode (runbook 1.15): Local keeps the writable golden-local-precutover.cnf until --enable (cut-over).
  local cnf; cnf="$(db_cnf_for_site)"
  if [ "$SITE" = local ] && [ "$ENABLE" != 1 ]; then
    if [ "$DRY_RUN" = 1 ]; then
      echo "+ note: an existing GOLDEN_DB_CNF=golden-local-precutover.cnf (pre-migration mode) is kept; --enable switches it to $cnf"
    elif [ -r "$cenv" ] && grep -qx 'GOLDEN_DB_CNF=golden-local-precutover.cnf' "$cenv"; then
      log "keeping GOLDEN_DB_CNF=golden-local-precutover.cnf (pre-migration mode; --enable switches it to $cnf)"
      cnf=golden-local-precutover.cnf
    fi
  fi
  set_env_var "$cenv" GOLDEN_DB_CNF "$cnf"
}

install_ha_core() {
  install_unit golden-role-guard.service
  install_unit golden-role-guard.timer
  install_unit golden-ha-agent.service
  render_agent_path | write_file "$UNIT_DIR/golden-ha-agent.path" 644
  install_unit golden-ha-state.service
  install_unit golden-ha-state.timer
  if [ "$ENABLE" = 1 ]; then
    render_cron | write_file "$R/etc/cron.d/golden-ha" 644
    retire_old_ovpn_cron
  elif [ "$DRY_RUN" = 1 ]; then
    echo "+ (not without --enable) write /etc/cron.d/golden-ha; comment out the root-crontab ovpn-health.sh line"
  else
    log "cron.d entry and crontab retirement skipped (pass --enable at cut-over)"
  fi
  run install -m 644 "$HA_HERE/logrotate/golden-freeradius" "$R/etc/logrotate.d/golden-freeradius"
  render_logrotate | write_file "$R/etc/logrotate.d/golden-ha" 644
  run systemctl daemon-reload
  ha_enable golden-role-guard.timer
  ha_enable golden-ha-agent.path
  ha_enable golden-ha-state.timer
}

install_watch_vps() {
  install_unit golden-ha-watch.service
  install_unit golden-ha-watch.timer
  run systemctl daemon-reload
  ha_enable golden-ha-watch.timer
}

# The standby page and the nginx snippet. nginx itself is never touched: reload it by hand (runbook).
install_standby_vps() {
  run install -d -m 755 "$STANDBY_DIR"
  run install -m 644 "$HA_HERE/vps/nginx-golden-standby.conf" "$R/etc/nginx/golden-standby.conf"
  log "note: add 'include /etc/nginx/golden-standby.conf;' to the golden.nepalairlink.com server block, then nginx -t and reload by hand"
}

# A real (non-dry-run, unstaged) install: root only, and say where it writes before changing anything.
ha_preflight() {
  [ "$DRY_RUN" != 1 ] || return 0
  if [ -n "$R" ]; then log "staged install under $R (system commands skipped)"; return 0; fi
  [ "$(id -u)" = 0 ] || die "a real install must run as root (id -u is $(id -u)); use --dry-run to preview"
  log "REAL install on this host: $DEST, $CONF_DIR, $UNIT_DIR, /etc/cron.d/golden-ha, /etc/logrotate.d, $(ha_dir_for_site)" \
      "(HA_DIR), compose .env, $STANDBY_DIR (vps)"
}

ha_main() {
  ha_parse_args "$@"
  ha_paths
  if [ "$PRINT_AK" = 1 ]; then render_authorized_keys; return; fi
  case "$SITE" in local|vps) ;; *) ha_usage; die "--site local|vps is required" ;; esac
  case "$RENDER" in
    "") ;;
    cron) render_cron; return ;;
    agent-path) render_agent_path; return ;;
    ha-env) render_ha_env; return ;;
    logrotate) render_logrotate; return ;;
    *) die "--render: cron|agent-path|ha-env|logrotate" ;;
  esac
  [ "$NO_LINK" != 1 ] || [ "$SITE" = vps ] || die "--no-link is for --site vps only"
  if [ -n "$LINK_BIND_ARG" ]; then
    [ "$SITE" = local ] || die "--link-bind is for --site local only"
    python3 -I -c 'import sys,ipaddress,re
v=sys.argv[1]
if not re.fullmatch(r"[0-9.]+",v): sys.exit(1)
a=ipaddress.IPv4Address(v)
if a.is_unspecified or a.is_loopback: sys.exit(1)' "$LINK_BIND_ARG" 2>/dev/null \
      || die "--link-bind must be a host IPv4 address (not 0.0.0.0 or loopback): '$LINK_BIND_ARG'"
  fi
  if [ -n "$COMPOSE_DIR_ARG" ]; then
    case "$COMPOSE_DIR_ARG" in /*) ;; *) die "--compose-dir must be an absolute path: '$COMPOSE_DIR_ARG'" ;; esac
    [ -d "$COMPOSE_DIR_ARG" ] || die "--compose-dir $COMPOSE_DIR_ARG is not a directory: nothing changed"
    if [ "$SITE" = vps ]; then
      [ -f "$COMPOSE_DIR_ARG/docker-compose.golden.yml" ] || die "--compose-dir $COMPOSE_DIR_ARG has no docker-compose.golden.yml: nothing changed"
    else
      [ -f "$COMPOSE_DIR_ARG/docker-compose.yml" ] || [ -f "$COMPOSE_DIR_ARG/docker-compose.local.yml" ] \
        || die "--compose-dir $COMPOSE_DIR_ARG has no docker-compose.yml or docker-compose.local.yml: nothing changed"
    fi
    COMPOSE_DIR_ARG="${COMPOSE_DIR_ARG%/}"
  fi
  _ha_safe_target "$CONF_DIR"        # test context without a staging root dies here, before any change
  # A frozen VPS (freeze-vps.sh): a re-install rewrites /etc/cron.d/golden-ha (ovpn-health active again)
  # and the units: refuse before any change.
  if [ -e "$R$(ha_dir_for_site)/frozen" ]; then
    local marker=""; marker="$(cat "$R$(ha_dir_for_site)/role" 2>/dev/null)" || marker=""
    if [ "$ENABLE" = 1 ] && [ "$marker" != primary ]; then
      die "this node is frozen ($(ha_dir_for_site)/frozen) and its role is '${marker:-unknown}', not primary: nothing changed; clear the flag with /opt/golden-ha/deploy/ha/freeze-vps.sh --clear (runbook T+60), then re-run the installer"
    fi
    die "this node is frozen ($(ha_dir_for_site)/frozen): nothing changed; unfreeze it first (Settings -> High Availability, or freeze-vps.sh --unfreeze), then re-run the installer"
  fi
  # Cut-over needs the MikroTik login (the agent, guard and watch act on the router from then on).
  if [ "$ENABLE" = 1 ]; then
    if [ "$DRY_RUN" = 1 ]; then
      echo "+ check: MT_URL, MT_USER, MT_PASS, MT_PINNED_KEY filled in $HA_ENV_FILE (else --enable refuses)"
    else
      local k v missing=""
      for k in MT_URL MT_USER MT_PASS MT_PINNED_KEY; do
        v="$(sed -n "s/^$k=//p" "$HA_ENV_FILE" 2>/dev/null | tail -n1)"
        if [ -z "$v" ] || [[ "$v" == *@*@* && "$v" =~ @[A-Z_]+@ ]]; then missing="$missing $k"; fi
      done
      [ -z "$missing" ] || die "--enable refused: MikroTik not configured in $HA_ENV_FILE (empty or placeholder:$missing): nothing changed; fill them in, then re-run with --enable"
    fi
  fi
  ha_preflight
  # Render once, before any change: dies on bad/missing values (a --pubkey-file may be a pipe: read once).
  if [ "$SITE" = vps ] && [ "$NO_LINK" != 1 ]; then AK_LINE="$(render_authorized_keys)"; fi
  install_tree
  ha_env_write
  install_ha_dir
  case "$SITE" in
    local) install_link_local ;;
    vps)
      if [ "$NO_LINK" = 1 ]; then
        if [ "$DRY_RUN" = 1 ]; then echo "+ link: skipped (--no-link)"; else log "link: skipped (--no-link): no golden-link user, authorized_keys, sshd snippet or ufw rule"; fi
      else
        install_link_vps
      fi ;;
  esac
  install_repl_monitor
  install_ha_core
  if [ "$SITE" = vps ]; then install_watch_vps; install_standby_vps; fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then ha_main "$@"; fi
