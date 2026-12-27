#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031,SC2034,SC2317,SC2329  # fixtureの$はリテラル、各BATSの@testは独自のサブシェルで走り、変数とヘルパーを間接的に使用する (SC2317はshellcheck 0.10未満で出る)
#
# @file launcher-common.bats
# @brief scripts/launcher-common.shのランチャー補助関数を検証する
#
# 表示バックエンドの判定、Electron引数の組み立て、
# 残留プロセスとソケットの後始末、設定のバックアップ、デスクトップ項目の修復等、
# 起動処理が前提とする補助関数を確認する
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"

#
# @brief electron_argsに指定の値が含まれるかを調べる
# @param $1 探す値 (グロブパターンも可、例 : '*GlobalShortcutsPortal*')
# @global electron_args (参照のみ) build_electron_argsが組み立てた引数
# @return 0 = 見つかった、1 = 見つからない
#
has_electron_arg() {
	local pattern="$1"
	local arg
	for arg in "${electron_args[@]}"; do
		# shellcheck disable=SC2254,SC2053 # グロブパターンとして意図的に比較する
		[[ $arg == $pattern ]] && return 0
	done
	return 1
}

#
# @brief electron_argsの中で指定の値が現れる回数を出力する
# @param $1 数える値
# @global electron_args (参照のみ) build_electron_argsが組み立てた引数
# @stdout 出現回数
#
count_electron_arg() {
	printf '%s\n' "${electron_args[@]}" | grep -cxF -- "$1"
}

#
# @brief 指定の終了コードを返すunshareのスタブを置く
# @param $1 スタブが返す終了コード
# @global _CLAUDE_UNSHARE (本関数で設定する) スタブのパス
# @global TEST_TMP (参照のみ) スタブと引数ログの置き場所
# @note 失敗時はseccompで拒否されたときと同じエラーを出力し、
#       引数は$TEST_TMP/unshare.argsに残す
#
_stub_unshare() {
	mkdir -p "$TEST_TMP/bin"
	cat > "$_CLAUDE_UNSHARE" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$TEST_TMP/unshare.args"
[[ $1 -eq 0 ]] || echo 'unshare: unshare failed: Operation not permitted' >&2
exit $1
EOF
	chmod +x "$_CLAUDE_UNSHARE"
}

#
# @brief ユーザー名前空間のプローブにAppArmorのsysctl制限を報告させる
# @global _CLAUDE_USERNS_AA (参照のみ) 制限状態を書き込むファイル
#
_restrict_userns() {
	echo 1 > "$_CLAUDE_USERNS_AA"
}

#
# @brief PATHの先頭にdbus-sendのスタブを置く
# @param $1 スタブの種類 (kwallet6 = 応答する、secrets-ok = kwalletd6以外なら応答する、他は失敗)
# @global TEST_TMP (参照のみ) スタブの置き場所
# @note PATHの先頭に入れるため、以降のdbus-send呼び出しはこのスタブが受ける
#
_stub_dbus_send() {
	mkdir -p "$TEST_TMP/bin"
	case "${1:-fail}" in
		# kwallet6が応答する形
		kwallet6)
			cat > "$TEST_TMP/bin/dbus-send" <<'STUB'
#!/usr/bin/env bash
echo 'boolean true'
STUB
			;;
		# kwallet6以外のパスワードストアが応答する形
		secrets-ok)
			cat > "$TEST_TMP/bin/dbus-send" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == *kwalletd6* ]] && exit 1
exit 0
STUB
			;;
		# どのバックエンドも応答しない
		*)
			printf '#!/usr/bin/env bash\nexit 1\n' \
				> "$TEST_TMP/bin/dbus-send"
			;;
	esac
	chmod +x "$TEST_TMP/bin/dbus-send"
	export PATH="$TEST_TMP/bin:$PATH"
}

#
# @brief テストごとの隔離環境を作り、ランチャーの補助関数を読み込む
# @global TEST_TMP (本関数で設定する) テスト専用ディレクトリ
# @global HOME / XDG_CACHE_HOME / XDG_CONFIG_HOME / XDG_DATA_HOME / XDG_DATA_DIRS / XDG_STATE_HOME / XDG_RUNTIME_DIR (本関数で設定する) 一時領域へ隔離する
# @global DBUS_SESSION_BUS_ADDRESS (本関数で設定する) ホストのキーリングに接続しないよう、存在しないバスを指す
# @global _CLAUDE_USERNS_MAX / _CLAUDE_USERNS_CLONE / _CLAUDE_USERNS_AA (本関数で設定する) プローブ用の擬似sysctl
# @global _CLAUDE_UNSHARE (本関数で設定する) unshareのスタブのパス
# @note window manager classは@@WM_CLASS@@をClaudeに置換してから読み込む
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP

	# ファイルシステムに触れる関数をすべて一時ディレクトリへ向ける
	export HOME="$TEST_TMP/home"
	export XDG_CACHE_HOME="$TEST_TMP/cache"
	export XDG_CONFIG_HOME="$TEST_TMP/config"
	export XDG_DATA_HOME="$TEST_TMP/data"
	export XDG_DATA_DIRS="$TEST_TMP/sys"
	export XDG_STATE_HOME="$TEST_TMP/state"
	export XDG_RUNTIME_DIR="$TEST_TMP/run"
	mkdir -p "$HOME" "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME" "$XDG_RUNTIME_DIR"
	export DBUS_SESSION_BUS_ADDRESS="unix:path=$TEST_TMP/no-bus"

	# ホストの表示環境が漏れないよう、ディスプレイとWaylandの変数を消す
	unset DISPLAY
	unset WAYLAND_DISPLAY
	unset CLAUDE_USE_WAYLAND
	unset NIRI_SOCKET
	unset XDG_CURRENT_DESKTOP
	unset XDG_SESSION_TYPE
	unset CLAUDE_MENU_BAR
	unset CLAUDE_TITLEBAR_STYLE
	unset COWORK_VM_BACKEND
	unset ELECTRON_USE_SYSTEM_TITLE_BAR
	unset GTK_IM_MODULE
	unset XMODIFIERS
	unset QT_IM_MODULE
	unset CLAUDE_GTK_IM_MODULE
	unset CLAUDE_DISABLE_GPU
	unset CLAUDE_PASSWORD_STORE
	unset CLAUDE_FORCE_SANDBOX
	unset CLAUDE_TRAY_USE_DARK_ICON
	unset CLAUDE_KEEP_AWAKE
	unset COWORK_VM_VIRTIOFSD_BIN
	# ホストのXRDPの判定を切り離す
	unset XRDP_SESSION

	# ホストのuserns sysctlをAppImageのサンドボックス判定から切り離す (#884)
	# 既定は名前空間サンドボックスを開始できるホスト
	export _CLAUDE_USERNS_MAX="$TEST_TMP/userns-max"
	export _CLAUDE_USERNS_CLONE="$TEST_TMP/userns-clone"
	export _CLAUDE_USERNS_AA="$TEST_TMP/userns-aa"
	echo 63432 > "$_CLAUDE_USERNS_MAX"
	echo 1 > "$_CLAUDE_USERNS_CLONE"
	echo 0 > "$_CLAUDE_USERNS_AA"
	export _CLAUDE_UNSHARE="$TEST_TMP/bin/unshare"
	_stub_unshare 0

	cp "$SCRIPT_DIR/../scripts/launcher-common.sh" "$TEST_TMP/launcher-common.sh"
	cp "$SCRIPT_DIR/../scripts/doctor.sh" "$TEST_TMP/doctor.sh"
	sed -i 's/@@WM_CLASS@@/Claude/' "$TEST_TMP/launcher-common.sh"
	# shellcheck source=scripts/launcher-common.sh
	source "$TEST_TMP/launcher-common.sh"
}

#
# @brief テスト専用ディレクトリを削除する
# @return 常に0 (後片付けの失敗でテスト結果を変えない)
#
teardown() {
	if [[ -n "$TEST_TMP" && -d "$TEST_TMP" ]]; then
		rm -rf "$TEST_TMP"
	fi
}

#
# @brief cmpを含まないPATHを用意する
# @note PATHは呼び出し元が保存して戻す
#
_path_without_cmp() {
	local dir="$TEST_TMP/no-cmp-bin" tool real
	mkdir -p "$dir"
	for tool in mkdir cp mv rm cat grep chmod; do
		real=$(command -v "$tool") || continue
		ln -sf "$real" "$dir/$tool"
	done
	PATH="$dir"
}

# =============================================================================
# log_message : claude://のURLに載るOAuthとマジックリンクのトークンを伏せる
# =============================================================================

@test "log_message: redacts the query and fragment of every claude:// URL (GHSA-v8w2-684j-rjqh)" {
	setup_logging
	log_message 'Arguments: claude://claude.ai/magic-link?anon_id=ANON123#TOKEN456:QkFTRTY0=='
	log_message 'Executing: /usr/lib/claude-desktop/claude-desktop --class=com.anthropic.Claude claude://claude.ai/magic-link?anon_id=ANON789#TOKEN012:QkFTRTY0=='
	log_message 'Arguments: claude://login/google-auth?code=SECRET123&state=xyz'
	log_message 'Arguments: claude://claude.ai/magic-link#TOKEN345:QkFTRTY0== --flag'
	log_message 'Arguments: claude://claude.ai/magic-link?anon_id=ANON111#TOKEN222 claude://login/google-auth?code=SECRET333'
	log_message 'Arguments: CLAUDE://claude.ai/magic-link?anon_id=ANON444#TOKEN555'

	local log secret
	log=$(< "$log_file")
	for secret in ANON123 TOKEN456 ANON789 TOKEN012 QkFTRTY0 'code=' SECRET123 \
		TOKEN345 ANON111 TOKEN222 SECRET333 ANON444 TOKEN555; do
		[[ $log != *"$secret"* ]] || { echo "leaked: $secret"; return 1; }
	done

	# ホストとパスは文脈のために残る
	run cat "$log_file"
	[[ ${lines[0]} == 'Arguments: claude://claude.ai/magic-link?<redacted>' ]]
	[[ ${lines[1]} == *'--class=com.anthropic.Claude claude://claude.ai/magic-link?<redacted>' ]]
	[[ ${lines[2]} == 'Arguments: claude://login/google-auth?<redacted>' ]]
	[[ ${lines[3]} == 'Arguments: claude://claude.ai/magic-link#<redacted> --flag' ]]
	[[ ${lines[4]} == 'Arguments: claude://claude.ai/magic-link?<redacted> claude://login/google-auth?<redacted>' ]]
	[[ ${lines[5]} == 'Arguments: CLAUDE://claude.ai/magic-link?<redacted>' ]]
}

# =============================================================================
# check_display : DISPLAYとWAYLAND_DISPLAYの組み合わせを確認する
# =============================================================================

@test "check_display: succeeds only when DISPLAY or WAYLAND_DISPLAY is set" {
	local c
	run check_display
	[[ $status -ne 0 ]]
	for c in DISPLAY WAYLAND_DISPLAY 'DISPLAY WAYLAND_DISPLAY'; do
		unset DISPLAY WAYLAND_DISPLAY
		[[ $c != DISPLAY* ]] || DISPLAY=':0'
		[[ $c != *WAYLAND_DISPLAY ]] || WAYLAND_DISPLAY='wayland-0'
		check_display || { echo "case: $c"; return 1; }
	done
}

# =============================================================================
# detect_display_backend : X11とWaylandのどちらで起動するかを決める
# =============================================================================

@test "detect_display_backend: XWayland by default, native Wayland for CLAUDE_USE_WAYLAND=1 or Niri" {
	setup_logging
	local c
	local -a vars
	# 各行は「設定する変数|is_wayland use_x11_on_waylandの期待値」
	for c in 'DISPLAY=:0|false true' \
		'WAYLAND_DISPLAY=wayland-0|true true' \
		'WAYLAND_DISPLAY=wayland-0 XDG_CURRENT_DESKTOP=sway|true true' \
		'WAYLAND_DISPLAY=wayland-0 CLAUDE_USE_WAYLAND=1|true false' \
		'WAYLAND_DISPLAY=wayland-0 NIRI_SOCKET=/tmp/niri.sock|true false' \
		'WAYLAND_DISPLAY=wayland-0 XDG_CURRENT_DESKTOP=niri:GNOME|true false'; do
		unset DISPLAY WAYLAND_DISPLAY XDG_CURRENT_DESKTOP CLAUDE_USE_WAYLAND NIRI_SOCKET
		read -r -a vars <<< "${c%|*}"
		export "${vars[@]}"
		detect_display_backend
		[[ "$is_wayland $use_x11_on_wayland" == "${c#*|}" ]] \
			|| { echo "case: $c got: $is_wayland $use_x11_on_wayland"; return 1; }
	done
}

# =============================================================================
# _userns_sandbox_block_reason : ユーザー名前空間のサンドボックスを使えない理由を返す (#884)
# =============================================================================

@test "_userns_sandbox_block_reason: userns available - creates the zygote's namespaces, no output" {
	run _userns_sandbox_block_reason
	[[ $status -eq 1 ]]
	[[ -z $output ]]
	[[ $(<"$TEST_TMP/unshare.args") == '--user --map-root-user --pid --net --fork true' ]]
}

@test "_userns_sandbox_block_reason: reports sysctl, AppArmor and seccomp blocks" {
	local c path value want
	# 各行は「擬似sysctl|値 (missingはファイルなし)|理由に含まれる文字列」
	for c in \
		"$_CLAUDE_USERNS_MAX|0|user.max_user_namespaces=0" \
		"$_CLAUDE_USERNS_MAX|missing|user.max_user_namespaces=0" \
		"$_CLAUDE_USERNS_CLONE|0|kernel.unprivileged_userns_clone=0" \
		"$_CLAUDE_USERNS_AA|1|restricted by AppArmor"; do
		IFS='|' read -r path value want <<< "$c"
		echo 63432 > "$_CLAUDE_USERNS_MAX"
		echo 1 > "$_CLAUDE_USERNS_CLONE"
		echo 0 > "$_CLAUDE_USERNS_AA"
		echo "$value" > "$path"
		[[ $value != missing ]] || rm -f "$path"
		run _userns_sandbox_block_reason
		[[ $status -eq 0 && $output == *"$want"* ]] \
			|| { echo "case: $c got: $output"; return 1; }
	done
	# sysctlで分かる場合はunshareを実行しない
	[[ ! -e $TEST_TMP/unshare.args ]]

	# Dockerの既定seccompプロファイルを模す
	# sysctlは問題ないように見えるが、ユーザー名前空間の作成は拒否される
	echo 0 > "$_CLAUDE_USERNS_AA"
	_stub_unshare 1
	run _userns_sandbox_block_reason
	[[ $status -eq 0 ]]
	[[ $output == 'user namespace creation failed (unshare: unshare failed: Operation not permitted)' ]]
}

# =============================================================================
# build_electron_args : Electronの起動引数を組み立てる
# =============================================================================

@test "build_electron_args: X11 rpm - no feature flags, sandbox or GPU override" {
	is_wayland=false
	_stub_dbus_send fail
	setup_logging
	build_electron_args rpm
	run has_electron_arg '--enable-features=*'
	[[ $status -ne 0 ]]
	has_electron_arg '--class=Claude'
	has_electron_arg '--password-store=basic'
	run has_electron_arg '--no-sandbox'
	[[ $status -ne 0 ]]
	run has_electron_arg '--disable-gpu'
	[[ $status -ne 0 ]]
}

@test "build_electron_args: appimage keeps the sandbox unless userns are blocked" {
	use_x11_on_wayland=true
	setup_logging
	for is_wayland in false true; do
		electron_args=()
		build_electron_args appimage
		run has_electron_arg '--no-sandbox'
		[[ $status -ne 0 ]] || { echo "case: is_wayland=$is_wayland"; return 1; }
	done
	has_electron_arg '--ozone-platform=x11' \
		|| { echo 'case: is_wayland=true'; return 1; }

	is_wayland=false
	_restrict_userns
	build_electron_args appimage
	has_electron_arg '--no-sandbox'
	grep -q 'Chromium sandbox disabled: user namespaces restricted by AppArmor' \
		"$log_file"
}

@test "build_electron_args: Wayland rpm - no-sandbox, XWayland or native platform flags" {
	is_wayland=true
	use_x11_on_wayland=true
	setup_logging
	build_electron_args rpm
	has_electron_arg '--ozone-platform=x11'
	has_electron_arg '--no-sandbox'

	use_x11_on_wayland=false
	build_electron_args rpm
	has_electron_arg '--ozone-platform=wayland'
	has_electron_arg '--enable-wayland-ime'
	has_electron_arg '*GlobalShortcutsPortal*'
	has_electron_arg '--wayland-text-input-version=3'
}

@test "build_electron_args: CLAUDE_FORCE_SANDBOX=1 keeps the sandbox for rpm and blocked AppImage" {
	is_wayland=true
	use_x11_on_wayland=true
	export CLAUDE_FORCE_SANDBOX=1
	setup_logging
	build_electron_args rpm
	run has_electron_arg '--no-sandbox'
	[[ $status -ne 0 ]]
	grep -q 'CLAUDE_FORCE_SANDBOX=1' "$log_file"

	use_x11_on_wayland=false
	_restrict_userns
	build_electron_args appimage
	run has_electron_arg '--no-sandbox'
	[[ $status -ne 0 ]]
	grep -q 'CLAUDE_FORCE_SANDBOX=1 - keeping Chromium sandbox enabled despite' \
		"$log_file"
}

@test "build_electron_args: CLAUDE_DISABLE_GPU=1 adds --disable-gpu once, also under XRDP" {
	export CLAUDE_DISABLE_GPU=1
	setup_logging
	local xrdp
	for xrdp in '' 1; do
		: > "$log_file"
		XRDP_SESSION=$xrdp
		build_electron_args rpm
		[[ $(count_electron_arg '--disable-gpu') -eq 1 ]] \
			|| { echo "case: XRDP_SESSION=$xrdp"; return 1; }
		# ソフトウェアラスタライザはGPUプロセスを無効にしたときの
		# Chromium側のフォールバックであり、併せて無効にすると起動が中断されることがある
		run has_electron_arg '--disable-software-rasterizer'
		[[ $status -ne 0 ]] || { echo "case: XRDP_SESSION=$xrdp"; return 1; }
		grep -q 'CLAUDE_DISABLE_GPU=1' "$log_file"
	done
}

@test "build_electron_args: XRDP_SESSION adds --disable-gpu once" {
	setup_logging
	export XRDP_SESSION=1
	build_electron_args rpm
	[[ $(count_electron_arg '--disable-gpu') -eq 1 \
		&& $(grep -c 'XRDP session detected' "$log_file") -eq 1 ]]
	run has_electron_arg '--disable-software-rasterizer'
	[[ $status -ne 0 ]]
}

# =============================================================================
# _previous_launch_hit_gpu_fatal : 直前の起動がGPUプロセスのFATALで終わったかを調べる
# =============================================================================

@test "_previous_launch_hit_gpu_fatal: needs both GPU failure signatures" {
	setup_logging
	cat > "$log_file" <<'LOG'
--- Claude Desktop Launcher Start ---
GPU process launch failed: error_code=1002
GPU process isn't usable. Goodbye.
LOG
	run _previous_launch_hit_gpu_fatal
	[[ $status -eq 0 ]]

	cat > "$log_file" <<'LOG'
--- Claude Desktop Launcher Start ---
GPU process launch failed: error_code=1002
LOG
	run _previous_launch_hit_gpu_fatal
	[[ $status -ne 0 ]]
}

@test "_previous_launch_hit_gpu_fatal: reads the penultimate section" {
	setup_logging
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

# =============================================================================
# _detect_password_store : 利用できるパスワードストアを選ぶ
# =============================================================================

@test "_detect_password_store: env var wins, else kwallet6, gnome-libsecret or basic by dbus-send" {
	_stub_dbus_send fail
	CLAUDE_PASSWORD_STORE='mystore'
	run _detect_password_store
	[[ $status -eq 0 && $output == 'mystore' ]]

	unset CLAUDE_PASSWORD_STORE
	local c
	for c in kwallet6=kwallet6 secrets-ok=gnome-libsecret fail=basic; do
		_stub_dbus_send "${c%=*}"
		run _detect_password_store
		[[ $status -eq 0 && $output == "${c#*=}" ]] \
			|| { echo "case: $c got: $output"; return 1; }
	done
}

@test "_detect_password_store: falls back to busctl, then gdbus, without dbus-send" {
	unset CLAUDE_PASSWORD_STORE
	# PATHにはスタブとgrepのみを置き、ホストのコマンドを見せない
	local bin="$TEST_TMP/no-dbus-send" tool answer store
	mkdir -p "$bin"
	ln -s "$(command -v grep)" "$bin/grep"
	for tool in busctl gdbus; do
		for store in kwallet6 gnome-libsecret basic; do
			case "$tool:$store" in
				busctl:kwallet6) answer='echo "b true"' ;;
				gdbus:kwallet6) answer='echo "(true,)"' ;;
				# KWalletは導入済みで無効、Secret Serviceは応答する
				*:gnome-libsecret) answer='[[ $* == *kwalletd6* ]] && echo "b false"; exit 0' ;;
				*) answer='exit 1' ;;
			esac
			printf '#!%s\nprintf "%%s\\n" "$*" >> "%s"\n%s\n' \
				"$BASH" "$TEST_TMP/$tool.args" "$answer" > "$bin/$tool"
			chmod +x "$bin/$tool"
			PATH="$bin" run _detect_password_store
			[[ $status -eq 0 && $output == "$store" ]] \
				|| { echo "case: $tool:$store got: $output"; return 1; }
		done
		mv "$bin/$tool" "$TEST_TMP/$tool.done"
	done
	grep -qx -- '--user --timeout=1 call org.kde.kwalletd6 /modules/kwalletd6 org.kde.KWallet isEnabled' \
		"$TEST_TMP/busctl.args"
	grep -qx -- 'call --session --timeout 1 --dest org.freedesktop.secrets --object-path /org/freedesktop/secrets --method org.freedesktop.DBus.Peer.Ping' \
		"$TEST_TMP/gdbus.args"

	# どのコマンドもない場合
	PATH="$bin" run _detect_password_store
	[[ $status -eq 0 && $output == 'basic' ]]
}

# =============================================================================
# load_launcher_config : ユーザー設定ファイルを読み込む
# =============================================================================

#
# @brief launcher設定ファイルへ指定の行を書き出す
# @param $@ 書き出す行 (KEY=VALUE形式)
#
_write_launcher_cfg() {
	mkdir -p "$XDG_CONFIG_HOME/claude-desktop-suse"
	printf '%s\n' "$@" \
		> "$XDG_CONFIG_HOME/claude-desktop-suse/environment"
}

@test "load_launcher_config: applies allowlisted keys only and keeps the existing environment" {
	unset LD_PRELOAD
	export CLAUDE_TITLEBAR_STYLE='hidden'
	_write_launcher_cfg \
		'LD_PRELOAD=/tmp/evil.so' \
		'CLAUDE_TITLEBAR_STYLE=native' \
		' CLAUDE_PASSWORD_STORE = "gnome-libsecret" ' \
		'CLAUDE_QUIT_ON_CLOSE=1'
	unset CLAUDE_QUIT_ON_CLOSE
	load_launcher_config
	[[ -z ${LD_PRELOAD:-} ]]
	[[ $CLAUDE_TITLEBAR_STYLE == 'hidden' ]]
	[[ $CLAUDE_PASSWORD_STORE == 'gnome-libsecret' ]]
	[[ $CLAUDE_QUIT_ON_CLOSE == '1' ]]
}

# =============================================================================
# cleanup_stale_lock : 終了済みプロセスが残したSingletonLockを片付ける
# =============================================================================

@test "cleanup_stale_lock: removes a dead PID's lock and keeps a live one" {
	local config_dir="$XDG_CONFIG_HOME/Claude"
	mkdir -p "$config_dir"
	# ほぼ確実に存在しないPID 99999999を使う
	ln -s "myhost-99999999" "$config_dir/SingletonLock"
	setup_logging
	cleanup_stale_lock
	[[ ! -L "$config_dir/SingletonLock" ]]

	# 起動中の保持者を特定できない場合 (リネームされたAppImage、別ビルド、
	# PIDの再利用) はChromiumの判断に任せる
	ln -s "myhost-$$" "$config_dir/SingletonLock"
	cleanup_stale_lock
	[[ -L "$config_dir/SingletonLock" ]]
}

# =============================================================================
# cleanup_stale_cowork_socket : Coworkデーモンが残したソケットを片付ける
# =============================================================================

@test "cleanup_stale_cowork_socket: removes stale socket file" {
	# -Sで判定できるよう、pythonで実際のunixソケットを作る
	# ソケット名に見える通常ファイルでは判定できない
	local sock="$XDG_RUNTIME_DIR/cowork-vm-service.sock"
	python3 -c "
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.close()
" "$sock" 2>/dev/null || skip "Cannot create test unix socket"

	# ホストのプロセス状態から切り離すためpgrepをスタブ化する
	# 開発機で本物のcowork-vm-serviceが動いていると、
	# 「デーモンが生きているのでソケットは残す」分岐に入ってしまう
	pgrep() { return 1; }

	setup_logging
	cleanup_stale_cowork_socket
	[[ ! -S "$sock" ]]
}

# =============================================================================
# Coworkデーモンと補助プロセスの後始末 : argvの形で対象を見分ける
# 終了対象を列挙するpgrepは偽プロセスのPIDのみを返すように差し替え、
# ホストで動作中のClaude Desktopを終了させない
# =============================================================================

#
# @brief プロセスのargv[0]がnodeかどうかを調べる
# @param $1 PID
# @note openSUSEの/usr/bin/nodeは/usr/bin/node24などをexecし直す
#
_runs_node() {
	local -a argv
	mapfile -d '' argv 2>/dev/null < "/proc/$1/cmdline" || return 1
	[[ ${argv[0]##*/} == node* ]]
}

#
# @brief 偽のCoworkデーモンを起動する
# @global fake_daemon (本関数で設定する) 起動したプロセスのPID
# @note asarからのforkと同じargvの形にするため、
#       /cowork-vm-service.jsで終わるパスをnodeで動かす
#       nodeが無い環境ではテストをスキップする
#
_start_fake_daemon() {
	command -v node >/dev/null 2>&1 || skip 'node not available'
	local dir="$TEST_TMP/res/app.asar.unpacked"
	mkdir -p "$dir"
	printf 'setInterval(() => {}, 1000);\n' > "$dir/cowork-vm-service.js"
	node "$dir/cowork-vm-service.js" > /dev/null 2>&1 3>&- &
	fake_daemon=$!
	# execが済むまで待ち、/proc/PID/cmdlineがnodeのものになったことを確かめる
	local i
	for ((i = 0; i < 50; i++)); do
		_runs_node "$fake_daemon" && return 0
		sleep 0.1
	done
	return 1
}

#
# @brief デーモンのファイル名をargvに含むだけの無関係なプロセスを起動する
# @global bystander (本関数で設定する) 起動したプロセスのPID
# @note 部分一致で殺していた頃は、エディタやtailやgrepまで巻き込んでいた
#
_start_bystander() {
	local file="$TEST_TMP/notes/cowork-vm-service.js"
	mkdir -p "${file%/*}"
	: > "$file"
	tail -f /dev/null "$file" > /dev/null 2>&1 3>&- &
	bystander=$!
	local i
	for ((i = 0; i < 50; i++)); do
		[[ $(tr '\0' ' ' < "/proc/$bystander/cmdline" 2>/dev/null) \
			== tail* ]] && return 0
		sleep 0.1
	done
	return 1
}

#
# @brief テストが起動したプロセスを強制終了し、回収する
# @param $@ 終了させるPID
# @return 常に0
#
_stop_pids() {
	local pid
	for pid in "$@"; do
		[[ -n $pid ]] || continue
		kill -KILL "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
	done
}

#
# @brief プロセスが動作中 (ゾンビでない) かを調べる
# @param $1 PID
# @return 0: 動作中、1: 終了済み
#
_still_running() {
	grep -q '^State:[[:space:]]*[^Z[:space:]]' "/proc/$1/status" 2>/dev/null
}

@test "_is_cowork_fallback_daemon, _is_claude_extension_server: accept a versioned node (node24)" {
	# 版付きの名前はopenSUSEのnode、argv[0]のみを見るので実体は問わない
	local daemon="$TEST_TMP/res/cowork-vm-service.js"
	local server="$XDG_CONFIG_HOME/Claude/Claude Extensions/ext.test/server.js"
	mkdir -p "${daemon%/*}" "${server%/*}"
	printf 'read -r _\n' > "$daemon"
	printf 'read -r _\n' > "$server"
	mkfifo "$TEST_TMP/hold"
	exec {hold}<> "$TEST_TMP/hold"
	local script i
	local -a pids=()
	for script in "$daemon" "$server"; do
		(exec -a /usr/bin/node24 bash "$script" \
			<&"$hold" > /dev/null 2>&1 3>&-) &
		pids+=("$!")
		for ((i = 0; i < 50; i++)); do
			_runs_node "${pids[-1]}" && break
			sleep 0.1
		done
	done
	run _is_cowork_fallback_daemon "${pids[0]}"
	local daemon_status=$status
	run _is_claude_extension_server "${pids[1]}"
	_stop_pids "${pids[@]}"
	exec {hold}>&-
	[[ $daemon_status -eq 0 ]]
	[[ $status -eq 0 ]]
}

@test "cleanup_orphaned_cowork_daemon: kills only an orphaned daemon, never a bystander" {
	_start_fake_daemon
	_start_bystander
	pgrep() { printf '%s\n' "$fake_daemon" "$bystander"; }
	setup_logging

	# UIが動作中なら終了させない
	_claude_desktop_ui_is_alive() { return 0; }
	cleanup_orphaned_cowork_daemon
	local kept=false daemon_alive=false bystander_alive=false
	_still_running "$fake_daemon" && kept=true

	_claude_desktop_ui_is_alive() { return 1; }
	cleanup_orphaned_cowork_daemon
	_still_running "$fake_daemon" && daemon_alive=true
	_still_running "$bystander" && bystander_alive=true
	_stop_pids "$fake_daemon" "$bystander"
	[[ $kept == true ]]
	[[ $daemon_alive == false ]]
	[[ $bystander_alive == true ]]
	grep -q 'Killed orphaned cowork-vm-service daemon' "$log_file"
}

@test "_desktop_helper_cmdline_matches: matches an in-tree helper, not a mention of the tree" {
	run _desktop_helper_cmdline_matches \
		'/usr/lib/claude-desktop/node_modules/electron/dist/electron --type=renderer '
	[[ $status -eq 0 ]]
	run _desktop_helper_cmdline_matches \
		'vim /usr/lib/claude-desktop/launcher-common.sh --type=x '
	[[ $status -ne 0 ]]
}

#
# @brief 拡張機能のMCPサーバーと同じargvの形でnodeを起動する
# @param $@ 前に付けるラッパーコマンド (setsidなど、省略可)
# @global ext_server (本関数で設定する) 起動したプロセスのPID
# @note スクリプトは拡張機能ディレクトリの下に置く
#       nodeが無い環境ではテストをスキップする
#
_start_ext_server() {
	command -v node >/dev/null 2>&1 || skip 'node not available'
	local dir="$XDG_CONFIG_HOME/Claude/Claude Extensions/ext.test"
	mkdir -p "$dir"
	printf 'setInterval(() => {}, 1000);\n' > "$dir/server.js"
	"$@" node "$dir/server.js" > /dev/null 2>&1 3>&- &
	ext_server=$!
	local i
	for ((i = 0; i < 50; i++)); do
		_runs_node "$ext_server" && return 0
		sleep 0.1
	done
	return 1
}

@test "cleanup_stale_desktop_helpers: reaps a launched extension server, spares a terminal one" {
	command -v setsid >/dev/null 2>&1 || skip 'setsid not available'
	_claude_desktop_ui_is_alive() { return 1; }
	_record_launch_pgid
	_start_ext_server
	local launched=$ext_server
	# setsidで、シェルジョブと同じように独自のプロセスグループを持たせる
	_start_ext_server setsid
	local terminal=$ext_server
	pgrep() { printf '%s\n' "$launched" "$terminal"; }
	setup_logging
	cleanup_stale_desktop_helpers
	local launched_alive=false terminal_alive=false
	_still_running "$launched" && launched_alive=true
	_still_running "$terminal" && terminal_alive=true
	_stop_pids "$launched" "$terminal"
	[[ $launched_alive == false ]]
	[[ $terminal_alive == true ]]
	grep -q 'Killed stale Claude Desktop helpers' "$log_file"
}

@test "_kill_pids_escalating: SIGKILLs a TERM-ignoring target but not a reused PID" {
	bash -c 'trap "" TERM; sleep 30; :' > /dev/null 2>&1 3>&- &
	local target=$!
	bash -c 'trap "" TERM; sleep 30; :' > /dev/null 2>&1 3>&- &
	local reused=$!
	sleep 0.2
	setup_logging
	# 記録した開始時刻が実際のプロセスと一致しないPIDを、再利用されたPIDとみなす
	_proc_stat_field() {
		if [[ $1 == "$reused" ]]; then
			printf '1'
		else
			awk '{ print $22 }' "/proc/$1/stat"
		fi
	}
	_kill_pids_escalating 'Killed test target' "$target" "$reused"
	local target_alive=false reused_alive=false
	_still_running "$target" && target_alive=true
	_still_running "$reused" && reused_alive=true
	_stop_pids "$target" "$reused"
	[[ $target_alive == false ]]
	[[ $reused_alive == true ]]
	grep -qF "Killed test target (SIGKILL, PIDs: $target $reused)" "$log_file"
}

# =============================================================================
# Electronの出力フィルタ : 出力に上限を設ける
# =============================================================================

#
# @brief フィルタの経路を固定するawkの代役を$TEST_TMP/bin-$1に作る
# @param $1 awk = awk経路 (本物のawkへ渡す)、
#           bash = bash経路 (mawkを名乗りフィルタとしては失敗する)
#
_stub_filter_awk() {
	local version='stub awk' body='exit 1'
	if [[ $1 == bash ]]; then
		version='mawk 1.3.4'
	else
		body=": > '$TEST_TMP/awk-ran'; exec '$(command -v awk)' \"\$@\""
	fi
	mkdir -p "$TEST_TMP/bin-$1"
	printf '%s\n' '#!/usr/bin/env bash' \
		"[[ \"\$1 \$2\" == '-W version' ]] && { echo '$version'; exit 0; }" \
		"$body" > "$TEST_TMP/bin-$1/awk"
	chmod +x "$TEST_TMP/bin-$1/awk"
}

#
# @brief printfの書式$1を両方の経路でフィルタに通し、出力を$2と比べる
# @param $3 ELECTRON_LOG_CAP_BYTESの値 (省略時は既定)
#
_check_filter_paths() {
	local path
	for path in awk bash; do
		_stub_filter_awk "$path"
		rm -f "$TEST_TMP/awk-ran"
		run bash -c "source '$TEST_TMP/launcher-common.sh'
			PATH='$TEST_TMP/bin-$path':\$PATH
			printf '$1' | ELECTRON_LOG_CAP_BYTES='${3-}' \
				_electron_output_filter"
		[[ $status -eq 0 && $output == "$2" ]] \
			|| { echo "path: $path case: $1 got: $output"; return 1; }
		# awkが動いたかどうかで、選ばれた経路を確かめる
		if [[ $path == awk ]]; then
			[[ -e $TEST_TMP/awk-ran ]] \
				|| { echo "path: $path did not run awk"; return 1; }
		fi
	done
}

@test "_electron_output_filter: one marker replaces everything past the byte cap" {
	local input want
	want=$'line-1\nline-2\n[launcher] output cap (14 bytes) reached; further output dropped this session'
	# 順に、別々の行が続く場合、上限をまたぐ繰り返し、
	# 繰り返しの要約だけが上限を超える場合
	for input in \
		'line-1\nline-2\nline-3\nline-4\nline-5\nline-6\nline-7\nline-8\n' \
		'line-1\nline-2\nline-3\nline-3\nline-3\nline-4\n' \
		'line-1\nline-2\nline-2\nline-2\n'; do
		_check_filter_paths "$input" "$want" 14
	done
}

# =============================================================================
# run_electron_and_cleanup : Electronを起動し、出力を流し切ってから後始末する
# =============================================================================

@test "run_electron_and_cleanup: logs filtered output, returns child status" {
	setup_logging
	cleanup_after_electron_exit() { log_message 'cleanup ran'; }
	local child="$TEST_TMP/fake-electron"
	printf '#!/usr/bin/env bash\necho hello\necho dup\necho dup\nexit 7\n' \
		> "$child"
	chmod +x "$child"
	export TMPDIR="$TEST_TMP/tmp"
	mkdir -p "$TMPDIR"
	run run_electron_and_cleanup "$child"
	[[ $status -eq 7 ]]
	grep -q '^hello$' "$log_file"
	grep -q 'last line repeated 1 more times' "$log_file"
	grep -q 'Electron exited with code: 7' "$log_file"
	grep -q 'cleanup ran' "$log_file"
	# 終了行を書く前に、出力をすべて読み切っておく必要がある
	[[ $(grep -n '^hello$' "$log_file" | cut -d: -f1) \
		-lt $(grep -n 'Electron exited with code' "$log_file" | cut -d: -f1) ]]
	# 処理の後にfifo用のディレクトリが削除される
	[[ -z $(find "$TMPDIR" -mindepth 1 -maxdepth 1 \
		-name 'claude-launcher.*') ]]
}

# =============================================================================
# ensure_portal_app_id_entry : WaylandのアプリID用にデスクトップエントリを用意する
# =============================================================================

#
# @brief portal連携のテスト用に、アプリIDと表示バックエンドを用意する
# @global portal_id (本関数で設定する) アプリID
# @global portal_entry (本関数で設定する) デスクトップエントリのパス
# @global is_wayland / use_x11_on_wayland (本関数で設定する) 表示バックエンドの状態
#
_portal_setup() {
	setup_logging
	portal_id='io.github.presire.claude-desktop-suse'
	portal_entry="$XDG_DATA_HOME/applications/$portal_id.desktop"
	is_wayland=true
	use_x11_on_wayland=false
}

#
# @brief GLibと同じ手順でExec行を解釈し、argv[0]を出力する
# @param $1 デスクトップエントリのファイル
# @param $2 Execを読むグループ名 (既定 Desktop Entry)
# @stdout 実行コマンドの先頭要素
# @note GLibのKeyFileは文字列のアンエスケープ、フィールドコードの展開
#       (%uを落として%%を%にする)、シェル風の引数分割を行う
#       python3のgi (GLib) が必要
#
_glib_exec_argv0() {
	local group="${2:-Desktop Entry}"
	python3 - "$1" "$group" <<'PY'
import sys
from gi.repository import GLib
kf = GLib.KeyFile()
kf.load_from_file(sys.argv[1], GLib.KeyFileFlags.NONE)
cmd = kf.get_string(sys.argv[2], 'Exec')
cmd = cmd.replace(' %u', '').replace('%%', '%')
ok, argv = GLib.shell_parse_argv(cmd)
print(argv[0])
PY
}

@test "ensure_portal_app_id_entry: writes a hidden alias on native Wayland and keeps it current" {
	_portal_setup
	ensure_portal_app_id_entry '/opt/My Apps/Claude 100%.AppImage' \
		"$portal_id" "$portal_id"
	[[ -f $portal_entry ]]
	grep -qxF 'Exec="/opt/My Apps/Claude 100%%.AppImage" %u' "$portal_entry"
	grep -qxF 'NoDisplay=true' "$portal_entry"
	grep -qxF 'MimeType=x-scheme-handler/claude;' "$portal_entry"
	grep -qxF "Icon=$portal_id" "$portal_entry"
	grep -qxF "$PORTAL_ENTRY_MARKER" "$portal_entry"
	grep -q 'Wrote portal app-id entry' "$log_file"

	# 自前のエイリアスは、XWaylandでもAppImageの移動に追従する
	use_x11_on_wayland=true
	ensure_portal_app_id_entry '/opt/new/Claude.AppImage' "$portal_id"
	grep -qxF 'Exec="/opt/new/Claude.AppImage" %u' "$portal_entry"
}

@test "_desktop_exec_quote: refuses a newline and GLib reads back \\ \" \` \$ and %" {
	run _desktop_exec_quote $'/opt/a\nb'
	[[ $status -ne 0 ]]
	_portal_setup
	ensure_portal_app_id_entry $'/opt/a\nb' "$portal_id" "$portal_id"
	[[ ! -e $portal_entry ]]

	python3 -c 'from gi.repository import GLib' 2>/dev/null \
		|| skip 'python3 gi (GLib) not available'
	local path
	for path in '/opt/a"b/Claude.AppImage' '/opt/$HOME/Claude.AppImage' \
		'/opt/back`tick`/Claude.AppImage' '/opt/back\slash/Claude.AppImage' \
		'/opt/My Apps/Claude 100%.AppImage'; do
		rm -f "$portal_entry"
		ensure_portal_app_id_entry "$path" "$portal_id" "$portal_id"
		[[ $(_glib_exec_argv0 "$portal_entry") == "$path" ]] \
			|| { echo "case: $path"; return 1; }
	done
}

@test "ensure_portal_app_id_entry: leaves a foreign entry in place, also beside a system entry" {
	_portal_setup
	mkdir -p "$XDG_DATA_HOME/applications"
	printf '[Desktop Entry]\nName=Mine\n' > "$portal_entry"
	ensure_portal_app_id_entry '/opt/Claude.AppImage' "$portal_id"
	grep -qxF 'Name=Mine' "$portal_entry"
	grep -q 'Left portal app-id entry' "$log_file"

	mkdir -p "$XDG_DATA_DIRS/applications"
	: > "$XDG_DATA_DIRS/applications/$portal_id.desktop"
	ensure_portal_app_id_entry '/opt/Claude.AppImage' "$portal_id"
	grep -qxF 'Name=Mine' "$portal_entry"
}

# =============================================================================
# heal_autostart_entry : 消えた起動先を指すautostartエントリを直す
# =============================================================================

#
# @brief autostart用のデスクトップエントリを書き出し、そのパスを出力する
# @param $1 Exec行に書くコマンド
# @stdout 書き出したエントリのパス
#
_autostart_entry_with() {
	local entry="$XDG_CONFIG_HOME/autostart/claude-desktop.desktop"
	mkdir -p "${entry%/*}"
	printf '%s\n' '[Desktop Entry]' 'Type=Application' \
		"Exec=$1" > "$entry"
	printf '%s' "$entry"
}

@test "heal_autostart_entry: repoints only a dead command and keeps the other lines" {
	local dead="$TEST_TMP/.mount_claudeGone/usr/bin/claude-desktop" entry
	entry=$(_autostart_entry_with "\"$dead\" --startup")
	printf '%s\n' 'Name=Claude' 'X-GNOME-Autostart-enabled=true' >> "$entry"
	log_file="$TEST_TMP/launcher.log"

	# ランチャーのパスが空 (展開して実行したAppImage等) なら書き換えない
	heal_autostart_entry ''
	grep -qxF "Exec=\"$dead\" --startup" "$entry"

	heal_autostart_entry '/opt/100%/Claude.AppImage'
	grep -qxF 'Exec="/opt/100%%/Claude.AppImage" --startup' "$entry"
	grep -qxF 'Type=Application' "$entry"
	grep -qxF 'Name=Claude' "$entry"
	grep -qxF 'X-GNOME-Autostart-enabled=true' "$entry"
	grep -qF 'Healed autostart Exec' "$log_file"

	# 起動できる別インストールのコマンドは変更しない (#949)
	local live="$TEST_TMP/usr/bin/claude-desktop"
	mkdir -p "${live%/*}"
	printf '#!/bin/sh\n' > "$live"
	chmod +x "$live"
	entry=$(_autostart_entry_with "\"$live\" %u")
	heal_autostart_entry '/opt/Claude.AppImage'
	grep -qxF "Exec=\"$live\" %u" "$entry"
	grep -qF 'still runs; leaving it' "$log_file"
}

# =============================================================================
# backup_user_config : 起動前に設定とCoworkストアの控えを世代管理する
# (Debianのテスト群から移植、SUSEは5世代を保持する)
# =============================================================================

#
# @brief バックアップの保存先パスを組み立てる
# @param $1 対象のファイル名
# @param $2 世代番号
# @stdout 保存先パス
# @note 保存先はキャッシュディレクトリの下に置く
#
_backup_slot() {
	echo "$XDG_CACHE_HOME/claude-desktop-suse/config-backups/$1.$2"
}

#
# @brief 指定した世代のバックアップの内容を出力する
# @param $1 対象のファイル名
# @param $2 世代番号
# @stdout バックアップの内容
#
_backup_body() {
	cat "$(_backup_slot "$1" "$2")"
}

#
# @brief 利用者のclaude_desktop_config.jsonを書き出す
# @param $1 書き出す内容
#
_write_user_config() {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	printf '%s' "$1" \
		> "$XDG_CONFIG_HOME/Claude/claude_desktop_config.json"
}

@test "backup_user_config: keeps five generations of changed files, including Cowork stores" {
	local store="$XDG_CONFIG_HOME/Claude/local-agent-mode-sessions"
	store="$store/acct-uuid/org-uuid"
	mkdir -p "$store"
	echo spaces > "$store/spaces.json"
	echo remote > "$store/remote-session-spaces.json"
	echo tasks > "$store/scheduled-tasks.json"
	echo other > "$store/history.json"

	setup_logging
	local i
	for i in {1..7}; do
		_write_user_config "{\"n\":$i}"
		backup_user_config
	done
	# 内容が変わらない起動では世代を進めない
	backup_user_config

	local name=claude_desktop_config.json
	[[ $(_backup_body "$name" 1) == '{"n":7}' ]]
	[[ $(_backup_body "$name" 2) == '{"n":6}' ]]
	[[ $(_backup_body "$name" 5) == '{"n":3}' ]]
	[[ ! -e "$(_backup_slot "$name" 6)" ]]

	local base='local-agent-mode-sessions__acct-uuid__org-uuid'
	[[ $(_backup_body "${base}__spaces.json" 1) == spaces ]]
	[[ $(_backup_body "${base}__remote-session-spaces.json" 1) == remote ]]
	[[ $(_backup_body "${base}__scheduled-tasks.json" 1) == tasks ]]
	[[ ! -e "$(_backup_slot "${base}__spaces.json" 2)" ]]
	[[ ! -e "$(_backup_slot spaces.json 1)" ]]
	[[ ! -e "$(_backup_slot "${base}__history.json" 1)" ]]
}

@test "backup_user_config: without cmp - unchanged config backs up once, a changed one rotates" {
	_write_user_config '{"mcpServers":{}}'
	setup_logging
	local saved_path=$PATH
	_path_without_cmp
	run command -v cmp
	[[ $status -ne 0 ]]

	local i
	for i in {1..3}; do
		run backup_user_config
		[[ $status -eq 0 ]]
		[[ $output != *'command not found'* ]]
	done
	[[ -f "$(_backup_slot claude_desktop_config.json 1)" ]]
	[[ ! -e "$(_backup_slot claude_desktop_config.json 2)" ]]

	_write_user_config '{"mcpServers":{"x":{}}}'
	run backup_user_config
	[[ $status -eq 0 ]]
	[[ $output != *'command not found'* ]]
	PATH=$saved_path

	[[ $(_backup_body claude_desktop_config.json 1) == '{"mcpServers":{"x":{}}}' ]]
	[[ $(_backup_body claude_desktop_config.json 2) == '{"mcpServers":{}}' ]]
	[[ $(grep -c 'Backed up' "$log_file") -eq 2 ]]
}

# =============================================================================
# heal_file_manager_entries : アプリ生成のNautilus/KDE項目をランチャーへ直す
# (上流のclaude-desktop-debian FM-1テスト群から移植、SUSEのelectron配置に合わせる)
# =============================================================================

# AppImageが終了後に残す、一時マウント内のelectron
FM_MOUNT='/tmp/.mount_claudeXYZ/usr/lib/node_modules/electron/dist/electron'

#
# @brief アプリ生成のNautilusスクリプトのパスを出力する
#
_fm_script() {
	printf '%s' "$XDG_DATA_HOME/nautilus/scripts/Send to Claude"
}

#
# @brief アプリ生成のKDEサービスメニューのパスを出力する
#
_fm_menu() {
	printf '%s' "$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.OpenInCode.desktop"
}

#
# @brief アプリ生成のSend to Claudeメニューのパスを出力する
#
_fm_send_menu() {
	printf '%s' "$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.SendTo.desktop"
}

#
# @brief ユーザーアイコンテーマ内のelectronアイコンのパスを出力する
#
_fm_icon() {
	printf '%s' "$XDG_DATA_HOME/icons/hicolor/256x256/apps/electron.png"
}

#
# @brief FM-1のテスト用にXDGのデータ領域と元アイコンを用意する
#
_fm_setup() {
	mkdir -p "$XDG_DATA_HOME" "$XDG_DATA_DIRS"
	printf 'png-data' > "$TEST_TMP/icon.png"
}

#
# @brief アプリが書く形のNautilusスクリプトを作る
# @param $1 スクリプトが起動するexecPath
#
_write_fm_script() {
	local exec="$1" q path
	path=$(_fm_script)
	mkdir -p "${path%/*}"
	q=$(_sh_single_quote "$exec")
	{
		printf '%s\n' '#!/bin/sh' '# X-Claude-Generated=true'
		printf '[ -x %s ] || exit 0\n' "$q"
		printf 'exec %s "claude://cowork/new?source=services"\n' "$q"
	} > "$path"
	chmod 700 "$path"
}

#
# @brief アプリが書く形のKDEサービスメニューを作る
# @param $1 TryExec/Execが起動するexecPath
# @param $2 Icon=の名前 (既定 electron)
#
_write_fm_menu() {
	local exec="$1" icon="${2:-electron}"
	local path quoted
	path=$(_fm_menu)
	mkdir -p "${path%/*}"
	quoted=$(_desktop_exec_quote "$exec")
	{
		printf '%s\n' '[Desktop Entry]' 'Type=Service'
		printf 'TryExec=%s\n' "$exec"
		printf '%s\n' 'MimeType=inode/directory;' 'X-KDE-Protocols=file' \
			'Actions=openInClaudeCode' \
			'X-KDE-ServiceTypes=KonqPopupMenu/Plugin' \
			'X-Claude-Generated=true' ''
		printf '%s\n' '[Desktop Action openInClaudeCode]' \
			'Name=Open in Claude Code'
		printf 'Icon=%s\n' "$icon"
		printf 'Exec=%s --os-entry=folder_verb %%f\n' "$quoted"
	} > "$path"
}

#
# @brief アプリが書く形のSend to Claude Nautilusスクリプトを作る
# @param $1 スクリプトが起動するexecPath
#
_write_fm_send_script() {
	local exec="$1" q path
	path=$(_fm_script)
	mkdir -p "${path%/*}"
	q=$(_sh_single_quote "$exec")
	{
		printf '%s\n' '#!/bin/sh' '# X-Claude-Generated=true'
		printf '[ -x %s ] || exit 0\n' "$q"
		printf '%s\n' 'q=""' 'for f in "$@"; do' \
			'  case "$f" in /*) ;; *) continue ;; esac' \
			'  [ -e "$f" ] || continue' \
			'  q="$q&file=$f"' 'done' '[ -n "$q" ] || exit 0'
		printf 'exec %s "claude://cowork/new?source=services$q"\n' "$q"
	} > "$path"
	chmod 700 "$path"
}

#
# @brief アプリが書く形のSend to Claudeサービスメニューを作る
# @param $1 メニューが参照するNautilusスクリプト
#
_write_fm_send_menu() {
	local script="$1" path quoted
	path=$(_fm_send_menu)
	mkdir -p "${path%/*}"
	quoted=$(_desktop_exec_quote "$script")
	{
		printf '%s\n' '[Desktop Entry]' 'Type=Service'
		printf 'TryExec=%s\n' "$script"
		printf '%s\n' 'MimeType=all/all;' 'X-KDE-Protocols=file' \
			'Actions=sendToClaude' \
			'X-KDE-ServiceTypes=KonqPopupMenu/Plugin' \
			'X-Claude-Generated=true' ''
		printf '%s\n' '[Desktop Action sendToClaude]' \
			'Name=Send to Claude'
		printf '%s\n' 'Icon=electron'
		printf 'Exec=%s %%F\n' "$quoted"
	} > "$path"
}

#
# @brief GLibでデスクトップエントリの文字列値を読む
# @param $1 デスクトップエントリのファイル
# @param $2 グループ名 (既定 Desktop Entry)
# @param $3 キー名 (既定 TryExec)
# @stdout アンエスケープされた値
# @note TryExecはExecではないためshell_parse_argvを通さず文字列として読む
#
_glib_key_string() {
	local group="${2:-Desktop Entry}" key="${3:-TryExec}"
	python3 - "$1" "$group" "$key" <<'PY'
import sys
from gi.repository import GLib
kf = GLib.KeyFile()
kf.load_from_file(sys.argv[1], GLib.KeyFileFlags.NONE)
print(kf.get_string(sys.argv[2], sys.argv[3]))
PY
}

@test "heal_file_manager_entries: rewrites a dead AppImage mount in Nautilus and Dolphin, once" {
	_fm_setup
	_write_fm_script "$FM_MOUNT"
	_write_fm_menu "$FM_MOUNT"
	_autostart_target_exists() { return 1; }
	local appimage="/opt/Bob's Apps/Claude 100%.AppImage"

	heal_file_manager_entries "$appimage" "$TEST_TMP/icon.png"

	grep -qF "[ -x '/opt/Bob'\\''s Apps/Claude 100%.AppImage' ] || exit 0" \
		"$(_fm_script)"
	[[ $(grep -cF "$FM_MOUNT" "$(_fm_script)") -eq 0 ]]
	grep -qxF "TryExec=$appimage" "$(_fm_menu)"
	grep -qxF "Exec=\"/opt/Bob's Apps/Claude 100%%.AppImage\" --os-entry=folder_verb %f" \
		"$(_fm_menu)"
	cmp -s "$TEST_TMP/icon.png" "$(_fm_icon)"

	local script_sum menu_sum
	script_sum=$(cksum < "$(_fm_script)")
	menu_sum=$(cksum < "$(_fm_menu)")
	log_file="$TEST_TMP/launcher.log"
	: > "$log_file"
	run heal_file_manager_entries "$appimage" "$TEST_TMP/icon.png"
	[[ $status -eq 0 ]]
	[[ $(cksum < "$(_fm_script)") == "$script_sum" ]]
	[[ $(cksum < "$(_fm_menu)") == "$menu_sum" ]]
	[[ ! -s $log_file ]]
}

@test "heal_file_manager_entries: two-level escaping round-trips special paths, SendTo included" {
	python3 -c 'from gi.repository import GLib' 2>/dev/null \
		|| skip 'python3 gi (GLib) not available'
	_fm_setup
	export XDG_DATA_HOME="$TEST_TMP/xdg a\"b\$c\\d"
	mkdir -p "$XDG_DATA_HOME"
	local old='/tmp/.mount_a"b$c`x\d/usr/lib/node_modules/electron/dist/electron'
	local new="$TEST_TMP/opt/a\"b/\$c\`x\\d/Claude.AppImage"
	local selected="$TEST_TMP/selected file"
	local record="$TEST_TMP/sendto.args"
	local script menu send
	script=$(_fm_script)
	menu=$(_fm_menu)
	send=$(_fm_send_menu)
	_write_fm_send_script "$old"
	_write_fm_menu "$old"
	_write_fm_send_menu "$script"
	_autostart_target_exists() { return 1; }
	mkdir -p "${new%/*}"
	{
		printf '%s\n' '#!/bin/sh'
		printf 'printf "%%s\\n" "$0" > %q\n' "$record"
		printf 'printf "%%s\\n" "$@" >> %q\n' "$record"
	} > "$new"
	chmod +x "$new"
	printf 'selected' > "$selected"

	heal_file_manager_entries "$new" ''

	[[ $(_glib_exec_argv0 "$menu" 'Desktop Action openInClaudeCode') == "$new" ]]
	[[ $(_glib_key_string "$menu" 'Desktop Entry' 'TryExec') == "$new" ]]
	[[ $(grep -cF "$old" "$menu") -eq 0 ]]
	[[ $(grep -cF "TryExec=$new" "$menu") -eq 0 ]]

	# SendToメニューはNautilusスクリプトを指したままにし、スクリプトの起動先を直す
	[[ $(_glib_key_string "$send" 'Desktop Entry' 'TryExec') == "$script" ]]
	[[ $(_glib_exec_argv0 "$send" 'Desktop Action sendToClaude') == "$script" ]]
	[[ $(grep -cF "TryExec=$script" "$send") -eq 0 ]]
	run "$script" "$selected"
	[[ $status -eq 0 ]]
	[[ $(sed -n '1p' "$record") == "$new" ]]
	[[ $(sed -n '2p' "$record") == 'claude://cowork/new?source=services&file='* ]]
}

@test "heal_file_manager_entries: rewrites the package's own Electron while it exists" {
	_fm_setup
	local own="$TEST_TMP/node_modules/electron/dist/electron"
	mkdir -p "${own%/*}"
	: > "$own"
	chmod 700 "$own"
	_write_fm_script "$own"
	_write_fm_menu "$own"
	_autostart_target_exists() { return 0; }

	heal_file_manager_entries '/usr/bin/claude-desktop' ''

	grep -qF "exec '/usr/bin/claude-desktop'" "$(_fm_script)"
	grep -qxF 'TryExec=/usr/bin/claude-desktop' "$(_fm_menu)"
}

@test "heal_file_manager_entries: leaves unmarked files, another live install and a user icon alone" {
	_fm_setup
	local script menu script_sum menu_sum
	script=$(_fm_script)
	mkdir -p "${script%/*}"
	printf '%s\n' '#!/bin/sh' 'exec /opt/user/tool' > "$script"
	menu=$(_fm_menu)
	mkdir -p "${menu%/*}"
	printf '%s\n' '[Desktop Entry]' 'Type=Service' \
		'TryExec=/opt/other/electron' 'Exec=/opt/other/electron %f' > "$menu"
	script_sum=$(cksum < "$script")
	menu_sum=$(cksum < "$menu")

	heal_file_manager_entries '/usr/bin/claude-desktop' \
		"$TEST_TMP/icon.png"

	[[ $(cksum < "$script") == "$script_sum" ]]
	[[ $(cksum < "$menu") == "$menu_sum" ]]
	[[ ! -e $(_fm_icon) ]]

	# 別インストールの起動できるAppImageを指す項目と、利用者が用意した同名のアイコン
	local own="$TEST_TMP/node_modules/electron/dist/electron"
	mkdir -p "${own%/*}"
	: > "$own"
	chmod 700 "$own"
	local other='/tmp/.mount_claudeOther/usr/lib/node_modules/electron/dist/electron'
	_write_fm_script "$other"
	_write_fm_menu "$other"
	_autostart_target_exists() { [[ $1 == "$other" ]]; }
	script_sum=$(cksum < "$script")
	menu_sum=$(cksum < "$menu")
	local icon
	icon=$(_fm_icon)
	mkdir -p "${icon%/*}"
	printf 'user-icon' > "$icon"

	heal_file_manager_entries '/usr/bin/claude-desktop' \
		"$TEST_TMP/icon.png"

	[[ $(cksum < "$script") == "$script_sum" ]]
	[[ $(cksum < "$menu") == "$menu_sum" ]]
	[[ $(< "$icon") == 'user-icon' ]]

	# システム側に同名のアイコンがあっても、利用者のアイコンは削除しない
	mkdir -p "$XDG_DATA_DIRS/icons/hicolor/16x16/apps"
	printf 'system-icon' \
		> "$XDG_DATA_DIRS/icons/hicolor/16x16/apps/electron.png"
	heal_file_manager_entries '/usr/bin/claude-desktop' \
		"$TEST_TMP/icon.png"
	[[ $(< "$icon") == 'user-icon' ]]
}

@test "heal_file_manager_entries: refuses an Icon name that escapes the icon directory" {
	_fm_setup
	_write_fm_menu "$FM_MOUNT" '../../../../tmp/evil'
	_autostart_target_exists() { return 1; }

	heal_file_manager_entries '/opt/Claude.AppImage' \
		"$TEST_TMP/icon.png"

	[[ ! -e "$XDG_DATA_HOME/tmp/evil.png" ]]
	[[ ! -e $(_fm_icon) ]]
}
