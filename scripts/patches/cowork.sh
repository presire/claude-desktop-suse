#
# @file cowork.sh
# @brief CoworkモードをLinuxで動作させるためのパッチ群と、端末機能に使用する
#        node-ptyの導入・配置をまとめる
#
# CoworkモードはTypeScript製のVMクライアント、Unixソケット、
# デーモンの自動起動、smol-binのコピー等で構成される
# 実行用ではなく、build.shからsourceして使用する
#
# 読み込み元: build.sh
# 参照するグローバル変数: main_js、project_root、architecture、
#                         work_dir、app_staging_dir
# 変更するグローバル変数: node_pty_build_dir、node_pty_native_rel
#

#
# @brief ディレクトリ判定の補助関数に.asarパスを拒否させる
# @global main_js (参照のみ) パッチ対象のメインプロセス用index.js
# @note Linuxではapp.asarがElectronの引数として渡される
#       起動引数、second-instance、open-fileで共有する非同期stat補助関数は
#       ElectronのASAR仮想ファイルシステムのシムにより
#       app.asarをディレクトリと判定するため、
#       app.asarがフォルダのドロップとしてCoworkへ渡ってしまう
# @note その結果として次の問題が起きる
#       - 起動のたびに許可ダイアログが出る (#383)
#       - Coworkモードが強制される (#622)
#       - Claude Code 2.1.111以降で--add-dirが致命的なエラーになる (#632)
# @note 対処はstatの前に.asarパスならnullを返すこと
# @note このパッチはCoworkモードの有無を判定する処理とは独立して動作する
#       Coworkのコードがないバンドルでも関数自体は存在するため
#
patch_asar_path_filter() {
	echo 'Patching directory check to reject .asar paths...'
	local index_js="$main_js"

	if ! INDEX_JS="$index_js" node << 'ASAR_FILTER_PATCH'
const fs = require('fs');
const indexJs = process.env.INDEX_JS;
let code = fs.readFileSync(indexJs, 'utf8');

// Claude 1.44121.4以降は、初回起動のargv、second-instanceのargv、
// open-fileイベントで、共通の非同期stat補助関数を1つ使用する
//   async function r8(e){try{return await(0,y.stat)(e)}catch{return null}}
// この関数でnullを返すと、.asarパスはフォルダとファイルの
// どちらの振り分け処理にも渡らない
// 関数名、引数名、fsの変数名はいずれもminifyされている
const statRe =
    /async function\s+([\w$]+)\s*\(\s*([\w$]+)\s*\)\s*\{\s*try\s*\{\s*return\s+await\s*\(\s*0\s*,\s*([\w$]+)\.stat\s*\)\s*\(\s*\2\s*\)\s*\}\s*catch\s*\{\s*return\s+null\s*\}\s*\}/;
const patchedStatRe =
    /async function\s+([\w$]+)\s*\(\s*([\w$]+)\s*\)\s*\{\s*if\s*\(\s*\2\.endsWith\s*\(\s*"\.asar"\s*\)\s*\)\s*return\s+null\s*;\s*try\s*\{\s*return\s+await\s*\(\s*0\s*,\s*([\w$]+)\.stat\s*\)\s*\(\s*\2\s*\)\s*\}\s*catch\s*\{\s*return\s+null\s*\}\s*\}/;

const patchedMatch = code.match(patchedStatRe);
if (patchedMatch) {
    console.log('  .asar path filter already applied to ' +
        patchedMatch[1] + '()');
    process.exit(0);
}

const match = code.match(statRe);
if (!match) {
    console.error('FATAL: Could not find the async stat helper.');
    console.error('This patch prevents .asar paths from triggering' +
        ' false Cowork dispatch (#383, #622, #632).');
    process.exit(1);
}
const [, funcName, paramName] = match;
console.log('  Found directory-check function: ' + funcName +
    '(' + paramName + ')');

// 関数本体の先頭にif(PARAM.endsWith(".asar"))return null;のガードを挿入する
code = code.replace(statRe, (whole, fn, param) => {
    const bodyStart = whole.indexOf('{') + 1;
    return whole.slice(0, bodyStart) + 'if(' + param +
        '.endsWith(".asar"))return null;' + whole.slice(bodyStart);
});

// パッチが適用されたことを確認する
if (!patchedStatRe.test(code)) {
    console.error('FATAL: .asar path filter replacement failed.');
    process.exit(1);
}

fs.writeFileSync(indexJs, code);
console.log('  Added .asar path rejection to ' + funcName + '()');
ASAR_FILTER_PATCH
	then
		echo 'FATAL: .asar path filter patch failed' >&2
		echo 'The app will show permission dialogs and may crash' \
			'without this patch (#383, #622, #632).' >&2
		exit 1
	fi

	echo '##############################################################'
}

#
# @brief 引数のファイルドロップ収集処理に.asarパスを拒否させる
# @global main_js (参照のみ) パッチ対象のメインプロセス用index.js
# @note ディレクトリ判定の補助関数のガードのみでは足りない
#       引数を集める関数はPARAM.startsWith("-")?null:await STAT(PARAM)の
#       分岐を持ち、ElectronのASAR仮想ファイルシステムのシムにより
#       app.asarがファイルのドロップ処理へ渡り、
#       ウィンドウを閉じて開き直すたびに許可ダイアログが出る
#       (#383、v2.0.16以降での#622の再発)
# @note 対処はPARAM.endsWith(".asar")が真ならstatの結果をnullにすること
# @note この引数の経路はアプリ自身の再起動のみでなく
#       利用者が起動した場合にも通る
#       二重起動のハンドラーから呼ばれ、
#       デスクトップエントリはExec=... %uを持つため
#       攻撃面としても考える必要がある
#       ただし.asarという大文字小文字を区別する接尾辞の一致で足りる
#       この先の行き先は下書きへの添付 (dispatchOnCoworkFromMainから
#       selectedFiles) のみで、手動のドラッグと同じ扱いになり
#       内容の読み取り、権限の境界、パスのたどり直しのいずれにも
#       つながらないため
#       toLowerCase()で厳しくするのは避ける
#
patch_asar_argv_file_drop_guard() {
	echo 'Patching argv file-drop collector to reject .asar paths...'
	local index_js="$main_js"

	if ! INDEX_JS="$index_js" node << 'ASAR_FILE_DROP_PATCH'
const fs = require('fs');
const indexJs = process.env.INDEX_JS;
let code = fs.readFileSync(indexJs, 'utf8');

// 上流の1.21459.0は、従来のexistsSyncによる収集処理を
// Kxn内の非同期statの分岐に置き換えた
// 安定したアンカーは"-"のリテラルとnull/awaitの制御構造であり、
// minifyされた識別子は動的に取り出す
const re =
    /([\w$]+)\.startsWith\s*\(\s*"-"\s*\)\s*\?\s*null\s*:\s*await\s+([\w$]+)\s*\(\s*\1\s*\)/g;
const patchedRe =
    /([\w$]+)\.startsWith\s*\(\s*"-"\s*\)\s*\|\|\s*\1\.endsWith\s*\(\s*"\.asar"\s*\)\s*\?\s*null\s*:\s*await\s+([\w$]+)\s*\(\s*\1\s*\)/g;
const patchedMatches = [...code.matchAll(patchedRe)];
const candidates = [...code.matchAll(re)];

if (patchedMatches.length > 1 || candidates.length > 1 ||
    (patchedMatches.length === 1 && candidates.length !== 0)) {
    const count = patchedMatches.length + candidates.length;
    console.error('FATAL: file-drop pattern matched ' +
        count + ' times (expected 1).');
    process.exit(1);
}

if (patchedMatches.length === 1) {
    console.log('  .asar file-drop guard already present (idempotent)');
    process.exit(0);
}

if (candidates.length === 0) {
    console.error('FATAL: argv file-drop collector branch not found.');
    console.error(
        '  Expected: PARAM.startsWith("-")?null:await STATFUNC(PARAM)');
    console.error(
        '  This patch prevents app.asar file-drop prompts (#383, #622).');
    process.exit(1);
}

const match = candidates[0];
const [, param, statFunc] = match;
console.log('  Found collector: param=' + param + ', statFunc=' + statFunc);

// .asarパスの場合はstatの結果をnullにする
// これによりフォルダの振り分けと、後段のファイルドロップ収集の分岐の
// 両方がスキップされる
const patched = param + '.startsWith("-")||' + param +
    '.endsWith(".asar")?null:await ' + statFunc + '(' + param + ')';
code = code.replace(match[0], patched);

const verified = [...code.matchAll(patchedRe)];
if (verified.length !== 1) {
    console.error('FATAL: .asar file-drop guard replacement failed.');
    process.exit(1);
}

fs.writeFileSync(indexJs, code);
console.log('  Added .asar guard to argv file-drop collector');
ASAR_FILE_DROP_PATCH
	then
		echo 'FATAL: .asar argv file-drop guard patch failed' >&2
		echo 'The app will show file-drop prompts on window reopen' \
			'without this patch (#383, #622).' >&2
		exit 1
	fi

	echo '##############################################################'
}

#
# @brief CoworkモードをLinuxで動作させるためのパッチ群を適用する
# @global main_js (参照のみ) パッチ対象のメインプロセス用index.js
# @stdout 適用したパッチ数と警告
# @stderr 適用できなかった必須のサブパッチ
# @return 0: すべて適用できた、1: 必須のサブパッチが欠けた (何も書き込まない)
# @note 複雑な書き換えはnodeへ処理を渡して行う
#       minify済みのJavaScriptをshellの引用符で扱うと
#       エスケープが破綻しやすいため
#       一意な文字列をアンカーにし、変数名は動的に取り出すことで
#       バージョンに依存しない形にする (CLAUDE.mdの方針)
#
patch_cowork_linux() {
	echo 'Patching Cowork mode for Linux...'

	if ! INDEX_JS="$main_js" node << 'COWORK_PATCH'
const fs = require('fs');
const indexJs = process.env.INDEX_JS;
let code = fs.readFileSync(indexJs, 'utf8');
let patchCount = 0;
let alreadyCount = 0;

/**
 * @brief 区切り文字から始まる、対応の取れたブロックを取り出す
 * @param str 検索対象の文字列
 * @param startIdx 開き文字の検索を開始する位置
 * @param open 開き文字 ({、[、(のいずれか)
 * @returns 開き文字から閉じ文字まで (両端を含む) の部分文字列、なければnull
 */
function extractBlock(str, startIdx, open = '{') {
    const close = { '{': '}', '[': ']', '(': ')' }[open];
    const blockStart = str.indexOf(open, startIdx);
    if (blockStart === -1) return null;
    let depth = 1;
    let pos = blockStart + 1;
    while (depth > 0 && pos < str.length) {
        if (str[pos] === open) depth++;
        else if (str[pos] === close) depth--;
        pos++;
    }
    return depth === 0 ? str.substring(blockStart, pos) : null;
}

// ============================================================
// Patch 1: VM対応判定のゲート (startVMでLinuxを通過させる)
// 上流の1.13576以降は、従来のdarwin/win32のプラットフォーム判定を
// startVM (VF) 内の機能フラグ判定 ("yukonSilver") に置き換えた
//   const{yukonSilver:r}=D_();
//   if((r==null?void 0:r.status)!=="supported"){...return}
// Linuxではこのフラグが"supported"にならないため、startVMは
// 本プロジェクトのデーモンと通信する前に中断する
// 一意なログ文字列"[startVM] VM not supported"をアンカーにしてガードを
// 特定し、Linuxでは対応判定を迂回する
// (従来の「Linuxを通過させる」意図を引き継ぐ)
// このパッチは不可欠であり、一致しない場合はFATALで終了する
// ============================================================
{
    const gateAnchor = '[startVM] VM not supported';
    const gateIdx = code.indexOf(gateAnchor);
    if (/process\.platform!=="linux"&&[\w$]+\.status!=="supported"/.test(code)) {
        console.log('  VM-supported Linux gate already applied (Patch 1)');
        alreadyCount++;
    } else if (gateIdx === -1) {
        console.error('FATAL: Could not find startVM support-gate anchor.');
        console.error('The app will crash at startup without this patch.');
        console.error('The "[startVM] VM not supported" anchor may have changed.');
        process.exit(1);
    } else {
        // アンカーより前で、最も近いyukonSilverの対応判定を探す
        const winStart = Math.max(0, gateIdx - 200);
        const region = code.substring(winStart, gateIdx);
        const supRe = /if\(([\w$]+)\.status!=="supported"\)/g;
        let m, last = null;
        while ((m = supRe.exec(region)) !== null) last = m;
        if (!last) {
            console.error('FATAL: Could not find yukonSilver support check.');
            console.error('The app will crash at startup without this patch.');
            console.error('The platform gate structure may have changed.');
            process.exit(1);
        }
        const patched = 'if(process.platform!=="linux"&&' + last[1] +
            '.status!=="supported")';
        const absStart = winStart + last.index;
        code = code.substring(0, absStart) + patched +
            code.substring(absStart + last[0].length);
        console.log('  Patched VM-supported gate to allow Linux');
        patchCount++;
    }
}

// ============================================================
// Patch 1b: VM対応の「評価関数」 (Linuxで対応済みと報告する)
// Patch 1はstartVMの「実行」のゲートを開くが、再構成されたレンダラー
// (claude.aiのWeb) は、Coworkタブの「表示」をyukonSilverの対応
// 「評価関数」 ($oeからq4r) で判定する (別の利用箇所)
// q4r()はWindowsの機能検査である
// (win32のVMバンドル、インストール種別の判定によるMSIX、
// Win10のビルド番号、Hyper-V HCS)
// LinuxではunsupportedCode:"msix_required"
// ("...installed with our modern installer") を返し、Webアプリは
// グレーアウトした"Cowork requires a newer installation / Reinstall"の
// タブを表示する (デーモンは正常に起動しているが、UIから到達できない)
//
// q4r()の先頭にLinux向けの{status:"supported"}の早期returnを注入し、
// 評価関数に対応済みと報告させる
// 後段の$oe()内にある企業向け/利用者向けのゲート
// (secureVmEnabled、coworkSurface.enabled、secureVmFeaturesEnabled、
// 既定は許可) は引き続き適用される
// q4r特有のプラットフォーム検査をアンカーにする
// インストール種別の判定には触れない (Patch 2の警告を参照)
// ============================================================
{
    // const|let e=process.platform;
    //   if(e!=="darwin"&&e!=="win32")return{status:"unsupported",
    //     reason:...("Cowork is not currently supported on {platform}"...
    // Cowork固有のメッセージをアンカーにするため、冒頭が同じ他の機能の
    // ゲート (computer use、watch-record) には触れない
    const evalRe =
        /((?:const|let) ([\w$]+)=process\.platform;if\(\2!=="darwin"&&\2!=="win32"\)return\{status:"unsupported",reason:[\w$]+\(\)\.formatMessage\(\{defaultMessage:"Cowork is not currently supported)/;
    if (/if\(process\.platform==="linux"\)return\{status:"supported"\};(?:const|let) [\w$]+=process\.platform/.test(code)) {
        console.log('  VM-supported evaluator Linux gate already' +
            ' applied (Patch 1b)');
        alreadyCount++;
    } else if (evalRe.test(code)) {
        code = code.replace(evalRe,
            'if(process.platform==="linux")return{status:"supported"};$1');
        console.log('  Patched VM-supported evaluator (platform probe)' +
            ' to report supported on Linux');
        patchCount++;
    } else {
        console.log('  WARNING: could not find support-evaluator anchor' +
            ' (platform probe) — Cowork tab may stay grayed out on Linux' +
            ' (renderer reads the support evaluator)');
    }
}

// ============================================================
// Patch 1c: LinuxではVMイメージのダウンロードを無効のままにする
// Patch 1bはyukonSilverの評価関数を"supported"に変え、
// レンダラーのCoworkタブのグレーアウトを解除する
// しかし評価関数はVMイメージのダウンロード処理からも参照され、
// その処理はyukonSilver.status==="supported"で判定する
// 1bのみでは処理が再び有効になり、#337/a3190c3で意図的に無効化した
// 数GBのrootfs.vhdx/vmlinuz/initrdのVMバンドルを取得してしまう
// LinuxのCoworkは、ダウンロードしたVMではなくbwrapデーモンで動作する
// Linuxではダウンロードの2つの起点を再び遮断し、1b適用前と同じ
// 挙動 (従来のstatus="unsupported"の経路) にする
//   - ダウンロード処理 (startVMのdownload_and_sdk_prepare): !1を返す
//   - 事前取得 (autoDownloadInBackground): 早期returnする
// startVM自体は開いたまま (Patch 1) なので、bwrapのセッションには
// 影響しない
// 2箇所はそれぞれ成否を記録し、どちらかが一致しない場合は、
// 末尾の必須サブパッチ確認でビルドが失敗する
// ============================================================
// VMイメージのダウンロード処理にガードがあるか (Patch 1c-A) を判定する
// 適用済みの確認と厳格な確認の両方で使用する
// ダウンロード処理自身のログの直前にあるガードのみを数える
// (他の関数が同じガードを持つ場合があるため)
const downloadDriverDone = (src) => {
    const idx = src.indexOf('[downloadVM] The download');
    if (idx === -1) return false;
    const before = src.substring(Math.max(0, idx - 600), idx);
    return /if\(await [\w$]+\(\),process\.platform==="linux"\|\|[\w$]+\(\)\.status!=="supported"\)return!1;[^{}]{0,240}$/.test(before);
};
{
    let dlDriverDone = false, warmDone = false;

    // 箇所A: ダウンロード処理のif(await X(),Y().status!=="supported")return!1;
    // ダウンロードのログが同じ関数内にあるため、VMイメージの
    // ダウンロード処理のゲートであると確認できる
    const earlyRe =
        /if\s*\(\s*await\s+([\w$]+)\(\)\s*,\s*([\w$]+)\(\)\.status\s*!==\s*"supported"\s*\)\s*return\s*!1\s*;(?=[^{}]{0,240}?\[downloadVM\] The download)/;
    if (downloadDriverDone(code)) {
        console.log('  VM-download Linux block already applied (Patch 1c-A)');
        alreadyCount++;
        dlDriverDone = true;
    } else if (earlyRe.test(code)) {
        code = code.replace(earlyRe,
            'if(await $1(),process.platform==="linux"||$2().status!=="supported")return!1;');
        console.log('  Patched early-return VM-download driver to skip on Linux');
        dlDriverDone = true;
        patchCount++;
    }

    // 箇所B: 事前取得のログより前にあるif(X.status!=="supported"){
    // そのログの周辺に範囲を限定するため、他の機能の対応判定を
    // 誤って広げることはない
    if (/if\(process\.platform==="linux"\|\|[\w$]+\.status!=="supported"\)\{/.test(code)) {
        console.log('  Warm-download Linux block already applied (Patch 1c-B)');
        alreadyCount++;
        warmDone = true;
    } else {
        const warmIdx = code.indexOf('[warm] Skipping VM warm download');
        const start = Math.max(0, warmIdx - 250);
        const region = code.substring(start, warmIdx);
        const directWarmRe = /if\(([\w$]+)\.status!=="supported"\)\{/g;
        let m, last = null;
        while ((m = directWarmRe.exec(region)) !== null) last = m;
        if (warmIdx !== -1 && last) {
            const absStart = start + last.index;
            const patched = 'if(process.platform==="linux"||' +
                last[1] + '.status!=="supported"){';
            code = code.substring(0, absStart) + patched +
                code.substring(absStart + last[0].length);
            console.log('  Patched warm prefetch status check to' +
                ' skip on Linux');
            warmDone = true;
            patchCount++;
        }
    }

    if (!dlDriverDone || !warmDone) {
        console.log('  WARNING: VM-download block partial — driver=' +
            dlDriverDone + ' warm=' + warmDone + '; Linux may re-arm the' +
            ' rootfs.vhdx download (#337) now that the evaluator reports' +
            ' supported (Patch 1b)');
    }
}

// ============================================================
// Patch 2: モジュール読み込み (LinuxではTypeScript製のVMクライアントを使用する)
// アンカー: 一意な文字列"vmClient (TypeScript)"
// 上流の1.13576以降は、YBt()内でvmClientモジュールの読み込みを
// Rl() (MSIX/インストール種別の判定) の条件下に置いている
//   async function YBt(){return Rl()?QL||QrA||(...,"vmClient
//     (TypeScript)"...QL={vm:hji}...):null}
// ログ行と{vm:...}の代入はどちらも1つのRl()?...:null式の中にあるため、
// ゲートを広げると両方に効く
// ゲートの関数自体はパッチしない
// isMsixのインストール種別判定にも使用されており、LinuxをMSIXの
// インストールと誤判定させるため
// ============================================================
{
    const vmAnchor = '"vmClient (TypeScript)"';
    const vmIdx = code.indexOf(vmAnchor);
    const winStart = Math.max(0, vmIdx - 400);
    if (vmIdx === -1) {
        console.log('  WARNING: vmClient (TypeScript) anchor not found' +
            ' — Cowork module load gate not patched');
    } else if (/\([\w$]+\(\)\|\|process\.platform==="linux"\)\?/.test(
        code.substring(winStart, vmIdx))) {
        console.log('  vmClient Linux load gate already applied (Patch 2)');
        alreadyCount++;
    } else {
        // ログ文字列の直前にあるreturn FN()?のゲートを探す
        // (インストール種別のRl()?"msix":...の三項演算子に触れないよう
        // 範囲を限定する)
        // FNはminifyされたisMsix判定関数であり、リリースごとに
        // 変わるため動的に取り出す
        const region = code.substring(winStart, vmIdx);
        const gateRe = /return ([\w$]+)\(\)\?/g;
        let m, last = null;
        while ((m = gateRe.exec(region)) !== null) last = m;
        if (!last) {
            console.log('  WARNING: could not find `return FN()?` gate' +
                ' before vmClient log — module load not patched');
        } else {
            const fnName = last[1];
            const absStart = winStart + last.index;
            const orig = 'return ' + fnName + '()?';
            const patched =
                'return (' + fnName + '()||process.platform==="linux")?';
            code = code.substring(0, absStart) + patched +
                code.substring(absStart + orig.length);
            console.log('  Patched vmClient module load gate for Linux' +
                ' (gate fn: ' + fnName + ')');
            patchCount++;
        }
    }
}

// ============================================================
// Patch 3: ソケットのパス (LinuxではUnixドメインソケットを使用する)
// アンカー: パイプのパス内の一意な文字列"cowork-vm-service"
// ============================================================
const pipeMatch = code.match(/([\w$]+)(\s*=\s*)"([^"]*\\\\[^"]*cowork-vm-service[^"]*)"/);
if (code.includes('process.platform==="linux"?' +
    '(process.env.XDG_RUNTIME_DIR||"/tmp")+"/cowork-vm-service.sock":"')) {
    console.log('  Socket path Linux patch already applied (Patch 3)');
    alreadyCount++;
} else if (pipeMatch) {
    const pipeVar = pipeMatch[1];
    const assign = pipeMatch[2];
    const pipeStr = pipeMatch[3];
    const oldExpr = pipeVar + assign + '"' + pipeStr + '"';
    const newExpr = pipeVar + assign +
        'process.platform==="linux"?' +
        '(process.env.XDG_RUNTIME_DIR||"/tmp")+"/cowork-vm-service.sock"' +
        ':"' + pipeStr + '"';
    code = code.replace(oldExpr, newExpr);
    console.log('  Patched socket path for Linux Unix domain socket');
    patchCount++;
} else {
    console.log('  WARNING: Could not find pipe path for socket patch');
}

// ============================================================
// Patch 3b: VMサービスへの接続 (LinuxではUnixソケットを検証する)
// 2.37337.1以降は、パッケージ化されたアプリでは、@ant/claude-nativeが
// connectNamedPipeSystemOwnedを提供しない限り、VMサービスへの接続を拒否する
// (接続前にパイプサーバーの身元を確認するWindows向けの呼び出し)
// Linuxのスタブにはこの呼び出しがないため、接続のたびに
// ERR_VM_NATIVE_VERIFY_UNAVAILABLEが送出され、
// デバイスシェルがオフラインのままになっていた
// Linuxで身元確認に相当する処理は次の通りである
// ソケットのディレクトリを正規化されたパスに解決し、ソケットが
// このuidの所有であることを要求する
// さらに、そこから/までの全ディレクトリが、このuidかrootの所有であり、
// stickyでない限り他者が書き込めないことを要求する
// これにより他の利用者は、そのパス上の何も改名や差し替えができない
// (XDG_RUNTIME_DIRは0700で自分の所有、代替の/tmpはrootの所有でsticky)
// そのためバンドル自身のnet.createConnectionの代替処理が正規化された
// パスへ接続しても、検証結果は有効なままになる
// ソケットがない場合は引き続きENOENTで拒否するため、Patch 6の
// デーモン自動起動が実行される
// それ以外の失敗 (検証の失敗、ENOTDIR、ELOOP等) はバンドルの
// 検証エラーコードで拒否し、ワークスペースの自動再インストールは
// スキップされる
// アンカー: ネイティブのconnectNamedPipeSystemOwnedによる身元確認と、
// 通常の接続への代替処理
// (拒否メッセージは変わる可能性があるためアンカーにしない)
// ============================================================
{
    // Windows専用のパイプ身元確認を構造で検出する
    // 拒否メッセージは形状の判定に含めない
    // メッセージが変わってもネイティブのconnectNamedPipeSystemOwnedの
    // 呼び出しが未パッチで残る可能性があり、厳格なビルドは
    // その呼び出しをパッチするか失敗するかのどちらかでなければならないため
    // 対象は、本体でこのAPIをローカル変数に代入してawaitし、
    // 2つの引数を受け取る通常の接続用補助関数へ代替する名前付き関数である
    // 波括弧の対応で範囲を限定することで、対応評価関数
    // (typeof X.connectNamedPipeSystemOwnedを読むのみ) と、
    // すでに閉じた他の関数は候補から除外される
    const escapeRe = (s) => s.replace(/[$]/g, '\\$');
    const apiRe = /(?:let\s+|var\s+|const\s+)?([\w$]+)\s*=\s*[^;=]{0,120}\.\s*connectNamedPipeSystemOwned\s*;/;
    const heads = [...code.matchAll(
        /(?:async\s+)?function\s+([\w$]+)\s*\(([^()]*)\)\s*\{/g)];
    const targets = [];
    for (const head of heads) {
        const params = head[2].split(',').map((s) => s.trim())
            .filter((s) => s !== '');
        if (params.length < 2) continue;
        if (!params.every((s) => /^[\w$]+$/.test(s))) continue;
        const pathVar = params[0];
        const optsVar = params[1];
        const bodyOpen = head.index + head[0].length - 1;
        const body = extractBlock(code, bodyOpen, '{');
        if (!body) continue;
        const api = apiRe.exec(body);
        if (!api) continue;
        const apiVar = api[1];
        if (!new RegExp('await\\s+' + escapeRe(apiVar) +
            '\\s*\\(').test(body)) continue;
        const fallbackMatch = body.match(new RegExp(
            '(?<![\\w$.])([\\w$]+)\\s*\\(\\s*' + escapeRe(pathVar) +
            '\\s*,\\s*' + escapeRe(optsVar) + '\\s*\\)'));
        if (!fallbackMatch || fallbackMatch[1] === apiVar) continue;
        const fallback = fallbackMatch[1];
        const fbDef = code.search(new RegExp(
            'function\\s+' + escapeRe(fallback) + '\\s*\\('));
        if (fbDef === -1 || !/\bcreateConnection\s*\(/.test(
            code.substring(fbDef, fbDef + 600))) continue;
        // Patch 3bの対象はパイプ身元確認の拒否分岐であり、
        // typeof <apiVar>の確認より後のthrowが検証エラーコードを持つ
        // 本体の前方にある無関係な診断用オブジェクトリテラル
        // (例: {code: ...}を含むデバッグログ) は拒否処理ではないため、
        // ワークスペースの自動再インストールを抑止するコードの
        // 取得元にしてはならない
        const typeofAt = body.search(new RegExp(
            'typeof\\s+' + escapeRe(apiVar) + '\\b'));
        let errCode = null;
        if (typeofAt !== -1) {
            const refusal = body.slice(typeofAt);
            let throwAt = refusal.search(
                /\bthrow\s+Object\s*\.\s*assign\s*\(/);
            if (throwAt === -1) throwAt = refusal.search(/\bthrow\b/);
            if (throwAt !== -1) {
                const codeMatch = /\{\s*code\s*:\s*([\w$]+)\s*\}/.exec(
                    refusal.slice(throwAt, throwAt + 2000));
                if (codeMatch) errCode = codeMatch[1];
            }
        }
        if (errCode === null) continue;
        targets.push({
            name: head[1],
            bodyStart: bodyOpen + 1,
            body,
            pathVar,
            optsVar,
            errCode,
            fallback,
        });
    }

    if (targets.length > 1) {
        console.log('  WARNING: VM service identity check is ambiguous (' +
            targets.length + ' candidates); Cowork device shell stays offline');
    } else if (targets.length === 0) {
        console.log('  WARNING: Could not find VM service connect' +
            ' shape (0 candidates); Cowork device shell stays offline');
    } else {
        const target = targets[0];
        if (target.body.includes('_cdd_vs_st')) {
            console.log('  VM service socket check already applied');
            alreadyCount++;
        } else {
            const fsName = '_cdd_vs_fs';
            const pathName = '_cdd_vs_path';
            const uid = '_cdd_vs_uid';
            const sock = '_cdd_vs_sock';
            const dir = '_cdd_vs_dir';
            const st = '_cdd_vs_st';
            const err = '_cdd_vs_e';
            const check =
                'if(process.platform==="linux"){' +
                'let ' + fsName + '=require("fs"),' + pathName + '=require("path"),' +
                uid + '=process.getuid(),' + sock + ';' +
                'try{' +
                'let ' + dir + '=' + fsName + '.realpathSync(' + pathName +
                '.dirname(' + target.pathVar + '));' +
                sock + '=' + pathName + '.join(' + dir + ',' + pathName +
                '.basename(' + target.pathVar + '));' +
                'let ' + st + '=' + fsName + '.lstatSync(' + sock + ');' +
                'if(!' + st + '.isSocket()||' + st + '.uid!==' + uid + ')' +
                'throw Error("it must be a socket owned by uid "+' + uid +
                ');' +
                'for(;;){' +
                st + '=' + fsName + '.lstatSync(' + dir + ');' +
                'if(!' + st + '.isDirectory()||' +
                st + '.uid!==' + uid + '&&' + st + '.uid!==0||' +
                '(' + st + '.mode&0o22)!==0&&(' + st +
                '.mode&0o1000)===0)' +
                'throw Error(' + dir + '+" can be modified by other users");' +
                'if(' + dir + '===' + pathName + '.dirname(' + dir + '))break;' +
                dir + '=' + pathName + '.dirname(' + dir + ')}' +
                '}catch(' + err + '){' +
                'if(' + err + '.code==="ENOENT")throw ' + err + ';' +
                'throw Object.assign(Error("refusing to connect to the' +
                ' cowork VM service socket "+' + target.pathVar + '+": "+' +
                err + '.message),{code:' + target.errCode + '})}' +
                'return ' + target.fallback + '(' + sock + ',' +
                target.optsVar + ')}';
            code = code.substring(0, target.bodyStart) + check +
                code.substring(target.bodyStart);
            console.log('  Patched VM service connect to verify the' +
                ' Unix socket on Linux (fn: ' + target.name + ')');
            patchCount++;
        }
    }
}

// ============================================================
// Patch 4b: 起動時のCoworkタブの自動選択を抑止する (#341)
// アンカー: 可読な列挙プロパティ名 (.NotDownloaded) を持つ
//           getDownloadStatus()メソッド (minifierのバージョンが変わっても安定)
//
// 起動時にReadyを検出すると、リモートのWebアプリはmacOS/Windowsと
// 同様に「ダウンロードが完了した」遷移と扱い、Coworkへ自動遷移する
// Linuxの利用者は起動のたびにこの遷移が起きる
//
// 対処: LinuxではgetDownloadStatus()がNotDownloadedを返す
// download()は変更しないため、Coworkタブのクリックは引き続き動作する
// ============================================================
{
    // async getDownloadStatus(){let e=await X();return
    // e!==E.NotDownloaded||...}の形であり、列挙型は本体から取り出す
    const asyncStatusRe = /async\s+getDownloadStatus\s*\(\s*\)\s*\{(?=[^{}]{0,200}?([\w$]+)\s*\.\s*NotDownloaded)/;
    if (code.includes(
        'getDownloadStatus(){if(process.platform==="linux")return ')) {
        console.log('  Cowork auto-nav suppression already applied');
        alreadyCount++;
    } else if (asyncStatusRe.test(code)) {
        code = code.replace(asyncStatusRe, (whole, enumVar) =>
            'async getDownloadStatus(){if(process.platform==="linux")return ' +
            enumVar + '.NotDownloaded;');
        console.log('  Patched async getDownloadStatus to return ' +
            'NotDownloaded on Linux (suppresses auto-nav, #341)');
        patchCount++;
    } else {
        console.log('  WARNING: Could not find getDownloadStatus' +
            ' pattern for auto-nav suppression (#341)');
    }
}

// ============================================================
// Patch 6: 初回の接続試行時にサービスデーモンを自動起動する
// アンカー: MSG="VM service not running"を持つサービスエラーの
// テンプレート${MSG}. The service failed to start.
// 再試行ループは、その後にあってテンプレート定数をthrowする非同期関数である
//
// 再試行ループはENOENT (ソケットがない) の場合のみ再試行する
// Linuxでは前回のセッションの古いソケットがECONNREFUSEDを返すため、
// 再試行も自動起動もせず即座にthrowする
//
// 対処: ENOENTの判定がLinuxではECONNREFUSEDにも一致するようパッチし、
// 再試行の待機の直前に自動起動を注入する
//
// 自動起動は一度きりの真偽値ではなく、タイムスタンプによるクールダウン
// (_lastSpawn) を使用するため、セッション中にデーモンが終了しても
// 再起動できる (issue #408)
// 10秒のクールダウンは、起動に失敗し続ける場合のforkの乱発を防ぎつつ、
// 次の再試行での復旧を可能にする
//
// forkしたデーモンのstdout/stderrは
// ~/.config/Claude/logs/cowork_vm_daemon.logへ出力するため、
// クラッシュが無言にならない
// ログのディレクトリを開けない場合は"ignore"を使用する
// ============================================================
/**
 * @brief 再試行の待機の直前にデーモン起動の式を挿入する
 * @param retryAbsIdx 再試行の待機 (await) の位置
 * @param loopFuncName 再起動のクールダウンを保持する再試行ループの関数名
 * @note サービスのスクリプトはapp.asar.unpacked/にある
 *       (child_processはasar内のスクリプトを実行できないため)
 * @note spawn()ではなくfork()を使用する
 *       Electronのprocess.execPathはElectronのバイナリであり、
 *       spawnするとスクリプトをNode.jsとして実行せず、
 *       「ファイルを開く」処理が起動するため
 */
function injectServiceAutolaunch(retryAbsIdx, loopFuncName) {
    const spawnGuard = loopFuncName + '._lastSpawn';
    // クールダウン (ミリ秒) はforkの乱発を防げる長さで、かつセッション中の
    // デーモン終了後に再試行ループが再起動できる短さにする
    const autoLaunch =
        'process.platform==="linux"&&' +
        '(!' + spawnGuard + '||Date.now()-' + spawnGuard + '>1e4)' +
        '&&(' + spawnGuard + '=Date.now(),' +
        '(()=>{try{' +
        'const _p=require("path"),_fs=require("fs");' +
        'const _d=_p.join(process.resourcesPath,' +
        '"app.asar.unpacked","cowork-vm-service.js");' +
        'if(_fs.existsSync(_d)){' +
        // デーモンのログを追記で開き、失敗した場合はstdioを無視する
        'let _stdio="ignore";' +
        'try{' +
        'const _ld=_p.join(process.env.HOME||"/tmp",' +
        '".config/Claude/logs");' +
        '_fs.mkdirSync(_ld,{recursive:true});' +
        'const _fd=_fs.openSync(' +
        '_p.join(_ld,"cowork_vm_daemon.log"),"a");' +
        '_stdio=["ignore",_fd,_fd,"ipc"]' +
        '}catch(_){}' +
        'const _c=require("child_process").fork(_d,[],' +
        '{detached:true,stdio:_stdio,env:{...process.env,' +
        'ELECTRON_RUN_AS_NODE:"1"}});' +
        'global.__coworkDaemon=_c;_c.unref()}' +
        '}catch(_e){console.error("[cowork-autolaunch]",_e)}})()),';
    code = code.substring(0, retryAbsIdx) +
        autoLaunch + code.substring(retryAbsIdx);
    console.log('  Added service daemon auto-launch on Linux');
    patchCount++;
}

/** @brief 実行時に取り出した識別子をnew RegExp()で使用できるようエスケープする */
function escapeRegExp(s) {
    return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/**
 * @brief サービスデーモンの自動起動に関するパッチを適用する
 * @returns テンプレートのアンカーが一致しない場合はfalse (呼び出し元が警告する)
 *          それ以外はtrue (個々の手順の不一致は関数内で警告する)
 */
function patchServiceAutolaunch() {
    const tmplRe = /`\$\{([\w$]+)\}\. The service failed to start\.`/;
    const tmplMatch = code.match(tmplRe);
    if (!tmplMatch) return false;
    const msgVar = tmplMatch[1];
    // 埋め込まれた変数がVMサービスのメッセージ定数であることを確認し、
    // 無関係な"...failed to start"のテンプレートとの一致を防ぐ
    const msgDefRe =
        new RegExp(escapeRegExp(msgVar) + '\\s*=\\s*"VM service not running"');
    if (!msgDefRe.test(code)) return false;
    const tmplIdx = tmplMatch.index;

    // 空白の揺れを許容する部分パターンで、パッチ前後の形の両方で使用する
    // (後のminifierがtwn = "..."、for(let a=0; a<=n;...)、
    // await Hm (yTn)のように出力する可能性がある)
    const wrappedPat = '\\(\\s*([\\w$]+)\\s+instanceof\\s+Error\\s*&&\\s*"code"\\s*in\\s+\\1\\s*\\?\\s*\\1\\s*\\.\\s*code\\s*:\\s*void\\s+0\\s*\\)\\s*===\\s*"ENOENT"';
    const delayPat = 'await\\s+([\\w$]+)\\s*\\(\\s*([\\w$]+)\\s*\\)';
    const wrappedProbe = new RegExp(wrappedPat);

    // 手順1の冪等性確認 (読み取りのみ、ファイル全体): 以前に自身が
    // 追加した拡張がすでに存在するか
    const expandedProbeRe = new RegExp(
        'process\\.platform\\s*===\\s*"linux"\\s*&&\\s*\\(\\s*[\\w$]+\\s+instanceof\\s+Error\\s*&&\\s*"code"\\s*in\\s+[\\w$]+\\s*\\?\\s*[\\w$]+\\s*\\.\\s*code\\s*:\\s*void\\s+0\\s*\\)\\s*===\\s*"ECONNREFUSED"');
    const step1Done = expandedProbeRe.test(code);
    const step2Done = code.includes('cowork-autolaunch');
    if (step1Done && step2Done) {
        console.log('  ENOENT/ECONNREFUSED expansion already applied');
        alreadyCount++;
        console.log('  Service daemon auto-launch already applied');
        alreadyCount++;
        return true;
    }

    // テンプレートは定数に代入されており
    // (Zk=`${twn}. The service failed to start.`)、
    // 再試行ループはその定数をthrowする関数なので、
    // 候補はその定数を参照していなければならない
    const tmplVarM = /([\w$]+)\s*=\s*$/.exec(
        code.substring(Math.max(0, tmplIdx - 200), tmplIdx));
    if (!tmplVarM) {
        console.log('  WARNING: service-error template is not bound to' +
            ' a const — refusing to patch');
        return true;
    }
    const tmplRefRe = new RegExp(
        '(?<![\\w$.])' + escapeRegExp(tmplVarM[1]) + '(?![\\w$])');

    // テンプレートより後のasync functionから再試行関数を特定する
    // (走査は8000文字以内の5候補まで)
    // 波括弧の対応で取り出した本体が、テンプレート定数の参照と
    // ENOENTの判定の両方を持ち、該当する候補が1つのみでなければならない
    // これにより、本物の再試行ループが変わった場合でも、独自の
    // ENOENT/for/待機/Errorの形を持つ後方の関数が選ばれることはない
    // extractBlock()で、以降の検索は全て選んだ本体内に限定される
    const fnRe =
        /async\s+function\s+([$\w]+)\s*\(\s*[$\w]+\s*,\s*[$\w]+\s*\)\s*\{/g;
    fnRe.lastIndex = tmplIdx;
    let loopFuncName = null, fnStart = -1, fnBody = null, fm, tried = 0;
    let qualified = 0;
    while ((fm = fnRe.exec(code)) !== null &&
        tried < 5 && fm.index < tmplIdx + 8000) {
        tried++;
        const body = extractBlock(code, fm.index, '{');
        if (!body || !tmplRefRe.test(body)) continue;
        if (wrappedProbe.test(body)) {
            qualified++;
            if (qualified === 1) {
                loopFuncName = fm[1];
                fnStart = fm.index;
                fnBody = body;
            }
        }
    }
    if (qualified > 1) {
        console.log('  WARNING: ' + qualified + ' functions throw the' +
            ' service-error template with an ENOENT check — refusing' +
            ' to patch');
        return true;
    }
    if (!fnBody) {
        console.log('  WARNING: Could not locate VM retry function' +
            ' after service-error template');
        return true;
    }
    // 関数の開始後の最初の{が本体の開きである
    // (minifyされた2引数のシグネチャは波括弧を含まない)
    // 以降の絶対位置は全てこの位置を基準にする
    const bodyStart = code.indexOf('{', fnStart);

    // 本体内の構造を検証する: ENOENTの判定が1つのみ、
    // その後ろに引数1つの待機が1つのみ、再試行のforループ、
    // throw..Error(..)
    // それ以外の形の場合は警告し、書き込まずにスキップする
    const enoentHits = fnBody.match(/"ENOENT"/g) || [];
    const delayHits = fnBody.match(new RegExp(delayPat, 'g')) || [];
    const delayRel = new RegExp(delayPat).exec(fnBody);
    const enoentRel = wrappedProbe.exec(fnBody);
    if (enoentHits.length !== 1 ||
        delayHits.length !== 1 || !delayRel || !enoentRel ||
        delayRel.index < enoentRel.index ||
        !/for\s*\(/.test(fnBody) ||
        !/throw\b[\s\S]{0,120}?\bError\s*\(/.test(fnBody)) {
        console.log('  WARNING: VM retry function shape not verified' +
            ' (unique trailing delay + ENOENT check + throw..Error' +
            ' required) — refusing to patch');
        return true;
    }

    // 手順1: ENOENTの判定を拡張する (検証済みの本体内に限定する)
    if (step1Done) {
        console.log('  ENOENT/ECONNREFUSED expansion already applied');
        alreadyCount++;
    } else {
        const enoentStr = enoentRel[0];
        const errVar = enoentRel[1];
        const enoentAbsIdx = bodyStart + enoentRel.index;
        const codeExpr = '(' + errVar +
            ' instanceof Error&&"code"in ' + errVar + '?' + errVar +
            '.code:void 0)';
        const expanded = '(' + enoentStr +
            '||process.platform==="linux"&&' + codeExpr +
            '==="ECONNREFUSED")';
        code = code.substring(0, enoentAbsIdx) + expanded +
            code.substring(enoentAbsIdx + enoentStr.length);
        console.log('  Expanded wrapped ENOENT check to include' +
            ' ECONNREFUSED on Linux');
        patchCount++;
    }

    // 手順2: 再試行の待機の直前に自動起動を注入する
    if (step2Done) {
        console.log('  Service daemon auto-launch already applied');
        alreadyCount++;
    } else {
        // 本体を取り出し直す
        // 手順1で位置がずれたが、関数の開始位置はどの編集よりも前にある
        const fnBody2 = extractBlock(code, fnStart, '{');
        if (!fnBody2) {
            console.log('  WARNING: Could not re-parse VM retry' +
                ' function for auto-launch patch');
        } else {
            const bodyStart2 = code.indexOf('{', fnStart);
            const delays2 =
                fnBody2.match(new RegExp(delayPat, 'g')) || [];
            const dm2 = new RegExp(delayPat).exec(fnBody2);
            if (delays2.length !== 1 || !dm2) {
                console.log('  WARNING: Could not find retry delay' +
                    ' for auto-launch patch');
            } else {
                injectServiceAutolaunch(bodyStart2 + dm2.index, loopFuncName);
            }
        }
    }
    return true;
}

if (!patchServiceAutolaunch()) {
    console.log('  WARNING: Could not find VM service error template for auto-launch');
}

// ============================================================
// Patch 6b: 自動再インストールの削除対象を追加する (issue #408)
// アンカー: バージョンのマニフェストから作成する{file,origin}の動的リスト
//   function dXr(){let e=aJ().map((e=>({file:e.name,
//     origin:`.${e.name}.origin`})));
//     return(process.platform==="darwin"||
//       process.platform==="linux")&&e.push({file:CYr}),e}
// 18.35363.2は、efivarsのpushの後ろに、プラットフォームで条件付けた
// pushを追加している (,process.platform==="win32"&&e.push({file:dyc}))
// 動的リストの正規表現にある末尾のpush群は、LIST.push(...)の前の
// process.platform==="x"&&や(a||b)&&の条件を任意で受け付け、
// 最後の,LIST}の直前に2つの項目を注入する
// (条件付きのwin32のpushは変更しない)
// (aJ()はプラットフォーム向けのマニフェストのファイル、CYrは"efivars.fd"
// fXr()は各項目のfileとoriginを削除するが、sessiondata.imgと
// ファイルごとの圧縮キャッシュ${name}.zstは残す)
//
// 上流は再ダウンロードを避けるため、自動再インストールでも
// sessiondata.imgとrootfs.img.zstを残す
// 1.2773.0では、これらを残すとデーモンが起動できない状態になり、
// アプリの再起動やOSの再起動をしても解消しない
// #408の不具合は構造上今も残っている
// (fXr()は両方を残し、バンドル有無を調べるoXr()は残ったsessiondata.imgを
// バンドルの存在の根拠と扱う)
// そのため動的リストに同じ2項目を追加する
// sessiondata.imgはoriginを持たないCYrのpushと同じ形にする
// (マニフェストの管理対象ではないため)
// rootfs.img.zstは自身の.zst.originの目印 (Gq) を持つ
// 代償として、次回の起動でこれらのファイルを再ダウンロード/再展開する
// この処理は自動再インストールの経路 (すでに失敗した状態) でのみ
// 実行されるため、再ダウンロードの回避より復旧を優先するのが妥当である
// ============================================================
// 動的リストの関数とそのpushは、後段の厳格な確認と共有する
// 条件のない,LIST.push(...)の項目のみを数える
// プラットフォームで条件付けたpush (例: process.platform==="win32"&&) は
// Linuxでは実行されないため、「すでに削除している」とみなしてはならない
// mapへ渡すアロー関数を囲む括弧は、minifierにより付く場合と付かない場合がある
const reinstallDynListRe = /function\s+([\w$]+)\s*\(\s*\)\s*\{\s*let\s+([\w$]+)\s*=\s*([\w$]+)\s*\(\s*\)\s*\.\s*map\s*\(\s*\(?\s*([\w$]+)\s*=>\s*\(\s*\{\s*file\s*:\s*\4\s*\.\s*name\s*,\s*origin\s*:\s*`\.\$\{\s*\4\s*\.\s*name\s*\}\.origin`\s*\}\s*\)\s*\)?\s*\)\s*;\s*return\s*\(\s*process\.platform\s*===\s*"darwin"\s*\|\|\s*process\.platform\s*===\s*"linux"\s*\)\s*&&\s*\2\s*\.\s*push\s*\(\s*\{\s*file\s*:\s*([\w$]+)\s*\}\s*\)((?:\s*,\s*(?:(?:process\s*\.\s*platform\s*===\s*"[\w]+"|\(\s*process\s*\.\s*platform\s*===\s*"[\w]+"(?:\s*\|\|\s*process\s*\.\s*platform\s*===\s*"[\w]+")*\s*\))\s*&&\s*)?\2\s*\.\s*push\s*\([^)]*\))*)\s*,\s*\2\s*\}/g;
/**
 * @brief 動的リストの関数がちょうど1箇所の時のみ、その一致を返す
 * 複数ある場合は、どれが実際に使用される関数か判別できないためnullを返す
 */
function findReinstallList() {
    const matches = [...code.matchAll(reinstallDynListRe)];
    return matches.length === 1 ? matches[0] : null;
}
const reinstallSessionPush = 'file\\s*:\\s*"sessiondata\\.img"';
const reinstallZstPush = 'file\\s*:\\s*"rootfs\\.img\\.zst"\\s*,\\s*' +
    'origin\\s*:\\s*"\\.rootfs\\.img\\.zst\\.origin"';
/** @brief listVarへentryを条件なしでpushする式に一致する正規表現を作成する */
function reinstallPushRe(listVar, entry) {
    return new RegExp('[,;{]\\s*' + escapeRegExp(listVar) +
        '\\s*\\.\\s*push\\s*\\(\\s*\\{\\s*' + entry + '\\s*\\}\\s*\\)');
}
{
    const dynMatch = findReinstallList();
    if (!dynMatch) {
        console.log('  WARNING: Could not find a unique reinstall file list');
    } else {
        // ファイル全体ではなく、対象のリスト関数自体を調べる
        // 他の場所にある無関係なsessiondataのpushによって、
        // この関数の項目の欠落が隠れてはならない
        // 一部のみ適用済みの場合は、不足分のみを追加する
        const fnText = dynMatch[0];
        const listVar = dynMatch[2];
        const absStart = dynMatch.index;
        const sessionPushRe =
            reinstallPushRe(listVar, reinstallSessionPush);
        const zstPushRe = reinstallPushRe(listVar, reinstallZstPush);
        const hasSession = sessionPushRe.test(fnText);
        const hasZst = zstPushRe.test(fnText);
        if (!hasSession && fnText.includes('"sessiondata.img"')) {
            console.log('  WARNING: Unrecognised sessiondata.img' +
                ' entry in reinstall list — refusing to patch');
        } else if (!hasZst && fnText.includes('"rootfs.img.zst"')) {
            console.log('  WARNING: Unrecognised rootfs.img.zst' +
                ' entry in reinstall list — refusing to patch');
        } else if (hasSession && hasZst) {
            console.log('  Reinstall delete list already' +
                ' includes VM images');
            alreadyCount++;
        } else {
            const tailRe = /,\s*([\w$]+)\s*\}$/;
            const tailMatch = fnText.match(tailRe);
            if (!tailMatch || tailMatch[1] !== listVar) {
                console.log('  WARNING: Could not parse reinstall' +
                    ' dynamic list tail');
            } else {
                let patched = fnText.substring(
                    0, fnText.length - tailMatch[0].length);
                if (!hasSession) {
                    patched += ',' + listVar +
                        '.push({file:"sessiondata.img"})';
                }
                if (!hasZst) {
                    patched += ',' + listVar +
                        '.push({file:"rootfs.img.zst",' +
                        'origin:".rootfs.img.zst.origin"})';
                }
                patched += ',' + listVar + '}';
                code = code.substring(0, absStart) + patched +
                    code.substring(absStart + fnText.length);
                console.log('  Added VM images to reinstall delete list');
                patchCount++;
            }
        }
    }
}

// ============================================================
// Patch 9: LinuxでsmolbinのVHDXをコピーする
// win32のブロックはsmol-binをコピーした後に_.configure()
// (Windows HCSの設定) を呼び出すが、Linuxでは"Request timed out"になる
// (#315)
// win32のブロックの後ろに、smol-binのコピーのみを行うLinux向けの
// ブロックを注入する
// 上流のコピー文をそのまま再利用するため、minifyされた名前から
// 呼び出しの形を組み立て直す必要がない (#344)
// ============================================================
{
    // 冪等性の判定: 本プロジェクトが注入するログ ("…to bundle (Linux)")
    // を基準にする
    // 汎用の"[VM:start] Copying smol-bin"は基準にしない
    // 上流がwin32限定のsmol-binコピーを持ち、後者を出力する可能性があり、
    // 「すでに存在する」と誤って報告するため
    if (code.includes('.vhdx to bundle (Linux)')) {
        console.log('  Linux smol-bin copy block already present');
        alreadyCount++;
    } else {
        const anchorIdx = code.indexOf(
            '"[VM:start] Windows VM service configured"');
        // 上流はコピーの結果のみをログ出力するため、その直前に設定される
        // 起動手順名をアンカーにする
        const copyIdx = anchorIdx === -1
            ? -1
            : code.lastIndexOf('"copy_smol_bin"', anchorIdx);
        const winCondition = copyIdx === -1
            ? -1
            : code.lastIndexOf('process.platform==="win32"){', copyIdx);
        const winIfStart = winCondition === -1
            ? -1
            : code.lastIndexOf('if(', winCondition);
        // プラットフォーム条件の位置から解析を始める
        // 直近の外側のif()は条件より前でテンプレートリテラルを
        // ログ出力しており、その波括弧がブロックの開きと誤認されるため
        const winBlock = winIfStart === -1 || winCondition - winIfStart >= 250
            ? null
            : extractBlock(code, winCondition, '{');
        let applied = false;
        if (winBlock) {
            const blockStart = code.indexOf(winBlock, winCondition);
            const copyOffset = copyIdx - blockStart;
            const declStart = winBlock.lastIndexOf('let ', copyOffset);
            const configureMatch = winBlock.substring(copyOffset).match(
                /[$\w]+\.configure&&/);
            const configureStart = configureMatch
                ? copyOffset + configureMatch.index
                : -1;
            // コピー文let ..;if(COND){..}else Q.warn(`..`);は、最初の
            // X.configure&&ではなく、elseの呼び出しが終わる位置で終わる
            // 両者の間にはD6="post_download_setup",await C,があり、
            // このカンマ式までLinux向けのブロックへコピーすると
            // await C,}になる (SyntaxError)
            let copyEnd = -1;
            const ifStart = winBlock.lastIndexOf('if(', copyOffset);
            if (declStart !== -1 && ifStart > declStart) {
                const cond = extractBlock(winBlock, ifStart, '(');
                const condEnd = cond === null
                    ? -1
                    : winBlock.indexOf(cond, ifStart) + cond.length;
                const ifBody = condEnd !== -1 && winBlock[condEnd] === '{'
                    ? extractBlock(winBlock, condEnd, '{')
                    : null;
                if (ifBody !== null) {
                    const elseStart = condEnd + ifBody.length;
                    // elseの呼び出しは単純な呼び出し先の連なり (Q.warn) で
                    // 始まる必要がある
                    // そうでない場合、'('の検索が;を越えて後続の文へ進む
                    // 可能性があるため、安全側に倒して失敗にする
                    const elseHead =
                        /^\s*else\s+[$\w]+(?:\s*\.\s*[$\w]+)*\s*(?=\()/
                            .exec(winBlock.substring(elseStart));
                    const args = elseHead
                        ? extractBlock(winBlock,
                            elseStart + elseHead[0].length, '(')
                        : null;
                    if (args !== null) {
                        const end = elseStart + elseHead[0].length +
                            args.length;
                        if (winBlock[end] === ';') copyEnd = end + 1;
                    }
                }
            }
            if (copyEnd !== -1 && copyEnd <= configureStart) {
                const copyCode = winBlock.substring(declStart, copyEnd)
                    .replace(
                        /\[VM:start\] (smol-bin\.\$\{[$\w]+\}\.vhdx):/,
                        '[VM:start] Copying $1 to bundle (Linux):');
                // 2回目の実行は書き換え後のログを探すため、
                // そのログのないコピーは挿入してはならない
                if (copyCode.includes('.vhdx to bundle (Linux):')) {
                    const insertPos = blockStart + winBlock.length;
                    code = code.substring(0, insertPos) +
                        'if(process.platform==="linux"){' + copyCode + '}' +
                        code.substring(insertPos);
                    console.log('  Reused upstream smol-bin copy block' +
                        ' on Linux');
                    patchCount++;
                    applied = true;
                }
            }
        }
        if (!applied) {
            console.log('  WARNING: Could not find the upstream smol-bin' +
                ' copy block in the win32 VM startup');
        }
    }
}

// ============================================================
// Patch 10: Coworkデーモンを後始末する終了ハンドラーを登録する
// 上流のvm-shutdownハンドラーは、Linuxでは利用できないSwiftアドオンを
// 使用する
// アプリ終了時にデーモンへSIGTERMを送る独自のハンドラーを登録する
//
// 15秒待機しても終了しなければSIGKILLを送る
// KVMの停止は、通常でもゲストの終了待機10秒とQEMUの終了待機3秒を
// 要するため、それより長くする
// PIDではなくChildProcessを使用するので、デーモンの終了後にPIDが
// 再利用されても、無関係なプロセスには送られない
// ============================================================
{
    if (code.includes('cowork-linux-daemon-shutdown')) {
        console.log('  Linux cowork daemon quit handler already registered');
        alreadyCount++;
    } else {
        const upstreamQuitRe = /([\w$]+)\(\{name:"cowork-vm-shutdown"/;
        const upstreamQuitMatch = code.match(upstreamQuitRe);
        const shutdownBody =
            '{name:"cowork-linux-daemon-shutdown",' +
            'fn:async()=>{' +
            'const _c=global.__coworkDaemon;' +
            'if(!_c||_c.exitCode!==null||_c.signalCode!==null)return;' +
            'await new Promise(_r=>{' +
            'const _t=setTimeout(()=>{_c.kill("SIGKILL");_r()},15e3);' +
            '_c.once("exit",()=>{clearTimeout(_t);_r()});' +
            '_c.kill("SIGTERM")})}}';
        if (!upstreamQuitMatch) {
            console.log('  WARNING: Could not find the upstream cowork' +
                ' VM quit handler');
        } else {
            // 上流はVMの終了ハンドラーをFN({name:"cowork-vm-shutdown",...})の
            // 形で登録するため、同じ文の位置にLinux用のハンドラーを追加する
            const quitFn = upstreamQuitMatch[1];
            const callStart = upstreamQuitMatch.index;
            const objectBlock = extractBlock(code, callStart, '{');
            if (!objectBlock) {
                console.log('  WARNING: Could not parse upstream cowork' +
                    ' quit handler body');
            } else {
                const objectStart = code.indexOf(objectBlock, callStart);
                const callEnd = objectStart + objectBlock.length;
                if (code[callEnd] !== ')') {
                    console.log('  WARNING: Could not locate upstream' +
                        ' cowork quit handler call boundary');
                } else {
                    const linuxHandler = ',process.platform==="linux"&&' +
                        quitFn + '(' + shutdownBody + ')';
                    code = code.substring(0, callEnd + 1) + linuxHandler +
                        code.substring(callEnd + 1);
                    console.log('  Registered Linux cowork daemon quit' +
                        ' handler beside upstream VM shutdown');
                    patchCount++;
                }
            }
        }
    }
}

// 何かを書き込む前に、必須のサブパッチは全て一致していなければならない
// (今回適用したもの、または適用済みのもの)
// 自動タグ付けのビルドの警告は誰にも届かず、部分的にパッチされた
// Coworkモジュールは、バンドルの他の部分が正常に見えても
// デバイスシェルをオフラインのままにする可能性がある (#965)
const missing = [];
const requirePatch = (label, present) => {
    if (!present) missing.push(label);
};
requirePatch('Patch 1 (startVM Linux gate)',
    /process\.platform!=="linux"&&[\w$]+\.status!=="supported"/.test(code));
requirePatch('Patch 1b (support evaluator)',
    /if\(process\.platform==="linux"\)return\{status:"supported"\};(?:const|let) [\w$]+=process\.platform/.test(code));
requirePatch('Patch 1c-A (VM download driver)',
    downloadDriverDone(code));
requirePatch('Patch 1c-B (warm prefetch)',
    /if\(process\.platform==="linux"\|\|[\w$]+\.status!=="supported"\)\{/.test(code));
requirePatch('Patch 2 (vmClient load gate)',
    /\([\w$]+\(\)\|\|process\.platform==="linux"\)\?/.test(code));
requirePatch('Patch 3 (socket path)',
    code.includes('process.platform==="linux"?(process.env.XDG_RUNTIME_DIR||"/tmp")+"/cowork-vm-service.sock":"'));
requirePatch('Patch 3b (socket identity)',
    code.includes('_cdd_vs_fs=require("fs")'));
// 上流は完全なUnix向けVMマニフェストを同梱し、Linuxをそれに対応付ける
// Patch 1cがダウンロードの2つの起点を遮断するため、取得されることはない
requirePatch('Patch 4 (bundle manifest)',
    code.includes('case"linux":return"unix"'));
requirePatch('Patch 4b (getDownloadStatus)',
    code.includes('getDownloadStatus(){if(process.platform==="linux")return '));
requirePatch('Patch 6 (ENOENT/ECONNREFUSED + auto-launch)',
    code.includes('cowork-autolaunch') &&
    /process\.platform==="linux"&&\([\w$]+ instanceof Error&&"code"in [\w$]+\?[\w$]+\.code:void 0\)==="ECONNREFUSED"/.test(code));
const reinstallFn = findReinstallList();
requirePatch('Patch 6b (reinstall list)',
    reinstallFn !== null &&
    reinstallPushRe(reinstallFn[2], reinstallSessionPush)
        .test(reinstallFn[0]) &&
    reinstallPushRe(reinstallFn[2], reinstallZstPush)
        .test(reinstallFn[0]));
requirePatch('Patch 9 (smol-bin Linux copy)',
    code.includes('.vhdx to bundle (Linux)'));
requirePatch('Patch 10 (quit handler)',
    code.includes('cowork-linux-daemon-shutdown'));
if (missing.length > 0) {
    console.error('ERROR: Cowork patch failed closed — missing required' +
        ' sub-patch(es): ' + missing.join(', '));
    console.error('Refusing to write a partially patched Cowork bundle.');
    process.exit(1);
}

fs.writeFileSync(indexJs, code);
console.log(`  Applied ${patchCount} cowork patches` +
    (alreadyCount ? ` (${alreadyCount} already present)` : ''));
COWORK_PATCH
	then
		echo 'ERROR: Cowork Linux patches failed' >&2
		echo 'Refusing to ship a bundle with partial Cowork support.' >&2
		return 1
	fi

	echo '##############################################################'
}

#
# @brief 端末機能に使用するnode-ptyを用意し、ステージング先へ配置する
# @global architecture (参照のみ) 対象のアーキテクチャ (未設定ならuname -m)
# @global work_dir (参照のみ) 一時的なビルド作業ディレクトリ
# @global app_staging_dir (参照のみ) app.asarの中身を組み立てる場所
# @global project_root (参照のみ) 異常終了時に戻る先
# @global node_pty_build_dir (本関数で設定する) npmで導入する作業ディレクトリ
# @global node_pty_native_rel (本関数で設定する) 配置したネイティブバイナリの相対パス
# @note ネイティブバイナリが見つからない場合は、端末機能のない
#       パッケージを作成しないよう1で終了する
# @note 終了時はapp_staging_dirへ移動したままにする
#
install_node_pty() {
	section_header 'Installing node-pty for terminal support'

	node_pty_native_rel=''
	# ホストではなく対象のアーキテクチャで選ぶ
	# x86_64のホストで--arch arm64を指定した場合も、linux-arm64のプリビルドを配置する
	local pty_target_arch=''
	case "${architecture:-$(uname -m)}" in
		x86_64 | amd64) pty_target_arch='x64' ;;
		aarch64 | arm64) pty_target_arch='arm64' ;;
		*) pty_target_arch='' ;;
	esac

	# アプリ自身がoptionalDependenciesで宣言しているリリースを導入する
	# 1.2.0-beta.18は上流がビルドした
	# prebuilds/linux-<arch>/pty.nodeを同梱している
	# npmのlatest (1.1.0) はWindowsとmacOS向けしか持たず
	# node-gypでのビルドが必要になる
	# このバージョンはバンドルのoptionalDependenciesにある
	# node-ptyの指定と揃えておく
	local pty_version='1.2.0-beta.18'

	node_pty_build_dir="$work_dir/node-pty-build"
	mkdir -p "$node_pty_build_dir" || exit 1
	cd "$node_pty_build_dir" || exit 1
	echo '{"name":"node-pty-build","version":"1.0.0","private":true}' > package.json

	echo "Installing node-pty@$pty_version (prebuilt Linux binary)..."
	# --ignore-scriptsは意図的で、付け忘れではない
	# npm 11/12以降は、allowScriptsで許可されていないパッケージの
	# インストール時スクリプトを実行しない
	# --allow-scriptsはプロジェクト単位の導入では受け付けられず
	# (EALLOWSCRIPTS)、--dangerously-allow-all-scriptsは
	# すべてのパッケージでポリシーを迂回してしまう
	# node-ptyのインストール時フックは
	# node scripts/prebuild.js || node-gyp rebuildであり
	# npmがこのフックを止めるとpty.nodeが作成されず
	# 端末機能のないパッケージができあがる
	# Linuxで関係するフックはこのinstallスクリプトのみで
	# (scripts/post-install.jsはWindows以外ではSKIPPEDで終わる)
	# Linux向けのプリビルドを含むリリースを--ignore-scriptsで
	# 導入すれば、上流が試験したバイナリがそのまま得られる
	# コンパイラもnode-gypも要らず
	# npmのスクリプトポリシーの変化にも左右されない
	if ! npm install --no-audit --no-fund --ignore-scripts \
		"node-pty@$pty_version" 2>&1; then
		echo "Error: 'npm install node-pty@$pty_version' failed." >&2
		echo 'This step only needs access to the npm registry;' >&2
		echo 'it does not compile anything.' >&2
		cd "$project_root" || exit 1
		exit 1
	fi
	echo "node-pty@$pty_version installed successfully"
	local pty_src_dir="$node_pty_build_dir/node_modules/node-pty"

	# npmのtarballはprebuilds/を複数持つ (linux-x64、linux-arm64等)
	# 対象のアーキテクチャを選び、別のlinux-*へは決して
	# フォールバックしない (別アーキテクチャのバイナリを同梱してしまう)
	# 後段のfinalize_app_asarで警告が出るのを待機せず、ここで止める
	# ネイティブバイナリがないまま進むと
	# 端末機能のないパッケージができあがるため
	local pty_native_rel="prebuilds/linux-$pty_target_arch"
	if [[ -z $pty_target_arch || ! -f $pty_src_dir/$pty_native_rel/pty.node ]]; then
		echo "Error: node-pty has no native binary for linux-${pty_target_arch:-$(uname -m)}" >&2
		echo "Checked: $pty_src_dir/$pty_native_rel/pty.node" >&2
		echo 'Terminal support would be missing from the package.' >&2
		cd "$project_root" || exit 1
		exit 1
	fi

	echo 'Copying node-pty JavaScript files into app.asar.contents...'
	# Linux向けを配置する前に、上流が展開したnode-ptyを消す
	# Windows向けインストーラのapp.asarには、Windows用のバイナリ
	# (winpty.dll、winpty-agent.exe、Windows向けbuild/Release/*.node)
	# を含むnode-ptyが入っている
	# 上書きするのみでは、Windows用のバイナリがasarの中に残る
	# すると利用者がasar listで中身を見た時にPE32+として現れ
	# 不要なrequire()でElectronが遅延展開して/tmpも汚す (#401)
	rm -rf "$app_staging_dir/app.asar.contents/node_modules/node-pty"
	mkdir -p "$app_staging_dir/app.asar.contents/node_modules/node-pty" || exit 1
	# --no-preserve=modeを付けて、ステージング先の既定のモードで作成する
	cp -r --no-preserve=mode "$pty_src_dir/lib" \
		"$app_staging_dir/app.asar.contents/node_modules/node-pty/" || exit 1
	cp --no-preserve=mode "$pty_src_dir/package.json" \
		"$app_staging_dir/app.asar.contents/node_modules/node-pty/" || exit 1
	# ネイティブバイナリを配置しておくと
	# asar pack --unpack '**/*.node'が.unpackedの項目を正しく作成する
	# 置かないとマニフェストにnode-ptyの項目がなく
	# Electronがasarから.unpackedへの読み替えを行わないため
	# app.asar.unpackedにファイルがあっても
	# require('../<dir>/pty.node')はMODULE_NOT_FOUNDで失敗する
	mkdir -p "$app_staging_dir/app.asar.contents/node_modules/node-pty/prebuilds" || exit 1
	cp -r --no-preserve=mode "$pty_src_dir/$pty_native_rel" \
		"$app_staging_dir/app.asar.contents/node_modules/node-pty/prebuilds/" || exit 1
	node_pty_native_rel="$pty_native_rel"
	# 上流がunpacked側に置くnode-ptyはWindows専用である
	# (conpty/OpenConsole.exe、conpty.dll等)
	# asar側を差し替えた後に残すと、finalize_app_asarの詰め直し検査が
	# app.asar.contentsにないファイルとして中断する
	rm -rf -- "$app_staging_dir/app.asar.unpacked/node_modules/node-pty" \
		|| exit 1
	echo "node-pty $pty_native_rel staged (will be unpacked during asar pack)"
	echo 'node-pty JavaScript files copied'

	cd "$app_staging_dir" || exit 1
	section_footer 'node-pty installation'
}
