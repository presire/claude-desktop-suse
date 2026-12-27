#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # JavaScriptは文字列リテラルとして渡す、Batsはテストごとにサブシェルで動く
#
# @file tray-patches.bats
# @brief トレイ関連のパッチ (scripts/patches/tray.sh) が何を書き換え、何を書き換えないかのテスト
#
# アイコン種別は{flavor:"ico",...}の形で渡されるため、LinuxではPNGを選ばせ
# 明暗はCLAUDE_TRAY_USE_DARK_ICONで上書きできるようにする
#
# サーバー側の利用メニュー制御が有効な場合はコンテキストメニューが消されるが
# Linuxはright-clickを配送しない
# そのためLinuxではsetContextMenuの2か所とも制御を飛ばし、利用状況の行は残す
# 左クリックではトレイを開いたことを記録しなければならない
#
# 環境変数の上書きはclaude-desktop-debianのtests/tray-icon-selection.batsからの
# 移植で、#604 / #820 / #876 に関係する

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ
TRAY_SH="$SCRIPT_DIR/../scripts/patches/tray.sh"                # 検証対象のトレイ向けパッチ

#
# @brief テスト用の一時ディレクトリとパッチ対象のindex.jsを用意し、tray.shを読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global main_js パッチ対象のメインプロセス側バンドル (本関数で設定する)
# @global project_root リポジトリのルート (本関数で設定する)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	export HOME="$TEST_TMP/home" XDG_RUNTIME_DIR="$TEST_TMP/run"
	export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache"
	export XDG_DATA_HOME="$HOME/.local/share" XDG_STATE_HOME="$HOME/.local/state"
	main_js="$TEST_TMP/index.js"
	project_root="$SCRIPT_DIR/.."
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/tray.sh
	source "$TRAY_SH"
}

#
# @brief テスト用の一時ディレクトリを削除する
# @global TEST_TMP 削除する一時ディレクトリ (参照のみ)
# @note setupが途中で失敗してTEST_TMPが未定義でも失敗しないよう、存在を確認してから削除する
#
teardown() {
	if [[ -n ${TEST_TMP:-} && -d $TEST_TMP ]]; then
		rm -rf "$TEST_TMP"
	fi
}

#
# @brief Claude 7.37095.0の実際のバンドルから切り出したトレイのコードを書く
# @global main_js 書き出し先のindex.js (参照のみ)
#
# /tmp/opencode/probe-7.37095.0のindex.chunk-CJYydDZ_.jsから、
# トレイに関係する関数をそのまま切り出して連結したもの
# Windows専用の固定GUIDの再試行 (Dkc、Okc)、種類とテーマの選択 (wkc、cMc)、
# ライフサイクル (aMc、lMc、nMc)、利用状況の旗 (q7、HUa) を含む
#
write_7_37095_0_tray_fixture() {
	printf '%s' \
		'var Tkc="6f0b7a52-3c1d-4e8a-9b47-d25e81c0a3f6",Ekc=26100,Y9=null,X9=null;function Dkc(){if(!u.app.isPackaged||!u.app.hasSingleInstanceLock()||process.env.CLAUDE_USER_DATA_DIR||q().type==="3p"||nM("trayIconIdDisabledLatched"))return;let e=nVe()??u.app.getPath("userData");return Lla(`${ua()??""}|${e}`.toLowerCase(),Tkc)}function Okc(e,t){let n=t?void 0:Dkc();if(n===void 0)return new u.Tray(e);let r=JBe(process.getSystemVersion());(r===null||r<Ekc)&&new u.Tray(e,n).destroy();let i=new u.Tray(e,n);if(i.getBounds().width>0)return i;let a=new u.Tray(e);return a.getBounds().width===0?(a.destroy(),i):(i.destroy(),N.warn("Windows refused the tray icon'"'"'s fixed id; using none"),a)}function wkc({flavor:e,safeIcon:t,theme:n,taskbarIsDark:r,linuxFlavor:i}){switch(e){case"ico":return!t&&(r()??n.shouldUseDarkColorsForSystemIntegratedUI)?"Tray-Win32-Dark.ico":"Tray-Win32.ico";case"template-image":return"TrayIconTemplate.png";case"png":return t||i()==="gnome"||n.shouldUseDarkColors?"TrayIconLinux-Dark.png":"TrayIconLinux.png"}}function cMc(e){return wkc({flavor:"ico",safeIcon:e,theme:u.nativeTheme,taskbarIsDark:EEo,linuxFlavor:dqt})}function aMc(){let e=Error.stackTraceLimit;Error.stackTraceLimit=50;let t=Y9;try{lMc(!1)}catch(e){oMc(e);try{Y9&&Y9!==t&&!Y9.isDestroyed()&&(Y9.destroy(),Y9=null,X9=null),lMc(!0)}catch{if(Y9&&Y9!==t){try{Y9.isDestroyed()||Y9.destroy()}catch{}Y9=null,X9=null}}}finally{Error.stackTraceLimit=e}}function lMc(e){using t=Qr("os:tray");if(!u.app.isReady())return;let r=tp("menuBarEnabled")&&!e_.active(),i=n.default.join(cMr(),cMc(e));if(!r){Y9&&!Y9.isDestroyed()&&(Q9=[],$9=!1,Y9.destroy()),Y9=null,X9=null,VUa();return}if(Y9&&!Y9.isDestroyed()){i!==X9&&(Y9.setImage(jkc()??u.nativeImage.createFromPath(i)),X9=i);return}Q9=[],$9=!1;let a=!tMc;Y9=Okc(u.nativeImage.createFromPath(i),e),Y9.setToolTip(u.app.getName()),X9=i,tMc=!0,$jc=!1,Z9=Mec(),Akc((e=>{!Y9||Y9.isDestroyed()||(Y9.setImage(e?.image??u.nativeImage.createFromPath(X9??i)),Y9.setToolTip(e?.tooltip??u.app.getName()))})),Y9.on("click",(()=>{Mkc()||dMc()})),Y9.on("right-click",(()=>{q7()&&HUa({invalidateInFlight:!1,interaction:!0}),y9s(),($jc||!Z9)&&(Z9=Mec(),$jc=!1),Q9=[Z9],Y9?.popUpContextMenu(Z9)})),q7()||(Y9.setContextMenu(Z9),$9=!0),q7()?BUa():VUa(),uMc()&&a&&Y9.displayBalloon({iconType:"info",title:G().formatMessage({defaultMessage:"Claude runs in the system tray",id:"QlSoWmoIH3"}),content:G().formatMessage({defaultMessage:"Claude runs in the background even when you close the window. Click the Claude icon in the system tray to reopen the app, or right-click to quit.",id:"pYqTQaQNu2"})})}function nMc(){if(!Y9||Y9.isDestroyed())return;if(q7()){$jc=!0,Y9.setContextMenu(null),$9=!1;return}let e=Mec();$9&&Z9&&rMc(e)===rMc(Z9)||(Z9&&(Q9.push(Z9),Q9.length>eMc&&Q9.shift()),Z9=e,Y9.setContextMenu(Z9),$9=!0)}function q7(){return Y("1109029378")}function HUa(e){if(e?.interaction&&(fX=!1,pX=!1),!uX)return;e?.interaction&&(mUa=Date.now(),dX=mUa,IUa(),jUa());let t=e?.invalidateInFlight??!0;t&&hX++,EUa({queueIfInFlight:t,skipSpend:e?.skipSpend})}rp.on("menuBarEnabled",(()=>{aMc()})),u.app.once("quit",(()=>{Y9&&!Y9.isDestroyed()&&Y9.destroy()}));' \
		> "$main_js"
}

#
# @brief clickをヘルパーで登録し、利用メニュー制御を持つ固定データを書く
# @global main_js 書き出し先のindex.js (参照のみ)
# @note 制御が有効なときはコンテキストメニューを外す実装と、クリック・右クリックの
#       処理、setContextMenuの2か所を含む
#       上流のヘルパーをそのまま写した形で、判定が真ならr()、偽ならコールバックt()が
#       呼ばれる。判定はTRAY_CLICK_BRANCH=rで真にする
#
write_helper_click_fixture() {
	printf '%s' \
		'var a={Tray:class{constructor(){this.calls=[],this.h={}}isDestroyed(){return!1}setContextMenu(m){this.calls.push(m===null?"null":m.label)}on(e,f){this.h[e]=f}popUpContextMenu(){}}};function ry(e){return globalThis.__gates[e]===!0}function B$(){return ry("1109029378")}var N$=1,P$=null,U=0;function WAi(e){if(!N$)return;e?.interaction&&(P$=Date.now())}var Y9=null,Z9=null,FQa=!1,$9=!1;function zji(){return{label:B$()?"usage"+U:"menu"}}function zQa(e){return e.label}function RQa(){if(!Y9||Y9.isDestroyed())return;if(B$()){FQa=!0,Y9.setContextMenu(null),$9=!1;return}let e=zji();$9&&Z9&&zQa(e)===zQa(Z9)||(Z9=e,Y9.setContextMenu(Z9),$9=!0)}function kZa(){return globalThis.__r===!0}var A=0;function qQa(){A++}function GQa(){Y9=new a.Tray(),Z9=zji(),djl(Y9,(()=>{qQa()})),Y9.on("right-click",(()=>{B$()&&WAi({invalidateInFlight:!1,interaction:!0}),Y9?.popUpContextMenu(Z9)})),B$()||(Y9.setContextMenu(Z9),$9=!0)}module.exports={run(){GQa(),U=1,RQa(),Y9.h.click();return{menus:Y9.calls,trayOpened:P$!==null,activated:A}}};function djl(e,t){let n=-1/0,r=()=>{n=performance.now(),qQa(),Ola("tray_click")};e.on("click",(()=>{(kZa()||performance.now()-n<5)&&j7c()?r():t()})),e.on("double-click",(()=>{j7c()&&r()}))}function j7c(){return!0}function Ola(){}' \
		> "$main_js"
}

#
# @brief トレイを作り、利用状況の変化のあとで更新し、左クリックする
# @param $1 判定させるプラットフォーム
# @param $2 利用メニューの制御 (onなら有効、offなら無効、既定はon)
# @stdout setContextMenuに渡された値、トレイを開いたか、活性化の回数をJSONで出す
#
run_usage_gate_fixture() {
	node -e '
globalThis.__gates = { "1109029378": process.argv[3] !== "off" };
globalThis.__r = process.env.TRAY_CLICK_BRANCH === "r";
Object.defineProperty(process, "platform", { value: process.argv[2] });
console.log(JSON.stringify(require(process.argv[1]).run()));
' "$main_js" "$1" "${2:-on}"
}

@test "linux tray menu: a missing anchor warns and leaves bytes unchanged" {
	local label found outcome fixture before
	# 3つ組 : ケース名、報告される件数、結果の説明
	local -a cases=(
		'missing gated clear' 'found 0 and 0' 'patch not applied'
		'missing gated attach' 'found 1 and 0' 'patch not applied'
		'unresolvable click helper' 'found 0 and 1' 'usage poll stays paused'
		'missing right-click tray-open call' 'found 1 and 0' 'usage poll stays paused'
	)
	local i
	for (( i = 0; i < ${#cases[@]}; i += 3 )); do
		label=${cases[i]} found=${cases[i + 1]} outcome=${cases[i + 2]}
		write_helper_click_fixture
		fixture=$(<"$main_js")
		case $label in
		'missing gated clear')
			fixture=${fixture/'Y9.setContextMenu(null)'/'Y9.setContextMenu(void 0)'}
			;;
		'missing gated attach')
			fixture=${fixture/'B$()||(Y9.setContextMenu(Z9),$9=!0)'/'Y9.setContextMenu(Z9)'}
			;;
		'unresolvable click helper')
			fixture=${fixture/'function djl(e,t){'/'function djl_gone(e,t){'}
			;;
		'missing right-click tray-open call')
			fixture=${fixture/'B$()&&WAi({invalidateInFlight:!1,interaction:!0}),'/}
			;;
		esac
		printf '%s' "$fixture" > "$main_js"
		before=$(sha256sum "$main_js" | cut -d' ' -f1)
		run patch_tray_linux_context_menu
		if [[ $status -ne 1 ||
			$output != *'WARNING'*"$found"*"$outcome"* ||
			$output == *'Kept tray context menu attached on Linux'* ||
			$output == *'Patched tray usage menu'* ||
			$(sha256sum "$main_js" | cut -d' ' -f1) != "$before" ||
			$(ls -A "$TEST_TMP") != 'index.js' ]]; then
			echo "case: $label: $output"
			return 1
		fi
	done
}

@test "18.x click helper: both branches record on Linux only and a rerun changes nothing" {
	write_helper_click_fixture
	# パッチ前は、どちらの分岐もトレイを開いたことを記録しない
	run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["null"],"trayOpened":false,"activated":1}' ]]
	TRAY_CLICK_BRANCH=r run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["null"],"trayOpened":false,"activated":1}' ]]

	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'Found tray usage-menu gate: B$ (tray: Y9)'* ]]
	[[ $output == *'Kept tray context menu attached on Linux'* ]]
	[[ $output == *'Tray left-click records tray open on Linux'*'in click helper djl'* ]]
	[[ $output == *'Patched tray usage menu for the Linux context menu'* ]]
	# 記録はヘルパー内のclick処理の先頭に入り、呼び出し側とdouble-clickは変わらない
	grep -qF 'e.on("click",(()=>{process.platform==="linux"&&B$()&&WAi({invalidateInFlight:!1,interaction:!0});(kZa()||performance.now()-n<5)&&j7c()?r():t()}))' \
		"$main_js"
	grep -qF 'djl(Y9,(()=>{qQa()})),Y9.on("right-click",' "$main_js"
	grep -qF 'e.on("double-click",(()=>{j7c()&&r()}))' "$main_js"
	[[ $(grep -oF 'interaction:!0' "$main_js" | wc -l) -eq 2 ]]

	run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["usage0","usage1"],"trayOpened":true,"activated":1}' ]]
	TRAY_CLICK_BRANCH=r run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["usage0","usage1"],"trayOpened":true,"activated":1}' ]]
	run run_usage_gate_fixture linux off
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["menu"],"trayOpened":false,"activated":1}' ]]
	run run_usage_gate_fixture win32
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["null"],"trayOpened":false,"activated":1}' ]]

	local before
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'context menu already kept on Linux (idempotent)'* ]]
	[[ $output == *'already records tray open on Linux (idempotent)'* ]]
	[[ $output != *'Patched tray usage menu'* ]]
	[[ $(sha256sum "$main_js" | cut -d' ' -f1) == "$before" ]]
}

@test "7.37095.0: flavor selects PNG and a rerun changes nothing, a missing flavor anchor fails" {
	write_7_37095_0_tray_fixture
	run patch_tray_icon_selection
	[[ $status -eq 0 ]]
	[[ $output == *'Patched tray icon flavor to use PNG on Linux'* ]]
	grep -qF '{flavor:process.platform==="win32"?"ico":"png",safeIcon:' "$main_js"
	grep -qF 'case"png":return t||i()==="gnome"||n.shouldUseDarkColors?' "$main_js"
	local before after
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_icon_selection
	[[ $status -eq 0 ]]
	[[ $output == *'flavor already selects PNG on Linux'* ]]
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
	printf '%s' 'wkc({flavor:"template-image",safeIcon:e})' > "$main_js"
	run patch_tray_icon_selection
	[[ $status -ne 0 ]]
	[[ $output == *'found 0'* ]]
}

@test "tray env override: a ternary anchor count other than one or a mid-expression match fails" {
	local upstream='case"png":t=oPe()==="gnome"||G.nativeTheme.shouldUseDarkColors?"TrayIconLinux-Dark.png":"TrayIconLinux.png";break'
	# 3つ組 : ケース名、期待する診断、固定データ
	local -a cases=(
		'no TrayIconLinux literals' 'found 0'
		'case"png":t="TrayIconTemplate.png";break'
		'near-miss without the GNOME half' 'found 0'
		'case"png":t=G.nativeTheme.shouldUseDarkColors?"TrayIconLinux-Dark.png":"TrayIconLinux.png";break'
		'duplicate anchor site' 'found 2' "$upstream$upstream"
		'callee that would splice mid-expression' 'matched mid-expression'
		'case`png`:t=p?.lt()===`gnome`||R.nativeTheme.shouldUseDarkColors?`TrayIconLinux-Dark.png`:`TrayIconLinux.png`;break'
	)
	local i
	for (( i = 0; i < ${#cases[@]}; i += 3 )); do
		printf '%s\n' "${cases[i + 2]}" > "$main_js"
		run patch_tray_icon_env_override
		if [[ $status -ne 1 || $output != *"${cases[i + 1]}"* ]] ||
			grep -qF 'CLAUDE_TRAY_USE_DARK_ICON' "$main_js"; then
			echo "case: ${cases[i]}: $output"
			return 1
		fi
	done
}

@test "tray env override: 7.37095.0 wkc honours the env var behind safeIcon and reruns unchanged" {
	# Claude 7.37095.0のindex.chunk-CJYydDZ_.jsから切り出したwkc
	# テーマはnativeThemeではなく引数nで受け取り、safeIcon (t) が
	# 三項演算子の手前に付く
	local real_wkc='function wkc({flavor:e,safeIcon:t,theme:n,taskbarIsDark:r,linuxFlavor:i}){switch(e){case"ico":return!t&&(r()??n.shouldUseDarkColorsForSystemIntegratedUI)?"Tray-Win32-Dark.ico":"Tray-Win32.ico";case"template-image":return"TrayIconTemplate.png";case"png":return t||i()==="gnome"||n.shouldUseDarkColors?"TrayIconLinux-Dark.png":"TrayIconLinux.png"}}'
	printf '%s\n' "$real_wkc" > "$main_js"
	run patch_tray_icon_env_override
	[[ $status -eq 0 ]]
	[[ $output == *'Tray icon ternary (i/n)'* ]]
	# テーマは引数nのまま参照し、ico側の分岐は変えない
	grep -qF 'case"png":return t||process.env.CLAUDE_TRAY_USE_DARK_ICON==="1"||process.env.CLAUDE_TRAY_USE_DARK_ICON!=="0"&&(i()==="gnome"||n.shouldUseDarkColors)?"TrayIconLinux-Dark.png":"TrayIconLinux.png"' \
		"$main_js"
	run grep -qF 'n.nativeTheme.shouldUseDarkColors' "$main_js"
	[[ $status -eq 1 ]]
	grep -qF 'shouldUseDarkColorsForSystemIntegratedUI' "$main_js"

	cp "$main_js" "$TEST_TMP/first-run.js"
	run patch_tray_icon_env_override
	[[ $status -eq 0 ]]
	[[ $output == *'already applied'* ]]
	cmp "$main_js" "$TEST_TMP/first-run.js"

	printf '%s\n' 'module.exports=wkc;' >> "$main_js"
	cat > "$TEST_TMP/run-real.js" <<-'EOF'
		const wkc = require(process.argv[2]);
		console.log(wkc({
			flavor: 'png',
			safeIcon: process.argv[3] === 'true',
			theme: { shouldUseDarkColors: process.argv[4] === 'true' },
			taskbarIsDark: () => false,
			linuxFlavor: () => process.argv[5],
		}));
	EOF

	# env=1 overrides the theme
	run env CLAUDE_TRAY_USE_DARK_ICON=1 node \
		"$TEST_TMP/run-real.js" "$main_js" false false kde
	[[ $status -eq 0 ]]
	[[ $output == 'TrayIconLinux-Dark.png' ]]

	# env=0 overrides a dark theme
	run env CLAUDE_TRAY_USE_DARK_ICON=0 node \
		"$TEST_TMP/run-real.js" "$main_js" false true kde
	[[ $status -eq 0 ]]
	[[ $output == 'TrayIconLinux.png' ]]

	# safeIcon is forced by the caller and stays outside the env override
	run env CLAUDE_TRAY_USE_DARK_ICON=0 node \
		"$TEST_TMP/run-real.js" "$main_js" true false kde
	[[ $status -eq 0 ]]
	[[ $output == 'TrayIconLinux-Dark.png' ]]

	# unset keeps upstream gnome || theme behavior
	run env -u CLAUDE_TRAY_USE_DARK_ICON node \
		"$TEST_TMP/run-real.js" "$main_js" false true kde
	[[ $status -eq 0 ]]
	[[ $output == 'TrayIconLinux-Dark.png' ]]
	run env -u CLAUDE_TRAY_USE_DARK_ICON node \
		"$TEST_TMP/run-real.js" "$main_js" false false gnome
	[[ $status -eq 0 ]]
	[[ $output == 'TrayIconLinux-Dark.png' ]]
	run env -u CLAUDE_TRAY_USE_DARK_ICON node \
		"$TEST_TMP/run-real.js" "$main_js" false false kde
	[[ $status -eq 0 ]]
	[[ $output == 'TrayIconLinux.png' ]]
}
