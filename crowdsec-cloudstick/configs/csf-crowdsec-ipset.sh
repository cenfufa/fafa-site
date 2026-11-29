#!/bin/sh
# 目标路径: /etc/crowdsec/csf-crowdsec-ipset.sh  (chmod +x)
# 用途: 在 CSF 规则加载完成后重建 CrowdSec 使用的 ipset 与 iptables 规则。
# 只有选择 ipset set-only 方案时才需要；nftables 方案不需要此文件。

set -e

V4SET=crowdsec-blacklists
V6SET=crowdsec6-blacklists

ipset create "$V4SET" hash:ip timeout 0 maxelem 150000 2>/dev/null || true
ipset create "$V6SET" hash:ip timeout 0 family inet6 maxelem 150000 2>/dev/null || true

iptables -C INPUT -m set --match-set "$V4SET" src -j DROP 2>/dev/null || \
  iptables -I INPUT 1 -m set --match-set "$V4SET" src -j DROP

if command -v ip6tables >/dev/null 2>&1; then
  ip6tables -C INPUT -m set --match-set "$V6SET" src -j DROP 2>/dev/null || \
    ip6tables -I INPUT 1 -m set --match-set "$V6SET" src -j DROP
fi

logger -t crowdsec-csf "CrowdSec ipsets and iptables rules ensured"
