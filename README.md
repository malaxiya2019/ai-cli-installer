# AI CLI 局域网离线安装分发系统

用于在没有外网的现场，为 Windows / Ubuntu / macOS / Android Termux 客户端一键安装
**Codex CLI** 和 **Claude Code**。安装包全部由随身携带的 Ubuntu 笔记本通过局域网 HTTP
服务分发，客户端全程不访问 GitHub 或任何国外网站。

> Termux 仅支持 **aarch64/ARM64** 的 F-Droid 或 GitHub 版 Termux（不支持 Play 商店版）。
> Codex 使用 Termux 官方仓库的 `codex` 包；Claude Code 使用 Anthropic 官方
> `linux-arm64-musl` 二进制，配合 Musl-on-Termux 的修补 loader 在 Termux 中原生运行。

> **清单权威性**：`manifest.json` 的权威副本在 GitHub。笔记本上的副本由 `sync-packages.sh`
> 从 GitHub 拉取，**禁止在笔记本上现场生成或手改**。所有校验以 GitHub 上的清单为准。

---

## 1. 工作原理

```text
            （联网时，一次性准备）
  GitHub ──────────────► Ubuntu 笔记本 ~/ai-packages/
  • manifest.json          • manifest.json（从 GitHub 拉取）
  • bootstrap 脚本         • bootstrap.sh / bootstrap.ps1（从 GitHub 拉取）
                           • 各平台安装包（按 source_url 下载并校验）
                                     │
                                     │ 局域网 HTTP（无外网）
                                     ▼
          Windows / Ubuntu / macOS / Android Termux 客户端
                    • 下载 manifest.json
                    • 按平台/架构筛选安装包
                    • SHA256 校验
                    • 静默安装 + 版本验证
```

关键约束：

- 客户端只访问 `http://<笔记本IP>:8000/...`，不访问任何外网或 GitHub 地址。
- 下载与安装分离：**同步**在联网环境完成，**安装**在现场离线完成。
- SHA256 只能防止文件损坏/被替换，不能证明来源真实性；清单的权威性来自 GitHub 仓库。
- HTTP 无加密、无认证，必须用 `--bind <局域网IP>` 和 UFW 限制为内网访问。

---

## 2. 仓库结构

```text
ai-cli-installer/
├── README.md              # 项目说明、使用流程、IP 配置指引（本文件）
├── RUNBOOK.md             # 操作流程书（速查卡）：准备/部署/验收/更新/回滚
├── 操作流程說明書.md        # 完整操作手册（Markdown 源）
├── 操作流程說明書.pdf       # 完整操作手册（可打印，A4）
├── 操作流程說明書.docx      # 完整操作手册（可编辑）
├── install.md             # 客户端安装说明、SmartScreen/quarantine 处理、常见问题
├── manifest.json          # 版本清单（真实版本 + 官方 SHA256）
├── bootstrap.sh           # Ubuntu/macOS 引导脚本（检测到 Termux 时自动转交）
├── bootstrap.ps1          # Windows 引导脚本
├── bootstrap-termux.sh    # Android Termux（aarch64）引导脚本
├── sync-packages.sh       # 在联网笔记本上运行：拉清单 + 同步安装包
├── ui/                    # 桌面控制台（GTK3，可选）
│   ├── ai_cli_center.py   # 控制台主程序（完整窗口 + 迷你模式）
│   ├── icon.svg           # 桌面图标
│   ├── ai-cli-center.desktop
│   ├── install-ui.sh      # 安装桌面/菜单/自启/顶栏指示器
│   └── gnome-extension/   # GNOME 顶栏指示器（Shell 46）
│       └── ai-cli-indicator@local/
│           ├── metadata.json
│           └── extension.js
└── deploy/
    └── ai-cli-http.service # systemd 分发服务单元
```

`sync-packages.sh` 运行后，笔记本上的 `~/ai-packages/` 结构如下：

```text
~/ai-packages/
├── manifest.json
├── manifest.json.prev     # 上一版清单（便于回滚排查）
├── bootstrap.sh           # 供客户端浏览器下载
├── bootstrap.ps1          # 供客户端浏览器下载
├── bootstrap-termux.sh    # 供 Termux 客户端下载
├── termux/
│   ├── codex_0.175.0_aarch64.deb          # Termux 官方 codex 包
│   ├── musl-on-termux-aarch64.zip         # 修补后的 musl loader
│   └── deps/                              # codex 的离线依赖
├── codex/
│   └── 0.174.0/
│       ├── codex-x86_64-unknown-linux-musl.tar.gz
│       ├── codex-aarch64-unknown-linux-musl.tar.gz
│       ├── codex-x86_64-apple-darwin.tar.gz
│       ├── codex-aarch64-apple-darwin.tar.gz
│       ├── codex-x86_64-pc-windows-msvc.exe
│       └── codex-aarch64-pc-windows-msvc.exe
└── claude-code/
    └── 2.1.340/
        ├── linux-x64/claude
        ├── linux-arm64/claude
        ├── linux-arm64-musl/claude       # Termux 使用此构建
        ├── darwin-x64/claude
        ├── darwin-arm64/claude
        ├── win32-x64/claude.exe
        └── win32-arm64/claude.exe
```

`manifest.json` 中的 `file` 字段就是相对于 `~/ai-packages/` 的路径，客户端按原样拼接 URL 下载。

---

## 3. 一次性准备（在有外网的 Ubuntu 笔记本上）

### 3.1 填写仓库地址与真实校验值

1. 把本仓库推到自己的 GitHub（建议公开或至少让笔记本能访问）。
2. 修改 `sync-packages.sh` 顶部的 `REPO_RAW_BASE`：

   ```bash
   REPO_RAW_BASE="https://raw.githubusercontent.com/malaxiya2019/ai-cli-installer/main"
   ```

3. 当前 `manifest.json` 已填入真实版本和校验值：
   - Codex：GitHub Release API 的 asset `digest`（`rust-v0.174.0`）。
   - Claude Code：`downloads.claude.ai/.../manifest.json` 的官方 `checksum`（`2.1.340`）。
   升级版本时，必须重新从上述官方来源取得 version/file/source_url/sha256，并在 **GitHub 上**更新清单，
   不要用现场下载的文件临时生成后写回笔记本上的副本——清单必须以 GitHub 为准。
4. 核对 `manifest.json` 中的 `version`、`file`、`source_url` 与实际官方发布一致。

### 3.2 同步清单和安装包

```bash
git clone https://github.com/malaxiya2019/ai-cli-installer.git
cd ai-cli-installer
bash sync-packages.sh
```

脚本会：

- 从 GitHub 拉取 `manifest.json` 到 `~/ai-packages/`
- 检查每个安装包是否存在、SHA256 是否匹配
- 对缺失/不匹配的文件按 `source_url` 下载并重新校验
- 把 `bootstrap.sh`、`bootstrap.ps1` 也下载到 `~/ai-packages/`，供客户端用浏览器获取
- 输出“总数 / 已存在 / 新下载 / 失败”的摘要

> 当前清单包含 18 个文件（Codex `0.174.0`、Termux 官方 Codex `0.175.0`、Claude Code `2.1.340`），
> 总体积约 3.4 GB。其中 Termux 条目约 400 MB：Codex `.deb` 约 86 MB、Claude
> `linux-arm64-musl` 约 313 MB，另有 musl loader 和少量依赖。如只面向部分平台，
> 可在清单中删除不需要的条目以减少同步流量。清单一旦与实际文件不一致，客户端会
> 按设计在校验阶段拒绝安装。

### 3.3 固定笔记本的局域网 IP

现场维护 IP 很麻烦，建议在路由器上给笔记本做 **DHCP 静态绑定**：

1. 查笔记本无线/有线网卡的 MAC 地址：

   ```bash
   ip link show
   ```

2. 登录路由器管理页 → DHCP / 地址保留（静态租约）→ 绑定该 MAC 到固定 IP，例如 `192.168.10.104`。
3. 重新连接网络，确认地址生效：

   ```bash
   ip -4 addr show
   ip route | head
   ```

4. 把该 IP 同步写进三处：

   - `bootstrap.sh` 顶部的 `SERVER`
   - `bootstrap.ps1` 顶部的 `$Server`
   - `bootstrap-termux.sh` 顶部的 `SERVER`

   例如：

   ```bash
   SERVER="http://192.168.10.104:8000"
   ```

   ```powershell
   $Server = "http://192.168.10.104:8000"
   ```

### 3.4 启动局域网 HTTP 服务

```bash
cd "$HOME/ai-packages"
python3 -m http.server 8000 --bind 192.168.10.104
```

要点：

- 必须用 `--bind <局域网IP>`，**不要**使用 `0.0.0.0`，避免监听在所有网卡上。
- 确认只绑定在目标地址：

  ```bash
  ss -ltnp | grep ':8000'
  ```

  期望看到 `192.168.10.104:8000`，而不是 `0.0.0.0:8000` 或 `[::]:8000`。

- 保持终端窗口不要关闭。需要后台运行时：

  ```bash
  cd "$HOME/ai-packages"
  nohup python3 -m http.server 8000 --bind 192.168.10.104 \
    >/tmp/ai-http.log 2>&1 &
  ```

- 自测清单可访问：

  ```bash
  curl -fsS http://192.168.10.104:8000/manifest.json | head
  ```

### 3.5 UFW 只允许内网访问 8000 端口

```bash
sudo ufw status verbose
sudo ufw allow from 192.168.10.0/24 to any port 8000 proto tcp
sudo ufw reload
sudo ufw status numbered
```

注意：

- **不要**执行 `sudo ufw allow 8000/tcp`，那会对所有来源开放端口。
- 上面的规则只允许 `192.168.10.0/24` 网段访问 8000/TCP；请把网段换成你现场实际使用的内网网段。
- 如果 UFW 默认入站策略是 `deny`，只需上述 allow 规则即可。

### 3.6 桌面控制台与顶栏指示器（可选，推荐现场使用）

仓库自带 GTK3 控制台和 GNOME 顶栏指示器，把日常操作集中到桌面：

```bash
bash ui/install-ui.sh
```

安装内容：

- 桌面图标「AI CLI 分發中心」和应用菜单项
- 登录后自动启动**迷你小工具**（状态灯 + 实时收发速率，可一键展开完整控制台）
- GNOME 顶栏指示器（状态点 + 速率，点击展开菜单：开控制台 / 开迷你窗 / 重启服务 / 复制下载网址）

> 顶栏指示器是新增的 GNOME Shell 扩展。GNOME Wayland 只在会话启动时扫描扩展目录，
> **首次安装后需要注销并重新登录一次**，顶栏才会出现状态点。迷你小工具和桌面图标不受影响。

完整控制台功能：

- 一屏显示服务状态、监听地址、分发 IP、安装包齐全度与版本
- 「启动 / 停止 / 重启服务」：自动先执行 `daemon-reload`，弹窗输入密码授权
- 「同步安装包」：在后台运行 `sync-packages.sh`，输出实时显示
- 「校验 SHA256」：逐个重算安装包哈希并标记通过/缺失
- 「流量」页：最近 3 分钟网卡收/发速率柱状图、本次累计流量
- 查看服务日志、复制客户端下载网址与安装命令

无需额外依赖（Ubuntu 自带 `python3-gi`）。也可不开图形界面：

```bash
python3 ui/ai_cli_center.py --check      # 输出当前状态
python3 ui/ai_cli_center.py --mini       # 直接打开迷你小工具
python3 ui/ai_cli_center.py --traffic    # 打开并定位到流量页
```

程序是单实例的：再次启动会唤出已有窗口，而不是重复开一份。

---

## 4. 客户端如何拿到引导脚本

两种方式，任选其一：

1. **浏览器下载**（推荐）：客户端连上同一局域网后，打开：

   - Ubuntu / macOS：`http://192.168.10.104:8000/bootstrap.sh`
   - Windows：`http://192.168.10.104:8000/bootstrap.ps1`
   - Android Termux：`http://192.168.10.104:8000/bootstrap-termux.sh`

   另存到本地即可。`sync-packages.sh` 已把这三个脚本同步到 `~/ai-packages/`。

2. **U 盘拷贝**：把仓库里的 `bootstrap.sh` / `bootstrap.ps1` / `bootstrap-termux.sh`
   直接复制到 U 盘，带到现场。

客户端不需要下载 `manifest.json` 或安装包——引导脚本会自动从 `$SERVER` 获取。

---

## 5. 客户端执行

客户端需要 `curl` 和 `python3`（Ubuntu 默认自带；macOS 需预先安装 Xcode Command Line Tools；
Windows 使用 PowerShell 自带能力，不需要 Python）。Termux 使用 `curl`、`unzip`、`dpkg`，
这些均在 Termux 基础包中，**不需要 python3**。详见 [install.md](install.md)。

> **不要混用**：Windows 只能运行 `bootstrap.ps1`（不能运行 `.sh`）；Ubuntu/macOS 只能运行
> `bootstrap.sh`；Termux 使用 `bootstrap-termux.sh`（`bootstrap.sh` 检测到 Termux 时也会
> 自动转交）。各脚本内置系统/架构判断，不通用。

### Ubuntu

```bash
bash bootstrap.sh
```

### macOS

```bash
bash bootstrap.sh
```

### Windows（PowerShell）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\bootstrap.ps1
```

### Android Termux（ARM64）

```bash
curl -O http://192.168.10.104:8000/bootstrap-termux.sh
bash bootstrap-termux.sh --check-deps   # 先检测 codex 依赖（可选）
bash bootstrap-termux.sh                # 完整安装
```

`--check-deps` 只检测不安装：会逐项检查 `codex` 与 `git` 的依赖，区分可自动安装的
随附包和需要先 `pkg install` 的基础包；退出码 `0` 表示可安装，`2` 表示缺基础包。

所有文件安装到 `$PREFIX`（不需要 root）；完成后执行 `codex --version` 与
`claude --version` 验证。详细步骤、DNS 与登录注意事项，见 [install.md](install.md)。

详细步骤、SmartScreen / Gatekeeper 处理、常见错误，见 [install.md](install.md)。

---

## 6. 安全说明

- HTTP 是明文传输，同网段的人可以抓包看到清单和安装包内容。仅建议在受控的现场局域网使用。
- 最小版本不做认证。如现场风险较高，可选做法：
  - 在笔记本上再套一层 nginx，启用 HTTP Basic Auth；
  - 使用随机端口 + 随机路径仅作混淆（不能替代认证）；
  - 安装完成后立即关闭 HTTP 服务（`Ctrl+C` 或 `pkill -f "http.server 8000"`）。
- SHA256 由 GitHub 上的清单提供，能防止传输损坏和文件被替换；但清单本身若被篡改，校验也会失效。请保护好仓库写权限。
- Termux 的 Claude Code 需要第三方修补 musl loader（[Musl-on-Termux](https://github.com/Ryovx/Musl-on-Termux)，
  MIT/GPLv3）。清单中的 loader 固定到 `v1.2.6-termux` 并校验 SHA256；升级前请先核对上游发布说明。
- 分发第三方安装包前，请确认许可条款，仅用于已获授权的安装场景。

---

## 7. 许可声明

本仓库只包含脚本和清单，不包含任何第三方安装包本体。分发和安装 Codex CLI、Claude Code
及其他第三方软件时，请遵守对应软件的许可协议和使用条款，并确认你已获得在目标设备上
安装、分发的授权。本仓库不授予任何第三方软件的再分发许可。
