#!/usr/bin/env bats
# shellcheck disable=SC2329  # BATSの@testブロックはモック関数を間接的に呼び出すため
# shellcheck disable=SC2030,SC2031  # @testごとにサブシェルで動くため、環境変数の変更は意図したもの
#
# @file doctor.bats
# @brief scripts/doctor.shの診断のうち、誤ると影響が大きいものを確認する
#
# 対象は、利用者のデータ消失につながる案内、秘密情報の出力、
# サンドボックスと認証情報の保存状態の表示、終了コードの契約
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"

#
# @brief テストごとに分離した環境を用意し、doctor.shを読み込む
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP

	export HOME="$TEST_TMP/home"
	export XDG_CACHE_HOME="$TEST_TMP/cache"
	export XDG_CONFIG_HOME="$TEST_TMP/config"
	export XDG_DATA_HOME="$TEST_TMP/data"
	export XDG_DATA_DIRS="$TEST_TMP/data-dirs"
	export XDG_STATE_HOME="$TEST_TMP/state"
	export XDG_RUNTIME_DIR="$TEST_TMP/runtime"
	mkdir -p "$HOME" "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME" \
		"$XDG_DATA_HOME" "$XDG_DATA_DIRS" "$XDG_STATE_HOME" \
		"$XDG_RUNTIME_DIR"

	# ホスト側の状態がテストに漏れないようセッションと表示の環境変数を消す
	unset DBUS_SESSION_BUS_ADDRESS
	unset DISPLAY
	unset WAYLAND_DISPLAY
	unset NIRI_SOCKET
	unset XDG_CURRENT_DESKTOP
	unset XDG_SESSION_ID
	unset XDG_SESSION_TYPE
	unset XRDP_SESSION
	unset GTK_IM_MODULE
	# doctor.shとその診断が呼ぶlauncher-common.shが読む利用者向けの設定
	unset CLAUDE_DISABLE_GPU
	unset CLAUDE_FORCE_SANDBOX
	unset CLAUDE_GTK_IM_MODULE
	unset CLAUDE_KEEP_AWAKE
	unset CLAUDE_MENU_BAR
	unset CLAUDE_PASSWORD_STORE
	unset CLAUDE_TITLEBAR_STYLE
	unset CLAUDE_TRAY_USE_DARK_ICON
	unset CLAUDE_USE_WAYLAND
	unset COWORK_VM_BACKEND
	unset COWORK_VM_VIRTIOFSD_BIN
	unset _DOCTOR_DEV_ROOT
	unset _DOCTOR_ETC_ROOT

	# shellcheck source=scripts/doctor.sh
	source "$SCRIPT_DIR/../scripts/doctor.sh"

	_doctor_colors
	_doctor_failures=0
}

#
# @brief テスト用の一時ディレクトリを片付ける
#
teardown() {
	if [[ -n "$TEST_TMP" && -d "$TEST_TMP" ]]; then
		rm -rf "$TEST_TMP"
	fi
}

#
# @brief ランチャーの判定関数を使用するテスト向けにlauncher-common.shを読み込む
#
# launcher-common.shは自身のディレクトリからdoctor.shを読み込むため、
# 一時ディレクトリへ両方を複製してから読み込む
#
_source_launcher_common() {
	cp "$SCRIPT_DIR/../scripts/launcher-common.sh" "$TEST_TMP/"
	cp "$SCRIPT_DIR/../scripts/doctor.sh" "$TEST_TMP/"
	sed -i 's/@@WM_CLASS@@/Claude/' "$TEST_TMP/launcher-common.sh"
	# shellcheck source=scripts/launcher-common.sh
	source "$TEST_TMP/launcher-common.sh"
	_doctor_colors
	# ホストのキーリングの検査を防ぐ
	# shellcheck disable=SC2317 # テスト用のスタブは読み込んだヘルパーから間接的に呼び出されるため
	_detect_password_store() { echo 'basic'; }
}

# =============================================================================
# _doctor_check_chrome_sandbox: AppImageの扱い
# =============================================================================

@test "_doctor_check_chrome_sandbox: appimage is informational, never FAIL" {
	run _doctor_check_chrome_sandbox "$TEST_TMP/missing/electron" 'appimage'
	[[ $status -eq 0 ]]
	[[ $output == *'Chrome sandbox: not used'* ]]
	[[ $output != *'sudo'* ]]
	[[ $output != *'[FAIL]'* ]]
}

# =============================================================================
# _doctor_check_singleton_lock: rmの案内
# =============================================================================

@test "_doctor_check_singleton_lock: suggests rm for a broken lock, never for a live holder" {
	_source_launcher_common
	local config_dir="$XDG_CONFIG_HOME/Claude"
	local lock="$config_dir/SingletonLock"
	mkdir -p "$config_dir"

	# 生きている持ち主は、Claude Desktopと特定できなくてもrmを案内しない
	ln -s "myhost-$$" "$lock"
	run _doctor_check_singleton_lock "$config_dir"
	[[ $output == *'not recognized as Claude Desktop'* \
		&& $output != *'stale lock found'* \
		&& $output != *'Fix: rm'* && $output != *'[FAIL]'* ]] \
		|| { echo "case: live holder: $output"; return 1; }

	ln -sfn 'myhost-999999999' "$lock"
	run _doctor_check_singleton_lock "$config_dir"
	[[ $output == *'stale lock found'* && $output == *'is not running'* \
		&& $output == *"Fix: rm '$lock'"* ]] \
		|| { echo "case: dead PID: $output"; return 1; }

	# 通常ファイルは起動を妨げるため、ロックなしと報告してはいけない
	rm -f "$lock"
	: > "$lock"
	run _doctor_check_singleton_lock "$config_dir"
	[[ $output == *'present but not a symlink'* \
		&& $output != *'no lock file'* && $output == *"Fix: rm '$lock'"* ]] \
		|| { echo "case: regular file: $output"; return 1; }
}

# =============================================================================
# _doctor_check_device_registry: 秘密情報を出力しない
# =============================================================================

@test "_doctor_check_device_registry: prints no ids or key material and leaves the file unchanged" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	local registry="$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	local uuid='a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
	# 2つ組: ファイルの内容、出力に含まれる判定
	local -a cases=(
		'{"acct-secret-id":"none:1761200000000"}'
		'Device registry: not registered'
		"{\"acct-secret-id\":\"none:1761200000000\",\"keyless:$uuid\":\"kl1:$uuid\"}"
		'local registration record present (keyless)'
	)
	local i before secret
	for ((i = 0; i < ${#cases[@]}; i += 2)); do
		printf '%s' "${cases[i]}" > "$registry"
		before=$(sha256sum "$registry")
		run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
		[[ $status -eq 0 && $output == *"${cases[i + 1]}"* \
			&& $output != *'[WARN]'* && $output != *'[FAIL]'* ]] \
			|| { echo "case: ${cases[i + 1]}: $output"; return 1; }
		for secret in 'acct-secret-id' "$uuid" 'keyless:' 'kl1:' \
			'1761200000000'; do
			[[ $output != *"$secret"* ]] \
				|| { echo "case: ${cases[i + 1]}: leaked $secret"; return 1; }
		done
		[[ $(sha256sum "$registry") == "$before" ]] \
			|| { echo "case: ${cases[i + 1]}: file changed"; return 1; }
	done
}

# =============================================================================
# _doctor_check_effective_sandbox: 実行時のサンドボックスの状態
# =============================================================================

@test "_doctor_check_effective_sandbox: rpm on native Wayland reports the state actually used" {
	_source_launcher_common
	export WAYLAND_DISPLAY='wayland-0' CLAUDE_USE_WAYLAND=1
	detect_display_backend
	run _doctor_check_effective_sandbox 'rpm'
	[[ $output == *'disabled at runtime'* ]] \
		|| { echo "case: default: $output"; return 1; }

	export CLAUDE_FORCE_SANDBOX=1
	run _doctor_check_effective_sandbox 'rpm'
	[[ $output == *'enabled at runtime'* ]] \
		|| { echo "case: CLAUDE_FORCE_SANDBOX=1: $output"; return 1; }
}

# =============================================================================
# run_doctor: 終了コードの契約
# =============================================================================

@test "run_doctor: returns the number of [FAIL] lines as its exit status" {
	_source_launcher_common

	# FAILの件数がホストの状態で変わるのを防ぐ
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	export _DOCTOR_DEV_ROOT="$TEST_TMP/dev"
	mkdir -p "$TEST_TMP/bin"
	printf '#!/bin/sh\nexit 0\n' > "$TEST_TMP/bin/bwrap"
	printf '#!/bin/sh\nprintf "Avail\\n4096M\\n"\n' > "$TEST_TMP/bin/df"
	printf '#!/bin/sh\nexit 1\n' > "$TEST_TMP/bin/coredumpctl"
	printf '#!/bin/sh\nexit 1\n' > "$TEST_TMP/bin/rpm"
	chmod +x "$TEST_TMP/bin/"*
	export PATH="$TEST_TMP/bin:$PATH"

	# 表示サーバーがなく、Electronのバイナリもないため、FAILは2件になる
	run run_doctor "$TEST_TMP/missing/electron"

	local fails
	fails=$(grep -c '\[FAIL\]' <<< "$output")
	[[ $fails -eq 2 && $status -eq $fails ]] \
		|| { echo "status=$status fails=$fails: $output"; return 1; }
	[[ $output == *'KVM backend: not selected'* && $output != *'QEMU'* ]] \
		|| { echo "case: KVM not selected: $output"; return 1; }
}

@test "run_doctor: COWORK_VM_BACKEND=bwrap reports a refusal unless the probe passes" {
	_source_launcher_common
	mkdir -p "$TEST_TMP/bin"
	local rc expected
	for rc in 0 1; do
		printf '#!/bin/sh\nexit %s\n' "$rc" > "$TEST_TMP/bin/bwrap"
		chmod +x "$TEST_TMP/bin/bwrap"
		expected='Cowork isolation: bubblewrap (namespace sandbox, via override)'
		(( rc == 0 )) || expected='Cowork isolation: none (Cowork refuses to start'
		COWORK_VM_BACKEND=bwrap PATH="$TEST_TMP/bin:$PATH" \
			run run_doctor "$TEST_TMP/missing/electron"
		[[ $output == *"$expected"* ]] || { echo "rc=$rc: $output"; return 1; }
	done
}

# =============================================================================
# _doctor_check_display_server: ランチャーと同じ表示バックエンドの判定
# =============================================================================

@test "_doctor_check_display_server: Niri reports native Wayland, as the launcher runs it" {
	_source_launcher_common
	export WAYLAND_DISPLAY='wayland-0' XDG_CURRENT_DESKTOP='niri'
	detect_display_backend
	run _doctor_check_display_server
	[[ $output == *'Mode: native Wayland (Niri detected)'* \
		&& $output != *'XWayland'* ]] \
		|| { echo "$output"; return 1; }
}

# =============================================================================
# 組織プラグインの旧パス (/etc/claude/org-plugins) の警告
# =============================================================================

@test "_doctor_check_org_plugins_migration: warns only while the legacy directory exists, without a failure" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	run _doctor_check_org_plugins_migration
	[[ $status -eq 0 && -z $output ]]

	mkdir -p "$_DOCTOR_ETC_ROOT/claude/org-plugins"
	_doctor_check_org_plugins_migration > "$TEST_TMP/out"
	local output
	output=$(< "$TEST_TMP/out")
	[[ $output == *'[WARN]'*"$_DOCTOR_ETC_ROOT/claude/org-plugins"* ]]
	[[ $output == *'/etc/claude-desktop/org-plugins'* ]]
	[[ $_doctor_failures -eq 0 ]]
}

# =============================================================================
# _doctor_check_password_store: 認証情報の保存先
# =============================================================================

@test "_doctor_check_password_store: warns only for the plaintext basic store, never fails" {
	_source_launcher_common
	# 3つ組: 検出されるストア、CLAUDE_PASSWORD_STORE、判定
	local -a cases=(
		gnome-libsecret '' '[PASS]'
		basic '' '[WARN]'
		basic basic '[WARN]'
	)
	local i detected
	for (( i = 0; i < ${#cases[@]}; i += 3 )); do
		detected=${cases[i]}
		# shellcheck disable=SC2317 # テスト用のスタブは検証対象から間接的に呼び出されるため
		_detect_password_store() { echo "$detected"; }
		CLAUDE_PASSWORD_STORE="${cases[i + 1]}" run _doctor_check_password_store
		[[ $status -eq 0 && $output == *"${cases[i + 2]}"* \
			&& $output != *'[FAIL]'* ]] \
			|| { echo "case: $detected/${cases[i + 1]}: $output"; return 1; }
		if [[ $detected == basic ]]; then
			[[ $output == *'unencrypted'* ]] \
				|| { echo "case: $detected: $output"; return 1; }
		fi
		if [[ -n ${cases[i + 1]} ]]; then
			[[ $output == *'overridden by CLAUDE_PASSWORD_STORE=basic'* ]] \
				|| { echo "case: forced: $output"; return 1; }
		fi
	done
}

# =============================================================================
# _doctor_check_disk_space: 空き容量の段階
# =============================================================================

@test "_doctor_check_disk_space: tiers by free space, an unreadable value is not a PASS" {
	local df_value
	# shellcheck disable=SC2317 # 検証対象のヘルパーから間接的に呼び出されるため
	df() {
		[[ $df_value != 'error' ]] || return 127
		printf 'Avail\n%s\n' "$df_value"
	}

	# 0099は、8進数として計算すると失敗してPASSの分岐に落ちる
	local c free_mb level
	for c in 50=FAIL 0099=FAIL 100=WARN 499=WARN 500=PASS 2048=PASS; do
		free_mb=${c%=*} level=${c#*=}
		df_value="${free_mb}M"
		run _doctor_check_disk_space "$XDG_CONFIG_HOME"
		[[ $output == *"[$level]"* && $output == *"$((10#$free_mb))MB free"* ]] \
			|| { echo "case: $c got: $output"; return 1; }
	done

	for df_value in 'N/A' 'error'; do
		run _doctor_check_disk_space "$XDG_CONFIG_HOME"
		[[ $status -eq 0 && $output == *'Disk space: unable to read (df)'* \
			&& $output != *'[PASS]'* && $output != *'[WARN]'* \
			&& $output != *'[FAIL]'* ]] \
			|| { echo "case: $df_value got: $output"; return 1; }
	done
}
