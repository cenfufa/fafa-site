# 全部脚本安装指令（逐条带备注）

## ⚠️ 两个容易踩的坑（实测）

```bash
# 坑 1：命令里的 "..." 是省略写法，必须换成完整路径，否则报 No such file or directory
#   错误：sudo bash .../install-nginx-rate-limit.sh --live
#   正确：sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh --live
#   若已 cd 进 scripts 目录，可直接：sudo bash install-nginx-rate-limit.sh --live

# 坑 2：tail 的旧写法在本机报错 "option used in invalid context -- 5"
#   错误：tail -5 file
#   正确：tail -n 5 file
```

## ✅ 实测确认 + 新服务器 CF 方案（重要）

**当前服务器**（未走 CF）：配置里没有任何 `real_ip` 指令，nginx 未编译 realip 模块，日志第一列是真实 IP → 是**没走 CF 代理**而非 Real IP 设置的功劳。这台机器继续用原来的限速方案即可。

**新服务器**（走 CF 橙云代理，已确认）：第一列会变成 CF 节点 IP，会导致 **CrowdSec 误封 CF 节点 = 全站瘫痪** + **限速失效**。必须使用新方案：

```bash
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh           # 安装 + dry_run（不装旧的 install-nginx-rate-limit.sh）
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh --live    # 观察 3 天无误伤后正式启用
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh --remove  # 卸载
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh --sites-only  # 新增网站后只补它的 access_log（不改 dry_run/live 状态）
sudo bash /root/crowdsec-cloudstick/scripts/auto-fix-new-sites.sh --install-cron 5   # ★ 自动巡检新站点，之后不用手动补
```

该方案不依赖 realip 模块，用 geo + map 还原真实 IP 并写进日志第一列，同时改写各站点 `access_log` 用新格式，失败自动回滚。脚本一次装两个文件：`vhosts.d/00-cf-origin-pre.conf`（geo/map/log_format，必须先于站点加载）与 `extra.d/zz-cf-origin-setup.conf`（限速）——CloudStick 的 `nginx.conf` 先 include `vhosts.d` 后 include `extra.d`，`log_format` 放错位置会报 `unknown log format "cs_cf"`。完整说明见 `cloudflare-origin-setup.md`。**同时强烈建议用 CSF 把源站 80/443 锁成只有 CF 能访问**（见下面 7.6 节；不锁也能还原真实 IP，但会失去 CF 边缘 WAF/DDoS 防护）。

其他实测结论：
- **限速配置固定放 `extra.d`**：`nginx.conf` 里 `conf.d/*/*.conf` 是两层子目录、`extra.d/*.conf` 才是一层。
- **限速脚本已修好**：新增从 `/run/nginx-cs.pid` 反推 nginx 二进制，解决 `--live` 报 `/usr/sbin/nginx: No such file`。**重新上传脚本再执行**。
- **验证限速要带 UA**：旧站点有 `if ($http_user_agent ~* (curl|...)) { return 403; }`（据说后续会删），直接 `curl` 会被 403；用 `curl -A "Googlebot" ...` 才能测到限速结果。

判断站点是否走 CF（在**新服务器部署后**执行）：

```bash
tail -n 5 /home/*/logs/*/nginx-cs/access.log | awk '{print $1}'
# 真实客户端 IP（如 2a03:2880::、119.8.115.98）→ 没走 CF 或真实 IP 还原成功
# 172.68.x.x / 173.245.x.x → 走了 CF 且未还原，CrowdSec 会误封，必须装新方案
```

---

> 统一约定：把整个 `crowdsec-cloudstick` 目录上传到服务器的 `/root/crowdsec-cloudstick`。
> 其中两个 Nginx 脚本里的源文件路径写死为 `/root/crowdsec-cloudstick/configs/...`，
> **目录必须放在这个位置**；若放到别处，先用 `sed -i 's#/root/crowdsec-cloudstick#你的路径#g' 脚本名` 改路径。
> 所有命令均以 root 执行（每条前面都有 `sudo`，或先 `sudo -i` 进入 root 后去掉 `sudo`）。

---

## 0. 部署前必做：改白名单（防止封自己）

```bash
# 把示例 IP 换成你的真实办公/管理出口 IP，否则会把自己的管理端封掉
sudo vi /root/crowdsec-cloudstick/configs/whitelist-cloudstick.yaml
```

---

## 1. 主部署：CrowdSec 引擎 + 采集 + 集合 + Bouncer

```bash
# 1.1 观察期模式（推荐先跑这个）：装引擎/采集/规则，但【不装 Bouncer、不封禁】
#     跑 1~3 天看 cscli alerts list 是否误报，确认后再装 Bouncer
sudo bash /root/crowdsec-cloudstick/scripts/install.sh --bouncer none

# 1.2 正式封禁模式（推荐）：装 nftables 独立表，与 CSF 防火墙零冲突
#     —— 如果你已经跑过 1.1，直接执行这一条即可（脚本会补齐 Bouncer）
sudo bash /root/crowdsec-cloudstick/scripts/install.sh --bouncer nftables

# 1.3 备选 A：自动判断用 nftables 还是 ipset（不确定环境时用）
sudo bash /root/crowdsec-cloudstick/scripts/install.sh --bouncer auto

# 1.4 备选 B：ipset set-only 模式，通过 csfpost 钩子在 CSF 重启后重建规则
#     适合想在 CSF 里看到封禁、且面板会频繁重载 CSF 的场景
sudo bash /root/crowdsec-cloudstick/scripts/install.sh --bouncer ipset
```

> 四选一即可，**不要重复执行不同模式**。你目前已完成 1.2（nftables 已生效）。

---

## 2. 部署后自检

```bash
# 引擎状态 / 采集是否读到 nginx-cs 日志 / 集合 / Bouncer / 决策 / nft 规则 / 日志回放
sudo bash /root/crowdsec-cloudstick/scripts/verify.sh
```

---

## 3. 排障（只读，不做任何修改）

```bash
# 采集配置、crowdsec.log 线索、LAPI 健康、Bouncer 日志
# 采集不到日志、Bouncer 连不上 8080 时用
sudo bash /root/crowdsec-cloudstick/scripts/diagnose.sh
```

---

## 4. WordPress / Web 场景离线自检

```bash
# 合成 wp-login/xmlrpc/敏感文件/用户枚举日志，用 cscli explain 验证场景是否加载
# 不写真实日志、不产生封禁 —— 输出看 [OK] / [MISS]
sudo bash /root/crowdsec-cloudstick/scripts/test-scenarios.sh
```

---

## 5. 爬虫流量分析（只读）

```bash
# 5.1 分析默认站点日志（脚本里写死 honorisk 站点），统计 499/UA 分布/Top IP
sudo bash /root/crowdsec-cloudstick/scripts/analyze-crawler-traffic.sh

# 5.2 指定日志文件 + 只取最近 500 行
sudo bash /root/crowdsec-cloudstick/scripts/analyze-crawler-traffic.sh \
  /home/userlbgs18/logs/honorisk/nginx-cs/access.log 500
```

---

## 6. 爬虫限速（Nginx limit_req，安装在 /etc/nginx-cs）

```bash
# 6.1 安装 + 观察期（dry_run on：只记录 429 日志，不真的拦截）
sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh

# 6.2 正式启用拦截（去掉 dry_run）—— 观察 3 天确认无误伤后再执行
sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh --live

# 6.3 卸载限速配置
sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh --remove

# 6.4 只写文件 + nginx -t，不 reload（想自己控制 reload 时用）
sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh --no-reload
```

> 脚本会自动判断 `conf.d` / `extra.d`、备份原文件、`nginx -t` 失败自动回滚。

---

## 7. Cloudflare Real IP（备用；当前 CloudStick nginx 未编译 realip 模块，装不了）

> 走 CF 的新服务器请改用下面 **7.5 节**方案，不要用本节（依赖 realip 模块）。

```bash
# 7.0 安装前必须确认 nginx 编译了 realip 模块（无输出则不能装，nginx -t 会报错）
nginx -V 2>&1 | grep -o with-http_realip_module

# 7.1 安装（官方 15 IPv4 + 7 IPv6 段，自动备份 + nginx -t 失败回滚）
sudo bash /root/crowdsec-cloudstick/scripts/install-cloudflare-realip.sh

# 7.2 卸载
sudo bash /root/crowdsec-cloudstick/scripts/install-cloudflare-realip.sh --remove

# 7.3 只写文件 + nginx -t，不 reload
sudo bash /root/crowdsec-cloudstick/scripts/install-cloudflare-realip.sh --no-reload
```

> **本节的 realip 方案装完必须限制源站只接受 CF 流量**——它无条件信任 `CF-Connecting-IP`，伪造头可绕过限速和 CrowdSec 封禁。
> 验证：`curl -k -H 'Host: 你的域名' -H 'CF-Connecting-IP: 8.8.8.8' https://源站IP/ -o /dev/null -w '%{http_code}\n'`，期望 403。
> （注意：本节 realip 方案当前 CloudStick 装不了，实际用的是下面 7.5 节的 geo+map 方案；对 geo+map 来说锁源站是强烈建议而非生效前提，详见 7.5.3。）

---

## 7.5 ★ 新服务器走 CF 橙云代理：真实 IP 还原（不依赖 realip 模块）

```bash
# 7.5.1 安装（dry_run 观察期：只记日志不拦截）
#   自动改写各站点 access_log 用 cs_cf 格式，让日志第一列是真实 IP
#   —— 这是防止 CrowdSec 误封 CF 节点、限速按真实 IP 分桶的关键
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh

# 7.5.2 【必须】验证日志第一列是真实 IP，不是 172.68.x.x 等 CF 节点
tail -n 5 /home/*/logs/*/nginx-cs/access.log | awk '{print $1}'

# 7.5.3 【强烈建议，非脚本生效前提】用 CSF 把 80/443 锁成只有 CF 官方段能访问（详见 7.6）
#   说明：本方案靠 geo $remote_addr 防伪造头，不锁源站也能正常还原真实 IP、不误封 CF 节点、限速按真实 IP 分桶。
#   锁源站防的是「直连绕过 CF 的 WAF/DDoS 边缘防护」与「geo 列表过期时误封新 CF 节点」。
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --set-testing-off --apply
#   验证规则存在 + 直连源站应被拒绝/超时（不是 200）
sudo csf -g 443 | head -20
curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/

# 7.5.4 验证 CrowdSec 采集到 nginx-cs 日志
sudo cscli metrics show acquisition

# 7.5.5 观察 3 天确认无误伤，再正式启用 429 拦截
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh --live

# 7.5.6 卸载（自动恢复安装前的 access_log）
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh --remove

# 注意：走 CF 的服务器【不要】同时装第 6 节 install-nginx-rate-limit.sh，二者冲突。
```

---

## 7.6 ★ 用 CSF 把源站锁成「只有 Cloudflare 能访问」（CloudStick 自带 CSF）

原理：从 `TCP_IN` / `TCP6_IN` 删除全局 80/443，只在 `csf.allow` 里用高级规则
`tcp|in|d=80|s=CF段` / `tcp|in|d=443|s=CF段` 放行。SSH、邮件等其他端口不受影响。

```bash
# 7.6.1 只读检查（默认，不改文件）：会打印 TESTING、TCP_IN、将生成的规则条数
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh

# 7.6.2 应用。若输出 TESTING="1"，必须带 --set-testing-off，否则 CSF 每 5 分钟清空规则
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --set-testing-off --apply
# 若已在面板关闭测试模式，直接：
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --apply

# 7.6.3 验证规则落地
sudo csf -g 443 | head -20
grep -A5 'BEGIN crowdsec-cloudstick CF origin lock' /etc/csf/csf.allow | head -6

# 7.6.4 验证源站确实锁死（从非 CF 网络执行，应连接被拒绝/超时，不是 200）
curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/
curl -kI --connect-timeout 5 --resolve 你的域名:443:源站IP https://你的域名/
# 经过 CF 的域名访问必须仍是 200
curl -sI https://你的域名/ | head -n 1

# 7.6.5 Cloudflare 官方 IP 段变动后刷新规则（不重改 csf.conf）
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --update

# 7.6.6 回滚：移除规则块并恢复 TCP_IN/TCP6_IN 的 80/443
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --remove

# 若锁错后自己被挡在外面：用 VNC/救援模式执行 --remove，或临时 sudo csf -x 停用 CSF
```

> 不要使用 `ALLOWIN` 或 `csf.allow` 的普通 IP 行去放行 CF 段——那等于把 SSH 也开放给所有 CF IP。
> 手工配置样例见 `configs/csf-cf-origin-allow.txt`，但推荐用脚本（自动更新官方列表）。
> 注意：走 CF 后 nftables Bouncer 只对 SSH 等直连端口有效，Web 层封禁请用 Cloudflare Bouncer
> 或 WordPress 插件，**绝不能封 CF 节点 IP**。详见 `cloudflare-origin-setup.md` 第 4.1 节。

---

## 7.7 自动检查 Cloudflare IP 段是否变化

```bash
# 7.7.1 只读检查：对比官方列表 vs CSF 托管规则 vs nginx geo 块，并保存快照
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh

# 7.7.2 静默模式：有变化才输出，适合 cron
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --quiet

# 7.7.3 离线模式：用上次快照作基准（不联网）
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --offline

# 7.7.4 自动修复（先确认变化内容，再执行）
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --fix-csf    # 更新 CSF
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --fix-nginx  # 更新 nginx geo
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --fix       # 两者都更新

# 7.7.5 cron 示例：每周一 09:00 检查，有变化发邮件
sudo crontab -e
# 0 9 * * 1 /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --quiet || \
#   echo "Cloudflare IP changed" | mail -s "CF IP changed" you@example.com
```

退出码：`0` 一致 / `1` 有变化或修复失败 / `2` 获取或解析失败。
快照目录：`/root/crowdsec-cloudstick/state/cloudflare-ips/`。
`--fix-nginx` 会同时更新服务器上的源配置和部署文件，`nginx -t` 失败自动回滚。

---

## 7.8 ★ 一键自动化部署源站 CF 专属保护

```bash
# 7.8.1 交互确认后部署：真实 IP 还原 + 限速(dry_run) + CSF 锁源站 + 自动验收
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh

# 7.8.2 全自动、不询问（自动化环境推荐）
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --yes

# 7.8.3 全自动并直接启用 429（默认建议先观察 3 天，不要跳过）
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --yes --live

# 7.8.4 已装真实 IP 还原，只补 CSF 锁源站
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --yes --skip-realip

# 7.8.5 只验收 / 一键回滚（回滚顺序：先解 CSF，再还原 Nginx）
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --verify
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --remove

# 7.8.6 若脚本判断站点没走 CF 但实际要走，可强制继续（谨慎）
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --yes --force
```

预检：日志第一列必须出现 CF 节点 IP、CSF 必须可用，否则拒绝部署。
自动验收：日志首列非 CF 节点 / CSF 443 规则 ≥22 条 / CF IP 段一致 / CrowdSec 采集到 nginx-cs。
顶层备份在 `/root/crowdsec-cloudstick/backups/cf-origin-auto-<时间戳>/`。

---

## 8. robots.txt（不是脚本，用 cp 部署）

```bash
# 8.1 部署修正版 robots.txt（把「你的站点根目录」换成实际路径，如 /home/userlbgs18/honorisk/public）
#     注意：若启用了 Cloudflare 托管 robots.txt，要在 CF 面板改，否则源站改动会被覆盖
sudo cp /root/crowdsec-cloudstick/configs/robots-seo-geo.txt /你的站点根目录/robots.txt

# 8.2 验证线上 robots.txt
curl -s https://你的域名/robots.txt | grep -E 'User-agent|Disallow|Allow'
```

---

## 9. wpbot 限速桶生效（在站点配置里加引用，不是脚本）

```bash
# 9.1 编辑目标站点配置（在 /etc/nginx-cs/vhosts.d/ 下）
sudo vi /etc/nginx-cs/vhosts.d/你的站点.conf

# 9.2 在 location ~ \.php$ 里加入（burst=30 避免误伤真实访客）：
#       limit_req zone=wpbot burst=30 nodelay;
#       limit_req_status 429;
#     或只保护登录，在 location = /wp-login.php 里加：
#       limit_req zone=wpbot burst=5 nodelay;

# 9.3 校验并 reload
sudo nginx -t && sudo systemctl reload nginx
```

---

## 10. 常用手工验证命令（非脚本）

```bash
sudo crowdsec -t                          # 配置语法校验（改完任何 crowdsec 配置都先跑）
sudo systemctl restart crowdsec           # 重启引擎（改采集/场景/profile 后）
cscli metrics show acquisition            # 采集是否读到 /home/*/logs/*/nginx-cs/*
cscli bouncers list                       # Bouncer 注册状态
cscli decisions list                      # 当前封禁决策
cscli alerts list --since 24h             # 最近 24h 告警（观察期误判用）
sudo nft list ruleset | grep -A6 crowdsec # nftables 封禁规则是否落地
sudo grep ' 429 ' /home/*/logs/*/nginx-cs/access.log | head   # 限速是否真的返回 429
curl -s http://127.0.0.1:8080/health      # LAPI 健康检查（预期 200 ok）
```

---

## 你现在的状态（2026-11-28）

- 当前服务器（未走 CF）已完成：1.2 主部署（nftables）、2 自检、4 场景自检（红色解析器属正常）、删除多余 bouncer。
- 当前服务器待执行：6.1 限速观察期 → 6.2 正式启用；8.1 robots.txt；9.2 wpbot 引用。
- 新服务器（走 CF 橙云）流程：第 0~2 节 + 阶段 3 → 7.5 真实 IP 还原 → **7.6 用 CSF 锁源站** → 8 robots.txt。
  不要执行 7.0/7.1（无 realip 模块），也不要执行第 6 节（与 7.5 冲突）。
- 观察期建议：先 `--bouncer none` / `dry_run on` 跑 1~3 天，看 `cscli alerts list` 和 429 日志，确认无误伤再正式封禁。
