#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # fixtureの$はリテラル、Batsはテストごとにサブシェルで動く
#
# @file packaging-launchers.bats
# @brief scripts/packaging/が生成するランチャーの起動前処理と、StartupWMClassの導出のテスト
#
# ランチャーの起動前の後片付け関数はscripts/launcher-common.shで単体テストされているが、
# scripts/packaging/{rpm,appimage}.shから一連の呼び出しを消しても気付けるよう、
# 2つのパッケージ用スクリプトのヒアドキュメントに呼び出しが正しい順で残ることを確認する
# backup_user_configは影響が大きく、呼び出しを失っても
# 必要な場面でバックアップが無いことに気付くまで表に出ない
# 探す範囲を2つのパッケージ用スクリプトに限るのは、
# scripts/launcher-common.shのcleanup_after_electron_exitがElectronの終了後に
# 同じ名前のいくつかを再び呼ぶためである
#
# StartupWMClassが実際に起動するウィンドウのWM_CLASSと食い違うと、
# タスクバーやドックでは別のアプリとして並んでしまう
# desktopNameからの導出を確かめる (自動起動エントリを書き込むラッパー側はframe-fix.bats)
#
# 上流のclaude-desktop-debianから移植した
# SUSEの呼び出し一覧はcleanup_stale_cowork_socketを残している
# (SUSEのデーモンが今もcowork-vm-service.sockを使用するため)
# ポータル用の項目とVMバンドル用の関数は無い
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"
PACKAGING_DIR="${SCRIPT_DIR}/../scripts/packaging"

readonly PACKAGING_SCRIPTS=(
	rpm.sh
	appimage.sh
)

# 起動前に走る一連の呼び出しを、ランチャーが実行する順に並べたもの
# 2つの形式で1つの配列を共有しているのは意図的で、
# 片方のランチャーのみに追加して他方で忘れると、ここで落ちる
readonly PRELAUNCH_CALLS=(
	cleanup_replaced_desktop_ui
	cleanup_orphaned_cowork_daemon
	cleanup_stale_desktop_helpers
	cleanup_stale_lock
	cleanup_stale_cowork_socket
	heal_autostart_entry
	heal_file_manager_entries
	backup_user_config
)

# ランチャーがコマンド位置で実行してよい外部プログラム
# 今のところRPM向けランチャーの「Electronが無い」ダイアログのみで、
# 増やす時は意図して追加する
readonly ALLOWED_EXTERNAL=(
	zenity
	kdialog
)

#
# @brief テスト用の一時ディレクトリを用意し、StartupWMClassの検証対象を読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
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

	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/app-asar.sh
	source "$SCRIPT_DIR/../scripts/patches/app-asar.sh"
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
# @brief パッケージ用スクリプトのランチャー用ヒアドキュメント本体を、行番号付きで返す
# @param $1 パッケージ用スクリプト名
# @stdout 行番号と本文をコロンで区切った行 (grep -nと同じ形なので、cut -d: -f1で番号を戻せる)
#
# 行頭のcat > ... << EOFと、行頭のみのEOFの組を手掛かりに切り出し、
# ランチャーのsetup_logging呼び出しを含む1つの範囲に絞る
# rpmの<< SPECEOFは開始と見なさず、終端も^EOF$ではないため、
# 範囲がつながることはない
launcher_heredoc() {
	awk -v q="'" '
		!inhd && $0 ~ ("^cat > .*<<[[:space:]]*" q "?EOF" q \
			"?[[:space:]]*$") {
			inhd = 1
			body = ""
			next
		}
		inhd && /^EOF[[:space:]]*$/ {
			inhd = 0
			if (body ~ /setup_logging/) printf "%s", body
			next
		}
		inhd { body = body NR ":" $0 "\n" }
	' "${PACKAGING_DIR}/$1"
}

#
# @brief 標準入力の行番号付きの行から、指定した関数の呼び出し行の番号のみを返す
# @param $1 関数名
# @stdout 呼び出し行の行番号
#
# ランチャーの行頭に関数名があり、行末か空白が続く行を呼び出しと見なす
# コメント行は先に落とすため、後で判定を緩めてもコメント中の記述は数えない
call_lines() {
	grep -vE '^[0-9]+:[[:space:]]*#' \
		| grep -E "^[0-9]+:$1([[:space:]]|\$)" \
		| cut -d: -f1
}

#
# @brief ランチャーのヒアドキュメントから、コメント行を落として行番号も外した本文を返す
# @param $1 パッケージ用スクリプト名
# @stdout 行全体の一致で判定できるよう、行番号を外した本文
#
uncommented_launcher() {
	launcher_heredoc "$1" | grep -vE '^[0-9]+:[[:space:]]*#' \
		| cut -d: -f2- || true
}

#
# @brief スクリプト全体で、行頭の指定した関数への呼び出しが何回あるかを数える
# @param $1 パッケージ用スクリプト名
# @param $2 関数名
# @stdout 呼び出しの回数 (ヒアドキュメントの内外を問わない)
#
file_calls() {
	grep -vE '^[[:space:]]*#' "${PACKAGING_DIR}/$1" \
		| grep -cE "^$2([[:space:]]|\$)" || true
}

@test "pre-launch: every call appears once in order after setup_logging and before Electron" {
	# Electronの後に走る後片付けは起動前の後片付けではない
	# また、log_messageはsetup_loggingが先に走っていないと使用できない
	local script body start end call line lines count prev offenders=''
	for script in "${PACKAGING_SCRIPTS[@]}"; do
		body=$(launcher_heredoc "$script")
		start=$(grep -E '^[0-9]+:setup_logging \|\| exit 1$' \
			<<<"$body" | head -1 | cut -d: -f1)
		end=$(grep -E '^[0-9]+:run_electron_and_cleanup ' \
			<<<"$body" | head -1 | cut -d: -f1)
		if [[ -z "$start" || -z "$end" ]]; then
			offenders+="${script}: no setup_logging/Electron landmark"$'\n'
			continue
		fi

		prev=$start
		for call in "${PRELAUNCH_CALLS[@]}"; do
			lines=$(call_lines "$call" <<<"$body")
			count=$(grep -c . <<<"$lines" || true)
			if [[ "$count" -ne 1 ]]; then
				offenders+="${script}: ${call}: ${count} call site(s), want 1"$'\n'
				continue
			fi
			line=$lines
			if [[ "$line" -gt "$prev" && "$line" -lt "$end" ]]; then
				prev=$line
				continue
			fi
			offenders+="${script}: ${call}: line ${line} not in (${prev}, ${end})"$'\n'
		done
	done

	[[ -z "$offenders" ]] || {
		printf 'pre-launch call missing, duplicated, or out of order:\n%s' \
			"$offenders" >&2
		false
	}
}

@test "pre-launch: no pre-launch call site sits outside the launcher heredoc" {
	# cat >のすぐ横に記述した呼び出しは、起動時ではなくビルド時に走ってしまう
	local script body call inside in_file offenders=''
	for script in "${PACKAGING_SCRIPTS[@]}"; do
		body=$(launcher_heredoc "$script")
		for call in "${PRELAUNCH_CALLS[@]}"; do
			inside=$(call_lines "$call" <<<"$body" \
				| grep -c . || true)
			in_file=$(file_calls "$script" "$call")
			[[ "$inside" -eq "$in_file" ]] && continue
			offenders+="${script}: ${call}: ${in_file} in file,"
			offenders+=" ${inside} in the launcher"$'\n'
		done
	done

	[[ -z "$offenders" ]] || {
		printf 'pre-launch call outside the launcher heredoc:\n%s' \
			"$offenders" >&2
		false
	}
}

@test "pre-launch: both launchers hand Electron to run_electron_and_cleanup, not exec" {
	# 単独のexecはランチャーを置き換えてしまうため、出力の絞り込みも
	# 終了後のCoworkとヘルパーの後片付けも走らなくなる
	local script body offenders=''
	for script in "${PACKAGING_SCRIPTS[@]}"; do
		body=$(uncommented_launcher "$script")
		grep -qE '^[[:space:]]*exec[[:space:]]' <<<"$body" || continue
		offenders+="${script}: launcher still execs"$'\n'
	done

	[[ -z "$offenders" ]] || {
		printf '%s' "$offenders" >&2
		false
	}
}

@test "pre-launch: the bundled Electron is not handed app.asar on argv (#696/#700)" {
	# Electronはresources/app.asarを自動で読み込むため、argvに余分な項目を
	# 渡すとアプリには開くべきファイルとして届く
	# RPM向けはPATH上のelectronを使用する場合に限ってapp.asarの引数を残している
	local body appimage_hits rpm_hits
	body=$(uncommented_launcher appimage.sh)
	appimage_hits=$(grep -c 'app\.asar' <<<"$body" || true)
	[[ $appimage_hits -eq 0 ]]

	body=$(uncommented_launcher rpm.sh)
	rpm_hits=$(grep -c 'app\.asar' <<<"$body" || true)
	[[ $rpm_hits -eq 1 ]]
	grep -B2 'app\.asar' <<<"$body" \
		| grep -qF "if [[ \\\$electron_exec == 'electron' ]]; then"
	run grep -qF 'app_path' <<<"$body"
	[[ $status -ne 0 ]]
}

#
# @brief ランチャーのヒアドキュメントから、コマンド位置に現れる語を1行1つで返す
# @param $1 パッケージ用スクリプト名
# @stdout コマンド位置の語
#
# コマンド位置とは、行頭、または;、&&、||、|、単独の{、!、そして
# if、elif、then、else、while、until、doの直後を指す
#
# 先にバックスラッシュで継続する行をつなぐため、継続行のオプションが
# コマンドとして読まれることはない
# 続いて引用符で囲まれた文字列、[[ ... ]]の判定、${...}の展開を落とすため、
# 文字列や判定、展開の中の語もコマンドとして読まれることはない
command_words() {
	uncommented_launcher "$1" \
		| sed -E -e ':a' -e '/\\$/N' -e 's/\\\n[[:space:]]*/ /' -e 'ta' \
		| sed -E -e "s/'[^']*'//g" -e 's/"[^"]*"//g' \
			-e 's/\[\[[^]]*\]\]//g' -e 's/\$\{[^}]*\}//g' \
		| sed -E -e 's/(;|&&|\|\||\||!)/\n/g' \
			-e 's/\<case[[:space:]]+([^[:space:]]+[[:space:]]+)?in\>/\n/g' \
			-e 's/(^|[[:space:]])\{([[:space:]]|$)/\n/g' \
			-e 's/\<(if|elif|then|else|while|until|do)\>/\n/g' \
		| awk '{ w = 1; if ($1 ~ /\)$/) w = 2 } NF >= w { print $w }'
}

@test "pre-launch: every launcher command is a builtin or a launcher-common function" {
	# launcher-common.shから関数が消えたり名前が変わったりしても、
	# ランチャーが呼んでいればbashは止まらない
	# 単に「command not found」をログに出して処理を続ける
	local common="${SCRIPT_DIR}/../scripts/launcher-common.sh"
	local -A shell_words=() provided=()
	local word script checked=0 offenders=''
	while read -r word; do
		shell_words[$word]=1
	done < <(compgen -k; compgen -b)
	for word in "${ALLOWED_EXTERNAL[@]}"; do
		shell_words[$word]=1
	done
	# shellcheck disable=SC2016  # 内側のシェルが$1を展開するため
	while read -r _ _ word; do
		provided[$word]=1
	done < <(env -i HOME="$HOME" PATH="$PATH" \
		bash --noprofile --norc -c \
		'source "$1" >/dev/null 2>&1; declare -F' _ "$common")
	((${#provided[@]} > 0)) || {
		printf 'sourcing %s defined no functions\n' "$common" >&2
		false
	}

	for script in "${PACKAGING_SCRIPTS[@]}"; do
		while read -r word; do
			[[ $word =~ ^[[:alpha:]_][[:alnum:]_]*\+?= ]] && continue
			[[ -n ${shell_words[$word]:-} ]] && continue
			checked=$((checked + 1))
			[[ -n ${provided[$word]:-} ]] && continue
			offenders+="${script}: ${word}"$'\n'
		done < <(command_words "$script")
	done

	((checked >= ${#PRELAUNCH_CALLS[@]} * ${#PACKAGING_SCRIPTS[@]})) || {
		printf 'checked only %d commands\n' "$checked" >&2
		false
	}
	[[ -z "$offenders" ]] || {
		printf '%s %s\n%s' 'not a shell builtin or keyword,' \
			'and not a function launcher-common.sh provides:' \
			"$offenders" >&2
		false
	}
}

@test "startup window class: derives the WM class from RPM and AppImage desktopName" {
	local item desktop_name expected
	for item in \
		'claude-desktop.desktop:claude-desktop' \
		'io.github.presire.claude-desktop-suse.desktop:io.github.presire.claude-desktop-suse'; do
		desktop_name="${item%%:*}"
		expected="${item#*:}"
		run _derive_startup_wm_class "$desktop_name"
		[[ $status -eq 0 ]] || { echo "case: $desktop_name: $output"; return 1; }
		[[ $output == "$expected" ]] \
			|| { echo "case: $desktop_name: got $output, want $expected"; return 1; }
	done
}

@test "startup window class: fails loudly when desktopName is empty or lacks the .desktop suffix" {
	local desktop_name
	for desktop_name in '' 'claude-desktop'; do
		run _derive_startup_wm_class "$desktop_name"
		[[ $status -eq 1 ]] || { echo "case: '$desktop_name' accepted"; return 1; }
		if [[ -z $desktop_name ]]; then
			[[ $output == *desktopName* && $output == *StartupWMClass* ]] \
				|| { echo "case: empty: $output"; return 1; }
		else
			[[ $output == *'.desktop suffix'* ]] \
				|| { echo "case: $desktop_name: $output"; return 1; }
		fi
	done
}
