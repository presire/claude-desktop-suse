#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031 # Batsはテストごとにサブシェルで動く
#
# @file staging.bats
# @brief ion-dist.asar・node-pty・app.asarのステージング処理のテスト
#
# ion-dist.asarを通常ファイルとして複製し、無い場合は失敗することを確認する
#
# node-ptyについては次を確認する
# ・install_node_pty()はprebuildを含むリリースを--ignore-scripts付きで導入すること
# ・prebuilds/linux-<arch>/pty.nodeを対象アーキテクチャ向けに配置すること
# ・Linux向けのバイナリが1つも無い場合は黙って続けずに失敗すること
# ・finalize_app_asar()はcompile-cacheを除去し、PE形式の.nodeをunpacked側へ残さないこと
# ・Linux向けのnode-ptyを配置した場合は上流のWindows専用node-ptyを取り除くこと
#
# ネットワークは使用せず、npmとasarの呼び出しはPATH上のスタブに置き換える
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ

#
# @brief テスト用の一時ディレクトリと配置処理が使用するパス一式を用意し、対象の関数を読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global claude_extract_dir 展開済みパッケージを模したディレクトリ (本関数で設定する)
# @global electron_resources_dest リソースの配置先を模したディレクトリ (本関数で設定する)
# @global work_dir npmを動かす作業ディレクトリ (本関数で設定する)
# @global app_staging_dir app.asarを組み立てる前のディレクトリ (本関数で設定する)
# @global project_root リポジトリのルート (本関数で設定する)
# @global architecture 対象のアーキテクチャ (本関数で設定する)
# @global node_pty_build_dir ビルド済みのpty.nodeを置くディレクトリ (本関数で設定する)
# @global node_pty_native_rel ネイティブバイナリの相対パス (本関数で設定する)
# @global asar_exec 使用するasarの実行ファイル (本関数で設定する)
# @global source_dir 配置対象のスクリプトを置くディレクトリ (本関数で設定する)
# @global NPM_ARGS_FILE npmのスタブが受け取った引数を書き出す先 (本関数で設定する)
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

	claude_extract_dir="$TEST_TMP/extract"
	electron_resources_dest="$TEST_TMP/dest"
	work_dir="$TEST_TMP/work"
	app_staging_dir="$TEST_TMP/stage"
	project_root="$TEST_TMP"
	node_pty_build_dir=''
	node_pty_native_rel=''
	asar_exec="$TEST_TMP/bin/asar"
	source_dir="$TEST_TMP/src"
	NPM_ARGS_FILE="$TEST_TMP/npm-args"
	case "$(uname -m)" in
		aarch64 | arm64) architecture='arm64' ;;
		*) architecture='amd64' ;;
	esac

	mkdir -p "$claude_extract_dir/lib/net45/resources" \
		"$electron_resources_dest" "$work_dir" \
		"$app_staging_dir/app.asar.contents/node_modules" \
		"$TEST_TMP/bin" "$source_dir/scripts"
	printf 'exports.stub = true\n' > "$source_dir/scripts/claude-native-stub.js"
	printf '// stub daemon\n' > "$source_dir/scripts/cowork-vm-service.js"

	# shellcheck source=scripts/_common.sh
	source "$SCRIPT_DIR/../scripts/_common.sh"
	# shellcheck source=scripts/patches/cowork.sh
	source "$SCRIPT_DIR/../scripts/patches/cowork.sh"
	# shellcheck source=scripts/staging/electron.sh
	source "$SCRIPT_DIR/../scripts/staging/electron.sh"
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

@test "copy_ion_dist: stages ion-dist.asar as a regular file and fails without it" {
	run copy_ion_dist
	[[ $status -ne 0 ]]

	printf 'asar-bytes' > "$claude_extract_dir/lib/net45/resources/ion-dist.asar"
	run copy_ion_dist
	[[ $status -eq 0 ]]
	[[ $output == *'Copied ion-dist.asar'* ]]
	[[ -f "$electron_resources_dest/ion-dist.asar" && ! -L "$electron_resources_dest/ion-dist.asar" ]]
	cmp -s "$claude_extract_dir/lib/net45/resources/ion-dist.asar" \
		"$electron_resources_dest/ion-dist.asar"
}

#
# @brief 実行中の機械のアーキテクチャを、node-ptyのディレクトリ名に合わせて出力する
# @stdout x64、arm64、または空行
#
host_arch() {
	case "$(uname -m)" in
		x86_64 | amd64) printf 'x64\n' ;;
		aarch64 | arm64) printf 'arm64\n' ;;
		*) printf '\n' ;;
	esac
}

#
# @brief npmの呼び出しを記録し、node-ptyが同梱するパッケージ構成を作成するスタブを置く
# @param $1 ネイティブバイナリを含めるアーキテクチャ (x64、arm64、all、none、既定はall)
# @global TEST_TMP スタブを置く一時ディレクトリ (参照のみ)
# @global NPM_ARGS_FILE 受け取った引数を書き出すファイル (本関数で設定する)
#
# 実物のnode-ptyはアーキテクチャごとにprebuilds/を持つ
# STUB_NATIVEがnoneの場合は、ネイティブバイナリを一切作成しない
write_npm_stub() {
	local native="${1:-all}"
	cat > "$TEST_TMP/bin/npm" << 'NPM_STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$NPM_ARGS_FILE"
pkg='node_modules/node-pty'
mkdir -p "$pkg/lib" "$pkg/prebuilds/linux-x64" "$pkg/prebuilds/linux-arm64"
printf 'exports.pty = true\n' > "$pkg/lib/index.js"
printf '{"name":"node-pty","version":"1.2.0-beta.18"}\n' > "$pkg/package.json"
for arch in x64 arm64; do
	if [[ $STUB_NATIVE == 'all' || $STUB_NATIVE == "$arch" ]]; then
		: > "$pkg/prebuilds/linux-$arch/pty.node"
	fi
done
exit 0
NPM_STUB
	chmod +x "$TEST_TMP/bin/npm"
	STUB_NATIVE="$native"
	export STUB_NATIVE NPM_ARGS_FILE
	PATH="$TEST_TMP/bin:$PATH"
	export PATH
}

#
# @brief pack <src> <dest> --unpack <glob>の形を模したasarのスタブを置く
# @global TEST_TMP スタブを置く一時ディレクトリ (参照のみ)
#
# src配下の*.nodeと、globに**/<相対パス>で並んだファイルを
# dest.unpackedへ複製する
# 実物のCLIが展開済みの項目として記録する状態に合わせるため
#
write_asar_stub() {
	cat > "$TEST_TMP/bin/asar" << 'ASAR_STUB'
#!/usr/bin/env bash
if [[ $1 == 'list' ]]; then
	exit 0
fi
[[ $1 == 'pack' ]] || {
	echo "stub asar: unsupported command $1" >&2
	exit 2
}
src="$2"
dest="$3"
printf '%s\n' "$5" > "$dest.glob"
: > "$dest"
[[ -d $src ]] || exit 0
while IFS= read -r -d '' f; do
	rel="${f#"$src"/}"
	mkdir -p "$dest.unpacked/$(dirname "$rel")"
	cp "$f" "$dest.unpacked/$rel"
done < <(find "$src" -name '*.node' -type f -print0)
glob="${5#\{}"
glob="${glob%\}}"
IFS=',' read -r -a entries <<< "$glob"
for entry in "${entries[@]}"; do
	rel="${entry#'**/'}"
	[[ $rel == '*.node' || ! -f $src/$rel ]] && continue
	mkdir -p "$dest.unpacked/$(dirname "$rel")"
	cp "$src/$rel" "$dest.unpacked/$rel"
done
exit 0
ASAR_STUB
	chmod +x "$TEST_TMP/bin/asar"
}

#
# @brief 上流がunpacked側に置いた.node以外のファイルを、asarの展開結果と
#        unpacked側の複製の両方に用意する
# @param $1 app.asar.contentsからの相対パス
#
make_upstream_unpacked() {
	mkdir -p "$app_staging_dir/app.asar.contents/$(dirname "$1")" \
		"$app_staging_dir/app.asar.unpacked/$(dirname "$1")"
	printf 'MZ\220\000' > "$app_staging_dir/app.asar.contents/$1"
	printf 'stale' > "$app_staging_dir/app.asar.unpacked/$1"
}

@test "install_node_pty installs the pinned prebuild release with --ignore-scripts" {
	write_npm_stub

	run install_node_pty
	[[ "$status" -eq 0 ]]

	grep -qx -- '--ignore-scripts' "$NPM_ARGS_FILE"
	grep -qx -- '--no-audit' "$NPM_ARGS_FILE"
	grep -qx -- 'node-pty@1.2.0-beta.18' "$NPM_ARGS_FILE"
	[[ "$output" == *'node-pty@1.2.0-beta.18 installed successfully'* ]]
}

@test "install_node_pty stages only the requested arch prebuild from npm" {
	local host target_arch target_dir contents
	host="$(host_arch)"
	[[ -n $host ]] || skip "unsupported host architecture $(uname -m)"
	if [[ $host == 'x64' ]]; then
		target_arch='arm64'; target_dir='arm64'
	else
		target_arch='amd64'; target_dir='x64'
	fi
	contents="$app_staging_dir/app.asar.contents/node_modules/node-pty"

	write_npm_stub
	run install_node_pty
	[[ "$status" -eq 0 ]]
	[[ -f "$contents/prebuilds/linux-$host/pty.node" ]]
	[[ ! -d "$contents/prebuilds/linux-$target_dir" ]]
	[[ -f "$contents/lib/index.js" ]]
	[[ "$output" == *"node-pty prebuilds/linux-$host staged"* ]]

	architecture="$target_arch" run install_node_pty
	[[ "$status" -eq 0 ]]
	[[ -f "$contents/prebuilds/linux-$target_dir/pty.node" ]]
	[[ ! -d "$contents/prebuilds/linux-$host" ]]
	[[ "$output" == *"node-pty prebuilds/linux-$target_dir staged"* ]]
}

@test "install_node_pty fails loudly without a native binary for the target arch" {
	local arch other native
	arch="$(host_arch)"
	[[ -n $arch ]] || skip "unsupported host architecture $(uname -m)"
	other='arm64'
	[[ $arch == 'arm64' ]] && other='x64'

	# 別のアーキテクチャのバイナリがあっても流用しない
	for native in none "$other"; do
		write_npm_stub "$native"
		run install_node_pty
		[[ $status -ne 0 ]] || { echo "case: $native accepted"; return 1; }
		[[ $output == *"Error: node-pty has no native binary for linux-$arch"* ]]
	done
}

@test "finalize_app_asar drops Windows PE .node files from both trees and keeps ELF" {
	write_asar_stub
	local contents="$app_staging_dir/app.asar.contents"
	local unpacked="$app_staging_dir/app.asar.unpacked"
	mkdir -p "$contents/node_modules/node-pty/prebuilds/linux-x64" \
		"$contents/resources/office365-mcp" \
		"$unpacked/node_modules/node-pty/prebuilds/win32-x64" \
		"$unpacked/resources/office365-mcp"
	printf '\177ELF\002\001\001' \
		> "$contents/node_modules/node-pty/prebuilds/linux-x64/pty.node"
	printf 'MZ\220\000' > "$contents/resources/office365-mcp/msal-node-runtime.node"
	printf 'MZ\220\000' > "$contents/resources/office365-mcp/msalruntime.dll"
	printf 'MZ\220\000' > "$unpacked/node_modules/node-pty/prebuilds/win32-x64/conpty.node"
	printf 'MZ\220\000' \
		> "$unpacked/node_modules/node-pty/prebuilds/win32-x64/conpty_console_list.node"

	cd "$app_staging_dir" || return 1
	run finalize_app_asar
	[[ $status -eq 0 ]]
	[[ $output == *'Windows-only native modules removed: 3'* ]]
	[[ $output == *'no Windows PE native modules'* ]]

	[[ -f $unpacked/node_modules/node-pty/prebuilds/linux-x64/pty.node ]]
	[[ ! -e $unpacked/node_modules/node-pty/prebuilds/win32-x64 ]]
	[[ ! -e $unpacked/resources/office365-mcp/msal-node-runtime.node ]]
	[[ ! -e $contents/resources/office365-mcp/msal-node-runtime.node ]]
	# 対象は.nodeファイルのみである
	# それ以外の中身は元のまま残る
	[[ -f $contents/resources/office365-mcp/msalruntime.dll ]]

	run finalize_app_asar
	[[ $status -eq 0 ]]
	[[ $output == *'Windows-only native modules removed: 0'* ]]
}

@test "finalize_app_asar fails when a PE .node reaches app.asar.unpacked after pack" {
	cat > "$TEST_TMP/bin/asar" << 'ASAR_STUB'
#!/usr/bin/env bash
if [[ $1 == 'list' ]]; then
	exit 0
fi
: > "$3"
mkdir -p "$3.unpacked/node_modules/node-pty/prebuilds/win32-x64"
printf 'MZ' > "$3.unpacked/node_modules/node-pty/prebuilds/win32-x64/conpty.node"
ASAR_STUB
	chmod +x "$TEST_TMP/bin/asar"

	cd "$app_staging_dir" || return 1
	run finalize_app_asar
	[[ $status -ne 0 ]]
	[[ $output == *'Windows PE native module unpacked: node_modules/node-pty/prebuilds/win32-x64/conpty.node'* ]]
}

@test "finalize_app_asar keeps upstream non-.node files unpacked and fails when pack inlines one" {
	write_asar_stub
	make_upstream_unpacked 'resources/github-mcp/github-mcp-server.exe'
	make_upstream_unpacked 'resources/office365-mcp/msalruntime.dll'

	cd "$app_staging_dir" || return 1
	run finalize_app_asar
	[[ $status -eq 0 ]] || { printf '%s\n' "$output"; false; }
	[[ $output == *'Upstream unpacked files kept unpacked: 2'* ]]
	[[ $(<app.asar.glob) == '{**/*.node,**/resources/github-mcp/github-mcp-server.exe,**/resources/office365-mcp/msalruntime.dll,**/node_modules/@ant/claude-native/index.js,**/cowork-vm-service.js}' ]]
	# 古い複製ではなく、asar packが再作成したファイルが残る
	cmp -s app.asar.unpacked/resources/github-mcp/github-mcp-server.exe \
		app.asar.contents/resources/github-mcp/github-mcp-server.exe

	local app_staging_dir="$TEST_TMP/stage-inline"
	mkdir -p "$app_staging_dir"
	cat > "$TEST_TMP/bin/asar" << 'ASAR_STUB'
#!/usr/bin/env bash
if [[ $1 == 'list' ]]; then
	exit 0
fi
: > "$3"
mkdir -p "$3.unpacked"
ASAR_STUB
	chmod +x "$TEST_TMP/bin/asar"
	make_upstream_unpacked 'resources/github-mcp/github-mcp-server.exe'

	cd "$app_staging_dir" || return 1
	run finalize_app_asar
	[[ $status -ne 0 ]]
	[[ $output == *'was packed into app.asar: resources/github-mcp/github-mcp-server.exe'* ]]
}

@test "finalize_app_asar removes compile-cache before packing" {
	write_asar_stub
	local contents="$app_staging_dir/app.asar.contents"
	mkdir -p "$contents/compile-cache/nested"
	printf 'cache' > "$contents/compile-cache/index.js.x64.jsc"
	printf 'cache' > "$contents/compile-cache/nested/a.x64.jsc"

	cd "$app_staging_dir" || return 1
	run finalize_app_asar
	[[ $status -eq 0 ]]
	[[ $output == *'Removed V8 compile-cache (2 files): app.asar.contents/compile-cache'* ]]
	[[ $output == *'Repack check passed: no compile-cache in app.asar'* ]]
	[[ ! -e $contents/compile-cache ]]
}

#
# @brief 19.39161.7系のnupkgがunpacked側に置くWindows専用のnode-ptyを用意する
# @global app_staging_dir 配置先 (参照のみ)
#
make_upstream_windows_pty() {
	local base='node_modules/node-pty/prebuilds/win32-x64'
	make_upstream_unpacked "$base/conpty/OpenConsole.exe"
	make_upstream_unpacked "$base/conpty/conpty.dll"
	make_upstream_unpacked "$base/conpty.node"
}

@test "install_node_pty drops the upstream unpacked Windows node-pty so finalize passes" {
	local arch
	arch="$(host_arch)"
	[[ -n $arch ]] || skip "unsupported host architecture $(uname -m)"
	write_npm_stub
	write_asar_stub
	make_upstream_windows_pty
	local unpacked="$app_staging_dir/app.asar.unpacked/node_modules/node-pty"

	[[ -f $unpacked/prebuilds/win32-x64/conpty/OpenConsole.exe ]]
	install_node_pty
	[[ ! -e $unpacked ]]

	run finalize_app_asar
	[[ $status -eq 0 ]] || { printf '%s\n' "$output"; false; }
	[[ $output == *'Repack invariance check passed'* ]]
	[[ $output == *'Upstream unpacked files kept unpacked: 0'* ]]
	[[ -f $unpacked/prebuilds/linux-$arch/pty.node ]]
	[[ ! -e $unpacked/prebuilds/win32-x64 ]]
}
