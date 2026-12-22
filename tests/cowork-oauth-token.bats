#!/usr/bin/env bats
# shellcheck disable=SC2016 # JavaScriptは文字列リテラルとして渡す
#
# @file cowork-oauth-token.bats
# @brief cowork-vm-service.jsがOAuthトークンを子プロセスへ渡すことを確認する
#
# クライアントはspawnの{oauthToken}とaddApprovedOauthTokenの{token}で
# トークンを送る。bwrapとhostの両バックエンドで子の環境に入り、
# argvとログには残らないことを検証する。
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ

NODE_PREAMBLE='
const svc = require(process.env.SERVICE_PATH);
const KEY = "CLAUDE_CODE_OAUTH_TOKEN";

function assert(condition, msg) {
    if (!condition) {
        process.stderr.write("ASSERTION FAILED: " + msg + "\n");
        process.exit(1);
    }
}

// _spawnLocalを差し替えて、子へ渡るargvとenvを取り出す
function makeBackend(kind) {
    const Cls = kind === "bwrap" ? svc.BwrapBackend : svc.HostBackend;
    if (kind === "bwrap") svc._setBwrapBindFdCache(false);
    const backend = new Cls(() => {});
    backend.captured = null;
    backend._spawnLocal = (id, cmd, args, workDir, env) => {
        backend.captured = { argv: [cmd, ...args], env };
    };
    return backend;
}

async function spawnWith(backend, extra) {
    backend.captured = null;
    await backend.spawn({
        id: "p1", name: "s1", command: process.execPath, args: [], ...extra,
    });
    assert(backend.captured !== null, "spawn did not reach _spawnLocal");
    return backend.captured;
}

async function forEachBackend(body) {
    for (const kind of ["host", "bwrap"]) {
        await body(makeBackend(kind), kind);
    }
}

function run(body) {
    body().catch((e) => { console.error(e); process.exit(1); });
}
'

#
# @brief テストごとにHOMEと環境を隔離する
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	export HOME="$TEST_TMP/home"
	mkdir -p "$HOME"
	export XDG_RUNTIME_DIR="$TEST_TMP/run"
	mkdir -p "$XDG_RUNTIME_DIR"
	export SERVICE_PATH="${SCRIPT_DIR}/../scripts/cowork-vm-service.js"
	export DAEMON_LOG="$HOME/.config/Claude/logs/cowork_vm_daemon.log"
	unset CLAUDE_CODE_OAUTH_TOKEN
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

@test "spawn: oauthToken param reaches the child env but not argv" {
	run node -e "${NODE_PREAMBLE}
run(() => forEachBackend(async (backend, kind) => {
    const got = await spawnWith(backend, { oauthToken: 'SECRETPARAM' });
    assert(got.env[KEY] === 'SECRETPARAM', kind + ': env token');
    assert(!JSON.stringify(got.argv).includes('SECRETPARAM'),
        kind + ': token in argv');
}));
"
	[[ $status -eq 0 ]]
}

@test "spawn: token from addApprovedOauthToken is used, a spawn oauthToken wins" {
	run node -e "${NODE_PREAMBLE}
run(() => forEachBackend(async (backend, kind) => {
    await backend.addApprovedOauthToken({ token: 'SECRETAPPROVED' });
    let got = await spawnWith(backend, {});
    assert(got.env[KEY] === 'SECRETAPPROVED', kind + ': approved token');
    assert(!JSON.stringify(got.argv).includes('SECRETAPPROVED'),
        kind + ': token in argv');
    got = await spawnWith(backend, { oauthToken: 'SECRETPARAM' });
    assert(got.env[KEY] === 'SECRETPARAM', kind + ': param wins');
}));
"
	[[ $status -eq 0 ]]
}

@test "spawn: an app env token, even empty, is not overwritten" {
	run node -e "${NODE_PREAMBLE}
run(() => forEachBackend(async (backend, kind) => {
    await backend.addApprovedOauthToken({ token: 'SECRETAPPROVED' });
    for (const appToken of ['from-app-env', '']) {
        const got = await spawnWith(backend, {
            env: { [KEY]: appToken }, oauthToken: 'SECRETPARAM',
        });
        assert(got.env[KEY] === appToken,
            kind + ': app env overwritten: ' + JSON.stringify(got.env[KEY]));
    }
    const got = await spawnWith(backend, { env: {}, oauthToken: 'SECRETPARAM' });
    assert(got.env[KEY] === 'SECRETPARAM', kind + ': env without the key');
}));
"
	[[ $status -eq 0 ]]
}

@test "spawn: a fresh token replaces the one the daemon inherited at startup" {
	CLAUDE_CODE_OAUTH_TOKEN=stale-daemon-token run node -e "${NODE_PREAMBLE}
run(() => forEachBackend(async (backend, kind) => {
    let got = await spawnWith(backend, {});
    assert(got.env[KEY] === 'stale-daemon-token', kind + ': fallback kept');
    got = await spawnWith(backend, { oauthToken: 'SECRETPARAM' });
    assert(got.env[KEY] === 'SECRETPARAM', kind + ': stale token won');
}));
"
	[[ $status -eq 0 ]]
}

@test "spawn: no token means no key, and stopVM forgets the approved one" {
	run node -e "${NODE_PREAMBLE}
run(() => forEachBackend(async (backend, kind) => {
    let got = await spawnWith(backend, {});
    assert(!(KEY in got.env), kind + ': key without any token');
    await backend.addApprovedOauthToken({});
    got = await spawnWith(backend, { oauthToken: '' });
    assert(!(KEY in got.env), kind + ': key from empty token');
    await backend.addApprovedOauthToken({ token: 'SECRETAPPROVED' });
    got = await spawnWith(backend, {});
    assert(got.env[KEY] === 'SECRETAPPROVED', kind + ': approved token');
    await backend.stopVM();
    got = await spawnWith(backend, {});
    assert(!(KEY in got.env), kind + ': token survived stopVM');
}));
"
	[[ $status -eq 0 ]]
}

@test "spawn: a token containing NUL is ignored, so no error message echoes it" {
	run node -e "${NODE_PREAMBLE}
run(() => forEachBackend(async (backend, kind) => {
    await backend.addApprovedOauthToken({ token: 'SECRETAPPROVED' });
    await backend.addApprovedOauthToken({ token: 'SECRET\u0000X' });
    const got = await spawnWith(backend, { oauthToken: 'SECRET\u0000X' });
    assert(got.env[KEY] === 'SECRETAPPROVED', kind + ': NUL token passed on');
}));
"
	[[ $status -eq 0 ]]
}

@test "handleRequest: the child gets the token and the debug log never does" {
	COWORK_VM_DEBUG=1 COWORK_VM_BACKEND=host run node -e '
const { handleRequest } = require(process.env.SERVICE_PATH);
(async () => {
    await handleRequest({ method: "addApprovedOauthToken",
        params: { token: "sk-ant-oat01-SECRETAPPROVED" } }, null);
    for (const [id, extra] of [["approved", {}],
        ["param", { oauthToken: "sk-ant-oat01-SECRETPARAM" }]]) {
        await handleRequest({ method: "spawn", params: {
            id, name: "s1", command: "/bin/sh",
            args: ["-c", "printf %s \"$CLAUDE_CODE_OAUTH_TOKEN\" > \"$0\"",
                process.env.TEST_TMP + "/" + id],
            ...extra,
        } }, null);
    }
})().catch((e) => { console.error(e); process.exit(1); });
'
	[[ $status -eq 0 ]]
	[[ $output != *SECRET* ]]
	[[ $(< "$TEST_TMP/approved") == 'sk-ant-oat01-SECRETAPPROVED' ]]
	[[ $(< "$TEST_TMP/param") == 'sk-ant-oat01-SECRETPARAM' ]]
	run cat "$DAEMON_LOG"
	[[ $output == *'Request: spawn'* ]]
	[[ $output != *SECRET* ]]
}

@test "handleRequest: an env value with NUL fails the spawn without echoing it" {
	COWORK_VM_DEBUG=1 COWORK_VM_BACKEND=host run node -e '
const { handleRequest } = require(process.env.SERVICE_PATH);
handleRequest({ method: "spawn", params: { id: "p", name: "s1",
    command: "/bin/true", args: [],
    env: { CLAUDE_CODE_OAUTH_TOKEN: "SECRET\u0000X" } } }, null)
    .then((r) => console.log(JSON.stringify(r)),
        (e) => console.log("rejected", e.message));
'
	[[ $output == *'CLAUDE_CODE_OAUTH_TOKEN'*'contains a NUL byte'* ]]
	[[ $output != *SECRET* ]]
	run cat "$DAEMON_LOG"
	[[ $output == *'Request: spawn'* ]]
	[[ $output != *SECRET* ]]
}

@test "KvmBackend: forwarding log hides the token, the guest still receives it" {
	COWORK_VM_DEBUG=1 run node -e "${NODE_PREAMBLE}
run(async () => {
    const backend = new svc.KvmBackend(() => {});
    const sent = [];
    backend.guestConnected = true;
    backend._guestConn = { write: (buf) => sent.push(buf.toString()) };
    for (const request of [
        { method: 'addApprovedOauthToken',
            params: { token: 'SECRETKVM' } },
        { method: 'spawn',
            params: { env: { HTTPS_PROXY: 'http://u:SECRETENV@p' } } },
    ]) {
        const done = backend._forwardToGuest(request);
        for (const reply of backend._pendingCallbacks.values()) reply({});
        await done;
    }
    assert(sent.join('').includes('SECRETKVM'), 'guest did not get token');
    assert(sent.join('').includes('SECRETENV'), 'guest did not get env');
});
"
	[[ $status -eq 0 ]]
	[[ $output != *SECRET* ]]
	run cat "$DAEMON_LOG"
	[[ $output == *'forwarding to guest'* ]]
	[[ $output != *SECRET* ]]
}
