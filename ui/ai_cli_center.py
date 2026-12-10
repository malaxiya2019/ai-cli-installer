#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""AI CLI 局域網離線安裝分發中心 — 桌面控制台

兩種顯示模式：
  * 完整控制台：服務狀態、安裝包、日誌、即時流量圖表
  * 迷你小工具（--mini）：小視窗常駐，狀態燈＋即時速率，可展開完整控制台

另有 GNOME 頂欄指示器（ui/gnome-extension/）提供永遠可見的狀態燈。

依賴：Ubuntu 自帶的 python3-gi + GTK3，無需安裝任何第三方套件。
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from collections import deque

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("Pango", "1.0")
from gi.repository import Gdk, Gio, GLib, Gtk, Pango  # noqa: E402

APP_NAME = "AI CLI 分發中心"
APP_ID = "io.github.malaxiya.AiCliCenter"
HOME = os.path.expanduser("~")
UI_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_DIR = os.path.dirname(UI_DIR)
PKG_DIR = os.path.join(HOME, "ai-packages")
MANIFEST_PATH = os.path.join(PKG_DIR, "manifest.json")
UNIT_NAME = "ai-cli-http.service"
UNIT_INSTALLED = os.path.join("/etc/systemd/system", UNIT_NAME)
UNIT_REPO = os.path.join(REPO_DIR, "deploy", UNIT_NAME)
SYNC_SCRIPT = os.path.join(REPO_DIR, "sync-packages.sh")
ICON_PATH = os.path.join(UI_DIR, "icon.svg")

ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")
GREEN = "#26a269"
RED = "#e01b24"
AMBER = "#c88800"
GREY = "#77767b"


def _tool(name, fallback):
    return shutil.which(name) or fallback


SYSTEMCTL = _tool("systemctl", "/usr/bin/systemctl")
JOURNALCTL = _tool("journalctl", "/usr/bin/journalctl")
SS = _tool("ss", "/usr/bin/ss")
IP = _tool("ip", "/usr/sbin/ip")
PKEXEC = _tool("pkexec", "/usr/bin/pkexec")
XDG_OPEN = _tool("xdg-open", "/usr/bin/xdg-open")
BASH = _tool("bash", "/usr/bin/bash")


# --------------------------------------------------------------------------- #
# 資料收集
# --------------------------------------------------------------------------- #

def run(cmd, timeout=15, cwd=None):
    """執行命令，回傳 (rc, stdout, stderr)，永不拋例外。"""
    try:
        proc = subprocess.run(
            cmd, capture_output=True, text=True, timeout=timeout, cwd=cwd
        )
        return proc.returncode, proc.stdout, proc.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "命令逾時：%s" % " ".join(cmd)
    except Exception as exc:  # noqa: BLE001
        return 1, "", str(exc)


def read_unit_env(key, default):
    """從系統單元或倉庫單元讀取 Environment=KEY=VALUE。"""
    pattern = re.compile(r"\s*Environment\s*=\s*%s\s*=\s*(\S+)" % re.escape(key))
    for path in (UNIT_INSTALLED, UNIT_REPO):
        try:
            with open(path, encoding="utf-8") as fh:
                for line in fh:
                    match = pattern.match(line)
                    if match:
                        return match.group(1)
        except OSError:
            continue
    return default


def service_info():
    """回傳 (dict, 單元是否已安裝)。"""
    rc, out, _ = run(
        [
            SYSTEMCTL, "show", UNIT_NAME,
            "-p", "LoadState",
            "-p", "ActiveState",
            "-p", "SubState",
            "-p", "UnitFileState",
            "-p", "NRestarts",
            "--no-pager",
        ]
    )
    info = {}
    for line in out.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            info[key] = value
    return info, os.path.exists(UNIT_INSTALLED)


def listening_addresses(port):
    rc, out, _ = run([SS, "-ltnH"])
    found = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 4 and parts[3].rsplit(":", 1)[-1] == str(port):
            found.append(parts[3])
    return found


def address_present(address):
    rc, out, _ = run([IP, "-4", "-o", "addr", "show"])
    return "inet %s/" % address in out


def find_interface_for(address):
    """找出掛著分發 IP 的網卡名稱。"""
    rc, out, _ = run([IP, "-4", "-o", "addr", "show"])
    for line in out.splitlines():
        if "inet %s/" % address not in line:
            continue
        match = re.match(r"\d+:\s+(\S+)", line)
        if match:
            return match.group(1)
    return None


def read_iface_counters(iface):
    """從 /proc/net/dev 讀取 (rx_bytes, tx_bytes)。"""
    if not iface:
        return None
    try:
        with open("/proc/net/dev", encoding="utf-8") as fh:
            for line in fh:
                name, sep, data = line.partition(":")
                if not sep or name.strip() != iface:
                    continue
                fields = data.split()
                if len(fields) >= 9:
                    return int(fields[0]), int(fields[8])
    except OSError:
        return None
    return None


def load_manifest():
    with open(MANIFEST_PATH, encoding="utf-8") as fh:
        return json.load(fh)


def human_size(num):
    value = float(num)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if value < 1024 or unit == "TB":
            return ("%.0f %s" % (value, unit)) if unit == "B" else ("%.1f %s" % (value, unit))
        value /= 1024
    return "%.1f TB" % value


def human_rate(num):
    return "%s/s" % human_size(num)


def _verify_colour(result):
    if result.startswith("✓"):
        return GREEN
    if result.startswith("✗"):
        return RED
    return GREY


def package_rows(manifest, verify_results):
    rows = []
    for pkg in manifest.get("packages", []):
        path = os.path.join(PKG_DIR, pkg["file"])
        exists = os.path.isfile(path)
        verify = verify_results.get(pkg["file"], "—")
        rows.append(
            (
                "✓ 已就緒" if exists else "✗ 缺失",
                pkg.get("software", ""),
                "%s / %s" % (pkg.get("platform", ""), pkg.get("arch", "")),
                pkg.get("version", ""),
                human_size(os.path.getsize(path)) if exists else "—",
                pkg.get("file", ""),
                verify,
                GREEN if exists else RED,
                _verify_colour(verify),
            )
        )
    rows.sort(key=lambda row: (row[1], row[2], row[5]))
    return rows


def cli_report():
    """--check 用：不開視窗，直接輸出目前狀態。"""
    info, installed = service_info()
    listen_ip = read_unit_env("LISTEN_IP", "192.168.10.104")
    listen_port = read_unit_env("LISTEN_PORT", "8000")
    addrs = listening_addresses(listen_port)
    print("服務單元：%s" % ("已安裝" if installed else "未安裝"))
    print("服務狀態：%s / %s（重啟 %s 次）" % (
        info.get("ActiveState", "?"), info.get("SubState", "?"), info.get("NRestarts", "?")))
    print("分發 IP ：%s（%s）" % (listen_ip, "已就緒" if address_present(listen_ip) else "未就緒"))
    print("監聽位址：%s" % (", ".join(addrs) if addrs else "未監聽"))
    print("網卡    ：%s" % (find_interface_for(listen_ip) or "未取得"))
    try:
        manifest = load_manifest()
        packages = manifest.get("packages", [])
        missing = [p["file"] for p in packages
                   if not os.path.isfile(os.path.join(PKG_DIR, p["file"]))]
        print("安裝包  ：%d 個，缺少 %d 個" % (len(packages), len(missing)))
        for name in missing:
            print("          缺少 %s" % name)
    except Exception as exc:  # noqa: BLE001
        print("安裝包  ：無法讀取清單（%s）" % exc)


# --------------------------------------------------------------------------- #
# 流量圖
# --------------------------------------------------------------------------- #

class Sparkline(Gtk.Box):
    """不依賴 pycairo 的流量長條圖：每個取樣一根綠色（下載）與橘色（上傳）長條。"""

    def __init__(self, samples, max_points, bar_width, height_px):
        super().__init__(orientation=Gtk.Orientation.HORIZONTAL, spacing=1)
        self.samples = samples
        self.max_points = max_points
        self.bar_width = bar_width
        self.height_px = height_px
        self.set_size_request(-1, height_px)
        self.slots = []
        for _ in range(max_points):
            slot = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=1)
            slot.set_vexpand(True)
            rx_bar = Gtk.EventBox()
            rx_bar.get_style_context().add_class("rx-bar")
            rx_bar.set_valign(Gtk.Align.END)
            rx_bar.set_size_request(bar_width, 1)
            tx_bar = Gtk.EventBox()
            tx_bar.get_style_context().add_class("tx-bar")
            tx_bar.set_valign(Gtk.Align.END)
            tx_bar.set_size_request(bar_width, 1)
            slot.pack_start(rx_bar, False, False, 0)
            slot.pack_start(tx_bar, False, False, 0)
            self.pack_start(slot, False, False, 0)
            self.slots.append((rx_bar, tx_bar))
        self.update()

    def update(self):
        data = list(self.samples)[-self.max_points:]
        max_rate = max([max(rx, tx) for _, rx, tx in data] + [1024.0])
        allocated = self.get_allocated_height()
        height_px = allocated if allocated > 10 else self.height_px
        offset = self.max_points - len(data)
        for index, (rx_bar, tx_bar) in enumerate(self.slots):
            position = index - offset
            if 0 <= position < len(data):
                _, rx, tx = data[position]
                rx_bar.set_opacity(1.0)
                tx_bar.set_opacity(1.0)
                rx_bar.set_size_request(
                    self.bar_width, max(1, int(height_px * rx / max_rate))
                )
                tx_bar.set_size_request(
                    self.bar_width, max(1, int(height_px * tx / max_rate))
                )
            else:
                rx_bar.set_opacity(0.0)
                tx_bar.set_opacity(0.0)
                rx_bar.set_size_request(self.bar_width, 1)
                tx_bar.set_size_request(self.bar_width, 1)


# --------------------------------------------------------------------------- #
# 介面
# --------------------------------------------------------------------------- #

CSS = b"""
.card {
    border-radius: 12px;
    padding: 12px 16px;
    border: 1px solid alpha(@borders, 0.55);
    background-color: alpha(@theme_bg_color, 0.65);
}
.card-title { font-size: 0.82em; opacity: 0.62; }
.card-value { font-size: 1.22em; font-weight: 700; }
.ok    { color: #26a269; }
.warn  { color: #c88800; }
.err   { color: #e01b24; }
.muted { color: #77767b; }
.url-row { padding: 2px 0; }
.mono { font-family: monospace; }
.hint { opacity: 0.68; font-size: 0.92em; }
.mini-rate { font-family: monospace; font-size: 1.05em; }
.mini-addr { opacity: 0.7; }
.rx-bar { background-color: #26a269; border-radius: 1px; }
.tx-bar { background-color: #e5a50a; border-radius: 1px; }
.spark {
    background-color: alpha(@theme_fg_color, 0.045);
    border-radius: 8px;
    padding: 6px;
}
"""


class MiniWindow(Gtk.Window):
    """常駐迷你小工具。"""

    def __init__(self, center):
        super().__init__(title=APP_NAME)
        self.center = center
        center.application.add_window(self)
        self.set_default_size(380, 208)
        self.set_resizable(False)
        self.set_keep_above(True)
        self.set_position(Gtk.WindowPosition.CENTER)
        try:
            self.set_icon_from_file(ICON_PATH)
        except Exception:  # noqa: BLE001
            pass
        self.connect("delete-event", self._on_delete)

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        root.set_margin_top(12)
        root.set_margin_bottom(12)
        root.set_margin_start(14)
        root.set_margin_end(14)
        self.add(root)

        self.lbl_status = Gtk.Label(xalign=0)
        self.lbl_status.set_markup("<span foreground='%s'>●</span> —" % GREY)
        root.pack_start(self.lbl_status, False, False, 0)

        self.lbl_addr = Gtk.Label(xalign=0)
        self.lbl_addr.get_style_context().add_class("mini-addr")
        root.pack_start(self.lbl_addr, False, False, 0)

        self.lbl_rate = Gtk.Label(xalign=0)
        self.lbl_rate.get_style_context().add_class("mini-rate")
        root.pack_start(self.lbl_rate, False, False, 0)

        self.spark = Sparkline(self.center.samples, 45, 2, 40)
        root.pack_start(self.spark, False, False, 0)

        buttons = Gtk.Box(spacing=8)
        open_btn = Gtk.Button(label="展開控制台")
        open_btn.get_style_context().add_class("suggested-action")
        open_btn.connect("clicked", lambda *_: self.center.show_full())
        restart_btn = Gtk.Button(label="重啟服務")
        restart_btn.connect("clicked", lambda *_: self.center.service_action("restart"))
        buttons.pack_start(open_btn, True, True, 0)
        buttons.pack_start(restart_btn, False, False, 0)
        root.pack_start(buttons, False, False, 0)

        self.refresh()

    def _on_delete(self, *_args):
        self.center.application.quit()
        return False

    def refresh(self):
        colors = {"ok": GREEN, "warn": AMBER, "err": RED, "muted": GREY}
        color = colors.get(self.center.service_kind, GREY)
        self.lbl_status.set_markup(
            "<span foreground='%s' size='large'>●</span>  <b>%s</b>"
            % (color, GLib.markup_escape_text(self.center.service_text))
        )
        self.lbl_addr.set_text(
            "%s:%s  ·  安裝包 %s" % (
                self.center.listen_ip, self.center.listen_port, self.center.pkg_text
            )
        )
        self.refresh_rates()

    def refresh_rates(self):
        self.lbl_rate.set_text(
            "↓ %s    ↑ %s" % (
                human_rate(self.center.rx_rate), human_rate(self.center.tx_rate)
            )
        )
        self.spark.update()


class CenterWindow(Gtk.Window):
    def __init__(self, application, start_mini=False, initial_page=0):
        super().__init__(title=APP_NAME)
        self.application = application
        self.initial_page = initial_page
        application.add_window(self)
        self.set_default_size(1020, 800)
        self.set_position(Gtk.WindowPosition.CENTER)
        try:
            self.set_icon_from_file(ICON_PATH)
        except Exception:  # noqa: BLE001
            pass

        self.start_mini = start_mini
        self.mini_mode_used = start_mini
        self.listen_ip = read_unit_env("LISTEN_IP", "192.168.10.104")
        self.listen_port = read_unit_env("LISTEN_PORT", "8000")
        self.verify_results = {}
        self.manifest = None
        self.busy = False
        self._tick = 0

        self.service_text = "—"
        self.service_kind = None
        self.pkg_text = "—"

        self.rx_rate = 0.0
        self.tx_rate = 0.0
        self.total_rx = 0
        self.total_tx = 0
        self.samples = deque(maxlen=90)
        self._iface = None
        self._last_counters = None
        self._last_time = None

        self._install_css()
        self._build_ui()
        if initial_page:
            self.notebook.set_current_page(initial_page)
        self.mini = MiniWindow(self)
        self.refresh_status()
        self._sample_traffic()
        GLib.timeout_add_seconds(5, self._on_tick)
        GLib.timeout_add_seconds(2, self._sample_traffic)
        self.connect("delete-event", self._on_delete)

    # -- 視窗切換 ---------------------------------------------------------- #

    def _on_delete(self, *_args):
        if self.mini_mode_used:
            self.hide()
            self.mini.show_all()
            self.mini.present()
            return True
        self.application.quit()
        return False

    def show_full(self):
        self.mini_mode_used = True
        if self.mini is not None:
            self.mini.hide()
        self.show_all()
        self.present()

    def show_mini(self):
        self.mini_mode_used = True
        self.hide()
        self.mini.show_all()
        self.mini.present()

    # -- 建立介面 ---------------------------------------------------------- #

    def _install_css(self):
        provider = Gtk.CssProvider()
        provider.load_from_data(CSS)
        screen = Gdk.Screen.get_default()
        if screen is not None:
            Gtk.StyleContext.add_provider_for_screen(
                screen, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
            )

    def _build_ui(self):
        header = Gtk.HeaderBar()
        header.set_show_close_button(True)
        header.set_title(APP_NAME)
        header.set_subtitle("局域網離線安裝 · 分發控制台")

        mini_btn = Gtk.Button.new_from_icon_name("window-restore-symbolic", Gtk.IconSize.BUTTON)
        mini_btn.set_tooltip_text("切換到迷你小工具")
        mini_btn.connect("clicked", lambda *_: self.show_mini())
        header.pack_start(mini_btn)

        refresh_btn = Gtk.Button.new_from_icon_name("view-refresh-symbolic", Gtk.IconSize.BUTTON)
        refresh_btn.set_tooltip_text("重新整理狀態")
        refresh_btn.connect("clicked", lambda *_: self.refresh_status())
        header.pack_end(refresh_btn)
        self.set_titlebar(header)

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        root.set_margin_top(14)
        root.set_margin_bottom(14)
        root.set_margin_start(16)
        root.set_margin_end(16)
        self.add(root)

        cards = Gtk.Box(spacing=10)
        cards.set_homogeneous(True)
        self.card_service, self.lbl_service = self._make_card("服務狀態")
        self.card_listen, self.lbl_listen = self._make_card("監聽位址")
        self.card_ip, self.lbl_ip = self._make_card("分發 IP")
        self.card_pkg, self.lbl_pkg = self._make_card("安裝包")
        for card in (self.card_service, self.card_listen, self.card_ip, self.card_pkg):
            cards.pack_start(card, True, True, 0)
        root.pack_start(cards, False, False, 0)

        actions = Gtk.Box(spacing=8)
        self.btn_start = self._make_button("啟動服務", "media-playback-start-symbolic")
        self.btn_stop = self._make_button("停止服務", "media-playback-stop-symbolic")
        self.btn_restart = self._make_button("重啟服務", "view-refresh-symbolic")
        self.btn_sync = self._make_button("同步安裝包", "folder-download-symbolic")
        self.btn_verify = self._make_button("校驗 SHA256", "security-high-symbolic")
        self.btn_open = self._make_button("分發目錄", "folder-open-symbolic")

        self.btn_start.connect("clicked", lambda *_: self.service_action("start"))
        self.btn_stop.connect("clicked", lambda *_: self.service_action("stop"))
        self.btn_restart.connect("clicked", lambda *_: self.service_action("restart"))
        self.btn_sync.connect("clicked", self.on_sync)
        self.btn_verify.connect("clicked", self.on_verify)
        self.btn_open.connect("clicked", lambda *_: self.open_path(PKG_DIR))

        for btn in (self.btn_start, self.btn_stop, self.btn_restart):
            actions.pack_start(btn, False, False, 0)
        actions.pack_start(Gtk.Separator(orientation=Gtk.Orientation.VERTICAL), False, False, 4)
        actions.pack_start(self.btn_sync, False, False, 0)
        actions.pack_start(self.btn_verify, False, False, 0)
        actions.pack_start(self.btn_open, False, False, 0)
        root.pack_start(actions, False, False, 0)

        self.notebook = Gtk.Notebook()
        self.notebook.set_vexpand(True)

        self.page_pkg = self._build_packages_page()
        self.page_traffic = self._build_traffic_page()
        self.page_log = self._build_log_page()
        self.page_out = self._build_output_page()
        self.page_client = self._build_client_page()
        self.page_log_index = 2
        self.page_out_index = 3

        self.notebook.append_page(self.page_pkg, Gtk.Label(label="安裝包"))
        self.notebook.append_page(self.page_traffic, Gtk.Label(label="流量"))
        self.notebook.append_page(self.page_log, Gtk.Label(label="服務日誌"))
        self.notebook.append_page(self.page_out, Gtk.Label(label="操作輸出"))
        self.notebook.append_page(self.page_client, Gtk.Label(label="客戶端"))
        self.notebook.connect("switch-page", self._on_page_change)
        root.pack_start(self.notebook, True, True, 0)

        bottom = Gtk.Box(spacing=12)
        self.status_label = Gtk.Label(label="就緒", xalign=0)
        self.status_label.set_ellipsize(Pango.EllipsizeMode.END)
        bottom.pack_start(self.status_label, True, True, 0)
        self.progress = Gtk.ProgressBar()
        self.progress.set_size_request(220, -1)
        self.progress.set_no_show_all(True)
        bottom.pack_end(self.progress, False, False, 0)
        root.pack_start(bottom, False, False, 0)

    def _make_card(self, title):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
        box.get_style_context().add_class("card")
        title_label = Gtk.Label(label=title, xalign=0)
        title_label.get_style_context().add_class("card-title")
        value_label = Gtk.Label(label="—", xalign=0)
        value_label.get_style_context().add_class("card-value")
        value_label.set_ellipsize(Pango.EllipsizeMode.END)
        box.pack_start(title_label, False, False, 0)
        box.pack_start(value_label, False, False, 0)
        frame = Gtk.Box()
        frame.pack_start(box, True, True, 0)
        return frame, value_label

    def _make_button(self, label, icon_name):
        button = Gtk.Button()
        content = Gtk.Box(spacing=6)
        image = Gtk.Image.new_from_icon_name(icon_name, Gtk.IconSize.BUTTON)
        content.pack_start(image, False, False, 0)
        content.pack_start(Gtk.Label(label=label), False, False, 0)
        button.add(content)
        button.set_tooltip_text(label)
        return button

    def _build_packages_page(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_margin_top(10)
        box.set_margin_bottom(10)
        box.set_margin_start(10)
        box.set_margin_end(10)

        self.pkg_summary = Gtk.Label(label="正在讀取清單…", xalign=0)
        self.pkg_summary.set_ellipsize(Pango.EllipsizeMode.END)
        box.pack_start(self.pkg_summary, False, False, 0)

        scroller = Gtk.ScrolledWindow()
        scroller.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        self.store = Gtk.ListStore(str, str, str, str, str, str, str, str, str)
        self.tree = Gtk.TreeView(model=self.store)
        self.tree.set_grid_lines(Gtk.TreeViewGridLines.HORIZONTAL)
        columns = [
            ("狀態", 88, False, 7),
            ("軟體", 104, False, None),
            ("平台 / 架構", 138, False, None),
            ("版本", 86, False, None),
            ("大小", 82, False, None),
            ("檔案", 300, True, None),
            ("校驗", 92, False, 8),
        ]
        for index, (title, width, monospace, colour) in enumerate(columns):
            renderer = Gtk.CellRendererText()
            renderer.set_property("ellipsize", Pango.EllipsizeMode.END)
            if monospace:
                renderer.set_property("family", "monospace")
            attributes = {"text": index}
            if colour is not None:
                attributes["foreground"] = colour
            column = Gtk.TreeViewColumn(title, renderer, **attributes)
            column.set_resizable(True)
            column.set_min_width(width)
            column.set_expand(index == 5)
            self.tree.append_column(column)
        scroller.add(self.tree)
        box.pack_start(scroller, True, True, 0)
        return box

    def _build_traffic_page(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        box.set_margin_top(12)
        box.set_margin_bottom(12)
        box.set_margin_start(14)
        box.set_margin_end(14)

        header = Gtk.Box(spacing=18)
        self.lbl_traffic = Gtk.Label(xalign=0)
        self.lbl_traffic.set_markup("<b>↓ 0 B/s    ↑ 0 B/s</b>")
        header.pack_start(self.lbl_traffic, False, False, 0)
        self.lbl_traffic_total = Gtk.Label(xalign=0)
        self.lbl_traffic_total.get_style_context().add_class("hint")
        header.pack_start(self.lbl_traffic_total, False, False, 0)
        self.lbl_traffic_iface = Gtk.Label(xalign=0)
        self.lbl_traffic_iface.get_style_context().add_class("hint")
        header.pack_end(self.lbl_traffic_iface, False, False, 0)
        box.pack_start(header, False, False, 0)

        self.chart = Sparkline(self.samples, 90, 3, 280)
        self.chart.get_style_context().add_class("spark")
        self.chart.set_vexpand(True)
        box.pack_start(self.chart, True, True, 0)

        legend = Gtk.Label(xalign=0)
        legend.set_markup(
            '<span foreground="#26a269">●</span> 下載    '
            '<span foreground="#e5a50a">●</span> 上傳'
            '    <span foreground="#77767b">每 2 秒取樣，顯示最近 3 分鐘</span>'
        )
        box.pack_start(legend, False, False, 0)
        return box

    def _build_log_page(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_margin_top(10)
        box.set_margin_bottom(10)
        box.set_margin_start(10)
        box.set_margin_end(10)

        bar = Gtk.Box(spacing=8)
        hint = Gtk.Label(label="顯示最近 300 行；切換到此頁會自動更新。", xalign=0)
        hint.get_style_context().add_class("hint")
        bar.pack_start(hint, True, True, 0)
        refresh = Gtk.Button(label="重新整理")
        refresh.connect("clicked", lambda *_: self.refresh_log())
        bar.pack_end(refresh, False, False, 0)
        box.pack_start(bar, False, False, 0)

        self.log_view = self._make_text_view()
        scroller = Gtk.ScrolledWindow()
        scroller.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        scroller.add(self.log_view)
        box.pack_start(scroller, True, True, 0)
        return box

    def _build_output_page(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_margin_top(10)
        box.set_margin_bottom(10)
        box.set_margin_start(10)
        box.set_margin_end(10)

        bar = Gtk.Box(spacing=8)
        hint = Gtk.Label(label="同步安裝包、授權操作與錯誤訊息會顯示在這裡。", xalign=0)
        hint.get_style_context().add_class("hint")
        bar.pack_start(hint, True, True, 0)
        clear = Gtk.Button(label="清空")
        clear.connect("clicked", lambda *_: self.out_view.get_buffer().set_text(""))
        bar.pack_end(clear, False, False, 0)
        box.pack_start(bar, False, False, 0)

        self.out_view = self._make_text_view()
        scroller = Gtk.ScrolledWindow()
        scroller.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        scroller.add(self.out_view)
        box.pack_start(scroller, True, True, 0)
        return box

    def _make_text_view(self):
        view = Gtk.TextView()
        view.set_editable(False)
        view.set_cursor_visible(False)
        view.set_monospace(True)
        view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
        return view

    def _build_client_page(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        box.set_margin_top(12)
        box.set_margin_bottom(12)
        box.set_margin_start(14)
        box.set_margin_end(14)

        title = Gtk.Label(xalign=0)
        title.set_markup("<b>客戶端安裝</b>")
        box.pack_start(title, False, False, 0)

        hint = Gtk.Label(
            xalign=0,
            wrap=True,
            label="客戶端只需連到同一個局域網，用瀏覽器打開下面的連結下載引導腳本，"
                  "再在終端機執行即可。客戶端不需要訪問外網。",
        )
        hint.get_style_context().add_class("hint")
        box.pack_start(hint, False, False, 0)

        base = "http://%s:%s" % (self.listen_ip, self.listen_port)
        rows = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        rows.pack_start(self._make_url_row("Ubuntu / macOS", base + "/bootstrap.sh"), False, False, 0)
        rows.pack_start(self._make_url_row("Windows", base + "/bootstrap.ps1"), False, False, 0)
        rows.pack_start(self._make_url_row("Termux (Android)", base + "/bootstrap-termux.sh"), False, False, 0)
        rows.pack_start(self._make_url_row("版本清單", base + "/manifest.json"), False, False, 0)
        box.pack_start(rows, False, False, 0)

        box.pack_start(Gtk.Separator(), False, False, 2)

        cmd_title = Gtk.Label(xalign=0)
        cmd_title.set_markup("<b>在客戶端執行</b>")
        box.pack_start(cmd_title, False, False, 0)

        commands = (
            ("Ubuntu / macOS", "cd ~/Downloads\nbash bootstrap.sh"),
            ("Windows (PowerShell)",
             "cd $HOME\\Downloads\n"
             "powershell -NoProfile -ExecutionPolicy Bypass -File .\\bootstrap.ps1"),
            ("Termux (Android, ARM64)",
             "curl -O %s/bootstrap-termux.sh\nbash bootstrap-termux.sh" % base),
        )
        for label_text, command in commands:
            row = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
            label = Gtk.Label(label=label_text, xalign=0)
            label.get_style_context().add_class("hint")
            row.pack_start(label, False, False, 0)
            code = Gtk.Label(xalign=0)
            code.set_selectable(True)
            code.get_style_context().add_class("mono")
            code.set_text(command)
            row.pack_start(code, False, False, 0)
            copy_btn = Gtk.Button(label="複製命令")
            copy_btn.connect("clicked", lambda _b, c=command: self.copy_text(c))
            row.pack_start(copy_btn, False, False, 0)
            box.pack_start(row, False, False, 0)

        note = Gtk.Label(
            xalign=0,
            wrap=True,
            label="提示：若客戶端設定了系統代理，請把 %s 加入代理例外，或安裝時暫時關閉代理。"
                  "Termux 僅支援 ARM64 的 F-Droid／GitHub 版；Claude Code 會透過 musl loader 原生執行。"
                  % self.listen_ip,
        )
        note.get_style_context().add_class("hint")
        box.pack_start(note, False, False, 0)

        scroller = Gtk.ScrolledWindow()
        scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroller.add(box)
        return scroller

    def _make_url_row(self, label_text, url):
        row = Gtk.Box(spacing=8)
        row.get_style_context().add_class("url-row")
        label = Gtk.Label(label=label_text, xalign=0, width_chars=15)
        row.pack_start(label, False, False, 0)
        link = Gtk.LinkButton(uri=url, label=url)
        link.set_halign(Gtk.Align.START)
        row.pack_start(link, True, True, 0)
        copy_btn = Gtk.Button.new_from_icon_name("edit-copy-symbolic", Gtk.IconSize.BUTTON)
        copy_btn.set_tooltip_text("複製網址")
        copy_btn.connect("clicked", lambda *_: self.copy_text(url))
        row.pack_end(copy_btn, False, False, 0)
        return row

    # -- 流量取樣 ---------------------------------------------------------- #

    def _sample_traffic(self):
        now = time.monotonic()
        if self._iface is None:
            self._iface = find_interface_for(self.listen_ip)
        counters = read_iface_counters(self._iface)

        if counters is None:
            # 網卡可能尚未插入或被重新命名，下次重新偵測
            self._iface = None
            self._last_counters = None
            self._last_time = None
            self.rx_rate = 0.0
            self.tx_rate = 0.0
        else:
            if self._last_counters is not None and self._last_time is not None:
                elapsed = now - self._last_time
                if elapsed > 0.05:
                    rx_delta = max(0, counters[0] - self._last_counters[0])
                    tx_delta = max(0, counters[1] - self._last_counters[1])
                    self.rx_rate = rx_delta / elapsed
                    self.tx_rate = tx_delta / elapsed
                    self.total_rx += rx_delta
                    self.total_tx += tx_delta
            self._last_counters = counters
            self._last_time = now

        self.samples.append((now, self.rx_rate, self.tx_rate))
        self._update_traffic_labels()
        return True

    def _update_traffic_labels(self):
        self.lbl_traffic.set_markup(
            "<b>↓ %s    ↑ %s</b>" % (human_rate(self.rx_rate), human_rate(self.tx_rate))
        )
        self.lbl_traffic_total.set_text(
            "本次累計  ↓ %s   ↑ %s" % (human_size(self.total_rx), human_size(self.total_tx))
        )
        self.lbl_traffic_iface.set_text("網卡：%s" % (self._iface or "未取得"))
        self.chart.update()
        if self.mini is not None:
            self.mini.refresh_rates()

    # -- 狀態更新 ---------------------------------------------------------- #

    def _on_tick(self):
        self._tick += 1
        self.refresh_status()
        if self.notebook.get_current_page() == self.page_log_index and self._tick % 2 == 0:
            self.refresh_log()
        return True

    def _on_page_change(self, notebook, page, page_num):
        if page_num == self.page_log_index:
            self.refresh_log()

    def refresh_status(self):
        info, installed = service_info()
        active = info.get("ActiveState", "unknown")
        sub = info.get("SubState", "")
        restarts = info.get("NRestarts", "0")

        if not installed:
            service_text, service_kind = "未安裝", "err"
            self.lbl_service.set_tooltip_text(
                "找不到 %s，請先安裝 deploy/ai-cli-http.service" % UNIT_INSTALLED
            )
        elif active == "active":
            try:
                restart_count = int(restarts)
            except ValueError:
                restart_count = 0
            service_text = "執行中" if restart_count == 0 else "執行中 · 重啟 %d 次" % restart_count
            service_kind = "ok"
            self.lbl_service.set_tooltip_text(
                "SubState=%s · 本次啟動後自動重啟 %s 次" % (sub, restarts)
            )
        elif active == "activating":
            service_text, service_kind = "等待 IP 就緒…", "warn"
            self.lbl_service.set_tooltip_text(
                "服務正在等待 %s 出現在網卡上；取得 IP 後會自動啟動。" % self.listen_ip
            )
        elif active == "failed":
            service_text, service_kind = "失敗", "err"
            self.lbl_service.set_tooltip_text("請看「服務日誌」頁")
        elif active == "inactive":
            service_text, service_kind = "已停止", "muted"
            self.lbl_service.set_tooltip_text("重新啟動請按「啟動服務」")
        else:
            service_text, service_kind = active, "warn"
            self.lbl_service.set_tooltip_text("SubState=%s" % sub)
        self.service_text = service_text
        self.service_kind = service_kind
        self._set_label(self.lbl_service, service_text, service_kind)

        addrs = listening_addresses(self.listen_port)
        expected = "%s:%s" % (self.listen_ip, self.listen_port)
        if addrs:
            if expected in addrs:
                self._set_label(self.lbl_listen, expected, "ok")
            else:
                self._set_label(self.lbl_listen, ", ".join(addrs), "warn")
            self.lbl_listen.set_tooltip_text("ss -ltn：%s" % ", ".join(addrs))
        else:
            self._set_label(self.lbl_listen, "未監聽", "warn")
            self.lbl_listen.set_tooltip_text("服務尚未綁定 %s" % expected)

        if address_present(self.listen_ip):
            self._set_label(self.lbl_ip, self.listen_ip, "ok")
            self.lbl_ip.set_tooltip_text("網卡已取得固定分發 IP")
        else:
            self._set_label(self.lbl_ip, "未就緒", "warn")
            self.lbl_ip.set_tooltip_text(
                "網卡上還沒有 %s，請確認 WiFi 已連線、DHCP 綁定生效" % self.listen_ip
            )

        try:
            self.manifest = load_manifest()
        except Exception as exc:  # noqa: BLE001
            self.manifest = None
            self._set_label(self.lbl_pkg, "無清單", "err")
            self.lbl_pkg.set_tooltip_text("無法讀取 %s：%s" % (MANIFEST_PATH, exc))
            self.pkg_summary.set_text("無法讀取清單：%s" % exc)
            self.pkg_text = "無清單"
        else:
            packages = self.manifest.get("packages", [])
            present = 0
            total_bytes = 0
            for pkg in packages:
                path = os.path.join(PKG_DIR, pkg["file"])
                if os.path.isfile(path):
                    present += 1
                    total_bytes += os.path.getsize(path)
            missing = len(packages) - present
            text = "%d/%d · %s" % (present, len(packages), human_size(total_bytes))
            self.pkg_text = text
            self._set_label(self.lbl_pkg, text, "ok" if missing == 0 else "warn")
            self.lbl_pkg.set_tooltip_text(
                "共 %d 個檔案，缺少 %d 個；內容變更後可按「校驗 SHA256」" % (len(packages), missing)
            )
            versions = {}
            for pkg in packages:
                versions.setdefault(pkg.get("software", "?"), pkg.get("version", "?"))
            generated = self.manifest.get("generated_at", "")
            summary = "  ·  ".join(
                "%s %s" % (name, ver) for name, ver in sorted(versions.items())
            )
            self.pkg_summary.set_text(
                "%s%s" % (summary, ("  ·  清單 %s" % generated[:10]) if generated else "")
            )
            self._refresh_table(package_rows(self.manifest, self.verify_results))

        if self.mini is not None:
            self.mini.refresh()

    def _refresh_table(self, rows):
        if len(self.store) != len(rows):
            self.store.clear()
            for row in rows:
                self.store.append(row)
            return
        for index, row in enumerate(rows):
            for column, value in enumerate(row):
                self.store[index][column] = value

    def refresh_log(self):
        rc, out, err = run(
            [JOURNALCTL, "-u", UNIT_NAME, "-n", "300", "--no-pager", "--output=short-iso"],
            timeout=15,
        )
        text = out if out else (err or "無法讀取日誌（可能沒有權限）")
        self.log_view.get_buffer().set_text(text)
        end = self.log_view.get_buffer().get_end_iter()
        self.log_view.scroll_to_iter(end, 0.0, False, 0.0, 0.0)

    def _set_label(self, label, text, kind=None):
        label.set_text(text)
        context = label.get_style_context()
        for name in ("ok", "warn", "err", "muted"):
            context.remove_class(name)
        if kind:
            context.add_class(kind)

    def say(self, text, kind=None):
        self._set_label(self.status_label, text, kind)

    # -- 操作 -------------------------------------------------------------- #

    def _set_buttons(self, sensitive):
        for btn in (self.btn_start, self.btn_stop, self.btn_restart,
                    self.btn_sync, self.btn_verify):
            btn.set_sensitive(sensitive)

    def service_action(self, action):
        if self.busy:
            return
        labels = {"start": "啟動", "stop": "停止", "restart": "重啟"}
        self.busy = True
        self._set_buttons(False)
        self.say("正在%s服務，請在彈出的視窗輸入授權密碼…" % labels[action], "warn")
        script = "%s daemon-reload && %s %s %s" % (
            SYSTEMCTL, SYSTEMCTL, action, UNIT_NAME
        )

        def worker():
            rc, out, err = run([PKEXEC, "/bin/sh", "-c", script], timeout=240)
            GLib.idle_add(self._action_done, action, rc, (out + "\n" + err).strip())

        threading.Thread(target=worker, daemon=True).start()

    def _action_done(self, action, rc, message):
        self.busy = False
        self._set_buttons(True)
        if rc == 0:
            self.say("服務已%s。" % {"start": "啟動", "stop": "停止", "restart": "重啟"}[action], "ok")
        elif rc in (126, 127):
            self.say("已取消授權，服務未變更。", "warn")
        else:
            self.say("操作失敗（rc=%s），詳見「操作輸出」。" % rc, "err")
            if message:
                self.append_output("$ %s\n%s\n" % (action, message))
        self.refresh_status()

    def on_sync(self):
        if self.busy:
            return
        self.busy = True
        self._set_buttons(False)
        self.notebook.set_current_page(self.page_out_index)
        self.append_output("\n===== 開始同步安裝包 =====\n")
        self.say("同步中…（需要能訪問 GitHub）", "warn")

        def worker():
            try:
                proc = subprocess.Popen(
                    [BASH, SYNC_SCRIPT],
                    cwd=REPO_DIR,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                    bufsize=1,
                    env={**os.environ, "TERM": "dumb"},
                )
                assert proc.stdout is not None
                for line in proc.stdout:
                    GLib.idle_add(self.append_output, line)
                rc = proc.wait()
            except Exception as exc:  # noqa: BLE001
                GLib.idle_add(self.append_output, "啟動同步腳本失敗：%s\n" % exc)
                rc = 1
            GLib.idle_add(self._sync_done, rc)

        threading.Thread(target=worker, daemon=True).start()

    def _sync_done(self, rc):
        self.busy = False
        self._set_buttons(True)
        self.verify_results = {}
        self.append_output("===== 同步結束（rc=%s）=====\n" % rc)
        self.say("同步完成。" if rc == 0 else "同步有錯誤，請看「操作輸出」。",
                 "ok" if rc == 0 else "err")
        self.refresh_status()

    def on_verify(self):
        if self.busy:
            return
        if self.manifest is None:
            self.say("沒有可校驗的清單。", "err")
            return
        packages = self.manifest.get("packages", [])
        if not packages:
            self.say("清單裡沒有安裝包。", "err")
            return

        dialog = Gtk.MessageDialog(
            transient_for=self,
            modal=True,
            message_type=Gtk.MessageType.QUESTION,
            buttons=Gtk.ButtonsType.OK_CANCEL,
            text="校驗全部安裝包？",
            secondary_text="將重新計算 %d 個檔案的 SHA256，可能需要一點時間。" % len(packages),
        )
        response = dialog.run()
        dialog.destroy()
        if response != Gtk.ResponseType.OK:
            return

        self.busy = True
        self._set_buttons(False)
        self.progress.show()
        self.progress.set_fraction(0.0)
        self.verify_results = {}
        self.say("正在校驗 SHA256…", "warn")

        def worker():
            ok = bad = missing = 0
            for index, pkg in enumerate(packages):
                path = os.path.join(PKG_DIR, pkg["file"])
                if not os.path.isfile(path):
                    result = "✗ 缺失"
                    missing += 1
                else:
                    try:
                        digest = hashlib.sha256()
                        with open(path, "rb") as fh:
                            for chunk in iter(lambda: fh.read(1 << 20), b""):
                                digest.update(chunk)
                        if digest.hexdigest().lower() == pkg["sha256"].lower():
                            result = "✓ 通過"
                            ok += 1
                        else:
                            result = "✗ 不符"
                            bad += 1
                    except Exception:  # noqa: BLE001
                        result = "✗ 讀取失敗"
                        bad += 1
                self.verify_results[pkg["file"]] = result
                GLib.idle_add(self.progress.set_fraction, (index + 1) / len(packages))
                GLib.idle_add(self._refresh_table,
                              package_rows(self.manifest, self.verify_results))
            GLib.idle_add(self._verify_done, ok, bad, missing)

        threading.Thread(target=worker, daemon=True).start()

    def _verify_done(self, ok, bad, missing):
        self.busy = False
        self._set_buttons(True)
        self.progress.hide()
        if bad == 0 and missing == 0:
            self.say("校驗完成：%d 個檔案全部通過。" % ok, "ok")
        else:
            self.say("校驗完成：通過 %d、不符 %d、缺失 %d。" % (ok, bad, missing), "err")

    def append_output(self, text):
        text = ANSI_RE.sub("", text)
        buffer = self.out_view.get_buffer()
        if buffer.get_char_count() > 400000:
            buffer.delete(buffer.get_start_iter(), buffer.get_iter_at_offset(200000))
        buffer.insert(buffer.get_end_iter(), text)
        buffer.place_cursor(buffer.get_end_iter())
        self.out_view.scroll_to_mark(buffer.get_insert(), 0.0, False, 0.0, 0.0)

    def copy_text(self, text):
        clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
        clipboard.set_text(text, -1)
        clipboard.store()
        self.say("已複製：%s" % text.replace("\n", " "), "ok")

    def open_path(self, path):
        if not os.path.exists(path):
            self.say("路徑不存在：%s" % path, "err")
            return
        try:
            subprocess.Popen([XDG_OPEN, path], stderr=subprocess.DEVNULL)
            self.say("已開啟：%s" % path)
        except Exception as exc:  # noqa: BLE001
            self.say("開啟失敗：%s" % exc, "err")


class CenterApplication(Gtk.Application):
    """單一實例：第二次啟動會喚出既有視窗，而不是再開一份。"""

    def __init__(self, start_mini=False, initial_page=0):
        super().__init__(application_id=APP_ID)
        self.start_mini = start_mini
        self.initial_page = initial_page
        self.center = None
        self.connect("activate", self._on_activate)

    def _on_activate(self, _application):
        if self.center is None:
            self.center = CenterWindow(
                self, start_mini=self.start_mini, initial_page=self.initial_page
            )
            if self.start_mini:
                self.center.mini.show_all()
                self.center.mini.present()
            else:
                self.center.show_all()
                self.center.present()
                if self.center.initial_page:
                    self.center.notebook.set_current_page(self.center.initial_page)
        else:
            self.center.show_full()


def main():
    if "--check" in sys.argv:
        cli_report()
        return
    GLib.set_prgname("ai-cli-center")
    GLib.set_application_name(APP_NAME)
    application = CenterApplication(
        start_mini="--mini" in sys.argv,
        initial_page=1 if "--traffic" in sys.argv else 0,
    )
    application.run([sys.argv[0]])


if __name__ == "__main__":
    main()
