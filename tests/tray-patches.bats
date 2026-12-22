#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # JavaScriptは文字列リテラルとして渡す、Batsはテストごとにサブシェルで動く
#
# @file tray-patches.bats
# @brief トレイ関連のパッチが何を書き換え、何を書き換えないかのテスト
#
# Claude 1.44121.4はmenuBarEnabledのコールバックを包み、
# Tray.setImageによる差分更新も既に持っている
# そのため排他制御と遅延のパッチは、ガードを二重に差し込まずに何もしない
#
# アイコン種別の決定は代入からリテラルのswitch("ico")へ変わり、
# LinuxではPNGの分岐へ解決しなければならない
# この形は2.37337.1でも続いており、pngの分岐はテーマに応じて
# TrayIconLinux-Dark.pngとTrayIconLinux.pngを選び分けている
# そのためアイコン選択のパッチは、三項演算子を見つけたら警告ではなくログを出して受け入れる
#
# サーバー側の利用メニュー制御が有効な2.37337.1は、コンテキストメニューを消し、
# right-clickとpopUpContextMenuに頼る
# しかしLinuxはright-clickを配送しない
# そのためLinuxではsetContextMenuの2か所とも制御を飛ばし、利用状況の行は残す
# 左クリックではトレイを開いたことを記録しなければならない

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ
TRAY_SH="$SCRIPT_DIR/../scripts/patches/tray.sh"                # 検証対象のトレイ向けパッチ

#
# @brief テスト用の一時ディレクトリとパッチ対象のindex.jsを用意し、tray.shを読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global main_js パッチ対象のメインプロセス側バンドル (本関数で設定する)
# @global project_root リポジトリのルート (本関数で設定する)
# @global electron_var バンドル内でElectronモジュールを指す変数名 (本関数で設定する)
# @global electron_var_re 同じ変数名を探すための正規表現 (本関数で設定する)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	main_js="$TEST_TMP/index.js"
	project_root="$SCRIPT_DIR/.."
	electron_var='o'
	electron_var_re='o'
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
# @brief 1.44121.4以降の形をした固定データを書く
# @global main_js 書き出し先のindex.js (参照のみ)
#
# menuBarEnabledを包む形と、リテラルのswitch("ico")、
# Tray.setImageによる差分更新を同時に持つ
#
write_latest_tray_fixture() {
	printf '%s' \
		'Nx.on("menuBarEnabled",(()=>{I3r()}));var J9=null,Y9=null;function I3r(){B3r(!1)}function z3r(e){switch("ico"){case"ico":return!e&&o.nativeTheme.shouldUseDarkColors?"Tray-Win32-Dark.ico":"Tray-Win32.ico";case"template-image":return"TrayIconTemplate.png";case"png":return e||QVt()==="gnome"||o.nativeTheme.shouldUseDarkColors?"TrayIconLinux-Dark.png":"TrayIconLinux.png"}}function B3r(e){let r=z3r(e);if(J9&&!J9.isDestroyed()){r!==Y9&&(J9.setImage(o.nativeImage.createFromPath(r)),Y9=r);return}J9=new o.Tray(o.nativeImage.createFromPath(r))}' \
		> "$main_js"
}

#
# @brief 旧来の形をした固定データを書く
# @global main_js 書き出し先のindex.js (参照のみ)
#
# アイコン種別を代入で決める形で、パッチが旧経路を処理できるかを見る
#
write_legacy_tray_fixture() {
	printf '%s' \
		'var cfg={tray:X="TrayIconTemplate.png"};function Lr(){switch("ico"){case"ico":return"Tray-Win32.ico";case"png":return"TrayIconLinux.png"}}' \
		> "$main_js"
}

#
# @brief アンカーに一致しない形の固定データを書く
# @global main_js 書き出し先のindex.js (参照のみ)
#
# 三項演算子で種別を決める形
# パッチは適用せず警告で止まるべきケース
#
write_anchor_miss_fixture() {
	printf '%s' \
		'var cfg={tray:X="plain.png"};function Mr(){switch(process.platform==="win32"?"ico":"png"){case"ico":return"a.ico";case"png":return"b.png"}}' \
		> "$main_js"
}

#
# @brief 利用メニュー制御を持つ2.37337.1の形をした固定データを書く
# @global main_js 書き出し先のindex.js (参照のみ)
#
# 制御が有効なときはコンテキストメニューを外す実装と、
# クリック・右クリックの処理、setContextMenuの2か所を含む
#
write_usage_gate_fixture() {
	printf '%s' \
		'var a={Tray:class{constructor(){this.calls=[],this.h={}}isDestroyed(){return!1}setContextMenu(m){this.calls.push(m===null?"null":m.label)}on(e,f){this.h[e]=f}popUpContextMenu(){}}};function ry(e){return globalThis.__gates[e]===!0}function B$(){return ry("1109029378")}var N$=1,P$=null,U=0;function WAi(e){if(!N$)return;e?.interaction&&(P$=Date.now())}var Y9=null,Z9=null,FQa=!1,$9=!1;function zji(){return{label:B$()?"usage"+U:"menu"}}function zQa(e){return e.label}function RQa(){if(!Y9||Y9.isDestroyed())return;if(B$()){FQa=!0,Y9.setContextMenu(null),$9=!1;return}let e=zji();$9&&Z9&&zQa(e)===zQa(Z9)||(Z9=e,Y9.setContextMenu(Z9),$9=!0)}function kZa(){return!1}var A=0;function qQa(){A++}function GQa(){Y9=new a.Tray(),Z9=zji(),Y9.on("click",(()=>{kZa()||qQa()})),Y9.on("right-click",(()=>{B$()&&WAi({invalidateInFlight:!1,interaction:!0}),Y9?.popUpContextMenu(Z9)})),B$()||(Y9.setContextMenu(Z9),$9=!0)}module.exports={run(){GQa(),U=1,RQa(),Y9.h.click();return{menus:Y9.calls,trayOpened:P$!==null,activated:A}}};' \
		> "$main_js"
}

#
# @brief Claude 7.37095.0の実際のバンドルから切り出したトレイのコードを書く
# @global main_js 書き出し先のindex.js (参照のみ)
#
# /tmp/opencode/probe-7.37095.0のindex.chunk-CJYydDZ_.jsから、
# トレイに関係する関数をそのまま切り出して連結したもの
# Windows専用の固定GUIDの再試行 (Dkc、Okc)、種類とテーマの選択 (wkc、cMc)、
# ライフサイクル (aMc、lMc、nMc)、利用状況の旗 (q7、HUa) を含む
# 実体を保持する変数はY9で、Okcの中のlet iとlet aは実体ではない
#
write_7_37095_0_tray_fixture() {
	printf '%s' \
		'var Tkc="6f0b7a52-3c1d-4e8a-9b47-d25e81c0a3f6",Ekc=26100,Y9=null,X9=null;function Dkc(){if(!u.app.isPackaged||!u.app.hasSingleInstanceLock()||process.env.CLAUDE_USER_DATA_DIR||q().type==="3p"||nM("trayIconIdDisabledLatched"))return;let e=nVe()??u.app.getPath("userData");return Lla(`${ua()??""}|${e}`.toLowerCase(),Tkc)}function Okc(e,t){let n=t?void 0:Dkc();if(n===void 0)return new u.Tray(e);let r=JBe(process.getSystemVersion());(r===null||r<Ekc)&&new u.Tray(e,n).destroy();let i=new u.Tray(e,n);if(i.getBounds().width>0)return i;let a=new u.Tray(e);return a.getBounds().width===0?(a.destroy(),i):(i.destroy(),N.warn("Windows refused the tray icon'"'"'s fixed id; using none"),a)}function wkc({flavor:e,safeIcon:t,theme:n,taskbarIsDark:r,linuxFlavor:i}){switch(e){case"ico":return!t&&(r()??n.shouldUseDarkColorsForSystemIntegratedUI)?"Tray-Win32-Dark.ico":"Tray-Win32.ico";case"template-image":return"TrayIconTemplate.png";case"png":return t||i()==="gnome"||n.shouldUseDarkColors?"TrayIconLinux-Dark.png":"TrayIconLinux.png"}}function cMc(e){return wkc({flavor:"ico",safeIcon:e,theme:u.nativeTheme,taskbarIsDark:EEo,linuxFlavor:dqt})}function aMc(){let e=Error.stackTraceLimit;Error.stackTraceLimit=50;let t=Y9;try{lMc(!1)}catch(e){oMc(e);try{Y9&&Y9!==t&&!Y9.isDestroyed()&&(Y9.destroy(),Y9=null,X9=null),lMc(!0)}catch{if(Y9&&Y9!==t){try{Y9.isDestroyed()||Y9.destroy()}catch{}Y9=null,X9=null}}}finally{Error.stackTraceLimit=e}}function lMc(e){using t=Qr("os:tray");if(!u.app.isReady())return;let r=tp("menuBarEnabled")&&!e_.active(),i=n.default.join(cMr(),cMc(e));if(!r){Y9&&!Y9.isDestroyed()&&(Q9=[],$9=!1,Y9.destroy()),Y9=null,X9=null,VUa();return}if(Y9&&!Y9.isDestroyed()){i!==X9&&(Y9.setImage(jkc()??u.nativeImage.createFromPath(i)),X9=i);return}Q9=[],$9=!1;let a=!tMc;Y9=Okc(u.nativeImage.createFromPath(i),e),Y9.setToolTip(u.app.getName()),X9=i,tMc=!0,$jc=!1,Z9=Mec(),Akc((e=>{!Y9||Y9.isDestroyed()||(Y9.setImage(e?.image??u.nativeImage.createFromPath(X9??i)),Y9.setToolTip(e?.tooltip??u.app.getName()))})),Y9.on("click",(()=>{Mkc()||dMc()})),Y9.on("right-click",(()=>{q7()&&HUa({invalidateInFlight:!1,interaction:!0}),y9s(),($jc||!Z9)&&(Z9=Mec(),$jc=!1),Q9=[Z9],Y9?.popUpContextMenu(Z9)})),q7()||(Y9.setContextMenu(Z9),$9=!0),q7()?BUa():VUa(),uMc()&&a&&Y9.displayBalloon({iconType:"info",title:G().formatMessage({defaultMessage:"Claude runs in the system tray",id:"QlSoWmoIH3"}),content:G().formatMessage({defaultMessage:"Claude runs in the background even when you close the window. Click the Claude icon in the system tray to reopen the app, or right-click to quit.",id:"pYqTQaQNu2"})})}function nMc(){if(!Y9||Y9.isDestroyed())return;if(q7()){$jc=!0,Y9.setContextMenu(null),$9=!1;return}let e=Mec();$9&&Z9&&rMc(e)===rMc(Z9)||(Z9&&(Q9.push(Z9),Q9.length>eMc&&Q9.shift()),Z9=e,Y9.setContextMenu(Z9),$9=!0)}function q7(){return Y("1109029378")}function HUa(e){if(e?.interaction&&(fX=!1,pX=!1),!uX)return;e?.interaction&&(mUa=Date.now(),dX=mUa,IUa(),jUa());let t=e?.invalidateInFlight??!0;t&&hX++,EUa({queueIfInFlight:t,skipSpend:e?.skipSpend})}rp.on("menuBarEnabled",(()=>{aMc()})),u.app.once("quit",(()=>{Y9&&!Y9.isDestroyed()&&Y9.destroy()}));' \
		> "$main_js"
}

#
# @brief 18.35363.2の形 (clickをヘルパーへ移した形) の固定データを書く
# @global main_js 書き出し先のindex.js (参照のみ)
# @note 上流のdjlをそのまま写した形のヘルパーと、その呼び出しを持つ
#       ヘルパーの判定が真ならr()、偽ならコールバックt()が呼ばれる
#       判定はTRAY_CLICK_BRANCH=rで真にする
#
write_helper_click_fixture() {
	local fixture helper='function djl(e,t){let n=-1/0,r=()=>{n=performance.now(),qQa(),Ola("tray_click")};e.on("click",(()=>{(kZa()||performance.now()-n<5)&&j7c()?r():t()})),e.on("double-click",(()=>{j7c()&&r()}))}function j7c(){return!0}function Ola(){}'
	write_usage_gate_fixture
	fixture=$(<"$main_js")
	fixture=${fixture/'function kZa(){return!1}'/'function kZa(){return globalThis.__r===!0}'}
	fixture=${fixture/'Y9.on("click",(()=>{kZa()||qQa()})),'/'djl(Y9,(()=>{qQa()})),'}
	printf '%s%s' "$fixture" "$helper" > "$main_js"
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

@test "linux tray menu: gated menu sites and click handler are patched" {
	write_usage_gate_fixture
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'Found tray usage-menu gate: B$ (tray: Y9)'* ]]
	[[ $output == *'Kept tray context menu attached on Linux'* ]]
	[[ $output == *'Tray left-click records tray open on Linux'* ]]
	[[ $output == *'Patched tray usage menu for the Linux context menu'* ]]
	grep -qF 'if(process.platform!=="linux"&&B$()){FQa=!0,Y9.setContextMenu(null)' \
		"$main_js"
	grep -qF ',process.platform!=="linux"&&B$()||(Y9.setContextMenu(Z9)' \
		"$main_js"
	grep -qF 'Y9.on("click",(()=>{process.platform==="linux"&&B$()&&WAi({invalidateInFlight:!1,interaction:!0});kZa()||qQa()}))' \
		"$main_js"
	grep -qF 'function B$(){return ry("1109029378")}' "$main_js"
}

@test "linux tray menu: Linux keeps usage rows and left-click records tray open" {
	write_usage_gate_fixture
	# パッチ前は、制御が有効だとLinuxにメニューが残らない
	run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["null"],"trayOpened":false,"activated":1}' ]]
	patch_tray_linux_context_menu >/dev/null
	run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["usage0","usage1"],"trayOpened":true,"activated":1}' ]]
	run run_usage_gate_fixture linux off
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["menu"],"trayOpened":false,"activated":1}' ]]
	run run_usage_gate_fixture win32
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["null"],"trayOpened":false,"activated":1}' ]]
}

@test "linux tray menu: rerun is idempotent" {
	write_usage_gate_fixture
	patch_tray_linux_context_menu >/dev/null
	local before
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'context menu already kept on Linux (idempotent)'* ]]
	[[ $output == *'already records tray open on Linux (idempotent)'* ]]
	local after
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "linux tray menu: spaced, multi-line bundle is patched once" {
	write_usage_gate_fixture
	sed -i \
		-e 's/if(B\$()){FQa=!0,Y9.setContextMenu(null)/if (B$ ()) {\n\t\tFQa = !0, Y9\n\t\t\t.setContextMenu (null)/' \
		-e 's/Y9\.on("click",(()=>{/Y9\n\t.on ("click", (() => {\n\t\t/' \
		-e 's/Y9\.on("right-click",(()=>{B\$()&&WAi({invalidateInFlight:!1,interaction:!0})/Y9.on ("right-click", (() => {\n\t\tB$ () \&\& WAi ({ invalidateInFlight: !1,\n\t\t\tinteraction: !0 })/' \
		-e 's/B\$()||(Y9\.setContextMenu(Z9)/B$ ()\n\t|| (Y9 . setContextMenu (Z9)/' \
		"$main_js"
	[[ $(grep -c . "$main_js") -eq 8 ]]
	run run_usage_gate_fixture linux
	[[ $output == '{"menus":["null"],"trayOpened":false,"activated":1}' ]]
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'Patched tray usage menu for the Linux context menu'* ]]
	grep -qF 'WAi({invalidateInFlight:!1,interaction:!0});' "$main_js"
	run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["usage0","usage1"],"trayOpened":true,"activated":1}' ]]
	run run_usage_gate_fixture win32
	[[ $output == '{"menus":["null"],"trayOpened":false,"activated":1}' ]]
	local before after
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'(idempotent)'*'(idempotent)'* ]]
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "linux tray menu: missing gated clear or attach warns and leaves bytes unchanged" {
	local label found before
	for label in clear attach; do
		if [[ $label == clear ]]; then
			write_latest_tray_fixture
			found='found 0 and 1'
		else
			write_usage_gate_fixture
			sed -i 's/B\$()||(Y9\.setContextMenu(Z9),\$9=!0)/Y9.setContextMenu(Z9)/' \
				"$main_js"
			found='found 1 and 0'
		fi
		before=$(sha256sum "$main_js" | cut -d' ' -f1)
		run patch_tray_linux_context_menu
		if [[ $status -ne 1 ||
			$output != *'WARNING'*"$found"*'patch not applied'* ||
			$output == *'Patched tray usage menu'* ||
			$(sha256sum "$main_js" | cut -d' ' -f1) != "$before" ]]; then
			echo "case: missing gated $label: $output"
			return 1
		fi
	done
}

@test "linux tray menu: unrelated Linux check in click handler is not taken as patched" {
	write_usage_gate_fixture
	sed -i 's/Y9\.on("click",(()=>{kZa()/Y9.on("click",(()=>{process.platform==="linux"\&\&kZa(),kZa()/' \
		"$main_js"
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'Tray left-click records tray open on Linux'* ]]
	run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["usage0","usage1"],"trayOpened":true,"activated":1}' ]]
}

@test "linux tray menu: click handler starting with a statement stays valid" {
	write_usage_gate_fixture
	sed -i 's/Y9\.on("click",(()=>{kZa()||qQa()}))/Y9.on("click",(()=>{if(kZa())return;qQa()}))/' \
		"$main_js"
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'Tray left-click records tray open on Linux'* ]]
	grep -qF 'interaction:!0});if(kZa())return;qQa()}))' "$main_js"
	run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["usage0","usage1"],"trayOpened":true,"activated":1}' ]]
}

@test "linux tray menu: bundle patched with the old comma form is not patched twice" {
	write_usage_gate_fixture
	patch_tray_linux_context_menu >/dev/null
	sed -i 's/interaction:!0});kZa()||qQa()/interaction:!0}),kZa()||qQa()/' \
		"$main_js"
	grep -qF 'interaction:!0}),kZa()||qQa()}))' "$main_js"
	local before after
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "linux tray menu: unknown click handler fails atomically without half-applying" {
	write_usage_gate_fixture
	sed -i 's/Y9\.on("click",(()=>{kZa()||qQa()})),//' "$main_js"
	sed -i 's/Y9\.h\.click()/0/' "$main_js"
	local before after
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_linux_context_menu
	[[ $status -eq 1 ]]
	[[ $output != *'Kept tray context menu attached on Linux'* ]]
	[[ $output != *'Patched tray usage menu'* ]]
	[[ $output == *'WARNING'*"found 0 and 1"*'usage poll stays paused'* ]]
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
	[[ $(ls -A "$TEST_TMP") == 'index.js' ]]
	run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["null"],"trayOpened":false,"activated":0}' ]]
}

@test "18.x click helper: recording lands at the start of the helper click handler" {
	write_helper_click_fixture
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'Found tray usage-menu gate: B$ (tray: Y9)'* ]]
	[[ $output == *'Kept tray context menu attached on Linux'* ]]
	[[ $output == *'Tray left-click records tray open on Linux'*'in click helper djl'* ]]
	[[ $output == *'Patched tray usage menu for the Linux context menu'* ]]
	grep -qF 'e.on("click",(()=>{process.platform==="linux"&&B$()&&WAi({invalidateInFlight:!1,interaction:!0});(kZa()||performance.now()-n<5)&&j7c()?r():t()}))' \
		"$main_js"
	grep -qF 'djl(Y9,(()=>{qQa()})),Y9.on("right-click",' "$main_js"
	grep -qF 'e.on("double-click",(()=>{j7c()&&r()}))' "$main_js"
	[[ $(grep -oF 'interaction:!0' "$main_js" | wc -l) -eq 2 ]]
}

@test "18.x click helper: both helper branches record on Linux only" {
	write_helper_click_fixture
	# パッチ前は、どちらの分岐もトレイを開いたことを記録しない
	run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["null"],"trayOpened":false,"activated":1}' ]]
	TRAY_CLICK_BRANCH=r run run_usage_gate_fixture linux
	[[ $status -eq 0 ]]
	[[ $output == '{"menus":["null"],"trayOpened":false,"activated":1}' ]]
	patch_tray_linux_context_menu >/dev/null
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
}

@test "18.x click helper: rerun is idempotent" {
	write_helper_click_fixture
	patch_tray_linux_context_menu >/dev/null
	local before after
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'context menu already kept on Linux (idempotent)'* ]]
	[[ $output == *'already records tray open on Linux (idempotent)'* ]]
	[[ $output != *'Patched tray usage menu'* ]]
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "18.x click helper: spaced, multi-line helper is patched once" {
	write_helper_click_fixture
	sed -i \
		-e 's/djl(Y9,(()=>{qQa()})),/djl (Y9,\n\t(() => {\n\t\tqQa ()\n\t})),\n\t/' \
		-e 's/function djl(e,t){let n=-1\/0,/function djl (e, t)\n{\n\tlet n = -1\/0,/' \
		-e 's/;e\.on("click",(()=>{/;\n\te\n\t.on ("click", (() => {\n\t\t/' \
		"$main_js"
	[[ $(grep -c . "$main_js") -gt 8 ]]
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'in click helper djl'* ]]
	TRAY_CLICK_BRANCH=r run run_usage_gate_fixture linux
	[[ $output == '{"menus":["usage0","usage1"],"trayOpened":true,"activated":1}' ]]
	local before after
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'(idempotent)'*'(idempotent)'* ]]
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "18.x click helper: menu part applied earlier, only the click is added" {
	write_helper_click_fixture
	patch_tray_linux_context_menu >/dev/null
	sed -i 's/process\.platform==="linux"&&B\$()&&WAi({invalidateInFlight:!1,interaction:!0});//' "$main_js"
	[[ $(grep -oF 'interaction:!0' "$main_js" | wc -l) -eq 1 ]]
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'Tray left-click records tray open on Linux'* ]]
	[[ $(grep -oF 'process.platform!=="linux"&&B$()' "$main_js" | wc -l) -eq 2 ]]
	[[ $(grep -oF 'interaction:!0' "$main_js" | wc -l) -eq 2 ]]
	run run_usage_gate_fixture linux
	[[ $output == '{"menus":["usage0","usage1"],"trayOpened":true,"activated":1}' ]]
}

@test "18.x click helper: an unresolvable helper click handler fails atomically" {
	local label found fixture before
	local -a cases=(
		'missing helper definition'
		'helper without a click registration'
		'duplicate helper definition'
		'two click registrations in the helper'
		'click registration after the helper body'
	)
	for label in "${cases[@]}"; do
		write_helper_click_fixture
		fixture=$(<"$main_js")
		found='found 0 and 1'
		case $label in
		'missing helper definition')
			fixture=${fixture/'function djl(e,t){'/'function djl_gone(e,t){'}
			;;
		'helper without a click registration')
			fixture=${fixture/'e.on("click",'/'e.on("tap",'}
			;;
		'duplicate helper definition')
			fixture+='function djl(a,b){a.on("click",(()=>{b()}))}'
			;;
		'two click registrations in the helper')
			fixture=${fixture/'e.on("double-click",'/'e.on("click",(()=>{t()})),e.on("double-click",'}
			found='found 2 and 1'
			;;
		'click registration after the helper body')
			fixture=${fixture/'e.on("click",'/'e.on("tap",'}
			fixture=${fixture/'}function j7c(){'/'}var zz=e=>{e.on("click",(()=>{Ola()}))};function j7c(){'}
			;;
		esac
		printf '%s' "$fixture" > "$main_js"
		before=$(sha256sum "$main_js" | cut -d' ' -f1)
		run patch_tray_linux_context_menu
		if [[ $status -ne 1 ||
			$output != *'WARNING'*'(helper form)'*"$found"*'usage poll stays paused'* ||
			$output == *'Kept tray context menu attached on Linux'* ||
			$output == *'Patched tray usage menu'* ||
			$(sha256sum "$main_js" | cut -d' ' -f1) != "$before" ||
			$(ls -A "$TEST_TMP") != 'index.js' ]]; then
			echo "case: $label: $output"
			return 1
		fi
	done
}

@test "18.x click helper: the patched bundle keeps its file mode" {
	write_helper_click_fixture
	chmod 0644 "$main_js"
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $(stat -c %a "$main_js") == 644 ]]
	[[ $(ls -A "$TEST_TMP") == 'index.js' ]]
}

@test "18.x click helper: missing right-click tray-open call fails atomically" {
	write_helper_click_fixture
	sed -i 's/B\$()&&WAi({invalidateInFlight:!1,interaction:!0}),//' "$main_js"
	local before after
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_linux_context_menu
	[[ $status -eq 1 ]]
	[[ $output == *'WARNING'*'found 1 and 0'*'usage poll stays paused'* ]]
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "latest tray: wrapped settings callback is resolved" {
	write_latest_tray_fixture
	run patch_tray_menu_handler
	[[ $status -eq 0 ]]
	[[ $output == *'updater already updates in place'* ]]
	run grep -qF 'I3r._running' "$main_js"
	[[ $status -eq 1 ]]
}

@test "latest tray: existing in-place update is not reinjected" {
	write_latest_tray_fixture
	local before
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_inplace_update
	[[ $status -eq 0 ]]
	[[ $output == *'already has an in-place setImage path'* ]]
	local after
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "latest tray: literal flavor switch selects PNG and the upstream theme ternary is recognised" {
	write_latest_tray_fixture
	run patch_tray_icon_selection
	[[ $status -eq 0 ]]
	grep -qF 'switch(process.platform==="win32"?"ico":"png")' "$main_js"
	[[ $output == *'already handles Linux theme'* ]]
	[[ $output != *'WARNING'* ]]
	grep -qF '?"TrayIconLinux-Dark.png":"TrayIconLinux.png"' "$main_js"
}

@test "latest tray: icon switch patch is idempotent and reports already patched" {
	write_latest_tray_fixture
	patch_tray_icon_selection >/dev/null
	local before
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_icon_selection
	[[ $status -eq 0 ]]
	[[ $output == *'already uses PNG on Linux'* ]]
	[[ $output == *'already handles Linux theme'* ]]
	local after
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "legacy shape: TrayIconTemplate assignment gains dark variant" {
	write_legacy_tray_fixture
	run patch_tray_icon_selection
	[[ $status -eq 0 ]]
	[[ $output == *'Patched tray icon selection for Linux theme support'* ]]
	grep -qF 'X=o.nativeTheme.shouldUseDarkColors?"TrayIconTemplate-Dark.png":"TrayIconTemplate.png"' \
		"$main_js"
}

@test "legacy shape: rerun distinguishes already-patched" {
	write_legacy_tray_fixture
	patch_tray_icon_selection >/dev/null
	local before
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_icon_selection
	[[ $status -eq 0 ]]
	[[ $output == *'already patched'* ]]
	[[ $output != *'WARNING'* ]]
	local after
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "anchor miss: warns on stderr and leaves bytes unchanged" {
	write_anchor_miss_fixture
	local before
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_icon_selection
	[[ $status -eq 0 ]]
	[[ $output == *'WARNING'*'theme-selection anchor not found'* ]]
	local after
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "7.37095.0: tray owner is the lifecycle variable, not Okc's locals" {
	write_7_37095_0_tray_fixture
	run _resolve_tray_owner_var
	[[ $status -eq 0 ]]
	[[ $output == 'Y9' ]]
}

@test "7.37095.0: owner resolution refuses Okc's retry locals" {
	printf '%s' \
		'function Okc(e,t){let n=t?void 0:Dkc();if(n===void 0)return new u.Tray(e);let r=JBe(process.getSystemVersion());(r===null||r<Ekc)&&new u.Tray(e,n).destroy();let i=new u.Tray(e,n);if(i.getBounds().width>0)return i;let a=new u.Tray(e);return a.getBounds().width===0?(a.destroy(),i):(i.destroy(),a)}' \
		> "$main_js"
	run _resolve_tray_owner_var
	[[ $status -eq 1 ]]
	[[ -z $output ]]
}

@test "7.37095.0: menu and in-place patches are no-ops on aMc" {
	write_7_37095_0_tray_fixture
	local before
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_menu_handler
	[[ $status -eq 0 ]]
	[[ $output == *'Found tray function: aMc'* ]]
	[[ $output == *'Found tray variable: Y9'* ]]
	[[ $output == *'updates in place'* ]]
	run patch_tray_inplace_update
	[[ $status -eq 0 ]]
	[[ $output == *'already has an in-place setImage path'* ]]
	local after
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
	run grep -qF 'async function aMc' "$main_js"
	[[ $status -eq 1 ]]
	run grep -qF 'aMc._running' "$main_js"
	[[ $status -eq 1 ]]
}

@test "7.37095.0: flavor, fixed-GUID gate, and theme anchor are handled" {
	write_7_37095_0_tray_fixture
	run patch_tray_icon_selection
	[[ $status -eq 0 ]]
	[[ $output == *'Patched tray icon flavor to use PNG on Linux'* ]]
	[[ $output == *'fixed-GUID tray retry now short-circuits on Linux'* ]]
	[[ $output == *'already handles Linux theme'* ]]
	[[ $output != *'WARNING'* ]]
	grep -qF '{flavor:process.platform==="win32"?"ico":"png",safeIcon:' "$main_js"
	grep -qF 'process.platform!=="win32"||nM("trayIconIdDisabledLatched")' "$main_js"
	grep -qF 'case"png":return t||i()==="gnome"||n.shouldUseDarkColors?' "$main_js"
	local before after
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_icon_selection
	[[ $status -eq 0 ]]
	[[ $output == *'flavor already selects PNG on Linux'* ]]
	[[ $output == *'already skipped on Linux'* ]]
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

@test "7.37095.0: gated menu clear, attach, and click are patched once" {
	write_7_37095_0_tray_fixture
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'Found tray usage-menu gate: q7 (tray: Y9)'* ]]
	[[ $output == *'Kept tray context menu attached on Linux'* ]]
	[[ $output == *'Tray left-click records tray open on Linux'* ]]
	grep -qF 'if(process.platform!=="linux"&&q7()){$jc=!0,Y9.setContextMenu(null)' "$main_js"
	grep -qF ',process.platform!=="linux"&&q7()||(Y9.setContextMenu(Z9)' "$main_js"
	grep -qF 'Y9.on("click",(()=>{process.platform==="linux"&&q7()&&HUa({invalidateInFlight:!1,interaction:!0});Mkc()||dMc()}))' "$main_js"
	grep -qF 'function q7(){return Y("1109029378")}' "$main_js"
	local before after
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_tray_linux_context_menu
	[[ $status -eq 0 ]]
	[[ $output == *'context menu already kept on Linux (idempotent)'* ]]
	[[ $output == *'already records tray open on Linux (idempotent)'* ]]
	after=$(sha256sum "$main_js" | cut -d' ' -f1)
	[[ $before == "$after" ]]
}

# =============================================================================
# patch_menu_bar_default : menuBarEnabledが未設定ならトレイを有効にする
# =============================================================================

@test "menu bar default: upstream defaults map is a declared no-op" {
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/_common.sh
	source "$SCRIPT_DIR/../scripts/patches/_common.sh"
	local shape patch_noop_declared
	for shape in 'menuBarEnabled:!0' 'menuBarEnabled: !0'; do
		# 旧来の形が残っていても、既定値のマップがあれば書き換えない
		printf '%s' "var d={$shape};const a=Y(\"menuBarEnabled\");f(x,!!a)" > "$main_js"
		cp "$main_js" "$TEST_TMP/before.js"
		patch_noop_declared=''
		patch_menu_bar_default > "$TEST_TMP/out"
		if [[ $patch_noop_declared != 1 ]] ||
			! grep -qF 'already defaults to true upstream' "$TEST_TMP/out" ||
			! cmp "$main_js" "$TEST_TMP/before.js"; then
			echo "case: $shape: $(<"$TEST_TMP/out")"
			return 1
		fi
	done
}

@test "menu bar default: legacy coercion treats only an explicit false as off" {
	printf '%s' 'function run(Y){let r;const f=(x,v)=>{r=v};const a=Y("menuBarEnabled"),b=1;f(b, !!a );return r}' \
		> "$main_js"
	run patch_menu_bar_default
	[[ $status -eq 0 ]]
	[[ $output == *'Found menuBarEnabled variable: a'* ]]
	[[ $output == *'Patched menuBarEnabled to default to true'* ]]
	run node -e '
const run = new Function(require("fs").readFileSync(process.argv[1], "utf8") + ";return run")();
console.log([undefined, true, false].map((v) => run(() => v)).join());
' "$main_js"
	[[ $status -eq 0 ]]
	[[ $output == 'true,true,false' ]]

	# 再実行しても二重に書き換えない
	cp "$main_js" "$TEST_TMP/once.js"
	run patch_menu_bar_default
	[[ $status -eq 0 ]]
	cmp "$main_js" "$TEST_TMP/once.js"
}

@test "menu bar default: unknown shapes leave bytes unchanged and say so" {
	# 3つ組 : ケース名、固定データ、期待する診断
	local -a cases=(
		'no local declaration' 'var a=1;f(x,!!a)'
		'Could not extract menuBarEnabled variable name'
		'declaration without the coercion' 'const a=Y("menuBarEnabled");f(x,a)'
		'WARNING: menuBarEnabled neither carries the legacy'
		'default flipped to off' 'var d={menuBarEnabled:!1};'
		'Could not extract menuBarEnabled variable name'
	)
	local i
	for (( i = 0; i < ${#cases[@]}; i += 3 )); do
		printf '%s' "${cases[i + 1]}" > "$main_js"
		cp "$main_js" "$TEST_TMP/before.js"
		run patch_menu_bar_default
		if [[ $status -ne 0 || $output != *"${cases[i + 2]}"* ]] ||
			! cmp "$main_js" "$TEST_TMP/before.js"; then
			echo "case: ${cases[i]}: $output"
			return 1
		fi
	done
}
