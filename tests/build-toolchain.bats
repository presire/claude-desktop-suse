#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031,SC2034 # Batsはテストごとにサブシェルで動く、architecture/project_rootは読み込むdependencies.shが参照する
#
# @file build-toolchain.bats
# @brief ビルド用ツールチェーン (Electron取得スクリプト、Node.jsの下限、@electron/asarの固定) のテスト
#
# fetch-electron-binary.jsはElectronの展開に、Electron側が保守する
# 強化済みの展開処理 (@electron-internal/extract-zip、ESM専用) を使用する
# 保守が止まったextract-zipは使用しない
# extract-zipには未修正のシンボリックリンク経由の脆弱性が2件ある
# (GHSA-jmr9-qjv8-65gvとGHSA-7pqw-9j4j-h8q3)
#
# ビルドのNode.jsの下限はこちらで決めるものではない
# @electron/asar 4.xはengines.node >=22.12.0を宣言し、それ未満では起動を拒否する
# ところがnpmはEBADENGINEを警告として出すのみで、ラッパーの導入を続けてしまう
# 古いNode.jsのホストでは、存在するのに動かないasarが作成され、後になってパッチの失敗として現れた
# ツールチェーンの誤りとしては見えなかった (#839)
#
# setup_nodejsが、ダウンロードを決める前に下限判定を必ず呼ぶこと、
# @electron/asarが固定バージョンと一致しなければビルドを止めることを固定する
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ
SCRIPT="$SCRIPT_DIR/../scripts/setup/fetch-electron-binary.js" # 検証対象の取得スクリプト
DEPS_SH="$SCRIPT_DIR/../scripts/setup/dependencies.sh"         # 依存関係の導入スクリプト

#
# @brief テスト用の一時ディレクトリを用意し、依存関係スクリプトとスタブ用のPATHを準備する
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global stub_bin スタブのコマンドを置くディレクトリ (PATHの先頭に入れる)
# @global work_dir ビルドの作業ディレクトリを模した場所 (本関数で設定する)
# @global out 関数の出力を受け取るファイル (本関数で設定する)
# @global architecture 対象のCPUアーキテクチャ (本関数で設定する)
# @global project_root リポジトリのルートに見立てた一時ディレクトリ (本関数で設定する)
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

	# shellcheck source=scripts/_common.sh
	source "$SCRIPT_DIR/../scripts/_common.sh"
	# shellcheck source=scripts/setup/dependencies.sh
	source "$DEPS_SH"

	stub_bin="$BATS_TEST_TMPDIR/bin"
	work_dir="$BATS_TEST_TMPDIR/work"
	out="$BATS_TEST_TMPDIR/output"
	mkdir -p "$stub_bin" "$work_dir"
	PATH="$stub_bin:$PATH"
	export PATH
	architecture='x86_64'
	project_root="$BATS_TEST_TMPDIR"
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

#
# @brief @electron/getの代替スタブを置く
# @global TEST_TMP スタブを作成する一時ディレクトリ (参照のみ)
#
# downloadArtifactは環境変数STUB_ELECTRON_ZIPの値を返すのみなので、
# 取得スクリプトはネットワークを使用せずに動く
write_electron_get_stub() {
	local stub_dir="$TEST_TMP/work/node_modules/@electron/get"
	mkdir -p "$stub_dir"
	printf '{"name":"@electron/get","version":"5.1.0","main":"index.js"}\n' \
		> "$stub_dir/package.json"
	printf '%s\n' \
		"'use strict';" \
		"module.exports = { downloadArtifact: async () => process.env.STUB_ELECTRON_ZIP };" \
		> "$stub_dir/index.js"
}

#
# @brief ESM専用の@electron/getと展開用パッケージのスタブを置く
# @global TEST_TMP スタブを作成する一時ディレクトリ (参照のみ)
#
# 形は@electron/get 5.xに合わせる
# ローダーが完全にオフラインで動くことを確かめるためのもの
write_esm_stubs() {
	local get_dir="$TEST_TMP/work/node_modules/@electron/get"
	local ext_dir="$TEST_TMP/work/node_modules/@electron-internal/extract-zip"
	mkdir -p "$get_dir" "$ext_dir"
	printf '%s\n' \
		'{"name":"@electron/get","version":"5.1.0","type":"module",' \
		' "main":"index.js","exports":{".":"./index.js"}}' \
		> "$get_dir/package.json"
	printf '%s\n' \
		'export async function downloadArtifact() {' \
		'	return process.env.STUB_ELECTRON_ZIP;' \
		'}' \
		> "$get_dir/index.js"
	printf '%s\n' \
		'{"name":"@electron-internal/extract-zip","version":"1.0.5",' \
		' "type":"module","main":"index.js","exports":{".":"./index.js"}}' \
		> "$ext_dir/package.json"
	printf '%s\n' \
		"import { writeFileSync } from 'node:fs';" \
		"import { join } from 'node:path';" \
		'export async function extract(zip, { dir }) {' \
		"	writeFileSync(join(dir, 'electron'), zip);" \
		'}' \
		> "$ext_dir/index.js"
}

#
# @brief ESMをrequire()できるNodeで、その機能を切るためのフラグを出力する
# @stdout 該当するフラグ (このNodeが知らない場合は何も出力しない)
#
# Node 22.12以降はESMをrequire()できるため、
# ビルドに使用するNode 20が出すERR_REQUIRE_ESMを隠してしまう
# どの環境でも同じように失敗させるためにフラグを出す
node_esm_require_off() {
	if node --no-experimental-require-module -e '' 2> /dev/null; then
		printf '%s\n' '--no-experimental-require-module'
	fi
}

#
# @brief electronパッケージと@electron/getのスタブのみを持つ最小の作業ディレクトリを作成する
# @global TEST_TMP 作業ディレクトリを作成する一時ディレクトリ (参照のみ)
#
# 展開用のパッケージは入れない
# 必要とするテストが自分で追加する
make_work_dir() {
	mkdir -p "$TEST_TMP/work/node_modules/electron"
	printf '{"name":"claude-desktop-build","version":"0.0.1","private":true}\n' \
		> "$TEST_TMP/work/package.json"
	printf '{"name":"electron","version":"41.10.7"}\n' \
		> "$TEST_TMP/work/node_modules/electron/package.json"
	write_electron_get_stub
}

@test "dependencies.sh: requests the exactly pinned hardened extractor" {
	grep -qE '^[[:space:]]*if ! npm install --no-save' "$DEPS_SH"
	grep -qF "'@electron-internal/extract-zip@1.0.5'" "$DEPS_SH"
	run grep -qF '@electron/asar extract-zip' "$DEPS_SH"
	[[ $status -ne 0 ]]
}

@test "fetch-electron-binary: fails fast when the extractor or @electron/get is missing" {
	local case_name expected
	for case_name in extractor electron-get; do
		rm -rf "$TEST_TMP/work"
		make_work_dir
		if [[ $case_name == electron-get ]]; then
			expected='@electron/get'
			mv "$TEST_TMP/work/node_modules/@electron/get" "$TEST_TMP/electron-get.off"
		else
			expected='@electron-internal/extract-zip'
		fi
		run bash -c 'cd "$1" && exec node "$2"' _ "$TEST_TMP/work" "$SCRIPT"
		[[ $status -ne 0 ]] || { echo "case: $case_name accepted"; return 1; }
		[[ $output == *"Could not resolve $expected"* ]] \
			|| { echo "case: $case_name: $output"; return 1; }
	done
}

@test "fetch-electron-binary: loads an ESM-only @electron/get" {
	make_work_dir
	write_esm_stubs
	local -a node_args=()
	mapfile -t node_args < <(node_esm_require_off)

	run bash -c 'cd "$1" && shift && STUB_ELECTRON_ZIP=stub.zip exec node "$@"' \
		_ "$TEST_TMP/work" "${node_args[@]}" "$SCRIPT"

	if [[ $status -ne 0 ]]; then
		echo "$output"
		return 1
	fi
	[[ $output != *'ERR_REQUIRE_ESM'* ]]
	local electron_bin="$TEST_TMP/work/node_modules/electron/dist/electron"
	[[ -x $electron_bin ]]
	[[ $(< "$electron_bin") == 'stub.zip' ]]
}

@test "fetch-electron-binary: resolveTargetArch honors ELECTRON_TARGET_ARCH and rejects unsupported values" {
	run node -e '
		const { resolveTargetArch } = require(process.argv[1]);
		console.log([
			resolveTargetArch({ ELECTRON_TARGET_ARCH: "arm64" }, "x64"),
			resolveTargetArch({ ELECTRON_TARGET_ARCH: "" }, "x64"),
			resolveTargetArch({}, "arm"),
		].join(" "));
	' "$SCRIPT"
	[[ $status -eq 0 ]]
	[[ $output == 'arm64 x64 armv7l' ]]

	run node -e '
		require(process.argv[1]).resolveTargetArch({ ELECTRON_TARGET_ARCH: "riscv64" }, "x64");
	' "$SCRIPT"
	[[ $status -ne 0 ]]
	[[ $output == *'Unsupported architecture: riscv64'* ]]
}

#
# @brief 名前と本体を指定してスタブのコマンドを作成する
# @param $1 コマンド名
# @param $2 スクリプトの本体
# @global stub_bin スタブを置くディレクトリ (参照のみ)
#
_stub_command() {
	local name="$1" body="$2"
	printf '%s\n' '#!/usr/bin/env bash' "$body" > "$stub_bin/$name"
	chmod +x "$stub_bin/$name"
}

# Node.jsの下限判定 (node_version_at_least)

@test "node floor: node_version_at_least enforces the floor and rejects malformed versions" {
	local version
	for version in '20.19.2' '22.11.9' '22.0.0' '22' 'v22.12.0' '' '22.x'; do
		run node_version_at_least "$version" "$NODE_MIN_VERSION"
		[[ $status -ne 0 ]] || { echo "case: '$version' accepted"; return 1; }
	done
	for version in '22.12.0' '22.12.1' '22.13.0' '23.0.0' '24.1.0'; do
		run node_version_at_least "$version" "$NODE_MIN_VERSION"
		[[ $status -eq 0 ]] \
			|| { echo "case: '$version' rejected: $output"; return 1; }
	done
}

# setup_nodejsへの組み込み

@test "setup_nodejs: a Node at the floor does not download" {
	_stub_command node 'echo "v22.12.0"'
	_stub_command wget 'exit 1'

	rc=0
	(setup_nodejs) >"$out" 2>&1 || rc=$?
	output=$(<"$out")

	[[ $rc -eq 0 ]]
	[[ $output == *'adequate (v22.12.0)'* ]]
	[[ $output != *'Installing Node.js'* ]]
}

@test "setup_nodejs: Node 22.11 is refused with the floor in the message" {
	_stub_command node 'echo "v22.11.9"'
	_stub_command wget 'exit 1'

	rc=0
	(setup_nodejs) >"$out" 2>&1 || rc=$?
	output=$(<"$out")

	[[ $rc -ne 0 ]]
	[[ $output == *'Need v22.12.0+'* ]]
	[[ $output == *'Installing Node.js v22.23.2 locally'* ]]
}

@test "setup_nodejs: a missing checksum stops before the tarball is extracted" {
	# SHASUMS256.txtの取得失敗と、対象の行がない場合
	local body
	_stub_command node 'echo "v22.11.9"'
	_stub_command tar "touch '$BATS_TEST_TMPDIR/extracted'"
	for body in 'exit 4' 'echo "0000  other.tar.xz"'; do
		_stub_command wget "[[ \$1 == -O ]] && { echo tarball > \"\$2\"; exit 0; }; $body"

		rc=0
		(setup_nodejs) >"$out" 2>&1 || rc=$?
		output=$(<"$out")

		[[ $rc -ne 0 && $output == *'Could not get the Node.js tarball SHA-256'* ]] \
			|| { echo "case: $body: $output"; return 1; }
		[[ ! -e $BATS_TEST_TMPDIR/extracted ]]
	done
}

# @electron/asarの固定バージョン (claude-desktop-debianの#960)

#
# @brief Electron 45が入っていて、asarが指定したバージョンを報告する作業ディレクトリを用意する
# @param $1 asarが報告するバージョン
# @global work_dir 用意する作業ディレクトリ (参照のみ)
#
# この準備により、setup_electron_asarに残る判断はasarのみになる
_stage_asar_work_dir() {
	local asar_version="$1"
	local dist="$work_dir/node_modules/electron/dist"
	mkdir -p "$dist" "$work_dir/node_modules/.bin" \
		"$work_dir/node_modules/@electron/asar"
	printf '#!/bin/sh\n' > "$dist/electron"
	chmod +x "$dist/electron"
	echo '45.2.1' > "$dist/version"
	_write_asar "$asar_version"
	mkdir -p "$work_dir/node_modules/acorn"
	printf '{"version":"8.19.0"}\n' > "$work_dir/node_modules/acorn/package.json"
}

#
# @brief 作業ディレクトリのasarを指定したバージョンに書き換える
# @param $1 書き込むバージョン
# @global work_dir 対象の作業ディレクトリ (参照のみ)
#
_write_asar() {
	printf '#!/bin/sh\necho v%s\n' "$1" > "$work_dir/node_modules/.bin/asar"
	chmod +x "$work_dir/node_modules/.bin/asar"
	printf '{"version":"%s"}\n' "$1" \
		> "$work_dir/node_modules/@electron/asar/package.json"
}

@test "setup_electron_asar: an asar that reports another version fails the build" {
	_stage_asar_work_dir '4.0.0'
	_stub_command npm 'exit 0'

	rc=0
	(setup_electron_asar) >"$out" 2>&1 || rc=$?
	output=$(<"$out")

	[[ $rc -ne 0 ]]
	[[ $output == *"reports v4.0.0; @electron/asar@$ASAR_PINNED_VERSION is required"* ]]
}

# Electronの対象アーキテクチャ (x64のホストで--arch arm64を指定した場合)

#
# @brief 取得スクリプトの代わりをsource_dir配下に置く
# @global source_dir 偽の取得スクリプトを置くディレクトリ (本関数で設定する)
# @note 環境変数ELECTRON_TARGET_ARCHを記録し、dist/にElectronの代わりを置く
#
_stage_fake_fetch() {
	source_dir="$BATS_TEST_TMPDIR/src"
	mkdir -p "$source_dir/scripts/setup"
	cat > "$source_dir/scripts/setup/fetch-electron-binary.js" <<JS
const fs = require('node:fs');
fs.writeFileSync('$BATS_TEST_TMPDIR/target.arch', process.env.ELECTRON_TARGET_ARCH ?? '<unset>');
fs.writeFileSync('node_modules/electron/dist/electron', '', { mode: 0o755 });
JS
}

@test "setup_electron_asar: --arch arm64 fetches the arm64 Electron" {
	_stage_asar_work_dir "$ASAR_PINNED_VERSION"
	mv "$work_dir/node_modules/electron/dist/electron" "$BATS_TEST_TMPDIR/electron"
	_stage_fake_fetch
	_stub_command npm 'exit 0'
	architecture='arm64'

	rc=0
	(setup_electron_asar) >"$out" 2>&1 || rc=$?
	output=$(<"$out")

	[[ $rc -eq 0 ]]
	[[ $(<"$BATS_TEST_TMPDIR/target.arch") == 'arm64' ]]
}
