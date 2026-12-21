#!/usr/bin/env bash
# Golden HA installer. Dispatches over component functions; later tasks add more.
#   install-ha.sh --site local|vps [--dry-run]
#     VPS also needs: --egress-ip IP --pubkey-file FILE   (placeholders are printed in --dry-run)
#     Local optional: --key-file FILE --known-hosts-file FILE
#   --print-authorized-keys   print the rendered authorized_keys line and exit
set -euo pipefail
HA_HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck disable=SC1091
. "$HA_HERE/../lib/common.sh"

SITE=""; EGRESS_IP=""; PUBKEY_FILE=""; KEY_FILE=""; KNOWN_HOSTS_FILE=""; PRINT_AK=0
CONF_DIR=/etc/golden-ha

ha_usage() {
  echo "Usage: install-ha.sh --site local|vps [--dry-run] [--egress-ip IP --pubkey-file FILE]" \
       "[--key-file FILE] [--known-hosts-file FILE] [--print-authorized-keys]" >&2
}

ha_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --print-authorized-keys) PRINT_AK=1 ;;
      --site|--egress-ip|--pubkey-file|--key-file|--known-hosts-file)
        [ $# -ge 2 ] || die "$1 needs a value"
        case "$1" in
          --site) SITE="$2" ;; --egress-ip) EGRESS_IP="$2" ;; --pubkey-file) PUBKEY_FILE="$2" ;;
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
  run install -m 644 "$HA_HERE/systemd/golden-link.service" /etc/systemd/system/golden-link.service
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
  run ufw allow from 172.21.0.0/16 to 172.21.0.1 port 3308 proto tcp
  run systemctl daemon-reload
  run systemctl enable --now golden-link
}

install_link_vps() {
  local ak; ak="$(render_authorized_keys)"
  id golden-link >/dev/null 2>&1 && [ "$DRY_RUN" != 1 ] || run useradd -r -m -s /usr/sbin/nologin golden-link
  run install -d -m 700 -o golden-link -g golden-link /home/golden-link/.ssh
  if [ "$DRY_RUN" = 1 ]; then echo "+ authorized_keys line: $ak"; fi
  printf '%s\n' "$ak" | write_file /home/golden-link/.ssh/authorized_keys 600
  run chown golden-link:golden-link /home/golden-link/.ssh/authorized_keys
  local snip=/etc/ssh/sshd_config.d/golden-link.conf
  if [ "$DRY_RUN" = 1 ]; then echo "+ [ -e $snip ] && cp -p $snip $snip.bak"
  elif [ -e "$snip" ]; then cp -p "$snip" "$snip.bak"; fi
  run install -m 644 "$HA_HERE/vps/sshd-golden-link.conf" "$snip"
  if [ "$DRY_RUN" = 1 ]; then
    echo "+ sshd -t || { restore previous $snip (or remove it); die; }"
  else
    if ! sshd -t; then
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
    sshd -T -C "user=golden-link,host=x,addr=$ipbase" | grep -qi 'permitlisten 172.30.0.1:3307' \
      || die "sshd_config does not Include sshd_config.d"
  fi
  run ufw allow from 172.30.0.0/16 to 172.30.0.1 port 3307 proto tcp
}

install_repl_monitor() {
  run install -m 644 "$HA_HERE/systemd/golden-repl-monitor.service" /etc/systemd/system/golden-repl-monitor.service
  run install -m 644 "$HA_HERE/systemd/golden-repl-monitor.timer" /etc/systemd/system/golden-repl-monitor.timer
  run systemctl daemon-reload
  run systemctl enable --now golden-repl-monitor.timer
}

ha_main() {
  ha_parse_args "$@"
  if [ "$PRINT_AK" = 1 ]; then render_authorized_keys; return; fi
  case "$SITE" in
    local) install_link_local; install_repl_monitor ;;
    vps) install_link_vps; install_repl_monitor ;;
    *) ha_usage; die "--site local|vps is required" ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then ha_main "$@"; fi
