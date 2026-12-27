#!/usr/bin/env bats
# shellcheck disable=SC2016 # JavaScriptは文字列リテラルとして渡す
#
# @file cowork-local-process.bats
# @brief hostとbwrapの両バックエンドが共有する、子プロセスの入出力を確認する
#
# 実際の子プロセスを_spawnLocalで起動し、標準入力の切断、読み取り境界で
# 分かれた多バイト文字、起動の失敗を検証する。待機は時間ではなく、
# バックエンドが発行するイベントで行う。
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ

NODE_PREAMBLE='
const { HostBackend } = require(process.env.SERVICE_PATH);
const events = [];
const waiters = [];
const backend = new HostBackend((event) => {
    events.push(event);
    for (const w of [...waiters]) w();
});
// 条件を満たすイベントが届くまで待機する
const until = (pred) => new Promise((resolve) => {
    const check = () => {
        const hit = events.find(pred);
        if (!hit) return;
        waiters.splice(waiters.indexOf(check), 1);
        resolve(hit);
    };
    waiters.push(check);
    check();
});
const start = (id, cmd, args) =>
    backend._spawnLocal(id, cmd, args, process.env.TEST_TMP, { PATH: process.env.PATH });
const main = (body) => body().then(() => process.exit(0),
    (e) => { console.error(e); process.exit(1); });
'

#
# @brief 一時ディレクトリを用意し、HOMEを隔離する
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global SERVICE_PATH 検証対象のデーモンのパス (本関数で設定する)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	export HOME="$TEST_TMP/home"
	export XDG_RUNTIME_DIR="$TEST_TMP/runtime"
	export SERVICE_PATH="$SCRIPT_DIR/../scripts/cowork-vm-service.js"
	mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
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

@test "local process: writing to a child that closed stdin does not end the daemon" {
	run timeout 30 node -e "$NODE_PREAMBLE"'
main(async () => {
    const proc = start("p1", "bash", ["--norc", "-c", "exec 0<&-; echo closed; exec sleep 30"]);
    await until((e) => e.type === "stdout" && e.data.includes("closed"));
    const closed = new Promise((resolve) => proc.stdin.once("close", resolve));
    await backend.writeStdin({ id: "p1", data: "x\n" });
    await closed;
    // 切断後の書き込みも例外にならない
    await backend.writeStdin({ id: "p1", data: "y\n" });
    proc.kill("SIGKILL");
    console.log("alive");
});'
	[[ $status -eq 0 ]] || { echo "$output"; false; }
	[[ $output == *alive* ]]
}

@test "local process: a character split across reads arrives intact" {
	run timeout 30 node -e "$NODE_PREAMBLE"'
main(async () => {
    // 「あ」(E3 81 82) の途中で止め、1バイト目を読み取った後に残りを書かせる
    for (const [type, fd] of [["stdout", 1], ["stderr", 2]]) {
        const proc = start(type, "bash", ["--norc", "-c",
            `printf "a\\xe3" >&${fd}; read -r _; printf "\\x81\\x82b" >&${fd}`]);
        await until((e) => e.id === type && e.type === type);
        await backend.writeStdin({ id: type, data: "go\n" });
        await new Promise((resolve) => proc.once("close", resolve));
        console.log(type + ":" + events.filter((e) => e.id === type && e.type === type)
            .map((e) => e.data).join(""));
    }
});'
	[[ $status -eq 0 ]] || { echo "$output"; false; }
	[[ $output == $'stdout:aあb\nstderr:aあb' ]] || { echo "$output"; false; }
}

@test "local process: a failed start reports exit and leaves no process behind" {
	run timeout 30 node -e "$NODE_PREAMBLE"'
main(async () => {
    start("p1", process.env.TEST_TMP + "/missing", []);
    const exit = await until((e) => e.type === "exit");
    console.log(events.map((e) => e.type).join(","), exit.id, exit.exitCode,
        backend.isProcessRunning({ id: "p1" }).running);
});'
	[[ $status -eq 0 ]] || { echo "$output"; false; }
	[[ $output == 'error,exit p1 127 false' ]]
}

@test "local process: running out of file descriptors fails the start, not the daemon" {
	run timeout 30 bash --norc -c 'ulimit -n 64 && exec node -e "$1"' _ "$NODE_PREAMBLE"'
const fs = require("fs");
main(async () => {
    const held = [];
    try {
        for (;;) held.push(fs.openSync("/dev/null", "r"));
    } catch (e) {
        if (e.code !== "EMFILE") throw e;
    }
    try {
        start("p1", "true", []);
    } finally {
        held.forEach((fd) => fs.closeSync(fd));
    }
    const exit = await until((e) => e.type === "exit");
    console.log(events.map((e) => e.type).join(","), exit.id, exit.exitCode,
        backend.isProcessRunning({ id: "p1" }).running);
});'
	[[ $status -eq 0 ]] || { echo "$output"; false; }
	[[ $output == 'error,exit p1 127 false' ]] || { echo "$output"; false; }
}
