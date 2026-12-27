#
# @file patches/exit-accelerator.sh
# @brief アプリケーションメニューの終了項目に[Ctrl]+[Q]を割り当てる
#
# Electronの既定では、アプリケーションメニューの終了項目に
# キーボードショートカットが無く、[Ctrl]+[Q]では終了できない
# 同じ終了項目はトレイのコンテキストメニューにもあるが、
# X11のトレイメニューはGTKがアクセラレータグループ無しで組み立てるため、
# トレイに割り当てるとGTKの検査に引っかかるうえ、実際には効かない
# そのためアプリケーションメニューの終了項目にのみ割り当てる
#
# 読み込み元: build.sh
# 参照するグローバル変数: main_js
# 変更するグローバル変数: なし
#

#
# @brief アプリケーションメニューの終了項目に[Ctrl]+[Q]を割り当てる
# @global main_js (参照のみ: メインプロセスのJavaScriptのパス)
# @note 対象の特定と書き換えはnodeのスクリプトに任せる
#       対象を1箇所に絞れない場合はビルドを失敗させる
#       既に割り当てがある場合は何も変更しない
#
patch_exit_accelerator() {
	echo 'Patching Exit menu item to add Ctrl+Q accelerator...'
	if ! INDEX_JS="$main_js" node << 'EXIT_ACCELERATOR_PATCH'
const fs = require('fs');
const indexJs = process.env.INDEX_JS;
let code = fs.readFileSync(indexJs, 'utf8');

// 再minify後も残るi18nのidをアンカーにする
// Exitのラベル (7fdcqxofEs) はアプリケーションのFileメニューと
// トレイのコンテキストメニューの両方に現れる
// アクセラレータを付けるのはFileメニューの項目のみである
// ElectronはX11のトレイメニューをaccel groupがnullのままGTK経由で
// 組み立てるため、トレイにアクセラレータを付けても
// GTK_IS_ACCEL_GROUP (accel_group) の検査に失敗し、有効なショートカットに
// ならない
// FileメニューのExitはSettings (qHPWFPPXPZ) の後、
// トレイのExitは"Show App" (DQTgg21B7g) の後にある
const q = '[`"\']';
const id = (value) => 'id:\\s*' + q + value + q;
const exitRe = new RegExp(id('7fdcqxofEs') +
    '\\s*\\}\\s*\\)\\s*,\\s*(accelerator:|click:)', 'g');
const settingsRe = new RegExp(id('qHPWFPPXPZ'), 'g');
const showAppRe = new RegExp(id('DQTgg21B7g'), 'g');
const lastMarker = (re, start, end) => {
    let last = -1;
    for (const m of code.substring(start, end).matchAll(re)) {
        last = start + m.index;
    }
    return last;
};
const appMenuSites = [...code.matchAll(exitRe)].filter((m) => {
    const start = Math.max(0, m.index - 2000);
    const settings = lastMarker(settingsRe, start, m.index);
    return settings !== -1 && settings > lastMarker(showAppRe, start, m.index);
});

if (appMenuSites.length !== 1) {
    console.error('  ERROR: application menu Exit item matched ' +
        appMenuSites.length + ' sites (expected 1)');
    process.exit(1);
}
const site = appMenuSites[0];
if (site[1] === 'accelerator:') {
    console.log('  Exit menu accelerator already present');
    process.exit(0);
}
const at = site.index + site[0].length - site[1].length;
code = code.slice(0, at) + 'accelerator:"CmdOrCtrl+Q",' + code.slice(at);
fs.writeFileSync(indexJs, code);
console.log('  Added CmdOrCtrl+Q accelerator to the application menu' +
    ' Exit item (tray menu unchanged)');
EXIT_ACCELERATOR_PATCH
	then
		echo 'ERROR: Exit menu accelerator patch failed' >&2
		return 1
	fi
	echo '##############################################################'
}
