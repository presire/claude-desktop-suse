#
# @file config.sh
# @brief 設定の書き込み保護の確認と、フォルダ登録に関する2つのパッチをまとめる
#
# 1. 設定の読み込みに失敗しても書き込みでmcpServersが消えないよう、
#    上流が持つ保護が残っていることを確認する (書き換えはしない)
# 2. addTrustedFolderに.asarパスを拒否させる
# 3. --add-dirのCLI引き渡しとセッション復元から.asarの項目を取り除く
#
# 読み込み元 : build.sh
# 参照するグローバル変数 : main_js、project_root、_ANCHOR_Q (_common.shで定義)
# 変更するグローバル変数 : なし
#

#
# @brief 上流の設定書き込みの保護が残っていることを確認する
# @global main_js (参照のみ) 確認するメインプロセス用のチャンク
# @global project_root (参照のみ) 異常終了時に戻る先
# @stderr 保護が見つからない場合の診断メッセージ
# @note 上流は、設定の読み込みが劣化している間は書き込みを拒否し("parked")、
#       通常の保存ではディスク上のmcpServersを読み直してマージする
#       どれかが消えた場合は、mcpServersが失われ得る状態を出荷しないよう
#       ビルドを失敗させる
#
patch_config_write_merge() {
	echo 'Checking the upstream mcpServers protection on config writes...'
	local pattern
	for pattern in \
		'Refusing config write: the load was degraded' \
		"Promise\.resolve\(\s*${_ANCHOR_Q}parked${_ANCHOR_Q}\s*\)" \
		'mcpServers\s*:\s*Object\.fromEntries\('; do
		grep -qP -- "$pattern" "$main_js" && continue
		echo 'ERROR: upstream config write protection is gone' \
			"(missing: $pattern); mcpServers could be lost after a" \
			'failed config load.' >&2
		cd "$project_root" || exit 1
		exit 1
	done
	echo '  Upstream refuses degraded-load writes and re-merges mcpServers'
	_declare_patch_noop
	echo '##############################################################'
}

#
# @brief addTrustedFolderが.asarパスを受け付けないようにする
# @global main_js (参照のみ) メインプロセス用index.jsの起点
# @global project_root (参照のみ) 異常終了時に戻る先
# @stdout 適用またはスキップのメッセージ
# @note 処理本体はコード分割チャンクにあり、メインのチャンクには
#       IPCルーターの登録["addTrustedFolder",[["folder",P]]]しか
#       残らない場合があるため、すべてのindex.chunk-*.jsを対象にする
# @note アンカーが無い場合や候補が複数ある場合は何も変更せず、
#       1で終了する
#
patch_asar_trusted_folder_guard() {
	echo 'Patching addTrustedFolder to reject .asar paths...'

	if ! INDEX_JS="$main_js" node << 'ASAR_TRUSTED_PATCH'
const fs = require('fs');
const path = require('path');
const buildDir = path.dirname(process.env.INDEX_JS);
const chunks = fs.readdirSync(buildDir)
    .filter((name) => /^index\.chunk-[A-Za-z0-9_-]+\.js$/.test(name))
    .sort()
    .map((name) => path.join(buildDir, name))
    .map((file) => ({ file, code: fs.readFileSync(file, 'utf8') }));
// The method name is not minified, only the parameter is. The raw and
// patched forms are matched separately so a rerun recognises its own
// output; the raw negative lookahead keeps a patched site from matching
// as raw (the method head is a prefix of its own patched form). The
// trailing ";" in the patched `return;` is load-bearing: the async stat
// helper patched by patch_asar_path_filter injects
// `if(PARAM.endsWith(".asar"))return null;`, which must not register
// as this guard.
const guardTail =
    '\\(\\s*"\\.asar"\\s*\\)\\s*\\)\\s*return\\s*;';
const head = 'async\\s+addTrustedFolder\\(\\s*([\\w$]+)\\s*\\)\\s*\\{';
const guard = '\\s*if\\(\\s*\\1\\.endsWith' + guardTail;
const raw = new RegExp(head + '(?!' + guard + ')', 'g');
const patched = new RegExp(head + guard, 'g');

const findAll = (re) => chunks.flatMap((chunk) =>
    [...chunk.code.matchAll(re)].map((match) => ({ chunk, match })));

const rawHits = findAll(raw);
const patchedHits = findAll(patched);
if (rawHits.length + patchedHits.length !== 1) {
    console.error('FATAL: expected exactly 1 addTrustedFolder (raw: ' +
        rawHits.length + ', patched: ' + patchedHits.length +
        '); the .asar trusted-folder guard was NOT applied');
    process.exit(1);
}
if (patchedHits.length === 1) {
    console.log('  .asar guard already present (idempotent)');
    process.exit(0);
}

const { chunk, match } = rawHits[0];
chunk.code = chunk.code.slice(0, match.index) +
    'async addTrustedFolder(' + match[1] + '){if(' + match[1] +
    '.endsWith(".asar"))return;' +
    chunk.code.slice(match.index + match[0].length);
fs.writeFileSync(chunk.file, chunk.code);
console.log('  [OK] .asar guard injected in addTrustedFolder in ' +
    path.basename(chunk.file));
ASAR_TRUSTED_PATCH
	then
		echo 'Failed to inject .asar trusted folder guard' >&2
		cd "$project_root" || exit 1
		exit 1
	fi

	echo '##############################################################'
}

#
# @brief --add-dirのCLI引き渡しとセッション復元から.asarパスを取り除く
# @global main_js (参照のみ) メインプロセス用index.jsの起点
# @stdout 適用またはスキップの結果
# @note PR #640はディレクトリ判定の補助関数とaddTrustedFolderのIPC
#       ハンドラーを守るが、#640より前の壊れたセッションに残る
#       .asarパスは復元され (ElectronのASAR仮想ファイルシステムにより
#       existsSyncが通る)、additionalDirectoriesから--add-dirへ渡り
#       Claude Codeの致命的なエラーになる
# @note 2つの副パッチで直す
#       1. --add-dirのCLI引き渡しループで取り除く
#          additionalDirectoriesを渡すすべての経路がここに集まるため
#       2. セッション復元時にも取り除き、壊れた保存状態を自力で直す
# @note 対象を決められない場合や形が見つからない場合は、
#       誤った箇所を書き換えないよう1で終了する (#649)
#
patch_asar_additional_dirs_guard() {
	echo 'Patching --add-dir dispatch to reject .asar paths (#649)...'
	local index_js="$main_js"

	if ! INDEX_JS="$index_js" node << 'ASAR_ADDDIR_PATCH'
const fs = require('fs');
const path = require('path');
const indexJs = process.env.INDEX_JS;
const buildDir = path.dirname(indexJs);
const chunkNameRe = /^index\.chunk-[A-Za-z0-9_-]+\.js$/;
const chunkPaths = fs.readdirSync(buildDir)
    .filter((name) => chunkNameRe.test(name))
    .sort()
    .map((name) => path.join(buildDir, name));
if (chunkPaths.length === 0) {
    console.error('FATAL: no safe main-process chunks found.');
    process.exit(1);
}

const chunks = chunkPaths.map((file) => ({
    file,
    code: fs.readFileSync(file, 'utf8'),
}));
// The raw upstream form and the form this patch writes are matched
// separately, so a rerun recognises its own output. The flag is wrapped
// in a joiner (`w.push(Y7("--add-dir",t))` -> "--add-dir=<dir>"), and
// session restore reads `d=u?[]:l.userSelectedFolders??[]`; the restore
// shape is tied to its log message so the other userSelectedFolders
// reads in the same chunk never match.
const asarFilter = '.filter(_d=>!_d.endsWith(".asar"))';
const restoreTail =
    '(?=\\s*;[\\s\\S]{0,600}?Filtering out deleted folder from session)';

const findAll = (re) => chunks.flatMap((chunk) =>
    [...chunk.code.matchAll(re)].map((match) => ({ chunk, match })));
const writes = [];
const applyRewrite = ({ chunk, match }, text) => {
    chunk.code = chunk.code.slice(0, match.index) + text +
        chunk.code.slice(match.index + match[0].length);
    if (!writes.includes(chunk)) {
        writes.push(chunk);
    }
};

const dispatchRaw = findAll(/for\s*\(\s*let\s+([\w$]+)\s+of\s+([\w$]+)\s*\)\s*([\w$]+)\.push\(\s*([\w$]+)\(\s*"--add-dir"\s*,\s*\1\s*\)\s*\)/g);
const dispatchPatched = findAll(/for\s*\(\s*let\s+([\w$]+)\s+of\s+([\w$]+)\.filter\(\s*([\w$]+)\s*=>\s*!\s*\3\.endsWith\(\s*"\.asar"\s*\)\s*\)\s*\)\s*([\w$]+)\.push\(\s*([\w$]+)\(\s*"--add-dir"\s*,\s*\1\s*\)\s*\)/g);
if (dispatchRaw.length + dispatchPatched.length > 1) {
    console.error('FATAL: --add-dir dispatch has ambiguous candidates.');
    process.exit(1);
}
if (dispatchRaw.length === 0 && dispatchPatched.length === 0) {
    console.error('FATAL: --add-dir dispatch loop not found.');
    console.error('  No unique raw or patched dispatch exists in safe chunks.');
    process.exit(1);
}

if (dispatchRaw.length === 1) {
    applyRewrite(dispatchRaw[0], dispatchRaw[0].match[0]
        .replace(/(\bof\s+[\w$]+)(\s*\))/, '$1' + asarFilter + '$2'));
    console.log('  Filtered --add-dir dispatch in ' +
        path.basename(dispatchRaw[0].chunk.file));
} else {
    console.log('  .asar --add-dir filter already present (idempotent)');
}

// Searched after the dispatch rewrite so the offsets stay valid when both
// live in one chunk.
const sessionRaw = findAll(new RegExp(
    '(?<![\\w$.(])([\\w$]+\\.userSelectedFolders\\s*\\?\\?\\s*\\[\\s*\\])' +
    restoreTail, 'g'));
const sessionPatched = findAll(new RegExp(
    '\\(\\s*[\\w$]+\\.userSelectedFolders\\s*\\?\\?\\s*\\[\\s*\\]\\s*\\)' +
    '\\s*\\.filter\\(\\s*([\\w$]+)\\s*=>\\s*!\\s*\\1\\.endsWith\\(\\s*"\\.asar"\\s*\\)\\s*\\)' +
    restoreTail, 'g'));
if (sessionRaw.length + sessionPatched.length > 1) {
    console.error('FATAL: session restore filter has ambiguous candidates.');
    process.exit(1);
}
if (sessionRaw.length === 1) {
    applyRewrite(sessionRaw[0], '(' + sessionRaw[0].match[1] + ')' + asarFilter);
    console.log('  Injected .asar filter in session restore in ' +
        path.basename(sessionRaw[0].chunk.file));
} else if (sessionPatched.length === 1) {
    console.log('  Session restore filter already present (idempotent)');
} else {
    console.error('FATAL: userSelectedFolders shape is unsupported.');
    process.exit(1);
}

for (const chunk of writes) {
    fs.writeFileSync(chunk.file, chunk.code);
}
console.log('  Applied ' + writes.length +
    ' .asar additionalDirectories patch(es)');
ASAR_ADDDIR_PATCH
	then
		echo 'FATAL: .asar --add-dir filter patch failed' >&2
		echo 'Local agent mode will crash without this patch (#649).' >&2
		exit 1
	fi

	echo '##############################################################'
}
