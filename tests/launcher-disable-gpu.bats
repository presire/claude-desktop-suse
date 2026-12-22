#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031 # @testごとにサブシェルで動くため、環境変数の変更は意図したもの
#
# @file launcher-disable-gpu.bats
# @brief scripts/launcher-common.shがGPUを無効にする条件 (CLAUDE_DISABLE_GPU、XRDP、直前の異常終了) を確認する
#
# 環境変数CLAUDE_DISABLE_GPUは、#583で追跡しているChromiumのGPUプロセスが
# FATALで起動に失敗する問題を避けるために、利用者が明示的に選ぶ回避策である
# CLAUDE_DISABLE_GPU=1を指定した場合は--disable-gpuだけを追加する
# ソフトウェアラスタライザはGPUを無効にしたときのフォールバックとして
# 残す必要があるため、併せて無効にはしない
# XRDPセッションと同時に成立した場合も、同じフラグを二重に並べないことを確認する
#
# XRDPで接続したセッションではGPU合成を無効にしないと、
# Electronのウィンドウが真っ白になる
# 検出は独立した2つの手掛かりを使う
#   1. XRDP_SESSION環境変数 (xrdpのセッション初期化が設定する)
#   2. loginctl show-session $XDG_SESSION_ID -p Type --value の結果がxrdp
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"               # このテストファイルがあるディレクトリ
LAUNCHER_COMMON="${SCRIPT_DIR}/../scripts/launcher-common.sh"                # 検証対象のランチャー共通処理

#
# @brief テスト用の一時ディレクトリを用意し、loginctlの代替を置いてからlauncher-common.shを読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global log_file 起動ログの書き出し先 (本関数で設定する)
# @global PATH loginctlの代替を先頭に追加する (本関数で変更する)
# @note loginctlの代替はXRDPではないセッションを既定で返すため、
#       テストがMOCK_LOGINCTL_TYPEを上書きしない限り判定材料はCLAUDE_DISABLE_GPUだけになる
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP

	# 実機のloginctlに左右されないよう、PATHの先頭に差し替え用のスクリプトを置く
	# MOCK_LOGINCTL_TYPEが標準出力の値、MOCK_LOGINCTL_EXITが終了コードを決め、
	# MOCK_LOGINCTL_TRACEを指定すると呼び出しをそのファイルへ記録する
	mkdir -p "$TEST_TMP/bin"
	cat > "$TEST_TMP/bin/loginctl" <<'SHIM'
#!/usr/bin/env bash
if [[ -n ${MOCK_LOGINCTL_TRACE:-} ]]; then
	printf 'loginctl %s\n' "$*" >> "$MOCK_LOGINCTL_TRACE"
fi
if [[ ${MOCK_LOGINCTL_EXIT:-0} -ne 0 ]]; then
	exit "$MOCK_LOGINCTL_EXIT"
fi
printf '%s\n' "${MOCK_LOGINCTL_TYPE:-x11}"
SHIM
	chmod +x "$TEST_TMP/bin/loginctl"
	export PATH="$TEST_TMP/bin:$PATH"

	log_file="$TEST_TMP/launcher.log"
	: > "$log_file"

	unset CLAUDE_DISABLE_GPU
	unset CLAUDE_USE_WAYLAND
	unset CLAUDE_MENU_BAR
	unset CLAUDE_TITLEBAR_STYLE
	unset CLAUDE_GTK_IM_MODULE
	unset CLAUDE_PASSWORD_STORE
	unset CLAUDE_FORCE_SANDBOX
	unset CLAUDE_TRAY_USE_DARK_ICON
	unset CLAUDE_KEEP_AWAKE
	unset COWORK_VM_BACKEND
	unset COWORK_VM_VIRTIOFSD_BIN
	unset XRDP_SESSION
	unset XDG_SESSION_ID
	unset MOCK_LOGINCTL_TYPE
	unset MOCK_LOGINCTL_EXIT
	unset MOCK_LOGINCTL_TRACE

	# shellcheck disable=SC1090
	source "$LAUNCHER_COMMON"

	# shellcheck disable=SC2034 # 読み込んだlauncher-common.shのbuild_electron_argsが参照する
	is_wayland=false
	# shellcheck disable=SC2034 # 読み込んだlauncher-common.shのbuild_electron_argsが参照する
	use_x11_on_wayland=true
}

#
# @brief テスト用の一時ディレクトリを削除する
# @global TEST_TMP 削除する一時ディレクトリ (参照のみ)
# @note setupが途中で失敗してTEST_TMPが未定義の場合でも失敗せずに終わるよう、
#       存在を確認してから削除する
#
teardown() {
	if [[ -n ${TEST_TMP:-} && -d $TEST_TMP ]]; then
		rm -rf "$TEST_TMP"
	fi
}

#
# @brief electron_argsに指定したフラグが含まれているかを確認する
# @param $1 探すフラグ
# @return 0 = 含まれている、1 = 含まれていない
#
args_contain() {
	local needle="$1"
	local arg
	# shellcheck disable=SC2154 # electron_argsは読み込んだlauncher-common.shのbuild_electron_argsが設定する
	for arg in "${electron_args[@]}"; do
		[[ $arg == "$needle" ]] && return 0
	done
	return 1
}

#
# @brief electron_argsの中で指定したフラグが現れる回数を数える
# @param $1 数えるフラグ
# @stdout 出現回数
#
args_count() {
	local needle="$1"
	local arg count=0
	# shellcheck disable=SC2154 # electron_argsは読み込んだlauncher-common.shのbuild_electron_argsが設定する
	for arg in "${electron_args[@]}"; do
		[[ $arg == "$needle" ]] && ((count++))
	done
	printf '%d' "$count"
}

# =============================================================================
# CLAUDE_DISABLE_GPU=1を指定したときはフラグを追加する
# =============================================================================

@test "disable-gpu: CLAUDE_DISABLE_GPU=1 adds flags + logs message" {
	export CLAUDE_DISABLE_GPU=1

	build_electron_args rpm

	args_contain '--disable-gpu'
	# ソフトウェアラスタライザはGPUプロセスを無効にしたときの
	# Chromium側のフォールバックであり、併せて無効にすると起動が中断されることがある
	run args_contain '--disable-software-rasterizer'
	[[ "$status" -ne 0 ]]
	grep -q 'CLAUDE_DISABLE_GPU=1' "$log_file"
}

# =============================================================================
# XRDPセッションと重なった場合でもフラグを重複させない
# =============================================================================

@test "disable-gpu: with XRDP_SESSION, flags added exactly once (no dup)" {
	export CLAUDE_DISABLE_GPU=1
	export XRDP_SESSION=1
	export XDG_SESSION_ID=5
	export MOCK_LOGINCTL_TYPE=xrdp

	build_electron_args rpm

	[[ "$(args_count '--disable-gpu')" -eq 1 ]]
	[[ "$(args_count '--disable-software-rasterizer')" -eq 0 ]]
	# 2つの検出結果はそれぞれ診断に使えるためどちらもログに残すが、
	# electron_argsへ入れるフラグは1組だけにする
	grep -q 'XRDP session detected' "$log_file"
	grep -q 'CLAUDE_DISABLE_GPU=1' "$log_file"
}

# =============================================================================
# 指定がない状態ではフラグを追加しない
# =============================================================================

@test "disable-gpu: unset, empty, 0 or true — flags NOT added (only literal '1' opts in)" {
	# 判定が値の完全一致であることを固定するテスト
	# 別名を受け付けるように変える場合は、このテストも合わせて更新する
	# 完全一致のみという扱いはCLAUDE_USE_WAYLANDの既存の判定に揃えている
	local value
	for value in unset '' 0 true; do
		unset CLAUDE_DISABLE_GPU
		[[ $value == unset ]] || export CLAUDE_DISABLE_GPU="$value"
		: > "$log_file"
		electron_args=()

		build_electron_args rpm

		run args_contain '--disable-gpu'
		[[ "$status" -ne 0 ]] || { echo "case: '$value'"; return 1; }
		run args_contain '--disable-software-rasterizer'
		[[ "$status" -ne 0 ]] || { echo "case: '$value'"; return 1; }
	done
}

# =============================================================================
# XRDPを検出した場合 : フラグを追加する
# =============================================================================

@test "xrdp: either XRDP_SESSION or loginctl type xrdp — flags added" {
	local c session_var
	for c in '1 5 x11' 'unset 7 xrdp'; do
		unset XRDP_SESSION
		read -r session_var XDG_SESSION_ID MOCK_LOGINCTL_TYPE <<< "$c"
		[[ $session_var == unset ]] || export XRDP_SESSION="$session_var"
		export XDG_SESSION_ID MOCK_LOGINCTL_TYPE
		: > "$log_file"
		electron_args=()

		build_electron_args rpm

		args_contain '--disable-gpu' || { echo "case: $c"; return 1; }
		# ソフトウェアラスタライザはGPUプロセスを無効にしたときの
		# Chromium側のフォールバックであり、併せて無効にすると起動が中断されることがある
		run args_contain '--disable-software-rasterizer'
		[[ "$status" -ne 0 ]] || { echo "case: $c"; return 1; }
		grep -q 'XRDP session detected' "$log_file" \
			|| { echo "case: $c"; return 1; }
	done
}

@test "xrdp: both signals fire — flags added exactly once (no dup)" {
	export XRDP_SESSION=1
	export XDG_SESSION_ID=9
	export MOCK_LOGINCTL_TYPE=xrdp

	build_electron_args rpm

	[[ "$(args_count '--disable-gpu')" -eq 1 ]]
	[[ "$(args_count '--disable-software-rasterizer')" -eq 0 ]]
	[[ "$(grep -c 'XRDP session detected' "$log_file")" -eq 1 ]]
}

# =============================================================================
# ローカルセッション : フラグを追加しない
# =============================================================================

@test "local: x11, wayland or empty XRDP_SESSION — flags NOT added" {
	# emptyは[[ -n ${XRDP_SESSION:-} ]]がexportされた空の値で偽になることを固定する
	local c session_var
	for c in 'unset x11' 'unset wayland' 'empty x11'; do
		unset XRDP_SESSION
		read -r session_var MOCK_LOGINCTL_TYPE <<< "$c"
		[[ $session_var == unset ]] || export XRDP_SESSION=''
		export XDG_SESSION_ID=3 MOCK_LOGINCTL_TYPE
		: > "$log_file"
		electron_args=()

		build_electron_args rpm

		run args_contain '--disable-gpu'
		[[ "$status" -ne 0 ]] || { echo "case: $c"; return 1; }
		run args_contain '--disable-software-rasterizer'
		[[ "$status" -ne 0 ]] || { echo "case: $c"; return 1; }
		run grep -q 'XRDP session detected' "$log_file"
		[[ "$status" -ne 0 ]] || { echo "case: $c"; return 1; }
	done
}

@test "local: loginctl exits nonzero — flags NOT added (graceful)" {
	export XDG_SESSION_ID=3
	export MOCK_LOGINCTL_EXIT=1

	build_electron_args rpm || true

	run args_contain '--disable-gpu'
	[[ "$status" -ne 0 ]]
	run args_contain '--disable-software-rasterizer'
	[[ "$status" -ne 0 ]]
}

@test "local: XDG_SESSION_ID unset — loginctl not invoked, flags NOT added" {
	export MOCK_LOGINCTL_TRACE="$TEST_TMP/loginctl-trace.log"
	: > "$MOCK_LOGINCTL_TRACE"

	build_electron_args rpm

	# loginctlの代替は一度も呼ばれていないはず
	[[ ! -s "$MOCK_LOGINCTL_TRACE" ]]

	run args_contain '--disable-gpu'
	[[ "$status" -ne 0 ]]
	run args_contain '--disable-software-rasterizer'
	[[ "$status" -ne 0 ]]
}

# =============================================================================
# 直前の起動がGPUプロセスのFATALで終わっていたかの検出
# =============================================================================

@test "gpu scan: detects paired signatures in a single section" {
	cat > "$log_file" <<'LOG'
--- Claude Desktop Launcher Start ---
GPU process launch failed: error_code=1002
GPU process isn't usable. Goodbye.
LOG

	run _previous_launch_hit_gpu_fatal
	[[ $status -eq 0 ]]
}

@test "gpu scan: selects the penultimate section" {
	cat > "$log_file" <<'LOG'
--- Claude Desktop Launcher Start ---
GPU process launch failed: error_code=1002
GPU process isn't usable. Goodbye.
--- Claude Desktop Launcher Start ---
Current launch is healthy.
LOG

	run _previous_launch_hit_gpu_fatal
	[[ $status -eq 0 ]]
}

@test "gpu scan: retains the middle section across three launches" {
	cat > "$log_file" <<'LOG'
--- Claude Desktop Launcher Start ---
First launch was healthy.
--- Claude Desktop AppImage Start ---
Previous launch hit GPU process FATAL - disabling GPU
--- Claude Desktop Launcher Start ---
Current launch is healthy.
LOG

	run _previous_launch_hit_gpu_fatal
	[[ $status -eq 0 ]]
}

@test "gpu scan: rejects incomplete GPU signature" {
	cat > "$log_file" <<'LOG'
--- Claude Desktop Launcher Start ---
GPU process launch failed: error_code=1002
LOG

	run _previous_launch_hit_gpu_fatal
	[[ $status -ne 0 ]]
}

# ログは上流のclaude-desktop-debian #946から移植した仕組みで切り替わる
# setup_logging()はサイズ上限を超えたログを、セッションの見出しを書く前に
# launcher.log.1へ退避するため、その回の直前の起動内容は.1側に残る

@test "gpu scan: finds the previous launch in launcher.log.1 after rotation" {
	cat > "$log_file.1" <<'LOG'
--- Claude Desktop Launcher Start ---
Older healthy launch.
--- Claude Desktop Launcher Start ---
GPU process launch failed: error_code=1002
GPU process isn't usable. Goodbye.
LOG
	cat > "$log_file" <<'LOG'
--- Claude Desktop Launcher Start ---
LOG

	run _previous_launch_hit_gpu_fatal
	[[ $status -eq 0 ]]
}

@test "gpu scan: healthy previous launch in launcher.log.1 is not a hit" {
	cat > "$log_file.1" <<'LOG'
--- Claude Desktop Launcher Start ---
GPU process launch failed: error_code=1002
GPU process isn't usable. Goodbye.
--- Claude Desktop Launcher Start ---
Recovered launch was healthy.
LOG
	cat > "$log_file" <<'LOG'
--- Claude Desktop Launcher Start ---
LOG

	run _previous_launch_hit_gpu_fatal
	[[ $status -ne 0 ]]
}

@test "gpu scan: ignores launcher.log.1 once the live log has two sections" {
	cat > "$log_file.1" <<'LOG'
--- Claude Desktop Launcher Start ---
GPU process launch failed: error_code=1002
GPU process isn't usable. Goodbye.
LOG
	cat > "$log_file" <<'LOG'
--- Claude Desktop Launcher Start ---
Previous launch was healthy.
--- Claude Desktop Launcher Start ---
LOG

	run _previous_launch_hit_gpu_fatal
	[[ $status -ne 0 ]]
}

@test "gpu scan: empty live log without launcher.log.1 is not a hit" {
	: > "$log_file"
	rm -f "$log_file.1"

	run _previous_launch_hit_gpu_fatal
	[[ $status -eq 1 ]]
}
