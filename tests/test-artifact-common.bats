#!/usr/bin/env bats
#
# @file test-artifact-common.bats
# @brief 成果物検証の共通ヘルパー (tests/test-artifact-common.sh) のテスト
#
# 実成果物の検証では合格側しか通らないため、
# test-artifact-rpm.shとtest-artifact-appimage.shが依存する
# ヘルパーのうち重要なものについて、失敗の判定が働くことを確認する

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ

#
# @brief テスト用の一時ディレクトリを用意し、検証用の共通ヘルパーを読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export HOME="$TEST_TMP/home"
	export XDG_CONFIG_HOME="$TEST_TMP/config"
	export XDG_CACHE_HOME="$TEST_TMP/cache"
	export XDG_DATA_HOME="$TEST_TMP/data"
	export XDG_STATE_HOME="$TEST_TMP/state"
	export XDG_RUNTIME_DIR="$TEST_TMP/runtime"
	mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
	chmod 700 "$XDG_RUNTIME_DIR"
	# shellcheck source=tests/test-artifact-common.sh
	source "$SCRIPT_DIR/test-artifact-common.sh"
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
# @brief ヘッダのみを持つ検査用のASARを作成する
# @param $1 出力先
# @param $2 ヘッダのJSON
# @note 実物と同じく、4バイト目のペイロード長、12バイト目の
#       ヘッダ文字列長、16バイト目からのJSONという並びにする
#
write_test_asar() {
	local asar_file="$1" header_json="$2"
	node -e '
const fs = require("fs");
const json = Buffer.from(process.argv[2], "utf8");
const payload = Buffer.alloc(8 + json.length);
payload.writeUInt32LE(json.length + 4, 0);
payload.writeUInt32LE(json.length, 4);
json.copy(payload, 8);
const prefix = Buffer.alloc(8);
prefix.writeUInt32LE(4, 0);
prefix.writeUInt32LE(payload.length, 4);
fs.writeFileSync(process.argv[1], Buffer.concat([prefix, payload]));
' "$asar_file" "$header_json"
}

#
# @brief ELF64ヘッダのみを持つ検査用のバイナリを作成する
# @param $1 出力先
# @param $2 e_machineの値 (x86_64は62、aarch64は183)
#
write_test_elf() {
	local elf_file="$1" machine="$2"
	node -e '
const fs = require("fs");
const header = Buffer.alloc(64);
header[0] = 0x7f;
header[1] = 0x45;
header[2] = 0x4c;
header[3] = 0x46;
header[4] = 2;
header[5] = 1;
header[6] = 1;
header.writeUInt16LE(Number(process.argv[2]), 18);
fs.writeFileSync(process.argv[1], header);
' "$elf_file" "$machine"
}

@test "print_summary: exits 1 on a failure, or on a skip only with ARTIFACT_FAIL_ON_SKIP=1" {
	local label flag checks expected
	while IFS='|' read -r label flag checks expected; do
		ARTIFACT_FAIL_ON_SKIP=$flag run bash -c \
			'source "$1"; for check in $2; do "$check" x; done; print_summary' \
			_ "$SCRIPT_DIR/test-artifact-common.sh" "$checks"
		[[ $status -eq $expected ]] \
			|| { echo "case: $label: status=$status $output"; return 1; }
		[[ $label != skip-strict || $output == *'ARTIFACT_FAIL_ON_SKIP=1'* ]] \
			|| { echo "case: $label: message: $output"; return 1; }
	done <<'EOF'
skip-default|0|skip|0
skip-strict|1|pass skip|1
pass-strict|1|pass|0
fail-default|0|pass fail|1
EOF
}

@test "assert_asar_unpacked_entries: FAIL when an entry is missing or not unpacked" {
	local asar="$TEST_TMP/app.asar"
	local entry='node_modules/@ant/claude-native/index.js'
	local label header expected
	for label in not-unpacked missing; do
		case $label in
			not-unpacked)
				header='{"files":{"node_modules":{"files":{"@ant":{"files":{"claude-native":{"files":{"index.js":{"size":1,"offset":"0"}}}}}}}}}'
				expected="not-unpacked=[$entry]"
				;;
			missing)
				header='{"files":{"package.json":{"size":1,"offset":"0"}}}'
				expected="missing=[$entry]"
				;;
		esac
		write_test_asar "$asar" "$header"
		run assert_asar_unpacked_entries "$asar" "$entry"
		[[ $output == *'[FAIL]'*"$expected"* ]] \
			|| { echo "case: $label: $output"; return 1; }
		_pass_count=0
		_fail_count=0
		assert_asar_unpacked_entries "$asar" "$entry" 2>/dev/null || true
		(( _pass_count == 0 )) || { echo "case: $label pass=$_pass_count"; return 1; }
		(( _fail_count == 1 )) || { echo "case: $label fail=$_fail_count"; return 1; }
	done
}

@test "assert_elf_arch: FAIL on an aarch64 ELF checked as amd64 (mutation check)" {
	local elf="$TEST_TMP/pty.node"
	write_test_elf "$elf" 183
	_pass_count=0
	_fail_count=0
	run assert_elf_arch "$elf" amd64
	[[ $output == *'[FAIL]'* ]]
	[[ $output == *'arm64'* ]]
	[[ $output == *'amd64'* ]]
	assert_elf_arch "$elf" amd64 2>/dev/null || true
	(( _pass_count == 0 ))
	(( _fail_count == 1 ))
}

@test "assert_package_chain: FAIL unless the wrapper is required at top level before originalMain" {
	local label app expected
	for label in commented-out multiline-comment unused-function wrong-order; do
		app="$TEST_TMP/app-$label"
		mkdir -p "$app/.vite/build"
		printf '%s\n' \
			'{"main":"frame-fix-entry.js","originalMain":".vite/build/launcher.js","desktopName":"claude-desktop.desktop"}' \
			> "$app/package.json"
		expected='does not require the wrapper and originalMain at top level'
		case $label in
			commented-out)
				printf '%s\n' \
					"// require('./frame-fix-wrapper.js');" \
					"require('./.vite/build/launcher.js');" \
					> "$app/frame-fix-entry.js"
				;;
			multiline-comment)
				printf '%s\n' \
					'/*' \
					"require('./frame-fix-wrapper.js');" \
					'*/' \
					"require('./.vite/build/launcher.js');" \
					> "$app/frame-fix-entry.js"
				;;
			unused-function)
				printf '%s\n' \
					'function unused() {' \
					"	require('./frame-fix-wrapper.js');" \
					'}' \
					"require('./.vite/build/launcher.js');" \
					> "$app/frame-fix-entry.js"
				;;
			wrong-order)
				expected='requires originalMain before frame-fix-wrapper.js'
				printf '%s\n' \
					"require('./.vite/build/launcher.js');" \
					"require('./frame-fix-wrapper.js');" \
					> "$app/frame-fix-entry.js"
				;;
		esac
		printf '%s\n' '// original main' > "$app/.vite/build/launcher.js"
		_pass_count=0
		_fail_count=0
		run assert_package_chain "$app"
		[[ $output == *'[FAIL]'* ]] || { echo "case: $label FAIL output"; return 1; }
		[[ $output == *"$expected"* ]] \
			|| { echo "case: $label message"; return 1; }
		assert_package_chain "$app" 2>/dev/null || true
		(( _pass_count == 0 )) || { echo "case: $label pass=$_pass_count"; return 1; }
		(( _fail_count == 1 )) || { echo "case: $label fail=$_fail_count"; return 1; }
	done
}

@test "assert_no_hidden_reports: FAIL for the module, an unreadable tree or a guard outside the main chunk" {
	local app="$TEST_TMP/app" label
	local build="$app/.vite/build"
	local guard='if(process.platform==="linux")return!1;'
	mkdir -p "$build"
	printf '%s' 'require("./index.chunk-main.js")' > "$build/index.js"
	printf '%s' "function w(e){${guard}return!e()&&!process.env.CI}" \
		'if(w(off))v.crashReporter.start({})' > "$build/index.pre.js"
	printf '%s' "function p(){${guard}return!J().telemetry.disableNonessential}" \
		'function s(){if(!p())return"off";return L("[EventLogging] CI run")}' \
		> "$build/index.chunk-main.js"
	_pass_count=0
	_fail_count=0
	assert_no_hidden_reports "$app" || true
	(( _pass_count == 2 && _fail_count == 0 ))

	for label in module missing other-chunk; do
		rm -rf "$TEST_TMP/case"
		case $label in
			module)
				cp -r "$app" "$TEST_TMP/case"
				printf x > "$TEST_TMP/case/umber-finch.bin"
				;;
			other-chunk)
				cp -r "$app" "$TEST_TMP/case"
				cp "$build/index.chunk-main.js" \
					"$TEST_TMP/case/.vite/build/index.chunk-other.js"
				sed -i "s/if(process.platform===\"linux\")return!1;//" \
					"$TEST_TMP/case/.vite/build/index.chunk-main.js"
				;;
		esac
		_fail_count=0
		assert_no_hidden_reports "$TEST_TMP/case" || true
		(( _fail_count > 0 )) || { echo "case: $label"; return 1; }
	done
}
