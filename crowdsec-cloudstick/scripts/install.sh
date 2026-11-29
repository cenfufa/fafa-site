#!/usr/bin/env bash
# CloudStick + CrowdSec 一键部署脚本
# 用法: sudo bash install.sh [--bouncer auto|nftables|ipset|none]
#   auto     (默认) 自动判断：iptables 基于 nf_tables -> nftables，否则 -> ipset
#   nftables 新建独立 nftables 表，与 CSF 完全隔离（推荐）
#   ipset    set-only 模式，通过 csfpost 钩子在 CSF 重启后重建规则
#   none     只做检测，不安装 Bouncer（观察期用）
#
# 上传整个 crowdsec-cloudstick 目录到服务器后执行。
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_DIR="$SRC_DIR/configs"
BOUNCER=auto

while [ $# -gt 0 ]; do
  case "$1" in
    --bouncer) BOUNCER="${2:-auto}"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: 请用 root 执行" >&2
  exit 1
fi

if [ ! -d "$CONFIG_DIR" ]; then
  echo "ERROR: 找不到配置目录 $CONFIG_DIR，请上传整个 crowdsec-cloudstick 目录" >&2
  exit 1
fi

case "$BOUNCER" in
  auto|nftables|ipset|none) ;;
  *) echo "ERROR: --bouncer 只能是 auto|nftables|ipset|none" >&2; exit 1 ;;
esac

if [ "$BOUNCER" = "auto" ]; then
  if iptables -V 2>/dev/null | grep -q 'nf_tables'; then
    BOUNCER=nftables
  else
    BOUNCER=ipset
  fi
fi

BACKUP="/root/crowdsec-cloudstick-backup-$(date +%F-%H%M%S)"
mkdir -p "$BACKUP"
echo "==> 备份目录: $BACKUP"

log() { echo "==> $*"; }

# ---------- 1. 安装 CrowdSec 引擎 ----------
if ! command -v cscli >/dev/null 2>&1; then
  log "添加 CrowdSec 官方仓库"
  curl -s https://install.crowdsec.net | sh
fi
if ! dpkg -s crowdsec >/dev/null 2>&1; then
  log "安装 crowdsec"
  DEBIAN_FRONTEND=noninteractive apt-get update -y
  DEBIAN_FRONTEND=noninteractive apt-get install -y crowdsec
fi

# ---------- 2. 安装检测集合 ----------
for col in \
  crowdsecurity/nginx \
  crowdsecurity/wordpress \
  crowdsecurity/http-cve \
  crowdsecurity/whitelist-good-actors \
  crowdsecurity/sshd
do
  log "安装集合 $col"
  cscli collections install "$col" >/dev/null 2>&1 || true
done

# ---------- 3. 写入采集 / 白名单 / 场景 / 策略 ----------
[ -f /etc/crowdsec/profiles.yaml ] && cp -a /etc/crowdsec/profiles.yaml "$BACKUP/profiles.yaml"

log "写入 CloudStick 日志采集配置"
mkdir -p /etc/crowdsec/acquis.d
cp -a "$CONFIG_DIR/acquis-cloudstick.yaml" /etc/crowdsec/acquis.d/cloudstick.yaml

log "写入可信 IP 白名单（请确认 configs/whitelist-cloudstick.yaml 已改为真实 IP）"
mkdir -p /etc/crowdsec/parsers/s02-enrich
cp -a "$CONFIG_DIR/whitelist-cloudstick.yaml" /etc/crowdsec/parsers/s02-enrich/cloudstick-trusted.yaml

log "写入 WordPress 补充爆破场景"
mkdir -p /etc/crowdsec/scenarios
cp -a "$CONFIG_DIR/scenarios-cloudstick-wp-extra.yaml" /etc/crowdsec/scenarios/cloudstick-wp-extra.yaml

log "写入决策策略（观察期 1h，高危 4h）"
cp -a "$CONFIG_DIR/profiles-cloudstick.yaml" /etc/crowdsec/profiles.yaml

log "校验配置"
crowdsec -t

# ---------- 4. 安装 Bouncer ----------
if [ "$BOUNCER" != "none" ]; then
  if [ "$BOUNCER" = "nftables" ]; then
    log "安装 nftables Bouncer（独立表，不进 CSF 规则链）"
    DEBIAN_FRONTEND=noninteractive apt-get install -y crowdsec-firewall-bouncer-nftables
    MODE=nftables
  else
    log "安装 iptables 包，使用 ipset set-only 模式"
    DEBIAN_FRONTEND=noninteractive apt-get install -y ipset crowdsec-firewall-bouncer-iptables
    MODE=ipset
  fi

  CFG=/etc/crowdsec/bouncers/cs-firewall-bouncer.yaml
  [ -f "$CFG" ] && cp -a "$CFG" "$BACKUP/cs-firewall-bouncer.yaml"

  if [ -f "$CFG" ] && grep -q '^api_key:' "$CFG"; then
    API_KEY="$(grep '^api_key:' "$CFG" | head -1 | sed -E 's/^api_key:[[:space:]]*//' | tr -d '\047\042')"
  else
    API_KEY="$(cscli bouncers add cloudstick-csf-bouncer -o raw | tr -d '\r\n')"
  fi
  if [ -z "$API_KEY" ]; then
    echo "ERROR: 无法获取 Bouncer API key" >&2
    exit 1
  fi

  if [ "$MODE" = "nftables" ]; then
    cat > "$CFG" <<YAML
api_url: http://127.0.0.1:8080/
api_key: ${API_KEY}
mode: nftables
update_frequency: 10s
log_mode: file
log_dir: /var/log/
log_level: info
disable_ipv6: false
nftables:
  ipv4:
    enabled: true
    set-only: false
    table: crowdsec
    chain: crowdsec-chain
  ipv6:
    enabled: true
    set-only: false
    table: crowdsec6
    chain: crowdsec6-chain
YAML
  else
    cat > "$CFG" <<YAML
api_url: http://127.0.0.1:8080/
api_key: ${API_KEY}
mode: ipset
update_frequency: 10s
log_mode: file
log_dir: /var/log/
log_level: info
disable_ipv6: false
blacklists_ipv4: crowdsec-blacklists
blacklists_ipv6: crowdsec6-blacklists
YAML
    log "安装 CSF post 钩子（每次 CSF 重启后自动重建 ipset 规则）"
    install -m 0755 "$CONFIG_DIR/csf-crowdsec-ipset.sh" /etc/crowdsec/csf-crowdsec-ipset.sh
    CSFPOST=/usr/local/csf/bin/csfpost.sh
    if [ ! -f "$CSFPOST" ] && [ -f /etc/csf/csfpost.sh ]; then
      CSFPOST=/etc/csf/csfpost.sh
    fi
    if [ ! -f "$CSFPOST" ]; then
      mkdir -p "$(dirname "$CSFPOST")"
      printf '#!/bin/sh\n' > "$CSFPOST"
    fi
    cp -a "$CSFPOST" "$BACKUP/$(basename "$CSFPOST")"
    if ! grep -q 'crowdsec-csf-bouncer-hook' "$CSFPOST"; then
      cat >> "$CSFPOST" <<'SH'

# BEGIN crowdsec-csf-bouncer-hook
if [ -x /etc/crowdsec/csf-crowdsec-ipset.sh ]; then
  /etc/crowdsec/csf-crowdsec-ipset.sh
fi
# END crowdsec-csf-bouncer-hook
SH
    fi
    chmod +x "$CSFPOST"
    /etc/crowdsec/csf-crowdsec-ipset.sh
  fi

  chmod 600 "$CFG"
  log "启动 Bouncer"
  systemctl enable --now crowdsec-firewall-bouncer
fi

# ---------- 5. 重启并验证 ----------
log "重启 CrowdSec"
systemctl enable --now crowdsec
systemctl restart crowdsec

echo ""
echo "==================== 部署完成 ===================="
echo "Bouncer 模式: $BOUNCER"
echo "配置备份:    $BACKUP"
echo ""
echo "请依次检查："
echo "  sudo cscli collections list"
echo "  sudo cscli bouncers list"
echo "  sudo cscli metrics show acquisition"
echo "  sudo cscli alerts list -s 'http' --since 24h"
echo "  sudo tail -n 50 /var/log/crowdsec-firewall-bouncer.log"
if [ "$BOUNCER" = "nftables" ]; then
  echo "  sudo nft list ruleset | grep -i crowdsec"
else
  echo "  sudo ipset list crowdsec-blacklists | head"
fi
echo ""
echo "注意: 请勿使用 'cscli decisions delete --all'，它会同时删除社区决策。"
