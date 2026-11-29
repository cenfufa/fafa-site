#!/usr/bin/env bash
# 走 Cloudflare 橙云代理的新服务器：还原真实 IP（无需 realip 模块）+ 爬虫限速
#
# 【重要】CloudStick nginx.conf 的 include 顺序是：vhosts.d/*.conf → conf.d → extra.d/*.conf。
# nginx 解析站点里的 "access_log ... cs_cf;" 时 cs_cf 必须已定义，所以定义文件必须
# 放在 vhosts.d/00-cf-origin-pre.conf（先于站点加载），限速放在 extra.d/zz-cf-origin-setup.conf。
#
# 用法：
#   sudo bash install-cf-origin-setup.sh            # 安装 + dry_run 观察期
#   sudo bash install-cf-origin-setup.sh --live     # 正式启用 429 拦截
#   sudo bash install-cf-origin-setup.sh --remove   # 卸载，恢复原 access_log
#   sudo bash install-cf-origin-setup.sh --sites-only  # 新增站点后只补它的 access_log，不改变 dry_run/live 状态
#   sudo bash install-cf-origin-setup.sh --no-reload  # 只改文件并 nginx -t
set -euo pipefail

PREFIX="/etc/nginx-cs"
NGINX_CONF="$PREFIX/nginx.conf"
ROOT="${ROOT:-/root/crowdsec-cloudstick}"
SRC="$ROOT/configs/nginx-cf-origin-setup.conf"
PRE_SRC="$ROOT/configs/nginx-cf-origin-pre.conf"
TARGET="$PREFIX/extra.d/zz-cf-origin-setup.conf"
PRE_TARGET="$PREFIX/vhosts.d/00-cf-origin-pre.conf"
BACKDIR="$ROOT/backups/cf-origin-$(date +%Y%m%d%H%M%S)"
MODE="dry"
RELOAD=1

for arg in "$@"; do
    case "$arg" in
        --live) MODE="live" ;;
        --remove) MODE="remove" ;;
        --sites-only) MODE="sites" ;;
        --no-reload) RELOAD=0 ;;
        -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
        *) echo "未知参数: $arg" >&2; exit 2 ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then echo "请用 sudo 或 root 运行" >&2; exit 1; fi
if [ "$MODE" = "sites" ]; then
    [ -f "$PRE_TARGET" ] || { echo "未找到 $PRE_TARGET，请先完整运行一次安装脚本" >&2; exit 1; }
    [ -f "$TARGET" ] || { echo "未找到 $TARGET，请先完整运行一次安装脚本" >&2; exit 1; }
fi
[ -f "$NGINX_CONF" ] || { echo "找不到 $NGINX_CONF" >&2; exit 1; }
if ! grep -Eq "include[[:space:]]+[^;]*extra\.d/\*\.conf" "$NGINX_CONF"; then
    echo "未在 $NGINX_CONF 找到 extra.d/*.conf 的 include，无法安装。" >&2
    exit 1
fi
if ! grep -Eq "include[[:space:]]+[^;]*vhosts\.d/\*\.conf" "$NGINX_CONF"; then
    echo "未在 $NGINX_CONF 找到 vhosts.d/*.conf 的 include，无法安装。" >&2
    exit 1
fi

# ---------- 定位 nginx 二进制 ----------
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
    p="$(ps -eo pid,comm 2>/dev/null | awk '$2 ~ /^nginx$/ {print $1; exit}')"
    if [ -n "$p" ] && [ -r "/proc/$p/exe" ]; then
        exe="$(readlink -f "/proc/$p/exe" 2>/dev/null || true)"
        if [ -n "$exe" ] && [ -x "$exe" ]; then echo "$exe"; return 0; fi
    fi
    p="$(command -v nginx 2>/dev/null || true)"
    if [ -n "$p" ] && [ -x "$p" ]; then echo "$p"; return 0; fi
    for p in /usr/local/nginx-cs/sbin/nginx /etc/nginx-cs/sbin/nginx /usr/sbin/nginx \
             /usr/local/nginx/sbin/nginx /usr/local/sbin/nginx /opt/nginx/sbin/nginx \
             /CloudStick/Packages/nginx-cs/sbin/nginx /usr/bin/nginx /etc/nginx/sbin/nginx; do
        if [ -x "$p" ]; then echo "$p"; return 0; fi
    done
    p="$(find /usr /opt /etc /CloudStick -maxdepth 6 -type f -name nginx -perm -u+x 2>/dev/null | head -1)"
    if [ -n "$p" ] && [ -x "$p" ]; then echo "$p"; return 0; fi
    return 1
}
NGINX_BIN="$(find_nginx_bin || true)"
if [ -z "$NGINX_BIN" ]; then
    echo "找不到 nginx 可执行文件。请执行并把输出发我：" >&2
    echo "  ps -ef | grep nginx | head" >&2
    echo "  find / -name nginx -type f -perm -u+x 2>/dev/null | head" >&2
    exit 1
fi
echo "nginx 路径: $NGINX_BIN"

# ---------- 找出所有站点 access_log（vhosts.d 下，递归） ----------
mapfile -t SITE_CONFS < <(grep -rlE '^[[:space:]]*access_log[[:space:]]+' "$PREFIX/vhosts.d" 2>/dev/null || true)

# ---------- 备份映射文件：每行 "备份文件<TAB>原始路径" ----------
MAPPING="$BACKDIR/mapping.tsv"

rollback() {
    echo "回滚中..." >&2
    if [ -f "$MAPPING" ]; then
        while IFS=$'\t' read -r bk orig; do
            [ -f "$bk" ] && cp -a "$bk" "$orig" && echo "已恢复: $orig" >&2
        done < "$MAPPING"
    fi
    # --sites-only 只改了站点配置，回滚时不能动两个全局配置文件
    if [ "$MODE" != "sites" ]; then
        if [ -f "$BACKDIR/zz-cf-origin-setup.conf.bak" ]; then
            cp -a "$BACKDIR/zz-cf-origin-setup.conf.bak" "$TARGET"
        else
            rm -f "$TARGET"
        fi
        if [ -f "$BACKDIR/00-cf-origin-pre.conf.bak" ]; then
            cp -a "$BACKDIR/00-cf-origin-pre.conf.bak" "$PRE_TARGET"
        else
            rm -f "$PRE_TARGET"
        fi
    fi
    echo "已回滚到安装前状态" >&2
}

# 把 access_log 的格式名统一改成 cs_cf：
#   access_log /path;          -> access_log /path cs_cf;
#   access_log /path main;     -> access_log /path cs_cf;   （顺带纠正其他格式名）
#   access_log /path cs_cf;    -> 不动（幂等）
rewrite_access_log() {
    local f="$1"
    sed -i -E '/^[[:space:]]*access_log[[:space:]]+/ {
        /cs_cf/! s@^([[:space:]]*access_log[[:space:]]+[^;[:space:]]+)([[:space:]]+[A-Za-z0-9_-]+)?[[:space:]]*;@\1 cs_cf;@
    }' "$f"
}

# 统计该文件里还需要处理的 access_log 行数
pending_access_logs() {
    local f="$1"
    awk '/^[[:space:]]*access_log[[:space:]]+/ && $0 !~ /cs_cf/ { n++ } END { print n+0 }' "$f" 2>/dev/null || echo 0
}

if [ "$MODE" = "remove" ]; then
    rm -f "$TARGET" "$PRE_TARGET"
    echo "已移除: $TARGET"
    echo "已移除: $PRE_TARGET"
    if [ -f "$MAPPING" ]; then
        while IFS=$'\t' read -r bk orig; do
            [ -f "$bk" ] && cp -a "$bk" "$orig" && echo "已恢复原 access_log: $orig"
        done < "$MAPPING"
    else
        # 没有映射文件时，就地去掉 cs_cf 格式名
        for f in "${SITE_CONFS[@]}"; do
            sed -i -E 's@^([[:space:]]*access_log[[:space:]]+[^;[:space:]]+)[[:space:]]+cs_cf;@\1;@' "$f"
        done
        echo "已就地去掉 cs_cf 格式名"
    fi
elif [ "$MODE" = "sites" ]; then
    # 新增站点后只补 access_log，不重装配置、不重置 dry_run/live 状态
    mkdir -p "$BACKDIR"

    PRE_BASE="$(basename "$PRE_TARGET")"
    while IFS= read -r f; do
        base="$(basename "$f")"
        [ "$base" = "$PRE_BASE" ] && continue
        if [[ "$base" < "$PRE_BASE" ]] && grep -qE '^[[:space:]]*access_log[[:space:]]+' "$f" 2>/dev/null; then
            echo "错误：$f 在 $PRE_TARGET 之前被加载，会导致 unknown log format \"cs_cf\"。" >&2
            echo "请重命名该站点配置，使 00-cf-origin-pre.conf 排序最前。" >&2
            exit 1
        fi
    done < <(find "$PREFIX/vhosts.d" -maxdepth 1 -type f -name '*.conf')

    CHANGED=0
    : > "$MAPPING"
    for f in "${SITE_CONFS[@]}"; do
        [ -f "$f" ] || continue
        [ "$f" = "$PRE_TARGET" ] && continue
        pending=$(pending_access_logs "$f")
        [ "$pending" -gt 0 ] || continue
        bk="$BACKDIR/site-$(printf '%s' "$f" | md5sum | cut -c1-8).conf"
        cp -a "$f" "$bk"
        printf '%s\t%s\n' "$bk" "$f" >> "$MAPPING"
        rewrite_access_log "$f"
        CHANGED=$((CHANGED+1))
        echo "已为新站点改写 access_log: $f"
    done
    echo "共处理 $CHANGED 个新站点配置（dry_run/live 状态保持不变）"
    if [ "$CHANGED" -eq 0 ]; then
        echo "没有需要处理的站点，无需 reload。"
        exit 0
    fi
else
    [ -f "$SRC" ] || { echo "找不到 $SRC" >&2; exit 1; }
    [ -f "$PRE_SRC" ] || { echo "找不到 $PRE_SRC" >&2; exit 1; }

    # 前置文件必须排在 vhosts.d 下所有含 access_log 的站点配置之前，
    # 否则 nginx -t 会报 unknown log format "cs_cf"。
    # 按 basename 字典序比较，首次安装时前置文件尚不存在也能正确判断。
    PRE_BASE="$(basename "$PRE_TARGET")"
    while IFS= read -r f; do
        base="$(basename "$f")"
        [ "$base" = "$PRE_BASE" ] && continue
        if [[ "$base" < "$PRE_BASE" ]] && grep -qE '^[[:space:]]*access_log[[:space:]]+' "$f" 2>/dev/null; then
            echo "错误：$f 在 $PRE_TARGET 之前被加载，会导致 unknown log format \"cs_cf\"。" >&2
            echo "请重命名该站点配置（或在 CloudStick 面板调整域名文件），使 00-cf-origin-pre.conf 排序最前。" >&2
            exit 1
        fi
    done < <(find "$PREFIX/vhosts.d" -maxdepth 1 -type f -name '*.conf')

    mkdir -p "$BACKDIR" "$(dirname "$TARGET")" "$(dirname "$PRE_TARGET")"
    [ -f "$TARGET" ] && cp -a "$TARGET" "$BACKDIR/zz-cf-origin-setup.conf.bak"
    [ -f "$PRE_TARGET" ] && cp -a "$PRE_TARGET" "$BACKDIR/00-cf-origin-pre.conf.bak"
    cp "$SRC" "$TARGET"
    cp "$PRE_SRC" "$PRE_TARGET"

    if [ "$MODE" = "live" ]; then
        sed -i -E 's/^#?[[:space:]]*limit_req_dry_run[[:space:]]+on;.*/# limit_req_dry_run on;  <- 已正式启用/' "$TARGET"
        echo "模式: 正式拦截（dry_run 已关闭）"
    else
        sed -i -E 's/^#?[[:space:]]*limit_req_dry_run[[:space:]]+on;.*/limit_req_dry_run on;/' "$TARGET"
        echo "模式: 观察期（dry_run on，只记不拦）"
    fi
    echo "已安装: $PRE_TARGET（前置：geo/map/log_format）"
    echo "已安装: $TARGET（限速）"

    # 改写每个站点的 access_log：加上 cs_cf 格式
    # 匹配形如  access_log  /path/file;  的行（末尾无格式名）
    CHANGED=0
    : > "$MAPPING"
    for f in "${SITE_CONFS[@]}"; do
        [ -f "$f" ] || continue
        [ "$f" = "$PRE_TARGET" ] && continue
        bk="$BACKDIR/site-$(printf '%s' "$f" | md5sum | cut -c1-8).conf"
        cp -a "$f" "$bk"
        printf '%s\t%s\n' "$bk" "$f" >> "$MAPPING"
        rewrite_access_log "$f"
        CHANGED=$((CHANGED+1))
        echo "已改写 access_log: $f"
    done
    echo "共改写 $CHANGED 个站点配置"
    [ "$CHANGED" -gt 0 ] || echo "警告：未找到任何 access_log 行，日志第一列可能仍是 CF 节点 IP" >&2
fi

# ---------- nginx -t 校验，失败回滚 ----------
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
    echo "按 --no-reload 要求，未 reload；手动: sudo $NGINX_BIN -s reload -c $NGINX_CONF"
fi

echo ""
echo "备份目录: $BACKDIR"
echo "验证日志第一列是否为真实 IP（不是 172.68.x.x 等 CF 节点）："
echo "  tail -n 5 /home/*/logs/*/nginx-cs/access.log | awk '{print \$1}'"
echo "验证 CrowdSec 是否读到 nginx-cs 日志："
echo "  sudo cscli metrics show acquisition"
