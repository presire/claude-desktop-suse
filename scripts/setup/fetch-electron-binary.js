#!/usr/bin/env node
/**
 * @file fetch-electron-binary.js
 * @brief Electronのプリビルドバイナリをnode_modules/electron/dist/へ取得する
 *
 * electron@42.0.0 (2026-05-06) は、npm install時にdist/を配置していた
 * postinstallスクリプトを削除した
 * このヘルパーは@electron/getとElectronが保守する堅牢化されたエクストラクターで
 * その動作を復元し、dist/のレイアウトに依存するビルドパイプラインの残りを維持する
 *
 * エクストラクターには保守されていないextract-zipではなく
 * @electron-internal/extract-zipを使用する
 * 上流のextract-zip (<=2.0.1) には未修正のシンボリックリンク経由の
 * パストラバーサル脆弱性が2件ある (GHSA-jmr9-qjv8-65gvとGHSA-7pqw-9j4j-h8q3)
 * 一方、フォークはRustコアにパス封じ込めチェックを備えた抽出処理を再実装している
 * フォークはESM専用のため、作業ディレクトリから解決し、動的import()で読み込む
 *
 * また、@electron/get 5.xもESM専用
 * Node 22.12より前ではrequire()がERR_REQUIRE_ESMを送出するため、
 * 同じ方法で読み込む
 *
 * node_modules/electronを含むディレクトリで実行する
 * インストール済みのElectronバージョンをpackage.jsonから読み取り、
 * linuxとELECTRON_TARGET_ARCH (既定: ホストのアーキテクチャ) に一致する
 * バイナリをダウンロードする
 *
 * 参照: https://github.com/aaddrick/claude-desktop-debian/issues/584
 */

'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { createRequire } = require('node:module');
const { pathToFileURL } = require('node:url');

const EXTRACTOR_PACKAGE = '@electron-internal/extract-zip';
const ELECTRON_GET_PACKAGE = '@electron/get';

/**
 * @brief 作業ディレクトリからESM専用のエクストラクターを解決し、extract関数を返す
 * @param {NodeRequire} workDirRequire 作業ディレクトリ基準のrequire
 * @returns {Promise<{extract: Function, extractorPath: string}>} extract関数と解決したパス
 * @note パッケージが欠落している場合や形式が変わった場合に
 *       取得成功と誤認しないよう、明確に失敗させる
 */
async function loadExtractor(workDirRequire) {
	let extractorPath;
	try {
		extractorPath = workDirRequire.resolve(EXTRACTOR_PACKAGE);
	} catch (err) {
		throw new Error(
			`Could not resolve ${EXTRACTOR_PACKAGE} from the work ` +
			`directory: ${err.message}. Install it there (see ` +
			'scripts/setup/dependencies.sh).',
		);
	}

	const extractorNs = await import(pathToFileURL(extractorPath).href);
	const extract = extractorNs.extract ?? extractorNs.default;
	if (typeof extract !== 'function') {
		throw new Error(
			`${EXTRACTOR_PACKAGE} at ${extractorPath} does not export ` +
			'an extract function.',
		);
	}

	return { extract, extractorPath };
}

/**
 * @brief 作業ディレクトリから@electron/getを解決し、downloadArtifactを返す
 * @param {NodeRequire} workDirRequire 作業ディレクトリ基準のrequire
 * @returns {Promise<Function>} downloadArtifact関数
 * @note 動的import()により、ESMの5.x系と古いCommonJSの両方を読み込める
 */
async function loadDownloadArtifact(workDirRequire) {
	let getPath;
	try {
		getPath = workDirRequire.resolve(ELECTRON_GET_PACKAGE);
	} catch (err) {
		throw new Error(
			`Could not resolve ${ELECTRON_GET_PACKAGE} from the work ` +
			`directory: ${err.message}. Install it there (see ` +
			'scripts/setup/dependencies.sh).',
		);
	}

	const getNs = await import(pathToFileURL(getPath).href);
	const downloadArtifact =
		getNs.downloadArtifact ?? getNs.default?.downloadArtifact;
	if (typeof downloadArtifact !== 'function') {
		throw new Error(
			`${ELECTRON_GET_PACKAGE} at ${getPath} does not export ` +
			'downloadArtifact.',
		);
	}

	return downloadArtifact;
}

const SUPPORTED_ARCHS = ['x64', 'arm64', 'armv7l', 'ia32'];

/**
 * @brief パッケージの対象アーキテクチャを解決する
 * @param {object} env 環境変数
 * @param {string} hostArch ホストのprocess.arch
 * @returns {string} Electronのリリースで使用するアーキテクチャ名
 * @note ビルドホストではなくパッケージの対象アーキテクチャを使用する
 *       x64ホストでビルドしたarm64パッケージにはarm64向けのElectronが必要
 *       dependencies.shは--archからELECTRON_TARGET_ARCHを設定し、
 *       未設定の場合はホストのアーキテクチャを使用する
 * @note Nodeのprocess.archの値はElectronのリリース用アーキテクチャに対応する
 *       ただし'arm'はElectronが'armv7l'として公開する
 */
function resolveTargetArch(env, hostArch) {
	const requested = env.ELECTRON_TARGET_ARCH || hostArch;
	const arch = requested === 'arm' ? 'armv7l' : requested;
	if (!SUPPORTED_ARCHS.includes(arch)) {
		throw new Error(
			`Unsupported architecture: ${arch}. ` +
			`Electron publishes Linux binaries for ${SUPPORTED_ARCHS.join(', ')}.`,
		);
	}
	return arch;
}

/** @brief Electronバイナリを取得してdist/へ展開する */
async function main() {
	const cwd = process.cwd();
	const electronModuleDir = path.join(cwd, 'node_modules', 'electron');
	const distDir = path.join(electronModuleDir, 'dist');

	if (!fs.existsSync(electronModuleDir)) {
		throw new Error(
			`Electron module not found at ${electronModuleDir}; ` +
			"run 'npm install electron' first.",
		);
	}

	const pkgPath = path.join(electronModuleDir, 'package.json');
	const { version } = JSON.parse(fs.readFileSync(pkgPath, 'utf8'));
	if (!version) {
		throw new Error(`Could not read version from ${pkgPath}`);
	}

	const platform = 'linux';
	const arch = resolveTargetArch(process.env, process.arch);

	/**
	 * @note @electron/getとエクストラクターは作業ディレクトリのnode_modulesから解決する
	 *       このスクリプトはscripts/setup/にあり、通常のrequire()では
	 *       そこから上位へたどるのみではwork_dir/が見つからないため
	 */
	const workDirRequire = createRequire(path.join(cwd, 'package.json'));
	const downloadArtifact = await loadDownloadArtifact(workDirRequire);
	const { extract, extractorPath } = await loadExtractor(workDirRequire);

	console.log(`Fetching electron@${version} for ${platform}-${arch}...`);
	const zipPath = await downloadArtifact({
		version,
		platform,
		arch,
		artifactName: 'electron',
	});

	console.log(`Extracting ${zipPath} into ${distDir} (${extractorPath})`);
	fs.mkdirSync(distDir, { recursive: true });
	await extract(zipPath, { dir: distDir });

	const electronBin = path.join(distDir, 'electron');
	if (fs.existsSync(electronBin)) {
		fs.chmodSync(electronBin, 0o755);
	}

	console.log('Electron binary fetched and extracted successfully.');
}

if (require.main === module) {
	main().catch((err) => {
		console.error(err && err.stack ? err.stack : err);
		process.exit(1);
	});
}

module.exports = {
	loadExtractor,
	loadDownloadArtifact,
	resolveTargetArch,
	EXTRACTOR_PACKAGE,
	ELECTRON_GET_PACKAGE,
};
