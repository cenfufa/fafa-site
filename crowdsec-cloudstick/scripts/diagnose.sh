#!/usr/bin/env bash
# CloudStick CrowdSec 排障: sudo bash diagnose.sh
# 只读检查，不做任何修改。
set -u

echo "===== A. 采集配置文件 ====="
ls -l /etc/crowdsec/acquis.d/ 2>/dev/null || echo "目录不存在"
for f in /etc/crowdsec/acquis.d/*.yaml; do
  [ -f "$f" ] || continue
  echo "--- $f"
  cat "$f"
done

echo ""
echo "===== B. CrowdSec 日志中的文件发现记录 ====="
if [ -f /var/log/crowdsec.log ]; then
  grep -Ei 'nginx-cs|No matching files|Adding file|datasource|inotify|permission' /var/log/crowdsec.log | tail -n 40 || echo "无相关记录"
else
  echo "/var/log/crowdsec.log 不存在，改查 journalctl"
fi
journalctl -u crowdsec --no-pager -n 200 2>/dev/null | grep -Ei 'nginx-cs|No matching files|Adding file|datasource|inotify|permission|error' | tail -n 30 || true

echo ""
echo "===== C. 引擎配置校验 ====="
crowdsec -t 2>&1 || echo "crowdsec -t 失败"

echo ""
echo "===== D. LAPI / Bouncer 状态 ====="
ss -lntp 2>/dev/null | grep -E ':8080' || echo "8080 端口未监听"
curl -s -o /dev/null -w 'LAPI health HTTP %{http_code}\n' http://127.0.0.1:8080/health || echo "health 请求失败"
cscli bouncers list 2>/dev/null || true
echo "--- 当前 Bouncer 使用的 key:"
grep '^api_key:' /etc/crowdsec/bouncers/cs-firewall-bouncer.yaml 2>/dev/null || echo "未找到配置"
echo "--- Bouncer 日志尾部:"
tail -n 25 /var/log/crowdsec-firewall-bouncer.log 2>/dev/null || true

echo ""
echo "===== E. 等待 45 秒后重新查看采集指标 ====="
sleep 45
cscli metrics show acquisition 2>/dev/null | sed -n '1,80p'

echo ""
echo "===== F. 最近 1 小时告警 ====="
cscli alerts list --since 1h 2>/dev/null | sed -n '1,30p'
