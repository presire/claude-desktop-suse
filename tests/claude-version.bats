#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031,SC2317,SC2329 # @testごとのサブシェル内での変更は意図したもの、wgetのスタブは読み込んだsetup側スクリプトから呼ばれる (shellcheck 0.10未満ではSC2317)
#
# @file claude-version.bats
# @brief scripts/check-claude-version.shの比較と、既定のClaude固定バージョン (D-005) の解決・ハッシュ検証のテスト
#
# check-claude-version.shはRELEASESの解析 (UTF-8のBOMがある場合)、固定バージョンとの比較、
# 異常系を、テスト用の固定データのみで検証する
# リポジトリ側の実際のCLAUDE_PINNED_VERSIONは参照しない
#
# --claude-versionも--claude-sha256も指定しない場合、
# resolve_latest_urlは検証済みのバージョンとアーキテクチャごとのSHA-256を採用する
# download_claude_installerは、そこで決まったハッシュを実際のダウンロードに適用する
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/../scripts" && pwd)"  # 対象スクリプトがあるディレクトリ
CHECK_SCRIPT="$SCRIPT_DIR/check-claude-version.sh"                        # 検証対象のバージョン検査スクリプト

#
# @brief 検証に使用する状態を用意し、対象スクリプトとwgetのスタブを読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global PIN_FILE 固定バージョンを宣言したファイル (本関数で設定する)
# @global X64_FILE x64向けRELEASESの代わりに使用するファイル (本関数で設定する)
# @global ARM64_FILE arm64向けRELEASESの代わりに使用するファイル (本関数で設定する)
# @global architecture 対象アーキテクチャ (amd64から始める)
# @global local_exe_path --exeで指定された実行ファイルのパス (本関数で設定する)
# @global claude_version_override --claude-versionの指定値 (既定は空)
# @global claude_sha256_override --claude-sha256の指定値 (既定は空)
# @global claude_nupkg_sha256 解決したnupkgのSHA-256 (未解決なら空)
# @global claude_nupkg_sha1 RELEASESから読んだSHA-1 (未読なら空)
# @global releases_fixture RELEASESの代わりに返す固定データのパス (本関数で設定する)
# @global releases_fail trueにするとRELEASESの取得が失敗する (本関数で設定する)
# @global wget_log スタブが受け取った引数の記録先 (本関数で設定する)
# @note wgetはネットワークを使用せず、RELEASESの取得と直接ダウンロードの両方をスタブで置き換える
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	export HOME="$TEST_TMP/home"
	export XDG_CONFIG_HOME="$TEST_TMP/config"
	export XDG_CACHE_HOME="$TEST_TMP/cache"
	export XDG_DATA_HOME="$TEST_TMP/data"
	export XDG_STATE_HOME="$TEST_TMP/state"
	export XDG_RUNTIME_DIR="$TEST_TMP/runtime"
	mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" \
		"$XDG_STATE_HOME" "$XDG_RUNTIME_DIR"
	chmod 700 "$XDG_RUNTIME_DIR"

	PIN_FILE="$TEST_TMP/detect-host.sh"
	printf "CLAUDE_PINNED_VERSION='2.42304.2'\n" > "$PIN_FILE"

	X64_FILE="$TEST_TMP/RELEASES-x64"
	ARM64_FILE="$TEST_TMP/RELEASES-arm64"

	# 上流のRELEASESファイルは先頭にUTF-8のBOM (EF BB BF) を持つ
	printf '\xEF\xBB\xBF%s %s %s' \
		'8C3E85877244773341132BAD6E0DB4035524BA67' \
		'AnthropicClaude-3.6556.1-full.nupkg' \
		'250490503' > "$X64_FILE"
	printf '\xEF\xBB\xBF%s %s %s' \
		'771B2A790896B0865B9D1918D210A549FC5DA1D5' \
		'AnthropicClaude-3.6556.1-full.nupkg' \
		'244773984' > "$ARM64_FILE"

	# shellcheck source=scripts/_common.sh
	source "$SCRIPT_DIR/_common.sh"
	# shellcheck source=scripts/setup/detect-host.sh
	source "$SCRIPT_DIR/setup/detect-host.sh"
	# shellcheck source=scripts/setup/download.sh
	source "$SCRIPT_DIR/setup/download.sh"

	architecture='amd64'
	local_exe_path=''
	claude_version_override=''
	claude_sha256_override=''
	claude_nupkg_sha256=''
	claude_nupkg_sha1=''
	releases_fixture="$TEST_TMP/RELEASES"
	printf '%s\n' \
		'AAAA1111AAAA1111AAAA1111AAAA1111AAAA1111 AnthropicClaude-9.1.0-full.nupkg 100' \
		> "$releases_fixture"
	releases_fail=false
	wget_log="$TEST_TMP/wget.log"

	wget() {
		printf '%s\n' "$*" >> "$wget_log"
		if [[ $1 == '-qO-' ]]; then
			[[ $releases_fail == true ]] && return 4
			cat "$releases_fixture"
			return 0
		fi
		# 直接ダウンロード
		# wget -O <ファイル> <URL>の形で呼ばれる
		printf 'not the pinned nupkg\n' > "$2"
	}
}

#
# @brief テスト用の一時ディレクトリを削除する
# @global TEST_TMP 削除する一時ディレクトリ (参照のみ)
#
teardown() {
	rm -rf "$TEST_TMP"
}

# 入力をすべてテスト用の固定データへ向けてから解析処理を実行する
#
# @brief 入力を固定データへ向け直した状態で検査スクリプトを実行する
# @global PIN_FILE 固定バージョンを宣言したファイル (参照のみ)
# @global X64_FILE x64向けRELEASESの代わりに使用するファイル (参照のみ)
# @global ARM64_FILE arm64向けRELEASESの代わりに使用するファイル (参照のみ)
# @note 内部でrunを使用するため、呼び出し側のoutputとstatusに結果が入る
#
run_check() {
	export CCV_DETECT_HOST_FILE="$PIN_FILE"
	export CCV_RELEASES_X64_FILE="$X64_FILE"
	export CCV_RELEASES_ARM64_FILE="$ARM64_FILE"
	run "$CHECK_SCRIPT"
}

@test "check-claude-version: reports up-to-date for a pin matching the newest BOM-prefixed release" {
	printf "CLAUDE_PINNED_VERSION='3.6556.1'\n" > "$PIN_FILE"

	run_check
	[[ $status -eq 0 ]]
	[[ $output == *'pinned=3.6556.1'* ]]
	[[ $output == *'latest=3.6556.1'* ]]
	[[ $output == *'latest_x64=3.6556.1'* ]]
	[[ $output == *'latest_arm64=3.6556.1'* ]]
	[[ $output == *'arch_match=true'* ]]
	[[ $output == *'status=up-to-date'* ]]
}

@test "check-claude-version: exits 10 and reports the newest release when a newer one is available" {
	run_check
	[[ $status -eq 10 ]]
	[[ $output == *'pinned=2.42304.2'* ]]
	[[ $output == *'latest=3.6556.1'* ]]
	[[ $output == *'arch_match=true'* ]]
	[[ $output == *'status=newer-available'* ]]
}

@test "claude version pin: default build fetches the pinned version with the per-arch SHA-256" {
	local arch arch_path expected_sha
	for arch in amd64 arm64; do
		if [[ $arch == amd64 ]]; then
			arch_path='x64'
			expected_sha="$CLAUDE_PINNED_SHA256_AMD64"
		else
			arch_path='arm64'
			expected_sha="$CLAUDE_PINNED_SHA256_ARM64"
		fi
		architecture="$arch"
		resolve_latest_url > /dev/null 2>&1
		[[ $claude_nupkg_filename == "AnthropicClaude-${CLAUDE_PINNED_VERSION}-full.nupkg" ]] \
			|| { echo "case: $arch filename: $claude_nupkg_filename"; return 1; }
		[[ $claude_nupkg_url == "https://downloads.claude.ai/releases/win32/${arch_path}/AnthropicClaude-${CLAUDE_PINNED_VERSION}-full.nupkg" ]] \
			|| { echo "case: $arch url: $claude_nupkg_url"; return 1; }
		[[ $claude_nupkg_sha256 == "$expected_sha" ]] \
			|| { echo "case: $arch sha256: $claude_nupkg_sha256"; return 1; }
	done
}

@test "claude version pin: RELEASES outage keeps the pinned default but fails latest" {
	releases_fail=true
	run resolve_latest_url
	[[ $status -eq 0 ]]
	[[ $output == *"Expected SHA-256: $CLAUDE_PINNED_SHA256_AMD64"* ]]
	[[ $output != *'will not be checksum-verified'* ]]

	claude_version_override='latest'
	run resolve_latest_url
	[[ $status -eq 1 ]]
	[[ $output == *'Failed to fetch RELEASES'* ]]
}

@test "claude version pin: --exe uses only an explicit --claude-sha256, never the pin" {
	local_exe_path="$TEST_TMP/Claude-Setup.exe"
	resolve_latest_url > /dev/null 2>&1
	[[ -z $claude_nupkg_sha256 ]]

	claude_sha256_override="$(printf 'c%.0s' {1..64})"
	resolve_latest_url > /dev/null 2>&1
	[[ $claude_nupkg_sha256 == "$claude_sha256_override" ]]
}

@test "claude version pin: download aborts when the nupkg does not match the pinned SHA-256" {
	resolve_latest_url > /dev/null 2>&1
	work_dir="$TEST_TMP/build"
	project_root="$TEST_TMP"
	mkdir -p "$work_dir"
	claude_nupkg_sha1=''

	run download_claude_installer
	[[ $status -eq 1 ]]
	[[ $output == *'SHA-256 mismatch for Claude nupkg'* ]]
	[[ $output != *'Detected Claude version'* ]]
}
