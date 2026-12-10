# AI CLI 局域网离线安装分发系统 — 操作流程书

| 项目 | 值 |
|---|---|
| 文档版本 | 1.1 |
| 更新日期 | 2026-12-10 |
| 权威仓库 | https://github.com/malaxiya2019/ai-cli-installer （分支 `main`） |
| 分发服务器 | 笔记本 `192.168.10.104:8000`（DHCP 静态绑定） |
| 服务名 | `ai-cli-http.service`（systemd） |
| 分发目录 | `~/ai-packages/` |
| 当前版本 | Codex CLI `0.174.0`（Termux 官方包 `0.175.0`）、Claude Code `2.1.340` |
| 安装包规模 | 18 个文件，约 3.4 GB |

> 本流程书面向现场操作人员。原则：**联网环境一次性准备，现场全程离线分发**。
> 客户端只访问笔记本的局域网 HTTP 服务，不访问 GitHub 或任何外网。

---

## 0. 角色与适用范围

- **准备人员**：在有外网的 Ubuntu 笔记本上完成同步与服务部署。
- **现场操作人员**：携带笔记本到场，启动服务，为客户端执行引导脚本。
- **客户端**：Windows / Ubuntu / macOS / Android Termux（aarch64），需与笔记本处于同一局域网。

---

## 1. 固定参数（现场不要随意改动）

| 参数 | 值 | 备注 |
|---|---|---|
| 笔记本 LAN IP | `192.168.10.104` | OpenWrt 路由器已按 MAC 做 DHCP 静态绑定 |
| 笔记本网卡 MAC | 用 `ip link show` 查询 | 实际值不纳入公开仓库；以 `ip link` 显示为准 |
| 网关 | `192.168.10.1` | OpenWrt / Kwrt 路由器 |
| HTTP 端口 | `8000/TCP` | 只绑定 `192.168.10.104`，不监听 `0.0.0.0` |
| 仓库 raw 前缀 | `https://raw.githubusercontent.com/malaxiya2019/ai-cli-installer/main` | 见 `sync-packages.sh` |
| 服务单元 | `deploy/ai-cli-http.service` | 安装到 `/etc/systemd/system/` |

> 若现场网段不是 `192.168.10.0/24`，必须同步修改：
> `bootstrap.sh` 的 `SERVER`、`bootstrap.ps1` 的 `$Server`、`deploy/ai-cli-http.service` 的
> `LISTEN_IP`（端口变了则连 `LISTEN_PORT` 一起改，两处都在 `[Service]` 顶部），
> 以及路由器 DHCP 绑定。

---

## 2. 阶段 A：联网环境一次性准备（在 Ubuntu 笔记本上）

### A1. 环境检查

```bash
command -v git curl python3 sha256sum    # 四个都必须有
ip -4 addr show                          # 确认 192.168.10.104 已生效
curl -I https://github.com               # 确认可访问 GitHub
```

要求：Ubuntu（已在 24.04 / Python 3.12 验证）、可访问 GitHub 与官方下载源。

### A2. 获取仓库

```bash
git clone https://github.com/malaxiya2019/ai-cli-installer.git
cd ai-cli-installer
```

### A3. 同步清单与安装包

```bash
bash sync-packages.sh
```

脚本行为：

1. 从 GitHub 拉取权威 `manifest.json` 到 `~/ai-packages/`（旧版保留为 `manifest.json.prev`）。
2. 下载 `bootstrap.sh`、`bootstrap.ps1`、`bootstrap-termux.sh` 到 `~/ai-packages/`，
   供客户端浏览器或 Termux 取用。
3. 逐个检查安装包：存在且 SHA256 匹配则跳过；缺失或不匹配则按 `source_url` 重新下载并校验。
4. 输出「总数 / 已存在 / 新下载 / 失败」摘要。

**通过标准**：摘要显示 `失败：0`。

### A4. 同步结果复核

```bash
du -sh ~/ai-packages
find ~/ai-packages -type f ! -name '*.part.*' | wc -l   # 首次 22（18 包 + manifest + 3 脚本）；有 .prev 时 23
```

可选：独立重算 SHA256（与清单逐项比对）

```bash
python3 - <<'PY'
import json, hashlib, os
base = os.path.expanduser('~/ai-packages')
m = json.load(open(os.path.join(base, 'manifest.json')))
bad = 0
for p in m['packages']:
    fp = os.path.join(base, p['file'])
    h = hashlib.sha256()
    with open(fp, 'rb') as f:
        for c in iter(lambda: f.read(1 << 20), b''):
            h.update(c)
    ok = h.hexdigest() == p['sha256'].lower()
    print('OK ' if ok else 'BAD', p['file'])
    bad += not ok
print('全部通过' if not bad else f'{bad} 个异常')
PY
```

### A5. 安装并启用 systemd 服务

```bash
sudo install -m644 ~/ai-cli-installer/deploy/ai-cli-http.service /etc/systemd/system/ai-cli-http.service
sudo systemctl daemon-reload
sudo systemctl enable --now ai-cli-http.service
```

> 服务单元会**先等待 `LISTEN_IP` 就绪再启动 Python**：WiFi 晚于开机插入或 DHCP 尚未完成时，
> 状态为 `activating (start)`，日志每 30 秒显示一行「等待 192.168.10.104 就緒…」，
> 取得 IP 后自动转为 `active (running)`，不会出现反复崩溃重启。

> 备选（不用 systemd）：手动启动
> ```bash
> cd ~/ai-packages && nohup python3 -m http.server 8000 \
>   --bind 192.168.10.104 >/tmp/ai-http.log 2>&1 &
> ```

### A6. 服务验证

```bash
systemctl status ai-cli-http.service --no-pager
ss -ltnp | grep ':8000'          # 期望 192.168.10.104:8000，不是 0.0.0.0
curl -fsS http://192.168.10.104:8000/manifest.json | head
for f in bootstrap.sh bootstrap.ps1 bootstrap-termux.sh; do
  curl -fsS -o /dev/null -w "$f %{http_code}\n" "http://192.168.10.104:8000/$f"
done   # 均应为 200
```

通过标准：服务 `active (running)`、只监听 `192.168.10.104:8000`、清單與三個引導腳本 URL 均 200。

> 若此时状态仍是 `activating (start)`，说明笔记本还没拿到 `192.168.10.104`：
> 用 `journalctl -u ai-cli-http.service -n 5` 确认看到「等待 …」即可，不必反复重启服务。

### A7. 防火墙（如启用 UFW）

```bash
sudo ufw allow from 192.168.10.0/24 to any port 8000 proto tcp
sudo ufw reload
sudo ufw status numbered
```

**禁止**使用 `sudo ufw allow 8000/tcp`（会对所有来源开放）。

### A8. 桌面控制台与顶栏指示器（可选，建议安装）

```bash
bash ~/ai-cli-installer/ui/install-ui.sh
```

会安装：桌面图标、应用菜单项、登录自启的迷你小工具、GNOME 顶栏指示器。

- 完整控制台：状态卡片、安装包表、流量图、服务日志、同步/校验/服务操作；
- 迷你模式（`--mini`）：状态灯＋实时速率常驻小窗，可展开完整控制台；
- 顶栏指示器：状态点＋速率，点击可开控制台、开迷你窗、重启服务、复制下载网址。

> 顶栏指示器是新安装的 GNOME Shell 扩展，Wayland 只在会话启动时扫描扩展目录，
> **首次安装后需注销并重新登录一次**；迷你小工具与桌面图标不受影响。

图形界面之外也可用命令查状态：

```bash
python3 ~/ai-cli-installer/ui/ai_cli_center.py --check
python3 ~/ai-cli-installer/ui/ai_cli_center.py --mini
python3 ~/ai-cli-installer/ui/ai_cli_center.py --traffic
```

---

## 3. 阶段 B：现场部署

### B1. 到场检查

- [ ] 笔记本成功连接现场 WiFi/网线，`ip -4 addr show` 显示 `192.168.10.104`。
- [ ] 客户端与笔记本能互相 `ping` 通（同一网段）。
- [ ] 笔记本电源与休眠设置：**关闭自动休眠**，避免服务中断。

### B2. 启动并确认服务

```bash
systemctl status ai-cli-http.service --no-pager
ss -ltnp | grep ':8000'
```

若使用手动方式，确认终端窗口未关闭。

### B3. 客户端连通性验收（任选一台客户端）

```bash
ping 192.168.10.104
curl -fsS http://192.168.10.104:8000/manifest.json | head
```

浏览器打开 `http://192.168.10.104:8000/manifest.json` 能看到 JSON 即通过。

> 若客户端配置了系统代理，请把 `192.168.10.104` 加入代理例外，或临时关闭代理。

---

## 4. 阶段 C：客户端安装

客户端依赖：`curl` + `python3`（Ubuntu 自带；macOS 需 Xcode Command Line Tools；Windows 用 PowerShell，不需要 Python）。

### 4.1 取得引导脚本

- 浏览器下载（推荐）：
  - Ubuntu / macOS：`http://192.168.10.104:8000/bootstrap.sh`
  - Windows：`http://192.168.10.104:8000/bootstrap.ps1`
  - Android Termux：`http://192.168.10.104:8000/bootstrap-termux.sh`
- 或从 U 盘拷贝仓库中的同名脚本。

### 4.2 Windows

```powershell
cd $HOME\Downloads
powershell -NoProfile -ExecutionPolicy Bypass -File .\bootstrap.ps1
```

- 独立命令行 `.exe` 会复制到 `%LOCALAPPDATA%\ai-cli\bin` 并加入用户 PATH。
- 脚本自动 `Unblock-File` 解除文件锁定；SmartScreen 拦截时点「更多信息 → 仍要运行」。
- 安装后**关闭并重新打开 PowerShell**。

### 4.3 Ubuntu / macOS

```bash
cd ~/Downloads
bash bootstrap.sh
```

- 需要时提示输入 sudo 密码。
- 安装位置：`/usr/local/bin/codex`、`/usr/local/bin/claude`。
- macOS 自动清除 `com.apple.quarantine` 标记。

### 4.4 Android Termux（ARM64）

```bash
curl -O http://192.168.10.104:8000/bootstrap-termux.sh
bash bootstrap-termux.sh --check-deps   # 先检测 codex 依赖（可选）
bash bootstrap-termux.sh                # 完整安装
```

- 仅支持 F-Droid / GitHub 版 Termux 的 **aarch64** 设备；Play 商店版与 x86_64/armv7 不支持。
- 不需要 root；安装到 `$PREFIX`（约需 1.5 GB 空间）。
- `--check-deps` 只检测不安装：退出码 `0` 表示依赖可满足，`2` 表示缺基础包，
  需先在联网环境 `pkg install` 列出的包。
- Codex 使用 Termux 官方 `codex` 包；Claude Code 使用官方 musl 二进制 + 修补 loader。
- 若 DNS 解析失败，检查 `$PREFIX/etc/resolv.conf`（详见 `install.md` 7.9）。

### 4.5 安装后验证

```bash
codex --version     # Ubuntu/macOS 0.174.0；Termux 0.175.0
claude --version    # 2.1.340 (Claude Code)
```

命令找不到时：打开新终端；Ubuntu/macOS 执行 `export PATH="/usr/local/bin:$PATH"`；
Termux 执行 `hash -r` 或重开会话。

---

## 5. 版本更新流程

> 清单的权威副本在 GitHub，**禁止现场手改**笔记本上的 `manifest.json`。

1. **取得官方校验值**
   - Codex：`https://api.github.com/repos/openai/codex/releases/tags/rust-v<版本>` 的 asset `digest`。
   - Claude Code：`https://downloads.claude.ai/claude-code-releases/<版本>/manifest.json` 的 `checksum`。
   - Termux Codex：Termux 官方仓库 `packages.termux.dev/apt/termux-main/dists/stable/main/binary-aarch64/Packages`
     中的 `Filename` / `SHA256`。
   - Termux Claude：使用同一 Claude 版本的 `linux-arm64-musl` 构建（checksum 同上 manifest）；
     loader 升级时同步更新 `claude-code-termux-loader` 条目与 SHA256。
2. **更新 GitHub 上的清单**：修改 `manifest.json` 的 `version`、`file`、`source_url`、`sha256`，提交到 `main`。
3. **同步到笔记本**：
   ```bash
   cd ~/ai-cli-installer && git pull
   bash sync-packages.sh
   ```
   确认输出 `失败：0`。
4. **验证**：`curl -fsS http://192.168.10.104:8000/manifest.json | head`，并在任一客户端重跑引导脚本。
5. 旧版本目录可保留用于回滚；`manifest.json.prev` 记录上一版清单。

> HTTP 服务无需重启：`sync-packages.sh` 直接更新 `~/ai-packages/` 下的文件。

---

## 6. 验收清单

| # | 检查项 | 命令 / 方法 | 通过标准 |
|---|---|---|---|
| 1 | 仓库可访问 | `curl -I https://github.com/malaxiya2019/ai-cli-installer` | 200/301 |
| 2 | 安装包齐全 | `find ~/ai-packages -type f ! -name '*.part.*' \| wc -l` | 22 |
| 3 | 校验通过 | `sync-packages.sh` 摘要 | `失败：0` |
| 4 | 服务运行 | `systemctl is-active ai-cli-http.service` | `active` |
| 5 | 监听地址 | `ss -ltnp \| grep ':8000'` | `192.168.10.104:8000` |
| 6 | 清单可下载 | `curl -o /dev/null -w '%{http_code}' .../manifest.json` | 200 |
| 7 | 引导脚本可下载 | 同上 `.../bootstrap.sh`、`.../bootstrap-termux.sh` | 200 |
| 8 | 客户端连通 | 客户端 `curl .../manifest.json` | 200 |
| 9 | 安装成功 | 客户端 `codex --version`、`claude --version` | 版本号正确 |
| 10 | Termux 安装成功 | Termux 中同上两条命令 | 版本号正确 |

---

## 7. 故障排除速查

| 症状 | 检查 | 处理 |
|---|---|---|
| 客户端 `Connection refused` / 超时 | 服务是否运行；IP 是否变化；UFW | `systemctl status ai-cli-http.service`；`ss -ltnp \| grep 8000`；放行 8000 |
| 服务长时间 `activating (start)` | `journalctl -u ai-cli-http.service -n 5` | 正常的等待状态：日志显示「等待 192.168.10.104 就緒…」。确认 WiFi 已连接、DHCP 绑定生效；IP 一出现服务自动启动 |
| 监听在 `0.0.0.0` | `ss -ltnp` | 修改单元里的 `LISTEN_IP`，重载并重启服务 |
| 清单 404 | 文件是否在 `~/ai-packages` | 重跑 `sync-packages.sh` |
| `SHA256 校验失败` | 服务端文件与清单是否一致 | **不要跳过**；重跑 `sync-packages.sh`；核对 GitHub 清单 |
| 客户端代理拦截内网 | 系统/浏览器代理 | 将 `192.168.10.104` 加入代理例外 |
| Windows 执行策略报错 | `Get-ExecutionPolicy` | 使用 `-ExecutionPolicy Bypass -File`，不要永久改系统策略 |
| macOS「无法验证开发者」 | quarantine 标记 | 脚本已清除；仍拦截则到「隐私与安全性」允许 |
| 安装后命令找不到 | PATH | 新开终端；`export PATH="/usr/local/bin:$PATH"` |
| Termux 提示 `required file not found` | 是否绕过启动器直接执行 | 重跑 `bootstrap-termux.sh`，确认 `$PREFIX/bin/claude` 为启动器 |
| Termux 域名解析失败 | `$PREFIX/etc/resolv.conf` | 写入现场可用 `nameserver`（见 `install.md` 7.9） |
| Termux 架构不支持 | `uname -m` | 仅 aarch64/ARM64；x86_64/armv7 无法安装 Claude |
| 同步下载失败 | 网络 / GitHub | 确认可访问 GitHub 与官方下载源后重试 |

完整说明见 [`install.md`](install.md)。

---

## 8. 收尾

现场安装结束后，建议立即关闭分发服务，减少暴露面：

```bash
sudo systemctl stop ai-cli-http.service
```

如需下次现场继续使用，重新 `sudo systemctl start ai-cli-http.service` 即可（开机自启仍保留）。
如不希望开机自启：

```bash
sudo systemctl disable ai-cli-http.service
```

---

## 9. 回滚

**服务回滚**（卸载 systemd 单元）：

```bash
sudo systemctl disable --now ai-cli-http.service
sudo rm -f /etc/systemd/system/ai-cli-http.service
sudo systemctl daemon-reload
```

**清单回滚**：恢复 `~/ai-packages/manifest.json.prev` 为 `manifest.json`（或在 GitHub 上回退提交后重新 `sync-packages.sh`）。

**路由器 DHCP 绑定回滚**（如需）：

```sh
uci delete dhcp.@host[0]; uci commit dhcp; /etc/init.d/dnsmasq restart
```

---

## 附录 A：指令速查

```bash
# 同步安装包
cd ~/ai-cli-installer && bash sync-packages.sh

# 服务管理
sudo systemctl start|stop|restart|status ai-cli-http.service
sudo systemctl enable|disable ai-cli-http.service
journalctl -u ai-cli-http.service -f

# 手动启动（无 systemd）
cd ~/ai-packages && python3 -m http.server 8000 --bind 192.168.10.104

# 连通性自测
curl -fsS http://192.168.10.104:8000/manifest.json | head
ss -ltnp | grep ':8000'

# 桌面控制台
bash ~/ai-cli-installer/ui/install-ui.sh            # 安装桌面快捷方式
python3 ~/ai-cli-installer/ui/ai_cli_center.py --check   # 命令行查状态

# 客户端
bash bootstrap.sh                                   # Ubuntu / macOS
powershell -NoProfile -ExecutionPolicy Bypass -File .\bootstrap.ps1   # Windows
curl -O http://192.168.10.104:8000/bootstrap-termux.sh && bash bootstrap-termux.sh   # Termux
```

## 附录 B：文件与路径

```text
ai-cli-installer/                     # GitHub 仓库
├── README.md
├── install.md                        # 客户端安装说明
├── manifest.json                     # 权威版本清单
├── bootstrap.sh                      # Ubuntu/macOS 引导脚本
├── bootstrap.ps1                     # Windows 引导脚本
├── bootstrap-termux.sh               # Android Termux（aarch64）引导脚本
├── sync-packages.sh                  # 联网笔记本同步脚本
├── ui/                               # 桌面控制台（GTK3）
│   ├── ai_cli_center.py              # 控制台主程序（完整窗口 + 迷你模式）
│   ├── icon.svg
│   ├── ai-cli-center.desktop
│   ├── install-ui.sh                 # 桌面/菜单/自启/顶栏指示器
│   └── gnome-extension/              # GNOME Shell 46 顶栏指示器
│       └── ai-cli-indicator@local/
└── deploy/
    └── ai-cli-http.service           # systemd 分发服务单元

~/ai-packages/                        # 笔记本实际分发目录
├── manifest.json / manifest.json.prev
├── bootstrap.sh / bootstrap.ps1 / bootstrap-termux.sh
├── codex/0.174.0/…                   # 6 个 Codex 安装包
├── claude-code/2.1.340/…             # 7 个 Claude Code 安装包（含 linux-arm64-musl）
└── termux/                           # Termux 官方 codex、musl loader、离线依赖
```

## 附录 C：安全须知

- HTTP 明文传输，仅限受控局域网；同网段可抓包看到清单与安装包。
- 只绑定固定 IP 并用 UFW 限制网段，禁止 `0.0.0.0` 与全来源放行。
- SHA256 只能防损坏/替换，不能证明来源；清单权威性依赖 GitHub 仓库写权限。
- Termux 的 Claude Code 依赖第三方修补 musl loader（Musl-on-Termux，MIT/GPLv3），
  已固定版本与 SHA256；升级前先核对上游发布说明。
- 现场结束后关闭服务；分发第三方软件前确认许可与授权。
