# 安装脚本组合方案

> 11 个脚本不是让你全跑一遍，而是按场景挑一套组合。本页给出**可直接照抄的命令清单**。
> 不知道选哪套？先回 [`00-START-HERE.md`](00-START-HERE.md) 用日志第一列判断服务器是否走 CF。

---

## 1. 先记住三条铁律

| # | 规则 |
|---|---|
| 1 | `install.sh` 是地基，**所有组合都先装它**（可 `--bouncer none` 只检测） |
| 2 | `install-nginx-rate-limit.sh`（不走 CF）与 `install-cf-origin-setup.sh`（走 CF）**二选一，绝不共存** |
| 3 | `install-cloudflare-realip.sh` **已废弃**，任何组合都不要加 |

一键脚本 `deploy-cf-origin-protection.sh` = `install-cf-origin-setup.sh` + `install-cf-csf-origin-lock.sh` + 验收。
所以用它时**不要**再单独跑那两个子脚本。

---

## 2. 脚本依赖关系

```
install.sh（地基：引擎+集合+采集+Bouncer）
   │
   ├─ 验证/诊断 ── verify.sh / diagnose.sh / test-scenarios.sh
   │
   ├─ 分析 ────── analyze-crawler-traffic.sh
   │
   ├─ 不走 CF ─── install-nginx-rate-limit.sh ──┐  互斥
   │                                            ├── 二选一
   └─ 走 CF ───── install-cf-origin-setup.sh ───┘
                     │
                     ├─ 可选加锁源站 ── install-cf-csf-origin-lock.sh
                     │
                     └─ 日常运维 ───── check-cloudflare-ip-ranges.sh

   deploy-cf-origin-protection.sh = 上面走 CF 的两个脚本打包 + 自动验收
```

---

## 3. 组合清单

### 组合 0 — 最小验证（先用 1~3 天确认场景不误报）

**适合**：刚上手、想先确认 CrowdSec 检测正常再谈封禁。

```bash
cd /root/crowdsec-cloudstick
sudo vi configs/whitelist-cloudstick.yaml       # 改白名单，防封自己
sudo bash scripts/install.sh --bouncer none      # 只检测，不装 Bouncer
sudo bash scripts/verify.sh                      # 自检
sudo bash scripts/test-scenarios.sh              # 离线验证 WordPress 场景
sudo cscli alerts list --since 24h               # 观察告警
```

观察 1~3 天无大量误报后，升级到组合 A 或 B/C：
```bash
sudo bash scripts/install.sh --bouncer nftables  # 补装 Bouncer 开始封禁
```

---

### 组合 A — 当前服务器（未走 CF）+ 爬虫限速

**适合**：你现在的服务器，日志第一列是真实 IP。

```bash
cd /root/crowdsec-cloudstick
sudo vi configs/whitelist-cloudstick.yaml
sudo bash scripts/install.sh --bouncer nftables
sudo bash scripts/verify.sh

# 先确认是否真有恶意扫描（499 / Meta / berqwp_queue）
sudo bash scripts/analyze-crawler-traffic.sh

# 装限速（dry_run 观察期，只记录不拦截）
sudo bash scripts/install-nginx-rate-limit.sh
# 观察 3 天：grep ' 429 ' 日志确认无误伤
sudo bash scripts/install-nginx-rate-limit.sh --live   # 正式启用 429
```

**不要加**：`install-cf-origin-setup.sh`、`install-cf-csf-origin-lock.sh`（这台没走 CF）。

---

### 组合 B — 走 CF 橙云，**不锁源站**（最小改动）

**适合**：只想解决"误封 CF 节点 + 限速失效"，暂时不想动 CSF、想保留直连调试能力。

```bash
cd /root/crowdsec-cloudstick
sudo vi configs/whitelist-cloudstick.yaml
sudo bash scripts/install.sh --bouncer nftables
sudo bash scripts/install-cf-origin-setup.sh       # 真实 IP 还原 + 限速（dry_run）

# 必做验证：第一列必须是真实 IP，不是 172.68.x.x 等 CF 节点
tail -n 5 /home/*/logs/*/nginx-cs/access.log | awk '{print $1}'
sudo bash scripts/verify.sh

# 观察 3 天无误伤
sudo bash scripts/install-cf-origin-setup.sh --live

# 定期同步 CF IP 段（关键！geo 列表过期可能误封新 CF 节点）
sudo bash scripts/check-cloudflare-ip-ranges.sh --quiet
```

**效果**：真实 IP 还原、防误封、按真实 IP 限速——全部正常。
**差别**：少了 CF 的 WAF/DDoS 边缘防护，攻击者知道源站 IP 可直连（但伪造头会被 geo 挡住，CrowdSec 仍能封他）。

> 脚本会同时装 `vhosts.d/00-cf-origin-pre.conf`（geo/map/log_format）与
> `extra.d/zz-cf-origin-setup.conf`（限速）。**两个文件缺一不可**：CloudStick 先加载
> `vhosts.d` 再加载 `extra.d`，`log_format` 放错位置会导致 `nginx -t` 报
> `unknown log format "cs_cf"`。若旧版本踩到该错误且已回滚，直接换新版重装即可。

> **新增网站后**：推荐一次装好自动巡检，之后不用管：
> `sudo bash scripts/auto-fix-new-sites.sh --install-cron 5`。
> 全局 geo / 限速不用重装，但新站点的 `access_log` 需要补 `cs_cf` 格式名，巡检脚本会自动做。
> 手动补则用 `sudo bash scripts/install-cf-origin-setup.sh --sites-only`（不改 dry_run/live 状态）；
> 直接重跑完整脚本则必须带 `--live`，否则会被重置回 dry_run。

---

### 组合 C — 走 CF 橙云 + 锁源站（完整防护，推荐新服务器）

**适合**：全新服务器走 CF 橙云，要完整防护。

```bash
cd /root/crowdsec-cloudstick
sudo vi configs/whitelist-cloudstick.yaml
sudo bash scripts/install.sh --bouncer nftables     # 地基

# 一键：真实 IP 还原 + 限速(dry_run) + CSF 锁源站 + 自动验收
sudo bash scripts/deploy-cf-origin-protection.sh     # 交互确认
# 或全自动：加 --yes

# 验收
sudo bash scripts/verify.sh
sudo bash scripts/deploy-cf-origin-protection.sh --verify
sudo csf -g 443 | head -20                          # 确认 CSF 规则

# 从非 CF 网络直连源站应被拒绝/超时（不是 200）
curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/

# 观察 3 天无误伤后正式启用 429
sudo bash scripts/install-cf-origin-setup.sh --live

# cron 每周同步 CF IP 段
sudo bash scripts/check-cloudflare-ip-ranges.sh --quiet
```

⚠️ 锁源站前确认有 VNC/救援模式；`TESTING="1"` 时一键脚本会自动关闭测试模式（否则规则 5 分钟后被清空）。

---

### 组合 D — 已有真实 IP 还原，只补锁源站

**适合**：组合 B 已上线，后来决定加 CF 边缘防护。

```bash
cd /root/crowdsec-cloudstick
sudo bash scripts/install-cf-csf-origin-lock.sh     # 先看会改什么（只读）
sudo bash scripts/install-cf-csf-origin-lock.sh --set-testing-off --apply
sudo csf -g 443 | head -20
curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/   # 应拒绝/超时
```

也可用一键脚本的 `--skip-realip`：
```bash
sudo bash scripts/deploy-cf-origin-protection.sh --skip-realip
```

---

### 组合 E — 纯诊断（只读，不改任何东西）

**适合**：出问题了要排查，或部署后想确认状态。

```bash
cd /root/crowdsec-cloudstick
sudo bash scripts/diagnose.sh                       # 采集/LAPI/Bouncer 排障
sudo bash scripts/verify.sh                         # 全链路自检
sudo bash scripts/test-scenarios.sh                 # 场景离线验证
sudo bash scripts/analyze-crawler-traffic.sh        # 499 / 爬虫 / Top IP 分析
sudo bash scripts/check-cloudflare-ip-ranges.sh     # CF IP 段一致性（走 CF 时）
```

---

### 组合 F — 回滚

```bash
cd /root/crowdsec-cloudstick

# 只撤限速（当前服务器）
sudo bash scripts/install-nginx-rate-limit.sh --remove

# 整套 CF 方案：先解 CSF，再还原 Nginx（顺序不能反）
sudo bash scripts/deploy-cf-origin-protection.sh --remove

# 或分步撤
sudo bash scripts/install-cf-csf-origin-lock.sh --remove
sudo bash scripts/install-cf-origin-setup.sh --remove

# 彻底卸载 CrowdSec（最后才做）
sudo systemctl disable --now crowdsec crowdsec-firewall-bouncer
sudo apt-get purge -y crowdsec crowdsec-firewall-bouncer-*
```

---

## 4. 场景 → 组合速查

| 你的情况 | 选哪套 |
|---|---|
| 刚上手，先看效果 | 组合 0 |
| 当前服务器（没走 CF） | 组合 A |
| 新服务器走 CF，暂不锁源站 | 组合 B |
| 新服务器走 CF，完整防护 | 组合 C |
| 已装真实 IP 还原，想补锁源站 | 组合 D |
| 出问题要排查 | 组合 E |
| 要撤销 | 组合 F |

---

## 5. 通用后续动作

无论哪套组合，部署后都建议：

```bash
# CF IP 段同步（走 CF 的必做，可 cron 每周）
sudo bash scripts/check-cloudflare-ip-ranges.sh --quiet

# CF 官方改段时自动修复（nginx geo + CSF 一起更新）
sudo bash scripts/check-cloudflare-ip-ranges.sh --fix

# 日常巡检
sudo cscli alerts list --since 24h
sudo cscli metrics show acquisition
```

走 CF 后 Web 层封禁请用 **Cloudflare Bouncer** 或 **WordPress 插件**；
nftables Bouncer 只对 SSH/邮件等直连端口有效，按真实 IP 封禁对 Web 流量不命中。
详见 `cloudflare-origin-setup.md` 第 4.1 节。
