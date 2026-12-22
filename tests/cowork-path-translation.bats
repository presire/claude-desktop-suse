#!/usr/bin/env bats
#
# @file cowork-path-translation.bats
# @brief cowork-vm-service.jsにあるゲスト側パスの変換関数のテスト
#
# 各テストはサービス本体のexportをrequireして直接呼ぶ (Debian 1a703a6)
# サービスはrequire.mainのときだけソケットサーバーを起動するため
# requireでは待ち受けない
# 読み込み時にログ用の~/.config/Claude/logsが作られるので
# setupでHOMEを一時領域へ隔離し、実ユーザーのファイルに触れない
#

# テスト対象の関数を読み込むNode.jsの前置き
# 各テストの先頭に付けられるよう変数に入れておく

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"

NODE_PREAMBLE='
const path = require("path");
const os = require("os");

// サービス本体をrequireする。ソケットサーバーはrequire.mainのときだけ
// 起動するため、requireでは待ち受けも副作用も起きない (ログ用の
// ~/.config/Claude/logsだけは作られるので、setupでHOMEを隔離する)。
const {
    translateGuestPath,
    buildMountMap,
    resolvePluginRoot,
    cleanSpawnArgs,
    resolveWorkDir,
    buildSpawnEnv,
    resolveAppSubpath,
    resolveHomeSubpath,
    validateSessionMount,
    HostBackend,
} = require("'"${SCRIPT_DIR}"'/../scripts/cowork-vm-service.js");

// アプリはsubpathをpath.relative("/", 絶対パス)の形で送る
const sub = (p) => path.relative("/", p);
const homeSub = (p) => sub(path.join(os.homedir(), p));

// Helper: simple assertion
function assert(condition, msg) {
    if (!condition) {
        process.stderr.write("ASSERTION FAILED: " + msg + "\n");
        process.exit(1);
    }
}

function assertNull(val, msg) {
    assert(val === null, msg + " (got: " + JSON.stringify(val) + ")");
}

function assertEqual(actual, expected, msg) {
    assert(actual === expected,
        msg + " expected=" + JSON.stringify(expected) +
        " actual=" + JSON.stringify(actual));
}

function assertDeepEqual(actual, expected, msg) {
    const a = JSON.stringify(actual);
    const e = JSON.stringify(expected);
    assert(a === e, msg + " expected=" + e + " actual=" + a);
}

// 表形式のテスト用。例外で落ちてもケース名が分かるようにする
function forCases(cases, check) {
    for (const row of cases) {
        try {
            check(...row);
        } catch (e) {
            process.stderr.write("case: " + row[0] + "\n");
            throw e;
        }
    }
}
'

#
# @brief テスト用の一時ディレクトリを用意し、Node.js側からも使えるよう環境変数へ出す
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	# require時に~/.config/Claude/logsを作るため、HOMEは必ず隔離する
	export HOME="$TEST_TMP/home"
	mkdir -p "$HOME"
	unset XDG_CONFIG_HOME COWORK_VM_DEBUG
}

#
# @brief テスト用の一時ディレクトリを削除する
# @global TEST_TMP 削除する一時ディレクトリ (参照のみ)
#
teardown() {
	if [[ -n "$TEST_TMP" && -d "$TEST_TMP" ]]; then
		rm -rf "$TEST_TMP"
	fi
}

# ゲストパスの変換 (translateGuestPath)

@test "translateGuestPath: returns null for missing input, foreign prefix, empty map and unknown mount" {
	run node -e "${NODE_PREAMBLE}
const map = {'.skills': '/x'};
const file = '/sessions/abc/mnt/skills/file';
forCases([
    ['null input', null, map],
    ['undefined input', undefined, map],
    ['empty input', '', map],
    ['regular path', '/home/user/file', map],
    ['tmp prefix', '/tmp/sessions/abc/mnt/skills/f', map],
    ['null map', file, null],
    ['empty map', file, {}],
    ['unknown mount', '/sessions/abc/mnt/unknown/file',
        {'skills': '/home/user/skills'}],
], (label, guestPath, mountMap) => {
    assertNull(translateGuestPath(guestPath, mountMap), label);
});
"
	[[ "$status" -eq 0 ]]
}

@test "translateGuestPath: translates mount names and rest paths to host paths" {
	run node -e "${NODE_PREAMBLE}
const skills = '/home/user/skills';
const config = '/home/user/.config/Claude/skills';
const data = {'data': '/home/user/data'};
forCases([
    ['exact match', '/sessions/abc/mnt/.skills/somefile',
        {'.skills': config}, config + '/somefile'],
    ['dot-prefix fallback', '/sessions/x/mnt/skills/file',
        {'.skills': config}, config + '/file'],
    ['dot-stripped fallback', '/sessions/x/mnt/.skills/file',
        {'skills': skills}, skills + '/file'],
    ['no rest path', '/sessions/abc/mnt/skills', {'skills': skills}, skills],
    ['deep rest path', '/sessions/abc/mnt/data/a/b/c/d.txt',
        {'data': '/opt/data'}, '/opt/data/a/b/c/d.txt'],
    ['normalized dots', '/sessions/abc/mnt/data/./subdir/./file',
        data, '/home/user/data/subdir/file'],
    ['no-dot mount name', '/sessions/x/mnt/skills/file',
        {'skills': skills}, skills + '/file'],
], (label, guestPath, mountMap, expected) => {
    assertEqual(translateGuestPath(guestPath, mountMap), expected, label);
});
"
	[[ "$status" -eq 0 ]]
}

@test "translateGuestPath: blocks path traversal via .." {
	run node -e "${NODE_PREAMBLE}
assertNull(translateGuestPath(
    '/sessions/abc/mnt/data/../../../etc/passwd',
    {'data': '/home/user/data'}
), 'traversal blocked');
"
	[[ "$status" -eq 0 ]]
}

# マウントマップの構築 (buildMountMap)

@test "buildMountMap: returns empty object when both args null" {
	run node -e "${NODE_PREAMBLE}
assertDeepEqual(buildMountMap(null, null), {}, 'both null');
assertDeepEqual(buildMountMap(undefined, undefined), {}, 'both undefined');
"
	[[ "$status" -eq 0 ]]
}

@test "buildMountMap: builds from mountBinds Map only" {
	run node -e "${NODE_PREAMBLE}
const binds = new Map([['skills', '/host/skills'], ['data', '/host/data']]);
const result = buildMountMap(null, binds);
assertDeepEqual(result, {'skills': '/host/skills', 'data': '/host/data'},
    'mountBinds only');
"
	[[ "$status" -eq 0 ]]
}

@test "buildMountMap: builds from additionalMounts only" {
	run node -e "${NODE_PREAMBLE}
const additional = {
    '.skills': { path: homeSub('.config/Claude/skills'), mode: 'ro' },
    '.claude': { path: homeSub('.claude'), mode: 'rw' }
};
const result = buildMountMap(additional, null);
const home = os.homedir();
assertEqual(result['.skills'],
    path.join(home, '.config/Claude/skills'),
    'skills path');
assertEqual(result['.claude'],
    path.join(home, '.claude'),
    'claude path');
"
	[[ "$status" -eq 0 ]]
}

@test "buildMountMap: additionalMounts takes precedence over mountBinds" {
	run node -e "${NODE_PREAMBLE}
const binds = new Map([['skills', '/host/old-skills']]);
const additional = {
    'skills': { path: homeSub('new-skills'), mode: 'ro' }
};
const result = buildMountMap(additional, binds);
const expected = path.join(os.homedir(), 'new-skills');
assertEqual(result['skills'], expected, 'precedence');
"
	[[ "$status" -eq 0 ]]
}

@test "buildMountMap: rejects paths that escape home directory" {
	run node -e "${NODE_PREAMBLE}
const additional = {
    'good': { path: homeSub('.config/Claude/skills'), mode: 'ro' },
    'bad': { path: '../../etc', mode: 'rw' }
};
const result = buildMountMap(additional, null);
assert(Object.keys(result).length === 1, 'only good entry');
assert('good' in result, 'good present');
assert(!('bad' in result), 'bad rejected');
"
	[[ "$status" -eq 0 ]]
}

@test "buildMountMap: skips entries without .path" {
	run node -e "${NODE_PREAMBLE}
const additional = {
    'good': { path: homeSub('valid/path'), mode: 'ro' },
    'bad1': { mode: 'rw' },
    'bad2': null
};
const result = buildMountMap(additional, null);
assert(Object.keys(result).length === 1, 'only one entry');
assert('good' in result, 'good entry present');
assert(!('bad1' in result), 'bad1 excluded');
assert(!('bad2' in result), 'bad2 excluded');
"
	[[ "$status" -eq 0 ]]
}

# 起動引数の整形 (cleanSpawnArgs)

@test "cleanSpawnArgs: leaves args without guest paths unchanged" {
	run node -e "${NODE_PREAMBLE}
const skills = {'skills': '/host/skills'};
forCases([
    ['no guest paths', ['--flag', 'value', '--other'], skills],
    ['--plugin-dir outside /sessions/',
        ['--plugin-dir', '/usr/local/plugins'], skills],
    ['dangling flag at end', ['--verbose', '--plugin-dir'], skills],
    ['empty args', [], {}],
], (label, args, mountMap) => {
    assertDeepEqual(cleanSpawnArgs([...args], mountMap), args, label);
});
"
	[[ "$status" -eq 0 ]]
}

@test "cleanSpawnArgs: strips --plugin-dir when no mapping found" {
	run node -e "${NODE_PREAMBLE}
const result = cleanSpawnArgs(
    ['--plugin-dir', '/sessions/abc/mnt/unknown/dir'],
    {'skills': '/host/skills'}
);
assertDeepEqual(result, [], 'stripped');
"
	[[ "$status" -eq 0 ]]
}

@test "cleanSpawnArgs: handles multiple --add-dir and --plugin-dir flags" {
	mkdir -p "${TEST_TMP}/plug/.claude-plugin"
	printf '{}' > "${TEST_TMP}/plug/.claude-plugin/plugin.json"

	run node -e "${NODE_PREAMBLE}
const result = cleanSpawnArgs(
    [
        '--add-dir', '/sessions/s/mnt/data/a',
        '--plugin-dir', '/sessions/s/mnt/plug',
        '--add-dir', '/sessions/s/mnt/data/b',
        '--plugin-dir', '/sessions/s/mnt/missing'
    ],
    {'data': '/host/data', 'plug': '${TEST_TMP}/plug'}
);
assertDeepEqual(result,
    [
        '--add-dir', '/host/data/a',
        '--plugin-dir', '${TEST_TMP}/plug',
        '--add-dir', '/host/data/b'
    ],
    'multiple flags');
"
	[[ "$status" -eq 0 ]]
}

@test "cleanSpawnArgs: preserves other args around translated flags" {
	run node -e "${NODE_PREAMBLE}
const result = cleanSpawnArgs(
    ['--verbose', '--add-dir', '/sessions/s/mnt/data/x', '--output', 'json'],
    {'data': '/host/data'}
);
assertDeepEqual(result,
    ['--verbose', '--add-dir', '/host/data/x', '--output', 'json'],
    'surrounding args preserved');
"
	[[ "$status" -eq 0 ]]
}

# プラグインルートの解決 (resolvePluginRoot)

@test "resolvePluginRoot: finds the root at the same level, parent and grandparent" {
	# 上の階層の目印が他のケースに効かないよう、ケースごとに別の木を作る
	mkdir -p "${TEST_TMP}/same/.claude-plugin"
	printf '{}' > "${TEST_TMP}/same/.claude-plugin/plugin.json"
	mkdir -p "${TEST_TMP}/parent/.claude-plugin" "${TEST_TMP}/parent/skills"
	printf '{}' > "${TEST_TMP}/parent/.claude-plugin/plugin.json"
	mkdir -p "${TEST_TMP}/grand/a/b"
	printf '{}' > "${TEST_TMP}/grand/manifest.json"

	run node -e "${NODE_PREAMBLE}
forCases([
    ['same level', 'same', 'same'],
    ['walked up one', 'parent/skills', 'parent'],
    ['walked up two (manifest.json)', 'grand/a/b', 'grand'],
], (label, start, root) => {
    assertEqual(resolvePluginRoot('${TEST_TMP}/' + start),
        '${TEST_TMP}/' + root, label);
});
"
	[[ "$status" -eq 0 ]]
}

@test "resolvePluginRoot: returns original path when no plugin root found" {
	mkdir -p "${TEST_TMP}/empty/dir"

	run node -e "${NODE_PREAMBLE}
assertEqual(
    resolvePluginRoot('${TEST_TMP}/empty/dir'),
    '${TEST_TMP}/empty/dir',
    'no root found');
"
	[[ "$status" -eq 0 ]]
}

@test "resolvePluginRoot: stops at 3 levels" {
	# plugin.jsonが4階層上にある場合は見つけてはいけない
	mkdir -p "${TEST_TMP}/root/.claude-plugin"
	printf '{}' > "${TEST_TMP}/root/.claude-plugin/plugin.json"
	mkdir -p "${TEST_TMP}/root/a/b/c/d"

	run node -e "${NODE_PREAMBLE}
// Starting from root/a/b/c/d: checks d, c, b (3 levels). root is 4th.
assertEqual(
    resolvePluginRoot('${TEST_TMP}/root/a/b/c/d'),
    '${TEST_TMP}/root/a/b/c/d',
    'too deep');
"
	[[ "$status" -eq 0 ]]
}

# 作業ディレクトリの解決 (resolveWorkDir)

@test "resolveWorkDir: returns translated path when cwd is guest path with valid mapping" {
	mkdir -p "${TEST_TMP}/workspace"

	run node -e "${NODE_PREAMBLE}
assertEqual(
    resolveWorkDir(
        '/sessions/abc/mnt/project',
        null,
        {'project': '${TEST_TMP}/workspace'}
    ),
    '${TEST_TMP}/workspace',
    'translated cwd');
"
	[[ "$status" -eq 0 ]]
}

@test "resolveWorkDir: falls back to homedir for unmapped, missing and null cwd" {
	run node -e "${NODE_PREAMBLE}
const nomatch = '/sessions/abc/mnt/nomatch/dir';
forCases([
    ['guest path with no mapping', nomatch, {'other': '/host/other'}],
    // 内部マウントだけならprimaryMountが無く、別の経路でhomedirになる
    ['no mapping and no primary mount', nomatch,
        {'.claude': '/tmp', 'uploads': '/tmp'}],
    ['nonexistent translated path', '/sessions/abc/mnt/project/deep/missing',
        {'project': '/nonexistent-bats-test-path'}],
    ['null cwd', null, {}],
], (label, cwd, mountMap) => {
    assertEqual(resolveWorkDir(cwd, null, mountMap), os.homedir(), label);
});
"
	[[ "$status" -eq 0 ]]
}

@test "resolveWorkDir: uses sharedCwdPath when provided" {
	# 実際のホームディレクトリを汚さないよう、HOMEをTEST_TMPに向ける
	mkdir -p "${TEST_TMP}/resolveWorkDir-bats-test"

	HOME="${TEST_TMP}" run node -e "${NODE_PREAMBLE}
const result = resolveWorkDir(
    '/sessions/abc/mnt/whatever',
    homeSub('resolveWorkDir-bats-test'),
    {'whatever': '/host/whatever'}
);
assertEqual(result,
    path.join(os.homedir(), 'resolveWorkDir-bats-test'),
    'sharedCwdPath takes priority');
"
	[[ "$status" -eq 0 ]]
}

@test "resolveWorkDir: returns real local path unchanged when it exists" {
	run node -e "${NODE_PREAMBLE}
assertEqual(
    resolveWorkDir('/tmp', null, {}),
    '/tmp',
    'local path passthrough');
"
	[[ "$status" -eq 0 ]]
}

# 起動環境変数の組み立て (buildSpawnEnv)

@test "buildSpawnEnv: translates CLAUDE_CONFIG_DIR guest path" {
	run node -e "${NODE_PREAMBLE}
const env = buildSpawnEnv(
    { CLAUDE_CONFIG_DIR: '/sessions/abc/mnt/.claude/config' },
    { '.claude': '/home/user/.claude' }
);
assertEqual(env.CLAUDE_CONFIG_DIR,
    '/home/user/.claude/config',
    'translated config dir');
"
	[[ "$status" -eq 0 ]]
}

@test "buildSpawnEnv: deletes CLAUDE_CONFIG_DIR when no mapping" {
	run node -e "${NODE_PREAMBLE}
const env = buildSpawnEnv(
    { CLAUDE_CONFIG_DIR: '/sessions/abc/mnt/.claude/config' },
    {}
);
assert(!('CLAUDE_CONFIG_DIR' in env),
    'config dir deleted');
"
	[[ "$status" -eq 0 ]]
}

@test "buildSpawnEnv: preserves non-guest CLAUDE_CONFIG_DIR" {
	run node -e "${NODE_PREAMBLE}
const env = buildSpawnEnv(
    { CLAUDE_CONFIG_DIR: '/home/user/.claude' },
    {}
);
assertEqual(env.CLAUDE_CONFIG_DIR,
    '/home/user/.claude',
    'local config dir preserved');
"
	[[ "$status" -eq 0 ]]
}

@test "buildSpawnEnv: strips CLAUDECODE and ELECTRON vars from appEnv" {
	run node -e "${NODE_PREAMBLE}
const env = buildSpawnEnv(
    {
        CLAUDECODE: '1',
        ELECTRON_RUN_AS_NODE: '1',
        ELECTRON_NO_ASAR: '1',
        GOOD_VAR: 'keep'
    },
    {}
);
assert(!('CLAUDECODE' in env), 'CLAUDECODE stripped');
assert(!('ELECTRON_RUN_AS_NODE' in env), 'ELECTRON_RUN_AS_NODE stripped');
assert(!('ELECTRON_NO_ASAR' in env), 'ELECTRON_NO_ASAR stripped');
assertEqual(env.GOOD_VAR, 'keep', 'non-blocked kept');
"
	[[ "$status" -eq 0 ]]
}

@test "buildSpawnEnv: forces TERM to xterm-256color" {
	run node -e "${NODE_PREAMBLE}
const env = buildSpawnEnv({ TERM: 'dumb' }, {});
assertEqual(env.TERM, 'xterm-256color', 'TERM forced');
"
	[[ "$status" -eq 0 ]]
}

# プラグインルート解決のマウント基点の境界 (resolvePluginRoot)

@test "resolvePluginRoot: respects mountBase boundary" {
	# plugin.jsonがTEST_TMP直下にあり、マウント基点はその1階層下である場合
	mkdir -p "${TEST_TMP}/.claude-plugin"
	printf '{}' > "${TEST_TMP}/.claude-plugin/plugin.json"
	mkdir -p "${TEST_TMP}/mount/sub"

	run node -e "${NODE_PREAMBLE}
assertEqual(
    resolvePluginRoot(
        '${TEST_TMP}/mount/sub',
        '${TEST_TMP}/mount'
    ),
    '${TEST_TMP}/mount/sub',
    'mountBase boundary respected');
"
	[[ "$status" -eq 0 ]]
}

# サブパスはルート基準であり、ホームディレクトリと連結してはいけない (resolveAppSubpath)

# app.asarはpath.relative('/', abs)の形でサブパスを送ってくる
# resolveAppSubpath()がそれを単一の絶対パスへ戻すことを確認する
# (#373の修正 : ホームディレクトリが二重に連結されていた問題)

@test "resolveAppSubpath: root-relative and empty subpaths resolve without doubling home" {
	run node -e "${NODE_PREAMBLE}
// 呼び出し側はpath.relative('/', abs)の形で送る
const claude = path.join(os.homedir(), '.config', 'Claude');
const outputs = path.join(claude, 'local-agent-mode-sessions', 'outputs');
forCases([
    ['config directory', sub(claude), claude],
    ['nested directories', sub(outputs), outputs],
    ['empty subpath', '', os.homedir()],
], (label, subpath, expected) => {
    assertEqual(resolveAppSubpath(subpath), expected, label);
});
"
	[[ "$status" -eq 0 ]]
}

# ---------------------------------------------------------------------------
# $HOME外のサブパス
#
# TEST_TMP/mntは隔離したHOME (TEST_TMP/home) の外にあるので、
# $HOME外のマウントとして扱われる
# ---------------------------------------------------------------------------

@test "resolveAppSubpath: off-home root-relative subpath resolves from /" {
	run node -e "${NODE_PREAMBLE}
assertEqual(resolveAppSubpath('mnt/data/proj'), '/mnt/data/proj',
    'off-home subpath must not be joined to home');
assertEqual(resolveHomeSubpath('.auto-memory'),
    path.join(os.homedir(), '.auto-memory'), 'internal name stays in home');
"
	[[ "$status" -eq 0 ]]
}

@test "HostBackend mountPath: resolves off-home and home directories from /" {
	mkdir -p "$TEST_TMP/mnt/data/proj" "$HOME/work"
	run node -e "${NODE_PREAMBLE}
const fs = require('fs');
(async () => {
    const backend = new HostBackend(() => {});
    for (const dir of [process.env.TEST_TMP + '/mnt/data/proj',
        os.homedir() + '/work']) {
        const got = await backend.mountPath(
            { subpath: path.relative('/', dir) });
        assertEqual(got.guestPath, fs.realpathSync(dir), 'guestPath');
    }
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]]
}

@test "session mounts: missing off-home directory is refused, not redirected into home" {
	run node -e "${NODE_PREAMBLE}
const fs = require('fs');
const missing = process.env.TEST_TMP + '/mnt/data/missing';
const subpath = path.relative('/', missing);
const check = validateSessionMount(subpath);
assert(!check.valid, 'missing off-home accepted: ' + check.hostPath);
assertDeepEqual(buildMountMap({ proj: { path: subpath } }), {},
    'missing off-home mount must not appear in the map');
assertEqual(resolveWorkDir(undefined, subpath, {}), os.homedir(),
    'missing off-home sharedCwdPath');
(async () => {
    let error = null;
    try {
        await new HostBackend(() => {}).mountPath({ subpath });
    } catch (e) { error = e; }
    assert(error !== null, 'HostBackend mounted a missing off-home path');
    assert(!fs.existsSync(missing), 'off-home directory created');
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]]
}

@test "session mounts: dot-dot, symlink escapes and system paths are refused" {
	mkdir -p "$TEST_TMP/mnt/data/proj"
	ln -s /proc "$HOME/proc-link"
	ln -s "$TEST_TMP/mnt/data/absent" "$HOME/dangling-out"
	run node -e "${NODE_PREAMBLE}
const fs = require('fs');
const rel = (p) => path.relative('/', p);
const proj = process.env.TEST_TMP + '/mnt/data/proj';
const refused = [
    rel(proj) + '/../proj',
    rel(os.homedir()) + '/../mnt/data/proj',
    rel(os.homedir() + '/proc-link'),
    rel(os.homedir() + '/dangling-out'),
    '.', 'proc', 'proc/self', 'sys', 'dev/shm',
];
(async () => {
    const backend = new HostBackend(() => {});
    for (const subpath of refused) {
        let error = null;
        try { await backend.mountPath({ subpath }); } catch (e) { error = e; }
        assert(error !== null, 'mounted: ' + subpath);
        assertEqual(resolveWorkDir(undefined, subpath, {}), os.homedir(),
            'sharedCwdPath ' + subpath);
    }
    assert(!fs.existsSync(process.env.TEST_TMP + '/mnt/data/absent'),
        'symlink target created');
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]]
}

@test "off-home sharedCwdPath and sdkSubpath resolve from /" {
	mkdir -p "$TEST_TMP/mnt/sdk/1.0.0"
	printf '#!/bin/sh\n' > "$TEST_TMP/mnt/sdk/1.0.0/claude"
	chmod +x "$TEST_TMP/mnt/sdk/1.0.0/claude"
	run node -e "${NODE_PREAMBLE}
const sdk = process.env.TEST_TMP + '/mnt/sdk';
const subpath = path.relative('/', sdk);
assertEqual(resolveWorkDir(undefined, subpath, {}),
    require('fs').realpathSync(sdk), 'sharedCwdPath');
(async () => {
    const backend = new HostBackend(() => {});
    await backend.installSdk({ sdkSubpath: subpath, version: '1.0.0' });
    assertEqual(backend.sdkBinaryPath, sdk + '/1.0.0/claude', 'SDK path');
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]]
}
