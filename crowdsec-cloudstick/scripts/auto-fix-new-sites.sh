#!/usr/bin/env bash
# 自动巡检：CloudStick 新增网站后，自动给它的 access_log 补上 cs_cf 格式
#
# 原理：geo / 限速在 http 级全局生效，新站点自动覆盖；但每个站点的 access_log
# 行是各写各的，新站点默认不带 cs_cf → 日志第一列变回 CF 节点 IP，CrowdSec 会误封。
# 本脚本定时扫描 vhosts.d，发现待处理站点就调用 install-cf-origin-setup.sh --sites-only。
#
# 用法：
#   sudo bash auto-fix-new-sites.sh                    # 立即巡检一次（默认）
#   sudo bash auto-fix-new-sites.sh --check            # 只报告，不改动
#   sudo bash auto-fix-new-sites.sh --install-cron 5   # 装定时巡检（每 5 分钟）
#   sudo bash auto-fix-new-sites.sh --remove-cron      # 卸载定时巡检
#   sudo bash auto-fix-new-sites.sh --status           # 查看 cron 与最近日志
#   sudo bash auto-fix-new-sites.sh --once --verbose   # 巡检并把日志同时打到屏幕
set -euo pipefail

ROOT="${ROOT:-/root/crowdsec-cloudstick}"
PREFIX="${PREFIX:-/etc/nginx-cs}"
SCRIPT="$ROOT/scripts/install-cf-origin-setup.sh"
PRE_TARGET="$PREFIX/vhosts.d/00-cf-origin-pre.conf"
RATE_TARGET="$PREFIX/extra.d/zz-cf-origin-setup.conf"
LOG_FILE="${LOG_FILE:-/var/log/crowdsec-cloudstick/auto-sites.log}"
LOCK_FILE="${LOCK_FILE:-/var/lock/crowdsec-auto-sites.lock}"
CRON_TAG="crowdsec-cf-auto-sites"

ACTION="once"
INTERVAL=5
VERBOSE=0

for arg in "$@"; do
    case "$arg" in
        --once) ACTION="once" ;;
        --check) ACTION="check" ;;
        --install-cron) ACTION="install-cron" ;;
        --remove-cron) ACTION="remove-cron" ;;
        --status) ACTION="status" ;;
        --verbose) VERBOSE=1 ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        [0-9]*) if [ "$ACTION" = "install-cron" ]; then INTERVAL="$arg"; else echo "未知参数: $arg" >&2; exit 2; fi ;;
        *) echo "未知参数: $arg" >&2; echo "间隔请用 --install-cron 5 这种写法" >&2; exit 2 ;;
    esac
done

# --install-cron 后面可跟数字
if [ "$ACTION" = "install-cron" ]; then
    for arg in "$@"; do
        case "$arg" in
            --install-cron) ;;
            [0-9]*) INTERVAL="$arg" ;;
        esac
    done
    if ! [[ "$INTERVAL" =~ ^[0-9]+$ ]] || [ "$INTERVAL" -lt 1 ] || [ "$INTERVAL" -gt 59 ]; then
        echo "巡检间隔需在 1~59 分钟之间" >&2
        exit 2
    fi
fi

if [ "$ACTION" != "status" ] && [ "$(id -u)" -ne 0 ]; then
    echo "请用 sudo 或 root 运行" >&2
    exit 1
fi
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true

log() {
    local line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    if [ "$VERBOSE" -eq 1 ]; then echo "$line"; fi
    echo "$line" >> "$LOG_FILE" 2>/dev/null || true
}

scan_pending() {
    grep -rlE '^[[:space:]]*access_log[[:space:]]+' "$PREFIX/vhosts.d" 2>/dev/null | while IFS= read -r f; do
        n=$(awk '/^[[:space:]]*access_log[[:space:]]+/ && $0 !~ /cs_cf/ { c++ } END { print c+0 }' "$f" 2>/dev/null || echo 0)
        if [ "${n:-0}" -gt 0 ]; then echo "$f"; fi
    done
}

do_scan() {
    if [ ! -f "$PRE_TARGET" ] || [ ! -f "$RATE_TARGET" ]; then
        log "跳过：全局配置未安装（缺 $PRE_TARGET 或 $RATE_TARGET），请先跑 install-cf-origin-setup.sh"
        return 0
    fi
    local pending
    pending="$(scan_pending)"
    if [ -z "$pending" ]; then
        log "巡检完成：没有待处理的新站点"
        return 0
    fi
    log "发现待处理站点：$(echo "$pending" | tr '\n' ' ')"
    if [ "$ACTION" = "check" ]; then
        echo "$pending"
        return 1
    fi
    if [ ! -f "$SCRIPT" ]; then
        log "找不到 $SCRIPT，无法自动修复"
        return 1
    fi
    if bash "$SCRIPT" --sites-only >> "$LOG_FILE" 2>&1; then
        log "已自动补齐 cs_cf 并 reload"
    else
        log "自动补齐失败（nginx -t 失败时已回滚），详见 $LOG_FILE"
        return 1
    fi
}

install_cron() {
    command -v crontab >/dev/null 2>&1 || { echo "找不到 crontab 命令" >&2; exit 1; }
    local old line
    old="$(crontab -l 2>/dev/null | grep -v "$CRON_TAG" || true)"
    line="*/$INTERVAL * * * * /bin/bash $ROOT/scripts/auto-fix-new-sites.sh --once >/dev/null 2>&1 # $CRON_TAG"
    printf '%s\n%s\n' "$old" "$line" | crontab -
    echo "已安装定时巡检：每 $INTERVAL 分钟一次"
    echo "  $line"
    echo "日志：$LOG_FILE"
}

remove_cron() {
    command -v crontab >/dev/null 2>&1 || { echo "找不到 crontab 命令" >&2; exit 1; }
    local old
    old="$(crontab -l 2>/dev/null | grep -v "$CRON_TAG" || true)"
    if [ -n "$old" ]; then
        printf '%s\n' "$old" | crontab -
    else
        crontab -r 2>/dev/null || true
    fi
    echo "已移除定时巡检（其他 crontab 条目保留）"
}

show_status() {
    echo "=== 定时巡检 ==="
    crontab -l 2>/dev/null | grep "$CRON_TAG" || echo "未安装"
    echo "=== 日志：$LOG_FILE ==="
    tail -n 20 "$LOG_FILE" 2>/dev/null || echo "（暂无日志）"
}

# 并发保护在 once/check 分支里用 flock 处理，避免 cron 与手动执行打架
case "$ACTION" in
    once|check)
        if command -v flock >/dev/null 2>&1; then
            exec 9>"$LOCK_FILE" 2>/dev/null || true
            if ! flock -n 9 2>/dev/null; then
                log "另一个巡检正在运行，本次退出"
                exit 0
            fi
        fi
        do_scan
        ;;
    install-cron) install_cron "$INTERVAL" ;;
    remove-cron) remove_cron ;;
    status) show_status ;;
esac
