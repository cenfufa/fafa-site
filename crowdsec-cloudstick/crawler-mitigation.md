# 高频爬虫治理方案（基于 21:17–21:18 访问日志样本）

## 1. 先看懂这份日志：三个被误读的信号

| 日志现象 | 真实含义 | 该不该封 |
|---|---|---|
| 大量 `499`，响应体 `0b` | Nginx 专用状态码：**客户端在服务器返回响应前主动断开连接**。不是服务端错误，也不代表攻击成功 | ❌ 不要把 499 写进封禁规则 |
| `2a03:2880:f80e:4b::`、`::43`、`::53`、`::1a`… | 全部属于 **Meta/Facebook 官方地址段 `2a03:2880::/32`（AS32934）**，且第 4 段（4b/43/53…）各不相同，说明是同一个爬虫在 /48 内轮换**上千个 IPv6 地址** | ❌ 不能封段：会连带干掉 Facebook / Instagram 链接预览、Meta AI 引用；且 IP 封禁对轮换地址无效 |
| `?berqwp_queue=xxxx` 且响应 100KB+ | **你自己站点的 BerqWP 插件**在做页面预加载。同一个 token 在 21:17:34、51、57 和 21:18:15 反复出现，说明预热队列在重复执行 | ❌ 这是自产流量，不是攻击；该调插件而不是封 IP |

另外几个判断：

- `403`、`301` 穿插其中，说明现有 CSF / CrowdSec 已经在拦截部分请求，链路是活的。
- `119.8.115.98` 在 21:17:18–24 集中拉取一整套 CSS/JS/图片，是**真实访客**在加载页面，正常。
- `2a03:2880:f355:1a8:face:b00c:0:619a`（注意 `face:b00c`）是 Facebook CDN，200 返回图片，正常。

> **结论**：这不是"被扫描入侵"，而是 **Meta 的 AI 训练/索引爬虫 + 自家 BerqWP 预热**叠加，再加上部分请求因响应慢或爬虫主动放弃而记录为 499。真正要治理的是**负载和日志噪音**，不是安全封禁。

---

## 2. 为什么常规做法在这里失效

| 做法 | 为什么无效 |
|---|---|
| CrowdSec 按 IP 封禁 | 爬虫每个 IPv6 只发 1–3 个请求就换地址，单 IP 场景计数器永远到不了阈值 |
| 封 `2a03:2880:f80e::/48` | 范围极大（2^80 个地址），且会误伤 Facebook 分享预览；Meta 还有 `f814::`、`13ff::`、`21ff::` 等多段，封不完 |
| 把 499 当攻击特征写场景 | 499 是客户端行为，浏览器取消加载、CDN 超时都会产生，误报率极高 |
| 只靠 robots.txt（若 UA 是 `meta-webindexer`） | `meta-externalagent` 遵守 robots.txt，但 `Meta-ExternalFetcher` 和 `FacebookExternalHit` 在用户触发时可绕过 |

---

## 3. 推荐方案：按你的目标选一条主路

### 目标 A：不想让 Meta 抓（最干净，零误伤风险）

在网站根目录 `robots.txt` 加入：

```txt
# Meta AI 训练爬虫（遵守 robots.txt，最多 24 小时生效）
User-agent: meta-externalagent
Disallow: /

# 如果确认 499 主要来自 meta-webindexer，也一并挡掉
User-agent: meta-webindexer
Disallow: /
```

**不要**用 `User-agent: *` 全挡——那会连 `FacebookExternalHit` 一起挡掉，导致分享到 Facebook 的链接没有标题和缩略图。

验证：`curl -s https://你的域名/robots.txt`，并观察 24–48 小时后 Meta 请求量是否下降。

代价：内容不再进入 Meta AI 的训练与引用。对以外贸询盘为主的站点，通常可以接受；如果你依赖 Meta 广告/AI 曝光，选目标 B。

### 目标 B：允许抓取，但限制速率（推荐给要保留曝光的站点）

在 Nginx **http 块**加入（CloudStick 面板若有「自定义 Nginx 配置」入口，在那里加；改完先 `nginx -t`）：

```nginx
# 非爬虫 key 为空，不参与限速；Meta 爬虫共用一个桶
map $http_user_agent $meta_crawler_bucket {
    default                                  "";
    "~*meta-(externalagent|webindexer|externalads)"  "meta";
}

limit_req_zone $meta_crawler_bucket zone=meta_crawl:1m rate=5r/s;
```

在对应 **server 块**（或只针对商品/分类页的 location）加入：

```nginx
limit_req zone=meta_crawl burst=10 nodelay;
limit_req_status 429;
```

要点：

- key 用 UA 而不是 IP，因为对端在 /48 内轮换地址，按 IP 限速等于没限。
- `rate=5r/s` 是起点，按你的站点规模调整（几百个商品页可到 10r/s）。先用 `limit_req_dry_run on;` 观察日志，再正式启用。
- 超限返回 429，比默认 503 语义更准确；部分爬虫会据此降速。
- 若面板不支持改 http 块，退而求其次：在 Cloudflare 侧建 WAF 规则（若已接入），按 UA 做速率限制。

### 目标 C：保留爬虫，只防 CrowdSec 误封

如果你决定放行 Meta，就在 `configs/whitelist-cloudstick.yaml` 里补充（**注意这是放行，不是封禁**）：

```yaml
  cidr:
    - "2a03:2880::/32"   # Meta/Facebook 官方段，避免 http-crawl-non_statics 误封
```

然后：

```bash
sudo cp /root/crowdsec-cloudstick/configs/whitelist-cloudstick.yaml /etc/crowdsec/parsers/s02-enrich/cloudstick-trusted.yaml
sudo systemctl restart crowdsec
```

> 只有在日志分析脚本确认这些 499 的 UA 确实是 Meta 爬虫时才这样做。UA 可以伪造，白名单会放行该段所有流量。

---

## 4. 别忽略自产负载：BerqWP 调优

样本里 `?berqwp_queue=` 请求占比很高，且同一 token 重复出现。建议：

1. 进 BerqWP 设置，检查 **Preload / Cache Preloading** 队列，把并发数和预加载页面数量调低；
2. 清空一次预热队列，观察是否还重复生成相同 token；
3. 确认预热请求没有把未缓存的 100KB+ 页面反复拉一遍——这类请求既吃 PHP 又占带宽。

如果 499 在预热期间集中出现，优先解决这一项，可能比动爬虫规则效果更明显。

---

## 5. 排查响应慢（499 的根因之一）

499 也可能是"服务器太慢，客户端等不及断开"。确认一下：

```bash
# Nginx 日志里加 $request_time / $upstream_response_time 后观察慢请求
# 或在 CloudStick 面板看 PHP-FPM 慢日志
sudo tail -n 100 /var/log/php*-fpm.log 2>/dev/null | grep -i slow

# 看当前连接与负载
top -b -n 1 | head -20
```

如果 `$upstream_response_time` 普遍 > 3–5 秒，说明 WooCommerce 页面生成太慢，爬虫超时断开 → 499。此时应优化缓存命中率（让 BerqWP 真正命中缓存），而不是继续加封禁规则。

---

## 6. 先跑这个只读分析（5 秒）

```bash
sudo bash /root/crowdsec-cloudstick/scripts/analyze-crawler-traffic.sh
# 指定其他站点 / 行数
sudo bash /root/crowdsec-cloudstick/scripts/analyze-crawler-traffic.sh \
  /home/cloudstick/logs/app-phpmyadmin/nginx-cs/access.log 2000
```

它会输出：状态码分布、499 占比、Meta IPv6 段占比、berqwp_queue 占比、UA 分布、499 Top IP。

**判断规则**：

- `UA 声明为 Meta 爬虫` 数量高 → 走目标 A 或 B；
- `berqwp_queue` 占比高 → 先做第 4 节；
- `脚本工具 UA`（python-requests/curl/wget）高且路径分散 → 这才是真扫描，交给现有 CrowdSec + CSF，无需新增规则；
- 三者都不高但 499 仍多 → 重点查第 5 节性能。

---

## 7. 一句话总结

> 这批 499 主要是 Meta 官方爬虫在 /48 内轮换 IPv6 地址抓取商品页，加上 BerqWP 自产预热；它不是入侵，按 IP 封禁无效也不该封。按你的业务目标选 robots.txt 拒绝（目标 A）、Nginx 按 UA 限速（目标 B）或 CrowdSec 白名单放行（目标 C），同时检查 BerqWP 队列和后端响应时间。
