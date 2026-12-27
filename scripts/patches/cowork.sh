#
# @file cowork.sh
# @brief CoworkモードをLinuxで動かすためのパッチ群と、端末機能に使う
#        node-ptyの導入・配置をまとめる
#
# CoworkモードはTypeScript製のVMクライアント、Unixソケット、
# デーモンの自動起動、smol-binのコピー、sharedCwdPathの受け渡しなどで
# 構成される
# 実行用ではなく、build.shからsourceして使う
#
# 読み込み元 : build.sh
# 参照するグローバル変数 : main_js、project_root、architecture、
#                          node_pty_dir、work_dir、app_staging_dir
# 変更するグローバル変数 : node_pty_build_dir
#

#
# @brief ディレクトリ判定の補助関数に.asarパスを拒否させる
# @global main_js (参照のみ) パッチ対象のメインプロセス用index.js
# @note Linuxではapp.asarがElectronの引数として渡される
#       ディレクトリ判定の関数(現在のビルドではwFA)は
#       fs.statSync(path).isDirectory()を呼ぶ
#       ElectronのASAR仮想ファイルシステムのシムにより
#       .asarはisDirectory()がtrueを返すため
#       app.asarがフォルダのドロップとしてCoworkへ渡ってしまう
# @note その結果として次の問題が起きる
#       - 起動のたびに許可ダイアログが出る (#383)
#       - Coworkモードが強制される (#622)
#       - Claude Code 2.1.111以降で--add-dirが致命的なエラーになる (#632)
# @note 対処はstatSyncの呼び出しの直前に
#       PARAM.endsWith(".asar")が真なら除外する条件を注入すること
#       Claude 1.44121.4では真偽値を返すこの補助関数が
#       共通の非同期stat補助関数へ置き換わっており
#       その形では.asarパスのstatの前にnullを返す
# @note このパッチはCoworkモードの有無を判定する処理とは独立して動く
#       Coworkのコードが無いバンドルでも関数自体は存在するため
#
patch_asar_path_filter() {
	echo 'Patching directory check to reject .asar paths...'
	local index_js="$main_js"

	if ! INDEX_JS="$index_js" node << 'ASAR_FILTER_PATCH'
const fs = require('fs');
const indexJs = process.env.INDEX_JS;
let code = fs.readFileSync(indexJs, 'utf8');

// Find the legacy directory-check helper function.
// Beautified form:
//   function wFA(e) {
//     try { return ee.statSync(e).isDirectory(); }
//     catch { return !1; }
//   }
// Minified form:
//   function wFA(e){try{return ee.statSync(e).isDirectory()}catch{return!1}}
//
// Stable anchors: .statSync( ).isDirectory() inside try/catch returning !1.
// The function name, parameter, and fs variable are all minified.
const dirCheckRe =
    /function\s+([\w$]+)\s*\(\s*([\w$]+)\s*\)\s*\{\s*try\s*\{\s*return\s+([\w$]+)\.statSync\(\s*\2\s*\)\.isDirectory\(\)/;
// Claude 1.44121.4 uses one shared async stat helper for initial argv,
// second-instance argv, and open-file events:
//   async function r8(e){try{return await(0,y.stat)(e)}catch{return null}}
// Returning null there keeps .asar paths out of both folder and file dispatch.
const asyncStatRe =
    /async function\s+([\w$]+)\s*\(\s*([\w$]+)\s*\)\s*\{\s*try\s*\{\s*return\s+await\s*\(\s*0\s*,\s*([\w$]+)\.stat\s*\)\s*\(\s*\2\s*\)\s*\}\s*catch\s*\{\s*return\s+null\s*\}\s*\}/;
const patchedDirCheckRe =
    /function\s+([\w$]+)\s*\(\s*([\w$]+)\s*\)\s*\{\s*try\s*\{\s*return\s*!\s*\2\.endsWith\s*\(\s*"\.asar"\s*\)\s*&&\s*([\w$]+)\.statSync\(\s*\2\s*\)\.isDirectory\(\)/;
const patchedAsyncStatRe =
    /async function\s+([\w$]+)\s*\(\s*([\w$]+)\s*\)\s*\{\s*if\s*\(\s*\2\.endsWith\s*\(\s*"\.asar"\s*\)\s*\)\s*return\s+null\s*;\s*try\s*\{\s*return\s+await\s*\(\s*0\s*,\s*([\w$]+)\.stat\s*\)\s*\(\s*\2\s*\)\s*\}\s*catch\s*\{\s*return\s+null\s*\}\s*\}/;

const patchedMatch = code.match(patchedDirCheckRe) ||
    code.match(patchedAsyncStatRe);
if (patchedMatch) {
    console.log('  .asar path filter already applied to ' +
        patchedMatch[1] + '()');
    process.exit(0);
}

const legacyMatch = code.match(dirCheckRe);
const asyncMatch = code.match(asyncStatRe);

if (!legacyMatch && !asyncMatch) {
    console.error('FATAL: Could not find directory-check function' +
        ' (legacy statSync or async stat pattern).');
    console.error('This patch prevents .asar paths from triggering' +
        ' false Cowork dispatch (#383, #622, #632).');
    process.exit(1);
}

if (legacyMatch && asyncMatch) {
    console.error('FATAL: Found both legacy and async' +
        ' directory-check helpers; refusing to guess which to patch.');
    process.exit(1);
}

const match = legacyMatch || asyncMatch;
const [, funcName, paramName] = match;
console.log('  Found directory-check function: ' + funcName +
    '(' + paramName + ')');

// Insert the guard:
//   legacy: !PARAM.endsWith(".asar")&& before statSync
//   async:  if(PARAM.endsWith(".asar"))return null; at the body head
//
// The replacement is scoped to the matched function via the full
// regex match, so it cannot accidentally hit other statSync calls.
if (legacyMatch) {
    code = code.replace(dirCheckRe, (whole, fn, param, fsVar) => {
        return 'function ' + fn + '(' + param + '){try{return!' +
            param + '.endsWith(".asar")&&' +
            fsVar + '.statSync(' + param + ').isDirectory()';
    });
} else {
    code = code.replace(asyncStatRe, (whole, fn, param) => {
        const bodyStart = whole.indexOf('{') + 1;
        return whole.slice(0, bodyStart) + 'if(' + param +
            '.endsWith(".asar"))return null;' + whole.slice(bodyStart);
    });
}

// Verify the patch landed
if (!patchedDirCheckRe.test(code) && !patchedAsyncStatRe.test(code)) {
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
# @note PR #640でディレクトリ判定の補助関数を直し
#       app.asarがフォルダのドロップとして渡らないようにした
#       しかし引数を集める関数(現在のビルドではlKr)には
#       別の分岐が残っている
#         if (!i.startsWith("-") && FSVAR.existsSync(i)) { A.push(i); }
#       ElectronのASAR仮想ファイルシステムのシムにより
#       .asarパスでもexistsSyncがtrueを返すため
#       app.asarがファイルのドロップ処理(cCA)へ渡り
#       ウィンドウを閉じて開き直すたびに許可ダイアログが出る
#       (#383、v2.0.16以降での#622の再発)
# @note 対処はexistsSyncの呼び出しの直前に
#       PARAM.endsWith(".asar")が真なら除外する条件を注入すること
# @note この引数の経路はアプリ自身の再起動だけでなく
#       利用者が起動した場合にも通る
#       TPrの呼び出し元は二重起動のハンドラーだけで
#       デスクトップエントリはExec=... %uを持つため
#       攻撃面としても考える必要がある
#       ただし.asarという大文字小文字を区別する接尾辞の一致で足りる
#       この先の行き先は下書きへの添付(dispatchOnCoworkFromMainから
#       selectedFiles)だけで、手動のドラッグと同じ扱いになり
#       内容の読み取り、権限の境界、パスのたどり直しのいずれにも
#       つながらないため
#       toLowerCase()で厳しくするのは避ける
#       隣の.asar向けのガードと動作が食い違うだけで利点がない
#
patch_asar_argv_file_drop_guard() {
	echo 'Patching argv file-drop collector to reject .asar paths...'
	local index_js="$main_js"

	if ! INDEX_JS="$index_js" node << 'ASAR_FILE_DROP_PATCH'
const fs = require('fs');
const indexJs = process.env.INDEX_JS;
let code = fs.readFileSync(indexJs, 'utf8');

// Upstream 1.21459.0 replaced the old existsSync collector with an async
// stat branch in Kxn. The stable anchor is the literal "-" and the
// null/await control flow; minified identifiers are captured dynamically.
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

// Set the stat result to null for .asar paths. This skips both the folder
// dispatch and the later file-drop collection branch.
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
# @brief CoworkモードをLinuxで動かすためのパッチ群を当てる
# @global main_js (参照のみ) パッチ対象のメインプロセス用index.js
# @stdout 適用したパッチ数と警告
# @stderr 適用数が想定より少ない場合の警告
# @note Coworkモードのコードが無いバンドルでは何もせずに戻る
# @note 複雑な書き換えはnodeへ処理を渡して行う
#       minify済みのJavaScriptをshellの引用符で扱うと
#       エスケープが破綻しやすいため
#       一意な文字列をアンカーにし、変数名は動的に取り出すことで
#       バージョンに依存しない形にする (CLAUDE.mdの方針)
# @note 適用数が5未満でも警告を出すだけで終了しない
#       適用済みのパッチも数に含めるため
#       再実行したステージングで警告が出ないようにしている
#
patch_cowork_linux() {
	echo 'Patching Cowork mode for Linux...'
	local index_js="$main_js"

	if ! grep -q 'vmClient (TypeScript)' "$index_js"; then
		echo '  Cowork mode code not found in this version, skipping'
		echo '##############################################################'
		return
	fi

	# 複雑な書き換えはnodeに任せる
	# minify済みのJavaScriptをshellの引用符で扱うと
	# エスケープの問題が起きやすいため
	# 一意な文字列のアンカーと、動的に取り出した変数名で
	# バージョンに依存しないようにする (CLAUDE.mdの方針)
	if ! COWORK_STRICT="${COWORK_STRICT:-0}" \
		INDEX_JS="$index_js" SVC_PATH="cowork-vm-service.js" \
		node << 'COWORK_PATCH'
const fs = require('fs');
const indexJs = process.env.INDEX_JS;
let code = fs.readFileSync(indexJs, 'utf8');
let patchCount = 0;
let alreadyCount = 0;
let patch3bStatus = 'not-needed';
const strict = process.env.COWORK_STRICT === '1';

// Helper: extract a balanced block starting at a delimiter.
// Returns the substring from open to close (inclusive), or null.
// Works for {} [] () by specifying the open char.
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
// Patch 1: VM-supported gate - allow Linux through startVM
// Upstream 1.13576+ replaced the old darwin/win32 platform gate
// with a feature-flag gate ("yukonSilver") inside startVM (VF):
//   const{yukonSilver:r}=D_();
//   if((r==null?void 0:r.status)!=="supported"){...return}
// On Linux the flag is never "supported", so startVM bails before
// it ever talks to our daemon. Anchor on the unique log string
// "[startVM] VM not supported" to locate the guard, then make Linux
// bypass the support check (mirrors the old "allow Linux through"
// intent). This is load-bearing — FATAL on miss.
// ============================================================
{
    const gateAnchor = '[startVM] VM not supported';
    const gateIdx = code.indexOf(gateAnchor);
    if (/process\.platform!=="linux"&&(?:\([\w$]+==null\?void 0:[\w$]+\.status\)|[\w$]+\.status)!=="supported"/.test(code)) {
        console.log('  VM-supported Linux gate already applied (Patch 1)');
        alreadyCount++;
    } else if (gateIdx === -1) {
        console.error('FATAL: Could not find startVM support-gate anchor.');
        console.error('The app will crash at startup without this patch.');
        console.error('The "[startVM] VM not supported" anchor may have changed.');
        process.exit(1);
    } else {
        // Find the nearest yukonSilver support check before the anchor.
        const winStart = Math.max(0, gateIdx - 200);
        const region = code.substring(winStart, gateIdx);
        const optionalSupRe =
            /if\(\(([\w$]+)==null\?void 0:\1\.status\)!=="supported"\)/g;
        const directSupRe = /if\(([\w$]+)\.status!=="supported"\)/g;
        let m, last = null, shape = null;
        while ((m = optionalSupRe.exec(region)) !== null) {
            last = m;
            shape = 'optional';
        }
        while ((m = directSupRe.exec(region)) !== null) {
            if (!last || m.index > last.index) {
                last = m;
                shape = 'direct';
            }
        }
        if (!last) {
            console.error('FATAL: Could not find yukonSilver support check.');
            console.error('The app will crash at startup without this patch.');
            console.error('The platform gate structure may have changed.');
            process.exit(1);
        }
        const orig = last[0];
        const guardVar = last[1];
        // Preserve whichever status shape upstream shipped: the
        // optional-chained (X==null?void 0:X.status) or the direct X.status.
        const statusExpr = shape === 'optional'
            ? '(' + guardVar + '==null?void 0:' + guardVar + '.status)'
            : guardVar + '.status';
        const patched = 'if(process.platform!=="linux"&&' + statusExpr +
            '!=="supported")';
        const absStart = winStart + last.index;
        code = code.substring(0, absStart) + patched +
            code.substring(absStart + orig.length);
        console.log('  Patched VM-supported gate to allow Linux');
        patchCount++;
    }
}

// ============================================================
// Patch 1b: VM-supported *evaluator* - report supported on Linux
// Patch 1 opens the startVM *execution* gate, but the refactored
// renderer (claude.ai web) gates the Cowork tab's *visibility* on the
// yukonSilver support *evaluator* ($oe -> q4r), a separate consumer.
// q4r() is the Windows capability probe (win32 VM bundle, MSIX via the
// install-type detector, Win10 build, Hyper-V HCS). On Linux it returns
// unsupportedCode:"msix_required" ("...installed with our modern
// installer"), which the web app maps to the grayed-out
// "Cowork requires a newer installation / Reinstall" tab (the daemon is
// up and healthy, but the UI never lets you reach it).
//
// Inject an early Linux return of {status:"supported"} at the top of
// q4r() so the evaluator reports supported. The downstream enterprise/
// user gates in $oe() (secureVmEnabled, coworkSurface.enabled,
// secureVmFeaturesEnabled — default-allow) still apply. Anchor on q4r's
// distinctive win32 + process.arch opening. Do NOT touch the install-
// type detector (see Patch 2's warning). Non-fatal: on a miss the tab
// stays grayed out but the app still runs, so warn rather than exit.
// ============================================================
{
    // Pre-1.21459 evaluator opening: const X="win32",Y=process.arch;...
    const evalRe =
        /(const [\w$]+="win32",([\w$]+)=process\.arch;if\(\2!=="x64"&&\2!=="arm64"\))/;
    // 1.21459+ evaluator opening: const|let e=process.platform;
    //   if(e!=="darwin"&&e!=="win32")return{status:"unsupported",
    //     reason:...("Cowork is not currently supported on {platform}"...
    // Anchored on the Cowork-specific message so sibling feature gates
    // (computer use, watch-record) with the same opening are not touched.
    const evalReNew =
        /((?:const|let) ([\w$]+)=process\.platform;if\(\2!=="darwin"&&\2!=="win32"\)return\{status:"unsupported",reason:[\w$]+\(\)\.formatMessage\(\{defaultMessage:"Cowork is not currently supported)/;
    if (/if\(process\.platform==="linux"\)return\{status:"supported"\};(?:const|let) [\w$]+=(?:"win32"|process\.platform)/.test(code)) {
        console.log('  VM-supported evaluator Linux gate already' +
            ' applied (Patch 1b)');
        alreadyCount++;
    } else if (evalReNew.test(code)) {
        code = code.replace(evalReNew,
            'if(process.platform==="linux")return{status:"supported"};$1');
        console.log('  Patched VM-supported evaluator (1.21459+ platform' +
            ' probe) to report supported on Linux');
        patchCount++;
    } else {
        const evalMatch = code.match(evalRe);
        if (!evalMatch) {
            console.log('  WARNING: could not find q4r support-evaluator' +
                ' anchor (win32/arch or platform probe) — Cowork tab may' +
                ' stay grayed out on Linux (renderer reads the support' +
                ' evaluator)');
        } else {
            code = code.replace(evalRe,
                'if(process.platform==="linux")return{status:"supported"};$1');
            console.log('  Patched VM-supported evaluator to report' +
                ' supported on Linux');
            patchCount++;
        }
    }
}

// ============================================================
// Patch 1c: keep the VM-image download DISABLED on Linux
// Patch 1b flips the yukonSilver evaluator to "supported" so the
// renderer un-grays the Cowork tab. But the evaluator is ALSO read by
// the VM-image download drivers, which gate on
// yukonSilver.status==="supported". With 1b alone they re-arm and pull
// the multi-GB rootfs.vhdx/vmlinuz/initrd VM bundle that #337/a3190c3
// deliberately disabled — Linux runs cowork through the bwrap daemon,
// not a downloaded VM. Re-block the two download triggers on Linux so
// they behave as they did pre-1b (the old status="unsupported" path):
//   - download driver (startVM's download_and_sdk_prepare): returns !1
//   - warm prefetch (autoDownloadInBackground): early-returns
// startVM itself stays open (Patch 1), so the bwrap session is
// unaffected. Two sites: flag each; a non-fatal WARNING fires if either
// misses, so a half-applied build surfaces in CI's WARNING grep.
// ============================================================
// Is the VM-image download driver guarded (Patch 1c-A)? Shared by the
// already-applied check and the strict check. Only a guard right before the
// driver's own log counts: another function may carry the same one.
// 20.3155.1 dropped the "already in progress" log; the first one left in the
// driver is "[downloadVM] The download", which older bundles carry later on.
const downloadLogIndex = (src) => {
    const idx = src.indexOf('[downloadVM] Download already in progress');
    return idx !== -1 ? idx : src.indexOf('[downloadVM] The download');
};
const downloadDriverDone = (src) => {
    const idx = downloadLogIndex(src);
    if (idx === -1) return false;
    const before = src.substring(Math.max(0, idx - 600), idx);
    return /if\(await [\w$]+\(\),process\.platform==="linux"\|\|[\w$]+\(\)\.status!=="supported"\)return!1;[^{}]{0,240}$/.test(before) ||
        /process\.platform==="linux"\|\|\([\w$]+==null\?void 0:[\w$]+\.status\)!=="supported"\)\?!1:(?:(?!\bfunction\b)[^])*$/.test(before) ||
        /process\.platform!=="linux"&&[\w$]+\(\)\.status==="supported"&&\((?:(?!\bfunction\b)[^])*$/.test(before);
};
{
    let dlDriverDone = false, warmDone = false;

    // Site A: download driver — (X==null?void 0:X.status)!=="supported"?!1:
    // The download log (downloadLogIndex) lives in the same function,
    // confirming this is the VM-image driver gate.
    const dlGateRe =
        /(\([\w$]+==null\?void 0:[\w$]+\.status\)!=="supported")\?!1:/;
    const earlyRe =
        /if\s*\(\s*await\s+([\w$]+)\(\)\s*,\s*([\w$]+)\(\)\.status\s*!==\s*"supported"\s*\)\s*return\s*!1\s*;(?=[^{}]{0,240}?\[downloadVM\] (?:Download already in progress|The download))/;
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
    } else if (dlGateRe.test(code) && downloadLogIndex(code) !== -1) {
        code = code.replace(dlGateRe,
            '(process.platform==="linux"||$1)?!1:');
        console.log('  Patched VM-download driver to skip on Linux');
        dlDriverDone = true;
        patchCount++;
    } else {
        // 1.44121.4 changed the driver to a positive short-circuit:
        //   SUPPORT().status==="supported"&&(...download...)
        // Find it immediately before the unique download log so a
        // sibling feature-support check cannot be widened accidentally.
        const downloadIdx = downloadLogIndex(code);
        const start = Math.max(0, downloadIdx - 500);
        const region = code.substring(start, downloadIdx);
        const positiveRe = /([\w$]+\(\)\.status==="supported")&&\(/g;
        let m, last = null;
        while ((m = positiveRe.exec(region)) !== null) last = m;
        if (downloadIdx !== -1 && last) {
            const absStart = start + last.index;
            const patched = 'process.platform!=="linux"&&' + last[0];
            code = code.substring(0, absStart) + patched +
                code.substring(absStart + last[0].length);
            console.log('  Patched positive VM-download driver to' +
                ' skip on Linux');
            dlDriverDone = true;
            patchCount++;
        }
    }

    // Site B: warm prefetch — if(!X||X.status!=="supported"){await Y([]);return}
    const warmGateRe =
        /(if\()(![\w$]+\|\|[\w$]+\.status!=="supported")(\)\{await [\w$]+\(\[\]\);return\})/;
    if (/if\(process\.platform==="linux"\|\|![\w$]+\|\|[\w$]+\.status!=="supported"\)\{await [\w$]+\(\[\]\);return\}/.test(code) ||
        /if\(process\.platform==="linux"\|\|![\w$]+\|\|[\w$]+\.status!=="supported"\)\{/.test(code) ||
        /if\(process\.platform==="linux"\|\|[\w$]+\.status!=="supported"\)\{/.test(code)) {
        console.log('  Warm-download Linux block already applied (Patch 1c-B)');
        alreadyCount++;
        warmDone = true;
    } else if (warmGateRe.test(code)) {
        code = code.replace(warmGateRe,
            '$1process.platform==="linux"||$2$3');
        console.log('  Patched warm prefetch to skip on Linux');
        warmDone = true;
        patchCount++;
    } else {
        // Newer bundles perform the support check before waiting for the
        // auto-download config (1.44121.4: if(X.status!=="supported"){),
        // while 1.21459.0 keeps the null-safe original
        // (if(!X||X.status!=="supported"){). Accept both shapes, but
        // scope the match to the warm download log so a sibling
        // feature-support check cannot be widened accidentally.
        const warmAnchor = '[warm] Skipping VM warm download';
        const warmIdx = code.indexOf(warmAnchor);
        const start = Math.max(0, warmIdx - 250);
        const region = code.substring(start, warmIdx);
        const directWarmRe =
            /if\((?:!([\w$]+)\|\|)?([\w$]+)\.status!=="supported"\)\{/g;
        let m, last = null;
        while ((m = directWarmRe.exec(region)) !== null) last = m;
        if (warmIdx !== -1 && last) {
            const absStart = start + last.index;
            const negated = last[1] === undefined ? '' :
                '!' + last[1] + '||';
            const patched = 'if(process.platform==="linux"||' + negated +
                last[2] + '.status!=="supported"){';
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
// Patch 2: Module loading - use TypeScript VM client on Linux
// Anchor: unique string "vmClient (TypeScript)"
// Upstream 1.13576+ gates the vmClient module load behind Rl()
// (the MSIX/install-type detector) inside YBt():
//   async function YBt(){return Rl()?QL||QrA||(...,"vmClient
//     (TypeScript)"...QL={vm:hji}...):null}
// Both the log line and the {vm:...} assignment now live in this
// one Rl()?...:null expression, so widening the gate covers the
// old Patch 2a + 2b at once. Do NOT patch the gate fn itself — it
// also drives the isMsix install-type detection and would mis-flag
// Linux as an MSIX install.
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
        // Find the `return FN()?` gate immediately before the log
        // string (scoped so the install-type `Rl()?"msix":...` ternary
        // isn't touched). FN is the minified isMsix detector and
        // changes between releases, so capture it dynamically.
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
// Patch 3: Socket path - use Unix domain socket on Linux
// Anchor: unique string "cowork-vm-service" in pipe path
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
// Patch 3b: VM service connect - verify the Unix socket on Linux
// 2.37337.1+ refuses to connect to the VM service in a packaged app
// unless @ant/claude-native provides connectNamedPipeSystemOwned (a
// Windows call that checks the pipe server's identity before
// connecting). The Linux stub has no such call, so every connect threw
// ERR_VM_NATIVE_VERIFY_UNAVAILABLE and the device shell stayed offline.
// The Linux equivalent of that identity check: resolve the socket's
// directory to its canonical path, then require a socket owned by this
// uid, and every directory from there up to / to be owned by this uid
// or root and not writable by others unless sticky. No other user can
// then rename or replace anything on that path (XDG_RUNTIME_DIR is
// 0700 and ours; the /tmp fallback is root-owned and sticky), so the
// check still holds when the bundle's own net.createConnection
// fallback connects to the canonical path. A missing socket still
// rejects with ENOENT, so Patch 6's daemon auto-launch runs; any other
// failure (failed check, ENOTDIR, ELOOP, ...) rejects with the
// bundle's verify error code, which skips the workspace auto-reinstall.
// Anchor: the native connectNamedPipeSystemOwned identity check and its
// plain-connect fallback, not the refusal message (which may change).
// ============================================================
{
    // Detect the Windows-only pipe identity check structurally. The
    // refusal message is not part of the shape: it can change while the
    // native connectNamedPipeSystemOwned call remains unpatched, and a
    // strict build must either patch that call or fail. The target is a
    // named function whose body assigns that API to a local, awaits it,
    // and falls back to a plain connect helper that takes its two
    // parameters. Using brace-balanced containment keeps the support
    // evaluator (which only reads typeof X.connectNamedPipeSystemOwned)
    // and any already-closed sibling out of the candidate set.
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
        // Patch 3b is the pipe-identity refusal branch: the throw after the
        // typeof <apiVar> check carries the verify error code. An unrelated
        // diagnostic object literal earlier in the body (for example a
        // debug log with {code: ...}) is not the refusal and must not
        // supply the code that suppresses the workspace auto-reinstall.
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
        patch3bStatus = 'missing';
        console.log('  WARNING: VM service identity check is ambiguous (' +
            targets.length + ' candidates); Cowork device shell stays offline');
    } else if (targets.length === 0) {
        const apiPresent = /\.\s*connectNamedPipeSystemOwned\b/.test(code) ||
            /\.\s*(?:isProcessRunning|checkServiceRunning)\s*\(/.test(code);
        if (apiPresent) {
            patch3bStatus = 'missing';
            console.log('  WARNING: Could not find VM service connect' +
                ' shape (0 candidates); Cowork device shell stays offline');
        } else {
            console.log('  VM service connect has no identity check;' +
                ' socket check skipped');
        }
    } else {
        const target = targets[0];
        if (target.body.includes('_cdd_vs_st')) {
            patch3bStatus = 'already';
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
            patch3bStatus = 'applied';
        }
    }
}

// ============================================================
// Patch 4: Bundle manifest - add empty Linux entries to files
// The linux key MUST exist to prevent TypeError when the app
// accesses files["linux"]["x64"] during cowork status checks.
// Empty arrays mean no VM files are downloaded — this is correct
// because the VM backend is non-functional on Linux (bwrap is
// the only working backend and doesn't use VM files).
// Note: [].every() returns true (vacuous truth), so iBA() reports
// that VM files are present. That makes the download() IPC
// short-circuit without fetching anything, which is the intent
// here. Patch 4b handles the downstream side-effect on
// getDownloadStatus() so the Cowork tab doesn't auto-select on
// every launch (#341).
// ============================================================
if (code.includes('case"linux":return"unix"')) {
    // 1.44121.4 ships a complete Unix VM manifest and maps Linux to it.
    // Patch 1c blocks both download entry points, so no synthetic manifest
    // entry is needed (and a files.linux entry would not be consulted).
    console.log('  Native Unix VM manifest detected;' +
        ' download blocked by Patch 1c');
} else if (!code.includes('"linux":{') && !code.includes("'linux':{") &&
    !code.includes('linux:{')) {
    const shaRe = /sha\s*:\s*"([a-f0-9]{40})"/;
    const shaMatch = code.match(shaRe);
    if (shaMatch) {
        const shaIdx = code.indexOf(shaMatch[0]);
        const afterSha = code.indexOf('files', shaIdx);
        if (afterSha !== -1 && afterSha - shaIdx < 200) {
            const filesBlock = extractBlock(code, afterSha, '{');
            if (filesBlock) {
                const filesEnd = code.indexOf(filesBlock, afterSha)
                    + filesBlock.length;
                const insertPos = filesEnd - 1;
                const linuxEntry = ',linux:{x64:[],arm64:[]}';
                code = code.substring(0, insertPos) +
                    linuxEntry + code.substring(insertPos);
                console.log('  Added empty Linux entries to' +
                    ' bundle manifest (VM download disabled)');
                patchCount++;
            }
        }
    }
    if (!code.includes('linux:{x64:')) {
        console.log('  WARNING: Could not add Linux bundle' +
            ' manifest entries');
    }
}

// ============================================================
// Patch 4b: Suppress Cowork tab auto-selection on launch (#341)
// Anchor: getDownloadStatus() method with readable enum property
//         names (.Downloading, .Ready, .NotDownloaded) — stable
//         across minifier releases.
//
// Patch 4's vacuous-truth workaround makes iBA() report that VM
// files are "ready", which is what short-circuits the download
// path. The side-effect is that getDownloadStatus() also returns
// Ready on every startup, and the remote web app treats a
// startup observation of Ready as the "download just finished"
// transition that auto-navigates to Cowork on macOS/Windows.
// Linux users hit that transition on every launch.
//
// Fix: return NotDownloaded on Linux from getDownloadStatus().
// iBA() is left alone so download() still short-circuits, and
// clicking the Cowork tab still works (the web app's setup flow
// calls download() which returns success immediately).
// ============================================================
{
    const statusRe = /getDownloadStatus\(\)\{return\s+([\w$]+\(\)\?([\w$]+)\.Downloading:[\w$]+\(\)\?\2\.Ready:\2\.NotDownloaded)\}/;
    // 5.1231+: async getDownloadStatus(){let e=await X();return
    // e!==E.NotDownloaded||...} — the enum is read from the body.
    const asyncStatusRe = /async\s+getDownloadStatus\s*\(\s*\)\s*\{(?=[^{}]{0,200}?([\w$]+)\s*\.\s*NotDownloaded)/;
    const statusMatch = code.match(statusRe);
    const asyncApplied = code.includes(
        'getDownloadStatus(){if(process.platform==="linux")return ');
    const asyncStatusMatch = statusMatch || asyncApplied ?
        null : code.match(asyncStatusRe);
    if (asyncApplied) {
        console.log('  Cowork auto-nav suppression already applied');
        alreadyCount++;
    } else if (asyncStatusMatch) {
        code = code.replace(asyncStatusRe, (whole, enumVar) =>
            'async getDownloadStatus(){if(process.platform==="linux")return ' +
            enumVar + '.NotDownloaded;');
        console.log('  Patched async getDownloadStatus to return ' +
            'NotDownloaded on Linux (suppresses auto-nav, #341)');
        patchCount++;
    } else if (statusMatch) {
        const [whole, origExpr, enumVar] = statusMatch;
        const replacement =
            'getDownloadStatus(){return process.platform==="linux"?' +
            enumVar + '.NotDownloaded:' + origExpr + '}';
        code = code.replace(whole, replacement);
        console.log('  Patched getDownloadStatus to return ' +
            'NotDownloaded on Linux (suppresses auto-nav, #341)');
        patchCount++;
    } else if (code.includes(
        'getDownloadStatus(){return process.platform==="linux"?'
    )) {
        console.log('  Cowork auto-nav suppression already applied');
        alreadyCount++;
    } else {
        console.log('  WARNING: Could not find getDownloadStatus' +
            ' pattern for auto-nav suppression (#341)');
    }
}

// ============================================================
// Patch 5: MSIX check bypass for Linux
// The fz() function checks: if(t==="win32"&&!ga()) for MSIX
// This is already gated to win32, so no change needed.
// ============================================================

// ============================================================
// Patch 6: Auto-launch service daemon on first connection attempt
// Anchor: unique string "VM service not running. The service failed to start."
//
// The retry loop only retries on ENOENT (socket missing). On Linux,
// stale sockets from a previous session give ECONNREFUSED instead,
// which causes an immediate throw with no retry or auto-launch.
//
// Fix: patch the ENOENT check to also match ECONNREFUSED on Linux,
// then inject auto-launch before the retry delay.
//
// The auto-launch uses a timestamp-based cooldown (_lastSpawn) instead
// of a one-shot boolean so the daemon can be re-spawned after it dies
// mid-session (issue #408). 10s cooldown prevents fork storms on hard
// failures while allowing recovery on the next retry iteration.
//
// stdout/stderr of the forked daemon is piped to
// ~/.config/Claude/logs/cowork_vm_daemon.log so crashes are no longer
// silent. Falls back to "ignore" if the log dir can't be opened.
//
// 2.37337.1 reshaped the anchor: the error string is now composed
// from a message const (Zk=`${twn}. The service failed to start.`
// with twn="VM service not running"), the retry loop moved after the
// template (async function xTn), and a Windows redial switch
// (zwn(await Fwn())) was added that falls through to the delay on
// Linux. patchServiceAutolaunchTemplate() below handles that shape;
// the legacy literal keeps priority when both are present.
// ============================================================
// Shared auto-launch injector for Patch 6 (legacy literal shape and
// 2.37337.1 template shape). Splices the daemon-spawn expression
// before the retry-delay await at retryAbsIdx, with the re-spawn
// cooldown attached to loopFuncName (or globalThis when the loop
// function cannot be determined).
function injectServiceAutolaunch(retryAbsIdx, loopFuncName) {
    const svcPath = process.env.SVC_PATH || 'cowork-vm-service.js';
    const spawnGuard = loopFuncName
        ? loopFuncName + '._lastSpawn'
        : 'globalThis._lastSpawn';
    // Cooldown in ms — long enough to avoid fork storms, short enough
    // that the retry loop can re-spawn after a mid-session daemon death.
    const autoLaunch =
        'process.platform==="linux"&&' +
        '(!' + spawnGuard + '||Date.now()-' + spawnGuard + '>1e4)' +
        '&&(' + spawnGuard + '=Date.now(),' +
        '(()=>{try{' +
        'const _p=require("path"),_fs=require("fs");' +
        'const _d=_p.join(process.resourcesPath,' +
        '"app.asar.unpacked","' + svcPath + '");' +
        'if(_fs.existsSync(_d)){' +
        // Open daemon log for append; fall back to ignoring stdio.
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
        'global.__coworkDaemonPid=_c.pid;_c.unref()}' +
        '}catch(_e){console.error("[cowork-autolaunch]",_e)}})()),';
    code = code.substring(0, retryAbsIdx) +
        autoLaunch + code.substring(retryAbsIdx);
    console.log('  Added service daemon auto-launch on Linux');
    patchCount++;
}

// 2.37337.1 follow-up for Patch 6 (verdict (a): anchor reshaped).
// The contiguous 'VM service not running. The service failed to
// start.' literal is gone; the message now lives in a template
// (`${twn}. The service failed to start.`) interpolated from the
// twn="VM service not running" const. The retry loop (xTn) sits
// after the template with an unchanged wrapped ENOENT check and a
// single-arg delay await (`await Hm(yTn)`), so both sub-steps reuse
// the legacy mechanism scoped forward from the template instead of
// backward from the literal. Returns true when the template anchor
// is recognised (sub-step misses WARN inside, as with legacy);
// false on anchor miss (caller WARNs).
// Escape a runtime-captured identifier for use in new RegExp().
function escapeRegExp(s) {
    return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function patchServiceAutolaunchTemplate() {
    const tmplRe = /`\$\{([\w$]+)\}\. The service failed to start\.`/;
    const tmplMatch = code.match(tmplRe);
    if (!tmplMatch) return false;
    const msgVar = tmplMatch[1];
    // Verify the interpolated var is the VM-service message const,
    // so an unrelated "...failed to start" template cannot match.
    const msgDefRe =
        new RegExp(escapeRegExp(msgVar) + '\\s*=\\s*"VM service not running"');
    if (!msgDefRe.test(code)) return false;
    const tmplIdx = tmplMatch.index;

    // Whitespace-tolerant sub-patterns, shared by raw and patched
    // forms (a later minifier may emit `twn = "..."`,
    // `for(let a=0; a<=n;...)`, `await Hm (yTn)`).
    const enoentPat = '([\\w$]+)\\s*\\.\\s*code\\s*===\\s*"ENOENT"';
    const wrappedPat = '\\(\\s*([\\w$]+)\\s+instanceof\\s+Error\\s*&&\\s*"code"\\s*in\\s+\\1\\s*\\?\\s*\\1\\s*\\.\\s*code\\s*:\\s*void\\s+0\\s*\\)\\s*===\\s*"ENOENT"';
    const delayPat = 'await\\s+([\\w$]+)\\s*\\(\\s*([\\w$]+)\\s*\\)';
    const enoentProbe = new RegExp(enoentPat);
    const wrappedProbe = new RegExp(wrappedPat);

    // Step 1 idempotency (read-only, whole file): our own prior
    // expansion already present.
    const expandedProbeRe = new RegExp(
        'process\\.platform\\s*===\\s*"linux"\\s*&&\\s*(?:[\\w$]+\\s*\\.\\s*code\\s*===\\s*"ECONNREFUSED"|\\(\\s*[\\w$]+\\s+instanceof\\s+Error\\s*&&\\s*"code"\\s*in\\s+[\\w$]+\\s*\\?\\s*[\\w$]+\\s*\\.\\s*code\\s*:\\s*void\\s+0\\s*\\)\\s*===\\s*"ECONNREFUSED")');
    const step1Done = expandedProbeRe.test(code);
    const step2Done = code.includes('cowork-autolaunch');
    if (step1Done && step2Done) {
        console.log('  ENOENT/ECONNREFUSED expansion already applied');
        alreadyCount++;
        console.log('  Service daemon auto-launch already applied');
        alreadyCount++;
        return true;
    }

    // The template is bound to a const (`Zk=`${twn}. The service
    // failed to start.``); the retry loop is the function that throws
    // it, so candidates must reference that const.
    const tmplVarM = /([\w$]+)\s*=\s*$/.exec(
        code.substring(Math.max(0, tmplIdx - 200), tmplIdx));
    if (!tmplVarM) {
        console.log('  WARNING: service-error template is not bound to' +
            ' a const — refusing to patch');
        return true;
    }
    const tmplRefRe = new RegExp(
        '(?<![\\w$.])' + escapeRegExp(tmplVarM[1]) + '(?![\\w$])');

    // Locate the retry function among the `async function`s after the
    // template (bounded scan: 5 candidates within 8000 chars): its
    // brace-matched body must reference the template const AND hold
    // an ENOENT check, and exactly one candidate may qualify — so a
    // later function with its own ENOENT/for/delay/Error shape can
    // never be chosen when the real retry loop changes. extractBlock()
    // confines every later search to the chosen body.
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
        if (enoentProbe.test(body) || wrappedProbe.test(body)) {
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
    // First `{` after the function start is the body open (the
    // two-arg minified signature holds no braces); every absolute
    // index below derives from it.
    const bodyStart = code.indexOf('{', fnStart);

    // Structural verification inside the body: exactly one ENOENT
    // check, exactly one single-arg delay trailing it, a retry
    // for-loop, and a throw..Error(..). Anything else WARNs and
    // skips WITHOUT writing.
    const plainHits = fnBody.match(new RegExp(enoentPat, 'g')) || [];
    const wrappedHits = fnBody.match(new RegExp(wrappedPat, 'g')) || [];
    const delayHits = fnBody.match(new RegExp(delayPat, 'g')) || [];
    const delayRel = new RegExp(delayPat).exec(fnBody);
    const enoentRel =
        new RegExp(enoentPat).exec(fnBody) ||
        new RegExp(wrappedPat).exec(fnBody);
    if (plainHits.length + wrappedHits.length !== 1 ||
        delayHits.length !== 1 || !delayRel || !enoentRel ||
        delayRel.index < enoentRel.index ||
        !/for\s*\(/.test(fnBody) ||
        !/throw\b[\s\S]{0,120}?\bError\s*\(/.test(fnBody)) {
        console.log('  WARNING: VM retry function shape not verified' +
            ' (unique trailing delay + ENOENT check + throw..Error' +
            ' required) — refusing to patch');
        return true;
    }

    // Step 1: expand the ENOENT check (scoped to the verified body).
    if (step1Done) {
        console.log('  ENOENT/ECONNREFUSED expansion already applied');
        alreadyCount++;
    } else if (wrappedHits.length === 1) {
        const wm = new RegExp(wrappedPat).exec(fnBody);
        const enoentStr = wm[0];
        const errVar = wm[1];
        const enoentAbsIdx = bodyStart + wm.index;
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
    } else {
        const pm = new RegExp(enoentPat).exec(fnBody);
        const enoentStr = pm[0];
        const errVar = pm[1];
        const enoentAbsIdx = bodyStart + pm.index;
        // Replace: VAR.code==="ENOENT"
        // With:    (VAR.code==="ENOENT"||process.platform==="linux"&&VAR.code==="ECONNREFUSED")
        const expanded =
            '(' + enoentStr +
            '||process.platform==="linux"&&' + errVar + '.code==="ECONNREFUSED")';
        code = code.substring(0, enoentAbsIdx) +
            expanded +
            code.substring(enoentAbsIdx + enoentStr.length);
        console.log('  Expanded ENOENT check to include ECONNREFUSED on Linux');
        patchCount++;
    }

    // Step 2: inject auto-launch before the retry delay.
    if (step2Done) {
        console.log('  Service daemon auto-launch already applied');
        alreadyCount++;
    } else {
        // Re-extract the body: step 1 shifted indices, while the
        // function start precedes any edit.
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

const serviceErrorStr = 'VM service not running. The service failed to start.';
const serviceErrorIdx = code.lastIndexOf(serviceErrorStr);
if (serviceErrorIdx !== -1) {
    // Step 1: Find the ENOENT check and expand it to include ECONNREFUSED
    // Pattern: VAR.code==="ENOENT"
    // Search backwards from the error string to find it
    if (/process\.platform==="linux"&&(?:[\w$]+\.code|\([\w$]+ instanceof Error&&"code"in [\w$]+\?[\w$]+\.code:void 0\))==="ECONNREFUSED"/.test(code)) {
        console.log('  ENOENT/ECONNREFUSED expansion already applied');
        alreadyCount++;
    } else {
        const searchStart = Math.max(0, serviceErrorIdx - 300);
        const beforeRegion = code.substring(searchStart, serviceErrorIdx);
        const enoentRe = /([\w$]+)\.code\s*===\s*"ENOENT"/g;
        let enoentMatch;
        let lastEnoent = null;
        while ((enoentMatch = enoentRe.exec(beforeRegion)) !== null) {
            lastEnoent = enoentMatch;
        }
        // Newer bundles wrap the error code read in an instanceof guard:
        //   (VAR instanceof Error&&"code"in VAR?VAR.code:void 0)==="ENOENT"
        const wrappedCodeRe =
            /(\(([\w$]+) instanceof Error&&"code"in \2\?\2\.code:void 0\)==="ENOENT")/g;
        let wrappedMatch, lastWrapped = null;
        while ((wrappedMatch = wrappedCodeRe.exec(beforeRegion)) !== null) {
            lastWrapped = wrappedMatch;
        }
        if (lastEnoent) {
            const enoentStr = lastEnoent[0];
            const errVar = lastEnoent[1];
            const enoentAbsIdx = searchStart + lastEnoent.index;
            // Replace: VAR.code==="ENOENT"
            // With:    (VAR.code==="ENOENT"||process.platform==="linux"&&VAR.code==="ECONNREFUSED")
            const expanded =
                '(' + enoentStr +
                '||process.platform==="linux"&&' + errVar + '.code==="ECONNREFUSED")';
            code = code.substring(0, enoentAbsIdx) +
                expanded +
                code.substring(enoentAbsIdx + enoentStr.length);
            console.log('  Expanded ENOENT check to include ECONNREFUSED on Linux');
            patchCount++;
        } else if (lastWrapped) {
            const enoentStr = lastWrapped[1];
            const errVar = lastWrapped[2];
            const enoentAbsIdx = searchStart + lastWrapped.index;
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
        } else {
            console.log('  WARNING: Could not find ENOENT check for ECONNREFUSED expansion');
        }
    }

    // Step 2: Inject auto-launch before the retry delay
    if (code.includes('cowork-autolaunch')) {
        console.log('  Service daemon auto-launch already applied');
        alreadyCount++;
    } else {
        // Re-find serviceErrorStr since indices shifted after step 1
        const newServiceErrorIdx = code.lastIndexOf(serviceErrorStr);
        const searchEnd = Math.min(code.length, newServiceErrorIdx + 300);
        const searchRegion = code.substring(newServiceErrorIdx, searchEnd);
        // Upstream 1.13576+ replaced the inline retry delay
        // `await new Promise(r=>setTimeout(r,N))` with a helper call
        // `await dn(Eji)`. Match the single-arg awaited delay call
        // (two-arg awaits like `await Cji(A,e)` won't match).
        const retryMatch = searchRegion.match(
            /await [\w$]+\([\w$]+\)/
        );
        if (retryMatch) {
            const retryStr = retryMatch[0];
            const retryOffset = searchRegion.indexOf(retryStr);
            const retryAbsIdx = newServiceErrorIdx + retryOffset;
            // Inject auto-launch before the retry delay (mechanism lives
            // in injectServiceAutolaunch(); the service script is in
            // app.asar.unpacked/ — child_process cannot execute scripts
            // from inside an asar — and uses fork() instead of spawn()
            // because process.execPath in Electron is the Electron
            // binary, so spawn would trigger "file open" handling
            // instead of executing the script as Node.js).
            // Extract the enclosing function name (Ma or whatever it's
            // minified to) so the dedup guard attaches to it
            const funcSearchStart = Math.max(0, newServiceErrorIdx - 2000);
            const funcRegion = code.substring(funcSearchStart, newServiceErrorIdx);
            // The function is defined as: async function NAME(t,e){...for(let r=0;r<=LIMIT;r++)
            const funcNameRe = /async function ([$\w]+)\s*\(\s*[$\w]+\s*,\s*[$\w]+\s*\)\s*\{[\s\S]*?for\s*\(\s*let/g;
            let funcMatch;
            let retryFuncName = null;
            while ((funcMatch = funcNameRe.exec(funcRegion)) !== null) {
                retryFuncName = funcMatch[1];
            }
            injectServiceAutolaunch(retryAbsIdx, retryFuncName);
        } else {
            console.log('  WARNING: Could not find retry delay for auto-launch patch');
        }
    }
} else if (!patchServiceAutolaunchTemplate()) {
    console.log('  WARNING: Could not find VM service error string for auto-launch');
}

// ============================================================
// Patch 6b: Extend auto-reinstall delete list (issue #408)
// Anchor (legacy): const NAME=["rootfs.img",...] — the module-level
// array driving the reinstall-files cleanup in _ue()/deleteVMBundle().
// Anchor (1.44121.4+/2.37337.1): the dynamic {file,origin} list built
// from the version manifest —
//   function dXr(){let e=aJ().map((e=>({file:e.name,
//     origin:`.${e.name}.origin`})));
//     return(process.platform==="darwin"||
//       process.platform==="linux")&&e.push({file:CYr}),e}
// 18.35363.2 appends further platform-guarded pushes after the
// efivars one (`,process.platform==="win32"&&e.push({file:dyc})`);
// the trailing-push group of dynListRe accepts optional
// `process.platform==="x"&&` / `(a||b)&&` guards in front of
// `LIST.push(...)` and injects our two entries just before the final
// `,LIST}` (the guarded win32 push stays untouched).
// (aJ()=manifest files for the platform, CYr="efivars.fd"; fXr()
// deletes each entry's file+origin but still preserves
// sessiondata.img and the per-file compressed cache `${name}.zst`).
//
// Upstream preserves sessiondata.img and rootfs.img.zst across
// auto-reinstall to avoid re-download. On 1.2773.0, preserving
// them puts the daemon into an unstartable state that persists
// across app restarts and OS reboots. The #408 failure mode is
// still structurally present (fXr() preserves both; the bundle-present
// probe oXr() treats a stray sessiondata.img as bundle evidence),
// so the dynamic list gets the same two entries: sessiondata.img
// mirrors the origin-less CYr push (it is not manifest-tracked),
// rootfs.img.zst carries its `.zst.origin` marker (Gq). Trade-off:
// next startup re-downloads/re-extracts these files. This only runs
// on the auto-reinstall path (already in a failed state), so biasing
// toward recovery over re-download avoidance is correct.
// ============================================================
// The dynamic list function and its pushes are shared with the strict
// check below. An entry counts only as an unguarded `,LIST.push(...)`:
// a platform-guarded push (e.g. `process.platform==="win32"&&`) never
// runs on Linux, so it must not be taken as "already deletes it".
const reinstallDynListRe = /function\s+([\w$]+)\s*\(\s*\)\s*\{\s*let\s+([\w$]+)\s*=\s*([\w$]+)\s*\(\s*\)\s*\.\s*map\s*\(\s*\(\s*([\w$]+)\s*=>\s*\(\s*\{\s*file\s*:\s*\4\s*\.\s*name\s*,\s*origin\s*:\s*`\.\$\{\s*\4\s*\.\s*name\s*\}\.origin`\s*\}\s*\)\s*\)\s*\)\s*;\s*return\s*\(\s*process\.platform\s*===\s*"darwin"\s*\|\|\s*process\.platform\s*===\s*"linux"\s*\)\s*&&\s*\2\s*\.\s*push\s*\(\s*\{\s*file\s*:\s*([\w$]+)\s*\}\s*\)((?:\s*,\s*(?:(?:process\s*\.\s*platform\s*===\s*"[\w]+"|\(\s*process\s*\.\s*platform\s*===\s*"[\w]+"(?:\s*\|\|\s*process\s*\.\s*platform\s*===\s*"[\w]+")*\s*\))\s*&&\s*)?\2\s*\.\s*push\s*\([^)]*\))*)\s*,\s*\2\s*\}/;
const reinstallSessionPush = 'file\\s*:\\s*"sessiondata\\.img"';
const reinstallZstPush = 'file\\s*:\\s*"rootfs\\.img\\.zst"\\s*,\\s*' +
    'origin\\s*:\\s*"\\.rootfs\\.img\\.zst\\.origin"';
function reinstallPushRe(listVar, entry) {
    return new RegExp('[,;{]\\s*' + escapeRegExp(listVar) +
        '\\s*\\.\\s*push\\s*\\(\\s*\\{\\s*' + entry + '\\s*\\}\\s*\\)');
}
{
    const reinstallArrRe = /const ([\w$]+)=\[("rootfs\.img"[^\]]*)\];/;
    const arrMatch = code.match(reinstallArrRe);
    if (arrMatch) {
        const [whole, name, contents] = arrMatch;
        const additions = [];
        if (!contents.includes('"sessiondata.img"')) {
            additions.push('"sessiondata.img"');
        }
        if (!contents.includes('"rootfs.img.zst"')) {
            additions.push('"rootfs.img.zst"');
        }
        if (additions.length) {
            const newContents = contents + ',' + additions.join(',');
            code = code.replace(
                whole,
                'const ' + name + '=[' + newContents + '];'
            );
            console.log('  Added VM images to reinstall delete list');
            patchCount++;
        } else {
            console.log('  Reinstall delete list already includes VM images');
            alreadyCount++;
        }
    } else {
        const dynListRe = reinstallDynListRe;
        const dynMatch = code.match(dynListRe);
        if (!dynMatch) {
            console.log('  WARNING: Could not find reinstall file list array');
        } else {
            // Inspect the target list function itself (not the whole
            // file): an unrelated sessiondata push elsewhere must not
            // mask a missing entry here, and a partial application
            // must add only what is missing.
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
                    console.log('  Added VM images to reinstall delete list' +
                        ' (dynamic manifest shape)');
                    patchCount++;
                }
            }
        }
    }
}

// ============================================================
// Patch 7: Skip Windows-specific smol-bin.vhdx copy on Linux
// The code already checks: if(process.platform==="win32")
// No change needed - win32-gated code is skipped on Linux.
// ============================================================

// ============================================================
// Patch 8: VM download tmpdir fix for Linux
// On Linux, os.tmpdir() returns /tmp which is often a small
// tmpfs (3-4GB). The VM rootfs download decompresses to ~9GB,
// causing ENOSPC. Patch to use the bundle directory (on real
// disk) instead of tmpfs for the download temp files.
// Anchor (legacy): unique string "wvm-" in mkdtemp call, in
// member-call (FS.mkdtemp(PATH.join(OS.tmpdir(),"wvm-"))) or
// imported-call ((0,FS.mkdtemp)((0,PATH.join)((0,OS.tmpdir)(),"wvm-"))
// shapes, whitespace- and quote-tolerant.
// Strategy: find the bundle dir variable from nearby mkdir(),
// then replace tmpdir() with that variable in the mkdtemp call.
//
// 1.44121.4+/2.37337.1 stage VM downloads inside the bundle
// directory, so the /tmp-tmpfs ENOSPC failure mode is gone by
// construction (verdict (b): sub-patch no longer needed) — but the
// INFO is only emitted when the bundle-local path is structurally
// confirmed, not merely when the markers exist:
//   - staged names via join(bundleDir, `${F.name}.zst.${S}${SUF}`)
//     (a tmpdir() call cannot occupy the bare-identifier bundle-dir
//     slot), with SUF a dotted string const (".partial")
//   - the ".wvm-tmp-" temp const feeds the sweep classifier
//     (x.startsWith(TMP)) that reaps leftovers from the bundle dir
//   - the [Bundle:sweep] log is present
//   - no tmpdir() call sits within 1500 chars of any
//     [downloadVM]/[Bundle:sweep] anchor
// Together with the absence of any tmpdir()+wvm- mkdtemp above, this
// proves staging never touches os.tmpdir(). Anything less WARNs.
// ============================================================
{
    // Find: MKDTEMP(PATH.join(OS.tmpdir(), "wvm-")) or the
    // imported-call variants. The bundle dir var is used in
    // mkdir(VAR, ...) just before.
    const mkdtempRe = /([\w$]+)\.\s*mkdtemp\(\s*([\w$]+)\.\s*join\(\s*([\w$]+)\.\s*tmpdir\(\s*\)\s*,\s*["'`]wvm-["'`]\s*\)\s*\)/;
    const mkdtempMatch = code.match(mkdtempRe);
    const mkdtempImpRe = /\(0\s*,\s*([\w$]+)\.\s*mkdtemp\s*\)\s*\(\s*(?:\(0\s*,\s*)?([\w$]+)\.\s*join\s*\)?\s*\(\s*(?:\(0\s*,\s*)?([\w$]+)\.\s*tmpdir\s*\)?\s*\(\s*\)\s*,\s*["'`]wvm-["'`]\s*\)/;
    const mkdtempImpMatch = mkdtempImpRe.test(code) ?
        code.match(mkdtempImpRe) : null;
    if (mkdtempMatch) {
        const [fullMatch, fsVar, pathVar, osVar] = mkdtempMatch;
        // Find the bundle dir variable: mkdir(VAR, { recursive before wvm-
        const mkdtempIdx = code.indexOf(fullMatch);
        const searchStart = Math.max(0, mkdtempIdx - 2000);
        const before = code.substring(searchStart, mkdtempIdx);
        // Look for: mkdir(VARNAME, { recursive
        const mkdirRe = /([\w$]+)\.mkdir\(\s*([\w$]+)\s*,\s*\{\s*recursive/g;
        let bundleVar = null;
        let lastMkdir;
        while ((lastMkdir = mkdirRe.exec(before)) !== null) {
            bundleVar = lastMkdir[2];
        }
        if (bundleVar) {
            // Replace os.tmpdir() with the bundle dir variable
            // On Linux, use the bundle dir; on other platforms keep tmpdir
            const replacement =
                `${fsVar}.mkdtemp(${pathVar}.join(` +
                `process.platform==="linux"?${bundleVar}:${osVar}.tmpdir(),` +
                `"wvm-"))`;
            code = code.substring(0, mkdtempIdx) + replacement +
                code.substring(mkdtempIdx + fullMatch.length);
            console.log('  Patched VM download temp dir to use bundle path on Linux');
            patchCount++;
        } else {
            console.log('  WARNING: Could not find bundle dir variable for tmpdir patch');
        }
    } else if (mkdtempImpMatch) {
        const impSpan = mkdtempImpMatch[0];
        const osVar = mkdtempImpMatch[3];
        const impIdx = code.indexOf(impSpan);
        // Find the bundle dir variable: mkdir(VAR, { recursive before wvm-
        const searchStart = Math.max(0, impIdx - 2000);
        const before = code.substring(searchStart, impIdx);
        // Look for: mkdir(VARNAME, { recursive
        const mkdirRe = /([\w$]+)\.mkdir\(\s*([\w$]+)\s*,\s*\{\s*recursive/g;
        let bundleVar = null;
        let lastMkdir;
        while ((lastMkdir = mkdirRe.exec(before)) !== null) {
            bundleVar = lastMkdir[2];
        }
        if (!bundleVar) {
            console.log('  WARNING: Could not find bundle dir variable for tmpdir patch');
        } else {
            const tmpCallRe = new RegExp(
                '(?:\\(0\\s*,\\s*)?' + escapeRegExp(osVar) +
                '\\s*\\.\\s*tmpdir\\s*\\)?\\s*\\(\\s*\\)');
            const tmpM = impSpan.match(tmpCallRe);
            if (!tmpM) {
                console.log('  WARNING: Could not parse tmpdir call' +
                    ' for tmpdir patch');
            } else {
                // Callback form: bundleVar is a captured identifier
                // and may contain `$`, which a replacement string
                // would reinterpret (`$$` -> `$`).
                const tmpReplacement = '(process.platform==="linux"?' +
                    bundleVar + ':' + tmpM[0] + ')';
                const patchedSpan = impSpan.replace(tmpCallRe,
                    () => tmpReplacement);
                code = code.substring(0, impIdx) + patchedSpan +
                    code.substring(impIdx + impSpan.length);
                console.log('  Patched VM download temp dir to use bundle path on Linux');
                patchCount++;
            }
        }
    } else {
        // INFO only when the bundle-local staging path is structurally
        // confirmed (see header): temp const feeding the sweep
        // classifier, a bundle-dir-joined staged-name construction,
        // the sweep log, and no tmpdir() near the download anchors.
        // Anything less WARNs — markers alone never suffice.
        let bundleStaged = false;
        // tmpdir() in both the member and the imported-call form
        // (`os.tmpdir()` / `(0,os.tmpdir)()`).
        const tmpdirCallRe = /\.\s*tmpdir\s*\)?\s*\(\s*\)/;
        const tmpConstM = code.match(/([\w$]+)\s*=\s*"\.wvm-tmp-"/);
        if (tmpConstM) {
            const sweepRe = new RegExp('\\.\\s*startsWith\\(\\s*' +
                escapeRegExp(tmpConstM[1]) + '\\s*\\)');
            // Staged-name helper: function H(D,X){...return
            // JOIN(D,`${X.name}.zst.${..}${SUF}`)} — the staging dir is
            // the helper's first parameter, so its origin is decided at
            // the call site, not here.
            const stageRe =
                /function\s+([\w$]+)\s*\(\s*([\w$]+)\s*,\s*[\w$]+\s*\)\s*\{[^{}]{0,200}?(?:\(0\s*,\s*)?[\w$]+\s*\.\s*join\s*\)?\s*\(\s*\2\s*,\s*`\$\{\s*[\w$]+\s*\.\s*name\s*\}\.zst\.\$\{\s*[\w$]+\s*\}\$\{\s*([\w$]+)\s*\}`\s*\)/;
            const stageM = code.match(stageRe);
            if (sweepRe.test(code) && stageM &&
                code.includes('[Bundle:sweep]') &&
                new RegExp(escapeRegExp(stageM[3]) + '\\s*=\\s*"\\.')
                    .test(code)) {
                // Download call sites: H(V, ...) where the installed
                // image's origin file is built from the same V just
                // before (JOIN(V,`.${name}.origin`)), i.e. staging sits
                // next to the installed images. V's first assignment in
                // the enclosing async function must be found and must
                // not involve tmpdir(), and that function must not call
                // tmpdir() up to the site; otherwise V's origin is
                // unproven and the result is a WARNING.
                // The helper's own definition is not a call site. A call
                // used only as basename(H(...)) yields a file name and
                // stages nothing; any other call without the origin
                // proof counts as an unproven site.
                const callRe = new RegExp('(?<![\\w$.]|function\\s+)' +
                    escapeRegExp(stageM[1]) +
                    '\\s*\\(\\s*([\\w$]+)\\s*,', 'g');
                // A call stages a file only when its directory argument
                // is traceable to a bundle assignment with no tmpdir()
                // in scope, and the installed image's origin file is
                // built from that same directory just before the call.
                const proveSite = (callIdx, argVar) => {
                    const v = escapeRegExp(argVar);
                    const pre = code.substring(
                        Math.max(0, callIdx - 400), callIdx);
                    const originRe = new RegExp('join\\s*\\)?\\s*\\(\\s*' +
                        v + '\\s*,\\s*`\\.\\$\\{[^`]*\\}\\.origin`');
                    if (!originRe.test(pre)) return false;
                    const head = code.substring(
                        Math.max(0, callIdx - 8000), callIdx);
                    const fnRe2 = /async\s+function\s+[\w$]+\s*\([^)]*\)\s*\{/g;
                    let fm2, fnHead = -1;
                    while ((fm2 = fnRe2.exec(head)) !== null) {
                        fnHead = fm2.index;
                    }
                    if (fnHead < 0) return false;
                    const scope = head.substring(fnHead);
                    const assignM = new RegExp('(?<![\\w$.])' + v +
                        '\\s*=(?![=>])\\s*([^,;]{1,200})').exec(scope);
                    return !!assignM && !tmpdirCallRe.test(assignM[1]) &&
                        !tmpdirCallRe.test(scope);
                };
                let sites = 0, proven = 0, cm;
                while ((cm = callRe.exec(code)) !== null) {
                    const pre = code.substring(
                        Math.max(0, cm.index - 400), cm.index);
                    if (/basename\s*\(\s*$/.test(pre)) continue;
                    // A single-wrapper helper (7.37095.0:
                    // fuo(e,t){return duo(e,t).replace(...)}) forwards
                    // to the staged-name helper. Its basename()-only
                    // callers stage nothing, exactly like a direct
                    // basename() call; its other callers are the real
                    // staging sites, so the proof moves to those calls
                    // instead of being skipped or weakened.
                    const defHead = code.substring(
                        Math.max(0, cm.index - 300), cm.index);
                    const wrapperM = /function\s+([\w$]+)\s*\([^)]*\)\s*\{[^{}]*$/
                        .exec(defHead);
                    if (wrapperM) {
                        const wrapperCallRe = new RegExp(
                            '(?<![\\w$.])' + escapeRegExp(wrapperM[1]) +
                            '\\s*\\(', 'g');
                        let wm2, wrapperCalls = 0, onlyBasename = true;
                        const wrapperSites = [];
                        while ((wm2 = wrapperCallRe.exec(code)) !== null) {
                            const wPre = code.substring(
                                Math.max(0, wm2.index - 40), wm2.index);
                            if (/function\s*$/.test(wPre)) continue;
                            wrapperCalls++;
                            if (/basename\s*\(\s*$/.test(wPre)) continue;
                            onlyBasename = false;
                            const argM = /[\w$]+\s*\(\s*([\w$]+)\s*,/.exec(
                                code.substring(wm2.index, wm2.index + 80));
                            wrapperSites.push(argM
                                ? { idx: wm2.index, arg: argM[1] }
                                : null);
                        }
                        if (wrapperCalls > 0 && onlyBasename) continue;
                        if (wrapperCalls > 0 && wrapperSites.length > 0 &&
                            wrapperSites.every((ws) => ws &&
                                proveSite(ws.idx, ws.arg))) {
                            sites += wrapperSites.length;
                            proven += wrapperSites.length;
                            continue;
                        }
                    }
                    sites++;
                    if (proveSite(cm.index, cm[1])) proven++;
                }
                bundleStaged = sites > 0 && proven === sites;
                if (bundleStaged) {
                    const nearRe = /\[downloadVM\]|\[Bundle:sweep\]/g;
                    let am;
                    while ((am = nearRe.exec(code)) !== null) {
                        const winStart = Math.max(0, am.index - 1500);
                        const win = code.substring(
                            winStart, am.index + 1500);
                        if (tmpdirCallRe.test(win)) {
                            bundleStaged = false;
                            break;
                        }
                    }
                }
            }
        }
        if (bundleStaged) {
            console.log('  INFO: VM download staging is bundle-local' +
                ' (.wvm-tmp-); tmpdir patch not needed');
        } else {
            console.log('  WARNING: Could not find mkdtemp("wvm-") for tmpdir patch');
        }
    }
}

// ============================================================
// Patch 9: Copy smol-bin VHDX on Linux
// The win32 block copies smol-bin then calls _.configure()
// (Windows HCS setup) which causes "Request timed out" on
// Linux (#315). Inject a separate Linux block after the win32
// block that only does the smol-bin copy.
// Variable names are extracted dynamically from the win32 block
// since minified names change between releases (#344).
// ============================================================
{
    // Idempotency: key on the fork's OWN injected log ("…to bundle
    // (Linux)"), NOT the generic "[VM:start] Copying smol-bin" string
    // — upstream now ships its own (win32-gated) smol-bin copy that
    // emits the latter, which would falsely report "already present".
    if (code.includes('.vhdx to bundle (Linux)')) {
        console.log('  Linux smol-bin copy block already present');
        alreadyCount++;
    } else {
        const anchor = '"[VM:start] Windows VM service configured"';
        const anchorIdx = code.indexOf(anchor);
        if (anchorIdx !== -1) {
            // 1.44121.4 wraps imported fs/path/stream functions as
            // (0,module.method)(...) and uses a secure destination writer.
            // Reuse the exact upstream copy statements instead of trying to
            // reconstruct those call shapes from individual variable names.
            // 20.3155.1 logs only the result of the copy, so the startup
            // step name set right before it is the anchor there.
            const copyAnchor = '[VM:start] Copying smol-bin.';
            let copyIdx = code.lastIndexOf(copyAnchor, anchorIdx);
            if (copyIdx === -1) {
                copyIdx = code.lastIndexOf('"copy_smol_bin"', anchorIdx);
            }
            const winCondition = code.lastIndexOf(
                'process.platform==="win32"){', copyIdx);
            const winIfStart = winCondition === -1
                ? -1
                : code.lastIndexOf('if(', winCondition);
            // Start parsing at the platform condition. The latest enclosing
            // if() logs a template literal before that condition, whose
            // template braces would otherwise be mistaken for the block open.
            const winBlock = winIfStart === -1
                ? null
                : extractBlock(code, winCondition, '{');
            let modernCopyApplied = false;
            if (copyIdx !== -1 && winBlock &&
                winCondition - winIfStart < 250) {
                const blockStart = code.indexOf(winBlock, winCondition);
                const copyOffset = copyIdx - blockStart;
                const declStart = winBlock.lastIndexOf('let ', copyOffset);
                const configureMatch = winBlock.substring(copyOffset).match(
                    /[$\w]+\.configure&&/);
                const configureStart = configureMatch
                    ? copyOffset + configureMatch.index
                    : -1;
                // The copy statement ends where the smol-bin if/else
                // ends, NOT at the first `X.configure&&`: 18.35363.2
                // puts `D6="post_download_setup",await C,` between the
                // `else Q.warn(...not found at ...);` tail and
                // `S.configure&&(...)`, and copying that comma
                // expression into the Linux block yields `await C,}`
                // (SyntaxError).
                //   legacy : let ..;if(COND){...}                (no else)
                //   18.x   : let ..;if(COND){...}else Q.warn(`..`);
                let copyEnd = -1;
                const ifStart = winBlock.lastIndexOf('if(', copyOffset);
                if (declStart !== -1 && ifStart > declStart) {
                    const cond = extractBlock(winBlock, ifStart, '(');
                    const condEnd = cond === null
                        ? -1
                        : winBlock.indexOf(cond, ifStart) + cond.length;
                    if (condEnd !== -1 && winBlock[condEnd] === '{') {
                        const ifBody = extractBlock(winBlock, condEnd, '{');
                        copyEnd = ifBody === null
                            ? -1
                            : condEnd + ifBody.length;
                        const elseMatch = copyEnd === -1
                            ? null
                            : winBlock.substring(copyEnd)
                                .match(/^\s*else\b\s*/);
                        if (elseMatch) {
                            const elseStart = copyEnd + elseMatch[0].length;
                            // else-branch is either a { } block or a
                            // single call statement `f(...)` ended by ';'
                            const elseOpen = winBlock[elseStart] === '{'
                                ? '{'
                                : '(';
                            const elseBody = extractBlock(
                                winBlock, elseStart, elseOpen);
                            if (elseBody === null) {
                                copyEnd = -1;
                            } else {
                                const bodyStart = winBlock.indexOf(
                                    elseBody, elseStart);
                                copyEnd = bodyStart + elseBody.length;
                                // A single-call else must start with a plain
                                // callee chain (`Q.warn`); otherwise the
                                // search for '(' could skip over `;` into
                                // later statements, so fail closed.
                                const callee = winBlock.substring(
                                    elseStart, bodyStart);
                                if (elseOpen === '(' &&
                                    !/^[$\w]+(?:\s*\.\s*[$\w]+)*\s*$/
                                        .test(callee)) {
                                    copyEnd = -1;
                                } else if (winBlock[copyEnd] === ';') {
                                    copyEnd++;
                                } else if (elseOpen === '(' &&
                                    winBlock[copyEnd] !== '}') {
                                    copyEnd = -1;
                                }
                            }
                        }
                    }
                }
                if (declStart !== -1 && copyEnd !== -1 &&
                    copyEnd <= configureStart &&
                    winBlock.substring(declStart, copyEnd)
                        .includes('(0,')) {
                    let copyCode = winBlock.substring(declStart, copyEnd);
                    copyCode = copyCode.includes(copyAnchor)
                        ? copyCode.replace(
                            /\.vhdx to bundle(?: if it differs)?:/,
                            '.vhdx to bundle (Linux):')
                        : copyCode.replace(
                            /\[VM:start\] (smol-bin\.\$\{[$\w]+\}\.vhdx):/,
                            '[VM:start] Copying $1 to bundle (Linux):');
                    // The rewritten log is what a second run looks for, so
                    // a copy without it must not be inserted.
                    if (copyCode.includes('.vhdx to bundle (Linux):')) {
                        const linuxBlock =
                            'if(process.platform==="linux"){' + copyCode + '}';
                        const insertPos = blockStart + winBlock.length;
                        code = code.substring(0, insertPos) + linuxBlock +
                            code.substring(insertPos);
                        console.log('  Reused upstream smol-bin copy block' +
                            ' on Linux (modern imported-call shape)');
                        patchCount++;
                        modernCopyApplied = true;
                    }
                }
            }

            // Find the "}" closing the win32 if-block after the anchor
            const closingBrace = code.indexOf('}', anchorIdx + anchor.length);
            if (!modernCopyApplied && closingBrace !== -1) {
                // Extract minified variable names from the win32 block
                // Search backwards from anchor to find the win32 block
                const regionStart = Math.max(0, anchorIdx - 1000);
                const region = code.substring(regionStart, anchorIdx);

                // JS identifier may start with $, _, or letter; \w doesn't
                // match $ so use [$\w]+ to capture vars like `$e` (Claude
                // >= 1.3109.0 uses $e for the fs module to avoid collision
                // with the parameter `e`). See issue #418.
                // path var: VAR.join(process.resourcesPath,
                const pathMatch = region.match(
                    /([$\w]+)\.join\(\s*process\.resourcesPath\s*,/
                );
                // fs var: VAR.existsSync(
                const fsMatch = region.match(/([$\w]+)\.existsSync\(/);
                // logger var: VAR.info("[VM:start]
                const logMatch = region.match(
                    /([$\w]+)\.info\(\s*[`"]\[VM:start\]/
                );
                // stream/pipeline var: VAR.pipeline(
                const streamMatch = region.match(/([$\w]+)\.pipeline\(/);
                // arch function: const VAR=FUNC(), used in smol-bin
                const archMatch = region.match(
                    /const\s+([$\w]+)\s*=\s*([$\w]+)\(\)\s*,\s*[$\w]+\s*=\s*[$\w]+\.join/
                );
                // bundlePath var: PATH.join(VAR,"smol-bin.vhdx")
                const bundleMatch = region.match(
                    /\.join\(\s*([$\w]+)\s*,\s*"smol-bin\.vhdx"\s*\)/
                );

                if (pathMatch && fsMatch && logMatch &&
                    streamMatch && archMatch && bundleMatch) {
                    const pathVar = pathMatch[1];
                    const fsVar = fsMatch[1];
                    const logVar = logMatch[1];
                    const streamVar = streamMatch[1];
                    const archFunc = archMatch[2];
                    const bundleVar = bundleMatch[1];

                    const linuxBlock =
                        'if(process.platform==="linux"){' +
                        'const _la=' + archFunc + '(),' +
                        '_ls=' + pathVar + '.join(process.resourcesPath,' +
                            '`smol-bin.${_la}.vhdx`),' +
                        '_ld=' + pathVar + '.join(' + bundleVar +
                            ',"smol-bin.vhdx");' +
                        fsVar + '.existsSync(_ls)?' +
                        '(' + logVar + '.info(' +
                            '`[VM:start] Copying smol-bin.${_la}' +
                            '.vhdx to bundle (Linux)`),' +
                        'await ' + streamVar + '.pipeline(' +
                            fsVar + '.createReadStream(_ls),' +
                            fsVar + '.createWriteStream(_ld)),' +
                        logVar + '.info(' +
                            '`[VM:start] smol-bin.${_la}' +
                            '.vhdx copied successfully`))' +
                        ':' + logVar + '.warn(' +
                            '`[VM:start] smol-bin.${_la}' +
                            '.vhdx not found at ${_ls}`)' +
                        '}';
                    // Defensive: if a future upstream emits its own
                    // if(process.platform==="linux"){...} block right
                    // after the win32 close brace, strip it before
                    // injecting our correctly-wired linuxBlock so we
                    // don't end up with two competing blocks.
                    const insertPos = closingBrace + 1;
                    let stripUntil = insertPos;
                    const afterWin32 = code.substring(insertPos);
                    const upstreamRe = /^\s*if\s*\(\s*process\.platform\s*===\s*"linux"\s*\)\s*\{/;
                    const upstreamMatch = afterWin32.match(upstreamRe);
                    if (upstreamMatch) {
                        const matchEnd = insertPos + upstreamMatch[0].length;
                        let depth = 1, pos = matchEnd;
                        while (depth > 0 && pos < code.length) {
                            if (code[pos] === '{') depth++;
                            else if (code[pos] === '}') depth--;
                            pos++;
                        }
                        if (depth === 0) {
                            stripUntil = pos;
                            console.log('  Stripped pre-existing upstream Linux block');
                        } else {
                            console.log('  WARNING: Upstream Linux block found but braces unbalanced; not stripping');
                        }
                    }
                    code = code.substring(0, insertPos) +
                        linuxBlock +
                        code.substring(stripUntil);
                    console.log('  Injected Linux smol-bin copy block (skips _.configure)');
                    console.log(`    vars: path=${pathVar} fs=${fsVar} log=${logVar} stream=${streamVar} arch=${archFunc} bundle=${bundleVar}`);
                    patchCount++;
                } else {
                    const missing = [];
                    if (!pathMatch) missing.push('path');
                    if (!fsMatch) missing.push('fs');
                    if (!logMatch) missing.push('logger');
                    if (!streamMatch) missing.push('stream');
                    if (!archMatch) missing.push('arch');
                    if (!bundleMatch) missing.push('bundlePath');
                    console.log(`  WARNING: Could not extract minified variable(s): ${missing.join(', ')}`);
                }
            } else if (!modernCopyApplied) {
                console.log('  WARNING: Could not find closing brace after Windows VM service anchor');
            }
        } else {
            console.log('  WARNING: Could not find Windows VM service anchor for smol-bin patch');
        }
    }
}

// ============================================================
// Patch 10: Register quit handler for cowork daemon cleanup
// The upstream vm-shutdown handler uses a Swift addon unavailable
// on Linux. Register our own to SIGTERM the daemon on app quit.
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
            'const _p=global.__coworkDaemonPid;' +
            'if(!_p)return;' +
            'try{const _cmd=require("fs").readFileSync(' +
            '"/proc/"+_p+"/cmdline","utf8");' +
            'if(!_cmd.includes("cowork-vm-service"))return' +
            '}catch(_e){return}' +
            'try{process.kill(_p,"SIGTERM")}catch(_e){return}' +
            'for(let _i=0;_i<50;_i++){' +
            'await new Promise(_r=>setTimeout(_r,200));' +
            'try{process.kill(_p,0)}catch(_e){return}' +
            '}}}';
        if (upstreamQuitMatch) {
            // 1.44121.4 registers the upstream VM shutdown handler inline
            // as FN({name:"cowork-vm-shutdown",...}) instead of exposing a
            // registerQuitHandler export. Add our Linux daemon handler
            // beside it, in the same statement position.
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
        } else {
            const quitFnRe = /registerQuitHandler:\s*([\w$]+)/;
            const quitFnMatch = code.match(quitFnRe);
            if (quitFnMatch) {
                const quitFn = quitFnMatch[1];
                console.log('  Found registerQuitHandler function: ' + quitFn);

                const quitFnDef = 'function ' + quitFn + '(';
                const quitFnDefIdx = code.indexOf(quitFnDef);
                if (quitFnDefIdx !== -1) {
                    const fnBlock = extractBlock(code, quitFnDefIdx, '{');
                    if (fnBlock) {
                        const insertIdx = code.indexOf(fnBlock, quitFnDefIdx) +
                            fnBlock.length;
                        const shutdownHandler =
                            'process.platform==="linux"&&' + quitFn +
                            '(' + shutdownBody + ');';
                        code = code.substring(0, insertIdx) +
                            shutdownHandler + code.substring(insertIdx);
                        console.log('  Registered Linux cowork daemon quit handler');
                        patchCount++;
                    } else {
                        console.log('  WARNING: Could not find ' + quitFn +
                            ' function body for quit handler');
                    }
                } else {
                    console.log('  WARNING: Could not find ' + quitFn +
                        ' function definition');
                }
            } else {
                console.log('  WARNING: Could not find registerQuitHandler' +
                    ' export for quit handler');
            }
        }
    }
}

// Real builds set COWORK_STRICT=1. Every required sub-patch must then
// have matched (freshly applied or already present) before anything is
// written: a warning in an auto-tagged build reaches nobody, and a
// partially patched Cowork module can leave the device shell offline
// while the rest of the bundle looks healthy (#965).
if (strict) {
    const missing = [];
    const requirePatch = (label, present) => {
        if (!present) missing.push(label);
    };
    requirePatch('Patch 1 (startVM Linux gate)',
        /process\.platform!=="linux"&&(?:\([\w$]+==null\?void 0:[\w$]+\.status\)|[\w$]+\.status)!=="supported"/.test(code));
    requirePatch('Patch 1b (support evaluator)',
        /if\(process\.platform==="linux"\)return\{status:"supported"\};(?:const|let) [\w$]+=(?:"win32"|process\.platform)/.test(code));
    requirePatch('Patch 1c-A (VM download driver)',
        downloadDriverDone(code));
    requirePatch('Patch 1c-B (warm prefetch)',
        /if\(process\.platform==="linux"\|\|(?:![\w$]+\|\|)?[\w$]+\.status!=="supported"\)\{/.test(code));
    requirePatch('Patch 2 (vmClient load gate)',
        /\([\w$]+\(\)\|\|process\.platform==="linux"\)\?/.test(code));
    requirePatch('Patch 3 (socket path)',
        code.includes('process.platform==="linux"?(process.env.XDG_RUNTIME_DIR||"/tmp")+"/cowork-vm-service.sock":"'));
    requirePatch('Patch 3b (socket identity)',
        patch3bStatus !== 'missing');
    requirePatch('Patch 4 (bundle manifest)',
        code.includes('case"linux":return"unix"') ||
        code.includes('linux:{x64:') || code.includes("'linux':{") ||
        code.includes('"linux":{'));
    requirePatch('Patch 4b (getDownloadStatus)',
        code.includes('getDownloadStatus(){if(process.platform==="linux")return ') ||
        code.includes('getDownloadStatus(){return process.platform==="linux"?'));
    requirePatch('Patch 6 (ENOENT/ECONNREFUSED + auto-launch)',
        code.includes('cowork-autolaunch') &&
        /process\.platform==="linux"&&(?:[\w$]+\.code|\([\w$]+ instanceof Error&&"code"in [\w$]+\?[\w$]+\.code:void 0\))==="ECONNREFUSED"/.test(code));
    const legacyReinstall =
        /const [\w$]+=\[("rootfs\.img"[^\]]*"sessiondata\.img"[^\]]*"rootfs\.img\.zst"|"rootfs\.img"[^\]]*"rootfs\.img\.zst"[^\]]*"sessiondata\.img")[^\]]*\];/.test(code);
    const reinstallFn = code.match(reinstallDynListRe);
    const dynamicReinstall = reinstallFn !== null &&
        reinstallPushRe(reinstallFn[2], reinstallSessionPush)
            .test(reinstallFn[0]) &&
        reinstallPushRe(reinstallFn[2], reinstallZstPush)
            .test(reinstallFn[0]);
    requirePatch('Patch 6b (reinstall list)',
        legacyReinstall || dynamicReinstall);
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
}

fs.writeFileSync(indexJs, code);
console.log(`  Applied ${patchCount} cowork patches` +
    (alreadyCount ? ` (${alreadyCount} already present)` : ''));
// Already-applied patches count toward the threshold, so a
// PATCH_STAGE_RERUN pass over a patched bundle does not warn.
if (patchCount + alreadyCount < 5) {
    console.log('  WARNING: Some patches failed - Cowork mode may not work');
}
COWORK_PATCH
	then
		echo 'ERROR: Cowork Linux patches failed' >&2
		echo 'Refusing to ship a bundle with partial Cowork support.' >&2
		return 1
	fi

	echo '##############################################################'
}

#
# @brief 端末機能に使うnode-ptyを用意し、ステージング先へ配置する
# @global architecture (参照のみ) 対象のアーキテクチャ (未設定ならuname -m)
# @global node_pty_dir (参照のみ) 事前にビルドしたnode-ptyの場所
# @global work_dir (参照のみ) 一時的なビルド作業ディレクトリ
# @global app_staging_dir (参照のみ) app.asarの中身を組み立てる場所
# @global project_root (参照のみ) 異常終了時に戻る先
# @global node_pty_build_dir (本関数で設定する) npmで導入する作業ディレクトリ
# @note ネイティブバイナリが見つからない場合は、端末機能のない
#       パッケージを作らないよう1で終了する
# @note 終了時はapp_staging_dirへ移動したままにする
#
install_node_pty() {
	section_header 'Installing node-pty for terminal support'

	local pty_src_dir=''
	node_pty_native_rel=''
	# ホストではなく対象のアーキテクチャで選ぶ
	# x86_64のホストで--arch arm64を指定した場合も、npmでの導入と
	# --node-pty-dirのどちらでもlinux-arm64のプリビルドを配置する
	local pty_target_arch=''
	case "${architecture:-$(uname -m)}" in
		x86_64 | amd64) pty_target_arch='x64' ;;
		aarch64 | arm64) pty_target_arch='arm64' ;;
		*) pty_target_arch='' ;;
	esac

	if [[ -n $node_pty_dir ]]; then
		# 事前にビルドしたnode-ptyを使う (Nixなどで用意した場合)
		echo "Using pre-built node-pty from $node_pty_dir"
		pty_src_dir="$node_pty_dir"
	else
		# アプリ自身がoptionalDependenciesで宣言しているリリースを入れる
		# 1.2.0-beta.18は上流がビルドした
		# prebuilds/linux-<arch>/pty.nodeを同梱している
		# npmのlatest (1.1.0)はWindowsとmacOS向けしか持たず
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
		# npmがこれを止めるとpty.nodeが作られず
		# 端末機能のないパッケージができあがる
		# Linuxで関係するフックはこのinstallスクリプトだけで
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
		pty_src_dir="$node_pty_build_dir/node_modules/node-pty"

		# 後段のfinalize_app_asarで警告が出るのを待たず、ここで止める
		# ネイティブバイナリが無いまま進むと
		# 端末機能のないパッケージができあがるため
		if [[ -n $pty_target_arch ]] &&
			[[ ! -f "$pty_src_dir/prebuilds/linux-$pty_target_arch/pty.node" ]] &&
			[[ ! -f $pty_src_dir/build/Release/pty.node ]]; then
			echo "Error: node-pty has no native binary for linux-$pty_target_arch" >&2
			echo "Checked: $pty_src_dir/prebuilds/linux-$pty_target_arch/pty.node" >&2
			echo "         $pty_src_dir/build/Release/pty.node" >&2
			cd "$project_root" || exit 1
			exit 1
		fi
	fi

	if [[ -n $pty_src_dir && -d $pty_src_dir ]]; then
		echo 'Copying node-pty JavaScript files into app.asar.contents...'
		# Linux向けを配置する前に、上流が展開したnode-ptyを消す
		# Windows版インストーラのapp.asarには、Windows用のバイナリ
		# (winpty.dll、winpty-agent.exe、Windows向けbuild/Release/*.node)
		# を含むnode-ptyが入っている
		# cp -r $pty_src_dir/buildは同名のファイルを上書きするだけなので
		# Windows用のバイナリがasarの中に残る
		# すると利用者がasar listで中身を見たときにPE32+として現れ
		# 不要なrequire()でElectronが遅延展開して/tmpも汚す (#401)
		rm -rf "$app_staging_dir/app.asar.contents/node_modules/node-pty"
		mkdir -p "$app_staging_dir/app.asar.contents/node_modules/node-pty" || exit 1
		# --no-preserve=modeを付けて、Nixストアの読み取り専用ビットが
		# ステージング先へ引き継がれないようにする (--node-pty-dir)
		cp -r --no-preserve=mode "$pty_src_dir/lib" \
			"$app_staging_dir/app.asar.contents/node_modules/node-pty/" || exit 1
		cp --no-preserve=mode "$pty_src_dir/package.json" \
			"$app_staging_dir/app.asar.contents/node_modules/node-pty/" || exit 1
		# ネイティブバイナリを配置しておくと
		# asar pack --unpack '**/*.node' が.unpackedの項目を正しく作る
		# 置かないとマニフェストにnode-ptyの項目が無く
		# Electronがasarから.unpackedへの読み替えを行わないため
		# app.asar.unpackedにファイルがあっても
		# require('../<dir>/pty.node')はMODULE_NOT_FOUNDで失敗する
		# 取り得る2つの配置を、node-pty自身の探索順
		# (build/Releaseが先、次にprebuilds/<platform>-<arch>)で用意する
		local pty_native_rel=''
		if [[ -f $pty_src_dir/build/Release/pty.node ]]; then
			pty_native_rel='build/Release'
		elif [[ -n $pty_target_arch && -f "$pty_src_dir/prebuilds/linux-$pty_target_arch/pty.node" ]]; then
			# npmのtarballはprebuilds/を複数持つ (linux-x64、linux-arm64など)
			# 対象のアーキテクチャを選び、別のlinux-*へは決して
			# フォールバックしない (別アーキテクチャのバイナリを同梱してしまう)
			pty_native_rel="prebuilds/linux-$pty_target_arch"
		fi
		if [[ -z $pty_native_rel ]]; then
			echo "Error: no node-pty native binary for linux-${pty_target_arch:-$(uname -m)} under $pty_src_dir" >&2
			echo 'Terminal support would be missing from the package.' >&2
			cd "$project_root" || exit 1
			exit 1
		fi
		mkdir -p "$app_staging_dir/app.asar.contents/node_modules/node-pty/$(dirname "$pty_native_rel")" || exit 1
		cp -r --no-preserve=mode "$pty_src_dir/$pty_native_rel" \
			"$app_staging_dir/app.asar.contents/node_modules/node-pty/$(dirname "$pty_native_rel")/" || exit 1
		node_pty_native_rel="$pty_native_rel"
		# 上流がunpacked側に置くnode-ptyはWindows専用である
		# (conpty/OpenConsole.exe、conpty.dllなど)
		# asar側を差し替えた後に残すと、finalize_app_asarの詰め直し検査が
		# app.asar.contentsに無いファイルとして中断する
		rm -rf -- "$app_staging_dir/app.asar.unpacked/node_modules/node-pty" \
			|| exit 1
		echo "node-pty $pty_native_rel staged (will be unpacked during asar pack)"
		echo 'node-pty JavaScript files copied'
	elif [[ -z $pty_src_dir ]]; then
		echo 'node-pty source directory not set'
	else
		echo "node-pty directory not found: $pty_src_dir"
	fi

	cd "$app_staging_dir" || exit 1
	section_footer 'node-pty installation'
}
