#!/usr/bin/env bash
# 自动检查 Cloudflare 官方 IP 段是否与本机 CSF / Nginx 配置一致。
# 用法：
#   sudo bash check-cloudflare-ip-ranges.sh                 # 检查（默认只读，拉取官方最新列表）
#   sudo bash check-cloudflare-ip-ranges.sh --quiet         # 静默模式，适合 cron；有变化才输出
#   sudo bash check-cloudflare-ip-ranges.sh --offline       # 不联网，用上次保存的快照作基准
#   sudo bash check-cloudflare-ip-ranges.sh --fix-csf       # 发现变化时自动更新 CSF 托管规则
#   sudo bash check-cloudflare-ip-ranges.sh --fix-nginx     # 自动更新 nginx geo 配置（改写后 nginx -t，失败回滚）
#   sudo bash check-cloudflare-ip-ranges.sh --fix           # 同时修复 CSF 与 Nginx
# 退出码：0=一致  1=发现变化/修复失败  2=无法获取或解析 IP 段
set -euo pipefail

CSF_ALLOW="${CSF_ALLOW:-/etc/csf/csf.allow}"
CSF_LOCK_SCRIPT="${CSF_LOCK_SCRIPT:-/root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh}"
# geo / log_format 在前置文件（vhosts.d 先于 extra.d 加载），检查/修复以它为准
NGINX_CF_CONF="${NGINX_CF_CONF:-/etc/nginx-cs/vhosts.d/00-cf-origin-pre.conf}"
NGINX_SRC_CONF="${NGINX_SRC_CONF:-/root/crowdsec-cloudstick/configs/nginx-cf-origin-pre.conf}"
NGINX_MAIN_CONF="${NGINX_MAIN_CONF:-/etc/nginx-cs/nginx.conf}"
STATE_DIR="${STATE_DIR:-/root/crowdsec-cloudstick/state/cloudflare-ips}"
CF_V4_URL="https://www.cloudflare.com/ips-v4/"
CF_V6_URL="https://www.cloudflare.com/ips-v6/"

FALLBACK_V4="173.245.48.0/20
103.21.244.0/22
103.22.200.0/22
103.31.4.0/22
141.101.64.0/18
108.162.192.0/18
190.93.240.0/20
188.114.96.0/20
197.234.240.0/22
198.41.128.0/17
162.158.0.0/15
104.16.0.0/13
104.24.0.0/14
172.64.0.0/13
131.0.72.0/22"
FALLBACK_V6="2400:cb00::/32
2606:4700::/32
2803:f800::/32
2405:b500::/32
2405:8100::/32
2a06:98c0::/29
2c0f:f248::/32"

QUIET=0
OFFLINE=0
FIX_CSF=0
FIX_NGINX=0

log()  { if [ "$QUIET" -eq 0 ]; then echo "$*"; fi; }
warn() { echo "[!] $*" >&2; }
info() { if [ "$QUIET" -eq 0 ]; then echo "[*] $*"; fi; }
die()  { echo "[x] $*" >&2; exit 2; }
usage() { sed -n '2,9p' "$0"; }

for arg in "$@"; do
    case "$arg" in
        --check) : ;;  # 默认模式，兼容习惯写法
        --quiet) QUIET=1 ;;
        --offline) OFFLINE=1 ;;
        --fix-csf) FIX_CSF=1 ;;
        --fix-nginx) FIX_NGINX=1 ;;
        --fix) FIX_CSF=1; FIX_NGINX=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

WORK="$(mktemp -d /tmp/cf-ip-check.XXXXXX)"
trap 'rm -rf -- "$WORK"' EXIT

# ---------- 获取官方列表 ----------
validate_list() {
    local file="$1" min="$2" n bad
    n=$(grep -cve '^[[:space:]]*$' "$file" 2>/dev/null || true)
    [ "${n:-0}" -ge "$min" ] || return 1
    bad=$(grep -Ev '^[[:space:]]*([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}[[:space:]]*$|^[[:space:]]*[0-9a-fA-F:]+/[0-9]{1,3}[[:space:]]*$' "$file" 2>/dev/null || true)
    [ -z "$bad" ] || return 1
    echo "$n"
}

fetch_list() {
    local url="$1" fallback="$2" out="$3" min="$4" label="$5" tmp="${3}.raw"
    : > "$tmp"
    if command -v curl >/dev/null 2>&1; then
        if curl -fsSL --max-time 20 "$url" 2>/dev/null \
             | tr -d '\r' | sed 's/#.*//' | awk 'NF{print $1}' > "$tmp" \
             && validate_list "$tmp" "$min" >/dev/null; then
            mv "$tmp" "$out"
            return 0
        fi
    fi
    rm -f "$tmp"
    printf '%s\n' "$fallback" | awk 'NF{print $1}' > "$out"
    validate_list "$out" "$min" >/dev/null || die "$label: 内置列表校验失败"
    warn "$label: 官方地址获取失败，使用内置列表（可能不是最新）"
}

if [ "$OFFLINE" -eq 1 ]; then
    [ -s "$STATE_DIR/v4" ] && [ -s "$STATE_DIR/v6" ] || die "--offline 需要本地快照：$STATE_DIR/v4 与 v6"
    cp "$STATE_DIR/v4" "$WORK/v4"
    cp "$STATE_DIR/v6" "$WORK/v6"
    info "使用本地快照作为基准（离线模式）"
else
    fetch_list "$CF_V4_URL" "$FALLBACK_V4" "$WORK/v4" 10 "Cloudflare IPv4"
    fetch_list "$CF_V6_URL" "$FALLBACK_V6" "$WORK/v6" 5  "Cloudflare IPv6"
fi
cat "$WORK/v4" "$WORK/v6" | sort -u > "$WORK/all.sorted"

# ---------- 本地快照：用于发现「官方列表本身发生变化」 ----------
SNAPSHOT_CHANGED=0
if [ -s "$STATE_DIR/v4" ] && [ -s "$STATE_DIR/v6" ]; then
    cat "$STATE_DIR/v4" "$STATE_DIR/v6" | sort -u > "$WORK/prev.sorted"
    if ! cmp -s "$WORK/prev.sorted" "$WORK/all.sorted"; then
        SNAPSHOT_CHANGED=1
    fi
else
    mkdir -p "$STATE_DIR"
    cp "$WORK/v4" "$STATE_DIR/v4"
    cp "$WORK/v6" "$STATE_DIR/v6"
    info "首次保存官方 IP 段快照到 $STATE_DIR"
fi

# ---------- 从配置中抽取已部署的 CF 段 ----------
extract_csf_cidrs() {
    [ -f "$CSF_ALLOW" ] || return 0
    awk '
        index($0, "# BEGIN crowdsec-cloudstick CF origin lock") { inside = 1; next }
        index($0, "# END crowdsec-cloudstick CF origin lock")   { inside = 0; next }
        inside && /^tcp\|in\|d=(80|443)\|s=/ {
            split($0, a, "[|]"); sub(/^s=/, "", a[4]); print a[4]
        }
    ' "$CSF_ALLOW" | sort -u
}

extract_nginx_cidrs() {
    local file="$1"
    [ -f "$file" ] || return 0
    awk '
        /^geo[[:space:]]+.*[$]cs_from_cf[[:space:]]*[{]/ { inside = 1; next }
        inside && /^}/ { inside = 0; next }
        inside {
            line = $0; sub(/#.*/, "", line)
            gsub(/^[ \t]+|[ \t]+$/, "", line)
            split(line, a, /[ \t]+/)
            if (a[1] ~ /\// && a[1] ~ /^[0-9a-fA-F:.\/]+$/) print a[1]
        }
    ' "$file" | sort -u
}

# ---------- 对比并报告 ----------
DRIFT=0
compare_target() {
    local name="$1" deployed_file="$2" tmp_deployed="$WORK/deployed.$3"
    if [ ! -f "$deployed_file" ]; then
        info "SKIP  $name：未找到 $deployed_file（未安装则跳过）"
        return 0
    fi
    if [ ! -s "$tmp_deployed" ]; then
        warn "$name：文件存在，但没有找到受管的 CF IP 段（可能未执行过安装脚本）"
        DRIFT=1
        return 0
    fi
    comm -23 "$WORK/all.sorted" "$tmp_deployed" > "$WORK/missing"
    comm -13 "$WORK/all.sorted" "$tmp_deployed" > "$WORK/extra"
    if [ ! -s "$WORK/missing" ] && [ ! -s "$WORK/extra" ]; then
        info "OK    $name：$(wc -l < "$tmp_deployed" | tr -d ' ') 段，与官方一致"
        return 0
    fi
    DRIFT=1
    warn "$name：与官方列表不一致"
    if [ -s "$WORK/missing" ]; then
        echo "        配置中缺少（应补上）：" >&2
        sed 's/^/          + /' "$WORK/missing" >&2
    fi
    if [ -s "$WORK/extra" ]; then
        echo "        配置中多余（应删除）：" >&2
        sed 's/^/          - /' "$WORK/extra" >&2
    fi
}

log "=== Cloudflare IP 段检查 $(date -u +%Y-%m-%dT%H:%M:%SZ) ==="
log "官方列表：IPv4 $(wc -l < "$WORK/v4" | tr -d ' ') 段，IPv6 $(wc -l < "$WORK/v6" | tr -d ' ') 段"
if [ "$SNAPSHOT_CHANGED" -eq 1 ]; then
    warn "官方列表自上次快照以来发生变化"
else
    info "官方列表与本地快照一致"
fi

extract_csf_cidrs > "$WORK/deployed.csf"
extract_nginx_cidrs "$NGINX_CF_CONF" > "$WORK/deployed.nginx"
compare_target "CSF 托管规则" "$CSF_ALLOW" csf
compare_target "Nginx geo 配置" "$NGINX_CF_CONF" nginx

# ---------- 自动修复 ----------
if [ "$DRIFT" -eq 0 ]; then
    log "结论：全部一致，无需操作。"
    exit 0
fi

if [ "$FIX_CSF" -eq 0 ] && [ "$FIX_NGINX" -eq 0 ]; then
    echo "结论：发现变化。请运行：sudo bash $0 --fix" >&2
    exit 1
fi

# 刷新快照（修复后以新列表为基准）
mkdir -p "$STATE_DIR"
cp "$WORK/v4" "$STATE_DIR/v4"
cp "$WORK/v6" "$STATE_DIR/v6"

if [ "$FIX_CSF" -eq 1 ]; then
    if [ -x "$CSF_LOCK_SCRIPT" ]; then
        info "更新 CSF 托管规则..."
        bash "$CSF_LOCK_SCRIPT" --update
    else
        warn "找不到可执行的 $CSF_LOCK_SCRIPT，跳过 CSF 自动修复"
        DRIFT=1
    fi
fi

# ---------- Nginx geo 自动改写 ----------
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
    [ -n "$p" ] && [ -x "$p" ] && { echo "$p"; return 0; }
    for p in /usr/local/nginx-cs/sbin/nginx /usr/sbin/nginx /usr/local/nginx/sbin/nginx \
             /CloudStick/Packages/nginx-cs/sbin/nginx; do
        [ -x "$p" ] && { echo "$p"; return 0; }
    done
    return 1
}

rewrite_nginx_geo() {
    local file="$1" bk="$1.bak.$(date +%Y%m%d%H%M%S)" tmp="$1.rewrite.$$"
    [ -f "$file" ] || { warn "找不到 $file，跳过 nginx geo 更新"; return 1; }
    cp -a "$file" "$bk"
    awk -v v4file="$WORK/v4" -v v6file="$WORK/v6" -v today="$(date +%Y-%m-%d)" '
        BEGIN {
            while ((getline l < v4file) > 0) v4[++n4] = l
            while ((getline l < v6file) > 0) v6[++n6] = l
        }
        /^geo[[:space:]]+.*[$]cs_from_cf[[:space:]]*[{]/ {
            print
            print "    default                 0;"
            print ""
            print "    # Cloudflare 官方 IPv4（自动更新：" today "）"
            for (i = 1; i <= n4; i++) printf "    %-24s 1;\n", v4[i]
            print ""
            print "    # Cloudflare 官方 IPv6（自动更新：" today "）"
            for (i = 1; i <= n6; i++) printf "    %-24s 1;\n", v6[i]
            inside = 1
            next
        }
        inside && /^}/ { print; inside = 0; next }
        inside { next }
        { print }
    ' "$file" > "$tmp"
    if ! grep -q 'cs_from_cf' "$tmp"; then
        warn "$file 中没有找到 cs_from_cf geo 块，未改写"
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$file"
    info "已改写 $file（备份：$bk）"
}

if [ "$FIX_NGINX" -eq 1 ]; then
    NGINX_BIN="$(find_nginx_bin || true)"
    if [ -z "$NGINX_BIN" ]; then
        warn "找不到 nginx 可执行文件，跳过 nginx geo 自动修复"
        DRIFT=1
    else
        # 先改源配置，保证下次重新部署也用最新列表
        rewrite_nginx_geo "$NGINX_SRC_CONF" || true
        rewrite_nginx_geo "$NGINX_CF_CONF" || true
        if ! "$NGINX_BIN" -t -c "$NGINX_MAIN_CONF"; then
            warn "nginx -t 失败，回滚 nginx 配置"
            for bk in "$NGINX_CF_CONF.bak."* "$NGINX_SRC_CONF.bak."*; do
                [ -f "$bk" ] || continue
                orig="${bk%.bak.*}"
                cp -a "$bk" "$orig"
            done
            DRIFT=1
        else
            RELOADED=0
            for svc in nginx-cs nginx nginxcs cs-nginx; do
                if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$svc" 2>/dev/null; then
                    systemctl reload "$svc" && { info "已 reload $svc"; RELOADED=1; break; }
                fi
            done
            if [ "$RELOADED" -eq 0 ]; then
                "$NGINX_BIN" -s reload -c "$NGINX_MAIN_CONF" && info "已用 nginx -s reload"
            fi
        fi
    fi
fi

if [ "$DRIFT" -eq 1 ]; then
    echo "结论：仍有未解决的变化，请检查上面的警告。" >&2
    exit 1
fi
log "结论：已同步到最新官方 IP 段。"
exit 0
