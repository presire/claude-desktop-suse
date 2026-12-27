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
    buildMountRecords,
    cleanSpawnArgs,
    resolveWorkDir,
    buildSpawnEnv,
    validateSessionMount,
    HostBackend,
    BwrapBackend,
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
	export XDG_RUNTIME_DIR="$TEST_TMP/run"
	mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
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

# マウント一覧の構築 (buildMountRecords)

@test "buildMountRecords: additionalMounts takes precedence over mountBinds" {
	run node -e "${NODE_PREAMBLE}
const binds = new Map([['skills', '/host/old-skills']]);
const result = buildMountRecords({
    'skills': { path: homeSub('new-skills'), mode: 'ro' },
    '.claude': { path: homeSub('.claude'), mode: 'rw' }
}, binds);
const home = os.homedir();
assertEqual(result['skills'].hostPath, path.join(home, 'new-skills'), 'precedence');
assertEqual(result['.claude'].hostPath, path.join(home, '.claude'), 'claude path');
"
	[[ "$status" -eq 0 ]]
}

# 起動引数の整形 (cleanSpawnArgs)

@test "cleanSpawnArgs: translates dir flags, climbs to the plugin root, drops unmapped" {
	mkdir -p "$HOME/plug/.claude-plugin" "$HOME/plug/skills"
	printf '{}' > "$HOME/plug/.claude-plugin/plugin.json"

	run node -e "${NODE_PREAMBLE}
const plug = os.homedir() + '/plug';
const result = cleanSpawnArgs(
    [
        '--verbose',
        '--add-dir', '/sessions/s/mnt/data/a',
        '--plugin-dir', '/sessions/s/mnt/plug/skills',
        '--add-dir', '/sessions/s/mnt/data/b',
        '--plugin-dir', '/sessions/s/mnt/missing'
    ],
    {'data': '/host/data', 'plug': plug}
);
assertDeepEqual(result,
    [
        '--verbose',
        '--add-dir', '/host/data/a',
        '--plugin-dir', plug,
        '--add-dir', '/host/data/b'
    ],
    'multiple flags');
"
	[[ "$status" -eq 0 ]]
}

# 作業ディレクトリの解決 (resolveWorkDir)

@test "resolveWorkDir: translates a guest cwd" {
	mkdir -p "${TEST_TMP}/workspace"

	run node -e "${NODE_PREAMBLE}
const cwd = '/sessions/abc/mnt/project';
const mountMap = {'project': '${TEST_TMP}/workspace'};
assertEqual(resolveWorkDir(cwd, mountMap), '${TEST_TMP}/workspace',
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
    assertEqual(resolveWorkDir(cwd, mountMap), os.homedir(), label);
});
"
	[[ "$status" -eq 0 ]]
}

# 起動環境変数の組み立て (buildSpawnEnv)

@test "buildSpawnEnv: translates CLAUDE_CONFIG_DIR, deletes it without a mapping" {
	run node -e "${NODE_PREAMBLE}
const appEnv = { CLAUDE_CONFIG_DIR: '/sessions/abc/mnt/.claude/config' };
assertEqual(
    buildSpawnEnv(appEnv, { '.claude': '/home/user/.claude' }).CLAUDE_CONFIG_DIR,
    '/home/user/.claude/config',
    'translated config dir');
assert(!('CLAUDE_CONFIG_DIR' in buildSpawnEnv(appEnv, {})),
    'config dir deleted');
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

# ---------------------------------------------------------------------------
# $HOME外のサブパス
#
# TEST_TMP/mntは隔離したHOME (TEST_TMP/home) の外にあるので、
# $HOME外のマウントとして扱われる
# ---------------------------------------------------------------------------

@test "HostBackend: mountPath and sdkSubpath resolve from /" {
	mkdir -p "$TEST_TMP/mnt/data/proj" "$HOME/work" "$TEST_TMP/mnt/sdk/1.0.0"
	printf '#!/bin/sh\n' > "$TEST_TMP/mnt/sdk/1.0.0/claude"
	chmod +x "$TEST_TMP/mnt/sdk/1.0.0/claude"
	run node -e "${NODE_PREAMBLE}
const fs = require('fs');
const sdk = process.env.TEST_TMP + '/mnt/sdk';
const subpath = path.relative('/', sdk);
(async () => {
    const backend = new HostBackend(() => {});
    for (const dir of [process.env.TEST_TMP + '/mnt/data/proj',
        os.homedir() + '/work']) {
        const got = await backend.mountPath(
            { subpath: path.relative('/', dir) });
        assertEqual(got.guestPath, fs.realpathSync(dir), 'guestPath');
    }
    await backend.installSdk({ sdkSubpath: subpath, version: '1.0.0' });
    assertEqual(backend.sdkBinaryPath, sdk + '/1.0.0/claude', 'SDK path');
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]]
}

@test "session mounts: missing, dot-dot, symlink-escape and system paths are refused" {
	mkdir -p "$TEST_TMP/mnt/data/proj"
	ln -s /proc "$HOME/proc-link"
	ln -s "$TEST_TMP/mnt/data/absent" "$HOME/dangling-out"
	run node -e "${NODE_PREAMBLE}
const fs = require('fs');
const rel = (p) => path.relative('/', p);
const data = process.env.TEST_TMP + '/mnt/data';
const proj = data + '/proj';
const refused = [
    rel(data + '/missing'),
    rel(proj) + '/../proj',
    rel(os.homedir()) + '/../mnt/data/proj',
    rel(os.homedir() + '/proc-link'),
    rel(os.homedir() + '/dangling-out'),
    '.', 'proc', 'proc/self', 'sys', 'dev/shm',
];
(async () => {
    const backend = new HostBackend(() => {});
    for (const subpath of refused) {
        const check = validateSessionMount(subpath);
        assert(!check.valid, 'accepted: ' + subpath);
        assertDeepEqual(buildMountRecords({ proj: { path: subpath } }), {},
            'mount records ' + subpath);
        let error = null;
        try { await backend.mountPath({ subpath }); } catch (e) { error = e; }
        assert(error !== null, 'mounted: ' + subpath);
    }
    // 拒否したパスは作成しない
    assert(!fs.existsSync(data + '/missing'), 'off-home directory created');
    assert(!fs.existsSync(data + '/absent'), 'symlink target created');
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]]
}

@test "readFile: only files really inside the session's connected folders are readable" {
	mkdir -p "$TEST_TMP/mnt/docs" "$HOME/proj/private" "$HOME/late" "$HOME/other"
	printf 'docs\n' > "$TEST_TMP/mnt/docs/a"
	printf 'proj\377' > "$HOME/proj/a"
	printf 'late' > "$HOME/late/a"
	printf 'no' | tee "$HOME/secret" "$HOME/other/a" "$TEST_TMP/mnt/secret" \
		> "$HOME/proj/private/key"
	ln -s "$TEST_TMP/mnt/docs" "$HOME/Documents"
	ln -s a "$HOME/proj/inner"
	ln -s "$TEST_TMP/mnt/secret" "$HOME/proj/off-home"
	ln -s "$HOME/secret" "$HOME/proj/in-home"
	ln -s "$HOME" "$HOME/proj/dir"
	ln -s private/key "$HOME/proj/hidden"
	mkfifo "$HOME/proj/fifo"
	run timeout 20 node -e "${NODE_PREAMBLE}
const home = os.homedir();
(async () => {
    for (const Backend of [HostBackend, BwrapBackend]) {
        const backend = new Backend(() => {});
        const connect = (id, name, additionalMounts) => backend._prepareSpawn(
            { id, name, command: 'true', additionalMounts });
        const read = (filePath, maxBytes = 100, processId = 's1') =>
            backend.readFile({ processId, filePath, maxBytes })
                .then((r) => Buffer.from(r.content, 'base64').toString('latin1'),
                    (e) => 'refused: ' + e.message);
        const refused = async (reason, ...args) => {
            const got = await read(...args);
            assert(got.startsWith('refused: ') && got.includes(reason),
                Backend.name + ' ' + args[0] + ': ' + got);
        };
        connect('id1', 's1', {
            proj: { path: homeSub('proj'), mode: 'rw', hide: [{ path: 'private' }] },
            Documents: { path: homeSub('Documents'), mode: 'rw' },
        });
        connect('id2', 's2', { other: { path: homeSub('other'), mode: 'rw' } });

        // バイナリも壊れずに届き、\$HOME外の実体も接続済みなら読める
        for (const p of ['/sessions/s1/mnt/proj/a', home + '/proj/a',
            home + '/proj/inner']) {
            assertEqual(await read(p), 'proj\\xff', p);
        }
        for (const p of ['/sessions/s1/mnt/Documents/a', home + '/Documents/a']) {
            assertEqual(await read(p), 'docs\\n', p);
        }

        for (const p of ['off-home', 'in-home', 'dir/secret', 'hidden',
            'private/key']) {
            await refused('Access denied', '/sessions/s1/mnt/proj/' + p);
            await refused('Access denied', home + '/proj/' + p);
        }
        await refused('Access denied', home + '/secret');
        await refused('Access denied', home + '/other/a');
        await refused('Access denied', home + '/proj/a', 100, 'unknown');
        await refused('Not a regular file', home + '/proj/fifo');
        await refused('File too large', home + '/proj/a', 4);

        // 実行中の接続と解除は、spawnのidで届く
        const late = { processId: 'id1', subpath: homeSub('late'), mountName: 'late' };
        await refused('Access denied', home + '/late/a');
        await backend.mountPath({ ...late, mode: 'rw' });
        assertEqual(await read(home + '/late/a'), 'late', 'connected later');
        await backend.mountPath({ ...late, mode: 'off' });
        await refused('Access denied', home + '/late/a');
    }
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]] || { echo "$output"; false; }
}
