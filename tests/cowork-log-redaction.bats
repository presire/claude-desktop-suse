#!/usr/bin/env bats
#
# @file cowork-log-redaction.bats
# @brief cowork-vm-service.jsのリクエストログが秘密値を伏せることを確認する
#
# 上流18.xはaddApprovedOauthTokenに{token}、spawnにoauthTokenを渡す。
# handleRequestをCOWORK_VM_DEBUG=1で直接呼び、デーモンのログファイルに
# メソッド名は残り、秘密値は残らないことを検証する。ログの出力だけを対象とし、
# リクエストの処理結果は変えないことも併せて確認する。
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ

#
# @brief テストごとにHOMEを隔離し、デバッグログを有効にする
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @note require時に~/.config/Claude/logsを作るため、HOMEは必ず隔離する
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	export HOME="$TEST_TMP/home"
	mkdir -p "$HOME"
	export XDG_RUNTIME_DIR="$TEST_TMP/run"
	mkdir -p "$XDG_RUNTIME_DIR"
	export COWORK_VM_DEBUG=1
	export SERVICE_PATH="${SCRIPT_DIR}/../scripts/cowork-vm-service.js"
	export DAEMON_LOG="$HOME/.config/Claude/logs/cowork_vm_daemon.log"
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

#
# @brief handleRequestを1回呼び、応答をJSONでstdoutへ出す
# @param $1 リクエストのJSON文字列
#
_handle() {
	node -e '
const svc = require(process.env.SERVICE_PATH);
svc.handleRequest(JSON.parse(process.argv[1]), null).then((response) => {
    process.stdout.write(JSON.stringify(response));
});
' "$1"
}

@test "addApprovedOauthToken: token is redacted, method name is logged" {
	run _handle '{"method":"addApprovedOauthToken","params":{"token":"sk-ant-oat01-SECRETTOKEN"}}'
	[[ $status -eq 0 ]]
	run cat "$DAEMON_LOG"
	[[ $output == *'Request: addApprovedOauthToken'* ]]
	[[ $output != *SECRETTOKEN* ]]
	[[ $output != *sk-ant-oat01* ]]
	[[ $output == *'[redacted]'* ]]
}

@test "spawn: oauthToken is redacted, env stays redacted, other params stay visible" {
	run _handle '{"method":"spawn","params":{"id":"proc-1","name":"visible-name","command":"/bin/true","oauthToken":"SECRETOAUTH","env":{"ANTHROPIC_API_KEY":"SECRETENV"}}}'
	[[ $status -eq 0 ]]
	run cat "$DAEMON_LOG"
	[[ $output == *'Request: spawn'* ]]
	[[ $output == *visible-name* ]]
	[[ $output == *'[env: redacted]'* ]]
	[[ $output != *SECRETOAUTH* ]]
	[[ $output != *SECRETENV* ]]
}

@test "nested and renamed secret keys are redacted at any depth" {
	run _handle '{"method":"configure","params":{"auth":{"accessToken":"SECRETACCESS","apiKey":"SECRETAPIKEY"},"list":[{"password":"SECRETPASS"}],"keep":"visible-value"}}'
	[[ $status -eq 0 ]]
	run cat "$DAEMON_LOG"
	[[ $output == *visible-value* ]]
	[[ $output != *SECRETACCESS* ]]
	[[ $output != *SECRETAPIKEY* ]]
	[[ $output != *SECRETPASS* ]]
}

@test "configure: the Configured line records only applied settings, not env values" {
	run _handle '{"method":"configure","params":{"memoryMB":2048,"env":{"HTTPS_PROXY":"http://user:PROXYPASS@proxy.example:3128"}}}'
	[[ $status -eq 0 ]]
	run cat "$DAEMON_LOG"
	[[ $output == *'Configured:'* ]]
	[[ $output == *2048* ]]
	[[ $output == *'[env: redacted]'* ]]
	[[ $output != *PROXYPASS* ]]
}

@test "unknown method with a token param still logs only the method name" {
	run _handle '{"method":"noSuchMethod","params":{"token":"SECRETUNKNOWN"}}'
	[[ $status -eq 0 ]]
	[[ $output == *'unknown method: noSuchMethod'* ]]
	run cat "$DAEMON_LOG"
	[[ $output == *'Request: noSuchMethod'* ]]
	[[ $output != *SECRETUNKNOWN* ]]
}

@test "redactSecrets does not mutate the request params" {
	run node -e '
const { redactSecrets } = require(process.env.SERVICE_PATH);
const params = { token: "T1", nested: { oauthToken: "T2" }, name: "n" };
const copy = JSON.stringify(params);
const redacted = redactSecrets(params);
if (JSON.stringify(params) !== copy) { console.error("mutated"); process.exit(1); }
if (JSON.stringify(redacted) !== JSON.stringify({ token: "[redacted]", nested: { oauthToken: "[redacted]" }, name: "n" })) {
    console.error("unexpected " + JSON.stringify(redacted)); process.exit(1);
}
'
	[[ $status -eq 0 ]]
}
