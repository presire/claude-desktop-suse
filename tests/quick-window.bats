#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # JavaScriptは文字列リテラルとして渡す、Batsはテストごとにサブシェルで動く
#
# @file quick-window.bats
# @brief クイックウィンドウのパッチ (scripts/patches/quick-window.sh) のテスト
#
# パッチ1はhide()の前にblur()を差し込み、パッチ2はQuick Entryの送信経路が
# メインウィンドウを表示することを構造から証明する
# アンカーの欠落・重複と、show()の条件の後戻りではビルドを失敗させる
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ
COMMON_SH="$SCRIPT_DIR/../scripts/patches/_common.sh"           # パッチ共通の補助関数
QW_SH="$SCRIPT_DIR/../scripts/patches/quick-window.sh"          # 検証対象のクイックウィンドウ向けパッチ

#
# @brief パッチ共通の補助関数とクイックウィンドウ向けパッチを読み込む
# @global BUNDLE_DIR アプリのバンドルを置くディレクトリ (本関数で設定する)
# @global project_root リポジトリのルート (本関数で設定する)
#
setup() {
	export HOME="$BATS_TEST_TMPDIR/home" XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run"
	export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache"
	export XDG_DATA_HOME="$HOME/.local/share" XDG_STATE_HOME="$HOME/.local/state"
	BUNDLE_DIR="$BATS_TEST_TMPDIR/bundle"
	mkdir -p "$BUNDLE_DIR"
	project_root="$SCRIPT_DIR/.."
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/_common.sh
	source "$COMMON_SH"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/quick-window.sh
	source "$QW_SH"
}

#
# @brief ビルドと同じacornの経路を通すため、acornを解決できる状態にする
# @global NODE_PATH リポジトリ直下のnode_modulesを候補に加える (本関数で設定する)
# @note skipはサブシェルでは効かないため、呼び出し側のシェルで直接実行する
#
require_acorn_path() {
	export NODE_PATH="${NODE_PATH:+$NODE_PATH:}$SCRIPT_DIR/../node_modules"
	node -e 'require("acorn")' 2>/dev/null ||
		skip 'acorn is not available (set NODE_PATH or install acorn@8.19.0 in the repository root)'
}

# 19.39161.7のQuick Entry契約を写した固定データ
# 公開はgetterのexportではなく依存注入の登録になり、添付送信の入口は
# 登録先の取得関数g2()から分割代入する
# QUICK_ENTRYタグとsetAlwaysOnTopの間には、現行pinと同じく別の呼び出しが挟まる
QW_DI_REG='m2({activateQuickEntryWindow:w2s,newChatBlockedBy:n2s,requestQuickWindowDismissWithPayload:j2s,showMainWindowForSend:x2s,stampSubmission:A2s});'
QW_DI='z7(Il.QUICK_ENTRY),Mvt(S7),S7.setAlwaysOnTop(!0,"pop-up-menu"),S7.webContents;N6()||S7.hide();
'"$QW_DI_REG"'
function b2s(e){Qz(),e.show(),e.focus()}
function x2s(){!V||V.isDestroyed()||b2s(V)}
function j2s(e,t,n,r=!1){r||x2s()}
async function vga({prompt:e,images:t,filePaths:r,chatId:a}){let{requestQuickWindowDismissWithPayload:o,showMainWindowForSend:s,stampSubmission:c}=g2(),l=c(),u=r.length>0;u&&s(),N.info("Quick entry submitted",{});o({},l,{},u)}'

@test "quick-window: a missing hide site or a duplicated tagged anchor fails closed" {
	local tagged='Il.QUICK_ENTRY),S7.setAlwaysOnTop(!0,"pop-up-menu");'
	# 3つ組: ケース名、mainのチャンクの内容、出力に含まれるはずの語句
	local -a cases=(
		'no hide site' "$tagged"
		'[FAIL] Expected exactly one unpatched quick window hide() site'
		'duplicated tagged anchor' "${tagged}${tagged}N6()||S7.hide();"
		'matched 2 sites'
	)
	main_js="$BUNDLE_DIR/index.chunk-main.js"
	local i
	for (( i = 0; i < ${#cases[@]}; i += 3 )); do
		printf '%s' "${cases[i + 1]}" > "$main_js"
		cp "$main_js" "$BATS_TEST_TMPDIR/main.before"
		run patch_quick_window
		if [[ $status -eq 0 || $output != *"${cases[i + 2]}"* ]] ||
			! cmp "$main_js" "$BATS_TEST_TMPDIR/main.before"; then
			echo "case: ${cases[i]}: $output"
			return 1
		fi
	done
}

#
# @brief 依存注入の固定データを書き込み、Part 2が指定の理由で失敗することを確かめる
# @param $1 mainのチャンクへ書き込む内容
# @param $2 出力に含まれるはずの失敗理由
#
assert_di_part2_fails() {
	main_js="$BUNDLE_DIR/index.chunk-main.js"
	printf '%s' "$1" > "$main_js"

	run patch_quick_window
	[[ $status -ne 0 ]]
	[[ $output == *'[FAIL] Quick window Part 2 could not be proven'* ]]
	[[ $output == *"$2"* ]]
}

@test "quick-window: 19.39161.7 injected registration is proven and the rerun is byte-identical" {
	require_acorn_path
	main_js="$BUNDLE_DIR/index.chunk-main.js"
	printf '%s' "$QW_DI" > "$main_js"

	run patch_quick_window
	[[ $status -eq 0 ]]
	[[ $output == *'Quick Entry contract verified'* ]]
	[[ $output == *'showMainWindowForSend -> x2s -> b2s(V).show()'* ]]
	[[ $output == *'j2s -> x2s'* ]]
	grep -qF 'S7.blur(),S7.hide()' "$main_js"
	cp "$main_js" "$BATS_TEST_TMPDIR/main.first"

	run patch_quick_window
	[[ $status -eq 0 ]]
	[[ $output == *'Quick Entry contract verified'* ]]
	cmp "$main_js" "$BATS_TEST_TMPDIR/main.first"
}

@test "quick-window: a focus-gated or unregistered show function fails Part 2" {
	require_acorn_path
	echo 'case: focus-gated show function'
	assert_di_part2_fails "${QW_DI/b2s(V)\}/V.isFocused()\&\&b2s(V)\}}" \
		'x2s is focus-gated'
	echo 'case: destructuring without a registration'
	assert_di_part2_fails "${QW_DI/"$QW_DI_REG"/}" \
		'showMainWindowForSend export pair count=0'
}
