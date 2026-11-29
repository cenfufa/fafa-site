# 脚本索引

> 全部脚本的共同约定：以 root 执行（`sudo bash <脚本>`）；
> 目录必须放在 `/root/crowdsec-cloudstick/`（部分脚本源文件路径写死）。
> 不知道该跑哪个？回上一级看 `00-START-HERE.md` 的决策树。

---

## 速查表

| 脚本 | 分组 | 状态 | 一句话用途 |
|---|---|---|---|
| `install.sh` | 核心 | ✅ 必用 | 引擎 + 集合 + 采集 + Bouncer 主安装 |
| `verify.sh` | 核心 | ✅ 必用 | 部署后自检 |
| `diagnose.sh` | 核心 | ✅ 排障 | 采集 / LAPI / Bouncer 只读排查 |
| `test-scenarios.sh` | 核心 | ✅ 可选 | 离线验证场景是否加载 |
| `analyze-crawler-traffic.sh` | 分析 | ✅ 可选 | 只读分析 499 / Meta / UA / Top IP |
| `install-nginx-rate-limit.sh` | 限速 A | ✅ 二选一 | 当前服务器（未走 CF）的爬虫限速 |
| `deploy-cf-origin-protection.sh` | CF | ★ 入口 | 一键部署 CF 源站保护 |
| `install-cf-origin-setup.sh` | CF | ✅ 被调用 | 真实 IP 还原 + 限速（无需 realip 模块） |
| `install-cf-csf-origin-lock.sh` | CF | ✅ 被调用 | CSF 锁源站 80/443 仅 CF 可访问 |
| `check-cloudflare-ip-ranges.sh` | CF | ✅ 运维 | IP 段漂移检查 / 自动修复 / cron |
| `auto-fix-new-sites.sh` | CF | ★ 推荐 | 自动巡检新站点并补 `cs_cf`，支持 cron |
| `install-cloudflare-realip.sh` | 废弃 | ⛔ 不要跑 | 需 realip 模块，CloudStick 装不了 |

---

## A. 核心

### `install.sh`

```bash
sudo bash install.sh --bouncer nftables   # 推荐，独立 nftables 表与 CSF 零冲突
sudo bash install.sh --bouncer auto       # 自动判断（iptables 基于 nf_tables → nftables）
sudo bash install.sh --bouncer ipset      # set-only + csfpost 钩子
sudo bash install.sh --bouncer none       # 观察期：只检测不封禁
```

**前置**：先改好 `configs/whitelist-cloudstick.yaml`。

### `verify.sh`

```bash
sudo bash verify.sh
```

检查引擎状态、采集是否读到 nginx-cs、集合、Bouncer、决策、nftables set。

### `diagnose.sh`

```bash
sudo bash diagnose.sh
```

只读，不改任何东西。采集不到日志 / Bouncer 连不上时先跑它。

### `test-scenarios.sh`

```bash
sudo bash test-scenarios.sh
```

用合成日志离线推演，`cscli explain` 输出 `[OK]/[MISS]`。
红色解析器是未匹配的正常现象；关键是 `nginx-logs` 与 `parser success` 为绿。

---

## B. 分析

### `analyze-crawler-traffic.sh`

```bash
sudo bash analyze-crawler-traffic.sh                          # 默认取某站点 access.log
sudo bash analyze-crawler-traffic.sh /path/to/access.log 500  # 指定日志与行数
```

统计 499 占比、`2a03:2880::/48` Meta 段、`berqwp_queue`、UA 分布、Top IP。只读。

---

## C. 限速 — 路径 A（未走 CF）

### `install-nginx-rate-limit.sh`

```bash
sudo bash install-nginx-rate-limit.sh           # 安装，dry_run 只记录不拦截
sudo bash install-nginx-rate-limit.sh --live    # 正式启用 429
sudo bash install-nginx-rate-limit.sh --remove  # 卸载
sudo bash install-nginx-rate-limit.sh --no-reload  # 只改文件并 nginx -t
```

配置固定放 `/etc/nginx-cs/extra.d/zz-crawler-rate-limit.conf`。
nginx 二进制从 `/run/nginx-cs.pid` 反推，不依赖 PATH。
**与 `install-cf-origin-setup.sh` 互斥。**

---

## D. CF 橙云 — 路径 B（新服务器）

### `deploy-cf-origin-protection.sh` ★ 推荐入口

```bash
sudo bash deploy-cf-origin-protection.sh             # 交互确认
sudo bash deploy-cf-origin-protection.sh --yes       # 全自动
sudo bash deploy-cf-origin-protection.sh --yes --live  # 全自动并直接启用 429（不建议跳过观察期）
sudo bash deploy-cf-origin-protection.sh --skip-realip  # 只补 CSF 锁源站
sudo bash deploy-cf-origin-protection.sh --verify    # 只验收
sudo bash deploy-cf-origin-protection.sh --remove    # 一键回滚（先解 CSF，再还原 Nginx）
sudo bash deploy-cf-origin-protection.sh --force     # 跳过「是否真走 CF」预检（谨慎）
```

已串联 `install-cf-origin-setup.sh` + `install-cf-csf-origin-lock.sh`，
一键部署时**不要**再单独跑这两个。

### `install-cf-origin-setup.sh`

```bash
sudo bash install-cf-origin-setup.sh           # 安装 + dry_run
sudo bash install-cf-origin-setup.sh --live    # 正式启用
sudo bash install-cf-origin-setup.sh --remove  # 卸载恢复原 access_log
sudo bash install-cf-origin-setup.sh --sites-only  # 新增站点后只补它的 access_log
sudo bash install-cf-origin-setup.sh --no-reload
```

安装两个文件：`vhosts.d/00-cf-origin-pre.conf`（geo + map + `log_format cs_cf`，必须
先于站点加载）+ `extra.d/zz-cf-origin-setup.conf`（UA 分类 + 限速）。不依赖 realip 模块。
改写各站点 `access_log`，`nginx -t` 失败时两个文件与站点配置一起回滚。

> CloudStick 的 `nginx.conf` 先 include `vhosts.d/*.conf` 再 include `extra.d/*.conf`，
> 所以 `log_format` 不能放 `extra.d`——否则 `nginx -t` 报 `unknown log format "cs_cf"`。
> 旧版本若踩到这个错，先 `--remove` 清理，再用新版本重装。

**新增网站后**：限速与 geo 是 http 级全局生效，不用重装；但新站点的 `access_log`
默认不带 `cs_cf`，日志第一列会变回 CF 节点 IP。跑
`sudo bash install-cf-origin-setup.sh --sites-only` 只补新站点的 access_log，
**不会**把已经 `--live` 的状态重置成 dry_run。若直接重跑完整脚本，必须带上相同的
`--live` 参数，否则限速会被悄悄切回观察期。想完全自动化就用下面的巡检脚本。

### `auto-fix-new-sites.sh`

```bash
sudo bash auto-fix-new-sites.sh --check              # 只报告哪些新站点待处理
sudo bash auto-fix-new-sites.sh --once               # 立即巡检并自动补齐
sudo bash auto-fix-new-sites.sh --install-cron 5     # 每 5 分钟自动巡检（推荐）
sudo bash auto-fix-new-sites.sh --remove-cron        # 卸载定时巡检
sudo bash auto-fix-new-sites.sh --status             # 查看 cron 与最近日志
sudo bash auto-fix-new-sites.sh --once --verbose     # 巡检并输出到屏幕
```

定时巡检只做一件事：扫描 `vhosts.d`，发现 `access_log` 没有 `cs_cf` 就调用
`install-cf-origin-setup.sh --sites-only`（幂等、不改 dry_run/live 状态、失败自动回滚）。
日志在 `/var/log/crowdsec-cloudstick/auto-sites.log`，用 `flock` 防止并发。
注意：全局配置必须先装好，巡检脚本才会动手。

### `install-cf-csf-origin-lock.sh`

```bash
sudo bash install-cf-csf-origin-lock.sh                              # 只读检查
sudo bash install-cf-csf-origin-lock.sh --apply                      # 应用
sudo bash install-cf-csf-origin-lock.sh --set-testing-off --apply    # TESTING=1 时
sudo bash install-cf-csf-origin-lock.sh --update                     # 刷新 CF IP 段
sudo bash install-cf-csf-origin-lock.sh --remove                     # 卸载
```

从 `TCP_IN`/`TCP6_IN` 删掉全局 80/443，在 `csf.allow` 写 44 条
`tcp|in|d=80|s=<CIDR>` / `d=443` 高级规则（IPv6 关闭时为 30 条）。
SSH、邮件等其他端口不受影响。自动备份，`csf -r` 失败回滚。

### `check-cloudflare-ip-ranges.sh`

```bash
sudo bash check-cloudflare-ip-ranges.sh            # 检查（只读）
sudo bash check-cloudflare-ip-ranges.sh --quiet    # 静默，适合 cron
sudo bash check-cloudflare-ip-ranges.sh --offline  # 不联网，用上次快照
sudo bash check-cloudflare-ip-ranges.sh --fix-csf  # 修复 CSF 规则
sudo bash check-cloudflare-ip-ranges.sh --fix-nginx  # 修复 nginx geo 配置
sudo bash check-cloudflare-ip-ranges.sh --fix      # 两者都修
```

退出码：`0` 一致 / `1` 有变化或修复失败 / `2` 获取解析失败。
快照目录 `/root/crowdsec-cloudstick/state/cloudflare-ips/`。

cron 示例（每周一 09:00）：

```bash
0 9 * * 1 /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --quiet || \
  echo "Cloudflare IP changed" | mail -s "CF IP changed" you@example.com
```

---

## E. 已废弃 ⛔

### `install-cloudflare-realip.sh`

需要 nginx 编译 `HttpRealipModule`，但 CloudStick 的 `/etc/nginx-cs` 没有该模块，安装会报
`unknown directive "set_real_ip_from"`。两台服务器都不要执行；
新服务器请用 `install-cf-origin-setup.sh`（geo + map 方案）。
保留此文件仅为历史记录。
