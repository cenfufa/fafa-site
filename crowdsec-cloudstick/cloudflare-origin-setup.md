# 新服务器走 Cloudflare 橙云代理：真实 IP 还原 + CrowdSec 防误封

## 0. 为什么这件事必须做（先看后果）

当前服务器日志第一列是真实 IP，是因为**站点没走 CF 代理**（nginx 里没有任何 `real_ip` 指令，nginx 也没编译 realip 模块——已实测确认）。新服务器一旦启用 CF 橙云代理，`$remote_addr` 会变成 **Cloudflare 边缘节点 IP**，直接引发两个生产级问题：

| 问题 | 机制 | 后果 |
|---|---|---|
| **CrowdSec 误封全站** | 官方 `nginx-logs` 解析器**只从日志第一列取攻击者 IP**（grok 里的 `remote_addr` 字段），根本不读 XFF | 检测到攻击时封的是 CF 节点 IP → 经该节点的所有访客全部被拦 |
| **限速失效** | `limit_req` 按 IP 分桶，所有访客变成同一个 CF 节点 IP | 要么全站被限流，要么限速形同虚设 |

**注意**：改 CrowdSec 的 XFF 配置救不了——你的 nginx 日志是 combined 格式，**里面压根没有 XFF 字段**。唯一的解法是在 Nginx 层把日志第一列还原成真实 IP。

## 1. 方案选择

| 方案 | 前提 | 评价 |
|---|---|---|
| **A. nginx realip 模块**（标准做法） | nginx 编译了 `--with-http_realip_module` | 最干净，但**当前 CloudStick nginx 没有**，新服务器大概率也没有 |
| **B. map + 自定义日志格式**（本方案） | 只需 geo/map/log_format 标准模块 | ✅ 不依赖 realip，新旧服务器通用，本方案采用 |

方案 B 的原理：
1. `geo` 判断请求是否来自 CF 官方 IP 段（防伪造第一道门）
2. `map` 把 `CF-Connecting-IP` 映射成 `$cs_real_ip`，非 CF 来源一律不采信
3. `log_format cs_cf` 把 `$cs_real_ip` 放在第一列，其余字段与原 combined 完全一致
4. 所有站点 `access_log` 改用 `cs_cf` 格式 → CrowdSec 和限速都拿到真实 IP

**文件布局（重要，不能合并成一个文件）**：

| 文件 | 内容 | 为什么放这里 |
|---|---|---|
| `configs/nginx-cf-origin-pre.conf` → `/etc/nginx-cs/vhosts.d/00-cf-origin-pre.conf` | geo / map / `log_format cs_cf` | CloudStick 的 `nginx.conf` **先** include `vhosts.d/*.conf`，站点 `access_log ... cs_cf;` 在这里解析；格式名必须在此之前定义，否则 `nginx -t` 报 `unknown log format "cs_cf"` |
| `configs/nginx-cf-origin-setup.conf` → `/etc/nginx-cs/extra.d/zz-cf-origin-setup.conf` | UA map / `limit_req_zone` / `limit_req` | http 级限速，放 `extra.d` 即可，对所有 server 生效 |

`install-cf-origin-setup.sh` 会一次装好这两个文件、一起备份、失败一起回滚；
`--remove` 也会一起删除。前一个文件名以 `00-` 开头，就是为了保证排序最先。

## 2. 安装

```bash
# 0) 上传目录到 /root/crowdsec-cloudstick（脚本源路径写死在这里）

# 1) 安装：先 dry_run 观察期（只记录不拦截）
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh

# 2) 关键验证：日志第一列必须是真实 IP，不是 172.68.x.x / 173.245.x.x
tail -n 5 /home/*/logs/*/nginx-cs/access.log | awk '{print $1}'

# 3) 验证 CrowdSec 读到了 nginx-cs 日志
sudo cscli metrics show acquisition

# 4) 观察 3 天，确认 429 只落在训练/工具爬虫，无误伤
sudo grep ' 429 ' /home/*/logs/*/nginx-cs/access.log | head -30

# 5) 无误伤后正式启用拦截
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh --live

# 卸载（恢复安装前的 access_log）
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh --remove
```

**新增网站后必须补一步**：geo / 限速是 http 级全局生效，不用重装；但新站点的
`access_log` 默认不带 `cs_cf`，它的日志第一列会变回 CF 节点 IP，CrowdSec 可能误封节点。
只补站点、不动全局状态：

```bash
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-origin-setup.sh --sites-only
tail -n 5 /home/*/logs/*/nginx-cs/access.log | awk '{print $1}'   # 抽查新站点
```

`--sites-only` 不会重装配置文件，**也不会把已经 `--live` 的限速悄悄切回 dry_run**，且重复执行是安全的。
若你选择重跑完整脚本，务必带上相同的模式参数（例如已经在正式拦截就加 `--live`），否则会被重置为观察期。

脚本会：定位 nginx 二进制（从 `/run/nginx-cs.pid` 反推，也支持 `/CloudStick/Packages/nginx-cs/sbin/nginx`）→
备份前置文件、限速文件与所有被改的站点配置到 `backups/cf-origin-<时间戳>/` →
改写 access_log → `nginx -t` → **失败自动全部回滚** → reload。

> **排错：`nginx: [emerg] unknown log format "cs_cf"`**
> 这说明 `log_format cs_cf` 没有被站点配置提前加载。根因是 CloudStick 的 `nginx.conf`
> 里 `vhosts.d/*.conf`（第 60 行）比 `extra.d/*.conf`（第 62 行）先 include：nginx 解析
> `access_log ... cs_cf;` 时，放在 `extra.d` 的格式还没解析到。本版本已把 geo/map/log_format
> 拆到 `vhosts.d/00-cf-origin-pre.conf` 解决。若你用的是旧版本压缩包，请升级到
> 2026-11-29 之后的包后重新执行安装脚本；旧配置残留可用
> `sudo bash scripts/install-cf-origin-setup.sh --remove` 清理。

## 2.5 一键自动化部署（推荐新服务器）

把「真实 IP 还原 + 按真实 IP 限速 + CSF 锁源站 + 自动验收」串成一条命令：

```bash
# 交互确认后部署（限速默认 dry_run 观察期）
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh

# 全自动、不询问（自动化环境推荐）
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --yes

# 全自动并直接启用 429 拦截（不建议跳过 3 天观察期）
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --yes --live

# 已装真实 IP 还原，只补 CSF 锁源站
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --yes --skip-realip

# 只做验收 / 一键回滚（先解 CSF，再还原 Nginx）
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --verify
sudo bash /root/crowdsec-cloudstick/scripts/deploy-cf-origin-protection.sh --remove
```

部署脚本会先做预检：确认日志第一列确实出现 Cloudflare 节点 IP、CSF 已安装；若站点没有走 CF，会拒绝继续（除非明确加 `--force`）。
然后依次调用两个子脚本并做顶层备份，最后自动验收：日志首列不再是 CF 节点、CSF 443 规则 ≥ 22 条、
CF IP 段与官方一致、CrowdSec 已采集 nginx-cs 日志。

### 2.6 新增网站自动化（不用手动补）

geo / 限速是 http 级全局生效，新站点自动覆盖；**唯一需要补的是站点自己的 `access_log` 格式名**。
用巡检脚本让它全自动：

```bash
# 装定时巡检：每 5 分钟扫一次 vhosts.d，发现新站点就自动补 cs_cf 并 reload
sudo bash /root/crowdsec-cloudstick/scripts/auto-fix-new-sites.sh --install-cron 5

# 其他命令
sudo bash /root/crowdsec-cloudstick/scripts/auto-fix-new-sites.sh --check     # 只看有哪些待处理
sudo bash /root/crowdsec-cloudstick/scripts/auto-fix-new-sites.sh --once      # 立即巡检一次
sudo bash /root/crowdsec-cloudstick/scripts/auto-fix-new-sites.sh --status    # 看 cron 与最近日志
sudo bash /root/crowdsec-cloudstick/scripts/auto-fix-new-sites.sh --remove-cron
```

它调用 `install-cf-origin-setup.sh --sites-only`，因此**幂等、不会把 `--live` 重置成 dry_run、
`nginx -t` 失败会回滚**；用 `flock` 防止并发。日志：`/var/log/crowdsec-cloudstick/auto-sites.log`。
前提：两个全局配置文件已经装好（即已经成功跑过一次 `install-cf-origin-setup.sh`）。

## 3. 强烈建议：源站只允许 CF 访问（纵深防御，不是本方案生效的前提）

先把两件事分清楚，避免误解：

- **脚本本身不依赖锁源站**：本方案用 `geo $remote_addr` 判断来源，`$remote_addr` 是 TCP 层直连 IP、
  HTTP 头伪造不了。攻击者直连源站伪造 `CF-Connecting-IP: 8.8.8.8` 时，geo 判定为「非 CF」→
  忽略该头 → 日志第一列记的是攻击者真实 IP，CrowdSec 封的正是他本人。所以
  「真实 IP 还原 + 不误封 CF 节点 + 按真实 IP 限速」这三个目标，**不锁源站也照常达成**。
- **锁源站防的是另一类风险**：① 攻击者知道源站 IP 后直连，绕过 Cloudflare 的 WAF / DDoS 清洗 /
  Bot Management / 边缘限速——这些是本机 CrowdSec + nginx 限速替代不了的；② geo 列表过期兜底：
  CF 新增 IP 段而你没同步 nginx geo 列表时，来自新段的请求会被判成「非 CF」，第一列写成 CF 节点 IP，
  CrowdSec 可能误封节点。锁源站 + 定期同步 IP 段（见 3.5）才是双保险。

> 对比：如果装的是 `install-cloudflare-realip.sh`（realip 方案，**无条件信任** `CF-Connecting-IP`），
> 那**必须**锁源站——那种方案下伪造头确实能改写日志第一列。本方案（geo+map）没有这个问题。

**结论**：只想解决误封 CF 节点 + 限速失效 → 装 `install-cf-origin-setup.sh` 就够了；
还要 CF 的边缘 WAF/DDoS 防护 → 再按下面 3.1/3.2/3.3 锁源站。

### 3.1 CloudStick 自带 CSF（本机防火墙，推荐先做）

CSF 支持高级规则 `tcp|in|d=端口|s=IP/CIDR`，可以在全局端口之外单独按来源放行。做法是：

- 从 `csf.conf` 的 `TCP_IN` / `TCP6_IN` 中删除全局 `80,443`（SSH、邮件等端口**原样保留**）；
- 在 `csf.allow` 写入 44 条高级规则：15 个 IPv4 + 7 个 IPv6 段，每段分别放行 80 和 443。

已提供脚本，**默认只读检查**：

```bash
# 1) 先看会改什么（不改任何文件）
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh

# 2) 若输出 TESTING = "1"，CSF 每 5 分钟会清空规则，必须先关闭测试模式：
#    方式 A（推荐）：在 CloudStick/CSF 面板关闭 Testing Mode
#    方式 B：加参数让脚本关闭（会先备份 csf.conf）
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --set-testing-off --apply

# 3) 验证规则落地
sudo csf -g 443 | head -20
grep -A5 'BEGIN crowdsec-cloudstick CF origin lock' /etc/csf/csf.allow | head -6

# 4) Cloudflare 官方 IP 段变动后，只刷新规则（不动 csf.conf）
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --update

# 5) 回滚：移除托管规则块，恢复 TCP_IN/TCP6_IN 的 80/443
sudo bash /root/crowdsec-cloudstick/scripts/install-cf-csf-origin-lock.sh --remove
```

脚本会把 `csf.conf` / `csf.allow` 备份到 `/root/crowdsec-cloudstick/backups/csf-origin-<时间戳>/`，`csf -r` 失败会自动回滚。`configs/csf-cf-origin-allow.txt` 是手工配置样例，但建议用脚本，避免漏段或写错格式。

> **关键**：不要把 CF IP 段直接写进 `ALLOWIN` 或 `csf.allow` 的普通 IP 行——那会放开**所有端口**（包括 SSH）。必须用上面的 `tcp|in|d=80|s=...` / `tcp|in|d=443|s=...` 高级规则。

**兼容性与版本核对**：从你提供的 CSF 目录看，`changelog.txt` 顶部为 **v14.24**（`csf.redirect`、`downloadservers` 等只是安装包文件，不是 `/etc/csf/csf.conf`）。该版本支持上面的高级规则和 IPv6；14.19+ 若存在 `/usr/sbin/iptables-nft` 会改用 iptables-nft 后端，但 `csf -r` / `csf -g` 用法不变，与 CrowdSec 独立 nftables 表不冲突。脚本会读取 `csf.conf` 的 `IPV6`：`IPV6="0"` 时只生成 30 条 IPv4 规则（否则 44 条）。

如果想让我按你服务器上的**真实** CSF 配置预先核对，请贴出以下命令输出：

```bash
csf -v | head -n 3
grep -E '^(TESTING|TCP_IN|TCP6_IN|IPV6|IPV6_SPI|LF_SPI) *=' /etc/csf/csf.conf
head -n 20 /etc/csf/csf.allow
```

### 3.2 云平台侧（有则同时做，双保险）

在云厂商的**安全组 / 防火墙**里，把 80、443 的**来源 IP 只允许 Cloudflare 官方段**（配置里已内置完整的 15 个 IPv4 + 7 个 IPv6 段）：

```
IPv4: 173.245.48.0/20, 103.21.244.0/22, 103.22.200.0/22, 103.31.4.0/22,
      141.101.64.0/18, 108.162.192.0/18, 190.93.240.0/20, 188.114.96.0/20,
      197.234.240.0/22, 198.41.128.0/17, 162.158.0.0/15, 104.16.0.0/13,
      104.24.0.0/14, 172.64.0.0/13, 131.0.72.0/22
IPv6: 2400:cb00::/32, 2606:4700::/32, 2803:f800::/32, 2405:b500::/32,
      2405:8100::/32, 2a06:98c0::/29, 2c0f:f248::/32
```

> IP 段会变，定期核对 https://www.cloudflare.com/ips-v4/ 和 /ips-v6/。

### 3.3 更稳妥：Authenticated Origin Pulls（mTLS）

在 Cloudflare 面板开启 **Authenticated Origin Pulls**，源站校验 CF 的客户端证书。这样即使源站 IP 泄露，攻击者也无法建立 TLS 连接，比 IP 白名单更强。开启后需在 nginx 的 server 块加 `ssl_client_certificate` 和 `ssl_verify_client on`（CloudStick 面板可能有对应开关，优先用面板）。

### 3.4 验证是否锁死

```bash
# 从任意【非 Cloudflare】且能直连源站的网络执行（不要用已经走 CF 的家用网络代劳）
curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/
curl -kI --connect-timeout 5 --resolve 你的域名:443:源站IP https://你的域名/

# 再确认经过 CF 的正常访问不受影响
curl -sI https://你的域名/ | head -n 1
```

- 期望：直连源站的两个命令**连接被拒绝/超时**（CSF 或安全组拦截），经过 CF 的域名访问返回 200。
- 若直连返回 200：说明源站没锁死。真实 IP 还原、防误封、限速**依然有效**（geo 会忽略伪造头），但攻击者可直连绕过 CF 的 WAF/DDoS 边缘防护，且 geo 列表过期时有误封 CF 节点的风险。建议按 3.1/3.2/3.3 锁源站；无论锁不锁，都要按 3.5 定期同步 CF IP 段。
- 注意：测试时必须加 `--resolve`（HTTPS）或 `-H 'Host: ...'`（HTTP），否则测的是 nginx 默认站点，判断不准。

### 3.5 自动检查 Cloudflare IP 段是否变化

Cloudflare 会调整官方 IP 段，建议定期检查「官方列表」与「本机已部署的 CSF / Nginx 配置」是否一致：

```bash
# 只读检查（默认）：拉取官方列表，对比 CSF 托管规则块与 nginx geo 块，保存快照
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh

# 静默模式：只在有变化时输出，适合 cron
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --quiet

# 离线模式：不联网，用上次快照作基准（网络受限时用）
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --offline

# 发现变化后自动修复
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --fix-csf    # 只更新 CSF
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --fix-nginx  # 只更新 nginx geo
sudo bash /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --fix       # 两者都更新
```

退出码：`0` = 一致；`1` = 发现变化或修复失败；`2` = 无法获取/解析 IP 段。
快照保存在 `/root/crowdsec-cloudstick/state/cloudflare-ips/`，可据此看出「官方列表本身是否变了」。

cron 示例（每周一 09:00 检查，有变化发邮件；把邮箱换成你自己的）：

```bash
sudo crontab -e
# 加入：
0 9 * * 1 /root/crowdsec-cloudstick/scripts/check-cloudflare-ip-ranges.sh --quiet || \
  echo "Cloudflare IP 段有变化，请检查 /root/crowdsec-cloudstick" | mail -s "CF IP changed" you@example.com
```

`--fix-nginx` 会同时更新源配置 `configs/nginx-cf-origin-pre.conf` 与部署文件
`vhosts.d/00-cf-origin-pre.conf`（geo 段就在前置文件里），自动备份并在 `nginx -t` 失败时回滚；
CSF 侧通过调用 `install-cf-csf-origin-lock.sh --update` 完成。

## 4. 与其他配置的关系

- **不要再装** `install-cloudflare-realip.sh` 和 `install-nginx-rate-limit.sh`——它们依赖 realip 模块 / 用 `$binary_remote_addr` 分桶，与本方案冲突。走 CF 的新服务器只用本方案。
- CrowdSec 引擎、集合、白名单、WordPress 场景等配置**照常安装**；CSF 锁源站只影响 80/443 的来源，不冲突。
- 站点已有的 UA 黑名单（如会删除）与本方案无关：本方案限速命中前，若 UA 已被 403 则走不到限流，效果一致。

### 4.1 ⚠️ nftables Bouncer 在 CF 场景下的实际效果

| 流量类型 | 源站看到的 IP | nftables Bouncer 是否有效 |
|---|---|---|
| SSH / 邮件等直连端口 | 攻击者真实 IP | ✅ 有效，建议保留 |
| 经过 CF 的 Web 请求 | CF 节点 IP | ❌ 按真实 IP 封禁不会命中（真实 IP 根本不到源站） |

所以：

- **不要**在 CSF 里封禁真实访客 IP——CSF 看到的是 CF 节点 IP；封 CF 节点等于让该节点背后的所有访客全站 502/阻断。
- **不要**关掉真实 IP 还原——否则 CrowdSec 会把 CF 节点当攻击者，nftables 一封就是全站瘫痪。
- Web 层需要真正执行 CrowdSec 决策时，改用以下任一方式（按推荐顺序）：
  1. **CrowdSec Cloudflare Bouncer**：把决策同步到 CF 防火墙，在边缘按真实 IP 拦截；
  2. **WordPress CrowdSec 插件**：见 `wordpress-bouncer-setup.md`，在应用层按真实 IP 拦截；
  3. **Nginx bouncer**：在 nginx 层用 `$cs_real_ip` 匹配决策（需要额外部署 Lua 模块，CloudStick 默认不一定有）。
- nftables Bouncer 仍然保留，负责 SSH-bf 等直连端口的封禁，两者互不冲突。

## 5. 验收清单

```bash
# 1. 真实 IP 还原成功
tail -n 5 /home/*/logs/*/nginx-cs/access.log | awk '{print $1}'
# 不是 172.68.x.x / 173.245.x.x 等 CF 节点即可

# 2. 源站已锁死：从非 CF 网络直连应被拒绝/超时（不是 200）
curl -I --connect-timeout 5 -H 'Host: 你的域名' http://源站IP/
curl -kI --connect-timeout 5 --resolve 你的域名:443:源站IP https://你的域名/
# 同时确认 CSF 规则存在
sudo csf -g 443 | head -20

# 3. nginx 配置有效
sudo "$NGINX_BIN" -t -c /etc/nginx-cs/nginx.conf

# 4. CrowdSec 采集正常
sudo cscli metrics show acquisition

# 5. 限速分流（观察期全 200；live 后 GPTBot 连续请求返回 429）
curl -A "Googlebot" -o /dev/null -w 'Googlebot: %{http_code}\n' https://你的域名/
for i in $(seq 1 8); do curl -s -A "GPTBot" -o /dev/null -w '%{http_code} ' https://你的域名/; done; echo
```
