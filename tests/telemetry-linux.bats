#!/usr/bin/env bats
# shellcheck disable=SC2016 # JavaScriptは文字列リテラルとして渡す
#
# @file telemetry-linux.bats
# @brief Linuxでエラー報告と利用統計の送信を止めるパッチ (D-009) を検証する
#
# 確認する性質は次のとおり
#
#   * エラー報告と利用統計の判定が、Linuxでは偽、他のOSでは元の値を返す
#   * どちらか1か所でもアンカーが無い、または曖昧な場合は、両方とも書き換えずに失敗する
#   * 2回目の実行でバイト列が変わらない
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルのディレクトリ

#
# @brief 実際のバンドルと同じ2ファイル構成の固定データを用意し、パッチを読み込む
# @global main_js メインプロセスのチャンク (本関数で設定する)
# @global pre_js エラー報告を初期化するファイル (本関数で設定する)
# @global project_root リポジトリのルート (本関数で設定する)
# @note チャンク側にもエラー報告の判定と同じ形の関数を置き、変更されないことを確かめる
#
setup() {
	project_root="$SCRIPT_DIR/.."
	main_js="$BATS_TEST_TMPDIR/index.chunk-abc.js"
	pre_js="$BATS_TEST_TMPDIR/index.pre.js"
	printf '%s' 'function w$(e){return!e()&&!process.env.CI}' \
		'if(w$(off))v.crashReporter.start({uploadToServer:!0});' > "$pre_js"
	printf '%s' 'function p$(){return!J().telemetry.disableNonessential}' \
		'function A(e){return!e()&&!process.env.CI}' \
		'function send(){if(!p$())return"off";if(process.env.CI)' \
		'return L("[EventLogging] CI run"),"ci";return"/api/event_logging/v2/batch"}' \
		> "$main_js"
	# shellcheck source=scripts/patches/telemetry.sh
	source "$SCRIPT_DIR/../scripts/patches/telemetry.sh"
}

#
# @brief 適用後の判定を指定したOSとして実行し、結果をJSONで出力する
# @param $1 process.platformの値
#
run_gates() {
	PLATFORM="$1" PRE="$pre_js" MAIN="$main_js" node -e '
const fs = require("fs"), vm = require("vm");
const starts = [];
const box = { process: { platform: process.env.PLATFORM, env: {} }, off: () => false,
	J: () => ({ telemetry: { disableNonessential: false } }),
	v: { crashReporter: { start: (o) => starts.push(o) } } };
vm.createContext(box);
for (const f of [process.env.PRE, process.env.MAIN]) vm.runInContext(fs.readFileSync(f, "utf8"), box);
console.log(JSON.stringify([starts.length, box.send(), box.A(() => false)]));'
}

@test "telemetry: both senders are off on Linux only, and a second run changes nothing" {
	run patch_disable_telemetry
	[[ $status -eq 0 ]] || { echo "$output"; return 1; }

	[[ $(run_gates linux) == '[0,"off",true]' ]] || { run_gates linux; return 1; }
	[[ $(run_gates win32) == '[1,"/api/event_logging/v2/batch",true]' ]] \
		|| { run_gates win32; return 1; }

	cp "$pre_js" "$BATS_TEST_TMPDIR/pre.once"
	cp "$main_js" "$BATS_TEST_TMPDIR/main.once"
	run patch_disable_telemetry
	[[ $status -eq 0 && $output == *'already present'* ]] || { echo "$output"; return 1; }
	cmp "$pre_js" "$BATS_TEST_TMPDIR/pre.once"
	cmp "$main_js" "$BATS_TEST_TMPDIR/main.once"
}

@test "telemetry: a missing or ambiguous anchor fails without writing either file" {
	# 3つ組: ケース名、壊すファイル、sedの式
	local -a cases=(
		'missing crash gate' "$pre_js" 's/process\.env\.CI/process.env.OTHER/'
		'ambiguous crash gate' "$pre_js" 's/$/function z(e){return!e()\&\&!process.env.CI}/'
		'crash gate without its sender' "$pre_js" 's/crashReporter\.start/other/'
		'sender calls another crash gate' "$pre_js"
		's/if(w\$/const live=e=>!e()\&\&!process.env.CI;if(live/'
		'missing statistics gate' "$main_js" 's/disableNonessential/renamed/'
		'sender calls another statistics gate' "$main_js"
		's/if(!p\$/const live=()=>!J().telemetry.disableNonessential;if(!live/'
		'ambiguous statistics gate' "$main_js"
		's/$/function z(){return!J().telemetry.disableNonessential}/'
	)
	cp "$pre_js" "$BATS_TEST_TMPDIR/pre.orig"
	cp "$main_js" "$BATS_TEST_TMPDIR/main.orig"
	local i
	for (( i = 0; i < ${#cases[@]}; i += 3 )); do
		cp "$BATS_TEST_TMPDIR/pre.orig" "$pre_js"
		cp "$BATS_TEST_TMPDIR/main.orig" "$main_js"
		sed -i "${cases[i + 2]}" "${cases[i + 1]}"
		cp "$pre_js" "$BATS_TEST_TMPDIR/pre.before"
		cp "$main_js" "$BATS_TEST_TMPDIR/main.before"
		run patch_disable_telemetry
		if [[ $status -eq 0 || $output != *'telemetry patch anchor failed'* ]] \
			|| ! cmp "$pre_js" "$BATS_TEST_TMPDIR/pre.before" \
			|| ! cmp "$main_js" "$BATS_TEST_TMPDIR/main.before"; then
			echo "case: ${cases[i]}: $status: $output"
			return 1
		fi
	done
}
