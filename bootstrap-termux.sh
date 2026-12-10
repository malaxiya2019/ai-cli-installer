#!/usr/bin/env bash
#
# AI CLI 局域网离线安装引导脚本（Termux / Android aarch64）
#
# 功能：从局域网 HTTP 服务下载 manifest.json 和 Termux 专用安装包，校验 SHA256 后
#       安装 codex 与 claude，并验证两个命令。全程不访问 GitHub 或任何外网地址。
#
# 用法（在 Termux 中）：
#   curl -O http://192.168.10.104:8000/bootstrap-termux.sh
#   bash bootstrap-termux.sh
#
# 说明：
#   - 仅支持 aarch64/ARM64、F-Droid 或 GitHub 版 Termux（不支持 Play 商店版）。
#   - 全部安装到 $PREFIX（通常为 /data/data/com.termux/files/usr），不需要 root。
#   - codex 使用 Termux 官方仓库的 .deb；claude 使用 Anthropic 官方
#     linux-arm64-musl 二进制，配合 Musl-on-Termux 修补 loader 在本机原生运行。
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

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少命令 $1。请先在 Termux 中执行：pkg install $2"
}

# ---------- 确认运行在 Termux / aarch64 ----------
case "${PREFIX:-}" in
  *com.termux*)
    ;;
  *)
    die "本脚本只能在 Termux 中运行（PREFIX=${PREFIX:-未设置}）。
  Windows 请用 bootstrap.ps1；Ubuntu/macOS 请用 bootstrap.sh。"
    ;;
esac

ARCH="$(uname -m)"
case "$ARCH" in
  aarch64|arm64) ;;
  *)
    die "不支持的 Termux 架构：$ARCH。当前仅支持 aarch64/ARM64；
  Claude Code 的 Termux 修补 loader 没有 x86_64/armv7 版本。"
    ;;
esac

need_cmd curl curl
need_cmd sha256sum coreutils
need_cmd unzip unzip
need_cmd dpkg dpkg
need_cmd awk gawk

TMPDIR="${TMPDIR:-$PREFIX/tmp}"
mkdir -p "$TMPDIR"
WORK="$(mktemp -d "$TMPDIR/ai-cli-termux.XXXXXX")" \
  || die "无法创建临时目录，请检查磁盘空间和权限。"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

log "目标平台：Termux / $ARCH"
log "Termux 前缀：$PREFIX"
log "分发服务器：$SERVER"
log "临时工作目录：$WORK"

# 粗略检查剩余空间：Claude 约 320 MB，codex 约 340 MB，下载临时文件约 400 MB
FREE_KB="$(df -Pk "$PREFIX" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [ -n "${FREE_KB:-}" ] && [ "$FREE_KB" -lt 1500000 ]; then
  warn "当前剩余空间约 $((FREE_KB / 1024)) MB，安装两个工具建议至少预留 1.5 GB。"
fi

# ---------- 下载清单 ----------
MANIFEST="$WORK/manifest.json"
log "下载清单：$SERVER/manifest.json"
if ! curl --noproxy '*' -fsSL --connect-timeout 10 --retry 3 --retry-delay 2 \
      -o "$MANIFEST" "$SERVER/manifest.json"; then
  die "无法下载 manifest.json。请依次检查：
  1) Ubuntu 笔记本的 HTTP 服务是否已启动（python3 -m http.server 8000 --bind <IP>）；
  2) SERVER 变量是否正确（当前为 $SERVER）；
  3) 手机与笔记本是否在同一局域网、路由器是否允许客户端互访；
  4) 用 Termux 执行 curl -I $SERVER/manifest.json 是否能返回 200。"
fi
[ -s "$MANIFEST" ] || die "下载到的 manifest.json 为空，请检查服务器上的文件。"

# ---------- 解析清单（纯 awk，不依赖 python） ----------
ENTRIES="$WORK/entries.tsv"
awk '
  function value(line,   v) {
    sub(/^[^:]+:[ \t]*/, "", line)
    sub(/,[ \t\r]*$/, "", line)
    gsub(/^"|"$/, "", line)
    return line
  }
  /"packages"[ \t]*:[ \t]*\[/ { inpackages = 1; next }
  inpackages && /^[ \t]*\{/ { active = 1; delete f; next }
  active && /"software"[ \t]*:/   { f["software"]   = value($0); next }
  active && /"platform"[ \t]*:/   { f["platform"]   = value($0); next }
  active && /"arch"[ \t]*:/       { f["arch"]       = value($0); next }
  active && /"version"[ \t]*:/    { f["version"]    = value($0); next }
  active && /"file"[ \t]*:/       { f["file"]       = value($0); next }
  active && /"sha256"[ \t]*:/     { f["sha256"]     = value($0); next }
  active && /"source_url"[ \t]*:/ { f["source_url"] = value($0); next }
  active && /^[ \t]*\},?[ \t\r]*$/ {
    if (f["platform"] == "termux" && f["arch"] == "arm64" && f["software"] != "")
      printf "%s\t%s\t%s\t%s\t%s\n", f["software"], f["version"], f["file"], f["sha256"], f["source_url"]
    active = 0
    next
  }
' "$MANIFEST" > "$ENTRIES"

[ -s "$ENTRIES" ] || die "manifest.json 中没有 platform=termux arch=arm64 的条目。
  请确认 GitHub 上的清单已加入 Termux 条目，并重新运行 sync-packages.sh。"

declare -A FILE_OF SHA_OF VER_OF
while IFS=$'\t' read -r software version file sha256 source_url; do
  [ -n "${software:-}" ] || continue
  FILE_OF["$software"]="$file"
  SHA_OF["$software"]="$sha256"
  VER_OF["$software"]="$version"
done < "$ENTRIES"

for required in codex claude-code claude-code-termux-loader; do
  [ -n "${FILE_OF[$required]:-}" ] \
    || die "清单缺少 $required 的 termux/arm64 条目。请更新 GitHub 上的 manifest.json 后重新同步。"
done

# ---------- 工具函数 ----------
sha256_of() { sha256sum "$1" | awk '{print $1}'; }

dpkg_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
}

download_verified() {
  local software="$1"
  local rel_path="${FILE_OF[$software]:-}"
  local dest="$2"
  local expected="${SHA_OF[$software]:-}"

  [ -n "$rel_path" ] || die "内部错误：清单中没有 $software"
  [ -n "$expected" ] || die "内部错误：清单中没有 $software 的 SHA256"

  rel_path="${rel_path#/}"
  case "/$rel_path/" in
    */../*) die "清单中的 file 路径非法（包含 ..）：$rel_path" ;;
  esac

  mkdir -p "$(dirname "$dest")"
  log "下载 $software ${VER_OF[$software]}：$SERVER/$rel_path"
  if ! curl --noproxy '*' -fSL --connect-timeout 15 --retry 3 --retry-delay 2 \
        -o "$dest.part" "$SERVER/$rel_path"; then
    rm -f "$dest.part"
    die "下载失败：$SERVER/$rel_path
  请检查：文件是否已用 sync-packages.sh 同步到服务器、路径是否与 manifest 一致、服务器是否仍在线。"
  fi
  [ -s "$dest.part" ] || die "下载到的文件为空：$SERVER/$rel_path"

  local actual expected_lc
  actual="$(sha256_of "$dest.part" | tr 'A-F' 'a-f')"
  expected_lc="$(printf '%s' "$expected" | tr 'A-F' 'a-f')"
  if [ "$actual" != "$expected_lc" ]; then
    rm -f "$dest.part"
    die "SHA256 校验失败：$(basename "$rel_path")
  期望：$expected_lc
  实际：$actual
  处理建议：不要继续安装。请在笔记本上重新运行 sync-packages.sh；
  如果仍然失败，说明 GitHub 清单与实际文件不一致，请以官方校验值为准更新清单。"
  fi
  mv -f "$dest.part" "$dest"
  log "SHA256 校验通过：$(basename "$dest")"
}

# ---------- 安装 codex（Termux 官方 .deb） ----------
install_codex() {
  log "准备安装 codex ${VER_OF[codex]}"

  # 运行 codex 必需的基础库；Termux 基础安装通常已自带
  local base_dep missing_base=""
  for base_dep in libc++ openssl; do
    dpkg_installed "$base_dep" || missing_base="$missing_base $base_dep"
  done
  if [ -n "$missing_base" ]; then
    die "Termux 基础依赖缺失：$missing_base
  请先在可联网的 Termux 中执行：pkg install libc++ openssl
  或由维护人员把对应 .deb 一并加入清单。"
  fi

  # git 及其少量依赖不一定在 Termux 基础包里，清单中已附带，缺失才安装
  local deps=()
  local spec software package deb
  for spec in "termux-dep-libiconv:libiconv" "termux-dep-pcre2:pcre2" "termux-dep-git:git"; do
    software="${spec%%:*}"
    package="${spec#*:}"
    if dpkg_installed "$package"; then
      log "已安装 $package，跳过其安装包"
      continue
    fi
    [ -n "${FILE_OF[$software]:-}" ] \
      || die "清单缺少 $software，无法离线安装 codex 所需依赖 $package。"
    deb="$WORK/$(basename "${FILE_OF[$software]}")"
    download_verified "$software" "$deb"
    deps+=("$deb")
  done

  if [ "${#deps[@]}" -gt 0 ]; then
    local dep_names="" dep_path
    for dep_path in "${deps[@]}"; do
      dep_names="$dep_names $(basename "$dep_path")"
    done
    log "安装 Termux 依赖包：$dep_names"
    if ! dpkg -i "${deps[@]}"; then
      die "依赖包安装失败。请确认 Termux 未处于异常状态，并查看上方 dpkg 输出。"
    fi
  fi

  local codex_deb="$WORK/$(basename "${FILE_OF[codex]}")"
  download_verified codex "$codex_deb"
  log "安装 codex：$(basename "$codex_deb")"
  if ! dpkg -i "$codex_deb"; then
    die "codex 安装失败。请查看上方 dpkg 输出；
  若提示依赖缺失，请确认 libc++、openssl、git 均已安装。"
  fi
  log "codex 安装完成"
}

# ---------- 安装 claude（官方 musl 二进制 + 修补 loader） ----------
install_claude() {
  log "准备安装 claude ${VER_OF[claude-code]}"

  local claude_dir="$PREFIX/lib/claude-musl"
  local real_bin="$claude_dir/claude"

  mkdir -p "$claude_dir"

  # 直接下载到最终位置，避免 320 MB 文件在临时目录和安装目录各存一份
  download_verified claude-code "$real_bin"
  chmod 0755 "$real_bin" || die "设置可执行权限失败：$real_bin"

  local loader_zip="$WORK/$(basename "${FILE_OF[claude-code-termux-loader]}")"
  download_verified claude-code-termux-loader "$loader_zip"

  log "安装 Termux musl loader"
  unzip -p "$loader_zip" ld-musl-aarch64.so.1 > "$claude_dir/ld-musl-aarch64.so.1" \
    || die "从 $(basename "$loader_zip") 提取 ld-musl-aarch64.so.1 失败。"
  chmod 0755 "$claude_dir/ld-musl-aarch64.so.1"

  # musl 程序通过这两个名字查找 libc
  ln -sfn ld-musl-aarch64.so.1 "$claude_dir/libc.so"
  ln -sfn ld-musl-aarch64.so.1 "$claude_dir/libc.musl-aarch64.so.1"

  log "写入 claude 启动器：$PREFIX/bin/claude"
  # 用实际的 $PREFIX 写 shebang：Termux 根文件系统没有 /usr/bin/env，
  # 虽然 termux-exec 通常会改写 shebang，但写绝对路径更稳妥。
  {
    printf '#!%s/bin/bash\n' "$PREFIX"
    cat <<'LAUNCHER_EOF'
# Claude Code launcher for Termux (generated by ai-cli-installer).
# Termux 会向所有进程注入 Bionic 的 LD_PRELOAD 库；musl 程序必须去掉它，
# 并由修补过的 musl loader 直接加载 Claude 的官方 linux-arm64-musl 二进制。
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
export MUSL_ON_TERMUX=1
exec env -u LD_PRELOAD \
  "$PREFIX/lib/claude-musl/ld-musl-aarch64.so.1" \
  --library-path "$PREFIX/lib/claude-musl" \
  "$PREFIX/lib/claude-musl/claude" "$@"
LAUNCHER_EOF
  } > "$PREFIX/bin/claude"
  chmod 0755 "$PREFIX/bin/claude" || die "设置启动器可执行权限失败：$PREFIX/bin/claude"

  # 不修改 ~/.bashrc 或其他 shell 配置；$PREFIX/bin 默认已在 Termux PATH 中
  log "claude 安装完成"
}

install_codex
install_claude

hash -r 2>/dev/null || true

# ---------- 验证 ----------
FAILED=0
verify_tool() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    err "安装后找不到命令：$cmd"
    err "处理建议：确认 $PREFIX/bin 在 PATH 中；重新打开 Termux 会话后再试。"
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

echo
if [ "$FAILED" -ne 0 ]; then
  err "安装未全部成功。请根据上方错误逐项处理后再运行本脚本。"
  exit 1
fi

log "全部完成：codex 和 claude 均已安装并通过版本验证。"
cat >&2 <<EOF
[提示]
  - claude 首次运行可能需要登录；若 OAuth 在 Termux 中不稳定，可设置 ANTHROPIC_API_KEY。
  - Termux 的 DNS 由修补 loader 从 $PREFIX/etc/resolv.conf 读取；
    若出现域名解析失败，请在该文件中加入可用的 nameserver。
  - codex 登录若无法拉起浏览器，请在另一台机器完成登录后复制 ~/.codex 配置，
    或使用 codex login --api-key（以 codex --help 为准）。
EOF
