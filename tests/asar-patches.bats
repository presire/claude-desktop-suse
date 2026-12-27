#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # JavaScriptは文字列リテラルとして渡す、Batsはテストごとにサブシェルで動く
#
# @file asar-patches.bats
# @brief app.asarをフォルダやファイルとして扱わないための各パッチを検証する
#
# 対象はscripts/patches/cowork.shとscripts/patches/config.shの以下4つ
#   - ディレクトリ判定の非同期statヘルパーで.asarを拒否する
#   - addTrustedFolderへ.asarガードを注入する
#   - --add-dirとセッション復元から.asarを除外する
#   - argvのファイルドロップ収集から.asarを拒否する
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"          # このテストファイルがあるディレクトリ
CONFIG_SH="$SCRIPT_DIR/../scripts/patches/config.sh"                   # 検証対象のconfig向けパッチ
COWORK_SH="$SCRIPT_DIR/../scripts/patches/cowork.sh"                   # 検証対象のcowork向けパッチ

#
# @brief テスト用の一時ディレクトリとパッチ対象のindex.jsを用意し、両方のパッチを読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global main_js パッチ対象のメインプロセス側バンドル (本関数で設定する)
# @global project_root リポジトリのルート (本関数で設定する)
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
	main_js="$TEST_TMP/index.js"
	project_root="$SCRIPT_DIR/.."
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/config.sh
	source "$CONFIG_SH"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/cowork.sh
	source "$COWORK_SH"
}

#
# @brief テスト用の一時ディレクトリを削除する
# @global TEST_TMP 削除する一時ディレクトリ (参照のみ)
#
teardown() {
	if [[ -n ${TEST_TMP:-} && -d $TEST_TMP ]]; then
		rm -rf "$TEST_TMP"
	fi
}

#
# @brief 指定した名前のチャンクファイルにJavaScriptの断片を書き込む
# @param $1 チャンク名 (index.chunk-<チャンク名>.js になる)
# @param $2 書き込むJavaScriptの断片
# @global TEST_TMP チャンクファイルを置く一時ディレクトリ (参照のみ)
#
chunk() {
	printf '%s' "$2" > "$TEST_TMP/index.chunk-$1.js"
}

#
# @brief ファイルのSHA-256を求める
# @param $1 対象のファイル
# @stdout 内容のSHA-256
#
sha() {
	sha256sum "$1" | cut -d' ' -f1
}

#
# @brief ディレクトリ内の全チャンクを連結した内容のSHA-256を求める
# @param $1 対象のディレクトリ
# @stdout 連結内容のSHA-256
#
sha_all() {
	cat "$1"/index.chunk-*.js | sha256sum | cut -d' ' -f1
}

# 2.37337.1の復元処理
# 削除済みフォルダの除去に加えて、戻り値の配列が増えている
CURRENT_RESTORE='async function r(c,t){let n=ll(c)&&h.n(c.userSelectedFolders??[]),w=new Set(c.userSelectedFolders??[]);let l=Fh(c,t.tG),u=l.sessionType===t.HK,d=u?[]:l.userSelectedFolders??[];t.Qn(d.length);let p=(await Promise.all(d.map((async e=>await a(e)?(t.j6.info(`Filtering out deleted folder from session ${l.sessionId}: ${e}`),null):e)))).filter(Boolean);return[n,w,p]}'

@test "add-dir guard: 2.37337.1 joiner dispatch and ?? restore are filtered" {
	chunk Main0001 'function Y7(e,t){return`${e}=${t}`}function b(e,w){for(let t of e)w.push(Y7("--add-dir",t));return w}'
	chunk Rest0001 "$CURRENT_RESTORE"

	run patch_asar_additional_dirs_guard
	[[ $status -eq 0 ]]
	[[ $output == *'Filtered --add-dir dispatch in index.chunk-Main0001.js'* ]]
	[[ $output == *'Injected .asar filter in session restore in index.chunk-Rest0001.js'* ]]
	grep -qF 'for(let t of e.filter(_d=>!_d.endsWith(".asar")))w.push(Y7("--add-dir",t))' \
		"$TEST_TMP/index.chunk-Main0001.js"
	grep -qF 'd=u?[]:(l.userSelectedFolders??[]).filter(_d=>!_d.endsWith(".asar"));t.Qn(' \
		"$TEST_TMP/index.chunk-Rest0001.js"
	# 復元処理の前半にある無関係な読み出しは書き換えない
	grep -qF 'h.n(c.userSelectedFolders??[]),w=new Set(c.userSelectedFolders??[])' \
		"$TEST_TMP/index.chunk-Rest0001.js"
	node --check "$TEST_TMP/index.chunk-Main0001.js"
	node --check "$TEST_TMP/index.chunk-Rest0001.js"

	local before
	before=$(sha_all "$TEST_TMP")
	run patch_asar_additional_dirs_guard
	[[ $status -eq 0 ]]
	[[ $output == *'.asar --add-dir filter already present (idempotent)'* ]]
	[[ $output == *'Session restore filter already present (idempotent)'* ]]
	[[ $(sha_all "$TEST_TMP") == "$before" ]]
}

@test "add-dir guard: missing, ambiguous, or unknown shapes fail closed without writing" {
	local case_dir before i
	local -a ambiguous=(
		'function c(e,w){for(let t of e)w.push(Y7("--add-dir",t))}'
		'function c(u,nx){for(let Q of u)nx.push(J("--add-dir",Q))}'
	)

	# dispatchのアンカーが無い
	case_dir="$TEST_TMP/missing"
	mkdir -p "$case_dir"
	main_js="$case_dir/index.js"
	printf '%s' 'function b(e,w){for(let t of e)w.push("--other",t)}' \
		> "$case_dir/index.chunk-Main0001.js"
	before=$(sha_all "$case_dir")
	run patch_asar_additional_dirs_guard
	[[ $status -ne 0 ]]
	[[ $output == *'FATAL: --add-dir dispatch loop not found.'* ]]
	[[ $(sha_all "$case_dir") == "$before" ]]

	# dispatchが2箇所ある
	for i in "${!ambiguous[@]}"; do
		case_dir="$TEST_TMP/ambiguous-$i"
		mkdir -p "$case_dir"
		main_js="$case_dir/index.js"
		printf '%s' 'function b(e,w){for(let t of e)w.push(Y7("--add-dir",t))}' \
			> "$case_dir/index.chunk-Main0001.js"
		printf '%s' "${ambiguous[i]}" > "$case_dir/index.chunk-Main0002.js"
		before=$(sha_all "$case_dir")
		run patch_asar_additional_dirs_guard
		[[ $status -ne 0 &&
			$output == *'FATAL: --add-dir dispatch has ambiguous candidates.'* &&
			$(sha_all "$case_dir") == "$before" ]] || {
			echo "case: ambiguous-$i"
			echo "$output"
			return 1
		}
	done

	# userSelectedFoldersの形が未知
	case_dir="$TEST_TMP/unknown"
	mkdir -p "$case_dir"
	main_js="$case_dir/index.js"
	printf '%s' 'function b(e,w){for(let t of e)w.push(Y7("--add-dir",t))}' \
		> "$case_dir/index.chunk-Main0001.js"
	printf '%s' 'function r(l){let d=l.userSelectedFolders;return d}' \
		> "$case_dir/index.chunk-Rest0001.js"
	run patch_asar_additional_dirs_guard
	[[ $status -ne 0 ]]
	[[ $output == *'FATAL: userSelectedFolders shape is unsupported.'* ]]
}

@test "asar path filter: patches latest shared async stat helper" {
	printf '%s' \
		'async function r8(e){try{return await(0,y.stat)(e)}catch{return null}}' \
		> "$main_js"
	patch_asar_path_filter >/dev/null
	grep -qF \
		'async function r8(e){if(e.endsWith(".asar"))return null;try{return await(0,y.stat)(e)}catch{return null}}' \
		"$main_js"

	local before
	before=$(sha "$main_js")
	run patch_asar_path_filter
	[[ $status -eq 0 ]]
	[[ $output == *'already applied to r8()'* ]]
	[[ $(sha "$main_js") == "$before" ]]
}

@test "asar path filter: unknown shape fails fast without corrupting the bundle" {
	printf '%s' \
		'function totallyDifferent(e){return e}' \
		> "$main_js"
	local before
	before=$(sha "$main_js")
	run patch_asar_path_filter
	local after
	after=$(sha "$main_js")
	[[ $before == "$after" ]]
	[[ $status -ne 0 ]]
}

@test "trusted folder guard: injects the guard when the async stat filter is already applied" {
	chunk Main0001 'const o={async addTrustedFolder(folder){await ZOe(folder)}};async function r8(e){try{if(e.endsWith(".asar"))return null;return await(0,y.stat)(e)}catch{return null}}'
	local js="$TEST_TMP/index.chunk-Main0001.js"
	patch_asar_trusted_folder_guard >/dev/null
	grep -qF 'addTrustedFolder(folder){if(folder.endsWith(".asar"))return;' \
		"$js"
	[[ $(grep -oF 'if(e.endsWith(".asar"))return null;' "$js" | wc -l) -eq 1 ]]
	node --check "$js"
}

@test "trusted folder guard: injects the guard into the sibling chunk (2.37337.1 shape)" {
	printf '%s' \
		'const r=["addTrustedFolder",[["folder",F]]];' \
		> "$main_js"
	printf '%s' \
		'async function X(e){return e}const o={async addTrustedFolder(e){t.j6.info(`LocalAgentModeSessions.addTrustedFolder: ${e}`);let n=await Fn(e);if(n===null)return}};' \
		> "$TEST_TMP/index.chunk-DhN98CRk.js"
	patch_asar_trusted_folder_guard >/dev/null
	grep -qF 'addTrustedFolder(e){if(e.endsWith(".asar"))return;' \
		"$TEST_TMP/index.chunk-DhN98CRk.js"
	# メインのチャンクはIPCの登録だけを持つため、書き換えない
	[[ $(sha "$main_js") == "$(printf '%s' 'const r=["addTrustedFolder",[["folder",F]]];' | sha256sum | cut -d' ' -f1)" ]]
	node --check "$TEST_TMP/index.chunk-DhN98CRk.js"

	# アンカーが曖昧な場合はどちらのチャンクも書き換えず、適用済みとも報告しない
	local case_dir="$TEST_TMP/ambiguous"
	mkdir -p "$case_dir"
	main_js="$case_dir/index.js"
	printf '%s' 'stub' > "$main_js"
	printf '%s' 'const o={async addTrustedFolder(a){await x(a)}}' \
		> "$case_dir/index.chunk-AAAA.js"
	printf '%s' 'const o={async addTrustedFolder(b){await y(b)}}' \
		> "$case_dir/index.chunk-BBBB.js"
	run patch_asar_trusted_folder_guard
	[[ $status -ne 0 ]]
	[[ $output == *'trusted-folder guard was NOT applied'* ]]
	[[ $output != *'already present'* ]]
	[[ $(grep -c 'endsWith(".asar")' "$case_dir/index.chunk-AAAA.js") -eq 0 ]]
	[[ $(grep -c 'endsWith(".asar")' "$case_dir/index.chunk-BBBB.js") -eq 0 ]]
}

@test "asar file-drop guard: patches the async stat collector" {
	printf '%s' \
		'const $stat = $param.startsWith( "-" ) ? null : await $fs( $param );if($stat!=null&&$stat.isDirectory()){$dispatch($param,$handler,"folder");continue}' \
		> "$main_js"
	run patch_asar_argv_file_drop_guard
	[[ "$status" -eq 0 ]] || {
		echo "$output"
		return 1
	}
	grep -qF '$param.startsWith("-")||$param.endsWith(".asar")?null:await $fs($param)' \
		"$main_js"
}

@test "asar file-drop guard: fails closed when the anchor is missing or ambiguous" {
	local -a labels=('missing anchor' 'multiple anchors')
	local -a fixtures=(
		'const unrelated=true;'
		$'const a=p.startsWith("-")?null:await stat(p);\nconst b=p.startsWith("-")?null:await stat(p);'
	)
	local -a expected=(
		'FATAL: argv file-drop collector branch not found.'
		'matched 2 times'
	)
	local i before
	for i in "${!labels[@]}"; do
		main_js="$TEST_TMP/fail-$i.js"
		printf '%s\n' "${fixtures[i]}" > "$main_js"
		before=$(sha "$main_js")
		run patch_asar_argv_file_drop_guard
		[[ $status -ne 0 && $output == *"${expected[i]}"* &&
			$(sha "$main_js") == "$before" ]] || {
			echo "case: ${labels[i]}"
			echo "$output"
			return 1
		}
	done
}
