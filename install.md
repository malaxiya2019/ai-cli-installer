# 客户端安装说明

本文件面向现场负责安装的人员。客户端只访问局域网 HTTP 服务
`http://<笔记本IP>:8000/...`，不需要外网，也不需要访问 GitHub。

---

## 1. 安装前检查

在客户端上完成以下检查，再运行引导脚本：

1. 客户端与 Ubuntu 笔记本在**同一局域网**（同一路由器/交换机，能互相 ping 通）。
2. 浏览器能打开：

   ```text
   http://192.168.10.104:8000/manifest.json
   ```

   能显示 JSON 内容即说明 HTTP 服务和防火墙都正常。IP 以现场实际配置为准。
3. `bootstrap.sh` / `bootstrap.ps1` / `bootstrap-termux.sh` 顶部的
   `SERVER` / `$Server` 已改成现场 IP。如果 IP 不同，请先修改脚本再运行，否则会下载失败。

4. 客户端依赖：`curl` 和 `python3`（引导脚本用它解析 JSON）。
   - Ubuntu 默认自带。
   - macOS 需要已安装 Xcode Command Line Tools（`xcode-select --install`）；
     完全离线的新 Mac 请提前由安装人员准备。
   - Windows 使用 PowerShell 自带能力，不需要 Python。
   - Termux 使用 `curl`、`unzip`、`dpkg`、`awk`（均在 Termux 基础包中），不需要 Python。

引导脚本会自动完成：

- 下载清单 → 按系统和架构筛选条目 → 下载安装包 → SHA256 校验
- 解除 Windows 文件锁定 / macOS quarantine 标记
- 安装 → 执行 `codex --version` 和 `claude --version` 验证

---

## 2. Ubuntu 安装

### 2.1 运行

把 `bootstrap.sh` 放到任意目录（例如 `~/Downloads`），执行：

```bash
cd ~/Downloads
bash bootstrap.sh
```

需要时脚本会通过 `sudo` 提示输入密码。请使用有 sudo 权限的账户运行。

### 2.2 脚本做了什么

- `.deb`：`sudo dpkg -i` 安装；若缺依赖，自动执行 `sudo apt-get -f install -y` 后重试。
- `.tar.gz`：解压后把可执行文件安装到 `/usr/local/bin` 并 `chmod 0755`。
- 无扩展名裸二进制（Claude Code 官方分发格式）：直接安装到 `/usr/local/bin` 并 `chmod +x`。
- 最后验证：

  ```bash
  codex --version
  claude --version
  ```

### 2.3 离线环境的依赖问题

`apt-get -f install` 在无外网时无法自动下载依赖。请提前在联网机器上准备依赖包：

```bash
# 在有网的 Ubuntu 上，架构需与现场一致
sudo apt-get install --download-only -y <缺失的依赖包名>
# 依赖 .deb 默认缓存在 /var/cache/apt/archives/
```

把所有依赖 `.deb` 一并带到现场，先 `sudo dpkg -i *.deb`，再运行引导脚本。
或者改用不依赖系统库的 `.tar.gz` 版本。

---

## 3. macOS 安装

### 3.1 运行

```bash
cd ~/Downloads
bash bootstrap.sh
```

需要安装权限时，脚本会通过 `sudo` 提示输入密码。

### 3.2 脚本做了什么

- 下载后自动执行 `xattr -d com.apple.quarantine <安装包>`，避免 Gatekeeper 拦截。
- `.pkg`：`sudo installer -pkg <包> -target /` 安装。
- `.tar.gz`：解压到 `/usr/local/bin` 并 `chmod +x`，再清除已安装文件的 quarantine 标记。
- 无扩展名裸二进制（Claude Code 官方分发格式）：直接安装到 `/usr/local/bin`，并清除 quarantine 标记。
- 最后验证 `codex --version` 和 `claude --version`。

### 3.3 Gatekeeper / quarantine 处理

下载来的 `.pkg` / 二进制会被 macOS 打上 `com.apple.quarantine` 标记，导致
“无法打开，因为无法验证开发者”。引导脚本已自动处理，包括：

```bash
xattr -d com.apple.quarantine ~/Downloads/xxx.pkg
sudo xattr -d com.apple.quarantine /usr/local/bin/claude
```

如果仍被系统拦截：

1. 打开“系统设置 → 隐私与安全性”，在页面底部找到被拦截的应用，点击“仍要打开”。
2. 再次运行时选择“打开”。
3. 实在无法解除时，可手动执行：

   ```bash
   xattr -dr com.apple.quarantine /usr/local/bin/claude
   xattr -dr com.apple.quarantine /usr/local/bin/codex
   ```

> `xattr -d` 只是去掉“来自网络”的标记，不会绕过系统完整性保护（SIP）。

---

## 4. Windows 安装

### 4.1 运行

1. 把 `bootstrap.ps1` 保存到本地（例如 `C:\Users\<你>\Downloads`）。
2. 打开 PowerShell（不需要管理员，独立命令行程序安装到用户目录）。
3. 执行：

   ```powershell
   cd $HOME\Downloads
   powershell -NoProfile -ExecutionPolicy Bypass -File .\bootstrap.ps1
   ```

如果当前就在 PowerShell 里，也可以：

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\bootstrap.ps1
```

`-Scope Process` 只影响当前窗口，关闭后失效，不会修改系统策略。

### 4.2 SmartScreen 与文件锁定

从浏览器或网络共享下载的 `.exe` / `.msi` 会带上 Mark-of-the-Web，触发
“Windows 已保护你的电脑”。引导脚本已对下载文件自动执行：

```powershell
Unblock-File -Path .\<安装包>
```

如果 SmartScreen 仍然拦截安装器：

1. 点击“更多信息” → “仍要运行”。
2. 或在文件属性里勾选“解除锁定”。
3. 或手动执行：

   ```powershell
   Unblock-File -Path .\claude-2.0.55-x64.exe
   ```

### 4.3 脚本做了什么

- 独立命令行 `.exe`（文件名以 `codex` / `claude` 开头）：复制到
  `%LOCALAPPDATA%\ai-cli\bin`，解除锁定，并把该目录加入**用户 PATH**。
- `.msi`：`msiexec /i <包> /qn /norestart` 静默安装。
- 其他 `.exe` 安装器：以 `/S /norestart` 静默参数运行（若安装器不支持该参数，
  请改用官方独立命令行版本）。
- 最后验证 `codex --version` 和 `claude --version`。

安装完成后请**关闭并重新打开终端**，让新的用户 PATH 生效。

### 4.4 脚本文件编码

`bootstrap.ps1` 含中文提示。用 Windows PowerShell 5.1 运行时，建议把文件保存为
**UTF-8 with BOM**，否则中文可能显示为乱码（不影响安装逻辑）。VS Code 状态栏可切换
“UTF-8 with BOM”；记事本“另存为”时选择 UTF-8。

---

## 5. Android Termux 安装（ARM64）

### 5.1 前提条件

- 使用 **F-Droid 或 GitHub Releases** 安装的 Termux，**不要使用 Play 商店版**
  （Play 商店版已停止更新，`dpkg`/包路径行为不同）。
- 设备为 **aarch64 / ARM64**；不支持 x86_64 与 armv7。
- 建议至少预留 **1.5 GB** 空间：Claude 二进制约 313 MB，Codex 安装后约 336 MB，
  外加下载临时文件。
- Termux 基础包已包含 `curl`、`unzip`、`dpkg`、`awk`、`sha256sum`。若提示缺失，
  先在可联网环境执行 `pkg install curl unzip dpkg coreutils`。

### 5.2 运行

先检测 `codex` 依赖（可选，不下载、不安装）：

```bash
curl -O http://192.168.10.104:8000/bootstrap-termux.sh
bash bootstrap-termux.sh --check-deps
```

该模式会逐项检查 `codex` 及其 `git` 依赖，并区分「可由分发包自动安装」和
「必须先在联网环境 `pkg install`」两类。全部满足时退出码为 `0`，缺基础包时为 `2`。

确认后再完整安装：

```bash
bash bootstrap-termux.sh
```

不需要 root，也不会修改 `~/.bashrc`。所有文件安装到 `$PREFIX`
（通常为 `/data/data/com.termux/files/usr`）：

- `$PREFIX/bin/codex`：Termux 官方 `codex` 包
- `$PREFIX/bin/claude`：启动器
- `$PREFIX/lib/claude-musl/`：Claude 官方 musl 二进制 + 修补 loader
- `$PREFIX/lib/`：musl loader 运行时

### 5.3 脚本做了什么

1. 下载清单，筛选 `platform=termux / arch=arm64` 的条目。
2. **安装 `codex` 前检测依赖**：`git`、`libc++`、`openssl`、`libcurl`、`libexpat`、
   `libiconv`、`less`、`zlib`、`pcre2`、`ncurses`；`git`/`libiconv`/`pcre2` 缺失时
   自动使用随附 `.deb`，其余基础包缺失则中止并给出 `pkg install` 命令。
3. 下载并校验 Termux 官方 `codex` `.deb`（以及缺失时的离线依赖）。
4. 下载并校验 Claude Code 官方 `linux-arm64-musl` 二进制。
5. 解压 Musl-on-Termux 修补 loader，创建 `claude` 启动器：
   - 清除 Termux 注入的 `LD_PRELOAD`（Bionic 库会与 musl 冲突）；
   - 设置 `MUSL_ON_TERMUX=1`，让 loader 从 `$PREFIX/etc/resolv.conf` 读取 DNS；
   - 用 loader 直接执行 Claude 二进制。
6. 执行 `codex --version` 与 `claude --version` 验证。

### 5.4 Termux 特有注意事项

- **DNS**：修补 loader 读取 `$PREFIX/etc/resolv.conf`；若不存在或为空，会依次回退到
  `1.1.1.1`、`8.8.8.8`、`127.0.0.1`。如果域名解析失败，可手动写入现场可用的
  `nameserver`。
- **登录**：Claude Code 的 OAuth 在部分 Termux 环境中不稳定，可改用
  `ANTHROPIC_API_KEY`。Codex 若无法拉起浏览器，可在其他设备完成登录后复制
  `~/.codex/` 配置，或使用 `codex login --api-key`。
- **升级**：离线现场不要执行 `pkg upgrade`；升级安装包应由维护人员重新同步
  `manifest.json` 后再运行本脚本。
- **卸载**：`pkg uninstall codex` 可移除 Codex；Claude 需手动删除
  `$PREFIX/bin/claude`、`$PREFIX/lib/claude-musl/`。

---

## 6. 安装后验证

在任意终端执行：

```bash
codex --version
claude --version
```

应分别输出版本号且退出码为 0。如果命令找不到：

- Ubuntu / macOS：`export PATH="/usr/local/bin:$PATH"`，或重新打开终端。
- Windows：关闭并重新打开 PowerShell；检查用户 PATH 是否包含
  `%LOCALAPPDATA%\ai-cli\bin`。
- Termux：确认 `$PREFIX/bin` 在 PATH 中，执行 `hash -r` 或重新打开会话。

---

## 7. 常见错误与处理

### 7.1 下载失败 / 连接被拒绝

现象：`无法下载 manifest.json`、`Connection refused`、超时。

检查顺序：

```bash
# 在客户端执行
ping 192.168.10.104
curl -v http://192.168.10.104:8000/manifest.json
```

- 笔记本的 HTTP 服务是否仍在运行（终端是否被关闭）。
- `SERVER` 是否写错，IP 是否变化（建议路由器做静态绑定）。
- 两台机器是否在同一网段；UFW 是否只放行了 8000 端口。
- 笔记本是否用 `--bind` 绑定到了正确网卡，`ss -ltnp | grep 8000` 是否显示目标 IP。
- 客户端公司网络/系统代理是否拦截了内网请求：临时关闭代理或在代理中排除该 IP。

### 7.2 SHA256 校验失败

现象：`SHA256 校验失败` 或 `SHA256 不匹配`。

处理：

1. **不要跳过校验继续安装。**
2. 在笔记本上重新运行 `sync-packages.sh`，让它重新拉清单并重下文件。
3. 若仍失败：GitHub 清单里的校验值与官方发布文件不一致，或 `source_url` 指向了旧版本。
   以官方发布页的校验值为准更新 `manifest.json`。
4. 传输过程损坏也会导致该错误；局域网一般不会，但仍建议重试一次。

### 7.3 权限不足

- Ubuntu / macOS：用有 sudo 权限的账户运行；不要用 `sudo bash bootstrap.sh`
  （会让脚本以 root 运行，但仍可能缺少用户环境变量）。脚本会在需要时自动调用 sudo。
- `/usr/local/bin` 不可写时：确认磁盘未满、目录权限正常。
- Windows：`.msi` 若要求管理员权限，请右键“以管理员身份运行 PowerShell”后重试。

### 7.4 PowerShell 执行策略限制

现象：`无法加载文件 ... 因为在此系统上禁止运行脚本`。

用：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\bootstrap.ps1
```

或只对当前会话放开：

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

不要随意把系统级策略永久改成 `Unrestricted`。

### 7.5 macOS 提示“无法验证开发者”

见 3.3。先确认脚本已执行 `xattr -d com.apple.quarantine`；仍不行则到
“系统设置 → 隐私与安全性”里允许。

### 7.6 安装成功但命令找不到

- 重新打开终端（PATH 在旧会话中不会刷新）。
- Ubuntu / macOS：确认安装位置：

  ```bash
  ls -l /usr/local/bin/codex /usr/local/bin/claude
  command -v codex
  command -v claude
  ```

- Windows：确认 `%LOCALAPPDATA%\ai-cli\bin\claude.exe` 存在，并检查用户 PATH。

### 7.7 `.deb` 依赖安装失败

`apt-get -f install` 需要能访问软件源。离线现场请按 2.3 预先准备依赖包，
或改用 `.tar.gz` 安装包。

### 7.8 Termux 提示 `cannot execute: required file not found`

说明 `claude` 直接执行了官方 musl 二进制，而不是通过启动器。请确认：

```bash
head -5 "$PREFIX/bin/claude"          # 应包含 MUSL_ON_TERMUX=1 与 ld-musl-aarch64.so.1
ls -l "$PREFIX/lib/claude-musl/"      # 应有 claude、ld-musl-aarch64.so.1、libc.so
```

如果启动器被覆盖，重新运行 `bootstrap-termux.sh` 即可恢复。

### 7.9 Termux 域名解析失败（`EAI_AGAIN`）

Termux 不能读取 Android 的 `/etc/resolv.conf`。修补 loader 会读取
`$PREFIX/etc/resolv.conf`，若解析失败请写入现场可用的 DNS：

```bash
echo 'nameserver 192.168.10.1' > "$PREFIX/etc/resolv.conf"
```

把 `192.168.10.1` 换成现场路由器或可用的 DNS 地址。

---

## 8. 许可声明

本安装流程仅用于**已获授权**的设备安装场景。Codex CLI、Claude Code 及所有第三方
安装包均受各自许可协议和使用条款约束；分发前请确认许可条款允许此类使用，
不要将安装包用于未授权的再分发。本仓库不提供、也不授予任何第三方软件的许可。
