#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031,SC2034,SC2154 # 文字列リテラルのスタブ、Batsはテストごとにサブシェルで動く、ASAR_BINとasar_binは解決処理とやり取りする
#
# @file verify-patches.bats
# @brief ビルド後の静的検査スクリプトscripts/verify-patches.shのテスト
#
# verify-patches.shは、出荷するindex.jsにパッチのマーカーが入っているかをgrepで確認する
# 既定の対象はcoworkで、issue #559 D6 / PR #555に由来する
# テストも検証スクリプトもscripts/cowork-patch-markers.tsvからマーカー一覧を読むため
# マーカーを1つ足すのみで、下のテスト対象が自動的に広がる
#
# .asarの展開に使用するresolve_asar_binも対象にする
# 防ぎたいのはasarが無いことではなく、asarはあるのに起動できない状態である
# @electron/asar 4.xはengines.node >=22.12.0を宣言しており、それ未満では起動を拒否する
# npmはその制約をEBADENGINEの警告に格下げするため、ラッパーはそのままディスクに残る (#839)
# 解決順はASAR_BIN、<build>/node_modules/.bin/asar、PATH上のasarで、ネットワークは使用しない
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ
VERIFY_SH="$SCRIPT_DIR/../scripts/verify-patches.sh"            # 検証対象のビルド後検査スクリプト

#
# @brief テスト専用のHOME、PATH、ビルドディレクトリを用意し、検証スクリプトを読み込む
# @global marker_names、marker_patterns、marker_samples (load_markersで設定する)
# @global stub_bin PATHの先頭に置くスタブ用ディレクトリ (本関数で設定する)
# @global build_dir asarの解決対象になるビルドディレクトリ (本関数で設定する)
# @note ASAR_BINはテストごとに未設定から始めるため、ここでunsetする
#
setup() {
	export HOME="$BATS_TEST_TMPDIR/home" XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run"
	export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache"
	export XDG_DATA_HOME="$HOME/.local/share" XDG_STATE_HOME="$HOME/.local/state"

	# 検証スクリプトをライブラリとして読み込み、パーサーをそのまま使用する
	# TSVの形式を変えた場合に、テストとスクリプトの解釈がずれるのを防ぐため
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/verify-patches.sh
	source "$VERIFY_SH"
	load_markers

	stub_bin="$BATS_TEST_TMPDIR/bin"
	build_dir="$BATS_TEST_TMPDIR/build"
	mkdir -p "$stub_bin" "$build_dir"
	export PATH="$stub_bin:$PATH"
	unset ASAR_BIN
}

#
# @brief すべてのサンプルを含む固定データのindex.jsを作成する
# @param $1 省略するマーカーの名前
# @stdout 作成したindex.jsのパス
#
# マーカーが欠けた場合の異常系を作成するために使用する
write_fixture() {
	local omit="${1:-}"
	local fixture="$BATS_TEST_TMPDIR/index.js"
	: > "$fixture"
	local i
	for i in "${!marker_names[@]}"; do
		if [[ ${marker_names[$i]} != "$omit" ]]; then
			printf '%s\n' "${marker_samples[$i]}" >> "$fixture"
		fi
	done
	printf '%s\n' "$fixture"
}

#
# @brief 本体チャンクと兄弟チャンクにマーカーを振り分けたコード分割の配置を作成する
# @param $1 配置先のbuildディレクトリ
# @param $2 兄弟チャンクに置くマーカー名 (asar-adddir-filter等)
# @note index.jsはindex.chunk-main.jsをrequireするのみのスタブ
#
write_split_layout() {
	local layout="$1" sibling_marker="$2" i
	mkdir -p "$layout"
	printf '%s\n' 'require("./index.chunk-main.js");' > "$layout/index.js"
	: > "$layout/index.chunk-main.js"
	: > "$layout/index.chunk-secondary.js"
	for i in "${!marker_names[@]}"; do
		if [[ ${marker_names[$i]} == "$sibling_marker" ]]; then
			printf '%s\n' "${marker_samples[$i]}" \
				>> "$layout/index.chunk-secondary.js"
		else
			printf '%s\n' "${marker_samples[$i]}" \
				>> "$layout/index.chunk-main.js"
		fi
	done
}

# @brief 指定したパスにasarのスタブスクリプトを設置する
# @param $1 設置するパス
# @param $2 shebangに続けて書き込む本体
# @param $3 'noexec'を渡すと実行権限を付けない (省略時は実行可能)
# @note 親ディレクトリが無ければ作成する
#
_make_asar() {
	local path="$1" body="$2" mode="${3:-exec}"
	mkdir -p "$(dirname "$path")"
	printf '%s\n' '#!/usr/bin/env bash' "$body" > "$path"
	if [[ $mode == 'exec' ]]; then
		chmod +x "$path"
	fi
}

#
# @brief 正常に起動できるasarラッパーの本体を出力する
# @stdout バージョン問い合わせにのみ応答するシェルスクリプトの本体
#
_working_body() {
	printf '%s\n' 'case "$1" in' \
		'  --version) echo "4.3.0" ;;' \
		'  *) exit 1 ;;' \
		'esac'
}

#
# @brief Nodeの下限を理由に起動を拒否するasarラッパーの本体を出力する
# @stdout 標準エラーへ警告を出して失敗するシェルスクリプトの本体
#
_refusal_body() {
	printf '%s\n' 'echo "CANNOT RUN WITH NODE 20.19.2" >&2' \
		'exit 1'
}

# @brief 解決処理を実行し、終了コードと出力を変数に残す
# @global build_dir 走査対象のビルドディレクトリ (参照のみ)
# @global rc 解決処理の終了コード (本関数で設定する)
# @global output 解決処理の出力 (標準エラーも含む)
# @note 解決処理が失敗してもテストを中断しないよう、終了コードを変数に退避してから呼び出す
#
_run_resolve() {
	rc=0
	resolve_asar_bin "$build_dir" >"$BATS_TEST_TMPDIR/output" 2>&1 || rc=$?
	output=$(<"$BATS_TEST_TMPDIR/output")
}

# マーカーは、add-dir向けパッチが書き換える呼び出し形に追随する必要がある
# そのため上流の形を実際のパッチに通して確かめる
# パッチが変わったのにマーカーが追随していなければ、リリースではなくこのテストで気づける
@test "markers file: asar-adddir-filter matches the helper-wrapped push the patcher writes" {
	local i pattern=''
	for i in "${!marker_names[@]}"; do
		if [[ ${marker_names[$i]} == 'asar-adddir-filter' ]]; then
			pattern=${marker_patterns[$i]}
		fi
	done
	[[ -n $pattern ]]
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/config.sh
	source "$SCRIPT_DIR/../scripts/patches/config.sh"

	local chunk="$BATS_TEST_TMPDIR/index.chunk-Main0001.js"
	main_js="$BATS_TEST_TMPDIR/index.js"
	printf '%s' 'require("./index.chunk-Main0001.js");' > "$main_js"
	printf '%s' 'function Y7(e,t){return`${e}=${t}`}function b(e,w){for(let t of e)w.push(Y7("--add-dir",t));return w}' \
		> "$chunk"
	printf '%s' 'async function r(l){let d=l.userSelectedFolders??[];Q.info(`Filtering out deleted folder from session`)}' \
		> "$BATS_TEST_TMPDIR/index.chunk-Rest0001.js"

	run grep -qP -- "$pattern" "$chunk"
	[[ $status -eq 1 ]]

	run patch_asar_additional_dirs_guard
	[[ $status -eq 0 ]] || {
		echo "$output"
		return 1
	}
	grep -qP -- "$pattern" "$chunk"
}

@test "verify: exits 0 when every marker present" {
	local fixture
	fixture="$(write_fixture)"

	run "$VERIFY_SH" "$fixture"
	[[ $status -eq 0 ]] || {
		echo "verify rejected a fully-marked fixture: $output"
		return 1
	}
	[[ $(grep -c 'OK ' <<< "$output") -eq ${#marker_names[@]} ]] || {
		echo "expected ${#marker_names[@]} OK lines, got: $output"
		return 1
	}

	# チャンク名のファイルを直接渡しても受け付ける
	cp "$fixture" "$BATS_TEST_TMPDIR/index.chunk-direct.js"
	run "$VERIFY_SH" "$BATS_TEST_TMPDIR/index.chunk-direct.js"
	[[ $status -eq 0 ]]
}

@test "verify: exits 2 and names each missing marker" {
	local name fixture
	for name in "${marker_names[@]}"; do
		fixture="$(write_fixture "$name")"

		run "$VERIFY_SH" "$fixture"
		if [[ $status -ne 2 || $output != *"MISS $name"* ]]; then
			echo "case: $name: $status: $output"
			return 1
		fi
	done
}

@test "verify: a directory input finds markers in sibling chunks" {
	write_split_layout \
		"$BATS_TEST_TMPDIR/staging/app.asar.contents/.vite/build" \
		asar-adddir-filter

	run "$VERIFY_SH" "$BATS_TEST_TMPDIR/staging"
	[[ $status -eq 0 ]] || {
		echo "verify rejected safe sibling marker layout: $output"
		return 1
	}
}

@test "resolve: a dead or non-executable asar is rejected instead of being ignored" {
	local override="$BATS_TEST_TMPDIR/override/asar"
	local zero_refusal='echo "CANNOT RUN WITH NODE 20.19.2"'
	# 4つ組: ケース名、置き場所 (override: ASAR_BIN指定、path: PATH上)、
	#         実行権限、期待する診断
	local -a cases=(
		'dead ASAR_BIN' override exec "ASAR_BIN='$override'"
		'non-executable ASAR_BIN' override noexec 'not executable'
		'refusal that exits zero' path exec 'no runnable asar'
		'non-executable PATH asar' path noexec 'no runnable asar'
	)
	local i label body
	for (( i = 0; i < ${#cases[@]}; i += 4 )); do
		label=${cases[i]}
		rm -rf "$override" "$stub_bin/asar" "$build_dir/node_modules"
		unset ASAR_BIN
		case $label in
		'dead ASAR_BIN') body=$(_refusal_body) ;;
		'refusal that exits zero') body=$zero_refusal ;;
		*) body=$(_working_body) ;;
		esac
		if [[ ${cases[i + 1]} == override ]]; then
			# 正常なbuildのasarがあっても、明示指定を黙って無視しない
			_make_asar "$build_dir/node_modules/.bin/asar" "$(_working_body)"
			_make_asar "$override" "$body" "${cases[i + 2]}"
			ASAR_BIN="$override"
		else
			_make_asar "$stub_bin/asar" "$body" "${cases[i + 2]}"
		fi
		_run_resolve
		if [[ $rc -eq 0 || $output != *"${cases[i + 3]}"* ||
			$output != *'22.12.0'* ]]; then
			echo "case: $label: $rc: $output"
			return 1
		fi
	done
}

@test "resolve: the build's asar beats PATH, and PATH is the fallback when it is dead or absent" {
	local local_asar="$build_dir/node_modules/.bin/asar"
	_make_asar "$local_asar" "$(_working_body)"
	_make_asar "$stub_bin/asar" "$(_working_body)"
	_run_resolve
	[[ $rc -eq 0 ]]
	[[ $asar_bin == "$local_asar" ]]

	_make_asar "$local_asar" "$(_refusal_body)"
	_run_resolve
	[[ $rc -eq 0 ]]
	[[ $asar_bin == "$stub_bin/asar" ]]
	[[ $output == *'will not run'* ]]

	rm "$local_asar"
	_run_resolve
	[[ $rc -eq 0 ]]
	[[ $asar_bin == "$stub_bin/asar" ]]
}

@test "resolve: the build's asar runs under build/node when system Node is too old" {
	# システムのNodeが下限未満の状態
	# build.shが自前のNodeをbuild/nodeへ用意したホストと同じ
	printf '%s\n' '#!/usr/bin/env bash' 'echo v20.19.2' > "$stub_bin/node"
	chmod +x "$stub_bin/node"
	mkdir -p "$build_dir/node/bin"
	printf '%s\n' '#!/usr/bin/env bash' 'echo v22.23.2' > "$build_dir/node/bin/node"
	chmod +x "$build_dir/node/bin/node"
	# ラッパーは、見つけたNodeが下限を満たさない限り起動しない
	_make_asar "$build_dir/node_modules/.bin/asar" \
		'[[ $(node --version) == v22.23.2 ]] || { echo "CANNOT RUN WITH NODE $(node --version)" >&2; exit 1; }
echo 4.3.0'

	_run_resolve

	[[ $rc -eq 0 ]]
	[[ $asar_bin == "$build_dir/node_modules/.bin/asar" ]]
	# 解凍はこのシェルで後から実行するため、ローカルのNodeが先頭に残っている必要がある
	[[ $(command -v node) == "$build_dir/node/bin/node" ]]
}
