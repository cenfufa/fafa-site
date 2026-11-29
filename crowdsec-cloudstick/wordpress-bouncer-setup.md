# CrowdSec WordPress 插件（CrowdSec Bouncer）配置指南

## 0. 先判断：你现在真的需要装吗？

**这个插件是 Bouncer（执行封禁），不是日志采集器。** 它不会把 WordPress 的登录失败事件发给 CrowdSec；爆破检测仍然靠前面已配好的 Nginx 日志采集 + `crowdsecurity/wordpress` 场景。

你当前已经启用了 **firewall bouncer + nftables**，在 IP 层就拦掉了恶意 IP，请求根本到不了 PHP。因此：

| 场景 | 插件是否有额外价值 |
|---|---|
| 已封禁 IP 的拦截 | **无**，nftables 在前面已经拦了 |
| WordPress 后台显示封禁/验证码墙和统计 | 有 |
| 想用 CrowdSec 官方 WordPress 黑名单（不依赖本机引擎） | 有，可用 "Instant WordPress Blocklist" 模式 |
| 本地引擎只产出 `ban` 类决策 | **验证码基本不会触发**，因为本地场景默认只有 ban |

另外你站点日志里有大量 `berqwp_queue` 请求，说明用了页面缓存。完整的静态页缓存会绕过 WordPress 核心加载流程，导致插件对这些页面**不生效**。而 nftables 不受缓存影响。

**结论**：如果你的目标只是"防爆破和恶意扫描"，现在这套已经够了，插件属于锦上添花。需要下来再装。

---

## 1. 生成 Bouncer API Key

在 CrowdSec 服务器上，为每个站点单独建一个 Bouncer（便于日后单独撤销）：

```bash
sudo cscli bouncers add wp-honorisk
# 输出一行 API key，立刻复制保存（只显示一次）
```

多站点示例：`wp-honorisk`、`wp-pap`、`wp-bagsmade`……不要用同一个 key。

如果之前有多余的空 Bouncer 记录，用 `sudo cscli bouncers list` 查看并删除。

---

## 2. 安装插件

WordPress 后台 → 插件 → 安装插件 → 搜索 **CrowdSec** → 安装并启用。
（插件目录名必须是 `wp-content/plugins/crowdsec`，auto_prepend_file 模式依赖这个路径。）

---

## 3. 后台配置（CrowdSec → Settings）

### General settings → Connection details

| 字段 | 填写值 | 说明 |
|---|---|---|
| Local API URL | `http://127.0.0.1:8080` | 与 CrowdSec 同机；LAPI 只监听本机，别填公网 IP |
| Authentication type | `Bouncer API key` | 本方案不用 TLS |
| Bouncer API key | 第 1 步生成的 key | 每站不同 |
| Use cURL to call Local API | 建议开启 | 若 `allow_url_fopen=Off` 则必须开；需要 PHP curl 扩展 |
| Local API request timeout | `120` | 保持默认 |

### General settings → Bouncing

| 字段 | 建议值 | 说明 |
|---|---|---|
| Bouncing level | `Normal bouncing` | 完全执行 CrowdSec 决策；`Flex bouncing` 永不 ban，只给验证码 |
| Public website only | **OFF** | 官方明确建议关闭，否则 wp-admin 不受保护 |

> 注意：即使这里设为 Normal，本地引擎产生的仍是 `ban` 决策，前端看到的是封禁墙而不是验证码。想要验证码需要额外的 captcha 类决策或接入 BLaaS。

### Advanced settings

- **Communication mode**：同机用 `Live mode` 即可；`Stream mode` 会把决策同步到本地缓存，LAPI 短暂不可用时仍可工作。
- **Cache system**：默认 file system。缓存文件在 `wp-content/uploads/crowdsec/cache`，需禁止公网访问（见第 5 节）。
- **Trusted IPs / CDN**：如果用 Cloudflare 或反代，**必须**把其 IP 段填进信任列表，否则插件会把边缘节点 IP 当成访客。没有代理就留空。
- **Debug mode / Display errors**：生产环境关闭。调试日志在 `wp-content/uploads/crowdsec/logs`。
- **Custom User-Agent**：多站点可填 5 位以内字母数字后缀（如 `hono`），方便在 CrowdSec 日志里区分。
- **Forced test IP / Forced test X-Forwarded-For IP**：**生产环境必须留空**。

保存后点 **Test bouncing**，输入一个测试 IP，确认返回 bypass / captcha / ban 之一，而不是连接错误。

---

## 4. WP-CLI 批量配置（多站点更快）

```bash
wp option set crowdsec_api_url http://127.0.0.1:8080
wp option set crowdsec_auth_type api_key
wp option set crowdsec_api_key '<第1步生成的key>'
wp option set crowdsec_use_curl on
wp option set crowdsec_api_timeout 120
wp option set crowdsec_bouncing_level normal_bouncing
wp option set crowdsec_public_website_only ''
wp option set crowdsec_display_errors ''
wp option set crowdsec_forced_test_ip ''
wp option set crowdsec_forced_test_forwarded_ip ''
```

在 CloudStick 上每个站点目录执行时需要 `--path=<站点根目录>`，且以站点所属用户运行。

---

## 5. 安全：禁止公网访问插件的日志/缓存目录

在站点的 Nginx 配置中加入（CloudStick 面板若有「自定义 Nginx 配置」入口，优先在那里加；面板升级可能覆盖手写配置）：

```nginx
location ~ /crowdsec/(cache|logs|inc/standalone-settings) {
    deny all;
}
```

改完先 `nginx -t` 再重载。若面板不提供入口，至少确认这些目录没有被直接访问到：`curl -I https://你的域名/wp-content/uploads/crowdsec/logs/prod.log` 应返回 403/404。

---

## 6. 与页面缓存（BerqWP 等）的兼容

插件默认在 WordPress 核心加载流程中生效。全页静态缓存命中时不会加载 WordPress，因此**缓存页面上的访问不会被插件检查**。

解决办法（按需选择）：

1. **接受现状**：nftables 层已经拦住所有封禁 IP，缓存页面对已封禁 IP 同样不可达。大多数情况下选这个。
2. **auto_prepend_file 模式**：让所有 PHP 请求在执行前先过 Bouncer。需要在 php.ini 或 Nginx 的 PHP 块加：

```nginx
location ~ \.php$ {
    ...
    fastcgi_param PHP_VALUE "auto_prepend_file=/完整路径/wp-content/plugins/crowdsec/inc/standalone-bounce.php";
}
```

此模式会在 `wp-content/plugins/crowdsec/inc/` 生成 `standalone-settings.php`，**必须**按第 5 节禁止公网访问。CloudStick 面板改 PHP 块风险较高，建议先备份站点配置。

---

## 7. 验证与排障

```bash
# 插件的 Bouncer 是否成功连上 LAPI
sudo cscli bouncers list | grep wp-honorisk
sudo tail -n 50 /var/log/crowdsec.log | grep -i 'csphplapi'
```

后台 **CrowdSec → Metrics** 应该能看到处理请求数增长。

| 现象 | 原因 / 处理 |
|---|---|
| Test bouncing 报连接失败 | LAPI URL 填错，或 PHP 无法访问 127.0.0.1:8080；检查 `curl -i http://127.0.0.1:8080/health` |
| 一直返回 bypass | 正常，没有针对该 IP 的决策；可先用 `sudo cscli decisions add --ip <测试IP> --duration 5m` 造一条再测 |
| 管理员自己被封 | 先在 `configs/whitelist-cloudstick.yaml` 加白名单并执行 `sudo systemctl reload crowdsec` |
| 装了插件但缓存页不受影响 | 见第 6 节；nftables 层仍有效 |
| Bouncer 列表出现多个 wp-* 记录 | 正常，每站一个；不要删正在使用的那个 key |

---

## 8. 与现有架构的关系

```
访客 → nftables（firewall bouncer，已封 IP 直接 drop）
     → Nginx → WordPress
               → CrowdSec 插件（Bouncer：查决策、显示封禁墙/验证码、统计）
CrowdSec 引擎 ← 采集 /home/*/logs/*/nginx-cs/access.log（检测爆破/扫描，产生决策）
```

两处 Bouncer 读的是**同一个 LAPI 的同一批决策**，互不冲突；插件只是多一层 WordPress 侧执行与可视化。
