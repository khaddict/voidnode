#!/bin/sh
# voidcore: expose :{{ port }} only to the reverse proxy and loopback. Idempotent.
set -e
PORT={{ port }}
PROXY={{ revproxy_ip }}
iptables -C INPUT -p tcp --dport "$PORT" -i lo -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport "$PORT" -i lo -j ACCEPT
iptables -C INPUT -p tcp --dport "$PORT" -s "$PROXY" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport "$PORT" -s "$PROXY" -j ACCEPT
iptables -C INPUT -p tcp --dport "$PORT" -j DROP 2>/dev/null || iptables -A INPUT -p tcp --dport "$PORT" -j DROP
