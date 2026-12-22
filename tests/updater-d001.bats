#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # JavaScriptは文字列リテラルとして渡す、Batsはテストごとにサブシェルで動く
#
# @file updater-d001.bats
# @brief Linuxで自動更新と更新メタデータの取得を止めるパッチ (D-001) の検証
#
# 7.37095.0以降のバンドル (18.35363.2と19.39161.7を含む) には、自動更新の有効判定、更新チェックの入口、
# 更新メタデータの取得という3つの経路がある。Linuxには更新経路が無いため、
# すべてを早期returnで塞ぐ。1つでも塞ぎ漏らすと、起動時や手動チェックで
# net.fetchが走る。
#
# 19.39161.7では、更新メタデータの取得がnet.fetchの第2引数に
# {cache:"no-store"}を渡す。18.35363.2までは第2引数が無い。
#
# 確認する性質は次のとおり
#
#   * 3か所すべてを、minifyされた識別子に依存せずに適用する
#   * どれか1か所でもアンカーが無い、または曖昧なら、何も書き換えずに失敗する
#   * 2回目の実行でバイト列が変わらない
#   * 適用後のコードを実行すると、Oz()はfalse、Hki()は"skipped"、
#     gki()は{status:204,ok:false}を返し、net.fetchは一度も呼ばれない
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルのディレクトリ
COMMON_SH="$SCRIPT_DIR/../scripts/patches/_common.sh"           # パッチ共通の補助関数
APP_ASAR_SH="$SCRIPT_DIR/../scripts/patches/app-asar.sh"        # パッチ段階の実行補助
UPDATER_SH="$SCRIPT_DIR/../scripts/patches/updater.sh"          # 検証対象の更新向けパッチ
# 実バンドルのルート。CLAUDE_DESKTOP_737095_DIRは旧名で、後方互換のために残す
REAL_BUNDLE_DIR="${CLAUDE_DESKTOP_REAL_BUNDLE_DIR:-${CLAUDE_DESKTOP_737095_DIR:-/tmp/opencode/suse-probe-18/probe/app}}/.vite/build"
# Acornを含むnode_modulesの明示指定。空ならrequire_acorn_pathが既定の候補を探す
ACORN_NODE_PATH="${CLAUDE_DESKTOP_ACORN_NODE_PATH:-}"

#
# @brief テスト用の一時ディレクトリを用意し、パッチを読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global main_js パッチ対象のメイン側バンドル (本関数で設定する)
# @global project_root リポジトリのルート (本関数で設定する)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	main_js="$TEST_TMP/index.js"
	project_root="$SCRIPT_DIR/.."
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/_common.sh
	source "$COMMON_SH"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/app-asar.sh
	source "$APP_ASAR_SH"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/updater.sh
	source "$UPDATER_SH"
	# 標準入力から読むnodeはカレントディレクトリ基準でacornを探すため、
	# リポジトリ直下のnode_modules/acornを拾わないよう一時ディレクトリへ移る
	cd "$TEST_TMP" || return 1
	# トークン経路の検証用に、acornの解決だけを失敗させる前処理を置く
	cat > "$TEST_TMP/no-acorn.cjs" <<-'EOF'
		const Module = require('module');
		const resolve = Module._resolveFilename;
		Module._resolveFilename = function (request, ...rest) {
			if (request === 'acorn' || request.startsWith('acorn/')) {
				const err = new Error("Cannot find module 'acorn'");
				err.code = 'MODULE_NOT_FOUND';
				throw err;
			}
			return resolve.call(this, request, ...rest);
		};
	EOF
}

#
# @brief Acornを読めない状態でコマンドを実行し、トークン経路を検証する
# @param $@ bats の run に渡すコマンドと引数
# @note Debian/Ubuntuのnpmはnode-acornを大域の検索パスに入れるため、
#       NODE_PATHを空にしてカレントディレクトリを移すだけでは
#       require('acorn')が成功し、Acorn経路が走ってしまう
#
run_without_acorn() {
	NODE_OPTIONS="--require \"$TEST_TMP/no-acorn.cjs\"" NODE_PATH='' PATCH_WORK_DIR='' \
		run "$@"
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
# @brief 3つの更新経路を持つ最小のバンドルを書く
# @global TEST_TMP 書き込み先の一時ディレクトリ (参照のみ)
# @global main_js 書き込むファイル (参照のみ)
# @note 識別子は実際のminify名ではなく、パッチが構造だけで対象を決めることを示す
#
write_updater_fixture() {
	cat > "$main_js" << 'FIXTURE'
const tz={forceInstalled:!1};const u={app:{isPackaged:!0,getPath:()=>"/app"},net:{fetch:()=>{throw new Error("NET_FETCH_CALLED")}}};const n={default:{dirname:()=>"/app",resolve:()=>"/app/update.exe"}};const a={default:{existsSync:()=>!0}};function la(){return!1}
function tgi(){return N.info("[updater] App is not installed, not enabling auto-updates"),Z("desktop_update_disabled",{reason:"not_installed"})}
function Zz(){if(tz.forceInstalled)return!0;if(process.platform!=="win32")return u.app.isPackaged;if(!u.app.isPackaged)return!1;if(la())return!0;let e=n.default.dirname(u.app.getPath("exe")),t=n.default.resolve(e,"..","update.exe");return a.default.existsSync(t)}
async function Wq(){let e=!Tz.isManualCheck&&await BCi();if(kz)return N.info("[updater] Skipping update check: held for the move to the modern installer"),"skipped";if(J().autoUpdate.disabled)return N.info("[updater] Skipping update check: auto-updates disabled by enterprise policy"),Nki(),"skipped";return"checked"}
async function Vk(e){return u.net.fetch(dki(qOi,"msix",e))}
FIXTURE
}

@test "applies the three Linux updater guards without minified identifiers" {
	write_updater_fixture
	run patch_disable_auto_updater
	[[ $status -eq 0 ]]
	[[ $output == *'Oz(): Linux returns false'* ]]
	[[ $output == *'Hki(): Linux returns'* ]]
	[[ $output == *'gki(): Linux returns {status:204,ok:false}'* ]]
	grep -qF 'function Zz(){if(process.platform==="linux")return!1;if(tz.forceInstalled)' "$main_js"
	grep -qF 'async function Wq(){if(process.platform==="linux")return"skipped";' "$main_js"
	grep -qF 'async function Vk(e){if(process.platform==="linux")return{status:204,ok:!1};return' "$main_js"
}

@test "second run keeps the bundle byte-identical" {
	write_updater_fixture
	patch_disable_auto_updater > /dev/null
	cp "$main_js" "$TEST_TMP/once.js"
	run patch_disable_auto_updater
	[[ $status -eq 0 ]]
	[[ $output == *'already'* ]]
	cmp "$main_js" "$TEST_TMP/once.js"
}

@test "a missing or ambiguous anchor fails closed without writing" {
	# 3つ組 : ケース名、固定データを壊すsedの式、期待する診断
	local -a cases=(
		'missing Oz anchor'
		's/process\.platform!=="win32")return u\.app\.isPackaged/process.platform!=="linux")return u.app.isPackaged/'
		'Oz() auto-update gate'
		'missing Hki anchor'
		's/auto-updates disabled by enterprise policy/enterprise policy/'
		'Hki() update-check entry'
		'ambiguous Hki anchor'
		'$a async function Other(){return N.info("[updater] Skipping update check: auto-updates disabled by enterprise policy"),"skipped"}'
		'ambiguous: 2 sites'
		'missing gki anchor'
		's/"msix"/"msix-v2"/'
		'gki() update-metadata fetch'
	)
	local i
	for (( i = 0; i < ${#cases[@]}; i += 3 )); do
		write_updater_fixture
		sed -i "${cases[i + 1]}" "$main_js"
		cp "$main_js" "$TEST_TMP/before.js"
		run patch_disable_auto_updater
		if [[ $status -eq 0 || $output != *"${cases[i + 2]}"* ]] ||
			! cmp "$main_js" "$TEST_TMP/before.js"; then
			echo "case: ${cases[i]}: $output"
			return 1
		fi
	done
}

# Oracle MAJOR #4 : 一意なアンカーを含む関数を波括弧の対応で特定する
# 直前に閉じた零引数のasync function(Vki)へガードを入れてはいけない
@test "Hki with parameters after a closed zero-arg async function patches the enclosing function" {
	printf '%s' \
		'function la(){return!1}function tgi(){return N.info("[updater] App is not installed, not enabling auto-updates"),Z("desktop_update_disabled")}function Zz(){if(tz.forceInstalled)return!0;if(process.platform!=="win32")return u.app.isPackaged;if(!u.app.isPackaged)return!1;return!0}async function Vki(){return"vki"}async function Hki(a,b){if(a)return N.info("[updater] Skipping update check: auto-updates disabled by enterprise policy"),"skipped";return b?"checked":"none"}async function Vk(e){return u.net.fetch(dki(qOi,"msix",e))}' \
		> "$main_js"
	run patch_disable_auto_updater
	[[ $status -eq 0 ]]
	grep -qF 'function Zz(){if(process.platform==="linux")return!1;if(tz.forceInstalled)' "$main_js"
	grep -qF 'async function Hki(a,b){if(process.platform==="linux")return"skipped";' "$main_js"
	grep -qF 'async function Vki(){return"vki"}' "$main_js"
	[[ $(grep -o 'process.platform==="linux"' "$main_js" | wc -l) -eq 3 ]]
}

# Oracle round-2 MAJOR #2 : コメント内の偽の async function 見出しや
# コメント化したログ文字列に釣られて、本物の Hki() を未ガードのまま
# 成功にしてはいけない。Acornが無い隔離環境でも同じ結果にする。
@test "a commented-out function head cannot shadow the real Hki anchor" {
	write_updater_fixture
	sed -i 's|async function Wq(){|/* N.info("[updater] Skipping update check: auto-updates disabled by enterprise policy") *//* async function fake() { */async function Wq(){|' "$main_js"

	run patch_disable_auto_updater
	[[ $status -eq 0 ]]
	[[ $output == *'Hki(): Linux returns "skipped" at the entry point (fn: Wq)'* ]]
	grep -qF 'async function Wq(){if(process.platform==="linux")return"skipped";' "$main_js"
	grep -qF '/* async function fake() { */async function Wq(){' "$main_js"
	[[ $(grep -o 'process.platform==="linux"' "$main_js" | wc -l) -eq 3 ]]
	node --check "$main_js"

	# Acornを解決できない隔離環境では、コメントと文字列を伏せた
	# トークン走査へ落ちる。同じ入力から同じガード位置にする。
	write_updater_fixture
	sed -i 's|async function Wq(){|/* N.info("[updater] Skipping update check: auto-updates disabled by enterprise policy") *//* async function fake() { */async function Wq(){|' "$main_js"
	run_without_acorn patch_disable_auto_updater
	[[ $status -eq 0 ]]
	grep -qF 'async function Wq(){if(process.platform==="linux")return"skipped";' "$main_js"
	[[ $(grep -o 'process.platform==="linux"' "$main_js" | wc -l) -eq 3 ]]
	node --check "$main_js"
}

# Oracle MAJOR #4 : アンカーを内包するasync functionが無ければ、
# 手前の閉じた関数を流用せずに失敗する
@test "Hki with no enclosing async function fails closed without writing" {
	printf '%s' \
		'function la(){return!1}function tgi(){return N.info("[updater] App is not installed, not enabling auto-updates"),Z("desktop_update_disabled")}function Zz(){if(tz.forceInstalled)return!0;if(process.platform!=="win32")return u.app.isPackaged;if(!u.app.isPackaged)return!1;return!0}async function Vki(){return"vki"}function Hki(){return N.info("[updater] Skipping update check: auto-updates disabled by enterprise policy"),"skipped"}async function Vk(e){return u.net.fetch(dki(qOi,"msix",e))}' \
		> "$main_js"
	cp "$main_js" "$TEST_TMP/before.js"
	run patch_disable_auto_updater
	[[ $status -ne 0 ]]
	[[ $output == *'Hki() update-check entry (no enclosing async function)'* ]]
	cmp "$main_js" "$TEST_TMP/before.js"
}

#
# @brief 適用後の3関数をLinuxとして実行し、戻り値をJSONで出力する
# @global main_js 実行対象の適用済みバンドル (参照のみ)
# @note net.fetchが呼ばれると例外になり、statusが0以外になる
#
run_updater_runtime() {
	run env FIXTURE="$main_js" node << 'RUNTIME'
const fs = require('fs');
const vm = require('vm');
const src = fs.readFileSync(process.env.FIXTURE, 'utf8');

function extract(name) {
    let start = src.indexOf('function ' + name + '(');
    if (start < 0) {
        throw new Error('missing function ' + name);
    }
    if (src.slice(Math.max(0, start - 6), start) === 'async ') {
        start -= 6;
    }
    let depth = 0;
    let i = src.indexOf('{', start);
    for (; i < src.length; i += 1) {
        if (src[i] === '{') {
            depth += 1;
        } else if (src[i] === '}') {
            depth -= 1;
            if (depth === 0) {
                i += 1;
                break;
            }
        }
    }
    return src.slice(start, i);
}

const sandbox = {
    process: { platform: 'linux', env: {} },
    console,
    tz: { forceInstalled: true },
    Tz: { isManualCheck: true },
    kz: false,
    BCi: async () => false,
    N: { info: () => undefined },
    Nki: () => undefined,
    J: () => ({ autoUpdate: { disabled: false } }),
    dki: () => 'https://example.invalid/update',
    qOi: '/base',
    u: {
        app: { isPackaged: true, getPath: () => '/app' },
        net: { fetch: () => { throw new Error('NET_FETCH_CALLED'); } }
    },
    n: { default: { dirname: () => '/app', resolve: () => '/app/update.exe' } },
    a: { default: { existsSync: () => true } },
    la: () => false
};
sandbox.global = sandbox;

const code = '(async () => {' +
    extract('Zz') + ';' +
    extract('Wq') + ';' +
    extract('Vk') + ';' +
    'return { oz: Zz(), hki: await Wq(), gki: await Vk({}) };' +
    '})()';

vm.runInNewContext(code, sandbox)
    .then((result) => { console.log(JSON.stringify(result)); })
    .catch((error) => { console.error(error.message); process.exit(1); });
RUNTIME
}

@test "runtime: Oz is false even with forceInstalled, Hki is skipped, gki is 204 and net.fetch is never called" {
	local shape
	for shape in 'three-arg msix' '19.x no-store'; do
		write_updater_fixture
		[[ $shape == 19.x* ]] && use_no_store_fixture
		run patch_disable_auto_updater
		[[ $status -eq 0 ]] || { echo "case: $shape: $output"; return 1; }
		run_updater_runtime
		if [[ $status -ne 0 ||
			$output != '{"oz":false,"hki":"skipped","gki":{"status":204,"ok":false}}' ]]; then
			echo "case: $shape: $output"
			return 1
		fi
	done
}

@test "real bundle updater sites are patched and the second run is byte-identical" {
	local real_main
	real_main=$(grep -lF '[updater] App is not installed, not enabling auto-updates' "$REAL_BUNDLE_DIR"/index.chunk-*.js 2>/dev/null | head -n 1)
	if [[ -z $real_main ]]; then
		skip "real bundle is not available at $REAL_BUNDLE_DIR"
	fi
	# 実バンドルは1行が数MBあり、文字列内の"//"がコメント扱いになるため、
	# トークン走査では解析できない。ビルドと同じAcorn経由で検証する。
	local acorn_path
	require_acorn_path
	cp "$real_main" "$main_js"
	NODE_PATH="$acorn_path" PATCH_WORK_DIR='' run patch_disable_auto_updater
	[[ $status -eq 0 ]]
	grep -qF 'if(process.platform==="linux")return!1;' "$main_js"
	grep -qF 'return"skipped";' "$main_js"
	grep -qF 'return{status:204,ok:!1};' "$main_js"
	# 実バンドルにはNode 22のnode --checkが読めない構文があるため(未パッチでも同じ)、
	# js-parse-check.cjsと同じAcornの構文解析で確かめる。
	NODE_PATH="$acorn_path" node -e "
		const fs = require('fs');
		require('acorn').parse(fs.readFileSync(process.argv[1], 'utf8'), { ecmaVersion: 'latest', sourceType: 'script' });
	" "$main_js"
	cp "$main_js" "$TEST_TMP/once.js"
	NODE_PATH="$acorn_path" PATCH_WORK_DIR='' run patch_disable_auto_updater
	[[ $status -eq 0 ]]
	cmp "$main_js" "$TEST_TMP/once.js"
}

#
# @brief 18.xのgkiの形 (builderが2引数 (param,"msix")) へ固定データを書き換える
# @global main_js 書き換えるファイル (参照のみ)
#
use_two_arg_msix_fixture() {
	sed -i 's|async function Vk(e){return u.net.fetch(dki(qOi,"msix",e))}|async function Vk(e){return u.net.fetch(dki(e,"msix"))}|' "$main_js"
	grep -qF 'async function Vk(e){return u.net.fetch(dki(e,"msix"))}' "$main_js"
}

#
# @brief Acornを解決できるNODE_PATHをacorn_pathへ設定する。無ければ試験をスキップする
# @global acorn_path Acornを含むnode_modulesのパス (本関数で設定する)
# @note skipはサブシェルでは効かないため、呼び出し側のシェルで直接実行する
#
require_acorn_path() {
	local candidate
	local -a candidates=()

	# 明示指定を最優先し、次にCIと同じリポジトリ直下、ビルドツリーの順に探す
	if [[ -n $ACORN_NODE_PATH ]]; then
		candidates+=("$ACORN_NODE_PATH")
	fi
	candidates+=(
		"$SCRIPT_DIR/../node_modules"
		"$SCRIPT_DIR/../build/node_modules"
	)
	for candidate in "${candidates[@]}"; do
		if [[ -d $candidate/acorn ]]; then
			acorn_path="$(cd "$candidate" && pwd)"
			return 0
		fi
	done
	skip "acorn is not available (set CLAUDE_DESKTOP_ACORN_NODE_PATH or install acorn@8.19.0 in the repository root)"
}

@test "18.x two-arg msix builder is patched on the Acorn-less token path" {
	write_updater_fixture
	use_two_arg_msix_fixture
	run_without_acorn patch_disable_auto_updater
	[[ $status -eq 0 ]]
	[[ $output == *'gki(): Linux returns {status:204,ok:false}'* ]]
	grep -qF 'async function Vk(e){if(process.platform==="linux")return{status:204,ok:!1};return u.net.fetch(dki(e,"msix"))}' "$main_js"
	[[ $(grep -o 'process.platform==="linux"' "$main_js" | wc -l) -eq 3 ]]
	node --check "$main_js"
}

# 条件を緩めて別の関数を巻き込まないこと。次のどれもgkiとは認めず、
# 何も書き換えずに失敗する (AST経路とトークン経路の両方)
@test "loosened gki shapes fail closed without writing on both paths" {
	local acorn_path
	require_acorn_path
	local from='async function Vk(e){return u.net.fetch(dki(qOi,"msix",e))}'
	local -a variants=(
		'function Vk(e){return u.net.fetch(dki(e,"msix"))}'
		'async function Vk(e){return u.net.fetch(dki(e,"msix-v2"))}'
		'async function Vk(e){return u.net.fetch(dki(x,"msix"))}'
		'async function Vk(e,t){return u.net.fetch(dki(e,"msix"))}'
		'async function Vk(){return u.net.fetch(dki(e,"msix"))}'
		'async function Vk(e){return u.net.fetch(dki(qOi,"msix",x))}'
		'async function Vk(e){return u.net.fetch(dki(e,"msix",qOi))}'
		'async function Vk(e){return u.net.fetch(dki(e,"msix","msix"))}'
		'async function Vk(e){return u.net.fetch(dki(e,"msix"),1)}'
		'async function Vk(e){let t=1;return u.net.fetch(dki(e,"msix"))}'
		'async function Vk(e){return u.net.get(dki(e,"msix"))}'
		'async function Vk(e){return dki(e,"msix")}'
	)
	# fetchの第2引数は{cache:"no-store"}だけを受け付ける
	local init
	for init in '{cache:"reload"}' '{cache:"no-store",method:"POST"}' \
		'{method:"no-store"}' '{cache:x}' '{...e}' '{}' 'e' '{cache:"no-store"},1'; do
		variants+=("async function Vk(e){return u.net.fetch(dki(e,\"msix\"),$init)}")
	done
	local variant
	local env_mode
	for variant in "${variants[@]}"; do
		for env_mode in ast token; do
			write_updater_fixture
			local replaced
			replaced=$(<"$main_js")
			replaced=${replaced/"$from"/"$variant"}
			printf '%s\n' "$replaced" > "$main_js"
			cp "$main_js" "$TEST_TMP/before.js"
			if [[ $env_mode == ast ]]; then
				NODE_PATH="$acorn_path" PATCH_WORK_DIR='' run patch_disable_auto_updater
			else
				run_without_acorn patch_disable_auto_updater
			fi
			if [[ $status -eq 0 || $output != *'gki() update-metadata fetch'* ]] ||
				! cmp "$main_js" "$TEST_TMP/before.js"; then
				echo "variant accepted ($env_mode): $variant" >&2
				echo "$output" >&2
				return 1
			fi
		done
	done
}

# 2引数の新形で、builderの2つ目の文字列だけが別物の関数が増えても、
# 本物のgkiだけを書き換える (他は触らず、曖昧にもならない)
@test "a second two-arg fetch with another string is left untouched" {
	write_updater_fixture
	use_two_arg_msix_fixture
	printf '%s\n' 'async function Other(e){return u.net.fetch(dki(e,"squirrel"))}' >> "$main_js"
	run_without_acorn patch_disable_auto_updater
	[[ $status -eq 0 ]]
	grep -qF 'async function Other(e){return u.net.fetch(dki(e,"squirrel"))}' "$main_js"
	[[ $(grep -o 'process.platform==="linux"' "$main_js" | wc -l) -eq 3 ]]
}

@test "two matching msix fetches are ambiguous and fail closed on the token path" {
	write_updater_fixture
	use_two_arg_msix_fixture
	printf '%s\n' 'async function Dup(e){return u.net.fetch(dki(e,"msix"))}' >> "$main_js"
	cp "$main_js" "$TEST_TMP/before.js"
	run_without_acorn patch_disable_auto_updater
	[[ $status -ne 0 ]]
	[[ $output == *'gki() update-metadata fetch (ambiguous: 2 sites)'* ]]
	cmp "$main_js" "$TEST_TMP/before.js"
}

@test "effect check accepts the patch and the second pass is byte-identical" {
	mkdir -p "$TEST_TMP/app.asar.contents/.vite/build"
	main_js="$TEST_TMP/app.asar.contents/.vite/build/index.js"
	write_updater_fixture
	cd "$TEST_TMP" || return 1
	run _run_suse_patch_function patch_disable_auto_updater check
	[[ $status -eq 0 ]]
	local before
	before=$(_patch_bundle_digest)
	run _run_suse_patch_function patch_disable_auto_updater no-check
	[[ $status -eq 0 ]]
	_check_patch_stage_idempotent "$before" "$(_patch_bundle_digest)"
}

#
# @brief 19.xのgkiの形 (2引数builderと{cache:"no-store"}) へ固定データを書き換える
# @global main_js 書き換えるファイル (参照のみ)
#
use_no_store_fixture() {
	sed -i 's|async function Vk(e){return u.net.fetch(dki(qOi,"msix",e))}|async function Vk(e){return u.net.fetch(dki(e,"msix"),{cache:"no-store"})}|' "$main_js"
	grep -qF 'u.net.fetch(dki(e,"msix"),{cache:"no-store"})}' "$main_js"
}

# AST経路とトークン経路のどちらで先に適用しても、もう一方の経路が適用済みと
# 認識する (どちらの経路でも二重に挿入しない)
@test "legacy, 18.x and 19.x msix fetches are patched on both paths and stay idempotent across them" {
	local acorn_path shape first want
	require_acorn_path
	for shape in three-arg two-arg no-store; do
		for first in ast token; do
			write_updater_fixture
			want='u.net.fetch(dki(qOi,"msix",e))}'
			if [[ $shape == two-arg ]]; then
				use_two_arg_msix_fixture
				want='u.net.fetch(dki(e,"msix"))}'
			elif [[ $shape == no-store ]]; then
				use_no_store_fixture
				want='u.net.fetch(dki(e,"msix"),{cache:"no-store"})}'
			fi
			want="async function Vk(e){if(process.platform===\"linux\")return{status:204,ok:!1};return $want"
			if [[ $first == ast ]]; then
				NODE_PATH="$acorn_path" PATCH_WORK_DIR='' run patch_disable_auto_updater
			else
				run_without_acorn patch_disable_auto_updater
			fi
			if [[ $status -ne 0 ||
				$output != *'gki(): Linux returns {status:204,ok:false}'* ]] ||
				! grep -qF "$want" "$main_js" ||
				[[ $(grep -o 'process.platform==="linux"' "$main_js" | wc -l) -ne 3 ]] ||
				! node --check "$main_js"; then
				echo "case: $shape, $first first: $output"
				return 1
			fi
			cp "$main_js" "$TEST_TMP/once.js"
			NODE_PATH="$acorn_path" PATCH_WORK_DIR='' run patch_disable_auto_updater
			if [[ $status -ne 0 ||
				$output != *'gki(): Linux 204 short-circuit already present'* ]] ||
				! cmp "$main_js" "$TEST_TMP/once.js"; then
				echo "case: $shape, $first first, AST rerun: $output"
				return 1
			fi
			run_without_acorn patch_disable_auto_updater
			if [[ $status -ne 0 ||
				$output != *'gki(): Linux 204 short-circuit already present'* ]] ||
				! cmp "$main_js" "$TEST_TMP/once.js"; then
				echo "case: $shape, $first first, token rerun: $output"
				return 1
			fi
		done
	done
}

@test "one-arg and no-store fetches together are ambiguous on both paths" {
	local acorn_path
	require_acorn_path
	write_updater_fixture
	use_no_store_fixture
	printf '%s\n' 'async function Dup(e){return u.net.fetch(dki(e,"msix"))}' >> "$main_js"
	cp "$main_js" "$TEST_TMP/before.js"
	NODE_PATH="$acorn_path" PATCH_WORK_DIR='' run patch_disable_auto_updater
	[[ $status -ne 0 && $output == *'ambiguous'* ]]
	run_without_acorn patch_disable_auto_updater
	[[ $status -ne 0 && $output == *'ambiguous: 2 sites'* ]]
	cmp "$main_js" "$TEST_TMP/before.js"
}
