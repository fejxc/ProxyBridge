# magpie 持久化运行与模型路由方案（hz.fejxc.top 服务器）

> 整理日期：2026-12-10（最新维护：2026-12-14）
> 适用环境：Ubuntu 20.04 服务器 `hz.fejxc.top:5822`（SSH root 登录），macOS 本地通过 SSH Remote 使用 Codex Desktop / ZCode / PopAgent

---

## 1. 架构总览

```
macOS (Codex Desktop / ZCode / PopAgent)
        │  SSH Remote / API
        ▼
magpie tui (tmux 持久化)  ──►  gateway http://127.0.0.1:3425
        │                              │
        ├─ zcode-glm ──► open.bigmodel.cn   （国内直连，NO_PROXY 排除）
        └─ codex ─────► chatgpt.com         （经 127.0.0.1:7890 出海）
                                            │
              主链路: wireproxy → 家里 WG → passwall
              备链路: ProxyBridge（Mac 反向 SSH 隧道，同端口 7890）
```

- **magpie** 是模型路由网关 + TUI 管理界面，统一管理 **Codex / Claude Code / ZCode** 三个 agent 的模型选择（另 `Antigravity CLI / agy` 已独立安装于服务器，不经 magpie 路由）。
- **GPT 系模型**（codex provider，chatgpt.com）必须走本地代理 `wireproxy`（监听 `127.0.0.1:7890`）。
- **GLM 系模型**（zcode-glm provider，open.bigmodel.cn）国内直连，通过 `NO_PROXY` 排除代理。
- 客户端（Codex Desktop 等）通过 SSH Remote 在服务器上运行，读取服务器侧 `/root/.codex/` 配置。

---

## 2. 关键文件与路径

| 路径 | 说明 |
|---|---|
| `/usr/local/bin/magpie` | magpie 主程序（**v0.1.6435**，2026-12-14 升级；官方安装器写入 `/root/.local/bin/magpie`，升级后同步到 `/usr/local/bin` 保持脚本路径不变） |
| `/root/.local/bin/agy` | **Antigravity CLI（1.5.30，2026-12-14 原生安装）**；`~/.bashrc` 与 `~/.profile` 已追加 `/root/.local/bin` 到 `PATH` |
| `/remote-home/cgrr_train/master_thesis/scripts/pop-ctl.sh` | **popagent-server 管理脚本（start/stop/restart/status/log/stat/peek/attach/pair；已固化代理、外部 Agent PATH 与环境变量）** |
| `/remote-home/cgrr_train/master_thesis/scripts/pop-upgrade.sh` | **popagent CLI 升级脚本（check/download/switch/rollback；compat-runtime 加载官方 tarball，失败自动回滚）** |
| `/root/.popagent/` | popagent 数据目录（settings.json 默认 provider、auth.json 凭据、serve/ 中继与 runtimeDefaults、sessions/ 会话） |
| `/remote-home/cgrr_train/master_thesis/tmp/popagent-run-20261210-hzJnp5/pop` | popagent CLI 启动器（**1.1.8**，compat-runtime 加载） |
| `/remote-home/cgrr_train/master_thesis/scripts/magpie-ctl.sh` | **管理脚本（start/stop/restart/status/peek/attach）** |
| `/root/.config/magpie/` | magpie 配置目录（providers.json、quotas.json、routing/ 路由日志、usage.jsonl 用量） |
| `/root/.claude/settings.json` | Claude Code 主配置（2026-12-14 已接入 magpie，默认 `zcode-glm/glm-5.3-flash[1m]`；备份见 `tmp/claude-backup-20261214/`） |
| `/opt/nodejs/bin/claude` | Claude Code CLI（**2.1.341**） |
| `/root/.codex/config.toml` | codex CLI/Desktop 主配置（`openai_base_url` 指向 `http://127.0.0.1:3425/backend-api/codex`，含 `# magpie:` 注释） |
| `/opt/node-v24.15.0-linux-x64/lib/node_modules/@openai/codex` | **Codex Desktop app-server 使用的安装（0.177.4）** |
| `/opt/nodejs/lib/node_modules/@openai/codex` | CLI 软链接使用的安装（**0.177.4**），`/usr/local/bin/codex → /opt/nodejs/bin/codex` |
| `/root/.zcode/v2/config.json` | ZCode 客户端模型配置（provider.magpie.models） |
| `/remote-home/cgrr_train/master_thesis/tmp/` | 升级/接入前备份（`codex-upgrade-backup-20261210/`、`magpie-backup-0.1.6267/`、`claude-backup-20261214/` 等） |

---

## 3. magpie 管理脚本用法

脚本已固化代理环境变量，任何 start/restart 都自动带上，无需手动设置。

```bash
CTL=/remote-home/cgrr_train/master_thesis/scripts/magpie-ctl.sh

# 在 Mac 上远程执行：
ssh -p 5822 root@hz.fejxc.top "$CTL status"     # 看状态
ssh -p 5822 root@hz.fejxc.top "$CTL stat"       # 今日路由汇总（模型/状态/次数/token/成功率）
ssh -p 5822 root@hz.fejxc.top "$CTL peek"       # 远程看 TUI 屏幕（不进入）
ssh -p 5822 root@hz.fejxc.top "$CTL restart"    # 重启
ssh -p 5822 root@hz.fejxc.top "$CTL stop"       # 停止
ssh -p 5822 root@hz.fejxc.top "$CTL start"      # 启动

# 交互进入 TUI：
ssh -t -p 5822 root@hz.fejxc.top 'tmux attach -t magpie'
# 分离：Ctrl-b 然后 d（不要用 exit，会杀掉 magpie）
```

脚本核心内容：

```bash
SESSION="magpie"
# 访问 chatgpt.com 需要 wireproxy 本地代理；GLM(国内直连)经 NO_PROXY 排除
export HTTPS_PROXY="http://127.0.0.1:7890"
export HTTP_PROXY="http://127.0.0.1:7890"
export NO_PROXY="127.0.0.1,localhost"
CMD="exec /usr/local/bin/magpie tui"
# tmux new-session -d -s "$SESSION" -c /root "$CMD"
```

脚本特性：
- 启动前检测残留 magpie 进程（排除僵尸），避免重复启动
- 会话存在但进程退出时自动 respawn
- stop 按 pane_pid 精确 TERM → KILL，不做模糊批量杀
- peek 用 `capture-pane` 抓屏幕，目标必须写全 `=magpie:0.0`（tmux 3.0a 语法）

---

### 3.1 stat 子命令：今日路由汇总

```bash
ssh -p 5822 root@hz.fejxc.top 'magpie-ctl=/remote-home/cgrr_train/master_thesis/scripts/magpie-ctl.sh; "$magpie-ctl" stat'
```

输出示例（今日路由：模型/状态/次数/输入 token/均耗时/成功率/最后请求）：

```text
[stat] 2026-12-11.jsonl  共 874 条  (00:00:30 ~ 07:32:40 UTC)  

模型                                状态     次数       输入tok      均耗时
--------------------------------------------------------------------------
codex/gpt-6-luna                  200      845   367,297,106   24,291ms
zcode-glm/glm-5.3-flash           200       20     1,169,477    5,369ms
codex/gpt-6-luna                  499        2             0    8,047ms  (客户端取消)
--------------------------------------------------------------------------
成功率: 872/874 = 99%
最后请求: zcode-glm/glm-5.3-flash status 200，最后一条 6s 前
```

变体：`stat 499` 只看某状态码（标注"客户端取消""异常"）；`stat "" 2026-12-10` 查历史日期（自动回退读 .jsonl.gz）。状态码含义：200 成功；499 客户端主动取消（打断，非故障）；4xx 参数/请求错误；5xx 上游异常（GPT 系多与代理/网络相关）。

---

## 3a. popagent-server 管理（pop-ctl.sh）

popagent-server（**pop 1.1.8**）让 Mac / iPhone 等配对设备远程驱动服务器会话，**必须带代理启动**（`chatgpt.com`、`relay.popagent.ai`、`agy` 均需出海）。

```bash
PCTL=/remote-home/cgrr_train/master_thesis/scripts/pop-ctl.sh

# 在 Mac 上远程执行：
ssh -p 5822 root@hz.fejxc.top "$PCTL status"    # 状态（tmux/进程/socket）
ssh -p 5822 root@hz.fejxc.top "$PCTL stat"      # 深度状态：relay/external agents/会话/provider
ssh -p 5822 root@hz.fejxc.top "$PCTL log"       # 最近日志（NOTICE/ERROR）
ssh -p 5822 root@hz.fejxc.top "$PCTL restart"
ssh -p 5822 root@hz.fejxc.top "$PCTL pair"      # 打印新设备配对命令

# 交互进入：
ssh -t -p 5822 root@hz.fejxc.top 'tmux attach -t popagent'
```

关键事实（2026-12-14 实测）：

- **`PATH` 与代理注入**：`pop-ctl.sh` 固定导出 `HTTPS_PROXY` / `HTTP_PROXY=http://127.0.0.1:7890` 与 `PATH="/opt/nodejs/bin:/root/.local/bin:/opt/miniconda3/bin:$PATH"`，保证非交互/tmux 下能同时发现 `claude`、`codex`、`agy`。
- **外部 Agent 识别状态**（`pop serve status`）：
  - `claudeCode`（`2.1.341`, `/opt/nodejs/bin/claude`）：已接 `magpie`；`serve.json` runtime 默认 `codex/gpt-6-luna`、`permissionMode=bypassPermissions`
  - `codex`（`0.177.4`, `/opt/nodejs/bin/codex`）：已接 `magpie`；`serve.json` runtime 默认 `zcode-glm/glm-5.3-flash`、`permissionMode=full-access`
  - `agy`（`1.5.30`, `/root/.local/bin/agy`）：2026-12-14 原生安装（仅需 `GLIBC_2.26`），已完成 Google OAuth 无浏览器登录，直连及 `pop new --chat --agent agy` 实测通过
- **原生默认模型**：`pop` 原生模式默认 `zai-coding-cn/glm-5.3-flash`（也支持 `openai-codex/gpt-6-luna`）。
- 每次重启 relay 需约 2 秒重连（路由码不变）；重启后配对设备自动恢复。
- 已知限制：容器无 bwrap 权限，pop 内沙盒命令不可用（不影响模型会话）。

---

## 4. 启动命令与环境要求（重要）

**magpie 必须带代理变量启动**，否则 GPT 系模型全部失败（chatgpt.com 不可达）：

```bash
HTTPS_PROXY=http://127.0.0.1:7890 \
HTTP_PROXY=http://127.0.0.1:7890 \
NO_PROXY=127.0.0.1,localhost \
magpie tui
```

| 依赖 | 检查方法 |
|---|---|
| wireproxy 代理 | `netstat -tlnp | grep 7890`（应有 LISTEN） |
| chatgpt.com 连通 | `curl -x http://127.0.0.1:7890 https://chatgpt.com/ -o /dev/null -w '%{http_code}'` → 200 |
| bigmodel.cn 直连 | `curl --noproxy '*' https://open.bigmodel.cn/ -o /dev/null -w '%{http_code}'` → 200 |
| gateway 监听 | `netstat -tlnp | grep 3425` |

---

## 5. 模型列表与选择

### 可用模型（gateway `/v1/models`，共 12 个）

| Provider | 模型 | 网络 |
|---|---|---|
| zcode-glm | glm-5.4 / glm-5.3 / glm-5.3-flash | 国内直连 |
| codex | gpt-5.6-luna、gpt-6-luna/sol/astra、gpt-6.1-sol/terra、gpt-6.2-sol/astra、gpt-6.3-astra | 经代理 |

当前各 Agent 接入情况（`magpie ls`，2026-12-14）：
- **Claude Code**：已接入 magpie，默认 `zcode-glm/glm-5.3-flash[1m]`（`effort xhigh`，`auto` 模式；`modelPicker` 含上述 12 个网关模型，支持 `magpie claude <model>` 或会话内 `/model` 切换）
- **Codex**：已接入 magpie，当前配置 `gpt-6-luna`（`effort high`）
- **ZCode**：`provider magpie`
- **Antigravity CLI（`agy`）**：独立使用 Google OAuth（`agy login --no-browser`）与 `127.0.0.1:7890` 代理，目前未接管到 magpie 网关

### 切换默认模型

方式一：Codex Desktop 模型选择器（会话内切换，选择会回写 config.toml）

方式二：改 `/root/.codex/config.toml` 第一行（对新会话生效）：

```toml
model = "zcode-glm/glm-5.3-flash"     # 默认模型
model_reasoning_effort = "medium"      # 推理力度
```

方式三：magpie CLI：

```bash
magpie codex zcode-glm/glm-5.4          # 设置模型
magpie codex effort high                # 设置推理力度
magpie ls                               # 查看所有 agent 状态
```

### 注意事项

1. **带 `# magpie:` 注释的配置行是 magpie 注入的**，删除会导致网关断连（可在 magpie TUI reconnect 恢复）。
2. **Desktop 模型选择器的选择会回写 config.toml 的 `model` 行**——这是客户端正常行为。若发现默认模型"自己变了"，先查该文件修改时间：`stat /root/.codex/config.toml`。
3. 改配置只对**新会话**生效，已打开的对话沿用当时的模型。

---

## 6. magpie 自身升级

官方持续发版（几乎每日），检查最新版：https://github.com/yetone/magpie-releases/releases

```bash
# 升级（走代理下载）
export HTTPS_PROXY=http://127.0.0.1:7890 HTTP_PROXY=http://127.0.0.1:7890
curl -fsSL https://usemagpie.ai/install.sh | sh -s -- --proxy http://127.0.0.1:7890

# 装完在 /root/.local/bin/magpie，需同步到 /usr/local/bin（magpie-ctl.sh 用这个路径）
install -m 755 /root/.local/bin/magpie /usr/local/bin/magpie.new && mv /usr/local/bin/magpie.new /usr/local/bin/magpie

# 重启并验证（配置自动保留）
magpie-ctl.sh restart && magpie-ctl.sh status
curl -s -H "Authorization: Bearer magpie" http://127.0.0.1:3425/v1/models | grep -o glm-5.3-flash | head -1
```

注意：升级中断开 gateway 会断掉活跃客户端连接，选无任务时段操作；最近一次旧版本备份在 `tmp/magpie-backup-0.1.6267/`。

---

## 7. codex CLI 版本管理

- 当前版本：**0.177.4**（2026-12-14 升级；历史：0.170.0 → 0.175.0 → 0.177.4）
- Desktop 的模型选择器依赖 CLI 的模型目录机制，版本过旧可能导致第三方模型显示异常。
- 服务器上有**两套独立安装**，升级时都要升：

```bash
export PATH=/opt/node-v24.15.0-linux-x64/bin:/opt/nodejs/bin:$PATH
export HTTPS_PROXY=http://127.0.0.1:7890 HTTP_PROXY=http://127.0.0.1:7890

# 套件 1：Codex Desktop app-server 使用
/opt/node-v24.15.0-linux-x64/bin/npm install -g @openai/codex@<版本>
# 套件 2：CLI 软链接使用
/opt/nodejs/bin/npm install -g @openai/codex@<版本>
```

**升级后必须重启 app-server 守护进程**（否则 Desktop 仍用旧版本内存镜像）：

```bash
# 核验身份后逐个 TERM（app-server 主进程 + code-mode-host + proxy）
ps -eo pid,args | grep '[c]odex app-server'
kill -TERM <pid>
# Desktop 会在数秒内自动重连并拉起新版本
```

验证：

```bash
/opt/node-v24.15.0-linux-x64/lib/node_modules/@openai/codex/node_modules/@openai/codex-linux-x64/vendor/x86_64-unknown-linux-musl/bin/codex --version
# → codex-cli 0.177.4
```

---

## 8. 排查手册（按症状）

### 症状 A：GPT 模型全部报错，GLM 正常
→ magpie 缺代理变量。检查：`tr '\0' '\n' < /proc/<magpie_pid>/environ | grep -i proxy`
→ 用 `magpie-ctl.sh restart` 修复（脚本已带代理）。

### 症状 B：模型选择器里看不到某模型
1. 查 gateway：`curl -s -H "Authorization: Bearer magpie" http://127.0.0.1:3425/v1/models | python3 -m json.tool | grep '"id"'`
2. 查 codex 目录：`grep -o 'glm[^"]*' /root/.codex/magpie-models.json | sort -u`
3. 查 zcode 配置：`python3 -c "import json; d=json.load(open('/root/.zcode/v2/config.json')); print(list(d['provider']['magpie']['models'].keys()))"`
4. 都正常则重启 Desktop（客户端侧列表缓存）。

### 症状 C：怀疑某次会话用的什么模型 / 是否成功

首选：`magpie-ctl.sh stat`（今日汇总）或 `magpie-ctl.sh stat 499`（过滤状态码，见 3.1 节）。

需要逐条明细时：
# 路由日志（按时间过滤，看 status 和 model）
python3 -c "
import json
for ln in open('/root/.config/magpie/routing/$(date +%Y-%m-%d).jsonl'):
    d = json.loads(ln)
    if d.get('time','') >= '2026-12-10T07:00':
        print(d.get('time','')[11:19], d.get('agent'), d.get('model'), 'status', d.get('status'))
"
# 用量明细
tail -5 /root/.config/magpie/usage.jsonl
```

状态码含义：200 成功；499 客户端主动取消（常见于用户打断，非故障）；502 上游错误（GPT 系多与代理/网络相关）。

### 症状 D：GLM 配额 / 余额问题
```bash
cat /root/.config/magpie/quotas.json | python3 -m json.tool
# zcode-glm/plan 条目下 windows 数组：5 hours / 7 days 用量与重置时间
```

### 症状 E：magpie 进程消失
```bash
magpie-ctl.sh status    # 若 tmux 会话在而进程退出，start 会自动 respawn
magpie-ctl.sh start
```

---

## 10. 服务器重启后的恢复清单

1. `magpie-ctl.sh start`（magpie 不会自启）
2. `pop-ctl.sh start`（popagent-server 不会自启）
3. 确认出海链路在位：`bash /root/wireproxy.sh status`（7890 监听 + 握手新鲜）；若家里链路不可用且急需，按第 11 节切 ProxyBridge
4. `magpie-ctl.sh peek` 确认 TUI 渲染正常、gateway 行出现
5. `pop-ctl.sh stat` 确认 relay connected
6. Codex Desktop 重连（通常自动；不行则重启 Desktop）

---

## 11. 备用链路：ProxyBridge 应急切换

> 主链路详见 `docs/wireproxy-方案整理.md`；ProxyBridge 项目见 `~/ProxyBridge-handoff/ProxyBridge/`（GitHub: fejxc/ProxyBridge）。

### 11.1 两条链路的关系

| 链路 | 路径 | 服务器侧端口 | 状态 |
|---|---|---|---|
| **主**：wireproxy | 服务器 → 家里 WG (UDP 51820/DDNS) → passwall → 海外 | HTTP `127.0.0.1:7890`，SOCKS5 `127.0.0.1:27890` | 日常现役 |
| **备**：ProxyBridge | 服务器 ← SSH `-R` 反向隧道 ← Mac 已验证代理 | HTTP `127.0.0.1:7890`（App 内实现，默认同端口！） | 家里链路故障时启用 |

**关键设计：两条链路共用 7890 端口语义。** magpie 的代理环境变量 `HTTPS_PROXY=http://127.0.0.1:7890` 在切换时**完全不用改**——7890 背后是谁（wireproxy 还是 ProxyBridge）对 magpie 和所有下游工具透明。

### 11.2 何时切换

触发条件（先确认是家里链路问题，不是 magpie 自身问题）：

```bash
bash /root/wireproxy.sh check          # OpenAI HTTPS 实测
bash /root/wireproxy.sh status         # 看握手年龄是否持续陈旧
tail -20 /root/.config/wireproxy/watchdog.log   # 反复 stale handshake restart 仍无效
```

家里三个环节任一故障且短时间无法恢复（家宽断网/DDNS 失效、WG 服务端掉线、passwall 节点全灭），而 Mac 本地代理正常 → 切换。

### 11.3 切换步骤（主 → 备）

```bash
# ① 服务器：停 wireproxy（只杀自己管理的进程）；同时停看门狗避免它每 5s 抢端口刷日志
bash /root/wireproxy.sh stop
kill $(cat /root/.config/wireproxy/watchdog.pid) 2>/dev/null   # 可选，推荐

# ② Mac：打开 ProxyBridge → 连接（自动模式）
#    远端 HTTP 兼容入口落在服务器 127.0.0.1:7890，与 wireproxy 同端口

# ③ 服务器：验证 7890 背后已是 Mac 出口
curl -s -x http://127.0.0.1:7890 --max-time 15 https://chatgpt.com/ -o /dev/null -w '%{http_code}\n'   # 期望 200
curl -s -x http://127.0.0.1:7890 https://api.ip.sb/geoip    # 出口应为 Mac 代理节点 IP

# ④ magpie 无需任何操作；若 GPT 仍失败，等 1-2 分钟或 magpie-ctl.sh restart
```

### 11.4 切回步骤（备 → 主）

```bash
# ① Mac：ProxyBridge 断开连接（释放服务器 7890）
# ② 服务器：拉起 wireproxy（或直接 SSH 登录一次触发 .bashrc 自启，≤5s 看门狗也会自动拉起）
bash /root/wireproxy.sh start
bash /root/wireproxy.sh check          # 验证 OpenAI HTTPS 通
# ③ magpie 无需任何操作
```

### 11.5 共存与安全边界（已核实脚本逻辑）

- **看门狗 DDNS 自愈（2026-12-14 修复）**：家里换公网 IP 且 DNS（阿里云免费版最低 10 分钟 TTL）尚未过期期间，`wireproxy.sh watch` 重启可能撞上旧缓存导致 `last_handshake_time_sec=0`（`none yet`）。已修复 `watch` 为 `stamp==0` 且进程存活超 `90s`（`WIREPROXY_NO_HANDSHAKE_SECS`）同样触发重启重解析，并在拉取 `/metrics` 时加 `--noproxy '*'`。
- **看门狗不会抢端口**：`wireproxy.sh start` 有端口预检，7890 被占用时拒绝启动并保留现有服务（`Port %d is occupied; existing service was left untouched`）。不停看门狗也不会杀死 ProxyBridge，只是 watchdog.log 每 5s 留一条失败记录——所以推荐切换时顺手停掉看门狗。
- **`.bashrc` 自启块同样幂等**：`status` 判活 + 端口预检双重保护，登录不会覆盖 ProxyBridge。
- **必须用 HTTP 兼容入口模式**（自动模式默认，远端 7890）。若 ProxyBridge 只以「动态 SOCKS5」模式连接，远端端口是 `17890` 而非 `7890`，此时 magpie 的代理变量需临时改成对应端口（或改用 `socks5://`），否则 GPT 依旧不通。
- **GLM 不受任何切换影响**：`NO_PROXY=127.0.0.1,localhost` 保证 magpie→gateway 直连，bigmodel.cn 本来就走国内直连，不经 7890。

### 11.6 ProxyBridge 的其他价值（与 magpie 无关也成立）

- **新服务器即插即用**：只要求能 SSH，无需家里 WG 预留 peer、无容器 UDP 出站限制——实验室新机器、临时云主机直接可用。
- **独立开源产品**：GitHub 发布 + CI + Homebrew tap，面向「代理在 Mac、开发在 Linux 服务器」的通用场景。

---

## 12. 已解决的故障记录

| 日期 | 问题 | 根因 | 修复 |
|---|---|---|---|
| 2026-12-10 | magpie 挂在 SSH 终端下，断连即退出 | 原为前台 TUI 进程 | 迁移至 tmux + magpie-ctl.sh |
| 2026-12-10 | GLM 在 Desktop 模型列表"消失" | Desktop 模型选择器 07:22 回写 config.toml 把 model 改回 gpt-6-luna；GLM 实际一直可用 | 恢复默认值；升级 CLI 0.175.0 后列表正常显示 |
| 2026-12-10 | GPT 系模型全部失败 | tmux 迁移时丢失代理环境变量，chatgpt.com 不可达 | magpie-ctl.sh 固化代理变量并重启 |
| 2026-12-10 | Desktop 模型列表可能过旧 | 服务端 codex CLI 0.170.0 落后 | 两套安装升级至 0.175.0 + 重启 app-server |
| （预案） | wireproxy 主链路故障（家宽/WG/passwall 任一环） | 见第 11 节 | 按 11.3 切 ProxyBridge，同端口 7890，magpie 零改动 |
| 2026-12-11 | magpie 0.1.5874 → 0.1.6181 升级 | 官方每日发版，旧版落后 250+ 小版本 | 官方脚本升级；同步 /usr/local/bin 后 restart，配置自动保留 |
| 2026-12-11 | SSH 5822 拒绝连接约 20 分钟（13:27–13:48） | 疑似 sshd 重启/临时防护策略；期间 22 端口能建连但立即断开，主机 ping 正常 | 自行恢复；期间 magpie/gateway 不受影响（变更均已落盘） |
| 2026-12-11 | popagent-server 死亡（12-10 06:09 起无活动） | 疑似被旧 magpie 前台实例连带终止；且 auth.json 为空、默认模型 gpt-5.5 已被 ChatGPT 淘汰 | pop-ctl.sh 重建（tmux+代理）；OAuth 设备码登录；默认模型切 gpt-6-luna，实测调用成功 |
| 2026-12-11 | magpie 0.1.6181 → 0.1.6188 升级 | 官方当日新发版 | 同步 `/usr/local/bin/magpie` 后重启（备份 `tmp/magpie-backup-0.1.6181/`） |
| 2026-12-13 | pop 1.1.2 → 1.1.6 → 1.1.7 升级 | 官方 Linux 包接连更新，`enroll` 命令可用 | `pop-upgrade.sh download + switch`；compat-runtime 加载，relay/会话/配对设备完整保留 |
| 2026-12-14 | codex CLI 0.175.0 → 0.177.4 升级 | 保持服务端 CLI 与 Desktop app-server 同步 | 双路径 npm install 后杀掉旧 app-server 守护进程触发自动拉起，两端均验证 0.177.4 |
| 2026-12-14 | magpie 0.1.6267 → 0.1.6435 升级 | 跟进官方新版本 | 官方脚本升级并同步 `/usr/local/bin/magpie`（备份 `tmp/magpie-backup-0.1.6267/`），重启后网关 12 个模型正常 |
| 2026-12-14 | `pop serve status` 检测外部 agent 不全 / 缺失 | `pop-ctl.sh` 缺少 `/opt/nodejs/bin` 与 `/root/.local/bin` 进 `PATH` | 修复 `pop-ctl.sh` `PATH` 导出并重启 `pop serve`；`claudeCode`、`codex` 正常识别 |
| 2026-12-14 | Claude Code 接入 magpie 网关 | 需要在 Claude Code / PopAgent 下跨 GLM 与 GPT 切换模型 | 备份 `tmp/claude-backup-20261214/` 后接入 magpie（默认 `zcode-glm/glm-5.3-flash[1m]`，`pop` `serve.json` runtimeDefaults 设 `codex/gpt-6-luna`） |
| 2026-12-14 | 安装并验证 Antigravity CLI（`agy 1.5.30`） | 确认 Ubuntu 20.04（GLIBC 2.31）下 `agy` 仅需 `GLIBC_2.26` 可原生运行 | 安装到 `/root/.local/bin/agy` 并注入 `~/.bashrc`/`~/.profile`，`agy login --no-browser` 登录完成；直连及 `pop --agent agy` 实测通过 |
| 2026-12-14 | pop 1.1.7 → 1.1.8 升级 | 官方发布 1.1.8 | `pop-upgrade.sh download + switch 1.1.8`，relay 与 3 个外部 agent 全部正常 |
| 2026-12-14 | 家宽换 IP（`218.72.46.130 → 183.134.191.255`）后 `wireproxy` 卡在 `none yet` | 阿里云免费版 10 分钟 TTL 过期前看门狗重启新进程命中旧缓存致 `last_handshake_time_sec=0`，原 `/root/wireproxy.sh` 只在 `stamp>0` 时才重试，导致 DNS 刷新后永久死绑旧 IP | 修补 `/root/wireproxy.sh` 为 `stamp==0` 增加进程运行 `>90s`（`WIREPROXY_NO_HANDSHAKE_SECS`）自动重启重解析并加 `--noproxy '*'`（备份 `wireproxy.sh.bak-nohandshake-20261214`），重启 `watch` 后实测恢复 |

---

## 13. 升级实操记录（2026-12-11 magpie 0.1.6181）

> 完整过程存档，供下次升级参照。命令模板见第 6 节。

### 13.1 时间线

| 时间 (UTC) | 动作 |
|---|---|
| 05:42 | 最后一次用户会话请求完成（codex/gpt-6-luna, 200）|
| 05:49 | 升级前检查：无进行中请求（最后一条 371s 前、status 200、已结束）；确认活跃 TCP 连接仅 codex 空闲长连接；备份旧二进制（97M）|
| 05:49 | 运行官方脚本 `curl -fsSL https://usemagpie.ai/install.sh \| sh -s -- --proxy http://127.0.0.1:7890` |
| 05:52 | 发现版本仍显示 0.1.5874 → 排查发现新二进制装到了 `/root/.local/bin/magpie`（0.1.6181），`/usr/local/bin/magpie` 旧版未动 |
| 05:53 | `install -m 755` 同步新版到 `/usr/local/bin/magpie`（原位替换，`magpie-ctl.sh` 路径不变）|
| 05:53 | `magpie-ctl.sh restart`（新进程 PID 1054483，自动携带代理变量）|
| 05:54–06:00 | 全面验证：代理变量 3 项在位、gateway 3425 监听、模型列表 11 个（GLM 3 + GPT 8）、TUI 正常渲染（新版改为 provider 视图）|
| 06:01–06:03 | 双模型实测：GLM 与 GPT 均返回 200 且回复正确（详见 12.3）|

### 13.2 遇到的坑

1. **官方安装脚本的新安装位置**：现在是 `/root/.local/bin/magpie`，不再写 `/usr/local/bin`。脚本输出提示 `add /root/.local/bin to your PATH`，但 PATH 里旧位置优先时 `magpie --version` 会看不出升级。处理：升级后必须同步到 `/usr/local/bin`（第 6 节模板已包含）。
2. **GUI 依赖提示可忽略**：脚本检测到无 GTK3/WebKitGTK 时自动改装 CLI 版（服务器场景正确行为），提示的 `apt install libwebkit2gtk-4.1-0` 仅桌面版需要。
3. **配置无迁移问题**：`/root/.config/magpie/`（38 个文件）跨版本自动兼容，providers/配额/路由历史全部保留。

### 13.3 升级后验证结果（双模型实测）

```text
GLM  glm-5.3-flash  /v1/messages          → 200, 回复 "2"（问 1+1）, 0.8–2.6s
GPT  gpt-6-luna     /v1/chat/completions  → 200, 回复 "正常", 2.5s
```

实测命令（可直接复用）：

```bash
# GLM（Anthropic 协议，max_tokens 给足，推理模型的预算会被 thinking 消耗）
curl -s -m 90 http://127.0.0.1:3425/v1/messages \
  -H "Content-Type: application/json" -H "x-api-key: magpie" \
  -H "anthropic-version: 2023-06-01" \
  -d '{"model":"zcode-glm/glm-5.3-flash","max_tokens":2000,
       "messages":[{"role":"user","content":"1+1等于几？直接给答案"}]}'

# GPT（OpenAI 协议）
curl -s -m 90 http://127.0.0.1:3425/v1/chat/completions \
  -H "Content-Type: application/json" -H "Authorization: Bearer magpie" \
  -d '{"model":"codex/gpt-6-luna","max_tokens":50,
       "messages":[{"role":"user","content":"回复两个字：正常"}]}'
```

注意：glm-5.3-flash 是推理模型，`max_tokens` 过小（如 50）时输出为空——预算全被内部 thinking 消耗，属正常行为，给足限额即可。

### 13.4 SSH 中断插曲（升级期间）

- 13:27（本地时间）起 SSH 5822 拒绝连接约 20 分钟；现象：主机 ping 正常、DNS 正常、22 端口可建 TCP 但立即被关（`Connection closed by ... port 22`）、IP 直连 5822 同样拒绝。
- 判断为 sshd 重启中或防护策略临时触发（当日频繁 SSH 连接），非机器宕机；13:48 自行恢复。
- 影响评估：升级操作尚未开始，所有历史变更（tmux/脚本/文档/备份）均已落盘，magpie 服务全程未受影响。
- 排查命令记录：`nc -z -G 5 hz.fejxc.top 5822`（端口探测）、`ssh -p 22`（对比测试）、`ping`（区分主机与端口问题）。
