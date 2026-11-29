# SEO/GEO 友好的爬虫限速方案

## 0.0 实测配置勘误（依据你上传的 /etc/nginx-cs 真实配置）

拿到真实配置后，有四点必须修正/确认，先读这节再看后面。

**① 限速配置放在 `extra.d`，不是 `conf.d`。** 你的 `nginx.conf` 实际 include 是：

```nginx
include /etc/nginx-cs/vhosts.d/*.conf;     # 站点 server 块
include /etc/nginx-cs/conf.d/*/*.conf;     # 两层子目录（如 conf.d/vstat.d/），顶层放文件不会被 include
include /etc/nginx-cs/extra.d/*.conf;      # 一层，唯一可直接放全局配置的目录
```

所以 `zz-crawler-rate-limit.conf` 必须放 `/etc/nginx-cs/extra.d/`——安装脚本已按此修正。这也解释了为什么之前 `conf.d` 路径的写法行不通。

**② CF 真实 IP：当前服务器不需要，但走 CF 的新服务器必做。**
- **当前服务器**（未走 CF）：全目录没有 `CF-Connecting-IP` / `set_real_ip_from` / `real_ip_header`，nginx 未编译 realip 模块，日志第一列是真实 IP——是**没走 CF 代理**而非 Real IP 设置的功劳。继续用 `$binary_remote_addr` 限速即可。
- **新服务器（走 CF 橙云代理）**：第一列会变成 CF 节点 IP，导致 **CrowdSec 误封 CF 节点 = 全站瘫痪** + **限速失效**。不能用 realip 模块（CloudStick nginx 没有），改用 `cloudflare-origin-setup.md` 的 geo + map 方案：还原真实 IP 写进日志第一列。该方案自带限速，走 CF 的服务器不要再装本文件的 `nginx-crawler-rate-limit.conf`。

**③ 站点已有激进的 UA 黑名单，会与限速抢先生效。** `extra.d/honorisk.d/main-location-pre.conf` 里已经写了：

```nginx
if ($http_user_agent ~* (AhrefsBot|SemrushBot|MJ12bot|DotBot|DataForSeoBot|Scrapy|Python-requests|curl)) { return 403; }
if ($http_user_agent = "") { return 403; }
```

这些 UA（以及空 UA、curl）在 **server 级直接 403**，比 http 级的 `limit_req` 更早命中。影响：
- 本方案 `cs_bad_bot` 桶里的 SemrushBot/AhrefsBot/MJ12bot/DataForSeoBot/Scrapy/DotBot 实际**不会再走到 429**，而是被现有规则 403——这不是问题，效果一致（都是拒绝），但**别指望在日志里看到它们的 429**。
- 验证限速时，`curl` 默认 UA 会被这条规则 403。测试必须显式带 UA：`curl -A "Googlebot" ...`，否则测出来全是 403，会误判成限速失效。
- 这段 `if` 规则在 `main-location-pre.conf`，被 `main.conf` include 进 server 块；面板升级不会被覆盖（它在 extra.d 的站点私有目录里），但**不要在这里加 `limit_req`**——rewrite 阶段的 `return 403` 与 limit_req 混用容易踩 nginx 的 `if` 陷阱。

**④ BerqWP 缓存让绝大多数请求根本不经过 PHP。** `main-location-pre.conf` 里的 rewrite 命中 `$berqwp_cache` 后直接返回 `.html.gz` 静态文件。所以 SEO/GEO 爬虫抓到的多是缓存页——响应极快，10r/s 的桶几乎不会被打满，**对收录和 AI 引用无影响**。这也是为什么你的 499 集中在 `/product-tag/`、`/product-category/` 这类未命中缓存的路径上：那些请求落到了 PHP，Meta 爬虫超时主动断开。

**⑤ nginx 二进制定位已加固。** 你的 `nginx.conf` 声明 `pid /run/nginx-cs.pid;`，安装脚本现在优先从该 pid 文件反推真实二进制路径（`/proc/<pid>/exe`），不再依赖 `sudo` 下被重置的 PATH。上次 `--live` 报 `/usr/sbin/nginx: No such file` 的脚本已修复，重新上传后再跑即可。

---

## 0. 核心结论

你要的是"搜索引擎能收录、AI 搜索能引用，但不能让爬虫拖垮服务器"。这需要**三层分工**，缺一不可：

| 层 | 工具 | 职责 | 是否强制 |
|---|---|---|---|
| 意愿声明 | robots.txt | 告诉爬虫"谁可以来、谁不能来" | ❌ 自愿遵守 |
| 真正限速 | Nginx `limit_req` | 对放行的爬虫限速率，返回 429 | ✅ 强制 |
| 安全兜底 | CrowdSec | 抓伪装爬虫、异常扫描，封禁真恶意 IP | ✅ 强制 |

**关键认知**：robots.txt 的 `Crawl-delay` 对 Googlebot **完全无效**（Google 官方文档列为不支持字段），对 Meta 爬虫也没有承诺支持；只有 Bingbot、ClaudeBot、CCBot 等少数会读。所以**限速必须在 Nginx 层做**。

---

## 1. 你当前 robots.txt 的致命问题

你把同一批 UA 写了多次，且规则互相冲突。robots.txt 的解析规则是：**同一 UA 的多个组会被合并**，而不是"后面的覆盖前面的"。结果：

| UA | 你的写法 | 实际结果 |
|---|---|---|
| `ClaudeBot` | Cloudflare 段 `Disallow: /`，后面又有 `Allow: /` | **拒绝生效** → 你的 GEO 意图失效 |
| `GPTBot` / `Bytespider` / `CCBot` | 各写两次 `Disallow` | 一致，无害 |
| `Baiduspider` | Cloudflare 段 `Disallow: /`，后面 `Crawl-delay: 5` + `Disallow: /wp-json/` | 仍是全站拒绝，限速段形同虚设 |
| `ClaudeBot` 被当"训练爬虫"拒绝 | 但你又想让 Claude 引用 | 用错 UA 了——训练是 `ClaudeBot`，搜索引用是 `Claude-SearchBot` 和 `Claude-User` |

另外 `Content-Signal: search=yes,ai-train=no,use=reference` 是 Cloudflare 的托管声明，只在 Cloudflare 生态内被识别，源站层不执行——保留它作为意愿表达没问题，但不要指望它限速。

### 修正版

已写好 `configs/robots-seo-geo.txt`，关键改动：

- 每个 UA **只出现一次**，杜绝合并歧义。
- Anthropic 三个 UA 分开处理：`ClaudeBot`（训练）拒绝，`Claude-SearchBot` + `Claude-User`（搜索/引用）放行。
- 放行：Googlebot、Bingbot、Applebot、OAI-SearchBot、PerplexityBot、Claude-SearchBot、Claude-User、meta-webindexer。
- 拒绝：GPTBot、ClaudeBot、meta-externalagent、Google-Extended、Amazonbot、Bytespider、CCBot 等训练爬虫，以及 SemrushBot、AhrefsBot 等 SEO 工具爬虫。
- 保护路径：所有 UA 都禁止 `/wp-admin/`、`/wp-login.php`、`/xmlrpc.php`。

部署：

```bash
sudo cp /root/crowdsec-cloudstick/configs/robots-seo-geo.txt /网站根目录/robots.txt
curl -s https://你的域名/robots.txt | head -20
```

> 如果站点经过 Cloudflare 且启用了它的托管 robots.txt，需要在 Cloudflare 面板里改，源站的改动会被覆盖。

---

## 2. Nginx 限速（真正生效的一层）

配置文件：`configs/nginx-crawler-rate-limit.conf`（CloudStick `/etc/nginx-cs` 专用版）

### 限速档位

| 类别 | 速率 | 理由 |
|---|---|---|
| SEO/GEO 爬虫 | 10 r/s，burst 20 | 宽松，保证收录和引用不受影响 |
| 训练/工具爬虫 | 2 r/分钟，burst 2 | 几乎挡住，但不硬封（与 robots 声明保持一致） |
| 真实访客 | 不限速 | 不匹配任何 map，key 为空，不计数 |

### CloudStick 环境的关键结论

你的 Nginx 在 `/etc/nginx-cs`，目录里有 `conf.d/`、`extra.d/`、`vhosts.d/`。查过 nginx 官方模块文档：`limit_req`、`limit_req_status`、`limit_req_dry_run`、`limit_req_log_level` 的 Context 都是 **`http, server, location`**。

所以**不需要逐个改 `vhosts.d/` 下的站点文件**：把整份配置作为一个文件放进 `http {}` 块 include 的目录，就对所有站点生效。这比之前"map 放 http、limit_req 放每个 server"的方案安全得多——面板升级时不动你的站点配置，只多一个独立文件。

### 技术要点

- `limit_req_zone` 的 key 为**空字符串时请求不计数**。用 `map` 给每类爬虫生成 key（`$binary_remote_addr`），非本类留空；叠加两条 `limit_req`，每条只对自己那类生效。
- zone 名是字面量，**不能**用变量动态选择——这正是上面用 map 生成 key 而不是 map 生成 zone 名的原因。
- 响应码 `429 Too Many Requests`：Google 官方明确，短时间返回 429/503 会让它自动降低抓取速率，不会像 403 那样被当成"禁止收录"。
- `Applebot(?!-Extended)` 用负向预查把训练类 `Applebot-Extended` 排除在放行桶之外，避免同一请求进两个桶。

### 部署步骤（推荐用安装脚本）

```bash
# 1. 先确认 http {} 到底 include 哪个目录（脚本会自动判断，这步只是让你心里有数）
grep -n 'include' /etc/nginx-cs/nginx.conf

# 2. 安装，默认 dry_run 观察期（只记录 429 日志，不真的拦截）
sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh

# 3. 观察 3 天：确认被 429 的只有训练/工具爬虫，没有 Googlebot 等放行 UA
sudo grep ' 429 ' /home/*/logs/*/nginx-cs/access.log | head -30
sudo tail -n 100 /var/log/nginx/error.log | grep limiting

# 4. 没有问题后正式启用拦截
sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh --live

# 5. 需要撤销时
sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh --remove
```

脚本会：自动在 `conf.d/` 与 `extra.d/` 中选出被 include 的目录 → 备份原文件 → 写入配置 → `nginx -t` → **校验失败自动回滚** → reload nginx。若你想自己控制 reload，加 `--no-reload`。

手工安装等价于：

```bash
sudo cp /root/crowdsec-cloudstick/configs/nginx-crawler-rate-limit.conf \
        /etc/nginx-cs/conf.d/zz-crawler-rate-limit.conf
sudo nginx -t && sudo systemctl reload nginx
```

### 验证 UA 分流

```bash
curl -A "Googlebot" -o /dev/null -w 'Googlebot: %{http_code}\n' https://你的域名/   # 期望 200
for i in $(seq 1 8); do curl -s -A "GPTBot" -o /dev/null -w '%{http_code} ' https://你的域名/; done; echo
# 观察期：全部 200；正式启用：后面几个变 429
```

### 2.5 Cloudflare Real IP（源站真实 IP 还原）

你已决定启用 Cloudflare Real IP。这一步做对之后，`$remote_addr` / `$binary_remote_addr` 会自动变成真实客户端 IP，**上面限速配置里的 `$binary_remote_addr` 不用改**——map 和限速桶会自动按真实访客分桶。access.log 第一列仍是真实 IP，CrowdSec 采集也不受影响。

配置文件：`configs/nginx-cloudflare-realip.conf`，安装脚本：`scripts/install-cloudflare-realip.sh`。

```bash
# 0. 先确认 nginx 编译了 realip 模块（没有这步后面必失败）
nginx -V 2>&1 | grep -o with-http_realip_module
# 预期输出：with-http_realip_module

# 1. 安装（脚本自动判断 conf.d / extra.d，备份，nginx -t 失败自动回滚）
sudo bash /root/crowdsec-cloudstick/scripts/install-cloudflare-realip.sh

# 2. 验证 access.log 第一列是真实 IP，而非 CF 节点
tail -n 5 /home/*/logs/*/nginx-cs/access.log
```

**你贴的 IP 列表有 4 处问题，已在新配置文件里修正：**

| 问题 | 说明 |
|---|---|
| 缺 `173.245.48.0/20` | Cloudflare 主力 IPv4 段之一，漏掉会让来自该段的请求仍显示 CF 节点 IP，限速失效 |
| 缺 `2405:b500::/32`、`2405:8100::/32` | 官方 IPv6 列表中的两个段 |
| `2c0f:f240::/32` 写错 | 官方是 `2c0f:f248::/32` |
| 多出 `185.199.108.0/22` | 不在 Cloudflare 官方列表（该段属 GitHub Pages），保留会把非 CF 来源误当可信代理 |

列表来源：IPv4 `https://www.cloudflare.com/ips-v4/`、IPv6 `https://www.cloudflare.com/ips-v6/`，2026-11-28 核对。Cloudflare 会调整 IP 段，建议每季度核对一次。

**你贴的 `limit_req_zone ... zone=wpbot` 只定义不生效**——它只是创建了限速桶，必须有 `limit_req zone=wpbot` 引用才会拦请求。新配置文件末尾已包含这条 zone 定义，并给出两种用法：放在 `location ~ \.php$` 做全站动态请求限速（burst=30），或放在 `location = /wp-login.php` 只保护登录（burst=5）。它与 `cs_seo_geo`（10r/s）叠加时取更严格者，不会额外影响已放行的 SEO/GEO 爬虫。

#### ⚠️ 必须限制源站只接受 Cloudflare 流量

启用 realip 后，nginx 会信任 `CF-Connecting-IP` 请求头。**攻击者只要能直连你的源站 IP，就能伪造这个头任意改写客户端 IP**，从而绕过 Nginx 限速和 CrowdSec 封禁——这比不装 realip 更危险。

- **首选（CloudStick 自带 CSF）**：运行 `scripts/install-cf-csf-origin-lock.sh`，从 `TCP_IN`/`TCP6_IN` 移除全局 80/443，再用 `csf.allow` 高级规则只放行 CF 官方段，SSH 等端口不受影响。默认只读检查，加 `--apply` 生效（TESTING=1 时加 `--set-testing-off`）。详见 `cloudflare-origin-setup.md` 第 3.1 节。
- **双保险**：若云平台提供安全组/防火墙，也把 80、443 来源限制为上述 Cloudflare IP 段（CF 官方推荐做法）。
- **备选（nginx 层，需 nginx 1.11+）**：用 `$realip_remote_addr`（realip 改写前的原始地址）做来源判断，不要用 `$remote_addr`（此时已是改写后的真实 IP，匹配不到 CF 段）：

```nginx
# 放 http {} 块，列出上面全部 CF IPv4/IPv6 段
geo $realip_remote_addr $cf_trusted {
    default          0;
    173.245.48.0/20  1;
    103.21.244.0/22  1;
    # ... 其余段照抄 nginx-cloudflare-realip.conf ...
}
# 放需要保护的 server {} 块
if ($cf_trusted = 0) { return 403; }
```

验证（从非 CF 网络绕过 CF 直连源站，应被拒绝/超时；只有 nginx 层方案会返回 403）：

```bash
curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/
curl -kI --connect-timeout 5 --resolve 你的域名:443:源站IP https://你的域名/
# 期望连接被拒绝/超时（CSF 或安全组拦截）；返回 200 说明源站未锁死，存在绕过风险
# 同时确认 CSF 规则：sudo csf -g 443 | head -20
```

> 如果只有部分站点走 Cloudflare，不要全局启用 `if ($cf_trusted = 0)`，否则未走 CF 的站点会全部 403；按 server 块逐个加。

---

## 3. CrowdSec 兜底（关键：不误伤 + 抓伪装）

### 为什么不推荐 UA 白名单

一个常见错误是把 Googlebot 等 UA 加进 CrowdSec 白名单。**UA 可以随意伪造**，这样做等于告诉攻击者"只要改一下 User-Agent 就能绕过所有检测"。而且 CrowdSec 官方的 `whitelist-good-actors` 集合已经用反向 DNS 验证的方式处理了主流搜索引擎，比 UA 字符串可靠得多——保持它启用即可。

### 正确的结合方式：检测伪装行为

新增 `configs/scenarios-fake-crawler.yaml`，包含两个场景：

1. **`cloudstick/fake-crawler-sensitive-paths`**：声称是搜索引擎/AI 爬虫，却访问 `wp-login.php`、`xmlrpc.php`、`wp-config.php`、`.env` 等敏感路径 → 判定为伪装，触发封禁。正常抓取商品页的爬虫不会命中。
2. **`cloudstick/aggressive-crawler`**：任意爬虫 UA 在 2 分钟内超过 60 次请求 → 产生告警（不封禁，`remediation: false`），用于观察是否有爬虫失控。

部署：

```bash
sudo cp /root/crowdsec-cloudstick/configs/scenarios-fake-crawler.yaml \
        /etc/crowdsec/scenarios/cloudstick-fake-crawler.yaml
sudo crowdsec -t
sudo systemctl restart crowdsec

# 验证场景已加载
sudo cscli scenarios list | grep cloudstick
```

### 与现有策略的关系

- 这两个场景与已有的 WordPress 爆破场景、SSH 场景并存，不冲突。
- 封禁时长仍由 `profiles-cloudstick.yaml` 控制（高危 4h，其他 1h）。
- `aggressive-crawler` 设为不封禁，只进 `cscli alerts list`，方便你调阈值。

---

## 4. 关于 meta-webindexer 的 499 问题

结合上一轮的日志分析：

- `2a03:2880:f80e::/48` 是 Meta 官方段，`meta-webindexer` 在 /48 内轮换上千个 IPv6 地址，**按 IP 封禁和按 IP 限速都效果有限**（每个地址只发 1–3 次请求）。
- 你现在选择放行它（GEO 考虑），所以：robots.txt 里 `Allow`，Nginx 里归到 `seo_geo` 桶宽松限速，CrowdSec 里由 `fake-crawler-sensitive-paths` 兜底——只要它不去碰敏感路径就不封。
- 如果 499 依然很高，先查 BerqWP 预热队列和后端响应时间（见 `crawler-mitigation.md` 第 4、5 节），那才是自产负载和客户端超时的根源。

---

## 5. 验收清单

部署 3 天后逐项确认：

```bash
# 1. robots.txt 生效且无冲突
curl -s https://你的域名/robots.txt | grep -E 'User-agent|Disallow|Allow'

# 2. Nginx 限速在起作用（应能看到 429）
sudo grep ' 429 ' /home/*/logs/*/nginx-cs/access.log | head

# 3. 合法爬虫没被误封（决策里不应出现 Googlebot 验证过的 IP 段）
sudo cscli decisions list

# 4. 新增场景已加载且有命中记录
sudo cscli scenarios list | grep cloudstick
sudo cscli alerts list --since 72h | grep -i crawler

# 5. 服务器负载与 499 是否下降
sudo bash /root/crowdsec-cloudstick/scripts/analyze-crawler-traffic.sh
```

GEO 效果需要更长时间观察：在 Google Search Console、Bing Webmaster Tools 看收录，在 ChatGPT / Perplexity / Claude 里搜你的品牌词看是否被引用。robots.txt 改动对爬虫最多需要 24 小时生效。
