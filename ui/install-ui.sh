#!/usr/bin/env bash
# 安裝「AI CLI 分發中心」的桌面整合：
#   1. 桌面圖示（~/桌面）
#   2. 應用程式選單（~/.local/share/applications）
#   3. 登入後自動啟動迷你小工具（~/.config/autostart）
#   4. GNOME 頂欄指示器擴充（~/.local/share/gnome-shell/extensions）
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$HERE")"
DESKTOP_SRC="$HERE/ai-cli-center.desktop"
DESKTOP_DIR="$HOME/桌面"
APPS_DIR="$HOME/.local/share/applications"
AUTOSTART_DIR="$HOME/.config/autostart"
EXT_UUID="ai-cli-indicator@local"
EXT_SRC="$HERE/gnome-extension/$EXT_UUID"
EXT_DST="$HOME/.local/share/gnome-shell/extensions/$EXT_UUID"

chmod +x "$HERE/ai_cli_center.py"

# 1. 桌面圖示
mkdir -p "$DESKTOP_DIR"
install -m755 "$DESKTOP_SRC" "$DESKTOP_DIR/AI CLI 分發中心.desktop"
if command -v gio >/dev/null 2>&1; then
    gio set "$DESKTOP_DIR/AI CLI 分發中心.desktop" metadata::trusted true 2>/dev/null || true
fi

# 2. 應用程式選單
mkdir -p "$APPS_DIR"
install -m755 "$DESKTOP_SRC" "$APPS_DIR/ai-cli-center.desktop"
if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$APPS_DIR" 2>/dev/null || true
fi

# 3. 登入後自動啟動迷你小工具
mkdir -p "$AUTOSTART_DIR"
cat > "$AUTOSTART_DIR/ai-cli-center.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=AI CLI 分發中心（迷你）
Comment=常駐顯示分發服務狀態與即時速率
Exec=/usr/bin/python3 $HERE/ai_cli_center.py --mini
Icon=$HERE/icon.svg
Terminal=false
X-GNOME-Autostart-enabled=true
EOF
chmod 644 "$AUTOSTART_DIR/ai-cli-center.desktop"

# 4. GNOME 頂欄指示器（供擴充讀取倉庫路徑）
mkdir -p "$HOME/.config"
cat > "$HOME/.config/ai-cli-center.json" <<EOF
{"repo_dir": "$REPO_DIR"}
EOF

mkdir -p "$EXT_DST"
install -m644 "$EXT_SRC/metadata.json" "$EXT_SRC/extension.js" "$EXT_DST/"

# 新擴充要寫入 GNOME 的啟用清單，重新登入後才會自動載入
if command -v gsettings >/dev/null 2>&1; then
    current="$(gsettings get org.gnome.shell enabled-extensions 2>/dev/null || echo '[]')"
    case "$current" in
        *"$EXT_UUID"*) ;;
        *)
            if [ "$current" = "@as []" ] || [ "$current" = "[]" ]; then
                gsettings set org.gnome.shell enabled-extensions "['$EXT_UUID']"
            else
                gsettings set org.gnome.shell enabled-extensions "${current%]}, '$EXT_UUID']"
            fi
            ;;
    esac
fi

# 若 Shell 已經掃描過（例如重新登入後再執行），立即啟用
if command -v gnome-extensions >/dev/null 2>&1; then
    gnome-extensions enable "$EXT_UUID" 2>/dev/null || true
fi

echo "已安裝桌面捷徑：$DESKTOP_DIR/AI CLI 分發中心.desktop"
echo "已加入應用程式選單：$APPS_DIR/ai-cli-center.desktop"
echo "已設定登入自動啟動迷你小工具：$AUTOSTART_DIR/ai-cli-center.desktop"
echo "已安裝 GNOME 頂欄指示器：$EXT_DST"
echo
if command -v gnome-extensions >/dev/null 2>&1; then
    state="$(gnome-extensions info "$EXT_UUID" 2>/dev/null | grep -E '^\\s*State:' | head -1 || true)"
    echo "指示器狀態：${state:-未知}"
fi
echo "若頂欄沒有出現狀態點，請登出再登入一次（Wayland 需要重新載入 Shell）。"
