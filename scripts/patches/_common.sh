#
# @file patches/_common.sh
# @brief パッチ処理で共通に使用する関数と、パッチが効いたかの検証をまとめる
#
# メインプロセスのチャンク解決、検知用の仕掛け (tripwire)、
# パッチの効果判定を提供する
# 実行するスクリプトではなく、パッチのスクリプトからsourceして使用する
#
# 読み込み元: build.sh (patches/app-asar.sh経由)、scripts/verify-patches.sh
# 参照するグローバル変数: project_root (ビルド時のみ)
# 変更するグローバル変数: patch_noop_declared、_ANCHOR_Q、_PATCH_EFFECT_ALLOWLIST
#

#
# @brief index.jsのパスから、メインプロセス本体のJavaScriptを特定する
# @param $1 index.jsのパス
# @stdout 解決したパス (index.js自身か、index.jsがrequireするチャンク)
# @stderr 失敗した理由
# @return 0: 解決できた、1: 解決できなかった
# @note 上流1.19367.0以降、バンドルは分割され、index.jsは本体のチャンクを
#       requireするのみの小さなスタブになった
#       本体チャンクはindex.chunk-<ハッシュ>.jsで、名前はリリースごとに変わる
#       新しいバンドルは、本体より先に小さなランタイムのチャンクを読むこともある
#       そのためスタブのrequireをたどり、複数ある場合はLinux向けパッチが使用する
#       menuBarEnabled設定を持つチャンクを1つのみ選ぶ
#       分割前の構成ではindex.jsをそのまま返す
#
# 安全のため、次の条件を守る
#   - 直接の相対CommonJS参照 (require("./...")) のみをたどる
#     素のモジュール名は無視する
#     grepによる文字列の一致で取り出すため、コメントや文字列の中のrequireは区別しない
#   - 取り出したファイル名はindex.chunk-[A-Za-z0-9_-]+.jsに完全一致させる
#     パス区切り、".."、任意のパスは許可しない
#   - チャンクらしい参照が壊れた形で存在する場合は、旧形式とみなさず失敗する
#   - 直接のチャンク参照が複数ある場合は、menuBarEnabled設定を持つ本体チャンクが
#     ちょうど1つでなければならない
#   - 参照先が存在しない、または0バイトの場合は失敗する
#
_resolve_main_js() {
	local index_js_path="${1:-}"
	# tr_TRでは[A-Za-z]がiに一致せず、正しいチャンク名を拒否するため固定する
	local LC_ALL=C

	if [[ -z $index_js_path ]]; then
		echo '_resolve_main_js: index.js path is required' >&2
		return 1
	fi

	if [[ ! -f $index_js_path ]]; then
		echo "_resolve_main_js: not found: $index_js_path" >&2
		return 1
	fi

	if [[ ! -s $index_js_path ]]; then
		echo "_resolve_main_js: zero-byte file: $index_js_path" >&2
		return 1
	fi

	local build_dir
	build_dir="${index_js_path%/*}"

	# スタブがrequireしている相対パスの引数を全て取り出す
	# require("./...")とrequire('./...')の両方を対象にし、
	# requireと引数の間の空白は許す
	# 後方参照で、閉じるクォートが開いたクォートと同じ種類であることを保証する
	local -a require_paths
	mapfile -t require_paths < <(
		grep -oP "require\s*\(\s*([\"'])\./\K[^\"']+(?=\1\s*\))" \
			"$index_js_path" || true
	)

	# チャンクらしい参照を、安全なものと危険なものに分ける
	# チャンクらしい: ファイル名がindex.chunk-で始まる
	# 安全: ^index\.chunk-[A-Za-z0-9_-]+\.js$に完全一致する
	# 危険: チャンクらしいが安全な形に一致しない
	#       (パス遡り、"/"を含む、ハッシュが空等)
	local -a safe_chunks=()
	local -a unsafe_refs=()
	local rp
	for rp in "${require_paths[@]}"; do
		if [[ $rp == index.chunk-* ]]; then
			if [[ $rp =~ ^index\.chunk-[A-Za-z0-9_-]+\.js$ ]]; then
				safe_chunks+=("$rp")
			else
				unsafe_refs+=("$rp")
			fi
		fi
	done

	# 危険なチャンク参照が1つでもあれば、判断せずに失敗する
	if (( ${#unsafe_refs[@]} > 0 )); then
		local joined
		joined="$(IFS=', '; printf '%s' "${unsafe_refs[*]}")"
		echo "_resolve_main_js: malformed/unsafe chunk" \
			"reference(s): $joined" >&2
		return 1
	fi

	# チャンク参照が無い場合は、分割前の単一バンドルとみなす
	if (( ${#safe_chunks[@]} == 0 )); then
		printf '%s\n' "$index_js_path"
		return 0
	fi

	# 参照先が全て実在し0バイトでないことを確認する
	# 複数ある場合は起動用の小さなチャンクが本体より先に読み込まれるため、
	# menuBarEnabled設定を持つチャンクを本体とみなして選ぶ
	# ハッシュ、requireの順序、相対的なファイルサイズに依存しない選び方になる
	local -a main_chunks=()
	local chunk_name chunk_path
	for chunk_name in "${safe_chunks[@]}"; do
		chunk_path="$build_dir/$chunk_name"
		if [[ ! -f $chunk_path ]]; then
			echo "_resolve_main_js: referenced chunk not" \
				"found: $chunk_path" >&2
			return 1
		fi
		if [[ ! -s $chunk_path ]]; then
			echo "_resolve_main_js: zero-byte chunk:" \
				"$chunk_path" >&2
			return 1
		fi
		if (( ${#safe_chunks[@]} == 1 )) || LC_ALL=C grep -aqE \
			'menuBarEnabled:[[:space:]]*' "$chunk_path"; then
			main_chunks+=("$chunk_path")
		fi
	done

	if (( ${#main_chunks[@]} == 1 )); then
		printf '%s\n' "${main_chunks[0]}"
		return 0
	fi

	# 本体チャンクを1つに絞れない場合、設定を持つチャンクが無いか複数ある
	# どちらも曖昧なので、推測せずに失敗する
	local joined
	joined="$(IFS=', '; printf '%s' "${safe_chunks[*]}")"
	echo "_resolve_main_js: multiple main chunk" \
		"references found without a unique application chunk:" \
		"$joined" >&2
	return 1
}

#
# @brief MB-1の検知用の仕掛け (tripwire) として、menuBarEnabled:!0が
#        メインプロセスのJavaScriptに残っているかを確認する
# @param $1 メインプロセスのJavaScriptのパス
# @stderr 見つからない場合の診断メッセージ
# @return 0: 見つかった、1: 見つからない
# @note この設定は、メニューバーを表示したままにする既定値で、
#       トレイのパッチが前提にしている
#       上流が既定値を反転させると、Linuxではメニューバーが既定で
#       非表示になってしまう
#
_check_mb1_tripwire() {
	local main_js_path="${1:-}"

	if [[ -z $main_js_path || ! -f $main_js_path ]]; then
		echo '_check_mb1_tripwire: main JS path is required' \
			'and must exist' >&2
		return 1
	fi

	if ! LC_ALL=C grep -aqE \
		'menuBarEnabled:[[:space:]]*!0' "$main_js_path"; then
		echo 'Tripwire (MB-1): "menuBarEnabled:!0" is gone from' \
			'the bundle — upstream may have flipped the menu-bar' \
			'default. Re-evaluate the tray patches before' \
			'shipping.' >&2
		return 1
	fi
	return 0
}

#
# @brief FM-1の検知用の仕掛け (tripwire) として、ファイルマネージャー項目を
#        書き出す上流の処理の形が残っているかを確認する
# @param $1 メインプロセスのJavaScriptのパス
# @stderr 欠けている要素の診断メッセージ
# @return 0: すべて見つかった、1: いずれかが見つからない
# @note launcher-common.shのheal_file_manager_entriesは、
#       目印 (X-Claude-Generated=true)、出力先 (nautilus/scripts、
#       kio/servicemenus、kservices5/ServiceMenus)、スクリプトの
#       [ -x ... ] || exit 0 ガード、basename(execPath)から付けるIcon=名を
#       頼りに項目を見つけて直す
#       上流がこの形を変えると、修復は何も見つけられないまま黙って止まるため、
#       ビルドを止めて見直させる
#       テンプレートの文字列なので、${...}の補間の中のみ空白を許す
#
_check_file_manager_tripwire() {
	local main_js_path="${1:-}" i

	if [[ -z $main_js_path || ! -f $main_js_path ]]; then
		echo '_check_file_manager_tripwire: main JS path is required' \
			'and must exist' >&2
		return 1
	fi

	local -a labels=(
		'marker X-Claude-Generated=true'
		'nautilus/scripts location'
		'kio/servicemenus location'
		'kservices5/ServiceMenus location'
		'Icon=<basename of execPath>'
		"script guard [ -x '<execPath>' ] || exit 0"
	)
	local -a patterns=(
		'X-Claude-Generated=true'
		'nautilus/scripts'
		'kio/servicemenus'
		'kservices5/ServiceMenus'
		'Icon=\$\{[^}]*basename\([^)]*\)[[:space:]]*\}'
		'\[ -x \$\{[^}]*\} \] \|\| exit 0'
	)

	for i in "${!patterns[@]}"; do
		LC_ALL=C grep -aqE -- "${patterns[i]}" "$main_js_path" &&
			continue
		echo "Tripwire (FM-1): ${labels[i]} is gone from the bundle" \
			'— upstream changed how it writes the "Send to Claude" /' \
			'"Open in Claude Code" file-manager entries. Re-check' \
			'patch_file_manager_entries_linux and' \
			'heal_file_manager_entries before shipping.' >&2
		return 1
	done
	return 0
}

#
# @brief org-pluginsの検知用の仕掛け (tripwire) として、上流のLinux分岐が
#        /etc/claude-desktop/org-pluginsを返す形で残っているかを確認する
# @param $1 メインプロセスのJavaScriptのパス
# @stderr 見つからない場合の診断メッセージ
# @return 0: 見つかった、1: 見つからない
# @note 上流18.35363.2はorg-pluginsのパス解決switchに
#       case"linux":return"/etc/claude-desktop/org-plugins"を自前で持つ
#       そのためSUSEはorg-pluginsのパッチを持たず、このパスを前提にしている
#       (D-006: 効果のないパッチは維持しない)
#       上流がこの分岐を外すか別のパスに変えると、Linuxでorg-pluginsの
#       マーケットプレイス機能が黙って無効になる、または文書と食い違うため、
#       ビルドを止めて見直させる
#       引用符はバッククォートやシングルクォートの再出力にも一致させ、
#       トークン間の空白と改行を許す (grep -zでファイル全体を1件として扱う)
#       文字列の有無ではなく分岐として確かめるため、
#       switch(process.platform){...}の本体の中にあるcaseのみを数える
#       (入れ子の波括弧は再帰パターンで読み飛ばす)
#       コメントや設定画面の説明文に同じ文字列があっても通さない
#
_check_org_plugins_tripwire() {
	local main_js_path="${1:-}"

	if [[ -z $main_js_path || ! -f $main_js_path ]]; then
		echo '_check_org_plugins_tripwire: main JS path is required' \
			'and must exist' >&2
		return 1
	fi

	local re='switch\s*\(\s*process\s*\.\s*platform\s*\)\s*\{'
	re+='(?:[^{}]|(\{(?:[^{}]++|(?1))*\}))*?'
	re+="(?<![\\w\$.])case\\s*${_ANCHOR_Q}linux${_ANCHOR_Q}\\s*:\\s*"
	re+="return\\s*${_ANCHOR_Q}/etc/claude-desktop/org-plugins${_ANCHOR_Q}"
	if ! LC_ALL=C grep -azqP -- "$re" "$main_js_path"; then
		echo 'Tripwire (ORG-1): upstream'"'"'s Linux org-plugins case' \
			'(case"linux":return"/etc/claude-desktop/org-plugins")' \
			'is gone from the bundle — upstream may have removed or' \
			'moved the Linux path. Re-evaluate whether an org-plugins' \
			'patch is needed again (it was retired for 18.35363.2)' \
			'and the /etc/claude-desktop/org-plugins documentation' \
			'before shipping.' >&2
		return 1
	fi
	return 0
}

#
# @brief Claude Codeの検知用の仕掛け (tripwire) として、getHostPlatformが
#        Linuxでlinux-arm64/linux-x64を返す分岐が残っているかを確認する
# @param $1 メインプロセスのJavaScriptのパス
# @stderr 見つからない場合の診断メッセージ
# @return 0: 見つかった、1: 見つからない
# @note 上流がこの分岐を外すと、Linux向けに同梱されたClaude Codeの
#       バイナリを選べなくなるため、ビルドを止めて見直させる
#
_check_claude_code_tripwire() {
	local main_js_path="${1:-}"

	if [[ -z $main_js_path || ! -f $main_js_path ]]; then
		echo '_check_claude_code_tripwire: main JS path is required' \
			'and must exist' >&2
		return 1
	fi

	local re='getHostPlatform\s*\(\s*\)\s*\{[^{}]*?'
	re+="if\\s*\\(\\s*process\\s*\\.\\s*platform\\s*===\\s*${_ANCHOR_Q}linux${_ANCHOR_Q}\\s*\\)"
	re+="\\s*return\\s+[\$\\w]+\\s*===\\s*${_ANCHOR_Q}arm64${_ANCHOR_Q}\\s*"
	re+="\\?\\s*${_ANCHOR_Q}linux-arm64${_ANCHOR_Q}\\s*:\\s*${_ANCHOR_Q}linux-x64${_ANCHOR_Q}"
	if ! LC_ALL=C grep -azqP -- "$re" "$main_js_path"; then
		echo 'Tripwire (CC-1): the Linux branch of getHostPlatform' \
			'(linux-arm64/linux-x64) is gone from the bundle —' \
			'upstream may have removed or reshaped it. The bundled' \
			'Claude Code binary would not be selected on Linux.' \
			'Re-evaluate before shipping.' >&2
		return 1
	fi
	return 0
}

#
# @brief パッチ段階の前後で.vite/build配下のJavaScriptを比べ、
#        変更または追加されたファイルがすべて構文として正しいかを確かめる
# @param $1 snapshot: パッチ前のダイジェストを記録する、check: 検査する
# @param $2 ダイジェストを保存するJSONファイルのパス
# @global work_dir (参照のみ) 固定バージョンのacornを解決するビルドの作業ディレクトリ
# @stdout 検査したファイル数
# @stderr 解析できなかったファイルとエラーの内容
# @return 0: 成功、1: 解析できないファイルがある、2: 引数や環境の誤り
# @note 1つのチャンクに壊れたJavaScriptを差し込むと、Electronがそのチャンクを
#       読み込むまで誰も気付かないため、ビルドの時点で止める
#       判定にはacorn.cjsで読み込むacorn@8.19.0を使用する
#
_check_patched_js() {
	local mode="${1:-}"
	local state="${2:-}"

	if [[ -z $state ]] || ! command -v node >/dev/null 2>&1; then
		echo '_check_patched_js: a state file and node are required' >&2
		return 2
	fi
	PATCH_WORK_DIR="${work_dir:-}" node \
		"${BASH_SOURCE[0]%/*}/js-parse-check.cjs" "$mode" \
		'app.asar.contents/.vite/build' "$state"
}

#
# @brief 端末情報を収集するモジュール「Umber Finch」が含まれないことを確認する
# @param $1 展開したapp.asarのディレクトリ
# @stderr 見つかったファイルと、出荷を止める理由
# @return 0: 含まれない、1: 含まれる、またはディレクトリを読めない
# @note Claude 20.3155.1に同梱され、20.3155.2で外された (D-009)
#       暗号化された本体はファイル名、呼び出し側とネイティブ部品は
#       モジュール名、送信先、有効化フラグ、著作権表示の文字列で見つける
#       名前と文字列をすべて変えて再導入された場合は検出できない
#
_check_umber_finch_absent() {
	local contents_dir="${1:-}"
	local re='umber[-_ ]?finch|device_check_token'
	# 無関係な長い数値の一部には反応しない
	re+='|(^|[^0-9])4002574122([^0-9]|$)'
	re+='|Anti-fraud code that belongs to Anthropic'
	local found named grep_status

	if [[ -z $contents_dir || ! -d $contents_dir ]]; then
		echo '_check_umber_finch_absent: extracted app.asar directory' \
			'is required and must exist' >&2
		return 1
	fi

	found=$(LC_ALL=C grep -rlaiE -- "$re" "$contents_dir")
	grep_status=$?
	if (( grep_status > 1 )); then
		echo "_check_umber_finch_absent: cannot scan $contents_dir" >&2
		return 1
	fi
	if ! named=$(find "$contents_dir" -iregex '.*/umber[-_]?finch[^/]*'); then
		echo "_check_umber_finch_absent: cannot list $contents_dir" >&2
		return 1
	fi
	found+=$'\n'$named
	found=$(sort -u <<< "$found" | sed '/^$/d')
	if [[ -n $found ]]; then
		echo 'Umber Finch: this Claude release contains the hidden' \
			'device-check module. Refusing to build it (D-009).' \
			'Found in:' >&2
		printf '  %s\n' "${found//$'\n'/$'\n  '}" >&2
		return 1
	fi
	return 0
}

# minify済みのJavaScriptのアンカーに使用するクォートの集合
# 上流がminifierを入れ替え (Debian #820)、ほぼ全ての文字列リテラルを
# バッククォートのテンプレートとして出力し直した
# そのため半角二重引用符のみで記述したアンカーは、新しいバンドルに一致しない
# アンカーの区切りは必ず_ANCHOR_Qで表す
_ANCHOR_Q='[`"'"'"']'

#
# @brief アンカーがファイル内の1箇所のみに一致することを確認する
# @param $1 対象のファイル
# @param $2 検索するPCRE
# @param $3 診断メッセージに出すアンカーの名前
# @stderr 一致件数が1でない場合の警告
# @return 0: 1箇所のみ一致した、1: それ以外
# @note 2箇所以上に一致したまま最初の箇所を書き換えると、
#       意図しない場所を壊すため、呼び出し側は警告を出してパッチを飛ばす
#       一致0件もアンカーの見落としとして警告するが、
#       Windowsのインストーラ由来のバンドルに無いことが不具合とは限らないため、
#       失敗にはせず飛ばすのみにする
#
_assert_single_anchor_match() {
	local file="${1:-}"
	local pattern="${2:-}"
	local label="${3:-anchor}"
	local count=0

	if [[ -n $file && -n $pattern && -f $file ]]; then
		count=$(grep -oP -- "$pattern" "$file" 2>/dev/null | wc -l)
		count=${count//[[:space:]]/}
	fi
	if [[ $count -eq 1 ]]; then
		return 0
	fi
	if [[ $count -eq 0 ]]; then
		echo "  WARNING: anchor '$label' not found in" \
			"$(basename "$file") — skipping" >&2
	else
		echo "  WARNING: anchor '$label' matched $count sites" \
			'in '"$(basename "$file")"'(expected 1) — skipping' \
			'to avoid patching the wrong one' >&2
	fi
	return 1
}

#
# @brief app.asar.contents/.vite/build配下の全ファイルのダイジェストを取る
# @stdout 16進数のダイジェスト
# @return 0: 取得できた、1: ディレクトリが無い、または空
# @note パッチはこのディレクトリに書き込む前提なので、
#       別の場所に書き込むパッチはこの検査では検出できない
#       対象が無い場合に定数へ丸めると、再実行時に両辺が一致して
#       誤って合格するため、その場合は失敗させる
#       相対パスはパッチ適用時のカレントディレクトリ (ステージング先) を基準にする
#
_patch_bundle_digest() {
	local build_dir='app.asar.contents/.vite/build'
	local probe

	if [[ ! -d $build_dir ]]; then
		return 1
	fi
	probe=$(find "$build_dir" -type f -print -quit)
	if [[ -z $probe ]]; then
		return 1
	fi
	find "$build_dir" -type f -print0 | LC_ALL=C sort -z \
		| xargs -0 sha256sum | sha256sum | cut -d' ' -f1
}

#
# @brief パッチ段階を再実行する前後で、バンドルのバイト列が変わらないことを確認する
# @param $1 再実行前のダイジェスト
# @param $2 再実行後のダイジェスト
# @stderr ダイジェストが異なる場合の診断メッセージ
# @return 0: 変化なし、1: 変化あり
# @note 1バイトでも変わった場合は、パッチの冪等性ガードが自分の出力を
#       見落として二重に適用している
#       再実行はPATCH_STAGE_RERUN=1を指定した場合のみ行う
#
_check_patch_stage_idempotent() {
	local before="${1:-}"
	local after="${2:-}"

	if [[ -z $before || -z $after ]]; then
		echo 'Idempotency: missing bundle digest — cannot' \
			'verify the re-run left the bundle unchanged' >&2
		return 1
	fi
	if [[ $before == "$after" ]]; then
		return 0
	fi
	echo 'Idempotency: second patch pass over the already-patched' \
		'bundle changed bytes — a patch guard misses its own' \
		'output and re-applies. Refuse to ship.' >&2
	return 1
}

# 何も変更しないことが意図的で、レビュー済みのパッチ関数を並べる
# それ以外の関数は、最初の実行で必ず.vite/buildを変更しなければならない
# ダイジェストが変わらない場合はアンカーがずれた可能性が高く、
# そのままでは上流の挙動のまま静かに出荷されてしまう
# 各項目には根拠を1行で添え、固定バージョンを更新するたびに見直す
#
# 許可リストに記載してよいのは、そのパッチ自身が想定した分岐として何も変更しない場合のみ
# 上流の形が変わって修正が不要になった場合か、ファイルに書き込まない関数に限る
# 適用されるはずのパッチが適用されなかった場合は、許可リストに追加するのではなく
# 調査すべき問題として扱う
# -gを付けるのは、Batsがsetup()からこのファイルをsourceするため
# 単なるdeclareでは関数内のローカル配列になってしまう
declare -gA _PATCH_EFFECT_ALLOWLIST=(
	[patch_config_write_merge]='only checks that upstream still refuses degraded-load writes and re-merges on-disk mcpServers; writes no file'
	[patch_pe_sidecar_linux_guard]='the Windows-derived 20.10192.1 bundle may ship without the GitHub builtin MCP sidecar, leaving no .exe spawn to guard'
)

# パッチがレビュー済みの「何も変更しない」分岐に入ったことを示すフラグ
# _run_suse_patch_functionが各パッチの実行前に空にする
patch_noop_declared=''

#
# @brief レビュー済みの「何も変更しない」分岐に入ったことを記録する
# @global patch_noop_declared フラグ (本関数で設定する)
# @note _check_patch_effectが、アンカーのずれと意図した無変更を区別するために使用する
#
_declare_patch_noop() {
	patch_noop_declared='1'
}

#
# @brief 実行したパッチがバンドルを実際に変更したかを判定する
# @param $1 パッチ関数の名前
# @param $2 実行前のダイジェスト
# @param $3 実行後のダイジェスト
# @param $4 何も変更しない分岐に入ったことを示すフラグ (1の場合は宣言済み)
# @stderr 判定に失敗した場合、関数名を含む診断メッセージ
# @return 0: 変更した、または宣言済みの許可リスト内の無変更、1: それ以外
# @note ダイジェストが変われば有効とみなす
#       変わらない場合は_PATCH_EFFECT_ALLOWLISTに載っている関数のみを許可し、
#       それ以外はアンカーがずれた可能性があるため、パッチ段階を失敗させる
#       許可リスト内の関数でも_declare_patch_noopを呼んでいなければ、
#       アンカーを見落として素通りしたことになるため失敗させる
#
_check_patch_effect() {
	local fn="${1:-}"
	local before="${2:-}"
	local after="${3:-}"
	local declared="${4:-}"

	if [[ -z $fn || -z $before || -z $after ]]; then
		echo "Patch effect: missing digest for '${fn:-<unknown>}' —" \
			'cannot prove the patch changed the bundle' >&2
		return 1
	fi
	if [[ $before != "$after" ]]; then
		echo "Patch effect: $fn changed the bundle (effective)"
		return 0
	fi
	if [[ -n ${_PATCH_EFFECT_ALLOWLIST[$fn]:-} && $declared == '1' ]]; then
		echo "Patch effect: $fn is an allowlisted no-op —" \
			"${_PATCH_EFFECT_ALLOWLIST[$fn]}"
		return 0
	fi
	if [[ -n ${_PATCH_EFFECT_ALLOWLIST[$fn]:-} ]]; then
		echo "Patch effect: '$fn' is allowlisted but did not reach" \
			'its reviewed no-op branch (_declare_patch_noop), so' \
			'its anchor most likely drifted.' >&2
		return 1
	fi
	echo "Patch effect: '$fn' left" \
		'app.asar.contents/.vite/build byte-identical.' \
		'Its anchor may have drifted, or it is a new intentional' \
		'no-op that needs a reviewed entry in' \
		'_PATCH_EFFECT_ALLOWLIST (scripts/patches/_common.sh).' >&2
	return 1
}
