#!/usr/bin/env bash
#
# 在“联网的 Ubuntu 笔记本”上运行：
#   1. 从 GitHub 拉取权威 manifest.json 到 ~/ai-packages/
#   2. 检查本地安装包是否存在且 SHA256 匹配（含 Termux 的 deb / musl 二进制 / loader）
#   3. 缺失或不匹配的，按 source_url 从官方地址下载并重新校验
#   4. 输出同步结果摘要
#
# 用法：
#   bash sync-packages.sh
#   bash sync-packages.sh --workdir /home/user/ai-packages
#   bash sync-packages.sh --manifest-url https://raw.githubusercontent.com/<org>/<repo>/main/manifest.json
#
set -Eeuo pipefail

# ==================== 可修改配置 ====================
# GitHub 仓库 raw 地址（改成你自己的 org/repo 和分支）
REPO_RAW_BASE="https://raw.githubusercontent.com/malaxiya2019/ai-cli-installer/main"
MANIFEST_URL="$REPO_RAW_BASE/manifest.json"
WORKDIR="${HOME}/ai-packages"
# ====================================================

log()  { printf '\033[1;32m[信息]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[警告]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[错误]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
  cat <<EOF
用法：bash sync-packages.sh [选项]

选项：
  --workdir <目录>        安装包与清单的存放目录（默认：$WORKDIR）
  --manifest-url <URL>    manifest.json 的 GitHub 地址（默认：$MANIFEST_URL）
  -h, --help              显示本帮助

说明：
  本脚本必须在可以访问 GitHub 的网络环境中运行。它只负责把清单和安装包
  同步到笔记本；客户端安装时只访问局域网 HTTP 服务。
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --workdir)
      [ "$#" -ge 2 ] || die "--workdir 需要一个目录参数"
      WORKDIR="$2"
      shift 2
      ;;
    --manifest-url)
      [ "$#" -ge 2 ] || die "--manifest-url 需要一个 URL 参数"
      MANIFEST_URL="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "未知参数：$1。使用 --help 查看用法。"
      ;;
  esac
done

command -v curl >/dev/null 2>&1 || die "缺少 curl，请先安装：sudo apt-get install -y curl"
command -v python3 >/dev/null 2>&1 || die "缺少 python3，请先安装：sudo apt-get install -y python3"
if command -v sha256sum >/dev/null 2>&1; then
  SHA_TOOL="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
  SHA_TOOL="shasum"
else
  die "找不到 sha256sum 或 shasum，无法校验安装包。"
fi

sha256_of() {
  if [ "$SHA_TOOL" = "sha256sum" ]; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

mkdir -p "$WORKDIR"
TMP_MANIFEST="$(mktemp "${TMPDIR:-/tmp}/ai-manifest.XXXXXX")"
LIST=""
cleanup() { rm -f "$TMP_MANIFEST" "${LIST:-}"; }
trap cleanup EXIT

# ---------- 1. 拉取权威清单 ----------
log "从 GitHub 拉取清单：$MANIFEST_URL"
if ! curl -fL --retry 3 --retry-delay 3 --connect-timeout 20 \
      -o "$TMP_MANIFEST" "$MANIFEST_URL"; then
  die "下载清单失败。请检查：
  1) 笔记本当前是否能访问 GitHub（可先执行 curl -I https://github.com）；
  2) REPO_RAW_BASE / --manifest-url 是否正确；
  3) 仓库是否公开、分支名是否为 main。"
fi

[ -s "$TMP_MANIFEST" ] || die "下载到的 manifest.json 为空。"

# 校验 JSON 与必需字段，并把清单转换成逐行 TSV
LIST="$TMP_MANIFEST.list"
if ! python3 - "$TMP_MANIFEST" > "$LIST" <<'PY'
import json
import sys

path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception as exc:
    print("MANIFEST_ERROR: 不是合法 JSON：%s" % exc, file=sys.stderr)
    sys.exit(2)

packages = data.get("packages")
if not isinstance(packages, list) or not packages:
    print("MANIFEST_ERROR: 缺少非空的 packages 数组", file=sys.stderr)
    sys.exit(2)

required = ("software", "platform", "arch", "version", "file", "sha256", "source_url")
seen = set()
for index, pkg in enumerate(packages):
    if not isinstance(pkg, dict):
        print("MANIFEST_ERROR: packages[%d] 不是对象" % index, file=sys.stderr)
        sys.exit(2)
    missing = [key for key in required if not str(pkg.get(key, "")).strip()]
    if missing:
        print("MANIFEST_ERROR: packages[%d] 缺少字段 %s" % (index, ",".join(missing)), file=sys.stderr)
        sys.exit(2)
    key = (pkg["software"], pkg["platform"], pkg["arch"])
    if key in seen:
        print("MANIFEST_ERROR: 重复条目 %s/%s/%s" % key, file=sys.stderr)
        sys.exit(2)
    seen.add(key)
    row = [pkg["file"], pkg["sha256"], pkg["source_url"], pkg["software"], pkg["version"]]
    print("\t".join(str(value) for value in row))
PY
then
  die "manifest.json 校验失败，请修复 GitHub 上的清单后重试。"
fi

log "清单校验通过。"
# 显示清单元信息（python 已把 META 行写到 stderr）
python3 - "$TMP_MANIFEST" <<'PY' >&2
import json
import sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
print("[信息] 清单 generated_at：%s" % data.get("generated_at", ""))
print("[信息] 清单 source：%s" % data.get("source", ""))
print("[信息] 清单条目数：%d" % len(data.get("packages", [])))
PY

# 保留上一版清单，便于回滚排查
if [ -f "$WORKDIR/manifest.json" ]; then
  cp -f "$WORKDIR/manifest.json" "$WORKDIR/manifest.json.prev"
fi
mv -f "$TMP_MANIFEST" "$WORKDIR/manifest.json"
log "已更新：$WORKDIR/manifest.json"

# ---------- 2. 同步引导脚本（供客户端浏览器下载） ----------
for script_name in bootstrap.sh bootstrap.ps1 bootstrap-termux.sh; do
  if curl -fL --retry 2 --retry-delay 2 --connect-timeout 15 \
        -o "$WORKDIR/$script_name.tmp" "$REPO_RAW_BASE/$script_name"; then
    mv -f "$WORKDIR/$script_name.tmp" "$WORKDIR/$script_name"
    log "已更新引导脚本：$WORKDIR/$script_name"
  else
    rm -f "$WORKDIR/$script_name.tmp"
    warn "下载引导脚本 $script_name 失败。可手动从仓库复制到 $WORKDIR，或只使用 U 盘拷贝方式。"
  fi
done
chmod +x "$WORKDIR/bootstrap.sh" "$WORKDIR/bootstrap-termux.sh" 2>/dev/null || true

# ---------- 3. 逐个检查并同步安装包 ----------
TOTAL=0
EXISTING_OK=0
DOWNLOADED=0
FAILED=0
PLACEHOLDER_HINT=0

while IFS=$'\t' read -r file sha256 source_url software version; do
  [ -n "${file:-}" ] || continue
  TOTAL=$((TOTAL + 1))

  rel_path="${file#/}"
  case "/$rel_path/" in
    */../*)
      err "清单中的 file 路径非法（包含 ..）：$file"
      FAILED=$((FAILED + 1))
      continue
      ;;
  esac

  dest="$WORKDIR/$rel_path"
  expected="$(printf '%s' "$sha256" | tr 'A-F' 'a-f')"

  # 识别尚未填写的占位 SHA256
  if [ "$expected" = "0000000000000000000000000000000000000000000000000000000000000000" ]; then
    PLACEHOLDER_HINT=1
  fi

  if [ -f "$dest" ]; then
    actual="$(sha256_of "$dest" | tr 'A-F' 'a-f')"
    if [ "$actual" = "$expected" ]; then
      log "已存在且校验通过：$rel_path"
      EXISTING_OK=$((EXISTING_OK + 1))
      continue
    fi
    warn "本地文件校验不匹配，将重新下载：$rel_path"
  else
    log "本地缺失，准备下载：$rel_path"
  fi

  mkdir -p "$(dirname "$dest")"
  tmp_download="$dest.part.$$"

  log "下载 $software $version：$source_url"
  if ! curl -fL --retry 3 --retry-delay 3 --connect-timeout 20 \
        -o "$tmp_download" "$source_url"; then
    err "下载失败：$source_url"
    rm -f "$tmp_download"
    FAILED=$((FAILED + 1))
    continue
  fi

  actual="$(sha256_of "$tmp_download" | tr 'A-F' 'a-f')"
  if [ "$actual" != "$expected" ]; then
    err "SHA256 不匹配：$rel_path
  期望：$expected
  实际：$actual
  已丢弃下载文件。请确认 GitHub 清单使用官方校验值，或官方下载地址是否已变更。"
    rm -f "$tmp_download"
    FAILED=$((FAILED + 1))
    continue
  fi

  mv -f "$tmp_download" "$dest"
  chmod a+r "$dest" 2>/dev/null || true
  DOWNLOADED=$((DOWNLOADED + 1))
  log "已保存：$rel_path"
done < "$LIST"

# ---------- 4. 同步结果摘要 ----------
echo
log "========== 同步结果 =========="
log "清单条目总数：$TOTAL"
log "本地已存在且校验通过：$EXISTING_OK"
log "本次新下载：$DOWNLOADED"
log "失败：$FAILED"
log "清单位置：$WORKDIR/manifest.json"
log "安装包目录：$WORKDIR"

if [ "$PLACEHOLDER_HINT" -eq 1 ]; then
  warn "检测到清单中存在全 0 的 SHA256 占位值。正式交付前必须在 GitHub 清单里填入官方校验值，"
  warn "否则客户端校验必然失败，同步脚本也无法把文件保留下来。"
fi

if [ "$FAILED" -ne 0 ]; then
  err "有 $FAILED 个文件未能同步。请根据上方错误修复后重新运行本脚本。"
  exit 1
fi

log "全部条目同步完成，可以启动局域网 HTTP 服务了。"
