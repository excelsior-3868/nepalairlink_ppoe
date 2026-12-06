# Host firewall (ufw) and fail2ban.
# Note: Docker-published ports (80, 1812/udp, 1813/udp) bypass ufw's INPUT rules;
# the rules below document intent and cover everything that is not Docker-published.
# MariaDB is published on 127.0.0.1 only, and no 3306 rule is ever added.

setup_firewall() {
  # SSH rule first: enabling ufw over SSH without it locks the operator out.
  run ufw limit 22/tcp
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
