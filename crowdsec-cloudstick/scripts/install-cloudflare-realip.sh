#!/usr/bin/env bash
# 在 CloudStick 的 /etc/nginx-cs 安装 Cloudflare Real IP 配置
# 用法：
#   sudo bash install-cloudflare-realip.sh           # 安装
#   sudo bash install-cloudflare-realip.sh --remove  # 卸载
#   sudo bash install-cloudflare-realip.sh --no-reload  # 只写文件并 nginx -t
set -euo pipefail

PREFIX="/etc/nginx-cs"
NGINX_CONF="$PREFIX/nginx.conf"
SRC="/root/crowdsec-cloudstick/configs/nginx-cloudflare-realip.conf"
MODE="add"
RELOAD=1

for arg in "$@"; do
    case "$arg" in
        --remove) MODE="remove" ;;
        --no-reload) RELOAD=0 ;;
        -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
        *) echo "未知参数: $arg" >&2; exit 2 ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then echo "请用 sudo 或 root 运行" >&2; exit 1; fi
[ -f "$NGINX_CONF" ] || { echo "找不到 $NGINX_CONF" >&2; exit 1; }

# 判断 http {} include 的目录
# CloudStick 实测：conf.d/*/*.conf 是两层子目录，顶层放文件不会被 include；
# extra.d/*.conf 才是一层 include，是唯一可直接放全局配置的目录。
INCLUDE_DIR="$PREFIX/extra.d"
if ! grep -Eq "include[[:space:]]+[^;]*extra\.d/\*\.conf" "$NGINX_CONF"; then
    echo "未在 $NGINX_CONF 找到 extra.d/*.conf 的 include。" >&2
    echo "请执行: grep -n include $NGINX_CONF 后修改脚本的目录判断。" >&2
    exit 1
fi

TARGET="$INCLUDE_DIR/zz-cloudflare-realip.conf"
BACKUP=""
STAMP="$(date +%Y%m%d%H%M%S)"

if [ -e "$TARGET" ]; then
    BACKUP="${TARGET}.bak.${STAMP}"
    cp -a "$TARGET" "$BACKUP"
    echo "已备份: $BACKUP"
fi

rollback() {
    if [ -n "$BACKUP" ]; then mv -f "$BACKUP" "$TARGET"; echo "已回滚" >&2
    else rm -f "$TARGET"; echo "已删除新装文件" >&2; fi
}

# ---------- 定位 nginx 二进制 ----------
# sudo 会重置 PATH，command -v nginx 常常失效；CloudStick 的 nginx 也不在 /usr/sbin。
# 已实测 nginx.conf 指定 pid /run/nginx-cs.pid，优先从 pid 文件反推（最可靠）。
find_nginx_bin() {
    local p exe pid
    for p in /run/nginx-cs.pid /run/nginx.pid /var/run/nginx-cs.pid; do
        if [ -r "$p" ]; then
            pid="$(cat "$p" 2>/dev/null | tr -d '[:space:]')"
            if [ -n "$pid" ] && [ -r "/proc/$pid/exe" ]; then
                exe="$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)"
                if [ -n "$exe" ] && [ -x "$exe" ]; then echo "$exe"; return 0; fi
            fi
        fi
    done
    p="$(command -v nginx 2>/dev/null || true)"
    if [ -n "$p" ] && [ -x "$p" ]; then echo "$p"; return 0; fi
    for p in /usr/local/nginx-cs/sbin/nginx /etc/nginx-cs/sbin/nginx /usr/sbin/nginx \
             /usr/local/nginx/sbin/nginx /usr/local/sbin/nginx /opt/nginx/sbin/nginx \
             /usr/bin/nginx /etc/nginx/sbin/nginx; do
        if [ -x "$p" ]; then echo "$p"; return 0; fi
    done
    p="$(ps -eo pid,comm 2>/dev/null | awk '$2 ~ /^nginx$/ {print $1; exit}')"
    if [ -n "$p" ] && [ -r "/proc/$p/exe" ]; then
        exe="$(readlink -f "/proc/$p/exe" 2>/dev/null || true)"
        if [ -n "$exe" ] && [ -x "$exe" ]; then echo "$exe"; return 0; fi
    fi
    p="$(find /usr /opt /etc -maxdepth 6 -type f -name nginx -perm -u+x 2>/dev/null | head -1)"
    if [ -n "$p" ] && [ -x "$p" ]; then echo "$p"; return 0; fi
    return 1
}

NGINX_BIN="$(find_nginx_bin || true)"
if [ -z "$NGINX_BIN" ]; then
    echo "找不到 nginx 可执行文件。请执行: ps -ef | grep nginx | head" >&2
    exit 1
fi
echo "nginx 路径: $NGINX_BIN"

# 安装前检查 realip 模块是否编译进 nginx
if [ "$MODE" = "add" ]; then
    if ! "$NGINX_BIN" -V 2>&1 | grep -q 'with-http_realip_module'; then
        echo "错误：当前 nginx 未编译 --with-http_realip_module。" >&2
        echo "set_real_ip_from 会报 unknown directive，安装中止。" >&2
        echo "" >&2
        echo "提示：先看 access.log 第一列是不是真实 IP：" >&2
        echo "  tail -n 5 /home/*/logs/*/nginx-cs/access.log" >&2
        echo "如果第一列已经是真实客户端 IP（而非 172.68.x.x 等 CF 节点），" >&2
        echo "说明站点没有走 CF 反代，本来就不需要 Real IP，跳过此步即可。" >&2
        exit 1
    fi
    [ -f "$SRC" ] || { echo "找不到 $SRC" >&2; exit 1; }
    cp "$SRC" "$TARGET"
    echo "已安装: $TARGET"
else
    rm -f "$TARGET"
    echo "已移除: $TARGET"
fi

if ! "$NGINX_BIN" -t -c "$NGINX_CONF"; then
    echo "nginx -t 失败。" >&2
    if [ "$MODE" = "add" ]; then rollback; fi
    exit 1
fi

if [ "$RELOAD" -eq 1 ]; then
    RELOADED=0
    for svc in nginx-cs nginx nginxcs cs-nginx; do
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$svc" 2>/dev/null; then
            systemctl reload "$svc" && { echo "已 reload 服务: $svc"; RELOADED=1; break; }
        fi
    done
    if [ "$RELOADED" -eq 0 ]; then
        "$NGINX_BIN" -s reload -c "$NGINX_CONF" && echo "已用 nginx -s reload"
    fi
else
    echo "未 reload；手动执行: sudo $NGINX_BIN -s reload -c $NGINX_CONF"
fi

echo ""
echo "验证 realip 是否生效（看 access.log 第一列是否为真实 IP，而非 172.68.x.x 等 CF 节点）："
echo "  tail -n 5 /home/*/logs/*/nginx-cs/access.log"
echo ""
echo "安全提醒：必须限制源站只接受 Cloudflare IP 段访问 80/443，"
echo "否则攻击者可伪造 CF-Connecting-IP 绕过限速与 CrowdSec 封禁。"
echo "详见 seo-geo-rate-limit.md 第 2.5 节。"
