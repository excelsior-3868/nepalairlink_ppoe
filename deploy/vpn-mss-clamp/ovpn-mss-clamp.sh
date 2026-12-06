#!/bin/sh
# Clamp TCP MSS toward the OLT VPN server (path drops full-size packets). Idempotent.
for chain in OUTPUT FORWARD; do
  iptables -t mangle -C $chain -p tcp -d 182.93.80.178 --dport 1194 --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1200 2>/dev/null \
  || iptables -t mangle -A $chain -p tcp -d 182.93.80.178 --dport 1194 --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1200
done
