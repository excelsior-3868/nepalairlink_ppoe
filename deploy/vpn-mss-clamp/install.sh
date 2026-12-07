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

# Tunnel health check (cron, every 2 min): re-applies the clamp, restarts the NMS container after 8 min down.
install -m 755 "$d/ovpn-health.sh" /usr/local/sbin/ovpn-health.sh
CRON='*/2 * * * * /usr/bin/flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 /usr/local/sbin/ovpn-health.sh >> /var/log/ovpn_health.log 2>&1'
crontab -l 2>/dev/null | grep -qF ovpn-health.sh || { crontab -l 2>/dev/null; echo "$CRON"; } | crontab -
