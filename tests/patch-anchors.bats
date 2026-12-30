#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031  # リテラルのJavaScript、Batsはサブシェルで実行する
#
# @file patch-anchors.bats
# @brief パッチのアンカーと、パッチ段階の検査を検証する
#
# patch_file_manager_entries_linux (claude-desktop-debianの#820、#821、#919の
# 修正を移植) と、パッチ段階で使用する検査を対象にする
#
#   * 一致件数: アンカーがちょうど1件の場合のみパッチを当て、
#     それ以外は書き換えずに失敗する (恣意的な位置は書き換えない)
#   * 再実行: 2回目の実行でファイルのバイト列が変わらないこと
#   * パッチ効果の確認: 効果あり、許可リスト済みの何も変更しない処理、
#     失敗の3つを区別する
#   * 構文検査: パッチ段階で変更または追加されたJavaScriptのみを解析し、
#     壊れたファイルを名前付きで報告する
#
# テスト用の固定データ (fixture) は人工的に作成しているが、
# 実際のバンドルで見つかったminify済みの形を模している

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"
COMMON_SH="$SCRIPT_DIR/../scripts/patches/_common.sh"
APP_ASAR_SH="$SCRIPT_DIR/../scripts/patches/app-asar.sh"
FM_SH="$SCRIPT_DIR/../scripts/patches/file-manager-entries.sh"

#
# @brief テストごとの一時ディレクトリを作成し、検証対象のパッチ関数を読み込む
# @global TEST_TMP (本関数で設定する) テスト専用ディレクトリ
# @return 0: 成功、mktempやsourceが失敗した場合はその終了コード
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	export HOME="$TEST_TMP/home" XDG_RUNTIME_DIR="$TEST_TMP/run"
	export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache"
	export XDG_DATA_HOME="$HOME/.local/share" XDG_STATE_HOME="$HOME/.local/state"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/_common.sh
	source "$COMMON_SH"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/app-asar.sh
	source "$APP_ASAR_SH"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/file-manager-entries.sh
	source "$FM_SH"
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
# @brief 渡されたJavaScript断片をfixture.jsとして書き出し、パッチ対象に設定する
# @param $1 パッチを当てる対象のJavaScript断片
# @global main_js (本関数で設定する) パッチ関数が対象として読むパス
#
write_fixture() {
	printf '%s' "$1" > "$TEST_TMP/fixture.js"
	main_js="$TEST_TMP/fixture.js"
}

#
# @brief ファイルの内容のSHA-256を求める (パッチ前後のバイト比較に使用する)
# @param $1 対象ファイル
# @stdout SHA-256の16進文字列
# @return 0: 成功、1: ファイルを読めない
#
sha_of() {
	sha256sum "$1" | cut -d' ' -f1
}

# =============================================================================
# file-manager-entries: Linuxのみゲートを開き、Windowsと無関係なreturn!1は変えない
# =============================================================================

# アプリが起動時に書き込む.desktopの生成関数を模す
# Execの引用関数はreplaceAll("%","%%")、テンプレートは
# X-KDE-ServiceTypes=KonqPopupMenu/Pluginを安定した目印にする
# minifyされた関数名は実際のバンドルごとに変わる
FM_GATE='function kho(e){return[a.join("kservices5/ServiceMenus",e)]}function Aho(){return!1}'
FM_GENERATOR='var Sho="X-Claude-Generated=true";function Mho(e){return`"${e.replace(/[\\"`$]/g,(e=>`\\${e}`)).replaceAll("%","%%")}"`}function Fho(e,t){return["[Desktop Entry]","Type=Service",`TryExec=${t.tryExec}`,`MimeType=${t.mimeType}`,"X-KDE-Protocols=file",`Actions=${t.action}`,"X-KDE-ServiceTypes=KonqPopupMenu/Plugin",Sho,"",`[Desktop Action ${t.action}]`,`Name=${t.name}`,`Icon=${n.default.basename(e)}`,`Exec=${t.exec}`,""].join(`\n`)}'

write_fm_fixture() {
	write_fixture "$1$FM_GENERATOR"
}

@test "file-manager-entries: enables only the Linux gate and a rerun is byte-identical" {
	write_fm_fixture 'function kho(e){return[n.default.join(Oho(),"kio/servicemenus",e),n.default.join(Oho(),"kservices5/ServiceMenus",e)]}function Aho(){return!1}function decoy(){return!1}'
	run patch_file_manager_entries_linux
	[[ $status -eq 0 ]]
	grep -qF 'function Aho(){return process.platform==="linux"}' "$main_js"
	grep -qF 'function decoy(){return!1}' "$main_js"

	local before
	before=$(sha_of "$main_js")
	run patch_file_manager_entries_linux
	[[ $status -eq 0 ]]
	[[ $output == *'already enabled'* ]]
	local after
	after=$(sha_of "$main_js")
	[[ $before == "$after" ]]
}

# Claude 20.10192.0は、アロー関数を囲む括弧を省き、joinの改行を実際の改行で出力する
@test "file-manager-entries: bare arrow and raw newline shapes are patched and a rerun is byte-identical" {
	local bare="${FM_GENERATOR/'(e=>`\\${e}`)'/'e=>`\\${e}`'}"
	bare="${bare/'join(`\n`)'/$'join(`\n`)'}"
	[[ $bare == *'g,e=>`\\${e}`)'* && $bare == *$'join(`\n`)'* ]]
	write_fixture "$FM_GATE$bare"
	run patch_file_manager_entries_linux
	[[ $status -eq 0 ]] || { printf '%s\n' "$output"; false; }
	grep -qF '/*claude-suse:file-manager-serialize*/' "$main_js"
	grep -qF "replaceAll('%','%%').replaceAll(" "$main_js"

	local before
	before=$(sha_of "$main_js")
	run patch_file_manager_entries_linux
	[[ $status -eq 0 ]]
	[[ $(sha_of "$main_js") == "$before" ]]
}

@test "file-manager-entries: a duplicate or missing anchor or gate fails closed without writing" {
	# 3つ組: ケース名、fixture、エラーに含まれる語句
	local anchor='expected exactly one kservices5/ServiceMenus anchor'
	local -a cases=(
		'duplicate anchor'
		'function k1(e){return[a.join("kservices5/ServiceMenus",e)]}function A(e){return!1}function k2(e){return[a.join("kservices5/ServiceMenus",e)]}function B(e){return!1}'
		"$anchor"
		'missing gate'
		'function kho(e){return[a.join("kservices5/ServiceMenus",e)]}function A(){return!0}'
		'gate'
		'missing anchor'
		'var unrelated=true;'
		"$anchor"
		'ambiguous menu template'
		"$FM_GATE$FM_GENERATOR"'var decoy="X-KDE-ServiceTypes=KonqPopupMenu/Plugin";'
		'expected exactly one file-manager menu template anchor'
	)
	local i before
	for (( i = 0; i < ${#cases[@]}; i += 3 )); do
		write_fixture "${cases[i + 1]}"
		before=$(sha_of "$main_js")
		run patch_file_manager_entries_linux
		if [[ $status -eq 0 || $output != *"${cases[i + 2]}"* ]] ||
			[[ $(sha_of "$main_js") != "$before" ]]; then
			echo "case: ${cases[i]}: $output"
			return 1
		fi
	done
}

@test "file-manager-entries: generated Exec and TryExec survive GLib with special characters" {
	python3 -c 'from gi.repository import GLib' 2>/dev/null \
		|| skip 'python3 gi (GLib) not available'
	write_fixture "$FM_GATE$FM_GENERATOR"
	run patch_file_manager_entries_linux
	[[ $status -eq 0 ]]
	cat > "$TEST_TMP/render.js" <<'JS'
const fs = require('fs');
const vm = require('vm');
const code = fs.readFileSync(process.argv[2], 'utf8');
const dir = process.argv[3];
const out = process.argv[4];
const ctx = { Sho: 'X-Claude-Generated=true',
	n: { default: { basename: p => p.slice(p.lastIndexOf('/') + 1) } } };
vm.createContext(ctx);
vm.runInContext(code, ctx);
fs.writeFileSync(out, ctx.Fho(dir, {
	action: 'sendToClaude',
	name: 'Send to Claude',
	mimeType: 'all/all;',
	tryExec: dir,
	exec: ctx.Mho(dir) + ' %F'
}));
JS
	local dir="$TEST_TMP/xdg a/quote\"dollar\$back\\slash\`tick"
	node "$TEST_TMP/render.js" "$main_js" "$dir" "$TEST_TMP/out.desktop"
	python3 - "$TEST_TMP/out.desktop" "$dir" <<'PY'
import sys
from gi.repository import GLib
path, expected = sys.argv[1], sys.argv[2]
kf = GLib.KeyFile()
kf.load_from_file(path, GLib.KeyFileFlags.NONE)
try_exec = kf.get_string('Desktop Entry', 'TryExec')
exec_line = kf.get_string('Desktop Action sendToClaude', 'Exec')
ok, argv = GLib.shell_parse_argv(exec_line)
assert try_exec == expected, (try_exec, expected)
assert ok and argv[0] == expected, (argv, expected)
PY
}

@test "file-manager-entries: unknown Exec quote transform fails closed with the class intact" {
	local head tail quote before after
	head='var Sho="X-Claude-Generated=true";'
	# 波括弧を含む正規表現をExec引用関数へ足した、未知の変換形
	quote='function Mho(e){return`"${e.replace(/[\\"`$]/g,(e=>`\\${e}`)).replace(/{/g,"").replaceAll("%","%%")}"`}'
	tail="${FM_GENERATOR#*function Fho}"
	write_fixture "$FM_GATE$head$quote"'class KeepMe{static brace="}"}'"function Fho${tail}"

	before=$(sha_of "$main_js")
	run patch_file_manager_entries_linux
	[[ $status -ne 0 ]]
	[[ $output == *'cannot parse the file-manager Exec quote function'* ]]
	grep -qF 'class KeepMe{static brace="}"}' "$main_js"
	after=$(sha_of "$main_js")
	[[ $before == "$after" ]]
}

# =============================================================================
# パッチ段階の検査: パッチの効果と構文
# =============================================================================

#
# @brief ダイジェスト計算が前提とするステージング構成を最小限のみ作成する
# @global TEST_TMP テスト専用ディレクトリ (既存の値を使用する)
# @return 0: 成功、1: 移動できない
# @note ダイジェストはステージングディレクトリを基準に計算するため、
#       作成後にステージングディレクトリへ移動する
#
_make_build_tree() {
	mkdir -p "$TEST_TMP/staging/app.asar.contents/.vite/build"
	printf '%s' 'var core=1;' \
		> "$TEST_TMP/staging/app.asar.contents/.vite/build/index.js"
	cd "$TEST_TMP/staging" || return 1
}

@test "patch effect: only a changed bundle or a declared allowlisted no-op passes" {
	# 6つ組: ケース名、関数名、実行後のダイジェスト、宣言フラグ、
	#         期待する終了コード、診断に含まれる語句
	local -a cases=(
		'changed digest' patch_demo bbb '' 0
		'patch_demo changed the bundle (effective)'
		'undeclared no-op' patch_demo aaa '' 1
		"'patch_demo' left"
		'allowlisted and declared no-op' patch_pe_sidecar_linux_guard aaa 1 0
		'allowlisted no-op — the Windows-derived 20.10192.1 bundle may ship without'
		'allowlisted but undeclared no-op' patch_config_write_merge aaa '' 1
		"'patch_config_write_merge' is allowlisted but did not reach"
	)
	local i
	for (( i = 0; i < ${#cases[@]}; i += 6 )); do
		run _check_patch_effect "${cases[i + 1]}" aaa "${cases[i + 2]}" \
			"${cases[i + 3]}"
		if [[ $status -ne ${cases[i + 4]} || $output != *"${cases[i + 5]}"* ]]; then
			echo "case: ${cases[i]}: $status: $output"
			return 1
		fi
	done
}

@test "patch effect: the stage wrapper fails a failing patch and clears a stale no-op declaration" {
	_make_build_tree
	_fake_writes_then_fails() {
		printf 'x' >> app.asar.contents/.vite/build/index.js
		return 1
	}
	local mode
	for mode in check no-check; do
		run _run_suse_patch_function _fake_writes_then_fails "$mode"
		if [[ $status -eq 0 || $output == *'effective'* ||
			$output != *'_fake_writes_then_fails failed (exit 1)'* ]]; then
			echo "case: $mode: $output"
			return 1
		fi
	done

	# 前のパッチが残した宣言は、次のパッチには引き継がれない
	_PATCH_EFFECT_ALLOWLIST[_fake_allowlisted]='test entry'
	_fake_allowlisted() { :; }
	patch_noop_declared='1'
	run _run_suse_patch_function _fake_allowlisted check
	[[ $status -ne 0 ]]
	[[ $output == *'did not reach its reviewed no-op branch'* ]]
	_fake_declares() { _declare_patch_noop; }
	_PATCH_EFFECT_ALLOWLIST[_fake_declares]='test entry'
	run _run_suse_patch_function _fake_declares check
	[[ $status -eq 0 ]]
	[[ $output == *'_fake_declares is an allowlisted no-op'* ]]
}

@test "parse check: broken patched or added chunks fail by name, untouched chunks are skipped" {
	_make_build_tree
	mkdir -p app.asar.contents/.vite/build/sub
	printf '%s' 'var broken=;' \
		> app.asar.contents/.vite/build/sub/upstream.js
	_check_patched_js snapshot "$TEST_TMP/parse.json"
	printf '%s' 'var core=;' > app.asar.contents/.vite/build/index.js
	printf '%s' 'var added=(' > app.asar.contents/.vite/build/added.js
	run _check_patched_js check "$TEST_TMP/parse.json"
	[[ $status -eq 1 ]]
	[[ $output == *'index.js: Unexpected token'* ]]
	[[ $output == *'added.js:'* ]]
	[[ $output != *'upstream.js'* ]]
}
