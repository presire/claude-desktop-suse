#!/usr/bin/env bats
#
# @file frame-fix.bats
# @brief Linux向けのframe-fix-wrapper.jsのテスト
#
# wrapperはfake electronをNodeのModule._loadへ差し込んで検証する
#
SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ

#
# @brief テスト用の一時ディレクトリと環境を用意する
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global WRAPPER 検証対象のframe-fix-wrapper.js (本関数で設定する)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	export HOME="$TEST_TMP/home"
	export XDG_CONFIG_HOME="$TEST_TMP/xdg-config"
	export XDG_CACHE_HOME="$TEST_TMP/xdg-cache"
	export XDG_DATA_HOME="$TEST_TMP/xdg-data"
	export XDG_STATE_HOME="$TEST_TMP/xdg-state"
	export XDG_RUNTIME_DIR="$TEST_TMP/xdg-runtime"
	mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" \
		"$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR"
	WRAPPER="$SCRIPT_DIR/../scripts/frame-fix-wrapper.js"
}

#
# @brief テスト専用ディレクトリを削除する
# @global TEST_TMP 削除する一時ディレクトリ (参照のみ)
#
teardown() {
	if [[ -n ${TEST_TMP:-} && -d $TEST_TMP ]]; then
		rm -rf "$TEST_TMP"
	fi
}

@test "frame-fix-wrapper: shims Win32 hookWindowMessage APIs on Linux for BrowserWindow and BaseWindow" {
	run node -e '
const Module = require("module");
const EventEmitter = require("events");
const wrapperPath = process.argv[1];

const fakeApp = new EventEmitter();
fakeApp.isReady = () => false;
fakeApp.on = fakeApp.on.bind(fakeApp);
fakeApp.once = fakeApp.once.bind(fakeApp);
fakeApp.getPath = () => "/tmp";
fakeApp.getName = () => "Claude";
fakeApp.getAppPath = () => "/tmp";
fakeApp.getVersion = () => "7.37095.0";
fakeApp.getLoginItemSettings = () => ({ openAtLogin: false });
fakeApp.setLoginItemSettings = () => {};
fakeApp.whenReady = () => Promise.resolve();
fakeApp.dock = null;

class FakeBrowserWindow extends EventEmitter {
  constructor(opts) {
    super();
    this.opts = opts;
    this.webContents = new EventEmitter();
    this.webContents.insertCSS = () => Promise.resolve("");
    this.webContents.setWindowOpenHandler = () => {};
    this.webContents.isDestroyed = () => false;
    this.webContents.focus = () => {};
    this.webContents.executeJavaScript = () => Promise.resolve();
    this.setMenuBarVisibility = () => {};
    this.setIcon = () => {};
    this.isDestroyed = () => false;
    // Simulate Electron emitting browser-window-created inside _init (during super())
    fakeApp.emit("browser-window-created", {}, this);
  }
  static getAllWindows() { return []; }
}

const fakeElectron = {
  app: fakeApp,
  BrowserWindow: FakeBrowserWindow,
  Menu: {
    setApplicationMenu() {},
    getApplicationMenu() { return null; },
    buildFromTemplate(t) { return t; }
  },
  nativeImage: { createFromPath() { return { isEmpty: () => true }; } },
  powerSaveBlocker: { start() { return 1; }, stop() {}, isStarted() { return false; } },
  autoUpdater: new EventEmitter(),
  screen: { getPrimaryDisplay() { return { workAreaSize: { width: 1280, height: 800 } }; } },
};

const origLoad = Module._load;
Module._load = function(id, parent, isMain) {
  if (id === "electron") return fakeElectron;
  return origLoad.apply(this, arguments);
};

require(wrapperPath);
const electron = require("electron");

let hookCalledInInit = false;
electron.app.on("browser-window-created", (_evt, win) => {
  win.hookWindowMessage(0x001a, () => {});
  if (win.isWindowMessageHooked(0x001a) !== false) {
    throw new Error("expected isWindowMessageHooked to return false");
  }
  win.unhookWindowMessage(0x001a);
  win.unhookAllWindowMessages();
  hookCalledInInit = true;
});

const w = new electron.BrowserWindow({ width: 800, height: 600 });
if (!hookCalledInInit) throw new Error("browser-window-created did not run");
if (typeof w.hookWindowMessage !== "function") throw new Error("missing hookWindowMessage");
console.log("OK");
' "$WRAPPER"
	[[ $status -eq 0 && "$output" == *"OK"* ]] || {
		echo 'case: BrowserWindow'
		echo "$output"
		return 1
	}

	run node -e '
const Module = require("module");
const EventEmitter = require("events");
const wrapperPath = process.argv[1];

const fakeApp = new EventEmitter();
fakeApp.isReady = () => false;
fakeApp.on = fakeApp.on.bind(fakeApp);
fakeApp.once = fakeApp.once.bind(fakeApp);
fakeApp.getPath = () => "/tmp";
fakeApp.getName = () => "Claude";
fakeApp.getAppPath = () => "/tmp";
fakeApp.getVersion = () => "7.37095.0";
fakeApp.getLoginItemSettings = () => ({ openAtLogin: false });
fakeApp.setLoginItemSettings = () => {};
fakeApp.whenReady = () => Promise.resolve();
fakeApp.dock = null;

// Owner reassignment in 7.37095.0 hooks the message during construction.
class FakeBaseWindow extends EventEmitter {
  constructor(opts) {
    super();
    this.opts = opts;
    this.hookWindowMessage(0x001a, () => {});
  }
}

const fakeElectron = {
  app: fakeApp,
  BrowserWindow: class FakeBrowserWindow extends EventEmitter {},
  BaseWindow: FakeBaseWindow,
  Menu: {
    setApplicationMenu() {},
    getApplicationMenu() { return null; },
    buildFromTemplate(t) { return t; }
  },
  nativeImage: { createFromPath() { return { isEmpty: () => true }; } },
  powerSaveBlocker: { start() { return 1; }, stop() {}, isStarted() { return false; } },
  autoUpdater: new EventEmitter(),
  screen: { getPrimaryDisplay() { return { workAreaSize: { width: 1280, height: 800 } }; } },
};

const origLoad = Module._load;
Module._load = function(id, parent, isMain) {
  if (id === "electron") return fakeElectron;
  return origLoad.apply(this, arguments);
};

require(wrapperPath);
const electron = require("electron");

const win = new electron.BaseWindow({ width: 640, height: 480 });
win.hookWindowMessage(0x0010, () => {});
if (win.isWindowMessageHooked(0x0010) !== false) {
  throw new Error("expected isWindowMessageHooked to return false");
}
win.unhookWindowMessage(0x0010);
win.unhookAllWindowMessages();
if (typeof electron.BaseWindow.prototype.hookWindowMessage !== "function") {
  throw new Error("missing BaseWindow hookWindowMessage");
}
console.log("OK");
' "$WRAPPER"
	[[ $status -eq 0 && "$output" == *"OK"* ]] || {
		echo 'case: BaseWindow'
		echo "$output"
		return 1
	}
}

# fake electronを差し込んでwrapperを読み込む処理
WRAPPER_PREAMBLE='
const Module = require("module");
const EventEmitter = require("events");

const fakeApp = new EventEmitter();
fakeApp.name = "Claude";
fakeApp.quits = 0;
fakeApp.quit = () => { fakeApp.quits++; };
fakeApp.getLoginItemSettings = () => ({ openAtLogin: false });
fakeApp.setLoginItemSettings = () => {};
fakeApp.whenReady = () => Promise.resolve();

class FakeBrowserWindow extends EventEmitter {
  constructor() {
    super();
    this.webContents = new EventEmitter();
    this.menuBar = true;
    // 上流はbrowser-window-createdで生成中のウィンドウのメニューバーを隠す
    this.setMenuBarVisibility(false);
  }
  setMenuBarVisibility(visible) { this.menuBar = visible; }
  isDestroyed() { return false; }
  hide() {}
}

const fakeElectron = {
  app: fakeApp,
  BrowserWindow: FakeBrowserWindow,
  Menu: { setApplicationMenu() {} },
  nativeImage: { createFromPath() { return { isEmpty: () => true }; } },
};

const origLoad = Module._load;
Module._load = function(id) {
  if (id === "electron") return fakeElectron;
  return origLoad.apply(this, arguments);
};

require(process.argv[1]);
const electron = require("electron");
'

@test "frame-fix-wrapper: child windows close normally, only the main window hides to the tray" {
	local mode expected
	for mode in auto:false visible:true; do
		expected="${mode#*:}"
		CLAUDE_MENU_BAR="${mode%:*}" CLAUDE_QUIT_ON_CLOSE='' \
			run node -e "${WRAPPER_PREAMBLE}"'
const main = new electron.BrowserWindow({ titleBarStyle: "hidden", minWidth: 600 });
const about = new electron.BrowserWindow({ titleBarStyle: "hiddenInset", parent: main, modal: true });
const closes = [main, about].map((win) => {
  let prevented = false;
  win.emit("close", { preventDefault() { prevented = true; } });
  return prevented;
});
// 上流がメニュー更新のたびに行う非表示
main.setMenuBarVisibility(false);
console.log("RESULT", closes.join(), main.menuBar, about.menuBar);
' "$WRAPPER"
		[[ $status -eq 0 && $output == *"RESULT true,false $expected false"* ]] || {
			echo "case: $mode: $output"
			return 1
		}
	done
}

@test "frame-fix-wrapper: autostart entry keeps --startup and takes StartupWMClass from desktopName" {
	mkdir -p "$TEST_TMP/app"
	cp "$WRAPPER" "$TEST_TMP/app/frame-fix-wrapper.js"
	printf '%s\n' '{"desktopName":"io.github.presire.claude-desktop-suse.desktop"}' \
		> "$TEST_TMP/app/package.json"
	APPIMAGE='/opt/My Apps/Claude.AppImage' run node -e "${WRAPPER_PREAMBLE}"'
electron.app.setLoginItemSettings({ openAtLogin: true, args: ["--startup"] });
' "$TEST_TMP/app/frame-fix-wrapper.js"
	[[ $status -eq 0 ]] || { echo "$output"; return 1; }

	local entry="$XDG_CONFIG_HOME/autostart/claude-desktop.desktop"
	grep -qxF 'Exec="/opt/My Apps/Claude.AppImage" --startup' "$entry" \
		|| { cat "$entry"; return 1; }
	grep -qxF 'StartupWMClass=io.github.presire.claude-desktop-suse' "$entry" \
		|| { cat "$entry"; return 1; }
}
