#
# @file quick-window.sh
# @brief クイックウィンドウのhide()にKDE限定のblurを差し込み、
#        クイックエントリの送信経路を検証する
#
# クイックエントリで送信したあとメインウィンドウが再表示されない
# 問題への対処
#
# 読み込み元 : build.sh
# 参照するグローバル変数 : main_js (対象のメインのチャンク)、
#                          project_root (異常終了時に戻る先)、
#                          work_dir (acornを解決する作業ディレクトリ)、
#                          _ANCHOR_Q (_common.shで定義)
# 変更するグローバル変数 : なし
#

#
# @brief クイックウィンドウのhide()にKDE限定の回避策を当て、
#        送信がメインウィンドウを表示することを検証する
# @global main_js (参照のみ) 対象のメインのチャンク
# @global project_root (参照のみ) 失敗したときに戻る先
# @stdout 適用またはスキップのメッセージ
# @note アンカーが1箇所に定まらない場合や検証できない場合は、
#       リポジトリのルートへ戻って1で終了する
#
patch_quick_window() {
	echo 'Patching quick window for Linux...'
	local index_js="$main_js"

	# setAlwaysOnTopの呼び出し全体をアンカーにし
	# "pop-up-menu"という文字列だけでは絞らない
	# QUICK_ENTRYタグ(呼び出しの直前に渡されるウィンドウ種別の
	# 列挙キー)を必須にする
	# プロパティ名なのでminifyされても残る
	# バンドルは、同じsetAlwaysOnTop呼び出しを持つ
	# 2つ目のポップアップウィンドウを同梱している (Debian #919)
	# タグと書き換え対象の間には別の呼び出しが挟まってもよいが
	# 文の境界はまたがない
	local anchor_re="QUICK_ENTRY\\)[^;]{0,200}?"
	anchor_re+="\\K[\$\\w]+(?=\\.setAlwaysOnTop\\(\\s*!0\\s*,\\s*"
	anchor_re+="${_ANCHOR_Q}pop-up-menu${_ANCHOR_Q}\\s*\\))"

	# クイックウィンドウの変数名を取り出す
	# 取り出した名前は、以降の書き換えで識別子として使う
	# 対象の例 :
	#   Li.QUICK_ENTRY),Sa.setAlwaysOnTop(!0,`pop-up-menu`)
	if ! _assert_single_anchor_match "$index_js" "$anchor_re" \
		'quick-window setAlwaysOnTop (QUICK_ENTRY-tagged)'; then
		echo '  [FAIL] Could not locate a unique quick window' \
			'setAlwaysOnTop anchor; refusing to guess which site to' \
			'patch.' >&2
		cd "$project_root" || exit 1
		exit 1
	fi
	local quick_var
	quick_var=$(grep -oP -- "$anchor_re" "$index_js" | head -1)
	echo "  Found quick window variable: $quick_var"

	local quick_var_re="${quick_var//\$/\\$}"

	# 第1部 : クイックウィンドウのhide()の前にblur()を挟み
	# 非表示にした後のisFocused()がfalseを返すようにする
	# KDEでのElectronのLinux固有の不具合への対処
	# hideの呼び出しは||の後ろにある(例 : GUARD()||VAR.hide())ため
	# 短絡評価の意味を保つには両方の呼び出しを()で囲む必要がある
	# KDEに限定する理由 :
	# GNOMEやUbuntuではblur()がクイックエントリを壊し (#393)
	# そちらではフォーカスが古いまま残る不具合も起きない
	local de_check='(process.env.XDG_CURRENT_DESKTOP||"")'
	de_check+='.toLowerCase().includes("kde")'
	local hide_re="\|\|\s*${quick_var_re}\.hide\(\)"
	local hide_hits patched_hits
	hide_hits=$(grep -oP -- "$hide_re" "$index_js" | wc -l)
	patched_hits=$(grep -oF "${quick_var}.blur(),${quick_var}.hide()" \
		"$index_js" | wc -l)
	if (( patched_hits == 1 && hide_hits == 0 )); then
		echo '  Quick window blur already patched'
	elif (( hide_hits == 1 && patched_hits == 0 )); then
		sed -i -E \
			"s/\|\|\s*${quick_var_re}\.hide\(\)/||(${de_check}?(${quick_var}.blur(),${quick_var}.hide()):${quick_var}.hide())/g" \
			"$index_js"
		hide_hits=$(grep -oP -- "$hide_re" "$index_js" | wc -l)
		patched_hits=$(grep -oF "${quick_var}.blur(),${quick_var}.hide()" \
			"$index_js" | wc -l)
		if (( patched_hits != 1 || hide_hits != 0 )); then
			echo '  [FAIL] KDE blur injection did not produce exactly one' \
				'patched hide() site.' >&2
			cd "$project_root" || exit 1
			exit 1
		fi
		echo '  Added KDE-gated blur() before hide() on quick window'
	else
		echo '  [FAIL] Expected exactly one unpatched quick window' \
			"hide() site (found $hide_hits raw, $patched_hits patched);" \
			'refusing to continue.' >&2
		cd "$project_root" || exit 1
		exit 1
	fi

	# 第2部 : クイックエントリの送信でメインウィンドウが表示されることを
	# 検証する (書き換えはしない)
	# Quick Entryモジュールの構造(showMainWindowForSendの登録、
	# isFocused()で飛ばさないshow()、DISMISSからの呼び出し、
	# 添付送信時のshowがdismissより先)を証明する
	# 登録はm({requestQuickWindowDismissWithPayload:a,...,
	#          showMainWindowForSend:b,...}) (依存注入) で、
	# 1件のみであることを求める
	# 添付送信側は登録先の取得関数g()から分割代入する
	# 直後に=が続く波括弧は分割代入なので、公開の件数には数えない
	#
	# 第1部とは独立に検証する。第1部がバイトを変更しても、第2部の
	# 検証結果を覆い隠せないようにするため(D-006)。
	if ! MAIN_JS="$index_js" PATCH_WORK_DIR="${work_dir:-}" \
		ACORN_CJS="${BASH_SOURCE[0]%/*}/acorn.cjs" \
		node << 'QUICK_WINDOW_PATCH'
const fs = require('fs');
const acorn = require(require('path').resolve(process.env.ACORN_CJS));
const mainPath = process.env.MAIN_JS;
const text = fs.readFileSync(mainPath, 'utf8');

const fail = (reason) => {
    console.error('  [FAIL] The showMainWindowForSend contract could not');
    console.error('         be proven in ' + mainPath + ': ' + reason);
    process.exit(1);
};
const esc = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const defWindow = (text, name, len) => {
    const m = new RegExp('function\\s+' + esc(name) + '\\s*\\(').exec(text);
    return m ? text.slice(m.index, m.index + len) : null;
};

// The attachment proof must look inside the whole function that logs
// "Quick entry submitted": the real show call is before the log and the
// real dismiss call is after it.
const attachmentLocals = (text) => {
    const match = new RegExp(
        '\\{\\s*requestQuickWindowDismissWithPayload\\s*:\\s*([\\w$]+)' +
        '\\s*,\\s*showMainWindowForSend\\s*:\\s*([\\w$]+)[^}]*\\}' +
        '\\s*=\\s*[\\w$]+\\s*\\(\\s*\\)').exec(text);
    return match ? { dismiss: match[1], show: match[2] } : null;
};

// The attachment gate is only correct when show() runs exactly when the
// submit carries at least one file. A `filePaths` local or a direct
// `<param>.filePaths.length` expression proves presence; a negated flag or
// a `=== 0` / `<= 0` test proves absence and must never be accepted.
const filePathsBinding = (fn) => {
    const param = fn.params && fn.params[0];
    if (!param) return null;
    if (param.type === 'Identifier') {
        return { kind: 'member', param: param.name };
    }
    if (param.type === 'ObjectPattern') {
        for (const prop of param.properties) {
            if (!prop || prop.type === 'RestElement') continue;
            const key = prop.key;
            const keyName = key && key.type === 'Identifier' ? key.name :
                (key && key.type === 'Literal' ? key.value : null);
            if (keyName !== 'filePaths') continue;
            let value = prop.value;
            if (value && value.type === 'AssignmentPattern') value = value.left;
            if (value && value.type === 'Identifier') {
                return { kind: 'name', name: value.name };
            }
        }
    }
    return null;
};

const isFilePathsLength = (node, binding) => {
    if (!node || node.type !== 'MemberExpression' || node.computed) return false;
    if (!node.property || node.property.type !== 'Identifier' ||
        node.property.name !== 'length') return false;
    const object = node.object;
    if (binding.kind === 'name') {
        return object.type === 'Identifier' && object.name === binding.name;
    }
    return object.type === 'MemberExpression' && !object.computed &&
        object.object.type === 'Identifier' &&
        object.object.name === binding.param &&
        object.property.type === 'Identifier' &&
        object.property.name === 'filePaths';
};

const isZeroLiteral = (node) => node && node.type === 'Literal' &&
    node.value === 0;

const isPositiveAttachment = (node, binding) => {
    if (!node) return false;
    if (node.type === 'CallExpression' &&
        node.callee.type === 'Identifier' && node.callee.name === 'Boolean' &&
        node.arguments.length === 1 &&
        isFilePathsLength(node.arguments[0], binding)) {
        return true;
    }
    if (node.type !== 'BinaryExpression') return false;
    const leftLength = isFilePathsLength(node.left, binding);
    const rightLength = isFilePathsLength(node.right, binding);
    if (node.operator === '>') return leftLength && isZeroLiteral(node.right);
    if (node.operator === '<') return isZeroLiteral(node.left) && rightLength;
    if (node.operator === '!==') {
        return (leftLength && isZeroLiteral(node.right)) ||
            (isZeroLiteral(node.left) && rightLength);
    }
    return false;
};

const proveAttachmentOrder = (source) => {
    let tree;
    try {
        tree = acorn.parse(source,
            { ecmaVersion: 'latest', sourceType: 'script' });
    } catch (e) {
        return { error: 'cannot parse the chunk: ' + e.message };
    }
    let logFn = null;
    const parents = new WeakMap();
    const walk = (node, fn, parent) => {
        if (!node || typeof node.type !== 'string') return;
        let current = fn;
        if (node.type === 'FunctionDeclaration' ||
            node.type === 'FunctionExpression' ||
            node.type === 'ArrowFunctionExpression') {
            current = node;
        }
        parents.set(node, parent);
        if (node.type === 'CallExpression' && node.callee) {
            const callee = node.callee;
            const isInfo = (callee.type === 'Identifier' &&
                callee.name === 'info') ||
                (callee.type === 'MemberExpression' && callee.property &&
                 callee.property.type === 'Identifier' &&
                 callee.property.name === 'info');
            if (isInfo && node.arguments.length > 0 &&
                node.arguments[0].type === 'Literal' &&
                node.arguments[0].value === 'Quick entry submitted') {
                logFn = current;
            }
        }
        for (const key of Object.keys(node)) {
            if (key === 'type' || key === 'start' || key === 'end') continue;
            const value = node[key];
            if (Array.isArray(value)) {
                for (const child of value) walk(child, current, node);
            } else if (value && typeof value.type === 'string') {
                walk(value, current, node);
            }
        }
    };
    walk(tree, null, null);
    if (!logFn || logFn.type === 'Program') {
        return { error: 'attachment log is not inside a named function' };
    }
    const locals = attachmentLocals(source.slice(logFn.start, logFn.end));
    if (!locals) {
        return { error: 'attachment entry does not destructure the' +
            ' Quick Entry export pair' };
    }
    const binding = filePathsBinding(logFn);
    if (!binding) {
        return { error: 'attachment show() is not gated on attached files' };
    }
    const calls = { show: [], dismiss: [] };
    const collect = (node) => {
        if (!node || typeof node.type !== 'string') return;
        if (node !== logFn &&
            (node.type === 'FunctionDeclaration' ||
             node.type === 'FunctionExpression' ||
             node.type === 'ArrowFunctionExpression')) {
            return;
        }
        if (node.type === 'CallExpression' &&
            node.callee && node.callee.type === 'Identifier') {
            if (node.callee.name === locals.show &&
                node.arguments.length === 0) {
                calls.show.push(node);
            }
            if (node.callee.name === locals.dismiss) {
                calls.dismiss.push(node);
            }
        }
        for (const key of Object.keys(node)) {
            if (key === 'type' || key === 'start' || key === 'end') continue;
            const value = node[key];
            if (Array.isArray(value)) {
                for (const child of value) collect(child);
            } else if (value && typeof value.type === 'string') {
                collect(value);
            }
        }
    };
    collect(logFn);
    if (calls.show.length !== 1 || calls.dismiss.length !== 1) {
        return { error: 'attachment entry does not contain exactly one' +
            ' show call and one dismiss call' };
    }
    const positive = new Map();
    const collectPositive = (node) => {
        if (!node || typeof node.type !== 'string') return;
        if (node !== logFn &&
            (node.type === 'FunctionDeclaration' ||
             node.type === 'FunctionExpression' ||
             node.type === 'ArrowFunctionExpression')) {
            return;
        }
        if (node.type === 'VariableDeclarator' &&
            node.id.type === 'Identifier' && node.init &&
            isPositiveAttachment(node.init, binding)) {
            positive.set(node.id.name, node.start);
        }
        for (const key of Object.keys(node)) {
            if (key === 'type' || key === 'start' || key === 'end') continue;
            const value = node[key];
            if (Array.isArray(value)) {
                for (const child of value) collectPositive(child);
            } else if (value && typeof value.type === 'string') {
                collectPositive(value);
            }
        }
    };
    collectPositive(logFn);
    const provenGuard = (test, showNode) => {
        if (test.type === 'Identifier') {
            const at = positive.get(test.name);
            return at !== undefined && at < showNode.start;
        }
        return isPositiveAttachment(test, binding);
    };
    const showNode = calls.show[0];
    const dismissNode = calls.dismiss[0];
    if (!(showNode.start < dismissNode.start)) {
        return { error: 'attachment entry does not show before dismissing' };
    }
    let guarded = false;
    let node = showNode;
    while (node && node !== logFn) {
        const parent = parents.get(node);
        if (!parent) break;
        if (parent.type === 'LogicalExpression' &&
            parent.operator === '&&' && parent.right === node) {
            guarded = provenGuard(parent.left, showNode);
            break;
        }
        if (parent.type === 'IfStatement' && parent.consequent &&
            parent.consequent.start <= showNode.start &&
            showNode.end <= parent.consequent.end) {
            guarded = provenGuard(parent.test, showNode);
            break;
        }
        if (parent.type === 'IfStatement' && parent.alternate &&
            parent.alternate.start <= showNode.start &&
            showNode.end <= parent.alternate.end) {
            break;
        }
        node = parent;
    }
    if (!guarded) {
        return { error: 'attachment show() is not gated on attached files' };
    }
    let node2 = dismissNode;
    while (node2 && node2 !== logFn) {
        const parent = parents.get(node2);
        if (!parent) break;
        if (parent.type === 'IfStatement' && parent.alternate &&
            parent.alternate.start <= dismissNode.start &&
            dismissNode.end <= parent.alternate.end &&
            !(parent.alternate.start <= showNode.start &&
              showNode.end <= parent.alternate.end)) {
            return { error: 'attachment dismiss() runs on the branch where' +
                ' attachments are absent' };
        }
        node2 = parent;
    }
    return { show: locals.show, dismiss: locals.dismiss };
};

const exportRe = new RegExp(
    'requestQuickWindowDismissWithPayload\\s*:\\s*([\\w$]+)\\s*,[^{}]*?' +
    'showMainWindowForSend\\s*:\\s*([\\w$]+)' +
    '(?=\\s*[,}])(?=[^{}]*\\}(?!\\s*=))', 'g');
const exportsFound = [...text.matchAll(exportRe)];
if (exportsFound.length !== 1) {
    fail('showMainWindowForSend export pair count=' + exportsFound.length);
}
const dismissName = exportsFound[0][1];
const showName = exportsFound[0][2];
if (dismissName === showName) {
    fail('export pair aliases the same function');
}
const showDef = defWindow(text, showName, 800);
if (!showDef) {
    fail('no function definition for ' + showName);
}
if (/isFocused\s*\(/.test(showDef)) {
    fail(showName + ' is focus-gated before it shows the main window');
}
let helperName = '';
let winArg = '';
const callRe = /(?<![\w$.])([\w$]+)\s*\(\s*([\w$]+)\s*\)/g;
for (const cm of showDef.matchAll(callRe)) {
    const helper = cm[1];
    const arg = cm[2];
    const helperDef = defWindow(text, helper, 300);
    if (!helperDef) continue;
    const helperSig = new RegExp('function\\s+' + esc(helper) +
        '\\s*\\(\\s*([\\w$]+)').exec(helperDef);
    const helperParam = helperSig ? helperSig[1] : arg;
    const showCall = new RegExp('(?<![\\w$])' + esc(helperParam) +
        '\\s*\\.\\s*show\\s*\\(');
    if (showCall.test(helperDef) && !/isFocused\s*\(/.test(helperDef)) {
        helperName = helper;
        winArg = arg;
        break;
    }
}
if (helperName === '') {
    fail(showName + ' has no helper that calls show() without an' +
        ' isFocused() skip');
}
const dismissDef = defWindow(text, dismissName, 1500);
const dismissCallsShow = new RegExp('(?<![\\w$])' + esc(showName) +
    '\\s*\\(');
if (!dismissDef || !dismissCallsShow.test(dismissDef)) {
    fail(dismissName + ' does not call ' + showName);
}
const logCount = [...text.matchAll(/["'`]Quick entry submitted["'`]/g)].length;
if (logCount !== 1) {
    fail('"Quick entry submitted" count=' + logCount);
}
const order = proveAttachmentOrder(text);
if (order.error) {
    fail(order.error);
}
console.log('  Quick Entry contract verified in ' + mainPath +
    ': showMainWindowForSend -> ' + showName + ' -> ' + helperName +
    '(' + winArg + ').show() with no isFocused() skip; ' + dismissName +
    ' -> ' + showName + '; attachment entry shows before dismiss');
QUICK_WINDOW_PATCH
	then
		echo '  [FAIL] Quick window Part 2 could not be proven; refusing' \
			'to ship a possibly broken Quick Entry submit path.' >&2
		cd "$project_root" || exit 1
		exit 1
	fi
	echo '##############################################################'
}
