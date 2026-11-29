#!/usr/bin/env bash
# 在 CloudStick 的 /etc/nginx-cs 安装「爬虫限速」配置
# 用法：
#   sudo bash install-nginx-rate-limit.sh           # 安装并开启 dry_run（只记录不拦截）
#   sudo bash install-nginx-rate-limit.sh --live    # 正式启用拦截（去掉 dry_run）
#   sudo bash install-nginx-rate-limit.sh --remove  # 卸载限速配置
#   sudo bash install-nginx-rate-limit.sh --no-reload  # 只改文件并 nginx -t，不 reload
set -euo pipefail

PREFIX="/etc/nginx-cs"
NGINX_CONF="$PREFIX/nginx.conf"
SRC="/root/crowdsec-cloudstick/configs/nginx-crawler-rate-limit.conf"
MODE="dry"
RELOAD=1

for arg in "$@"; do
    case "$arg" in
        --live) MODE="live" ;;
        --remove) MODE="remove" ;;
        --no-reload) RELOAD=0 ;;
        -h|--help)
            sed -n '2,7p' "$0"
            exit 0 ;;
        *) echo "未知参数: $arg" >&2; exit 2 ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    echo "请用 sudo 或 root 运行" >&2
    exit 1
fi
[ -f "$NGINX_CONF" ] || { echo "找不到 $NGINX_CONF" >&2; exit 1; }

# 确定限速配置的放置目录。
# CloudStick 真实布局（/etc/nginx-cs/nginx.conf，已实测）：
#   include /etc/nginx-cs/vhosts.d/*.conf;      <- 站点 server 块，不放这里
#   include /etc/nginx-cs/conf.d/*/*.conf;      <- 两层子目录，顶层放文件不会被 include
#   include /etc/nginx-cs/extra.d/*.conf;       <- 唯一的一层 include，唯一正确目标
# 所以固定用 extra.d，并校验它确实被 include，避免误放 conf.d 导致"装了但没生效"。
INCLUDE_DIR="$PREFIX/extra.d"
if ! grep -Eq "include[[:space:]]+[^;]*extra\.d/\*\.conf" "$NGINX_CONF"; then
    echo "未在 $NGINX_CONF 中找到 extra.d/*.conf 的 include。" >&2
    echo "请先执行: grep -n include $NGINX_CONF" >&2
    echo "确认 http {} 块实际 include 的一层目录后，修改脚本的 INCLUDE_DIR。" >&2
    exit 1
fi

TARGET="$INCLUDE_DIR/zz-crawler-rate-limit.conf"
BACKUP=""
STAMP="$(date +%Y%m%d%H%M%S)"

# 备份原文件（如果存在）
if [ -e "$TARGET" ]; then
    BACKUP="${TARGET}.bak.${STAMP}"
    cp -a "$TARGET" "$BACKUP"
    echo "已备份原文件: $BACKUP"
fi

rollback() {
    if [ -n "$BACKUP" ]; then
        mv -f "$BACKUP" "$TARGET"
        echo "已回滚到: $TARGET" >&2
    else
        rm -f "$TARGET"
        echo "已删除新装的配置文件" >&2
    fi
}

if [ "$MODE" = "remove" ]; then
    rm -f "$TARGET"
    echo "已移除: $TARGET"
else
    [ -f "$SRC" ] || { echo "找不到 $SRC" >&2; exit 1; }
    cp "$SRC" "$TARGET"
    if [ "$MODE" = "live" ]; then
        sed -i -E 's/^#?[[:space:]]*limit_req_dry_run[[:space:]]+on;.*/# limit_req_dry_run on;  <- 已正式启用/' "$TARGET"
        echo "模式: 正式拦截（dry_run 已关闭）"
    else
        sed -i -E 's/^#?[[:space:]]*limit_req_dry_run[[:space:]]+on;.*/limit_req_dry_run on;/' "$TARGET"
        echo "模式: 观察期（dry_run on，只记录不拦截）"
    fi
    echo "已安装: $TARGET"
fi

# ---------- 定位 nginx 二进制 ----------
# sudo 会重置 PATH，command -v nginx 常常失效；CloudStick 的 nginx 也不在 /usr/sbin。
# 已实测 nginx.conf 指定 pid /run/nginx-cs.pid，所以优先从 pid 文件反推（最可靠）。
# 策略：pid 文件 → 运行进程反推 → PATH → 常见路径 → find 兜底
find_nginx_bin() {
    local p exe pid
    # 1) 从 nginx.conf 声明的 pid 文件反推（CloudStick 为 /run/nginx-cs.pid）
    for p in /run/nginx-cs.pid /run/nginx.pid /var/run/nginx-cs.pid; do
        if [ -r "$p" ]; then
            pid="$(cat "$p" 2>/dev/null | tr -d '[:space:]')"
            if [ -n "$pid" ] && [ -r "/proc/$pid/exe" ]; then
                exe="$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)"
                if [ -n "$exe" ] && [ -x "$exe" ]; then echo "$exe"; return 0; fi
            fi
        fi
    done

    # 2) 从运行中的 nginx master 进程反推
    p="$(ps -eo pid,comm 2>/dev/null | awk '$2 ~ /^nginx$/ {print $1; exit}')"
    if [ -n "$p" ] && [ -r "/proc/$p/exe" ]; then
        exe="$(readlink -f "/proc/$p/exe" 2>/dev/null || true)"
        if [ -n "$exe" ] && [ -x "$exe" ]; then echo "$exe"; return 0; fi
    fi

    # 3) PATH
    p="$(command -v nginx 2>/dev/null || true)"
    if [ -n "$p" ] && [ -x "$p" ]; then echo "$p"; return 0; fi

    # 4) 常见路径（CloudStick 定制版优先）
    for p in /usr/local/nginx-cs/sbin/nginx /etc/nginx-cs/sbin/nginx /usr/sbin/nginx \
             /usr/local/nginx/sbin/nginx /usr/local/sbin/nginx /opt/nginx/sbin/nginx \
             /usr/bin/nginx /etc/nginx/sbin/nginx; do
        if [ -x "$p" ]; then echo "$p"; return 0; fi
    done

    # 5) find 兜底
    p="$(find /usr /opt /etc -maxdepth 6 -type f -name nginx -perm -u+x 2>/dev/null | head -1)"
    if [ -n "$p" ] && [ -x "$p" ]; then echo "$p"; return 0; fi
    return 1
}

NGINX_BIN="$(find_nginx_bin || true)"
if [ -z "$NGINX_BIN" ]; then
    echo "找不到 nginx 可执行文件。请执行以下命令并把输出发我：" >&2
    echo "  ps -ef | grep nginx | head" >&2
    echo "  find / -name nginx -type f -perm -u+x 2>/dev/null | head" >&2
    exit 1
fi
echo "nginx 路径: $NGINX_BIN"

# 用 -c 显式指定配置，避免依赖编译时默认路径
if ! "$NGINX_BIN" -t -c "$NGINX_CONF"; then
    echo "nginx -t 失败，配置未生效。" >&2
    if [ "$MODE" != "remove" ]; then rollback; fi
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
    echo "按 --no-reload 要求，未执行 reload；手动执行: sudo $NGINX_BIN -s reload -c $NGINX_CONF"
fi

# Cloudflare 提示
if grep -Rqs 'CF-Connecting-IP' "$PREFIX" 2>/dev/null; then
    echo ""
    echo "注意：检测到配置中出现 CF-Connecting-IP。若站点经 Cloudflare 反代，"
    echo "请把限速配置里的 \$binary_remote_addr 换成 \$http_cf_connecting_ip，"
    echo "并限制源站只接受 Cloudflare IP 段访问，否则所有访客共用一个桶。"
fi

echo ""
echo "验证："
echo "  curl -A 'Googlebot' -o /dev/null -w 'Googlebot: %{http_code}\\n' https://你的域名/"
echo "  curl -A 'GPTBot'    -o /dev/null -w 'GPTBot: %{http_code}\\n' https://你的域名/"
echo "  sudo grep ' 429 ' /home/*/logs/*/nginx-cs/access.log | head"
