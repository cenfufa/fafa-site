#!/usr/bin/env bash
# 用合成的 nginx 日志验证 WordPress / Web 场景是否被正确加载和匹配。
# 不会写入真实日志、不会产生封禁决策，只用 cscli explain 做离线推演。
# 用法: sudo bash test-scenarios.sh
set -u

TMP="$(mktemp)"
trap 'rm -f "$TMP" "$TMP.out"' EXIT

check() {
  label="$1"
  scenario="$2"
  if grep -q "$scenario" "$TMP.out" 2>/dev/null; then
    echo "  [OK] $label -> $scenario"
  else
    echo "  [MISS] $label -> $scenario"
  fi
}

run_explain() {
  cscli explain --type nginx --file "$TMP" -v > "$TMP.out" 2>&1 || true
}

echo "===== 1. wp-login.php 暴力破解（6 次 POST，200） ====="
: > "$TMP"
for i in 1 2 3 4 5 6; do
  printf '198.51.100.10 - - [28/Nov/2026:19:30:%02d +0800] "POST /wp-login.php HTTP/1.1" 200 2154 "https://www.example.com/wp-login.php" "Mozilla/5.0 (Windows NT 10.0; Win64; x64)"\n' "$i" >> "$TMP"
done
run_explain
check "wp-login 官方场景" "crowdsecurity/http-bf-wordpress_bf"
check "wp-login 补充场景" "cloudstick/wp-login-bf-extended"

echo ""
echo "===== 2. xmlrpc.php 爆破（6 次 POST） ====="
: > "$TMP"
for i in 1 2 3 4 5 6; do
  printf '198.51.100.11 - - [28/Nov/2026:19:31:%02d +0800] "POST /xmlrpc.php HTTP/1.1" 200 512 "-" "Mozilla/5.0"\n' "$i" >> "$TMP"
done
run_explain
check "xmlrpc 补充场景" "cloudstick/wp-xmlrpc-bf"

echo ""
echo "===== 3. WordPress 敏感文件探测（404 x 5） ====="
: > "$TMP"
for p in wp-config.php wp-content/plugins/hello.php wp-content/plugins/akismet/readme.txt .env .git/config; do
  printf '198.51.100.12 - - [28/Nov/2026:19:32:00 +0800] "GET /%s HTTP/1.1" 404 117 "-" "python-requests/2.31"\n' "$p" >> "$TMP"
done
run_explain
check "敏感文件场景" "crowdsecurity/http-sensitive-files"
check "WP 文件扫描场景" "crowdsecurity/http-wordpress-scan"

echo ""
echo "===== 4. 用户枚举 ====="
: > "$TMP"
for i in 1 2 3 4 5 6; do
  printf '198.51.100.13 - - [28/Nov/2026:19:33:%02d +0800] "GET /?author=%d HTTP/1.1" 200 1000 "-" "Mozilla/5.0"\n' "$i" "$i" >> "$TMP"
done
run_explain
check "用户枚举场景" "crowdsecurity/http-wordpress_user-enum"

echo ""
echo "说明: [MISS] 表示该场景未匹配合成日志，优先检查对应集合/场景是否已安装。"
echo "      cscli explain 显示场景命中不等于触发封禁，只证明规则链路可用。"
