#!/usr/bin/env node

/**
 * Linux Cowork VM Service Daemon
 *
 * Replaces the Windows cowork-vm-service for Linux. Listens on a Unix domain
 * socket using the same length-prefixed JSON protocol as the Windows named pipe.
 *
 * Architecture: VMManager (dispatcher) + pluggable backends
 *   - HostBackend:  Run processes directly on host (no isolation)
 *   - BwrapBackend: Bubblewrap namespace sandbox
 *   - KvmBackend:   QEMU/KVM virtual machine with vsock communication
 *
 * Backend selection (auto-detected or overridden via COWORK_VM_BACKEND env):
 *   1. bwrap — if bwrap is installed and functional (default)
 *   2. kvm   — if /dev/kvm, qemu-system-x86_64, and /dev/vhost-vsock
 *              are available (rootfs checked at startVM time)
 *   3. host  — fallback, no isolation
 *
 * Protocol:
 *   Transport: Unix domain socket at $XDG_RUNTIME_DIR/cowork-vm-service.sock
 *   Framing:   4-byte big-endian length prefix + JSON payload
 *   Request:   { method: "methodName", params: {...} }
 *   Response:  { success: true, result: {...} } or { success: false, error: "..." }
 *   Events:    { type: "stdout"|"stderr"|"exit"|"error"|"networkStatus"|"apiReachability", ... }
 */

const net = require('net');
const fs = require('fs');
const path = require('path');
const os = require('os');
const crypto = require('crypto');
const { spawn: spawnProcess, execSync, execFileSync } = require('child_process');

// ============================================================
// Configuration
// ============================================================

const SOCKET_PATH = (process.env.XDG_RUNTIME_DIR || '/tmp') +
    '/cowork-vm-service.sock';
const DEBUG = process.env.COWORK_VM_DEBUG === '1' ||
    process.env.CLAUDE_LINUX_DEBUG === '1';
const LOG_PREFIX = '[cowork-vm-service]';

// Backend override: set COWORK_VM_BACKEND to "host", "bwrap", or "kvm"
// to force a specific backend instead of auto-detection.
const BACKEND_OVERRIDE = process.env.COWORK_VM_BACKEND || null;

// The daemon is forked with stdio:'ignore', so console output goes nowhere.
// Write logs to a file so they're accessible for debugging.
const LOG_FILE = path.join(
    process.env.HOME || '/tmp',
    '.config', 'Claude', 'logs', 'cowork_vm_daemon.log'
);
function formatArgs(args) {
    return args.map(a => typeof a === 'string' ? a : JSON.stringify(a))
        .join(' ');
}

// Ensure the log directory exists once at startup so writeLog() isn't
// silently discarded when the daemon is the first thing writing under
// ~/.config/Claude/logs/ (issue #408 — crashes otherwise leave no trace).
try {
    fs.mkdirSync(path.dirname(LOG_FILE), { recursive: true });
} catch (_) {
    // Best-effort — writeLog() still catches any later write errors.
}

function writeLog(level, args) {
    const ts = new Date().toISOString();
    const msg = `${ts} [${level}] ${LOG_PREFIX} ${formatArgs(args)}\n`;
    try {
        fs.appendFileSync(LOG_FILE, msg);
    } catch (_) {
        // Ignore write errors (dir may not exist yet)
    }
}

// Always-on lifecycle logger for startup/shutdown/crash events so the
// death of the daemon is never silent regardless of COWORK_VM_DEBUG.
function logLifecycle(event, detail) {
    const stack = detail && detail.stack
        ? detail.stack
        : (detail !== undefined ? String(detail) : '');
    writeLog('lifecycle', stack ? [event, stack] : [event]);
}

function log(...args) {
    if (!DEBUG) return;
    writeLog('debug', args);
    console.log(LOG_PREFIX, ...args);
}

function logError(...args) {
    writeLog('error', args);
    console.error(LOG_PREFIX, ...args);
}

// ============================================================
// Length-Prefixed JSON Protocol (matches Windows pipe protocol)
// ============================================================

/**
 * Write a length-prefixed JSON message to a socket.
 * Format: 4 bytes big-endian length + JSON bytes
 */
function writeMessage(socket, message) {
    const json = JSON.stringify(message);
    const jsonBuf = Buffer.from(json, 'utf8');
    const lenBuf = Buffer.alloc(4);
    lenBuf.writeUInt32BE(jsonBuf.length, 0);
    socket.write(Buffer.concat([lenBuf, jsonBuf]));
}

/**
 * Parse a length-prefixed JSON message from a buffer.
 * Returns { message, remaining } or null if incomplete.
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
// Shared Helpers (used by multiple backends)
// ============================================================

/**
 * Keys to strip from spawned process environments.
 * CLAUDECODE triggers "cannot be launched inside another session".
 * ELECTRON_* are Electron internals that break child processes.
 */
const BLOCKED_ENV_KEYS = new Set([
    'CLAUDECODE', 'ELECTRON_RUN_AS_NODE', 'ELECTRON_NO_ASAR',
]);

/**
 * CLAUDE_CODE_* keys forwarded from process.env despite the prefix
 * strip in filterEnv. Upstream's seA() intends these to arrive via
 * the spawn RPC's params.env, but on Linux the daemon's inherited
 * process.env is the only surviving source, so we re-add it as a
 * fallback. appEnv values take precedence when present.
 *
 * Caveat: process.env is snapshotted at daemon launch, so a token
 * refresh in ~/.claude/.credentials.json won't be picked up until
 * the daemon restarts.
 *
 * See https://github.com/aaddrick/claude-desktop-debian/issues/482.
 */
const FORWARDED_ENV_KEYS = ['CLAUDE_CODE_OAUTH_TOKEN'];

/**
 * Filter environment variables, removing blocked keys and optional prefixes.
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
 * @note NULを含む値はNodeのエラーメッセージに値ごと出るので除く
 */
function isUsableToken(token) {
    return typeof token === 'string' && token !== '' && !token.includes('\0');
}

/**
 * Shared base env for HostBackend (buildSpawnEnv) and
 * BwrapBackend.spawn: strips the CLAUDE_CODE_ prefix from
 * process.env, overlays appEnv, forces TERM, then re-adds
 * FORWARDED_ENV_KEYS as a fallback.
 *
 * The `=== undefined` check (not truthiness) lets an explicit
 * empty-string in appEnv (e.g. Foundry mode signalling "no
 * token") win over the daemon's inherited value.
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

// ============================================================
// Guest-Path Translation
// ============================================================

/**
 * Translate a VM guest path (/sessions/{id}/mnt/{name}[/rest]) to a host
 * path using mountMap. Returns the translated path, or null on failure.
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

    // Electron's ta() normalizer strips leading dots, so try both
    // "skills" and ".skills" style lookups.
    const hostBase = mountMap[mountName]
        || mountMap['.' + mountName]
        || mountMap[mountName.replace(/^\./, '')];
    if (!hostBase) {
        log(`translateGuestPath: no mapping for "${mountName}"`);
        return null;
    }

    const translated = rest ? path.join(hostBase, rest) : hostBase;
    const normalized = path.resolve(translated);

    // Prevent path traversal outside the mount base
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
 * app.asarはpath.relative('/', 絶対パス)を送るので、'/'起点で戻す。
 * $HOME外も指せるので、開いたり公開したりする前に
 * validateSessionMount()を通すこと。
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
 * @brief このデーモン側で決めた名前(.auto-memoryなど)を$HOME配下にする
 * @param {string} name $HOMEからの相対名
 * @returns {string} 絶対パス
 */
function resolveHomeSubpath(name) {
    return path.resolve(path.join(os.homedir(), name));
}

// True when p is $HOME or under it, in either the configured form or
// the fully-resolved one (/home -> /var/home on immutable distros such
// as openSUSE MicroOS/Aeon).
function isUnderHome(p) {
    const home = os.homedir();
    let realHome = home;
    try { realHome = fs.realpathSync(home); } catch (_) {}
    const under = (h) => p === h || p.startsWith(h + path.sep);
    return under(home) || under(realHome);
}

// Resolve symlinks the way the kernel will when bwrap opens the path. A
// path that does not exist yet resolves through its longest existing
// prefix, so a symlinked parent can't hide where the path lands once it
// is created. A dangling symlink is followed via its link text, so the
// check judges where the path will land once its target appears.
// 40 is the kernel's own hop limit, so a loop still terminates.
// Injectable variant of resolveExistingPrefix for spawn-time
// revalidation helpers and tests. resolveExistingPrefix() below
// delegates to it with the real fs.
function resolveExistingPrefixWithFs(p, fsApi, depth = 0) {
    const api = fsApi || fs;
    try {
        return api.realpathSync(p);
    } catch (_) {
        if (depth < 40) {
            try {
                const target = api.readlinkSync(p);
                return resolveExistingPrefixWithFs(
                    path.resolve(path.dirname(p), target), api, depth + 1);
            } catch (_) { /* not a symlink */ }
        }
        const parent = path.dirname(p);
        if (parent === p) return p;
        return path.join(resolveExistingPrefixWithFs(parent, api, depth),
            path.basename(p));
    }
}

function resolveExistingPrefix(p, depth = 0) {
    return resolveExistingPrefixWithFs(p, fs, depth);
}

/**
 * Validate an app-sent session mount subpath before a session binds it.
 * Shared by both mount routes: spawn-time additionalMounts (buildMountMap)
 * and runtime mountPath(). It takes the app-sent subpath, so a ".."
 * segment in it is caught before path.join() normalizes it away.
 *
 * The returned path is the one to bind: resolved the way the kernel
 * will resolve it (resolveExistingPrefix, dangling links included), so
 * a symlink can't move the bind after the check. Under $HOME it may not
 * exist yet (the spawn creates it); off $HOME it must already be a
 * directory, since nothing is ever created outside $HOME.
 *
 * subpathはアプリの形式(path.relative('/', 絶対パス))として'/'起点で
 * 読む。存在しないパスを$HOME配下へ読み替えることはしない。
 *
 * Returns { valid: true, hostPath, offHome } or { valid: false, reason }.
 */
function validateSessionMount(subpath) {
    if (typeof subpath !== 'string' || !subpath) {
        return { valid: false, reason: 'empty subpath' };
    }
    if (subpath.split('/').includes('..')) {
        return { valid: false, reason: 'subpath must not contain ".." segments' };
    }
    const asRoot = resolveAppSubpath(subpath);
    for (const forbidden of FORBIDDEN_MOUNT_PATHS) {
        if (asRoot === forbidden ||
            (forbidden !== '/' && asRoot.startsWith(forbidden + '/'))) {
            return { valid: false, reason: `forbidden path: ${asRoot}` };
        }
    }
    const hostPath = resolveExistingPrefix(asRoot);
    for (const forbidden of FORBIDDEN_MOUNT_PATHS) {
        if (hostPath === forbidden ||
            (forbidden !== '/' && hostPath.startsWith(forbidden + '/'))) {
            return { valid: false, reason: `forbidden path: ${hostPath}` };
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
 * Build a mount-name -> host-path mapping from mountBinds (prior
 * mountPath() calls) and additionalMounts (spawn params).
 * additionalMounts entries take precedence over mountBinds.
 */
function buildMountRecords(additionalMounts, mountBinds, mountOptions) {
    const records = {};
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
                log(`buildMountMap: rejecting "${name}": ${check.reason}`);
                continue;
            }
            if (check.offHome) {
                log(`buildMountMap: accepting off-home mount "${name}": ${check.hostPath}`);
            }
            records[name] = { hostPath: check.hostPath, mode: info.mode, hide: info.hide };
        }
    }
    return records;
}

function buildMountMap(additionalMounts, mountBinds) {
    const records = buildMountRecords(additionalMounts, mountBinds, null);
    const map = {};
    for (const [name, rec] of Object.entries(records)) {
        map[name] = rec.hostPath;
    }
    return map;
}

/**
 * Find the primary user mount name in mountMap — the first key that
 * is not a dotfile mount (e.g. .claude, .auto-memory) and not the
 * uploads mount. Used by both resolveWorkDir (HostBackend) and
 * BwrapBackend.spawn to derive a sensible cwd from the user-selected
 * project folder when the Electron app sends a session-root path with
 * no /mnt/{name} component to translate.
 *
 * Returns the mount name (string) or null if no user mount exists.
 */
function findPrimaryMount(mountMap) {
    if (!mountMap) return null;
    return Object.keys(mountMap).find(
        n => !n.startsWith('.') && n !== 'uploads',
    ) || null;
}

/**
 * Build a merged environment for a spawned process. Combines filtered
 * daemon env with app-provided env, and translates guest paths in
 * CLAUDE_CONFIG_DIR and CLAUDE_COWORK_MEMORY_PATH_OVERRIDE using mountMap.
 */
function buildSpawnEnv(appEnv, mountMap) {
    const mergedEnv = buildBaseSpawnEnv(appEnv);

    // Translate CLAUDE_CONFIG_DIR from guest path to host path, or
    // remove it so Claude Code falls back to ~/.claude/.
    if (mergedEnv.CLAUDE_CONFIG_DIR) {
        if (mergedEnv.CLAUDE_CONFIG_DIR.startsWith('/sessions/')) {
            // translate guest path to host path
            const translated = translateGuestPath(
                mergedEnv.CLAUDE_CONFIG_DIR, mountMap
            );
            if (translated === null) {
                // No mount for it. Unset it rather than store null: the
                // child would see the string "null" as its config dir.
                log(`buildSpawnEnv: no mount for CLAUDE_CONFIG_DIR, removing: ${mergedEnv.CLAUDE_CONFIG_DIR}`);
                delete mergedEnv.CLAUDE_CONFIG_DIR;
            } else if (translated !== mergedEnv.CLAUDE_CONFIG_DIR) {
                log(`buildSpawnEnv: translated CLAUDE_CONFIG_DIR: ${mergedEnv.CLAUDE_CONFIG_DIR} -> ${translated}`);
                mergedEnv.CLAUDE_CONFIG_DIR = translated;
            }
        } else {
            // Host path — may be doubled by app.asar's own
            // path.join(homedir, rootRelativeSubpath). Extract the
            // relative part; only when it reads as a root-relative path
            // back under $HOME was it doubled. Otherwise (~/.claude) it
            // is already right.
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


    // Translate CLAUDE_COWORK_MEMORY_PATH_OVERRIDE from guest path to
    // host path. The Electron app sets this to /sessions/{id}/mnt/.auto-memory
    // regardless of backend, but on HostBackend the /sessions/ directory
    // does not exist. Try translateGuestPath first (works if .auto-memory
    // is in mountMap via additionalMounts), then fall back to resolving
    // the mount-name portion under $HOME via resolveHomeSubpath(), so the
    // path resolves to a writable host location (typically
    // ~/.auto-memory).
    if (mergedEnv.CLAUDE_COWORK_MEMORY_PATH_OVERRIDE) {
        const memPath = mergedEnv.CLAUDE_COWORK_MEMORY_PATH_OVERRIDE;
        if (memPath.startsWith('/sessions/')) {
            const translated = translateGuestPath(memPath, mountMap);
            if (translated) {
                log(`buildSpawnEnv: translated CLAUDE_COWORK_MEMORY_PATH_OVERRIDE: ${memPath} -> ${translated}`);
                mergedEnv.CLAUDE_COWORK_MEMORY_PATH_OVERRIDE = translated;
            } else {
                // .auto-memory is an internal Cowork path typically not
                // present in additionalMounts. Extract the mount-name
                // (and any trailing subpath) and resolve under $HOME.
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
 * Split a CSV --allowedTools / --disallowedTools value into entries
 * while respecting parentheses. Tool patterns may legitimately contain
 * commas inside parens (e.g. "Bash(npm test, npm build)"), so a naive
 * split on "," would corrupt them. Returns an array of entries with no
 * trimming applied.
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
 * Translate VM guest paths embedded inside a CSV tool-permission
 * string (e.g. --allowedTools value). Each entry is either "Tool"
 * (passed through) or "Tool(pattern)" (pattern is translated if it
 * looks like a /sessions/ guest path). Entries whose guest path can't
 * be mapped to a host path are dropped — a permission rule that
 * can never match is worse than absent.
 *
 * Defensively normalizes leading double slashes (the Electron app
 * emits "//sessions/..." due to an upstream path.join('/', ...) on an
 * already-absolute path).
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
 * Translate args that reference VM guest paths (/sessions/...) to host
 * paths using mountMap. Two flag styles are handled:
 *   - Single-path flags (--add-dir, --plugin-dir): the value is one
 *     guest path. Translation failure drops the whole flag pair.
 *   - Tool-list flags (--allowedTools, --disallowedTools): the value
 *     is a CSV of "Tool" or "Tool(pattern)" entries. Each entry is
 *     translated independently; entries that fail are dropped from
 *     the CSV but the flag itself is retained.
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
                // --plugin-dir needs the plugin root, not a skills/
                // subdirectory — walk up to find it.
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
 * Walk up from pluginPath (at most 3 levels) looking for the plugin
 * root (contains .claude-plugin/plugin.json or manifest.json).
 * Will not walk above mountBase. Returns pluginPath if no root found.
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
 * Resolve the working directory from spawn params. Translates guest
 * paths using mountMap, falls back to homedir if translation fails
 * or the directory does not exist.
 */
function resolveWorkDir(cwd, sharedCwdPath, mountMap) {
    let workDir = cwd || os.homedir();
    if (sharedCwdPath) {
        const check = validateSessionMount(sharedCwdPath);
        if (!check.valid) {
            log(`resolveWorkDir: sharedCwdPath rejected: ${check.reason}`);
        }
        workDir = check.valid ? check.hostPath : os.homedir();
    } else if (cwd && cwd.startsWith('/sessions/')) {
        const translated = translateGuestPath(cwd, mountMap || {});
        if (translated) {
            log(`resolveWorkDir: translated "${cwd}" -> "${translated}"`);
            workDir = translated;
        } else {
            // Session-root path (e.g. /sessions/bold-sharp-clarke) has no
            // /mnt/ component, so translateGuestPath can't resolve it.
            // Derive cwd from the primary user mount, mirroring what
            // BwrapBackend does at spawn time.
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
 * Resolve the SDK binary path from subpath and version.
 * Returns the path if found and executable, null otherwise.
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
 * Resolve the actual command binary to execute.
 * Priority: 1) SDK binary (only when basename is `claude`),
 * 2) command path, 3) which
 * Returns { command, error } — error is set if command not found.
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
 * Probe for an executable at the given path.
 * Guards against broken symlinks, directories, and non-executable
 * files so stale install artifacts don't masquerade as a binary.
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
 * Locate the virtiofsd binary.
 *
 * On Debian/Ubuntu virtiofsd ships at /usr/libexec/virtiofsd, on
 * Arch/CachyOS/Manjaro at /usr/lib/virtiofsd — neither directory is
 * on the default PATH, so `spawn('virtiofsd', ...)` ENOENTs even
 * when the package is installed. The guest mounts host folders over
 * virtiofs only, so KvmBackend refuses to start without it.
 *
 * Search order (matches scripts/doctor.sh::_find_virtiofsd):
 *   1. COWORK_VM_VIRTIOFSD_BIN — explicit user override
 *   2. PATH (via `which`)
 *   3. Known install locations
 *
 * Override _COWORK_VFSD_PATHS (colon-separated) replaces the built-in
 * fallback list. Shared with doctor.sh so doctor's diagnosis and the
 * daemon's actual probe stay in lock-step. Internal test hook —
 * underscore prefix signals "not a user knob".
 *
 * Returns the absolute path to the binary, or null on miss.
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
    } catch (_) { /* fall through to fallback-path probe */ }

    const fallbackEnv = process.env._COWORK_VFSD_PATHS;
    const fallbacks = fallbackEnv
        ? fallbackEnv.split(':').filter(Boolean)
        : [
            '/usr/libexec/virtiofsd',   // deb/rpm
            '/usr/lib/qemu/virtiofsd',  // legacy Debian
            '/usr/lib/virtiofsd',       // Arch/CachyOS/Manjaro
        ];
    for (const p of fallbacks) {
        if (isExecutableFile(p)) return p;
    }
    return null;
}

// ============================================================
// Bwrap Mount Configuration
// ============================================================

const FORBIDDEN_MOUNT_PATHS = new Set(['/', '/proc', '/dev', '/sys']);

function validateMountPath(mountPath, opts) {
    opts = opts || {};
    if (!mountPath || !path.isAbsolute(mountPath)) {
        return { valid: false, reason: 'Path must be absolute' };
    }

    const normalized = path.resolve(mountPath);

    function checkForbidden(p) {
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

    const normalizedErr = checkForbidden(normalized);
    if (normalizedErr) {
        return { valid: false, reason: normalizedErr };
    }

    // path.resolve() drops '..' before any symlink is resolved, but bwrap
    // gets the raw string and the kernel applies '..' after the symlink.
    if (mountPath.split('/').includes('..')) {
        return { valid: false, reason: 'Path must not contain ".." segments' };
    }

    // Resolve symlinks the way the kernel will (dangling links included).
    const resolved = resolveExistingPrefix(normalized);

    if (resolved !== normalized) {
        const resolvedErr = checkForbidden(resolved);
        if (resolvedErr) {
            return { valid: false, reason: `Symlink resolves to forbidden path: ${resolved}` };
        }
    }

    if (opts.readWrite) {
        // Compare against both the configured $HOME and its fully-resolved
        // form (/home -> /var/home on immutable distros such as openSUSE
        // MicroOS/Aeon).
        const home = os.homedir();
        let realHome = home;
        try { realHome = fs.realpathSync(home); } catch (_) {}
        const check = resolved !== normalized ? resolved : normalized;
        const underHome = (h) => check === h || check.startsWith(h + '/');
        if (!underHome(home) && !underHome(realHome)) {
            return { valid: false, reason: 'Read-write mounts must be under $HOME' };
        }
    }

    return { valid: true };
}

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

    function filterMounts(arr, readWrite) {
        if (!Array.isArray(arr)) return [];
        return arr.filter(p => {
            // String form: "/path" → bind /path /path
            if (typeof p === 'string') {
                const r = validateMountPath(p, { readWrite });
                if (!r.valid) {
                    warn(`BwrapConfig: rejected mount "${p}": ${r.reason}`);
                }
                return r.valid;
            }
            // Object form: { src, dst } → bind src dst (different paths)
            if (p && typeof p === 'object'
                && typeof p.src === 'string' && typeof p.dst === 'string') {
                const srcRes = validateMountPath(p.src, { readWrite });
                if (!srcRes.valid) {
                    warn(`BwrapConfig: rejected mount src "${p.src}": ${srcRes.reason}`);
                    return false;
                }
                // dst is the in-sandbox path — skip the $HOME constraint
                // (the whole point of {src,dst} is to map outside it).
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
 * Build the default bwrap args for a session: an empty tmpfs root with
 * only the necessary system paths bound in read-only. User config is
 * merged on top by mergeBwrapArgs.
 *
 * fsApi (existsSync, readlinkSync) is injectable for tests.
 */
function buildDefaultBwrapArgs(fsApi = fs) {
    const args = [
        '--tmpfs', '/',
        '--ro-bind', '/usr', '/usr',
        '--ro-bind', '/etc', '/etc',
        '--dev', '/dev',
        '--proc', '/proc',
        '--tmpfs', '/tmp',
        '--tmpfs', '/run',
    ];

    // Handle /bin, /lib, /lib64, /sbin: on merged-usr distros
    // (Fedora, recent Debian/Ubuntu, openSUSE) these are symlinks into
    // /usr. On others they are real directories needing separate mounts.
    for (const dir of ['/bin', '/lib', '/lib64', '/sbin']) {
        try {
            const target = fsApi.readlinkSync(dir);
            args.push('--symlink', target, dir);
        } catch (_) {
            if (fsApi.existsSync(dir)) {
                args.push('--ro-bind', dir, dir);
            }
        }
    }

    // On NixOS every binary lives in /nix/store, and inside a
    // buildFHSEnv /usr/bin/* points there while most /etc entries point
    // into /.host-etc. Without these the sandbox's /usr/bin/bash is a
    // dangling link. Read-only, and only when present.
    for (const dir of ['/nix', '/.host-etc']) {
        if (fsApi.existsSync(dir)) {
            args.push('--ro-bind', dir, dir);
        }
    }

    return args;
}

// Mount modes as the app sends them: a base access level ("ro", "rw",
// "rwd"), with "+hide" appended when the folder holds protected
// subpaths and "+hide+glob" when one of those is a leaf glob. Only the
// base picks the bind type, so "ro+hide" must stay read-only. A missing
// mode keeps the old read-write default; an unrecognized one fails
// closed to read-only.
const MOUNT_MODE_BASES = new Set(['ro', 'rw', 'rwd']);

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

// A leaf glob from the app's protected-subpath list: "*" and "?" only,
// matched case-insensitively like the app's own classifier.
function leafGlobToRegExp(glob) {
    const body = glob.split('').map((c) => {
        if (c === '*') return '[^/]*';
        if (c === '?') return '[^/]';
        return c.replace(/[\\^$.|+()[\]{}]/g, '\\$&');
    }).join('');
    return new RegExp(`^${body}$`, 'i');
}

/**
 * Build the bwrap args that hide a mount's protected subpaths, the
 * "hide" list the app computes for every granted folder (credential
 * stores, keys, browser profiles). Each entry is relative to the mount
 * root: { path } for a fixed location, or { path, match: "leaf-glob" }
 * where the last segment is a glob. A protected directory is covered by
 * an empty read-only tmpfs and a protected file by /dev/null. Paths are
 * resolved on the host first, so a symlink inside the mount is hidden
 * where it lands; one that leaves the mount is not reachable through
 * this mount and is skipped.
 *
 * Returns { ok: true, args, hidden } or { ok: false, reason }. A
 * malformed entry fails the whole mount, mirroring the app, which does
 * not mount a folder whose protected list it could not compute.
 *
 * fsApi (lstatSync, statSync, realpathSync, readdirSync) is injectable
 * for tests.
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
        } catch (_) { /* no such directory: nothing to hide */ }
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
            continue; // absent or dangling: nothing to read
        }
        if (real === realRoot || !real.startsWith(realRoot + path.sep)) {
            continue; // lands outside this mount
        }
        const inside = path.relative(realRoot, real);
        if (seen.has(inside)) continue;
        let isDir;
        try {
            isDir = fsApi.statSync(real).isDirectory();
        } catch (_) {
            continue; // removed since realpath: nothing to read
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
    let real;
    try {
        real = resolveExistingPrefixWithFs(normalized, api);
    } catch (e) {
        return { valid: false, reason: `mount root unresolvable: ${e.message}` };
    }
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
    } catch (_) { /* not an existing directory */ }
    return { valid: false, reason: `outside $HOME and not an existing directory: ${real}` };
}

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

function detectBindFdSupport(helpText) {
    return typeof helpText === 'string' && helpText.includes('--bind-fd');
}

let _bindFdSupportCache = null;

function bwrapSupportsBindFd(execFn) {
    if (_bindFdSupportCache !== null) {
        return _bindFdSupportCache;
    }
    const run = execFn || ((bin, args, opts) => execFileSync(bin, args, opts));
    const tryParse = (out) => detectBindFdSupport(
        typeof out === 'string' ? out : String(out || '')
    );
    try {
        const out = run('bwrap', ['--help'],
            { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
        _bindFdSupportCache = tryParse(out);
        return _bindFdSupportCache;
    } catch (e) {
        const extra = (e && e.stdout ? String(e.stdout) : '') +
            (e && e.stderr ? String(e.stderr) : '');
        if (extra) {
            _bindFdSupportCache = tryParse(extra);
            return _bindFdSupportCache;
        }
        _bindFdSupportCache = false;
        return false;
    }
}

function _resetBwrapBindFdCache() {
    _bindFdSupportCache = null;
}

function _setBwrapBindFdCache(value) {
    _bindFdSupportCache = value === undefined ? null : !!value;
}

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
        if (supportsFd) {
            const opened = openMountFd(realPath, fsApi);
            if (!opened.ok) {
                logFn(`BwrapBackend spawn: not mounting ${mountName}: ${opened.reason}`);
                continue;
            }
            const childFd = nextFd++;
            const fdFlag = bindType === '--ro-bind' ? '--ro-bind-fd' : '--bind-fd';
            args.push(fdFlag, String(childFd), guestPath, ...hidden.args);
            fdList.push({ childFd, hostFd: opened.fd });
            boundMounts[mountName] = realPath;
            logFn(`BwrapBackend spawn: mount ${mountName}: ${realPath} -> ${guestPath} (${rec.mode || 'rw'}, ${hidden.hidden.length} hidden)`);
        } else {
            args.push(bindType, realPath, guestPath, ...hidden.args);
            boundMounts[mountName] = realPath;
            logFn(`BwrapBackend spawn: mount ${mountName}: ${realPath} -> ${guestPath} (${rec.mode || 'rw'}, ${hidden.hidden.length} hidden)`);
        }
    }
    return { args, fdList, boundMounts };
}

function mergeBwrapArgs(defaultArgs, config) {
    const result = [];
    const disabled = new Set(
        config.disabledDefaultBinds.filter(p => !CRITICAL_MOUNTS.has(p))
    );

    const TWO_ARG_FLAGS = new Set([
        '--tmpfs', '--dev', '--proc', '--dir',
        '--remount-ro', '--file', '--unsetenv',
        '--chdir', '--size', '--perms',
    ]);
    const THREE_ARG_FLAGS = new Set([
        '--ro-bind', '--bind', '--symlink',
        '--ro-bind-try', '--bind-try',
        '--dev-bind', '--dev-bind-try',
        '--chmod', '--setenv',
    ]);

    let i = 0;
    while (i < defaultArgs.length) {
        const flag = defaultArgs[i];

        if (THREE_ARG_FLAGS.has(flag) && i + 2 < defaultArgs.length) {
            const dest = defaultArgs[i + 2];
            if (disabled.has(dest)) {
                i += 3;
                continue;
            }
            result.push(defaultArgs[i], defaultArgs[i + 1], defaultArgs[i + 2]);
            i += 3;
        } else if (TWO_ARG_FLAGS.has(flag) && i + 1 < defaultArgs.length) {
            const dest = defaultArgs[i + 1];
            if (disabled.has(dest)) {
                i += 2;
                continue;
            }
            result.push(defaultArgs[i], defaultArgs[i + 1]);
            i += 2;
        } else {
            result.push(defaultArgs[i]);
            i++;
        }
    }

    // Pre-create each destination's parent inside the empty tmpfs root.
    // --dir on the parent (not the destination itself) creates all missing
    // intermediate directories without colliding with single-file binds.
    for (const m of config.additionalROBinds) {
        const src = typeof m === 'string' ? m : m.src;
        const dst = typeof m === 'string' ? m : m.dst;
        result.push('--dir', path.dirname(dst));
        result.push('--ro-bind', src, dst);
    }
    for (const m of config.additionalBinds) {
        const src = typeof m === 'string' ? m : m.src;
        const dst = typeof m === 'string' ? m : m.dst;
        result.push('--dir', path.dirname(dst));
        result.push('--bind', src, dst);
    }

    return result;
}

// ============================================================
// Backend Base Class
// ============================================================

/**
 * Base class documenting the interface all backends must implement.
 * Each backend receives an emitEvent callback for broadcasting events
 * (stdout, stderr, exit, error, networkStatus, etc.) to subscribers.
 */
class BackendBase {
    constructor(emitEvent) {
        /** @type {function} Callback to broadcast events to subscribers */
        this.emitEvent = emitEvent;
    }

    /** One-time initialization with VM config */
    async init(config) {
        throw new Error('Not implemented: init');
    }

    /** Start the VM/sandbox/nothing */
    async startVM(params) {
        throw new Error('Not implemented: startVM');
    }

    /** Stop everything */
    async stopVM() {
        throw new Error('Not implemented: stopVM');
    }

    /** Return { running: bool } */
    isRunning() {
        throw new Error('Not implemented: isRunning');
    }

    /** Return { connected: bool } */
    isGuestConnected() {
        throw new Error('Not implemented: isGuestConnected');
    }

    /** Spawn a process */
    async spawn(params) {
        throw new Error('Not implemented: spawn');
    }

    /** Kill a process */
    async kill(params) {
        throw new Error('Not implemented: kill');
    }

    /** Write to process stdin */
    async writeStdin(params) {
        throw new Error('Not implemented: writeStdin');
    }

    /** Check if process is running, return { running: bool } */
    isProcessRunning(params) {
        throw new Error('Not implemented: isProcessRunning');
    }

    /** Handle mount requests */
    async mountPath(params) {
        throw new Error('Not implemented: mountPath');
    }

    /** Read a file */
    async readFile(params) {
        throw new Error('Not implemented: readFile');
    }

    /** Handle SDK installation */
    async installSdk(params) {
        throw new Error('Not implemented: installSdk');
    }

    /** Handle OAuth */
    async addApprovedOauthToken(params) {
        throw new Error('Not implemented: addApprovedOauthToken');
    }

    /** Deliver a response to a guest-originated reverse request */
    async sendGuestResponse(params) {
        throw new Error('Not implemented: sendGuestResponse');
    }

    /** Report session disk usage */
    async getSessionsDiskInfo(params) {
        throw new Error('Not implemented: getSessionsDiskInfo');
    }

    /** Delete session directories */
    async deleteSessionDirs(params) {
        throw new Error('Not implemented: deleteSessionDirs');
    }

    /** Prune session caches */
    async pruneSessionCaches(params) {
        throw new Error('Not implemented: pruneSessionCaches');
    }
}

// ============================================================
// LocalBackend — Shared logic for host-local backends
// ============================================================

/**
 * Common base for backends that run processes locally (Host and Bwrap).
 * Provides shared implementations of process management, file I/O,
 * SDK installation, and lifecycle methods. Subclasses override
 * startVM(), stopVM(), spawn(), and mountPath() as needed.
 */
class LocalBackend extends BackendBase {
    constructor(emitEvent, backendName) {
        super(emitEvent);
        this.backendName = backendName;
        this.config = { memoryMB: 8192, cpuCount: 4 };
        this.running = false;
        this.guestConnected = false;
        this.sdkBinaryPath = null;
        this.processes = new Map();
        this.approvedOauthToken = null;
    }

    async init(config) {
        if (config.memoryMB !== undefined) {
            this.config.memoryMB = config.memoryMB;
        }
        if (config.cpuCount !== undefined) {
            this.config.cpuCount = config.cpuCount;
        }
        log(`${this.backendName} configured:`, this.config);
    }

    isRunning() {
        return { running: this.running };
    }

    isGuestConnected() {
        return { connected: this.guestConnected };
    }

    /**
     * Spawn a local process. Subclasses call this with the resolved
     * command and args to get consistent event wiring.
     * @param {string} id - Process identifier
     * @param {string} spawnCmd - Command to execute
     * @param {string[]} spawnArgs - Arguments array
     * @param {string} workDir - Working directory
     * @param {object} env - Environment variables
     */
    _spawnLocal(id, spawnCmd, spawnArgs, workDir, env, stdioExtra) {
        const stdio = Array.isArray(stdioExtra) && stdioExtra.length > 0
            ? ['pipe', 'pipe', 'pipe', ...stdioExtra]
            : ['pipe', 'pipe', 'pipe'];
        // Nodeのエラー文は値ごと出すので、鍵やトークンがログに残る前に断る
        for (const [name, value] of Object.entries(env)) {
            if (`${name}${value}`.includes('\0')) {
                throw new Error('Environment variable '
                    + `${JSON.stringify(name)} contains a NUL byte`);
            }
        }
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

        // ファイル記述子が枯渇した場合、Nodeは入出力のストリームを作成せず、
        // 後からerrorを発行する
        if (!proc.stdout) return proc;

        // 読み取りの境界で分かれた多バイト文字は、次のデータと繋げて復号する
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
            this.emitEvent({ type: 'exit', id, exitCode, signal });
        });

        return proc;
    }

    /**
     * @brief spawnする子プロセスの環境へOAuthトークンを入れる
     *
     * 優先順はアプリのenv(空文字を含む)、spawnのoauthToken、
     * addApprovedOauthTokenで受けた値、デーモン起動時の環境。
     * トークンはspawnのenvオプションだけで渡し、argvやログに載せない。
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
     * Resolve command and prepare environment/args for spawning.
     * Returns null and emits error events if command not found.
     * Builds a mount map to translate VM guest paths in args, env, and cwd.
     */
    _prepareSpawn(params) {
        const { id, name, command, args, cwd, env,
            sharedCwdPath, additionalMounts } = params;

        log(`${this.backendName} spawn: id=${id}, name=${name}, command=${command}`);

        const mountMap = buildMountMap(
            additionalMounts, this.mountBinds
        );
        // Store for readFile() — last spawn wins (single-session in practice)
        this.lastMountMap = mountMap;

        if (Object.keys(mountMap).length > 0) {
            log(`${this.backendName} spawn: mountMap=${JSON.stringify(mountMap)}`);
        }

        const workDir = resolveWorkDir(cwd, sharedCwdPath, mountMap);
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
            cleanArgs: cleanSpawnArgs(args || [], mountMap),
            mergedEnv: this._applyOauthToken(
                buildSpawnEnv(env, mountMap), params),
            workDir,
            mountMap,
        };
    }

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

    _setDisconnected() {
        this.running = false;
        this.guestConnected = false;
        // クライアントはspawnのたびに承認し直すので、停止後は持ち越さない
        this.approvedOauthToken = null;
        this.emitEvent({ type: 'networkStatus', status: 'disconnected' });
    }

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

    async writeStdin(params) {
        const { id, data } = params;
        const proc = this.processes.get(id);
        if (proc && proc.stdin && !proc.stdin.destroyed) {
            proc.stdin.write(data);
        }
        return {};
    }

    isProcessRunning(params) {
        return { running: !!this.processes.get(params.id) };
    }

    async readFile(params) {
        const { filePath } = params;
        log(`${this.backendName} readFile: ${filePath}`);

        let resolved;
        if (filePath && filePath.startsWith('/sessions/')) {
            resolved = translateGuestPath(
                filePath, this.lastMountMap || {}
            );
            if (!resolved) {
                return { error: `Cannot translate guest path: ${filePath}` };
            }
            log(`${this.backendName} readFile: translated ${filePath} -> ${resolved}`);
        } else {
            resolved = path.resolve(filePath);
        }

        const home = os.homedir();
        if (!resolved.startsWith(home + path.sep) && resolved !== home) {
            return { error: 'Access denied: path outside home directory' };
        }
        try {
            const content = fs.readFileSync(resolved, 'utf8');
            return { content };
        } catch (e) {
            return { error: e.message };
        }
    }

    async installSdk(params) {
        const { sdkSubpath, version } = params;
        log(`${this.backendName} installSdk: ${sdkSubpath}@${version}`);
        const resolved = resolveSdkBinary(
            sdkSubpath, version, this.backendName
        );
        if (resolved) this.sdkBinaryPath = resolved;
        return {};
    }

    async addApprovedOauthToken(params) {
        log(`${this.backendName}: addApprovedOauthToken`);
        if (isUsableToken(params?.token)) {
            this.approvedOauthToken = params.token;
        }
        return {};
    }

    // Local backends have no VM session images. Report the real host
    // filesystem so the client's disk-pressure logic stays truthful,
    // and keep session deletion/pruning structural no-ops.
    async sendGuestResponse(params) {
        log(`${this.backendName}: sendGuestResponse ignored (no guest)`);
        return {};
    }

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

    async deleteSessionDirs(params) {
        log(`${this.backendName}: deleteSessionDirs ignored (no session dirs)`);
        return { deleted: [], errors: {} };
    }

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
// HostBackend — Run processes directly on host (no isolation)
// ============================================================

class HostBackend extends LocalBackend {
    constructor(emitEvent) {
        super(emitEvent, 'HostBackend');
    }

    async startVM(params) {
        if (this.running) {
            log('HostBackend: already running');
            return {};
        }

        this.running = true;

        // Simulate async guest connection
        setTimeout(() => {
            this.guestConnected = true;
            this.emitEvent({
                type: 'networkStatus',
                status: 'connected',
            });
            log('HostBackend: guest connected');
        }, 500);

        return {};
    }

    async stopVM() {
        log('HostBackend: stopVM');
        this._killAllProcesses('SIGTERM');
        this._setDisconnected();
        return {};
    }

    async spawn(params) {
        const prepared = this._prepareSpawn(params);
        if (!prepared) return {};

        const { id, actualCommand, cleanArgs, mergedEnv, workDir } = prepared;

        log(`HostBackend spawn: command=${actualCommand}, args=${JSON.stringify(cleanArgs)}`);
        log(`HostBackend spawn: cwd=${workDir}`);

        this._spawnLocal(id, actualCommand, cleanArgs, workDir, mergedEnv);
        return {};
    }

    async mountPath(params) {
        const { subpath } = params;
        log(`HostBackend mountPath: ${subpath}`);
        const check = validateSessionMount(subpath);
        if (!check.valid) {
            // throwした内容はアプリに{ success: false, error }で返る
            throw new Error(`mountPath rejected: ${check.reason}`);
        }
        return { guestPath: check.hostPath };
    }
}

// ============================================================
// BwrapBackend — Bubblewrap namespace sandbox
// ============================================================

class BwrapBackend extends LocalBackend {
    constructor(emitEvent) {
        super(emitEvent, 'BwrapBackend');
        this.mountBinds = new Map(); // mountName -> hostPath
        // mountName -> { mode, hide } as sent with mountPath()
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

    async startVM(params) {
        if (this.running) {
            log('BwrapBackend: already running');
            return {};
        }

        // bwrap is process-level sandboxing; no VM to start
        this.running = true;
        this.guestConnected = true;
        this.emitEvent({
            type: 'networkStatus',
            status: 'connected',
        });
        log('BwrapBackend: started (sandbox ready)');
        return {};
    }

    async stopVM() {
        log('BwrapBackend: stopVM');
        this._killAllProcesses('SIGKILL');
        this.mountBinds.clear();
        this.mountOptions.clear();
        this._setDisconnected();
        return {};
    }

    async spawn(params) {
        const prepared = this._prepareSpawn(params);
        if (!prepared) return {};

        const { id, name, actualCommand } = prepared;
        const { additionalMounts } = params;
        const mountMap = this.lastMountMap || {};

        // Guest paths (/sessions/...) exist inside our bwrap sandbox,
        // so pass args and env through as-is (no guest->host translation).
        const rawArgs = params.args || [];
        const mergedEnv = this._applyOauthToken(
            buildBaseSpawnEnv(params.env), params);
        // In the VM, /sessions/<name> is the session user's home and the
        // app tells the model to reach connected folders at
        // $HOME/mnt/<folder>. The host HOME inherited from the daemon is
        // an empty directory here, so use the session home unless the
        // app sent HOME itself.
        if (params.env?.HOME === undefined) {
            mergedEnv.HOME = `/sessions/${name}`;
        }

        const defaultBwrapArgs = buildDefaultBwrapArgs();

        // Preserve DNS resolution: /etc/resolv.conf is often a symlink
        // to /run/systemd/resolve/stub-resolv.conf which --tmpfs /run
        // wipes out. Bind-mount the resolved target back in.
        try {
            const resolvedConf = fs.realpathSync('/etc/resolv.conf');
            if (resolvedConf.startsWith('/run/')) {
                const resolvedDir = path.dirname(resolvedConf);
                defaultBwrapArgs.push('--ro-bind', resolvedDir, resolvedDir);
            }
        } catch (e) {
            log('BwrapBackend: could not resolve /etc/resolv.conf:', e.message);
        }

        // Merge user-configured mounts (disable overrides + additional mounts)
        const bwrapArgs = mergeBwrapArgs(defaultBwrapArgs, this.bwrapMountsConfig);

        // Create home directory (needed for ~ expansion) but don't
        // expose real home contents. Must come before any --ro-bind of
        // subdirectories inside $HOME (e.g. the SDK binary path),
        // otherwise bwrap processes --dir after the bind and shadows it.
        const homeDir = os.homedir();
        bwrapArgs.push('--dir', homeDir);

        // Bind the SDK binary read-only
        const sdkDir = path.dirname(actualCommand);
        bwrapArgs.push('--ro-bind', sdkDir, sdkDir);

        // Create /sessions/<name>/mnt/ guest path structure and mount
        // host directories at guest paths, matching the KVM backend
        // layout. The claude-code-vm binary translates all paths to
        // /sessions/ internally, so these must exist inside the sandbox.
        const sessionMnt = `/sessions/${name}/mnt`;
        bwrapArgs.push('--dir', `/sessions/${name}`);
        bwrapArgs.push('--dir', sessionMnt);

        // Validated mount records: spawn-time entries win, rejected ones
        // never contribute their mode or hide (Finding #1).
        const mountRecords = buildMountRecords(
            additionalMounts, this.mountBinds, this.mountOptions
        );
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
            } catch { /* ENOENT is fine — path doesn't exist yet */ }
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

        // Spawn-time revalidation plus optional --bind-fd hardening.
        const supportsFd = bwrapSupportsBindFd();
        const built = buildSessionMountArgs(mountRecords, sessionMnt, {
            fsApi: fs, supportsFd, firstFd: 3, logFn: log,
        });
        bwrapArgs.push(...built.args);
        const boundMounts = built.boundMounts;
        const stdioExtra = built.fdList.map((e) => e.hostFd);

        // Namespace isolation + actual command
        bwrapArgs.push(
            '--unshare-pid',
            '--die-with-parent',
            '--new-session',
            '--',
            actualCommand,
            ...rawArgs,
        );

        // Use the primary user mount as cwd (first non-dotfile, non-uploads mount)
        const primaryMount = findPrimaryMount(boundMounts);
        const guestWorkDir = primaryMount
            ? `${sessionMnt}/${primaryMount}`
            : sessionMnt;

        log(`BwrapBackend spawn: bwrap args=${JSON.stringify(bwrapArgs)}`);
        log(`BwrapBackend spawn: cwd=${guestWorkDir}`);

        // Use host-side cwd for Node's spawn (guest paths don't exist
        // on host). bwrap --chdir sets the actual cwd inside the sandbox.
        try {
            this._spawnLocal(id, 'bwrap',
                ['--chdir', guestWorkDir, ...bwrapArgs],
                os.homedir(), mergedEnv, stdioExtra);
        } finally {
            for (const fd of stdioExtra) {
                try { fs.closeSync(fd); } catch (_) {}
            }
        }
        return {};
    }

    async mountPath(params) {
        const { subpath, mountName, mode, hide } = params;
        log(`BwrapBackend mountPath: ${mountName} -> ${subpath}`);
        const check = validateSessionMount(subpath);
        if (!check.valid) {
            // Thrown errors reach the app as { success: false, error }.
            throw new Error(`mountPath rejected: ${check.reason}`);
        }
        const { hostPath } = check;
        if (check.offHome) {
            log(`BwrapBackend mountPath: accepting off-home mount "${mountName || subpath}": ${hostPath}`);
        }
        // Store for --bind on next spawn, with the mode and protected
        // subpaths the app sent, so the bind is not left read-write and
        // unfiltered.
        const key = mountName || subpath;
        this.mountBinds.set(key, hostPath);
        this.mountOptions.set(key, { mode, hide });
        return { guestPath: hostPath };
    }
}

// ============================================================
// KvmBackend — QEMU/KVM virtual machine
// ============================================================

const VM_BASE_DIR = path.join(os.homedir(), '.local/share/claude-desktop/vm');
const VM_SESSION_DIR = path.join(VM_BASE_DIR, 'sessions');
const VSOCK_GUEST_PORT = 51234;  // 0xC822 — matches guest sdk-daemon
const HOST_SHARE_MOUNT_TAG = 'claudeshared';
const QMP_CAPABILITIES = JSON.stringify({ execute: 'qmp_capabilities' });

/** Event types forwarded from the guest sdk-daemon to subscribers. */
const FORWARDED_EVENTS = new Set([
    'stdout', 'stderr', 'exit', 'networkStatus', 'apiReachability',
    'ready', 'startupStep',
]);

function unverifiedGuestRpcError(method) {
    // The client classifies a reply as unsupported only when it starts with
    // the registered-handler marker; keep the reason for logs and doctors.
    return new Error(
        `handler not registered: ${method}`
        + ' (unsupported on KVM backend: guest wire protocol unverified)'
    );
}

/**
 * @brief ゲストのイベントをアプリが読む形にそろえる
 *
 * ゲストの終了通知は終了コードをcodeで送るが、アプリはexitCodeだけを
 * 読むため、そのままでは終了コードが失われる。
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
 * ゲストは共有をnosymfollowでマウントするので、ホスト側でsymlinkを
 * 解決したパスを渡す (/home -> /var/homeの環境でも開けるようにする)。
 *
 * @param {string} subpath '/'からの相対パス
 * @returns {{subpath?: string, reason?: string}} 失敗時はreasonだけを持つ
 */
function guestShareSubpath(subpath) {
    const check = validateSessionMount(subpath);
    if (!check.valid) return { reason: check.reason };
    return { subpath: path.relative('/', check.hostPath) };
}

class KvmBackend extends BackendBase {
    constructor(emitEvent) {
        super(emitEvent);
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
        this._qmpAvailable = true;
        this._qmpClient = null;
        this.processes = new Map(); // id -> bridge connection state
        // Bounded so a QEMU that never answers QMP, or a guest that never
        // connects, cannot pin the lifecycle queue forever. Tests override
        // these to small values.
        this.qmpConnectTimeout = 30000;
        this.qmpCommandTimeout = 10000;
        this.qmpInitialDelay = 500;
        this.qmpRetryDelay = 500;
        this.guestWaitTimeout = 90000;
        this.guestPollInterval = 1000;
        this.guestReadyInterval = 250;
        this._startupAbort = null;
    }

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

    _beginStartup() {
        this._startupAbort = this._cancelToken();
        return this._startupAbort;
    }

    _endStartup(token) {
        if (this._startupAbort === token) this._startupAbort = null;
    }

    requestStop() {
        const token = this._startupAbort;
        if (token) token.cancel();
    }

    _throwIfStartupCancelled(startup) {
        if (startup && startup.cancelled) {
            throw new Error('VM startup cancelled');
        }
    }

    // Cancellation-aware delay: a stop wakes the virtiofsd socket wait
    // immediately instead of leaving it to run out its full timeout.
    _waitStartupDelay(startup, ms) {
        return new Promise((resolve) => {
            let settled = false;
            let off = () => {};
            const finish = () => {
                if (settled) return;
                settled = true;
                clearTimeout(timer);
                off();
                resolve();
            };
            const timer = setTimeout(finish, ms);
            off = startup ? startup.onCancel(finish) : () => {};
        });
    }

    async init(config) {
        if (config.memoryMB !== undefined) {
            this.config.memoryMB = config.memoryMB;
        }
        if (config.cpuCount !== undefined) {
            this.config.cpuCount = config.cpuCount;
        }

        // Ensure VM directory exists
        fs.mkdirSync(VM_BASE_DIR, { recursive: true });

        // Convert VHDX to qcow2 if present in VM_BASE_DIR (manual
        // placement). The main conversion happens in startVM() using
        // the app-provided bundlePath.
        const vhdxPath = path.join(VM_BASE_DIR, 'rootfs.vhdx');
        const qcow2Path = path.join(VM_BASE_DIR, 'rootfs.qcow2');
        if (fs.existsSync(vhdxPath) && !fs.existsSync(qcow2Path)) {
            log('KvmBackend: converting VHDX to qcow2...');
            try {
                execFileSync('qemu-img', [
                    'convert', '-f', 'vhdx', '-O', 'qcow2',
                    vhdxPath, qcow2Path
                ], { stdio: 'pipe', timeout: 300000 });
                log('KvmBackend: VHDX conversion complete');
            } catch (e) {
                logError('KvmBackend: VHDX conversion failed:', e.message);
                throw new Error(`VHDX conversion failed: ${e.message}`);
            }
        }

        log('KvmBackend configured:', this.config);
    }

    _allocateCid() {
        // Allocate a unique guest CID starting at 3 (0-2 are reserved)
        // Check /dev/vhost-vsock is available and pick next free CID
        let cid = 3;
        const cidFile = path.join(VM_BASE_DIR, '.next_cid');
        try {
            cid = parseInt(fs.readFileSync(cidFile, 'utf8').trim(), 10);
            if (isNaN(cid) || cid < 3) cid = 3;
        } catch (_) {
            // First run, start at 3
        }
        const next = cid >= 65535 ? 3 : cid + 1;
        fs.writeFileSync(cidFile, String(next));
        return cid;
    }

    async startVM(params) {
        if (this.running) {
            log('KvmBackend: already running');
            return {};
        }
        const startup = this._beginStartup();
        try {
            return await this._startVMWithToken(params, startup);
        } catch (e) {
            // Reclaim QEMU/helpers/session immediately, whether the start
            // was cancelled or failed; a queued stop still runs afterwards
            // and becomes a no-op.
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

    async _startVMWithToken(params, startup) {
        if (this.running) {
            log('KvmBackend: already running');
            return {};
        }
        this._throwIfStartupCancelled(startup);

        this.bundlePath = params.bundlePath || VM_BASE_DIR;
        const memoryGB = params.memoryGB ||
            Math.ceil(this.config.memoryMB / 1024);
        const cpuCount = this.config.cpuCount;

        this.emitEvent({
            type: 'startupStep',
            step: 'prepare_session', status: 'running',
        });

        // The app downloads VM images (rootfs.vhdx, vmlinuz, initrd)
        // to bundlePath (~/.config/Claude/vm_bundles/claudevm.bundle/).
        // Convert VHDX to qcow2 if needed (the app downloads VHDX
        // format using the win32 manifest entries).
        const bundleDir = this.bundlePath;
        const vhdxPath = path.join(bundleDir, 'rootfs.vhdx');
        const qcow2Path = path.join(bundleDir, 'rootfs.qcow2');
        this._throwIfStartupCancelled(startup);
        if (fs.existsSync(vhdxPath) && !fs.existsSync(qcow2Path)) {
            log('KvmBackend: converting rootfs.vhdx to qcow2...');
            try {
                execFileSync('qemu-img', [
                    'convert', '-f', 'vhdx', '-O', 'qcow2',
                    vhdxPath, qcow2Path
                ], { stdio: 'pipe', timeout: 300000 });
                log('KvmBackend: rootfs conversion complete');
            } catch (e) {
                logError('KvmBackend: rootfs conversion failed:',
                    e.message);
                throw new Error(
                    `rootfs conversion failed: ${e.message}`);
            }
        }

        this._throwIfStartupCancelled(startup);

        // Fall back: check VM_BASE_DIR if bundle has no rootfs
        const basePath = fs.existsSync(qcow2Path)
            ? qcow2Path
            : path.join(VM_BASE_DIR, 'rootfs.qcow2');
        if (!fs.existsSync(basePath)) {
            throw new Error(
                `rootfs not found in ${bundleDir} or ${VM_BASE_DIR}`);
        }

        // ゲストはvirtiofsとsmol-binがないと再起動を繰り返すだけなので、
        // 何かを起動する前に確かめて理由を返す
        const virtiofsdBin = findVirtiofsd();
        if (!virtiofsdBin) {
            throw new Error('virtiofsd not found: the KVM backend needs it '
                + 'to share folders with the VM. Install the virtiofsd '
                + 'package or set COWORK_VM_VIRTIOFSD_BIN.');
        }
        const smolDirs = [bundleDir, VM_BASE_DIR];
        const findSmolBin = () => smolDirs
            .map(d => path.join(d, 'smol-bin.qcow2'))
            .find(p => fs.existsSync(p));
        const smolVhdx = path.join(bundleDir, 'smol-bin.vhdx');
        if (!findSmolBin() && !fs.existsSync(smolVhdx)) {
            throw new Error('smol-bin not found in '
                + `${smolDirs.join(' or ')}: the VM cannot start without it`);
        }

        this._throwIfStartupCancelled(startup);

        // Create session directory
        const sessionId = crypto.randomUUID();
        this.sessionDir = path.join(VM_SESSION_DIR, sessionId);
        fs.mkdirSync(this.sessionDir, { recursive: true });

        // Create overlay disk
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

        // Allocate guest CID
        this.guestCid = this._allocateCid();
        this.monitorSock = path.join(this.sessionDir, 'qmp.sock');
        this.bridgeSock = path.join(this.sessionDir, 'bridge.sock');

        const vmlinuzPath = path.join(bundleDir, 'vmlinuz');
        const initrdPath = path.join(bundleDir, 'initrd');

        const virtiofsSock = path.join(this.sessionDir, 'virtiofs.sock');
        this._throwIfStartupCancelled(startup);
        await this._startVirtiofsd(virtiofsdBin, virtiofsSock, startup);
        this._throwIfStartupCancelled(startup);

        // Build QEMU arguments
        // vhost-user-fs-pci requires a shared memory backend. Use
        // memory-backend-memfd with share=on.
        const qemuArgs = [
            '-enable-kvm',
            '-object', `memory-backend-memfd,id=mem,size=${memoryGB}G,share=on`,
            '-numa', 'node,memdev=mem',
            '-m', `${memoryGB}G`,
            '-cpu', 'host',
            '-smp', String(cpuCount),
            '-nographic',
        ];

        // Kernel and initrd (if available)
        if (fs.existsSync(vmlinuzPath)) {
            qemuArgs.push('-kernel', vmlinuzPath);
            if (fs.existsSync(initrdPath)) {
                qemuArgs.push('-initrd', initrdPath);
            }
            qemuArgs.push(
                '-append', 'root=LABEL=cloudimg-rootfs console=ttyS0 quiet'
            );
        }

        // Disk (rootfs overlay → /dev/vda)
        qemuArgs.push(
            '-drive', `file=${overlayPath},format=qcow2,if=virtio`
        );

        // Session disk (→ /dev/vdb, formatted by guest sdk-daemon)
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

        // smol-bin disk (contains SDK binaries → /dev/vdc, detected
        // by guest via blkid). The app copies smol-bin.vhdx from
        // resources to bundleDir at startup. Convert to qcow2 if needed.
        const smolQcow2 = path.join(bundleDir, 'smol-bin.qcow2');
        this._throwIfStartupCancelled(startup);
        if (fs.existsSync(smolVhdx) && !fs.existsSync(smolQcow2)) {
            log('KvmBackend: converting smol-bin.vhdx to qcow2...');
            try {
                execFileSync('qemu-img', [
                    'convert', '-f', 'vhdx', '-O', 'qcow2',
                    smolVhdx, smolQcow2
                ], { stdio: 'pipe', timeout: 60000 });
                log('KvmBackend: smol-bin conversion complete');
            } catch (e) {
                logError('KvmBackend: smol-bin conversion failed:', e.message);
            }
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

        // QMP monitor
        qemuArgs.push(
            '-qmp', `unix:${this.monitorSock},server,nowait`
        );

        // Network
        qemuArgs.push(
            '-netdev', 'user,id=net0',
            '-device', 'virtio-net-pci,netdev=net0'
        );

        // Host folder share device
        qemuArgs.push(
            '-chardev', `socket,id=virtiofs,path=${virtiofsSock}`,
            '-device',
            `vhost-user-fs-pci,chardev=virtiofs,tag=${HOST_SHARE_MOUNT_TAG}`,
        );

        this._throwIfStartupCancelled(startup);

        // Start QEMU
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

        // Connect to QMP monitor and send capabilities
        await this._connectQmp(startup);
        if (startup.cancelled) {
            throw new Error('VM startup cancelled');
        }

        // Wait for guest sdk-daemon to connect via vsock bridge
        // (_waitForGuest starts both the bridge server and socat listener)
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
     * ゲストはアプリのsubpathを共有の起点に連結するので、起点は$HOMEでは
     * なく'/'にする。引数は公式のcowork-linux-helperと同じにしている。
     * アクセスできる範囲は、このデーモンのユーザ権限に限られる。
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
     * @brief ゲストがセッションを受け付けるまで待つ
     *
     * ゲストのデーモンは最初の接続の後、smol-binの更新を当てて再起動し、
     * それから共有と/sessionsをマウントする。その前のspawnは失敗するので、
     * /sessionsを調べるRPCが成功するまで繰り返す。
     * 取り消されたときは何もせずに戻り、期限を過ぎたときは例外を投げる。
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

    _connectQmp(startup) {
        const token = startup || {
            cancelled: false,
            onCancel: () => () => {},
        };
        const timeout = this.qmpConnectTimeout;
        const start = Date.now();

        return new Promise((resolve) => {
            let done = false;
            let current = null;
            let retryTimer = null;
            let deadlineTimer = null;
            let offCancel = () => {};

            const finish = (ok, reason) => {
                if (done) return;
                done = true;
                clearTimeout(retryTimer);
                clearTimeout(deadlineTimer);
                offCancel();
                if (!ok) {
                    this._qmpAvailable = false;
                    if (current) {
                        const client = current;
                        current = null;
                        client.destroy();
                    }
                    logError(`KvmBackend: QMP ${reason} — VM control limited`);
                }
                resolve();
            };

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
                        this._qmpAvailable = true;
                        finish(true);
                    }
                });

                client.on('error', (err) => {
                    log('KvmBackend: QMP connect error:', err.message);
                    abandon();
                });

                client.on('close', abandon);
            };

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

    _startVsockBridge() {
        // The guest sdk-daemon connects TO the host (CID=2) on the vsock port.
        // We listen on vsock and forward to a local Unix bridge socket so that
        // _forwardToGuest can connect to the bridge to reach the guest daemon.
        //
        // Direction: guest → vsock:51234 → socat → bridge.sock
        //            _forwardToGuest → bridge.sock → socat → vsock → guest
        //
        // socat listens on the vsock port for the guest's outbound connection
        // and bridges it to a Unix socket that we can use for bidirectional RPC.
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

    _startBridgeServer() {
        // Create a Unix socket server that accepts connections from socat
        // (guest→vsock→socat→bridge.sock) and from _forwardToGuest.
        // The first inbound connection from socat is the guest sdk-daemon.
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

                    // errorの後には必ずcloseが来るので、状態はcloseで戻す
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

                    // 起動後につなぎ直したゲストは、準備ができたかを調べ直す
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

    _handleGuestData(data) {
        // Parse and route incoming messages from guest sdk-daemon
        this._guestBuffer = Buffer.concat([this._guestBuffer, data]);
        while (true) {
            const parsed = parseMessage(this._guestBuffer);
            if (!parsed) break;
            this._guestBuffer = parsed.remaining;
            const msg = parsed.message;

            // Log all guest messages as decoded JSON for debugging
            log('KvmBackend: guest message:', JSON.stringify(msg).substring(0, 500));

            if (FORWARDED_EVENTS.has(msg.type)) {
                this._emitGuestEvent(msg);
            } else if (msg.type === 'event' && FORWARDED_EVENTS.has(msg.event)) {
                // Guest sends {type:"event", event:"networkStatus", params:{...}}
                this._emitGuestEvent({ type: msg.event, ...msg.params });
            } else if (msg.type === 'response' || msg.success !== undefined) {
                // Response to a request we sent — route to pending callback
                // Guest sends {type:"response", id:"1", result:{success:true}}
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

    _emitGuestEvent(event) {
        if (event.type === 'exit') this.processes.delete(event.id);
        this.emitEvent(normalizeGuestEvent(event));
    }

    // 接続が切れた後に応答は届かないので、時間切れを待たずに失敗させる
    _failPendingRequests(message) {
        const pending = this._pendingCallbacks;
        if (!pending) return;
        this._pendingCallbacks = new Map();
        for (const cb of pending.values()) cb({ error: { message } });
    }

    async _waitForGuest(startup) {
        const token = startup || {
            cancelled: false,
            onCancel: () => () => {},
        };
        if (token.cancelled) return;

        // Start the bridge Unix socket server, then start socat to listen on
        // vsock. The guest sdk-daemon will connect after boot.
        const bridgeReady = this._startBridgeServer();
        this._startVsockBridge();

        return new Promise((resolve) => {
            let settled = false;
            let pollTimer = null;
            let deadlineTimer = null;
            let offCancel = () => {};

            const finish = () => {
                if (settled) return;
                settled = true;
                clearTimeout(pollTimer);
                clearTimeout(deadlineTimer);
                offCancel();
                resolve();
            };

            const checkGuest = () => {
                if (settled) return;
                if (this.guestConnected) {
                    finish();
                    return;
                }
                pollTimer = setTimeout(checkGuest, this.guestPollInterval);
            };

            bridgeReady.then(finish, finish);
            pollTimer = setTimeout(checkGuest, this.guestPollInterval);
            deadlineTimer = setTimeout(() => {
                if (!settled) {
                    logError('KvmBackend: guest readiness timeout');
                }
                finish();
            }, this.guestWaitTimeout);
            offCancel = token.onCancel(finish);
        });
    }

    // The command owns the socket it was written to: a concurrent cleanup
    // may destroy it and null `_qmpClient`, which must settle the command
    // instead of leaving its timer to touch a missing client.
    _sendQmpCommand(command) {
        return new Promise((resolve, reject) => {
            const client = this._qmpClient;
            if (!client || client.destroyed) {
                reject(new Error('QMP not connected'));
                return;
            }

            let responseBuffer = '';
            let timer = null;
            const settle = (err, value) => {
                clearTimeout(timer);
                client.removeListener('data', onData);
                client.removeListener('close', onClose);
                if (err) reject(err);
                else resolve(value);
            };
            const onData = (data) => {
                responseBuffer += data.toString();
                try {
                    settle(null, JSON.parse(responseBuffer));
                } catch (_) {
                    // Incomplete JSON, keep buffering
                }
            };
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
     * 保留はゲストが成功を返したときだけ消す。失敗は例外で伝える。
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

    _forwardToGuest(request, timeoutMs = 30000) {
        return new Promise((resolve, reject) => {
            if (!this._guestConn || !this.guestConnected) {
                reject(new Error('Guest not connected'));
                return;
            }

            // Assign a unique ID if not present, so we can match responses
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
                // Guest expects {type:"request", method:..., params:..., id:...}
                const wireMsg = { type: 'request', ...request };
                // paramsはトークンを含むので、ログには伏せた写しを出す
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

    async stopVM() {
        log('KvmBackend: stopVM');
        this.requestStop();

        // 1. ACPI shutdown via QMP
        try {
            await this._sendQmpCommand('system_powerdown');
            log('KvmBackend: ACPI shutdown sent');
        } catch (e) {
            log('KvmBackend: ACPI shutdown failed:', e.message);
        }

        // 2. Wait 10s, then force quit via QMP
        await new Promise((resolve) => {
            const checkExit = () => {
                if (!this.qemuProcess || this.qemuProcess.exitCode !== null) {
                    resolve();
                    return;
                }
                // Force quit after waiting
                this._sendQmpCommand('quit').catch(() => {});
                setTimeout(() => {
                    resolve();
                }, 3000);
            };
            setTimeout(checkExit, 10000);
        });

        // 3. SIGKILL if still running
        if (this.qemuProcess && this.qemuProcess.exitCode === null) {
            try {
                this.qemuProcess.kill('SIGKILL');
                log('KvmBackend: QEMU force killed');
            } catch (e) {
                log('KvmBackend: QEMU kill error:', e.message);
            }
        }

        // 4. Kill helper processes, close connections, remove session
        this._cleanupOwnedResources();
        return {};
    }

    // Last-resort synchronous cleanup used when shutdown exceeds its
    // deadline, and after a startup cancellation has settled.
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

    _cleanupOwnedResources() {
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

    isRunning() {
        return { running: this.running };
    }

    isGuestConnected() {
        return { connected: this.guestConnected && this.guestReady };
    }

    async spawn(params) {
        const { id } = params;
        log(`KvmBackend spawn: id=${id}, forwarding to guest`);

        // Ensure SDK is installed in the guest before spawning
        await this._ensureSdkInstalled();

        const { mounts, rejected } =
            this._guestMounts(params.additionalMounts);
        const guestParams = mounts
            ? { ...params, additionalMounts: mounts } : params;
        // Events (stdout/stderr/exit) flow back through the single guest
        // connection -> _handleGuestData, possibly before the reply, so
        // the process is registered first.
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
            // アプリはエラー文で容量不足などを見分けるので、そのまま返す
            this.processes.delete(id);
            logError(`KvmBackend: spawn failed: ${e.message}`);
            throw e;
        }
    }

    /**
     * @brief spawnのマウント指定を検証し、ゲストに渡す形にする
     * @param {object} [additionalMounts] マウント名からpathとmodeへの対応
     * @returns {{mounts: ?object, rejected: string[]}} 拒否した名前も返す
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

    async kill(params) {
        log(`KvmBackend kill: id=${params.id}`);
        try {
            await this._forwardToGuest({ method: 'kill', params });
        } catch (e) {
            log(`KvmBackend: kill forward failed: ${e.message}`);
        }
        return {};
    }

    async writeStdin(params) {
        // Guest RPC treats stdin as a notification (fire-and-forget),
        // not a request. Sending as type:"request" returns "unknown method".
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

    isProcessRunning(params) {
        const { id } = params;
        return { running: this.processes.has(id) };
    }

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

    async readFile(params) {
        const { filePath } = params;
        log(`KvmBackend readFile: ${filePath}`);

        // ゲストが拒否したパスをホスト側で読み直さない
        if (this.guestConnected) {
            try {
                return await this._forwardToGuest({
                    method: 'readFile', params
                });
            } catch (e) {
                log(`KvmBackend: guest readFile failed: ${e.message}`);
                return { error: e.message };
            }
        }

        // Fallback: read from host
        const resolved = path.resolve(filePath);
        const home = os.homedir();
        if (!resolved.startsWith(home + path.sep) && resolved !== home) {
            return { error: 'Access denied: path outside home directory' };
        }
        try {
            const content = fs.readFileSync(resolved, 'utf8');
            return { content };
        } catch (e) {
            return { error: e.message };
        }
    }

    async installSdk(params) {
        const { sdkSubpath, version } = params;
        log(`KvmBackend installSdk: ${sdkSubpath}@${version}`);
        const share = guestShareSubpath(sdkSubpath);
        if (share.reason) {
            throw new Error(`installSdk rejected: ${share.reason}`);
        }
        // Forward to guest so it can prepare the SDK (or defer until spawn)
        this._pendingSdkInstall = { ...params, sdkSubpath: share.subpath };
        if (this.guestConnected && this.guestReady) {
            try {
                await this._ensureSdkInstalled();
                return {};
            } catch (e) {
                logError(`KvmBackend: installSdk failed: ${e.message}`);
                // 接続が残っていれば拒否なので、呼び出し元に伝えて終える
                if (this.guestConnected) {
                    this._pendingSdkInstall = null;
                    throw e;
                }
            }
        }
        log('KvmBackend: guest not ready, will install SDK before spawn');
        return {};
    }

    async addApprovedOauthToken(params) {
        log('KvmBackend: addApprovedOauthToken');
        // Forward to guest if connected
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

    async sendGuestResponse(params) {
        throw unverifiedGuestRpcError('sendGuestResponse');
    }

    async getSessionsDiskInfo(params) {
        throw unverifiedGuestRpcError('getSessionsDiskInfo');
    }

    async deleteSessionDirs(params) {
        throw unverifiedGuestRpcError('deleteSessionDirs');
    }

    async pruneSessionCaches(params) {
        throw unverifiedGuestRpcError('pruneSessionCaches');
    }
}

// ============================================================
// Backend Detection
// ============================================================

// Classify a failed `bwrap --ro-bind / / true` probe. Returns
// { kind: 'userns' | 'unknown', stderr: string }.
//
// Ubuntu 24.04+ ships `apparmor_restrict_unprivileged_userns=1` by
// default, which blocks bwrap from creating the user namespace it
// needs. The probe then fails with EPERM or an AppArmor denial in
// dmesg; bwrap's own stderr is usually "Creating new user namespace:
// Operation not permitted" or similar. Matching these patterns lets
// the daemon and the `--doctor` check emit a specific, actionable
// diagnosis instead of a generic "bwrap not available" that masks
// the real problem (issue #351).
function classifyBwrapProbeError(e) {
    const stderr = (e && e.stderr ? e.stderr.toString() : '')
        + (e && e.stdout ? e.stdout.toString() : '');
    const haystack = (e && e.message ? e.message : '') + '\n' + stderr;
    const usernsPatterns = [
        /user[ _-]?namespace/i,
        /apparmor/i,
        /operation not permitted/i,
        /setting up (uid|gid) map/i,
        /CLONE_NEW(USER|NS)/i,
        /CAP_SYS_ADMIN/i,
    ];
    const kind = usernsPatterns.some((re) => re.test(haystack))
        ? 'userns'
        : 'unknown';
    return { kind, stderr: stderr.trim() };
}

function detectBackend(emitEvent) {
    const override = BACKEND_OVERRIDE;
    if (override) {
        log(`Backend override: ${override}`);
        switch (override.toLowerCase()) {
        case 'kvm':
            return new KvmBackend(emitEvent);
        case 'bwrap':
            return new BwrapBackend(emitEvent);
        case 'host':
            return new HostBackend(emitEvent);
        default:
            logError(`Unknown backend override "${override}", falling back to auto-detect`);
        }
    }

    // Auto-detect: try bwrap first. If bwrap is installed but the
    // sandbox probe fails, stop at host rather than silently falling
    // through to KVM — KVM auto-selection in that state leads users
    // into a broken retry loop when the rootfs isn't ready (#351).
    let bwrapInstalled = false;
    try {
        execFileSync('which', ['bwrap'], { stdio: 'pipe' });
        bwrapInstalled = true;
    } catch (_) {
        log('bwrap not installed');
    }

    if (bwrapInstalled) {
        try {
            execFileSync('bwrap', ['--ro-bind', '/', '/', 'true'], {
                stdio: 'pipe', timeout: 5000
            });
            log('Backend: bwrap');
            // Hint for users upgrading from KVM-first auto-detection
            try {
                fs.accessSync('/dev/kvm',
                    fs.constants.R_OK | fs.constants.W_OK);
                log('Note: KVM is available but bwrap is now the default. '
                    + 'Set COWORK_VM_BACKEND=kvm for full VM isolation.');
            } catch (_) { /* KVM not available, no hint needed */ }
            return new BwrapBackend(emitEvent);
        } catch (e) {
            const { kind, stderr } = classifyBwrapProbeError(e);
            if (kind === 'userns') {
                logError(
                    'bwrap is installed but cannot create a user '
                    + 'namespace. This is common on Ubuntu 24.04+ where '
                    + 'AppArmor blocks unprivileged user namespaces by '
                    + 'default (apparmor_restrict_unprivileged_userns=1). '
                    + 'See the "Cowork on AppArmor-blocked Systems" section '
                    + 'in docs/TROUBLESHOOTING.md for the AppArmor profile '
                    + 'fix.');
            } else {
                logError(`bwrap probe failed: ${e.message || '(no message)'}`);
            }
            if (stderr) {
                logError(`bwrap stderr: ${stderr.slice(0, 500)}`);
            }
            logError(
                'Falling back to host-direct (no isolation). Set '
                + 'COWORK_VM_BACKEND=kvm to opt into KVM, or fix the '
                + 'bwrap issue above to restore sandbox isolation.');
            return new HostBackend(emitEvent);
        }
    }

    // Note: rootfs is NOT checked here — the app downloads it to
    // bundlePath which isn't known until startVM(). The rootfs
    // check happens at startVM time instead.
    try {
        fs.accessSync('/dev/kvm', fs.constants.R_OK | fs.constants.W_OK);
        execFileSync('which', ['qemu-system-x86_64'], { stdio: 'pipe' });
        fs.accessSync('/dev/vhost-vsock', fs.constants.R_OK);
        log('Backend: kvm (all requirements met)');
        return new KvmBackend(emitEvent);
    } catch (e) {
        log(`KVM not available: ${e.message}`);
    }

    log('Backend: host (no isolation)');
    return new HostBackend(emitEvent);
}

// ============================================================
// VMManager — Thin Dispatcher
// ============================================================

class VMManager {
    constructor() {
        this.eventSubscribers = new Set();
        this.backend = detectBackend((event) => this.broadcastEvent(event));
        // startVM and stopVM share one FIFO so a second start cannot
        // create a second overlay/sessionDir and a stop cannot tear down
        // a VM while it is still starting. Status reads bypass the queue.
        this._vmLifecycleBusy = false;
        this._vmLifecycleQueue = [];
        this._vmLifecycleActive = null;
        this._shuttingDown = false;
        this.shutdownTimeout = 30000;
    }

    _enqueueVMLifecycle(kind, task) {
        if (this._shuttingDown) {
            return Promise.reject(new Error('Shutting down'));
        }
        let entry;
        const promise = new Promise((resolve, reject) => {
            let settled = false;
            const settle = (fn, value) => {
                if (settled) return;
                settled = true;
                fn(value);
            };
            let resolveDone;
            const done = new Promise((resolvePromise) => {
                resolveDone = resolvePromise;
            });
            const run = () => {
                entry.started = true;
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
                started: false,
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
        entry.promise = promise;
        return promise;
    }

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

    _cancelPendingStarts(error) {
        for (const entry of this._vmLifecycleQueue) {
            if (entry.kind === 'start') entry.cancel(error);
        }
        const active = this._vmLifecycleActive;
        if (active && active.kind === 'start') active.cancel(error);
    }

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

    // Resolves true when the deadline wins, false when the promise settles.
    _waitWithDeadline(promise, ms) {
        return new Promise((resolve) => {
            let settled = false;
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

    // --- Configuration ---

    configure(params) {
        const config = {};
        if (params.memoryMB !== undefined) config.memoryMB = params.memoryMB;
        if (params.cpuCount !== undefined) config.cpuCount = params.cpuCount;
        // init is async but configure is sync in the protocol —
        // fire-and-forget is fine for config
        this.backend.init(config).catch((e) => {
            logError('Backend init error:', e.message);
        });
        // Log only the applied settings: params may also carry env-like
        // values (proxy URLs with credentials) whose keys look harmless.
        log('Configured:', config);
        return {};
    }

    // --- VM Lifecycle (delegate to backend) ---

    async createVM(params) {
        log(`createVM: bundle=${params.bundlePath}`);
        return {};
    }

    async startVM(params) {
        return this._enqueueVMLifecycle(
            'start', () => this.backend.startVM(params)
        );
    }

    stopVM() {
        this._cancelPendingStarts(new Error('VM stop requested'));
        if (this.backend && typeof this.backend.requestStop === 'function') {
            this.backend.requestStop();
        }
        return this._enqueueVMLifecycle('stop', () => this.backend.stopVM());
    }

    isRunning() {
        return this.backend.isRunning();
    }

    isGuestConnected() {
        return this.backend.isGuestConnected();
    }

    // --- Process Management (delegate to backend) ---

    async spawn(params) {
        return this.backend.spawn(params);
    }

    async kill(params) {
        return this.backend.kill(params);
    }

    async writeStdin(params) {
        return this.backend.writeStdin(params);
    }

    isProcessRunning(params) {
        return this.backend.isProcessRunning(params);
    }

    // --- File System (delegate to backend) ---

    async mountPath(params) {
        return this.backend.mountPath(params);
    }

    async readFile(params) {
        return this.backend.readFile(params);
    }

    // --- SDK Management (delegate to backend) ---

    async installSdk(params) {
        return this.backend.installSdk(params);
    }

    // --- OAuth (delegate to backend) ---

    async addApprovedOauthToken(params) {
        return this.backend.addApprovedOauthToken(params);
    }

    // --- Guest requests, session disk, memory ---

    async sendGuestResponse(params) {
        return this.backend.sendGuestResponse(params);
    }

    async getSessionsDiskInfo(params) {
        return this.backend.getSessionsDiskInfo(params);
    }

    async deleteSessionDirs(params) {
        return this.backend.deleteSessionDirs(params);
    }

    async pruneSessionCaches(params) {
        return this.backend.pruneSessionCaches(params);
    }

    getNetworkDrives() {
        return { drives: [] };
    }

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

    // --- Debug Logging ---

    setDebugLogging(params) {
        const { enabled } = params;
        log(`setDebugLogging: ${enabled}`);
        return {};
    }

    // --- Events (managed by VMManager, not backend) ---

    subscribeEvents(socket) {
        this.eventSubscribers.add(socket);
        socket.on('close', () => {
            this.eventSubscribers.delete(socket);
        });
        return {};
    }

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
// Method Dispatch
// ============================================================

const vm = new VMManager();

const METHODS = {
    configure: (params) => vm.configure(params),
    createVM: (params) => vm.createVM(params),
    startVM: (params) => vm.startVM(params),
    stopVM: () => vm.stopVM(),
    isRunning: () => vm.isRunning(),
    isGuestConnected: () => vm.isGuestConnected(),
    spawn: (params) => vm.spawn(params),
    kill: (params) => vm.kill(params),
    writeStdin: (params) => vm.writeStdin(params),
    isProcessRunning: (params) => vm.isProcessRunning(params),
    mountPath: (params) => vm.mountPath(params),
    readFile: (params) => vm.readFile(params),
    installSdk: (params) => vm.installSdk(params),
    addApprovedOauthToken: (params) => vm.addApprovedOauthToken(params),
    sendGuestResponse: (params) => vm.sendGuestResponse(params),
    getSessionsDiskInfo: (params) => vm.getSessionsDiskInfo(params),
    deleteSessionDirs: (params) => vm.deleteSessionDirs(params),
    pruneSessionCaches: (params) => vm.pruneSessionCaches(params),
    getNetworkDrives: () => vm.getNetworkDrives(),
    getMemoryInfo: () => vm.getMemoryInfo(),
    runEdrExtension: () => {
        throw new Error('handler not registered: runEdrExtension');
    },
    setDebugLogging: (params) => vm.setDebugLogging(params),
    subscribeEvents: (params, socket) => vm.subscribeEvents(socket),
};

// getHostMemory is intentionally absent. Upstream's oDr() probes it and
// treats a throw as "no host-memory reading" (null), so the dispatcher's
// `unknown method: getHostMemory` reply is the correct answer here. Deriving
// a value from os.totalmem()/os.freemem() would report host memory as guest
// memory; getMemoryInfo already exposes the host figures separately.
// Keys whose values are credentials. Upstream 18.x sends
// addApprovedOauthToken {token} and spawn {oauthToken}; the match is
// substring-based so renamed variants (accessToken, apiKey, ...) stay hidden.
const SECRET_KEY_PATTERN =
    /token|secret|passw(?:or)?d|api[-_]?key|authorization|credential|cookie/i;
const REDACT_MAX_DEPTH = 8;

/**
 * Return a copy of `value` that is safe to write to the daemon log: the
 * value of every secret-looking key is replaced with '[redacted]' at any
 * nesting depth. Logging only; the request itself is never modified.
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

async function handleRequest(request, socket) {
    const { method, params } = request;
    // Redact env block (may contain API keys/tokens) and secret-bearing
    // params (token, oauthToken, ...) before they reach the log.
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
        // The client matches this exact lowercase text to classify
        // refreshGuestProxy as unsupported and EDR as host-refused.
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
// Socket Server
// ============================================================

function cleanupSocket() {
    try {
        if (fs.existsSync(SOCKET_PATH)) {
            fs.unlinkSync(SOCKET_PATH);
        }
    } catch (e) {
        // Ignore cleanup errors
    }
}

function startServer() {
    // Clean up stale socket
    cleanupSocket();

    const server = net.createServer((socket) => {
        log('Client connected');
        let buffer = Buffer.alloc(0);

        socket.on('data', (data) => {
            buffer = Buffer.concat([buffer, data]);

            // Process all complete messages in buffer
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
                // Dispatch without awaiting so a long request (startVM)
                // cannot block later frames on the same connection.
                handleRequest(request, socket).then((response) => {
                    // Echo back request id so persistent-connection clients
                    // can match responses to pending requests.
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
        // Set socket permissions (owner-only access)
        try {
            fs.chmodSync(SOCKET_PATH, 0o700);
        } catch (e) {
            // Non-fatal
        }
        log(`Listening on ${SOCKET_PATH}`);
        console.log(`${LOG_PREFIX} Service started on ${SOCKET_PATH}`);
        logLifecycle('listening', SOCKET_PATH);
    });

    // Graceful shutdown
    let shuttingDown = false;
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
        logError('Uncaught exception:', err);
        shutdown();
    });
    process.on('unhandledRejection', (reason) => {
        logLifecycle('unhandledRejection', reason);
        logError('Unhandled rejection:', reason);
    });
    process.on('exit', (code) => {
        logLifecycle('exit', `code=${code}`);
    });
}

// ============================================================
// Entry Point
// ============================================================

// Always clean up stale socket and start. The app's retry wrapper has a
// 10s spawn cooldown (_lastSpawn) preventing duplicate daemon launches,
// so a simple synchronous cleanup avoids the race condition where an
// async connection test delays startup while the app is already retrying.
if (require.main === module) {
    logLifecycle('startup', `pid=${process.pid} sock=${SOCKET_PATH}`);
    cleanupSocket();
    startServer();
}

module.exports = {
    FORBIDDEN_MOUNT_PATHS,
    CRITICAL_MOUNTS,
    validateMountPath,
    loadBwrapMountsConfig,
    buildDefaultBwrapArgs,
    mergeBwrapArgs,
    classifyBwrapProbeError,
    detectBackend,
    resolveAppSubpath,
    resolveHomeSubpath,
    translateGuestPath,
    resolvePluginRoot,
    splitToolList,
    translateEmbeddedGuestPaths,
    cleanSpawnArgs,
    findPrimaryMount,
    resolveWorkDir,
    filterEnv,
    buildBaseSpawnEnv,
    isUnderHome,
    resolveExistingPrefix,
    resolveExistingPrefixWithFs,
    validateSessionMount,
    parseMountMode,
    buildHideArgs,
    buildMountMap,
    buildMountRecords,
    revalidateHostMount,
    openMountFd,
    detectBindFdSupport,
    bwrapSupportsBindFd,
    _resetBwrapBindFdCache,
    _setBwrapBindFdCache,
    buildSessionMountArgs,
    buildSpawnEnv,
    HostBackend,
    BwrapBackend,
    KvmBackend,
    VMManager,
    redactSecrets,
    handleRequest,
};
