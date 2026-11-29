#!/usr/bin/env bash
# 一键自动化部署：Cloudflare 橙云源站保护
#   真实 IP 还原 + 按真实 IP 限速 + 用 CSF 把源站 80/443 锁成只有 CF 能访问
# 用法：
#   sudo bash deploy-cf-origin-protection.sh                 # 交互确认后部署（限速为 dry_run 观察期）
#   sudo bash deploy-cf-origin-protection.sh --yes           # 全自动，不询问（推荐自动化环境）
#   sudo bash deploy-cf-origin-protection.sh --yes --live    # 全自动，并直接启用 429 拦截
#   sudo bash deploy-cf-origin-protection.sh --skip-realip   # 已装真实 IP 还原，只做 CSF 锁源站
#   sudo bash deploy-cf-origin-protection.sh --verify        # 只做验收检查
#   sudo bash deploy-cf-origin-protection.sh --remove        # 一键回滚：先解 CSF，再还原 Nginx
#   sudo bash deploy-cf-origin-protection.sh --force         # 跳过「是否真的走 CF」预检（谨慎）
set -euo pipefail

ROOT="${ROOT:-/root/crowdsec-cloudstick}"
REALIP_SCRIPT="$ROOT/scripts/install-cf-origin-setup.sh"
CSF_SCRIPT="$ROOT/scripts/install-cf-csf-origin-lock.sh"
CHECK_SCRIPT="$ROOT/scripts/check-cloudflare-ip-ranges.sh"
LOG_GLOB="${LOG_GLOB:-/home/*/logs/*/nginx-cs/access.log}"
CSF_CONF="${CSF_CONF:-/etc/csf/csf.conf}"
CSF_ALLOW="${CSF_ALLOW:-/etc/csf/csf.allow}"
NGINX_DIR="${NGINX_DIR:-/etc/nginx-cs}"
BACKROOT="$ROOT/backups"

ASSUME_YES=0
LIVE=0
SKIP_REALIP=0
VERIFY_ONLY=0
REMOVE=0
FORCE=0

log()  { echo "[*] $*"; }
warn() { echo "[!] $*" >&2; }
die()  { echo "[x] $*" >&2; exit 2; }
usage() { sed -n '2,10p' "$0"; }

for arg in "$@"; do
    case "$arg" in
        --yes) ASSUME_YES=1 ;;
        --live) LIVE=1 ;;
        --skip-realip) SKIP_REALIP=1 ;;
        --verify) VERIFY_ONLY=1 ;;
        --remove) REMOVE=1 ;;
        --force) FORCE=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "请用 sudo 或 root 运行"
for s in "$REALIP_SCRIPT" "$CSF_SCRIPT" "$CHECK_SCRIPT"; do
    [ -f "$s" ] || die "缺少脚本: $s（请把整个 crowdsec-cloudstick 目录上传到 $ROOT）"
done
command -v csf >/dev/null 2>&1 || die "找不到 csf 命令"
[ -f "$CSF_CONF" ] || die "找不到 $CSF_CONF"
[ -d "$NGINX_DIR" ] || die "找不到 $NGINX_DIR"

# 判断 IP 是否属于 Cloudflare 官方段（用于预检与验收）
is_cf_ip() {
    case "$1" in
        173.245.*|103.21.244.*|103.22.200.*|103.31.4.*|141.101.*|108.162.*|190.93.*|188.114.*|197.234.240.*|198.41.*|162.158.*|104.16.*|104.24.*|172.64.*|131.0.72.*|2400:cb00:*|2606:4700:*|2803:f800:*|2405:b500:*|2405:8100:*|2a06:98c0:*|2c0f:f248:*)
            return 0 ;;
        *) return 1 ;;
    esac
}

count_cf_ips() {
    local ip cf=0 total=0
    while IFS= read -r ip; do
        [ -n "$ip" ] || continue
        total=$((total + 1))
        if is_cf_ip "$ip"; then cf=$((cf + 1)); fi
    done < <(tail -n 300 $LOG_GLOB 2>/dev/null | awk '{print $1}' | sort -u | head -30)
    echo "$cf $total"
}

# ---------- 一键回滚 ----------
if [ "$REMOVE" -eq 1 ]; then
    log "回滚：先解除 CSF 源站锁定，恢复直连能力"
    bash "$CSF_SCRIPT" --remove
    if [ "$SKIP_REALIP" -eq 0 ]; then
        log "回滚：还原 Nginx access_log 与限速配置"
        bash "$REALIP_SCRIPT" --remove
    fi
    echo "已回滚。请确认站点正常，并重新运行 --verify 检查残留。"
    exit 0
fi

# ---------- 预检 ----------
read -r CF_HITS TOTAL_HITS <<< "$(count_cf_ips)"
log "日志样本：共 $TOTAL_HITS 个来源 IP，其中 $CF_HITS 个属于 Cloudflare 段"

if [ "$CF_HITS" -eq 0 ] && [ "$FORCE" -eq 0 ] && [ "$VERIFY_ONLY" -eq 0 ]; then
    warn "日志第一列没有看到 Cloudflare 节点 IP。"
    warn "可能原因：① 站点其实没走 CF 橙云代理；② 已经装过真实 IP 还原。"
    warn "此时锁源站会让真实访客无法直连。确认要走 CF 请加 --force；已部署请改用 --verify。"
    exit 2
fi

TESTING_VAL="$(grep -E '^[[:space:]]*TESTING[[:space:]]*=' "$CSF_CONF" | head -n 1 | sed -E 's/^[^=]*=[[:space:]]*"?([^"]*)"?.*/\1/' || true)"
if [ "$VERIFY_ONLY" -eq 0 ]; then log "CSF TESTING=$TESTING_VAL（脚本会自动关闭测试模式）"; fi

if [ "$ASSUME_YES" -eq 0 ] && [ "$VERIFY_ONLY" -eq 0 ]; then
    echo "注意：接下来会修改 /etc/csf/csf.conf、/etc/csf/csf.allow 与 /etc/nginx-cs 站点配置。"
    echo "      请确认已保留 VNC / 救援模式，以免误锁 SSH。"
    read -r -p '输入 yes 确认继续: ' ANSWER
    [ "$ANSWER" = "yes" ] || { echo "已取消"; exit 1; }
fi

# ---------- 顶层备份 ----------
BK=""
if [ "$VERIFY_ONLY" -eq 0 ]; then
    TS="$(date +%Y%m%d%H%M%S)"
    BK="$BACKROOT/cf-origin-auto-$TS"
    mkdir -p "$BK"
    [ -f "$CSF_CONF" ]  && cp -a "$CSF_CONF"  "$BK/csf.conf"
    [ -f "$CSF_ALLOW" ] && cp -a "$CSF_ALLOW" "$BK/csf.allow"
    log "顶层备份目录: $BK（各子脚本另有自己的备份）"
fi

# ---------- 部署 ----------
if [ "$VERIFY_ONLY" -eq 0 ]; then
    if [ "$SKIP_REALIP" -eq 0 ]; then
        if [ "$LIVE" -eq 1 ]; then
            log "步骤 1/2：安装真实 IP 还原 + 限速（正式拦截模式 --live）"
            bash "$REALIP_SCRIPT" --live || die "真实 IP 还原/限速安装失败，请检查子脚本备份并回滚"
        else
            log "步骤 1/2：安装真实 IP 还原 + 限速（dry_run 观察期）"
            bash "$REALIP_SCRIPT" || die "真实 IP 还原/限速安装失败，请检查子脚本备份并回滚"
        fi
    else
        log "步骤 1/2：跳过真实 IP 还原（--skip-realip）"
    fi

    log "步骤 2/2：用 CSF 锁定源站 80/443 只允许 CF"
    bash "$CSF_SCRIPT" --set-testing-off --apply || die "CSF 源站锁定失败，请检查子脚本备份并回滚"
fi

# ---------- 验收 ----------
verify_all() {
    local rc=0 ip cf_after=0 rule_count
    echo ""
    echo "=== 验收 ==="

    while IFS= read -r ip; do
        [ -n "$ip" ] || continue
        if is_cf_ip "$ip"; then cf_after=$((cf_after + 1)); fi
    done < <(tail -n 20 $LOG_GLOB 2>/dev/null | awk '{print $1}' | sort -u | head -10)
    if [ "$cf_after" -gt 0 ]; then
        warn "日志第一列仍有 $cf_after 个 CF 节点 IP：真实 IP 还原可能未生效"
        rc=1
    else
        log "OK 日志第一列不是 CF 节点 IP"
    fi

    rule_count="$(grep -c '^tcp|in|d=443|s=' "$CSF_ALLOW" 2>/dev/null || true)"
    if [ "${rule_count:-0}" -ge 22 ]; then
        log "OK CSF 托管规则存在（443 方向 $rule_count 条）"
    else
        warn "CSF 托管规则不足（443 方向只有 ${rule_count:-0} 条）"
        rc=1
    fi

    if bash "$CHECK_SCRIPT" --quiet; then
        log "OK CF 官方 IP 段与本机 CSF / Nginx 配置一致"
    else
        warn "CF IP 段一致性检查未通过（详见上面的 +/− 清单）"
        rc=1
    fi

    if command -v cscli >/dev/null 2>&1; then
        if cscli metrics show acquisition 2>/dev/null | grep -q 'nginx-cs'; then
            log "OK CrowdSec 已采集 nginx-cs 日志"
        else
            warn "CrowdSec 采集指标里还没看到 nginx-cs（可稍后重试）"
        fi
    fi
    return "$rc"
}

if ! verify_all; then
    echo "部署完成但有验收项未通过，请按上面的警告处理，或从 ${BK:-<未创建顶层备份>} 恢复。" >&2
    exit 1
fi

if [ "$VERIFY_ONLY" -eq 1 ]; then
    echo "验收完成。"
    exit 0
fi

echo ""
log "全部完成。下一步："
echo "  1) 从非 CF 网络直连源站验证应被拒绝/超时："
echo "     curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/"
echo "  2) 经过 CF 的域名访问应仍是 200：curl -sI https://你的域名/ | head -n 1"
if [ "$LIVE" -eq 0 ] && [ "$SKIP_REALIP" -eq 0 ]; then
    echo "  3) 限速目前是 dry_run 观察期；观察 3 天无误伤后执行："
    echo "     sudo bash $REALIP_SCRIPT --live"
fi
echo "  4) 回滚：sudo bash $0 --remove"
