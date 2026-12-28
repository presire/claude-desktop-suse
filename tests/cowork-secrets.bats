#!/usr/bin/env bats
# shellcheck disable=SC2016 # JavaScriptは文字列リテラルとして渡す
#
# @file cowork-secrets.bats
# @brief cowork-vm-service.jsがOAuthトークン等の秘密値を扱う経路を確認する
#
# クライアントはspawnの{oauthToken}とaddApprovedOauthTokenの{token}でトークンを送る
# bwrapとhostの両バックエンドで子の環境に入り、argvには残らないこと
# デーモンのログにはどの秘密値も残らないことを検証する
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
        if (kind !== "bwrap") return {};
        // bwrapのsandbox内の環境はパイプで渡り、bwrap自体の環境は空になる
        assert(Object.keys(env).length === 0, "bwrap itself got an environment");
        const end = (data) => {
            const words = data.split("\0").slice(0, -1);
            for (let i = 0; i < words.length; i += 3) {
                backend.captured.env[words[i + 1]] = words[i + 2];
            }
        };
        return { stdio: { [args[args.indexOf("--args") + 1]]: { on() {}, end } } };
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

@test "spawn: the freshest OAuth token reaches the child env but never argv" {
	CLAUDE_CODE_OAUTH_TOKEN=stale-daemon-token run node -e "${NODE_PREAMBLE}
run(() => forEachBackend(async (backend, kind) => {
    let got = await spawnWith(backend, {});
    assert(got.env[KEY] === 'stale-daemon-token', kind + ': fallback kept');
    got = await spawnWith(backend, { oauthToken: 'SECRETPARAM' });
    assert(got.env[KEY] === 'SECRETPARAM', kind + ': stale token won');
    assert(!JSON.stringify(got.argv).includes('SECRETPARAM'),
        kind + ': param in argv');

    // 以降はデーモンが起動時に引き継いだトークンが無い状態を確認する
    const inherited = process.env[KEY];
    delete process.env[KEY];
    got = await spawnWith(backend, {});
    assert(!(KEY in got.env), kind + ': key without any token');
    await backend.addApprovedOauthToken({});
    got = await spawnWith(backend, { oauthToken: '' });
    assert(!(KEY in got.env), kind + ': key from empty token');

    await backend.addApprovedOauthToken({ token: 'SECRETAPPROVED' });
    got = await spawnWith(backend, {});
    assert(got.env[KEY] === 'SECRETAPPROVED', kind + ': approved token');
    assert(!JSON.stringify(got.argv).includes('SECRETAPPROVED'),
        kind + ': approved token in argv');
    got = await spawnWith(backend, { oauthToken: 'SECRETPARAM' });
    assert(got.env[KEY] === 'SECRETPARAM', kind + ': param wins');
    // アプリがenvで指定した値は、空文字でも上書きしない
    for (const appToken of ['from-app-env', '']) {
        got = await spawnWith(backend, {
            env: { [KEY]: appToken }, oauthToken: 'SECRETPARAM',
        });
        assert(got.env[KEY] === appToken,
            kind + ': app env overwritten: ' + JSON.stringify(got.env[KEY]));
    }
    got = await spawnWith(backend, { env: {}, oauthToken: 'SECRETPARAM' });
    assert(got.env[KEY] === 'SECRETPARAM', kind + ': env without the key');
    await backend.stopVM();
    got = await spawnWith(backend, {});
    assert(!(KEY in got.env), kind + ': token survived stopVM');
    process.env[KEY] = inherited;
}));
"
	[[ $status -eq 0 ]] || { echo "$output"; false; }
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
    // NULを含む値はspawnを失敗させ、エラー文にも値を出さない
    const bad = await handleRequest({ method: "spawn", params: { id: "nul",
        name: "s1", command: "/bin/true", args: [],
        env: { CLAUDE_CODE_OAUTH_TOKEN: "SECRET\u0000X" } } }, null)
        .then((r) => JSON.stringify(r), (e) => "rejected " + e.message);
    console.log(bad);
})().catch((e) => { console.error(e); process.exit(1); });
'
	[[ $status -eq 0 ]]
	[[ $output == *'CLAUDE_CODE_OAUTH_TOKEN'*'contains a NUL byte'* ]]
	[[ $output != *SECRET* ]]
	[[ $(< "$TEST_TMP/approved") == 'sk-ant-oat01-SECRETAPPROVED' ]]
	[[ $(< "$TEST_TMP/param") == 'sk-ant-oat01-SECRETPARAM' ]]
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

@test "handleRequest: the debug log redacts secrets at any depth and keeps the rest" {
	export COWORK_VM_DEBUG=1
	run node -e '
const { handleRequest } = require(process.env.SERVICE_PATH);
(async () => {
    for (const request of [
        { method: "spawn", params: { id: "proc-1", name: "visible-name",
            command: "/bin/true", oauthToken: "SECRETOAUTH",
            env: { ANTHROPIC_API_KEY: "SECRETENV" } } },
        { method: "configure", params: {
            auth: { accessToken: "SECRETACCESS", apiKey: "SECRETAPIKEY" },
            list: [{ password: "SECRETPASS" }], keep: "visible-value" } },
        { method: "configure", params: { memoryMB: 2048,
            env: { HTTPS_PROXY: "http://user:SECRETPROXY@proxy.example:3128" } } },
    ]) {
        await handleRequest(request, null);
    }
})().catch((e) => { console.error(e); process.exit(1); });
'
	[[ $status -eq 0 ]] || { echo "$output"; false; }
	# 起動側はstdoutもログファイルへ向けるので、同じ行を出力しない
	[[ -z $output ]] || { echo "$output"; false; }
	run cat "$DAEMON_LOG"
	[[ $output == *'Request: spawn'* ]]
	[[ $output == *visible-name* ]]
	[[ $output == *visible-value* ]]
	[[ $output == *'[env: redacted]'* ]]
	# 適用した設定を記録する行にも、envの値は出ない
	[[ $output == *'Configured:'*2048* ]]
	[[ $output != *SECRET* ]]
}
