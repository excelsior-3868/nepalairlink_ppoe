# Host firewall (ufw) and fail2ban.
# Note: Docker-published ports (80, 1812/udp, 1813/udp) bypass ufw's INPUT rules;
# the rules below document intent and cover everything that is not Docker-published.
# MariaDB is published on 127.0.0.1 only, and no 3306 rule is ever added.

# Every port sshd listens on, the port of the current SSH session, and 22.
_ssh_ports() {
  local ports=""
  ports="$("${SSHD_CMD:-sshd}" -T 2>/dev/null | awk '/^port /{print $2}')" || true
  if [ -n "${SSH_CONNECTION:-}" ]; then ports="$ports"$'\n'"$(awk '{print $4}' <<<"$SSH_CONNECTION")"; fi
  ports="$ports"$'\n'22
  awk 'NF && $1 ~ /^[0-9]+$/ && !seen[$1]++' <<<"$ports"
}

setup_firewall() {
  # SSH rules first: enabling ufw over SSH without them locks the operator out.
  local p
  for p in $(_ssh_ports); do run ufw limit "${p}/tcp"; done
  run ufw allow 80/tcp
  run ufw allow 443/tcp
  run ufw allow 1812/udp
  run ufw allow 1813/udp
  run ufw default deny incoming
  run ufw default allow outgoing
  run ufw --force enable

  write_file /etc/fail2ban/jail.d/airlink-sshd.local 644 <<'J'
[sshd]
enabled = true
maxretry = 3
findtime = 10m
bantime = 1h
J
  run systemctl enable --now fail2ban
  run systemctl restart fail2ban
}
