#!/usr/bin/env bash
#
# AI CLI 局域网离线安装引导脚本（Ubuntu / macOS）
# 功能：从局域网 HTTP 服务下载 manifest.json 和安装包，校验 SHA256 后安装，
#       并验证 codex / claude 命令。全程不访问 GitHub 或任何外网地址。
#
# 用法：
#   bash bootstrap.sh
#
# 注意：Windows 请使用 bootstrap.ps1；Termux/Android 请使用 bootstrap-termux.sh
#       （本脚本检测到 Termux 时会自动转交给它）。
#
set -Eeuo pipefail

# ==================== 可修改配置 ====================
# 局域网分发服务器的地址（Ubuntu 笔记本固定 IP + 8000 端口）
SERVER="http://192.168.10.104:8000"
# ====================================================

log()  { printf '\033[1;32m[信息]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[警告]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[错误]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# ---------- Termux 转交 ----------
# Termux 的 libc 是 Bionic，不能使用 Ubuntu 的 glibc 安装包，也不能写 /usr/local/bin。
# 检测到 Termux 时改走 bootstrap-termux.sh（安装到 $PREFIX，不需要 root）。
if [ -n "${TERMUX_VERSION:-}" ] || [ "${PREFIX:-}" = "/data/data/com.termux/files/usr" ]; then
  log "检测到 Termux 环境，改用 bootstrap-termux.sh。"
  command -v curl >/dev/null 2>&1 || die "Termux 需要 curl。请先执行：pkg install curl"
  SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-}")" 2>/dev/null && pwd || echo .)"
  if [ -f "$SELF_DIR/bootstrap-termux.sh" ]; then
    log "使用同目录的：$SELF_DIR/bootstrap-termux.sh"
    bash "$SELF_DIR/bootstrap-termux.sh"
    exit $?
  fi
  TMP_TERMUX="$(mktemp "${TMPDIR:-/tmp}/bootstrap-termux.XXXXXX")"
  trap 'rm -f "$TMP_TERMUX"' EXIT
  log "下载 Termux 引导脚本：$SERVER/bootstrap-termux.sh"
  if ! curl --noproxy '*' -fsSL --connect-timeout 10 --retry 3 --retry-delay 2 \
        -o "$TMP_TERMUX" "$SERVER/bootstrap-termux.sh"; then
    die "无法下载 bootstrap-termux.sh。请确认服务器上的脚本已由 sync-packages.sh 同步，
  或用浏览器/U 盘把 bootstrap-termux.sh 放到本地后直接执行。"
  fi
  bash "$TMP_TERMUX"
  exit $?
fi

# ---------- 依赖与临时目录 ----------
need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少命令 $1。Ubuntu 请先安装：sudo apt-get install -y $2；macOS 请安装 Xcode Command Line Tools。"
}

need_cmd curl curl
need_cmd python3 python3
need_cmd tar tar

if command -v sha256sum >/dev/null 2>&1; then
  :
elif command -v shasum >/dev/null 2>&1; then
  :
else
  die "找不到 sha256sum 或 shasum，无法校验安装包完整性。Ubuntu 请安装 coreutils，macOS 自带 shasum。"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ai-cli-installer.XXXXXX")" \
  || die "无法创建临时目录，请检查磁盘空间和权限。"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

# root 权限封装：已经是 root 就直接执行，否则调用 sudo
as_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    command -v sudo >/dev/null 2>&1 || die "安装需要 root 权限，但系统没有 sudo。请用 root 账户运行本脚本。"
    sudo "$@"
  fi
}

# ---------- 识别操作系统与架构 ----------
OS="$(uname -s)"
MACHINE="$(uname -m)"

case "$OS" in
  Linux)
    PLATFORM="ubuntu"
    case "$MACHINE" in
      x86_64|amd64)   ARCH="amd64" ;;
      aarch64|arm64)  ARCH="arm64" ;;
      *) die "不支持的 Linux 架构：$MACHINE。本脚本仅支持 amd64 / arm64。" ;;
    esac
    ;;
  Darwin)
    PLATFORM="macos"
    case "$MACHINE" in
      x86_64) ARCH="x86_64" ;;
      arm64)  ARCH="arm64"  ;;
      *) die "不支持的 macOS 架构：$MACHINE。本脚本仅支持 x86_64 / arm64。" ;;
    esac
    # 判断是否在 Apple Silicon 上通过 Rosetta 运行了 x86_64 shell
    if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ] && [ "$ARCH" = "x86_64" ]; then
      warn "检测到 Apple Silicon 机器运行了 x86_64 环境，已按 arm64 选择安装包。"
      ARCH="arm64"
    fi
    ;;
  *)
    die "不支持的操作系统：$OS。Windows 请使用 bootstrap.ps1；本脚本仅支持 Ubuntu 和 macOS。"
    ;;
esac

# 安装目录统一使用 /usr/local/bin（macOS 上由安装包决定时以安装包为准）
export PATH="/usr/local/bin:$PATH"
hash -r 2>/dev/null || true

log "目标平台：$PLATFORM / $ARCH"
log "分发服务器：$SERVER"
log "临时工作目录：$WORK"

# ---------- 下载清单 ----------
MANIFEST="$WORK/manifest.json"
log "下载清单：$SERVER/manifest.json"
if ! curl --noproxy '*' -fsSL --connect-timeout 10 --retry 3 --retry-delay 2 \
      -o "$MANIFEST" "$SERVER/manifest.json"; then
  die "无法下载 manifest.json。请依次检查：
  1) Ubuntu 笔记本的 HTTP 服务是否已启动（python3 -m http.server 8000 --bind <IP>）；
  2) SERVER 变量是否正确（当前为 $SERVER）；
  3) 两台机器是否在同一局域网、UFW 是否放行了 8000 端口；
  4) 用浏览器打开 $SERVER/manifest.json 是否能正常显示。"
fi

[ -s "$MANIFEST" ] || die "下载到的 manifest.json 为空，请检查服务器上的文件。"

# ---------- 解析清单并筛选当前平台的安装包 ----------
ENTRIES="$WORK/entries.tsv"
log "解析清单，筛选 codex 和 claude-code 的 $PLATFORM/$ARCH 安装包"

if ! python3 - "$MANIFEST" "$PLATFORM" "$ARCH" > "$ENTRIES" <<'PY'
import json
import sys

manifest_path, platform, arch = sys.argv[1], sys.argv[2], sys.argv[3]

try:
    with open(manifest_path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception as exc:
    print("MANIFEST_ERROR: manifest.json 不是合法 JSON：%s" % exc, file=sys.stderr)
    sys.exit(2)

packages = data.get("packages")
if not isinstance(packages, list):
    print("MANIFEST_ERROR: manifest.json 缺少 packages 数组", file=sys.stderr)
    sys.exit(2)

required = ("software", "platform", "arch", "version", "file", "sha256", "source_url")
wanted = ("codex", "claude-code")
found = set()

for pkg in packages:
    if not isinstance(pkg, dict):
        print("MANIFEST_ERROR: packages 中存在非对象条目", file=sys.stderr)
        sys.exit(2)
    if pkg.get("software") not in wanted:
        continue
    if pkg.get("platform") != platform or pkg.get("arch") != arch:
        continue
    missing = [key for key in required if not str(pkg.get(key, "")).strip()]
    if missing:
        print("MANIFEST_ERROR: 条目缺少字段 %s：%r" % (",".join(missing), pkg), file=sys.stderr)
        sys.exit(2)
    found.add(pkg["software"])
    row = [pkg["software"], pkg["version"], pkg["file"], pkg["sha256"], pkg["source_url"]]
    print("\t".join(str(value) for value in row))

if not found:
    print("MANIFEST_ERROR: 清单中没有 platform=%s arch=%s 的任何条目" % (platform, arch), file=sys.stderr)
    sys.exit(2)
PY
then
  die "解析 manifest.json 失败。请确认清单来自 GitHub 权威副本，且包含 $PLATFORM/$ARCH 的 codex 和 claude-code 条目。"
fi

# 必须两个软件都有条目
for software in codex claude-code; do
  if ! grep -q "^${software}"$'\t' "$ENTRIES"; then
    die "清单中缺少 $software 的 $PLATFORM/$ARCH 条目。请更新 GitHub 上的 manifest.json，然后重新运行 sync-packages.sh 同步到笔记本。"
  fi
done

# ---------- 工具函数 ----------
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

download_package() {
  local rel_path="$1"
  local dest="$2"
  local url="$SERVER/$rel_path"
  mkdir -p "$(dirname "$dest")"
  log "下载安装包：$url"
  if ! curl --noproxy '*' -fsSL --connect-timeout 15 --retry 3 --retry-delay 2 \
        -o "$dest" "$url"; then
    die "下载失败：$url
  请检查：文件是否已用 sync-packages.sh 同步到服务器、路径是否与 manifest 一致、服务器是否仍在线。"
  fi
  [ -s "$dest" ] || die "下载到的文件为空：$url。服务器上的文件可能不完整，请重新同步。"
}

verify_sha256() {
  local file="$1"
  local expected="$2"
  local actual
  actual="$(sha256_of "$file")"
  expected="$(printf '%s' "$expected" | tr 'A-F' 'a-f')"
  actual="$(printf '%s' "$actual" | tr 'A-F' 'a-f')"
  if [ "$actual" != "$expected" ]; then
    die "SHA256 校验失败：$(basename "$file")
  期望：$expected
  实际：$actual
  处理建议：不要继续安装。请重新运行 sync-packages.sh 同步安装包；如果仍然失败，
  说明 GitHub 上的 manifest.json 与实际下载文件不一致，请以官方发布页的校验值为准更新清单。"
  fi
  log "SHA256 校验通过：$(basename "$file")"
}

# ---------- 安装函数 ----------
install_deb() {
  local pkg="$1"
  log "使用 dpkg 安装：$(basename "$pkg")"
  if ! as_root dpkg -i "$pkg"; then
    warn "dpkg 安装失败，通常是缺少依赖；尝试执行 apt-get -f install 修复。"
    if ! as_root apt-get -f install -y; then
      die "依赖修复失败。离线环境请预先在笔记本上缓存依赖包（apt-get install --download-only），
  或改用包含全部依赖的 .tar.gz 安装包。不要跳过此错误继续安装。"
    fi
    as_root dpkg -i "$pkg" || die "补依赖后仍然安装失败：$(basename "$pkg")。请查看上方 dpkg 输出定位原因。"
  fi
}

install_tarball() {
  local archive="$1"
  local cmd_name="$2"
  local extract_dir="$WORK/extract/$cmd_name-$RANDOM"
  local bin=""

  mkdir -p "$extract_dir"
  log "解压：$(basename "$archive")"
  tar -xzf "$archive" -C "$extract_dir" \
    || die "解压失败：$(basename "$archive")。文件可能损坏，请重新同步后再试。"

  # 优先查找与命令同名的可执行文件
  bin="$(find "$extract_dir" -type f -name "$cmd_name" 2>/dev/null | head -n 1 || true)"

  # 兼容带版本/平台后缀的二进制名，例如 codex-x86_64-unknown-linux-musl
  if [ -z "$bin" ]; then
    bin="$(find "$extract_dir" -type f \( -name "$cmd_name-*" -o -name "$cmd_name.*" \) 2>/dev/null | head -n 1 || true)"
  fi

  # 如果压缩包里只有一个文件，且名字不同，也接受它
  if [ -z "$bin" ]; then
    local file_count first_file
    file_count="$(find "$extract_dir" -type f 2>/dev/null | wc -l | tr -d ' ')"
    first_file="$(find "$extract_dir" -type f 2>/dev/null | head -n 1 || true)"
    if [ "$file_count" = "1" ] && [ -n "$first_file" ]; then
      warn "压缩包内没有名为 $cmd_name 的文件，使用唯一的文件：$(basename "$first_file")"
      bin="$first_file"
    fi
  fi

  [ -n "$bin" ] || die "在压缩包中找不到可执行文件 $cmd_name：$(basename "$archive")。
  请检查该安装包的目录结构，或改用官方提供的 .deb/.pkg 安装包。"

  as_root mkdir -p /usr/local/bin
  as_root install -m 0755 "$bin" "/usr/local/bin/$cmd_name" \
    || die "复制到 /usr/local/bin 失败，请检查权限。"
  as_root chmod +x "/usr/local/bin/$cmd_name" \
    || die "设置可执行权限失败：/usr/local/bin/$cmd_name"

  if [ "$PLATFORM" = "macos" ]; then
    as_root xattr -d com.apple.quarantine "/usr/local/bin/$cmd_name" 2>/dev/null || true
  fi
  log "已安装：/usr/local/bin/$cmd_name"
}

install_binary() {
  local binary="$1"
  local cmd_name="$2"

  as_root mkdir -p /usr/local/bin
  as_root install -m 0755 "$binary" "/usr/local/bin/$cmd_name" \
    || die "复制裸二进制失败：$(basename "$binary") -> /usr/local/bin/$cmd_name"
  as_root chmod +x "/usr/local/bin/$cmd_name" \
    || die "设置可执行权限失败：/usr/local/bin/$cmd_name"

  if [ "$PLATFORM" = "macos" ]; then
    as_root xattr -d com.apple.quarantine "/usr/local/bin/$cmd_name" 2>/dev/null || true
  fi
  log "已安装裸二进制：/usr/local/bin/$cmd_name"
}

install_pkg_macos() {
  local pkg="$1"
  local cmd_name="$2"

  # 先移除下载文件的 quarantine 标记，避免 installer 被 Gatekeeper 拦截
  xattr -d com.apple.quarantine "$pkg" 2>/dev/null || true

  log "使用 installer 安装：$(basename "$pkg")"
  as_root installer -pkg "$pkg" -target / \
    || die "installer 安装失败：$(basename "$pkg")。请查看上方输出；
  如果是签名或权限问题，到“系统设置 → 隐私与安全性”中允许后重试。"

  # 再清除已安装命令的 quarantine 标记（不同安装包的落点可能不同）
  local candidate
  for candidate in "/usr/local/bin/$cmd_name" "/opt/homebrew/bin/$cmd_name" "$HOME/.local/bin/$cmd_name"; do
    if [ -e "$candidate" ]; then
      as_root xattr -d com.apple.quarantine "$candidate" 2>/dev/null || true
    fi
  done
  log "pkg 安装完成：$(basename "$pkg")"
}

# ---------- 逐个下载、校验、安装 ----------
INSTALLED_COUNT=0

while IFS=$'\t' read -r software version file sha256 source_url; do
  [ -n "${software:-}" ] || continue

  case "$software" in
    codex)       cmd_name="codex"  ;;
    claude-code) cmd_name="claude" ;;
    *) die "清单中出现未知软件：$software" ;;
  esac

  # 防止清单中的路径穿越
  rel_path="${file#/}"
  case "/$rel_path/" in
    */../*) die "清单中的 file 路径非法（包含 ..）：$file" ;;
  esac

  dest="$WORK/packages/$rel_path"
  download_package "$rel_path" "$dest"
  verify_sha256 "$dest" "$sha256"

  case "$file" in
    *.deb)
      [ "$PLATFORM" = "ubuntu" ] || die "清单给 $PLATFORM 下发了 .deb 包，这不应该发生：$file"
      install_deb "$dest"
      ;;
    *.pkg)
      [ "$PLATFORM" = "macos" ] || die "清单给 $PLATFORM 下发了 .pkg 包，这不应该发生：$file"
      install_pkg_macos "$dest" "$cmd_name"
      ;;
    *.tar.gz|*.tgz)
      install_tarball "$dest" "$cmd_name"
      ;;
    *)
      # 官方 Claude Code 直接分发无扩展名的裸二进制（文件名 claude）；
      # 只看文件名，避免版本目录（如 2.1.340）中的点被误判为扩展名
      case "$(basename "$file")" in
        *.*)
          die "不支持的安装包类型：$file。本脚本支持 .deb、.pkg、.tar.gz、.tgz 和无扩展名的裸二进制。"
          ;;
      esac
      install_binary "$dest" "$cmd_name"
      ;;
  esac

  INSTALLED_COUNT=$((INSTALLED_COUNT + 1))
  log "$software $version 安装步骤完成"
done < "$ENTRIES"

hash -r 2>/dev/null || true

# ---------- 验证 ----------
FAILED=0
verify_tool() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    err "安装后找不到命令：$cmd（使用 $cmd --version 验证失败）。"
    err "处理建议：确认安装包是否真正写入 /usr/bin 或 /usr/local/bin；重新打开终端；"
    err "必要时执行 export PATH=\"/usr/local/bin:\$PATH\" 后再试。"
    return 1
  fi
  log "验证：$cmd --version"
  if ! "$cmd" --version; then
    err "$cmd --version 执行失败。请查看上方错误信息，确认安装是否完整。"
    return 1
  fi
  return 0
}

log "开始验证安装结果"
verify_tool codex  || FAILED=1
verify_tool claude || FAILED=1

if [ "$FAILED" -ne 0 ]; then
  err "安装未全部成功（共完成 $INSTALLED_COUNT 个安装步骤）。请根据上方错误逐项处理。"
  exit 1
fi

log "全部完成：codex 和 claude 均已安装并通过版本验证。"
log "如果命令仍不可用，请重新打开终端或执行：export PATH=\"/usr/local/bin:\$PATH\""
