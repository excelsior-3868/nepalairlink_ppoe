HA_SRC_DIR="$REPO_ROOT/deploy/ha"   # the source tree (never HA_DIR: that is a state dir the scripts write)
INSTALL_HA="$HA_SRC_DIR/install-ha.sh"

test_link_unit_has_exact_forwards() {
  u="$HA_SRC_DIR/systemd/golden-link.service"
  grep -qF -- '-R 172.30.0.1:3307:172.21.0.2:3306' "$u"
  grep -qF -- '-R 127.0.0.1:2223:127.0.0.1:22' "$u"
  grep -qF -- '-L ${HA_LINK_BIND}:3308:172.30.0.2:3306' "$u"
  grep -qF 'Environment=HA_LINK_BIND=172.21.0.1' "$u"
  grep -qF -- '-L 127.0.0.1:5001:127.0.0.1:5000' "$u"     # the VPS image registry (docker compose pull on Local)
  grep -qF 'golden-link@169.58.174.21' "$u"
  grep -qF 'User=golden' "$u"
  grep -qF 'StrictHostKeyChecking=yes' "$u"
  grep -qF 'BatchMode=yes' "$u"
  grep -qF 'StartLimitIntervalSec=0' "$u"
}
test_link_unit_exits_on_forward_failure() {
  u="$HA_SRC_DIR/systemd/golden-link.service"
  grep -qF 'ExitOnForwardFailure=yes' "$u"
  grep -qF 'ServerAliveInterval=15' "$u"
  grep -qF 'ServerAliveCountMax=3' "$u"
  grep -qF 'Restart=always' "$u"
  grep -qF 'RestartSec=10' "$u"
}
test_sshd_snippet_limits_listen_and_open() {
  s="$HA_SRC_DIR/vps/sshd-golden-link.conf"
  grep -qF 'Match User golden-link' "$s"
  grep -qF 'PermitListen 172.30.0.1:3307 127.0.0.1:2223' "$s"
  grep -qF 'PermitOpen 172.30.0.2:3306 127.0.0.1:5000' "$s"
  grep -qF 'GatewayPorts clientspecified' "$s"
  grep -qF 'ForceCommand /bin/false' "$s"
  grep -qF 'PasswordAuthentication no' "$s"
}
test_sshd_snippet_passes_sshd_t() {
  if ! command -v sshd >/dev/null 2>&1 && [ ! -x /usr/sbin/sshd ]; then echo "    note: sshd not found, skipping"; return 0; fi
  local sshd; sshd="$(command -v sshd || echo /usr/sbin/sshd)"
  ssh-keygen -q -t ed25519 -N '' -f "$TMP/hostkey"
  printf 'HostKey %s\nInclude %s\n' "$TMP/hostkey" "$HA_SRC_DIR/vps/sshd-golden-link.conf" > "$TMP/sshd_config"
  "$sshd" -t -f "$TMP/sshd_config"
}
test_install_link_vps_dry_run_opens_3307_only_on_bridge() {
  out="$(bash "$INSTALL_HA" --site vps --dry-run --egress-ip 203.0.113.9 --pubkey-file <(echo 'ssh-ed25519 AAAAtest golden-link') 2>&1)"
  assert_contains "$out" "172.30.0.1"
  assert_contains "$out" "172.30.0.0/16"
  assert_contains "$out" "3307"
  assert_not_contains "$out" "0.0.0.0"
  assert_contains "$out" "useradd -r -m -s /usr/sbin/nologin golden-link"
  assert_contains "$out" "/etc/ssh/sshd_config.d/golden-link.conf"
}
test_install_link_vps_sshd_t_before_reload() {
  out="$(bash "$INSTALL_HA" --site vps --dry-run 2>&1)"
  a="$(grep -n 'sshd -t' <<<"$out" | head -1 | cut -d: -f1)"
  b="$(grep -n 'systemctl reload ssh' <<<"$out" | head -1 | cut -d: -f1)"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}
test_install_link_vps_dry_run_prints_placeholders() {
  out="$(bash "$INSTALL_HA" --site vps --dry-run 2>&1)"
  assert_contains "$out" "@SITE_EGRESS_IP@"
  assert_contains "$out" "@GOLDEN_LINK_PUBKEY@"
}
test_install_link_vps_requires_egress_ip_and_pubkey() {
  echo 'ssh-ed25519 AAAA k' > "$TMP/k.pub"
  assert_fails bash "$INSTALL_HA" --site vps --pubkey-file "$TMP/k.pub"
  assert_fails bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9
}
test_install_link_vps_renders_authorized_keys() {
  echo 'ssh-ed25519 AAAA k' > "$TMP/k.pub"
  out="$(bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" --print-authorized-keys)"
  assert_contains "$out" 'from="203.0.113.9",restrict'
  assert_contains "$out" 'permitopen="172.30.0.2:3306",permitopen="127.0.0.1:5000"'
  assert_contains "$out" 'ssh-ed25519 AAAA k'
  assert_not_contains "$out" '@'
}
test_install_link_local_dry_run() {
  out="$(bash "$INSTALL_HA" --site local --dry-run --enable 2>&1)"
  assert_contains "$out" "172.21.0.0/16"
  assert_contains "$out" "172.21.0.1"
  assert_contains "$out" "3308"
  assert_contains "$out" "/etc/systemd/system/golden-link.service"
  assert_contains "$out" "systemctl daemon-reload"
  assert_contains "$out" "systemctl enable --now golden-link"
  assert_contains "$out" "/etc/golden-ha"
  assert_not_contains "$out" "0.0.0.0"
}
test_install_ha_rejects_bad_site() {
  assert_fails bash "$INSTALL_HA" --site nowhere --dry-run
  assert_fails bash "$INSTALL_HA" --dry-run
}
test_install_link_vps_restores_on_sshd_t_failure() {
  out="$(bash "$INSTALL_HA" --site vps --dry-run 2>&1)"
  assert_contains "$out" "sshd -t || { restore previous"
  assert_contains "$out" "cp -p /etc/ssh/sshd_config.d/golden-link.conf"
  assert_contains "$out" "sshd -T -C user=golden-link"
}
test_install_link_vps_rejects_bad_egress_ip() {
  echo 'ssh-ed25519 AAAA k' > "$TMP/k.pub"
  for ip in '1.2.3.4",command="x' '1.2.3.*' '1.2.3.4,5.6.7.8' '::1' 'abc'; do
    assert_fails bash "$INSTALL_HA" --site vps --dry-run --egress-ip "$ip" --pubkey-file "$TMP/k.pub"
  done
  bash "$INSTALL_HA" --site vps --dry-run --egress-ip 203.0.113.0/24 --pubkey-file "$TMP/k.pub" >/dev/null 2>&1
}
test_install_link_vps_rejects_pubkey_with_options() {
  echo 'command="x" ssh-ed25519 AAAA k' > "$TMP/k.pub"
  assert_fails bash "$INSTALL_HA" --site vps --dry-run --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub"
}
test_sshd_snippet_hardening_and_unit_ordering() {
  s="$HA_SRC_DIR/vps/sshd-golden-link.conf"
  for d in 'PermitTTY no' 'X11Forwarding no' 'AllowAgentForwarding no' 'AuthenticationMethods publickey' 'KbdInteractiveAuthentication no'; do grep -qF "$d" "$s"; done
  grep -qF 'After=network-online.target docker.service' "$HA_SRC_DIR/systemd/golden-link.service"
  grep -qF 'Wants=network-online.target' "$HA_SRC_DIR/systemd/golden-link.service"
}
test_install_link_local_link_bind() {
  out="$(bash "$INSTALL_HA" --site local --dry-run --link-bind 172.21.128.0 2>&1)"
  assert_contains "$out" "to 172.21.128.0 port 3308"
  assert_contains "$out" "/etc/systemd/system/golden-link.service.d/link-bind.conf"
  assert_contains "$out" "Environment=HA_LINK_BIND=172.21.128.0"
  assert_contains "$out" "set HA_LINK_BIND=172.21.128.0"
  assert_not_contains "$out" "to 172.21.0.1 port"
}
test_install_link_local_link_bind_default() {
  out="$(bash "$INSTALL_HA" --site local --dry-run 2>&1)"
  assert_contains "$out" "to 172.21.0.1 port 3308"
  assert_contains "$out" "Environment=HA_LINK_BIND=172.21.0.1"
}
test_install_link_bind_rejected() {
  assert_fails bash "$INSTALL_HA" --site vps --dry-run --link-bind 172.21.128.0
  for ip in 'abc' '172.21.128.0/16' '1.2.3.4 -R x' '0.0.0.0' '::1'; do
    assert_fails bash "$INSTALL_HA" --site local --dry-run --link-bind "$ip"
  done
}
test_install_link_local_staged_writes_dropin_and_env() {
  local r="$TMP/root-lb"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site local --link-bind 172.21.128.0 >"$TMP/o" 2>&1 || { cat "$TMP/o"; return 1; }
  d="$r/etc/systemd/system/golden-link.service.d/link-bind.conf"
  assert_file "$d"
  assert_contains "$(cat "$d")" "Environment=HA_LINK_BIND=172.21.128.0"
  assert_eq "$(grep '^HA_LINK_BIND=' "$r/etc/golden-ha/ha.env")" "HA_LINK_BIND=172.21.128.0"
  # a re-run without --link-bind keeps the value in ha.env
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site local >"$TMP/o" 2>&1 || { cat "$TMP/o"; return 1; }
  assert_contains "$(cat "$d")" "Environment=HA_LINK_BIND=172.21.128.0"
  assert_eq "$(grep -c '^HA_LINK_BIND=' "$r/etc/golden-ha/ha.env")" 1
}
