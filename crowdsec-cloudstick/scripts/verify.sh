#!/usr/bin/env bash
# 部署后自检: sudo bash verify.sh
set -u

echo "===== 1. 引擎状态 ====="
systemctl is-active crowdsec || true
cscli version | head -3

echo ""
echo "===== 2. 采集是否真的读到 CloudStick 日志 ====="
echo "--- 采集配置:"
ls -l /etc/crowdsec/acquis.d/ 2>/dev/null || true
[ -f /etc/crowdsec/acquis.d/cloudstick.yaml ] && cat /etc/crowdsec/acquis.d/cloudstick.yaml || echo "缺少 cloudstick.yaml"
echo "--- 指标（刚重启引擎时可能为空，等待 1 分钟再看）:"
cscli metrics show acquisition 2>/dev/null | sed -n '1,80p'
echo "--- 常见异常: 如果没有 /home/*/logs/*/nginx-cs/* 的行，运行 diagnose.sh"
echo "--- 排查: ls -l /home/*/logs/*/nginx-cs/access.log | head"
echo "--- 日志线索: grep -Ei 'nginx-cs|No matching files|Adding file' /var/log/crowdsec.log | tail -n 20"

echo ""
echo "===== 3. 已加载集合 ====="
cscli collections list 2>/dev/null | sed -n '1,60p'

echo ""
echo "===== 4. Bouncer 注册状态 ====="
cscli bouncers list 2>/dev/null

echo ""
echo "===== 5. 当前封禁决策 ====="
cscli decisions list 2>/dev/null | sed -n '1,40p'

echo ""
echo "===== 6. 规则落地（按模式自动判断） ====="
if grep -q '^mode: nftables' /etc/crowdsec/bouncers/cs-firewall-bouncer.yaml 2>/dev/null; then
  nft list ruleset 2>/dev/null | grep -i crowdsec | head -20 || echo "nftables 中未看到 crowdsec 表"
else
  ipset list crowdsec-blacklists 2>/dev/null | head -20 || echo "ipset 不存在"
  iptables -S INPUT 2>/dev/null | grep -i crowdsec || echo "iptables 中未看到 crowdsec 规则"
fi

echo ""
echo "===== 7. 日志回放验证（用真实站点日志试解析） ====="
SAMPLE="$(find /home -path '*/nginx-cs/access.log' -type f 2>/dev/null | head -1)"
if [ -n "$SAMPLE" ]; then
  echo "样本: $SAMPLE"
  TMP="$(mktemp)"
  tail -n 50 "$SAMPLE" > "$TMP"
  cscli explain --type nginx --file "$TMP" 2>/dev/null | sed -n '1,60p'
  rm -f "$TMP"
else
  echo "未找到站点日志"
fi

echo ""
echo "===== 8. 最近 Bouncer 日志 ====="
tail -n 30 /var/log/crowdsec-firewall-bouncer.log 2>/dev/null || true
