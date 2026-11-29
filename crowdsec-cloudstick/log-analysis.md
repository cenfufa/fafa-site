# CloudStick 日志样本分析（access.log / error.log）

分析对象：`C:\Users\terry\access.log`（2466 行）、`C:\Users\terry\error.log`（2 行）。
样本时间：2026-11-28 18:02–18:?? +0800。

## 1. 日志格式确认

- `access.log`：标准 Nginx `combined`，字段为 `remote_addr - - [time] "method uri proto" status bytes "referer" "ua"`。
- 客户端地址**既有 IPv4 也有 IPv6**（如 `2a03:2880:f80e:6e::`），CrowdSec 的 nginx 解析器可直接识别。
- **没有 host/server_name 字段**，因此 CrowdSec 的 `http-crawl-non_statics` 按 `source_ip + target_fqdn` 分组时会退化成只按 IP 分组——这正是多站点共享一个日志 glob 时需要注意的点：**同一 IP 跨站点访问会累计到同一个桶**。
- `error.log`：标准 nginx error 格式，包含 `client:` / `server:` / `request:` / `host:`，同样可被 `crowdsecurity/nginx-logs` 解析。

## 2. 流量与风险画像

| 项目 | 数值 | 解读 |
|---|---|---|
| 总请求 | 2466 | 样本窗口内 |
| 200 | 1969 | 正常 |
| 301/304 | 318/18 | 正常重定向/缓存 |
| **403** | **109** | 主要来自 SemrushBot、部分扫描探测 |
| 499 | 44 | 客户端提前断开，多为慢 PHP/上游，不是攻击 |
| 404 | 2 | 样本中漏洞扫描迹象很少 |
| 500/502 | 各 1 | 上游异常（error.log 中有对应记录） |

### 高频来源

| 来源 | 请求数 | 判断 |
|---|---|---|
| Meta `meta-webindexer` | **991（约 40%）** | 合法但量极大，来自 `2a03:2880::/32` 多个 IPv6 地址。单个 IP 请求量不高，默认场景不会误封，但**不要**再加更激进的自定义爬虫量阈值 |
| bingbot | 130 | 合法搜索引擎 |
| SemrushBot | 100 | SEO 爬虫，被站点 403；属于"不欢迎但非恶意"，保留默认检测即可 |
| facebookexternalhit | 30 | 合法预览抓取 |
| `2a01:e0a:...` 单 IP | 53 | 峰值 IP，仍低于 CrowdSec 默认桶容量 |

### 值得关注的探测

- `205.210.31.81`：`GET /?rest_route=/wp/v2/users`，UA 自报 `Hello from Palo Alto Networks ... scans` → **WordPress 用户枚举探测**，由 `crowdsecurity/http-wordpress_user-enum` / `http-probing` 覆盖。
- `POST /wp-admin/admin-ajax.php` 8 次，referer 为 `wp-admin/index.php` → 正常后台活动（含 WooCommerce 队列任务），**不应封禁**；这也是不建议按"任意 admin-ajax.php POST"做爆破规则的原因。
- `GET /wp-login.php` 1 次，未构成爆破。
- error.log 第 2 行：请求 URI 中混入 `%D1%85%D1%82%D1%82%D0%BF%D1%81://...` 导致 `/index.php` 重定向循环，属于畸形/探测型 URL，可作为扫描信号但样本量不足。

## 3. 对部署方案的直接影响

1. **默认场景足够**：`crowdsecurity/nginx`（含 crawl/probe/bad-UA）+ `crowdsecurity/wordpress`（wp-login 爆破、wp-config 探测、用户枚举、WP 文件扫描）+ `crowdsecurity/http-cve` 已覆盖样本中全部风险类型。
2. **不要启用过激的"请求量"自定义规则**：Meta 爬虫占 40% 流量，低阈值会误封。
3. **补充场景要保守**：仅补 `wp-login.php` POST 全状态码和 `xmlrpc.php` POST，且容量设为 8/5；排除 `admin-ajax.php`。
4. **启用 `whitelist-good-actors`**：通过 rDNS 放行已验证的搜索引擎，避免误封 bingbot 等。
5. **必须填真实办公 IP 白名单**：样本中大量多语言子域名（`hi./et./ny.` 等）说明站点有多区域流量，出口 IP 白名单尤其重要。
