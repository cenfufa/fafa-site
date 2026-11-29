# 从这里开始（脚本导航）

> 先读这一页。目录里有 **12 个脚本、12 个配置、10 篇文档**，但日常只用其中 4~6 个。
> 按下面的决策树找到你的场景，只执行对应脚本，**不要把所有脚本都跑一遍**。
>
> 📦 想要**可直接照抄的完整命令组合**（含观察期、锁/不锁源站、回滚）→ 看 [`00-COMBINATIONS.md`](00-COMBINATIONS.md)。

---

## 0. 部署到服务器

把压缩包解压后的 `crowdsec-cloudstick` 整个目录上传到 `/root/`，最终必须是：

```
/root/crowdsec-cloudstick/
├── scripts/     ← 12 个脚本
├── configs/     ← 12 个配置（含 CF 前置文件 nginx-cf-origin-pre.conf）
└── *.md         ← 文档
```

原因：`install-cf-origin-setup.sh` 和 `install-nginx-rate-limit.sh` 里的源文件路径写死为
`/root/crowdsec-cloudstick/configs/...`。放到别处需先批量替换路径（见 `COMMANDS.md` 开头）。

---

## 1. 决策树：我该跑哪些脚本？

**第一问：这台服务器的网站走了 Cloudflare 橙云代理吗？**

部署后看日志第一列即可判断：

```bash
tail -n 5 /home/*/logs/*/nginx-cs/access.log | awk '{print $1}'
```

| 第一列 | 含义 | 走法 |
|---|---|---|
| `172.68.x.x` / `173.245.x.x` / `162.158.x.x` / `108.162.x.x` | 走了 CF 且未还原，CrowdSec 会误封 CF 节点 | **路径 B** |
| 真实访客 IP（如 `119.8.115.98`、`2a03:2880::`） | 没走 CF，或真实 IP 还原已成功 | **路径 A** |

| 你的情况 | 走法 |
|---|---|
| 当前服务器（未走 CF） | [路径 A](#2-路径-a--当前服务器未走-cf) |
| 新服务器（走 CF 橙云） | [路径 B](#3-路径-b--新服务器cf-橙云) |
| 只是排查问题 / 看日志 | [路径 C](#4-路径-c--只读诊断不改任何东西) |
| CrowdSec 已装好，只想装 WordPress 插件 | `wordpress-bouncer-setup.md` |

---

## 2. 路径 A — 当前服务器（未走 CF）

```bash
cd /root/crowdsec-cloudstick

# 1) 必做：把示例 IP 换成你的真实办公/管理出口 IP，否则会封自己
sudo vi configs/whitelist-cloudstick.yaml

# 2) 主安装：引擎 + 集合 + 采集 + Bouncer（nftables 独立表，与 CSF 零冲突）
sudo bash scripts/install.sh --bouncer nftables

# 3) 自检：引擎 / 采集 / Bouncer / 决策全链路
sudo bash scripts/verify.sh

# 4) 可选：离线验证 WordPress 场景是否真的加载（红色解析器属正常）
sudo bash scripts/test-scenarios.sh

# 5) 观察 1~3 天，确认 cscli alerts list 无误报，再决定是否做爬虫限速
sudo cscli alerts list --since 24h
sudo bash scripts/analyze-crawler-traffic.sh            # 确认是不是真有恶意扫描
sudo bash scripts/install-nginx-rate-limit.sh           # 安装限速，dry_run 只记录不拦截
sudo bash scripts/install-nginx-rate-limit.sh --live    # 观察 3 天无误伤后正式启用 429
```

**注意**：路径 A 的限速脚本 `install-nginx-rate-limit.sh` 与路径 B 的
`install-cf-origin-setup.sh` **互斥**，只能装一个。

---

## 3. 路径 B — 新服务器（CF 橙云）

```bash
cd /root/crowdsec-cloudstick

# 1) 必做：改白名单
sudo vi configs/whitelist-cloudstick.yaml

# 2) 先装 CrowdSec 引擎（Bouncer 仍保留，用于防 SSH 爆破等直连流量）
sudo bash scripts/install.sh --bouncer nftables

# 3) ★ 一键部署（完整方案）：真实 IP 还原 + 限速 + CSF 锁源站 + 自动验收
sudo bash scripts/deploy-cf-origin-protection.sh          # 交互确认
sudo bash scripts/deploy-cf-origin-protection.sh --yes    # 或不询问全自动
#   —— 若【不锁源站】，跳过本步，改跑：sudo bash scripts/install-cf-origin-setup.sh
#      它靠 geo $remote_addr 防伪造头，不锁源站也能正常还原 IP、不误封 CF 节点、限速按真实 IP 分桶；
#      区别只是少了 CF 的 WAF/DDoS 边缘防护。详见 00-COMBINATIONS.md 组合 B。

# 4) 验收
sudo bash scripts/verify.sh
sudo bash scripts/deploy-cf-origin-protection.sh --verify

# 5) 观察 3 天无误伤后，正式启用 429 拦截
sudo bash scripts/install-cf-origin-setup.sh --live

# 6) CF 官方 IP 段变动时自动同步（可放进 cron，每周一次）
sudo bash scripts/check-cloudflare-ip-ranges.sh --quiet
```

**走 CF 后必须知道的一件事**：Web 请求到源站的源 IP 是 CF 节点，
nftables Bouncer 按真实 IP 封禁**对 Web 无效**（只管 SSH 等直连端口）。
Web 层封禁请改用 **Cloudflare Bouncer** 或 **WordPress 插件**；
绝不能用 CSF 去封真实访客 IP——CSF 看到的只是 CF 节点。
详见 `cloudflare-origin-setup.md` 第 4.1 节。

**回滚顺序**：先解 CSF，再还原 Nginx：

```bash
sudo bash scripts/deploy-cf-origin-protection.sh --remove
```

---

## 4. 路径 C — 只读诊断（不改任何东西）

| 脚本 | 什么时候用 |
|---|---|
| `scripts/diagnose.sh` | 采集不到日志 / Bouncer 连不上 / 决策不生效，按顺序排查 |
| `scripts/test-scenarios.sh` | 想确认某个 WordPress 场景是否真的加载，离线推演不产生封禁 |
| `scripts/analyze-crawler-traffic.sh` | 统计 499、Meta 段、berqwp_queue、UA 分布、Top IP |

```bash
sudo bash scripts/diagnose.sh
sudo bash scripts/test-scenarios.sh
sudo bash scripts/analyze-crawler-traffic.sh /home/<用户>/logs/<站点>/nginx-cs/access.log 1000
```

---

## 5. 脚本速查（按分组）

### A. 核心（所有场景）

| 脚本 | 用途 |
|---|---|
| `install.sh` | 引擎 + 集合 + 采集 + Bouncer 主安装，`--bouncer nftables\|ipset\|none` |
| `verify.sh` | 部署后自检 |
| `diagnose.sh` | 只读排障 |
| `test-scenarios.sh` | 离线验证场景是否加载 |

### B. 爬虫分析（只读）

| 脚本 | 用途 |
|---|---|
| `analyze-crawler-traffic.sh` | 分析 499 / Meta / berqwp_queue / UA / Top IP |

### C. 限速 — 当前服务器（未走 CF）

| 脚本 | 状态 | 说明 |
|---|---|---|
| `install-nginx-rate-limit.sh` | ✅ 用 | dry_run / live / remove；与路径 B 的限速互斥 |

### D. CF 橙云专用（新服务器）

| 脚本 | 状态 | 说明 |
|---|---|---|
| `deploy-cf-origin-protection.sh` | ★ 推荐入口 | 一键串联真实 IP + 限速 + CSF 锁源站 + 验收 |
| `install-cf-origin-setup.sh` | ✅ 用 | 真实 IP 还原 + 限速，被上一脚本调用 |
| `install-cf-csf-origin-lock.sh` | ✅ 用 | CSF 锁源站，被上一脚本调用 |
| `check-cloudflare-ip-ranges.sh` | ✅ 运维 | IP 段漂移检查，支持 cron / 自动修复 |
| `auto-fix-new-sites.sh` | ★ 推荐运维 | 新站点自动补 `cs_cf`；`--install-cron 5` 后不用再手动跑 |

### E. 已废弃（保留仅供参考，**不要执行**）

| 脚本 | 原因 |
|---|---|
| `install-cloudflare-realip.sh` | 需要 nginx realip 模块，CloudStick 的 `/etc/nginx-cs` 没有编译；新服务器请用路径 B 的 geo + map 方案 |

---

## 6. 互斥与废弃（别踩）

1. `install-nginx-rate-limit.sh`（路径 A）与 `install-cf-origin-setup.sh`（路径 B）**互斥**，同装会重复限速。
2. `install-cloudflare-realip.sh` **已废弃**，两台机器都不要执行。
3. `scripts/deploy-cf-origin-protection.sh` 已包含 `install-cf-origin-setup.sh` +
   `install-cf-csf-origin-lock.sh`，一键部署时**不要**再单独跑这两个。
4. 命令里的 `.../` 是省略写法，必须写完整路径；`tail -5` 要写成 `tail -n 5`。
5. 限速脚本固定放 `/etc/nginx-cs/extra.d/`（`nginx.conf` 里 `conf.d/*/*.conf` 是两层目录）。

---

## 7. 文档地图

| 文档 | 内容 |
|---|---|
| `README.md` | 总说明、端口、手工分步、验证、回滚 |
| `COMMANDS.md` | 全部脚本的逐条命令与备注 |
| `DEPLOY-FROM-SCRATCH.md` | 从头部署的完整流程（含一夜观察期） |
| `00-START-HERE.md` | 本页：场景导航 |
| `00-COMBINATIONS.md` | ★ 脚本组合方案：6 套可直接照抄的命令清单 + 回滚 |
| `scripts/README.md` | 11 个脚本的索引表 |
| `cloudflare-origin-setup.md` | ★ CF 橙云方案必读 |
| `seo-geo-rate-limit.md` | SEO/GEO 友好的三层爬虫治理 |
| `crawler-mitigation.md` | 499 / 恶意扫描诊断与治理 |
| `log-analysis.md` | 你提供的日志样本分析结论 |
| `wordpress-bouncer-setup.md` | WordPress 端 Bouncer 插件配置 |
