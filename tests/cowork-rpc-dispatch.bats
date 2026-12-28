#!/usr/bin/env bats
#
# @file cowork-rpc-dispatch.bats
# @brief cowork-vm-service.jsのRPCメソッドと並行ディスパッチを確認する
#
# 追加したセッションディスク系RPC、getMemoryInfo、getNetworkDrives、
# 未知メソッドのエラー文字列、SIGTERMでの正常終了、KVMでの未検証ゲスト
# RPC転送の明示的な無効化、QEMU終了後のstopVM、フレーム分割と
# リクエストID、遅い要求が同じ接続の後続要求をブロックしないこと、
# KVMゲストの準備完了と共有、VMのstart/stopの直列化、shutdown中の
# 新規start拒否と最後のstopの一意性、期限切れ時の強制cleanupを、
# 実際のデーモンまたは制御されたバックエンドで検証する
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ

#
# @brief テストごとの作業ディレクトリとRPCハーネスを用意し、HOMEとXDGを隔離する
# @global TEST_ROOT デーモン用のHOME/XDGを作成する一時ディレクトリ
# @global HARNESS Node.js製のRPCクライアントのパス
#
setup() {
	TEST_ROOT=$(mktemp -d -p "${BATS_TEST_TMPDIR:-/tmp}")
	export TEST_ROOT
	# ハーネス内でrequireするサービスが、実ユーザーの領域にログを作成するのを防ぐ
	export HOME="$TEST_ROOT/home"
	export XDG_RUNTIME_DIR="$TEST_ROOT/run"
	export XDG_CONFIG_HOME="$HOME/.config"
	export XDG_CACHE_HOME="$HOME/.cache"
	export XDG_DATA_HOME="$HOME/.local/share"
	export XDG_STATE_HOME="$HOME/.local/state"
	mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
	export SERVICE_PATH="${SCRIPT_DIR}/../scripts/cowork-vm-service.js"
	export HARNESS="${BATS_FILE_TMPDIR}/rpc-harness.js"
	if [[ ! -f "$HARNESS" ]]; then
		cat > "$HARNESS" <<'NODE'
'use strict';

const { spawn } = require('child_process');
const net = require('net');
const fs = require('fs');
const path = require('path');

const SERVICE = process.env.SERVICE_PATH;
const ROOT = process.env.TEST_ROOT;
const MODE = process.argv[2];

function fail(msg) {
	process.stderr.write('HARNESS FAILED: ' + msg + '\n');
	process.exit(1);
}

function assert(condition, msg) {
	if (!condition) fail(msg);
}

function assertEqual(actual, expected, msg) {
	assert(actual === expected, msg + ' expected=' + JSON.stringify(expected)
		+ ' actual=' + JSON.stringify(actual));
}

function assertDeepEqual(actual, expected, msg) {
	const a = JSON.stringify(actual);
	const e = JSON.stringify(expected);
	assert(a === e, msg + ' expected=' + e + ' actual=' + a);
}

function assertNumber(value, msg) {
	assert(typeof value === 'number' && Number.isFinite(value),
		msg + ' expected number actual=' + JSON.stringify(value));
}

async function assertRejects(promise, msg, expected) {
	try {
		await promise;
	} catch (e) {
		assertEqual(e.message, expected, msg);
		return;
	}
	fail(msg + ': expected rejection');
}

function deferred() {
	let resolve;
	let reject;
	const promise = new Promise((res, rej) => {
		resolve = res;
		reject = rej;
	});
	return { promise, resolve, reject };
}

function flush() {
	return new Promise((resolve) => setImmediate(resolve));
}

function withDeadline(promise, ms, label) {
	return new Promise((resolve, reject) => {
		const timer = setTimeout(() => {
			reject(new Error(label + ': exceeded ' + ms + 'ms'));
		}, ms);
		Promise.resolve(promise).then(
			(value) => {
				clearTimeout(timer);
				resolve(value);
			},
			(error) => {
				clearTimeout(timer);
				reject(error);
			},
		);
	});
}


function startDaemon(backend, extraEnv) {
	const home = fs.mkdtempSync(path.join(ROOT, 'home-'));
	const xdg = fs.mkdtempSync(path.join(ROOT, 'xdg-'));
	const env = {
		...process.env,
		HOME: home,
		XDG_RUNTIME_DIR: xdg,
		XDG_CONFIG_HOME: path.join(home, '.config'),
		XDG_CACHE_HOME: path.join(home, '.cache'),
		XDG_DATA_HOME: path.join(home, '.local', 'share'),
		COWORK_VM_BACKEND: backend,
		COWORK_VM_VIRTIOFSD_BIN: '/nonexistent',
		...(extraEnv || {}),
	};
	const child = spawn(process.execPath, [SERVICE], {
		env,
		stdio: ['ignore', 'pipe', 'pipe'],
		detached: true,
	});
	let stdout = '';
	let stderr = '';
	child.stdout.on('data', (data) => { stdout += data.toString(); });
	child.stderr.on('data', (data) => { stderr += data.toString(); });

	const socketPath = new Promise((resolve, reject) => {
		const timer = setTimeout(() => {
			reject(new Error('daemon start timeout stderr=' + stderr));
		}, 5000);
		const onData = () => {
			const match = stdout.match(/Service started on (.+)\n/);
			if (match) {
				clearTimeout(timer);
				resolve(match[1]);
			}
		};
		child.stdout.on('data', onData);
		child.on('exit', (code) => {
			clearTimeout(timer);
			reject(new Error('daemon exited ' + code
				+ ' stderr=' + stderr));
		});
	});

	return { child, socketPath };
}

function stopDaemon(child) {
	try {
		process.kill(-child.pid, 'SIGKILL');
	} catch (_) { /* すでに終了している */ }
}

function connect(socketPath) {
	return new Promise((resolve, reject) => {
		const socket = net.createConnection(socketPath, () => resolve(socket));
		socket.once('error', reject);
	});
}

function makeReader(socket) {
	let buffer = Buffer.alloc(0);
	const queued = [];
	const waiters = [];

	function pump() {
		while (buffer.length >= 4) {
			const length = buffer.readUInt32BE(0);
			if (buffer.length < 4 + length) break;
			const body = buffer.subarray(4, 4 + length).toString();
			buffer = buffer.subarray(4 + length);
			let message;
			try {
				message = JSON.parse(body);
			} catch (e) {
				fail('invalid JSON reply: ' + body);
			}
			const waiter = waiters.shift();
			if (waiter) {
				clearTimeout(waiter.timer);
				waiter.resolve(message);
			} else {
				queued.push(message);
			}
		}
	}

	socket.on('data', (data) => {
		buffer = Buffer.concat([buffer, data]);
		pump();
	});
	// closeの後に返信は来ないため、タイムアウトまで待機しない
	socket.on('close', () => {
		for (const waiter of waiters.splice(0)) {
			clearTimeout(waiter.timer);
			waiter.reject(new Error('connection closed'));
		}
	});

	return {
		next(timeoutMs) {
			const timeout = timeoutMs || 5000;
			if (queued.length) return Promise.resolve(queued.shift());
			return new Promise((resolve, reject) => {
				const waiter = { resolve, reject, timer: null };
				waiter.timer = setTimeout(() => {
					const index = waiters.indexOf(waiter);
					if (index >= 0) waiters.splice(index, 1);
					reject(new Error('reply timeout'));
				}, timeout);
				waiters.push(waiter);
			});
		},
	};
}

function frame(message) {
	const body = Buffer.from(JSON.stringify(message));
	const header = Buffer.alloc(4);
	header.writeUInt32BE(body.length, 0);
	return Buffer.concat([header, body]);
}

let nextRequestId = 1;

async function rpc(socket, reader, method, params) {
	const id = nextRequestId++;
	socket.write(frame({ id, method, params: params || {} }));
	const reply = await reader.next();
	assertEqual(reply.id, id, method + ': response id');
	return reply;
}

async function hostSuite() {
	const backend = 'host';
	const daemon = startDaemon(backend);
	try {
		const socketPath = await daemon.socketPath;
		const socket = await connect(socketPath);
		const reader = makeReader(socket);

		let reply = await rpc(socket, reader, 'getSessionsDiskInfo',
			{ lowWaterBytes: 0 });
		assertEqual(reply.success, true, backend + ': disk info success');
		assertNumber(reply.result.totalBytes, backend + ': totalBytes');
		assertNumber(reply.result.freeBytes, backend + ': freeBytes');
		assert(reply.result.totalBytes > 0, backend + ': totalBytes > 0');
		assert(reply.result.freeBytes >= 0, backend + ': freeBytes >= 0');
		assertDeepEqual(reply.result.sessions, [],
			backend + ': no VM sessions');

		reply = await rpc(socket, reader, 'deleteSessionDirs',
			{ sessionNames: ['missing'] });
		assertEqual(reply.success, true, backend + ': delete success');
		assertDeepEqual(reply.result, { deleted: [], errors: {} },
			backend + ': delete result');

		reply = await rpc(socket, reader, 'pruneSessionCaches',
			{ onlyIfFreeBytesBelow: 1 });
		assertEqual(reply.success, true, backend + ': prune success');
		assertDeepEqual(reply.result, {
			prunedSessions: [],
			skippedSessions: [],
			freedBytes: 0,
			errors: {},
		}, backend + ': prune result');

		reply = await rpc(socket, reader, 'getNetworkDrives');
		assertEqual(reply.success, true, backend + ': network drives success');
		assertDeepEqual(reply.result, { drives: [] },
			backend + ': network drives result');

		reply = await rpc(socket, reader, 'getMemoryInfo');
		assertEqual(reply.success, true, backend + ': memory success');
		assertNumber(reply.result.totalBytes, backend + ': memory total');
		assertNumber(reply.result.freeBytes, backend + ': memory free');
		assertNumber(reply.result.availableBytes,
			backend + ': memory available');
		assert(reply.result.totalBytes >= reply.result.freeBytes,
			backend + ': total >= free');
		assert(reply.result.availableBytes > 0,
			backend + ': available > 0');

		reply = await rpc(socket, reader, 'sendGuestResponse',
			{ id: 'test-1', resultJson: '{}' });
		assertEqual(reply.success, true, backend + ': sendGuestResponse');
		assertDeepEqual(reply.result, {},
			backend + ': sendGuestResponse no-op');

		reply = await rpc(socket, reader, 'refreshGuestProxy');
		assertEqual(reply.success, false, backend + ': unknown success=false');
		assertEqual(reply.error, 'unknown method: refreshGuestProxy',
			backend + ': unknown method text');

		socket.end();

		// SIGTERMではsocketを片付けて正常終了する
		const exited = new Promise((resolve) => {
			daemon.child.once('exit', (code, signal) => resolve({ code, signal }));
		});
		daemon.child.kill('SIGTERM');
		assertDeepEqual(await withDeadline(exited, 5000, 'host: SIGTERM exit'),
			{ code: 0, signal: null }, 'host: SIGTERM exit status');
		assertEqual(fs.existsSync(socketPath), false, 'host: socket removed');
	} finally {
		stopDaemon(daemon.child);
	}
}

async function unavailableSuite() {
	const marker = path.join(ROOT, 'ran-on-host');
	const failing = path.join(ROOT, 'failing-bwrap');
	const empty = path.join(ROOT, 'empty-path');
	fs.mkdirSync(failing);
	fs.mkdirSync(empty);
	fs.writeFileSync(path.join(failing, 'bwrap'),
		'#!/bin/sh\necho "setting up uid map: Permission denied" >&2\nexit 1\n',
		{ mode: 0o755 });

	// PATHを差し替え、ホストのbwrapとQEMUに左右されないようにする
	for (const [backend, bin, reason] of [
		['', failing, 'the bubblewrap sandbox test failed'],
		['', empty, 'neither bubblewrap nor KVM is available'],
		['bwrap', failing, 'the bubblewrap sandbox test failed'],
		['bwrap', empty, 'bubblewrap is not installed'],
	]) {
		const daemon = startDaemon(backend, { PATH: bin });
		try {
			const socket = await connect(await daemon.socketPath);
			const reader = makeReader(socket);
			const calls = [
				['startVM', {}],
				['spawn', { id: 'p', name: 's', command: '/bin/sh',
					args: ['-c', ': > ' + marker] }],
				['mountPath', { subpath: 'x', mountName: 'x' }],
				['installSdk', { sdkSubpath: 'x', version: '1' }],
			];
			for (const [method, params] of calls) {
				const reply = await rpc(socket, reader, method, params);
				assertEqual(reply.success, false, reason + ': ' + method);
				assert(reply.error.includes(reason),
					method + ': unexpected error ' + reply.error);
			}
			const reply = await rpc(socket, reader, 'isGuestConnected');
			assertDeepEqual(reply.result, { connected: false },
				reason + ': guest stays disconnected');
			socket.end();
		} finally {
			stopDaemon(daemon.child);
		}
	}
	assertEqual(fs.existsSync(marker), false, 'nothing ran on the host');
}

async function guestForwardingDisabledSuite() {
	isolatedHome();
	const { KvmBackend } = require(SERVICE);
	const { PassThrough } = require('stream');
	const events = [];
	const backend = new KvmBackend((event) => events.push(event));
	const guest = new PassThrough();
	let guestWrites = '';
	guest.on('data', (data) => { guestWrites += data.toString(); });
	backend._guestConn = guest;
	backend._guestBuffer = Buffer.alloc(0);
	backend.guestConnected = true;

	backend._handleGuestData(frame({
		type: 'request',
		id: 'g1',
		method: 'classifyCliPlugin',
		params: { sessionId: 's1' },
	}));
	// 対照: 同じ経路で送信したイベントはアプリへ届く
	backend._handleGuestData(frame({
		type: 'event',
		event: 'stdout',
		params: { id: 'p1', data: 'x' },
	}));
	assertDeepEqual(events.map((event) => event.type), ['stdout'],
		'guest forwarding: request frame not re-emitted');

	await assertRejects(
		backend.sendGuestResponse({ id: 'g1', resultJson: '{}' }),
		'guest forwarding: sendGuestResponse',
		'handler not registered: sendGuestResponse'
			+ ' (unsupported on KVM backend: guest wire protocol unverified)');
	assertEqual(guestWrites, '', 'guest forwarding: guest received no frames');
	guest.end();
}

async function framingSuite() {
	const daemon = startDaemon('host');
	try {
		const socketPath = await daemon.socketPath;
		const socket = await connect(socketPath);
		const reader = makeReader(socket);

		const message = frame({
			id: 41,
			method: 'getMemoryInfo',
			params: {},
		});
		socket.write(message.subarray(0, 2));
		await new Promise((resolve) => setImmediate(resolve));
		socket.write(message.subarray(2, 7));
		await new Promise((resolve) => setImmediate(resolve));
		socket.write(message.subarray(7));
		const first = await reader.next();
		assertEqual(first.id, 41, 'framing: split frame id');
		assertEqual(first.success, true, 'framing: split frame success');

		socket.write(Buffer.concat([
			frame({ id: 42, method: 'getMemoryInfo', params: {} }),
			frame({ id: 43, method: 'getNetworkDrives', params: {} }),
		]));
		const replies = [await reader.next(), await reader.next()];
		const ids = replies.map((reply) => reply.id).sort((a, b) => a - b);
		assertDeepEqual(ids, [42, 43], 'framing: both ids echoed');
		for (const reply of replies) {
			assertEqual(reply.success, true, 'framing: batched reply success');
		}

		socket.end();
	} finally {
		stopDaemon(daemon.child);
	}
}

// KvmBackendが起動に必要とする2つを偽装する: ソケットを作成するvirtiofsdと
// smol-binイメージ
// virtiofsdのパスを返す
function fakeKvmDeps(binDir, bundleDir) {
	const virtiofsd = path.join(binDir, 'virtiofsd');
	fs.writeFileSync(virtiofsd,
		'#!/bin/sh\nfor a; do case "$a" in\n'
		+ '--socket-path=*) : > "${a#--socket-path=}" ;;\nesac; done\n'
		+ 'exec tail -f /dev/null\n', { mode: 0o755 });
	fs.writeFileSync(path.join(bundleDir, 'smol-bin.qcow2'), '');
	return virtiofsd;
}

async function waitRunning(socket, reader, label) {
	const deadline = Date.now() + 5000;
	let running = false;
	while (!running && Date.now() < deadline) {
		const reply = await rpc(socket, reader, 'isRunning', {});
		running = reply.result.running;
	}
	assertEqual(running, true, label);
}

// 実ゲストイメージで記録したゲスト側の挙動
// {result, error}で応答し、終了コードをcodeとして報告する
// 自身を更新した後に最初の接続を切断し、その後でのみ/sessionsをマウントする
async function kvmGuestSuite() {
	const home = isolatedHome();
	const { KvmBackend } = require(SERVICE);
	const events = [];
	const backend = new KvmBackend((event) => events.push(event));
	backend.bridgeSock = path.join(home, 'bridge.sock');
	backend.guestReadyInterval = 5;
	backend._startVsockBridge = () => {};
	const requests = [];
	let handler = null;
	const connectGuest = async () => {
		const socket = await connect(backend.bridgeSock);
		const reader = makeReader(socket);
		(async () => {
			for (;;) {
				const msg = await reader.next(60000);
				requests.push(msg);
				handler(msg, (body) => socket.write(
					frame({ type: 'response', id: msg.id, ...body })), socket);
			}
		})().catch(() => {});
		return socket;
	};

	// 準備完了: エラー応答、接続切断、その後成功
	let probes = 0;
	const reconnected = deferred();
	handler = (msg, reply, socket) => {
		probes += 1;
		if (probes === 1) {
			reply({ result: { totalBytes: 0 }, error: { code: -1,
				message: 'statfs /sessions: no such file or directory' } });
		} else if (probes === 2) {
			socket.destroy();
			backend._guestConn.once('close', () => {
				connectGuest().then(reconnected.resolve, reconnected.reject);
			});
		} else {
			reply({ result: { totalBytes: 1, sessions: [] } });
		}
	};
	const token = backend._beginStartup();
	const connected = backend._waitForGuest(token);
	await new Promise((resolve) => {
		backend._bridgeServer.once('listening', resolve);
	});
	await connectGuest();
	await withDeadline(connected, 1000, 'guest: connected');
	assertDeepEqual(backend.isGuestConnected(), { connected: false },
		'guest: not reported connected before it is ready');
	await withDeadline(
		backend._waitForGuestReady(token, Date.now() + 5000), 6000,
		'guest: ready');
	const guest = await reconnected.promise;
	assertEqual(probes, 3, 'guest: a dropped request fails at once');
	assertDeepEqual(backend.isGuestConnected(), { connected: true },
		'guest: reported connected once ready');

	// マウントは/からの相対パスで送られ、シンボリックリンクは解決され、不正なものは報告される
	const offHome = fs.realpathSync(fs.mkdtempSync(path.join(ROOT, 'off-')));
	fs.mkdirSync(path.join(home, 'proj'));
	fs.symlinkSync(offHome, path.join(home, 'link'));
	const rel = (p) => path.relative('/', p);
	const realHome = fs.realpathSync(home);
	handler = (msg, reply) => reply({ result: { id: 'p1', success: true } });
	const spawned = await backend.spawn({ id: 'p1', additionalMounts: {
		proj: { path: rel(path.join(home, 'proj')), mode: 'rwd' },
		link: { path: rel(path.join(home, 'link')), mode: 'ro' },
		gone: { path: rel(path.join(offHome, 'none')), mode: 'ro' },
	} });
	assertDeepEqual(spawned.failedMounts, ['gone'],
		'guest: rejected mount reported');
	assertDeepEqual(requests.at(-1).params.additionalMounts, {
		proj: { path: rel(path.join(realHome, 'proj')), mode: 'rwd' },
		link: { path: rel(offHome), mode: 'ro' },
	}, 'guest: mounts sent relative to the share root');

	handler = (msg, reply) => reply(
		{ result: { mountPoint: '/sessions/s/mnt/late', success: true } });
	assertDeepEqual(await backend.mountPath({ processId: 'p1',
		subpath: rel(offHome), mountName: 'late', mode: 'ro' }),
	{ guestPath: '/sessions/s/mnt/late' }, 'guest: mountPath result');
	assertEqual(requests.at(-1).method, 'mountPath',
		'guest: mountPath reaches the guest');
	const sent = requests.length;
	await assertRejects(backend.mountPath({ processId: 'p1',
		subpath: 'proc/1', mountName: 'x' }), 'guest: forbidden mountPath',
	'mountPath rejected: forbidden path: /proc/1');
	assertEqual(requests.length, sent, 'guest: forbidden path not forwarded');

	// 終了コードは保持され、プロセスは記録から消える
	assertDeepEqual(backend.isProcessRunning({ id: 'p1' }),
		{ running: true }, 'guest: running before exit');
	guest.write(frame({ type: 'event', event: 'exit',
		params: { id: 'p1', code: 7, peakBytes: 5 } }));
	const deadline = Date.now() + 2000;
	while (!events.some((e) => e.type === 'exit') && Date.now() < deadline) {
		await new Promise((resolve) => setImmediate(resolve));
	}
	assertDeepEqual(events.find((e) => e.type === 'exit'),
		{ type: 'exit', id: 'p1', peakBytes: 5, exitCode: 7 },
		'guest: exit code');
	assertDeepEqual(backend.isProcessRunning({ id: 'p1' }),
		{ running: false }, 'guest: not running after exit');

	// ゲストのエラーはクライアントへ届き、代わりにホストを読むことはない
	const refused = { result: { success: false },
		error: { code: -1, message: 'no space left on device' } };
	handler = (msg, reply) => reply(refused);
	await assertRejects(backend.spawn({ id: 'p2' }), 'guest: spawn error',
		'no space left on device');
	assertDeepEqual(backend.isProcessRunning({ id: 'p2' }),
		{ running: false }, 'guest: failed spawn is not running');
	fs.writeFileSync(path.join(home, 'secret'), 'host');
	await assertRejects(backend.readFile({ filePath: path.join(home, 'secret') }),
		'guest: refused read stays refused', 'no space left on device');

	// 拒否されたSDKインストールは成功として報告されない
	// 送信中に拒否された場合は、次のspawnのために保留されたままになる
	const sdk = { sdkSubpath: rel(home), version: '1.2.3' };
	await assertRejects(backend.installSdk(sdk), 'guest: sdk refused',
		'no space left on device');
	backend._pendingSdkInstall = sdk;
	await assertRejects(backend.spawn({ id: 'p3' }), 'guest: spawn without sdk',
		'no space left on device');
	assertEqual(requests.at(-1).method, 'installSdk',
		'guest: nothing spawned without the sdk');
	handler = (msg, reply) => reply({ result: { success: true } });
	await backend.spawn({ id: 'p3' });
	assertDeepEqual(requests.slice(-2).map((r) => r.method),
		['installSdk', 'spawn'], 'guest: sdk retried before the spawn');
	assertEqual(backend._pendingSdkInstall, null, 'guest: sdk no longer pending');

	// 起動後、接続が切れた場合は再度probeされるまで準備完了にならない
	backend.guestStarted = true;
	const closed = new Promise((resolve) => {
		backend._guestConn.once('close', resolve);
	});
	guest.destroy();
	await closed;
	const probed = deferred();
	let answer = null;
	handler = (msg, reply) => { answer = reply; probed.resolve(msg.method); };
	const second = await connectGuest();
	assertEqual(await withDeadline(probed.promise, 2000, 'guest: reprobe'),
		'getSessionsDiskInfo', 'guest: probed after a reconnect');
	assertDeepEqual(backend.isGuestConnected(), { connected: false },
		'guest: not ready before the probe is answered');
	answer({ result: { totalBytes: 1 } });
	const readyBy = Date.now() + 2000;
	while (!backend.isGuestConnected().connected && Date.now() < readyBy) {
		await new Promise((resolve) => setImmediate(resolve));
	}
	assertDeepEqual(backend.isGuestConnected(), { connected: true },
		'guest: ready again after the reconnect');

	// 応答しないゲストは期限やstopを超えて待機を続けさせない
	handler = () => {};
	await assertRejects(withDeadline(
		backend._waitForGuestReady(token, Date.now() + 50), 2000,
		'guest: deadline'), 'guest: silent guest',
	'VM guest did not become ready in time');
	const waiting = backend._waitForGuestReady(token, Date.now() + 60000);
	token.cancel();
	await withDeadline(waiting, 2000, 'guest: stop during a probe');

	backend._endStartup(token);
	second.destroy();
	await new Promise((resolve) => backend._bridgeServer.close(resolve));
}

// startVMはvirtiofsd経由で/を共有し、準備完了にならないゲストを起動する代わりに
// 不足しているものを名指しする
async function kvmShareSuite() {
	const home = isolatedHome();
	const binDir = path.join(home, 'bin');
	const bundleDir = path.join(home, 'bundle');
	fs.mkdirSync(binDir);
	fs.mkdirSync(bundleDir);
	fs.writeFileSync(path.join(binDir, 'qemu-img'),
		'#!/bin/sh\nexit 0\n', { mode: 0o755 });
	process.env.PATH = binDir + ':' + process.env.PATH;
	fs.writeFileSync(path.join(bundleDir, 'rootfs.qcow2'), '');
	const { KvmBackend } = require(SERVICE);
	const backend = new KvmBackend(() => {});
	await backend.init({ memoryMB: 1, cpuCount: 1 });
	const start = async () => {
		try {
			await backend.startVM({ bundlePath: bundleDir, memoryGB: 1 });
		} catch (e) {
			return e.message;
		}
		return 'started';
	};

	process.env.COWORK_VM_VIRTIOFSD_BIN = path.join(binDir, 'none');
	assert((await start()).startsWith('virtiofsd not found'),
		'share: missing virtiofsd is named');

	const virtiofsd = path.join(binDir, 'virtiofsd');
	const argsLog = path.join(home, 'virtiofsd.args');
	fs.writeFileSync(virtiofsd,
		'#!/bin/sh\nprintf "%s\\n" "$@" > "$FAKE_VIRTIOFSD_LOG"\nexit 3\n',
		{ mode: 0o755 });
	process.env.COWORK_VM_VIRTIOFSD_BIN = virtiofsd;
	process.env.FAKE_VIRTIOFSD_LOG = argsLog;
	assert((await start()).startsWith('smol-bin not found'),
		'share: missing smol-bin is named');
	assertEqual(fs.existsSync(argsLog), false,
		'share: nothing started without smol-bin');

	fs.writeFileSync(path.join(bundleDir, 'smol-bin.qcow2'), '');
	assertEqual(await start(),
		'virtiofsd failed: exited: code=3, signal=null',
		'share: a dead virtiofsd fails the start');
	const args = fs.readFileSync(argsLog, 'utf8').trim().split('\n');
	assert(args.includes('--shared-dir=/'), 'share: root is shared');
	assertEqual(backend.sessionDir, null, 'share: session reclaimed');
	assertEqual(backend.virtiofsdProcess, null, 'share: helper reclaimed');

	// 接続しないゲストは起動を失敗させ、次の起動は最初からやり直す
	fs.writeFileSync(path.join(binDir, 'qemu-system-x86_64'),
		'#!/bin/sh\nexec tail -f /dev/null\n', { mode: 0o755 });
	fakeKvmDeps(binDir, bundleDir);
	backend._startVsockBridge = () => {};
	backend.qmpConnectTimeout = 50;
	backend.qmpInitialDelay = 0;
	backend.guestWaitTimeout = 50;
	for (const label of ['first', 'second']) {
		assertEqual(await start(), 'VM guest did not become ready in time',
			'share: a guest that is not ready fails the start, ' + label);
		assertDeepEqual(backend.isRunning(), { running: false },
			'share: not running after the failed start');
		assertEqual(backend.qemuProcess, null, 'share: QEMU reclaimed');
	}
}

async function concurrencySuite() {
	const binDir = path.join(ROOT, 'bin');
	const bundleDir = path.join(ROOT, 'bundle');
	fs.mkdirSync(binDir);
	fs.mkdirSync(bundleDir);
	fs.writeFileSync(path.join(binDir, 'qemu-img'),
		'#!/bin/sh\nexit 0\n', { mode: 0o755 });
	fs.writeFileSync(path.join(binDir, 'qemu-system-x86_64'),
		'#!/bin/sh\nexec tail -f /dev/null\n', { mode: 0o755 });
	fs.writeFileSync(path.join(bundleDir, 'rootfs.qcow2'), '');

	const daemon = startDaemon('kvm', {
		PATH: binDir + ':' + process.env.PATH,
		COWORK_VM_VIRTIOFSD_BIN: fakeKvmDeps(binDir, bundleDir),
	});
	try {
		const socketPath = await daemon.socketPath;
		const socket = await connect(socketPath);
		const reader = makeReader(socket);

		socket.write(Buffer.concat([
			frame({
				id: 101,
				method: 'startVM',
				params: { bundlePath: bundleDir, memoryGB: 1 },
			}),
			frame({ id: 102, method: 'isRunning', params: {} }),
		]));

		const first = await reader.next(5000);
		assertEqual(first.id, 102,
			'concurrency: fast request replies before slow startVM');
		assertEqual(first.success, true, 'concurrency: isRunning success');
		await waitRunning(socket, reader,
			'concurrency: VM marked running before QMP wait');

		socket.end();
	} finally {
		stopDaemon(daemon.child);
	}
}

function isolatedHome() {
	const home = fs.mkdtempSync(path.join(ROOT, 'home-'));
	const xdg = fs.mkdtempSync(path.join(ROOT, 'xdg-'));
	process.env.HOME = home;
	process.env.XDG_RUNTIME_DIR = xdg;
	process.env.XDG_CONFIG_HOME = path.join(home, '.config');
	process.env.XDG_CACHE_HOME = path.join(home, '.cache');
	process.env.XDG_DATA_HOME = path.join(home, '.local', 'share');
	return home;
}

// QMPのpowerdownで終了するQEMUをtailで代替する
async function kvmStopSuite() {
	isolatedHome();
	const { KvmBackend } = require(SERVICE);
	const backend = new KvmBackend(() => {});
	const qemu = spawn('tail', ['-f', '/dev/null'], { stdio: 'ignore' });
	backend.qemuProcess = qemu;
	backend._sendQmpCommand = async () => { qemu.kill('SIGTERM'); };
	try {
		await withDeadline(backend.stopVM(), 5000, 'kvm stop: QEMU exit');
	} finally {
		qemu.kill('SIGKILL');
	}
}

function fakeLifecycleBackend() {
	const calls = [];
	const starts = [];
	const stops = [];
	const aborts = [];
	const cleanups = [];
	let wakeStart = null;
	let wakeStop = null;

	return {
		calls,
		starts,
		stops,
		aborts,
		cleanups,
		onStart(handler) {
			wakeStart = handler;
		},
		onStop(handler) {
			wakeStop = handler;
		},
		backend: {
			startVM(params) {
				calls.push('start:' + params.tag);
				const gate = deferred();
				starts.push(gate);
				if (wakeStart) {
					const wake = wakeStart;
					wakeStart = null;
					wake();
				}
				return gate.promise;
			},
			stopVM() {
				calls.push('stop');
				const gate = deferred();
				stops.push(gate);
				if (wakeStop) {
					const wake = wakeStop;
					wakeStop = null;
					wake();
				}
				return gate.promise;
			},
			requestStop() {
				aborts.push('request');
			},
			forceCleanup() {
				cleanups.push('force');
			},
			isRunning() {
				return { running: true };
			},
		},
	};
}

async function shutdownSuite() {
	process.env.COWORK_VM_BACKEND = 'host';
	const { VMManager } = require(SERVICE);

	// startは1つずつ実行され、失敗してもキューは詰まらない
	const serialManager = new VMManager();
	const serialFake = fakeLifecycleBackend();
	serialManager.backend = serialFake.backend;
	const startedFirst = deferred();
	serialFake.onStart(startedFirst.resolve);
	const first = serialManager.startVM({ tag: 'first' });
	await startedFirst.promise;
	const startedNext = deferred();
	serialFake.onStart(startedNext.resolve);
	const next = serialManager.startVM({ tag: 'next' });
	await flush();
	assertDeepEqual(serialFake.calls, ['start:first'],
		'lifecycle: concurrent start waits for the first');
	serialFake.starts[0].reject(new Error('start failed'));
	await assertRejects(first, 'lifecycle: failed start surfaces',
		'start failed');
	await withDeadline(startedNext.promise, 1000,
		'lifecycle: queue survives a failed start');
	assertDeepEqual(serialFake.calls, ['start:first', 'start:next'],
		'lifecycle: queued start runs after the first');
	serialFake.starts[1].resolve({});
	await next;

	const manager = new VMManager();
	manager.shutdownTimeout = 500;
	const fake = fakeLifecycleBackend();
	manager.backend = fake.backend;

	const startedA = deferred();
	fake.onStart(startedA.resolve);
	const startA = manager.startVM({ tag: 'a' });
	const startAOutcome = startA.then(() => null, (e) => e);
	await startedA.promise;

	const startB = manager.startVM({ tag: 'b' });
	const startBOutcome = startB.then(() => null, (e) => e);
	await flush();
	assertDeepEqual(fake.calls, ['start:a'], 'shutdown: start b queued');

	const stopStarted = deferred();
	fake.onStop(stopStarted.resolve);
	const shutdown = manager.shutdown();
	await withDeadline(stopStarted.promise, 1000,
		'shutdown: stop called during startup');
	assertDeepEqual(fake.calls, ['start:a', 'stop'],
		'shutdown: stop runs before queued start');
	assertEqual(fake.aborts.length, 1, 'shutdown: startup aborted');

	const after = manager.startVM({ tag: 'after' });
	const afterOutcome = after.then(() => null, (e) => e);
	assertEqual((await afterOutcome).message, 'Shutting down',
		'shutdown: new start rejected');
	assertEqual((await startAOutcome).message, 'Shutting down',
		'shutdown: active start rejected');
	assertEqual((await startBOutcome).message, 'Shutting down',
		'shutdown: queued start rejected');

	fake.starts[0].resolve({});
	await flush();
	assertDeepEqual(fake.calls, ['start:a', 'stop'],
		'shutdown: queued start never runs after stop');
	fake.stops[0].resolve({});
	await withDeadline(shutdown, 2000, 'shutdown: completes');
	assertDeepEqual(fake.calls, ['start:a', 'stop'],
		'shutdown: one final stop');
	assertDeepEqual(fake.cleanups, [],
		'shutdown: completed stop needs no forced cleanup');

	const stopManager = new VMManager();
	stopManager.shutdownTimeout = 500;
	const stopFake = fakeLifecycleBackend();
	stopManager.backend = stopFake.backend;
	const activeStop = deferred();
	stopFake.onStop(activeStop.resolve);
	const stopCall = stopManager.stopVM();
	const stopOutcome = stopCall.then(() => null, (e) => e);
	await withDeadline(activeStop.promise, 1000,
		'shutdown: active stop began');
	const stopShutdown = stopManager.shutdown();
	await flush();
	assertDeepEqual(stopFake.calls, ['stop'],
		'shutdown: reuses active stop');
	assertEqual((await stopOutcome).message, 'Shutting down',
		'shutdown: active stop rpc rejected');
	stopFake.stops[0].resolve({});
	await withDeadline(stopShutdown, 2000,
		'shutdown: active stop settles');
	assertDeepEqual(stopFake.calls, ['stop'],
		'shutdown: no second stop');

	const timeoutManager = new VMManager();
	timeoutManager.shutdownTimeout = 100;
	const timeoutFake = fakeLifecycleBackend();
	timeoutManager.backend = timeoutFake.backend;
	const timeoutStop = deferred();
	timeoutFake.onStop(timeoutStop.resolve);
	const timeoutShutdown = timeoutManager.shutdown();
	await withDeadline(timeoutStop.promise, 1000,
		'shutdown: timeout stop began');
	await withDeadline(timeoutShutdown, 2000,
		'shutdown: bounded stop wait');
	assertDeepEqual(timeoutFake.calls, ['stop'],
		'shutdown: timeout still stops');
	assertDeepEqual(timeoutFake.cleanups, ['force'],
		'shutdown: deadline forces cleanup before returning');

	const abortManager = new VMManager();
	const abortFake = fakeLifecycleBackend();
	abortManager.backend = abortFake.backend;
	const startedD = deferred();
	abortFake.onStart(startedD.resolve);
	const activeStart = abortManager.startVM({ tag: 'd' });
	const activeStartOutcome = activeStart.then(() => null, (e) => e);
	await startedD.promise;
	const queuedStart = abortManager.startVM({ tag: 'e' });
	const queuedStartOutcome = queuedStart.then(() => null, (e) => e);
	await flush();
	const stopDStarted = deferred();
	abortFake.onStop(stopDStarted.resolve);
	const stopD = abortManager.stopVM();
	assertEqual((await activeStartOutcome).message, 'VM stop requested',
		'stop: active start aborted');
	assertEqual((await queuedStartOutcome).message, 'VM stop requested',
		'stop: queued start cancelled');
	assertEqual(abortFake.aborts.length, 1,
		'stop: backend abort requested');
	abortFake.starts[0].resolve({});
	await withDeadline(stopDStarted.promise, 1000,
		'stop: stop runs after start settles');
	assertDeepEqual(abortFake.calls, ['start:d', 'stop'],
		'stop: aborted start never overlaps stop');
	abortFake.stops[0].resolve({});
	await withDeadline(stopD, 2000, 'stop: completes');
}

(async () => {
	switch (MODE) {
	case 'host':
		await hostSuite();
		break;
	case 'guestbridge':
		await guestForwardingDisabledSuite();
		break;
	case 'framing':
		await framingSuite();
		break;
	case 'concurrency':
		await concurrencySuite();
		break;
	case 'unavailable':
		await unavailableSuite();
		break;
	case 'kvmguest':
		await kvmGuestSuite();
		break;
	case 'kvmshare':
		await kvmShareSuite();
		break;
	case 'kvmstop':
		await kvmStopSuite();
		break;
	case 'shutdown':
		await shutdownSuite();
		break;
	default:
		fail('unknown mode: ' + MODE);
	}
})().catch((e) => {
	fail(e && e.stack ? e.stack : String(e));
});
NODE
	fi
}

@test "host backend: session disk, memory, network, unknown, clean SIGTERM exit" {
	run env TEST_ROOT="$TEST_ROOT" SERVICE_PATH="$SERVICE_PATH" \
		HARNESS="$HARNESS" node "$HARNESS" host
	[[ "$status" -eq 0 ]] || { echo "$output"; false; }
}

@test "no isolation: a failing or missing bwrap refuses every start instead of using the host" {
	run env TEST_ROOT="$TEST_ROOT" SERVICE_PATH="$SERVICE_PATH" \
		HARNESS="$HARNESS" node "$HARNESS" unavailable
	[[ "$status" -eq 0 ]] || { echo "$output"; false; }
}

@test "kvm guest bridge: a guest request is neither forwarded nor answerable" {
	run env TEST_ROOT="$TEST_ROOT" SERVICE_PATH="$SERVICE_PATH" \
		HARNESS="$HARNESS" node "$HARNESS" guestbridge
	[[ "$status" -eq 0 ]] || { echo "$output"; false; }
}

@test "framing: split frames, batched frames, request id echo" {
	run env TEST_ROOT="$TEST_ROOT" SERVICE_PATH="$SERVICE_PATH" \
		HARNESS="$HARNESS" node "$HARNESS" framing
	[[ "$status" -eq 0 ]] || { echo "$output"; false; }
}

@test "concurrency: startVM does not block a later request" {
	run env TEST_ROOT="$TEST_ROOT" SERVICE_PATH="$SERVICE_PATH" \
		HARNESS="$HARNESS" node "$HARNESS" concurrency
	[[ "$status" -eq 0 ]] || { echo "$output"; false; }
}

@test "kvm guest: readiness, mounts, exit codes and errors reach the client" {
	run env TEST_ROOT="$TEST_ROOT" SERVICE_PATH="$SERVICE_PATH" \
		HARNESS="$HARNESS" node "$HARNESS" kvmguest
	[[ "$status" -eq 0 ]] || { echo "$output"; false; }
}

@test "kvm share: root is shared and missing pieces fail the start" {
	run env TEST_ROOT="$TEST_ROOT" SERVICE_PATH="$SERVICE_PATH" \
		HARNESS="$HARNESS" node "$HARNESS" kvmshare
	[[ "$status" -eq 0 ]] || { echo "$output"; false; }
}

@test "kvm stop: returns as soon as QEMU exits after the powerdown" {
	run env TEST_ROOT="$TEST_ROOT" SERVICE_PATH="$SERVICE_PATH" \
		HARNESS="$HARNESS" node "$HARNESS" kvmstop
	[[ "$status" -eq 0 ]] || { echo "$output"; false; }
}

@test "lifecycle: starts are serialized and shutdown keeps one final stop" {
	run env TEST_ROOT="$TEST_ROOT" SERVICE_PATH="$SERVICE_PATH" \
		HARNESS="$HARNESS" node "$HARNESS" shutdown
	[[ "$status" -eq 0 ]] || { echo "$output"; false; }
}
