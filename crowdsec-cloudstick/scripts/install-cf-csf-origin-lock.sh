#!/usr/bin/env bash
# 用 CloudStick 自带的 CSF，把源站 80/443 只开放给 Cloudflare 官方 IP 段。
# 用法：
#   sudo bash install-cf-csf-origin-lock.sh                    # 只读检查（默认，不改任何东西）
#   sudo bash install-cf-csf-origin-lock.sh --apply            # 应用：备份后修改 csf.conf/csf.allow 并重启 CSF
#   sudo bash install-cf-csf-origin-lock.sh --update           # 仅刷新 CF IP 段（官方列表变动后执行）
#   sudo bash install-cf-csf-origin-lock.sh --remove           # 卸载：移除规则块，恢复 TCP_IN/TCP6_IN 的 80/443
#   sudo bash install-cf-csf-origin-lock.sh --set-testing-off --apply  # TESTING=1 时同时关闭测试模式
#   sudo bash install-cf-csf-origin-lock.sh --apply --no-reload        # 只写文件，稍后手动 csf -r
set -euo pipefail

CSF_BIN="${CSF_BIN:-csf}"
CSF_CONF="${CSF_CONF:-/etc/csf/csf.conf}"
CSF_ALLOW="${CSF_ALLOW:-/etc/csf/csf.allow}"
BACKROOT="${BACKROOT:-/root/crowdsec-cloudstick/backups}"
MARK_BEGIN="# BEGIN crowdsec-cloudstick CF origin lock (managed)"
MARK_END="# END crowdsec-cloudstick CF origin lock (managed)"
CF_V4_URL="https://www.cloudflare.com/ips-v4/"
CF_V6_URL="https://www.cloudflare.com/ips-v6/"

# 官方地址拉取失败时的兜底（2026-11-28 核对：15 个 IPv4 + 7 个 IPv6）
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

MODE="check"
SET_TESTING_OFF=0
NO_RELOAD=0

log()  { echo "[*] $*"; }
warn() { echo "[!] $*" >&2; }
die()  { echo "[x] $*" >&2; exit 1; }
usage() { sed -n '2,9p' "$0"; }

for arg in "$@"; do
    case "$arg" in
        --check) MODE="check" ;;
        --apply) MODE="apply" ;;
        --update) MODE="update" ;;
        --remove) MODE="remove" ;;
        --set-testing-off) SET_TESTING_OFF=1 ;;
        --no-reload) NO_RELOAD=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "请用 sudo 或 root 运行"
command -v "$CSF_BIN" >/dev/null 2>&1 || die "找不到 csf 命令，确认 CSF 已安装"
[ -f "$CSF_CONF" ] || die "找不到 $CSF_CONF"
[ -f "$CSF_ALLOW" ] || die "找不到 $CSF_ALLOW"

WORK="$(mktemp -d /tmp/cf-csf-lock.XXXXXX)"
trap 'rm -rf -- "$WORK"' EXIT

# ---------- 获取并校验 Cloudflare 官方 IP 段 ----------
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
            log "$label: 从官方地址获取 $(wc -l < "$out" | tr -d ' ') 个网段"
            return 0
        fi
    fi
    rm -f "$tmp"
    printf '%s\n' "$fallback" | awk 'NF{print $1}' > "$out"
    validate_list "$out" "$min" >/dev/null || die "$label: 内置列表校验失败"
    warn "$label: 官方地址获取失败，改用内置列表（2026-11-28 核对）"
}

fetch_list "$CF_V4_URL" "$FALLBACK_V4" "$WORK/v4" 10 "Cloudflare IPv4"
fetch_list "$CF_V6_URL" "$FALLBACK_V6" "$WORK/v6" 5  "Cloudflare IPv6"

# 读取 csf.conf 里的某个键值（供 IPV6 判断和 show_check 使用）
get_conf_value() {
    local key="$1" line
    line=$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$CSF_CONF" 2>/dev/null | head -n 1 || true)
    [ -n "$line" ] || return 1
    printf '%s\n' "$line" | sed -E 's/^[^=]*=[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/' | tr -d '"'
}

IPV6_ENABLED="$(get_conf_value IPV6 2>/dev/null || echo 1)"

build_block() {
    {
        echo "$MARK_BEGIN"
        echo "# 由 install-cf-csf-origin-lock.sh 生成，来源："
        echo "#   https://www.cloudflare.com/ips-v4/ 与 https://www.cloudflare.com/ips-v6/"
        echo "#   生成时间：$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "# 只影响 80/443；SSH、邮件等其他端口仍由 TCP_IN / TCP6_IN 控制。"
        while IFS= read -r cidr; do
            if [ -n "$cidr" ]; then
                printf 'tcp|in|d=80|s=%s\n' "$cidr"
                printf 'tcp|in|d=443|s=%s\n' "$cidr"
            fi
        done < "$WORK/v4"
        if [ "$IPV6_ENABLED" = "1" ]; then
            while IFS= read -r cidr; do
                if [ -n "$cidr" ]; then
                    printf 'tcp|in|d=80|s=%s\n' "$cidr"
                    printf 'tcp|in|d=443|s=%s\n' "$cidr"
                fi
            done < "$WORK/v6"
        else
            echo "# csf.conf 中 IPV6=\"$IPV6_ENABLED\"，已跳过 IPv6 规则"
        fi
        echo "$MARK_END"
    } > "$WORK/block"
}
build_block

# ---------- csf.conf / csf.allow 操作 ----------
set_conf_value() {
    local key="$1" value="$2" file="$3" tmp="${3}.tmp.$$"
    if ! grep -Eq "^[[:space:]]*${key}[[:space:]]*=" "$file"; then
        warn "配置中没有 $key，跳过"
        return 0
    fi
    awk -v key="$key" -v val="$value" '
        BEGIN { done = 0 }
        $0 ~ "^[[:space:]]*" key "[[:space:]]*=" && done == 0 {
            print key " = \"" val "\""; done = 1; next
        }
        { print }
    ' "$file" > "$tmp"
    chmod --reference="$file" "$tmp" 2>/dev/null || true
    mv "$tmp" "$file"
}

remove_web_ports() {
    printf '%s\n' "$1" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
        | grep -vE '^(80|443)$' | grep -v '^$' | paste -sd, - || true
}

add_web_ports() {
    local out="$1" p
    for p in 80 443; do
        if ! printf '%s\n' "$out" | tr ',' '\n' | grep -qx "$p"; then
            out="${out:+${out},}${p}"
        fi
    done
    printf '%s' "$out"
}

strip_managed_block() {
    awk '
        index($0, "# BEGIN crowdsec-cloudstick CF origin lock") { inside = 1; next }
        index($0, "# END crowdsec-cloudstick CF origin lock")   { inside = 0; next }
        !inside { print }
    ' "$CSF_ALLOW"
}

backup_files() {
    local ts bk
    ts=$(date +%Y%m%d%H%M%S)
    bk="$BACKROOT/csf-origin-$ts"
    mkdir -p "$bk"
    cp -a "$CSF_CONF"  "$bk/csf.conf"
    cp -a "$CSF_ALLOW" "$bk/csf.allow"
    {
        printf 'TCP_IN=%s\n'  "$(get_conf_value TCP_IN  2>/dev/null || true)"
        printf 'TCP6_IN=%s\n' "$(get_conf_value TCP6_IN 2>/dev/null || true)"
        printf 'TESTING=%s\n' "$(get_conf_value TESTING 2>/dev/null || true)"
    } > "$bk/ports.orig"
    echo "$bk"
}

latest_backup() {
    local d
    d=$(ls -1d "$BACKROOT"/csf-origin-* 2>/dev/null | sort | tail -n 1 || true)
    if [ -n "$d" ] && [ -f "$d/ports.orig" ]; then echo "$d"; fi
}

reload_csf() {
    if [ "$NO_RELOAD" -eq 1 ]; then
        log "按 --no-reload 要求未重启 CSF；请手动执行: sudo csf -r"
        return 0
    fi
    "$CSF_BIN" -r
    log "CSF 已重启，规则生效"
}

check_testing() {
    local testing
    testing=$(get_conf_value TESTING 2>/dev/null || true)
    if [ "$testing" = "1" ] && [ "$SET_TESTING_OFF" -ne 1 ]; then
        die "CSF TESTING=\"1\"：规则会在 5 分钟后被自动清空。请先在面板关闭测试模式，或加 --set-testing-off 让脚本改为 0（会先备份）。"
    fi
}

apply_lock() {
    local bk key cur new
    check_testing
    bk=$(backup_files)
    log "已备份 csf.conf / csf.allow 到 $bk"

    for key in TCP_IN TCP6_IN; do
        if cur=$(get_conf_value "$key"); then
            new=$(remove_web_ports "$cur")
            if [ "$new" != "$cur" ]; then
                set_conf_value "$key" "$new" "$CSF_CONF"
                log "$key: 已移除全局 80/443，保留其他端口 -> $new"
            else
                log "$key: 未包含全局 80/443，无需改动"
            fi
        fi
    done
    if [ "$SET_TESTING_OFF" -eq 1 ]; then
        set_conf_value TESTING 0 "$CSF_CONF"
        log "TESTING 已设为 0"
    fi

    strip_managed_block > "$WORK/allow.new"
    printf '\n' >> "$WORK/allow.new"
    cat "$WORK/block" >> "$WORK/allow.new"
    cat "$WORK/allow.new" > "$CSF_ALLOW"
    log "已在 $CSF_ALLOW 写入托管规则块（$(grep -c '^tcp|in|' "$WORK/block") 条）"

    if ! reload_csf; then
        warn "csf -r 失败，正在回滚到 $bk"
        cp -a "$bk/csf.conf"  "$CSF_CONF"
        cp -a "$bk/csf.allow" "$CSF_ALLOW"
        "$CSF_BIN" -r >/dev/null 2>&1 || true
        die "已回滚。请执行 csf -v 查看报错"
    fi
    echo ""
    echo "备份目录: $bk"
    echo "验证规则："
    echo "  sudo csf -g 443 | head -20"
    echo "  grep -A5 'BEGIN crowdsec-cloudstick CF origin lock' $CSF_ALLOW | head -6"
    echo "从非 Cloudflare 网络直连源站应被拒绝/超时（不是 200）："
    echo "  curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/"
    echo "  curl -kI --connect-timeout 5 --resolve 你的域名:443:源站IP https://你的域名/"
}

update_lock() {
    local bk
    check_testing
    bk=$(backup_files)
    strip_managed_block > "$WORK/allow.new"
    printf '\n' >> "$WORK/allow.new"
    cat "$WORK/block" >> "$WORK/allow.new"
    cat "$WORK/allow.new" > "$CSF_ALLOW"
    log "已刷新 CF IP 段规则（$(grep -c '^tcp|in|' "$WORK/block") 条），备份: $bk"
    reload_csf || die "csf -r 失败，请从 $bk 手动恢复"
}

remove_lock() {
    local bk key cur val
    bk=$(latest_backup || true)
    strip_managed_block > "$WORK/allow.new"
    cat "$WORK/allow.new" > "$CSF_ALLOW"
    log "已从 $CSF_ALLOW 移除托管规则块"

    if [ -n "$bk" ]; then
        while IFS='=' read -r key val; do
            case "$key" in
                TCP_IN|TCP6_IN) [ -n "$val" ] && set_conf_value "$key" "$val" "$CSF_CONF" ;;
            esac
        done < "$bk/ports.orig"
        log "已按备份恢复 80/443 到 TCP_IN/TCP6_IN（备份: $bk）"
    else
        for key in TCP_IN TCP6_IN; do
            if cur=$(get_conf_value "$key"); then
                set_conf_value "$key" "$(add_web_ports "$cur")" "$CSF_CONF"
            fi
        done
        warn "未找到备份记录，已尽力为 TCP_IN/TCP6_IN 补回 80/443，请人工核对"
    fi
    reload_csf || die "csf -r 失败，请人工检查 csf.conf / csf.allow"
}

show_check() {
    local v4n v6n blockn total
    v4n=$(wc -l < "$WORK/v4" | tr -d ' ')
    v6n=$(wc -l < "$WORK/v6" | tr -d ' ')
    blockn=$(grep -c 'BEGIN crowdsec-cloudstick CF origin lock' "$CSF_ALLOW" 2>/dev/null || true)
    if [ "$IPV6_ENABLED" = "1" ]; then total=$(( (v4n + v6n) * 2 )); else total=$(( v4n * 2 )); fi
    echo "=== CSF 源站锁定检查（只读） ==="
    echo "CSF 版本   : $("$CSF_BIN" -v 2>/dev/null | head -n 1)"
    echo "TESTING    : $(get_conf_value TESTING 2>/dev/null || echo '(未找到)')"
    echo "IPV6       : $IPV6_ENABLED"
    echo "TCP_IN     : $(get_conf_value TCP_IN 2>/dev/null || echo '(未找到)')"
    echo "TCP6_IN    : $(get_conf_value TCP6_IN 2>/dev/null || echo '(未找到)')"
    echo "CF 官方网段: IPv4 $v4n 条，IPv6 $v6n 条"
    echo "将生成规则 : $total 条（每个网段分别放行 80 与 443；IPV6=0 时跳过 IPv6）"
    echo "现有托管块 : $blockn 个"
    echo ""
    echo "执行 --apply 后将发生："
    echo "  1) 从 TCP_IN / TCP6_IN 删除全局 80、443（SSH / 邮件等端口保持不变）"
    echo "  2) 在 $CSF_ALLOW 写入托管规则块：只有 CF 官方段能连源站 80/443"
    echo "  3) 执行 csf -r（除非带 --no-reload）"
    echo ""
    echo "确认无误后执行: sudo bash $0 --apply"
}

case "$MODE" in
    check)  show_check ;;
    apply)  apply_lock ;;
    update) update_lock ;;
    remove) remove_lock ;;
esac
