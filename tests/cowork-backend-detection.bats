#!/usr/bin/env bats
#
# @file cowork-backend-detection.bats
# @brief classifyBwrapProbeErrorがbwrapの失敗原因を分類する様子を確認する
#
# bwrapのサンドボックス検査が失敗した理由を診断する
# これによりデーモンは、そのまま壊れたKVMバックエンドへ進むのではなく、
# 対処できる内容のエラーを出せる
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ

# node -e へ渡す共通の検証コード
# assertとassertEqual、エラー組み立て用のmkErrを定義する
NODE_PREAMBLE='
const {
    classifyBwrapProbeError,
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

function mkErr(stderr, message) {
    return {
        message: message || "Command failed",
        stderr: Buffer.from(stderr || ""),
        stdout: Buffer.from(""),
    };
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

# usernsと判定すべき入力
# AppArmorによる拒否や、ユーザー名前空間の作成失敗を含む

@test "classifyBwrapProbeError: user namespace denials classify as userns" {
	run node -e "${NODE_PREAMBLE}
forCases([
    ['EPERM on user namespace',
        'bwrap: Creating new user namespace: Operation not permitted'],
    ['uid map denial', 'bwrap: setting up uid map: Permission denied'],
    ['apparmor keyword', 'denied by AppArmor policy'],
    ['CLONE_NEW*', 'bwrap: unshare: CLONE_NEWUSER failed: EPERM'],
    ['CAP_SYS_ADMIN hint', 'need CAP_SYS_ADMIN to create user namespace'],
    // 上の行はuser namespaceの語だけでも通るので、単独の行も置く
    ['CAP_SYS_ADMIN alone', 'bwrap: need CAP_SYS_ADMIN'],
], (label, stderr) => {
    const r = classifyBwrapProbeError(mkErr(stderr));
    assertEqual(r.kind, 'userns', label);
    assertEqual(r.stderr, stderr, label + ': stderr is preserved');
});
"
	[[ "$status" -eq 0 ]]
}

# unknownと判定すべき入力
# usernsに無関係な失敗や、標準エラーを持たないエラーを含む

@test "classifyBwrapProbeError: unrelated, stderr-less, empty and null errors are unknown" {
	run node -e "${NODE_PREAMBLE}
const missing = 'bwrap: No such file or directory: /does-not-exist';
forCases([
    ['unrelated bwrap failure', mkErr(missing), missing],
    ['spawn ENOENT without stderr',
        { message: 'spawn bwrap ENOENT', code: 'ENOENT' }, ''],
    ['empty error object', {}, ''],
    ['null error', null, ''],
], (label, err, stderr) => {
    const r = classifyBwrapProbeError(err);
    assertEqual(r.kind, 'unknown', label);
    assertEqual(r.stderr, stderr, label + ': stderr');
});
"
	[[ "$status" -eq 0 ]]
}
