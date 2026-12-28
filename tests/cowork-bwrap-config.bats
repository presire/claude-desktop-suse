#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031 # Batsはテストごとにサブシェルで実行する
#
# @file cowork-bwrap-config.bats
# @brief bwrapのマウント先を設定できる機構を確認する
#
# cowork-vm-service.jsのパス検証、設定の読み込み、bwrap引数への統合、
# 移植したマウント強化の修正を対象にする
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ

# node -e へ渡す共通の検証コード
# 対象モジュールの読み込みとassert系の関数定義を行う
NODE_PREAMBLE='
const path = require("path");
const os = require("os");
const fs = require("fs");

const {
    validateMountPath,
    loadBwrapMountsConfig,
    mergeBwrapArgs,
    buildHideArgs,
    openMountFd,
    _setBwrapBindFdCache,
    buildSessionMountArgs,
    BwrapBackend,
} = require("'"${SCRIPT_DIR}"'/../scripts/cowork-vm-service.js");

function assert(condition, msg) {
    if (!condition) {
        process.stderr.write("ASSERTION FAILED: " + msg + "\n");
        process.exit(1);
    }
}

function assertEqual(actual, expected, msg) {
    assert(actual === expected,
        msg + " expected=" + JSON.stringify(expected) +
        " actual=" + JSON.stringify(actual));
}

// _spawnLocalの代わりに返し、bwrapへパイプで渡るsandbox内の環境を取り出す
function envProc(args, onEnv) {
    const end = (data) => {
        const words = data.split("\0").slice(0, -1);
        const env = {};
        for (let i = 0; i < words.length; i += 3) env[words[i + 1]] = words[i + 2];
        if (onEnv) onEnv(env);
    };
    return { stdio: { [args[args.indexOf("--args") + 1]]: { on() {}, end } } };
}

function assertDeepEqual(actual, expected, msg) {
    const a = JSON.stringify(actual);
    const e = JSON.stringify(expected);
    assert(a === e, msg + " expected=" + e + " actual=" + a);
}

// 表形式のテスト用
// 例外で落ちた時もケース名が分かる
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
# @brief テスト用の一時ディレクトリを用意し、HOMEとXDGを隔離する
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @note XDG_CONFIG_HOMEを残すと、設定の場所がテスト用のディレクトリではなく実ユーザーの環境から解決される
#
setup() {
	TEST_TMP=$(mktemp -d -p "${BATS_TEST_TMPDIR:-/tmp}")
	export TEST_TMP
	export HOME="$TEST_TMP/home"
	export XDG_RUNTIME_DIR="$TEST_TMP/run"
	mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
	unset XDG_CONFIG_HOME
	unset COWORK_VM_BACKEND
	unset COWORK_VM_VIRTIOFSD_BIN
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

# マウント先として受け付けられるパスの検証 (validateMountPath)

@test "validateMountPath: rejects relative, empty, root and forbidden-tree paths" {
	run node -e "${NODE_PREAMBLE}
const relative = 'Path must be absolute';
const under = (dir) => 'Path is under forbidden path: ' + dir;
forCases([
    ['relative path', 'relative/path', relative],
    ['empty string', '', relative],
    ['root', '/', 'Path is forbidden: /'],
    ['/proc/self', '/proc/self', under('/proc')],
    ['/dev/shm', '/dev/shm', under('/dev')],
    ['/sys/class', '/sys/class', under('/sys')],
], (label, input, reason) => {
    assertDeepEqual(validateMountPath(input), { valid: false, reason }, label);
});
"
	[[ "$status" -eq 0 ]]
}

@test "validateMountPath: allows RW paths only under HOME" {
	run node -e "${NODE_PREAMBLE}
assertDeepEqual(validateMountPath('/opt/tools', { readWrite: true }),
    { valid: false, reason: 'Read-write mounts must be under \$HOME' },
    'rw outside home');
assertDeepEqual(
    validateMountPath(os.homedir() + '/projects/data', { readWrite: true }),
    { valid: true }, 'rw under home');
"
	[[ "$status" -eq 0 ]]
}

# 設定ファイルからのマウント設定の読み込み (loadBwrapMountsConfig)

@test "loadBwrapMountsConfig: returns empty config for missing, unusable or non-array input" {
	run node -e "${NODE_PREAMBLE}
const empty = {
    additionalROBinds: [],
    additionalBinds: [],
    disabledDefaultBinds: []
};
const mounts = (m) => JSON.stringify({ preferences: { coworkBwrapMounts: m } });
// 本文がnullのケースはファイルを作成しない
forCases([
    ['missing file', null],
    ['no preferences', JSON.stringify({ mcpServers: {} })],
    ['no coworkBwrapMounts', JSON.stringify({ preferences: {} })],
    ['invalid json', '{ invalid json }'],
    ['non-array values', mounts({
        additionalROBinds: 'not-an-array',
        additionalBinds: 42,
        disabledDefaultBinds: { bad: true }
    })],
], (label, body) => {
    let configPath = '/nonexistent/path/config.json';
    if (body !== null) {
        configPath = '${TEST_TMP}/' + label.replaceAll(' ', '-') + '.json';
        fs.writeFileSync(configPath, body);
    }
    assertDeepEqual(loadBwrapMountsConfig(configPath), empty, label);
});
"
	[[ "$status" -eq 0 ]]
}

@test "loadBwrapMountsConfig: keeps valid entries and drops forbidden or off-HOME ones" {
	run node -e "${NODE_PREAMBLE}
const configPath = '${TEST_TMP}/config.json';
const home = os.homedir();
fs.writeFileSync(configPath, JSON.stringify({
    preferences: {
        coworkBwrapMounts: {
            additionalROBinds: ['/opt/tools', '/proc', 'relative', '/dev', '/nix/store'],
            additionalBinds: [home + '/valid', '/opt/invalid', home + '/also-valid'],
            disabledDefaultBinds: ['/etc']
        }
    }
}));
assertDeepEqual(loadBwrapMountsConfig(configPath), {
    additionalROBinds: ['/opt/tools', '/nix/store'],
    additionalBinds: [home + '/valid', home + '/also-valid'],
    disabledDefaultBinds: ['/etc']
}, 'filtered config');
"
	[[ "$status" -eq 0 ]]
}

# 既定バインドを無効化した場合の引数統合 (mergeBwrapArgs)

@test "mergeBwrapArgs: refuses to disable --tmpfs /, --dev /dev, --proc /proc" {
	run node -e "${NODE_PREAMBLE}
const defaults = ['--tmpfs', '/', '--ro-bind', '/usr', '/usr',
    '--dev', '/dev', '--proc', '/proc', '--tmpfs', '/tmp'];
const result = mergeBwrapArgs(defaults, {
    additionalROBinds: [], additionalBinds: [],
    disabledDefaultBinds: ['/', '/dev', '/proc']
});
assertDeepEqual(result, defaults, 'critical mounts preserved');
"
	[[ "$status" -eq 0 ]]
}

@test "mergeBwrapArgs: drops disabled defaults and appends user binds" {
	run node -e "${NODE_PREAMBLE}
const home = os.homedir();
const defaults = ['--tmpfs', '/', '--ro-bind', '/usr', '/usr', '--ro-bind', '/etc', '/etc',
    '--dev', '/dev', '--proc', '/proc', '--tmpfs', '/tmp', '--tmpfs', '/run'];
const result = mergeBwrapArgs(defaults, {
    additionalROBinds: ['/opt/tools', '/nix/store'],
    additionalBinds: [home + '/shared'],
    disabledDefaultBinds: ['/etc', '/tmp', '/run']
});
const expected = ['--tmpfs', '/', '--ro-bind', '/usr', '/usr',
    '--dev', '/dev', '--proc', '/proc',
    '--dir', '/opt', '--ro-bind', '/opt/tools', '/opt/tools',
    '--dir', '/nix', '--ro-bind', '/nix/store', '/nix/store',
    '--dir', home, '--bind', home + '/shared', home + '/shared'];
assertDeepEqual(result, expected, 'combined');
"
	[[ "$status" -eq 0 ]]
}

# 移植したマウント強化の修正 (Debian v3.3.1 / v3.3.3 / v3.3.7 / v3.3.8)

@test "validateMountPath: rejects a dot-dot segment after a symlink" {
	ln -s /etc "${HOME}/etclink"
	ln -s / "${HOME}/rootlink"
	run node -e "${NODE_PREAMBLE}
const h = os.homedir();
const r1 = validateMountPath(h + '/etclink/../etc', { readWrite: true });
assert(!r1.valid && r1.reason.includes('segments'),
    'rw bind of /etc through ~/etclink/..: ' + r1.reason);
const r2 = validateMountPath(h + '/rootlink/../proc');
assert(!r2.valid && r2.reason.includes('segments'),
    'ro bind of /proc through ~/rootlink/..: ' + r2.reason);
const r3 = validateMountPath(h + '/a..b', { readWrite: true });
assertDeepEqual(r3, { valid: true }, 'name containing .. is not a segment');
"
	[[ "$status" -eq 0 ]]
}

@test "validateMountPath: follows symlinks and missing paths to where they will land" {
	mkdir -p "${TEST_TMP}/outside"
	ln -s /proc "${TEST_TMP}/sneaky-link"
	ln -s "${TEST_TMP}/outside" "${HOME}/outlink"
	ln -s /proc/not-yet-ever "${HOME}/dangle-proc"
	ln -s "${TEST_TMP}/outside/newdir" "${HOME}/dangle-out"
	run node -e "${NODE_PREAMBLE}
const h = os.homedir();
const rw = (p) => validateMountPath(p, { readWrite: true }).valid;
forCases([
    ['link to /proc', '${TEST_TMP}/sneaky-link'],
    ['dangling link toward /proc', h + '/dangle-proc'],
], (label, input) => {
    const r = validateMountPath(input);
    assert(!r.valid && r.reason.includes('forbidden'), label + ': ' + r.reason);
});
assert(!rw(h + '/dangle-out'), 'dangling link out of HOME as rw');
assert(!rw(h + '/outlink/not-yet'), 'missing leaf under symlink out of HOME');
assert(!rw(h + '/outlink/not-yet/deeper'), 'missing chain under symlink out of HOME');
assert(rw(h + '/not-yet/deeper'), 'missing chain under HOME stays valid');
"
	[[ "$status" -eq 0 ]]
}

@test "BwrapBackend spawn: off-home missing path is skipped, never created" {
	mkdir -p "${TEST_TMP}/mnt/storage"
	run node -e "${NODE_PREAMBLE}
const home = os.homedir();
const offMissing = '${TEST_TMP}/mnt/storage/missing';
const fresh = home + '/fresh-missing';
(async () => {
    _setBwrapBindFdCache(false);
    const b = new BwrapBackend(() => {});
    b.mountBinds.set('gone', offMissing);
    b.mountBinds.set('fresh', fresh);
    let captured = null;
    b._spawnLocal = (id, cmd, args) => { captured = args; return envProc(args); };
    await b.spawn({ id: 'p1', name: 's1', command: process.execPath, args: [] });
    assert(captured !== null, 'spawn did not reach _spawnLocal');
    assert(!captured.includes(offMissing),
        'off-home missing must not be bound: ' + JSON.stringify(captured));
    assert(!fs.existsSync(offMissing), 'off-home missing must not be created');
    assert(fs.existsSync(fresh), 'in-HOME missing dir is still created');
    const bi = captured.indexOf('--bind');
    assert(bi >= 0 && captured[bi + 1] === fresh, 'in-HOME dir bound rw');
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]]
}

@test "BwrapBackend spawn: ro+hide mount stays read-only, hidden, after user RO binds" {
	mkdir -p "${HOME}/proj/.ssh"
	echo key > "${HOME}/proj/.ssh/id_ed25519"
	run node -e "${NODE_PREAMBLE}
const home = os.homedir();
const proj = home + '/proj';
const guest = '/sessions/s1/mnt/proj';
const sub = (abs) => path.relative('/', abs);
function indexOfTriple(args, a, b, c) {
    for (let i = 0; i + 2 < args.length; i++) {
        if (args[i] === a && args[i + 1] === b && args[i + 2] === c) return i;
    }
    return -1;
}
(async () => {
    _setBwrapBindFdCache(false);
    const b = new BwrapBackend(() => {});
    b.bwrapMountsConfig = {
        additionalROBinds: ['/opt/tools'],
        additionalBinds: [],
        disabledDefaultBinds: []
    };
    let captured = null;
    let env = null;
    b._spawnLocal = (id, cmd, args) => {
        captured = args;
        return envProc(args, (e) => { env = e; });
    };
    const params = { id: 'p1', name: 's1', command: process.execPath, args: [],
        additionalMounts: { proj: { path: sub(proj), mode: 'ro+hide',
            hide: [{ path: '.ssh' }] } } };
    await b.spawn(params);
    assert(captured !== null, 'spawn did not reach _spawnLocal');
    const ro = indexOfTriple(captured, '--ro-bind', proj, guest);
    assert(ro >= 0, 'ro+hide must be --ro-bind: ' + JSON.stringify(captured));
    assert(indexOfTriple(captured, '--bind', proj, guest) === -1,
        'ro+hide must not be --bind');
    const hide = captured.indexOf('--tmpfs', ro);
    assert(hide > ro && captured[hide + 1] === guest + '/.ssh',
        '.ssh tmpfs must follow the bind');
    const user = captured.indexOf('/opt/tools');
    assert(user >= 0 && user < ro,
        'user RO mount before session bind: ' + JSON.stringify(captured));
    // HOMEがずれると、セッションの成果物がtmpfsに書き込まれて消える
    assertEqual(env.HOME, '/sessions/s1', 'session home');
    await b.spawn({ ...params, id: 'p2', env: { HOME: '/sessions/s1/custom' } });
    assertEqual(env.HOME, '/sessions/s1/custom', 'app-sent HOME wins');
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]]
}

# 修正1: 拒否された追加マウントが、保存済みのmode/hideを上書きしないこと

@test "BwrapBackend spawn: rejected additional rw mount keeps stored ro+hide bind" {
	mkdir -p "${HOME}/proj/.ssh"
	echo key > "${HOME}/proj/.ssh/id_ed25519"
	run node -e "${NODE_PREAMBLE}
const home = os.homedir();
const proj = home + '/proj';
const guest = '/sessions/s1/mnt/proj';
function indexOfTriple(args, a, b, c) {
    for (let i = 0; i + 2 < args.length; i++) {
        if (args[i] === a && args[i + 1] === b && args[i + 2] === c) return i;
    }
    return -1;
}
(async () => {
    _setBwrapBindFdCache(false);
    const b = new BwrapBackend(() => {});
    b.mountBinds.set('proj', proj);
    b.mountOptions.set('proj', { mode: 'ro+hide', hide: [{ path: '.ssh' }] });
    let captured = null;
    b._spawnLocal = (id, cmd, args) => { captured = args; return envProc(args); };
    await b.spawn({ id: 'p1', name: 's1', command: process.execPath, args: [],
        additionalMounts: { proj: { path: 'proc', mode: 'rw' } } });
    assert(captured !== null, 'spawn did not reach _spawnLocal');
    const ro = indexOfTriple(captured, '--ro-bind', proj, guest);
    assert(ro >= 0, 'stored ro+hide must stay --ro-bind: ' + JSON.stringify(captured));
    assert(indexOfTriple(captured, '--bind', proj, guest) === -1,
        'rejected rw mode must not become --bind');
    assert(captured.includes(guest + '/.ssh'),
        'stored hide must survive: ' + JSON.stringify(captured));
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]]
}

# 修正2: 起動時の再検証と、--bind-fdを使用した強化

@test "buildSessionMountArgs: symlink swap to forbidden path is dropped (fallback)" {
	mkdir -p "${HOME}/proj"
	run node -e "${NODE_PREAMBLE}
const home = os.homedir();
const proj = home + '/proj';
const guestMnt = '/sessions/s1/mnt';
const recs = { proj: { hostPath: proj, mode: 'rw' } };
const before = buildSessionMountArgs(recs, guestMnt,
    { fsApi: fs, supportsFd: false, logFn: () => {} });
assert(before.args.includes(proj), 'valid dir is bound before swap');
assertEqual(before.boundMounts.proj, proj, 'bound before swap');
fs.rmSync(proj, { recursive: true, force: true });
fs.symlinkSync('/proc', proj);
const after = buildSessionMountArgs(recs, guestMnt,
    { fsApi: fs, supportsFd: false, logFn: () => {} });
assert(!after.args.includes(proj), 'swapped symlink must not be bound');
assert(!after.args.includes('/proc'), 'forbidden target must not be bound');
assert(!('proj' in after.boundMounts), 'swapped mount must not be in boundMounts');
"
	[[ "$status" -eq 0 ]]
}

@test "openMountFd: rejects fd whose target differs from the validated realpath" {
	run node -e "${NODE_PREAMBLE}
let closed = false;
const fakeFs = {
    statSync: () => ({ isDirectory: () => true, dev: 11, ino: 22 }),
    openSync: () => 99,
    readlinkSync: () => '/some/other/path',
    fstatSync: () => ({ dev: 11, ino: 22 }),
    closeSync: () => { closed = true; },
    constants: fs.constants,
};
const r = openMountFd('/home/user/proj', fakeFs);
assert(!r.ok, 'mismatched fd target must be rejected');
assert(r.reason.includes('mismatch'), 'reason names mismatch: ' + r.reason);
assert(closed, 'rejected fd must be closed');
"
	[[ "$status" -eq 0 ]]
}

@test "BwrapBackend spawn: fd mode passes fds via stdio and closes them" {
	mkdir -p "${HOME}/rwproj" "${HOME}/roproj"
	run node -e "${NODE_PREAMBLE}
const home = os.homedir();
const guestMnt = '/sessions/s1/mnt';
function hasTriple(args, a, b, c) {
    for (let i = 0; i + 2 < args.length; i++) {
        if (args[i] === a && args[i + 1] === b && args[i + 2] === c) return true;
    }
    return false;
}
(async () => {
    _setBwrapBindFdCache(true);
    const b = new BwrapBackend(() => {});
    b.mountBinds.set('rwproj', home + '/rwproj');
    b.mountBinds.set('roproj', home + '/roproj');
    b.mountOptions.set('roproj', { mode: 'ro' });
    let captured = null;
    let capturedExtra = null;
    b._spawnLocal = (id, cmd, args, wd, env, extra) => {
        captured = args;
        capturedExtra = extra;
        return envProc(args);
    };
    await b.spawn({ id: 'p1', name: 's1', command: process.execPath, args: [] });
    _setBwrapBindFdCache(null);
    assert(captured !== null, 'spawn did not reach _spawnLocal');
    assert(hasTriple(captured, '--bind-fd', '3', guestMnt + '/rwproj'),
        'rw uses --bind-fd 3: ' + JSON.stringify(captured));
    assert(hasTriple(captured, '--ro-bind-fd', '4', guestMnt + '/roproj'),
        'ro uses --ro-bind-fd 4: ' + JSON.stringify(captured));
    assert(capturedExtra.length === 3 && capturedExtra.pop() === 'pipe',
        'two fds and the env pipe through stdio: ' + JSON.stringify(capturedExtra));
    assertEqual(captured[captured.indexOf('--args') + 1], '5',
        'env pipe follows the fds');
    for (const fd of capturedExtra) {
        assertEqual(typeof fd, 'number', 'stdio fd is a number');
        let closed = false;
        try { fs.fstatSync(fd); } catch (_) { closed = true; }
        assert(closed, 'parent fd must be closed after spawn: ' + fd);
    }
})().catch(e => { console.error(e); process.exit(1); });
"
	[[ "$status" -eq 0 ]]
}

# 修正8: 他の隠蔽ディレクトリの配下にあるhideを、buildHideArgsが捨てること

@test "buildHideArgs: drops a child of a hidden dir but keeps a prefix-sharing sibling" {
	mkdir -p "${TEST_TMP}/hide/proj/.ssh" "${TEST_TMP}/hide/proj/.ssh2"
	echo key > "${TEST_TMP}/hide/proj/.ssh/id_ed25519"
	run node -e "${NODE_PREAMBLE}
const root = '${TEST_TMP}/hide/proj';
const guest = '/sessions/s1/mnt/proj';
const r = buildHideArgs(root, guest,
    [{ path: '.ssh' }, { path: '.ssh/id_ed25519' }, { path: '.ssh2' }]);
assert(r.ok, 'hide must succeed');
assertDeepEqual(r.hidden, ['.ssh', '.ssh2'], 'child dropped, sibling kept');
assert(r.args.includes(guest + '/.ssh'), '.ssh covered');
assert(r.args.includes(guest + '/.ssh2'), '.ssh2 covered');
assert(!r.args.includes(guest + '/.ssh/id_ed25519'), 'child has no own mount');
"
	[[ "$status" -eq 0 ]]
}
