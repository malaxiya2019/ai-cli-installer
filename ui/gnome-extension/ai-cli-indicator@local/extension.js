// AI CLI 分發中心 — GNOME 頂欄指示器
//
// 頂欄顯示一個狀態點與即時收發速率；點擊展開選單，可開啟控制台、
// 開啟迷你視窗、重啟服務、複製客戶端下載網址。
//
// 適用 GNOME Shell 46（Ubuntu 24.04）。

import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import St from 'gi://St';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const UNIT_NAME = 'ai-cli-http.service';
const UNIT_PATH = '/etc/systemd/system/ai-cli-http.service';
const DEFAULT_IP = '192.168.10.104';
const DEFAULT_PORT = '8000';
const POLL_SECONDS = 5;

const SYSTEMCTL = GLib.find_program_in_path('systemctl') || '/usr/bin/systemctl';
const PYTHON = GLib.find_program_in_path('python3') || '/usr/bin/python3';
const PKEXEC = GLib.find_program_in_path('pkexec') || '/usr/bin/pkexec';
const XDG_OPEN = GLib.find_program_in_path('xdg-open') || '/usr/bin/xdg-open';

const STATE_STYLE = {
    active: ['執行中', '#26a269'],
    activating: ['等待 IP', '#c88800'],
    inactive: ['已停止', '#77767b'],
    failed: ['失敗', '#e01b24'],
    missing: ['未安裝', '#e01b24'],
};

function readText(path) {
    try {
        const file = Gio.File.new_for_path(path);
        const [ok, contents] = file.load_contents(null);
        return ok ? new TextDecoder().decode(contents) : '';
    } catch (e) {
        return '';
    }
}

function runAsync(argv, callback) {
    try {
        const proc = Gio.Subprocess.new(
            argv,
            Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE
        );
        proc.communicate_utf8_async(null, null, (p, res) => {
            let stdout = '';
            let stderr = '';
            try {
                [, stdout, stderr] = p.communicate_utf8_finish(res);
            } catch (e) {
                stderr = String(e);
            }
            callback(stdout, stderr);
        });
    } catch (e) {
        callback('', String(e));
    }
}

function spawnDetached(argv) {
    try {
        Gio.Subprocess.new(argv, Gio.SubprocessFlags.NONE);
    } catch (e) {
        logError(e, 'ai-cli-indicator: 無法執行 ' + argv.join(' '));
    }
}

function repoDir() {
    const text = readText(GLib.get_home_dir() + '/.config/ai-cli-center.json');
    try {
        const config = JSON.parse(text);
        if (config && typeof config.repo_dir === 'string' && config.repo_dir)
            return config.repo_dir;
    } catch (e) {
        // 設定檔不存在或格式錯誤，使用預設路徑
    }
    return GLib.get_home_dir() + '/ai-cli-installer';
}

function unitSettings() {
    const text = readText(UNIT_PATH);
    const ip = text.match(/Environment\s*=\s*LISTEN_IP\s*=\s*(\S+)/);
    const port = text.match(/Environment\s*=\s*LISTEN_PORT\s*=\s*(\S+)/);
    return {
        ip: ip ? ip[1] : DEFAULT_IP,
        port: port ? port[1] : DEFAULT_PORT,
    };
}

function defaultInterface() {
    const text = readText('/proc/net/route');
    for (const line of text.split('\n').slice(1)) {
        const fields = line.trim().split(/\s+/);
        if (fields.length > 1 && fields[1] === '00000000')
            return fields[0];
    }
    return null;
}

function readCounters(iface) {
    if (!iface)
        return null;
    const text = readText('/proc/net/dev');
    for (const line of text.split('\n')) {
        const pos = line.indexOf(':');
        if (pos < 0 || line.slice(0, pos).trim() !== iface)
            continue;
        const fields = line.slice(pos + 1).trim().split(/\s+/);
        if (fields.length < 9)
            return null;
        return {rx: Number(fields[0]), tx: Number(fields[8])};
    }
    return null;
}

function humanRate(bytesPerSecond, compact = false) {
    const units = compact ? ['B', 'K', 'M', 'G'] : ['B/s', 'KB/s', 'MB/s', 'GB/s'];
    let value = bytesPerSecond;
    let index = 0;
    while (value >= 1024 && index < units.length - 1) {
        value /= 1024;
        index++;
    }
    const digits = value >= 10 || index === 0 ? 0 : 1;
    return `${value.toFixed(digits)}${compact ? '' : ' '}${units[index]}`;
}

function packageStatus() {
    try {
        const text = readText(GLib.get_home_dir() + '/ai-packages/manifest.json');
        const data = JSON.parse(text);
        const packages = data.packages || [];
        let missing = 0;
        for (const pkg of packages) {
            const file = Gio.File.new_for_path(
                GLib.get_home_dir() + '/ai-packages/' + pkg.file
            );
            if (!file.query_exists(null))
                missing++;
        }
        return `${packages.length - missing}/${packages.length}`;
    } catch (e) {
        return '—';
    }
}

class Indicator extends PanelMenu.Button {
    constructor() {
        super(0.0, 'AI CLI 分發中心', false);

        this._destroyed = false;
        this._polling = false;
        this._timer = 0;
        this._lastCounters = null;
        this._lastSample = 0;
        this._rxRate = 0;
        this._txRate = 0;
        this._iface = null;
        this._state = 'unknown';
        this._address = DEFAULT_IP;
        this._port = DEFAULT_PORT;

        this._label = new St.Label({
            text: '● AI CLI',
            y_align: Clutter.ActorAlign.CENTER,
        });
        this.add_child(this._label);

        this._buildMenu();
        this._poll();
        this._timer = GLib.timeout_add_seconds(
            GLib.PRIORITY_DEFAULT,
            POLL_SECONDS,
            () => {
                this._poll();
                return GLib.SOURCE_CONTINUE;
            }
        );
    }

    _buildMenu() {
        this._statusItem = new PopupMenu.PopupMenuItem('狀態：—');
        this._statusItem.reactive = false;
        this.menu.addMenuItem(this._statusItem);

        this._addrItem = new PopupMenu.PopupMenuItem('位址：—');
        this._addrItem.reactive = false;
        this.menu.addMenuItem(this._addrItem);

        this._rateItem = new PopupMenu.PopupMenuItem('速率：—');
        this._rateItem.reactive = false;
        this.menu.addMenuItem(this._rateItem);

        this._pkgItem = new PopupMenu.PopupMenuItem('安裝包：—');
        this._pkgItem.reactive = false;
        this.menu.addMenuItem(this._pkgItem);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        const openItem = new PopupMenu.PopupMenuItem('開啟控制台');
        openItem.connect('activate', () => this._openConsole());
        this.menu.addMenuItem(openItem);

        const miniItem = new PopupMenu.PopupMenuItem('開啟迷你視窗');
        miniItem.connect('activate', () => this._openMini());
        this.menu.addMenuItem(miniItem);

        const restartItem = new PopupMenu.PopupMenuItem('重啟分發服務');
        restartItem.connect('activate', () => this._restartService());
        this.menu.addMenuItem(restartItem);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        const copyItem = new PopupMenu.PopupMenuItem('複製客戶端下載網址');
        copyItem.connect('activate', () => this._copyUrl());
        this.menu.addMenuItem(copyItem);

        const dirItem = new PopupMenu.PopupMenuItem('開啟分發目錄');
        dirItem.connect('activate', () =>
            spawnDetached([XDG_OPEN, GLib.get_home_dir() + '/ai-packages'])
        );
        this.menu.addMenuItem(dirItem);
    }

    _openConsole() {
        spawnDetached([PYTHON, repoDir() + '/ui/ai_cli_center.py']);
    }

    _openMini() {
        spawnDetached([PYTHON, repoDir() + '/ui/ai_cli_center.py', '--mini']);
    }

    _restartService() {
        spawnDetached([
            PKEXEC,
            '/bin/sh',
            '-c',
            `${SYSTEMCTL} daemon-reload && ${SYSTEMCTL} restart ${UNIT_NAME}`,
        ]);
    }

    _url() {
        return `http://${this._address}:${this._port}`;
    }

    _copyUrl() {
        St.Clipboard.get_default().set_text(
            St.ClipboardType.CLIPBOARD,
            this._url()
        );
    }

    _poll() {
        if (this._destroyed || this._polling)
            return;
        this._polling = true;

        const settings = unitSettings();
        this._address = settings.ip;
        this._port = settings.port;

        runAsync(
            [SYSTEMCTL, 'show', UNIT_NAME, '-p', 'LoadState', '-p', 'ActiveState', '--no-pager'],
            (stdout) => {
                if (this._destroyed)
                    return;
                const info = {};
                for (const line of stdout.split('\n')) {
                    const pos = line.indexOf('=');
                    if (pos > 0)
                        info[line.slice(0, pos)] = line.slice(pos + 1);
                }
                if (info.LoadState === 'not-found')
                    this._state = 'missing';
                else
                    this._state = info.ActiveState || 'unknown';

                this._updateRates();
                this._render();
                this._polling = false;
            }
        );
    }

    _updateRates() {
        const now = GLib.get_monotonic_time() / 1e6;
        const iface = defaultInterface();
        const counters = readCounters(iface);

        if (counters) {
            if (this._lastCounters && this._lastSample) {
                const elapsed = now - this._lastSample;
                if (elapsed > 0.2) {
                    this._rxRate = Math.max(
                        0, (counters.rx - this._lastCounters.rx) / elapsed);
                    this._txRate = Math.max(
                        0, (counters.tx - this._lastCounters.tx) / elapsed);
                }
            }
            this._lastCounters = counters;
            this._lastSample = now;
            this._iface = iface;
        } else {
            this._lastCounters = null;
            this._lastSample = 0;
            this._iface = null;
            this._rxRate = 0;
            this._txRate = 0;
        }
    }

    _render() {
        const [stateText, color] = STATE_STYLE[this._state] ||
            [this._state || '未知', '#77767b'];
        const hasRate = this._state === 'active' && (this._rxRate + this._txRate) >= 1024;
        const panelText = hasRate
            ? `↓${humanRate(this._rxRate, true)} ↑${humanRate(this._txRate, true)}`
            : stateText;

        this._label.clutter_text.set_markup(
            `<span foreground="${color}">●</span> ${panelText}`
        );
        this._statusItem.label.text = `狀態：${stateText}`;
        this._addrItem.label.text = `位址：${this._address}:${this._port}`;
        this._rateItem.label.text = this._iface
            ? `速率：↓${humanRate(this._rxRate)} ↑${humanRate(this._txRate)}（${this._iface}）`
            : '速率：—';
        this._pkgItem.label.text = `安裝包：${packageStatus()}`;
    }

    destroy() {
        this._destroyed = true;
        if (this._timer) {
            GLib.source_remove(this._timer);
            this._timer = 0;
        }
        super.destroy();
    }
}

export default class AiCliIndicatorExtension extends Extension {
    enable() {
        this._indicator = new Indicator();
        Main.panel.addToStatusArea('ai-cli-indicator', this._indicator, 0, 'right');
    }

    disable() {
        if (this._indicator) {
            this._indicator.destroy();
            this._indicator = null;
        }
    }
}
