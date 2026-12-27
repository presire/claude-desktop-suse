/**
 * @file frame-fix-wrapper.js
 * @brief メインアプリの読み込み前にrequire('electron')を差し替え、Linux向けのフレーム修正等を注入する
 */
const Module = require('module');
const path = require('path');
const fs = require('fs');
const originalRequire = Module.prototype.require;

console.log('[Frame Fix] Wrapper loaded');

// BrowserWindowのタイトルバー、タスクバー、[Alt]+[Tab]で使用するアプリアイコンを解決する
// scripts/staging/icons.shがclaude.exeからアイコンを抽出し、app.asarと同じディレクトリの
// <electron resources dir>/claude-desktop.pngへコピーする
// アイコンがない場合、Claudeのバンドルは_NET_WM_ICONを設定しないため、
// X11のWMはタイトルバーにElectron既定の原子マークを描画する
let APP_ICON_PATH = null;
const appIconCandidate = path.join(path.dirname(__dirname), 'claude-desktop.png');
if (fs.existsSync(appIconCandidate)) {
  APP_ICON_PATH = appIconCandidate;
  console.log('[Frame Fix] App icon found:', APP_ICON_PATH);
} else {
  console.warn('[Frame Fix] App icon not found at', appIconCandidate);
}

// メニューバーの表示モードは環境変数CLAUDE_MENU_BARで指定する
//   'auto': 既定で非表示、[Alt]で表示を切り替える (現在の既定値)
//   'visible': 常に表示し、[Alt]で切り替えない (レイアウトが安定する)
//   'hidden': 常に非表示にし、[Alt]で切り替えない
// 真偽値形式の別名も受け付ける
// 1/true/yes/onはvisible、0/false/no/offはhidden
const VALID_MENU_BAR_MODES = ['auto', 'visible', 'hidden'];
const MENU_BAR_ALIASES = {
  '1': 'visible', 'true': 'visible', 'yes': 'visible', 'on': 'visible',
  '0': 'hidden', 'false': 'hidden', 'no': 'hidden', 'off': 'hidden',
};
const rawMenuBarMode = (process.env.CLAUDE_MENU_BAR || 'auto').toLowerCase();
const resolvedMode = MENU_BAR_ALIASES[rawMenuBarMode] || rawMenuBarMode;
const MENU_BAR_MODE = VALID_MENU_BAR_MODES.includes(resolvedMode) ? resolvedMode : 'auto';
if (resolvedMode !== rawMenuBarMode) {
  console.log(`[Frame Fix] CLAUDE_MENU_BAR '${process.env.CLAUDE_MENU_BAR}' resolved to '${resolvedMode}'`);
} else if (resolvedMode !== MENU_BAR_MODE) {
  console.warn(`[Frame Fix] Unknown CLAUDE_MENU_BAR value '${process.env.CLAUDE_MENU_BAR}', falling back to 'auto'. Valid: ${VALID_MENU_BAR_MODES.join(', ')}, or 0/1/true/false/yes/no/on/off`);
}
console.log(`[Frame Fix] Menu bar mode: ${MENU_BAR_MODE}`);

// タイトルバーのモードは環境変数CLAUDE_TITLEBAR_STYLEで指定する
//   'hybrid' (既定): OSのネイティブフレーム (frame:true) とwco-shimを併用する
//                    上下に重ねるレイアウトで、上のOSタイトルバーが最小化、最大化、閉じるを描画する
//                    claude.aiのアプリ内トップバーは、shimのUAとmatchMediaの上書きでその下に描画される
//                    トップバーのボタンはクリックできる
//                    Linuxでの推奨設定
//   'native': システム装飾のウィンドウ (frame:true) で、shimを使用しない
//             最小化、最大化、閉じるはDEが描画する
//             claude.aiのアプリ内トップバーは、claude.ai側のUA判定で非表示になる
//             アプリ内トップバーがDEと競合する場合に使用する
//   'hidden': Window Controls Overlayを設定したフレームなしウィンドウ (上流のWindows、macOS向けと同じ)
//             Linux X11では壊れており、トップバーのボタンをクリックできない
//             原因は、Chromiumがフレームなしウィンドウに暗黙のドラッグ領域をWMレベルで作成し、
//             マウスイベントを横取りすること
//             Waylandとの比較と今後の調査のために残している
//             詳細はdocs/learnings/linux-topbar-shim.mdを参照
// メインウィンドウのみに適用する
// ポップアップ (Quick Entry、About) は、この設定に関係なく常にフレームなしになる
const VALID_TITLEBAR_STYLES = ['hybrid', 'native', 'hidden'];
const rawTitlebarStyle = (process.env.CLAUDE_TITLEBAR_STYLE || 'hybrid').toLowerCase();
const TITLEBAR_STYLE = VALID_TITLEBAR_STYLES.includes(rawTitlebarStyle)
  ? rawTitlebarStyle
  : 'hybrid';
if (rawTitlebarStyle !== TITLEBAR_STYLE) {
  console.warn(`[Frame Fix] Unknown CLAUDE_TITLEBAR_STYLE value '${process.env.CLAUDE_TITLEBAR_STYLE}', falling back to 'hybrid'. Valid: ${VALID_TITLEBAR_STYLES.join(', ')}`);
}
console.log(`[Frame Fix] Titlebar style: ${TITLEBAR_STYLE}`);

// メインウィンドウを閉じてもアプリを終了せず、トレイに格納する
// 閉じるボタンを誤ってクリックしても、アプリ内スケジューラ、MCPサーバ、トレイアイコンは残る
// 明示的な終了操作は、app.quit()を経由してbefore-quitを発行する
// 対象は[Ctrl]+[Q] (下のフォーカス中webContentsのリスナー)、トレイメニューのQuit、File > Quit、[Cmd]+[Q]、SIGTERM
// before-quitでフラグが立つため、closeハンドラはウィンドウを実際に閉じさせる
// CLAUDE_QUIT_ON_CLOSE=1を設定すると、最後のウィンドウを閉じた時に終了するElectron既定の動作に戻る
const CLOSE_TO_TRAY = process.platform === 'linux'
  && process.env.CLAUDE_QUIT_ON_CLOSE !== '1';
console.log(`[Frame Fix] Close-to-tray: ${CLOSE_TO_TRAY ? 'on' : 'off'}`);

// powerSaveBlockerの動作は環境変数CLAUDE_KEEP_AWAKEで指定する
//   未設定、'1': 診断ログを出力してそのまま通す
//   '0': powerSaveBlocker.start()の呼び出しをすべて抑止する
// 上流のkeepAwakeEnabledは、Linuxではライフサイクル管理がない (darwin専用の起床スケジューラは動作しない)
// そのため、初期化時に抑止が始まると解除されず、サスペンドとスクリーンセーバが妨げられる
// #605を参照
const KEEP_AWAKE = process.env.CLAUDE_KEEP_AWAKE !== '0';
console.log(`[Frame Fix] Keep awake: ${KEEP_AWAKE ? 'on (default)' : 'suppressed (CLAUDE_KEEP_AWAKE=0)'}`);

/**
 * @brief ウィンドウがフレームなし (ポップアップ、Quick Entry、About) を意図しているか判定する
 * @param options BrowserWindowの生成オプション
 * @returns フレームなしのポップアップとして扱う場合はtrue
 * @note ウィンドウの種類はbuild-reference/app-extracted/.vite/build/index.jsを参照
 *   Quick Entry:    titleBarStyle:"hidden",      frame:false (最初に判定される)
 *   About:          titleBarStyle:"hiddenInset", parent指定あり (子モーダルのためフレームを維持)
 *   Main:           titleBarStyle:"hidden",      minWidth:600
 *   Hardware Buddy: titleBarStyle:"hiddenInset", parent指定あり (子モーダルのためフレームを維持)
 * minWidthはMainを除外し、parentキーは子ウィンドウを除外する
 */
function isPopupWindow(options) {
  if (!options) return false;
  if (options.frame === false) return true;
  if ('parent' in options) return false;
  if ((options.titleBarStyle === '' || options.titleBarStyle === 'hiddenInset') && !options.minWidth) return true;
  return false;
}

// Linux向けのスクロールバー装飾を注入するCSS
// prefers-color-schemeでライトとダークの両テーマに対応する
const LINUX_CSS = `
  /* Scrollbar styling - thin, unobtrusive, adapts to theme */
  ::-webkit-scrollbar { width: 8px; height: 8px; }
  ::-webkit-scrollbar-track { background: transparent; }
  ::-webkit-scrollbar-thumb {
    background: rgba(128, 128, 128, 0.3);
    border-radius: 4px;
    transition: background 0.15s ease;
  }
  ::-webkit-scrollbar-thumb:hover {
    background: rgba(128, 128, 128, 0.55);
  }
  @media (prefers-color-scheme: dark) {
    ::-webkit-scrollbar-thumb {
      background: rgba(200, 200, 200, 0.2);
    }
    ::-webkit-scrollbar-thumb:hover {
      background: rgba(200, 200, 200, 0.4);
    }
  }
`;

// autoUpdaterの何もしない代替
// どのプロパティを参照しても連結可能な関数を返すため、
// .on(...).once(...).setFeedURL(...).checkForUpdates()は無害になる
// getFeedURLは''を返し、URLを調べるコードにundefinedではなく型の合う空文字列を渡す
// then、catch、finally、Symbol.toPrimitive、Symbol.iteratorはundefinedを返す
// これによりProxyはthenableと誤認されず、プリミティブへの変換も要求されない
// thenableと誤認されるとchainNoopがthen(resolve, reject)として呼ばれ、解決されないままawaitが無言で停止する
// 書き込みはtargetに反映されるが、getトラップに隠される
// 一度のみ定義し、すべてのrequire('electron')呼び出しで再利用する
// Linux専用で、macOSとWindowsでは本来のautoUpdaterが見える
// #567を参照
const autoUpdaterNoop = new Proxy({}, {
  get(_target, prop) {
    if (prop === 'getFeedURL') return () => '';
    if (prop === 'then' || prop === 'catch' || prop === 'finally'
      || prop === Symbol.toPrimitive || prop === Symbol.iterator) {
      return undefined;
    }
    return function chainNoop() { return autoUpdaterNoop; };
  },
});

// パッチ済みBrowserWindowクラスとMenuの差し替えは、最初のrequire('electron')で一度のみ作成し、
// 以降のアクセスではProxy経由で再利用する
let PatchedBrowserWindow = null;
let patchedSetApplicationMenu = null;
let electronModule = null;

/**
 * @brief requireを差し替え、'electron'の場合はパッチ適用済みのProxyを返す
 * @param id requireするモジュール名
 * @returns モジュールの内容 ('electron'の場合はProxy)
 */
Module.prototype.require = function(id) {
  const result = originalRequire.apply(this, arguments);

  if (id === 'electron') {
    // 本来のelectronモジュールから一度のみパッチを作成する
    if (!PatchedBrowserWindow) {
      electronModule = result;
      const OriginalBrowserWindow = result.BrowserWindow;
      const OriginalMenu = result.Menu;

      // 7.37095.0では、Windows専用のWin32メッセージフックAPIが無条件に呼ばれる
      // 呼び出し元は、BrowserWindow._init中 (サブクラスのコンストラクタ本体の実行前) の
      // appの'browser-window-created'リスナーと、
      // WebContentsViewの所有者を付け替える際のnew BaseWindow()への直接呼び出し
      // どちらの経路でもTypeError: e.hookWindowMessage is not a functionが発生しないように、
      // 両方のprototypeにLinux用の安全な何もしない関数を用意する
      if (process.platform === 'linux') {
        const messageHookProtos = [
          OriginalBrowserWindow && OriginalBrowserWindow.prototype,
          result.BaseWindow && result.BaseWindow.prototype,
        ];
        for (const proto of messageHookProtos) {
          if (!proto) continue;
          if (typeof proto.hookWindowMessage !== 'function') {
            proto.hookWindowMessage = function hookWindowMessage() {};
          }
          if (typeof proto.isWindowMessageHooked !== 'function') {
            proto.isWindowMessageHooked = function isWindowMessageHooked() {
              return false;
            };
          }
          if (typeof proto.unhookWindowMessage !== 'function') {
            proto.unhookWindowMessage = function unhookWindowMessage() {};
          }
          if (typeof proto.unhookAllWindowMessages !== 'function') {
            proto.unhookAllWindowMessages = function unhookAllWindowMessages() {};
          }
        }
      }

      /**
       * @brief Linux向けのフレーム、アイコン、メニューバー等の修正を加えたBrowserWindow
       */
      PatchedBrowserWindow = class BrowserWindowWithFrame extends OriginalBrowserWindow {
        /**
         * @brief メニューバーの表示を切り替える
         * @param visible 表示する場合はtrue
         * @note 上流はウィンドウの生成時とメニュー更新のたびにメニューバーを隠すため、
         *   'visible'モードのメインウィンドウでは非表示の要求を受け付けない
         */
        setMenuBarVisibility(visible) {
          super.setMenuBarVisibility(visible || this._keepMenuBar === true);
        }

        /**
         * @brief Linuxではオプションを調整してから生成し、ウィンドウにイベントハンドラを登録する
         * @param options BrowserWindowの生成オプション
         */
        constructor(options) {
          console.log('[Frame Fix] BrowserWindow constructor called');
          let popup = false;
          let childWindow = false;
          if (process.platform === 'linux') {
            options = options || {};
            const originalFrame = options.frame;
            popup = isPopupWindow(options);
            childWindow = Boolean(options.parent);

            // ウィンドウアイコンにclaude-desktop.pngを指定し、X11のWM (KWin等) が
            // タイトルバー、[Alt]+[Tab]、タスクバーにElectron既定の原子マークではなくClaudeのロゴを描画する
            // バンドルはBrowserWindow.iconを設定しないため、指定しないと
            // _NET_WM_ICONはElectronのフォールバックのままになる
            if (APP_ICON_PATH && !options.icon) {
              options.icon = APP_ICON_PATH;
            }

            if (popup) {
              // ポップアップとQuick Entryのウィンドウは、使い勝手のためフレームなしを維持する
              options.frame = false;
              // Linuxでは適用されないmacOS固有のタイトルバーオプションを削除する
              delete options.titleBarStyle;
              delete options.titleBarOverlay;
              console.log('[Frame Fix] Popup detected, keeping frameless');
            } else if (TITLEBAR_STYLE === 'native') {
              // メインウィンドウのnativeモード: システムフレームを強制する
              options.frame = true;
              options.autoHideMenuBar = false;
              delete options.titleBarStyle;
              delete options.titleBarOverlay;
              console.log(`[Frame Fix] Modified frame from ${originalFrame} to true`);
            } else if (TITLEBAR_STYLE === 'hybrid') {
              // メインウィンドウのhybridモード: OSのネイティブフレームと、
              // wco-shim経由のclaude.aiアプリ内トップバーを併用する
              //
              // この構成にする理由
              // Linux X11のフレームなしウィンドウでは、Chromiumレベルの暗黙のドラッグ領域が
              // ウィンドウ上端にでき、WMレベルでマウスイベントを横取りする
              // titleBarOverlayとtitleBarStyleは原因ではないと確認済み
              // (どちらを無効にしてもトップバーのボタンはクリックできなかった)
              // このドラッグ領域は、frame:falseのウィンドウに対するLinux X11の既定動作と思われる
              // frame:trueではOSがネイティブタイトルバーでドラッグを処理し、
              // Chromiumはドラッグ領域マップを送らないため、アプリ内トップバーのボタンをクリックできる
              //
              // Windowsとの見た目の違いとして、OSタイトルバーを上、アプリ内トップバーを下に重ねる
              // 必要なボタン (ハンバーガー、サイドバー、検索、ナビゲーション、Coworkゴースト) は、
              // shimのUAとmatchMediaの上書きにより、すべてアプリ内トップバーに表示される
              // shimのclassNameの差し替えは、フレームありウィンドウのコンテンツ領域内で
              // .draggableのCSSルールが適用され続ける場合に備えた予防策として残す
              options.frame = true;
              options.autoHideMenuBar = false;
              delete options.titleBarStyle;
              delete options.titleBarOverlay;
              console.log('[Frame Fix] Hybrid mode: native frame + in-app topbar shim');
            } else {
              // メインウィンドウのhiddenモード: フレームなしにWindow Controls Overlayを設定する
              // (上流のWindows、macOS向けと同じ)
              // Linux X11では壊れており、トップバーのボタンをクリックできない
              // Chromiumがframe:falseのウィンドウに暗黙のドラッグ領域を作成し、
              // WMレベルでマウスイベントを横取りするため
              // docs/learnings/linux-topbar-shim.mdの調査で、titleBarOverlayの高さと
              // titleBarStyle:'hidden'は原因ではないと確認した
              // 現在の既定は'hybrid'で、この分岐はWaylandとの比較と今後の調査のために残している
              options.frame = false;
              options.titleBarStyle = 'hidden';
              options.titleBarOverlay = {
                color: '#1a1a1a',
                symbolColor: '#ffffff',
                height: 40,
              };
              console.log('[Frame Fix] Hidden mode (frame=false, '
                + 'titleBarStyle=hidden, titleBarOverlay=object) — '
                + 'topbar clicks broken on X11');
            }
          }
          super(options);

          if (process.platform === 'linux') {
            // NativeImageを指定してsetIcon()を明示的に呼び、X11に_NET_WM_ICONを設定させる
            // Linuxでは、options.iconに文字列パスを渡すのみでは不十分
            // BrowserWindowのiconオプションはタスクバーのヒントに適用されるが、
            // 少なくともKDE PlasmaのX11では、タイトルバーと[Alt]+[Tab]は_NET_WM_ICONを読み取る
            // _NET_WM_ICONが確実に設定されるのは、NativeImageを指定したsetIcon()のみ
            if (APP_ICON_PATH) {
              try {
                const img = electronModule.nativeImage.createFromPath(APP_ICON_PATH);
                if (img && !img.isEmpty()) {
                  this.setIcon(img);
                }
              } catch (e) {
                console.warn('[Frame Fix] setIcon failed:', e.message);
              }
            }

            // ウィンドウ生成後にメニューバーを非表示にする
            // 'visible'モードでは、メインウィンドウのメニューバーを表示する
            if (MENU_BAR_MODE !== 'visible') {
              this.setMenuBarVisibility(false);
            } else if (!popup && !childWindow) {
              this._keepMenuBar = true;
              this.setMenuBarVisibility(true);
            }

            // ウィンドウの直近の'show'イベントの時刻を記録する
            // 下のwebContents.focus()のガードがこの時刻を読み取り、
            // show直後の正規の有効化 (_NET_ACTIVE_WINDOWを送り、WMのフォーカスを与えるために通す必要がある) と、
            // sloppy-focusによる再要求 (スキップしたい) を区別する
            // Cinnamon、KDE、Waylandでは、hide()後にElectronのisFocused()が古いtrueを返すため、この記録が必要
            // 復元直後のウィンドウは、WMが有効化していなくてもfocused=trueを返し、
            // focus()の呼び出しをスキップすると、クリックするまで表示されても操作できないままになる
            // #416のレビューコメントを参照
            this._lastShownAt = 0;
            this.on('show', () => { this._lastShownAt = Date.now(); });
            this.on('restore', () => { this._lastShownAt = Date.now(); });

            // Linux向けのスクロールバー装飾CSSを注入する
            this.webContents.on('did-finish-load', () => {
              this.webContents.insertCSS(LINUX_CSS).catch(() => {});
            });

            // 'hidden'モードでは、showイベントのたびに再び非表示にして[Alt]の切り替えを抑止する
            if (MENU_BAR_MODE === 'hidden') {
              this.on('show', () => {
                this.setMenuBarVisibility(false);
              });
            }

            // 子ウィンドウ (About等) を閉じる操作はそのまま通し、
            // 以下の処理はメインウィンドウのみに適用する
            if (!popup && !childWindow) {
              // Close-to-tray: メインウィンドウのcloseを横取りし、代わりに非表示にする
              // ユーザが明示的な終了操作をすると、下のapp.on('before-quit')がフラグを立てるため、
              // 本当の終了ではウィンドウが実際に閉じる
              // ポップアップ (Quick Entry、About) は上流のコードがhide()で閉じており、
              // closeイベントを受け取らないため影響を受けない
              // Fixes: #448
              if (CLOSE_TO_TRAY) {
                this.on('close', (e) => {
                  if (!result.app._quittingIntentionally && !this.isDestroyed()) {
                    e.preventDefault();
                    this.hide();
                  }
                });
              } else {
                // CLAUDE_QUIT_ON_CLOSE=1の場合
                // バンドルのメインプロセスコード (.vite/build/index.js) は、独自のメインウィンドウ用closeリスナーを登録する
                // そのリスナーはWindows以外のすべてのプラットフォームでpreventDefault()とhide()を固定で実行し、
                // 無効にする設定も環境変数もない
                // 上のオプトアウトは本ファイルの非表示ハンドラを外すのみで、バンドル側のリスナーは動作し続ける
                // そのため、この分岐がないとウィンドウを閉じてもアプリはトレイに残る
                // (アプリ内スケジューラ、単一インスタンスロックが残り、
                // インプレース更新後はinodeが削除されたelectronが動作し続ける)
                //
                // 対処として、先に実行されるcloseリスナーを登録してapp.quit()を呼ぶ
                // app.quit()は'before-quit'を同期的に発行し、バンドル側の「終了処理中」フラグが立つ
                // 続いて実行されるバンドル側のcloseリスナーはフラグを確認し、
                // 自身のif (lC()) return;ガードで打ち切るためpreventDefaultを呼ばない
                // その結果、ウィンドウは終了処理の中で通常どおり閉じる
                // 上流のリスナーを削除、改変せず、上流自身の安全な終了の仕組みを利用する
                // 終了処理中の打ち切りが維持される限り、リファクタリングされても動作する
                // ([Ctrl]+[Q]、トレイのQuit、SIGTERMのため、この打ち切りは上流にも必要)
                // Fixes: #623
                this.on('close', () => { result.app.quit(); });
              }

              // [Alt]のkeyupでメニューバーを切り替えるための状態 (autoモード)
              // ウィンドウ単位で保持し、複数のwebContents (メインウィンドウとBrowserView) に
              // またがるキーの組み合わせが、1つの状態機械を共有する
              // [Alt]+[Tab]後に古い状態が残らないように、blurでリセットする
              if (MENU_BAR_MODE === 'auto') {
                this._altMenuTracker = { pressed: false, chorded: false };
                this.on('blur', () => {
                  this._altMenuTracker.pressed = false;
                  this._altMenuTracker.chorded = false;
                });
              }

              /**
               * @brief 子ビューの境界をコンテンツサイズに直接合わせる
               * @returns 境界を修正した場合はtrue
               * @note Chromiumの古いLayoutManagerBaseキャッシュを回避する
               *   このキャッシュは_NET_WM_STATEアトムの変化でのみ無効化されるが、
               *   KWinの角スナップやクイックタイルはアトムを設定しない
               *   getContentBounds()のモンキーパッチはドラッグでのリサイズ中に約60Hzのちらつきを起こすため、
               *   離散的な状態変化にのみ対応する
               *   Fixes: #239
               */
              const fixChildBounds = () => {
                if (this.isDestroyed()) return false;
                const children = this.contentView?.children;
                if (!children?.length) return false;
                const [cw, ch] = this.getContentSize();
                if (cw <= 0 || ch <= 0) return false;
                const cur = children[0].getBounds();
                if (cur.width !== cw || cur.height !== ch) {
                  children[0].setBounds({ x: 0, y: 0, width: cw, height: ch });
                  return true;
                }
                return false;
              };

              /**
               * @brief 状態変化後に子ビューの境界を複数回修正する
               * @note 状態変化後のジオメトリは段階的に確定する
               *   0/16/150msの3回で、直後、次のフレーム、コンポジタのアニメーション完了後に対応する
               */
              const fixAfterStateChange = () => {
                fixChildBounds();
                setTimeout(fixChildBounds, 16);
                setTimeout(fixChildBounds, 150);
              };

              // jiggle中に、resizeやmovedからfixAfterStateChangeが連鎖するのを抑止する
              // 抑止しないとsetSizeのたびにresizeハンドラが動作し、6個以上の不要なタイマーコールバックができる
              let jiggling = false;

              // ユーザのドラッグによるリサイズを追跡する
              // will-resizeはユーザ操作のドラッグのみで発行され、setSize()やWM起点のリサイズでは発行されない
              // will-resizeが発行されない可能性があるWaylandコンポジタでは、ガードはfalseのままになる
              // jiggleは組になったイベントからのみ起動するため、falseのままでも安全
              let userResizing = false;
              let userResizeTimer = null;
              this.on('will-resize', () => {
                userResizing = true;
                if (userResizeTimer) clearTimeout(userResizeTimer);
                userResizeTimer = setTimeout(() => { userResizing = false; }, 300);
              });

              let jiggleTimer = null;
              /**
               * @brief 子ビューの境界に不一致がなければ、ウィンドウ幅を1px変えて戻す (デバウンス付き)
               * @note タイルサイズが変わらないワークスペース切り替え (境界は一致するが、コンポジタのキャッシュが古い) 向け
               *   組になったイベントのハンドラのみから呼び、resizeやmaximizeからは呼ばない
               *   ready-to-showと同じ手法に、デバウンスとガードを加えている
               *   不変条件: ワークスペースを素早く切り替えた時にjiggleが重ならないように、
               *   デバウンス (100ms) はjiggleの所要時間 (50ms) より長くする
               *   デバウンスをjiggleのタイムアウト未満にしない
               */
              const jiggleIfStale = () => {
                if (jiggleTimer) clearTimeout(jiggleTimer);
                jiggleTimer = setTimeout(() => {
                  jiggleTimer = null;
                  if (this.isDestroyed() || userResizing) return;
                  if (!fixChildBounds()) {
                    jiggling = true;
                    const [w, h] = this.getSize();
                    this.setSize(w + 1, h);
                    setTimeout(() => {
                      if (!this.isDestroyed()) {
                        this.setSize(w, h);
                        fixChildBounds();
                      }
                      jiggling = false;
                    }, 50);
                  }
                }, 100);
              };

              for (const evt of ['maximize', 'unmaximize',
                'enter-full-screen', 'leave-full-screen']) {
                this.on(evt, fixAfterStateChange);
              }

              // KWinの角スナップやクイックタイルは、'maximize'や'unmaximize'ではなく'moved'を発行する
              // サイズ変化を確認し、通常のウィンドウドラッグ (位置のみの変化) は無視する
              let lastSize = [0, 0];
              this.on('moved', () => {
                if (this.isDestroyed() || jiggling) return;
                const [w, h] = this.getSize();
                if (w !== lastSize[0] || h !== lastSize[1]) {
                  lastSize = [w, h];
                  fixAfterStateChange();
                }
              });

              // タイル型WM (Hyprland、i3、sway) は、ワークスペース切り替え時に
              // getContentBounds()のキャッシュが古いまま'resize'を発行する
              // fixChildBounds()のサイズ変化ガードにより、ドラッグでのリサイズ中の不要な処理を防ぐ
              // Fixes: #323
              this.on('resize', () => {
                if (!jiggling) fixAfterStateChange();
              });

              // ready-to-showはウィンドウの生存期間中に一度のみ発行される
              this.once('ready-to-show', () => {
                if (MENU_BAR_MODE !== 'visible') {
                  this.setMenuBarVisibility(false);
                }
                // 初期レイアウトのための一度のみのjiggle
                // Fixes: #84
                const [w, h] = this.getSize();
                this.setSize(w + 1, h + 1);
                setTimeout(() => {
                  if (this.isDestroyed()) return;
                  this.setSize(w, h);
                  fixAfterStateChange();
                }, 50);
              });

              /**
               * @brief armEvtの後にfireEvtが発行された場合にjiggleIfStaleを呼ぶ
               * @param armEvt 待機を開始するイベント名
               * @param fireEvt 実行のきっかけになるイベント名
               * @note タイル型WMは、blurとfocus (Hyprland) またはhideとshowの組でワークスペース切り替えを通知する
               *   jiggleは、fixChildBounds()が不一致を検出しない場合のみ実行される
               *   (同じサイズのワークスペース切り替えでコンポジタのキャッシュが古い場合)
               *   Fixes: #323
               */
              const armPair = (armEvt, fireEvt) => {
                let armed = false;
                this.on(armEvt, () => { armed = true; });
                this.on(fireEvt, () => {
                  if (armed) {
                    armed = false;
                    jiggleIfStale();
                  }
                });
              };

              this.on('focus', () => {
                this.flashFrame(false); // Fixes: #149
              });
              armPair('blur', 'focus');
              armPair('hide', 'show');
            }

            console.log('[Frame Fix] Linux patches applied');
          }
        }
      };

      // 元のクラスから静的メソッドと静的プロパティをコピーする
      for (const key of Object.getOwnPropertyNames(OriginalBrowserWindow)) {
        if (key !== 'prototype' && key !== 'length' && key !== 'name') {
          try {
            const descriptor = Object.getOwnPropertyDescriptor(OriginalBrowserWindow, key);
            if (descriptor) {
              Object.defineProperty(PatchedBrowserWindow, key, descriptor);
            }
          } catch (e) {
            // 再定義できないプロパティのエラーは無視する
          }
        }
      }

      // Menu.setApplicationMenuを横取りして、Linuxでメニューバーを非表示にする
      // 'hidden'モードでは、メニューを更新するたびに強制的に非表示にする
      // 'auto'モードでは最初のみ非表示にする (切り替えはbefore-input-eventの[Alt]のkeyupハンドラが管理する)
      // Fixes: #321
      const originalSetAppMenu = OriginalMenu.setApplicationMenu.bind(OriginalMenu);
      /**
       * @brief アプリメニューを設定し、'hidden'モードでは全ウィンドウのメニューバーを非表示にする
       * @param menu 設定するMenu
       */
      patchedSetApplicationMenu = function(menu) {
        console.log('[Frame Fix] Intercepting setApplicationMenu');
        originalSetAppMenu(menu);
        if (process.platform === 'linux' && MENU_BAR_MODE === 'hidden') {
          for (const win of PatchedBrowserWindow.getAllWindows()) {
            if (win.isDestroyed()) continue;
            win.setMenuBarVisibility(false);
          }
          console.log('[Frame Fix] Menu bar hidden on all windows');
        }
      };

      // すべての本当の終了経路 ([Ctrl]+[Q]、トレイのQuit、[Cmd]+[Q]、SIGTERMによるapp.quit()) で、
      // close-to-trayのフラグを立てる
      // 上のBrowserWindowのcloseハンドラは、このフラグを確認して非表示にするか実際に閉じるかを決定する
      // CLOSE_TO_TRAYが無効の場合は、closeハンドラが登録されないため影響はない
      if (CLOSE_TO_TRAY) {
        result.app.on('before-quit', () => {
          result.app._quittingIntentionally = true;
        });
      }

      // Claudeがキーボードフォーカスを持つ場合のみ、[Ctrl]+[Q]で終了する
      // globalShortcutの登録はキーをシステム全体で奪い、Electronがグローバルショートカットを
      // 物理キーコードで照合するため、非QWERTY配列 (AZERTY等) では[Ctrl]+[A]等の別のショートカットも奪っていた
      // Fixes: #399
      //
      // before-input-eventはキーボードフォーカスを持つwebContentsのみで発行され、
      // claude.aiを表示するBrowserViewがメインウィンドウより優先してフォーカスを持つ
      // そのため、すべてのwebContents (メイン、BrowserView、ポップアップ) にハンドラを追加する
      // macOSは[Cmd]+[Q]を標準で備えるため、Linux専用にする
      if (process.platform === 'linux') {
        result.app.on('web-contents-created', (_evt, wc) => {
          wc.on('before-input-event', (event, input) => {
            if (input.type === 'keyDown' && input.control
              && !input.alt && !input.shift && !input.meta
              && (input.key === 'q' || input.key === 'Q')) {
              event.preventDefault();
              result.app.quit();
              return;
            }

            // [Alt]のkeyupによるメニューバー切り替え (autoモード)
            // ChromiumのautoHideMenuBarはkeydownで反応し、[Alt]+[Shift] (言語切り替え) や
            // [Alt]+[F4]が完了する前にフォーカスを奪う
            // keydownを抑止し、他のキーを挟まずに[Alt]を離した場合のみkeyupで切り替える
            // Fixes: #630
            if (MENU_BAR_MODE !== 'auto') return;
            const owner = result.BrowserWindow.fromWebContents(wc);
            if (!owner || owner.isDestroyed()) return;
            const tracker = owner._altMenuTracker;
            if (!tracker) return;

            if (input.key === 'Alt') {
              if (input.type === 'keyDown') {
                tracker.pressed = true;
                tracker.chorded = false;
                event.preventDefault();
              } else if (input.type === 'keyUp') {
                if (tracker.pressed && !tracker.chorded) {
                  owner.setMenuBarVisibility(!owner.isMenuBarVisible());
                }
                tracker.pressed = false;
              }
            } else if (tracker.pressed && input.type === 'keyDown') {
              tracker.chorded = true;
            }
          });

          // 冗長なwebContents.focus()の呼び出しを抑止する
          // 呼び出すとChromiumのX11Window::Activate()が再び実行され、_NET_ACTIVE_WINDOWのクライアントメッセージが送られる
          // EWMHはこのメッセージをフォーカスと最前面化の両方と定義するため、
          // sloppyやfocus-follows-mouseのWM (Cinnamon Muffin、Mutter、focus_follows_mouseを設定したi3) では、
          // BrowserWindowの'focus'イベントのたびにマウスが入るのみで最前面化し、
          // ユーザの「自動で最前面にしない」設定が無効になる
          // electron/electron#38184を追跡する
          //
          // 子ビューも対象にするため、app.on('web-contents-created')でフックする
          // BrowserWindowクラスのラップが扱うのはウィンドウ自身のwebContentsのみだが、
          // 上流の呼び出し元は子のWebContentsView (claude.aiを表示するビュー) にあり、
          // そのwebContentsは別のオブジェクト
          //
          // スキップの判定には、webContentsではなく所有するトップレベルウィンドウのisFocused()を使用する
          // wc.isFocused()は、ウィンドウにフォーカスがあっても、追加直後の子ビューではfalseを返す
          // sloppyのホバーでは毎回この状態になるため、この値で判定するとスキップされず、最前面化が繰り返される
          //
          // 判定のもう半分は'show'後の猶予期間
          // Cinnamon、KDE、Waylandでは、hide()後にElectronのisFocused()が古いtrueを返す
          // (scripts/patches/quick-window.shのKDE専用パッチの原因と同じ問題)
          // そのため、トレイからの復元 (hideからshow) ではownerFocused=trueになり、
          // 単純なガードはスキップしてしまい、ウィンドウは表示されても操作できないままになる
          // (_NET_ACTIVE_WINDOWが送られず、クリックするまでキーボードフォーカスがない)
          // 'show'イベントからSHOW_GRACE_MS以内は無条件に通し、復元後の有効化を確実に届ける
          // 1000msは、同期的なshowからfocusまでの流れを、遅い復元の余裕を含めて満たす
          //
          // トレードオフ: sloppyモードでは、ホバーによるfocusイベントをスキップするため、
          // X11の最前面化 (修正対象の不具合) に加えて、webContents.focus()が行うレンダラーへのフォーカス移動も抑止される
          // 結果として、ホバーでWMのフォーカス (フレームの強調) は移るが、
          // レンダラーのフォーカスはクリックするまで移らない
          // Electron APIにはX11でレンダラーのフォーカスのみを移す経路がないため、
          // 常に最前面化する使い勝手と比べると、この方法が最善
          // 正規の有効化 (直近にshowがなく、未フォーカスの場合) は最後まで通る
          //
          // 既知の問題: setTimeoutで遅延実行するfocus呼び出し (検索バーを閉じる処理等) は、猶予期間外になると、
          // キーボードで閉じた時にレンダラーへのフォーカス移動が失われる可能性がある
          // #416のレビューを参照
          //
          // Fixes: #416
          const SHOW_GRACE_MS = 1000;
          const origFocus = wc.focus.bind(wc);
          wc.focus = (...args) => {
            const owner = result.BrowserWindow.fromWebContents(wc);
            if (!owner || owner.isDestroyed()) return origFocus(...args);
            if (!owner.isFocused()) return origFocus(...args);
            const shownAt = owner._lastShownAt || 0;
            if (Date.now() - shownAt < SHOW_GRACE_MS) {
              return origFocus(...args);
            }
            return;
          };
        });
      }

      // Linuxでは、app.{get,set}LoginItemSettingsをXDG Autostart経由にする
      // ElectronのopenAtLoginはLinuxでは何もしない (electron/electron#15198)
      // そのため、アプリの「起動時に実行」の切り替えが保持されず、
      // isStartupOnLoginEnabled()がundefinedを返す (アプリのIPCハンドラの真偽値検証が失敗する)
      // $XDG_CONFIG_HOME/autostart/claude-desktop.desktopの書き込みは、
      // 主要なDE (GNOME、KDE、XFCE、Cinnamon、MATE、LXQt) がすべて認識する
      // Fixes: #128
      if (process.platform === 'linux') {
        const os = require('os');

        // XDG Base Directory Specの§3では、autostartは$XDG_CONFIG_HOME/autostartに置く
        // 環境変数が未設定または空の場合のみ、~/.config/autostartにフォールバックする
        // Home-managerやdotfileの構成ではこの場所が移されるため、
        // 常に~/.configへ書き込むと、該当ユーザではエントリが誤った場所に置かれる
        const xdgConfigHome = process.env.XDG_CONFIG_HOME && process.env.XDG_CONFIG_HOME.trim()
          ? process.env.XDG_CONFIG_HOME
          : path.join(os.homedir(), '.config');
        const autostartDir = path.join(xdgConfigHome, 'autostart');
        const autostartPath = path.join(autostartDir, 'claude-desktop.desktop');

        /**
         * @brief Desktop EntryのExec=向けに引数をエスケープする (freedesktop.org Desktop Entry Spec)
         * @param s 引数の文字列
         * @returns 空白や予約文字を含む場合は引用符で囲んだ文字列
         * @note 引用符で囲む場合は、バックスラッシュを二重化し、内側の引用符をエスケープする
         */
        const escapeExecArg = (s) => {
          const reserved = /[\s"`$\\]/;
          if (!reserved.test(s)) return s;
          return `"${s.replace(/\\/g, '\\\\').replace(/"/g, '\\"')}"`;
        };

        /**
         * @brief AutostartエントリのExec=とIcon=の値を解決する
         * @returns execとiconを持つオブジェクト
         * @note モジュール読み込み時ではなく切り替え時に解決し、
         *   AppImage実行ではAppImageランタイムが設定するprocess.env.APPIMAGE (実行中の.AppImageの絶対パス) を取得する
         *   この処理がないと、AppImageLauncherで統合していないAppImageユーザは、
         *   $PATHにないclaude-desktopを起動するファイルになり、次回ログイン時に何も表示されず失敗する
         *   Icon=は絶対ファイルパスを受け付け、DEは埋め込みアイコンを抽出できない場合も問題なくフォールバックする
         *   RPMでは、claude-desktopはランチャーのshimで解決され、
         *   hicolorのアイコン名はscripts/packaging/rpm.shと一致する
         */
        const resolveAutostartTarget = () => {
          if (process.env.APPIMAGE) {
            return {
              exec: escapeExecArg(process.env.APPIMAGE),
              icon: escapeExecArg(process.env.APPIMAGE),
            };
          }
          return { exec: 'claude-desktop', icon: 'claude-desktop' };
        };

        /**
         * @brief StartupWMClassの値を解決する
         * @returns package.jsonのdesktopNameから.desktopを除いた値 (取得できない場合はapp.name)
         * @note DEが自動起動と手動起動のインスタンスをまとめるには、app.name (productName) ではなく、
         *   Chromiumがpackage.jsonのdesktopNameから導くウィンドウクラスと一致させる必要がある (#779)
         */
        const resolveStartupWMClass = () => {
          try {
            // ChromiumはdesktopNameから.desktopを除いた値をウィンドウクラスにする
            const { desktopName } = require('./package.json');
            const derived = typeof desktopName === 'string' && desktopName.endsWith('.desktop')
              ? desktopName.slice(0, -'.desktop'.length) : '';
            if (derived) return derived;
            console.warn('[Frame Fix] package.json desktopName unusable; StartupWMClass falls back to app.name');
          } catch (err) {
            console.warn('[Frame Fix] Could not read desktopName for StartupWMClass:', err.message);
          }
          return result.app.name;
        };

        /**
         * @brief Autostart用の.desktopファイルの内容を組み立てる
         * @param args バンドルが渡す--startup (ログイン時の起動の判定に使用される)
         * @returns ファイルの内容
         */
        const buildAutostartContent = (args) => {
          const { exec, icon } = resolveAutostartTarget();
          return `[Desktop Entry]
Type=Application
Name=Claude
Exec=${[exec, ...args.map(escapeExecArg)].join(' ')}
Icon=${icon}
StartupWMClass=${resolveStartupWMClass()}
Terminal=false
X-GNOME-Autostart-enabled=true
`;
        };

        const origGetLoginItemSettings = result.app.getLoginItemSettings.bind(result.app);
        /**
         * @brief Autostartファイルの有無を反映したログイン項目設定を返す
         * @returns 本来の設定にopenAtLoginとexecutableWillLaunchAtLoginを反映した値
         */
        result.app.getLoginItemSettings = function(...args) {
          const settings = origGetLoginItemSettings(...args);
          const enabled = fs.existsSync(autostartPath);
          settings.openAtLogin = enabled;
          // executableWillLaunchAtLoginはElectronではWindows専用で、Linuxではundefinedになる
          // アプリのIPCハンドラのtypeof === 'boolean'検証を通すため、真偽値にする
          settings.executableWillLaunchAtLogin = enabled;
          return settings;
        };

        const origSetLoginItemSettings = result.app.setLoginItemSettings.bind(result.app);
        /**
         * @brief openAtLoginに応じてAutostartファイルを作成または削除し、本来の設定処理を呼ぶ
         * @param opts setLoginItemSettingsのオプション
         * @returns 本来のsetLoginItemSettingsの戻り値
         */
        result.app.setLoginItemSettings = function(opts = {}) {
          // opts.pathとopts.nameは意図的に無視する
          // Electronのprocess.execPathはelectronバイナリ自体であり、ELECTRON_FORCE_IS_PACKAGED、
          // ozoneフラグ、孤児プロセスの後始末を設定するランチャースクリプトではない
          // opts.pathに従うと、これらをすべて飛ばす壊れた自動起動エントリを書き込むことになる
          // 代わりにresolveAutostartTarget()が、現在の実行環境から正しいExec行を導く
          if (typeof opts.openAtLogin === 'boolean') {
            try {
              fs.mkdirSync(autostartDir, { recursive: true });
              if (opts.openAtLogin) {
                fs.writeFileSync(autostartPath, buildAutostartContent(opts.args ?? []));
                console.log('[Autostart] wrote', autostartPath);
              } else {
                try {
                  fs.unlinkSync(autostartPath);
                  console.log('[Autostart] removed', autostartPath);
                } catch (err) {
                  if (err.code !== 'ENOENT') throw err;
                }
              }
            } catch (err) {
              console.error('[Autostart] failed to toggle', autostartPath, err);
            }
          }
          return origSetLoginItemSettings(opts);
        };
        console.log('[Autostart] XDG Autostart shim installed');
      }

      /**
       * @brief パッケージのインプレース更新 (rpmによるapp.asarのrename置き換え) を検出し、再起動を促す
       * @note 置き換え後にウィンドウを読み込むと、v(N+1)のHTMLやアセットと、
       *   メモリに残るv(N)のIPCやpreloadが混在する
       *   AppImageは実行中のファイルが不変のため影響を受けず、監視は何もしない
       *   Fixes: PR #564を参照
       */
      const armUpgradeWatcher = () => {
        if (process.platform !== 'linux') return;
        const asarPath = path.join(process.resourcesPath, 'app.asar');
        let baseline;
        try { baseline = fs.statSync(asarPath); } catch { return; }

        let notified = false;
        let debounceTimer = null;
        /**
         * @brief app.asarが置き換えられていれば、再起動を促す通知を一度のみ表示する
         */
        const promptRestart = () => {
          if (notified) return;
          let cur;
          try { cur = fs.statSync(asarPath); } catch { return; }
          // inoはrenameによる置き換えを、mtimeはその場での書き換えを検出する
          // rpmにはどちらか一方で十分だが、変則的なパッケージャに備えて両方を確認する
          if (cur.ino === baseline.ino
            && cur.mtimeMs === baseline.mtimeMs) return;
          notified = true;
          console.log('[Frame Fix] app.asar replaced — prompting restart');
          // whenReady()は準備済みなら直ちに解決されるため、isReady()の分岐は不要
          // LinuxのlibnotifyはNotification.actions (macOS専用) を無視するため、
          // 再起動の操作手段は通知全体のクリックのみ
          result.app.whenReady().then(() => {
            try {
              const n = new result.Notification({
                title: 'Claude Desktop has been updated',
                body: 'Click to restart and apply the update.',
              });
              n.on('click', () => {
                result.app.relaunch();
                result.app.quit();
              });
              n.show();
            } catch (err) {
              console.warn('[Frame Fix] Restart notification failed:',
                err.message);
            }
          });
        };

        // ファイルではなく親ディレクトリを監視する
        // ファイル単位のfs.watchは、renameによる置き換えでinodeを見失う
        // ファイル名で絞り込み、resourcesディレクトリの無関係な変更を無視する
        // 5秒のデバウンスで、rpmの複数段階の置き換えを吸収する
        const watcher = fs.watch(path.dirname(asarPath),
          (_evt, filename) => {
            if (filename !== 'app.asar') return;
            if (debounceTimer) clearTimeout(debounceTimer);
            debounceTimer = setTimeout(promptRestart, 5000);
          });
        // プロセスの生存期間はアプリの他のハンドルが決めるため、
        // 監視のみではイベントループを維持させない
        watcher.unref();
        console.log('[Frame Fix] Upgrade watcher armed:', asarPath);
      };
      try { armUpgradeWatcher(); } catch (err) {
        console.warn('[Frame Fix] Upgrade watcher failed to arm:',
          err.message);
      }

      console.log('[Frame Fix] Patches built successfully');
    }

    // electronモジュールのプロパティアクセスを横取りするProxyを返す
    // electronのexportsは再定義できないgetterを使用するため、
    // module.BrowserWindowを直接再代入できない
    return new Proxy(result, {
      get(target, prop, receiver) {
        if (prop === 'BrowserWindow') return PatchedBrowserWindow;
        if (prop === 'Menu') {
          // setApplicationMenuを横取りするMenuのProxyを返す
          const originalMenu = target.Menu;
          return new Proxy(originalMenu, {
            get(menuTarget, menuProp) {
              if (menuProp === 'setApplicationMenu') return patchedSetApplicationMenu;
              return Reflect.get(menuTarget, menuProp);
            }
          });
        }
        if (prop === 'powerSaveBlocker' && process.platform === 'linux') {
          // powerSaveBlockerをラップし、ログ出力と指定時の抑止を追加する
          const originalPSB = target.powerSaveBlocker;
          return new Proxy(originalPSB, {
            get(psTarget, psProp) {
              if (psProp === 'start') {
                return function(type) {
                  if (!KEEP_AWAKE) {
                    console.log(`[Power] powerSaveBlocker.start('${type}') suppressed (CLAUDE_KEEP_AWAKE=0)`);
                    return -1;
                  }
                  const id = psTarget.start(type);
                  console.log(`[Power] powerSaveBlocker.start('${type}') -> id=${id}`);
                  return id;
                };
              }
              if (psProp === 'stop') {
                return function(id) {
                  if (id < 0) return;
                  console.log(`[Power] powerSaveBlocker.stop(${id})`);
                  return psTarget.stop(id);
                };
              }
              if (psProp === 'isStarted') {
                return function(id) {
                  if (id < 0) return false;
                  return psTarget.isStarted(id);
                };
              }
              return Reflect.get(psTarget, psProp);
            }
          });
        }
        if (prop === 'autoUpdater' && process.platform === 'linux') {
          // LinuxではautoUpdaterを何もしないものに強制的に置き換える
          // 上流のバンドルコードは、app.isPackagedがtrueの場合に
          // api.anthropic.com/api/desktop/linux/...のフィードURLを設定する
          // (ELECTRON_FORCE_IS_PACKAGED=trueを常に設定している)
          // 現状は偶然に無害で、ElectronのLinux向けautoUpdaterは未実装のため
          // "AutoUpdater is not supported on Linux"とログに出力し、呼び出しは何もしない
          // 将来Electronが実装すると、すべてのインストールがフィードへアクセスし、
          // 404になるか、さらに悪い場合は想定外の内容を受け取る
          // .deb、.rpm、AppImageの更新はOSのパッケージマネージャ (またはAppImageUpdate) 経由で行われ、
          // AnthropicのフィードにはLinux向けの成果物がない
          // autoUpdaterオブジェクト全体を、すべてのメソッドが何もせず、
          // EventEmitterの呼び出しには連結可能なスタブを返すProxyに置き換え、
          // バンドルコードのリスナー登録を無害にする
          // #567を参照
          return autoUpdaterNoop;
        }
        return Reflect.get(target, prop, receiver);
      }
    });
  }

  return result;
};
