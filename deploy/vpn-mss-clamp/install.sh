#!/bin/sh
# Install the TCP MSS clamp for the OLT VPN server as a boot-persistent systemd unit.
# Needed when the path to the VPN server drops full-size packets (the OpenVPN TLS handshake stalls).
set -eu
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
d=$(cd "$(dirname "$0")" && pwd)
install -m 755 "$d/ovpn-mss-clamp.sh" /usr/local/sbin/ovpn-mss-clamp.sh
install -m 644 "$d/ovpn-mss-clamp.service" /etc/systemd/system/ovpn-mss-clamp.service
systemctl daemon-reload
systemctl enable --now ovpn-mss-clamp.service
iptables -t mangle -S | grep TCPMSS
