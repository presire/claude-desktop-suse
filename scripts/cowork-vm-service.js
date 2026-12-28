#!/usr/bin/env node

/**
 * @file cowork-vm-service.js
 * @brief Linux向けのCowork VM Serviceデーモン
 *
 * Windows向けのcowork-vm-serviceをLinuxで置き換える
 * Windowsのnamed pipeと同じ長さ接頭辞付きJSONプロトコルで、Unixドメインソケットを待ち受ける
 *
 * 構成: VMManager (振り分け役) と差し替え可能なbackend
 *   - HostBackend:  ホスト上でプロセスを直接実行する (隔離なし)
 *   - BwrapBackend: Bubblewrapの名前空間によるsandbox
 *   - KvmBackend:   vsockで通信するQEMU/KVM仮想マシン
 *   - UnavailableBackend: 隔離できない環境で、実行を拒否する
 *
 * backendの選択 (自動検出、または環境変数COWORK_VM_BACKENDで指定):
 *   1. bwrap: bwrapが導入済みで動作する場合 (既定)
 *   2. kvm:   bwrapが未導入で、/dev/kvm、qemu-system-x86_64、/dev/vhost-vsockが使用できる場合
 *             (rootfsはstartVMの時点で確認する)
 *   3. なし:  上記のどちらも選べない場合と、導入済みのbwrapの動作確認に失敗した場合は、実行を拒否する
 * hostは、COWORK_VM_BACKEND=hostを指定した場合のみ使用する (D-010)
 *
 * プロトコル:
 *   通信路:     Unixドメインソケット$XDG_RUNTIME_DIR/cowork-vm-service.sock
 *   フレーム:   4バイトのbig-endianの長さ接頭辞とJSON本体
 *   リクエスト: { method: "methodName", params: {...} }
 *   レスポンス: { success: true, result: {...} }または{ success: false, error: "..." }
 *   イベント:   { type: "stdout"|"stderr"|"exit"|"error"|"networkStatus"|"apiReachability", ... }
 */

const net = require('net');
const fs = require('fs');
const path = require('path');
const os = require('os');
const crypto = require('crypto');
const { spawn: spawnProcess, execFileSync } = require('child_process');

// ============================================================
// 設定
// ============================================================

const SOCKET_PATH = (process.env.XDG_RUNTIME_DIR || '/tmp') +
    '/cowork-vm-service.sock';
const DEBUG = process.env.COWORK_VM_DEBUG === '1' ||
    process.env.CLAUDE_LINUX_DEBUG === '1';
const LOG_PREFIX = '[cowork-vm-service]';

// backendの指定: COWORK_VM_BACKENDに"host"、"bwrap"、"kvm"のいずれかを設定すると、
// 自動検出せずに指定したbackendを使用する
const BACKEND_OVERRIDE = process.env.COWORK_VM_BACKEND || null;

// ログはこのファイルに書き込む
// 起動側はstdoutとstderrも同じファイルへ向ける (開けない場合は破棄する) ため、console.*には重ねて出力しない
const LOG_FILE = path.join(
    process.env.HOME || '/tmp',
    '.config', 'Claude', 'logs', 'cowork_vm_daemon.log'
);
/** @brief ログの引数を空白区切りの1つの文字列にする */
function formatArgs(args) {
    return args.map(a => typeof a === 'string' ? a : JSON.stringify(a))
        .join(' ');
}

// 起動時にログのディレクトリを1度作成する
// デーモンが~/.config/Claude/logs/へ最初に書き込む場合でも、writeLog()の内容が黙って失われることを防ぐ
// (issue #408: ディレクトリがないと、クラッシュの痕跡が残らない)
try {
    fs.mkdirSync(path.dirname(LOG_FILE), { recursive: true });
} catch (_) {
    // 失敗しても続行する (以降の書き込みエラーはwriteLog()で捕捉する)
}

/** @brief 時刻とレベルを付けた1行をログファイルへ追記する */
function writeLog(level, args) {
    const ts = new Date().toISOString();
    const msg = `${ts} [${level}] ${LOG_PREFIX} ${formatArgs(args)}\n`;
    try {
        fs.appendFileSync(LOG_FILE, msg);
    } catch (_) {
        // 書き込みエラーは無視する (ディレクトリがまだ存在しない場合がある)
    }
}

/**
 * @brief 起動、停止、クラッシュのイベントを記録する
 * @note デーモンが黙って終了することを防ぐため、COWORK_VM_DEBUGの設定に関係なく常に出力する
 */
function logLifecycle(event, detail) {
    const stack = detail && detail.stack
        ? detail.stack
        : (detail !== undefined ? String(detail) : '');
    writeLog('lifecycle', stack ? [event, stack] : [event]);
}

/** @brief デバッグが有効な場合のみdebugログを出力する */
function log(...args) {
    if (!DEBUG) return;
    writeLog('debug', args);
}

/** @brief errorログを出力する */
function logError(...args) {
    writeLog('error', args);
}

// ============================================================
// 長さ接頭辞付きJSONプロトコル (Windowsのpipeプロトコルと同一)
// ============================================================

/**
 * @brief 長さ接頭辞付きのJSONメッセージをソケットへ書き込む
 * @note 形式は4バイトのbig-endianの長さに続けてJSONのバイト列
 */
function writeMessage(socket, message) {
    const json = JSON.stringify(message);
    const jsonBuf = Buffer.from(json, 'utf8');
    const lenBuf = Buffer.alloc(4);
    lenBuf.writeUInt32BE(jsonBuf.length, 0);
    socket.write(Buffer.concat([lenBuf, jsonBuf]));
}

/**
 * @brief bufferから長さ接頭辞付きのJSONメッセージを1件取り出す
 * @returns { message, remaining }、データが揃っていない場合はnull
 */
function parseMessage(buffer) {
    if (buffer.length < 4) return null;
    const len = buffer.readUInt32BE(0);
    if (buffer.length < 4 + len) return null;
    const json = buffer.subarray(4, 4 + len).toString('utf8');
    const remaining = Buffer.from(buffer.subarray(4 + len));
    return { message: JSON.parse(json), remaining };
}

// ============================================================
// 共通の補助関数 (複数のbackendで使用する)
// ============================================================

/**
 * spawnする子プロセスの環境から除くキー
 * CLAUDECODEがあると"cannot be launched inside another session"エラーになる
 * ELECTRON_RUN_AS_NODEとELECTRON_NO_ASARはElectron内部用で、子プロセスを壊す
 */
const BLOCKED_ENV_KEYS = new Set([
    'CLAUDECODE', 'ELECTRON_RUN_AS_NODE', 'ELECTRON_NO_ASAR',
]);

/**
 * filterEnvで接頭辞CLAUDE_CODE_を除いた後も、process.envから引き継ぐキー
 * 上流のseA()はspawn RPCのparams.envで渡す想定だが、Linuxでは残る取得元がデーモンの継承したprocess.envのみのため、
 * フォールバックとして再追加する
 * appEnvに値がある場合はそちらを優先する
 *
 * 注意: process.envはデーモン起動時点の値のため、~/.claude/.credentials.jsonでトークンが更新されても、
 * デーモンを再起動するまで反映されない
 *
 * 参照: https://github.com/aaddrick/claude-desktop-debian/issues/482
 */
const FORWARDED_ENV_KEYS = ['CLAUDE_CODE_OAUTH_TOKEN'];

/**
 * @brief 環境変数から除外キーと指定した接頭辞のキーを取り除く
 */
function filterEnv(source, stripPrefixes = []) {
    const result = {};
    for (const [k, v] of Object.entries(source)) {
        if (BLOCKED_ENV_KEYS.has(k)) continue;
        if (stripPrefixes.some(p => k.startsWith(p))) continue;
        result[k] = v;
    }
    return result;
}

/**
 * @brief 環境変数に入れられるOAuthトークンかを判定する
 * @note NULを含む値は、Nodeのエラーメッセージに値ごと出力されるため除く
 */
function isUsableToken(token) {
    return typeof token === 'string' && token !== '' && !token.includes('\0');
}

/**
 * @brief HostBackend (buildSpawnEnv) とBwrapBackend.spawnが共有する基本の環境を作成する
 *
 * process.envから接頭辞CLAUDE_CODE_のキーを除き、appEnvを上書きしてTERMを固定した後、
 * FORWARDED_ENV_KEYSをフォールバックとして再追加する
 *
 * 再追加の条件は真偽値の判定ではなくundefinedかどうかの判定のため、appEnvで明示した空文字列は、
 * デーモンが継承した値より優先される (例: Foundryモードで「トークンなし」を示す場合)
 */
function buildBaseSpawnEnv(appEnv) {
    const mergedEnv = {
        ...filterEnv(process.env, ['CLAUDE_CODE_']),
        ...filterEnv(appEnv || {}),
        TERM: 'xterm-256color',
    };
    for (const key of FORWARDED_ENV_KEYS) {
        if (process.env[key] && mergedEnv[key] === undefined) {
            mergedEnv[key] = process.env[key];
        }
    }
    return mergedEnv;
}

/**
 * @brief NULを含む環境変数を拒否する
 * @note Nodeのエラー文は値ごと出力するため、鍵やトークンがログに残る前に拒否する
 *       bwrapへはNUL区切りの引数として渡すため、別の引数の混入も防ぐ
 */
function rejectNulInEnv(env) {
    for (const [name, value] of Object.entries(env)) {
        if (`${name}${value}`.includes('\0')) {
            throw new Error('Environment variable '
                + `${JSON.stringify(name)} contains a NUL byte`);
        }
    }
}

// ============================================================
// ゲストのパスの変換
// ============================================================

/**
 * @brief VMゲストのパス (/sessions/{id}/mnt/{name}[/rest]) をmountMapでホストのパスに変換する
 * @returns 変換後のパス、失敗した場合はnull
 */
function translateGuestPath(guestPath, mountMap) {
    if (!guestPath || !guestPath.startsWith('/sessions/')) return null;
    if (!mountMap || Object.keys(mountMap).length === 0) return null;

    const match = guestPath.match(
        /^\/sessions\/[^/]+\/mnt\/([^/]+)(\/.*)?$/
    );
    if (!match) return null;

    const mountName = match[1];
    const rest = match[2] || '';

    // Electronの正規化関数ta()は先頭のドットを除くため、
    // "skills"形式と".skills"形式の両方で検索する
    const hostBase = mountMap[mountName]
        || mountMap['.' + mountName]
        || mountMap[mountName.replace(/^\./, '')];
    if (!hostBase) {
        log(`translateGuestPath: no mapping for "${mountName}"`);
        return null;
    }

    const translated = rest ? path.join(hostBase, rest) : hostBase;
    const normalized = path.resolve(translated);

    // マウントの起点より外へのパストラバーサルを防ぐ
    if (normalized !== hostBase &&
        !normalized.startsWith(hostBase + path.sep)) {
        log(`translateGuestPath: traversal blocked: ${guestPath} -> ${normalized}`);
        return null;
    }

    log(`translateGuestPath: ${guestPath} -> ${normalized}`);
    return normalized;
}

/**
 * @brief アプリが送るsubpathをホストの絶対パスにする
 *
 * app.asarはpath.relative('/', 絶対パス)を送るため、'/'起点で戻す
 * 結果は$HOME外も指せるため、開く前や公開する前にvalidateSessionMount()を通すこと
 *
 * @param {string} subpath '/'からの相対パス (空なら$HOME)
 * @returns {string} 絶対パス
 * @see https://github.com/aaddrick/claude-desktop-debian/issues/373
 */
function resolveAppSubpath(subpath) {
    if (!subpath) return os.homedir();
    return path.resolve(path.join('/', subpath));
}

/**
 * @brief このデーモンが決めた名前 (.auto-memory等) を$HOME配下のパスにする
 * @param {string} name $HOMEからの相対名
 * @returns {string} 絶対パス
 */
function resolveHomeSubpath(name) {
    return path.resolve(path.join(os.homedir(), name));
}

/**
 * @brief pが$HOMEそのもの、またはその配下かを判定する
 * @note 設定上の$HOMEと実体を解決した$HOMEの両方で照合する
 *       (openSUSE MicroOS/Aeon等のimmutableなディストリビューションでは/home -> /var/home)
 */
function isUnderHome(p) {
    const home = os.homedir();
    let realHome = home;
    try { realHome = fs.realpathSync(home); } catch (_) {}
    /** @brief pがh自体またはh配下かを判定する */
    const under = (h) => p === h || p.startsWith(h + path.sep);
    return under(home) || under(realHome);
}

/**
 * @brief bwrapがパスを開く時のカーネルと同じ方法でシンボリックリンクを解決する
 *
 * まだ存在しないパスは、存在する最長の先頭部分まで解決する
 * これにより、作成後のパスがシンボリックリンクの親によって別の場所になることを隠せない
 * リンク先のないシンボリックリンクはリンクの内容を辿るため、リンク先が現れた後の実際の場所で判定できる
 * 上限の40はカーネル自身のリンク段数の上限で、ループでも必ず終了する
 * fsApiはspawn時の再検証とテスト用に差し替えられる
 */
function resolveExistingPrefix(p, fsApi = fs, depth = 0) {
    try {
        return fsApi.realpathSync(p);
    } catch (_) {
        if (depth < 40) {
            try {
                const target = fsApi.readlinkSync(p);
                return resolveExistingPrefix(
                    path.resolve(path.dirname(p), target), fsApi, depth + 1);
            } catch (_) { /* シンボリックリンクではない */ }
        }
        const parent = path.dirname(p);
        if (parent === p) return p;
        return path.join(resolveExistingPrefix(parent, fsApi, depth),
            path.basename(p));
    }
}

/**
 * @brief セッションがbindする前に、アプリが送るマウントのsubpathを検証する
 *
 * spawn時のadditionalMounts (buildMountRecords) と実行中のmountPath()の両方の経路で共有する
 * アプリが送るsubpathのまま受け取るため、".."の要素はpath.join()が正規化で消す前に検出できる
 *
 * 戻り値のパスをbindに使用する
 * カーネルと同じ方法で解決済み (resolveExistingPrefix、リンク先のないリンクを含む) のため、
 * 検証後にシンボリックリンクがbindの場所を移すことはできない
 * $HOME配下はまだ存在しなくてもよい (spawnが作成する)
 * $HOME外は何も作成しないため、既に存在するディレクトリが必要
 *
 * subpathはアプリの形式 (path.relative('/', 絶対パス)) として'/'起点で読む
 * 存在しないパスを$HOME配下へ読み替えることはしない
 *
 * @returns { valid: true, hostPath, offHome }または{ valid: false, reason }
 */
function validateSessionMount(subpath) {
    if (typeof subpath !== 'string' || !subpath) {
        return { valid: false, reason: 'empty subpath' };
    }
    if (subpath.split('/').includes('..')) {
        return { valid: false, reason: 'subpath must not contain ".." segments' };
    }
    const asRoot = resolveAppSubpath(subpath);
    const hostPath = resolveExistingPrefix(asRoot);
    for (const p of [asRoot, hostPath]) {
        if (checkForbiddenMountPath(p)) {
            return { valid: false, reason: `forbidden path: ${p}` };
        }
    }
    if (isUnderHome(hostPath)) {
        return { valid: true, hostPath, offHome: false };
    }
    let isDir = false;
    try { isDir = fs.statSync(hostPath).isDirectory(); } catch (_) {}
    if (!isDir) {
        return {
            valid: false,
            reason: `outside $HOME and not an existing directory: ${hostPath}`,
        };
    }
    return { valid: true, hostPath, offHome: true };
}

/**
 * @brief mountBinds (以前のmountPath()呼び出し) とadditionalMounts (spawnの引数) から、
 *        マウント名ごとのhostPath、mode、hideの記録を作成する
 * @note additionalMountsの項目はmountBindsより優先する
 */
function buildMountRecords(additionalMounts, mountBinds, mountOptions) {
    const records = {};
    /** @brief マウント名に対応するオプションを取得する (なければ空オブジェクト) */
    const optFor = (name) => {
        if (!mountOptions) return {};
        if (typeof mountOptions.get === 'function') {
            return mountOptions.get(name) || {};
        }
        return mountOptions[name] || {};
    };
    if (mountBinds) {
        const entries = (typeof mountBinds.entries === 'function')
            ? mountBinds.entries()
            : Object.entries(mountBinds);
        for (const [name, hostPath] of entries) {
            const o = optFor(name);
            records[name] = { hostPath, mode: o.mode, hide: o.hide };
        }
    }
    if (additionalMounts) {
        for (const [name, info] of Object.entries(additionalMounts)) {
            if (!info || !info.path) continue;
            const check = validateSessionMount(info.path);
            if (!check.valid) {
                log(`buildMountRecords: rejecting "${name}": ${check.reason}`);
                continue;
            }
            if (check.offHome) {
                log(`buildMountRecords: accepting off-home mount "${name}": ${check.hostPath}`);
            }
            records[name] = { hostPath: check.hostPath, mode: info.mode, hide: info.hide };
        }
    }
    return records;
}

/** @brief マウントの記録をマウント名からhostPathへの対応にする */
function hostPathMap(mountRecords) {
    const map = {};
    for (const [name, rec] of Object.entries(mountRecords)) {
        map[name] = rec.hostPath;
    }
    return map;
}

/**
 * @brief mountMapから主となるユーザのマウント名を探す
 *
 * ドットで始まるマウント (.claude、.auto-memory等) とuploadsを除いた最初のキーを返す
 * Electronアプリが/mnt/{name}を含まないセッションルートのパスを送る場合に、
 * resolveWorkDir (HostBackend) とBwrapBackend.spawnが、ユーザが選んだプロジェクトフォルダからcwdを決めるのに使用する
 *
 * @returns マウント名の文字列、ユーザのマウントがない場合はnull
 */
function findPrimaryMount(mountMap) {
    if (!mountMap) return null;
    return Object.keys(mountMap).find(
        n => !n.startsWith('.') && n !== 'uploads',
    ) || null;
}

/**
 * @brief spawnする子プロセス用の環境を組み立てる
 *
 * 除外キーを除いたデーモンの環境にアプリの環境を重ね、
 * CLAUDE_CONFIG_DIRとCLAUDE_COWORK_MEMORY_PATH_OVERRIDEのゲストのパスをmountMapで変換する
 */
function buildSpawnEnv(appEnv, mountMap) {
    const mergedEnv = buildBaseSpawnEnv(appEnv);

    // CLAUDE_CONFIG_DIRをゲストのパスからホストのパスに変換する
    // 変換できない場合は削除し、Claude Codeに~/.claude/を使用させる
    if (mergedEnv.CLAUDE_CONFIG_DIR) {
        if (mergedEnv.CLAUDE_CONFIG_DIR.startsWith('/sessions/')) {
            // ゲストのパスをホストのパスに変換する
            const translated = translateGuestPath(
                mergedEnv.CLAUDE_CONFIG_DIR, mountMap
            );
            if (translated === null) {
                // 対応するマウントがない
                // nullを代入すると子プロセスには文字列"null"が設定ディレクトリに見えるため、削除する
                log(`buildSpawnEnv: no mount for CLAUDE_CONFIG_DIR, removing: ${mergedEnv.CLAUDE_CONFIG_DIR}`);
                delete mergedEnv.CLAUDE_CONFIG_DIR;
            } else if (translated !== mergedEnv.CLAUDE_CONFIG_DIR) {
                log(`buildSpawnEnv: translated CLAUDE_CONFIG_DIR: ${mergedEnv.CLAUDE_CONFIG_DIR} -> ${translated}`);
                mergedEnv.CLAUDE_CONFIG_DIR = translated;
            }
        } else {
            // ホストのパスは、app.asar側のpath.join(homedir, rootRelativeSubpath)で二重になることがある
            // 相対部分を取り出し、'/'起点のパスとして読んで再び$HOME配下になる場合のみ、二重化していたと判断する
            // それ以外 (~/.claude) は、そのままで正しい
            const homeDir = os.homedir();
            if (mergedEnv.CLAUDE_CONFIG_DIR.startsWith(homeDir + path.sep)) {
                const relative = mergedEnv.CLAUDE_CONFIG_DIR.slice(homeDir.length + 1);
                const fixed = resolveAppSubpath(relative);
                const doubled = fixed === homeDir ||
                    fixed.startsWith(homeDir + path.sep);
                if (doubled && fixed !== mergedEnv.CLAUDE_CONFIG_DIR) {
                    log(`buildSpawnEnv: fixed doubled CLAUDE_CONFIG_DIR: ${mergedEnv.CLAUDE_CONFIG_DIR} -> ${fixed}`);
                    mergedEnv.CLAUDE_CONFIG_DIR = fixed;
                }
            }
        }
    }

    // CLAUDE_COWORK_MEMORY_PATH_OVERRIDEをゲストのパスからホストのパスに変換する
    // Electronアプリはbackendに関係なく/sessions/{id}/mnt/.auto-memoryを設定するが、HostBackendには/sessions/がない
    // まずtranslateGuestPathを試す (additionalMountsで.auto-memoryがmountMapにある場合は成功する)
    // 失敗した場合は、resolveHomeSubpath()でマウント名の部分を$HOME配下に解決し、
    // 書き込み可能なホストの場所 (通常は~/.auto-memory) にする
    if (mergedEnv.CLAUDE_COWORK_MEMORY_PATH_OVERRIDE) {
        const memPath = mergedEnv.CLAUDE_COWORK_MEMORY_PATH_OVERRIDE;
        if (memPath.startsWith('/sessions/')) {
            const translated = translateGuestPath(memPath, mountMap);
            if (translated) {
                log(`buildSpawnEnv: translated CLAUDE_COWORK_MEMORY_PATH_OVERRIDE: ${memPath} -> ${translated}`);
                mergedEnv.CLAUDE_COWORK_MEMORY_PATH_OVERRIDE = translated;
            } else {
                // .auto-memoryはCowork内部のパスで、通常はadditionalMountsに含まれない
                // マウント名 (と後続のsubpath) を取り出し、$HOME配下に解決する
                const match = memPath.match(
                    /^\/sessions\/[^/]+\/mnt\/([^/]+)(\/.*)?$/
                );
                if (match) {
                    const hostPath = path.join(
                        resolveHomeSubpath(match[1]),
                        match[2] || ''
                    );
                    log(`buildSpawnEnv: resolved CLAUDE_COWORK_MEMORY_PATH_OVERRIDE via fallback: ${memPath} -> ${hostPath}`);
                    mergedEnv.CLAUDE_COWORK_MEMORY_PATH_OVERRIDE = hostPath;
                } else {
                    log(`buildSpawnEnv: could not translate CLAUDE_COWORK_MEMORY_PATH_OVERRIDE, removing: ${memPath}`);
                    delete mergedEnv.CLAUDE_COWORK_MEMORY_PATH_OVERRIDE;
                }
            }
        }
    }
    return mergedEnv;
}

/**
 * @brief --allowedToolsと--disallowedToolsのCSV値を、丸括弧を考慮して項目に分割する
 * @note ツールのパターンは括弧内にカンマを含むことがある (例: "Bash(npm test, npm build)")
 *       単純に","で分割すると壊れる
 * @returns 項目の配列 (前後の空白は除かない)
 */
function splitToolList(csv) {
    const result = [];
    if (!csv) return result;
    let depth = 0;
    let start = 0;
    for (let i = 0; i < csv.length; i++) {
        const ch = csv[i];
        if (ch === '(') depth++;
        else if (ch === ')') depth = Math.max(0, depth - 1);
        else if (ch === ',' && depth === 0) {
            result.push(csv.slice(start, i));
            start = i + 1;
        }
    }
    result.push(csv.slice(start));
    return result;
}

/**
 * @brief ツール権限のCSV文字列 (--allowedToolsの値等) に埋め込まれたVMゲストのパスを変換する
 *
 * 各項目は"Tool" (そのまま通す) か"Tool(pattern)" (patternが/sessions/のゲストパスに見える場合は変換する)
 * ホストのパスに対応付けられない項目は除く
 * 決して一致しない権限ルールは、存在しないルールより悪いため
 *
 * 防御として先頭の重複したスラッシュを正規化する
 * (Electronアプリは上流のpath.join('/', ...)が絶対パスに適用されるため"//sessions/..."を出力する)
 */
function translateEmbeddedGuestPaths(csv, mountMap) {
    if (!csv) return csv;
    const out = [];
    for (const entry of splitToolList(csv)) {
        const m = entry.match(/^(\w+)\(([^)]+)\)$/);
        if (!m) {
            out.push(entry);
            continue;
        }
        const tool = m[1];
        const normalized = m[2].replace(/^\/+/, '/');
        if (!normalized.startsWith('/sessions/')) {
            out.push(entry);
            continue;
        }
        const translated = translateGuestPath(normalized, mountMap || {});
        if (!translated) {
            log(`translateEmbeddedGuestPaths: dropping "${entry}" (no host mapping)`);
            continue;
        }
        log(`translateEmbeddedGuestPaths: ${entry} -> ${tool}(${translated})`);
        out.push(`${tool}(${translated})`);
    }
    return out.join(',');
}

/**
 * @brief 引数内のVMゲストのパス (/sessions/...) をmountMapでホストのパスに変換する
 *
 * 2種類のflagを扱う
 *   - 単一パスのflag (--add-dir、--plugin-dir): 値は1つのゲストパス
 *     変換に失敗した場合はflagと値の組を除く
 *   - ツール一覧のflag (--allowedTools、--disallowedTools): 値は"Tool"や"Tool(pattern)"のCSV
 *     各項目を個別に変換し、失敗した項目はCSVから除くがflagは残す
 */
function cleanSpawnArgs(rawArgs, mountMap) {
    const cleanArgs = [];
    const guestPathFlags = new Set(['--add-dir', '--plugin-dir']);
    const toolListFlags = new Set(['--allowedTools', '--disallowedTools']);
    for (let i = 0; i < rawArgs.length; i++) {
        const flag = rawArgs[i];
        const value = rawArgs[i + 1];

        if (guestPathFlags.has(flag) &&
            i + 1 < rawArgs.length &&
            value.startsWith('/sessions/')) {
            let hostPath = translateGuestPath(value, mountMap);
            if (hostPath) {
                // --plugin-dirにはskills/のサブディレクトリではなくプラグインのルートが必要なため、
                // 親を辿って探す
                if (flag === '--plugin-dir') {
                    hostPath = resolvePluginRoot(
                        hostPath, os.homedir()
                    );
                }
                log(`cleanSpawnArgs: translated ${flag} ${value} -> ${hostPath}`);
                cleanArgs.push(flag, hostPath);
            } else {
                log(`cleanSpawnArgs: removing ${flag} ${value} (no host mapping)`);
            }
            i++;
            continue;
        }

        if (toolListFlags.has(flag) && i + 1 < rawArgs.length) {
            cleanArgs.push(
                flag,
                translateEmbeddedGuestPaths(value, mountMap),
            );
            i++;
            continue;
        }

        cleanArgs.push(flag);
    }
    return cleanArgs;
}

/**
 * @brief pluginPathから親を辿ってプラグインのルートを探す
 *
 * ルートは.claude-plugin/plugin.jsonまたはmanifest.jsonがあるディレクトリ
 * 調べるのはpluginPathと親2階層までの最大3ディレクトリで、mountBaseより上へは辿らない
 *
 * @returns ルートのパス、見つからない場合はpluginPath
 */
function resolvePluginRoot(pluginPath, mountBase) {
    let candidate = pluginPath;
    for (let i = 0; i < 3; i++) {
        try {
            const hasPluginJson = fs.existsSync(
                path.join(candidate, '.claude-plugin', 'plugin.json')
            );
            const hasManifest = fs.existsSync(
                path.join(candidate, 'manifest.json')
            );
            if (hasPluginJson || hasManifest) {
                if (candidate !== pluginPath) {
                    log(`resolvePluginRoot: adjusted ${pluginPath} -> ${candidate}`);
                }
                return candidate;
            }
        } catch (_) {
            break;
        }
        const parent = path.dirname(candidate);
        if (parent === candidate) break;
        if (mountBase &&
            parent !== mountBase &&
            !parent.startsWith(mountBase + path.sep)) break;
        candidate = parent;
    }
    return pluginPath;
}

/**
 * @brief spawnの引数から作業ディレクトリを決める
 * @note ゲストのパスはmountMapで変換する
 *       変換に失敗した場合は主マウント、それもない場合はhomeディレクトリを使用する
 *       決めたディレクトリが存在しない場合もhomeディレクトリを使用する
 */
function resolveWorkDir(cwd, mountMap) {
    let workDir = cwd || os.homedir();
    if (cwd && cwd.startsWith('/sessions/')) {
        const translated = translateGuestPath(cwd, mountMap || {});
        if (translated) {
            log(`resolveWorkDir: translated "${cwd}" -> "${translated}"`);
            workDir = translated;
        } else {
            // セッションルートのパス (例: /sessions/bold-sharp-clarke) は/mnt/を含まないため、
            // translateGuestPathでは解決できない
            // BwrapBackendのspawn時と同じく、主となるユーザのマウントからcwdを決める
            const primaryMount = findPrimaryMount(mountMap);
            if (primaryMount && mountMap[primaryMount]) {
                log(`resolveWorkDir: session root "${cwd}", using primary mount "${primaryMount}" -> "${mountMap[primaryMount]}"`);
                workDir = mountMap[primaryMount];
            } else {
                log(`resolveWorkDir: cwd is VM guest path "${cwd}", no primary mount found, using home dir`);
                workDir = os.homedir();
            }
        }
    }

    if (!fs.existsSync(workDir)) {
        log(`resolveWorkDir: cwd "${workDir}" does not exist, using home dir`);
        workDir = os.homedir();
    }

    return workDir;
}

/**
 * @brief subpathとversionからSDKのバイナリのパスを解決する
 * @returns 存在して実行可能な場合はそのパス、それ以外はnull
 */
function resolveSdkBinary(sdkSubpath, version, label) {
    if (!sdkSubpath || !version) return null;
    const check = validateSessionMount(sdkSubpath);
    if (!check.valid) {
        log(`${label}: SDK path rejected: ${check.reason}`);
        return null;
    }
    const candidatePath = path.join(
        resolveAppSubpath(sdkSubpath), version, 'claude'
    );
    try {
        fs.accessSync(candidatePath, fs.constants.X_OK);
        log(`${label}: SDK binary found: ${candidatePath}`);
        return candidatePath;
    } catch (e) {
        log(`${label}: SDK binary not found: ${candidatePath}`);
        return null;
    }
}

/**
 * @brief 実際に実行するコマンドのバイナリを決める
 *
 * 優先順: 1) SDKのバイナリ (basenameがclaudeの場合のみ)、2) 指定されたcommandのパス、3) which
 *
 * @returns { command, error }、コマンドが見つからない場合はerrorを設定する
 */
function resolveCommand(command, sdkBinaryPath) {
    const basename = path.basename(command);

    if (basename === 'claude' &&
            sdkBinaryPath && fs.existsSync(sdkBinaryPath)) {
        log(`resolveCommand: using SDK binary: ${sdkBinaryPath}`);
        return { command: sdkBinaryPath, error: null };
    }

    if (fs.existsSync(command)) {
        return { command, error: null };
    }

    try {
        const resolved = execFileSync('which', [basename],
            { encoding: 'utf-8' }).trim();
        log(`resolveCommand: resolved via which: ${resolved}`);
        return { command: resolved, error: null };
    } catch (e) {
        return { command: null, error: `${command} not found` };
    }
}

/**
 * @brief 指定したパスが実行可能なファイルかを判定する
 * @note 壊れたシンボリックリンク、ディレクトリ、実行権限のないファイルを除き、
 *       古いインストールの残骸をバイナリと見なさない
 */
function isExecutableFile(p) {
    try {
        const st = fs.statSync(p);
        if (!st.isFile()) return false;
        fs.accessSync(p, fs.constants.X_OK);
        return true;
    } catch (_) {
        return false;
    }
}

/**
 * @brief virtiofsdのバイナリを探す
 *
 * virtiofsdはDebianとUbuntuでは/usr/libexec/virtiofsd、
 * Arch、CachyOS、Manjaroでは/usr/lib/virtiofsdに置かれる
 * どちらも既定のPATHにないため、導入済みでもspawn('virtiofsd', ...)はENOENTになる
 * ゲストはホストのフォルダをvirtiofsでのみマウントするため、KvmBackendはvirtiofsdがないと起動を拒否する
 *
 * 探索順 (scripts/doctor.sh::_find_virtiofsdと同じ):
 *   1. COWORK_VM_VIRTIOFSD_BIN: ユーザの明示的な指定
 *   2. PATH (whichで検索)
 *   3. 既知のインストール先
 *
 * @returns バイナリの絶対パス、見つからない場合はnull
 */
function findVirtiofsd() {
    const override = process.env.COWORK_VM_VIRTIOFSD_BIN;
    if (override) {
        return isExecutableFile(override) ? override : null;
    }

    try {
        const onPath = execFileSync('which', ['virtiofsd'],
            { encoding: 'utf-8', stdio: ['ignore', 'pipe', 'ignore'] }
        ).trim();
        if (onPath && isExecutableFile(onPath)) return onPath;
    } catch (_) { /* 次の候補パスの確認へ進む */ }

    for (const p of [
        '/usr/libexec/virtiofsd',   // deb/rpm系
        '/usr/lib/qemu/virtiofsd',  // 旧Debian
        '/usr/lib/virtiofsd',       // Arch/CachyOS/Manjaro
    ]) {
        if (isExecutableFile(p)) return p;
    }
    return null;
}

// ============================================================
// bwrapのマウント設定
// ============================================================

const FORBIDDEN_MOUNT_PATHS = new Set(['/', '/proc', '/dev', '/sys']);

/** @brief マウントが禁止されたパスなら理由を返し、それ以外はnullを返す */
function checkForbiddenMountPath(p) {
    if (FORBIDDEN_MOUNT_PATHS.has(p)) {
        return `Path is forbidden: ${p}`;
    }
    for (const forbidden of FORBIDDEN_MOUNT_PATHS) {
        if (forbidden !== '/' && p.startsWith(forbidden + '/')) {
            return `Path is under forbidden path: ${forbidden}`;
        }
    }
    return null;
}

/** @brief ユーザ設定のマウントパスを検証し、{ valid, reason }を返す */
function validateMountPath(mountPath, opts) {
    opts = opts || {};
    if (!mountPath || !path.isAbsolute(mountPath)) {
        return { valid: false, reason: 'Path must be absolute' };
    }

    const normalized = path.resolve(mountPath);

    const normalizedErr = checkForbiddenMountPath(normalized);
    if (normalizedErr) {
        return { valid: false, reason: normalizedErr };
    }

    // path.resolve()はシンボリックリンクを解決する前に'..'を消すが、
    // bwrapは生の文字列を受け取り、カーネルはシンボリックリンクの後に'..'を適用する
    if (mountPath.split('/').includes('..')) {
        return { valid: false, reason: 'Path must not contain ".." segments' };
    }

    // カーネルと同じ方法でシンボリックリンクを解決する (リンク先のないリンクを含む)
    const resolved = resolveExistingPrefix(normalized);

    if (resolved !== normalized) {
        const resolvedErr = checkForbiddenMountPath(resolved);
        if (resolvedErr) {
            return { valid: false, reason: `Symlink resolves to forbidden path: ${resolved}` };
        }
    }

    if (opts.readWrite && !isUnderHome(resolved)) {
        return { valid: false, reason: 'Read-write mounts must be under $HOME' };
    }

    return { valid: true };
}

/** @brief 設定ファイルからcoworkBwrapMountsを読み込み、検証済みの項目のみを返す */
function loadBwrapMountsConfig(configPath, logFn) {
    const warn = logFn || log;
    const empty = {
        additionalROBinds: [],
        additionalBinds: [],
        disabledDefaultBinds: [],
    };

    if (!configPath) {
        configPath = path.join(
            process.env.HOME || os.homedir(),
            '.config', 'Claude', 'claude_desktop_linux_config.json'
        );
    }

    let raw;
    try {
        raw = JSON.parse(fs.readFileSync(configPath, 'utf8'));
    } catch (_) {
        return empty;
    }

    const mounts = raw && raw.preferences && raw.preferences.coworkBwrapMounts;
    if (!mounts || typeof mounts !== 'object') {
        return empty;
    }

    /** @brief 検証に通るマウント指定のみを残す */
    function filterMounts(arr, readWrite) {
        if (!Array.isArray(arr)) return [];
        return arr.filter(p => {
            // 文字列の形式: "/path" → /pathを/pathへbindする
            if (typeof p === 'string') {
                const r = validateMountPath(p, { readWrite });
                if (!r.valid) {
                    warn(`BwrapConfig: rejected mount "${p}": ${r.reason}`);
                }
                return r.valid;
            }
            // オブジェクトの形式: { src, dst } → srcをdstへbindする (異なるパス)
            if (p && typeof p === 'object'
                && typeof p.src === 'string' && typeof p.dst === 'string') {
                const srcRes = validateMountPath(p.src, { readWrite });
                if (!srcRes.valid) {
                    warn(`BwrapConfig: rejected mount src "${p.src}": ${srcRes.reason}`);
                    return false;
                }
                // dstはsandbox内のパスのため、$HOMEの制約を適用しない
                // ({src,dst}は$HOME外へ対応付けるための形式)
                const dstRes = validateMountPath(p.dst, { readWrite: false });
                if (!dstRes.valid) {
                    warn(`BwrapConfig: rejected mount dst "${p.dst}": ${dstRes.reason}`);
                    return false;
                }
                return true;
            }
            return false;
        });
    }

    return {
        additionalROBinds: filterMounts(mounts.additionalROBinds, false),
        additionalBinds: filterMounts(mounts.additionalBinds, true),
        disabledDefaultBinds: Array.isArray(mounts.disabledDefaultBinds)
            ? mounts.disabledDefaultBinds
                .filter(p => {
                    if (typeof p !== 'string') return false;
                    if (!path.isAbsolute(p)) {
                        warn(`BwrapConfig: rejected disabled path "${p}": Path must be absolute`);
                        return false;
                    }
                    const normalized = path.resolve(p);
                    if (CRITICAL_MOUNTS.has(normalized)) {
                        warn(`BwrapConfig: cannot disable critical mount: ${normalized}`);
                        return false;
                    }
                    return true;
                })
                .map(p => path.resolve(p))
            : [],
    };
}

const CRITICAL_MOUNTS = new Set(['/', '/dev', '/proc']);

/**
 * @brief セッション用の既定のbwrap引数を作成する
 * @note 空のtmpfsをルートにし、必要なシステムパスのみを読み取り専用でbindする
 *       ユーザ設定はmergeBwrapArgsで上に重ねる
 */
function buildDefaultBwrapArgs() {
    const args = [
        '--tmpfs', '/',
        '--ro-bind', '/usr', '/usr',
        '--ro-bind', '/etc', '/etc',
        '--dev', '/dev',
        '--proc', '/proc',
        '--tmpfs', '/tmp',
        '--tmpfs', '/run',
    ];

    // /bin、/lib、/lib64、/sbinを扱う
    // merged-usrのディストリビューション (Fedora、新しいDebian/Ubuntu、openSUSE) では/usrへのシンボリックリンク
    // それ以外では実ディレクトリのため、個別にマウントする
    for (const dir of ['/bin', '/lib', '/lib64', '/sbin']) {
        try {
            const target = fs.readlinkSync(dir);
            args.push('--symlink', target, dir);
        } catch (_) {
            if (fs.existsSync(dir)) {
                args.push('--ro-bind', dir, dir);
            }
        }
    }

    return args;
}

// アプリが送るマウントモード: 基本のアクセスレベル ("ro"、"rw"、"rwd") に、
// フォルダが保護対象のsubpathを持つ場合は"+hide"、その中にleaf globがある場合は"+hide+glob"が付く
// bindの種類は基本のレベルのみで決まるため、"ro+hide"は読み取り専用のまま扱う
// モードがない場合は従来の読み書き可能を既定にし、認識できないモードは安全側の読み取り専用にする
const MOUNT_MODE_BASES = new Set(['ro', 'rw', 'rwd']);

/** @brief マウントモードをbindの種類と基本レベルに変換する */
function parseMountMode(mode) {
    if (mode === undefined || mode === null || mode === '') {
        return { bindType: '--bind', base: 'rw', known: true };
    }
    const base = String(mode).split('+')[0];
    if (!MOUNT_MODE_BASES.has(base)) {
        return { bindType: '--ro-bind', base: 'ro', known: false };
    }
    return {
        bindType: base === 'ro' ? '--ro-bind' : '--bind',
        base,
        known: true,
    };
}

/**
 * @brief アプリの保護subpath一覧のleaf globを正規表現にする
 * @note 特殊文字は"*"と"?"のみで、アプリの判定と同じく大文字と小文字を区別しない
 */
function leafGlobToRegExp(glob) {
    const body = glob.split('').map((c) => {
        if (c === '*') return '[^/]*';
        if (c === '?') return '[^/]';
        return c.replace(/[\\^$.|+()[\]{}]/g, '\\$&');
    }).join('');
    return new RegExp(`^${body}$`, 'i');
}

/**
 * @brief マウント内の保護対象のsubpathを隠すbwrap引数を作成する
 *
 * アプリは許可した全フォルダについて、隠す対象のhide一覧 (認証情報の保存先、鍵、ブラウザのプロファイル) を計算する
 * 各項目はマウントのルートからの相対で、固定の場所は{ path }、
 * 末尾の要素がglobのものは{ path, match: "leaf-glob" }
 * 保護対象のディレクトリは空の読み取り専用tmpfsで、ファイルは/dev/nullで覆う
 * パスは先にホスト上で解決するため、マウント内のシンボリックリンクはリンク先を隠す
 * マウント外へ出るリンクはこのマウントからは到達できないため飛ばす
 *
 * 不正な項目が1つでもある場合はマウント全体を失敗にする
 * (アプリも保護一覧を計算できなかったフォルダはマウントしない)
 *
 * fsApi (statSync、realpathSync、readdirSync) はテスト用に差し替えられる
 *
 * @returns { ok: true, args, hidden }または{ ok: false, reason }
 */
function buildHideArgs(hostRoot, guestRoot, hide, fsApi = fs) {
    if (hide === undefined || hide === null) {
        return { ok: true, args: [], hidden: [] };
    }
    if (!Array.isArray(hide)) {
        return { ok: false, reason: 'hide is not a list' };
    }
    const wanted = new Set();
    for (const entry of hide) {
        const rel = entry && typeof entry.path === 'string'
            ? entry.path : '';
        const segs = rel.split('/');
        if (!rel || rel.startsWith('/')
            || segs.some((s) => s === '' || s === '.' || s === '..')) {
            return {
                ok: false,
                reason: `invalid hide path ${JSON.stringify(rel)}`,
            };
        }
        if (entry.match === undefined) {
            wanted.add(rel);
            continue;
        }
        if (entry.match !== 'leaf-glob') {
            return {
                ok: false,
                reason: `unknown hide match ${JSON.stringify(entry.match)}`,
            };
        }
        const dirRel = segs.slice(0, -1).join('/');
        const re = leafGlobToRegExp(segs[segs.length - 1]);
        let names = [];
        try {
            names = fsApi.readdirSync(path.join(hostRoot, dirRel));
        } catch (_) { /* ディレクトリがない: 隠すものはない */ }
        for (const n of names) {
            if (re.test(n)) wanted.add(dirRel ? `${dirRel}/${n}` : n);
        }
    }

    let realRoot;
    try {
        realRoot = fsApi.realpathSync(hostRoot);
    } catch (e) {
        return { ok: false, reason: `mount root unresolvable: ${e.message}` };
    }
    const args = [];
    const hidden = [];
    const seen = new Set();
    const resolvedEntries = [];
    for (const rel of [...wanted].sort()) {
        let real;
        try {
            real = fsApi.realpathSync(path.join(hostRoot, rel));
        } catch (_) {
            continue; // 存在しないかリンク先がない: 読めるものはない
        }
        if (real === realRoot || !real.startsWith(realRoot + path.sep)) {
            continue; // このマウントの外に解決される
        }
        const inside = path.relative(realRoot, real);
        if (seen.has(inside)) continue;
        let isDir;
        try {
            isDir = fsApi.statSync(real).isDirectory();
        } catch (_) {
            continue; // realpathの後に削除された: 読めるものはない
        }
        seen.add(inside);
        resolvedEntries.push({ inside, isDir, real });
    }
    const kept = resolvedEntries.filter((e) => {
        for (const o of resolvedEntries) {
            if (o === e || !o.isDir) continue;
            if (e.inside === o.inside) continue;
            if (e.inside.startsWith(o.inside + path.sep)) return false;
        }
        return true;
    });
    for (const e of kept) {
        const dest = `${guestRoot}/${e.inside.split(path.sep).join('/')}`;
        if (e.isDir) {
            args.push('--tmpfs', dest, '--remount-ro', dest);
        } else {
            args.push('--ro-bind', '/dev/null', dest);
        }
        hidden.push(e.inside);
    }
    return { ok: true, args, hidden };
}

/** @brief spawn直前にホストのマウント元を再検証し、解決後のパスを返す */
function revalidateHostMount(hostPath, fsApi) {
    const api = fsApi || fs;
    if (typeof hostPath !== 'string' || !hostPath || !path.isAbsolute(hostPath)) {
        return { valid: false, reason: 'Path must be absolute' };
    }
    const normalized = path.resolve(hostPath);
    const normErr = checkForbiddenMountPath(normalized);
    if (normErr) {
        return { valid: false, reason: normErr };
    }
    const real = resolveExistingPrefix(normalized, api);
    if (real !== normalized) {
        const realErr = checkForbiddenMountPath(real);
        if (realErr) {
            return { valid: false, reason: `Symlink resolves to forbidden path: ${real}` };
        }
    }
    if (isUnderHome(real)) {
        return { valid: true, realPath: real };
    }
    try {
        const st = api.statSync(real);
        if (st.isDirectory()) {
            return { valid: true, realPath: real };
        }
    } catch (_) { /* 既存のディレクトリではない */ }
    return { valid: false, reason: `outside $HOME and not an existing directory: ${real}` };
}

/** @brief マウント元をfdで開き、開いた実体が検証したパスと一致することを確かめる */
function openMountFd(realPath, fsApi) {
    const api = fsApi || fs;
    let st = null;
    try {
        st = api.statSync(realPath);
    } catch (e) {
        return { ok: false, reason: `stat failed: ${e.message}` };
    }
    const isDir = st.isDirectory();
    const C = api.constants || fs.constants;
    const flags = isDir
        ? (C.O_RDONLY | C.O_DIRECTORY | C.O_NOFOLLOW)
        : (C.O_RDONLY | C.O_NOFOLLOW);
    let fd;
    try {
        fd = api.openSync(realPath, flags);
    } catch (e) {
        return { ok: false, reason: `open failed: ${e.message}` };
    }
    try {
        const target = api.readlinkSync('/proc/self/fd/' + fd);
        if (target !== realPath) {
            try { api.closeSync(fd); } catch (_) {}
            return { ok: false, reason: `fd target mismatch: ${target} != ${realPath}` };
        }
        const fst = api.fstatSync(fd);
        if (st.dev !== undefined && fst.dev !== undefined &&
            (fst.dev !== st.dev || fst.ino !== st.ino)) {
            try { api.closeSync(fd); } catch (_) {}
            return { ok: false, reason: 'fd dev/ino mismatch' };
        }
    } catch (e) {
        try { api.closeSync(fd); } catch (_) {}
        return { ok: false, reason: e.message };
    }
    return { ok: true, fd, isDir };
}

/**
 * @brief デーモンのPATHからbwrapの絶対パスを探す
 * @returns 絶対パス、見つからない場合はnull
 */
function findBwrap() {
    for (const dir of (process.env.PATH || '').split(path.delimiter)) {
        if (!path.isAbsolute(dir)) continue;
        const candidate = path.join(dir, 'bwrap');
        try {
            fs.accessSync(candidate, fs.constants.X_OK);
            if (fs.statSync(candidate).isFile()) return candidate;
        } catch (_) { /* このディレクトリにはない */ }
    }
    return null;
}

/**
 * 動作確認と起動で同じbwrapを使用するため、デーモンの起動時に1回のみ決める
 * 名前で起動すると、spawn RPCのenvにあるPATHで別の実行ファイルに差し替えられる
 */
const BWRAP_PATH = findBwrap();

let _bindFdSupportCache = null;

/** @brief bwrapが--bind-fdに対応しているかを判定する (結果はキャッシュする) */
function bwrapSupportsBindFd() {
    if (_bindFdSupportCache === null) {
        let help;
        try {
            help = execFileSync(BWRAP_PATH, ['--help'],
                { encoding: 'utf8', env: {}, stdio: ['ignore', 'pipe', 'pipe'] });
        } catch (e) {
            // --helpが非0で終了しても、出力があれば判定できる
            help = `${e.stdout || ''}${e.stderr || ''}`;
        }
        _bindFdSupportCache = help.includes('--bind-fd');
    }
    return _bindFdSupportCache;
}

/** @brief --bind-fd対応の判定結果を差し替える (テスト用、undefinedで未判定に戻す) */
function _setBwrapBindFdCache(value) {
    _bindFdSupportCache = value === undefined ? null : !!value;
}

/** @brief 接続フォルダのbwrap引数と、子プロセスへ渡すfdの一覧を作成する */
function buildSessionMountArgs(mountRecords, sessionMnt, opts) {
    const o = opts || {};
    const fsApi = o.fsApi || fs;
    const supportsFd = !!o.supportsFd;
    const firstFd = o.firstFd || 3;
    const logFn = o.logFn || log;
    const args = [];
    const fdList = [];
    const boundMounts = {};
    let nextFd = firstFd;
    for (const [mountName, rec] of Object.entries(mountRecords || {})) {
        const hostPath = rec && rec.hostPath;
        if (!hostPath) continue;
        const rev = revalidateHostMount(hostPath, fsApi);
        if (!rev.valid) {
            logFn(`BwrapBackend spawn: dropping ${mountName}: ${rev.reason}`);
            continue;
        }
        const realPath = rev.realPath;
        const { bindType, known } = parseMountMode(rec.mode);
        if (!known) {
            logFn(`BwrapBackend spawn: unknown mode ${JSON.stringify(rec.mode)} for ${mountName}, binding read-only`);
        }
        const guestPath = `${sessionMnt}/${mountName}`;
        const hidden = buildHideArgs(realPath, guestPath, rec.hide, fsApi);
        if (!hidden.ok) {
            logFn(`BwrapBackend spawn: not mounting ${mountName}: ${hidden.reason}`);
            continue;
        }
        let bindFlag = bindType;
        let source = realPath;
        if (supportsFd) {
            const opened = openMountFd(realPath, fsApi);
            if (!opened.ok) {
                logFn(`BwrapBackend spawn: not mounting ${mountName}: ${opened.reason}`);
                continue;
            }
            const childFd = nextFd++;
            bindFlag = bindType === '--ro-bind' ? '--ro-bind-fd' : '--bind-fd';
            source = String(childFd);
            fdList.push({ childFd, hostFd: opened.fd });
        }
        args.push(bindFlag, source, guestPath, ...hidden.args);
        boundMounts[mountName] = realPath;
        logFn(`BwrapBackend spawn: mount ${mountName}: ${realPath} -> ${guestPath} (${rec.mode || 'rw'}, ${hidden.hidden.length} hidden)`);
    }
    return { args, fdList, boundMounts };
}

// buildDefaultBwrapArgsが使用するflagと、その引数の数
const DEFAULT_FLAG_ARITY = {
    '--tmpfs': 1, '--dev': 1, '--proc': 1, '--ro-bind': 2, '--symlink': 2,
};

/** @brief 既定のbwrap引数に、無効化と追加マウントのユーザ設定を反映する */
function mergeBwrapArgs(defaultArgs, config) {
    const result = [];
    const disabled = new Set(
        config.disabledDefaultBinds.filter(p => !CRITICAL_MOUNTS.has(p))
    );

    // 各flagの最後の引数がsandbox内のパスになる
    let i = 0;
    while (i < defaultArgs.length) {
        const end = i + 1 + (DEFAULT_FLAG_ARITY[defaultArgs[i]] || 0);
        const entry = defaultArgs.slice(i, end);
        if (!disabled.has(entry.at(-1))) result.push(...entry);
        i = end;
    }

    // 空のtmpfsルート内に、各マウント先の親を先に作成する
    // マウント先ではなく親に--dirを指定すると、単一ファイルのbindと衝突せずに不足する中間ディレクトリを全て作成する
    for (const [flag, mounts] of [
        ['--ro-bind', config.additionalROBinds],
        ['--bind', config.additionalBinds],
    ]) {
        for (const m of mounts) {
            const src = typeof m === 'string' ? m : m.src;
            const dst = typeof m === 'string' ? m : m.dst;
            result.push('--dir', path.dirname(dst), flag, src, dst);
        }
    }

    return result;
}

/**
 * @brief セッションに接続されたフォルダのファイルを読む
 *
 * セッションは接続フォルダにシンボリックリンクを作成できるため、パスの文字列では判定せず、
 * 開いたファイルの実際の場所で判定する
 * 開いた後に判定するため、判定と読み取りの間に差し替えられることもない
 *
 * @param {string} filePath ホストの絶対パス
 * @param {object} mounts 接続名からhostPathとhideへの対応
 * @param {number} [maxBytes] アプリが受け取れる上限
 * @returns {string} base64にした内容 (アプリはbase64として復号する)
 */
function readSessionFile(filePath, mounts, maxBytes) {
    const C = fs.constants;
    // O_NONBLOCKは、FIFOを開く際にデーモンが停止することを防ぐ
    const fd = fs.openSync(filePath, C.O_RDONLY | C.O_NONBLOCK);
    try {
        const real = fs.readlinkSync(`/proc/self/fd/${fd}`);
        const readable = Object.values(mounts).some(({ hostPath, hide }) => {
            if (!real.startsWith(hostPath + path.sep)) return false;
            // sandboxから隠しているパスは、ここでも読ませない
            const { ok, hidden } = buildHideArgs(hostPath, '', hide);
            const rel = path.relative(hostPath, real);
            return ok && !hidden.some(
                (h) => rel === h || rel.startsWith(h + path.sep));
        });
        if (!readable) {
            throw new Error('Access denied: not in a folder connected to this session');
        }
        const st = fs.fstatSync(fd);
        if (!st.isFile()) throw new Error('Not a regular file');
        if (st.size > maxBytes) {
            throw new Error(`File too large: ${st.size} bytes (limit ${maxBytes})`);
        }
        return fs.readFileSync(fd).toString('base64');
    } finally {
        fs.closeSync(fd);
    }
}

// ============================================================
// LocalBackend: ホスト上で動くbackendの共通処理
// ============================================================

/**
 * @brief ホスト上でプロセスを実行するbackend (HostとBwrap) の共通の基底クラス
 *
 * プロセス管理、ファイル入出力、SDKの導入、ライフサイクルの共通実装を提供する
 * サブクラスはspawn()を実装し、BwrapBackendは次のspawnに向けてマウントも記憶する
 *
 * emitEventはイベント (stdout、stderr、exit、error、networkStatus等) を購読者へ配信する
 */
class LocalBackend {
    /** @brief 状態とイベントの配信先を初期化する */
    constructor(emitEvent, backendName, killSignal) {
        this.emitEvent = emitEvent;
        this.backendName = backendName;
        this.killSignal = killSignal; // stopVMで子プロセスへ送る
        this.running = false;
        this.guestConnected = false;
        this.sdkBinaryPath = null;
        this.processes = new Map();
        this.approvedOauthToken = null;
        // readFileで読めるフォルダ
        // アプリはreadFileではセッション名、mountPathではspawnのidを送るため、同じ対応を両方から引く
        this.sessionMounts = new Map();
    }

    /** @brief 何もしない (hostとbwrapには適用する設定がない) */
    async init() {}

    /** @brief 起動済みの状態にして接続を通知する */
    async startVM() {
        if (this.running) {
            log(`${this.backendName}: already running`);
            return {};
        }

        // 起動するVMはないため、直ちに接続済みにする
        this.running = true;
        this.guestConnected = true;
        this.emitEvent({ type: 'networkStatus', status: 'connected' });
        log(`${this.backendName}: started`);
        return {};
    }

    /** @brief 全ての子プロセスを終了して切断状態にする */
    async stopVM() {
        log(`${this.backendName}: stopVM`);
        this._killAllProcesses(this.killSignal);
        this._setDisconnected();
        return {};
    }

    /** @brief 接続フォルダを検証して登録し、ホストのパスを返す */
    async mountPath(params) {
        const { subpath, mountName } = params;
        log(`${this.backendName} mountPath: ${mountName} -> ${subpath}`);
        const check = validateSessionMount(subpath);
        if (!check.valid) {
            // throwした内容は{ success: false, error }としてアプリに返る
            throw new Error(`mountPath rejected: ${check.reason}`);
        }
        if (check.offHome) {
            log(`${this.backendName} mountPath: accepting off-home mount "${mountName || subpath}": ${check.hostPath}`);
        }
        this._updateSessionMount(params, check.hostPath);
        return { guestPath: check.hostPath };
    }

    /** @brief 起動状態を返す */
    isRunning() {
        return { running: this.running };
    }

    /** @brief ゲストの接続状態を返す */
    isGuestConnected() {
        return { connected: this.guestConnected };
    }

    /**
     * @brief ホスト上でプロセスを起動する
     * @note サブクラスは解決済みのコマンドと引数を渡し、イベントの接続を共通化する
     * @param {string} id プロセスの識別子
     * @param {string} spawnCmd 実行するコマンド
     * @param {string[]} spawnArgs 引数の配列
     * @param {string} workDir 作業ディレクトリ
     * @param {object} env 環境変数
     * @param {Array<number|string>} [stdioExtra] 子プロセスへ追加で渡すfd、または'pipe'
     */
    _spawnLocal(id, spawnCmd, spawnArgs, workDir, env, stdioExtra) {
        const stdio = Array.isArray(stdioExtra) && stdioExtra.length > 0
            ? ['pipe', 'pipe', 'pipe', ...stdioExtra]
            : ['pipe', 'pipe', 'pipe'];
        rejectNulInEnv(env);
        const proc = spawnProcess(spawnCmd, spawnArgs, {
            cwd: workDir,
            env,
            stdio,
        });

        log(`${this.backendName} spawn: pid=${proc.pid}`);
        this.processes.set(id, proc);

        proc.on('error', (err) => {
            this.emitEvent({ type: 'error', id, message: err.message });
            // 起動できなかった場合、Nodeはexitを発行しない
            // (killの失敗等では子が動いているため、記録を残す)
            if (proc.pid === undefined) {
                this.processes.delete(id);
                this.emitEvent({ type: 'exit', id, exitCode: 127, signal: null });
            }
        });

        // ファイル記述子が枯渇した場合、Nodeは入出力のストリームを作成せず、後からerrorを発行する
        if (!proc.stdout) return proc;

        // 読み取りの境界で分かれたマルチバイト文字は、次のデータと結合して復号する
        proc.stdout.setEncoding('utf8');
        proc.stderr.setEncoding('utf8');
        proc.stdout.on('data', (data) => {
            this.emitEvent({ type: 'stdout', id, data });
        });

        proc.stderr.on('data', (data) => {
            this.emitEvent({ type: 'stderr', id, data });
        });

        // 子が先に標準入力を閉じると、書き込みはEPIPEになる
        // 受け取らないとuncaughtExceptionになり、全セッションが終了する
        proc.stdin.on('error', (err) => {
            log(`${this.backendName}: stdin of ${id} failed: ${err.message}`);
        });

        proc.on('exit', (exitCode, signal) => {
            log(`${this.backendName}: process ${id} exited: code=${exitCode}, signal=${signal}`);
            this.processes.delete(id);
            this.sessionMounts.delete(id);
            this.emitEvent({ type: 'exit', id, exitCode, signal });
        });

        return proc;
    }

    /**
     * @brief spawnする子プロセスの環境へOAuthトークンを入れる
     *
     * 優先順はアプリのenv(空文字を含む)、spawnのoauthToken、
     * addApprovedOauthTokenで受けた値、デーモン起動時の環境
     * トークンはspawnのenvオプションのみで渡し、argvやログに載せない
     *
     * @param {object} env 子プロセスの環境 (直接書き換える)
     * @param {object} params spawnの引数
     * @returns {object} env
     */
    _applyOauthToken(env, params) {
        if (params.env?.CLAUDE_CODE_OAUTH_TOKEN !== undefined) return env;
        const token = isUsableToken(params.oauthToken)
            ? params.oauthToken : this.approvedOauthToken;
        if (token) env.CLAUDE_CODE_OAUTH_TOKEN = token;
        return env;
    }

    /**
     * @brief spawnに使用するコマンドとセッションのマウントを解決する
     * @returns コマンドが見つからない場合はエラーイベントを発行してnull
     */
    _prepareSpawn(params) {
        const { id, name, command, additionalMounts } = params;

        log(`${this.backendName} spawn: id=${id}, name=${name}, command=${command}`);

        // 検証済みのマウント記録: spawn時の項目が優先され、拒否した項目のmodeやhideは反映しない (Finding #1)
        const mountRecords = buildMountRecords(
            additionalMounts, this.mountBinds, this.mountOptions
        );
        const mountMap = hostPathMap(mountRecords);
        const mounts = this.sessionMounts.get(name) || {};
        Object.assign(mounts, mountRecords);
        this.sessionMounts.set(name, mounts).set(id, mounts);

        if (Object.keys(mountMap).length > 0) {
            log(`${this.backendName} spawn: mountMap=${JSON.stringify(mountMap)}`);
        }

        const resolved = resolveCommand(command, this.sdkBinaryPath);

        if (resolved.error) {
            this.emitEvent({
                type: 'stderr', id,
                data: `Error: ${resolved.error}\n`,
            });
            this.emitEvent({
                type: 'exit', id, exitCode: 127, signal: null,
            });
            return null;
        }

        return {
            id,
            name,
            actualCommand: resolved.command,
            mountRecords,
            mountMap,
        };
    }

    /**
     * @brief 実行中のセッションに接続されたフォルダを、readFileの対象に反映する
     * @param {object} params mountPathの引数 (modeが'off'なら接続の解除)
     * @param {string} hostPath 検証済みのホストのパス
     */
    _updateSessionMount({ processId, subpath, mountName, mode, hide }, hostPath) {
        const mounts = this.sessionMounts.get(processId);
        if (!mounts) return;
        const key = mountName || subpath;
        if (mode === 'off') delete mounts[key];
        else mounts[key] = { hostPath, mode, hide };
    }

    /** @brief 全ての子プロセスにシグナルを送り、記録を消す */
    _killAllProcesses(killSignal) {
        for (const [id, proc] of this.processes) {
            try {
                if (proc.kill) proc.kill(killSignal);
            } catch (e) {
                log(`${this.backendName}: error killing process ${id}:`, e.message);
            }
        }
        this.processes.clear();
    }

    /** @brief 切断状態にして、承認済みトークンと接続フォルダを破棄する */
    _setDisconnected() {
        this.running = false;
        this.guestConnected = false;
        // クライアントはspawnのたびに承認し直すため、停止後は持ち越さない
        this.approvedOauthToken = null;
        this.sessionMounts.clear();
        this.emitEvent({ type: 'networkStatus', status: 'disconnected' });
    }

    /** @brief 指定されたプロセスにシグナルを送る (既定はSIGTERM) */
    async kill(params) {
        const { id, signal } = params;
        const proc = this.processes.get(id);
        if (proc) {
            try {
                proc.kill(signal || 'SIGTERM');
            } catch (e) {
                log(`${this.backendName}: kill failed for ${id}:`, e.message);
            }
        }
        return {};
    }

    /** @brief 指定されたプロセスの標準入力へ書き込む */
    async writeStdin(params) {
        const { id, data } = params;
        const proc = this.processes.get(id);
        if (proc && proc.stdin && !proc.stdin.destroyed) {
            proc.stdin.write(data);
        }
        return {};
    }

    /** @brief 指定されたプロセスが実行中かを返す */
    isProcessRunning(params) {
        return { running: !!this.processes.get(params.id) };
    }

    /** @brief セッションの接続フォルダ内のファイルを読み込む */
    async readFile(params) {
        const { processId, filePath, maxBytes } = params;
        log(`${this.backendName} readFile: ${filePath}`);

        const mounts = this.sessionMounts.get(processId) || {};
        let resolved;
        if (filePath && filePath.startsWith('/sessions/')) {
            resolved = translateGuestPath(filePath, hostPathMap(mounts));
            if (!resolved) {
                throw new Error(`Cannot translate guest path: ${filePath}`);
            }
        } else {
            resolved = path.resolve(filePath);
        }
        return { content: readSessionFile(resolved, mounts, maxBytes) };
    }

    /** @brief SDKのバイナリを解決して記憶する */
    async installSdk(params) {
        const { sdkSubpath, version } = params;
        log(`${this.backendName} installSdk: ${sdkSubpath}@${version}`);
        const resolved = resolveSdkBinary(
            sdkSubpath, version, this.backendName
        );
        if (resolved) this.sdkBinaryPath = resolved;
        return {};
    }

    /** @brief 承認されたOAuthトークンを記憶する */
    async addApprovedOauthToken(params) {
        log(`${this.backendName}: addApprovedOauthToken`);
        if (isUsableToken(params?.token)) {
            this.approvedOauthToken = params.token;
        }
        return {};
    }

    // ホスト上のbackendにはVMのセッションイメージがない
    // クライアントのディスク逼迫判定が正しく動くよう、実際のホストのファイルシステムを報告し、
    // セッションの削除と整理は形式上の無操作にする
    /** @brief ゲストがないため、ゲストへの応答は無視する */
    async sendGuestResponse(params) {
        log(`${this.backendName}: sendGuestResponse ignored (no guest)`);
        return {};
    }

    /** @brief ホストのホームディレクトリがあるディスクの容量を返す */
    async getSessionsDiskInfo(params) {
        try {
            const st = fs.statfsSync(os.homedir());
            return {
                totalBytes: st.blocks * st.bsize,
                freeBytes: st.bavail * st.bsize,
                sessions: [],
            };
        } catch (e) {
            log(`${this.backendName}: getSessionsDiskInfo failed:`, e.message);
            return { totalBytes: 0, freeBytes: 0, sessions: [] };
        }
    }

    /** @brief セッションのディレクトリがないため、削除せずに空の結果を返す */
    async deleteSessionDirs(params) {
        log(`${this.backendName}: deleteSessionDirs ignored (no session dirs)`);
        return { deleted: [], errors: {} };
    }

    /** @brief セッションのキャッシュがないため、整理せずに空の結果を返す */
    async pruneSessionCaches(params) {
        return {
            prunedSessions: [],
            skippedSessions: [],
            freedBytes: 0,
            errors: {},
        };
    }
}

// ============================================================
// HostBackend: ホスト上で直接プロセスを実行する (分離なし)
// ============================================================

/** @brief ホスト上で直接プロセスを実行するbackend */
class HostBackend extends LocalBackend {
    /** @brief 子プロセスの終了シグナルをSIGTERMにして初期化する */
    constructor(emitEvent) {
        super(emitEvent, 'HostBackend', 'SIGTERM');
    }

    /** @brief ゲストのパスをホストのパスに変換してプロセスを起動する */
    async spawn(params) {
        const prepared = this._prepareSpawn(params);
        if (!prepared) return {};

        // 引数、env、cwd内のVMのゲストパスをホストのパスに変換する
        const { id, actualCommand, mountMap } = prepared;
        const args = cleanSpawnArgs(params.args || [], mountMap);
        const env = this._applyOauthToken(
            buildSpawnEnv(params.env, mountMap), params);
        const workDir = resolveWorkDir(params.cwd, mountMap);

        log(`HostBackend spawn: command=${actualCommand}, args=${JSON.stringify(args)}`);
        log(`HostBackend spawn: cwd=${workDir}`);

        this._spawnLocal(id, actualCommand, args, workDir, env);
        return {};
    }
}

// ============================================================
// BwrapBackend: bubblewrapの名前空間sandbox
// ============================================================

/** @brief bubblewrapの名前空間sandboxでプロセスを実行するbackend */
class BwrapBackend extends LocalBackend {
    /** @brief マウントの記憶とユーザのマウント設定を初期化する */
    constructor(emitEvent) {
        super(emitEvent, 'BwrapBackend', 'SIGKILL');
        this.mountBinds = new Map(); // mountName -> hostPath
        // mountName -> mountPath()で送られた{ mode, hide }
        this.mountOptions = new Map();
        this.bwrapMountsConfig = loadBwrapMountsConfig(null, log);
        const mc = this.bwrapMountsConfig;
        if (mc.additionalROBinds.length
            || mc.additionalBinds.length
            || mc.disabledDefaultBinds.length) {
            log('BwrapBackend: custom mount config: '
                + mc.additionalROBinds.length + ' RO, '
                + mc.additionalBinds.length + ' RW, '
                + mc.disabledDefaultBinds.length + ' disabled');
        }
    }

    /** @brief 記憶したマウントを破棄して停止する */
    async stopVM() {
        this.mountBinds.clear();
        this.mountOptions.clear();
        return super.stopVM();
    }

    /** @brief マウントを構成し、bwrap内でコマンドを起動する */
    async spawn(params) {
        const prepared = this._prepareSpawn(params);
        if (!prepared) return {};

        const { id, name, actualCommand, mountRecords } = prepared;

        // ゲストのパス (/sessions/...) はbwrap sandbox内に存在するため、
        // 引数とenvは変換せずにそのまま渡す (ゲストからホストへの変換はしない)
        const rawArgs = params.args || [];
        const mergedEnv = this._applyOauthToken(
            buildBaseSpawnEnv(params.env), params);
        // VMでは/sessions/<name>がセッションユーザのホームで、
        // アプリは接続フォルダに$HOME/mnt/<folder>でアクセスするようモデルに伝える
        // デーモンから継承したホストのHOMEはここでは空のディレクトリのため、
        // アプリがHOMEを送らない場合はセッションのホームを使用する
        if (params.env?.HOME === undefined) {
            mergedEnv.HOME = `/sessions/${name}`;
        }
        rejectNulInEnv(mergedEnv);

        const defaultBwrapArgs = buildDefaultBwrapArgs();

        // DNS解決を維持する: /etc/resolv.confは/run/systemd/resolve/stub-resolv.confへの
        // シンボリックリンクであることが多く、--tmpfs /runで消える
        // 解決後のリンク先を改めてbind mountする
        try {
            const resolvedConf = fs.realpathSync('/etc/resolv.conf');
            if (resolvedConf.startsWith('/run/')) {
                const resolvedDir = path.dirname(resolvedConf);
                defaultBwrapArgs.push('--ro-bind', resolvedDir, resolvedDir);
            }
        } catch (e) {
            log('BwrapBackend: could not resolve /etc/resolv.conf:', e.message);
        }

        // ユーザ設定のマウントを反映する (無効化の上書きと追加マウント)
        const bwrapArgs = mergeBwrapArgs(defaultBwrapArgs, this.bwrapMountsConfig);

        // ホームディレクトリを作成する (~の展開に必要) が、実際のホームの内容は公開しない
        // $HOME内のサブディレクトリ (SDKのバイナリのパス等) の--ro-bindより前に置く必要がある
        // 後に置くと、bwrapがbindの後に--dirを処理してbindを隠す
        const homeDir = os.homedir();
        bwrapArgs.push('--dir', homeDir);

        // SDKのバイナリを読み取り専用でbindする
        const sdkDir = path.dirname(actualCommand);
        bwrapArgs.push('--ro-bind', sdkDir, sdkDir);

        // /sessions/<name>/mnt/のゲストパス構造を作成し、
        // KVM backendと同じ配置でホストのディレクトリをゲストのパスにマウントする
        // claude-code-vmのバイナリは内部で全てのパスを/sessions/に変換するため、
        // sandbox内に存在する必要がある
        const sessionMnt = `/sessions/${name}/mnt`;
        bwrapArgs.push('--dir', `/sessions/${name}`);
        bwrapArgs.push('--dir', sessionMnt);

        for (const [mountName, rec] of Object.entries(mountRecords)) {
            try {
                const st = fs.lstatSync(rec.hostPath);
                if (st.isSymbolicLink()) {
                    const target = fs.readlinkSync(rec.hostPath);
                    const resolved = path.resolve(
                        path.dirname(rec.hostPath), target
                    );
                    if (resolved === rec.hostPath) {
                        log(`BwrapBackend spawn: removing self-referential symlink: ${rec.hostPath}`);
                        fs.unlinkSync(rec.hostPath);
                    }
                }
            } catch { /* ENOENTは問題ない: パスはまだ存在しない */ }
            try {
                if (!fs.existsSync(rec.hostPath)) {
                    if (!isUnderHome(rec.hostPath)) {
                        log(`BwrapBackend spawn: off-home mount ${mountName} is gone, skipping: ${rec.hostPath}`);
                        delete mountRecords[mountName];
                        continue;
                    }
                    fs.mkdirSync(rec.hostPath, { recursive: true });
                }
            } catch (e) {
                log(`BwrapBackend spawn: could not create ${rec.hostPath}: ${e.message}`);
                delete mountRecords[mountName];
            }
        }

        // spawn時の再検証と、対応していれば--bind-fdによる堅牢化をする
        const supportsFd = bwrapSupportsBindFd();
        const built = buildSessionMountArgs(mountRecords, sessionMnt, {
            fsApi: fs, supportsFd, firstFd: 3, logFn: log,
        });
        bwrapArgs.push(...built.args);
        const boundMounts = built.boundMounts;
        const stdioExtra = built.fdList.map((e) => e.hostFd);

        // 名前空間の分離と実際のコマンド
        bwrapArgs.push(
            '--unshare-pid',
            '--die-with-parent',
            '--new-session',
            '--',
            actualCommand,
            ...rawArgs,
        );

        // ユーザの主マウントをcwdにする (ドット始まりとuploadsを除く最初のマウント)
        const primaryMount = findPrimaryMount(boundMounts);
        const guestWorkDir = primaryMount
            ? `${sessionMnt}/${primaryMount}`
            : sessionMnt;

        log(`BwrapBackend spawn: bwrap args=${JSON.stringify(bwrapArgs)}`);
        log(`BwrapBackend spawn: cwd=${guestWorkDir}`);

        // Nodeのspawnにはホスト側のcwdを使用する (ゲストのパスはホストに存在しない)
        // sandbox内の実際のcwdはbwrapの--chdirで設定する
        //
        // bwrap自体は隔離の外で動くため、アプリが送った環境変数 (LD_PRELOAD等) を渡さず、
        // 空の環境で起動してsandbox内にのみ設定する
        // トークンがargvに残らないように、--setenvは引数ではなくパイプで渡す
        const envFd = 3 + stdioExtra.length;
        try {
            const proc = this._spawnLocal(id, BWRAP_PATH,
                ['--args', String(envFd), '--chdir', guestWorkDir, ...bwrapArgs],
                os.homedir(), {}, [...stdioExtra, 'pipe']);
            const envPipe = proc.stdio?.[envFd];
            // 起動に失敗した場合のEPIPEは、プロセスのerrorやexitで通知済み
            envPipe?.on('error', (err) => {
                log(`BwrapBackend: env pipe of ${id} failed: ${err.message}`);
            });
            envPipe?.end(Object.entries(mergedEnv)
                .flatMap(([key, value]) => ['--setenv', key, value])
                .map((arg) => `${arg}\0`).join(''));
        } finally {
            for (const fd of stdioExtra) {
                try { fs.closeSync(fd); } catch (_) {}
            }
        }
        return {};
    }

    /** @brief マウントを反映し、次のspawnのbindに向けて記憶する */
    async mountPath(params) {
        const result = await super.mountPath(params);
        // 次のspawnの--bindに向けて、アプリが送ったmodeと保護対象のsubpathも記憶する
        // (bindが読み書き可能でfilterなしのままになることを防ぐ)
        const { subpath, mountName, mode, hide } = params;
        const key = mountName || subpath;
        if (mode === 'off') {
            // 接続の解除: 次のspawnでbindしない
            this.mountBinds.delete(key);
            this.mountOptions.delete(key);
        } else {
            this.mountBinds.set(key, result.guestPath);
            this.mountOptions.set(key, { mode, hide });
        }
        return result;
    }
}

// ============================================================
// KvmBackend: QEMU/KVMの仮想マシン
// ============================================================

const VM_BASE_DIR = path.join(os.homedir(), '.local/share/claude-desktop/vm');
const VM_SESSION_DIR = path.join(VM_BASE_DIR, 'sessions');
const VSOCK_GUEST_PORT = 51234;  // 0xC822: ゲストのsdk-daemonと一致する
const HOST_SHARE_MOUNT_TAG = 'claudeshared';
const QMP_CAPABILITIES = JSON.stringify({ execute: 'qmp_capabilities' });

/** ゲストのsdk-daemonから購読者へ転送するイベント種別 */
const FORWARDED_EVENTS = new Set([
    'stdout', 'stderr', 'exit', 'networkStatus', 'apiReachability',
    'ready', 'startupStep',
]);

/** @brief 未検証のゲストRPCに対する未対応エラーを作成する */
function unverifiedGuestRpcError(method) {
    // クライアントはhandler未登録の目印で始まる応答のみを未対応と分類する
    // ログとdoctor向けに理由も残す
    return new Error(
        `handler not registered: ${method}`
        + ' (unsupported on KVM backend: guest wire protocol unverified)'
    );
}

/**
 * @brief ゲストのイベントをアプリが読む形にそろえる
 *
 * ゲストの終了通知は終了コードをcodeで送るが、アプリはexitCodeのみを読むため、
 * そのままでは終了コードが失われる
 *
 * @param {object} event ゲストから届いたイベント
 * @returns {object} アプリへ送るイベント
 */
function normalizeGuestEvent(event) {
    if (event.type !== 'exit' || event.exitCode !== undefined) return event;
    const { code, ...rest } = event;
    return { ...rest, exitCode: code };
}

/**
 * @brief アプリのsubpathを検証し、ゲストに渡す'/'起点の相対パスにする
 *
 * ゲストは共有をnosymfollowでマウントするため、ホスト側でsymlinkを解決したパスを渡す
 * (/home -> /var/homeの環境にも対応する)
 *
 * @param {string} subpath '/'からの相対パス
 * @returns {{subpath?: string, reason?: string}} 失敗時はreasonのみを持つ
 */
function guestShareSubpath(subpath) {
    const check = validateSessionMount(subpath);
    if (!check.valid) return { reason: check.reason };
    return { subpath: path.relative('/', check.hostPath) };
}

/**
 * @brief アプリが配布するVHDXを、QEMUで使用するqcow2に変換する
 * @param {string} vhdxPath 変換元
 * @param {string} qcow2Path 変換先
 * @param {string} label エラー文に表示する対象の名前
 * @param {number} [timeout] 上限 (ミリ秒)
 */
function convertVhdx(vhdxPath, qcow2Path, label, timeout = 300000) {
    log(`KvmBackend: converting ${vhdxPath} to qcow2...`);
    try {
        execFileSync('qemu-img', [
            'convert', '-f', 'vhdx', '-O', 'qcow2', vhdxPath, qcow2Path
        ], { stdio: 'pipe', timeout });
    } catch (e) {
        logError(`KvmBackend: ${label} conversion failed:`, e.message);
        throw new Error(`${label} conversion failed: ${e.message}`);
    }
    log(`KvmBackend: ${label} conversion complete`);
}

/** @brief QEMU/KVMの仮想マシンでプロセスを実行するbackend */
class KvmBackend {
    /** @brief 状態とタイムアウトの既定値を初期化する */
    constructor(emitEvent) {
        this.emitEvent = emitEvent;
        this.config = { memoryMB: 8192, cpuCount: 4 };
        this.running = false;
        this.guestConnected = false;
        this.qemuProcess = null;
        this.virtiofsdProcess = null;
        this.socatProcess = null;
        this.sessionDir = null;
        this.monitorSock = null;
        this.bridgeSock = null;
        this.guestCid = null;
        this.guestReady = false;
        this.guestStarted = false; // startVMが完了したか
        this._qmpClient = null;
        this.processes = new Map(); // id -> bridge接続の状態
        // QEMUがQMPに応答しない場合やゲストが接続しない場合に、
        // ライフサイクルのキューを永久に塞がないよう上限を設ける (テストは小さい値に差し替える)
        this.qmpConnectTimeout = 30000;
        this.qmpCommandTimeout = 10000;
        this.qmpInitialDelay = 500;
        this.qmpRetryDelay = 500;
        this.guestWaitTimeout = 90000;
        this.guestReadyInterval = 250;
        this._startupAbort = null;
    }

    /** @brief 起動の取り消しを通知するトークンを作成する */
    _cancelToken() {
        const token = { cancelled: false, cancelHandlers: new Set() };
        token.onCancel = (handler) => {
            if (token.cancelled) {
                handler();
                return () => {};
            }
            token.cancelHandlers.add(handler);
            return () => token.cancelHandlers.delete(handler);
        };
        token.cancel = () => {
            if (token.cancelled) return;
            token.cancelled = true;
            const handlers = Array.from(token.cancelHandlers);
            token.cancelHandlers.clear();
            for (const handler of handlers) handler();
        };
        return token;
    }

    /** @brief 起動中の取り消しトークンを発行する */
    _beginStartup() {
        this._startupAbort = this._cancelToken();
        return this._startupAbort;
    }

    /** @brief 起動の取り消しトークンを解除する */
    _endStartup(token) {
        if (this._startupAbort === token) this._startupAbort = null;
    }

    /** @brief 進行中の起動を取り消す */
    requestStop() {
        const token = this._startupAbort;
        if (token) token.cancel();
    }

    /** @brief 起動が取り消されていればエラーを送出する */
    _throwIfStartupCancelled(startup) {
        if (startup.cancelled) {
            throw new Error('VM startup cancelled');
        }
    }

    // 取り消しに反応する待機: 停止時はタイムアウトまで待機せず、virtiofsdのソケット待機を直ちに解除する
    /** @brief 指定時間を待機する (取り消し可能) */
    _waitStartupDelay(startup, ms) {
        return new Promise((resolve) => {
            let settled = false;
            let off = () => {};
            /** @brief タイマーと取り消し監視を解除して、1度のみ解決する */
            const finish = () => {
                if (settled) return;
                settled = true;
                clearTimeout(timer);
                off();
                resolve();
            };
            const timer = setTimeout(finish, ms);
            off = startup.onCancel(finish);
        });
    }

    /** @brief 設定を反映し、VMディレクトリの準備とVHDXの変換をする */
    async init(config) {
        if (config.memoryMB !== undefined) {
            this.config.memoryMB = config.memoryMB;
        }
        if (config.cpuCount !== undefined) {
            this.config.cpuCount = config.cpuCount;
        }

        // VMディレクトリを用意する
        fs.mkdirSync(VM_BASE_DIR, { recursive: true });

        // VM_BASE_DIRにVHDXがあればqcow2に変換する (手動配置)
        // 主な変換はstartVM()がアプリ指定のbundlePathに対して実行する
        const vhdxPath = path.join(VM_BASE_DIR, 'rootfs.vhdx');
        const qcow2Path = path.join(VM_BASE_DIR, 'rootfs.qcow2');
        if (fs.existsSync(vhdxPath) && !fs.existsSync(qcow2Path)) {
            convertVhdx(vhdxPath, qcow2Path, 'VHDX');
        }

        log('KvmBackend configured:', this.config);
    }

    /** @brief ゲストのCIDを順番に割り当てて返す */
    _allocateCid() {
        // 3から始まる一意なゲストCIDを割り当てる (0-2は予約済み)
        // 次の番号はcidFileに保存する
        let cid = 3;
        const cidFile = path.join(VM_BASE_DIR, '.next_cid');
        try {
            cid = parseInt(fs.readFileSync(cidFile, 'utf8').trim(), 10);
            if (isNaN(cid) || cid < 3) cid = 3;
        } catch (_) {
            // 初回は3から始める
        }
        const next = cid >= 65535 ? 3 : cid + 1;
        fs.writeFileSync(cidFile, String(next));
        return cid;
    }

    /** @brief VMを起動し、失敗や取り消しの場合は後片付けする */
    async startVM(params) {
        if (this.running) {
            log('KvmBackend: already running');
            return {};
        }
        const startup = this._beginStartup();
        try {
            return await this._startVMWithToken(params, startup);
        } catch (e) {
            // 起動が取り消された場合も失敗した場合も、QEMU、補助プロセス、セッションを直ちに回収する
            // キューに入ったstopは後で実行され、無操作になる
            try {
                this.forceCleanup();
            } catch (cleanupError) {
                logError('KvmBackend: startup cleanup error:',
                    cleanupError.message);
            }
            throw e;
        } finally {
            this._endStartup(startup);
        }
    }

    /** @brief 取り消しを確認しながらVMの起動手順を実行する */
    async _startVMWithToken(params, startup) {
        this._throwIfStartupCancelled(startup);

        const memoryGB = params.memoryGB ||
            Math.ceil(this.config.memoryMB / 1024);
        const cpuCount = this.config.cpuCount;

        this.emitEvent({
            type: 'startupStep',
            step: 'prepare_session', status: 'running',
        });

        // アプリはVMイメージ (rootfs.vhdx、vmlinuz、initrd) を
        // bundlePath (~/.config/Claude/vm_bundles/claudevm.bundle/) にダウンロードする
        // 必要に応じてVHDXをqcow2に変換する (アプリはwin32のmanifest項目によりVHDX形式でダウンロードする)
        const bundleDir = params.bundlePath || VM_BASE_DIR;
        const vhdxPath = path.join(bundleDir, 'rootfs.vhdx');
        const qcow2Path = path.join(bundleDir, 'rootfs.qcow2');
        this._throwIfStartupCancelled(startup);
        if (fs.existsSync(vhdxPath) && !fs.existsSync(qcow2Path)) {
            convertVhdx(vhdxPath, qcow2Path, 'rootfs');
        }

        this._throwIfStartupCancelled(startup);

        // fallback: bundleにrootfsがなければVM_BASE_DIRを確認する
        const basePath = fs.existsSync(qcow2Path)
            ? qcow2Path
            : path.join(VM_BASE_DIR, 'rootfs.qcow2');
        if (!fs.existsSync(basePath)) {
            throw new Error(
                `rootfs not found in ${bundleDir} or ${VM_BASE_DIR}`);
        }

        // ゲストはvirtiofsとsmol-binがないと再起動を繰り返すのみのため、
        // 何かを起動する前に確認して理由を返す
        const virtiofsdBin = findVirtiofsd();
        if (!virtiofsdBin) {
            throw new Error('virtiofsd not found: the KVM backend needs it '
                + 'to share folders with the VM. Install the virtiofsd '
                + 'package or set COWORK_VM_VIRTIOFSD_BIN.');
        }
        const smolDirs = [bundleDir, VM_BASE_DIR];
        /** @brief smol-bin.qcow2が存在する最初のパスを返す */
        const findSmolBin = () => smolDirs
            .map(d => path.join(d, 'smol-bin.qcow2'))
            .find(p => fs.existsSync(p));
        const smolVhdx = path.join(bundleDir, 'smol-bin.vhdx');
        if (!findSmolBin() && !fs.existsSync(smolVhdx)) {
            throw new Error('smol-bin not found in '
                + `${smolDirs.join(' or ')}: the VM cannot start without it`);
        }

        this._throwIfStartupCancelled(startup);

        // セッションディレクトリを作成する
        const sessionId = crypto.randomUUID();
        this.sessionDir = path.join(VM_SESSION_DIR, sessionId);
        fs.mkdirSync(this.sessionDir, { recursive: true });

        // overlayディスクを作成する
        const overlayPath = path.join(this.sessionDir, 'overlay.qcow2');
        this._throwIfStartupCancelled(startup);
        try {
            execFileSync('qemu-img', [
                'create', '-f', 'qcow2', '-b', basePath,
                '-F', 'qcow2', overlayPath
            ], { stdio: 'pipe' });
        } catch (e) {
            logError('KvmBackend: overlay creation failed:', e.message);
            throw new Error(`Overlay creation failed: ${e.message}`);
        }

        this._throwIfStartupCancelled(startup);

        // ゲストのCIDを割り当てる
        this.guestCid = this._allocateCid();
        this.monitorSock = path.join(this.sessionDir, 'qmp.sock');
        this.bridgeSock = path.join(this.sessionDir, 'bridge.sock');

        const vmlinuzPath = path.join(bundleDir, 'vmlinuz');
        const initrdPath = path.join(bundleDir, 'initrd');

        const virtiofsSock = path.join(this.sessionDir, 'virtiofs.sock');
        this._throwIfStartupCancelled(startup);
        await this._startVirtiofsd(virtiofsdBin, virtiofsSock, startup);
        this._throwIfStartupCancelled(startup);

        // QEMUの引数を組み立てる
        // vhost-user-fs-pciには共有メモリのbackendが必要なため、share=onのmemory-backend-memfdを使用する
        const qemuArgs = [
            '-enable-kvm',
            '-object', `memory-backend-memfd,id=mem,size=${memoryGB}G,share=on`,
            '-numa', 'node,memdev=mem',
            '-m', `${memoryGB}G`,
            '-cpu', 'host',
            '-smp', String(cpuCount),
            '-nographic',
        ];

        // カーネルとinitrd (存在する場合)
        if (fs.existsSync(vmlinuzPath)) {
            qemuArgs.push('-kernel', vmlinuzPath);
            if (fs.existsSync(initrdPath)) {
                qemuArgs.push('-initrd', initrdPath);
            }
            qemuArgs.push(
                '-append', 'root=LABEL=cloudimg-rootfs console=ttyS0 quiet'
            );
        }

        // ディスク (rootfsのoverlay → /dev/vda)
        qemuArgs.push(
            '-drive', `file=${overlayPath},format=qcow2,if=virtio`
        );

        // セッションディスク (→ /dev/vdb、ゲストのsdk-daemonがフォーマットする)
        const sessionDiskPath = path.join(this.sessionDir, 'sessiondata.qcow2');
        this._throwIfStartupCancelled(startup);
        try {
            execFileSync('qemu-img', [
                'create', '-f', 'qcow2', sessionDiskPath, '2G'
            ], { stdio: 'pipe' });
            qemuArgs.push(
                '-drive', `file=${sessionDiskPath},format=qcow2,if=virtio`
            );
            log(`KvmBackend: session disk created at ${sessionDiskPath}`);
        } catch (e) {
            logError('KvmBackend: session disk creation failed:', e.message);
        }

        // smol-binディスク (SDKのバイナリを含む → /dev/vdc、ゲストはblkidで検出する)
        // アプリは起動時にsmol-bin.vhdxをresourcesからbundleDirへコピーする
        // 必要に応じてqcow2に変換する
        const smolQcow2 = path.join(bundleDir, 'smol-bin.qcow2');
        this._throwIfStartupCancelled(startup);
        if (fs.existsSync(smolVhdx) && !fs.existsSync(smolQcow2)) {
            try {
                convertVhdx(smolVhdx, smolQcow2, 'smol-bin', 60000);
            } catch (_) { /* 失敗理由は後続で返す */ }
        }
        const smolBinPath = findSmolBin();
        if (!smolBinPath) {
            throw new Error(`smol-bin conversion failed: ${smolVhdx}`);
        }
        qemuArgs.push(
            '-drive',
            `file=${smolBinPath},format=qcow2,if=virtio,readonly=on`
        );
        log(`KvmBackend: smol-bin attached from ${smolBinPath}`);

        // vsock
        qemuArgs.push(
            '-device', `vhost-vsock-pci,guest-cid=${this.guestCid}`
        );

        // QMPモニタ
        qemuArgs.push(
            '-qmp', `unix:${this.monitorSock},server,nowait`
        );

        // ネットワーク
        qemuArgs.push(
            '-netdev', 'user,id=net0',
            '-device', 'virtio-net-pci,netdev=net0'
        );

        // ホストのフォルダを共有するデバイス
        qemuArgs.push(
            '-chardev', `socket,id=virtiofs,path=${virtiofsSock}`,
            '-device',
            `vhost-user-fs-pci,chardev=virtiofs,tag=${HOST_SHARE_MOUNT_TAG}`,
        );

        this._throwIfStartupCancelled(startup);

        // QEMUを起動する
        this.emitEvent({
            type: 'startupStep',
            step: 'start_vm', status: 'running',
        });
        log(`KvmBackend: starting QEMU with CID ${this.guestCid}`);
        this.qemuProcess = spawnProcess('qemu-system-x86_64', qemuArgs, {
            stdio: ['pipe', 'pipe', 'pipe'],
        });

        this.qemuProcess.on('error', (err) => {
            logError('KvmBackend: QEMU error:', err.message);
            this.running = false;
            this.guestConnected = false;
            this.emitEvent({ type: 'networkStatus', status: 'disconnected' });
        });

        this.qemuProcess.on('exit', (code, signal) => {
            log(`KvmBackend: QEMU exited: code=${code}, signal=${signal}`);
            this.running = false;
            this.guestConnected = false;
            this.emitEvent({ type: 'networkStatus', status: 'disconnected' });
        });

        this.qemuProcess.stderr.on('data', (data) => {
            log(`KvmBackend QEMU stderr: ${data.toString().trim()}`);
        });

        this.running = true;

        // QMPモニタに接続してcapabilitiesを送信する
        await this._connectQmp(startup);
        this._throwIfStartupCancelled(startup);

        // ゲストのsdk-daemonがvsock bridge経由で接続するまで待機する
        // (_waitForGuestはbridgeサーバとsocatのlistenerの両方を起動する)
        this.emitEvent({
            type: 'startupStep',
            step: 'wait_for_guest', status: 'running',
        });
        const guestDeadline = Date.now() + this.guestWaitTimeout;
        try {
            await this._waitForGuest(startup);
            await this._waitForGuestReady(startup, guestDeadline);
            this._throwIfStartupCancelled(startup);
        } catch (e) {
            this.emitEvent({
                type: 'startupStep',
                step: 'wait_for_guest', status: 'failed',
            });
            throw e;
        }
        this.guestStarted = true;
        this.emitEvent({
            type: 'startupStep',
            step: 'wait_for_guest', status: 'completed',
        });

        return {};
    }

    /**
     * @brief ホストのフォルダをゲストへ共有するvirtiofsdを起動する
     *
     * ゲストはアプリのsubpathを共有の起点に連結するため、起点は$HOMEではなく'/'にする
     * 引数は公式のcowork-linux-helperと同じである
     * アクセスできる範囲は、このデーモンのユーザ権限に限られる
     *
     * @param {string} bin virtiofsdの絶対パス
     * @param {string} socketPath 作成させるソケットのパス
     * @param {object} startup 起動トークン
     */
    async _startVirtiofsd(bin, socketPath, startup) {
        let failure = null;
        const child = spawnProcess(bin, [
            `--socket-path=${socketPath}`,
            '--shared-dir=/', '--sandbox=none', '--cache=auto',
        ], { stdio: ['ignore', 'ignore', 'pipe'] });
        this.virtiofsdProcess = child;
        child.on('error', (err) => { failure = err.message; });
        child.on('exit', (code, signal) => {
            failure = `exited: code=${code}, signal=${signal}`;
            log(`KvmBackend: virtiofsd ${failure}`);
        });
        child.stderr.on('data', (data) => {
            log(`KvmBackend virtiofsd stderr: ${data.toString().trim()}`);
        });
        log(`KvmBackend: virtiofsd started: ${bin}, socket=${socketPath}`);

        const waitStart = Date.now();
        while (!startup.cancelled && !failure
                && !fs.existsSync(socketPath)) {
            if (Date.now() - waitStart >= 5000) {
                failure = 'socket not ready after 5s';
                break;
            }
            await this._waitStartupDelay(startup, 100);
        }
        if (failure && !startup.cancelled) {
            throw new Error(`virtiofsd failed: ${failure}`);
        }
    }

    /**
     * @brief ゲストがセッションを受け付けるまで待機する
     *
     * ゲストのデーモンは最初の接続の後、smol-binの更新を適用して再起動し、
     * その後で共有と/sessionsをマウントする
     * マウント前のspawnは失敗するため、/sessionsを調べるRPCが成功するまで繰り返す
     * 取り消された場合は何もせずに戻り、期限を過ぎた場合は例外を送出する
     *
     * @param {object} token 取り消し用のトークン (_cancelToken)
     * @param {number} deadline 打ち切る時刻 (ミリ秒)
     */
    async _waitForGuestReady(token, deadline) {
        while (!token.cancelled && Date.now() < deadline) {
            let off = () => {};
            const cancelled = new Promise((resolve, reject) => {
                off = token.onCancel(() => reject(new Error('cancelled')));
            });
            try {
                await Promise.race([cancelled, this._forwardToGuest({
                    method: 'getSessionsDiskInfo',
                    params: { lowWaterBytes: 0 },
                }, deadline - Date.now())]);
                this.guestReady = true;
                return;
            } catch (e) {
                log(`KvmBackend: guest not ready yet: ${e.message}`);
            } finally {
                off();
            }
            await this._waitStartupDelay(token, this.guestReadyInterval);
        }
        if (!token.cancelled) {
            throw new Error('VM guest did not become ready in time');
        }
    }

    /** @brief QMPモニタに接続し、capabilitiesをネゴシエーションする (失敗しても解決する) */
    _connectQmp(token) {
        const timeout = this.qmpConnectTimeout;
        const start = Date.now();

        return new Promise((resolve) => {
            let done = false;
            let current = null;
            let retryTimer = null;
            let deadlineTimer = null;
            let offCancel = () => {};

            /** @brief タイマーと取り消し監視を解除して、結果を1度のみ確定する */
            const finish = (ok, reason) => {
                if (done) return;
                done = true;
                clearTimeout(retryTimer);
                clearTimeout(deadlineTimer);
                offCancel();
                if (!ok) {
                    if (current) {
                        const client = current;
                        current = null;
                        client.destroy();
                    }
                    logError(`KvmBackend: QMP ${reason} — VM control limited`);
                }
                resolve();
            };

            /** @brief QMPソケットへの接続を1回試行する */
            const connect = () => {
                if (done) return;
                let client;
                try {
                    client = net.createConnection(this.monitorSock);
                } catch (e) {
                    log('KvmBackend: QMP connect error:', e.message);
                    retryTimer = setTimeout(retry, this.qmpRetryDelay);
                    return;
                }
                current = client;
                let qmpBuffer = '';

                /** @brief 現在の接続を破棄して、再試行に進む */
                const abandon = () => {
                    if (current !== client) return;
                    current = null;
                    client.destroy();
                    if (!done) {
                        retryTimer = setTimeout(retry, this.qmpRetryDelay);
                    }
                };

                client.on('connect', () => {
                    log('KvmBackend: QMP connected');
                });

                client.on('data', (data) => {
                    qmpBuffer += data.toString();
                    if (qmpBuffer.includes('"QMP"')) {
                        client.write(QMP_CAPABILITIES + '\n');
                        qmpBuffer = '';
                    }
                    if (qmpBuffer.includes('"return"')) {
                        log('KvmBackend: QMP capabilities negotiated');
                        if (token.cancelled) {
                            abandon();
                            finish(false, 'startup cancelled');
                            return;
                        }
                        current = null;
                        this._qmpClient = client;
                        finish(true);
                    }
                });

                client.on('error', (err) => {
                    log('KvmBackend: QMP connect error:', err.message);
                    abandon();
                });

                client.on('close', abandon);
            };

            /** @brief 期限内なら再接続を予約し、期限超過なら失敗で終了する */
            const retry = () => {
                if (done) return;
                if (Date.now() - start >= timeout) {
                    finish(false, 'connection timeout');
                    return;
                }
                if (!this.monitorSock || !fs.existsSync(this.monitorSock)) {
                    retryTimer = setTimeout(retry, this.qmpRetryDelay);
                    return;
                }
                connect();
            };

            deadlineTimer = setTimeout(
                () => finish(false, 'connection timeout'), timeout
            );
            offCancel = token.onCancel(
                () => finish(false, 'startup cancelled')
            );
            retryTimer = setTimeout(retry, this.qmpInitialDelay);
        });
    }

    /** @brief ゲストの接続をbridge socketへ中継するsocatを起動する */
    _startVsockBridge() {
        // ゲストのsdk-daemonはvsockポートでホスト (CID=2) へ接続する
        // vsockで待ち受けてローカルのUnix bridge socketへ中継し、
        // これにより_forwardToGuestがbridgeに接続してゲストのデーモンへ到達可能になる
        //
        // 方向: ゲスト → vsock:51234 → socat → bridge.sock
        //       _forwardToGuest → bridge.sock → socat → vsock → ゲスト
        //
        // socatはvsockポートでゲストからの接続を待ち受け、
        // 双方向RPCに使用するUnix socketへ中継する
        try {
            this.socatProcess = spawnProcess('socat', [
                `VSOCK-LISTEN:${VSOCK_GUEST_PORT},reuseaddr,fork`,
                `UNIX-CONNECT:${this.bridgeSock}`,
            ], {
                stdio: ['ignore', 'pipe', 'pipe'],
            });

            this.socatProcess.on('error', (err) => {
                log('KvmBackend: socat error:', err.message);
            });

            log(`KvmBackend: socat vsock listener started on port ${VSOCK_GUEST_PORT}`);
        } catch (e) {
            logError('KvmBackend: failed to start socat:', e.message);
        }
    }

    /** @brief bridge socketのサーバを起動し、ゲストの接続を受け付ける */
    _startBridgeServer() {
        // socat (ゲスト→vsock→socat→bridge.sock) と_forwardToGuestからの接続を受け付けるUnix socketサーバを作成する
        // socatからの最初の着信接続がゲストのsdk-daemonである
        return new Promise((resolve) => {
            this._bridgeServer = net.createServer((conn) => {
                if (!this.guestConnected) {
                    log('KvmBackend: guest connected via vsock bridge');
                    this.guestConnected = true;
                    this._guestConn = conn;
                    this._guestBuffer = Buffer.alloc(0);

                    conn.on('data', (data) => {
                        this._handleGuestData(data);
                    });

                    // errorの後には必ずcloseが発生するため、状態はcloseで戻す
                    conn.on('error', (err) => {
                        logError('KvmBackend: guest connection error:', err.message);
                    });

                    const connection = this._cancelToken();
                    conn.on('close', () => {
                        log('KvmBackend: guest connection closed');
                        this.guestConnected = false;
                        this.guestReady = false;
                        this._guestConn = null;
                        connection.cancel();
                        this._failPendingRequests('Guest connection closed');
                    });

                    // 起動後に再接続したゲストは、準備ができたかを改めて確認する
                    if (this.guestStarted) {
                        this._waitForGuestReady(connection,
                            Date.now() + this.guestWaitTimeout
                        ).catch((e) => {
                            logError(`KvmBackend: reconnect: ${e.message}`);
                        });
                    }

                    this.emitEvent({
                        type: 'networkStatus',
                        status: 'connected',
                    });
                    resolve();
                }
            });

            this._bridgeServer.listen(this.bridgeSock, () => {
                log(`KvmBackend: bridge server listening on ${this.bridgeSock}`);
            });

            this._bridgeServer.on('error', (err) => {
                logError('KvmBackend: bridge server error:', err.message);
            });
        });
    }

    /** @brief ゲストから受信したメッセージを解析して振り分ける */
    _handleGuestData(data) {
        // ゲストのsdk-daemonから受信したメッセージを解析して振り分ける
        this._guestBuffer = Buffer.concat([this._guestBuffer, data]);
        while (true) {
            const parsed = parseMessage(this._guestBuffer);
            if (!parsed) break;
            this._guestBuffer = parsed.remaining;
            const msg = parsed.message;

            // デバッグ用に、全てのゲストメッセージを復号したJSONでログに記録する
            log('KvmBackend: guest message:', JSON.stringify(msg).substring(0, 500));

            if (FORWARDED_EVENTS.has(msg.type)) {
                this._emitGuestEvent(msg);
            } else if (msg.type === 'event' && FORWARDED_EVENTS.has(msg.event)) {
                // ゲストは{type:"event", event:"networkStatus", params:{...}}を送る
                this._emitGuestEvent({ type: msg.event, ...msg.params });
            } else if (msg.type === 'response' || msg.success !== undefined) {
                // 送信したリクエストへの応答: 保留中のコールバックに渡す
                // ゲストは{type:"response", id:"1", result:{success:true}}を送る
                if (msg.error) {
                    log(`KvmBackend: guest response ERROR for id=${msg.id}:`, JSON.stringify(msg.error));
                }
                if (this._pendingCallbacks && msg.id !== undefined) {
                    const cb = this._pendingCallbacks.get(String(msg.id));
                    if (cb) {
                        this._pendingCallbacks.delete(String(msg.id));
                        cb(msg);
                    }
                }
            } else {
                log('KvmBackend: unhandled guest message:', JSON.stringify(msg));
            }
        }
    }

    /** @brief ゲストのイベントをアプリ向けに整えて配信する */
    _emitGuestEvent(event) {
        if (event.type === 'exit') this.processes.delete(event.id);
        this.emitEvent(normalizeGuestEvent(event));
    }

    // 接続が切れた後に応答は届かないため、時間切れを待機せずに失敗させる
    /** @brief 保留中の全リクエストを失敗させる */
    _failPendingRequests(message) {
        const pending = this._pendingCallbacks;
        if (!pending) return;
        this._pendingCallbacks = new Map();
        for (const cb of pending.values()) cb({ error: { message } });
    }

    /** @brief bridgeを起動し、ゲストの接続か期限か取り消しまで待機する */
    async _waitForGuest(token) {
        if (token.cancelled) return;

        // bridgeのUnix socketサーバを起動してから、vsockで待ち受けるsocatを起動する
        // ゲストのsdk-daemonは起動後に接続する
        const bridgeReady = this._startBridgeServer();
        this._startVsockBridge();

        return new Promise((resolve) => {
            let settled = false;
            let offCancel = () => {};

            /** @brief タイマーと取り消し監視を解除して、1度のみ解決する */
            const finish = () => {
                if (settled) return;
                settled = true;
                clearTimeout(deadlineTimer);
                offCancel();
                resolve();
            };

            const deadlineTimer = setTimeout(() => {
                logError('KvmBackend: guest readiness timeout');
                finish();
            }, this.guestWaitTimeout);
            bridgeReady.then(finish);
            offCancel = token.onCancel(finish);
        });
    }

    // コマンドは書き込んだsocketを保持する: 並行する後片付けがsocketを破棄して_qmpClientをnullにしても、
    // タイマが存在しないclientに触れないよう、コマンドを確定させる必要がある
    /** @brief QMPコマンドを送信して応答を返す */
    _sendQmpCommand(command) {
        return new Promise((resolve, reject) => {
            const client = this._qmpClient;
            if (!client || client.destroyed) {
                reject(new Error('QMP not connected'));
                return;
            }

            let responseBuffer = '';
            let timer = null;
            /** @brief タイマーとリスナーを解除して、応答を確定する */
            const settle = (err, value) => {
                clearTimeout(timer);
                client.removeListener('data', onData);
                client.removeListener('close', onClose);
                if (err) reject(err);
                else resolve(value);
            };
            /** @brief 受信データを蓄積し、JSONが完成した時点で確定する */
            const onData = (data) => {
                responseBuffer += data.toString();
                try {
                    settle(null, JSON.parse(responseBuffer));
                } catch (_) {
                    // JSONが未完成のため、蓄積を続ける
                }
            };
            /** @brief 応答前の切断をエラーとして確定する */
            const onClose = () => {
                settle(new Error('QMP connection closed'));
            };

            client.on('data', onData);
            client.once('close', onClose);
            timer = setTimeout(() => {
                settle(new Error('QMP command timeout'));
            }, this.qmpCommandTimeout);
            try {
                client.write(JSON.stringify({ execute: command }) + '\n');
            } catch (err) {
                settle(err);
            }
        });
    }

    /**
     * @brief 保留中のSDKをゲストに導入する
     *
     * 保留はゲストが成功を返した場合のみ消す
     * 失敗は例外で伝える
     */
    async _ensureSdkInstalled() {
        const pending = this._pendingSdkInstall;
        if (!pending) return;
        log('KvmBackend: installing SDK in guest');
        await this._forwardToGuest({ method: 'installSdk', params: pending });
        if (this._pendingSdkInstall === pending) {
            this._pendingSdkInstall = null;
        }
    }

    /** @brief ゲストへリクエストを送り、応答を返す */
    _forwardToGuest(request, timeoutMs = 30000) {
        return new Promise((resolve, reject) => {
            if (!this._guestConn || !this.guestConnected) {
                reject(new Error('Guest not connected'));
                return;
            }

            // 応答の対応付けのため、IDがなければ一意なIDを割り当てる
            if (request.id === undefined) {
                if (!this._nextRequestId) this._nextRequestId = 1;
                request.id = String(this._nextRequestId++);
            }

            if (!this._pendingCallbacks) {
                this._pendingCallbacks = new Map();
            }

            const timer = setTimeout(() => {
                this._pendingCallbacks.delete(request.id);
                reject(new Error('Guest communication timeout'));
            }, timeoutMs);

            this._pendingCallbacks.set(request.id, (response) => {
                clearTimeout(timer);
                if (response.error) {
                    reject(new Error(
                        response.error.message || String(response.error)));
                    return;
                }
                resolve(response.result || response);
            });

            try {
                // ゲストは{type:"request", method:..., params:..., id:...}の形式を想定する
                const wireMsg = { type: 'request', ...request };
                // paramsはトークンを含むため、ログには秘匿化したコピーを出力する
                const { env: guestEnv, ...loggable } = wireMsg.params || {};
                log('KvmBackend: forwarding to guest:',
                    JSON.stringify(redactSecrets(
                        { ...wireMsg, params: loggable })).substring(0, 200)
                    + (guestEnv ? ' [env: redacted]' : ''));
                writeMessage(this._guestConn, wireMsg);
            } catch (err) {
                clearTimeout(timer);
                this._pendingCallbacks.delete(request.id);
                reject(err);
            }
        });
    }

    // シグナルで終了した場合、exitCodeはnullのままになる
    /** @brief QEMUが実行中か返す */
    _isQemuRunning() {
        const qemu = this.qemuProcess;
        return !!qemu && qemu.exitCode === null && qemu.signalCode === null;
    }

    /** @brief QEMUが終了するか、ms経過するまで待機する */
    _waitForQemuExit(ms) {
        if (!this._isQemuRunning()) return Promise.resolve();
        const qemu = this.qemuProcess;
        return new Promise((resolve) => {
            /** @brief 終了の監視を解除して、待機を終える */
            const finish = () => {
                clearTimeout(timer);
                qemu.removeListener('exit', finish);
                resolve();
            };
            const timer = setTimeout(finish, ms);
            qemu.once('exit', finish);
        });
    }

    /** @brief VMを停止して所有するリソースを解放する */
    async stopVM() {
        log('KvmBackend: stopVM');
        this.requestStop();

        // 1. QMPでACPIシャットダウンする
        try {
            await this._sendQmpCommand('system_powerdown');
            log('KvmBackend: ACPI shutdown sent');
        } catch (e) {
            log('KvmBackend: ACPI shutdown failed:', e.message);
        }

        // 2. QEMUの終了を最大10秒待機してから、QMPで強制終了する
        await this._waitForQemuExit(10000);
        if (this._isQemuRunning()) {
            this._sendQmpCommand('quit').catch(() => {});
            await this._waitForQemuExit(3000);
        }

        // 3. まだ実行中の場合はSIGKILLする
        if (this._isQemuRunning()) {
            try {
                this.qemuProcess.kill('SIGKILL');
                log('KvmBackend: QEMU force killed');
            } catch (e) {
                log('KvmBackend: QEMU kill error:', e.message);
            }
        }

        // 4. 補助プロセスを終了し、接続を閉じて、セッションを削除する
        this._cleanupOwnedResources();
        return {};
    }

    // 停止が期限を超えた場合と、起動の取り消しが完了した後に使用する、最終手段の同期的な後片付け
    /** @brief QEMUをSIGKILLして所有するリソースを解放する */
    forceCleanup() {
        log('KvmBackend: forcing cleanup of owned resources');
        if (this.qemuProcess) {
            try {
                this.qemuProcess.kill('SIGKILL');
            } catch (e) {
                log('KvmBackend: QEMU kill error:', e.message);
            }
        }
        this._cleanupOwnedResources();
    }

    /** @brief 所有するプロセス、接続、セッションを解放し、状態を初期化する */
    _cleanupOwnedResources() {
        /** @brief objがあればmethodを呼び出し、例外は無視する */
        const cleanup = (obj, method) => {
            if (!obj) return;
            try { obj[method](); } catch (_) {}
        };
        cleanup(this.virtiofsdProcess, 'kill');
        cleanup(this.socatProcess, 'kill');
        cleanup(this._qmpClient, 'destroy');
        cleanup(this._guestConn, 'destroy');
        cleanup(this._bridgeServer, 'close');
        this.virtiofsdProcess = null;
        this.socatProcess = null;
        this._qmpClient = null;
        this._guestConn = null;
        this._bridgeServer = null;
        this.monitorSock = null;
        this.bridgeSock = null;
        this.guestCid = null;

        if (this.sessionDir) {
            try {
                fs.rmSync(this.sessionDir, { recursive: true, force: true });
                log(`KvmBackend: cleaned up session dir: ${this.sessionDir}`);
            } catch (e) {
                log('KvmBackend: session cleanup error:', e.message);
            }
            this.sessionDir = null;
        }

        this.running = false;
        this.guestConnected = false;
        this.guestReady = false;
        this.guestStarted = false;
        this.qemuProcess = null;
        this.emitEvent({ type: 'networkStatus', status: 'disconnected' });
    }

    /** @brief VMが実行中か返す */
    isRunning() {
        return { running: this.running };
    }

    /** @brief ゲストが接続済みで準備完了か返す */
    isGuestConnected() {
        return { connected: this.guestConnected && this.guestReady };
    }

    /** @brief ゲストでプロセスを起動する */
    async spawn(params) {
        const { id } = params;
        log(`KvmBackend spawn: id=${id}, forwarding to guest`);

        // 起動する前に、ゲストにSDKがインストール済みであることを確認する
        await this._ensureSdkInstalled();

        const { mounts, rejected } =
            this._guestMounts(params.additionalMounts);
        const guestParams = mounts
            ? { ...params, additionalMounts: mounts } : params;
        // イベント (stdout/stderr/exit) は、単一のゲスト接続から_handleGuestDataに届き、
        // 応答より先に届く場合があるため、先にプロセスを登録する
        this.processes.set(id, { remote: true });
        try {
            const result = await this._forwardToGuest({
                method: 'spawn', params: guestParams
            });
            if (rejected.length === 0) return result;
            return {
                ...result,
                failedMounts: [...(result.failedMounts || []), ...rejected],
            };
        } catch (e) {
            // アプリはエラー文で容量不足等を見分けるため、そのまま返す
            this.processes.delete(id);
            logError(`KvmBackend: spawn failed: ${e.message}`);
            throw e;
        }
    }

    /**
     * @brief spawnのマウント指定を検証し、ゲストに渡す形にする
     * @param {object} [additionalMounts] マウント名からpathとmodeへの対応
     * @returns {{mounts: ?object, rejected: string[]}} ゲストに渡すマウントと、拒否した名前
     */
    _guestMounts(additionalMounts) {
        if (!additionalMounts) return { mounts: null, rejected: [] };
        const mounts = {};
        const rejected = [];
        for (const [name, info] of Object.entries(additionalMounts)) {
            const { subpath, reason } = guestShareSubpath(info && info.path);
            if (reason) {
                log(`KvmBackend: rejecting mount "${name}": ${reason}`);
                rejected.push(name);
                continue;
            }
            mounts[name] = { ...info, path: subpath };
        }
        return { mounts, rejected };
    }

    /** @brief ゲストのプロセスを終了する */
    async kill(params) {
        log(`KvmBackend kill: id=${params.id}`);
        try {
            await this._forwardToGuest({ method: 'kill', params });
        } catch (e) {
            log(`KvmBackend: kill forward failed: ${e.message}`);
        }
        return {};
    }

    /** @brief ゲストのプロセスの標準入力へ書き込む */
    async writeStdin(params) {
        // ゲストのRPCはstdinをリクエストではなく通知 (送りっぱなし) として扱う
        // type:"request"で送ると"unknown method"が返る
        if (!this._guestConn || !this.guestConnected) {
            log('KvmBackend: writeStdin: guest not connected');
            return {};
        }
        try {
            writeMessage(this._guestConn, {
                type: 'notification', method: 'stdin', params,
            });
        } catch (e) {
            log(`KvmBackend: writeStdin failed: ${e.message}`);
        }
        return {};
    }

    /** @brief プロセスが登録されているか返す */
    isProcessRunning(params) {
        const { id } = params;
        return { running: this.processes.has(id) };
    }

    /** @brief ゲストにパスをマウントする */
    async mountPath(params) {
        const { mountName } = params;
        log(`KvmBackend mountPath: ${mountName} -> ${params.subpath}`);
        const { subpath, reason } = guestShareSubpath(params.subpath);
        if (reason) throw new Error(`mountPath rejected: ${reason}`);
        const result = await this._forwardToGuest({
            method: 'mountPath', params: { ...params, subpath }
        });
        return { guestPath: result.mountPoint };
    }

    /** @brief ゲストのファイルを読み込む */
    async readFile(params) {
        log(`KvmBackend readFile: ${params.filePath}`);
        // ゲストが拒否した時や未接続の時に、ホスト側で読み直さない
        return this._forwardToGuest({ method: 'readFile', params });
    }

    /** @brief ゲストにSDKをインストールする (未準備の場合はspawnまで保留する) */
    async installSdk(params) {
        const { sdkSubpath, version } = params;
        log(`KvmBackend installSdk: ${sdkSubpath}@${version}`);
        const share = guestShareSubpath(sdkSubpath);
        if (share.reason) {
            throw new Error(`installSdk rejected: ${share.reason}`);
        }
        // ゲストにSDKを準備させるために転送する (転送できない場合はspawnまで延期する)
        this._pendingSdkInstall = { ...params, sdkSubpath: share.subpath };
        if (this.guestConnected && this.guestReady) {
            try {
                await this._ensureSdkInstalled();
                return {};
            } catch (e) {
                logError(`KvmBackend: installSdk failed: ${e.message}`);
                // 接続が残っている場合は拒否されたということであるため、呼び出し元に伝えて終了する
                if (this.guestConnected) {
                    this._pendingSdkInstall = null;
                    throw e;
                }
            }
        }
        log('KvmBackend: guest not ready, will install SDK before spawn');
        return {};
    }

    /** @brief 承認済みOAuthトークンをゲストに登録する */
    async addApprovedOauthToken(params) {
        log('KvmBackend: addApprovedOauthToken');
        // 接続済みの場合はゲストに転送する
        if (this.guestConnected) {
            try {
                await this._forwardToGuest({
                    method: 'addApprovedOauthToken', params
                });
            } catch (e) {
                log('KvmBackend: OAuth forward failed:', e.message);
            }
        }
        return {};
    }

    /** @brief 未検証のゲストRPCのため、常にエラーを送出する */
    async sendGuestResponse(params) {
        throw unverifiedGuestRpcError('sendGuestResponse');
    }

    /** @brief 未検証のゲストRPCのため、常にエラーを送出する */
    async getSessionsDiskInfo(params) {
        throw unverifiedGuestRpcError('getSessionsDiskInfo');
    }

    /** @brief 未検証のゲストRPCのため、常にエラーを送出する */
    async deleteSessionDirs(params) {
        throw unverifiedGuestRpcError('deleteSessionDirs');
    }

    /** @brief 未検証のゲストRPCのため、常にエラーを送出する */
    async pruneSessionCaches(params) {
        throw unverifiedGuestRpcError('pruneSessionCaches');
    }
}

// ============================================================
// UnavailableBackend: 隔離できない環境で実行を拒否する
// ============================================================

/**
 * @brief 隔離の手段がない場合に、VMの起動とプロセスの実行を全て拒否するbackend
 *
 * デーモンは終了せず、理由をエラーとしてアプリへ返す
 * 終了すると、アプリがデーモンの起動を繰り返すためである
 */
class UnavailableBackend extends LocalBackend {
    /** @brief 拒否する理由を記憶する */
    constructor(emitEvent, reason) {
        super(emitEvent, 'UnavailableBackend', 'SIGTERM');
        this.reason = reason;
    }

    /** @brief 拒否する理由と対処方法を持つエラーを作成する */
    _refusal() {
        return new Error(`Cowork needs an isolated environment: ${this.reason}. `
            + 'Install or fix bubblewrap (claude-desktop --doctor shows the '
            + 'details), or set COWORK_VM_BACKEND=host to run without isolation.');
    }

    /** @brief 常に拒否する */
    async startVM() {
        throw this._refusal();
    }

    /** @brief 常に拒否する */
    async spawn() {
        throw this._refusal();
    }

    /** @brief 常に拒否する */
    async mountPath() {
        throw this._refusal();
    }

    /** @brief 常に拒否する */
    async installSdk() {
        throw this._refusal();
    }
}

// ============================================================
// backendの判定
// ============================================================

/**
 * @brief bwrapがsandboxを作成できるかを確認する
 * @returns {string|null} 使用できない理由、使用できる場合はnull
 */
function probeBwrap() {
    let problem = 'bubblewrap is not installed';
    if (BWRAP_PATH) {
        try {
            execFileSync(BWRAP_PATH, ['--ro-bind', '/', '/', 'true'], {
                env: {}, stdio: 'pipe', timeout: 5000
            });
            return null;
        } catch (e) {
            problem = 'the bubblewrap sandbox test failed';
            logError(`bwrap probe failed: ${e.message || '(no message)'}`);
            const stderr = e.stderr ? e.stderr.toString().trim() : '';
            if (stderr) {
                logError(`bwrap stderr: ${stderr.slice(0, 500)}`);
            }
        }
    }
    logError(`Backend: none (${problem}). Cowork will refuse to start. `
        + 'Fix bwrap, or set COWORK_VM_BACKEND=kvm to opt into KVM.');
    return problem;
}

/**
 * @brief 使用するbackendを判定して作成する
 * @param {function} emitEvent イベントを配信する関数
 * @returns {object} KvmBackend、BwrapBackend、HostBackend、UnavailableBackendのいずれか
 * @note HostBackendは明示的に指定された場合のみ返し、自動判定では選ばない (D-010)
 */
function detectBackend(emitEvent) {
    const override = BACKEND_OVERRIDE;
    if (override) {
        log(`Backend override: ${override}`);
        switch (override.toLowerCase()) {
        case 'kvm':
            return new KvmBackend(emitEvent);
        case 'bwrap': {
            const problem = probeBwrap();
            return problem
                ? new UnavailableBackend(emitEvent, problem)
                : new BwrapBackend(emitEvent);
        }
        case 'host':
            return new HostBackend(emitEvent);
        default:
            logError(`Unknown backend override "${override}", falling back to auto-detect`);
        }
    }

    // 自動判定: 最初にbwrapを試す
    // bwrapがインストール済みでsandboxのprobeが失敗した場合は、黙ってKVMに進まずに実行を拒否する
    // この状態でKVMを自動選択すると、rootfsが未準備の場合にユーザが壊れた再試行ループに陥る (#351)
    if (BWRAP_PATH) {
        const problem = probeBwrap();
        if (problem) return new UnavailableBackend(emitEvent, problem);
        log('Backend: bwrap');
        // KVM優先の自動判定から更新したユーザ向けの案内
        try {
            fs.accessSync('/dev/kvm',
                fs.constants.R_OK | fs.constants.W_OK);
            log('Note: KVM is available but bwrap is now the default. '
                + 'Set COWORK_VM_BACKEND=kvm for full VM isolation.');
        } catch (_) { /* KVMが使用できないため、案内は不要 */ }
        return new BwrapBackend(emitEvent);
    }
    log('bwrap not installed');

    // 注: rootfsはここでは確認しない
    // アプリはrootfsをbundlePathにダウンロードするが、bundlePathはstartVM()まで不明である
    // rootfsの確認は、代わりにstartVMの時に行う
    try {
        fs.accessSync('/dev/kvm', fs.constants.R_OK | fs.constants.W_OK);
        execFileSync('which', ['qemu-system-x86_64'], { stdio: 'pipe' });
        fs.accessSync('/dev/vhost-vsock', fs.constants.R_OK);
        log('Backend: kvm (all requirements met)');
        return new KvmBackend(emitEvent);
    } catch (e) {
        log(`KVM not available: ${e.message}`);
    }

    logError('Backend: none. Cowork will refuse to start.');
    return new UnavailableBackend(emitEvent,
        'neither bubblewrap nor KVM is available');
}

// ============================================================
// VMManager: 薄いディスパッチャ
// ============================================================

/** @brief リクエストをbackendに振り分け、VMのライフサイクルとイベント配信を管理する */
class VMManager {
    /** @brief backendを判定し、ライフサイクルキューを初期化する */
    constructor() {
        this.eventSubscribers = new Set();
        this.backend = detectBackend((event) => this.broadcastEvent(event));
        // startVMとstopVMは1つのFIFOを共有し、2回目の開始が2つ目のoverlay/sessionDirを作成することと、
        // 停止が起動中のVMを破棄することを防ぐ
        // 状態の読み取りはキューを経由しない
        this._vmLifecycleBusy = false;
        this._vmLifecycleQueue = [];
        this._vmLifecycleActive = null;
        this._shuttingDown = false;
        this.shutdownTimeout = 30000;
    }

    /** @brief VMのライフサイクル操作をFIFOに追加し、結果を返す */
    _enqueueVMLifecycle(kind, task) {
        if (this._shuttingDown) {
            return Promise.reject(new Error('Shutting down'));
        }
        let entry;
        const promise = new Promise((resolve, reject) => {
            let settled = false;
            /** @brief Promiseを1度のみ確定する */
            const settle = (fn, value) => {
                if (settled) return;
                settled = true;
                fn(value);
            };
            let resolveDone;
            const done = new Promise((resolvePromise) => {
                resolveDone = resolvePromise;
            });
            /** @brief このentryを実行中にして、taskを実行する */
            const run = () => {
                this._vmLifecycleActive = entry;
                let result;
                try {
                    result = Promise.resolve(task());
                } catch (e) {
                    result = Promise.reject(e);
                }
                result.then(
                    (value) => {
                        resolveDone();
                        this._releaseVMLifecycle(entry);
                        settle(resolve, value);
                    },
                    (error) => {
                        resolveDone();
                        this._releaseVMLifecycle(entry);
                        settle(reject, error);
                    },
                );
            };
            entry = {
                kind,
                run,
                done,
                cancelled: false,
                cancel(error) {
                    if (entry.cancelled) return;
                    entry.cancelled = true;
                    settle(reject, error);
                },
            };
            if (this._vmLifecycleBusy) {
                this._vmLifecycleQueue.push(entry);
                return;
            }
            this._vmLifecycleBusy = true;
            run();
        });
        return promise;
    }

    /** @brief 完了した操作を解除して、次の操作を実行する */
    _releaseVMLifecycle(entry) {
        if (this._vmLifecycleActive === entry) {
            this._vmLifecycleActive = null;
        }
        if (this._shuttingDown) {
            this._vmLifecycleBusy = false;
            return;
        }
        let next = this._vmLifecycleQueue.shift();
        while (next && next.cancelled) {
            next = this._vmLifecycleQueue.shift();
        }
        if (next) {
            next.run();
        } else {
            this._vmLifecycleBusy = false;
        }
    }

    /** @brief 保留中と実行中のstart操作を取り消す */
    _cancelPendingStarts(error) {
        for (const entry of this._vmLifecycleQueue) {
            if (entry.kind === 'start') entry.cancel(error);
        }
        const active = this._vmLifecycleActive;
        if (active && active.kind === 'start') active.cancel(error);
    }

    /** @brief シャットダウンを開始し、ライフサイクル操作を取り消す */
    beginShutdown() {
        if (this._shuttingDown) return;
        this._shuttingDown = true;
        if (this.backend && typeof this.backend.requestStop === 'function') {
            this.backend.requestStop();
        }
        const error = new Error('Shutting down');
        for (const entry of this._vmLifecycleQueue) entry.cancel(error);
        this._vmLifecycleQueue.length = 0;
        if (this._vmLifecycleActive) this._vmLifecycleActive.cancel(error);
    }

    /** @brief VMを停止し、期限を超えた場合は強制的に後片付けする */
    async shutdown() {
        const active = this._vmLifecycleActive;
        this.beginShutdown();
        const stop = active && active.kind === 'stop'
            ? active.done
            : Promise.resolve().then(() => this.backend.stopVM());
        const timedOut = await this._waitWithDeadline(
            Promise.resolve(stop).catch((e) => {
                logError('Shutdown stop error:', e.message);
            }),
            this.shutdownTimeout,
        );
        if (timedOut) {
            logError('Shutdown stop deadline exceeded — forcing cleanup');
            if (this.backend &&
                    typeof this.backend.forceCleanup === 'function') {
                try {
                    this.backend.forceCleanup();
                } catch (e) {
                    logError('Shutdown force cleanup error:', e.message);
                }
            }
        }
    }

    /** @brief 期限が先の場合はtrue、promiseが先に確定した場合はfalseで解決する */
    _waitWithDeadline(promise, ms) {
        return new Promise((resolve) => {
            let settled = false;
            /** @brief タイマーを解除して、タイムアウトの有無を1度のみ返す */
            const finish = (timedOut) => {
                if (settled) return;
                settled = true;
                clearTimeout(timer);
                resolve(timedOut);
            };
            const timer = setTimeout(() => finish(true), ms);
            promise.then(
                () => finish(false),
                () => finish(false),
            );
        });
    }

    // --- 設定 ---

    /** @brief メモリとCPUの設定をbackendに適用する */
    configure(params) {
        const config = {};
        if (params.memoryMB !== undefined) config.memoryMB = params.memoryMB;
        if (params.cpuCount !== undefined) config.cpuCount = params.cpuCount;
        // initは非同期だが、protocolではconfigureは同期である
        // 設定は完了を待機しなくても問題ない
        this.backend.init(config).catch((e) => {
            logError('Backend init error:', e.message);
        });
        // 適用した設定のみをログに記録する: paramsにはキー名が無害に見えるenv類の値
        // (認証情報を含むproxy URL等) が含まれる場合がある
        log('Configured:', config);
        return {};
    }

    // --- VMライフサイクル (直列化) ---

    /** @brief VMの開始をキューに追加する */
    async startVM(params) {
        return this._enqueueVMLifecycle(
            'start', () => this.backend.startVM(params)
        );
    }

    /** @brief 保留中の開始を取り消し、VMの停止をキューに追加する */
    stopVM() {
        this._cancelPendingStarts(new Error('VM stop requested'));
        if (this.backend && typeof this.backend.requestStop === 'function') {
            this.backend.requestStop();
        }
        return this._enqueueVMLifecycle('stop', () => this.backend.stopVM());
    }

    // --- メモリ ---

    /** @brief ホストのメモリ情報を返す */
    getMemoryInfo() {
        let availableBytes = os.freemem();
        try {
            const meminfo = fs.readFileSync('/proc/meminfo', 'utf8');
            const match = meminfo.match(/^MemAvailable:\s+(\d+)\s+kB/m);
            if (match) {
                availableBytes = parseInt(match[1], 10) * 1024;
            }
        } catch (e) {
            log('getMemoryInfo: /proc/meminfo unavailable:', e.message);
        }
        return {
            totalBytes: os.totalmem(),
            freeBytes: os.freemem(),
            availableBytes,
        };
    }

    // --- イベント (backendではなくVMManagerが管理する) ---

    /** @brief socketをイベントの購読者に追加する */
    subscribeEvents(socket) {
        this.eventSubscribers.add(socket);
        socket.on('close', () => {
            this.eventSubscribers.delete(socket);
        });
        return {};
    }

    /** @brief 全購読者にイベントを配信する */
    broadcastEvent(event) {
        for (const socket of this.eventSubscribers) {
            try {
                writeMessage(socket, event);
            } catch (e) {
                log('Failed to send event:', e.message);
                this.eventSubscribers.delete(socket);
            }
        }
    }
}

// ============================================================
// メソッドの振り分け
// ============================================================

const vm = new VMManager();

// VMManagerが扱うもの以外は、backendを直接呼び出す
const METHODS = {
    configure: (params) => vm.configure(params),
    startVM: (params) => vm.startVM(params),
    stopVM: () => vm.stopVM(),
    isRunning: () => vm.backend.isRunning(),
    isGuestConnected: () => vm.backend.isGuestConnected(),
    spawn: (params) => vm.backend.spawn(params),
    kill: (params) => vm.backend.kill(params),
    writeStdin: (params) => vm.backend.writeStdin(params),
    isProcessRunning: (params) => vm.backend.isProcessRunning(params),
    mountPath: (params) => vm.backend.mountPath(params),
    readFile: (params) => vm.backend.readFile(params),
    installSdk: (params) => vm.backend.installSdk(params),
    addApprovedOauthToken: (params) => vm.backend.addApprovedOauthToken(params),
    sendGuestResponse: (params) => vm.backend.sendGuestResponse(params),
    getSessionsDiskInfo: (params) => vm.backend.getSessionsDiskInfo(params),
    deleteSessionDirs: (params) => vm.backend.deleteSessionDirs(params),
    pruneSessionCaches: (params) => vm.backend.pruneSessionCaches(params),
    getNetworkDrives: () => ({ drives: [] }),
    getMemoryInfo: () => vm.getMemoryInfo(),
    // リクエストの内容はhandleRequestが記録するため、何もしない
    setDebugLogging: () => ({}),
    subscribeEvents: (params, socket) => vm.subscribeEvents(socket),
};

// getHostMemoryは意図的に実装しない
// 上流のoDr()はgetHostMemoryを調べ、例外を「ホストメモリの値なし」 (null) として扱うため、
// ディスパッチャの"unknown method: getHostMemory"という応答が正しい回答になる
// os.totalmem()/os.freemem()から値を導くと、ホストのメモリがゲストのメモリとして報告される
// ホストの値はgetMemoryInfoが別に提供している
// 値が認証情報であるキー
// 上流18.xはaddApprovedOauthToken {token}とspawn {oauthToken}を送る
// 部分一致で照合するため、名前を変えた派生 (accessToken、apiKey等) も隠される
const SECRET_KEY_PATTERN =
    /token|secret|passw(?:or)?d|api[-_]?key|authorization|credential|cookie/i;
const REDACT_MAX_DEPTH = 8;

/**
 * @brief デーモンのログに安全に書き込めるvalueのコピーを返す
 *
 * 秘密らしいキーの値は、ネストの深さに関係なく全て'[redacted]'に置き換える
 * ログ用途のみで、リクエスト自体は変更しない
 *
 * @param {*} value コピーする値
 * @param {number} [depth] 現在のネストの深さ
 * @returns {*} 秘匿化したコピー
 */
function redactSecrets(value, depth = 0) {
    if (value === null || typeof value !== 'object') return value;
    if (depth >= REDACT_MAX_DEPTH) return '[truncated]';
    if (Array.isArray(value)) {
        return value.map((item) => redactSecrets(item, depth + 1));
    }
    const out = {};
    for (const [key, item] of Object.entries(value)) {
        out[key] = SECRET_KEY_PATTERN.test(key)
            ? '[redacted]'
            : redactSecrets(item, depth + 1);
    }
    return out;
}

/**
 * @brief リクエストを該当するメソッドに振り分けて応答を作成する
 * @param {object} request methodとparamsを持つリクエスト
 * @param {object} socket クライアントのsocket
 * @returns {Promise<object>} successとresultまたはerrorを持つ応答
 */
async function handleRequest(request, socket) {
    const { method, params } = request;
    // ログに出力される前に、envブロック (APIキーやトークンを含む可能性がある) と
    // 秘密を持つparams (token、oauthToken等) を秘匿化する
    if (params) {
        const { env, ...rest } = params;
        const summary = JSON.stringify(redactSecrets(rest)).substring(0, 2000)
            + (env ? ' [env: redacted]' : '');
        log(`Request: ${method}`, summary);
    } else {
        log(`Request: ${method}`);
    }

    const handler = METHODS[method];
    if (!handler) {
        // クライアントはこの小文字の文言と完全一致で照合し、
        // refreshGuestProxyを未対応、EDRをホストによる拒否と分類する
        return { success: false, error: `unknown method: ${method}` };
    }

    try {
        const result = await handler(params || {}, socket);
        return { success: true, result: result || {} };
    } catch (e) {
        logError(`Method ${method} failed:`, e.message);
        return { success: false, error: e.message };
    }
}

// ============================================================
// ソケットサーバ
// ============================================================

/** @brief 古いソケットファイルを削除する */
function cleanupSocket() {
    try {
        if (fs.existsSync(SOCKET_PATH)) {
            fs.unlinkSync(SOCKET_PATH);
        }
    } catch (e) {
        // 後片付けのエラーは無視する
    }
}

/** @brief ソケットサーバを起動し、シグナルハンドラを登録する */
function startServer() {
    // 残っている古いソケットを片付ける
    cleanupSocket();

    const server = net.createServer((socket) => {
        log('Client connected');
        let buffer = Buffer.alloc(0);

        socket.on('data', (data) => {
            buffer = Buffer.concat([buffer, data]);

            // buffer内の完全なメッセージを全て処理する
            let parsed;
            try {
                parsed = parseMessage(buffer);
            } catch (e) {
                logError('Parse error:', e.message);
                buffer = Buffer.alloc(0);
                return;
            }

            while (parsed) {
                buffer = parsed.remaining;
                const request = parsed.message;
                // 長いリクエスト (startVM) が同じ接続の後続フレームを塞がないように、
                // 完了を待機せずに振り分ける
                handleRequest(request, socket).then((response) => {
                    // 持続接続のクライアントが応答と保留中のリクエストを対応付けるため、
                    // リクエストのidを返す
                    if (request.id !== undefined) {
                        response.id = request.id;
                    }
                    if (!socket.destroyed) {
                        writeMessage(socket, response);
                    }
                }).catch((e) => {
                    logError('Response write failed:', e.message);
                });

                try {
                    parsed = parseMessage(buffer);
                } catch (e) {
                    logError('Parse error:', e.message);
                    buffer = Buffer.alloc(0);
                    return;
                }
            }
        });

        socket.on('error', (err) => {
            if (err.code !== 'ECONNRESET' && err.code !== 'EPIPE') {
                log('Socket error:', err.message);
            }
        });

        socket.on('close', () => {
            log('Client disconnected');
        });
    });

    server.on('error', (err) => {
        if (err.code === 'EADDRINUSE') {
            logError('Socket already in use:', SOCKET_PATH);
            logError('Another instance may be running. Exiting.');
            process.exit(1);
        }
        logError('Server error:', err.message);
    });

    server.listen(SOCKET_PATH, () => {
        // ソケットの権限を設定する (所有者のみアクセス可能)
        try {
            fs.chmodSync(SOCKET_PATH, 0o700);
        } catch (e) {
            // 致命的ではない
        }
        console.log(`${LOG_PREFIX} Service started on ${SOCKET_PATH}`);
        logLifecycle('listening', SOCKET_PATH);
    });

    // 正常終了 (graceful shutdown) の処理
    let shuttingDown = false;
    /** @brief 2重実行を防ぎつつ、サーバーを終了する */
    const shutdown = () => {
        if (shuttingDown) return;
        shuttingDown = true;
        log('Shutting down...');
        server.close();
        vm.shutdown().catch((e) => {
            logError('Shutdown error:', e.message);
        }).finally(() => {
            cleanupSocket();
            process.exit(0);
        });
    };

    process.on('SIGTERM', () => {
        logLifecycle('SIGTERM received');
        shutdown();
    });
    process.on('SIGINT', () => {
        logLifecycle('SIGINT received');
        shutdown();
    });
    process.on('uncaughtException', (err) => {
        logLifecycle('uncaughtException', err);
        shutdown();
    });
    process.on('unhandledRejection', (reason) => {
        logLifecycle('unhandledRejection', reason);
    });
    process.on('exit', (code) => {
        logLifecycle('exit', `code=${code}`);
    });
}

// ============================================================
// エントリポイント
// ============================================================

// startServer()は常に最初に古いソケットを削除する
// アプリの再試行ラッパには10秒のspawnクールダウン (_lastSpawn) があり、デーモンの重複起動を防ぐ
// そのため単純な同期的削除により、非同期の接続テストがアプリの再試行中に起動を遅らせる競合を避ける
if (require.main === module) {
    logLifecycle('startup', `pid=${process.pid} sock=${SOCKET_PATH}`);
    startServer();
}

module.exports = {
    validateMountPath,
    loadBwrapMountsConfig,
    mergeBwrapArgs,
    translateGuestPath,
    cleanSpawnArgs,
    resolveWorkDir,
    validateSessionMount,
    buildHideArgs,
    buildMountRecords,
    openMountFd,
    _setBwrapBindFdCache,
    buildSessionMountArgs,
    buildSpawnEnv,
    HostBackend,
    BwrapBackend,
    KvmBackend,
    VMManager,
    handleRequest,
};
