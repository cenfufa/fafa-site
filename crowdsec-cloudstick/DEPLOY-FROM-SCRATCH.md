# 从零开始：CloudStick + CrowdSec + Nginx 限速 完整安装流程

适用环境：CloudStick 面板服务器（Debian/Ubuntu）、自带 CSF 防火墙、Nginx 在 `/etc/nginx-cs`、每站日志在 `/home/<用户名>/logs/<站点>/nginx-cs/`。
目标：防 WordPress 爆破、恶意扫描、爬虫过量访问，同时保留 SEO/GEO 收录与 AI 引用。

> 全程 root 执行。每条命令都带备注说明「做什么」和「为什么」。
> 顺序不能随意调换：先观察、后封禁；先 Real IP、后限速。
>
> **新服务器想全自动完成阶段 4N 的全部动作**，可直接用一条命令（等价于下面 4N.1~4N.4 + 验收）：
> `sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --yes`
> 它会预检是否真走 CF、依次装真实 IP 还原/限速与 CSF 锁源站，并在结束时自动验收；
> 如需回滚用 `--remove`，只检查用 `--verify`。手动逐步部署请继续读下面的阶段流程。

---

## 阶段 0：部署前准备（必做，跳过有封死自己的风险）

**0.1 保留非 SSH 登录途径**

```bash
# 在云厂商控制台确认 VNC / 救援模式可用。封错 IP 时 SSH 会被断，这是唯一的救回手段。
```

**0.2 确认你的真实出口 IP**

```bash
# 从你平时管理服务器的网络访问 https://ifconfig.me ，记下 IPv4。
# 这个 IP 要写进白名单，否则后台管理请求触发规则会把自己封掉。
```

**0.3 判断站点是否经过 Cloudflare 代理**

```bash
# 看日志第一列：
tail -n 5 /home/*/logs/*/nginx-cs/access.log | awk '{print $1}'
# 若是 172.68.x.x / 173.245.x.x 等 CF 节点 → 走了 CF，后面阶段 4N 的真实 IP 还原必须装
# 若是真实访客 IP（如你之前日志里的 2a03:2880::、119.8.115.98）→ 未走 CF，可跳过 Real IP
```

**0.4 备份现有配置**

```bash
sudo mkdir -p /root/backup-before-crowdsec
sudo cp -a /etc/nginx-cs/nginx.conf /etc/nginx-cs/conf.d /etc/nginx-cs/vhosts.d /root/backup-before-crowdsec/ 2>/dev/null || true
sudo cp -a /etc/crowdsec /root/backup-before-crowdsec/crowdsec-config 2>/dev/null || true
# 面板升级或改错时可据此恢复
```

---

## 阶段 1：上传文件并改白名单

```bash
# 1.1 把整个 crowdsec-cloudstick 目录上传到 /root/crowdsec-cloudstick
#     （两个 Nginx 脚本的源路径写死在这里，不能放别处）
#     本地执行示例：scp -r crowdsec-cloudstick root@你的服务器:/root/

# 1.2 改白名单：把示例 IP 换成 0.2 记下的真实出口 IP
sudo vi /root/crowdsec-cloudstick/configs/whitelist-cloudstick.yaml
# 把 "203.0.113.2" 改成你的 IP；127.0.0.0/8 与 ::1/128 保留

# 1.3 确认文件齐全
ls /root/crowdsec-cloudstick/scripts/ /root/crowdsec-cloudstick/configs/
```

---

## 阶段 2：安装 CrowdSec 引擎（先观察，不封禁）

```bash
# 2.1 观察期安装：引擎 + 采集 + 官方集合 + 补充场景，但不装 Bouncer（不会封任何 IP）
sudo bash /root/crowdsec-cloudstick/scripts/install.sh --bouncer none

# 2.2 确认采集真的读到了 CloudStick 日志（关键验收点）
sudo cscli metrics show acquisition
# 必须出现 file:/home/*/logs/*/nginx-cs/access.log 且 Lines read / parsed 有数字
# 若没有 → 执行 sudo bash /root/crowdsec-cloudstick/scripts/diagnose.sh 排查

# 2.3 WordPress 场景自检（确认规则真的加载）
sudo bash /root/crowdsec-cloudstick/scripts/test-scenarios.sh
# 输出应为 [OK]；若 [MISS] 检查 sudo cscli collections list | grep wordpress
```

> **观察 1~3 天**，期间用 `cscli alerts list --since 24h` 看告警。
> 重点确认：没有大量误报（如把 BerqWP 预热、合法爬虫当攻击）。

---

## 阶段 3：启用封禁（Bouncer）

```bash
# 3.1 装 nftables 独立表 Bouncer（与 CSF 零冲突，推荐）
sudo bash /root/crowdsec-cloudstick/scripts/install.sh --bouncer nftables

# 3.2 完整自检
sudo bash /root/crowdsec-cloudstick/scripts/verify.sh
# 验收点：
#   - 引擎 active
#   - 采集有 nginx-cs 日志
#   - Bouncer 有 Last API pull 时间
#   - nft list ruleset 出现 crowdsec / crowdsec6 表和 drop 规则

# 3.3 确认实际封禁链路（等出现决策后）
sudo cscli decisions list
sudo nft list ruleset | grep -A6 crowdsec
```

> 备选：若要在 CSF 里看到封禁，改用 `install.sh --bouncer ipset`（会加 csfpost 钩子，CSF 重启后重建规则）。

---

## 阶段 4：真实 IP 处理（当前服务器跳过；新服务器走 CF 必做）

> **当前服务器**：配置里没有任何 `real_ip` 指令、nginx 未编译 realip 模块，日志第一列本来就是真实 IP
> （`2a03:2880::`、`119.8.115.98`）——是**没走 CF 代理**而非 Real IP 设置的功劳。**本阶段整段跳过**。
>
> **新服务器（走 CF 橙云代理，已确认）**：第一列会变成 CF 节点 IP，导致 **CrowdSec 误封 CF 节点 = 全站瘫痪**
> + **限速失效**（所有人共用一个桶）。必须用不依赖 realip 模块的方案：
>
> ```bash
> # 4N.1 安装真实 IP 还原 + 限速（dry_run 观察期）
> sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh
>
> # 4N.2 【必须】验证第一列是真实 IP，不是 172.68.x.x / 173.245.x.x
> tail -n 5 /home/*/logs/*/nginx-cs/access.log | awk '{print $1}'
>
> # 4N.3 【强烈建议，非脚本生效前提】用 CloudStick 自带 CSF 把源站 80/443 锁成只有 CF 能访问
> #       说明：geo+map 方案靠 $remote_addr 防伪造头，不锁源站也能还原真实 IP、不误封 CF 节点、限速正常；
> #       锁源站是为了防直连绕过 CF 的 WAF/DDoS 边缘防护，以及 geo 列表过期时误封新 CF 节点。
> #       先看会改什么（只读）
> sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh
> #       若输出 TESTING="1"，必须加 --set-testing-off（否则规则 5 分钟后被清空）
> sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --set-testing-off --apply
> #       验证规则 + 从非 CF 网络直连源站应被拒绝/超时
> sudo csf -g 443 | head -20
> curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/
>
> # 4N.4 观察 3 天无误伤后正式启用限速
> sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh --live
>
> # 4N.5 【推荐】新站点自动补 cs_cf（每 5 分钟巡检一次），以后加站不用再手动跑
> sudo bash /root/crowdsec-cloudstick/scripts/auto-fix-new-sites.sh --install-cron 5
> ```
>
> 走 CF 的新服务器**不要**执行下面的 4.1~4.4（依赖 realip 模块，装不了），也**不要**在阶段 5 装
> `install-nginx-rate-limit.sh`（与 4N.1 冲突，4N.1 已包含限速）。完整说明见 `cloudflare-origin-setup.md`。
>
> **Bouncer 注意**：阶段 3 装的 nftables Bouncer 保留，但只对 SSH/邮件等直连端口有效；
> 走 CF 的 Web 请求源 IP 是 CF 节点，内核层按真实 IP 封禁不会命中。Web 层封禁请改用
> CrowdSec Cloudflare Bouncer 或 `wordpress-bouncer-setup.md` 的 WordPress 插件。
> **绝不能封 CF 节点 IP**，否则该节点背后的全部访客都会被拦。详见 `cloudflare-origin-setup.md` 第 4.1 节。

```bash
# 4.1 先确认 nginx 编译了 realip 模块（无输出 → 按上面说明判断是否跳过本阶段）
nginx -V 2>&1 | grep -o with-http_realip_module

# 4.2 安装（官方 15 IPv4 + 7 IPv6 段，自动备份、nginx -t 失败回滚）
sudo bash /root/crowdsec-cloudstick/scripts/install-cloudflare-realip.sh

# 4.3 验证日志第一列已变成真实 IP
tail -n 5 /home/*/logs/*/nginx-cs/access.log

# 4.4 【本节 realip 方案必须】限制源站只接受 CF 流量，否则伪造 CF-Connecting-IP 可绕过封禁
#     （注意：本节 realip 当前 CloudStick 装不了；实际用的 4N 节 geo+map 方案里锁源站是强烈建议而非生效前提）
#     首选：CloudStick 自带 CSF —— sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --apply
#     云防火墙/安全组可同时做（双保险）
#     验证：从非 CF 网络直连源站应被拒绝/超时，返回 200 说明源站可被直连绕过
curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/
```

> nginx 层的来源限制写法见 `seo-geo-rate-limit.md` 第 2.5 节。若只有部分站点走 CF，按 server 块逐个加，不要全局加。

---

## 阶段 5：爬虫限速（Nginx limit_req）

```bash
# 5.1 安装 + dry_run 观察期（只记录超限日志，不真的拦截）
sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh
# 实测：配置固定装到 /etc/nginx-cs/extra.d/zz-crawler-rate-limit.conf
#   （conf.d 是 */*.conf 两层子目录，顶层放文件不会生效；extra.d 才是一层 include）
# 脚本从 /run/nginx-cs.pid 反推 nginx 二进制，备份、nginx -t 失败自动回滚

# 5.2 验证 UA 分流
curl -A "Googlebot" -o /dev/null -w 'Googlebot: %{http_code}\n' https://你的域名/   # 期望 200
for i in $(seq 1 8); do curl -s -A "GPTBot" -o /dev/null -w '%{http_code} ' https://你的域名/; done; echo
# 观察期全部 200，只记日志不拦截

# 5.3 观察 3 天，确认 429 只落在训练/工具爬虫上
sudo grep ' 429 ' /home/*/logs/*/nginx-cs/access.log | head -30

# 5.4 无误伤后正式启用拦截
sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh --live
```

**5.5 wpbot 桶生效（可选，需手动加引用）**

```bash
sudo vi /etc/nginx-cs/vhosts.d/你的站点.conf
# 在 location ~ \.php$ 内加： limit_req zone=wpbot burst=30 nodelay;
# 或只在 location = /wp-login.php 内加： limit_req zone=wpbot burst=5 nodelay;
sudo nginx -t && sudo systemctl reload nginx
```

---

## 阶段 6：部署 robots.txt

```bash
# 6.1 部署修正版（每 UA 只出现一次，放行 SEO/GEO、拒绝训练爬虫）
sudo cp /root/crowdsec-cloudstick/configs/robots-seo-geo.txt /站点根目录/robots.txt
# 若启用了 Cloudflare 托管 robots.txt，要在 CF 面板改，否则源站改动会被覆盖

# 6.2 验证
curl -s https://你的域名/robots.txt | grep -E 'User-agent|Disallow|Allow'
```

---

## 阶段 7：最终验收（全部部署完后跑一遍）

```bash
sudo bash /root/crowdsec-cloudstick/scripts/verify.sh          # 引擎/采集/Bouncer/决策全链路
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh  # 新服务器：CF IP 段是否与配置一致
sudo bash /root/crowdsec-cloudstick/scripts/analyze-crawler-traffic.sh   # 爬虫流量与 499 分析
cscli alerts list --since 24h                                  # 告警是否有误报
sudo grep ' 429 ' /home/*/logs/*/nginx-cs/access.log | head    # 限速是否生效
curl -s http://127.0.0.1:8080/health                           # LAPI 健康（预期 200 ok）
```

验收标准：
- 采集指标有 nginx-cs 日志，且行数持续增长
- `cscli decisions list` 有真实攻击封禁（如 ssh-bf、wordpress_bf）
- nftables 有 `crowdsec-blacklists-crowdsec` set 与 drop 规则
- 429 只出现在训练/工具爬虫，Googlebot/Bingbot 等放行 UA 保持 200
- 后台管理、WooCommerce 正常，无自己被封

> GEO 效果需更长时间观察：在 Google Search Console、Bing Webmaster Tools 看收录，在 ChatGPT / Perplexity / Claude 搜品牌词看是否被引用。robots.txt 改动最多 24 小时生效。

---

## 阶段 8：回滚（出问题时按顺序执行）

```bash
# 8.1 撤销限速（立即止血，不影响 CrowdSec）
# 当前服务器（不走 CF）：
sudo bash /root/crowdsec-cloudstick/scripts/install-nginx-rate-limit.sh --remove
sudo bash /root/crowdsec-cloudstick/scripts/install-cloudflare-realip.sh --remove
# 新服务器（走 CF）：
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh --remove
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --remove
# 若刚锁源站后自己被挡在外面，用 VNC/救援模式执行上面的 --remove，或手动 csf -x 临时停用 CSF

# 8.2 解除所有本机封禁（注意：不要加 --all，那会删掉社区情报决策）
sudo cscli decisions delete --scope Ip --type ban

# 8.3 卸载 Bouncer（保留引擎继续检测）
sudo systemctl stop crowdsec-firewall-bouncer 2>/dev/null || true
sudo cscli bouncers list

# 8.4 恢复配置备份
sudo cp -a /root/backup-before-crowdsec/nginx.conf /etc/nginx-cs/nginx.conf
sudo cp -a /root/backup-before-crowdsec/conf.d/. /etc/nginx-cs/conf.d/
sudo nginx -t && sudo systemctl reload nginx

# 8.5 完全卸载 CrowdSec（最后手段）
sudo systemctl stop crowdsec crowdsec-firewall-bouncer 2>/dev/null || true
sudo apt-get purge crowdsec crowdsec-firewall-bouncer -y
```

---

## 各阶段依赖关系速览

```
阶段0 准备（VNC、出口IP、是否走CF、备份）
  ↓
阶段1 上传 + 改白名单
  ↓
阶段2 引擎观察期（不封禁）→ 观察 1~3 天
  ↓
阶段3 启用封禁 Bouncer
  ↓
阶段4 真实 IP —— 当前服务器跳过；新服务器走 CF 必做（install-cf-origin-setup.sh，含限速）
  ↓
阶段5 限速 dry_run → 观察 3 天 → live —— 仅不走 CF 的服务器
  ↓
阶段6 robots.txt
  ↓
阶段7 最终验收
```

**你现在的位置**：阶段 2、3 已完成并验证通过（nftables 封禁生效）；阶段 4 当前服务器跳过。

**新服务器走 CF 的流程**：阶段 0~3 相同 → 阶段 4 执行 `install-cf-origin-setup.sh`（已含限速，跳过阶段 5）→ 阶段 6、7。
**当前服务器（不走 CF）**：直接从阶段 5 开始，用 `install-nginx-rate-limit.sh`。
