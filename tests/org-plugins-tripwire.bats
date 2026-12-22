#!/usr/bin/env bats
# shellcheck disable=SC2016  # リテラルのJavaScript
#
# @file org-plugins-tripwire.bats
# @brief org-pluginsの検知用の仕掛け (tripwire) _check_org_plugins_tripwireを検証する
#
# 上流18.35363.2はorg-pluginsのパス解決switchに
# case"linux":return"/etc/claude-desktop/org-plugins"を自前で持つ
# そのためSUSEはorg-pluginsのパッチを退役させ、上流の分岐の存在を
# fail-closedで確認する (MB-1、FM-1と同じ方式)
# 検証する性質は次のとおり
#
#   * 存在 : 上流のLinux分岐があれば成功する
#   * 引用符 : 二重引用符、バッククォート、シングルクォートのどれでも一致する
#   * 空白 : トークン間の空白と改行を許す
#   * 分岐 : switch(process.platform){...}の本体にあるcaseだけを数え、
#     コメントの中に同じ文字列があるだけでは通さない
#   * 欠落 : 分岐が無い、パスが違う (旧 /etc/claude/org-plugins)、
#     設定UIの説明 (linux:"...") だけが残っている場合は失敗し、診断を出す
#   * 引数 : パスが無い、存在しない場合は失敗する
#   * 配線 : app-asar.shがMB-1、FM-1の直後にこの確認を呼ぶ

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"
COMMON_SH="$SCRIPT_DIR/../scripts/patches/_common.sh"
APP_ASAR_SH="$SCRIPT_DIR/../scripts/patches/app-asar.sh"

#
# @brief テストごとの一時ディレクトリを作り、_common.shを読み込む
# @global TEST_TMP (本関数で設定する) テスト専用ディレクトリ
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/_common.sh
	source "$COMMON_SH"
}

#
# @brief テスト専用ディレクトリを削除する
# @return 常に0 (後片付けの失敗でテスト結果を変えない)
#
teardown() {
	if [[ -n ${TEST_TMP:-} && -d $TEST_TMP ]]; then
		rm -rf "$TEST_TMP"
	fi
}

#
# @brief 検証対象のJavaScriptを書き出し、そのパスを出力する
# @param $1 書き出す内容
# @stdout 書き出したファイルのパス
#
write_chunk() {
	printf '%s' "$1" > "$TEST_TMP/index.chunk-test.js"
	printf '%s\n' "$TEST_TMP/index.chunk-test.js"
}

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
		chunk=$(write_chunk "${chunks[$i]}")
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
		chunk=$(write_chunk "${chunks[$i]}")
		run _check_org_plugins_tripwire "$chunk"
		if [[ $status -ne 1 || $output != *'Tripwire (ORG-1)'* ||
			$output != *'/etc/claude-desktop/org-plugins'* ]]; then
			printf 'case: %s (status=%s)\n%s\n' "${labels[$i]}" "$status" "$output"
			return 1
		fi
	done
}

@test "org-plugins tripwire: missing path argument fails" {
	run _check_org_plugins_tripwire
	[[ $status -eq 1 ]]
	[[ $output == *'main JS path is required'* ]]
}

@test "org-plugins tripwire: nonexistent file fails" {
	run _check_org_plugins_tripwire "$TEST_TMP/nonexistent.js"
	[[ $status -eq 1 ]]
}

@test "org-plugins tripwire: app-asar.sh runs it after the FM-1 tripwire" {
	local fm_line org_line
	fm_line=$(grep -n '_check_file_manager_tripwire "\$main_js"' "$APP_ASAR_SH" | head -1 | cut -d: -f1)
	org_line=$(grep -n '_check_org_plugins_tripwire "\$main_js"' "$APP_ASAR_SH" | head -1 | cut -d: -f1)
	[[ -n $fm_line && -n $org_line ]]
	(( org_line > fm_line ))
}

@test "org-plugins patch is retired: no patch function or source remains" {
	run grep -rn 'patch_org_plugins_path' "$SCRIPT_DIR/../scripts" "$SCRIPT_DIR/../build.sh"
	[[ $status -ne 0 ]]
	[[ ! -e "$SCRIPT_DIR/../scripts/patches/org-plugins.sh" ]]
}
