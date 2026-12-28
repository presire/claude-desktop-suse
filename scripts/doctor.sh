# shellcheck shell=bash
#===============================================================================
# @file doctor.sh
# @brief Claude Desktopの動作環境を診断し、問題の原因と対処を表示する
#
# run_doctorがclaude-desktop --doctorの入口となり
# 診断を順に呼び出して結果をまとめる
# launcher-common.shから読み込まれて動くため
# ランチャーの関数と、ランチャーが読んだ設定と同じ環境を前提にする
#
# 診断を追加する時は_doctor_check_<名前>という内部関数を作成し
# run_doctorの適切な節から呼び出す
# 結果は_pass、_fail、_warn、_infoで表示する
# _failはrun_doctorの_doctor_failuresを増やし、その数が終了コードになる
#
# 読み込み元: scripts/launcher-common.sh
#             (rpmとAppImageのランチャーが読み込む)
# 参照するグローバル変数: WM_CLASS
#             (launcher-common.shの先頭で定義され、ビルド時に置換される)、
#             use_x11_on_wayland (detect_display_backendが設定する)
# 変更するグローバル変数: なし
#===============================================================================

#
# @brief 診断結果の表示に使用する色のエスケープシーケンスを設定する
# @note 標準出力が端末でない場合は色を付けない
#        ログやパイプに制御文字が混ざることを防ぐため
#
_doctor_colors() {
	if [[ -t 1 ]]; then
		_green='\033[0;32m'
		_red='\033[0;31m'
		_yellow='\033[0;33m'
		_bold='\033[1m'
		_reset='\033[0m'
	else
		_green='' _red='' _yellow='' _bold='' _reset=''
	fi
}

#
# @brief Coworkで使用するツールの導入コマンドを組み立てる
# @param $1 導入するツール名
# @stdout zypperのコマンドとパッケージ名
#
_cowork_pkg_hint() {
	local pkg="$1"
	# QEMUは、本体とディスクイメージのツールが別のパッケージ
	[[ $pkg == qemu ]] && pkg='qemu-x86 qemu-tools'
	printf 'sudo zypper install %s' "$pkg"
}

#
# @brief 入力メソッドの設定を調べ、キー入力が効かなくなる原因を特定する (#550)
# @note CLAUDE_GTK_IM_MODULEによる上書きがあれば表示する
#        GTK_IM_MODULE=ibusなのにibus-gtk3がない場合と
#        immodulesのキャッシュが古い場合も報告する
#
_doctor_check_im_modules() {
	local active_im="${CLAUDE_GTK_IM_MODULE:-${GTK_IM_MODULE:-}}"

	if [[ -n ${CLAUDE_GTK_IM_MODULE:-} ]]; then
		_info "CLAUDE_GTK_IM_MODULE=$CLAUDE_GTK_IM_MODULE" \
			"(overrides GTK_IM_MODULE for Electron)"
	fi

	# 有効な入力メソッドがなければ、これ以上調べることはない
	[[ -n $active_im ]] || return 0

	# 入力メソッドがibusでibus-gtk3が未導入なら、警告してここで終える
	# パッケージを導入するとimmodulesのキャッシュも更新され
	# 後続のキャッシュ確認が無意味な警告になるため
	if [[ $active_im == 'ibus' ]] && command -v rpm &>/dev/null \
		&& ! rpm -q ibus-gtk3 &>/dev/null; then
		_warn "GTK_IM_MODULE=ibus but ibus-gtk3 is not installed"
		_info "Fix: $(_cowork_pkg_hint ibus-gtk3)"
		return 0
	fi

	# GTKのimmodulesキャッシュに有効な入力メソッドが載っているかを確認する
	# openSUSE/SLEの64bit環境では、コマンド名の末尾に-64が付く
	# このコマンドがない環境ではGTK 3を使用していないとみなし、警告しない
	local query_cmd='gtk-query-immodules-3.0-64'
	command -v "$query_cmd" &>/dev/null || return 0

	if ! "$query_cmd" 2>/dev/null \
		| grep -q "\"$active_im\""; then
		_warn \
			"GTK immodules: '$active_im' not listed by" \
			"$query_cmd (cache may be stale)"
		_info \
			"Fix: sudo $query_cmd --update-cache"
	fi
}

#
# @brief Electronのバイナリと同じ場所にあるversionファイルからバージョンを読む
# @param $1 Electronバイナリのパス
# @stdout バージョン文字列 (読めない場合は何も出力しない)
#
_electron_version() {
	local version_file
	version_file="$(dirname "$1")/version"
	[[ -r $version_file ]] && printf '%s' "$(< "$version_file")"
}

#
# @brief 診断結果を緑色の[PASS]付きで表示する
# @param $* 表示するメッセージ
#
_pass() { echo -e "${_green}[PASS]${_reset} $*"; }
#
# @brief 診断結果を赤色の[FAIL]付きで表示し、失敗数を1つ増やす
# @param $* 表示するメッセージ
# @note 増えた失敗数はrun_doctorの終了コードになる
#
_fail() {
	echo -e "${_red}[FAIL]${_reset} $*"
	_doctor_failures=$((_doctor_failures + 1))
}
#
# @brief 診断結果を黄色の[WARN]付きで表示する
# @param $* 表示するメッセージ
#
_warn() { echo -e "${_yellow}[WARN]${_reset} $*"; }
#
# @brief 判定を伴わない補足情報を、結果の行より字下げして表示する
# @param $* 表示するメッセージ
#
_info() { echo -e "       $*"; }

#
# @brief virtiofsdの実行ファイルを探す
# @stdout 見つかったパス (見つからない場合は何も出力しない)
# @return 0: 見つかった、1: 見つからない
# @note ディストリビューションによってはPATHの外に置かれる
#        そのためデーモン (cowork-vm-service.js) と同じ順で
#        COWORK_VM_VIRTIOFSD_BIN、PATH、既知の場所を探す
#        COWORK_VM_VIRTIOFSD_BINが指定された場合は、指定先が
#        実行可能なファイルでなければデーモンも代替を探さない
#        doctorの診断とデーモンの実際の判断が食い違うことを防ぐ
#
_find_virtiofsd() {
	local override="${COWORK_VM_VIRTIOFSD_BIN:-}"
	if [[ -n $override ]]; then
		if [[ -f $override && -x $override ]]; then
			printf '%s' "$override"
			return 0
		fi
		return 1
	fi

	local bin
	bin=$(command -v virtiofsd 2>/dev/null)
	if [[ -n $bin && -f $bin && -x $bin ]]; then
		printf '%s' "$bin"
		return 0
	fi

	local fallback
	for fallback in /usr/libexec/virtiofsd /usr/lib/qemu/virtiofsd \
		/usr/lib/virtiofsd; do
		if [[ -f $fallback && -x $fallback ]]; then
			printf '%s' "$fallback"
			return 0
		fi
	done
	return 1
}

#
# @brief virtiofsdの有無と見つかったパスを表示する (KVMバックエンドを使用する場合)
# @note デーモンは絶対パスで起動するため、PATHの外でも見つかればよい
#
_doctor_check_virtiofsd() {
	local path override="${COWORK_VM_VIRTIOFSD_BIN:-}"

	if path=$(_find_virtiofsd); then
		_pass "virtiofsd: found at $path"
		return 0
	fi

	if [[ -n $override ]]; then
		_warn "virtiofsd: COWORK_VM_VIRTIOFSD_BIN=$override is not executable"
	else
		_warn 'virtiofsd: not found'
	fi
	_info 'The KVM backend cannot start without it'
	_info "Fix: $(_cowork_pkg_hint virtiofsd)"
	return 0
}

#
# @brief 設定に記載されたbwrapの追加マウントを読み、内容と危険な点を表示する
# @note 設定がない場合やJSONを読む手段がない場合は何も表示しない
#        追加マウントが既定のマウントを覆い隠す場合に警告する
#
_doctor_check_bwrap_mounts() {
	local config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/Claude"
	local config_file="$config_dir/claude_desktop_linux_config.json"

	[[ -f $config_file ]] || return 0
	command -v python3 &>/dev/null || return 0

	# 読み取り専用、読み書き、無効にした既定の順に、---で区切って出力する
	local parsed_output
	parsed_output=$(python3 - "$config_file" 2>/dev/null <<'PYEOF'
import json, sys
def fmt(p):
    if isinstance(p, str):
        return p
    if isinstance(p, dict) and isinstance(p.get('src'), str) \
            and isinstance(p.get('dst'), str):
        return p['src'] + ' -> ' + p['dst']
    return None
try:
    with open(sys.argv[1]) as f:
        cfg = json.load(f)
    m = cfg.get('preferences', {}).get('coworkBwrapMounts', {})
    if m:
        lines = []
        for key in ('additionalROBinds', 'additionalBinds'):
            lines += [s for s in map(fmt, m.get(key, [])) if s is not None]
            lines.append('---')
        lines += [p for p in m.get('disabledDefaultBinds', [])
                  if isinstance(p, str)]
        print('\n'.join(lines))
except Exception:
    pass
PYEOF
)

	if [[ -z $parsed_output ]]; then
		_info 'Bwrap mounts: default (no custom configuration)'
		return 0
	fi

	_info 'Bwrap custom mount configuration detected:'

	local ro_binds='' rw_binds='' disabled_binds=''
	local section=0 line bind_path
	while IFS= read -r line; do
		if [[ $line == '---' ]]; then
			((section++))
			continue
		fi
		case $section in
			# 読み取り専用の追加マウント
			0) ro_binds+="${line}"$'\n' ;;
			# 読み書き可能な追加マウント
			1) rw_binds+="${line}"$'\n' ;;
			# 無効にした既定のマウント
			2) disabled_binds+="${line}"$'\n' ;;
		esac
	done <<< "$parsed_output"
	ro_binds=${ro_binds%$'\n'}
	rw_binds=${rw_binds%$'\n'}
	disabled_binds=${disabled_binds%$'\n'}

	if [[ -n $ro_binds ]]; then
		_info '  Read-only mounts:'
		while IFS= read -r bind_path; do
			_info "    - $bind_path"
		done <<< "$ro_binds"
	fi

	if [[ -n $rw_binds ]]; then
		_info '  Read-write mounts:'
		while IFS= read -r bind_path; do
			_info "    - $bind_path"
		done <<< "$rw_binds"
	fi

	# 追加マウントのコピー先が既定の読み取り専用マウントと重なると
	# bwrapは後から指定したマウントを優先するため
	# サンドボックス内のシステムパスが黙って置き換わる
	# {src, dst}形式のみがシステムパスを置き換えうる
	# 文字列形式はsrc=dstとなり、additionalBindsはsrcがHOME配下に限られるため
	# 既定の読み取り専用マウントとは重ならない
	local shadow_input=''
	[[ -n $ro_binds ]] && shadow_input+="${ro_binds}"$'\n'
	[[ -n $rw_binds ]] && shadow_input+="${rw_binds}"$'\n'
	shadow_input=${shadow_input%$'\n'}
	local shadow_line shadow_dst
	if [[ -n $shadow_input ]]; then
		while IFS= read -r shadow_line; do
			[[ $shadow_line == *' -> '* ]] || continue
			shadow_dst=${shadow_line##* -> }
			# 列挙が長くなるため1行に収める (STYLEGUIDEの80桁例外)
			case $shadow_dst in
				/usr|/usr/*|/etc|/etc/*|/bin|/bin/*|/sbin|/sbin/*|/lib|/lib/*|/lib64|/lib64/*)
					# 主要なパスを覆い隠すと、サンドボックス内のコマンドが動かなくなる
					_warn \
						"Mount dst '${shadow_dst}' shadows a default sandbox mount" \
						'(may break system tools inside the sandbox)'
					;;
			esac
		done <<< "$shadow_input"
	fi

	local critical_warned=false
	if [[ -n $disabled_binds ]]; then
		while IFS= read -r bind_path; do
			case "$bind_path" in
				# /usrと/etcは無効にするとサンドボックス内のコマンドが動かなくなる
				/usr|/etc)
					_warn \
						"Disabled default mount: $bind_path" \
						'(may break system tools!)'
					critical_warned=true
					;;
				# /usrと/etc以外は情報として表示するのみ
				*)
					_info "  Disabled default mount: $bind_path"
					;;
			esac
		done <<< "$disabled_binds"
		if [[ $critical_warned == true ]]; then
			_info \
				'  Disabling /usr or /etc may cause commands' \
				'to fail inside the sandbox.'
		fi
	fi

	_info \
		'  Note: Restart daemon for config changes:' \
		'pkill -f cowork-vm-service'
}

#
# @brief systemd-coredumpに残った最近のElectronのクラッシュを数えて警告する
# @param $1 Electronバイナリのパス (省略可)
# @note Linuxで最も多い原因はGPUプロセスのFATALで、#583で追跡している
#        影響を受ける環境ではアプリの設定でハードウェアアクセラレーションを切るか
#        画面なしで使用し続ける場合はCLAUDE_DISABLE_GPU=1を設定する
#        引数のパスが一致する項目があればその件数のみを数え
#        一致しない場合 (AppImageのマウント先は一時的) はElectron全体の件数を使用する
#
_doctor_check_recent_crashes() {
	local electron_path="${1:-}"
	command -v coredumpctl &>/dev/null || return 0

	# coredumpctl list electronはCOMM=electronで絞り込む
	# 引数のパスがEXE列に一致する項目があれば、その件数を優先する
	# 一致しなければElectron全体の件数を使用する
	local listing total_count path_count
	listing=$(coredumpctl list electron \
		--since='7 days ago' --no-pager 2>/dev/null) || return 0
	[[ -n $listing ]] || return 0

	# 見出し行を除いて残りの行を数える
	# COMM=electronの絞り込みでは再起動の区切り行が混ざらない前提で数えている
	# パスで絞る側はindex($0, p)で判定するため、この前提が崩れても影響を受けない
	# 将来systemdが区切り行を出すようになったら、この件数の数え方を見直す
	total_count=$(awk 'NR>1 && NF>0' <<< "$listing" | wc -l)
	((total_count == 0)) && return 0

	if [[ -n $electron_path ]]; then
		path_count=$(awk -v p="$electron_path" \
			'NR>1 && index($0, p)' <<< "$listing" | wc -l)
	else
		path_count=0
	fi

	# パスが一致した件数があればその件数を使用し、なければ全体の件数に注記を添える
	# 注記は、他のElectronアプリ (SlackやVSCode等) の分が混ざりうることを伝えるため
	local count footnote=''
	if ((path_count > 0)); then
		count=$path_count
	else
		count=$total_count
		footnote=' (some entries may be from other Electron apps)'
	fi

	# しきい値は#583の再現環境 (7日間で約10回) を基準に決めた
	# 調子の悪い環境でも週に3回程度は超えるため
	# 対処方法を案内する下限を3回としている
	if ((count >= 3)); then
		_warn "Recent Electron crashes: $count in last 7 days$footnote"
		_info \
			'Most common cause: Chromium GPU process FATAL (#583).' \
			'Try one of:'
		_info '  Settings → toggle hardware acceleration off → restart'
		_info '  or set CLAUDE_DISABLE_GPU=1 in the environment'
		_info \
			'Tracking:' \
			'https://github.com/aaddrick/claude-desktop-debian/issues/583'
	elif ((count > 0)); then
		_info "Recent Electron crashes: $count in last 7 days$footnote"
	fi
}

#
# @brief Chromiumが使用するパスワードストアと、ログイン情報が暗号化されるかを表示する
# @note launcher-common.shの_detect_password_storeを呼び
#        safeStorageとCookieの暗号化にどのキーリングを使用するかを示す
#        basicは有効な設定でログインもできるが
#        トークンがファイルの権限のみで守られるため警告する
#
_doctor_check_password_store() {
	local store
	store=$(_detect_password_store)
	if [[ $store == 'basic' ]]; then
		_warn 'Password store: basic — login token stored unencrypted at rest'
		_info '  protected by file permissions only, under' \
			"${XDG_CONFIG_HOME:-$HOME/.config}/Claude"
		if [[ -z ${CLAUDE_PASSWORD_STORE:-} ]]; then
			_info 'Fix: install/enable a keyring (gnome-keyring or' \
				'kwalletd), or ignore if acceptable for this machine.'
		fi
	else
		_pass "Password store: $store"
	fi
	if [[ -n ${CLAUDE_PASSWORD_STORE:-} ]]; then
		_info \
			"  → overridden by CLAUDE_PASSWORD_STORE=${CLAUDE_PASSWORD_STORE}"
	fi
}

#
# @brief 起動時に使用されるトレイアイコンを表示する
#        (claude-desktop-debianの#604から移植)
# @note 表示のみで、判定はしない
#        自動判定はランチャーのsetup_tray_icon_envをそのまま呼び
#        doctorと実際の起動で結果が食い違うことを防ぐ
#
_doctor_check_tray_icon() {
	if [[ -n ${CLAUDE_TRAY_USE_DARK_ICON:-} ]]; then
		if [[ $CLAUDE_TRAY_USE_DARK_ICON == [01] ]]; then
			_info "Tray icon: CLAUDE_TRAY_USE_DARK_ICON=$CLAUDE_TRAY_USE_DARK_ICON" \
				'(preset; overrides Cinnamon auto-detect)'
		else
			_warn "Tray icon: CLAUDE_TRAY_USE_DARK_ICON=$CLAUDE_TRAY_USE_DARK_ICON" \
				'is not 0/1 — the app ignores it, and it suppresses' \
				'Cinnamon auto-detect'
		fi
		return 0
	fi
	setup_tray_icon_env
	if [[ -n ${CLAUDE_TRAY_USE_DARK_ICON:-} ]]; then
		_info 'Tray icon: Cinnamon dark panel auto-detected' \
			'(CLAUDE_TRAY_USE_DARK_ICON=1, TrayIconLinux-Dark.png)'
	else
		_info 'Tray icon: upstream selection (no override)'
	fi
}

#
# @brief 生成されたファイルマネージャー項目の状態を表示する (FM-1)
# @note 目印X-Claude-Generated=trueを持つ項目のみを対象にする
#       起動先が消えた項目 (削除済みRPM、終了済みAppImageの
#       /tmp/.mount_*、削除済みの.AppImage) は警告する
#       SendToメニューは参照するNautilusスクリプトの有無を確認する
#       メニューのアイコンは利用者またはシステムのテーマにあればPASS
#       なければランチャーが次回起動時に導入することを案内する
#       読めない項目や起動先がない項目は、PASSに数えず警告する
#
_doctor_check_file_manager_entries() {
	local entry target icon icon_path label seen
	local count=0
	local -a entries warnings icons

	mapfile -t entries < <(_file_manager_entries)
	if ((${#entries[@]} == 0)); then
		_info 'File-manager entries: none (the app writes them once it has run)'
		return 0
	fi

	for entry in "${entries[@]}"; do
		((count++))
		label=${entry/#"$HOME"/\~}
		# 一覧に載った後に消えた場合や読めない場合も未確認のままにしない
		if [[ ! -r $entry ]]; then
			warnings+=("$label: unreadable or missing")
			continue
		fi
		if [[ $entry == *.desktop ]]; then
			if [[ ${entry##*/} == 'com.anthropic.Claude.SendTo.desktop' ]]; then
				if ! _file_manager_sendto_script "$entry" > /dev/null; then
					warnings+=("$label: missing SendTo Nautilus script")
				fi
			elif target=$(_file_manager_entry_exec "$entry"); then
				[[ -e $target ]] ||
					warnings+=("$label: target $target no longer exists")
			else
				warnings+=("$label: no readable TryExec (malformed)")
			fi
			icon=$(_file_manager_entry_icon "$entry") || icon=''
			if [[ -n $icon ]]; then
				seen=" ${icons[*]-} "
				if [[ $seen != *" $icon "* ]]; then
					icons+=("$icon")
				fi
			fi
		elif target=$(_file_manager_entry_exec "$entry"); then
			[[ -e $target ]] ||
				warnings+=("$label: target $target no longer exists")
		else
			warnings+=("$label: no readable launcher path (malformed)")
		fi
	done

	if ((${#warnings[@]} == 0)); then
		_pass "File-manager entries: $count" \
			'(Nautilus scripts and KDE service menus)'
	else
		_info "File-manager entries: $count found"
		for label in "${warnings[@]}"; do
			_warn "File-manager entry $label"
		done
		_info 'Fix: start and quit Claude through the launcher once;' \
			'it repoints the entries on exit (FM-1)'
	fi

	for icon in "${icons[@]}"; do
		if _file_manager_system_icon "$icon" > /dev/null; then
			_pass "File-manager menu icon: $icon (system icon theme)"
		elif icon_path=$(_file_manager_user_icon "$icon") \
			&& [[ -f $icon_path ]]; then
			_pass "File-manager menu icon: $icon_path"
		else
			_warn "File-manager menu icon: no \"$icon\" icon installed," \
				'so the menus show no logo'
			_info 'Fix: start Claude through the launcher once; it' \
				'installs the icon on next start (FM-1)'
		fi
	done
}

#
# @brief bwrapのエラーが、ユーザー名前空間の遮断によるものかを判定する
# @param $1 bwrapの標準エラー出力
# @return 0: 遮断によるもの、1: それ以外
# @note 遮断されると"setting up uid map: Permission denied"等が返る
#
_doctor_is_userns_denial() {
	local re='(user[[:space:]_-]?namespace|setting up [ug]id map'
	re+='|[Oo]peration not permitted|CLONE_NEW|CAP_SYS_ADMIN)'
	[[ $1 =~ $re ]]
}

#
# @brief KVMバックエンドが必要とするvsockのデバイスを確認する
# @global _DOCTOR_DEV_ROOT /devの代わりに調べるディレクトリ (テスト用、参照のみ)
#
_doctor_check_vsock() {
	if [[ -e ${_DOCTOR_DEV_ROOT:-/dev}/vhost-vsock ]]; then
		_pass 'vsock: module loaded'
	else
		_warn 'vsock: /dev/vhost-vsock not found'
		_info 'Fix: sudo modprobe vhost_vsock'
		_info 'Persist across reboots: echo vhost_vsock |' \
			'sudo tee /etc/modules-load.d/vhost_vsock.conf'
	fi
}

#
# @brief KVMバックエンドが起動に使用するディスクイメージを確認する
# @param $1 Claudeの設定ディレクトリ
# @note 候補と優先順はデーモンのstartVMに揃える
#        アプリのVMバンドルを先に調べ、なければ手動で配置するディレクトリを調べる
#        rootfs.vhdxとsmol-bin.vhdxは、デーモンが起動時にqcow2へ変換する
#
_doctor_check_vm_images() {
	local bundle_dir="$1/vm_bundles/claudevm.bundle"
	local base_dir="$HOME/.local/share/claude-desktop/vm"
	local label path found size missing=false
	local -a candidates
	for label in rootfs smol-bin; do
		candidates=(
			"$bundle_dir/$label.qcow2"
			"$bundle_dir/$label.vhdx"
			"$base_dir/$label.qcow2"
		)
		# 手動配置のディレクトリで変換するのは、rootfs.vhdxのみ
		[[ $label == rootfs ]] && candidates+=("$base_dir/$label.vhdx")

		found=''
		for path in "${candidates[@]}"; do
			if [[ -f $path ]]; then
				found="$path"
				break
			fi
		done

		if [[ -n $found ]]; then
			size=$(du -h "$found" 2>/dev/null | cut -f1)
			_pass "VM image: $label ${size:-unknown size} ($found)"
		else
			_warn "VM image: $label not found"
			missing=true
		fi
	done

	if [[ $missing == true ]]; then
		_info 'The VM image download is disabled on Linux. Place the' \
			"files in $base_dir, or use the bwrap backend."
		_info 'See docs/TROUBLESHOOTING.md "Cowork KVM backend does' \
			'not start".'
	fi
}

#
# @brief Claudeの設定ディレクトリがあるパーティションの空き容量を確認する
# @param $1 確認する設定ディレクトリ
# @note dfが使用できない、または数値が取れない場合は確認を省略してその旨を表示する
#        実行していない確認をPASSとして扱わないため
#
_doctor_check_disk_space() {
	local config_dir="$1"
	local avail
	avail=$(df -BM --output=avail "$config_dir" 2>/dev/null \
		| tail -1 | tr -d ' M') || true
	if [[ ! $avail =~ ^[0-9]+$ ]]; then
		_info 'Disk space: unable to read (df)'
		return 0
	fi
	# 先頭が0の値 ("0099"等) を8進数と解釈させないよう、10進数として計算する
	# 8進数として解釈されると計算に失敗し、PASSの分岐に落ちてしまう
	avail=$((10#$avail))
	if ((avail < 100)); then
		_fail "Disk space: ${avail}MB free on config partition"
		_info 'Fix: Free up disk space'
	elif ((avail < 500)); then
		_warn "Disk space: ${avail}MB free" \
			"on config partition (low)"
	else
		_pass "Disk space: ${avail}MB free"
	fi
}

#
# @brief 実際に導入されているclaude-desktopのバージョンをrpmから調べる (#711)
# @param $1 Electronバイナリのパス
# @param $2 パッケージの種類 (rpmまたはappimage、省略時はrpm)
# @note rpm -qfにElectronバイナリのパスを渡すため
#        名前で探すのではなく、そのファイルを導入したパッケージから答えを得られる
#        AppImageはマウント先をどのパッケージも持たないためrpmには問い合わせず
#        同梱のdesktopエントリに記載されたバージョンを表示する
#        rpmがない環境では何も表示しない
#
_doctor_check_pkg_version() {
	local electron_path="${1:-}"
	local package_type="${2:-rpm}"
	local pkg_version=''

	if [[ $package_type == 'appimage' ]]; then
		_doctor_check_appimage_version "$electron_path"
		return 0
	fi

	command -v rpm &>/dev/null || return 0
	pkg_version=$(rpm -qf --qf '%{VERSION}-%{RELEASE}' \
		"$electron_path" 2>/dev/null) || pkg_version=''
	if [[ -n $pkg_version ]]; then
		_pass "Installed version: $pkg_version"
		return 0
	fi
	_warn 'claude-desktop not found via rpm (AppImage?)'
}

#
# @brief AppImageのバージョンを、同梱のdesktopエントリから読み取る
# @param $1 Electronバイナリのパス
# @note appimage.shがAppDir直下のdesktopエントリにX-AppImage-Versionとして
#        パッケージのバージョンを書き込む (--versionが表示する値と同じ)
#        AppRunはusr/lib/node_modules/electron/dist/electronのパスをrun_doctorへ渡す
#        そのためそのパスからAppDirの位置を求めて読みに行く
#
_doctor_check_appimage_version() {
	local electron_path="${1:-}"
	local appdir="${electron_path%/usr/lib/node_modules/electron/dist/electron}"
	local entry version=''

	if [[ -n $electron_path && $appdir != "$electron_path" ]]; then
		for entry in "$appdir"/*.desktop; do
			[[ -f $entry ]] || continue
			version=$(grep -m1 -oP '^X-AppImage-Version=\K\S+' \
				"$entry" 2>/dev/null) && break
		done
	fi

	if [[ -z $version ]]; then
		_info 'Installed version: unknown (AppImage desktop entry' \
			'has no X-AppImage-Version)'
		return 0
	fi
	_pass "Installed version: $version (AppImage)"
}

#
# @brief 使用中のディスプレイサーバー (Wayland/X11) と動作モードを表示する
# @note 事前にdetect_display_backendを呼び、ランチャーと同じ判定を使用する
#        Waylandの場合はデスクトップと
#        ネイティブWayland (CLAUDE_USE_WAYLAND=1かNiri) か
#        XWayland経由かも示す
#        XWayland経由ではIBusの経路がXIMになり、一部のIMEで入力が欠けることも伝える
#        ネイティブWaylandではクイックウィンドウのグローバルホットキーを
#        XDG GlobalShortcutsポータル経由で登録する (build_electron_args参照)
#        そのためGNOMEとKDEでは初回の許可ダイアログのあと使用できる
#        GlobalShortcutsを実装しないwlroots系のコンポジタでは使用できない
#        DISPLAYもWAYLAND_DISPLAYも未設定の場合 (TTYや壊れたセッション) は失敗にする
#
_doctor_check_display_server() {
	if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
		_pass "Display server: Wayland (WAYLAND_DISPLAY=$WAYLAND_DISPLAY)"
		local desktop="${XDG_CURRENT_DESKTOP:-unknown}"
		_info "Desktop: $desktop"
		# shellcheck disable=SC2154 # detect_display_backendが設定する
		if [[ $use_x11_on_wayland == false ]]; then
			local reason='Niri detected'
			[[ ${CLAUDE_USE_WAYLAND:-} == '1' ]] &&
				reason='CLAUDE_USE_WAYLAND=1'
			_info "Mode: native Wayland ($reason)"
		else
			_info 'Mode: X11 via XWayland (default)'
			_info 'Tip: Set CLAUDE_USE_WAYLAND=1 for native Wayland'
			_info '     (global hotkey via the GlobalShortcuts portal on' \
				'GNOME/KDE; lost on wlroots compositors)'
			_info '     IBus input goes through XIM under XWayland' \
				'(lossy for some IMEs)'
		fi
	elif [[ -n "${DISPLAY:-}" ]]; then
		_pass "Display server: X11 (DISPLAY=$DISPLAY)"
	else
		_fail "No display server detected" \
			"(DISPLAY and WAYLAND_DISPLAY are unset)"
		_info 'Fix: Run from within an X11 or Wayland session, not a TTY'
	fi
}

#
# @brief 実際に起動するElectronの隣にある、setuid付きのchrome-sandboxを確認する
# @param $1 Electronバイナリのパス
# @param $2 パッケージの種類 (appimageの場合は確認しない)
# @note AppImageは対象外とする
#        FUSEのマウントではsetuidビットが落ち、所有者も実行ユーザーになるため
#        権限の確認は必ず失敗し、一時的な読み取り専用パスに対して
#        実行できないchownの案内を出すことになる
#        AppImageは代わりにユーザー名前空間のサンドボックスを使用する
#        実際に有効かどうかは後続の実行時サンドボックス確認で表示する
#
_doctor_check_chrome_sandbox() {
	local electron_path="${1:-}"
	local package_type="${2:-}"
	local sandbox_path
	if [[ $package_type == 'appimage' ]]; then
		_info 'Chrome sandbox: not used' \
			'(setuid helper unavailable on nosuid FUSE mount)'
		return 0
	fi
	sandbox_path="$(dirname "$electron_path")/chrome-sandbox"
	if [[ -f $sandbox_path ]]; then
		local sandbox_perms sandbox_owner
		sandbox_perms=$(stat -c '%a' "$sandbox_path" 2>/dev/null) || true
		sandbox_owner=$(stat -c '%U' "$sandbox_path" 2>/dev/null) || true
		if [[ $sandbox_perms == '4755' && $sandbox_owner == 'root' ]]; then
			_pass "Chrome sandbox: permissions OK ($sandbox_path)"
		else
			_fail "Chrome sandbox: perms=${sandbox_perms:-?},\
 owner=${sandbox_owner:-?}"
			_info "Fix: sudo chown root:root $sandbox_path"
			_info "     sudo chmod 4755 $sandbox_path"
		fi
	else
		_warn "Chrome sandbox not found at $sandbox_path"
	fi
}

#
# @brief 実行時にサンドボックスが無効になっているかを判定する
# @param $1 パッケージの種類 (rpmまたはappimage)
# @note setuidヘルパーの権限ではなく、実際に渡される引数で判断する
#        WaylandではCLAUDE_FORCE_SANDBOX=1でない限り
#        rpmのランチャーが--no-sandboxを渡すため
#        _doctor_check_chrome_sandboxの権限確認がPASSでも起動と同時にサンドボックスは無効になる
#        AppImageはユーザー名前空間が使用できない場合を除いて名前空間サンドボックスを保つ
#        そのため引数から求めた同じ答えで両方を扱える
#        引数はbuild_electron_argsで組み立て、判定規則を二重に持たない
#        is_waylandとuse_x11_on_waylandは事前のdetect_display_backend呼び出しで設定される
#
_doctor_check_effective_sandbox() {
	local package_type="${1:-rpm}"
	local electron_args
	build_electron_args "$package_type"

	local arg has_no_sandbox=false
	for arg in "${electron_args[@]}"; do
		[[ $arg == '--no-sandbox' ]] && has_no_sandbox=true
	done

	if [[ $package_type == 'appimage' ]]; then
		local reason=''
		reason=$(_userns_sandbox_block_reason)
		if [[ $has_no_sandbox == true ]]; then
			_warn 'Chrome sandbox: disabled at runtime' \
				"(AppImage: ${reason:-user namespaces unavailable})"
			_info 'The AppImage cannot use the setuid chrome-sandbox'
			_info 'helper (FUSE mounts are nosuid), so Chromium needs'
			_info 'unprivileged user namespaces to sandbox without it.'
			_info 'Fix: run with CLAUDE_FORCE_SANDBOX=1 only if user'
			_info '     namespaces start working on this host.'
		elif [[ -n $reason ]]; then
			_warn 'Chrome sandbox: CLAUDE_FORCE_SANDBOX=1 despite' \
				"blocked user namespaces ($reason)"
			_info 'Chromium may abort on launch (credentials.cc FATAL).'
			_info 'Fix: unset CLAUDE_FORCE_SANDBOX so the launcher can'
			_info '     fall back to --no-sandbox.'
		else
			_pass 'Chrome sandbox: enabled at runtime' \
				'(AppImage user-namespace sandbox)'
		fi
		return 0
	fi

	if [[ $has_no_sandbox == true ]]; then
		_warn 'Chrome sandbox: disabled at runtime (--no-sandbox on Wayland)'
		_info 'Regardless of the file-permission result above, the'
		_info 'sandbox is not engaged for this session.'
		_info 'Fix: set CLAUDE_FORCE_SANDBOX=1 if your system does not'
		_info '     need this workaround.'
	else
		_pass 'Chrome sandbox: enabled at runtime'
	fi
}

#
# @brief SingletonLockの状態から、前回の終了が正常だったかを判断する
# @param $1 設定ディレクトリ (省略時はClaudeの設定ディレクトリ)
# @note ElectronはSingletonLockをホスト名とPIDからなるシンボリックリンクとして作成する
#        プロセスの終了で残った古いリンクはChromiumが自分で片付ける
#        起動を妨げるのはシンボリックリンクではなく通常のファイルになった場合で
#        正常でない更新のあとに起こりうる
#        ロックの解析に失敗し、symlinkの再試行がEEXISTで失敗して
#        次の起動で終了してしまうため、ロックファイルなしと報告してはいけない
#
_doctor_check_singleton_lock() {
	local config_dir="${1:-${XDG_CONFIG_HOME:-$HOME/.config}/Claude}"
	local lock_file="$config_dir/SingletonLock"
	if [[ -L $lock_file ]]; then
		local lock_target lock_pid
		lock_target="$(readlink "$lock_file" 2>/dev/null)" || true
		lock_pid="${lock_target##*-}"
		if [[ $lock_pid =~ ^[0-9]+$ ]] && kill -0 "$lock_pid" 2>/dev/null; then
			# シグナルを送れることのみではPASSにしない
			# 同じユーザーの別プロセスがPIDを再利用していると
			# 生きている持ち主のように見えてしまうため
			# 持ち主を特定できなくても古いロックとは断定しない
			# Claude Desktopの可能性があり、PIDが再利用されたロックは
			# 次の起動時にChromiumが自分で削除する
			if _pid_is_claude_desktop "$lock_pid"; then
				_pass "SingletonLock: held by running process" \
					"(PID $lock_pid)"
			else
				_info "SingletonLock: held by PID $lock_pid," \
					'not recognized as Claude Desktop (Electron' \
					'clears it on start if the PID was recycled)'
			fi
		else
			_warn "SingletonLock: stale lock found" \
				"(PID $lock_pid is not running)"
			_info "Fix: rm '$lock_file'"
		fi
	elif [[ -e $lock_file ]]; then
		_warn 'SingletonLock: present but not a symlink (unexpected)'
		_info "Fix: rm '$lock_file'"
	else
		_pass 'SingletonLock: no lock file (OK)'
	fi
}

#
# @brief ant-device-registry.jsonの行を解釈し、登録状態を1語で返す
# @param $1 デバイス登録ファイルのパス
# @return 標準出力にpk1、keyless、pku1、none、unknownのいずれか (該当なしは空)
# @note 上流7.37095.0のbYa()と同じ形で読む
#        JSONはトップレベルがオブジェクトでなければならず、壊れていれば空を返す
#        "pk1:"、"pku1:"、"none:"は行の値の接頭辞で判定し
#        keylessはトップレベルの"keyless:<UUID>":"kl1:<UUID>"の対のみを有効とする
#        (どちらか片方のみの行、別のキーの下のkl1、入れ子の中の行は数えない)
#        UUIDは上流bYa()と同じく小文字の16進のみを有効とする
#        python3がなければJSONの構造を検証できないため
#        "unknown"を返し、登録済みとは断定しない
#        (入れ子の中の"pk1:"を行の値として拾ってしまうため)
#
_doctor_device_registry_state() {
	local registry="$1"

	# 生の正規表現では入れ子の中の"pk1:"も行の値と区別できないため
	# python3がない場合は登録済みとは断定せず、判定できないことを返す
	if ! command -v python3 >/dev/null 2>&1; then
		echo 'unknown'
		return 0
	fi

	python3 -c '
import json, re, sys

uuid = re.compile(r"\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\Z")

def keyless_pair(key, value):
    if not isinstance(key, str) or not isinstance(value, str):
        return False
    if not key.startswith("keyless:") or not value.startswith("kl1:"):
        return False
    return bool(uuid.fullmatch(key[8:])) and bool(uuid.fullmatch(value[4:]))

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        rows = json.load(handle)
except Exception:
    sys.exit(0)

if not isinstance(rows, dict):
    sys.exit(0)

pk1 = keyless = pending = none = False
for key, value in rows.items():
    if isinstance(value, str):
        if value.startswith("pk1:"):
            pk1 = True
        elif value.startswith("pku1:"):
            pending = True
        elif value.startswith("none:"):
            none = True
    if keyless_pair(key, value):
        keyless = True

if pk1:
    print("pk1")
elif keyless:
    print("keyless")
elif pending:
    print("pku1")
elif none:
    print("none")
' "$registry" 2>/dev/null
	return 0
}

#
# @brief デバイス登録ファイルを見て、Coworkのクラウドタスクが使用できる状態かを表示する
# @param $1 設定ディレクトリ
# @note Coworkのクラウドタスクは、remote-toolsのブリッジがこのマシンを証明するために
#        デバイスキーを必要とする
#        ant-device-registry.jsonの行は次の形を取る (Debian #780、#976)
#          "pk1:<fp>:<rowpk>"       確認済みのデバイスキー
#          "pku1:<ts>:<fp>:<rowpk>" サーバー側の確認を待機中
#          "none:<ts>"              一致するキーなし (古い行は残る)
#          "keyless:<UUID>":"kl1:<UUID>" キーレスのローカル登録記録
#        確認済み (pk1または有効なkeylessの対)、pku1、noneの順に優先して表示する
#        python3がない環境ではJSONを解析できないため判定不能と表示する
#        keylessはローカルに登録記録があることのみを示す
#        ファイルの中身は表示しない (アカウントIDやUUIDを含むため)
#        書き換えもせず、警告や失敗にもしない
#        ファイルがなければCoworkが未使用のため何も表示しない
#
_doctor_check_device_registry() {
	local config_dir="$1"
	local registry="$config_dir/ant-device-registry.json"
	local state

	[[ -f $registry && -r $registry ]] || return 0

	state=$(_doctor_device_registry_state "$registry")

	case "$state" in
		pk1)
			_info 'Device registry: registered (device key present)'
			;;
		keyless)
			_info 'Device registry: local registration record present (keyless)'
			;;
		pku1)
			_info 'Device registry: device key not yet confirmed by the server'
			;;
		none)
			_info 'Device registry: not registered'
			_info '  New Cowork cloud tasks may show "Not linked to a' \
				'computer"; existing on-device sessions are unaffected.'
			;;
		unknown)
			_info 'Device registry: cannot verify without python3'
			;;
	esac
	return 0
}

#
# @brief 旧パスの組織プラグインが残っていれば警告する
# @note 上流18.x以降のDesktopはLinuxでは/etc/claude-desktop/org-pluginsのみを読む
#       RPMは/etc/claude-desktopを所有せず、自動では移行しない
#       警告は診断の失敗数には数えない
#       検査するルートは_DOCTOR_ETC_ROOT (テスト用、既定は/etc) で差し替えられる
#
_doctor_check_org_plugins_migration() {
	local legacy_dir="${_DOCTOR_ETC_ROOT:-/etc}/claude/org-plugins"

	[[ -d $legacy_dir ]] || return 0
	_warn "Org plugins: legacy $legacy_dir exists, but the app reads only" \
		'/etc/claude-desktop/org-plugins'
	_info 'See docs/TROUBLESHOOTING.md to migrate the plugins.'
}

#
# @brief すべての診断を順に実行して結果を表示する
# @param $1 Electronバイナリのパス (パッケージ固有の確認に使用する)
# @param $2 パッケージの種類 (rpmまたはappimage、省略時はrpm)
# @return 失敗した診断の数
#
run_doctor() {
	local electron_path="${1:-}"
	local package_type="${2:-rpm}"
	local _doctor_failures=0

	# 起動時と同じ環境を見るため、利用者ごとの環境設定ファイルを読み込む
	# 以降で調べる変数が環境設定ファイルに記載されていることがある
	load_launcher_config
	_doctor_colors

	echo -e "${_bold}Claude Desktop Diagnostics${_reset}"
	echo '================================'
	echo

	# -- 導入済みパッケージのバージョン --
	_doctor_check_pkg_version "$electron_path" "$package_type"

	# -- ディスプレイサーバー --
	# detect_display_backendはis_waylandとuse_x11_on_waylandを設定する
	# 以降の表示と、実行時サンドボックス確認のbuild_electron_argsがその値を使用する
	detect_display_backend
	_doctor_check_display_server

	# -- 入力メソッド (IBus、GTK) --
	_doctor_check_im_modules

	# -- メニューバーの表示モード --
	local menu_bar_mode="${CLAUDE_MENU_BAR:-}"
	if [[ -n $menu_bar_mode ]]; then
		local resolved_mode
		resolved_mode=$(_ascii_lower "$menu_bar_mode")
		# 1/true/yes/on等の別名を実際の値に読み替える
		case "$resolved_mode" in
			# 表示する
			1|true|yes|on) resolved_mode='visible' ;;
			# 隠す
			0|false|no|off) resolved_mode='hidden' ;;
		esac
		case "$resolved_mode" in
			# 正しい値はそのまま採用する
			auto|visible|hidden)
				_pass "Menu bar mode: $resolved_mode" \
					"(CLAUDE_MENU_BAR=$menu_bar_mode)"
				;;
			# 解釈できない値は既定のautoで動く
			*)
				_warn "Unknown CLAUDE_MENU_BAR: '$menu_bar_mode'"
				_info 'Will fall back to auto'
				_info 'Valid values: auto, visible, hidden' \
					'(or 0/1/true/false/yes/no/on/off)'
				;;
		esac
	else
		_info 'Menu bar mode: auto (default, Alt toggles visibility)'
	fi

	# -- タイトルバーの表示方法 --
	local titlebar_style="${CLAUDE_TITLEBAR_STYLE:-}"
	if [[ -n $titlebar_style ]]; then
		local resolved_style
		resolved_style=$(_ascii_lower "$titlebar_style")
		case "$resolved_style" in
			# どちらもシステムの枠を使用する (アプリ内のトップバーはhybridのみ)
			hybrid|native)
				_pass "Titlebar style: $resolved_style" \
					"(CLAUDE_TITLEBAR_STYLE=$titlebar_style)"
				;;
			# 枠を消すとLinuxではトップバーをクリックできなくなる
			hidden)
				_warn "Titlebar style: hidden — topbar clicks unresponsive on Linux (both X11 and Wayland)"
				_info 'Use hybrid (default) or native for clickable buttons'
				;;
			# 解釈できない値は既定のhybridで動く
			*)
				_warn "Unknown CLAUDE_TITLEBAR_STYLE: '$titlebar_style'"
				_info 'Will fall back to hybrid'
				_info 'Valid values: hybrid, native, hidden'
				;;
		esac
	else
		_info 'Titlebar style: hybrid (default, native frame + in-app topbar)'
	fi

	# -- スリープの抑止設定 --
	local keep_awake="${CLAUDE_KEEP_AWAKE:-}"
	if [[ $keep_awake == '0' ]]; then
		_pass 'Keep awake: suppressed (CLAUDE_KEEP_AWAKE=0)'
	elif [[ -n $keep_awake ]]; then
		_info "Keep awake: CLAUDE_KEEP_AWAKE=$keep_awake (default behavior)"
	fi

	# -- Electronバイナリ --
	# バージョンはバイナリの隣のファイルから読む
	# Electronを起動すると固まることがあるため (#371)
	if [[ -x $electron_path ]]; then
		local ver
		ver=$(_electron_version "$electron_path")
		if [[ $ver =~ ^v?[0-9]+\.[0-9]+ ]]; then
			_pass "Electron: v${ver#v} ($electron_path)"
		else
			_pass "Electron: found at $electron_path"
		fi
	else
		_fail "Electron binary not found at $electron_path"
		_info 'Fix: Reinstall claude-desktop package'
	fi

	# -- サンドボックスの権限 --
	_doctor_check_chrome_sandbox "$electron_path" "$package_type"

	_doctor_check_effective_sandbox "$package_type"

	# -- ロックファイル --
	local config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/Claude"
	_doctor_check_singleton_lock "$config_dir"

	# -- パスワードストア --
	_doctor_check_password_store

	# -- トレイアイコン --
	_doctor_check_tray_icon

	# -- MCPの設定 --
	local mcp_config="$config_dir/claude_desktop_config.json"
	if [[ -f $mcp_config ]]; then
		local server_count
		if ! command -v python3 &>/dev/null; then
			_warn 'MCP config: exists but cannot validate (no python3)'
		elif server_count=$(python3 -c '
import json, sys
with open(sys.argv[1]) as f:
    cfg = json.load(f)
try:
    print(len(cfg.get("mcpServers", {})))
except (AttributeError, TypeError):
    print(0)
' "$mcp_config" 2>/dev/null); then
			_pass "MCP config: valid JSON ($mcp_config)"
			# 設定されているMCPサーバーの数も表示する
			_info "MCP servers configured: $server_count"
		else
			_fail "MCP config: invalid JSON"
			_info "Fix: Check $mcp_config for syntax errors"
			_info "Tip: python3 -m json.tool '$mcp_config' to see the error"
		fi
	else
		_info "MCP config: not found at $mcp_config (OK if not using MCP)"
	fi

	# -- Node.js (MCPサーバーが必要とする) --
	if command -v node &>/dev/null; then
		local node_version
		node_version=$(node --version 2>/dev/null) || true
		local node_major="${node_version#v}"
		node_major="${node_major%%.*}"
		if ((node_major >= 20)); then
			_pass "Node.js: $node_version"
		elif ((node_major >= 1)); then
			_warn "Node.js: $node_version (v20+ recommended for MCP servers)"
			_info 'Fix: Update Node.js to v20 or later'
		fi
		_info "Path: $(command -v node)"
	else
		_warn 'Node.js: not found (required for MCP servers)'
		_info 'Fix: Install Node.js v20+ from https://nodejs.org'
	fi

	# -- ファイルマネージャー統合 --
	_doctor_check_file_manager_entries

	# -- 組織プラグインの旧パス --
	_doctor_check_org_plugins_migration

	# -- ディスクの空き容量 --
	_doctor_check_disk_space "$config_dir"

	# -- Coworkモード --
	echo
	echo -e "${_bold}Cowork Mode${_reset}"
	echo '----------------'

	# 指定されたバックエンド (空は自動判定)
	# デーモンは解釈できない値を無視して自動判定に進む (#442)
	local backend
	backend=$(_ascii_lower "${COWORK_VM_BACKEND:-}")
	case "$backend" in
		'' | kvm | bwrap | host) ;;
		*)
			_warn "Unknown COWORK_VM_BACKEND: '${COWORK_VM_BACKEND}'"
			_info 'Valid values: kvm, bwrap, host'
			backend='invalid'
			;;
	esac
	# 自動判定はbwrapを優先するため、KVMやhostを明示しない限りbwrapが有効になる
	local bwrap_active=true
	[[ $backend == kvm || $backend == host ]] && bwrap_active=false

	# Bubblewrap (既定のバックエンド)
	# bwrapがサンドボックスを作成するにはユーザー名前空間が必要
	local bwrap_found=false bwrap_rc=0 bwrap_err=''
	if command -v bwrap &>/dev/null; then
		bwrap_found=true
		_pass 'bubblewrap: found'

		bwrap_err=$(bwrap --ro-bind / / true 2>&1 >/dev/null) || bwrap_rc=$?
		if ((bwrap_rc == 0)); then
			_pass 'bubblewrap: sandbox probe succeeded'
		else
			local bwrap_issue=_warn
			$bwrap_active && bwrap_issue=_fail
			"$bwrap_issue" "bubblewrap: sandbox probe failed (rc=$bwrap_rc)"
			if [[ -n $bwrap_err ]]; then
				_info "  stderr: $bwrap_err"
			fi
			if _doctor_is_userns_denial "$bwrap_err"; then
				_info \
					'  Likely cause: unprivileged user namespaces' \
					'are blocked.'
			fi
		fi
	else
		_warn 'bubblewrap: not found'
		_info "Fix: $(_cowork_pkg_hint bubblewrap)"
	fi

	# KVMバックエンドを使用するかを、デーモンのdetectBackend()と同じ順で判定する
	# 自動判定では、bwrapが未導入でKVMの条件が揃う場合のみ選ばれる
	local dev_root="${_DOCTOR_DEV_ROOT:-/dev}"
	local kvm_active=false
	if [[ $backend == kvm ]]; then
		kvm_active=true
	elif [[ $backend != bwrap && $backend != host && $bwrap_found == false \
		&& -r $dev_root/kvm && -w $dev_root/kvm \
		&& -r $dev_root/vhost-vsock ]] \
		&& command -v qemu-system-x86_64 &>/dev/null; then
		kvm_active=true
	fi

	if [[ $kvm_active == false ]]; then
		_info 'KVM backend: not selected (run with COWORK_VM_BACKEND=kvm' \
			'to check its requirements)'
	else
		if [[ ! -e $dev_root/kvm ]]; then
			_warn 'KVM: not available'
			_info 'Fix: Enable virtualization in BIOS and load the kvm module'
		elif [[ -r $dev_root/kvm && -w $dev_root/kvm ]]; then
			_pass 'KVM: accessible'
		else
			_warn 'KVM: /dev/kvm exists but not accessible'
			_info "Fix: sudo usermod -aG kvm $USER"
			_info '(Log out and back in after running this)'
		fi

		_doctor_check_vsock

		# KVMで使用するツール (QEMUとsocat)
		if command -v qemu-system-x86_64 &>/dev/null; then
			_pass 'QEMU: found'
		else
			_warn 'QEMU: not found'
			_info "Fix: $(_cowork_pkg_hint qemu)"
		fi
		if command -v socat &>/dev/null; then
			_pass 'socat: found'
		else
			_warn 'socat: not found'
			_info "Fix: $(_cowork_pkg_hint socat)"
		fi

		# virtiofsdはPATHの外に入る環境があるため、デーモンと同じ候補から解決する
		_doctor_check_virtiofsd
		_doctor_check_vm_images "$config_dir"
	fi

	# 実際に使用されるバックエンド
	local cowork_backend='none (Cowork refuses to start without bubblewrap or KVM)'
	case "$backend" in
		kvm) cowork_backend='KVM (full VM isolation, via override)' ;;
		bwrap)
			if [[ $bwrap_found == false ]]; then
				cowork_backend='none (Cowork refuses to start: bubblewrap is not installed)'
			elif ((bwrap_rc != 0)); then
				cowork_backend='none (Cowork refuses to start: bwrap probe failed — see above)'
			else
				cowork_backend='bubblewrap (namespace sandbox, via override)'
			fi
			;;
		host) cowork_backend='host-direct (no isolation, via override)' ;;
		# 解釈できない値は自動判定に任せる
		invalid)
			cowork_backend="auto-detect (invalid override '${COWORK_VM_BACKEND}' — see warning above)"
			;;
		*)
			# bwrapの試行が通ればbwrapを使用し、通らなければ実行を拒否する (D-010)
			# bwrapが遮断されている場合にKVMが選ばれると誤解させないため (#351)
			if [[ $bwrap_found == true ]]; then
				if ((bwrap_rc == 0)); then
					cowork_backend='bubblewrap (namespace sandbox)'
				else
					cowork_backend='none (Cowork refuses to start: bwrap probe failed — see above)'
				fi
			elif [[ $kvm_active == true ]]; then
				cowork_backend='KVM (full VM isolation)'
			fi
			;;
	esac
	_info "Cowork isolation: $cowork_backend"

	# bwrapの追加マウント設定
	_doctor_check_bwrap_mounts

	_doctor_check_device_registry "$config_dir"

	# -- 最近のクラッシュ --
	# アプリ内に「Claudeが繰り返しクラッシュしました」と出る前に
	# GPUプロセスのFATALの兆候 (#583) を示す
	_doctor_check_recent_crashes "$electron_path"

	# -- ログファイル --
	_info "Log file: ${XDG_CACHE_HOME:-$HOME/.cache}/claude-desktop-suse/launcher.log"

	# -- まとめ --
	echo
	if ((_doctor_failures == 0)); then
		echo -e "${_green}${_bold}All checks passed.${_reset}"
	else
		echo -e "${_red}${_bold}${_doctor_failures} check(s) failed.${_reset}"
		echo 'See above for fixes.'
	fi

	return "$_doctor_failures"
}
