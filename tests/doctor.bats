#!/usr/bin/env bats
# shellcheck disable=SC2329  # BATSの@testブロックはモック関数を間接的に呼び出すため
# shellcheck disable=SC2030,SC2031  # @testごとにサブシェルで動くため、環境変数の変更は意図したもの
#
# @file doctor.bats
# @brief scripts/doctor.shの診断用ヘルパーを確認する
#
# 対象は _cowork_pkg_hint、_doctor_check_im_modules、_doctor_check_recent_crashes、
# _doctor_check_tray_icon などの診断ヘルパーで、判定結果と利用者向けの文言が
# 期待どおりになるかを固定する
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"

#
# @brief launcher-common.shから_ascii_lowerだけを抜き出して読み込む
# @note doctor.sh単体読み込みでは定義されないため、実物をそのまま使う
#
_load_ascii_lower() {
	local common="$SCRIPT_DIR/../scripts/launcher-common.sh"
	local extracted="$TEST_TMP/ascii-lower.sh"
	sed -n '/^_ascii_lower()/,/^}/p' "$common" > "$extracted"
	[[ -s $extracted ]]
	# shellcheck source=/dev/null
	source "$extracted"
	declare -F _ascii_lower > /dev/null
}

#
# @brief テストごとに分離した環境を用意し、doctor.shを読み込んで共通のスタブを置く
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP

	export HOME="$TEST_TMP/home"
	export XDG_CACHE_HOME="$TEST_TMP/cache"
	export XDG_CONFIG_HOME="$TEST_TMP/config"
	export XDG_DATA_HOME="$TEST_TMP/data"
	export XDG_DATA_DIRS="$TEST_TMP/data-dirs"
	mkdir -p "$HOME" "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME" \
		"$XDG_DATA_HOME" "$XDG_DATA_DIRS"

	# ホスト側の状態がテストに漏れないよう入力と表示の環境変数を消す
	unset DISPLAY
	unset WAYLAND_DISPLAY
	unset XDG_SESSION_TYPE
	unset GTK_IM_MODULE
	# doctor.shとその診断が呼ぶlauncher-common.shが読む利用者向けの設定
	unset CLAUDE_DISABLE_GPU
	unset CLAUDE_DOCTOR_REGISTRY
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
	unset _COWORK_VFSD_PATHS
	unset _DOCTOR_DEV_ROOT
	unset _DOCTOR_ETC_ROOT
	unset _DOCTOR_SECRET_BACKEND

	# ホスト側のusernsのsysctlと検査結果がAppImageのサンドボックス判定に
	# 入らないよう (#884)、サンドボックスを起動できるホストを既定とする
	export _CLAUDE_USERNS_MAX="$TEST_TMP/userns-max"
	export _CLAUDE_USERNS_CLONE="$TEST_TMP/userns-clone"
	export _CLAUDE_USERNS_AA="$TEST_TMP/userns-aa"
	echo 63432 > "$_CLAUDE_USERNS_MAX"
	echo 1 > "$_CLAUDE_USERNS_CLONE"
	echo 0 > "$_CLAUDE_USERNS_AA"
	mkdir -p "$TEST_TMP/bin"
	export _CLAUDE_UNSHARE="$TEST_TMP/bin/unshare"
	printf '#!/usr/bin/env bash\nexit 0\n' > "$_CLAUDE_UNSHARE"
	chmod +x "$_CLAUDE_UNSHARE"

	# shellcheck source=scripts/doctor.sh
	source "$SCRIPT_DIR/../scripts/doctor.sh"
	_load_ascii_lower

	_doctor_colors
	_doctor_failures=0

	# _pkg_installedは既定で「不明」(rc=2) を返す
	# パッケージ確認の分岐を試すテスト以外ではスタブを用意しなくて済むようにするため
	# インストール済み(rc=0) や未インストール(rc=1) にする場合はテスト内で上書きする
	# shellcheck disable=SC2317 # テスト用のスタブは読み込んだdoctor.shのヘルパーから間接的に呼び出されるため
	_pkg_installed() { return 2; }
	# shellcheck disable=SC2317 # テスト用のスタブは読み込んだdoctor.shのヘルパーから間接的に呼び出されるため
	_detect_password_store() { echo 'basic'; }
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
# @brief getconfの代替をPATHに置く
# @param $1 getconfが返す値 (空ならgetconfが失敗する状況を作る)
#
_install_getconf_shim() {
	mkdir -p "$TEST_TMP/bin"
	local value="$1"
	if [[ -z $value ]]; then
		cat > "$TEST_TMP/bin/getconf" <<'SHIM'
#!/usr/bin/env bash
exit 1
SHIM
	else
		cat > "$TEST_TMP/bin/getconf" <<SHIM
#!/usr/bin/env bash
echo ${value}
SHIM
	fi
	chmod +x "$TEST_TMP/bin/getconf"
	export PATH="$TEST_TMP/bin:$PATH"
}

#
# @brief dfの代替をPATHに置く
# @param $1 dfのType列として返すファイルシステム種別 (空ならdfが失敗する状況を作る)
#
_install_df_shim() {
	mkdir -p "$TEST_TMP/bin"
	local fstype="$1"
	if [[ -z $fstype ]]; then
		cat > "$TEST_TMP/bin/df" <<'SHIM'
#!/usr/bin/env bash
exit 1
SHIM
	else
		cat > "$TEST_TMP/bin/df" <<SHIM
#!/usr/bin/env bash
cat <<'OUT'
Type
${fstype}
OUT
SHIM
	fi
	chmod +x "$TEST_TMP/bin/df"
	export PATH="$TEST_TMP/bin:$PATH"
}

#
# @brief gtk-query-immodules-3.0が無い状態を作り、immodulesキャッシュの確認を飛ばす
#
# キャッシュの分岐自体を試さないテストでも、手前の判定を抜けてこの確認まで
# 到達してしまうため、ここで確実に飛ばす
# command -vはbash関数も見つけてしまうため、スタブ関数を消すだけでは足りず
# command自体を上書きしている
#
_skip_gtk_query() {
	command() {
		if [[ $1 == '-v' && $2 == gtk-query-immodules-3.0* ]]; then
			return 1
		fi
		builtin command "$@"
	}
}

# =============================================================================
# _cowork_pkg_hint : ibus-gtk3への対応付け (#550)
# =============================================================================

@test "_cowork_pkg_hint: opensuse and sles map ibus-gtk3 to ibus-gtk3 via zypper" {
	local distro result
	for distro in opensuse sles; do
		result=$(_cowork_pkg_hint "$distro" ibus-gtk3)
		[[ $result == "sudo zypper install ibus-gtk3" ]] \
			|| { echo "case: $distro"; return 1; }
	done
}

# =============================================================================
# _doctor_check_im_modules : CLAUDE_GTK_IM_MODULEによる上書きの表示
# =============================================================================

@test "_doctor_check_im_modules: emits override line when CLAUDE_GTK_IM_MODULE set" {
	# CLAUDE_GTK_IM_MODULEが設定されているとactive_imが空にならず、
	# キャッシュの確認まで進んでしまうため、このテストでは確認を飛ばす
	_skip_gtk_query

	CLAUDE_GTK_IM_MODULE='xim'
	run _doctor_check_im_modules opensuse
	[[ $output == *'CLAUDE_GTK_IM_MODULE=xim'* ]]
	[[ $output == *'overrides GTK_IM_MODULE for Electron'* ]]
}

@test "_doctor_check_im_modules: no override line when CLAUDE_GTK_IM_MODULE unset" {
	run _doctor_check_im_modules opensuse
	[[ $output != *'CLAUDE_GTK_IM_MODULE'* ]]
}

# =============================================================================
# _doctor_check_im_modules : WaylandとIBusが揃ったときの案内
# =============================================================================

@test "_doctor_check_im_modules: emits XWayland note when wayland session and CLAUDE_USE_WAYLAND unset" {
	XDG_SESSION_TYPE='wayland'
	# CLAUDE_USE_WAYLANDは意図的に設定しない
	run _doctor_check_im_modules opensuse
	[[ $output == *'XWayland'* ]]
	[[ $output == *'CLAUDE_USE_WAYLAND=1'* ]]
	[[ $output == *'XDG GlobalShortcuts'* ]]
	[[ $output == *'compositor'* ]]
	[[ $output != *'loses global hotkeys'* ]]
}

@test "_doctor_check_im_modules: no XWayland note when CLAUDE_USE_WAYLAND=1" {
	XDG_SESSION_TYPE='wayland'
	CLAUDE_USE_WAYLAND='1'
	run _doctor_check_im_modules opensuse
	[[ $output != *'XWayland'* ]]
}

@test "_doctor_check_im_modules: no XWayland note on X11 session" {
	XDG_SESSION_TYPE='x11'
	run _doctor_check_im_modules opensuse
	[[ $output != *'XWayland'* ]]
}

# =============================================================================
# _doctor_check_im_modules : ibus-gtk3パッケージの確認
# =============================================================================

@test "_doctor_check_im_modules: warns when ibus selected but ibus-gtk3 missing" {
	# パッケージが無いと確定する応答 (rc=1)
	# shellcheck disable=SC2317 # テスト用のスタブは_doctor_check_im_modulesから間接的に呼び出されるため
	_pkg_installed() { return 1; }

	GTK_IM_MODULE='ibus'
	run _doctor_check_im_modules opensuse
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'ibus-gtk3 is not installed'* ]]
	[[ $output == *'sudo zypper install ibus-gtk3'* ]]
}

@test "_doctor_check_im_modules: no warning when ibus selected and ibus-gtk3 present" {
	# パッケージがあり (rc=0)、キャッシュにもibusが載っている状態
	# shellcheck disable=SC2317 # テスト用のスタブは_doctor_check_im_modulesから間接的に呼び出されるため
	_pkg_installed() { return 0; }
	# shellcheck disable=SC2317 # commandの代替はcommand -vと検証対象のヘルパーから間接的に呼び出されるため
	gtk-query-immodules-3.0-64() {
		echo '"ibus" "IBus" "ibus" "/usr/share/locale" "*"'
	}
	export -f gtk-query-immodules-3.0-64

	GTK_IM_MODULE='ibus'
	run _doctor_check_im_modules opensuse
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_im_modules: no package warning when active module isn't ibus" {
	# ibus-gtk3が無い (rc=1) と答えても、GTK_IM_MODULEがibusでなければ
	# パッケージの確認自体を行わない
	# shellcheck disable=SC2317 # テスト用のスタブは_doctor_check_im_modulesから間接的に呼び出されるため
	_pkg_installed() { return 1; }
	_skip_gtk_query

	GTK_IM_MODULE='xim'
	run _doctor_check_im_modules opensuse
	[[ $output != *'ibus-gtk3'* ]]
}

@test "_doctor_check_im_modules: no package warning on unsupported distro (rc=2)" {
	# _pkg_installedは既定のまま (rc=2)
	# ibusが選ばれていても警告は出さない
	_skip_gtk_query

	GTK_IM_MODULE='ibus'
	run _doctor_check_im_modules unknown
	[[ $output != *'[WARN]'* ]]
}

# =============================================================================
# _doctor_check_im_modules : immodulesキャッシュの確認
# =============================================================================

@test "_doctor_check_im_modules: warns when GTK_IM_MODULE not in immodules cache" {
	# gtk-query-immodules-3.0-64はximだけを返し、fcitxは載っていない状態
	# shellcheck disable=SC2317 # commandの代替は検証対象のヘルパーから間接的に呼び出されるため
	gtk-query-immodules-3.0-64() {
		echo '"xim" "X Input Method" "gtk30" "/usr/share/locale" "*"'
	}
	export -f gtk-query-immodules-3.0-64

	GTK_IM_MODULE='fcitx'
	run _doctor_check_im_modules opensuse
	[[ $output == *'[WARN]'* ]]
	[[ $output == *"'fcitx' not listed"* ]]
	[[ $output == *'sudo gtk-query-immodules-3.0-64 --update-cache'* ]]
}

@test "_doctor_check_im_modules: uses the unsuffixed command when -64 is missing" {
	# shellcheck disable=SC2317 # commandの代替は検証対象のヘルパーから間接的に呼び出されるため
	command() {
		[[ $1 == '-v' && $2 == 'gtk-query-immodules-3.0-64' ]] && return 1
		builtin command "$@"
	}
	# shellcheck disable=SC2317 # 同上
	gtk-query-immodules-3.0() {
		echo '"xim" "X Input Method" "gtk30" "/usr/share/locale" "*"'
	}

	GTK_IM_MODULE='fcitx'
	run _doctor_check_im_modules opensuse
	[[ $output == *'sudo gtk-query-immodules-3.0 --update-cache'* ]]
}

@test "_doctor_check_im_modules: no warning when active module is in cache" {
	# shellcheck disable=SC2317 # commandの代替は検証対象のヘルパーから間接的に呼び出されるため
	gtk-query-immodules-3.0-64() {
		echo '"xim" "X Input Method" "gtk30" "/usr/share/locale" "*"'
	}
	export -f gtk-query-immodules-3.0-64

	GTK_IM_MODULE='xim'
	run _doctor_check_im_modules opensuse
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_im_modules: skips cache check when gtk-query-immodules-3.0 missing" {
	_skip_gtk_query

	GTK_IM_MODULE='fcitx'
	run _doctor_check_im_modules opensuse
	[[ $output != *'[WARN]'* ]]
	[[ $output != *'cache may be stale'* ]]
}

@test "_doctor_check_im_modules: CLAUDE_GTK_IM_MODULE takes precedence as active module" {
	# キャッシュに載っているのはximだけで、ibusは載っていない
	# CLAUDE_GTK_IM_MODULE=ximがGTK_IM_MODULE=ibusより優先されるため、
	# キャッシュの警告は出ない
	# shellcheck disable=SC2317 # commandの代替は検証対象のヘルパーから間接的に呼び出されるため
	gtk-query-immodules-3.0-64() {
		echo '"xim" "X Input Method" "gtk30" "/usr/share/locale" "*"'
	}
	export -f gtk-query-immodules-3.0-64

	GTK_IM_MODULE='ibus'
	CLAUDE_GTK_IM_MODULE='xim'
	run _doctor_check_im_modules opensuse
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_im_modules: no checks fire when no IM module selected" {
	# GTK_IM_MODULEもCLAUDE_GTK_IM_MODULEも未設定の場合は、
	# パッケージの確認よりも前に何もせず戻る
	run _doctor_check_im_modules opensuse
	[[ $output != *'[WARN]'* ]]
	[[ $output != *'ibus-gtk3'* ]]
}

@test "_doctor_check_password_store: output contains 'Password store:' with a valid backend" {
	run _doctor_check_password_store
	[[ $status -eq 0 ]]
	[[ $output == *'[PASS]'* ]]
	[[ $output == *'Password store:'* ]]
	[[ $output == *'basic'* ]]
}

@test "_doctor_check_filename_limit: silent when NAME_MAX >= 200" {
	_install_getconf_shim '255'
	run _doctor_check_filename_limit
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_filename_limit: silent on non-numeric getconf output" {
	_install_getconf_shim 'undefined'
	run _doctor_check_filename_limit
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_filename_limit: silent when getconf fails" {
	_install_getconf_shim ''
	run _doctor_check_filename_limit
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_filename_limit: warns below 200 and adds eCryptfs hint only on ecryptfs" {
	local saved_path="$PATH" label fstype
	for label in ext4 ecryptfs df-failure; do
		case $label in
			ext4) fstype='ext4' ;;
			ecryptfs) fstype='ecryptfs' ;;
			*) fstype='' ;;
		esac
		export PATH="$saved_path"
		_install_getconf_shim '143'
		_install_df_shim "$fstype"
		_doctor_failures=0
		run _doctor_check_filename_limit
		[[ $status -eq 0 ]] || { echo "case: $label"; return 1; }
		[[ $output == *'[WARN]'* ]] || { echo "case: $label"; return 1; }
		[[ $output == *'NAME_MAX=143'* ]] || { echo "case: $label"; return 1; }
		[[ $output == *'#590'* ]] || { echo "case: $label"; return 1; }
		if [[ $label == 'ecryptfs' ]]; then
			[[ $output == *'eCryptfs'* && $output == *'LUKS'* ]] \
				|| { echo "case: $label"; return 1; }
		else
			[[ $output != *'eCryptfs'* && $output != *'LUKS'* ]] \
				|| { echo "case: $label"; return 1; }
		fi
	done
	export PATH="$saved_path"
}

# =============================================================================
# _doctor_check_recent_crashes : GPUのFATALで終わった回数の集計 (#583)
# =============================================================================

#
# @brief coredumpctlの代替をPATHに置き、渡した一覧出力をそのまま返させる
# @param $1 coredumpctlのlist風の複数行出力 (見出し行と各エントリ行)
# @note shimは引数を無視する
# テストでは絞り込みの書式を確認しないため
#
_install_coredumpctl_shim() {
	mkdir -p "$TEST_TMP/bin"
	cat > "$TEST_TMP/bin/coredumpctl" <<SHIM
#!/usr/bin/env bash
cat <<'OUT'
$1
OUT
SHIM
	chmod +x "$TEST_TMP/bin/coredumpctl"
	export PATH="$TEST_TMP/bin:$PATH"
}

@test "_doctor_check_recent_crashes: no coredumpctl on PATH — silent" {
	# coredumpctlをPATHから外して、ヘルパーが早期に戻る状況を作る
	# 戻す前にPATHを復元しておかないと、teardownのrmが動かなくなる
	local saved_path="$PATH"
	export PATH="/no-such-dir-for-test"
	run _doctor_check_recent_crashes \
		'/usr/lib/claude-desktop/node_modules/electron/dist/electron'
	export PATH="$saved_path"
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_recent_crashes: zero crashes — silent" {
	# 出力は見出し行だけで、エントリ行が無い状態
	_install_coredumpctl_shim 'TIME PID UID GID SIG COREFILE EXE SIZE'
	run _doctor_check_recent_crashes \
		'/usr/lib/claude-desktop/node_modules/electron/dist/electron'
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_recent_crashes: 1 crash — info line, no warn" {
	_install_coredumpctl_shim 'TIME PID UID GID SIG COREFILE EXE SIZE
Wed 2026-05-06 08:00:21 EDT 130375 1000 1000 SIGTRAP present /usr/lib/claude-desktop/node_modules/electron/dist/electron 21.6M'
	run _doctor_check_recent_crashes \
		'/usr/lib/claude-desktop/node_modules/electron/dist/electron'
	[[ $status -eq 0 ]]
	[[ $output == *'Recent Electron crashes: 1'* ]]
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_recent_crashes: 3+ crashes — warn + #583 pointer" {
	_install_coredumpctl_shim 'TIME PID UID GID SIG COREFILE EXE SIZE
Wed 2026-05-06 08:00:21 EDT 130375 1000 1000 SIGTRAP present /usr/lib/claude-desktop/node_modules/electron/dist/electron 21.6M
Mon 2026-05-04 07:44:48 EDT 930532 1000 1000 SIGTRAP present /usr/lib/claude-desktop/node_modules/electron/dist/electron 22.8M
Sun 2026-05-03 14:34:10 EDT 567221 1000 1000 SIGTRAP present /usr/lib/claude-desktop/node_modules/electron/dist/electron 12.4M'
	run _doctor_check_recent_crashes \
		'/usr/lib/claude-desktop/node_modules/electron/dist/electron'
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'Recent Electron crashes: 3'* ]]
	[[ $output == *'CLAUDE_DISABLE_GPU=1'* ]]
	[[ $output == *'/issues/583'* ]]
}

@test "_doctor_check_recent_crashes: path mismatch falls back with footnote" {
	# 落ちたのは別のElectronアプリ (例 : Slack) のバイナリが3件
	# 呼び出し側が渡すのはclaude-desktop側のパスなので一致しないため、
	# ヘルパーは全体の件数に切り替え、その件数が他のアプリの分を
	# 含む可能性がある旨を注記として添える
	_install_coredumpctl_shim 'TIME PID UID GID SIG COREFILE EXE SIZE
Wed 2026-05-06 09:00:00 EDT 200001 1000 1000 SIGSEGV present /usr/lib/slack/electron 30M
Wed 2026-05-05 09:00:00 EDT 200002 1000 1000 SIGSEGV present /usr/lib/slack/electron 30M
Wed 2026-05-04 09:00:00 EDT 200003 1000 1000 SIGSEGV present /usr/lib/slack/electron 30M'
	run _doctor_check_recent_crashes \
		'/usr/lib/claude-desktop/node_modules/electron/dist/electron'
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'may be from other Electron apps'* ]]
}

@test "_doctor_check_recent_crashes: empty electron_path falls back" {
	_install_coredumpctl_shim 'TIME PID UID GID SIG COREFILE EXE SIZE
Wed 2026-05-06 08:00:21 EDT 130375 1000 1000 SIGTRAP present /usr/lib/claude-desktop/node_modules/electron/dist/electron 21.6M'
	# 呼び出し側がelectron_pathを渡さない場合も、絞り込まずに
	# 全体の件数で情報行を出す
	run _doctor_check_recent_crashes ''
	[[ $status -eq 0 ]]
	[[ $output == *'Recent Electron crashes: 1'* ]]
	[[ $output == *'may be from other Electron apps'* ]]
}

#
# @brief ランチャーの判定関数を使うテスト向けにlauncher-common.shを読み込む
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
}

@test "_doctor_check_pkg_version: appimage reads X-AppImage-Version" {
	local appdir="$TEST_TMP/appdir"
	mkdir -p "$appdir/usr/lib/node_modules/electron/dist"
	printf '[Desktop Entry]\nName=Claude\nX-AppImage-Version=1.2.3\n' \
		> "$appdir/io.github.presire.claude-desktop-suse.desktop"
	run _doctor_check_pkg_version \
		"$appdir/usr/lib/node_modules/electron/dist/electron" 'appimage'
	[[ $status -eq 0 ]]
	[[ $output == *'Installed version: 1.2.3 (AppImage)'* ]]
	[[ $output != *'rpm'* ]]
}

@test "_doctor_check_pkg_version: appimage without version stamp is info only" {
	local appdir="$TEST_TMP/appdir"
	mkdir -p "$appdir/usr/lib/node_modules/electron/dist"
	run _doctor_check_pkg_version \
		"$appdir/usr/lib/node_modules/electron/dist/electron" 'appimage'
	[[ $status -eq 0 ]]
	[[ $output == *'Installed version: unknown'* ]]
	[[ $output != *'[WARN]'* && $output != *'[FAIL]'* ]]
}

@test "_doctor_check_chrome_sandbox: appimage is informational, never FAIL" {
	run _doctor_check_chrome_sandbox "$TEST_TMP/missing/electron" 'appimage'
	[[ $status -eq 0 ]]
	[[ $output == *'Chrome sandbox: not used'* ]]
	[[ $output != *'sudo'* ]]
	[[ $output != *'[FAIL]'* ]]
}

@test "_doctor_check_chrome_sandbox: rpm reports a missing helper" {
	run _doctor_check_chrome_sandbox "$TEST_TMP/dist/electron" 'rpm'
	[[ $status -eq 0 ]]
	[[ $output == *"Chrome sandbox not found at $TEST_TMP/dist/chrome-sandbox"* ]]
}

@test "_doctor_check_singleton_lock: regular file is reported, not 'no lock'" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	: > "$XDG_CONFIG_HOME/Claude/SingletonLock"
	run _doctor_check_singleton_lock "$XDG_CONFIG_HOME/Claude"
	[[ $output == *'present but not a symlink'* ]]
	[[ $output != *'no lock file'* ]]
}

@test "_doctor_check_singleton_lock: dead PID is stale" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	ln -s 'myhost-999999999' "$XDG_CONFIG_HOME/Claude/SingletonLock"
	run _doctor_check_singleton_lock "$XDG_CONFIG_HOME/Claude"
	[[ $output == *'stale lock found'* ]]
	[[ $output == *'is not running'* ]]
}

@test "_doctor_check_singleton_lock: unrecognized live holder is not called stale" {
	_source_launcher_common
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	ln -s "myhost-$$" "$XDG_CONFIG_HOME/Claude/SingletonLock"
	run _doctor_check_singleton_lock "$XDG_CONFIG_HOME/Claude"
	[[ $output == *'not recognized as Claude Desktop'* ]]
	[[ $output != *'stale lock found'* ]]
	[[ $output != *'Fix: rm'* ]]
	[[ $output != *'[FAIL]'* ]]
}

@test "_doctor_check_device_registry: silent without a registry file" {
	run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_device_registry: none row is INFO, never warn/fail, never echoes ids" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	local registry="$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	printf '{"acct-secret-id":"none:1761200000000"}' > "$registry"
	local before
	before=$(sha256sum "$registry")
	_doctor_check_device_registry "$XDG_CONFIG_HOME/Claude" > "$TEST_TMP/out"
	[[ $(< "$TEST_TMP/out") == *'Device registry: not registered'* ]]
	[[ $(< "$TEST_TMP/out") != *'acct-secret-id'* ]]
	[[ $(< "$TEST_TMP/out") != *'[WARN]'* && $(< "$TEST_TMP/out") != *'[FAIL]'* ]]
	[[ $_doctor_failures -eq 0 ]]
	[[ $(sha256sum "$registry") == "$before" ]]
}

@test "_doctor_check_device_registry: pk1 row reports registered" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	printf '{"a":"pk1:%064d:row"}' 0 \
		> "$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
	[[ $output == *'Device registry: registered'* ]]
	[[ $output != *'not registered'* ]]
}

@test "_doctor_check_device_registry: pku1 row reports unconfirmed" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	printf '{"a":"pku1:1761200000000:%064d:row"}' 0 \
		> "$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
	[[ $output == *'not yet confirmed'* ]]
}

# =============================================================================
# _doctor_check_device_registry : keylessの行対 (Debian #780 / #976)
#
# 上流7.37095.0のbYa()と同じく、トップレベルの
# "keyless:<UUID>":"kl1:<UUID>"の対だけをローカル登録記録として扱う
# 片方だけの行、別のキーの下のkl1、入れ子の行は数えない
# =============================================================================

@test "_doctor_check_device_registry: keyless pair reports a local record only" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	local uuid='a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
	printf '{"keyless:%s":"kl1:%s"}' "$uuid" "$uuid" \
		> "$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
	[[ $status -eq 0 ]]
	[[ $output == *'Device registry: local registration record present (keyless)'* ]]
	[[ $output != *'Device registry: registered'* ]]
	[[ $output != *'not registered'* ]]
	[[ $output != *'TPM'* ]]
	[[ $output != *'hardware'* ]]
	[[ $output != *'confirmed'* ]]
	[[ $output != *'[FAIL]'* ]]
}

@test "_doctor_check_device_registry: keyless pair wins over a stale none row" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	local uuid='a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
	printf '{"acct-secret-id":"none:1761200000000","keyless:%s":"kl1:%s"}' \
		"$uuid" "$uuid" > "$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
	[[ $output == *'local registration record present (keyless)'* ]]
	[[ $output != *'not registered'* ]]
}

@test "_doctor_check_device_registry: keyless pair wins over an unconfirmed pku1 row" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	local uuid='a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
	printf '{"acct-1":"pku1:1761200000000:%064d:row","keyless:%s":"kl1:%s"}' \
		0 "$uuid" "$uuid" > "$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
	[[ $output == *'local registration record present (keyless)'* ]]
	[[ $output != *'not yet confirmed'* ]]
}

@test "_doctor_check_device_registry: pk1 wins over keyless and none rows" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	local uuid='a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
	printf '{"a":"pk1:fp:row","b":"none:1","keyless:%s":"kl1:%s"}' \
		"$uuid" "$uuid" > "$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
	[[ $output == *'Device registry: registered (device key present)'* ]]
	[[ $output != *'keyless'* ]]
}

@test "_doctor_check_device_registry: malformed keyless rows are not records" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	local registry="$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	local uuid='a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
	local -a labels=(
		'orphaned-non-kl1-value'
		'value-not-kl1'
		'kl1-under-non-keyless-key'
		'nested-keyless-pair'
		'uppercase-key'
		'uppercase-value'
	)
	local -a fixtures=(
		"{\"keyless:$uuid\":\"kl1:not-a-uuid\"}"
		"{\"keyless:$uuid\":\"none:123\"}"
		"{\"acct-123\":\"kl1:$uuid\"}"
		"{\"outer\":{\"keyless:$uuid\":\"kl1:$uuid\"}}"
		"{\"keyless:${uuid^^}\":\"kl1:$uuid\"}"
		"{\"keyless:$uuid\":\"kl1:${uuid^^}\"}"
	)
	local i label
	for i in "${!labels[@]}"; do
		label=${labels[$i]}
		printf '%s' "${fixtures[$i]}" > "$registry"
		run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
		[[ $status -eq 0 ]] || { echo "case: $label"; return 1; }
		[[ $output != *'registration'* ]] || { echo "case: $label"; return 1; }
		[[ $output != *'Device registry: registered'* ]] \
			|| { echo "case: $label"; return 1; }
		[[ $output != *'[FAIL]'* ]] || { echo "case: $label"; return 1; }
	done
}

@test "_doctor_check_device_registry: a UUID with a trailing newline is not a keyless record" {
	command -v python3 >/dev/null 2>&1 \
		|| command -v node >/dev/null 2>&1 \
		|| skip 'python3 and node are not available'
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	local registry="$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	local uuid='a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
	local saved_path="$PATH"

	# python3の正規表現の"$"は末尾の改行の手前でも一致するため、
	# fullmatchと\A...\Zでキー側と値側のどちらも拒否する
	if command -v python3 >/dev/null 2>&1; then
		printf '{"keyless:%s\\n":"kl1:%s"}' "$uuid" "$uuid" > "$registry"
		run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
		[[ $status -eq 0 ]]
		[[ $output != *'cannot verify'* ]]
		[[ $output != *'registration'* ]]
		[[ $output != *'Device registry: registered'* ]]
		printf '{"keyless:%s":"kl1:%s\\n"}' "$uuid" "$uuid" > "$registry"
		run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
		[[ $status -eq 0 ]]
		[[ $output != *'cannot verify'* ]]
		[[ $output != *'registration'* ]]
		[[ $output != *'Device registry: registered'* ]]
	fi

	# python3をPATHから隠し、nodeの経路でも同じ行を拒否する
	if command -v node >/dev/null 2>&1; then
		local node_bin
		node_bin=$(command -v node)
		mkdir -p "$TEST_TMP/node-only"
		ln -s "$node_bin" "$TEST_TMP/node-only/node"
		printf '{"keyless:%s\\n":"kl1:%s"}' "$uuid" "$uuid" > "$registry"
		export PATH="$TEST_TMP/node-only"
		run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
		export PATH="$saved_path"
		[[ $status -eq 0 ]]
		[[ $output != *'cannot verify'* ]]
		[[ $output != *'registration'* ]]
		[[ $output != *'Device registry: registered'* ]]
		printf '{"keyless:%s":"kl1:%s\\n"}' "$uuid" "$uuid" > "$registry"
		export PATH="$TEST_TMP/node-only"
		run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
		export PATH="$saved_path"
		[[ $status -eq 0 ]]
		[[ $output != *'cannot verify'* ]]
		[[ $output != *'registration'* ]]
		[[ $output != *'Device registry: registered'* ]]
	fi
	[[ $output != *'[FAIL]'* ]]
}

@test "_doctor_check_device_registry: parser-less fallback never reports a nested pk1 as registered" {
	mkdir -p "$XDG_CONFIG_HOME/Claude" "$TEST_TMP/no-json-parser"
	printf '{"outer":{"inner":"pk1:%064d:row"}}' 0 \
		> "$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	local saved_path="$PATH"
	export PATH="$TEST_TMP/no-json-parser"
	run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
	export PATH="$saved_path"
	[[ $status -eq 0 ]]
	[[ $output == *'cannot verify'* ]]
	[[ $output != *'Device registry: registered'* ]]
	[[ $output != *'[FAIL]'* ]]
}

@test "_doctor_check_device_registry: corrupt JSON is silent and does not fail" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	printf '{"acct-secret-id":"none:1"' \
		> "$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
	[[ $status -eq 0 ]]
	[[ -z $output ]]
	[[ $output != *'[FAIL]'* ]]
}

@test "_doctor_check_device_registry: never prints account ids or key material" {
	mkdir -p "$XDG_CONFIG_HOME/Claude"
	local uuid='a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
	printf '{"acct-secret-id":"none:1761200000000","keyless:%s":"kl1:%s"}' \
		"$uuid" "$uuid" > "$XDG_CONFIG_HOME/Claude/ant-device-registry.json"
	run _doctor_check_device_registry "$XDG_CONFIG_HOME/Claude"
	[[ $output == *'local registration record present (keyless)'* ]]
	[[ $output != *'acct-secret-id'* ]]
	[[ $output != *"$uuid"* ]]
	[[ $output != *'keyless:'* ]]
	[[ $output != *'kl1:'* ]]
	[[ $output != *'1761200000000'* ]]
}

@test "_doctor_check_display_server: XWayland tip names the portal" {
	export WAYLAND_DISPLAY='wayland-0'
	run _doctor_check_display_server
	[[ $output == *'X11 via XWayland (default)'* ]]
	[[ $output == *'GlobalShortcuts portal'* ]]
	[[ $output != *'disables global hotkeys'* ]]
}

@test "_doctor_check_display_server: no display fails" {
	run _doctor_check_display_server
	[[ $output == *'No display server detected'* ]]
}

@test "_doctor_check_effective_sandbox: silent without launcher library" {
	run _doctor_check_effective_sandbox 'rpm'
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_effective_sandbox: rpm on native Wayland warns" {
	_source_launcher_common
	export WAYLAND_DISPLAY='wayland-0' CLAUDE_USE_WAYLAND=1
	unset CLAUDE_FORCE_SANDBOX
	detect_display_backend
	run _doctor_check_effective_sandbox 'rpm'
	[[ $output == *'disabled at runtime'* ]]
}

@test "_doctor_check_effective_sandbox: CLAUDE_FORCE_SANDBOX=1 keeps it enabled" {
	_source_launcher_common
	export WAYLAND_DISPLAY='wayland-0' CLAUDE_USE_WAYLAND=1
	export CLAUDE_FORCE_SANDBOX=1
	detect_display_backend
	run _doctor_check_effective_sandbox 'rpm'
	[[ $output == *'enabled at runtime'* ]]
}

@test "_doctor_check_effective_sandbox: appimage with working userns passes" {
	_source_launcher_common
	is_wayland=false
	run _doctor_check_effective_sandbox 'appimage'
	[[ $output == *'enabled at runtime (AppImage user-namespace sandbox)'* ]]
	[[ $output != *'--no-sandbox'* ]]
}

@test "_doctor_check_effective_sandbox: appimage with blocked userns warns with reason" {
	_source_launcher_common
	echo 1 > "$_CLAUDE_USERNS_AA"
	is_wayland=false
	run _doctor_check_effective_sandbox 'appimage'
	[[ $output == *'disabled at runtime'* ]]
	[[ $output == *'user namespaces restricted by AppArmor'* ]]
}

@test "_doctor_check_effective_sandbox: appimage FORCE_SANDBOX with blocked userns warns" {
	_source_launcher_common
	echo 1 > "$_CLAUDE_USERNS_AA"
	export CLAUDE_FORCE_SANDBOX=1
	is_wayland=false
	run _doctor_check_effective_sandbox 'appimage'
	[[ $output == *'CLAUDE_FORCE_SANDBOX=1 despite'* ]]
	[[ $output == *'user namespaces restricted by AppArmor'* ]]
}

@test "_doctor_check_cowork_daemon: silent when no daemon runs" {
	_source_launcher_common
	# shellcheck disable=SC2317 # スタブは検証対象のチェックから呼び出されるため
	_cowork_fallback_daemon_pids() { :; }
	run _doctor_check_cowork_daemon
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_cowork_daemon: orphan with no UI says restart" {
	_source_launcher_common
	# shellcheck disable=SC2317 # スタブは検証対象のチェックから呼び出されるため
	_cowork_fallback_daemon_pids() { echo 4242; }
	# shellcheck disable=SC2317
	_claude_desktop_own_ui_is_alive() { return 1; }
	# shellcheck disable=SC2317
	_claude_desktop_any_main_is_alive() { return 1; }
	run _doctor_check_cowork_daemon
	[[ $output == *'Cowork daemon: orphaned'* ]]
	[[ $output == *'4242'* ]]
	[[ $output == *'Restart Claude Desktop'* ]]
}

@test "_doctor_check_cowork_daemon: other build holding profile says quit it" {
	_source_launcher_common
	# shellcheck disable=SC2317 # スタブは検証対象のチェックから呼び出されるため
	_cowork_fallback_daemon_pids() { echo 4242; }
	# shellcheck disable=SC2317
	_claude_desktop_own_ui_is_alive() { return 1; }
	# shellcheck disable=SC2317
	_claude_desktop_any_main_is_alive() { return 0; }
	run _doctor_check_cowork_daemon
	[[ $output == *'Quit the other running Claude Desktop'* ]]
}

@test "_doctor_check_cowork_daemon: daemon with live UI passes" {
	_source_launcher_common
	# shellcheck disable=SC2317 # スタブは検証対象のチェックから呼び出されるため
	_cowork_fallback_daemon_pids() { echo 4242; }
	# shellcheck disable=SC2317
	_claude_desktop_own_ui_is_alive() { return 0; }
	run _doctor_check_cowork_daemon
	[[ $output == *'running (parent alive)'* ]]
}

# =============================================================================
# _doctor_check_tray_icon (上流のclaude-desktop-debian #604から移植)
#
# ここでは表示だけを確認する
# 自動判定の結果はランチャー側のsetup_tray_icon_envが決めていて、
# その挙動はlauncher-common.batsで固定している
# そのためこのファイルでは、指定値が優先されること、
# ヘルパーが設定した値が表示されること、
# doctor.shを単体で読み込んだ場合は何も出さないことを固定する
# =============================================================================

@test "_doctor_check_tray_icon: preset reports the forced value (no PASS/FAIL)" {
	CLAUDE_TRAY_USE_DARK_ICON=0
	run _doctor_check_tray_icon
	[[ $status -eq 0 ]]
	[[ $output == *'CLAUDE_TRAY_USE_DARK_ICON=0 (preset'* ]]
	[[ $output != *'[PASS]'* ]]
	[[ $output != *'[FAIL]'* ]]
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_tray_icon: non-0/1 preset draws a WARN" {
	CLAUDE_TRAY_USE_DARK_ICON=true
	run _doctor_check_tray_icon
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'not 0/1'* ]]
}

@test "_doctor_check_tray_icon: silent when launcher-common is not in scope" {
	run _doctor_check_tray_icon
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_tray_icon: reports Cinnamon auto-detect verdict" {
	# shellcheck disable=SC2317 # スタブは検証対象のチェックから呼び出されるため
	setup_tray_icon_env() { export CLAUDE_TRAY_USE_DARK_ICON=1; }
	run _doctor_check_tray_icon
	[[ $status -eq 0 ]]
	[[ $output == *'Cinnamon dark panel auto-detected'* ]]
	[[ $output == *'TrayIconLinux-Dark.png'* ]]
}

@test "_doctor_check_tray_icon: reports upstream selection when auto-detect is a no-op" {
	# shellcheck disable=SC2317 # スタブは検証対象のチェックから呼び出されるため
	setup_tray_icon_env() { :; }
	run _doctor_check_tray_icon
	[[ $status -eq 0 ]]
	[[ $output == *'upstream selection (no override)'* ]]
}

@test "run_doctor: wires the tray icon check" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	mkdir -p "$_DOCTOR_ETC_ROOT"
	export CLAUDE_TRAY_USE_DARK_ICON=0
	run run_doctor
	[[ $output == *'Tray icon: CLAUDE_TRAY_USE_DARK_ICON=0 (preset'* ]]
}

# =============================================================================
# _doctor_check_file_manager_entries : FM-1の生成項目
# =============================================================================

#
# @brief 生成済みのKDEサービスメニューを書く
# @param $1 メニューのパス
# @param $2 TryExecの値 (空なら書かない)
# @param $3 Icon=の値 (空なら書かない)
#
_write_fm_menu() {
	local path="$1" tryexec="${2:-}" icon="${3:-}"
	mkdir -p "${path%/*}"
	{
		printf '%s\n' '[Desktop Entry]' 'Type=Service'
		[[ -n $tryexec ]] && printf 'TryExec=%s\n' "$tryexec"
		[[ -n $icon ]] && printf 'Icon=%s\n' "$icon"
		printf '%s\n' 'X-Claude-Generated=true'
	} > "$path"
}

#
# @brief 生成済みのNautilusスクリプトを書く
# @param $1 スクリプトのパス
# @param $2 起動先 (ガードに書くパス)
#
_write_fm_nautilus_script() {
	local path="$1" target="$2"
	mkdir -p "${path%/*}"
	{
		printf '%s\n' '#!/bin/sh' 'X-Claude-Generated=true'
		printf "[ -x '%s' ] || exit 0\n" "$target"
	} > "$path"
	chmod +x "$path"
}

#
# @brief FM-1の項目が参照するRPMのランチャーを作る
# @stdout 作成したランチャーのパス
#
_write_fm_rpm_launcher() {
	local launcher="$TEST_TMP/usr/bin/claude-desktop"
	mkdir -p "${launcher%/*}"
	printf '#!/bin/sh\n' > "$launcher"
	chmod +x "$launcher"
	printf '%s' "$launcher"
}

@test "_doctor_check_file_manager_entries: no entries is INFO, never WARN" {
	_source_launcher_common
	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *'File-manager entries: none'* ]]
	[[ $output != *'[WARN]'* && $output != *'[FAIL]'* ]]
}

@test "_doctor_check_file_manager_entries: silent without launcher-common" {
	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_file_manager_entries: ignores entries without the marker" {
	_source_launcher_common
	local entry
	entry="$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.OpenInCode.desktop"
	mkdir -p "${entry%/*}"
	printf '%s\n' '[Desktop Entry]' 'TryExec=/no/such/claude-desktop' \
		> "$entry"

	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *'File-manager entries: none'* ]]
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_file_manager_entries: valid RPM entries pass" {
	_source_launcher_common
	local launcher
	launcher=$(_write_fm_rpm_launcher)
	_write_fm_nautilus_script \
		"$XDG_DATA_HOME/nautilus/scripts/Send to Claude" "$launcher"
	_write_fm_menu \
		"$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.OpenInCode.desktop" \
		"$launcher" 'electron'
	mkdir -p "$XDG_DATA_HOME/icons/hicolor/256x256/apps"
	: > "$XDG_DATA_HOME/icons/hicolor/256x256/apps/electron.png"

	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *'[PASS]'* ]]
	[[ $output == *'File-manager entries: 2'* ]]
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_file_manager_entries: dead AppImage mount path warns" {
	_source_launcher_common
	_write_fm_menu \
		"$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.OpenInCode.desktop" \
		'/tmp/.mount_ClaudeDoctorTest/usr/lib/node_modules/electron/dist/electron'

	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'no longer exists'* ]]
	[[ $output == *'/tmp/.mount_ClaudeDoctorTest'* ]]
	[[ $output == *'File-manager entries: 1 found'* ]]
	[[ $output == *'Fix: start and quit Claude'* ]]
}

@test "_doctor_check_file_manager_entries: healed AppImage target that exists passes" {
	_source_launcher_common
	local app="$TEST_TMP/Applications/Claude.AppImage"
	mkdir -p "${app%/*}"
	printf '#!/bin/sh\n' > "$app"
	chmod +x "$app"
	_write_fm_menu \
		"$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.OpenInCode.desktop" \
		"$app"

	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *'[PASS]'* ]]
	[[ $output == *'File-manager entries: 1'* ]]
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_file_manager_entries: healed AppImage target that is gone warns" {
	_source_launcher_common
	_write_fm_menu \
		"$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.OpenInCode.desktop" \
		"$TEST_TMP/Applications/Gone.AppImage"

	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'no longer exists'* ]]
	[[ $output == *'Gone.AppImage'* ]]
}

@test "_doctor_check_file_manager_entries: SendTo menu without its Nautilus script warns" {
	_source_launcher_common
	_write_fm_menu \
		"$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.SendTo.desktop" \
		"$XDG_DATA_HOME/nautilus/scripts/Send to Claude"

	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'missing SendTo Nautilus script'* ]]
}

@test "_doctor_check_file_manager_entries: generated entry without a launcher path warns" {
	_source_launcher_common
	local broke="$XDG_DATA_HOME/nautilus/scripts/Broken"
	mkdir -p "${broke%/*}"
	printf '%s\n' '#!/bin/sh' 'X-Claude-Generated=true' 'exit 0' > "$broke"
	chmod +x "$broke"

	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'no readable launcher path'* ]]
}

@test "_doctor_check_file_manager_entries: missing menu icon warns with fix" {
	_source_launcher_common
	local launcher
	launcher=$(_write_fm_rpm_launcher)
	_write_fm_menu \
		"$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.OpenInCode.desktop" \
		"$launcher" 'electron'

	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'no "electron" icon installed'* ]]
	[[ $output == *'installs the icon on next start'* ]]
}

@test "_doctor_check_file_manager_entries: user icon passes" {
	_source_launcher_common
	local launcher
	launcher=$(_write_fm_rpm_launcher)
	_write_fm_menu \
		"$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.OpenInCode.desktop" \
		"$launcher" 'electron'
	mkdir -p "$XDG_DATA_HOME/icons/hicolor/256x256/apps"
	: > "$XDG_DATA_HOME/icons/hicolor/256x256/apps/electron.png"

	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *"$XDG_DATA_HOME/icons/hicolor/256x256/apps/electron.png"* ]]
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_file_manager_entries: system icon passes" {
	_source_launcher_common
	local launcher
	launcher=$(_write_fm_rpm_launcher)
	_write_fm_menu \
		"$XDG_DATA_HOME/kio/servicemenus/com.anthropic.Claude.OpenInCode.desktop" \
		"$launcher" 'electron'
	mkdir -p "$XDG_DATA_DIRS/icons/hicolor/48x48/apps"
	: > "$XDG_DATA_DIRS/icons/hicolor/48x48/apps/electron.png"

	run _doctor_check_file_manager_entries
	[[ $status -eq 0 ]]
	[[ $output == *'(system icon theme)'* ]]
	[[ $output != *'[WARN]'* ]]
}

@test "run_doctor: wires the file-manager check" {
	grep -q '^	_doctor_check_file_manager_entries$' \
		"$SCRIPT_DIR/../scripts/doctor.sh"
}

# =============================================================================
# 組織プラグインの旧パス (/etc/claude/org-plugins) の移行案内
# =============================================================================

@test "_doctor_check_org_plugins_migration: legacy path only warns with migration guidance" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	mkdir -p "$_DOCTOR_ETC_ROOT/claude/org-plugins"

	run _doctor_check_org_plugins_migration

	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *"$_DOCTOR_ETC_ROOT/claude/org-plugins"* ]]
	[[ $output == *'/etc/claude-desktop/org-plugins'* ]]
	[[ $output == *"sudo mv $_DOCTOR_ETC_ROOT/claude/org-plugins $_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"* ]]
}

@test "_doctor_check_org_plugins_migration: current path only prints nothing" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	mkdir -p "$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"

	run _doctor_check_org_plugins_migration

	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_org_plugins_migration: WARN does not increase the failure count" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	mkdir -p "$_DOCTOR_ETC_ROOT/claude/org-plugins"
	_doctor_failures=0

	_doctor_check_org_plugins_migration > /dev/null

	[[ $_doctor_failures -eq 0 ]]
}

@test "run_doctor: wires the org-plugins migration check" {
	grep -q '^	_doctor_check_org_plugins_migration$' \
		"$SCRIPT_DIR/../scripts/doctor.sh"
}

@test "run_doctor: accepts uppercase CLAUDE_MENU_BAR=VISIBLE and CLAUDE_TITLEBAR_STYLE=NATIVE" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	mkdir -p "$_DOCTOR_ETC_ROOT"
	# トルコ語ロケールでもASCIIのIをiに落とす_ascii_lowerを通ることを確かめる
	if locale -a 2>/dev/null | grep -qiE '^tr_TR\.utf-?8$'; then
		export LC_ALL=tr_TR.utf8
	fi
	export CLAUDE_MENU_BAR=VISIBLE
	export CLAUDE_TITLEBAR_STYLE=NATIVE

	run run_doctor

	[[ $output == *'[PASS] Menu bar mode: visible'* ]]
	[[ $output == *'[PASS] Titlebar style: native'* ]]
}

@test "run_doctor: accepts uppercase CLAUDE_MENU_BAR=HIDDEN and CLAUDE_TITLEBAR_STYLE=HYBRID" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	mkdir -p "$_DOCTOR_ETC_ROOT"
	if locale -a 2>/dev/null | grep -qiE '^tr_TR\.utf-?8$'; then
		export LC_ALL=tr_TR.utf8
	fi
	export CLAUDE_MENU_BAR=HIDDEN
	export CLAUDE_TITLEBAR_STYLE=HYBRID

	run run_doctor

	[[ $output == *'[PASS] Menu bar mode: hidden'* ]]
	[[ $output == *'[PASS] Titlebar style: hybrid'* ]]
}

@test "_doctor_check_org_plugins_migration: both paths with everything moved says legacy can be removed" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	local legacy="$_DOCTOR_ETC_ROOT/claude/org-plugins"
	local current="$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"
	mkdir -p "$legacy" "$current"
	touch "$legacy/alpha" "$legacy/beta" "$current/alpha" "$current/beta"

	run _doctor_check_org_plugins_migration

	[[ $status -eq 0 ]]
	[[ $output != *'[WARN]'* ]]
	[[ $output != *'[FAIL]'* ]]
	[[ $output == *'Org plugins: using'* ]]
	[[ $output == *'all 2 legacy entries are present'* ]]
	[[ $output == *'can be removed'* ]]
}

@test "_doctor_check_org_plugins_migration: symlinked legacy directory is not reported as empty" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	mkdir -p "$TEST_TMP/shared/alpha" "$_DOCTOR_ETC_ROOT/claude" \
		"$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"
	ln -s "$TEST_TMP/shared" "$_DOCTOR_ETC_ROOT/claude/org-plugins"

	run _doctor_check_org_plugins_migration

	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *"'alpha'"* ]]
	[[ $output != *'can be removed'* ]]
}

@test "_doctor_check_org_plugins_migration: both paths with some left lists only missing entries and copy fix" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	local legacy="$_DOCTOR_ETC_ROOT/claude/org-plugins"
	local current="$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"
	mkdir -p "$legacy" "$current"
	touch "$legacy/alpha" "$legacy/beta" "$current/alpha"

	run _doctor_check_org_plugins_migration

	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *"'beta'"* ]]
	[[ $output != *"'alpha'"* ]]
	[[ $output == *"sudo cp -an -- $legacy/. $current/"* ]]
	[[ $output != *'can be removed'* ]]
}

@test "_doctor_check_org_plugins_migration: both paths compares dotfiles" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	local legacy="$_DOCTOR_ETC_ROOT/claude/org-plugins"
	local current="$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"
	mkdir -p "$legacy" "$current"
	touch "$legacy/.secret-plugin"

	run _doctor_check_org_plugins_migration
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *"'.secret-plugin'"* ]]

	touch "$current/.secret-plugin"
	run _doctor_check_org_plugins_migration
	[[ $status -eq 0 ]]
	[[ $output != *'[WARN]'* ]]
	[[ $output == *'can be removed'* ]]
}

@test "_doctor_check_org_plugins_migration: detects dangling symlink and the same dangling symlink counts as moved" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	local legacy="$_DOCTOR_ETC_ROOT/claude/org-plugins"
	local current="$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"
	mkdir -p "$legacy" "$current"
	ln -s /nonexistent/target "$legacy/dangling"

	run _doctor_check_org_plugins_migration
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *"'dangling'"* ]]

	ln -s /nonexistent/target "$current/dangling"
	run _doctor_check_org_plugins_migration
	[[ $status -eq 0 ]]
	[[ $output != *'[WARN]'* ]]
	[[ $output == *'can be removed'* ]]
}

@test "_doctor_check_org_plugins_migration: a same-named plugin folder is compared to the bottom" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	local legacy="$_DOCTOR_ETC_ROOT/claude/org-plugins"
	local current="$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"
	mkdir -p "$legacy/alpha/skills/one" "$current/alpha"
	echo v1 > "$legacy/alpha/plugin.json"
	echo v2 > "$current/alpha/plugin.json"
	echo same | tee "$legacy/alpha/same" > "$current/alpha/same"
	touch "$legacy/alpha/skills/one/SKILL.md"
	ln -s /old "$legacy/alpha/link"
	ln -s /new "$current/alpha/link"

	run _doctor_check_org_plugins_migration
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'*'do not remove it yet'* ]]
	[[ $output == *"Not in $current: 'alpha/skills'"$'\n'* ]]
	[[ $output == *"Different in $current: 'alpha/link' 'alpha/plugin.json'"$'\n'* ]]
	[[ $output == *"sudo diff -r -- $legacy $current"* ]]
	[[ $output != *'can be removed'* ]]

	# 案内どおりに直すと、削除できると伝える
	cp -an -- "$legacy/." "$current/"
	cp -P --remove-destination "$legacy/alpha/plugin.json" "$legacy/alpha/link" "$current/alpha/"
	run _doctor_check_org_plugins_migration
	[[ $output == *'all 1 legacy entries are present'*'can be removed'* ]]
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_org_plugins_migration: a part that cannot be scanned or compared is never called removable" {
	((EUID != 0)) || skip 'root reads everything'
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	local legacy="$_DOCTOR_ETC_ROOT/claude/org-plugins"
	local current="$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"
	mkdir -p "$legacy/alpha/closed" "$current/alpha/closed"
	local target
	for target in "$legacy/alpha/closed" "$legacy/alpha/file"; do
		touch "$legacy/alpha/file" "$current/alpha/file"
		chmod 000 "$target"
		run _doctor_check_org_plugins_migration
		chmod 755 "$target"
		[[ $output == *'[WARN]'*'could not be read or compared'* &&
			$output != *'can be removed'* ]] || {
			echo "case: $target: $output"
			return 1
		}
	done
}

@test "_doctor_check_org_plugins_migration: quotes names with spaces, leading dashes and single quotes" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	local legacy="$_DOCTOR_ETC_ROOT/claude/org-plugins"
	local current="$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"
	mkdir -p "$legacy" "$current"
	touch "$legacy/my plugin" "$legacy/-rf" "$legacy/it's plugin"

	run _doctor_check_org_plugins_migration

	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *"'my plugin'"* ]]
	[[ $output == *"'-rf'"* ]]
	[[ $output == *"'it'\\''s plugin'"* ]]
	[[ $output == *'sudo cp -an -- '* ]]
}

@test "_doctor_check_org_plugins_migration: both paths with empty legacy directory says it can be removed" {
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	local legacy="$_DOCTOR_ETC_ROOT/claude/org-plugins"
	local current="$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"
	mkdir -p "$legacy" "$current"

	run _doctor_check_org_plugins_migration

	[[ $status -eq 0 ]]
	[[ $output != *'[WARN]'* ]]
	[[ $output != *'[FAIL]'* ]]
	[[ $output == *'Org plugins: using'* ]]
	[[ $output == *'is empty and can be removed'* ]]
}

@test "_doctor_check_org_plugins_migration: unreadable legacy directory warns instead of calling it empty" {
	((EUID != 0)) || skip 'root reads everything'
	export _DOCTOR_ETC_ROOT="$TEST_TMP/etc"
	local legacy="$_DOCTOR_ETC_ROOT/claude/org-plugins"
	local current="$_DOCTOR_ETC_ROOT/claude-desktop/org-plugins"
	mkdir -p "$legacy" "$current"
	touch "$legacy/plugin"
	chmod 000 "$legacy"

	run _doctor_check_org_plugins_migration
	chmod 755 "$legacy"

	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'cannot read'* ]]
	[[ $output == *"$legacy"* ]]
	[[ $output != *'can be removed'* ]]
}

# =============================================================================
# virtiofsd : デーモン(cowork-vm-service.js)と同じ探索順
# =============================================================================

@test "_find_virtiofsd: finds an off-PATH install via _COWORK_VFSD_PATHS" {
	local saved_path="$PATH"
	local vfsd="$TEST_TMP/usr/libexec/virtiofsd"
	mkdir -p "${vfsd%/*}"
	printf '#!/bin/sh\n' > "$vfsd"
	chmod +x "$vfsd"
	export PATH="$TEST_TMP/empty-path"
	export _COWORK_VFSD_PATHS="$vfsd"

	run _find_virtiofsd

	export PATH="$saved_path"
	unset _COWORK_VFSD_PATHS
	[[ $status -eq 0 ]]
	[[ $output == "$vfsd" ]]
}

@test "_find_virtiofsd: COWORK_VM_VIRTIOFSD_BIN wins over fallbacks" {
	local vfsd="$TEST_TMP/custom/virtiofsd"
	mkdir -p "${vfsd%/*}"
	printf '#!/bin/sh\n' > "$vfsd"
	chmod +x "$vfsd"
	export COWORK_VM_VIRTIOFSD_BIN="$vfsd"
	export _COWORK_VFSD_PATHS="$TEST_TMP/ignored/virtiofsd"

	run _find_virtiofsd
	[[ $status -eq 0 ]]
	[[ $output == "$vfsd" ]]
}

@test "_find_virtiofsd: invalid COWORK_VM_VIRTIOFSD_BIN does not fall back" {
	local fallback="$TEST_TMP/usr/libexec/virtiofsd"
	mkdir -p "${fallback%/*}"
	printf '#!/bin/sh\n' > "$fallback"
	chmod +x "$fallback"
	export COWORK_VM_VIRTIOFSD_BIN="$TEST_TMP/custom/missing"
	export _COWORK_VFSD_PATHS="$fallback"

	run _find_virtiofsd
	[[ $status -ne 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_virtiofsd: off-PATH install passes with its path" {
	local vfsd="$TEST_TMP/usr/libexec/virtiofsd"
	mkdir -p "${vfsd%/*}"
	printf '#!/bin/sh\n' > "$vfsd"
	chmod +x "$vfsd"
	export _COWORK_VFSD_PATHS="$vfsd"

	run _doctor_check_virtiofsd true opensuse
	[[ $status -eq 0 ]]
	[[ $output == *"[PASS] virtiofsd: found at $vfsd"* ]]
	[[ $output != *'[WARN]'* ]]
}

@test "_doctor_check_virtiofsd: missing with KVM selected warns and points to zypper" {
	local saved_path="$PATH"
	export PATH="$TEST_TMP/empty-path"
	export _COWORK_VFSD_PATHS="$TEST_TMP/no-such-virtiofsd"

	run _doctor_check_virtiofsd true opensuse

	export PATH="$saved_path"
	unset _COWORK_VFSD_PATHS
	[[ $status -eq 0 ]]
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'virtiofsd: not found'* ]]
	[[ $output == *'sudo zypper install virtiofsd'* ]]
}

@test "_doctor_check_virtiofsd: missing while KVM is not selected is INFO" {
	local saved_path="$PATH"
	export PATH="$TEST_TMP/empty-path"
	export _COWORK_VFSD_PATHS="$TEST_TMP/no-such-virtiofsd"

	run _doctor_check_virtiofsd false opensuse

	export PATH="$saved_path"
	unset _COWORK_VFSD_PATHS
	[[ $status -eq 0 ]]
	[[ $output != *'[WARN]'* && $output != *'[FAIL]'* ]]
	[[ $output == *'virtiofsd: not found'* ]]
	[[ $output == *'Only used by the KVM backend, which is not selected'* ]]
}

@test "_doctor_kvm_selected: follows the daemon, including the automatic choice without bwrap" {
	export _DOCTOR_DEV_ROOT="$TEST_TMP/dev"
	mkdir -p "$_DOCTOR_DEV_ROOT" "$TEST_TMP/kvm-bin"
	touch "$_DOCTOR_DEV_ROOT/kvm" "$_DOCTOR_DEV_ROOT/vhost-vsock"
	printf '#!/bin/sh\n' > "$TEST_TMP/kvm-bin/qemu-system-x86_64"
	cp "$TEST_TMP/kvm-bin/qemu-system-x86_64" "$TEST_TMP/bwrap"
	chmod +x "$TEST_TMP/kvm-bin/qemu-system-x86_64" "$TEST_TMP/bwrap"
	eval "$(sed -n '/^_ascii_lower() {$/,/^}$/p' "$SCRIPT_DIR/../scripts/launcher-common.sh")"

	# 使えるコマンドをテストが置いたものだけにして判定する
	selected() {
		local PATH="$TEST_TMP/kvm-bin"
		COWORK_VM_BACKEND="$1" _doctor_kvm_selected
	}
	local value
	for value in '' KVM kvm typo; do
		selected "$value" || { echo "case: '$value'"; return 1; }
	done
	for value in bwrap HOST; do
		! selected "$value" || { echo "case: '$value'"; return 1; }
	done

	# bwrapがあれば、試験に失敗しても自動ではKVMを選ばない
	mv "$TEST_TMP/bwrap" "$TEST_TMP/kvm-bin/bwrap"
	! selected '' || return 1
	mv "$TEST_TMP/kvm-bin/bwrap" "$TEST_TMP/bwrap"
	# 条件が1つでも欠ければ選ばない
	mv "$_DOCTOR_DEV_ROOT/vhost-vsock" "$TEST_TMP/vsock"
	! selected '' || return 1
	mv "$TEST_TMP/vsock" "$_DOCTOR_DEV_ROOT/vhost-vsock"
	mv "$TEST_TMP/kvm-bin/qemu-system-x86_64" "$TEST_TMP/qemu"
	! selected '' || return 1
}

# =============================================================================
# _doctor_check_keyring_persistence : 認証情報の保存先
# =============================================================================

@test "_doctor_check_keyring_persistence: reports the backend, never as a failure" {
	# 4つ組 : バックエンドの状態、CLAUDE_PASSWORD_STORE、判定、出力に含まれる文字列
	local -a cases=(
		present '' '[PASS]' 'Keyring: org.freedesktop.secrets reachable'
		absent '' '[WARN]' 'Keyring: no Secret Service or KWallet'
		present basic '[WARN]' 'Keyring: CLAUDE_PASSWORD_STORE=basic'
	)
	local i
	for (( i = 0; i < ${#cases[@]}; i += 4 )); do
		_DOCTOR_SECRET_BACKEND="${cases[i]}" CLAUDE_PASSWORD_STORE="${cases[i + 1]}" \
			run _doctor_check_keyring_persistence
		[[ $status -eq 0 && $output == *"${cases[i + 2]}"* \
			&& $output == *"${cases[i + 3]}"* && $output != *'[FAIL]'* ]] \
			|| { echo "case: ${cases[i]}/${cases[i + 1]}: $output"; return 1; }
	done
}

@test "_doctor_check_keyring_persistence: a forced keyring skips the probe silently" {
	_DOCTOR_SECRET_BACKEND='absent' CLAUDE_PASSWORD_STORE='gnome-libsecret' \
		run _doctor_check_keyring_persistence
	[[ $status -eq 0 ]]
	[[ -z $output ]]
}

@test "_doctor_check_keyring_persistence: no session bus is info only" {
	unset DBUS_SESSION_BUS_ADDRESS
	export XDG_RUNTIME_DIR="$TEST_TMP/empty-runtime"
	mkdir -p "$XDG_RUNTIME_DIR"
	run _doctor_check_keyring_persistence
	[[ $status -eq 0 ]]
	[[ $output == *'unable to probe the session bus'* ]]
	[[ $output != *'[PASS]'* && $output != *'[WARN]'* && $output != *'[FAIL]'* ]]
}

@test "_secret_backend_reachable: kwallet name in the bus listing counts as reachable" {
	export DBUS_SESSION_BUS_ADDRESS='unix:path=/dev/null'
	# shellcheck disable=SC2317 # 検証対象のヘルパーから間接的に呼び出されるため
	busctl() { printf 'org.kde.kwalletd6 123 - - - - -\n'; }
	run _secret_backend_reachable
	[[ $status -eq 0 ]]
	[[ $output == 'org.kde.kwalletd6' ]]
}

# =============================================================================
# _doctor_check_disk_space : 空き容量の段階
# =============================================================================

@test "_doctor_check_disk_space: tiers and their boundaries" {
	# 0099は、8進数として計算すると失敗してPASSの分岐に落ちる
	local c free_mb level
	for c in 50=FAIL 0099=FAIL 100=WARN 499=WARN 500=PASS 2048=PASS; do
		free_mb=${c%=*} level=${c#*=}
		# shellcheck disable=SC2317 # 検証対象のヘルパーから間接的に呼び出されるため
		df() { printf 'Avail\n%sM\n' "$free_mb"; }
		run _doctor_check_disk_space "$XDG_CONFIG_HOME"
		[[ $output == *"[$level]"* && $output == *"$((10#$free_mb))MB free"* ]] \
			|| { echo "case: $c got: $output"; return 1; }
	done
}

@test "_doctor_check_disk_space: an unreadable value is a visible skip, not a PASS" {
	local body
	for body in 'printf "Avail\nN/A\n"' 'return 127'; do
		eval "df() { $body; }"
		run _doctor_check_disk_space "$XDG_CONFIG_HOME"
		[[ $status -eq 0 && $output == *'Disk space: unable to read (df)'* ]] \
			|| { echo "case: $body got: $output"; return 1; }
		[[ $output != *'[PASS]'* && $output != *'[WARN]'* && $output != *'[FAIL]'* ]]
	done
}

# =============================================================================
# KVMバックエンドの前提とbwrapの遮断判定
# =============================================================================

@test "_doctor_is_userns_denial: matches the denials the daemon recognizes, not other errors" {
	local err
	for err in \
		'bwrap: setting up uid map: Permission denied' \
		'bwrap: setting up gid map: Permission denied' \
		'bwrap: No permissions to create new namespace, likely because the kernel does not allow non-privileged user namespaces.' \
		'bwrap: Creating new namespace failed: Operation not permitted'
	do
		_doctor_is_userns_denial "$err" || { echo "case: $err"; return 1; }
	done
	run _doctor_is_userns_denial "bwrap: Can't find source path /x: No such file or directory"
	[[ $status -eq 1 ]]
}

@test "_doctor_check_vsock: the fix and its persistence are shown only when KVM is in use" {
	export _DOCTOR_DEV_ROOT="$TEST_TMP/dev"
	mkdir -p "$_DOCTOR_DEV_ROOT"
	run _doctor_check_vsock true
	[[ $output == *'[WARN]'* ]]
	[[ $output == *'sudo modprobe vhost_vsock'* ]]
	[[ $output == *'/etc/modules-load.d/vhost_vsock.conf'* ]]

	run _doctor_check_vsock false
	[[ $output == *'not found'* ]]
	[[ $output != *'[WARN]'* && $output != *'modprobe'* ]]

	touch "$_DOCTOR_DEV_ROOT/vhost-vsock"
	run _doctor_check_vsock true
	[[ $output == *'[PASS]'* ]]
}

@test "_doctor_check_vm_images: looks where the daemon looks, bundle first" {
	local config_dir="$XDG_CONFIG_HOME/Claude"
	local bundle="$config_dir/vm_bundles/claudevm.bundle"
	local base="$HOME/.local/share/claude-desktop/vm"
	mkdir -p "$bundle" "$base"

	run _doctor_check_vm_images "$config_dir" true
	[[ $output == *'rootfs not found'* && $output == *'smol-bin not found'* ]]
	[[ $output == *'[WARN]'* && $output == *'download is disabled on Linux'* ]]

	run _doctor_check_vm_images "$config_dir" false
	[[ $output == *'only the KVM backend needs it'* ]]
	[[ $output != *'[WARN]'* && $output != *'disabled on Linux'* ]]

	# 手動配置のsmol-bin.vhdxは、デーモンが変換しないため数えない
	touch "$base/rootfs.vhdx" "$base/smol-bin.vhdx"
	run _doctor_check_vm_images "$config_dir" true
	[[ $output == *"($base/rootfs.vhdx)"* && $output == *'smol-bin not found'* ]]

	touch "$bundle/rootfs.vhdx" "$bundle/smol-bin.vhdx" "$base/rootfs.qcow2"
	run _doctor_check_vm_images "$config_dir" true
	[[ $output == *"($bundle/rootfs.vhdx)"* && $output == *"($bundle/smol-bin.vhdx)"* ]]
	[[ $output != *'not found'* ]]
}
