#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # JavaScriptのfixture文字列、テストごとのサブシェル内のローカル変数
#
# @file resolve-main-js.bats
# @brief コード分割されたメインプロセスのチャンク解決と、上流の前提を検知するtripwireを検証する
#
# 対象はscripts/patches/_common.shの_resolve_main_js、MB-1・FM-1・ORG-1・CC-1の
# 検知用の仕掛け (tripwire)、およびscripts/patches/exit-accelerator.shのパッチである
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"
COMMON_SH="$SCRIPT_DIR/../scripts/patches/_common.sh"
PATCH_DIR="$SCRIPT_DIR/../scripts/patches"

#
# @brief テストごとの一時ディレクトリとビルドディレクトリを作成し、解決処理を読み込む
# @global TEST_TMP (本関数で設定する) テスト専用ディレクトリ
# @global BUILD_DIR (本関数で設定する) app.asar.contents/.vite/buildのパス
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
	BUILD_DIR="$TEST_TMP/app.asar.contents/.vite/build"
	mkdir -p "$BUILD_DIR"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/_common.sh
	source "$COMMON_SH"
}

#
# @brief テスト専用ディレクトリを削除する
# @return 常に0 (後片付けの失敗でテスト結果を変えない)
#
teardown() {
	if [[ -n "${TEST_TMP:-}" && -d "$TEST_TMP" ]]; then
		rm -rf "$TEST_TMP"
	fi
}

#
# @brief スタブのindex.jsを書き出し、そのパスを出力する
# @param $1 書き出す内容
# @stdout 書き出したindex.jsのパス
#
write_stub() {
	local content="$1"
	printf '%s\n' "$content" > "$BUILD_DIR/index.js"
	printf '%s\n' "$BUILD_DIR/index.js"
}

#
# @brief チャンクファイルを書き出し、そのパスを出力する
# @param $1 ファイル名
# @param $2 書き出す内容
# @stdout 書き出したチャンクのパス
#
write_chunk() {
	local name="$1"
	local content="$2"
	printf '%s\n' "$content" > "$BUILD_DIR/$name"
	printf '%s\n' "$BUILD_DIR/$name"
}

# =============================================================================
# _resolve_main_js: コード分割されたスタブからチャンクを解決する
# =============================================================================

@test "split: multiple startup chunks resolve the unique application chunk" {
	local stub
	stub=$(write_stub 'require("./index.chunk-runtime.js");require("./index.chunk-main.js");')
	write_chunk "index.chunk-runtime.js" \
		'Object.defineProperty(exports,"a",{get:function(){return helper}});'
	local main
	main=$(write_chunk "index.chunk-main.js" \
		'var settings={menuBarEnabled:!0};var tray=new e.Tray(icon);')
	local resolved
	resolved=$(_resolve_main_js "$stub") || return 1
	[[ "$resolved" == "$main" ]]
}

# =============================================================================
# _resolve_main_js: エラーと、判断に迷ったら処理を止める例
# =============================================================================

@test "error: multiple application chunk candidates returns 1" {
	local stub
	stub=$(write_stub 'require("./index.chunk-first.js");require("./index.chunk-second.js");')
	write_chunk "index.chunk-first.js" 'menuBarEnabled:!0;'
	write_chunk "index.chunk-second.js" 'menuBarEnabled:!1;'
	run _resolve_main_js "$stub"
	[[ "$status" -eq 1 ]]
	[[ "$output" == *"multiple"* ]]
}

@test "error: a missing secondary startup chunk returns 1" {
	local stub
	stub=$(write_stub 'require("./index.chunk-runtime.js");require("./index.chunk-main.js");')
	write_chunk "index.chunk-main.js" 'menuBarEnabled:!0;'
	run _resolve_main_js "$stub"
	[[ "$status" -eq 1 ]]
	[[ "$output" == *"not found"* ]]
}

@test "error: unsafe chunk references fail without falling back to legacy" {
	local -a labels=('path traversal' 'embedded slash' 'mixed safe and unsafe' 'empty hash part')
	local -a stubs=(
		'require("./index.chunk-../../etc/passwd");'
		'require("./index.chunk-foo/bar.js");'
		'require("./index.chunk-safe.js");require("./index.chunk-../bad.js");'
		'require("./index.chunk-.js");'
	)
	local i stub
	for i in "${!labels[@]}"; do
		BUILD_DIR="$TEST_TMP/unsafe-$i"
		mkdir -p "$BUILD_DIR"
		stub=$(write_stub "${stubs[i]}")
		run _resolve_main_js "$stub"
		[[ $status -eq 1 &&
			$output == *"malformed/unsafe"* &&
			$output != *"$BUILD_DIR/index.js"* ]] || {
			echo "case: ${labels[i]}"
			echo "$output"
			return 1
		}
	done
}

# =============================================================================
# _check_mb1_tripwire: MB-1の検知
# =============================================================================

@test "mb1: accepts menuBarEnabled:!0 and rejects a missing anchor" {
	local -a contents=(
		'var e=require("electron");menuBarEnabled:!0;'
		'var settings={menuBarEnabled: !0};'
	)
	local content stub
	for content in "${contents[@]}"; do
		stub=$(write_stub "$content")
		run _check_mb1_tripwire "$stub"
		if [[ $status -ne 0 ]]; then
			echo "case: $content"
			return 1
		fi
	done

	stub=$(write_stub 'var e=require("electron");menuBarEnabled:!1;')
	run _check_mb1_tripwire "$stub"
	[[ "$status" -eq 1 ]]
}

# =============================================================================
# _check_file_manager_tripwire: FM-1の検知
# =============================================================================

#
# @brief 5.11492.5のファイルマネージャー項目の書き出し処理を模したチャンクを書き出す
# @stdout 書き出したチャンクのパス
#
write_fm1_chunk() {
	local js='const oXo="X-Claude-Generated=true";'
	js+='function a(e){return n.join(e,"nautilus/scripts")}'
	js+='function b(e){return n.join(e,"kio/servicemenus")}'
	js+='function c(e){return n.join(e,"kservices5/ServiceMenus")}'
	js+='function _Xo(e){return["#!/bin/sh",`# ${oXo}`,`[ -x ${hXo(e)} ] || exit 0`].join(`\n`)}'
	js+='function d(e,t){return[`Name=${t.name}`,`Icon=${n.default.basename(e)}`].join(`\n`)}'
	write_chunk 'index.chunk-fm1.js' "$js"
}

@test "fm1: accepts the writer shape and names each missing element" {
	local chunk
	chunk=$(write_fm1_chunk)
	run _check_file_manager_tripwire "$chunk"
	[[ $status -eq 0 && -z $output ]] || {
		echo 'case: 5.11492.5'
		echo "$output"
		return 1
	}

	chunk=$(write_fm1_chunk)
	sed -i 's/Icon=\${n.default.basename(e)}/Icon=${ n.default.basename( e ) }/' "$chunk"
	grep -qF 'Icon=${ n.default.basename( e ) }' "$chunk"
	run _check_file_manager_tripwire "$chunk"
	[[ $status -eq 0 ]] || {
		echo 'case: spaced Icon'
		echo "$output"
		return 1
	}

	local -a removals=(
		's/X-Claude-Generated=true/X-Claude-Other=true/'
		's#nautilus/scripts#nautilus/actions#'
		's#kio/servicemenus#kio/menus#'
		's#kservices5/ServiceMenus#kservices6/Menus#'
		's/Icon=\${n.default.basename(e)}/Icon=claude/'
		's/ || exit 0/ || exit 1/'
	)
	local -a labels=(
		'marker X-Claude-Generated=true'
		'nautilus/scripts location'
		'kio/servicemenus location'
		'kservices5/ServiceMenus location'
		'Icon=<basename of execPath>'
		'script guard'
	)
	local i
	for i in "${!removals[@]}"; do
		chunk=$(write_fm1_chunk)
		sed -i "${removals[i]}" "$chunk"
		run _check_file_manager_tripwire "$chunk"
		[[ $status -eq 1 && $output == *"Tripwire (FM-1): ${labels[i]}"* ]] || {
			echo "case: ${labels[i]}"
			echo "$output"
			return 1
		}
	done
}

# =============================================================================
# _check_org_plugins_tripwire: ORG-1の検知
# =============================================================================

@test "org-plugins tripwire: accepts valid upstream linux cases" {
	local -a labels chunks
	labels=(
		'double-quoted'
		'backticked'
		'single-quoted'
		'whitespace'
		'separate lines'
		'nested braces'
	)
	chunks=(
		'function eSr(){switch(process.platform){case"darwin":return"/Library/Application Support/Claude/org-plugins";case"win32":return(0,n.join)("C:\\Program Files","Claude","org-plugins");case"linux":return"/etc/claude-desktop/org-plugins";default:return null}}'
		'switch(process.platform){case`linux`:return`/etc/claude-desktop/org-plugins`;default:return null}'
		"switch(process.platform){case'linux':return'/etc/claude-desktop/org-plugins';default:return null}"
		'switch ( process . platform ) { case "linux" : return "/etc/claude-desktop/org-plugins" ; default : return null}'
		$'switch (process.platform) {\n  case "darwin":\n    return "/Library/Application Support/Claude/org-plugins";\n  case "linux":\n    return "/etc/claude-desktop/org-plugins";\n  default:\n    return null;\n}'
		'switch(process.platform){case"darwin":{let e={a:{b:1}};return e}case"linux":return"/etc/claude-desktop/org-plugins";default:return null}'
	)
	local i chunk
	for i in "${!labels[@]}"; do
		chunk=$(write_chunk 'index.chunk-org.js' "${chunks[$i]}")
		run _check_org_plugins_tripwire "$chunk"
		if [[ $status -ne 0 || -n $output ]]; then
			printf 'case: %s (status=%s)\n%s\n' "${labels[$i]}" "$status" "$output"
			return 1
		fi
	done
}

@test "org-plugins tripwire: rejects missing or fake linux cases with a diagnostic" {
	local -a labels chunks
	labels=(
		'string inside a comment'
		'linux case outside the switch body'
		'absent linux case'
		'legacy /etc/claude/org-plugins path'
		'settings-UI metadata alone'
	)
	chunks=(
		'/* case"linux":return"/etc/claude-desktop/org-plugins" */function eSr(){switch(process.platform){case"darwin":return"/Library/Application Support/Claude/org-plugins";default:return null}}'
		'switch(process.platform){case"darwin":return"/Library/Application Support/Claude/org-plugins";default:return null}function x(e){case"linux":return"/etc/claude-desktop/org-plugins"}'
		'case"win32":return(0,n.join)("C:\\Program Files","Claude","org-plugins");default:return null}}'
		'switch(process.platform){case"linux":return"/etc/claude/org-plugins";default:return null}'
		'n:"%ProgramFiles%\\Claude\\org-plugins",linux:"/etc/claude-desktop/org-plugins"}},egress:{}'
	)
	local i chunk
	for i in "${!labels[@]}"; do
		chunk=$(write_chunk 'index.chunk-org.js' "${chunks[$i]}")
		run _check_org_plugins_tripwire "$chunk"
		if [[ $status -ne 1 || $output != *'Tripwire (ORG-1)'* ||
			$output != *'/etc/claude-desktop/org-plugins'* ]]; then
			printf 'case: %s (status=%s)\n%s\n' "${labels[$i]}" "$status" "$output"
			return 1
		fi
	done
}

# =============================================================================
# _check_claude_code_tripwire: CC-1の検知
# =============================================================================

@test "claude-code tripwire: requires the linux branch of getHostPlatform" {
	local head='getHostPlatform(){let e=process.arch;if(process.platform==="darwin")return e==="arm64"?"darwin-arm64":"darwin-x64";'
	local linux='if(process.platform==="linux")return e==="arm64"?"linux-arm64":"linux-x64";'
	local tail='throw Error(`Unsupported platform: ${process.platform}`)}'
	local chunk

	chunk=$(write_chunk 'index.chunk-cc.js' "$head$linux$tail")
	run _check_claude_code_tripwire "$chunk"
	[[ $status -eq 0 && -z $output ]] || { printf '%s\n' "$output"; false; }

	# 分岐がgetHostPlatformの外にあるものは数えない
	chunk=$(write_chunk 'index.chunk-cc.js' \
		"$head${tail}function x(e){$linux}")
	run _check_claude_code_tripwire "$chunk"
	[[ $status -eq 1 && $output == *'Tripwire (CC-1)'* ]] ||
		{ printf '%s\n' "$output"; false; }
}

# =============================================================================
# _check_umber_finch_absent: 端末情報を収集するモジュールの再混入の検知
# =============================================================================

@test "umber-finch check: a module file, a caller or a native string stops the build" {
	local root="$TEST_TMP/contents"
	# 3つ組: ケース名、置くファイル、内容
	local -a cases=(
		'encrypted payload, by file name' resources/umber-finch.bin 'opaque'
		'caller' .vite/build/index.chunk-x.js 'request("umberFinch",{})'
		'endpoint' .vite/build/index.chunk-x.js '`/api/organizations/${o}/device_check_token`'
		'feature flag' .vite/build/index.chunk-x.js 'gate("4002574122")'
		'native binding' node_modules/n/n.node $'\x01src\\umber_finch\\mod.rs\x01'
	)
	local i file
	mkdir -p "$root/.vite/build"
	printf '%s' 'case"device_check_unavailable":return"tawny_finch",1400257412299' \
		> "$root/.vite/build/index.js"
	run _check_umber_finch_absent "$root"
	[[ $status -eq 0 && -z $output ]] || { echo "clean tree: $output"; return 1; }

	for (( i = 0; i < ${#cases[@]}; i += 3 )); do
		file="$root/${cases[i + 1]}"
		mkdir -p "$(dirname "$file")"
		printf '%s' "${cases[i + 2]}" > "$file"
		run _check_umber_finch_absent "$root"
		[[ $status -eq 1 && $output == *"$file"* ]] \
			|| { echo "case: ${cases[i]}: $status: $output"; return 1; }
		rm -f "$file"
	done

	run _check_umber_finch_absent "$root/missing"
	[[ $status -eq 1 ]]

	# 一覧を取得できない場合は「不在」とみなさない
	find() { return 1; }
	run _check_umber_finch_absent "$root"
	[[ $status -eq 1 && $output == *'cannot list'* ]]
}

# =============================================================================
# patch_exit_accelerator: Exitメニューのショートカット
# =============================================================================

#
# @brief 2.37337.1の形のFileメニューとトレイメニューを出力する
# @stdout FileメニューとトレイメニューのJavaScript断片 (連結したもの)
# @note FileメニューのExitのみがパッチ対象で、トレイ側のExitは対象外
#
_exit_menu_fixture() {
	local app='submenu:[{label:X().formatMessage({defaultMessage:`Settings`,id:`qHPWFPPXPZ`}),accelerator:"CmdOrCtrl+,",click:s},{type:"separator"},...jbi(),{type:"separator"},{label:X().formatMessage({defaultMessage:`Exit`,id:`7fdcqxofEs`}) , click:j4r}]});'
	local tray='function zji(){let e=A4r([{label:X().formatMessage({defaultMessage:"Show App",id:"DQTgg21B7g"}),click:$J},{type:"separator"},...eji(),{type:"separator"},{label:X().formatMessage({defaultMessage:"Exit",id:"7fdcqxofEs"}),click:j4r}]);return a.Menu.buildFromTemplate(e)}'
	printf '%s%s' "$app" "$tray"
}

@test "patch_exit_accelerator: 2.37337.1 shape patches the File menu Exit and leaves the tray Exit alone" {
	local fixture="$TEST_TMP/fixture.js"
	_exit_menu_fixture > "$fixture"
	run env main_js="$fixture" bash -c "source '$PATCH_DIR/exit-accelerator.sh'; patch_exit_accelerator"
	[[ $status -eq 0 ]]
	[[ $output == *'Added CmdOrCtrl+Q accelerator to the application menu Exit item'* ]]
	[[ $output != *WARNING* ]]
	[[ $(grep -o 'accelerator:"CmdOrCtrl+Q"' "$fixture" | wc -l) -eq 1 ]]
	grep -qF '`7fdcqxofEs`}) , accelerator:"CmdOrCtrl+Q",click:j4r}]});' "$fixture"
	grep -qF 'id:"7fdcqxofEs"}),click:j4r}]);return a.Menu.buildFromTemplate(e)' "$fixture"
	local hash1
	hash1=$(sha256sum "$fixture")
	run env main_js="$fixture" bash -c "source '$PATCH_DIR/exit-accelerator.sh'; patch_exit_accelerator"
	[[ $output == *'Exit menu accelerator already present'* ]]
	[[ $(sha256sum "$fixture") == "$hash1" ]]
}
