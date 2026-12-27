#
# @file patches/tray.sh
# @brief トレイのアイコンとコンテキストメニューをLinuxで正しく動くようにする
#
# トレイアイコンのPNG化、CLAUDE_TRAY_USE_DARK_ICONによる明暗の上書き、
# Linuxでのコンテキストメニューの維持を扱う
#
# 読み込み元 : build.sh (patches/app-asar.shのパッチ段階から呼ばれる)
# 参照するグローバル変数 : project_root、main_js
# 変更するグローバル変数 : なし
#

#
# @brief トレイアイコンの種類の指定を、LinuxではPNGにする
# @global main_js (参照のみ)
# @global project_root (参照のみ: 失敗したときに戻るディレクトリ)
# @note 上流はトレイの種類を{flavor:"ico",safeIcon:...}の形でヘルパーに渡すため、
#       Linuxでは既にあるPNGの分岐を選ぶ
#       明暗はその分岐がTrayIconLinux-Dark.pngとTrayIconLinux.pngで選び分ける
#       SUSE版の--darkは成果物の段階でファイルを差し替えるため
#       (scripts/staging/icons.sh)、コードの変更は要らない
#       適用済みなら何も変更せず、対象が1箇所に定まらない場合はビルドを止める
#
patch_tray_icon_selection() {
	echo 'Patching tray icon selection for Linux visibility...'

	if ! INDEX_JS="$main_js" node << 'TRAY_FLAVOR_PATCH'
const fs = require('fs');
const p = process.env.INDEX_JS;
let code = fs.readFileSync(p, 'utf8');

// Only the flavor argument is rewritten; safeIcon stays as the caller
// passed it, so the env override and the force-dark argument keep their
// precedence.
const rawRe = /\{flavor:\s*[`'"]ico[`'"]\s*,\s*safeIcon\s*:/g;
const patchedRe = /\{flavor:\s*process\.platform\s*===\s*"win32"\s*\?\s*"ico"\s*:\s*"png"\s*,\s*safeIcon\s*:/;

const rawHits = [...code.matchAll(rawRe)];
if (patchedRe.test(code)) {
    if (rawHits.length) {
        console.log('  ERROR: both patched and unpatched flavor anchors ' +
            'are present');
        process.exit(1);
    }
    console.log('  Tray icon flavor already selects PNG on Linux');
    process.exit(0);
}
if (rawHits.length !== 1) {
    console.log('  ERROR: expected exactly 1 {flavor:"ico",safeIcon:' +
        '...}, found ' + rawHits.length);
    process.exit(1);
}
const m = rawHits[0];
code = code.slice(0, m.index) +
    '{flavor:process.platform==="win32"?"ico":"png",safeIcon:' +
    code.slice(m.index + m[0].length);
fs.writeFileSync(p, code);
console.log('  Patched tray icon flavor to use PNG on Linux');
TRAY_FLAVOR_PATCH
	then
		echo 'ERROR: tray icon flavor patch failed; Linux would keep' \
			'requesting the Windows .ico flavor' >&2
		cd "$project_root" || exit 1
		exit 1
	fi
	echo '##############################################################'
}

#
# @brief 上流のLinux向けトレイアイコンの三項演算子に
#        CLAUDE_TRAY_USE_DARK_ICONを組み込む
# @global main_js (参照のみ)
# @global project_root (参照のみ: 失敗したときに戻るディレクトリ)
# @stderr 対象が1箇所に定まらない場合のメッセージ
# @return 0 = 適用した、または適用済み、1 = 失敗 (ビルドを止める)
# @note claude-desktop-debianの#604、#820、#987から移植した
#       上流のデスクトップ環境の判定はkde、gnome、otherしか知らないため、
#       Cinnamonの暗いパネルと明るいGTKテーマの組み合わせでは
#       黒いTrayIconLinux.pngが選ばれてしまう
#       ランチャーのsetup_tray_icon_envがこの環境変数をexportする
#       値は3通りで、"1"はTrayIconLinux-Dark.png、"0"はTrayIconLinux.png、
#       それ以外は上流の選択をそのまま使う
#       読み取りはテーマの変更で再実行される選択関数の中にあるため、
#       テーマの再構築をまたいでも効き続ける
#       7.37095.0はnativeThemeを引数で受け取るため、テーマの式は
#       n.shouldUseDarkColorsであり、electron変数のnativeThemeを
#       前提にしない (#987)
#       三項演算子の前にsafeIconの強制がある場合はその外側に残す
#       (safeIconが真なら環境変数より優先される。Debianと同じ挙動)
#       三項演算子が見つからない場合や形が変わった場合は、
#       ドキュメントで案内しているのに効かない状態を出荷しないよう、
#       ビルドを失敗させる
#
patch_tray_icon_env_override() {
	echo 'Patching Linux tray icon selection (CLAUDE_TRAY_USE_DARK_ICON)...'

	if ! INDEX_JS="$main_js" node << 'TRAY_ICON_PATCH'
const fs = require('fs');
const indexJs = process.env.INDEX_JS;
let code = fs.readFileSync(indexJs, 'utf8');

const flag = 'process.env.CLAUDE_TRAY_USE_DARK_ICON';
const applied = flag + '==="1"||' + flag + '!=="0"&&(';

// The retained prefix must END an expression, so its last token has to
// be an allowlisted punctuator or `return`. A denylist would let
// `await lt()` / `this.#lt()` through and splice into the middle of an
// expression (the Debian #820 mispatch: p.process.env.CLAUDE_...).
// `&` is absent on purpose: an `a&&` prefix would be absorbed by the
// injected ||-chain. `||` is admitted because upstream ships
// `e||<callee>()`; there "0" cannot override a truthy `e` (upstream's
// own force-dark argument), which this patch cannot reach. A lone `|`
// is a bitwise operator, and a `=` only counts as an assignment when no
// `=!<>` precedes it: `===`, `!=`, `<=`, `>=` end a comparison operand,
// so splicing after them changes the comparison's meaning.
const spliceSafe = i => {
    const tail = code.slice(0, i).replace(/\s+$/, '');
    return tail === '' ||
        /(?:[(,;:?{[]|=>|\|\||(?<![=!<>])=)$/.test(tail) ||
        /(?:^|[^\w$.])return$/.test(tail);
};

// Idempotency keys on the identifier-free injected prefix, and every
// occurrence must start an expression: a copy glued to an identifier
// means a prior run spliced mid-expression, i.e. a corrupt bundle.
const seen = [];
for (let i = code.indexOf(applied); i !== -1;
        i = code.indexOf(applied, i + 1)) {
    seen.push(i);
}
if (seen.length) {
    if (seen.every(spliceSafe)) {
        console.log('  Tray icon env override already applied');
        process.exit(0);
    }
    console.log('  ERROR: the injected tri-state does not start an ' +
        'expression (e.g. p.' + flag + '); the bundle is corrupt. ' +
        'Re-extract a pristine asar and re-run.');
    process.exit(1);
}

// [safeIcon||]<callee>()==="gnome"||<theme>.shouldUseDarkColors
//   ?"TrayIconLinux-Dark.png":"TrayIconLinux.png"
// The callee accepts the bundler indirect-call shape ((0,i.oPe)()) and
// a plain property chain (p.lt()); q() accepts any string delimiter
// because minifiers re-emit literals as backtick templates.
// The theme capture takes the whole dotted chain before
// `.shouldUseDarkColors`, so 7.37095.0's `n` (nativeTheme passed as an
// argument) and the older `a.nativeTheme` both keep their prefix.
const q = s => '[`"\']' + s + '[`"\']';
const ternRe = new RegExp(
    String.raw`((?:\(0,\s*[\w$]+(?:\.[\w$]+)*\)|[\w$]+(?:\.[\w$]+)*))` +
    `\\(\\)\\s*===\\s*${q('gnome')}\\s*\\|\\|\\s*` +
    String.raw`([\w$]+(?:\.[\w$]+)*)\.shouldUseDarkColors` +
    `\\s*\\?\\s*${q('TrayIconLinux-Dark\\.png')}` +
    `\\s*:\\s*${q('TrayIconLinux\\.png')}`,
    'g');
const matches = [...code.matchAll(ternRe)];
if (matches.length !== 1) {
    console.log('  ERROR: expected exactly 1 TrayIconLinux ternary, ' +
        'found ' + matches.length);
    process.exit(1);
}

const m = matches[0];
if (!spliceSafe(m.index)) {
    console.log('  ERROR: TrayIconLinux ternary matched mid-expression' +
        ' (prefix ends "' + code.slice(0, m.index).slice(-16) + '"); ' +
        'widen the callee capture in scripts/patches/tray.sh');
    process.exit(1);
}

// Built by concatenation so no `$` lands in a replace() pattern.
// m[2] already carries the theme chain (n or a.nativeTheme).
const cond = applied +
    m[1] + '()==="gnome"||' +
    m[2] + '.shouldUseDarkColors)';
const replacement =
    cond + '?"TrayIconLinux-Dark.png":"TrayIconLinux.png"';
code = code.substring(0, m.index) + replacement +
    code.substring(m.index + m[0].length);
fs.writeFileSync(indexJs, code);
console.log('  Tray icon ternary (' + m[1] + '/' + m[2] +
    ') now honors CLAUDE_TRAY_USE_DARK_ICON (1=dark-panel, 0=plain)');
TRAY_ICON_PATCH
	then
		echo 'ERROR: tray icon env-override patch failed; without it' \
			'CLAUDE_TRAY_USE_DARK_ICON is inert. Re-derive the anchor' \
			'in scripts/patches/tray.sh against the new bundle, or' \
			'retire the patch if upstream learned about Cinnamon.' >&2
		cd "$project_root" || exit 1
		exit 1
	fi
	echo 'Tray icon env override applied'
	echo '##############################################################'
}

#
# @brief PCREに一致する箇所の数を数える
# @param $1 PCRE
# @param $2 対象のファイル
# @stdout 一致の数
# @note NUL区切りで読むため、整形されて改行を含むバンドルにも一致する
#
_count_tray_matches() {
	grep -zoP "$1" "$2" | tr -cd '\0' | wc -c
}

#
# @brief クリック用ヘルパーの本体にある"click"の登録の数を数える
# @param $1 ヘルパー名 (PCRE用にエスケープ済み)
# @param $2 対象のファイル
# @stdout 本体内の"click"の登録の数 (入れ子の位置も含む)
# @note 本体は再帰パターンで対応する}までを取り出すため、
#       ヘルパーの後ろに続くコードの登録は数えない
#
_count_helper_clicks() {
	local fn_text param
	fn_text=$(grep -zoP '(?<![$\w.])function\s+'"$1"'\s*\(\s*[$\w]+\s*,\s*[$\w]+\s*\)\s*(\{(?:[^{}]++|(?1))*\})' \
		"$2" | tr -d '\0')
	param=$(grep -zoP '^function\s+[$\w]+\s*\(\s*\K[$\w]+' <<< "$fn_text" | tr -d '\0')
	if [[ -z $param ]]; then
		echo 0
		return
	fi
	grep -zoP '(?<![$\w.])'"${param//\$/\\$}"'\s*\.\s*on\s*\(\s*"click"\s*,' <<< "$fn_text" \
		| tr -cd '\0' | wc -c
}

#
# @brief Linuxでトレイのコンテキストメニューを残し、使用量の取得を再開させる
# @global main_js (参照のみ)
# @global project_root (参照のみ)
# @stderr アンカーの数が想定と違う場合のメッセージ
# @return 0 = 完了 (適用済みの場合を含む)、1 = 適用できなかった (main_jsは変更しない)
# @note 上流は、トレイの使用量の行 (プランと使用率) を
#       サーバー側のフラグで切り替える
#       フラグが有効なときはコンテキストメニューを付けず、
#       更新のたびにif(GATE()){…setContextMenu(null)…}を実行し、
#       作成時もGATE()||(setContextMenu(MENU),…)で飛ばす
#       メニューは"right-click"の処理からpopUpContextMenu()で表示し、
#       そのときにバックグラウンドの使用量の取得が要求する
#       「トレイを開いた時刻」も記録する
#       どちらもElectronではmacOSとWindows専用で、
#       LinuxのStatusNotifierItemは空のdbusmenuしか公開しない
#       そのため右クリックでは何も表示されず、取得も止まったままになる
#       LinuxではsetContextMenuの2箇所でフラグの判定を飛ばし、
#       上流の使用量の更新がメニューを付け続けるようにする
#       トレイを開いた記録は"click" (SNIのActivate、左クリック) の処理で行う
#       上流は"click"の登録をヘルパー
#       function HELPER(a,b){a.on("click",(()=>{…r():b()}))…}
#       に置き、呼び出し側はHELPER(TRAY,(()=>{…})),TRAY.on("right-click",…)
#       になる。コールバックbは判定の結果で呼ばれないことがあるため、
#       記録はコールバックではなくヘルパー内の"click"の処理の先頭に入れ、
#       どちらの分岐でも実行されるようにする
#       ヘルパー名は"right-click"の直前の呼び出しから解決する
#       全てのアンカー (ゲート2箇所、クリック、right-click) を確認してから
#       作業用のコピーへ書き込み、検証後に1回で置き換える
#       失敗した場合は一時ファイルを消し、main_jsはバイト単位で変わらない
#       grepとsedの-zはバンドル全体を1つのレコードとして読むため、
#       整形されて改行を含むバンドルにも一致する
#
patch_tray_linux_context_menu() {
	echo 'Patching tray usage menu to stay on the Linux context menu...'
	local index_js="$main_js"
	local -a gate_funcs tray_vars mark_calls
	local gate_func gate_re tray_var tray_re mark_call
	local linux_off='process\.platform\s*!==\s*"linux"\s*&&\s*'
	local call_shape='^[$[:alnum:]_]+\(\{[[:alnum:]_:!,]*\}\)$'
	local clear_re clear_done_re attach_re attach_done_re
	local clear_total clear_done attach_total attach_done
	local helper_call_re helper_call_total helper_name='' helper_re
	local helper_def_total click_head_re click_done_re
	local click_total click_done click_off inject
	local work_js splice_js

	# 使用量の行のフラグはサーバー側で決まるため、
	# 書き換える対象は、メニューを外す処理と付け直す処理の2箇所
	# トレイの変数名は、ゲートが有効なときにsetContextMenu(null)で
	# 消す対象から解決する (適用済みの形にも一致させる)
	mapfile -t gate_funcs < <(grep -zoP \
		'if\s*\(\s*(?:'"$linux_off"')?\K[$\w]+(?=\s*\(\s*\)\s*\)\s*\{[^{}]{0,120}\.setContextMenu\s*\(\s*null\s*\))' \
		"$index_js" | tr '\0' '\n' | sort -u)
	mapfile -t tray_vars < <(grep -zoP \
		'if\s*\(\s*(?:'"$linux_off"')?[$\w]+\s*\(\s*\)\s*\)\s*\{[^{}]{0,120}?\K[$\w]+(?=\s*\.\s*setContextMenu\s*\(\s*null\s*\))' \
		"$index_js" | tr '\0' '\n' | sort -u)
	if [[ ${#gate_funcs[@]} -ne 1 || ${#tray_vars[@]} -ne 1 ]]; then
		echo "WARNING: expected exactly 1 gated tray setContextMenu(null)" \
			"clear and 1 Tray variable, found ${#gate_funcs[@]} and" \
			"${#tray_vars[@]} — Linux tray context menu patch not applied" >&2
		echo '##############################################################'
		return 1
	fi
	gate_func=${gate_funcs[0]}
	tray_var=${tray_vars[0]}
	gate_re="${gate_func//\$/\\$}"
	tray_re="${tray_var//\$/\\$}"
	echo "  Found tray usage-menu gate: $gate_func (tray: $tray_var)"

	clear_re='if\s*\(\s*(?:'"$linux_off"')?'"$gate_re"'\s*\(\s*\)\s*\)\s*\{[^{}]{0,120}\.setContextMenu\s*\(\s*null\s*\)'
	clear_done_re='if\s*\(\s*'"$linux_off$gate_re"'\s*\(\s*\)\s*\)\s*\{[^{}]{0,120}\.setContextMenu\s*\(\s*null\s*\)'
	attach_re='(?<![$\w.])(?:'"$linux_off"')?'"$gate_re"'\s*\(\s*\)\s*\|\|\s*\(\s*'"$tray_re"'\s*\.\s*setContextMenu\s*\('
	attach_done_re='(?<![$\w.])'"$linux_off$gate_re"'\s*\(\s*\)\s*\|\|\s*\(\s*'"$tray_re"'\s*\.\s*setContextMenu\s*\('
	clear_total=$(_count_tray_matches "$clear_re" "$index_js")
	attach_total=$(_count_tray_matches "$attach_re" "$index_js")
	if [[ $clear_total -ne 1 || $attach_total -ne 1 ]]; then
		echo "WARNING: expected exactly 1 gated menu clear and 1 gated" \
			"${tray_var}.setContextMenu attach, found ${clear_total} and" \
			"${attach_total} — Linux tray context menu patch not applied" >&2
		echo '##############################################################'
		return 1
	fi
	clear_done=$(_count_tray_matches "$clear_done_re" "$index_js")
	attach_done=$(_count_tray_matches "$attach_done_re" "$index_js")

	# NUL区切りで読む : 整形された呼び出しは行をまたぐことがある
	mapfile -t -d '' mark_calls < <(grep -zoP \
		'(?<![$\w.])'"$tray_re"'\s*\.\s*on\s*\(\s*"right-click"\s*,\s*\(?\s*\([^()]*\)\s*=>\s*\{\s*'"$gate_re"'\s*\(\s*\)\s*&&\s*\K[$\w]+\s*\(\s*\{[^{}]*\binteraction\s*:\s*!0[^{}]*\}\s*\)' \
		"$index_js" | sort -zu)

	# "click"の登録先を決める
	# "right-click"の直前にあるHELPER(TRAY,(()=>{…}))から
	# ヘルパー名を解決し、ヘルパー内の登録を対象にする
	helper_call_re='(?<![$\w.])\K[$\w]+(?=\s*\(\s*'"$tray_re"'\s*,\s*\(?\s*\([^()]*\)\s*=>\s*\{[^{}]*\}\s*\)?\s*\)\s*,\s*'"$tray_re"'\s*\.\s*on\s*\(\s*"right-click")'
	helper_call_total=$(_count_tray_matches "$helper_call_re" "$index_js")
	click_total=0
	if [[ $helper_call_total -eq 1 ]]; then
		helper_name=$(grep -zoP "$helper_call_re" "$index_js" | tr -d '\0')
		helper_re="${helper_name//\$/\\$}"
		helper_def_total=$(_count_tray_matches \
			'(?<![$\w.])function\s+'"$helper_re"'\s*\(' "$index_js")
		# ヘルパー本体の外へ探索が出ないよう、入れ子の{…}は
		# 再帰パターンで丸ごと読み飛ばし、本体直下の登録だけを探す
		click_head_re='(?<![$\w.])function\s+'"$helper_re"'\s*\(\s*([$\w]+)\s*,\s*[$\w]+\s*\)\s*\{(?:[^{}]|(\{(?:[^{}]++|(?2))*\}))*?(?<![$\w.])\1\s*\.\s*on\s*\(\s*"click"\s*,\s*\(?\s*\([^()]*\)\s*=>\s*'
		if [[ $helper_def_total -eq 1 ]]; then
			click_total=$(_count_helper_clicks "$helper_re" "$index_js")
			if [[ $click_total -eq 1 ]]; then
				click_total=$(_count_tray_matches "${click_head_re}"'\{' "$index_js")
			fi
		fi
	fi
	if [[ $click_total -ne 1 ]]; then
		echo "WARNING: expected exactly 1 ${tray_var} 'click' handler" \
			"in the click helper and 1 'right-click' tray-open call," \
			"found ${click_total} and ${#mark_calls[@]}" \
			"(helper calls: ${helper_call_total}) —" \
			"Linux tray usage poll stays paused" >&2
		echo '##############################################################'
		return 1
	fi
	click_done_re="${click_head_re}"'\{\s*process\.platform\s*===\s*"linux"\s*&&\s*'"$gate_re"'\s*\(\s*\)\s*&&\s*[$\w]+\s*\(\s*\{[^{}]*\binteraction\s*:\s*!0'
	click_done=$(_count_tray_matches "$click_done_re" "$index_js")

	if [[ $clear_done -eq 1 && $attach_done -eq 1 && $click_done -eq 1 ]]; then
		echo '  Tray context menu already kept on Linux (idempotent)'
		echo '  Tray left-click already records tray open on Linux (idempotent)'
		echo '##############################################################'
		return 0
	fi

	# 記録済みのときは"right-click"の呼び出しを必要としない
	mark_call=''
	if [[ $click_done -ne 1 ]]; then
		mark_call=${mark_calls[0]:-}
		mark_call=${mark_call//[[:space:]]/}
		if [[ ${#mark_calls[@]} -ne 1 ]] ||
			! [[ $mark_call =~ $call_shape ]]; then
			echo "WARNING: expected exactly 1 ${tray_var} 'click' handler" \
				"in the click helper and 1 'right-click' tray-open call," \
				"found ${click_total} and ${#mark_calls[@]} —" \
				"Linux tray usage poll stays paused" >&2
			echo '##############################################################'
			return 1
		fi
	fi

	# 全てのアンカーを確認できたので、作業用のコピーに書き込む
	work_js=$(mktemp "${index_js}.XXXXXX") || {
		echo 'WARNING: could not create a temp copy of the bundle —' \
			'Linux tray context menu patch not applied' >&2
		echo '##############################################################'
		return 1
	}
	splice_js="${work_js}.splice"
	if ! cat "$index_js" > "$work_js"; then
		rm -f "$work_js" "$splice_js"
		echo 'WARNING: could not copy the bundle —' \
			'Linux tray context menu patch not applied' >&2
		echo '##############################################################'
		return 1
	fi

	if [[ $clear_done -eq 0 ]]; then
		sed -z -i -E \
			"s/(if[[:space:]]*\([[:space:]]*)(${gate_re}[[:space:]]*\([[:space:]]*\)[[:space:]]*\)[[:space:]]*\{[^{}]{0,120}\.setContextMenu[[:space:]]*\([[:space:]]*null[[:space:]]*\))/\1process.platform!==\"linux\"\&\&\2/" \
			"$work_js"
	fi
	if [[ $attach_done -eq 0 ]]; then
		sed -z -i -E \
			"s/(^|[^[:alnum:]_\$.])(${gate_re}[[:space:]]*\([[:space:]]*\)[[:space:]]*\|\|[[:space:]]*\([[:space:]]*${tray_re}[[:space:]]*\.[[:space:]]*setContextMenu[[:space:]]*\()/\1process.platform!==\"linux\"\&\&\2/" \
			"$work_js"
	fi

	# 記録は"click"の処理の先頭の{の直後に入れる
	# 位置はgrepの-bで取り、書き換えは先頭と末尾をつなぎ直す
	if [[ $click_done -ne 1 ]]; then
		click_off=$(grep -zboP "${click_head_re}"'\K\{' "$work_js" | tr -d '\0')
		click_off=${click_off%%:*}
		inject="process.platform===\"linux\"&&${gate_func}()&&${mark_call};"
		if ! [[ $click_off =~ ^[0-9]+$ ]] ||
			! {
				head -c $((click_off + 1)) "$work_js"
				printf '%s' "$inject"
				tail -c +$((click_off + 2)) "$work_js"
			} > "$splice_js" ||
			! cat "$splice_js" > "$work_js"; then
			rm -f "$work_js" "$splice_js"
			echo "WARNING: rewrite of the ${tray_var} 'click' handler did" \
				"not apply — Linux tray usage poll stays paused" >&2
			echo '##############################################################'
			return 1
		fi
	fi
	rm -f "$splice_js"

	clear_done=$(_count_tray_matches "$clear_done_re" "$work_js")
	attach_done=$(_count_tray_matches "$attach_done_re" "$work_js")
	click_done=$(_count_tray_matches "$click_done_re" "$work_js")
	if [[ $clear_done -ne 1 || $attach_done -ne 1 ]]; then
		rm -f "$work_js"
		echo "WARNING: rewrite of the gated ${tray_var}.setContextMenu" \
			"sites did not apply — Linux tray context menu patch" \
			"not applied" >&2
		echo '##############################################################'
		return 1
	fi
	if [[ $click_done -ne 1 ]]; then
		rm -f "$work_js"
		echo "WARNING: rewrite of the ${tray_var} 'click' handler did not" \
			"apply — Linux tray usage poll stays paused" >&2
		echo '##############################################################'
		return 1
	fi
	# 同じディレクトリ内のrenameで置き換え、途中で失敗しても元のファイルを壊さない
	if ! chmod --reference="$index_js" "$work_js" ||
		! mv -f "$work_js" "$index_js"; then
		rm -f "$work_js"
		echo 'WARNING: could not write the patched bundle back —' \
			'Linux tray context menu patch not applied' >&2
		echo '##############################################################'
		return 1
	fi

	echo '  Kept tray context menu attached on Linux (usage gate skipped)'
	# クリック側が適用済みだった場合は記録呼び出しを取り出していないため、括弧を出さない
	if [[ -z $mark_call ]]; then
		echo '  Tray left-click already records tray open on Linux'
	else
		echo "  Tray left-click records tray open on Linux" \
			"(${mark_call}, in click helper ${helper_name})"
	fi
	echo 'Patched tray usage menu for the Linux context menu'
	echo '##############################################################'
}
