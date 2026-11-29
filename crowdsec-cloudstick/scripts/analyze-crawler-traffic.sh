#!/usr/bin/env bash
# 只读分析 CloudStick nginx-cs 访问日志，判断"扫描"到底是攻击还是合法爬虫。
# 用法:
#   sudo bash analyze-crawler-traffic.sh
#   sudo bash analyze-crawler-traffic.sh /path/to/access.log
#   sudo bash analyze-crawler-traffic.sh /path/to/access.log 500
set -u

LOG="${1:-/home/userlbgs18/logs/honorisk/nginx-cs/access.log}"
N="${2:-1000}"

if [ ! -r "$LOG" ]; then
  echo "无法读取日志: $LOG"
  echo "用法: $0 <access.log 路径> [分析行数]"
  exit 1
fi

LINES="$(tail -n "$N" "$LOG")"

echo "===== 分析文件: $LOG (最后 $N 行) ====="
echo

printf '%s\n' "$LINES" | awk -F'"' '
{
  ua = $6
  split($1, a, " "); ip = a[1]
  split($2, r, " "); path = r[2]
  split($3, s, " "); status = s[2]

  total++
  sc[status]++

  if (status == 499) {
    e499++
    ip499[ip]++
    if (path ~ /^\/(product|product-tag|product-category)\//) e499prod++
  }

  if (ip ~ /^2a03:2880:/) meta++
  if (ip ~ /^2a03:2880:f80[0-9a-f]::/) meta_f80e++
  if (path ~ /berqwp_queue/) berq++
  if (ua ~ /meta-externalagent|meta-webindexer|meta-externalads/) meta_ua++
  if (ua ~ /SemrushBot|AhrefsBot|Bytespider|PetalBot/) seo_ua++
  if (ua ~ /python-requests|curl|wget|Go-http-client/) script_ua++

  ua_short = ua
  sub(/\/.*/, "", ua_short)
  if (ua_short == "") ua_short = "(empty)"
  uas[ua_short]++
}
END {
  printf "总请求数: %d\n\n", total

  print "--- 状态码分布 ---"
  for (k in sc) printf "%8d  %s\n", sc[k], k
  print ""

  printf "--- 关键指标 ---\n"
  printf "499 (客户端提前断开)       : %d (%.1f%%)\n", e499, 100*e499/total
  printf "  其中商品/分类页          : %d\n", e499prod
  printf "Meta IPv6 段 2a03:2880::/32: %d (%.1f%%)\n", meta, 100*meta/total
  printf "  其中 f80x:: 段            : %d\n", meta_f80e
  printf "berqwp_queue 预热请求      : %d (%.1f%%)\n", berq, 100*berq/total
  printf "UA 声明为 Meta 爬虫        : %d\n", meta_ua
  printf "UA 声明为 SEO 爬虫         : %d\n", seo_ua
  printf "UA 声明为脚本工具          : %d\n", script_ua
  print ""

  print "--- UA 分布 (Top 10) ---"
  for (k in uas) printf "%8d  %s\n", uas[k], k
  print ""

  print "--- 499 Top IP (count<TAB>IP) ---"
  for (ip in ip499) printf "%d\t%s\n", ip499[ip], ip
}
' > /tmp/cs-crawler-analysis.txt

sed -n '1,/^--- 499 Top IP/p' /tmp/cs-crawler-analysis.txt | sed '$d'
echo "--- 499 Top 15 IP ---"
sed -n '/^--- 499 Top IP/,$p' /tmp/cs-crawler-analysis.txt | tail -n +2 | sort -k1,1nr | head -15

rm -f /tmp/cs-crawler-analysis.txt

echo ""
echo "--- 参考判断 ---"
echo "499 高 + Meta IPv6 段高 + 商品页集中 = Meta AI 爬虫高频抓取，不是入侵"
echo "499 高 + 脚本 UA 高 + 路径分散      = 真扫描，交给 CrowdSec / CSF"
echo "berqwp_queue 占比高                 = 自家缓存预热在重复入队，先调 BerqWP"
