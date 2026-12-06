# OLT VPN: TCP MSS clamp

**Symptom:** NMS shows every OLT Down; `airlink-nms-golden` logs loop on
`TLS: Initial packet ... Connection reset / Inactivity timeout` and never reach `Peer Connection Initiated`.
Mobile clients can connect, so the VPN server is fine.

**Cause:** the path from this host to the VPN server (`182.93.80.178:1194/tcp`) drops full-size packets
(DF ping works at 1400 bytes, fails at 1472) and ICMP "fragmentation needed" never comes back, so the
server's large TLS certificate segments are lost.

**Fix:** clamp MSS to 1200 on SYNs to that server (OUTPUT and FORWARD, since the NMS container's traffic is forwarded).
`install.sh` here installs `ovpn-mss-clamp.sh` + a oneshot systemd unit (idempotent, survives reboots).
A plain `iptables-persistent` save is avoided on purpose: it would also snapshot Docker's chains.

```bash
sudo deploy/vpn-mss-clamp/install.sh
docker restart airlink-nms-golden
```

If the VPN server IP/port changes, edit both in `ovpn-mss-clamp.sh` and re-run `install.sh`.
Remove: `systemctl disable --now ovpn-mss-clamp.service`, delete the two files, and `iptables -t mangle -D` the two rules.
