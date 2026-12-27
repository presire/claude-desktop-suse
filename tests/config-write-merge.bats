#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # JavaScriptは文字列リテラルとして渡す、Batsはテストごとにサブシェルで実行する
#
# @file config-write-merge.bats
# @brief patch_config_write_mergeが上流の設定書き込み保護を確認する様子を検証する
#
# 上流は劣化ロード時の書き込みを拒否し、通常の保存ではディスク上のmcpServersを
# 読み直してマージする。SUSE版は書き換えず、この保護が消えた場合にビルドを失敗させる。
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"          # このテストファイルがあるディレクトリ
COMMON_SH="$SCRIPT_DIR/../scripts/patches/_common.sh"                  # パッチ共通の補助関数
CONFIG_SH="$SCRIPT_DIR/../scripts/patches/config.sh"                   # 検証対象のconfig向けパッチ

#
# @brief テスト用の一時ディレクトリを用意し、パッチを読み込む
# @global main_js 確認対象のメインプロセス側バンドル (本関数で設定する)
# @global project_root リポジトリのルート (本関数で設定する)
#
setup() {
	export HOME="$BATS_TEST_TMPDIR/home" XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run"
	export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache"
	export XDG_DATA_HOME="$HOME/.local/share" XDG_STATE_HOME="$HOME/.local/state"
	main_js="$BATS_TEST_TMPDIR/index.js"
	project_root="$SCRIPT_DIR/.."
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/_common.sh
	source "$COMMON_SH"
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/config.sh
	source "$CONFIG_SH"
}

# 現行の上流の書き込み関数を縮めた固定データ
UPSTREAM_WRITER='function kl(e){if(TVe)return U.warn("Refusing config write: the load was degraded"),Promise.resolve("parked");return He.runExclusive((async()=>{let r=await lHe(n),s=uHe(r,o,a);await Eo(n,{...e,mcpServers:Object.fromEntries(s)});U.info("Config file written")}))}'

@test "config write: the upstream protection passes as a declared no-op" {
	printf '%s' "$UPSTREAM_WRITER" > "$main_js"
	cp "$main_js" "$BATS_TEST_TMPDIR/before.js"
	patch_noop_declared=''
	patch_config_write_merge > "$BATS_TEST_TMPDIR/out"
	grep -qF 'Upstream refuses degraded-load writes' "$BATS_TEST_TMPDIR/out"
	[[ $patch_noop_declared == '1' ]]
	cmp "$main_js" "$BATS_TEST_TMPDIR/before.js"
}

@test "config write: a missing part of the upstream protection fails the build" {
	# 2つ組 : 消す断片、置き換える文字列
	local -a cases=(
		'Refusing config write: the load was degraded' 'Refusing config write'
		'Promise.resolve("parked")' 'Promise.resolve("written")'
		'mcpServers:Object.fromEntries(' 'mcpServers:Object.assign('
	)
	local i
	for (( i = 0; i < ${#cases[@]}; i += 2 )); do
		printf '%s' "${UPSTREAM_WRITER/"${cases[i]}"/"${cases[i + 1]}"}" > "$main_js"
		cp "$main_js" "$BATS_TEST_TMPDIR/before.js"
		run patch_config_write_merge
		if [[ $status -eq 0 || $output != *'upstream config write protection is gone'* ]] ||
			! cmp "$main_js" "$BATS_TEST_TMPDIR/before.js"; then
			echo "case: ${cases[i]}: $output"
			return 1
		fi
	done
}
