'use strict';

/**
 * @file acorn.cjs
 * @brief パッチスクリプトで共有するビルド専用パーサー
 * @note ビルド作業ディレクトリ、または単体のパッチテスト用にリポジトリから解決する
 *       別バージョンのパーサーへフォールバックしない
 */
const acorn = require(require.resolve('acorn', {
	paths: [process.env.PATCH_WORK_DIR || __dirname, __dirname],
}));
if (acorn.version !== '8.19.0') {
	throw new Error('patch scripts require acorn@8.19.0');
}

module.exports = acorn;
