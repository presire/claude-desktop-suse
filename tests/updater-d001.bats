#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # JavaScriptは文字列リテラルとして渡す、Batsはテストごとにサブシェルで動く
#
# @file updater-d001.bats
# @brief Linuxで自動更新と更新メタデータの取得を止めるパッチ (D-001) の検証
#
# 現行のバンドルには、自動更新の有効判定、更新チェックの入口、
# 更新メタデータの取得という3つの経路がある。Linuxには更新経路が無いため、
# すべてを早期returnで塞ぐ。1つでも塞ぎ漏らすと、起動時や手動チェックで
# net.fetchが走る。
#
# ビルドはacornを必須にするため、acornの経路を検証する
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

#
# @brief テスト用の一時ディレクトリを用意し、パッチを読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global main_js パッチ対象のメイン側バンドル (本関数で設定する)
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
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/_common.sh
	source "$COMMON_SH"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/app-asar.sh
	source "$APP_ASAR_SH"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/updater.sh
	source "$UPDATER_SH"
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
async function Vk(e){return u.net.fetch(dki(e,"msix"),{cache:"no-store"})}
FIXTURE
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

@test "updater: a missing or ambiguous anchor fails closed without writing" {
	require_acorn_path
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
		'ambiguous gki anchor'
		'$a async function Dup(e){return u.net.fetch(dki(e,"msix"),{cache:"no-store"})}'
		'gki() update-metadata fetch (inconsistent or ambiguous'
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

@test "updater: patched entry points never call net.fetch and a rerun is byte-identical" {
	require_acorn_path
	write_updater_fixture
	run patch_disable_auto_updater
	[[ $status -eq 0 ]]
	run_updater_runtime
	[[ $status -eq 0 ]]
	[[ $output == '{"oz":false,"hki":"skipped","gki":{"status":204,"ok":false}}' ]]

	cp "$main_js" "$TEST_TMP/once.js"
	run patch_disable_auto_updater
	[[ $status -eq 0 ]]
	[[ $output == *'already'* ]]
	cmp "$main_js" "$TEST_TMP/once.js"
}
