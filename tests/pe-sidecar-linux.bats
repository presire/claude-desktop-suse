#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # JavaScriptは文字列リテラルとして渡す、Batsはテストごとにサブシェルで動く
#
# @file pe-sidecar-linux.bats
# @brief Windows用PEサイドカーがLinuxで実行されないことを確認する
#
# Windowsの.nupkg由来のバンドルには、GitHubの組み込みMCPサーバーとして
# github-mcp-server.exeが同梱されている
# Linuxでは実行できない
# パッケージ済みのLinuxで.exeをspawnしようとするため、
# 接続関数の先頭で明示的な未対応エラーを返すパッチを当てる
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルのディレクトリ
COMMON_SH="$SCRIPT_DIR/../scripts/patches/_common.sh"           # パッチ共通の補助関数
PE_SH="$SCRIPT_DIR/../scripts/patches/pe-sidecar.sh"            # 検証対象のPEサイドカー向けパッチ

#
# @brief テスト用の一時ディレクトリを用意し、パッチを読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global main_js パッチ対象のメイン側バンドル (本関数で設定する)
# @global project_root リポジトリのルート (本関数で設定する)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	export HOME="$TEST_TMP/home"
	export XDG_CONFIG_HOME="$TEST_TMP/config"
	export XDG_CACHE_HOME="$TEST_TMP/cache"
	export XDG_DATA_HOME="$TEST_TMP/data"
	export XDG_STATE_HOME="$TEST_TMP/state"
	export XDG_RUNTIME_DIR="$TEST_TMP/runtime"
	mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" \
		"$XDG_STATE_HOME" "$XDG_RUNTIME_DIR" "$TEST_TMP/build"
	chmod 700 "$XDG_RUNTIME_DIR"
	printf '%s\n' '// main chunk placeholder' > "$TEST_TMP/build/index.chunk-main.js"
	main_js="$TEST_TMP/build/index.chunk-main.js"
	project_root="$SCRIPT_DIR/.."
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/_common.sh
	source "$COMMON_SH"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/pe-sidecar.sh
	source "$PE_SH"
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
# @brief GitHub組み込みMCPのチャンクに似た最小のファイルを書き込む
# @global TEST_TMP 書き込み先の一時ディレクトリ (参照のみ)
# @return 0: 書き込めた、1: 書き込めなかった
#
write_github_fixture() {
	cat > "$TEST_TMP/build/index.chunk-BD.js" << 'FIXTURE'
"use strict";const a=require("electron");let r=require("node:path"),i=require("node:fs");const l="github-mcp-server.exe";let __access=0,__spawn=0;function d(){if(a.app.isPackaged)return r.default.join(process.resourcesPath,"app.asar.unpacked","resources","github-mcp","l");return process.env.CLAUDE_DESKTOP_GITHUB_MCP_BINARY||r.default.join(a.app.getAppPath(),"resources","github-mcp",l)}exports.connectGithubBuiltinMcp=async function(e,l,g,_=s,x){let v=d();try{await i.default.promises.access(v)}catch{}__access+=1;__spawn+=1;return"SPAWNED"};
FIXTURE
}

@test "pe-sidecar: guards the 20.3155.2 inline export once and keeps it on a second run" {
	write_github_fixture
	run patch_pe_sidecar_linux_guard
	[[ $status -eq 0 ]]
	[[ $output == *'refuses the Windows .exe on Linux'* ]]
	grep -qF 'async function(e,l,g,_=s,x){if(process.platform==="linux"&&' "$TEST_TMP/build/index.chunk-BD.js"
	node --check "$TEST_TMP/build/index.chunk-BD.js"
	cp "$TEST_TMP/build/index.chunk-BD.js" "$TEST_TMP/once.js"
	run patch_pe_sidecar_linux_guard
	[[ $status -eq 0 ]]
	[[ $output == *'already present'* ]]
	cmp "$TEST_TMP/build/index.chunk-BD.js" "$TEST_TMP/once.js"
}

@test "pe-sidecar: a missing connectGithubBuiltinMcp export fails closed" {
	write_github_fixture
	sed -i 's/exports\.connectGithubBuiltinMcp=/exports.other=/' "$TEST_TMP/build/index.chunk-BD.js"
	cp "$TEST_TMP/build/index.chunk-BD.js" "$TEST_TMP/before.js"
	run patch_pe_sidecar_linux_guard
	[[ $status -ne 0 ]]
	[[ $output == *'connectGithubBuiltinMcp'* ]]
	cmp "$TEST_TMP/build/index.chunk-BD.js" "$TEST_TMP/before.js"
}

@test "pe-sidecar: runtime packaged and unpackaged Linux throw before access or spawn, env override still runs" {
	write_github_fixture
	patch_pe_sidecar_linux_guard > /dev/null
	run env FIXTURE="$TEST_TMP/build/index.chunk-BD.js" node << 'RUNTIME'
const fs = require('fs');
const vm = require('vm');
const src = fs.readFileSync(process.env.FIXTURE, 'utf8');

function extract(head) {
    const start = src.indexOf(head);
    if (start < 0) {
        throw new Error('missing ' + head);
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

async function run(packaged, env) {
    const sandbox = {
        process: { platform: 'linux', env: env || {} },
        __dirname: '/app/resources/app.asar/.vite/build',
        require: () => ({ app: { isPackaged: packaged, getAppPath: () => '/app' } }),
        d: () => '/app/resources/github-mcp/github-mcp-server.exe',
        s: undefined,
        exports: {},
        i: { default: { promises: { access: async () => undefined } } },
        __access: 0,
        __spawn: 0
    };
    sandbox.global = sandbox;
    const code = '(async () => {' + extract('exports.connectGithubBuiltinMcp=') + ';' +
        'try { return { spawned: await exports.connectGithubBuiltinMcp({}, "token") }; }' +
        'catch (error) { return { message: error.message }; }' +
        '})()';
    const result = await vm.runInNewContext(code, sandbox);
    result.access = sandbox.__access;
    result.spawn = sandbox.__spawn;
    return result;
}

(async () => {
    const blocked = await run(true);
    const unpackagedBlocked = await run(false);
    const allowed = await run(false, { CLAUDE_DESKTOP_GITHUB_MCP_BINARY: '/usr/bin/linux-mcp' });
    console.log(JSON.stringify({ blocked, unpackagedBlocked, allowed }));
})().catch((error) => { console.error(error.message); process.exit(1); });
RUNTIME
	[[ $status -eq 0 ]]
	[[ $output == *'"blocked":{"message":"[github-mcp] the bundled GitHub MCP server is a Windows executable and cannot run on Linux'* ]]
	[[ $output == *'"unpackagedBlocked":{"message":"[github-mcp] the bundled GitHub MCP server is a Windows executable and cannot run on Linux'* ]]
	[[ $output == *'"access":0,"spawn":0'* ]]
	[[ $output == *'"allowed":{"spawned":"SPAWNED","access":1,"spawn":1}'* ]]
}
