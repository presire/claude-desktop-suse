/**
 * @file claude-native-stub.js
 * @brief Linux向けのclaude-nativeスタブ実装
 */

/**
 * @brief AuthRequestのスタブ
 * @note Linuxでは使用できないため、システムのブラウザへフォールバックする
 */
class AuthRequest {
  /** @brief AuthRequestが利用可能かを返す (Linuxでは常にfalse) */
  static isAvailable() {
    return false;
  }

  /** @brief 認証を開始する (Linuxでは対応していないためエラーを送出する) */
  async start(url, scheme, windowHandle) {
    throw new Error('AuthRequest not available on Linux');
  }

  /** @brief 認証をキャンセルする */
  cancel() {
    // 何もしない
  }
}

/**
 * @note バンドルはルートディレクトリを1回開き、その配下のパスへ
 *       *Beneath(rootFd, segments, ...)で到達することで、
 *       シンボリックリンクによるルート外への書き込みを防ぐ
 * @note バンドルは返されたfdを自身でfs.closeで閉じ、
 *       メッセージ先頭の"CODE: "からエラーコードを読み取る
 * @note openat()のLinux向け代替として/proc/self/fd/<dirFd>/<segment>を
 *       O_NOFOLLOW付きで1要素ずつたどる
 *       シンボリックリンクのディレクトリはENOTDIR、末端のシンボリックリンクはELOOPで失敗し、
 *       バンドルは安全でないパスとして扱う
 */
const fs = require('fs');
const { promisify } = require('util');

const fsp = fs.promises;
const fsOpen = promisify(fs.open);
const fsClose = promisify(fs.close);
const fsFstat = promisify(fs.fstat);
const { O_RDONLY, O_DIRECTORY, O_NOFOLLOW } = fs.constants;

/** @brief 先頭にコードを付けたErrorを作成する */
function fsError(code, message) {
  const err = new Error(`${code}: ${message}`);
  err.code = code;
  return err;
}

/** @brief /proc/self/fd経由でディレクトリfd配下のパスを返す */
function atFd(dirFd, name) {
  return `/proc/self/fd/${dirFd}/${name}`;
}

/** @brief ルート配下のパス要素を検証する */
function checkSegments(segments) {
  if (!Array.isArray(segments) || segments.length === 0) {
    throw fsError('EINVAL', 'empty path below the root');
  }
  for (const seg of segments) {
    if (seg === '..') {
      throw fsError('EXDEV', 'path escapes the root directory');
    }
    if (typeof seg !== 'string' || seg === '' || seg === '.' ||
        seg.includes('/') || seg.includes('\0')) {
      throw fsError('EINVAL', `invalid path segment: ${JSON.stringify(seg)}`);
    }
  }
}

/**
 * @brief シンボリックリンクのリンク先がルート配下に収まるか検証する
 * @note ルート配下に収まる必要があり、相対パスであること
 * @note ".."はリンク自身の深さを超えない先頭の連続分のみ許可する
 *       後続の".."はシンボリックリンクの要素を通じてルート外へ出られる
 * @note バンドルも保持するリンク先 (相対node_modulesリンク) を同じ規則で絞り込む
 */
function checkLinkTarget(segments, target) {
  if (typeof target !== 'string' || target === '' || target.includes('\0')) {
    throw fsError('EINVAL', `invalid link target: ${JSON.stringify(target)}`);
  }
  const parts = target.split('/').filter((p) => p !== '' && p !== '.');
  const ups = parts.filter((p) => p === '..').length;
  if (target.startsWith('/') || parts.lastIndexOf('..') >= ups ||
      ups >= segments.length) {
    throw fsError('EXDEV', 'link target escapes the root directory');
  }
}

/**
 * @brief リンク先の途中にあるシンボリックリンクを解決した上でルート配下に収まるか検証する
 * @note 例えばpreがルート外を指す場合、"pre/x"はルート外へ出る
 * @note まだ存在しない要素は記載どおりの内容として扱う
 */
async function checkLinkResolution(rootFd, segments, target) {
  const escapes = () =>
    fsError('EXDEV', 'link target escapes the root directory');
  const split = (p) => p.split('/').filter((s) => s !== '' && s !== '.');
  const at = segments.slice(0, -1);
  let rest = split(target);
  let hops = 0;
  while (rest.length > 0) {
    const part = rest.shift();
    if (part === '..') {
      if (at.length === 0) throw escapes();
      at.pop();
      continue;
    }
    at.push(part);
    let next;
    try {
      next = await atLeaf(rootFd, at, async (p) =>
        (await fsp.lstat(p)).isSymbolicLink() ? fsp.readlink(p) : null);
    } catch (err) {
      if (err.code !== 'ENOENT' && err.code !== 'ENOTDIR') throw err;
      next = null;
    }
    if (next === null) continue;
    if (next.startsWith('/')) throw escapes();
    if (++hops > 40) throw fsError('ELOOP', 'too many links in the target');
    at.pop();
    rest = [...split(next), ...rest];
  }
}

/** @brief ルートfdからO_NOFOLLOWで1要素ずつたどり、末端のパスでfnを実行する */
async function atLeaf(rootFd, segments, fn) {
  checkSegments(segments);
  let dirFd = rootFd;
  try {
    for (const seg of segments.slice(0, -1)) {
      const next = await fsOpen(atFd(dirFd, seg),
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
      if (dirFd !== rootFd) await fsClose(dirFd);
      dirFd = next;
    }
    return await fn(atFd(dirFd, segments[segments.length - 1]));
  } finally {
    if (dirFd !== rootFd) await fsClose(dirFd).catch(() => undefined);
  }
}

/** @brief readdirとlstatは空のsegmentsでルート自身を指す */
function atEntry(rootFd, segments, fn) {
  return segments.length === 0
    ? fn(atFd(rootFd, '.')) : atLeaf(rootFd, segments, fn);
}

/**
 * @brief ディレクトリの内容を読み取る
 * @note バンドルは件数の上限を超えた場合、truncatedで判定する
 */
function readDirectory(rootFd, segments, max) {
  return atEntry(rootFd, segments, async (p) => {
    const fd = await fsOpen(p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    try {
      const all = await fsp.readdir(atFd(fd, '.'), { withFileTypes: true });
      const kept = max === undefined ? all : all.slice(0, max);
      return {
        entries: kept.map((e) => ({
          name: e.name,
          isDirectory: e.isDirectory(),
          isFile: e.isFile(),
          isSymbolicLink: e.isSymbolicLink(),
        })),
        truncated: kept.length < all.length,
      };
    } finally {
      await fsClose(fd);
    }
  });
}

/**
 * @brief statの内容をバンドルが読む形式に変換する
 * @note バンドルは時刻を秒とナノ秒の組で読み取る
 */
function statRecord(st) {
  const record = {};
  for (const key of ['dev', 'mode', 'nlink', 'uid', 'gid', 'rdev', 'size',
    'blksize', 'blocks']) {
    record[key] = Number(st[key]);
  }
  // inoはfileIdの文字列になるため、Numberで表せない値はBigIntのまま返す
  record.ino = Number.isSafeInteger(Number(st.ino)) ? Number(st.ino) : st.ino;
  for (const time of ['atime', 'mtime', 'ctime', 'birthtime']) {
    record[`${time}Sec`] = Number(st[`${time}Ns`] / 1000000000n);
    record[`${time}Nsec`] = Number(st[`${time}Ns`] % 1000000000n);
  }
  return record;
}

/**
 * @brief 開いた後の既存ファイルを再検証する
 * @note fdが通常ファイルの唯一の名前であり、その名前が要求した名前と一致する必要がある
 * @note 規則と"EMLINK: <reason>"のメッセージは、バンドルがWindowsで自身が実行する検査と同じ
 */
async function verifyLeaf(rootFd, segments, fd) {
  const opened = await fsFstat(fd, { bigint: true });
  if (!opened.isFile() || opened.nlink === 0n) return;
  if (opened.nlink > 1n) {
    throw fsError('EMLINK', `handle-links:${opened.nlink}`);
  }
  // 開いた後に削除されたファイルには、不一致となる名前が残っていない
  const refuse = async (reason) => {
    if ((await fsFstat(fd, { bigint: true })).nlink !== 0n) {
      throw fsError('EMLINK', reason);
    }
  };
  let entry;
  try {
    entry = await atLeaf(rootFd, segments,
      (p) => fsp.lstat(p, { bigint: true }));
  } catch (err) {
    if (err.code !== 'ENOENT' && err.code !== 'ENOTDIR') throw err;
    return refuse('name-gone');
  }
  if (!entry.isFile()) return refuse('name-not-regular');
  if (entry.dev !== opened.dev || entry.ino !== opened.ino) {
    return refuse('name-other');
  }
  if (entry.nlink !== 1n) {
    return refuse(entry.nlink === 0n
      ? 'name-gone' : `name-links:${entry.nlink}`);
  }
}

/**
 * @brief 既存の名前を置き換えずEEXISTで失敗するrename()を実装する
 * @note Nodeにはrenameat2(RENAME_NOREPLACE)がないため、ファイルは先に新しい名前へリンクする
 *       この操作は原子的
 * @note ディレクトリとハードリンクを使用できないファイルシステムでは、
 *       排他的な作成で新しい名前を確保し、そのプレースホルダーへrenameする
 */
async function renameOntoFree(src, dst) {
  const isDir = (await fsp.lstat(src)).isDirectory();
  if (!isDir) {
    try {
      await fsp.link(src, dst);
    } catch (err) {
      if (err.code !== 'EPERM' && err.code !== 'ENOTSUP') throw err;
      return claimAndRename(src, dst, isDir);
    }
    // リンクしたファイルと同一である場合のみ、元の名前を削除する
    const [was, now] = await Promise.all([src, dst].map((p) =>
      fsp.lstat(p, { bigint: true })));
    if (was.dev === now.dev && was.ino === now.ino) await fsp.unlink(src);
    return undefined;
  }
  return claimAndRename(src, dst, isDir);
}

/** @brief 排他的に新しい名前を確保してからrenameする */
async function claimAndRename(src, dst, isDir) {
  if (isDir) await fsp.mkdir(dst);
  else await fsClose(await fsOpen(dst, 'wx'));
  try {
    await fsp.rename(src, dst);
  } catch (err) {
    await (isDir ? fsp.rmdir(dst) : fsp.unlink(dst)).catch(() => undefined);
    throw err;
  }
}

/**
 * @note プロセスのメモリ情報は/procから読み取る
 * @note バンドルは欠けたフィールドをすべてnullにする
 * @note creationTimeはプロセスごとに安定していればよい (PID再利用の確認用)
 */
const USER_HZ = 100; // /procのクロック刻みの単位 (Linuxでは固定)
let bootTimeMs;

/** @brief /proc/statから起動時刻をミリ秒で読み取る */
async function readBootTimeMs() {
  if (bootTimeMs === undefined) {
    const m = /^btime (\d+)$/m.exec(await fsp.readFile('/proc/stat', 'utf8'));
    bootTimeMs = m ? Number(m[1]) * 1000 : null;
  }
  return bootTimeMs;
}

/** @brief /proc/<pid>/statから親PID、CPU時間、生成時刻を読み取る */
async function readProcStat(pid) {
  const raw = await fsp.readFile(`/proc/${pid}/stat`, 'utf8');
  // comm (フィールド2) は空白を含む場合があるため、以降のフィールドはstate (3) から始まる
  const f = raw.slice(raw.lastIndexOf(')') + 2).split(' ');
  const bootMs = await readBootTimeMs();
  return {
    parentPid: Number(f[1]),
    cpuSeconds: (Number(f[11]) + Number(f[12])) / USER_HZ,
    creationTime: bootMs === null
      ? null : bootMs + Math.round(Number(f[19]) * 1000 / USER_HZ),
  };
}

/** @brief /proc/<pid>/statusからRSS、匿名、スワップの使用量を読み取る */
async function readProcMemory(pid) {
  const raw = await fsp.readFile(`/proc/${pid}/status`, 'utf8');
  const kb = (key) => {
    const m = new RegExp(`^${key}:\\s+(\\d+) kB$`, 'm').exec(raw);
    return m ? Number(m[1]) * 1024 : null;
  };
  return { rss: kb('VmRSS'), anon: kb('RssAnon'), swap: kb('VmSwap') };
}

// 読み取り中に終了したプロセスは、ネイティブビルドと同様にnullとして報告する
const orNull = (promise) => promise.catch(() => null);

module.exports = {
  /**
   * @note Linuxに同等の機能がないWindows専用のネイティブメソッド
   *       新しい上流 (Claude Desktop >= 1.13576.0) は起動時に
   *       readRegistryValues()とgetWindowsElevationType()を無条件で呼び出す
   *       管理設定とエンタープライズポリシーの参照であり、
   *       呼び出し元はindex.pre.jsとindex.jsのトップレベル
   * @note バンドルはネイティブモジュールがnullの場合のみを保護し
   *       (例: (o=g2())==null?void 0:o.readRegistryValues(r))、
   *       メソッドの欠落は保護しない
   *       メソッドが欠けていると、ロガーとメインウィンドウが存在する前の
   *       トップレベル実行で"<method> is not a function"が送出される
   * @note index.pre.jsは空のuncaughtExceptionハンドラーを早い段階で登録するため、
   *       送出された例外は握りつぶされる
   *       プロセスはイベントループ内で生き残るが、ウィンドウは表示されない
   * @note Linuxにはレジストリ、MSIXパッケージ、UACがないため、
   *       中立な何もしない処理としてスタブする
   *       利用側はnull合体演算子の既定値 (?? []や?? "default") で処理を進める
   * @note スタブを修正すればすべての呼び出し元を根本で解決でき、
   *       再minify後も有効
   *       "ウィンドウが表示されず無限にハングする"回帰 (#729) を修正する
   */
  /** @brief Windowsのレジストリ値を読み取る (Linuxでは常に空配列) */
  readRegistryValues: () => [],
  /** @brief Windowsのレジストリ値へ書き込む (Linuxでは何もしない) */
  writeRegistryValue: () => {},
  /** @brief Windowsの昇格タイプを返す (Linuxでは常に"default") */
  getWindowsElevationType: () => "default",
  /** @brief 現在のMSIXパッケージファミリー名を返す (Linuxでは常にnull) */
  getCurrentPackageFamilyName: () => null,
  /**
   * @note クラウド同期フォルダー (OneDrive等) の参照は、フォルダー選択時に
   *       for...ofで列挙する
   *       列挙できない結果を返すと"Add folder"が壊れる
   */
  enumRegistrySubkeys: () => [],
  enumRegistryValues: () => [],
  enumRegistryValuesAsync: async () => [],

  /**
   * @note バージョン20.3155.1で追加されたメソッド
   *       バンドルはモジュール全体がnullの場合のみを保護するため、
   *       各メソッドが存在し"unknown"または"not done"を表す必要がある
   * @note lockScreenは成功を返してはいけない
   *       成功を返すとアプリが画面をロック済みとして扱う
   */
  /** @brief 画面ロックを実行する (Linuxでは常にfalse) */
  lockScreen: () => false,
  /** @brief スピーカーがミュートか返す (Linuxでは常にnull) */
  isSpeakerMuted: () => null,
  /** @brief 再生音の監視を開始する (Linuxでは何もしない) */
  watchPlayingSound: () => undefined,
  /** @brief ディスプレイUUIDを返す (Linuxでは常にundefined) */
  getDisplayUuid: () => undefined,

  /**
   * @note アプリの'quit'から (exitCode, timeoutMs) で呼ばれる
   *       Windowsではteardownで停止したプロセスを終了するウォッチドッグ
   *       Linuxでは何もしない
   *       Electronはすでに終了中であり、スタブは終了も遅延もさせてはいけない
   */
  exitWithin: () => {},
  /**
   * @note 新しいworktreeの.tsファイルをWindows Searchの対象外にする
   *       Linuxにはそのようなインデクサーがないため、走査する対象がない
   */
  leaveTypeScriptOutOfSearch: async () => {},

  /** @brief ルートディレクトリをO_RDONLY|O_DIRECTORYで開く */
  openRootDir: (dirPath) => fsOpen(dirPath, O_RDONLY | O_DIRECTORY),
  /** @brief ルート配下の相対パスをO_NOFOLLOW付きで開く */
  openBeneath: (rootFd, segments, flags, mode) =>
    atLeaf(rootFd, segments, (p) => fsOpen(p, flags | O_NOFOLLOW, mode)),
  /** @brief ルート配下にディレクトリを作成する */
  mkdirBeneath: (rootFd, segments, mode) =>
    atLeaf(rootFd, segments, (p) => fsp.mkdir(p, { mode })),
  /**
   * @brief ルート配下のパスをrenameする
   * @note fileOnlyが真の場合は通常ファイルでなければEFTYPEで失敗する
   */
  renameBeneath: (rootFd, from, to, fileOnly) =>
    atLeaf(rootFd, from, (src) =>
      atLeaf(rootFd, to, async (dst) => {
        if (fileOnly && !(await fsp.lstat(src)).isFile()) {
          throw fsError('EFTYPE', 'the source is not a regular file');
        }
        return fsp.rename(src, dst);
      })),
  /** @brief ルート配下のパスを既存名を置き換えずにrenameする */
  renameBeneathOntoFreeName: (rootFd, from, to) =>
    atLeaf(rootFd, from, (src) =>
      atLeaf(rootFd, to, (dst) => renameOntoFree(src, dst))),
  /** @brief ルート配下にハードリンクを作成する (シンボリックリンクはELOOPで拒否する) */
  linkBeneath: (rootFd, from, to) =>
    atLeaf(rootFd, from, (src) =>
      atLeaf(rootFd, to, async (dst) => {
        // 相対リンクは深さが異なると別の場所を指す
        if ((await fsp.lstat(src)).isSymbolicLink()) {
          throw fsError('ELOOP', 'the source is a symbolic link');
        }
        return fsp.link(src, dst);
      })),
  /** @brief 開いた後のファイルを検証する */
  verifyLeafBeneath: verifyLeaf,
  /** @brief ルート配下のファイルを削除する */
  unlinkBeneath: (rootFd, segments) =>
    atLeaf(rootFd, segments, (p) => fsp.unlink(p)),
  /** @brief ルート配下のディレクトリを削除する */
  rmdirBeneath: (rootFd, segments) =>
    atLeaf(rootFd, segments, (p) => fsp.rmdir(p)),
  /** @brief ルート配下のパスをlstatする */
  statBeneath: (rootFd, segments) =>
    atLeaf(rootFd, segments, (p) => fsp.lstat(p)),
  /** @brief ルート配下のディレクトリを読み取る */
  readdirBeneath: readDirectory,
  /** @brief ルート配下のパスをlstatし、バンドル形式の記録を返す */
  lstatBeneath: (rootFd, segments) => atEntry(rootFd, segments,
    async (p) => statRecord(await fsp.lstat(p, { bigint: true }))),
  /**
   * @brief ルート配下にシンボリックリンクを作成する
   * @note symlink(2)は既存の末端をたどらず置き換えもしない (EEXIST)
   */
  symlinkBeneath: (rootFd, segments, target) =>
    atLeaf(rootFd, segments, async (p) => {
      checkLinkTarget(segments, target);
      await checkLinkResolution(rootFd, segments, target);
      return fsp.symlink(target, p);
    }),

  /**
   * @note OSの信頼ストアにあるDER形式の証明書
   *       バンドルはこれらの証明書をCAファイルへ書き込み、
   *       uvとNode上のMCPサーバーへ渡す
   */
  readTrustedRoots: async () =>
    require('tls').getCACertificates('system').map((pem) =>
      Buffer.from(pem.replace(/-----[^-]+-----|\s/g, ''), 'base64')),

  /** @brief rootPidとその子孫のプロセス情報を返す */
  readProcessTree: async (rootPid) => {
    const children = new Map();
    const stats = new Map();
    for (const name of await fsp.readdir('/proc')) {
      if (!/^\d+$/.test(name)) continue;
      const pid = Number(name);
      const stat = await orNull(readProcStat(pid));
      if (!stat) continue;
      stats.set(pid, stat);
      if (!children.has(stat.parentPid)) children.set(stat.parentPid, []);
      children.get(stat.parentPid).push(pid);
    }
    const rows = [];
    const queue = stats.has(rootPid) ? [rootPid] : [];
    while (queue.length > 0) {
      const pid = queue.shift();
      const mem = await orNull(readProcMemory(pid));
      const { parentPid, cpuSeconds, creationTime } = stats.get(pid);
      rows.push({
        pid,
        parentPid,
        workingSetBytes: mem?.rss ?? null,
        privateWorkingSetBytes: mem?.anon ?? null,
        commitBytes: null,
        cpuSeconds,
        creationTime,
      });
      queue.push(...(children.get(pid) ?? []));
    }
    return rows;
  },
  /**
   * @brief pidごとに1件のエントリを順番に返す
   * @note footprintはプライベート常駐メモリとスワップの合計
   */
  readProcessFootprints: (pids) => Promise.all(pids.map((pid) => orNull(
    Promise.all([readProcStat(pid), readProcMemory(pid)])
      .then(([stat, mem]) => ({
        footprintBytes: mem.anon === null ? null : mem.anon + (mem.swap ?? 0),
        commitBytes: null,
        creationTime: stat.creationTime,
      }))
  ))),

  /**
   * @brief print()ダイアログの向きを設定する
   * @note LinuxのElectronにはprint()ダイアログの向きを設定するフックがない
   *       falseを返すと、バンドルは設定できなかったことをログに出力する
   */
  setNextPrintLandscape: () => false,

  AuthRequest
};
