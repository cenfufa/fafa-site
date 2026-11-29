# 在 CloudStick 服务器部署 CrowdSec（WordPress 爆破 + 恶意扫描/爬虫防护）

> **🚪 第一次来？先读 [`00-START-HERE.md`](00-START-HERE.md)** —— 按服务器场景（走 / 不走 CF）给出决策树，
> 告诉你 11 个脚本里该跑哪几个。想要**可直接照抄的完整命令组合**看 [`00-COMBINATIONS.md`](00-COMBINATIONS.md)。
> 脚本逐条说明见 [`scripts/README.md`](scripts/README.md) 与 [`COMMANDS.md`](COMMANDS.md)。

## 结论先行

CloudStick 用自有的 `nginx-cs`，每个站点有独立日志：
`/home/<用户名>/logs/<站点名>/nginx-cs/access.log` 和 `error.log`，格式为标准 Nginx `combined`。

因此方案是：

```
所有站点的 nginx-cs 日志
   └─(通配符采集, type: nginx)─> CrowdSec 引擎
        ├─ crowdsecurity/nginx          通用扫描 / 404 探测 / 恶意 UA / 激进抓取
        ├─ crowdsecurity/wordpress      wp-login 爆破 / wp-config 探测 / 用户枚举 / WP 文件扫描
        ├─ crowdsecurity/http-cve       已知 CMS 漏洞利用
        ├─ crowdsecurity/whitelist-good-actors  已验证搜索引擎放行
        └─ cloudstick/wp-extra          补充 xmlrpc.php / wp-login.php 爆破（保守阈值）
                   │
                   └─(LAPI)─> Bouncer ─> 内核层封禁
                                ├─ 方案 A：nftables 独立表（推荐，与 CSF 零冲突）
                                └─ 方案 B：ipset set-only + CSF post 钩子
```

**不要直接用 `cs-firewall-bouncer` 的 iptables managed 模式**：CSF 重启会重建 iptables 链，可能把 CrowdSec 插入的规则冲掉。用 nftables 独立表或 ipset set-only + CSF 钩子才能稳定共存。

---

## 0. 端口与网络要求

**入站：不需要新增任何端口。** CrowdSec 的本地 API（LAPI）默认只监听回环地址 `127.0.0.1:8080`，Bouncer 也在同一台机器上用该地址 + API key 连接，不经过网络。因此：

- **不要在 CSF / CloudStick 面板放行 8080**，也不要把它暴露到公网。
- 当前服务器（不走 CF）：网站的 80/443 由 CloudStick 管理，保持现状即可；SSH 端口也不用改。
- 新服务器（走 CF 橙云）：真实 IP 还原靠 `geo $remote_addr` 判断（TCP 层直连 IP 无法伪造），**不锁源站也能防伪造头、不误封 CF 节点、限速按真实 IP 分桶**。但仍强烈建议用 CSF 把源站 80/443 锁成只有 CF 官方段可访问——防的是攻击者直连绕过 CF 的 WAF/DDoS 边缘防护，以及 geo 列表过期时误封新 CF 节点。见 `cloudflare-origin-setup.md` 第 3 节。
- 本方案未启用 AppSec/WAF Bouncer；若将来启用，AppSec 默认也在 `127.0.0.1:7422` 本机监听，同样不需要公网放行。

**出站：需要放行 HTTPS 443 到以下域名**（安装和社区情报要用到）：

| 域名 | 用途 |
|---|---|
| `packagecloud.io` | CrowdSec 官方 apt 仓库 |
| `api.crowdsec.net` | 社区威胁情报（CAPI） |
| `hub-data.crowdsec.net` | 场景所需的数据文件（如敏感文件列表） |

如果服务器出站有限制，需确保这些域名可达；否则 CrowdSec 仍能本地检测，但拿不到社区情报和部分数据文件。

检查监听是否正确：

```bash
sudo ss -lntp | grep -E 'crowdsec|:8080'
# 预期看到 127.0.0.1:8080，而不是 0.0.0.0:8080
```

只有一种例外：将来要做**集中式 LAPI**（多台机器共用一台决策中心），才需要在中心服务器上放开 8080，并且必须限制来源 IP + 配置 TLS，绝不能对 `0.0.0.0/0` 开放。

## 1. 部署前必做

1. **先把你自己的办公/家庭出口 IP 写进白名单**：编辑 `configs/whitelist-cloudstick.yaml`，把 `203.0.113.2` 换成真实 IP。误封自己的风险远大于漏封一次攻击。
2. 确认 CSF 在 CloudStick 面板中已启用；保留一条**不依赖 SSH 的备用登录方式**（VNC/救援模式）。
3. 建议先 `--bouncer none` 只跑检测 1~3 天，看 `cscli alerts list` 是否误报，再装 Bouncer。
4. 目标系统为 Debian/Ubuntu（CloudStick 常见环境）；脚本需要 root。

## 2. 文件清单

| 文件 | 作用 |
|---|---|
| `scripts/install.sh` | 一键安装引擎、集合、采集、策略、Bouncer |
| `scripts/verify.sh` | 部署后自检 |
| `scripts/diagnose.sh` | 采集/LAPI/Bouncer 排障（只读） |
| `scripts/test-scenarios.sh` | 用合成日志离线验证 WordPress 场景是否生效 |
| `configs/acquis-cloudstick.yaml` | 每站点日志通配符采集，支持自动发现新站点 |
| `configs/whitelist-cloudstick.yaml` | 可信 IP 白名单（**必须修改**） |
| `configs/scenarios-cloudstick-wp-extra.yaml` | 补充 WordPress 爆破场景 |
| `configs/profiles-cloudstick.yaml` | 封禁时长：高危 4h，其他 1h |
| `configs/csf-crowdsec-ipset.sh` | 仅方案 B 使用：CSF 重启后重建 ipset 规则 |
| `log-analysis.md` | 你提供的两份日志的分析结论 |
| `wordpress-bouncer-setup.md` | 可选：WordPress 端 CrowdSec Bouncer 插件的配置指南 |
| `crawler-mitigation.md` | 高频爬虫 / 499 洪泛的诊断与治理方案 |
| `scripts/analyze-crawler-traffic.sh` | 只读分析 499、Meta 段、berqwp_queue 占比 |
| `seo-geo-rate-limit.md` | SEO/GEO 友好的三层限速方案（robots + Nginx + CrowdSec） |
| `configs/robots-seo-geo.txt` | 修正冲突后的 robots.txt，放行搜索/AI 引用、拒绝训练爬虫 |
| `configs/nginx-crawler-rate-limit.conf` | Nginx 按 UA 分流的限速配置（http 级，覆盖 `/etc/nginx-cs` 全部站点） |
| `scripts/install-nginx-rate-limit.sh` | 安装/切换/卸载限速配置，自动判断 include 目录、备份、失败回滚 |
| `configs/nginx-cloudflare-realip.conf` | Cloudflare Real IP（需 nginx 编译 realip 模块，当前 CloudStick 装不了，仅备用） |
| **`cloudflare-origin-setup.md`** | **★ 新服务器走 CF 橙云代理的必读方案**：真实 IP 还原 + 防 CrowdSec 误封全站 |
| `configs/nginx-cf-origin-pre.conf` | ★ 前置文件：geo 校验 + map 还原真实 IP + `log_format cs_cf`；部署到 `vhosts.d/00-cf-origin-pre.conf`（必须先于站点加载） |
| `configs/nginx-cf-origin-setup.conf` | 不依赖 realip 模块：UA 分类 + 按真实 IP 爬虫限速；部署到 `extra.d/zz-cf-origin-setup.conf` |
| `scripts/install-cf-origin-setup.sh` | 一次装好上述两个文件，自动改写各站点 access_log 用真实 IP 格式，失败全部回滚 |
| `scripts/install-cf-csf-origin-lock.sh` | ★ 用 CSF 把源站 80/443 锁成只有 CF 官方段可访问；check/apply/update/remove，自动备份与回滚 |
| `scripts/check-cloudflare-ip-ranges.sh` | ★ 自动检查 CF 官方 IP 段是否与 CSF / Nginx 配置一致；支持静默、离线、自动修复与 cron |
| `scripts/auto-fix-new-sites.sh` | ★ 自动巡检新站点并补 `cs_cf`；支持 `--install-cron 5`，日志 `/var/log/crowdsec-cloudstick/auto-sites.log` |
| `scripts/deploy-cf-origin-protection.sh` | ★ 一键自动化部署：真实 IP 还原 + 限速 + CSF 锁源站 + 自动验收；支持 --yes/--live/--verify/--remove |
| `configs/csf-cf-origin-allow.txt` | CSF 高级规则样例（`csf.allow`），手工配置时参考 |
| `scripts/install-cloudflare-realip.sh` | 安装/卸载 CF Real IP，校验 realip 模块、失败回滚 |
| `configs/scenarios-fake-crawler.yaml` | CrowdSec 伪装爬虫 / 异常高频场景 |

## 3. 快速部署

把整个 `crowdsec-cloudstick` 目录上传到服务器（例如 `/root/`），然后：

```bash
# 先改白名单
vi /root/crowdsec-cloudstick/configs/whitelist-cloudstick.yaml

# 推荐：nftables 独立表（与 CSF 零冲突）
sudo bash /root/crowdsec-cloudstick/scripts/install.sh --bouncer nftables

# 或让脚本自动判断（iptables 基于 nf_tables -> nftables，否则 -> ipset）
sudo bash /root/crowdsec-cloudstick/scripts/install.sh --bouncer auto

# 观察期：只检测不封禁
sudo bash /root/crowdsec-cloudstick/scripts/install.sh --bouncer none
```

`--bouncer auto` 的判断依据：`iptables -V | grep nf_tables`。

## 4. 手工分步（不想跑脚本时）

### 4.1 安装引擎

```bash
curl -s https://install.crowdsec.net | sudo sh
sudo apt-get update && sudo apt-get install -y crowdsec
sudo cscli collections install crowdsecurity/nginx
sudo cscli collections install crowdsecurity/wordpress
sudo cscli collections install crowdsecurity/http-cve
sudo cscli collections install crowdsecurity/whitelist-good-actors
sudo cscli collections install crowdsecurity/sshd      # 可选：同时防 SSH 爆破
```

### 4.2 采集 CloudStick 每站点日志

创建 `/etc/crowdsec/acquis.d/cloudstick.yaml`（内容见 `configs/acquis-cloudstick.yaml`）：

```yaml
source: file
filenames:
  - /home/*/logs/*/nginx-cs/access.log
labels:
  type: nginx
poll_without_inotify: true
discovery_poll_enable: true
discovery_poll_interval: 30s
exclude_regexps:
  - ".*\\.gz$"
---
source: file
filenames:
  - /home/*/logs/*/nginx-cs/error.log
labels:
  type: nginx
poll_without_inotify: true
discovery_poll_enable: true
discovery_poll_interval: 30s
exclude_regexps:
  - ".*\\.gz$"
```

`discovery_poll_enable: true` 很关键：CloudStick 后续新建站点时，引擎会每 30 秒重新扫描 glob，自动开始采集新日志。

如果安装向导生成了 `/etc/crowdsec/acquis.d/setup.nginx.yaml` 并指向 `/var/log/nginx/*.log`，检查一下该文件：没有系统 nginx 日志就删除它，避免和 CloudStick 日志重复计数。

### 4.3 白名单、场景、策略

```bash
sudo cp configs/whitelist-cloudstick.yaml \
  /etc/crowdsec/parsers/s02-enrich/cloudstick-trusted.yaml
sudo cp configs/scenarios-cloudstick-wp-extra.yaml \
  /etc/crowdsec/scenarios/cloudstick-wp-extra.yaml
sudo cp /etc/crowdsec/profiles.yaml /etc/crowdsec/profiles.yaml.bak
sudo cp configs/profiles-cloudstick.yaml /etc/crowdsec/profiles.yaml
sudo crowdsec -t && sudo systemctl reload crowdsec
```

### 4.4 安装 Bouncer：方案 A（推荐，nftables 独立表）

```bash
sudo apt-get install -y crowdsec-firewall-bouncer-nftables
API_KEY=$(sudo cscli bouncers add cloudstick-csf-bouncer -o raw)
sudo tee /etc/crowdsec/bouncers/cs-firewall-bouncer.yaml >/dev/null <<YAML
api_url: http://127.0.0.1:8080/
api_key: ${API_KEY}
mode: nftables
update_frequency: 10s
log_mode: file
log_dir: /var/log/
log_level: info
disable_ipv6: false
nftables:
  ipv4:
    enabled: true
    set-only: false
    table: crowdsec
    chain: crowdsec-chain
  ipv6:
    enabled: true
    set-only: false
    table: crowdsec6
    chain: crowdsec6-chain
YAML
sudo chmod 600 /etc/crowdsec/bouncers/cs-firewall-bouncer.yaml
sudo systemctl enable --now crowdsec-firewall-bouncer
```

它创建的是独立的 `table ip crowdsec` / `table ip6 crowdsec6`，不进入 CSF 管理的链，CSF 面板的"防火墙重启 / 清空封禁"都不会影响它。

### 4.5 安装 Bouncer：方案 B（ipset set-only，封禁可在 CSF 侧看到）

先让 ipset 与 iptables 规则存在，再让 Bouncer 只维护 ipset 内容：

```bash
sudo apt-get install -y ipset crowdsec-firewall-bouncer-iptables
sudo cp configs/csf-crowdsec-ipset.sh /etc/crowdsec/csf-crowdsec-ipset.sh
sudo chmod +x /etc/crowdsec/csf-crowdsec-ipset.sh
sudo /etc/crowdsec/csf-crowdsec-ipset.sh
```

把下面这段追加到 `/usr/local/csf/bin/csfpost.sh`（不存在就创建；若只存在 `/etc/csf/csfpost.sh` 就改那个）：

```sh
# BEGIN crowdsec-csf-bouncer-hook
if [ -x /etc/crowdsec/csf-crowdsec-ipset.sh ]; then
  /etc/crowdsec/csf-crowdsec-ipset.sh
fi
# END crowdsec-csf-bouncer-hook
```

`csfpost.sh` 必须可执行（`chmod +x`）。这样每次 CloudStick 面板重启 CSF，CrowdSec 的 ipset 和 DROP 规则都会自动重建。

Bouncer 配置：

```yaml
api_url: http://127.0.0.1:8080/
api_key: <cscli bouncers add 生成的 key>
mode: ipset
update_frequency: 10s
disable_ipv6: false
blacklists_ipv4: crowdsec-blacklists
blacklists_ipv6: crowdsec6-blacklists
```

### 4.6 方案 C（备选）：写入 `csf.deny`

如果必须让封禁出现在 CloudStick 面板的 IP 列表里，可以用官方 `crowdsec-custom-bouncer`：

```bash
sudo apt-get install -y crowdsec-custom-bouncer
sudo cscli bouncers add csf-custom-bouncer
```

它会以参数形式调用你的脚本：`script add <ip> <duration> <reason> <json>` / `script del ...`。
脚本只维护 `/var/lib/crowdsec/csf-bans.txt` 状态文件，**不要每来一个决策就 `csf -r`**（社区情报一次可能几千个 IP）；用 systemd timer 每 60 秒合并一次状态、重写 `csf.deny` 并只执行一次 `csf -r`。
注意在配置里设置 `origins: ["crowdsec", "cscli"]` 或 `scopes: ["Ip"]` 限制规模，否则社区名单可能把 `csf.deny` 撑得很大。此方案维护成本最高，只在确实需要面板可见性时使用。

## 5. 验证

```bash
sudo bash scripts/verify.sh
```

关键检查点：

```bash
sudo cscli metrics show acquisition      # 应看到 /home/*/logs/*/nginx-cs/access.log 有 Unread/Read 计数
sudo cscli collections list              # nginx / wordpress / http-cve 已安装
sudo cscli bouncers list                 # Valid = true
sudo cscli alerts list --since 24h       # 有真实告警
sudo cscli decisions list                # 有封禁决策
sudo nft list ruleset | grep -i crowdsec # 方案 A
sudo ipset list crowdsec-blacklists      # 方案 B
```

**主动验证封禁链路**（用文档保留地址，不会影响真实用户）：

```bash
sudo cscli decisions add --ip 203.0.113.66 --duration 5m --reason "manual test"
sudo cscli decisions list
# 方案 A: sudo nft list set ip crowdsec crowdsec-blacklists
# 方案 B: sudo ipset test crowdsec-blacklists 203.0.113.66
sudo cscli decisions delete --ip 203.0.113.66
```

> 切勿使用 `cscli decisions delete --all`，它会同时删除社区决策。

验证 WordPress 场景是否真的加载（离线推演，不写真实日志、不产生封禁）：

```bash
sudo bash /root/crowdsec-cloudstick/scripts/test-scenarios.sh
```

如果某个场景显示 `[MISS]`，检查对应集合是否已安装：`sudo cscli collections list | grep wordpress`。

> **`cscli explain` 树里的红色不是错误**：红色表示该解析器未匹配这一行、被跳过；绿色表示命中并新增/删除了字段（`+N ~M`）。对 Nginx combined 日志来说，`syslog-logs`（日志无 syslog 前缀，由 `non-syslog` 接手）以及 `dovecot/mariadb/mysql-logs`（服务类型不符）必然是红色，这恰恰是正确表现。`unchanged` 表示 enrich 阶段执行了但没有改动事件（例如白名单未命中）。真正要确认的是 `nginx-logs` 为绿色、`parser success` 为绿色，以及 `Scenarios` 段是否出现目标场景。只看命中项可加 `--only-successful-parsers`。

部署成功后正常的判断标准（本次实测）：

- `cscli metrics show acquisition` 能看到 `file:/home/<用户>/logs/<站点>/nginx-cs/access.log`，且 `Lines parsed` 持续增长。
- `cscli decisions list` 出现封禁（本次是两条 `crowdsecurity/ssh-bf`），说明决策链路通。
- `nft list ruleset` 中 `table ip crowdsec` 出现 `crowdsec-blacklists-crowdsec` set 与 `drop` 规则。
- 如果某站点的 access.log 长时间没有新请求，它不会出现在采集指标里，这是正常的；用 `tail -n 3 <该日志>` 确认是否有新行即可。

## 5.1 验证输出常见问题（按这次部署结果）

### A. 采集指标只有 `/var/log/auth.log`、`kern.log`、`syslog`，没有 CloudStick 日志

这是最需要修的问题：`cscli explain` 能解析只说明解析器可用，**不代表引擎正在读这些文件**。按下面顺序排查：

```bash
# 1) 配置是否真的落盘
ls -l /etc/crowdsec/acquis.d/cloudstick.yaml
cat /etc/crowdsec/acquis.d/cloudstick.yaml

# 2) 引擎有没有找到文件
grep -Ei 'nginx-cs|No matching files|Adding file|datasource|inotify' /var/log/crowdsec.log | tail -n 30

# 3) 完整排障（只读）
sudo bash /root/crowdsec-cloudstick/scripts/diagnose.sh
```

- 出现 `No matching files for pattern /home/*/logs/*/nginx-cs/access.log`：路径或权限不对，用 `namei -l /home/userlbgs18/logs/honorisk/nginx-cs/access.log` 逐级看目录权限。
- 出现 `Adding file ... to datasources` 但 `Lines read` 仍为 0：**inotify 没有报告追加事件**。CloudStick 的 `nginx-cs` 日志在某些文件系统上会遇到这种情况。新版配置已加入 `poll_without_inotify: true`，执行：

```bash
sudo cp /root/crowdsec-cloudstick/configs/acquis-cloudstick.yaml /etc/crowdsec/acquis.d/cloudstick.yaml
sudo crowdsec -t
sudo systemctl restart crowdsec
sleep 60
sudo cscli metrics show acquisition    # 此时应看到 /home/*/logs/*/nginx-cs/access.log
```

### B. Bouncer 日志出现 `dial tcp 127.0.0.1:8080: connect: connection refused`

这是引擎还没把 LAPI 监听起来时 Bouncer 抢先拉取造成的瞬时错误；只要 `cscli bouncers list` 里 `cs-firewall-bouncer-*` 的 `Last API pull` 在持续更新就无需处理。若持续报错：

```bash
curl -i http://127.0.0.1:8080/health
sudo systemctl restart crowdsec
sleep 20
sudo systemctl restart crowdsec-firewall-bouncer
tail -n 20 /var/log/crowdsec-firewall-bouncer.log
```

也可以加启动顺序约束：

```bash
sudo systemctl edit crowdsec-firewall-bouncer
# 写入:
# [Unit]
# After=crowdsec.service
# Wants=crowdsec.service
sudo systemctl daemon-reload
```

### C. `cscli bouncers list` 里出现两个 Bouncer

`cs-firewall-bouncer-<数字>` 是安装包自动注册且正在使用的；`cloudstick-csf-bouncer` 是脚本重复创建的空记录。先确认配置里 key 属于哪一个：

```bash
grep '^api_key:' /etc/crowdsec/bouncers/cs-firewall-bouncer.yaml
cscli bouncers list
```

确认 `cloudstick-csf-bouncer` 没有 Last API pull 后删除它：

```bash
sudo cscli bouncers delete cloudstick-csf-bouncer
```

### D. `nft list ruleset` 只看到 chain 没有 set/规则

正常。当前 `No active decisions`，没有决策时 nftables 里只有链；决策产生后才会往 set 里写 IP。

### E. `cscli explain` 里 SemrushBot 命中 `http-crawl-non_statics` / `http-probing`

单个事件进入桶 ≠ 触发封禁。但如果 SemrushBot 持续产生 403，确实可能溢出被封。这是取舍：想放行就新建 `/etc/crowdsec/parsers/s02-enrich/cloudstick-semrush.yaml`：

```yaml
name: cloudstick/semrush-whitelist
description: "Allow SemrushBot SEO crawler"
whitelist:
  reason: "SemrushBot is noisy but not malicious"
  expression:
    - "Lower(evt.Parsed.http_user_agent) contains 'semrushbot'"
```

然后 `sudo systemctl reload crowdsec`。不想放行就什么都不做。

## 6. 日志样本给出的调优要点

详见 `log-analysis.md`。摘要：

- 样本 2466 行中，`meta-webindexer` 占 **991** 条（约 40%），来自 `2a03:2880::/32` 的多个 IPv6。默认 `http-crawl-non_statics`（40 个不同页面 / 20 秒，按 IP 分组）不会被它触发；**不要**再叠加低阈值"请求量"场景，否则会误封 Meta 爬虫。
- `POST /wp-admin/admin-ajax.php` 是正常后台/WooCommerce 队列活动，因此补充场景**只包含 `wp-login.php` 和 `xmlrpc.php`**，刻意排除 `admin-ajax.php`。
- `/?rest_route=/wp/v2/users`（Palo Alto 扫描器）和 `wp-config` 类探测已由 `crowdsecurity/wordpress` 覆盖。
- 站点有大量语言子域名（hi./et./ny. 等），务必填好真实办公出口 IP 白名单。

### 常见误报处理

```bash
# 查看某 IP 为什么被封
sudo cscli alerts list --ip <IP>
sudo cscli explain --type nginx --file /path/to/access.log

# 临时放行单个 IP / 网段（Lua 表达式）
sudo vi /etc/crowdsec/parsers/s02-enrich/cloudstick-trusted.yaml
sudo systemctl reload crowdsec

# 只想放行某个场景产生的告警，不写白名单：新建 postoverflow
# /etc/crowdsec/postoverflows/s01-whitelist/cloudstick-scenario-exempt.yaml
# name: cloudstick/scenario-exempt
# description: "Do not ban low-confidence crawl alerts"
# whitelist:
#   reason: "crawl false positives"
#   expression:
#     - "evt.Overflow.Alert.GetScenario() == 'crowdsecurity/http-crawl-non_statics'"
```

如果启用了 `whitelist-good-actors`，已验证的 Googlebot/Bingbot 等会被 rDNS 放行。SemrushBot 属于"不欢迎但非恶意"，默认保留检测，由你决定是否额外放行。

## 7. 日常运维

```bash
sudo cscli alerts list --since 24h
sudo cscli decisions list
sudo cscli metrics show acquisition
sudo cscli hub update && sudo cscli hub upgrade   # 升级后 systemctl reload crowdsec
sudo systemctl restart crowdsec
sudo systemctl restart crowdsec-firewall-bouncer
```

注意：本地手工修改过的配置文件不会被 `cscli hub upgrade` 覆盖；但如果用 `.local` 覆盖文件，升级时以本地值为准。

## 8. 回滚

```bash
sudo systemctl disable --now crowdsec-firewall-bouncer
sudo systemctl disable --now crowdsec
sudo apt-get purge -y crowdsec crowdsec-firewall-bouncer-iptables crowdsec-firewall-bouncer-nftables
# 恢复备份（路径见安装脚本输出）
sudo cp -a /root/crowdsec-cloudstick-backup-*/profiles.yaml /etc/crowdsec/profiles.yaml
# 方案 B 还需删除 csfpost.sh 中 BEGIN/END crowdsec-csf-bouncer-hook 之间的内容并 csf -r
```
