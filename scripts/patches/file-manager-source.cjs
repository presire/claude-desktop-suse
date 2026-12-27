'use strict';

/**
 * @file file-manager-source.cjs
 * @brief file-manager-entries.shのパッチ適用で使用するJavaScriptソースの解析ヘルパー
 */

const acorn = require('./acorn.cjs');

/** @brief ソースをacornで解析し、関数、呼び出し、テンプレート、文字列、コメントを収集する */
function analyze(code) {
	const comments = [];
	const tree = acorn.parse(code, {
		ecmaVersion: 2026,
		sourceType: 'commonjs',
		onComment: comments,
	});
	const functions = [], calls = [], templates = [], strings = [];
	const pending = [tree];
	while (pending.length) {
		const node = pending.pop();
		if (node.type === 'FunctionDeclaration' || node.type === 'FunctionExpression') {
			functions.push(node);
		}
		if (node.type === 'CallExpression') calls.push(node);
		if (node.type === 'TemplateLiteral') templates.push(node);
		if ((node.type === 'Literal' || node.type === 'TemplateLiteral') &&
			typeof stringValue(node) === 'string') strings.push(node);
		for (const value of Object.values(node)) {
			if (Array.isArray(value)) {
				for (const child of value) {
					if (child && typeof child.type === 'string') pending.push(child);
				}
			} else if (value && typeof value.type === 'string') {
				pending.push(value);
			}
		}
	}
	return { functions, calls, templates, strings, comments };
}

/** @brief Literalまたは式を含まないTemplateLiteralの文字列値を返す */
function stringValue(node) {
	if (node.type === 'Literal') return node.value;
	if (node.type === 'TemplateLiteral' && node.expressions.length === 0) {
		return node.quasis[0].value.cooked;
	}
	return undefined;
}

/**
 * @brief 指定位置を含むメニューを返す
 * @note .join("\n")で直接返される配列のみをメニューとして扱う
 *       ネストされた式、コメント、文字列の内部にあるリテラルでは特定できない
 */
function menuAt(analysis, before) {
	const candidates = [];
	for (const fn of analysis.functions) {
		if (fn.body.body.length !== 1 || fn.body.body[0].type !== 'ReturnStatement') continue;
		const call = fn.body.body[0].argument;
		if (!call || call.type !== 'CallExpression' || call.optional ||
			call.callee.type !== 'MemberExpression' || call.callee.computed ||
			call.callee.property.name !== 'join' || call.arguments.length !== 1 ||
			stringValue(call.arguments[0]) !== '\n' ||
			call.callee.object.type !== 'ArrayExpression') continue;
		const entries = call.callee.object.elements;
		const values = entries.filter(Boolean).map(entry =>
			entry.type === 'TemplateLiteral' ? entry.quasis[0].value.cooked : stringValue(entry));
		// KeyFileはキーの前後の空白を許可し、埋め込まれた改行は新しい項目の開始になる
		// 元のソースの接頭辞ではなく、復号したキーを数える
		const keys = values.filter(value => typeof value === 'string').flatMap(value =>
			[...value.matchAll(/^\s*(TryExec|Exec)\s*=/gm)].map(match => match[1]));
		if (['TryExec', 'Exec'].some(key => keys.filter(value => value === key).length !== 1)) continue;
		if (!entries.some(entry => entry && entry.start <= before && entry.end > before &&
			stringValue(entry) === 'X-KDE-ServiceTypes=KonqPopupMenu/Plugin')) continue;
		// 関数の形をしたソースを含むコメントは、サポートするメニュー契約の対象外
		// 意図を推測せず、保守的に拒否する
		if (analysis.comments.some(comment => comment.start > fn.start &&
			comment.end < fn.end && /\bfunction\b/.test(comment.value))) continue;
		candidates.push({ node: fn, entries });
	}
	return candidates.length === 1 ? candidates[0] : null;
}

module.exports = { analyze, menuAt, stringValue };
