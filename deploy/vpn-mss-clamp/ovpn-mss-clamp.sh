#!/bin/sh
# Clamp TCP MSS both ways for the OLT VPN server (path MTU ~1468; full-size packets are dropped). Idempotent.
# Outbound SYN: caps what the server sends us. Inbound SYN-ACK: caps what we send the server
# (our segment size is derived from the MSS the server advertises, 1460 -> 1500-byte frames that get dropped).
for chain in OUTPUT FORWARD; do
  iptables -t mangle -C $chain -p tcp -d 182.93.80.178 --dport 1194 --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1200 2>/dev/null \
  || iptables -t mangle -A $chain -p tcp -d 182.93.80.178 --dport 1194 --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1200
done
for chain in INPUT FORWARD; do
  iptables -t mangle -C $chain -p tcp -s 182.93.80.178 --sport 1194 --tcp-flags SYN,ACK SYN,ACK -j TCPMSS --set-mss 1200 2>/dev/null \
  || iptables -t mangle -A $chain -p tcp -s 182.93.80.178 --sport 1194 --tcp-flags SYN,ACK SYN,ACK -j TCPMSS --set-mss 1200
done
