#!/usr/bin/env bash
#
# @file launcher-common.sh
# @brief RPMパッケージとAppImageのランチャーが共有する処理をまとめる
#
# 表示バックエンドの判定、Electronに渡す起動引数の組み立て、
# 前回の起動が残したプロセスの後始末、ランチャー設定の読み込みを提供する
# 単体では実行せず、各パッケージのランチャーがsourceして使用する
#
# 読み込み元: /usr/bin/claude-desktop (RPMパッケージ)、AppRun (AppImage)
# 参照するグローバル変数: CLAUDE_USE_WAYLAND、CLAUDE_DISABLE_GPU等の起動設定
# 変更するグローバル変数: WM_CLASS、log_dir、log_file、is_wayland、use_x11_on_wayland
#

# WM_CLASSは--classで渡し、pgrepや/proc/PID/cmdlineでプロセスを照合する目印にのみ使用する
# Chromiumはこれをウィンドウのクラスに使用しない
# 実際のX11のWM_CLASSとWaylandのapp_idは、asarのpackage.jsonにあるdesktopNameで決まる
# .desktopのStartupWMClassも同じ値から作る (#779)
# @@WM_CLASS@@は、パッケージ作成時にscripts/packaging/{rpm,appimage}.shが置き換える
readonly WM_CLASS='@@WM_CLASS@@'

#
# @brief ログが上限を超えたら古い世代に退避し、肥大化を防ぐ
# @global log_file 退避するログファイル (参照のみ)
# @note 起動の途中で実行するため、どの経路でも0を返し、起動を止めない
#
rotate_log_file() {
	[[ -n ${log_file:-} && -f $log_file ]] || return 0

	local max_bytes=$((5 * 1024 * 1024))
	local keep=2 size i

	size=$(stat -c '%s' "$log_file" 2>/dev/null) || return 0
	[[ $size =~ ^[0-9]+$ ]] || return 0
	((size > max_bytes)) || return 0

	for ((i = keep - 1; i >= 1; i--)); do
		[[ -f "$log_file.$i" ]] && \
			mv -f "$log_file.$i" "$log_file.$((i + 1))" 2>/dev/null
	done
	mv -f "$log_file" "$log_file.1" 2>/dev/null || return 0
}

#
# @brief ログの保存先を決め、退避を済ませる
# @global log_dir ログを置くディレクトリ (本関数で設定する)
# @global log_file 追記するログファイル (本関数で設定する)
# @return 0: 準備完了、1: ディレクトリを作成できない
#
setup_logging() {
	log_dir="${XDG_CACHE_HOME:-$HOME/.cache}/claude-desktop-suse"
	mkdir -p "$log_dir" || return 1
	log_file="$log_dir/launcher.log"
	rotate_log_file
	return 0
}

#
# @brief 文字列をASCIIの規則のみで小文字にする
# @param $1 変換する文字列
# @stdout 小文字にした文字列
# @note ${var,,}はロケールに従うため、tr_TRでは大文字のIがドットなしのı (dotless i) になる
#       NIRIがnırı、CINNAMONがcınnamonになって判定から漏れるため (#997)、
#       関数内のみLC_ALL=Cにして、ASCIIの範囲のみを変換する
# @note doctor.shからも呼ぶため、関数名は変えない
#
_ascii_lower() {
	local LC_ALL=C
	printf '%s' "${1,,}"
}

#
# @brief ランチャーのログに1行追記する
# @param $1... 追記するメッセージ
# @global log_file 追記先のログファイル (参照のみ)
# @note claude://のURLは、クエリにもフラグメントにもOAuthやマジックリンクのトークンが載る
#       (例: claude://claude.ai/magic-link?anon_id=..#<token>)
#       そのため、すべてのclaude://のURLでクエリとフラグメントを伏せる
#       スキーム、ホスト、パス、先頭の?または#は残す (GHSA-v8w2-684j-rjqh)
# @note URLスキームは大文字小文字を区別しないため、判定もsedも区別せず一致させる
# @note setup_loggingが未実行でlog_fileが空の場合は、何もしない
#
log_message() {
	[[ -n ${log_file:-} ]] || return 0
	local msg="$*"
	# CLAUDE://等の大文字表記も拾うため、各文字を大文字小文字の両方で一致させる
	# この書き方は、tr_TRのIの変換に影響されない
	if [[ $msg == *[Cc][Ll][Aa][Uu][Dd][Ee]://* ]]; then
		msg=$(printf '%s' "$msg" \
			| sed -E 's#(claude://[^ ?#]*)([?#])[^ ]*#\1\2<redacted>#gI')
	fi
	echo "$msg" >> "$log_file"
}

#
# @brief 表示と入力の判定に使用する環境変数を、まとめてログに残す
# @global log_file 追記先のログファイル (参照のみ)
# @note 不具合報告のたびに環境を聞き直す手間を省く (#548)
# @note 未設定の変数もKEY=の形で残し、記録漏れと区別する
# @note 呼び出し側は、先にsetup_loggingを実行しておくこと
#
log_session_env() {
	local key
	log_message 'env={'
	for key in \
		XDG_SESSION_TYPE \
		WAYLAND_DISPLAY \
		DISPLAY \
		XDG_CURRENT_DESKTOP \
		GTK_IM_MODULE \
		XMODIFIERS \
		QT_IM_MODULE \
		CLAUDE_USE_WAYLAND \
		CLAUDE_TITLEBAR_STYLE \
		CLAUDE_PASSWORD_STORE \
		CLAUDE_GTK_IM_MODULE \
		CLAUDE_DISABLE_GPU \
		CLAUDE_TRAY_USE_DARK_ICON
	do
		log_message "  $key=${!key:-}"
	done
	log_message '}'
}

#
# @brief Waylandセッションかを調べ、X11とWaylandのどちらで起動するかを決める
# @global is_wayland Waylandセッションならtrue (本関数で設定する)
# @global use_x11_on_wayland Wayland上でもXWaylandを使用する場合はtrue (本関数で設定する)
# @note 既定はXWayland
#       上流のglobalShortcut (Ctrl+Alt+Space) が、X11のキーグラブでそのまま動作するため
# @note CLAUDE_USE_WAYLANDは3状態をとる
#       1: ネイティブWaylandを強制する (ホットキーはXDGポータル経由)
#       0: XWaylandを強制し、自動判定しない
#       未設定: コンポジタごとに自動判定する
#
detect_display_backend() {
	is_wayland=false
	[[ -n "${WAYLAND_DISPLAY:-}" ]] && is_wayland=true

	# 既定では、Wayland上でもX11 (XWayland) を使用する
	# クイックウィンドウのホットキーを、globalShortcutのX11のキーグラブで受け取るため
	use_x11_on_wayland=true
	local wayland_override="${CLAUDE_USE_WAYLAND:-}"
	[[ $wayland_override == '1' ]] && use_x11_on_wayland=false

	# 自動でネイティブWaylandにするのはNiriのみ (#226)
	# NiriはXWaylandを持たず、X11バックエンドでは起動できないため
	#
	# GNOMEのWaylandは自動で切り替えない
	# mutterはXWaylandのグローバルキーグラブを扱わなくなった (#404) が、
	# 実績のあるXWaylandから既定を変えると、描画、IME、HiDPIの面でリスクが大きい
	# ネイティブWaylandのglobalShortcutはXDGのGlobalShortcutsポータル経由になり、
	# 動作はコンポジタとポータルの実装に依存する
	# electron/electron#51875 (GNOME 50、Electron 44以前で報告) は、
	# Electron 44のChromium 152で修正済みだが、
	# ポータル側はインストール済みのdesktop idも要求する
	# このビルドのElectron 45とopenSUSE GNOME 50の組み合わせは未検証
	# ポータル経由にする場合は、CLAUDE_USE_WAYLAND=1を指定する
	#
	# SwayとHyprlandも自動で切り替えない
	# XWaylandのキーグラブが動作し続け、wlrootsのポータルにはGlobalShortcutsの実装がないため
	#
	# XDG_CURRENT_DESKTOPは"niri:GNOME"等のコロン区切りの場合があるため、部分一致で調べる
	if [[ $is_wayland == true && $use_x11_on_wayland == true \
		&& $wayland_override != '0' ]]; then
		local desktop="${XDG_CURRENT_DESKTOP:-}"
		desktop=$(_ascii_lower "$desktop")

		if [[ -n "${NIRI_SOCKET:-}" || "$desktop" == *niri* ]]; then
			log_message "Niri detected - forcing native Wayland"
			use_x11_on_wayland=false
		fi
	fi
}

#
# @brief GUIを開ける表示先があるかを確認する
# @return 0: 表示先がある、1: 表示先がない (TTYからの実行等)
#
check_display() {
	[[ -n $DISPLAY || -n $WAYLAND_DISPLAY ]]
}

#
# @brief CLAUDE_TITLEBAR_STYLEをhybrid、native、hiddenのいずれかに決める
# @stdout 決めたスタイル名 (環境変数には書き戻さない)
# @note 未設定や不正な値は、Linuxで推奨するhybridにする
# @note hybridは、OSのウィンドウ枠にwco-shimのアプリ内バーを重ねる
# @note hiddenは上流の枠なしWCO構成
#       LinuxのX11ではクリックが効かないが、Waylandとの比較用に残している
#
_resolve_titlebar_style() {
	local raw="${CLAUDE_TITLEBAR_STYLE:-hybrid}"
	raw=$(_ascii_lower "$raw")
	case "$raw" in
		hybrid|hidden|native) echo "$raw" ;;
		*) echo 'hybrid' ;;
	esac
}

#
# @brief セッションバスのメソッドを、導入済みのコマンドで呼び出す
# @param $1 宛先のバス名
# @param $2 オブジェクトのパス
# @param $3 インターフェース名
# @param $4 メソッド名
# @stdout コマンドごとの形式の応答
# @return 0: 応答あり、それ以外: 応答なし、または呼び出せるコマンドがない
# @note dbus-send (dbus-1-tools) がない環境では、busctl (systemd)、gdbus (glib2-tools) の順に使用する
#
_session_bus_call() {
	if command -v dbus-send &>/dev/null; then
		dbus-send --session --print-reply --reply-timeout=1000 \
			--dest="$1" "$2" "$3.$4"
	elif command -v busctl &>/dev/null; then
		busctl --user --timeout=1 call "$1" "$2" "$3" "$4"
	elif command -v gdbus &>/dev/null; then
		gdbus call --session --timeout 1 \
			--dest "$1" --object-path "$2" --method "$3.$4"
	else
		return 127
	fi 2>/dev/null
}

#
# @brief 利用できるパスワードストアを調べ、--password-storeに渡す値を決める
# @stdout kwallet6、gnome-libsecret、basicのいずれか
# @note safeStorageとCookieの暗号化は、--password-storeで選ぶOSの資格情報ストアに依存する
#       利用できるストアがないと、safeStorage.isEncryptionAvailable()がfalseになる
#       OAuthのトークンは終了時に通知なく破棄され、起動のたびに再認証になる
#       (Cookiesファイルは0バイトのまま) (#593)
# @note 次の順に調べ、最初に一致したものを採用する
#       CLAUDE_PASSWORD_STORE: 利用者の明示指定
#       kwallet6: KDE Plasma 6のキーリング
#       gnome-libsecret: GNOME Keyringやlibsecretの互換ブリッジ
#       basic: 固定の内部鍵 (常に利用できる)
# @note basicは保存データを固定鍵で暗号化するため、
#       保護は~/.config/Claude/のパーミッションのみになる
# @note D-Busのセッションバスが必要 (グラフィカルログインなら満たされる)
#
_detect_password_store() {
	if [[ -n ${CLAUDE_PASSWORD_STORE:-} ]]; then
		echo "$CLAUDE_PASSWORD_STORE"
		return
	fi

	# KDE Plasma 6のキーリング
	if _session_bus_call org.kde.kwalletd6 /modules/kwalletd6 \
		org.kde.KWallet isEnabled \
		| grep -qw 'true'
	then
		echo 'kwallet6'
		return
	fi

	# GNOME KeyringやKWallet 5の互換ブリッジ等
	if _session_bus_call org.freedesktop.secrets /org/freedesktop/secrets \
		org.freedesktop.DBus.Peer Ping >/dev/null
	then
		echo 'gnome-libsecret'
		return
	fi

	# どのキーリングにも接続できないため、固定鍵の方式を使用する
	echo 'basic'
}

#
# @brief 前回の起動がGPUプロセスの異常終了で終わったかを判定する
# @global log_file 読み込むログファイル (参照のみ)
# @return 0: GPUの異常終了あり、1: それ以外
# @note 先にsetup_loggingを実行しておくこと
# @note ランチャーは現セッションの見出しを先に書くため、
#       前回の起動はログの最後から2番目のセクションになる
# @note --disable-gpuで復旧した起動は、GPUの異常を出力しない
#       異常終了の痕跡のみを調べると次の起動でGPUを有効に戻し、
#       壊れたハードウェアでは異常終了と復旧を繰り返す
#       そこでランチャーの「GPUを無効にした」記録も手掛かりにし、復旧した状態を維持する
#       ハードウェアアクセラレーションを再試行するには、CLAUDE_DISABLE_GPU=0を指定する
# @note セクションの見出しは、RPMパッケージがLauncher Start、AppImageがAppImage Start
# @note ログを退避した起動では、本体のログに現セッションしかなく、
#       前回の起動は.1の最後のセクションになる
#       本体のセクションが2つ未満で.1がある場合は走査が3を返すため、
#       .1と本体を繋げて走査し直す (claude-desktop-debian #946から移植)
#
_previous_launch_hit_gpu_fatal() {
	[[ -f ${log_file:-} ]] || return 1

	local rotated="$log_file.1" defer=0 status
	[[ -f $rotated ]] && defer=1

	_scan_gpu_fatal_sections "$defer" "$log_file"
	status=$?
	((status == 3)) || return "$status"
	_scan_gpu_fatal_sections 0 "$rotated" "$log_file"
}

#
# @brief _previous_launch_hit_gpu_fatalの本体
#        ログを1回走査する
# @param $1 1の場合、セクションが2つ未満なら3を返す (退避ファイルがある場合に指定する)
# @param $2... 走査するログファイル (古い順)
# @return 0: 該当あり、1: 該当なし、3: セクション不足
# @note セクションごとに、次の3種類の痕跡を調べる
#       GPUプロセスの起動失敗、GPUプロセス使用不可、GPUを無効にした記録
#       起動失敗と使用不可の両方がある場合か、無効にした記録がある場合に該当する
#
_scan_gpu_fatal_sections() {
	local defer=$1
	shift

	awk -v defer="$defer" '
		/^--- Claude Desktop (Launcher|AppImage) Start( \(NixOS\))? ---$/ {
			section++
			prev_failed = cur_failed
			prev_notusable = cur_notusable
			prev_prevfatal = cur_prevfatal
			cur_failed = 0
			cur_notusable = 0
			cur_prevfatal = 0
			next
		}
		{
			if (index($0,
				"GPU process launch failed: error_code=")) {
				cur_failed = 1
			}
			if (index($0,
				"GPU process isn'\''t usable. Goodbye.")) {
				cur_notusable = 1
			}
			if (index($0,
				"Previous launch hit GPU process FATAL")) {
				cur_prevfatal = 1
			}
		}
		END {
			if (section < 2 && defer) {
				exit 3
			}
			if (section >= 2) {
				t_failed = prev_failed
				t_notusable = prev_notusable
				t_prevfatal = prev_prevfatal
			} else if (section == 1) {
				t_failed = cur_failed
				t_notusable = cur_notusable
				t_prevfatal = cur_prevfatal
			} else {
				exit 1
			}
			if ((t_failed && t_notusable) || t_prevfatal) {
				exit 0
			}
			exit 1
		}
	' "$@"
}

#
# @brief Chromiumの名前空間サンドボックスを使用できない理由を調べる
# @stdout 使用できない理由 (使用できる場合は出力なし)
# @return 0: 使用できない、1: 使用できる
# @note AppImageはnosuidのFUSEマウントから実行するため、setuidのchrome-sandboxは使用できず、
#       名前空間サンドボックスのみが選択肢になる
# @note 次のsysctlを順に調べ、制限されていれば理由を返す
#       user.max_user_namespacesが0か不在: 無効、またはCONFIG_USER_NSなし
#       kernel.unprivileged_userns_clone=0: Debian系やlinux-hardenedの設定
#       kernel.apparmor_restrict_unprivileged_userns=1: Ubuntu 24.04以降等の設定
#       (AppImageの/tmp/.mount_*にはプロファイルを適用できず、制限が残る)
# @note sysctlでは分からない制限 (Dockerの既定のseccomp、distrobox、toolbox) もある
#       どれにも該当しなければ、Chromiumのzygoteに必要な名前空間 (user、pid、net) を
#       実際に作成して確かめる (所要時間は数ミリ秒)
# @note unshareが応答しなくてもランチャーが停止しないよう、
#       _CLAUDE_UNSHARE_TIMEOUT秒 (既定5) で打ち切る
# @note util-linuxのunshareがない環境では、sysctlの判定のみを使用する
# @note テストでは、_CLAUDE_USERNS_MAX、_CLAUDE_USERNS_CLONE、_CLAUDE_USERNS_AA、
#       _CLAUDE_UNSHARE、_CLAUDE_UNSHARE_TIMEOUTで差し替える
#
_userns_sandbox_block_reason() {
	local max_path="${_CLAUDE_USERNS_MAX:-/proc/sys/user/max_user_namespaces}"
	local clone_path="${_CLAUDE_USERNS_CLONE:-/proc/sys/kernel/unprivileged_userns_clone}"
	local aa_path="${_CLAUDE_USERNS_AA:-/proc/sys/kernel/apparmor_restrict_unprivileged_userns}"
	local val=''

	[[ -r $max_path ]] && val=$(<"$max_path")
	if [[ ! $val =~ ^[0-9]+$ || $val -eq 0 ]]; then
		echo 'user namespaces disabled (user.max_user_namespaces=0)'
		return 0
	fi
	val=''
	[[ -r $clone_path ]] && val=$(<"$clone_path")
	if [[ $val == '0' ]]; then
		echo 'unprivileged user namespaces disabled' \
			'(kernel.unprivileged_userns_clone=0)'
		return 0
	fi
	val=''
	[[ -r $aa_path ]] && val=$(<"$aa_path")
	if [[ $val == '1' ]]; then
		echo 'user namespaces restricted by AppArmor' \
			'(kernel.apparmor_restrict_unprivileged_userns=1)'
		return 0
	fi

	local unshare_bin="${_CLAUDE_UNSHARE:-unshare}" err
	local probe_timeout="${_CLAUDE_UNSHARE_TIMEOUT:-5}"
	command -v "$unshare_bin" &> /dev/null || return 1

	local -a probe=("$unshare_bin" --user --map-root-user --pid --net \
		--fork true)
	if [[ $probe_timeout =~ ^[0-9]+$ ]] && command -v timeout &> /dev/null; then
		probe=(timeout "$probe_timeout" "${probe[@]}")
	fi
	if ! err=$("${probe[@]}" 2>&1 > /dev/null); then
		err=${err%%$'\n'*}
		echo "user namespace creation failed${err:+ ($err)}"
		return 0
	fi
	return 1
}

#
# @brief 表示環境と設定から、Electronに渡す引数を組み立てる
# @param $1 パッケージ形式 (appimageかrpm、--no-sandboxの判断に使用する)
# @global is_wayland、use_x11_on_wayland 判定した表示環境 (参照のみ)
# @global electron_args 組み立てた引数を格納する配列 (本関数で設定する)
# @note 先にdetect_display_backendを実行しておくこと
#
build_electron_args() {
	local package_type="${1:-rpm}"

	electron_args=()

	# Chromiumは複数の--enable-featuresのうち最後の1つしか読み込まないため、
	# 機能をここに集め、関数の最後に1つのカンマ区切りの値で渡す
	local enable_features=()

	# AppImageのFUSEマウントはnosuidのため、setuidのchrome-sandboxは使用できないが、
	# Chromiumの名前空間サンドボックスは使用できる
	# --no-sandboxを渡すのは、ユーザー名前空間を使用できない場合のみ
	# この場合に渡さないと、Chromiumは起動時に異常終了する
	# 判定ではsysctlの確認に加えて実際に名前空間を作成するため、
	# コンテナのseccompによる制限も検出する
	# CLAUDE_FORCE_SANDBOX=1なら、使用できないと判定してもサンドボックスを残す
	# 参照: #884、#804
	local userns_block
	if [[ $package_type == 'appimage' ]] \
		&& userns_block=$(_userns_sandbox_block_reason); then
		if [[ ${CLAUDE_FORCE_SANDBOX:-} == '1' ]]; then
			log_message 'CLAUDE_FORCE_SANDBOX=1 - keeping Chromium' \
				"sandbox enabled despite: $userns_block"
		else
			electron_args+=('--no-sandbox')
			log_message "Chromium sandbox disabled: $userns_block"
		fi
	fi

	# CLAUDE_TITLEBAR_STYLEに応じて引数を選ぶ
	#   hybrid (既定)、native: --disable-features=CustomTitlebarを付ける
	#     ChromiumのCSDタイトルバーが、デスクトップ環境のウィンドウ枠と競合するのを防ぐ
	#     どちらもframe:trueで動作する
	#   hidden: WindowControlsOverlayを有効にする
	#     WCOはWindowsとmacOSでは既定で有効だが、LinuxのChromiumでは無効
	#     有効にしないと、titleBarOverlayがページ側で通知なく無視される
	local _tb
	_tb=$(_resolve_titlebar_style)
	if [[ $_tb == 'hidden' ]]; then
		enable_features+=('WindowControlsOverlay')
	else
		electron_args+=('--disable-features=CustomTitlebar')
	fi

	# --classはプロセスの目印としてのみ渡す (#647、#652)
	# Chromiumはウィンドウのクラスに使用せず、
	# .desktopのStartupWMClassはasarのdesktopNameから決まる (#779)
	electron_args+=("--class=$WM_CLASS")

	# safeStorageとCookieの暗号化には、--password-storeで選ぶシステムのキーリングが必要
	# 指定しないと、キーリングのデーモンが動作中でも暗号化不可と判定される場合があり、
	# OAuthのトークンが終了時に破棄されて、起動のたびに再認証になる
	# そのため、起動時に利用できるストアを調べて渡す (#593)
	local pw_store
	pw_store=$(_detect_password_store)
	electron_args+=("--password-store=${pw_store}")
	log_message "Password store: ${pw_store}"

	# XRDPのリモートセッションはGPUを利用できず、GPU合成を有効にすると真っ白な画面になる
	# XRDP_SESSION (xrdpのセッション初期化が設定する) と、loginctlのセッション種別で判定する
	# xrdp-sesmanはローカルセッションのホストでも動作するため、pgrepでは探さない (#319)
	local rdp_session_type=''
	[[ -n ${XDG_SESSION_ID:-} ]] && rdp_session_type=$(
		loginctl show-session "$XDG_SESSION_ID" \
			-p Type --value 2>/dev/null
	)
	# XRDPとCLAUDE_DISABLE_GPUのいずれかに該当すれば、GPUを無効にする
	# --disable-gpuを二重に追加しないため、判定結果は1つの変数にまとめる
	local _disable_gpu=false
	if [[ -n ${XRDP_SESSION:-} || $rdp_session_type == xrdp ]]; then
		_disable_gpu=true
		log_message 'XRDP session detected - GPU compositing disabled'
	fi
	# CLAUDE_DISABLE_GPU=1は、ChromiumのGPUプロセスがFATALで落ち続ける場合の回避策 (#583)
	# 上流の設定画面でハードウェアアクセラレーションを無効にするのと同じ効果がある
	# 落ち続ける状況では設定画面を開けないため、環境変数でも指定できる
	if [[ -v CLAUDE_DISABLE_GPU ]]; then
		if [[ ${CLAUDE_DISABLE_GPU} == '1' ]]; then
			_disable_gpu=true
			log_message \
				'CLAUDE_DISABLE_GPU=1 - hardware acceleration disabled'
		fi
	elif _previous_launch_hit_gpu_fatal; then
		_disable_gpu=true
		log_message \
			'Previous launch hit GPU process FATAL - disabling GPU'
	fi
	# Chromiumのソフトウェアラスタライザは無効にしない
	# ハードウェアGPUと両方を無効にすると、
	# 「GPU process isn't usable」で停止し、復帰できない場合がある
	[[ $_disable_gpu == true ]] && electron_args+=('--disable-gpu')

	# X11セッションでは、表示バックエンドの引数は不要
	if [[ $is_wayland != true ]]; then
		log_message 'X11 session detected'
	else
		# Waylandセッションでは、RPMパッケージはXWaylandでもネイティブでも--no-sandboxが必要
		# AppImageは、上のユーザー名前空間の判定で決めている
		# CLAUDE_FORCE_SANDBOX=1は、CLAUDE_DISABLE_GPUと同様の明示的な回避策
		# setuidのchrome-sandboxが正常に動作する環境で、サンドボックスを残すために使用する
		if [[ ${CLAUDE_FORCE_SANDBOX:-} == '1' && $package_type == 'rpm' ]]; then
			log_message \
				'CLAUDE_FORCE_SANDBOX=1 - keeping Chromium sandbox enabled on Wayland'
		elif [[ $package_type == 'rpm' ]]; then
			electron_args+=('--no-sandbox')
		fi

		if [[ $use_x11_on_wayland == true ]]; then
			# XWayland経由のX11を使用する
			# globalShortcutはX11のキーグラブで動作する
			log_message 'Using X11 backend via XWayland (for global hotkey support)'
			electron_args+=('--ozone-platform=x11')
		else
			# ネイティブWaylandでは、globalShortcutをXDGのGlobalShortcutsポータル経由にする
			# この機能はWaylandのozoneプラットフォームが必要で、XWayland上では無効 (Electron 35以降)
			# mutterがXWaylandのグラブを扱わないGNOMEの問題 (#404) は、これで解決する
			# ポータルにGlobalShortcutsの実装がないコンポジタ (wlroots等) では、何も起きず害もない
			log_message 'Using native Wayland backend (global shortcuts via XDG portal)'
			enable_features+=(
				'UseOzonePlatform'
				'WaylandWindowDecorations'
				'GlobalShortcutsPortal'
			)
			electron_args+=('--ozone-platform=wayland')
			electron_args+=('--enable-wayland-ime')
			electron_args+=('--wayland-text-input-version=3')
			# システム全体のGDK_BACKEND=x11が残っていると、GTKがWaylandコンポジタに接続できず、
			# HiDPIでのぼやけた描画や起動失敗の原因になるため、上書きする
			export GDK_BACKEND=wayland
		fi
	fi

	# 集めた機能を1つの引数にまとめて渡す (理由はenable_featuresの宣言箇所を参照)
	if [[ ${#enable_features[@]} -gt 0 ]]; then
		local IFS=','
		electron_args+=("--enable-features=${enable_features[*]}")
	fi
}

#
# @brief コマンドラインがClaude DesktopのUIのメインプロセスかを判定する
# @param $1 /proc/PID/cmdlineを空白で連結した文字列
# @return 0: UIのメインプロセス、1: それ以外
# @note app.asarは目印にならない
#       #700以降、ランチャーは引数で渡さず、Electronがresources/から自動で読み込むため、
#       cmdlineに現れない
# @note RPMパッケージとAppImageに共通する目印は、build_electron_argsが渡す--class=$WM_CLASS
#       Chromiumはexecしたargvを/proc/PID/cmdlineに残し、
#       --type=付きの子プロセスには--classを引き継がない (実測)
# @note 呼び出し側がtr '\0' ' 'で連結するため、各引数の末尾は空白になる
#       末尾の空白まで照合し、ClaudeDev等の紛らわしいクラス名を除外する
_claude_desktop_ui_cmdline_matches() {
	local cmdline="$1"

	# coworkデーモン (--classを持たないが念のため) と、
	# Chromiumのヘルパー (zygote、renderer、gpu、utility等) は対象外
	[[ $cmdline == *cowork-vm-service* ]] && return 1
	[[ $cmdline == *cowork-linux-helper* ]] && return 1
	[[ $cmdline == *--type=* ]] && return 1

	[[ $cmdline == *"--class=$WM_CLASS "* ]]
}

#
# @brief --classの目印を持つUIのプロセスIDを列挙する
# @global WM_CLASS (参照のみ)
# @return 0: 常に成功 (該当がなければ出力なし)
# @note pgrep -f 'claude-desktop'では判定できない
#       次のプロセスにも一致し、UIが動作中と誤認すると後始末が誤動作する
#       ランチャー自身のbash (cmdlineに/usr/bin/claude-desktopを含む)、
#       クラッシュ後に停止やゾンビのまま残ったランチャーのbash、coworkデーモン
# @note 対象はcmdlineに--classの目印を持つプロセス
#       (_claude_desktop_ui_cmdline_matchesを参照)
#       ランチャー自身のbashとその親は除く
# @note 停止やゾンビでないかは、_claude_desktop_own_ui_is_aliveが確認する
_claude_desktop_ui_pids() {
	local pid cmdline
	for pid in \
		$(pgrep -u "$(id -u)" -f -- "--class=$WM_CLASS" 2>/dev/null); do
		# ランチャー自身のbashとその親は除く
		[[ $pid == "$$" || $pid == "$PPID" ]] && continue
		cmdline=$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline") \
			|| continue
		_claude_desktop_ui_cmdline_matches "$cmdline" || continue
		printf '%s\n' "$pid"
	done
}

#
# @brief /proc/PID/statusからプロセス状態の文字 (R、S、T、t、Z等) を取り出す
# @param $1 対象のPID
# @return 0: 取得成功、1: 取得失敗
_proc_state() {
	local key value rest
	while read -r key value rest; do
		if [[ $key == 'State:' ]]; then
			printf '%s' "$value"
			return 0
		fi
	done 2>/dev/null < "/proc/$1/status"
	return 1
}

#
# @brief このユーザーのClaude DesktopのUIが動作中かを判定する
# @return 0: 自前か他のビルドのUIが動作中、1: どちらもない
# @note 動作していないと判定した場合のみヘルパーを終了させるため、2つの方法で調べる
# @note 自前のUIは--class=$WM_CLASSを持つ (_claude_desktop_own_ui_is_alive)
#       併存する別のビルド (Anthropicの公式パッケージや上流claude-desktop-debianのRPM) は
#       claude-desktopというELFを実行し、--classを持たない場合があるため、
#       そのメインプロセスも動作中とみなす
# @note 広めに判定しても後片付けを見送るのみで、害はない
_claude_desktop_ui_is_alive() {
	_claude_desktop_own_ui_is_alive || _claude_desktop_any_main_is_alive
}

#
# @brief 自前のランチャーのUIが、停止やゾンビでなく動作中かを調べる
# @global WM_CLASS (参照のみ)
# @return 0: 動作中、1: なし
# @note 自前のcoworkデーモンの親になるのはこのUIのみのため、
#       doctorは後片付けより狭いこの判定を使用する
_claude_desktop_own_ui_is_alive() {
	local pid state
	for pid in $(_claude_desktop_ui_pids); do
		# 停止 (T/t) とゾンビ (Z) は、動作中とみなさない
		state=$(_proc_state "$pid") || continue
		[[ $state == T || $state == t || $state == Z ]] && continue
		# 動作中のElectronのUIがある
		return 0
	done
	return 1
}

#
# @brief このユーザーのclaude-desktopのメインプロセスが、起動元を問わず動作中かを調べる
# @return 0: 動作中、1: なし
# @note 自前のビルドはnpmのElectronバイナリ (exe名はelectron) を実行するため、
#       --classの判定で足りる
#       ここではElectronのELFをclaude-desktopという名前で同梱するビルドを検出する
# @note 次の条件をすべて満たすプロセスを、メインプロセスとする
#       exe名がclaude-desktop (更新で実体が入れ替わった場合の" (deleted)"は除いて比較する)
#       --type=がない (Chromiumのヘルパーは、同じバイナリに--type=が付く)
#       Nodeとして実行していない (ELECTRON_RUN_AS_NODE=1でない)
#       ランチャーのスクリプトは、exeがbashのため対象外
_claude_desktop_any_main_is_alive() {
	local pid exe cmdline state
	for pid in $(pgrep -u "$(id -u)" -x claude-desktop 2>/dev/null); do
		[[ $pid == "$$" || $pid == "$PPID" ]] && continue
		exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || continue
		exe=${exe% (deleted)}
		[[ ${exe##*/} == claude-desktop ]] || continue
		cmdline=$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline") \
			|| continue
		[[ $cmdline == *--type=* ]] && continue
		# Nodeとして動作するElectron (forkやMCPサーバー) は、exeが同じで--type=もないため、ここで除外する
		# 数えると、残った孤児を「UIあり」と誤判定し、後片付けされなくなる
		# environを読み取れない場合は、安全側の「動作中」とする
		tr '\0' '\n' 2>/dev/null < "/proc/$pid/environ" \
			| grep -qx 'ELECTRON_RUN_AS_NODE=1' && continue
		state=$(_proc_state "$pid") || continue
		[[ $state == T || $state == t || $state == Z ]] && continue
		return 0
	done
	return 1
}

#
# @brief /proc/PID/statの指定フィールドを出力する
# @param $1 対象のPID
# @param $2 "(comm)"より後ろのフィールドの添字 (0始まり)
# @return 0: 取得成功、1: 取得失敗
# @note commは空白や括弧を含む場合があるため、最後の") "で分割する
# @note 添字0は状態 (proc(5)の第3フィールド)、2はプロセスグループ、
#       19は起動時刻 (システム起動からのクロック刻み数)
_proc_stat_field() {
	local stat
	local -a fields
	{ read -r stat < "/proc/$1/stat"; } 2>/dev/null || return 1
	read -r -a fields <<< "${stat##*) }"
	[[ -n ${fields[$2]:-} ]] || return 1
	printf '%s' "${fields[$2]}"
}

#
# @brief PIDが起動時刻の一致する同じプロセスで、ゾンビでないかを判定する
# @param $1 対象のPID
# @param $2 期待する起動時刻 (proc(5)の第22フィールド)
# @return 0: 同じプロセス、1: 別のプロセスか取得失敗
# @note PIDが再利用された別のプロセスと区別する
_pid_is_same_process() {
	local stat
	local -a fields
	{ read -r stat < "/proc/$1/stat"; } 2>/dev/null || return 1
	read -r -a fields <<< "${stat##*) }"
	[[ ${fields[0]:-} != Z && ${fields[19]:-} == "$2" ]]
}

#
# @brief 対象を起動時刻で特定し、SIGTERM、SIGKILLの順に終了させる
# @param $1 ログに残すラベル
# @param $2... 対象のPID
# @return 0: 常に成功 (対象がなくても成功)
# @note SIGTERMの後に最大約2秒待機し、残ったプロセスにSIGKILLを送る
# @note SIGKILLの前に、起動時刻で同じプロセスかを再確認する
#       待機中に終了したプロセスのPIDは再利用され得るため、無関係なプロセスを終了させない
_kill_pids_escalating() {
	local label="$1"
	shift
	local pid start i alive=false waited=0
	local -a pids=() starts=()

	for pid in "$@"; do
		start=$(_proc_stat_field "$pid" 19) || continue
		pids+=("$pid")
		starts+=("$start")
	done
	[[ ${#pids[@]} -gt 0 ]] || return 0

	for i in "${!pids[@]}"; do
		kill "${pids[i]}" 2>/dev/null || true
	done

	while ((waited < 20)); do
		alive=false
		for i in "${!pids[@]}"; do
			if _pid_is_same_process "${pids[i]}" "${starts[i]}"; then
				alive=true
				break
			fi
		done
		[[ $alive == false ]] && break
		sleep 0.1
		waited=$((waited + 1))
	done

	if [[ $alive == true ]]; then
		for i in "${!pids[@]}"; do
			_pid_is_same_process "${pids[i]}" "${starts[i]}" \
				&& kill -KILL "${pids[i]}" 2>/dev/null
		done
		log_message "$label (SIGKILL, PIDs: ${pids[*]})"
	else
		log_message "$label (PIDs: ${pids[*]})"
	fi
	return 0
}

#
# @brief 実行ファイルが実行中に置き換えられた (削除された) かを判定する
# @param $1 対象のPID
# @return 0: 置き換えあり、1: 置き換えなし、または判定不可
# @note 実行中のバイナリが削除されると、カーネルは/proc/PID/exeに" (deleted)"を付ける
#       UIを起動したままzypper upで更新すると、この状態になる
# @note readlink -fは使用しない
#       パスを正規化するため、インストール先のディレクトリごと消えた場合
#       (パッケージの移行やレイアウト変更) に失敗し、置き換えを見逃す
# @note --classの目印のみでは、自前のプロセスと断定できない
#       --class=Claudeを付けた別のElectronアプリも一致し、更新されていれば終了させてしまう
#       そのため、実行ファイルがclaude-desktopのツリー
#       (RPMパッケージは/usr/lib/claude-desktop/) にあるか、
#       名前がclaude-desktopであることも条件にする
_claude_desktop_ui_is_replaced() {
	local exe_path

	exe_path=$(readlink "/proc/$1/exe" 2>/dev/null) || return 1
	[[ $exe_path == *' (deleted)' ]] || return 1
	exe_path=${exe_path% (deleted)}
	[[ $exe_path == */claude-desktop/* \
		|| ${exe_path##*/} == claude-desktop ]]
}

#
# @brief プロセスが~/.config/ClaudeのSingletonLockを保持し得るかを判定する
# @param $1 対象のPID
# @return 0: 保持し得る (読み取れない場合も含む)、1: 保持し得ない
# @note ロックはすべてのClaude Desktopのビルドで共有するため、実行ファイルのパスで判定する
#       RPMパッケージは/usr/lib/claude-desktop/node_modules/electron/dist/electron、
#       AppImageはFUSEマウント内の同じ構成
#       (/tmp/.mount_claude*/usr/lib/node_modules/electron/dist/electron) を実行する
#       マウント先の名前は、AppImageのファイル名の先頭を含む
#       他のビルドは.../claude-desktop/claude-desktopを実行する
#       無関係なElectronアプリを除くため、パスにClaudeを含むことを条件にする
# @note 名前を変えたAppImageや展開して実行する場合 (squashfs-root/) は、
#       パスにClaudeが現れないため、--class=$WM_CLASSの目印も条件に加える
# @note /proc/PID/exeを読み取れない場合は、動作中とする
#       (ゾンビや、setuidバイナリをexecしてdump不可になったプロセス)
#       古いロックが残ってもElectronが次回起動時に削除するが、
#       誤って古いと判定すると、doctorが使用中のロックの削除を案内してしまう
_pid_is_claude_desktop() {
	local exe cmdline
	exe=$(readlink "/proc/$1/exe" 2>/dev/null) || return 0
	case "$exe" in
		# ClaudeのツリーかAppImageのマウント先
		*claude-desktop* | */.mount_[Cc]laude*)
			return 0
			;;
	esac
	cmdline=$(tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline") || return 0
	_claude_desktop_ui_cmdline_matches "$cmdline"
}

#
# @brief 実行ファイルが置き換えられたUIを段階的に終了させる
# @return 0: 常に成功
# @note 残したままにすると、古いプロセスが単一インスタンスのロックを保持し続け、
#       更新後のビルドが起動せず、何も起きないように見える
# @note AppImageでは何もしない
#       バイナリはFUSEマウント内にあり、.AppImageファイルを置き換えてもマウントは有効なため、
#       /proc/PID/exeに" (deleted)"が付かない
cleanup_replaced_desktop_ui() {
	local pids=() pid
	for pid in $(_claude_desktop_ui_pids); do
		_claude_desktop_ui_is_replaced "$pid" || continue
		pids+=("$pid")
	done

	[[ ${#pids[@]} -gt 0 ]] || return 0

	_kill_pids_escalating 'Killed replaced Claude Desktop UI' \
		"${pids[@]}"
}

#
# @brief PIDが自前のcowork-vm-serviceデーモンかを、引数の並びで判定する
# @param $1 対象のPID
# @return 0: デーモン、1: それ以外
# @note 部分文字列の一致では判定しない
#       エディタやtail -f、ファイル名を指定したのみのシェルにも一致し、
#       後片付けがSIGKILLしてしまう
# @note デーモンの起動形式は次の2つ
#       自動起動 (cowork.shのパッチがfork()する、ELECTRON_RUN_AS_NODE=1):
#       <electron> [nodeのオプション] <resourcesPath>/app.asar.unpacked/cowork-vm-service.js
#       手動起動: node <path>
#       どちらもargv[0]はインタプリタで、スクリプトの前に置けるのは"-"で始まるオプションのみ
# @note 引数の境目を保つため、cmdlineはNULで分割して配列にする
_is_cowork_fallback_daemon() {
	local -a argv
	local i
	mapfile -d '' argv 2>/dev/null < "/proc/$1/cmdline" || return 1

	case ${argv[0]##*/} in
		# パッチのforkと手動起動で使用するインタプリタ
		# openSUSEの/usr/bin/nodeは、node24等のバージョン付きの実体をexecし直す
		electron | node | nodejs | node[0-9] | node[0-9][0-9])
			;;
		*)
			# それ以外は対象外
			return 1
			;;
	esac

	for ((i = 1; i < ${#argv[@]}; i++)); do
		# スクリプトに到達したら、デーモンと確定する
		[[ ${argv[i]} == */cowork-vm-service.js ]] && return 0
		# スクリプトより前に置けるのは、"-"で始まるオプションのみ
		[[ ${argv[i]} == -* ]] || return 1
	done
	return 1
}

#
# @brief このユーザーのcoworkデーモンのPIDを1行ずつ出力する
# @return 0: 常に成功 (該当がなければ出力なし)
# @note pgrepで候補を絞り、_is_cowork_fallback_daemonで判定する
#       ランチャー自身のbashとその親は除く
_cowork_fallback_daemon_pids() {
	local pid
	for pid in \
		$(pgrep -u "$(id -u)" -f 'cowork-vm-service\.js' 2>/dev/null); do
		[[ $pid == "$$" || $pid == "$PPID" ]] && continue
		_is_cowork_fallback_daemon "$pid" || continue
		printf '%s\n' "$pid"
	done
}

#
# @brief UIが動作していなければ、残ったcoworkデーモンを終了させる
# @return 0: 常に成功
# @note クラッシュや異常終了の後、デーモンがElectronのUIより長く残る場合がある
#       残ったデーモンは、~/.config/Claude/Local Storage/のLevelDBのロックと、
#       $XDG_RUNTIME_DIR/cowork-vm-service.sockのUNIXソケットを保持し続ける
#       そのため次の起動は、通知なく終了するか、古いデーモンに接続して真っ白な画面で止まる
# @note デーモンが残したファイルを後で削除できるよう、
#       cleanup_stale_lockとcleanup_stale_cowork_socketより先に実行する
cleanup_orphaned_cowork_daemon() {
	local -a pids
	mapfile -t pids < <(_cowork_fallback_daemon_pids)
	[[ ${#pids[@]} -gt 0 ]] || return 0

	# UIが動作中なら、デーモンは正常なので終了させない
	# pgrep -f 'claude-desktop'やapp.asarで判定しない理由は、
	# _claude_desktop_ui_pidsと_claude_desktop_ui_cmdline_matchesを参照
	if _claude_desktop_ui_is_alive; then
		return 0
	fi

	# UIがないので、孤児のデーモンを終了させる
	# SIGTERMの約2秒後に残っていればSIGKILLするため、
	# 次のcleanup_stale_cowork_socketは、デーモンがない状態で実行される
	_kill_pids_escalating 'Killed orphaned cowork-vm-service daemon' \
		"${pids[@]}"
}

#
# @brief コマンドラインがClaude Desktopのヘルパーかを判定する
# @param $1 /proc/PID/cmdlineを空白で連結した文字列
# @global APPDIR (参照のみ、AppImageでのみ設定される)
# @return 0: ヘルパー、1: それ以外
# @note 実行中のバイナリはargv[0] (最初の空白まで) で判定し、文字列全体では判定しない
#       バイナリ名を引数に指定したのみのプロセスを終了させないため
#       (gdb .../chrome_crashpad_handler core、coredumpctl gdb、エディタ、less)
# @note argv[0]に空白がある場合は一致しないのみで、誤って一致することはない
#       RPMパッケージのインストール先に空白はなく、
#       空白を含むパスにマウントしたAppImageは、後片付けの対象外になるのみ
# @note coworkデーモンはここで判定しない
#       部分文字列の一致は、スクリプトを開いたエディタやtail -fにも当てはまるため、
#       cleanup_stale_desktop_helpersが_is_cowork_fallback_daemonで判定する
_desktop_helper_cmdline_matches() {
	local cmdline="$1"
	local config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/Claude"

	local argv0="${cmdline%% *}"
	local appimage_tree=''
	[[ -n ${APPDIR:-} ]] && appimage_tree="$APPDIR/usr/lib/"

	case "$argv0" in
		# coworkのLinuxヘルパー
		*cowork-linux-helper*)
			return 0
			;;
		# 自前のツリーのCrashpad
		*/usr/lib/claude-desktop/*chrome_crashpad_handler*)
			# Crashpadは監視対象のブラウザより長く残る設計で、--type=も付かないため、
			# 下の--type=の判定では検出できない
			# /usr/lib/chromium/chrome_crashpad_handler等の無関係なプロセスを除くため、
			# パスの前方一致で自前のツリーに限定する
			return 0
			;;
	esac

	# 自前のAppImageのマウント内に残ったCrashpad
	# AppRunが終了すると、直ちにAppDirがアンマウントされる
	# crashpadのコードはそのマウントからmmapされているため、
	# 先に終了させないと、終了のたびにSIGBUSのコアダンプが残る
	# 対象は今回の起動の$APPDIRのみで、他の/tmp/.mount_*は含めない
	if [[ -n $appimage_tree && $argv0 == "$appimage_tree"* \
		&& $argv0 == *chrome_crashpad_handler* ]]; then
		return 0
	fi

	# Chromium自身のヘルパーは、argv[0]が自前のツリー内で、--type=を持つものが対象
	# ツリーの一致のみでは、Chromeが起動して寿命を管理するヘルパー
	# (Claude Desktopの管理外) にも一致してしまう
	if [[ $argv0 == */usr/lib/claude-desktop/* \
		|| ( -n $appimage_tree && $argv0 == "$appimage_tree"* ) ]]; then
		[[ $cmdline == *--type=* ]] && return 0
	fi

	# 自前のプロファイルを渡されたChromiumヘルパー
	# argv[0]がelectron (自前のnpmのElectron) かclaude-desktopで、
	# --type=と自前の--user-data-dirを持つものが対象
	# chromium --user-data-dir=~/.config/Claude等、
	# 同じプロファイルを指定したのみのプロセスは一致しない
	case ${argv0##*/} in
		electron | claude-desktop)
			if [[ $cmdline == *--type=* \
				&& $cmdline == *"--user-data-dir=$config_dir "* ]]; then
				return 0
			fi
			;;
	esac

	# 拡張機能のサーバーはここで判定せず、cleanup_stale_desktop_helpersで
	# _is_claude_extension_serverが引数の並びから判定する
	# $config_dir/Claude Extensions/の部分文字列は、
	# 拡張機能のファイルを開いたpagerやエディタ、rgにも一致するため
	return 1
}

#
# @brief PIDが拡張機能のMCPサーバーかを、引数の並びで判定する
# @param $1 対象のPID
# @return 0: サーバー、1: それ以外
# @note 部分文字列の一致では判定しない
#       argv[0]がインタプリタで、argv[1]か--directoryの値が
#       拡張機能のディレクトリ配下にあるものが対象
#       アプリがシステムのランタイムで起動する場合の形式
#       (node <ext>/server/index.js、uv run --directory <ext> ...)
# @note 同梱のNodeを使用する場合は、次のいずれかの形式になる
#       utilityProcess (--type=utility、_desktop_helper_cmdline_matchesのツリーの判定で検出する)
#       npmのelectronバイナリをELECTRON_RUN_AS_NODE=1で実行 (ここでインタプリタとして扱う)
#       後者はenvironを読み取れない場合、一致しない
# @note 既知の見逃し: 拡張機能のディレクトリをカレントにして、相対パスの引数のみで
#       起動したサーバーは、argvにそのパスが現れないため一致しない
# @note ディレクトリ名に空白を含むため、cmdlineはNULで分割して配列にする
_is_claude_extension_server() {
	local ext_dir="${XDG_CONFIG_HOME:-$HOME/.config}/Claude/Claude Extensions/"
	local -a argv
	local i
	mapfile -d '' argv 2>/dev/null < "/proc/$1/cmdline" || return 1

	case ${argv[0]##*/} in
		# システムのランタイムで動作するサーバー
		node | node[0-9] | node[0-9][0-9] | python* | uv | uvx | bun | deno)
			;;
		# 同梱のElectronをNodeとして実行する場合
		electron | claude-desktop)
			tr '\0' '\n' 2>/dev/null < "/proc/$1/environ" \
				| grep -qx 'ELECTRON_RUN_AS_NODE=1' || return 1
			;;
		*)
			# それ以外のバイナリは対象外
			return 1
			;;
	esac

	# スクリプトの引数が拡張機能のディレクトリ配下なら確定する
	[[ ${argv[1]:-} == "$ext_dir"* ]] && return 0
	# uv run --directory <ext>等、ディレクトリを指定する形式も調べる
	for ((i = 1; i < ${#argv[@]}; i++)); do
		case ${argv[i]} in
			# --directory=<ext>の形式
			--directory=*)
				[[ ${argv[i]#--directory=} == "$ext_dir"* ]] && return 0
				;;
			# --directory <ext>の形式
			--directory)
				[[ ${argv[i + 1]:-} == "$ext_dir"* ]] && return 0
				;;
		esac
	done
	return 1
}

#
# @brief 起動時のプロセスグループを記録するファイルのパスを返す
# @return 0: 常に成功
# @note 記録は1行に1グループで、新しいものほど後ろになる
# @note 拡張機能サーバーの引数の並びは、サーバーの種類を示すが、起動元は示さない
#       開発者が端末でuv run --directory <ext dir>を実行しても、同じ形になる
# @note アプリはサーバーを切り離さずに起動するため、サーバーはElectron本体のプロセスグループに残る
#       非対話で起動したランチャーは、そのグループを共有する
#       起動のたびに記録すれば、自前の起動で開始したサーバーかを判定できる
#       端末のジョブは独自のグループを持つため対象外
#       アプリが切り離して起動したサーバーも対象外になる (安全側)
_launch_pgids_file() {
	printf '%s' "${XDG_CACHE_HOME:-$HOME/.cache}/claude-desktop-suse/launch-pgids"
}

#
# @brief 今回の起動のプロセスグループを記録に追加する (最大10件)
# @return 0: 常に成功 (書き込めなくても起動は続ける)
# @note 記録の破損を防ぐため、一時ファイル経由で置き換える
_record_launch_pgid() {
	local file pgid tmp
	file=$(_launch_pgids_file)
	pgid=$(_proc_stat_field "$$" 2) || return 0
	mkdir -p "${file%/*}" 2>/dev/null || return 0
	tmp="$file.tmp.$$"
	{
		grep -vxF -- "$pgid" "$file" 2>/dev/null | tail -n 9
		printf '%s\n' "$pgid"
	} > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
	mv -f "$tmp" "$file" 2>/dev/null || rm -f "$tmp"
	return 0
}

#
# @brief PIDが最近の起動のプロセスグループに属するかを判定する
# @param $1 対象のPID
# @return 0: 属する、1: 属さないか取得失敗
_pid_in_launch_group() {
	local pgid
	pgid=$(_proc_stat_field "$1" 2) || return 1
	grep -qxF -- "$pgid" "$(_launch_pgids_file)" 2>/dev/null
}

#
# @brief ヘルパーの候補となるPIDを、1回のpgrepで列挙する
# @return 0: 該当あり、1: 該当なし
# @note 候補は広めに集め、判定はcleanup_stale_desktop_helpersで行う
_desktop_helper_candidate_pids() {
	pgrep -u "$(id -u)" -f 'cowork-vm-service\.js|cowork-linux-helper|--user-data-dir=.*[/]Claude|Claude Extensions|/usr/lib/claude-desktop/|/usr/lib/node_modules/electron/dist/' 2>/dev/null
}

#
# @brief UIが動作していなければ、前回の起動が残したヘルパーを終了させる
# @return 0: 常に成功
# @note ヘルパーの所属インスタンスを区別しないため、
#       いずれかのUIが動作中なら後片付けをすべて見送る (安全側だが取りこぼしが残る)
cleanup_stale_desktop_helpers() {
	# UIが動作中なら、後片付けを見送る
	if _claude_desktop_ui_is_alive; then
		return 0
	fi

	local pids pid cmdline
	pids=$(_desktop_helper_candidate_pids) || return 0

	local matched=()
	for pid in $pids; do
		[[ $pid == "$$" || $pid == "$PPID" ]] && continue
		[[ ${_electron_child_pid:-} == "$pid" ]] && continue
		if _is_cowork_fallback_daemon "$pid"; then
			matched+=("$pid")
			continue
		fi
		if _is_claude_extension_server "$pid"; then
			_pid_in_launch_group "$pid" && matched+=("$pid")
			continue
		fi
		cmdline=$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline") \
			|| continue
		_desktop_helper_cmdline_matches "$cmdline" || continue
		matched+=("$pid")
	done

	[[ ${#matched[@]} -gt 0 ]] || return 0

	_kill_pids_escalating 'Killed stale Claude Desktop helpers' \
		"${matched[@]}"
}

#
# @brief 指しているPIDが動作していないSingletonLockを削除する
# @return 0: 常に成功
# @note ElectronはrequestSingleInstanceLock()に失敗すると、通知なく終了する
#       クラッシュや更新の失敗で残ったロックがあると、何も表示されずに起動できなくなる
# @note ロックは"hostname-PID"を指すシンボリックリンク
cleanup_stale_lock() {
	local config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/Claude"
	local lock_file="$config_dir/SingletonLock"

	[[ -L $lock_file ]] || return 0

	local lock_target
	lock_target="$(readlink "$lock_file" 2>/dev/null)" || return 0

	local lock_pid="${lock_target##*-}"

	# 数値のPIDを取り出せたかを確認する
	[[ $lock_pid =~ ^[0-9]+$ ]] || return 0

	# PIDが存在する場合は削除しない
	# このランチャーが判別できないClaude Desktop
	# (名前を変えたAppImage、展開して実行したもの、他のビルド) が保持している可能性があり、
	# 削除すると、同じプロファイルで2つ目のインスタンスが起動する
	# PIDが再利用されていても害はない
	# ChromiumのProcessSingletonが保持者の実行ファイルを自分と比較し、別物なら起動時に削除する
	kill -0 "$lock_pid" 2>/dev/null && return 0

	rm -f "$lock_file"
	log_message "Removed stale SingletonLock (PID $lock_pid no longer running)"
}

#
# @brief デーモンがなければ、残ったcowork-vm-serviceのソケットを削除する
# @return 0: 常に成功
# @note デーモンは$XDG_RUNTIME_DIR/cowork-vm-service.sockにUNIXソケットを作成する
#       クラッシュや異常終了の後はファイルのみが残り、
#       アプリの接続はENOENTではなくECONNREFUSEDで失敗する
# @note cleanup_orphaned_cowork_daemonの後に実行する
#       孤児はそこで終了するため、デーモンがあればソケットは使用中、なければ不要と判断できる
# @note socatやファイルの経過時間ではなく、この順序で判定する
#       以前の24時間を基準にした判定では、直近のクラッシュの残骸を削除できなかった
#       引数の並びで判定するため、スクリプトを開いたエディタやtail -fは影響しない
cleanup_stale_cowork_socket() {
	local sock="${XDG_RUNTIME_DIR:-/tmp}/cowork-vm-service.sock"

	[[ -S $sock ]] || return 0

	# デーモンが動作中なら、ソケットは使用中
	# 孤児はcleanup_orphaned_cowork_daemonがSIGKILLを含めて終了させているため、
	# ここで残っているのは孤児ではないデーモン
	if [[ -n $(_cowork_fallback_daemon_pids) ]]; then
		return 0
	fi

	# デーモンがなければクラッシュの残骸なので、削除する
	rm -f "$sock"
	log_message "Removed stale cowork-vm-service socket (no daemon running)"
}

#
# @brief 起動前に、ユーザー設定とCoworkのストアの索引ファイルをキャッシュに退避する
# @return 0: 常に成功 (失敗しても起動は続ける)
# @note ファイルごとに最大5世代を保持する
# @note 内容が変わった場合のみ世代を進める
#       毎回進めると、消える前の控えが世代交代で失われる
backup_user_config() {
	local config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/Claude"
	local backup_dir
	backup_dir="${XDG_CACHE_HOME:-$HOME/.cache}/claude-desktop-suse"
	backup_dir="$backup_dir/config-backups"
	local keep=5

	mkdir -p "$backup_dir" 2>/dev/null || return 0

	local -a sources=("$config_dir/claude_desktop_config.json")

	local lam="$config_dir/local-agent-mode-sessions"
	if [[ -d $lam ]]; then
		local f
		for f in "$lam"/*/*/spaces.json \
			"$lam"/*/*/remote-session-spaces.json \
			"$lam"/*/*/scheduled-tasks.json; do
			[[ -f $f ]] && sources+=("$f")
		done
	fi

	local src flat newest i
	for src in "${sources[@]}"; do
		[[ -f $src ]] || continue

		flat="${src#"$config_dir"/}"
		flat="${flat//\//__}"
		newest="$backup_dir/$flat.1"

		[[ -f $newest ]] && _same_text_file "$src" "$newest" && continue

		for (( i = keep - 1; i >= 1; i-- )); do
			[[ -f "$backup_dir/$flat.$i" ]] && \
				mv -f "$backup_dir/$flat.$i" \
					"$backup_dir/$flat.$((i + 1))" 2>/dev/null
		done
		cp -f "$src" "$newest" 2>/dev/null && \
			log_message "Backed up $flat (keep $keep)"
	done
}

#
# @brief cmp (diffutils) がPATHにあるかを確認する
# @return 0: あり、1: なし
# @note テストで有無を差し替えるため、関数にしている
#
_have_cmp() {
	command -v cmp >/dev/null 2>&1
}

#
# @brief 2つのテキストファイルの内容が同じかを確認する
# @param $1 比較するファイルのパス
# @param $2 比較するファイルのパス
# @return 0: 同じ、1: 異なるか読み取れない
# @note cmpがあればcmp -sで、なければbashで比較する
# @note cmpがないホスト (diffutilsのないAppImage環境等) でも、
#       起動のたびにエントリを書き直したり、バックアップの世代を進めたりしない (#997)
# @note bashの比較は、小さくNULを含まないテキスト
#       (デスクトップエントリと退避対象のJSON) が対象で、末尾の改行のみの違いは無視する
#
_same_text_file() {
	if _have_cmp; then
		cmp -s "$1" "$2"
		return
	fi
	[[ -f $1 && -f $2 ]] || return 1
	local a b
	a=$(< "$1") || return 1
	b=$(< "$2") || return 1
	[[ $a == "$b" ]]
}

#
# @brief autostartエントリの起動先が存在し、実行できるかを確認する
# @param $1 起動先のパス
# @return 0: 実行できる、1: それ以外
_autostart_target_exists() {
	[[ -f $1 && -x $1 ]]
}

#
# @brief 消えた起動先を指すautostartエントリのExecを、ランチャーに書き換える (AUTO-1)
# @param $1 ランチャーの絶対パス
# @return 0: 常に成功 (失敗しても起動は続ける)
# @note 「ログイン時に起動」を有効にすると、アプリはExec=<ELFのパス>のエントリを書く
#       そのままではランチャーの処理 (Waylandの選択、GPUの復帰、--class) を経由しない
# @note 書き換えるのは、起動先が消えている場合のみ (claude-desktop-debian #949)
#       マウントが外れたAppImageの/tmp/.mount_claude*や、削除したパッケージが該当する
#       起動先が残っていれば別のインストールのものなので、書き換えない
#       (AppImageから見たRPMパッケージや、同じエントリ名を使用する他社のパッケージ)
# @note 設定画面の切り替えとは競合しない
#       上流はファイルの有無、Hidden=、X-GNOME-Autostart-enabled=のみで有効かを判定する
#       有効にするたびにアプリが書き直すため、起動のたびに確認する
# @note 途中で失敗してもエントリを壊さないため、一時ファイル経由で置き換える
heal_autostart_entry() {
	local launcher="$1"
	local entry_dir="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"
	local entry="$entry_dir/claude-desktop.desktop"
	local exec_line current args rest escaped new_line tmp line
	local replaced=false

	[[ -n $launcher && -f $entry ]] || return 0

	exec_line=$(LC_ALL=C grep -m1 '^Exec=' "$entry") || return 0

	# 引用符付きのExecは、パスと後続の引数に分ける
	if [[ $exec_line =~ ^Exec=\"([^\"]*)\"(.*)$ ]]; then
		current="${BASH_REMATCH[1]}"
		args="${BASH_REMATCH[2]}"
	else
		# 引用符がなければ、最初の空白までをパスとする
		rest="${exec_line#Exec=}"
		current="${rest%%[[:space:]]*}"
		args="${rest#"$current"}"
	fi

	[[ $current == "$launcher" ]] && return 0
	# 他のアプリのエントリを書き換えないため、
	# claude-desktopを指すもののみを対象にする
	case "$current" in
		# 対象の名前
		*/claude-desktop) ;;
		# それ以外は変更しない
		*) return 0 ;;
	esac
	# 起動先が残っていれば別のインストールのものなので、変更しない
	if _autostart_target_exists "$current"; then
		if [[ -n ${log_file:-} ]]; then
			log_message \
				"Autostart Exec $current still runs; leaving it (AUTO-1)"
		fi
		return 0
	fi

	escaped=$(_desktop_exec_quote "$launcher") || return 0
	new_line="Exec=$escaped$args"

	tmp="$entry.tmp.$$"
	while IFS= read -r line || [[ -n $line ]]; do
		if [[ $replaced == false && $line == Exec=* ]]; then
			printf '%s\n' "$new_line"
			replaced=true
		else
			printf '%s\n' "$line"
		fi
	done < "$entry" > "$tmp" || { rm -f "$tmp"; return 0; }
	mv "$tmp" "$entry" || { rm -f "$tmp"; return 0; }

	if [[ -n ${log_file:-} ]]; then
		log_message \
			"Healed autostart Exec: $current -> $launcher (AUTO-1)"
	fi
	return 0
}

#
# @brief パスを、デスクトップエントリのExecで使用する二重引用符付きの形式に変換する
# @param $1 変換するパス
# @return 0: 成功、1: 改行かCRを含むため表現できない
# @note 仕様上、エスケープは2段階になる
#       引用符内の\、"、`、$の前に\を置き、
#       文字列値として書くために\を\\にする (文字の"はファイル上で\\"になる)
# @note %はフィールドコードのため、%%にする
_desktop_exec_quote() {
	local escaped="$1"
	[[ $escaped == *[$'\n\r']* ]] && return 1
	escaped=${escaped//\\/\\\\}
	escaped=${escaped//\"/\\\"}
	escaped=${escaped//\`/\\\`}
	escaped=${escaped//\$/\\\$}
	escaped=${escaped//\\/\\\\}
	escaped=${escaped//%/%%}
	printf '"%s"' "$escaped"
}

# このランチャーが生成したエイリアスの目印
# 利用者が用意した同名のエントリを書き換えないために使用する
readonly PORTAL_ENTRY_MARKER='X-Claude-Desktop-Suse-Portal-Alias=true'

#
# @brief アプリが生成したエントリで、起動先が消えているかを判定する
# @param $1 エントリのパス
# @return 0: 古い、1: それ以外
# @note X-Claude-Generated=trueを持ち、TryExecを解決できないものが対象
#       起動のたびに変わるAppImageのマウント先等が該当する
#       他者が置いたエントリは対象外
_portal_entry_is_stale_generated() {
	local entry="$1" try_exec

	LC_ALL=C grep -qxF 'X-Claude-Generated=true' "$entry" 2>/dev/null ||
		return 1
	try_exec=$(LC_ALL=C grep -m1 '^TryExec=' "$entry" 2>/dev/null) ||
		return 1
	try_exec=${try_exec#TryExec=}
	[[ -n $try_exec ]] || return 1
	if [[ $try_exec == /* ]]; then
		# 絶対パスは、実行できるかを調べる
		[[ ! -x $try_exec ]]
	else
		# 名前のみの場合は、PATHで解決できるかを調べる
		! command -v "$try_exec" &> /dev/null
	fi
}

#
# @brief ポータルが要求するidのデスクトップエントリを用意する
# @param $1 Execに書くランチャーのパス
# @param $2 アプリのid (desktopNameから.desktopを除いた値)
# @param $3 Icon=の名前
# @return 0: 常に成功
# @note Electron 44以降 (Chromium 152) は、GlobalShortcutsやSecretのポータルを使用する前に、
#       このidをorg.freedesktop.host.portal.Registryに登録する
#       xdg-desktop-portal 1.20以降は、<id>.desktopがないidを拒否する
# @note RPMパッケージはエントリをシステムに同梱する
#       統合していないAppImageにはないため、ネイティブWaylandの場合は
#       $XDG_DATA_HOMEの下に非表示のエイリアスを書く
# @note setAsDefaultProtocolClientがclaude://を同じidに関連付けるため、
#       エイリアスにはx-scheme-handler/claudeも記載し、バックエンドを問わず最新に保つ
# @note システム側にエントリがあれば、エイリアスは不要
#       他者が置いたファイルは変更しない
ensure_portal_app_id_entry() {
	local launcher="$1" app_id="$2" icon="${3:-}"
	local data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
	local entry dir tmp exec_token ours=false stale=false
	local -a data_dirs=()

	[[ -n $app_id ]] || return 0
	entry="$data_home/applications/$app_id.desktop"

	if [[ -f $entry ]]; then
		# 自前のエイリアスか、アプリが生成した古いエントリかを調べる
		if LC_ALL=C grep -qxF "$PORTAL_ENTRY_MARKER" "$entry" 2>/dev/null; then
			ours=true
		elif _portal_entry_is_stale_generated "$entry"; then
			stale=true
		fi
	fi

	IFS=: read -r -a data_dirs <<< "${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
	for dir in "${data_dirs[@]}"; do
		# システム側にエントリがあれば、自前のエイリアスは削除する
		# 他者のファイルは変更しない
		[[ -n $dir && -f $dir/applications/$app_id.desktop ]] || continue
		if [[ $ours == true ]]; then
			rm -f "$entry" &&
				log_message "Removed portal app-id entry $entry (system entry $dir/applications/$app_id.desktop exists)"
		fi
		return 0
	done

	if [[ $ours == false ]]; then
		# エイリアスを新規に書くのは、ネイティブWaylandの場合のみ
		# XWaylandでは、ポータルへの問い合わせにidを使用しない
		[[ ${is_wayland:-false} == true &&
			${use_x11_on_wayland:-true} == false ]] || return 0
	fi
	[[ -n $launcher ]] || return 0

	if [[ -f $entry && $ours == false && $stale == false ]]; then
		# 自前でもアプリ生成でもないエントリは残す
		log_message "Left portal app-id entry $entry in place (not written by the launcher)"
		return 0
	fi

	exec_token=$(_desktop_exec_quote "$launcher") || return 0
	mkdir -p "$data_home/applications" || return 0
	tmp="$entry.tmp.$$"
	{
		printf '%s\n' '[Desktop Entry]' 'Type=Application' 'Name=Claude'
		printf 'Exec=%s %%u\n' "$exec_token"
		[[ -n $icon ]] && printf 'Icon=%s\n' "$icon"
		printf '%s\n' 'NoDisplay=true' 'MimeType=x-scheme-handler/claude;' \
			"$PORTAL_ENTRY_MARKER"
	} > "$tmp" || { rm -f "$tmp"; return 0; }

	if [[ $ours == true ]] && _same_text_file "$tmp" "$entry"; then
		rm -f "$tmp"
		return 0
	fi
	mv -f "$tmp" "$entry" || { rm -f "$tmp"; return 0; }
	[[ $stale == true ]] &&
		log_message "Replacing stale app-generated entry $entry (TryExec not found)"
	log_message "Wrote portal app-id entry $entry"
	return 0
}

# アプリが生成したファイルマネージャー項目の目印
# NautilusスクリプトとKDEサービスメニューの両方が持つ
readonly FILE_MANAGER_ENTRY_MARKER='X-Claude-Generated=true'

#
# @brief 文字列を、アプリがスクリプトに書く形式の単一引用符で囲む
# @param $1 引用する文字列
# @note 文字列中の'は'\''にする
_sh_single_quote() {
	local q="'\\''"
	printf "'%s'" "${1//\'/$q}"
}

#
# @brief 文字列を、アプリがKDEサービスメニューのExecに書く形式 (1段階のエスケープ) で引用する
# @param $1 引用する文字列
# @return 0: 成功、1: 改行かCRを含むため表現できない
# @note _desktop_exec_quoteは2段階のため、アプリが書いたExec=とは一致しない
_file_manager_exec_quote() {
	local escaped="$1"
	[[ $escaped == *[$'\n\r']* ]] && return 1
	escaped=${escaped//\\/\\\\}
	escaped=${escaped//\"/\\\"}
	escaped=${escaped//\`/\\\`}
	escaped=${escaped//\$/\\\$}
	escaped=${escaped//%/%%}
	printf '"%s"' "$escaped"
}

#
# @brief TryExec等の文字列値を、GLibが読み取れる形式にエスケープする
# @param $1 変換する文字列
# @return 0: 成功、1: 改行かCRを含むため表現できない
# @note TryExecはコマンド行ではなく文字列値のため、\とタブのみをエスケープする
#       Execには_desktop_exec_quoteを使用する
_desktop_entry_string_escape() {
	local escaped="$1"
	[[ $escaped == *[$'\n\r']* ]] && return 1
	escaped=${escaped//\\/\\\\}
	escaped=${escaped//$'\t'/\\t}
	printf '%s' "$escaped"
}

#
# @brief デスクトップエントリの文字列値を、GLibのKeyFileと同じ規則でアンエスケープする
# @param $1 ファイルに書かれた文字列値
# @return 0: 成功、1: 未知のエスケープを含む
# @stdout アンエスケープした値
# @note アプリがそのまま書いた\は未知のエスケープになり得るため、
#       呼び出し側は失敗した場合に元の値を使用する
_desktop_entry_string_unescape() {
	local s="$1" out='' c i
	for ((i = 0; i < ${#s}; i++)); do
		c=${s:i:1}
		if [[ $c != "\\" ]]; then
			out+=$c
			continue
		fi
		((i++))
		((i < ${#s})) || return 1
		c=${s:i:1}
		if [[ $c == "\\" ]]; then
			out+="\\"
		elif [[ $c == s ]]; then
			out+=' '
		elif [[ $c == n ]]; then
			out+=$'\n'
		elif [[ $c == t ]]; then
			out+=$'\t'
		elif [[ $c == r ]]; then
			out+=$'\r'
		else
			return 1
		fi
	done
	printf '%s' "$out"
}

#
# @brief 項目に記録された起動先を出力する
# @param $1 項目のパス
# @return 0: 成功、1: 読み取れない
# @note Nautilusスクリプトは[ -x ... ]の行、KDEサービスメニューはTryExecから読み取る
# @note TryExecがスクリプトを指すSend to Claudeのメニューは、
#       _file_manager_sendto_scriptで扱う
_file_manager_entry_exec() {
	local entry="$1" line raw q="'\\''"
	while IFS= read -r line; do
		if [[ $line =~ ^\[\ -x\ \'(.*)\'\ \]\ \|\|\ exit\ 0$ ]]; then
			line="${BASH_REMATCH[1]}"
			printf '%s' "${line//"$q"/\'}"
			return 0
		fi
		# SUSEのRPMパッケージとAppImageは、electronバイナリがそのまま起動先になる
		# (Debianと異なり、claude-desktopに改名しない)
		# 生成側は\を二重にして書くため、比較の前にGLibと同じ規則で戻す
		# 戻せない古い形式の値は、そのまま使用する
		if [[ $line == TryExec=* ]]; then
			raw=${line#TryExec=}
			if ! line=$(_desktop_entry_string_unescape "$raw"); then
				line=$raw
			fi
			if [[ $line == */claude-desktop \
				|| $line == */electron ]]; then
				printf '%s' "$line"
				return 0
			fi
		fi
	done < "$entry"
	return 1
}

#
# @brief Send to Claudeのメニューが参照するNautilusスクリプトを出力する
# @param $1 サービスメニューのパス
# @return 0: 成功、1: 生成されたメニューでないか、参照先が安全でない
# @stdout 参照先のNautilusスクリプトのパス
# @note このメニューのTryExecとExecは、ランチャーではなくスクリプトを指す
#       スクリプトは別の項目として修復するため、メニューの参照は変えない
# @note 特殊なXDG_DATA_HOMEに対応するため、アンエスケープ前後の両方の値を調べる
_file_manager_sendto_script() {
	local entry="$1" line raw data_home script unescaped
	[[ ${entry##*/} == 'com.anthropic.Claude.SendTo.desktop' ]] || return 1
	LC_ALL=C grep -qxF "$FILE_MANAGER_ENTRY_MARKER" "$entry" 2>/dev/null ||
		return 1
	line=$(LC_ALL=C grep -m1 '^TryExec=' "$entry" 2>/dev/null) || return 1
	raw="${line#TryExec=}"
	[[ -n $raw ]] || return 1
	data_home="${XDG_DATA_HOME:-$HOME/.local/share}"

	script=$raw
	if [[ $script == "$data_home"/nautilus/scripts/* && -f $script \
		&& -x $script ]] &&
		grep -qF "$FILE_MANAGER_ENTRY_MARKER" "$script" 2>/dev/null; then
		printf '%s' "$script"
		return 0
	fi

	unescaped=$(_desktop_entry_string_unescape "$raw") || return 1
	[[ -n $unescaped && $unescaped != "$raw" ]] || return 1
	[[ $unescaped == "$data_home"/nautilus/scripts/* ]] || return 1
	[[ -f $unescaped && -x $unescaped ]] || return 1
	grep -qF "$FILE_MANAGER_ENTRY_MARKER" "$unescaped" 2>/dev/null ||
		return 1
	printf '%s' "$unescaped"
}

#
# @brief アプリが生成したNautilusスクリプトとKDEサービスメニューを列挙する
# @global FILE_MANAGER_ENTRY_MARKER アプリが生成した目印 (参照のみ)
# @note スクリプト名は翻訳されるため、目印で判定する
# @note kio/servicemenusとkservices5/ServiceMenusの両方を調べる
_file_manager_entries() {
	local data_home="${XDG_DATA_HOME:-$HOME/.local/share}" f menu
	for f in "$data_home"/nautilus/scripts/*; do
		[[ -f $f ]] || continue
		grep -qF "$FILE_MANAGER_ENTRY_MARKER" "$f" 2>/dev/null \
			&& printf '%s\n' "$f"
	done
	for menu in OpenInCode SendTo; do
		for f in "$data_home/kio/servicemenus" \
			"$data_home/kservices5/ServiceMenus"; do
			f="$f/com.anthropic.Claude.$menu.desktop"
			grep -qxF "$FILE_MANAGER_ENTRY_MARKER" "$f" \
				2>/dev/null && printf '%s\n' "$f"
		done
	done
	return 0
}

#
# @brief サービスメニューのIcon=の名前を出力する
# @param $1 サービスメニューのパス
# @return 0: 成功、1: Icon=がないか、安全なファイル名でない
# @note アプリはbasename(process.execPath)を指定するため、SUSEではelectronになる
#       将来の名前の変更に追従するため、固定値にしない
# @note ファイル名に使用するため、/を含む値は受け付けない
_file_manager_entry_icon() {
	local entry="$1" line
	# tr_TRでは[A-Za-z]がiに一致しないため、ロケールをCに固定する
	local LC_ALL=C
	while IFS= read -r line; do
		[[ $line == Icon=* ]] || continue
		line="${line#Icon=}"
		[[ $line =~ ^[A-Za-z0-9._-]+$ && $line != . && $line != .. ]] ||
			return 1
		printf '%s' "$line"
		return 0
	done < "$entry"
	return 1
}

#
# @brief 項目内の起動先を、新しいランチャーに置き換える
# @param $1 項目のパス
# @param $2 現在の起動先
# @param $3 新しいランチャー
# @return 0: 変更した、1: 変更なし、または失敗
# @note アプリは、スクリプトでは単一引用符、メニューではExecの二重引用符と
#       引用符なしのTryExecで書くため、3つの形式をすべて置き換える
# @note 実行権を保つため、元のファイルのモードを引き継ぐ
# @note 失敗しても項目を壊さないため、一時ファイル経由で置き換える
_heal_file_manager_entry() {
	local entry="$1" old="$2" new="$3" tmp line
	local old_sh old_ex old_legacy_ex new_sh new_ex new_try old_try
	old_sh=$(_sh_single_quote "$old")
	new_sh=$(_sh_single_quote "$new")
	old_ex=$(_desktop_exec_quote "$old") || return 1
	old_legacy_ex=$(_file_manager_exec_quote "$old") || old_legacy_ex=''
	new_ex=$(_desktop_exec_quote "$new") || return 1
	old_try=$(_desktop_entry_string_escape "$old") || return 1
	new_try=$(_desktop_entry_string_escape "$new") || return 1

	tmp="$entry.tmp.$$"
	{
		while IFS= read -r line || [[ -n $line ]]; do
			if [[ $line == "TryExec=$old" \
				|| $line == "TryExec=$old_try" ]]; then
				line="TryExec=$new_try"
			else
				line="${line//"$old_sh"/"$new_sh"}"
				line="${line//"$old_ex"/"$new_ex"}"
				if [[ -n $old_legacy_ex \
					&& $old_legacy_ex != "$old_ex" ]]; then
					line="${line//"$old_legacy_ex"/"$new_ex"}"
				fi
			fi
			printf '%s\n' "$line"
		done < "$entry" > "$tmp"
	} 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }

	if _same_text_file "$tmp" "$entry"; then
		rm -f "$tmp"
		return 1
	fi
	chmod --reference="$entry" "$tmp" 2>/dev/null
	mv -f "$tmp" "$entry" 2>/dev/null ||
		{ rm -f "$tmp" 2>/dev/null; return 1; }
	return 0
}

#
# @brief このインストールのnode_modules/electronを含むディレクトリを出力する
# @return 0: 成功、1: インストールされたツリーでない
# @stdout node_modules/electronを含むディレクトリ
# @note launcher-common.shの配置先は、RPMパッケージが<prefix>/claude-desktop、
#       AppImageが<AppDir>/usr/lib
#       APPDIRや/usr/libを前提にせず、同じ階層か親のどちらにnode_modulesがあるかで判定する
#       これにより--prefix /usr/lib64でも認識でき、
#       別のRPMや実行中のAppImageを自前と誤認しない
_file_manager_own_tree() {
	local dir
	dir=$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null) || return 1
	dir=${dir%/*}
	if [[ -d $dir/node_modules/electron ]]; then
		printf '%s' "$dir"
		return 0
	fi
	if [[ ${dir%/*} != "$dir" \
		&& -d ${dir%/*}/node_modules/electron ]]; then
		printf '%s' "${dir%/*}"
		return 0
	fi
	return 1
}

#
# @brief ユーザーのアイコンテーマ内で、アイコンを置くパスを出力する (FM-1)
# @param $1 アイコン名
_file_manager_user_icon() {
	local data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
	printf '%s' "$data_home/icons/hicolor/256x256/apps/$1.png"
}

#
# @brief システムのデータディレクトリにある同名のアイコンを出力する
# @param $1 アイコン名
# @return 0: あり、1: なし
_file_manager_system_icon() {
	local icon_name="$1" dir f
	local -a data_dirs
	IFS=: read -r -a data_dirs \
		<<< "${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
	for dir in "${data_dirs[@]}"; do
		[[ -n $dir ]] || continue
		for f in "$dir"/icons/hicolor/*/apps/"$icon_name".*; do
			[[ -f $f ]] || continue
			printf '%s' "$f"
			return 0
		done
	done
	return 1
}

#
# @brief サービスメニューのアイコンを、ユーザーのアイコンテーマに追加する
# @param $1 元のPNG
# @param $2 アイコン名 (項目のIcon=の値)
# @return 0: 常に成功
# @note システムに同名のアイコンがあれば、自前で追加した複製のみを削除する
# @note 利用者が用意した同名のアイコンは置き換えない
_ensure_file_manager_icon() {
	local src="$1" icon_name="$2" dest sys
	[[ -n $icon_name ]] || return 0
	dest=$(_file_manager_user_icon "$icon_name")

	[[ -n $src && -f $src ]] || return 0

	if sys=$(_file_manager_system_icon "$icon_name"); then
		# PNGはバイナリのため、cmpがない場合は比較しない
		# 自前の複製と確認できないため、削除しない (#997)
		if _have_cmp && cmp -s "$src" "$dest" \
			&& rm -f "$dest" 2>/dev/null; then
			log_message "Removed file-manager icon $dest" \
				"(system icon $sys)"
		fi
		return 0
	fi

	# 利用者が用意した同名のアイコンは上書きしない
	[[ -e $dest ]] && return 0
	mkdir -p "${dest%/*}" 2>/dev/null || return 0
	cp -f "$src" "$dest" 2>/dev/null || return 0
	log_message "Installed file-manager icon $dest (FM-1)"
	return 0
}

# 終了後の再修復のため、起動前に受け取ったランチャーとアイコンを保持する
_file_manager_launcher=''
_file_manager_icon_src=''

#
# @brief アプリが生成した項目の起動先をランチャーに直し、メニューのアイコンを追加する
# @param $1 ランチャーの絶対パス (RPMパッケージは/usr/bin/claude-desktop、
#           AppImageは$APPIMAGE、空の場合は起動先を直さない)
# @param $2 メニューのアイコンにするPNG (空の場合はアイコンを追加しない)
# @return 0: 常に成功
# @note アプリは起動のたびに、ファイルマネージャー項目をprocess.execPathで書き直す
#       RPMパッケージではElectronを直接指してランチャーを経由せず、
#       AppImageでは終了後に消える/tmp/.mount_*を指す
# @note X-Claude-Generated=trueを持つ項目のみが対象で、他者が置いたファイルは変更しない
# @note 起動前とElectronの終了後の両方で呼ぶ
heal_file_manager_entries() {
	local launcher="${1:-}"
	local icon_src="${2:-}"
	local entry current script icon_name='' have_menu=false own_tree=''
	local -a entries

	_file_manager_launcher="$launcher"
	_file_manager_icon_src="$icon_src"

	mapfile -t entries < <(_file_manager_entries)
	((${#entries[@]})) || return 0

	for entry in "${entries[@]}"; do
		if [[ $entry == *.desktop ]]; then
			have_menu=true
			if [[ -z $icon_name ]]; then
				icon_name=$(_file_manager_entry_icon "$entry") \
					|| icon_name=''
			fi
			if script=$(_file_manager_sendto_script "$entry"); then
				if _heal_file_manager_entry "$entry" "$script" \
					"$script"; then
					log_message "Repaired generated Send to Claude" \
						"menu ${entry/#"$HOME"/\~} (FM-1)"
				fi
				continue
			fi
		fi
		[[ -n $launcher ]] || continue
		current=$(_file_manager_entry_exec "$entry") || continue
		[[ $current == "$launcher" ]] && continue
		# claude-desktopかelectronを指す起動先のみを直す
		case "$current" in
			*/claude-desktop | */electron) ;;
			*) continue ;;
		esac
		# 起動先が残っている場合は、このインストールのElectronのみをランチャー経由にする
		# 別のRPMや実行中のAppImageのElectronは変更しない
		# 消えた起動先 (削除したパッケージや終了したAppImage) は、所有元を問わず修復する
		if _autostart_target_exists "$current"; then
			own_tree=$(_file_manager_own_tree) || continue
			[[ $current == "$own_tree"/node_modules/electron/* ]] ||
				continue
		fi
		_heal_file_manager_entry "$entry" "$current" "$launcher" ||
			continue
		log_message "Healed file-manager entry ${entry/#"$HOME"/\~}:" \
			"$current -> $launcher (FM-1)"
	done

	[[ $have_menu == true ]] &&
		_ensure_file_manager_icon "$icon_src" "$icon_name"
	return 0
}

#
# @brief Electronの終了後、デーモン、ヘルパー、ロック、ソケット、項目の順に後片付けする
# @return 0: 常に成功
# @note ソケットの判定前にデーモンを終了させるため、cleanup_orphaned_cowork_daemonを先に呼ぶ
# @note アプリは動作中にファイルマネージャー項目を書き直すため、終了後に再度直す
cleanup_after_electron_exit() {
	cleanup_orphaned_cowork_daemon
	cleanup_stale_desktop_helpers
	cleanup_stale_lock
	cleanup_stale_cowork_socket
	heal_file_manager_entries "$_file_manager_launcher" \
		"$_file_manager_icon_src"
}

#
# @brief ランチャーが受け取ったTERM、INT、HUPを、Electronのプロセスに転送する
# @param $1 シグナル名
# @global _electron_child_pid (参照のみ)
# @return 0: 常に成功
# @note 子プロセスがない場合 (起動前や終了後) は、何もしない
_electron_launcher_forward_signal() {
	local signal="$1"

	if [[ -n ${_electron_child_pid:-} ]]; then
		kill "-$signal" "$_electron_child_pid" 2>/dev/null || true
	fi
}

#
# @brief 出力の上限内で1行を書き出す (_electron_output_filter_bashで使用する)
# @param $1 書き出す行
# @global max、written、capped 呼び出し元のlocal変数 (参照と更新)
# @return 0: 書き出した、1: 上限に達した (上限を示す行のみを書く)
#
_electron_filter_emit() {
	if (( written >= max )); then
		printf '%s\n' "[launcher] output cap ($max bytes) reached;\
 further output dropped this session"
		capped=1
		return 1
	fi
	printf '%s\n' "$1"
	(( written += ${#1} + 1 ))
	return 0
}

#
# @brief 重複行をまとめ、出力に上限を設けて、Electronのログを濾過する
# @global ELECTRON_LOG_CAP_BYTES 出力の上限 (参照のみ、既定は20MiB)
# @return 0: 常に成功
# @note Electronの標準出力と標準エラーは、セッション中、ログに書き込まれる
#       Chromiumがメッセージを繰り返すと、次回起動時のローテーションまでに
#       ギガバイト単位になる場合があるため、次の2つで抑える
# @note 同じ行が続く場合は、1行と"[launcher] last line repeated N more times"にまとめる
# @note 上限を超えたら、それを示す1行を書き、以降は読み込んで破棄する
#       パイプを閉じないため、ElectronにSIGPIPEは届かない
# @note 1行ごとに書き出すため、tail -fで追える
# @note 処理方法は起動ごとに選ぶ
#       gawk等の場合はawkを使用する (bashより数十倍速い)
#       mawk (Ubuntuの既定) はパイプの入力をEOFまで溜め込むため、
#       実行中は何も書かれず、フィルタを停止すると末尾が失われる
#       mawk 1.3.4の-W interactiveも、4096バイト以上の行で残りの入力を失い、
#       NULを含む行が途切れるため使用できない
#       そのため、mawkの場合とawkがない場合はbashで処理する
# @note 標準入力を読み込み、標準出力に書く
#       呼び出し側が標準出力をログに向ける
_electron_output_filter() {
	local max="${ELECTRON_LOG_CAP_BYTES:-$((20 * 1024 * 1024))}"

	# バージョンの確認で、フィルタの標準入力を読み込ませない
	if command -v awk > /dev/null 2>&1 \
		&& [[ $(awk -W version 2>/dev/null < /dev/null) != mawk* ]]
	then
		awk -v max="$max" '
			function emit(line) {
				if (capped) return
				if (written >= max) {
					print "[launcher] output cap (" max " bytes) reached;" \
						" further output dropped this session"
					fflush()
					capped = 1
					return
				}
				print line
				fflush()
				written += length(line) + 1
			}
			function end_run() {
				if (repeat > 1) {
					emit("[launcher] last line repeated " (repeat - 1) \
						" more times")
				}
				repeat = 0
			}
			{
				if (capped) next
				if (have_prev && $0 == prev) {
					repeat++
					next
				}
				if (have_prev) end_run()
				prev = $0
				have_prev = 1
				repeat = 1
				emit($0)
			}
			END { end_run() }
		'
	else
		_electron_output_filter_bash "$max"
	fi
}

#
# @brief _electron_output_filterと同じ処理をbashで行う
# @param $1 出力の上限 (バイト数)
# @return 0: 常に成功
# @note bashのreadはパイプを1バイトずつ読み込むため、行が届き次第処理できる
# @note NULは除去される
#
_electron_output_filter_bash() {
	local max=$1
	# 長さをバイト数で数え、不正なバイト列もそのまま出力する
	local LC_ALL=C
	local line prev='' marker capped=''
	local repeat=0 written=0

	# 改行のない最後の行も処理する
	while IFS= read -r line || [[ -n $line ]]; do
		if (( repeat )) && [[ $line == "$prev" ]]; then
			(( repeat++ ))
			continue
		fi
		if (( repeat > 1 )); then
			marker="[launcher] last line repeated $(( repeat - 1 ))"
			_electron_filter_emit "$marker more times" || break
		fi
		prev=$line
		repeat=1
		_electron_filter_emit "$line" || break
	done

	if [[ -n $capped ]]; then
		cat > /dev/null
	elif (( repeat > 1 )); then
		marker="[launcher] last line repeated $(( repeat - 1 ))"
		_electron_filter_emit "$marker more times"
	fi
	return 0
}

#
# @brief Electronを起動して終了を待機し、後片付けして、終了コードを返す
# @param $@ 起動するコマンドと引数
# @global _electron_child_pid (本関数で設定する)
# @return Electronの終了コード
# @note TERM、INT、HUPは、Electronに転送する
# @note 起動前の処理 (backup_user_config、heal_autostart_entry、cleanup_*) は、
#       呼び出し側のランチャーが行う
# @note ログは名前付きパイプ経由で濾過する
#       プロセス置換 (> >(...)) と異なりフィルタのPIDが分かるため、
#       ログを読み終えてから終了の行を書ける
#       パイプを作成できない場合は、直接リダイレクトして起動する
# @note フィルタの待機は約2秒で打ち切る
#       パイプを引き継いだヘルパーがElectronより長く残るとパイプが閉じず、
#       Launcher Endの行の後も出力が追記され続けるため
# @note フィルタは、子プロセスでawkかcat (bashの処理で上限に達した場合) を実行する
#       サブシェルのため、先に子プロセスを終了させる
run_electron_and_cleanup() {
	local status fifo_dir fifo filter_pid=''

	_record_launch_pgid

	# 名前付きパイプでフィルタに接続する
	# 作成できない場合は、直接リダイレクトする
	if fifo_dir=$(mktemp -d "${TMPDIR:-/tmp}/claude-launcher.XXXXXX" \
		2>/dev/null) && mkfifo "$fifo_dir/electron.out" 2>/dev/null; then
		fifo="$fifo_dir/electron.out"
		_electron_output_filter < "$fifo" >> "$log_file" &
		filter_pid=$!
		"$@" > "$fifo" 2>&1 &
		_electron_child_pid=$!
	else
		[[ -n ${fifo_dir:-} ]] && rm -rf "$fifo_dir"
		"$@" >> "$log_file" 2>&1 &
		_electron_child_pid=$!
	fi

	trap '_electron_launcher_forward_signal TERM' TERM
	trap '_electron_launcher_forward_signal INT' INT
	trap '_electron_launcher_forward_signal HUP' HUP

	wait "$_electron_child_pid"
	status=$?
	while kill -0 "$_electron_child_pid" 2>/dev/null; do
		wait "$_electron_child_pid"  # 回収のみ行い、終了コードは上書きしない
	done

	trap - TERM INT HUP

	# フィルタがログを読み終えるまで、約2秒を上限に待機する
	# 終わらなければ、子プロセス、サブシェルの順に終了させる (理由は関数の@noteを参照)
	if [[ -n $filter_pid ]]; then
		local i
		for (( i = 0; i < 20; i++ )); do
			kill -0 "$filter_pid" 2>/dev/null || break
			sleep 0.1
		done
		if kill -0 "$filter_pid" 2>/dev/null; then
			pkill -TERM -P "$filter_pid" 2>/dev/null
			kill "$filter_pid" 2>/dev/null
		fi
		wait "$filter_pid" 2>/dev/null
		rm -rf "$fifo_dir"
	fi

	log_message "Electron exited with code: $status"
	cleanup_after_electron_exit
	_electron_child_pid=''
	log_message '--- Claude Desktop Launcher End ---'

	return "$status"
}

#
# @brief KEY=value形式の設定ファイルを読み込み、許可した変数のみをexportする
# @return 0: 常に成功
# @note デスクトップエントリから起動する場合は利用者ごとの環境変数を指定できないため、
#       設定ファイルを用意する
# @note 値のシェル展開を防ぎ、許可した変数のみを扱うため、sourceせずに解析する
load_launcher_config() {
	local cfg
	cfg="${XDG_CONFIG_HOME:-$HOME/.config}/claude-desktop-suse/environment"
	[[ -r $cfg ]] || return 0

	# 設定ファイルで指定できる変数の許可リスト
	local allowlist=' CLAUDE_USE_WAYLAND CLAUDE_PASSWORD_STORE'
	allowlist+=' CLAUDE_GTK_IM_MODULE CLAUDE_DISABLE_GPU'
	allowlist+=' CLAUDE_TITLEBAR_STYLE CLAUDE_MENU_BAR'
	allowlist+=' CLAUDE_KEEP_AWAKE CLAUDE_FORCE_SANDBOX'
	allowlist+=' CLAUDE_TRAY_USE_DARK_ICON'
	allowlist+=' COWORK_VM_BACKEND '
	local line key val
	while IFS= read -r line || [[ -n $line ]]; do
		# 空行とコメント行 (字下げを含む) は無視する
		[[ -z ${line//[[:space:]]/} || \
			${line#"${line%%[![:space:]]*}"} == '#'* ]] && continue
		[[ $line == *=* ]] || continue

		key="${line%%=*}"
		key="${key//[[:space:]]/}"
		val="${line#*=}"
		val="${val#"${val%%[![:space:]]*}"}"
		val="${val%"${val##*[![:space:]]}"}"
		[[ $allowlist == *" $key "* ]] || {
			log_message "Config: ignoring unrecognized key '$key' in $cfg"
			continue
		}

		# 環境で設定済みの変数は、値が空でもファイルより優先する
		[[ -v $key ]] && continue

		if [[ ($val == \"*\" && $val == *\") || \
			($val == \'*\' && $val == *\') ]]; then
			val="${val:1:${#val}-2}"
		fi
		export "$key=$val"
		log_message "Config: $key=$val (from $cfg)"
	done < "$cfg"
}

#
# @brief Electronとアプリの共通の環境変数をexportする
# @return 0: 常に成功
# @note ELECTRON_FORCE_IS_PACKAGEDでapp.isPackagedがtrueになり、
#       アプリはprocess.resourcesPathからリソースを読み込む
#       Electronのバイナリとアプリのリソースは同じdist/resourcesの下にあるため、
#       どのパッケージ形式でも正しい場所になる
setup_electron_env() {
	load_launcher_config
	export ELECTRON_FORCE_IS_PACKAGED=true
	# nativeとhybridはframe:trueのため、Electron側でもシステムのタイトルバーを強制する
	# hiddenはframe:falseとWCOの設定を使用するため、指定しない
	if [[ $(_resolve_titlebar_style) != 'hidden' ]]; then
		export ELECTRON_USE_SYSTEM_TITLE_BAR=1
	fi
	# CLAUDE_GTK_IM_MODULEは、IBus連携が壊れた場合に指定する上書き設定 (#549)
	# 値をGTK_IM_MODULEに設定するため、起動コマンドを毎回ラップせずにxim等を固定できる
	if [[ -n ${CLAUDE_GTK_IM_MODULE:-} ]]; then
		local prev="${GTK_IM_MODULE:-<unset>}"
		export GTK_IM_MODULE="$CLAUDE_GTK_IM_MODULE"
		log_message \
			"GTK_IM_MODULE override: $prev -> $GTK_IM_MODULE (via CLAUDE_GTK_IM_MODULE)"
	fi
	setup_tray_icon_env
}

#
# @brief CLAUDE_TRAY_USE_DARK_ICONを決めてexportする
# @global CLAUDE_TRAY_USE_DARK_ICON (本関数で設定する)
# @return 0: 常に成功
# @note 上流の判定が対応しないデスクトップ向け (claude-desktop-debian #604から移植)
#       アプリはkde、gnome、otherのみを区別するため、
#       明るいGTKテーマと暗いパネルのCinnamonでは、黒のTrayIconLinux.pngが選ばれる
# @note scripts/patches/tray.shのパッチがこの変数を読み込む
#       1ならTrayIconLinux-Dark.png、0ならTrayIconLinux.pngに固定し、
#       それ以外は上流の選択に任せる
# @note 明示した値が常に優先
#       未指定の場合は、名前にdarkを含むCinnamonテーマでのみ1にする
setup_tray_icon_env() {
	if [[ -n ${CLAUDE_TRAY_USE_DARK_ICON:-} ]]; then
		export CLAUDE_TRAY_USE_DARK_ICON
		log_message \
			"Tray icon: CLAUDE_TRAY_USE_DARK_ICON=$CLAUDE_TRAY_USE_DARK_ICON (preset)"
		if [[ $CLAUDE_TRAY_USE_DARK_ICON != [01] ]]; then
			log_message \
				'Tray icon: preset is not 0/1 — the app ignores it, and Cinnamon auto-detect stays off'
		fi
		return 0
	fi

	local desktop="${XDG_CURRENT_DESKTOP:-}"
	desktop=$(_ascii_lower "$desktop")
	[[ $desktop == *cinnamon* ]] || return 0
	command -v gsettings &>/dev/null || return 0

	local theme
	theme=$(gsettings get org.cinnamon.theme name 2>/dev/null) || return 0
	theme=${theme//\'/}
	[[ $(_ascii_lower "$theme") == *dark* ]] || return 0

	export CLAUDE_TRAY_USE_DARK_ICON=1
	log_message \
		"Tray icon: cinnamon theme '$theme' has a dark panel; using TrayIconLinux-Dark.png (CLAUDE_TRAY_USE_DARK_ICON=1)"
}

#===============================================================================
# Doctor診断
#
# run_doctorと補助関数は、同じディレクトリのdoctor.shにある
# ここで読み込むため、呼び出し側はファイルの分割を意識せずにrun_doctorを呼べる
# doctor.shは、各パッケージ (RPM/AppImage) がlauncher-common.shと同じ場所に配置する
#===============================================================================
# shellcheck source=scripts/doctor.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/doctor.sh"
