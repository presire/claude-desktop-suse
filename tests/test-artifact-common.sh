#!/usr/bin/env bash
#
# @file test-artifact-common.sh
# @brief 成果物を検証するテストが共通して使用する検査関数をまとめる
#
# 実行するスクリプトではなく、tests/test-artifact-rpm.shと
# tests/test-artifact-appimage.shからsourceして使用する
# 合否とスキップを数え、最後にprint_summaryで内訳を出す
#
# 読み込み元: tests/test-artifact-rpm.sh、tests/test-artifact-appimage.sh
# 終了コード: このファイル自身は終了せず、print_summaryが1で終わる
#

_pass_count=0 # 合格した検査の数
_fail_count=0 # 失敗した検査の数
_skip_count=0 # 環境が足りずスキップした検査の数

#
# @brief 検査に合格したことを表示し、合格数を1つ増やす
# @param $* 何が合格したかの説明
#
pass() {
	printf '[PASS] %s\n' "$*"
	((_pass_count++))
}

#
# @brief 検査に失敗したことを標準エラーに表示し、失敗数を1つ増やす
# @param $* 何が失敗したかの説明
#
fail() {
	printf '[FAIL] %s\n' "$*" >&2
	((_fail_count++))
}

#
# @brief 検査できなかったことを表示し、スキップ数を1つ増やす
# @param $* 何をスキップしたかの説明
# @note 呼び出し側がreturnで抜けられるよう、必ず0を返す
#
skip() {
	printf '[SKIP] %s\n' "$*"
	((_skip_count++))
	return 0
}

#
# @brief 指定したパスが通常ファイルとして存在するかを記録する
# @param $1 確認するパス
#
assert_file_exists() {
	if [[ -f $1 ]]; then
		pass "File exists: $1"
	else
		fail "File missing: $1"
	fi
}

#
# @brief 指定したパスがディレクトリとして存在するかを記録する
# @param $1 確認するパス
#
assert_dir_exists() {
	if [[ -d $1 ]]; then
		pass "Directory exists: $1"
	else
		fail "Directory missing: $1"
	fi
}

#
# @brief 指定したパスが実行できるかを記録する
# @param $1 確認するパス
#
assert_executable() {
	if [[ -x $1 ]]; then
		pass "Executable: $1"
	else
		fail "Not executable: $1"
	fi
}

#
# @brief 指定したパスにsetuidビットが立っているかを記録する
# @param $1 確認するパス
# @note chrome-sandboxのようにrootで動くヘルパーは、
#       setuidビットがないとサンドボックスを初期化できない
#
assert_setuid() {
	if [[ -u $1 ]]; then
		pass "Setuid bit set: $1"
	else
		fail "Setuid bit not set: $1"
	fi
}

#
# @brief ファイルの中に探したい文字列があるかを記録する
# @param $1 調べるファイル
# @param $2 探す正規表現 (grepにそのまま渡す)
# @param $3 表示する説明 (省略時はファイル名とパターンから作成する)
#
assert_contains() {
	local file="$1" pattern="$2" desc="${3:-}"
	if grep -q "$pattern" "$file" 2>/dev/null; then
		pass "${desc:-"$file contains '$pattern'"}"
	else
		fail "${desc:-"$file does not contain '$pattern'"}"
	fi
}

#
# @brief コマンドが終了コード0で終わるかを記録する
# @param $1 表示する説明
# @param $2- 実行するコマンドとその引数
# @note 出力は表示せず、成否のみを見る
#
assert_command_succeeds() {
	local desc="$1"
	shift
	if "$@" >/dev/null 2>&1; then
		pass "$desc"
	else
		fail "$desc (exit code: $?)"
	fi
}

#
# @brief 展開されたモジュールにWindowsのPE形式が残っていないか調べる
# @param $1 調べるディレクトリ (app.asar.unpacked)
# @note ビルドはnupkgに含まれるWindows向けの.nodeを削除する
#       (conpty、claude-nativeのbinding、msal-node-runtime)
#       Linuxでは読み込めないためである
#       判定はDOSのMZヘッダで行い、どのアーキテクチャのELFも合格させる
#
assert_no_pe_native_modules() {
	local dir="$1"
	local -a found=() pe_files=()
	local file magic list
	if [[ ! -d $dir ]]; then
		fail "Cannot scan for Windows PE .node files, missing: $dir"
		return 0
	fi
	# 一覧はNUL区切りのファイル経由で受け取る
	# プロセス置換ではfindの終了コードが隠れ、一覧の取得に失敗してもPASSになってしまうため
	if ! list=$(mktemp); then
		fail "Cannot scan for Windows PE .node files: mktemp failed"
		return 0
	fi
	if ! find "$dir" -type f -name '*.node' -print0 > "$list"; then
		rm -f -- "$list"
		fail "Cannot list .node files under $dir"
		return 0
	fi
	mapfile -d '' -t found < "$list"
	rm -f -- "$list"
	for file in "${found[@]}"; do
		if ! magic=$(set -o pipefail
			LC_ALL=C head -c 2 -- "$file" | tr -d '\0'); then
			fail "Cannot read .node header: $file"
			return 0
		fi
		[[ $magic == 'MZ' ]] && pe_files+=("${file#"$dir/"}") # MZはWindows実行形式の先頭2バイト
	done
	if (( ${#pe_files[@]} == 0 )); then
		pass "No Windows PE .node files in $dir"
	else
		fail "Windows PE .node files shipped: ${pe_files[*]}"
	fi
}

#
# @brief app.asarのヘッダを読み、指定した観点で検査結果を1行ずつ出す
# @param $1 app.asarのパス
# @param $2 観点 (compile-cacheまたはunpacked)
# @param $3- unpackedの観点で確認するapp.asar内のパス
# @stdout kind<TAB>pathの形式の行
# @note Chromiumのpickle形式の先頭のみを使用する
#       4バイト目がペイロード長、12バイト目がヘッダ文字列長、
#       16バイト目からがJSONヘッダである
#       固定のオフセットを直書きせず、この並びのみを前提にする
#
_asar_inspect() {
	local asar_file="$1" mode="$2"
	shift 2
	node -e '
const fs = require("fs");
const file = process.argv[1];
const mode = process.argv[2];
const wanted = process.argv.slice(3);
const emit = (kind, path) => process.stdout.write(kind + "\t" + path + "\n");
const findEntry = (root, path) => {
  let node = root;
  for (const name of path.split("/")) {
    if (!node || !node.files || !node.files[name]) return null;
    node = node.files[name];
  }
  return node;
};
let fd = -1;
try {
  fd = fs.openSync(file, "r");
  const prefix = Buffer.alloc(16);
  if (fs.readSync(fd, prefix, 0, 16, 0) !== 16) {
    throw new Error("truncated header prefix");
  }
  const payloadSize = prefix.readUInt32LE(4);
  const headerStringLen = prefix.readUInt32LE(12);
  if (headerStringLen === 0 || payloadSize < headerStringLen + 4) {
    throw new Error("invalid ASAR header sizes");
  }
  const raw = Buffer.alloc(headerStringLen);
  if (fs.readSync(fd, raw, 0, headerStringLen, 16) !== headerStringLen) {
    throw new Error("truncated ASAR header");
  }
  const header = JSON.parse(raw.toString("utf8"));
  if (mode === "compile-cache") {
    const walk = (node, prefix) => {
      if (!node || typeof node !== "object" || !node.files) return;
      for (const [name, child] of Object.entries(node.files)) {
        const path = prefix ? prefix + "/" + name : name;
        if (path === "compile-cache" || path.startsWith("compile-cache/")) {
          emit("cache", path);
        }
        walk(child, path);
      }
    };
    walk(header, "");
  } else if (mode === "unpacked") {
    for (const path of wanted) {
      const node = findEntry(header, path);
      if (!node) emit("missing", path);
      else if (node.unpacked !== true) emit("packed", path);
    }
  } else {
    throw new Error("unknown inspection mode: " + mode);
  }
} catch (error) {
  console.error("Cannot inspect ASAR " + file + ": " + error.message);
  process.exitCode = 1;
} finally {
  if (fd >= 0) fs.closeSync(fd);
}
' "$asar_file" "$mode" "$@"
}

#
# @brief app.asarの中にcompile-cacheが残っていないかを記録する
# @param $1 app.asarのパス
# @note 上流のnupkgはV8のcompile-cacheを同梱している
#       ビルド環境のパスを含むキャッシュは配布先で使用できないため、
#       詰め直したasarに1エントリも残ってはいけない
#
assert_asar_no_compile_cache() {
	local asar_file="$1" inspection='' kind='' path=''
	local -a cache_paths=()
	if [[ ! -f $asar_file ]]; then
		fail "Cannot inspect ASAR for compile-cache, missing: $asar_file"
		return 0
	fi
	if ! inspection=$(_asar_inspect "$asar_file" compile-cache); then
		fail "Cannot inspect ASAR header: $asar_file"
		return 0
	fi
	while IFS=$'\t' read -r kind path; do
		if [[ $kind == cache && -n $path ]]; then
			cache_paths+=("$path")
		fi
	done <<< "$inspection"
	if (( ${#cache_paths[@]} == 0 )); then
		pass "ASAR has no compile-cache entries: $asar_file"
	else
		fail "ASAR contains compile-cache entries: ${cache_paths[*]}"
	fi
}

#
# @brief app.asarのヘッダで、期待するファイルがunpackedと記録されているかを見る
# @param $1 app.asarのパス
# @param $2- app.asar内のパス (存在し、unpackedであるべきもの)
# @note app.asar.unpackedに実体があるのみでは足りない
#       ヘッダがpackedのままだと、asar経由の読み込みと実体の所在が食い違う
#
assert_asar_unpacked_entries() {
	local asar_file="$1"
	shift
	local inspection='' kind='' path=''
	local -a missing=() packed=()
	if [[ ! -f $asar_file ]]; then
		fail "Cannot inspect ASAR unpacked entries, missing: $asar_file"
		return 0
	fi
	if ! inspection=$(_asar_inspect "$asar_file" unpacked "$@"); then
		fail "Cannot inspect ASAR header: $asar_file"
		return 0
	fi
	while IFS=$'\t' read -r kind path; do
		case $kind in
			missing) missing+=("$path") ;;
			packed) packed+=("$path") ;;
		esac
	done <<< "$inspection"
	if (( ${#missing[@]} > 0 || ${#packed[@]} > 0 )); then
		fail "ASAR unpacked check failed: missing=[${missing[*]}] not-unpacked=[${packed[*]}]"
	else
		pass "ASAR header marks expected files unpacked: $*"
	fi
}

#
# @brief ELFファイルのe_machineを数値で取り出す
# @param $1 調べるファイル
# @stdout e_machineの値 (x86_64なら62、aarch64なら183)
# @note ELF64のリトルエンディアンのみを対象にする
#       Electronとnode-ptyのLinux向けバイナリはどれもELF64のリトルエンディアン形式である
#
_elf_machine() {
	local file="$1"
	node -e '
const fs = require("fs");
const file = process.argv[1];
let fd = -1;
try {
  fd = fs.openSync(file, "r");
  const header = Buffer.alloc(20);
  if (fs.readSync(fd, header, 0, 20, 0) !== 20) {
    throw new Error("short ELF header");
  }
  if (header[0] !== 0x7f || header[1] !== 0x45
      || header[2] !== 0x4c || header[3] !== 0x46) {
    throw new Error("not an ELF file");
  }
  if (header[4] !== 2) throw new Error("not a 64-bit ELF file");
  if (header[5] !== 1) throw new Error("not a little-endian ELF file");
  process.stdout.write(String(header.readUInt16LE(18)));
} catch (error) {
  console.error("Cannot read ELF header " + file + ": " + error.message);
  process.exitCode = 1;
} finally {
  if (fd >= 0) fs.closeSync(fd);
}
' "$file"
}

#
# @brief アーキテクチャ名をamd64またはarm64に揃える
# @param $1 amd64、x86_64、arm64、aarch64のいずれか
# @stdout amd64またはarm64
#
_normalize_arch() {
	case "$1" in
		amd64 | x86_64) printf 'amd64\n' ;;
		arm64 | aarch64) printf 'arm64\n' ;;
		*) return 1 ;;
	esac
}

#
# @brief ELFのe_machineをamd64またはarm64に変換する
# @param $1 e_machineの数値
# @stdout amd64またはarm64
#
_elf_arch_name() {
	case "$1" in
		62) printf 'amd64\n' ;;
		183) printf 'arm64\n' ;;
		*) return 1 ;;
	esac
}

#
# @brief 検査対象のパッケージが向いているアーキテクチャを決める
# @param $1 app.asarを含むresourcesディレクトリ
# @stdout amd64またはarm64
# @note 同梱のElectronのELFヘッダから読み、
#       読めなければ実行中の機械で代用する
#
_target_arch() {
	local resources_dir="$1" arch='' machine=''
	if [[ -f "$resources_dir/../electron" ]]; then
		if machine=$(_elf_machine "$resources_dir/../electron"); then
			arch=$(_elf_arch_name "$machine") || arch=''
		fi
	fi
	if [[ -z $arch ]]; then
		arch=$(uname -m) || return 1
	fi
	_normalize_arch "$arch"
}

#
# @brief ELFファイルのアーキテクチャが期待どおりかを記録する
# @param $1 調べるファイル
# @param $2 期待するアーキテクチャ (amd64またはarm64)
#
assert_elf_arch() {
	local file="$1" expected="$2" want='' actual='' machine=''
	if ! want=$(_normalize_arch "$expected"); then
		fail "Unknown target architecture '$expected' for ELF check: $file"
		return 0
	fi
	if [[ ! -f $file ]]; then
		fail "ELF file missing: $file"
		return 0
	fi
	if ! machine=$(_elf_machine "$file"); then
		fail "Not a valid ELF64 little-endian binary: $file"
		return 0
	fi
	if ! actual=$(_elf_arch_name "$machine"); then
		fail "Unsupported ELF machine $machine: $file"
		return 0
	fi
	if [[ $actual == "$want" ]]; then
		pass "ELF architecture matches $want: $file"
	else
		fail "ELF architecture is $actual, expected $want: $file"
	fi
}

#
# @brief package.jsonの入口の連鎖とdesktopNameが保たれているかを見る
# @param $1 展開したapp.asarのルート
# @note mainはフレーム修正の入口を指し、originalMainに上流の入口が残る
#       desktopNameはSUSEが決めた値のどちらかでなければならない
#       ここが崩れると、起動しないかウィンドウクラスが重複する
#       frame-fix-entry.jsのrequireは、コメントや未実行の関数の中ではなく、
#       入れ子の外 (深さ0) で実行されるもののみを数える
#       行頭一致のみの走査では、複数行コメントや未実行の関数を
#       実行されたrequireと誤認するため
#
assert_package_chain() {
	local package_json="$1/package.json"
	local entry_js="$1/frame-fix-entry.js"
	local chain='' main='' original='' desktop=''
	local wrapper_pos=0 original_pos=0
	if [[ ! -f $package_json ]]; then
		fail "package.json missing from app.asar: $package_json"
		return 0
	fi
	if ! chain=$(node -e '
const fs = require("fs");
const pkg = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
process.stdout.write([pkg.main || "", pkg.originalMain || "", pkg.desktopName || ""].join("\t"));
' "$package_json"); then
		fail "Cannot read package.json from app.asar: $package_json"
		return 0
	fi
	IFS=$'\t' read -r main original desktop <<< "$chain"
	if [[ -f $entry_js ]]; then
		read -r wrapper_pos original_pos <<< "$(node -e '
const fs = require("fs");
const src = fs.readFileSync(process.argv[1], "utf8");
const wrapper = "./frame-fix-wrapper.js";
const original = "./" + process.argv[2];
const SQ = 39;
const DQ = 34;
const BT = 96;

let i = 0;
let depth = 0;
let wrapperPos = 0;
let originalPos = 0;

function triviaEnd(k) {
    while (k < src.length) {
        const ch = src[k];
        if (ch === " " || ch === "\t" || ch === "\r" || ch === "\n") {
            k++;
        } else if (ch === "/" && src[k + 1] === "/") {
            k += 2;
            while (k < src.length && src[k] !== "\n") k++;
        } else if (ch === "/" && src[k + 1] === "*") {
            k += 2;
            while (k < src.length && !(src[k] === "*" && src[k + 1] === "/")) k++;
            k = Math.min(k + 2, src.length);
        } else {
            break;
        }
    }
    return k;
}

function stringEnd(k) {
    const quote = src.charCodeAt(k);
    k++;
    while (k < src.length) {
        const ch = src.charCodeAt(k);
        if (ch === 92) {
            k += 2;
            continue;
        }
        if (ch === quote) return k + 1;
        k++;
    }
    return -1;
}

function stringValue(k, end) {
    const raw = src.slice(k + 1, end - 1);
    let out = "";
    for (let n = 0; n < raw.length; n++) {
        const ch = raw[n];
        if (ch !== "\\") {
            out += ch;
            continue;
        }
        const next = raw[++n];
        if (next === "n") out += "\n";
        else if (next === "t") out += "\t";
        else if (next === "r") out += "\r";
        else if (next === "u" && raw.length >= n + 5) {
            out += String.fromCharCode(parseInt(raw.slice(n + 1, n + 5), 16));
            n += 4;
        } else {
            out += next;
        }
    }
    return out;
}

function isBoundary(ch) {
    return ch === undefined || !/[A-Za-z0-9_$.]/.test(ch);
}

function requireMatch(at) {
    let k = triviaEnd(at + 7);
    if (src[k] !== "(") return null;
    k = triviaEnd(k + 1);
    const code = src.charCodeAt(k);
    if (code !== SQ && code !== DQ) return null;
    const end = stringEnd(k);
    if (end < 0) return null;
    const value = stringValue(k, end);
    const after = triviaEnd(end);
    if (src[after] !== ")") return null;
    return { value: value, end: after + 1 };
}

while (i < src.length) {
    const ch = src[i];
    if (ch === " " || ch === "\t" || ch === "\r" || ch === "\n") {
        i++;
        continue;
    }
    if (ch === "/" && src[i + 1] === "/") {
        i += 2;
        while (i < src.length && src[i] !== "\n") i++;
        continue;
    }
    if (ch === "/" && src[i + 1] === "*") {
        const close = src.indexOf("*/", i + 2);
        i = close < 0 ? src.length : close + 2;
        continue;
    }
    const code = src.charCodeAt(i);
    if (code === SQ || code === DQ || code === BT) {
        const end = stringEnd(i);
        i = end < 0 ? src.length : end;
        continue;
    }
    if (ch === "{" || ch === "(" || ch === "[") {
        depth++;
        i++;
        continue;
    }
    if (ch === "}" || ch === ")" || ch === "]") {
        depth--;
        i++;
        continue;
    }
    if (depth === 0 && src.startsWith("require", i)
        && isBoundary(src[i - 1])) {
        const match = requireMatch(i);
        if (match !== null) {
            if (match.value === wrapper && wrapperPos === 0) wrapperPos = i + 1;
            if (match.value === original && originalPos === 0) originalPos = i + 1;
            i = match.end;
            continue;
        }
        i += 7;
        continue;
    }
    i++;
}

console.log(wrapperPos + " " + originalPos);
' "$entry_js" "$original")"
	fi
	if [[ $main != 'frame-fix-entry.js' ]]; then
		fail "package.json main is '$main', expected frame-fix-entry.js"
	elif [[ $original != '.vite/build/launcher.js' ]]; then
		fail "package.json originalMain is '$original', expected .vite/build/launcher.js"
	elif [[ $desktop != 'claude-desktop.desktop' &&
		$desktop != 'io.github.presire.claude-desktop-suse.desktop' ]]; then
		fail "package.json desktopName is '$desktop', not a SUSE desktop name"
	elif [[ ! -f "$1/$original" ]]; then
		fail "originalMain file is missing from app.asar: $1/$original"
	elif (( wrapper_pos == 0 || original_pos == 0 )); then
		fail 'frame-fix-entry.js does not require the wrapper and originalMain at top level'
	elif (( wrapper_pos >= original_pos )); then
		fail 'frame-fix-entry.js requires originalMain before frame-fix-wrapper.js'
	else
		pass "package.json keeps frame-fix-entry.js -> $original and desktopName $desktop"
	fi
}

#
# @brief 隠しモジュールが無く、エラー報告と利用統計がLinuxで止まるかを確認する (D-009)
# @param $1 展開したapp.asarのルート
#
assert_no_hidden_reports() {
	local app_dir="$1" output
	local patch_dir="${BASH_SOURCE[0]%/*}/../scripts/patches"

	if output=$(
		# shellcheck source=scripts/patches/_common.sh
		source "$patch_dir/_common.sh"
		_check_umber_finch_absent "$app_dir" 2>&1
	); then
		pass 'app.asar has no Umber Finch module'
	else
		fail "Umber Finch check failed: $output"
	fi

	# 出荷物は適用済みのため、再実行すると両方の判定で「適用済み」になる
	if output=$(
		# shellcheck source=scripts/patches/_common.sh
		source "$patch_dir/_common.sh"
		# shellcheck source=scripts/patches/telemetry.sh
		source "$patch_dir/telemetry.sh"
		# shellcheck disable=SC2034 # patch_disable_telemetryが参照する
		main_js=$(_resolve_main_js "$app_dir/.vite/build/index.js" 2>&1) \
			|| { echo "$main_js"; exit 1; }
		project_root="$PWD" patch_disable_telemetry 2>&1
	) && [[ $(grep -c 'Linux guard already present' <<< "$output") -eq 2 ]]; then
		pass 'Error reports and usage statistics are off on Linux'
	else
		fail "Error reports or usage statistics are not off on Linux: $output"
	fi
}

#
# @brief Electronのresourcesディレクトリの中身が期待どおりかを一通り確認する
# @param $1 app.asarを含むresourcesディレクトリ
# @param $2 StartupWMClassを照合する.desktopファイル
# @note asarを展開できない場合は、何も読めないまま緑になるのを避けるためFAILにする
#
validate_app_contents() {
	local resources_dir="$1"
	local desktop_file="$2"

	assert_file_exists "$resources_dir/app.asar"
	assert_dir_exists "$resources_dir/app.asar.unpacked"

	# 展開しなくても見られるapp.asar.unpackedの中身から確認する
	assert_file_exists \
		"$resources_dir/app.asar.unpacked/node_modules/@ant/claude-native/index.js"
	assert_file_exists \
		"$resources_dir/app.asar.unpacked/cowork-vm-service.js"

	# app.asarのヘッダを直接読み、compile-cacheの残存、
	# unpackedの記録、node-ptyのELFアーキテクチャを確認する
	assert_asar_no_compile_cache "$resources_dir/app.asar"

	local unpacked_dir="$resources_dir/app.asar.unpacked"
	local -a unpacked_expected=(
		"node_modules/@ant/claude-native/index.js"
		"cowork-vm-service.js"
	)
	local -a pty_native=()
	local candidate=''
	for candidate in \
		"$unpacked_dir"/node_modules/node-pty/build/*/pty.node \
		"$unpacked_dir"/node_modules/node-pty/prebuilds/*/pty.node; do
		if [[ -f $candidate ]]; then
			pty_native+=("${candidate#"$unpacked_dir/"}")
		fi
	done
	if (( ${#pty_native[@]} == 0 )); then
		fail "node-pty pty.node is missing from $unpacked_dir"
	else
		unpacked_expected+=("${pty_native[@]}")
	fi
	for candidate in \
		resources/github-mcp/github-mcp-server.exe \
		resources/office365-mcp/msalruntime.dll \
		resources/office365-mcp/msalruntime_arm64.dll; do
		if [[ -f "$unpacked_dir/$candidate" ]]; then
			unpacked_expected+=("$candidate")
		fi
	done
	assert_asar_unpacked_entries "$resources_dir/app.asar" \
		"${unpacked_expected[@]}"

	local target_arch=''
	if target_arch=$(_target_arch "$resources_dir"); then
		for candidate in "${pty_native[@]}"; do
			assert_elf_arch "$unpacked_dir/$candidate" "$target_arch"
		done
	else
		fail "Cannot determine target architecture for the ELF check"
	fi

	# ここから先は展開したツリーを見るため、先にasarを解決して展開する
	# PATH上のasarは起動できるところまで確かめる
	# npmのグローバルに入れた4系はNode 22.12未満を受け付けないためである
	# フォールバックのnpxは@electron/asar@3に固定する
	# アーカイブの読み出しはメジャーが違っても同じで、
	# 3系はビルドが受け付けるどのNodeでも動く
	local extract_dir
	extract_dir=$(mktemp -d)

	local -a asar_cmd=()
	if command -v asar &>/dev/null \
		&& asar --version &>/dev/null; then
		asar_cmd=(asar)
	elif command -v npx &>/dev/null \
		&& npx --yes @electron/asar@3 --version &>/dev/null; then
		asar_cmd=(npx --yes @electron/asar@3)
	fi

	local extracted=false
	if (( ${#asar_cmd[@]} == 0 )); then
		fail "Could not resolve a runnable asar (asar or npx @electron/asar@3)"
	elif "${asar_cmd[@]}" extract "$resources_dir/app.asar" \
		"$extract_dir/app"; then
		pass "app.asar extracted with ${asar_cmd[*]}"
		extracted=true
	else
		fail "asar extract failed on $resources_dir/app.asar"
	fi

	if [[ $extracted == true ]]; then
		# 枠なしウィンドウ用のパッチが入れたファイルが残っているか
		assert_file_exists "$extract_dir/app/frame-fix-wrapper.js"

		# メインプロセスのコードが同梱されているか
		assert_file_exists "$extract_dir/app/.vite/build/index.js"

		# main、originalMain、desktopNameの連鎖と、
		# frame-fix-entry.jsがラッパーを読み込むことを確認する
		assert_package_chain "$extract_dir/app"

		assert_no_hidden_reports "$extract_dir/app"

		# StartupWMClassは、asarのdesktopNameから.desktopの拡張子を除いた値と一致する必要がある
		# ChromiumはStartupWMClassから実行時のウィンドウクラスを決める
		# ずれると#779が再発し、GNOMEやKDEでタスクバーのアイコンが
		# 重複したり汎用のアイコンになったりする
		local desktop_name wm_class
		desktop_name=$(sed -n \
			's/.*"desktopName": *"\([^"]*\)".*/\1/p' \
			"$extract_dir/app/package.json" | head -n 1)
		wm_class="${desktop_name%.desktop}"
		if [[ $desktop_name != *.desktop ]]; then
			fail "asar desktopName '$desktop_name' is missing or has no .desktop suffix"
		elif grep -qx "StartupWMClass=$wm_class" "$desktop_file"; then
			pass "StartupWMClass matches asar desktopName ($wm_class)"
		else
			fail "StartupWMClass in $desktop_file does not match asar desktopName-derived '$wm_class'"
		fi

		# トレイのアイコンがresourcesに入っているか
		local tray_count
		tray_count=$(find "$extract_dir/app/resources/" \
			-name 'Tray*' 2>/dev/null | wc -l)
		if [[ $tray_count -gt 0 ]]; then
			pass "Tray icons present ($tray_count files)"
		else
			fail "No tray icons found in app resources"
		fi
	fi

	rm -rf "$extract_dir"

	assert_no_pe_native_modules "$unpacked_dir"
}

#
# @brief [--doctor]が異常終了せずに終わるかを記録する
# @param $1 ランチャーまたは成果物のパス
# @note 診断の指摘で0以外になることがあるため、127未満なら合格にする
#
assert_doctor_runs() {
	local doctor_exit=0
	"$1" --doctor >/dev/null 2>&1 || doctor_exit=$?
	if [[ $doctor_exit -lt 127 ]]; then
		pass "--doctor runs without crashing (exit: $doctor_exit)"
	else
		fail "--doctor crashed (exit: $doctor_exit)"
	fi
}

#
# @brief ランチャーの[--version]が即座にバージョンを出して終わるかを確かめる
# @param $1 表示に使用するラベル
# @param $2 期待する出力の前半 (パッケージ名とバージョン)
# @param $3 パッケージ方針 (rpmならリリースの接尾辞を許す)
# @param $4- 実行するコマンドとその引数
# @note 期待する出力が空、または空白を含む場合はバージョンの部分が取れていないため、
#       比較せずにFAILにする
#       [--version]の経路は起動もログの切り替えもサンドボックスの処理も通らないため、
#       ディスプレイもD-Busも特権も要らない
#
run_version_flag_test() {
	local label="$1" expected="$2" policy="$3"
	shift 3
	if [[ -z $expected || $expected == *' ' ]]; then
		fail "$label --version: expected prefix '$expected' has no" \
			'version component (metadata query returned empty?)'
		return
	fi
	local out rc
	out=$("$@" --version 2>&1)
	rc=$?
	local matches=false
	if [[ $out == "$expected" ]]; then
		matches=true
	elif [[ $policy == rpm && $out == "$expected"-* ]]; then
		local suffix="${out#"$expected"-}"
		[[ $suffix =~ ^[0-9]+(\.[0-9]+)*$ ]] && matches=true
	fi
	if (( rc == 0 )) && [[ $matches == true ]]; then
		pass "$label --version prints '$out' (exit 0)"
	else
		fail "$label --version: rc=$rc output='$out'" \
			"(want prefix '$expected')"
	fi
}

# 途中で中断された時に、呼び出し側のtrapから起動を片付けられるよう状態を持つ
_smoke_launch_pid='' # 起動したランナーのPID
_smoke_group_pid=''  # 実際に片付ける対象のプロセスグループID
_smoke_cache_root='' # 実行ごとの隔離ディレクトリ (終了時に消す)
_smoke_xvfb_log=''   # Xvfbの出力を書き込んだファイル (終了時に消す)
_smoke_xvfb_pid=''
_replaced_ui_tmp=''
_replaced_ui_jobs=()

#
# @brief 置換済みUIの検査で起動したプロセスと一時領域を片付ける
#
_replaced_ui_cleanup() {
	local pid
	for pid in "${_replaced_ui_jobs[@]}"; do
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
	done
	_replaced_ui_jobs=()
	[[ -z $_replaced_ui_tmp ]] || rm -rf "$_replaced_ui_tmp"
	_replaced_ui_tmp=''
}

#
# @brief 導入済みRPMのランチャーで置換済みUIのみが終了するか確かめる
# @param $1 分離された使い捨てユーザー
#
run_replaced_ui_cleanup_test() {
	local run_as="$1" launcher='/usr/bin/claude-desktop'
	local lib_dir='/usr/lib/claude-desktop'
	local electron="$lib_dir/node_modules/electron/dist/electron"
	if [[ -z $run_as || ! -x $launcher || ! -x $electron || ! -r $lib_dir/launcher-common.sh ]] \
		|| ! command -v runuser &>/dev/null; then
		skip 'rpm replaced UI cleanup (installed RPM or isolated user unavailable)'
		return
	fi
	local wm_class tmp stale other pid deadline exe status=0
	wm_class=$(grep -oP "^readonly WM_CLASS='\K[^']+" "$lib_dir/launcher-common.sh")
	if [[ -z $wm_class ]]; then
		fail 'rpm replaced UI cleanup: installed WM_CLASS not found'
		return
	fi
	tmp=$(mktemp -d) || { fail 'rpm replaced UI cleanup: mktemp failed'; return; }
	_replaced_ui_tmp="$tmp"
	if ! chown "$run_as" "$tmp" || ! runuser -u "$run_as" -- mkdir -p \
		"$tmp/claude-desktop" "$tmp/other"; then
		fail 'rpm replaced UI cleanup: fixture directory setup failed'
		_replaced_ui_cleanup
		return
	fi
	for exe in "$tmp/claude-desktop/electron" "$tmp/other/electron"; do
		if ! cp /bin/bash "$exe" || ! cp /bin/bash "$exe.new" \
			|| ! mkfifo "$exe.fifo"; then
			fail 'rpm replaced UI cleanup: fixture copy failed'
			_replaced_ui_cleanup
			return
		fi
		# 子シェルが引数を展開し、PID記録後はFIFOで待機する
		# shellcheck disable=SC2016
		runuser -u "$run_as" -- "$exe" -c \
			'printf "%s\n" "$$" > "$1.pid"; read -r _ < "$1.fifo"' \
			fixture "$exe" "--class=$wm_class" >/dev/null 2>&1 &
		_replaced_ui_jobs+=("$!")
		deadline=$((SECONDS + 5))
		while [[ ! -s $exe.pid ]] && (( SECONDS < deadline )); do :; done
		if [[ ! -s $exe.pid ]] || ! mv -f "$exe.new" "$exe"; then
			fail 'rpm replaced UI cleanup: fixture did not start or replace'
			_replaced_ui_cleanup
			return
		fi
		pid=$(<"$exe.pid")
		if ! runuser -u "$run_as" -- readlink "/proc/$pid/exe" | grep -q ' (deleted)$'; then
			fail 'rpm replaced UI cleanup: executable is not marked deleted'
			_replaced_ui_cleanup
			return
		fi
	done
	stale=$(<"$tmp/claude-desktop/electron.pid")
	other=$(<"$tmp/other/electron.pid")
	runuser -u "$run_as" -- env -u DISPLAY -u WAYLAND_DISPLAY \
		"HOME=$tmp" "XDG_CONFIG_HOME=$tmp/config" "XDG_CACHE_HOME=$tmp/cache" \
		"XDG_DATA_HOME=$tmp/data" "XDG_STATE_HOME=$tmp/state" "$launcher" \
		>/dev/null 2>&1 || status=$?
	deadline=$((SECONDS + 5))
	while kill -0 "$stale" 2>/dev/null && (( SECONDS < deadline )); do :; done
	if ! kill -0 "$stale" 2>/dev/null && kill -0 "$other" 2>/dev/null \
		&& grep -qF 'Killed replaced Claude Desktop UI' "$tmp/cache/claude-desktop-suse/launcher.log"; then
		pass "rpm replaced UI cleanup: replaced process reaped, unrelated process spared (launcher exit $status)"
	else
		fail "rpm replaced UI cleanup: unexpected process state or missing log (launcher exit $status)"
	fi
	_replaced_ui_cleanup
}

#
# @brief 起動したプロセスを強制的に止め、実行ごとの一時ファイルを消す
# @global _smoke_launch_pid、_smoke_group_pid、_smoke_xvfb_pid (空に戻す)
# @global _smoke_cache_root、_smoke_xvfb_log (空に戻す)
# @note runuserで別ユーザーに落とした場合は、
#       ランナー自身とそのプロセスグループが別物になるため、両方を止める
#
_launch_smoke_cleanup() {
	if [[ -n $_smoke_launch_pid ]]; then
		kill -KILL -- "-$_smoke_launch_pid" 2>/dev/null
	fi
	if [[ -n $_smoke_group_pid && $_smoke_group_pid != "$_smoke_launch_pid" ]]; then
		kill -KILL -- "-$_smoke_group_pid" 2>/dev/null
	fi
	if [[ -n $_smoke_launch_pid ]]; then
		wait "$_smoke_launch_pid" 2>/dev/null || true
	fi
	if [[ -n $_smoke_xvfb_pid ]]; then
		kill -TERM "$_smoke_xvfb_pid" 2>/dev/null || true
		wait "$_smoke_xvfb_pid" 2>/dev/null || true
	fi
	[[ -n $_smoke_cache_root ]] && rm -rf "$_smoke_cache_root"
	[[ -n $_smoke_xvfb_log ]] && rm -rf "$_smoke_xvfb_log"
	_smoke_launch_pid=''
	_smoke_group_pid=''
	_smoke_xvfb_pid=''
	_smoke_cache_root=''
	_smoke_xvfb_log=''
}

#
# @brief ログにサンドボックス初期化の拒否を示す痕跡があるか調べる
# @param $* 調べるログファイル
# @return 0: 痕跡がある、1: ない
# @note コンテナがuser名前空間やPID名前空間の作成を禁じている場合、
#       Chromiumは拒否の理由をログに残して失敗する
#       環境の制約を実装の不具合と混同しないために使用する
#
_smoke_sandbox_denied() {
	local log
	for log in "$@"; do
		[[ -f $log ]] || continue
		grep -qE 'Failed to move to new namespace|zygote_host_impl_linux' \
			"$log" && return 0
		grep -q 'Operation not permitted' "$log" \
			&& grep -q 'namespace' "$log" && return 0
	done
	return 1
}

#
# @brief パッケージ済みのアプリをXvfbとD-Busの下で起動し、起動できるかを確かめる
# @param $1 表示に使用するラベル
# @param $2 実行ユーザーを落とす先 (空ならそのまま実行する)
# @param $3 成果物の.desktopファイル
# @param $4- 実行するコマンドとその引数
# @note 判定は、ランチャーがElectronをexecする直前に書き込むExecuting:の行を待機し、
#       その後、猶予の時間のみプロセスグループが生き残ることで行う
#       SUSE向けに、HOMEと4つのXDG (CONFIG、CACHE、DATA、STATE) を
#       実行ごとの一時ディレクトリへ分離し、
#       ログはclaude-desktop-suseの名前空間に置く
#       Xvfb、dbus-run-session、setsidがない場合はSKIPにする
#
run_launch_smoke_test() {
	local label="$1" run_as="$2" desktop_file="$3"
	shift 3

	local skip="Skipping launch smoke test for $label"
	local -a missing_tools=()
	local tool
	for tool in Xvfb dbus-run-session setsid; do
		command -v "$tool" &>/dev/null || missing_tools+=("$tool")
	done
	if (( ${#missing_tools[@]} > 0 )); then
		skip "$skip (missing: ${missing_tools[*]})"
		return
	fi
	if [[ -n $run_as ]] && ! command -v runuser &>/dev/null; then
		skip "$skip (runuser missing)"
		return
	fi

	local cache_root xvfb_log launcher_log
	cache_root=$(mktemp -d)
	xvfb_log=$(mktemp)
	local pgid_file="$cache_root/launch.pgid"
	launcher_log="$cache_root/claude-desktop-suse/launcher.log"
	_smoke_cache_root="$cache_root"
	_smoke_xvfb_log="$xvfb_log"
	local display_file="$cache_root/display" display_num='' display=''
	local -a xvfb_args=(-displayfd 3 -screen 0 1280x720x24 -nolisten tcp)
	[[ -n $run_as ]] && xvfb_args+=(-ac)
	Xvfb "${xvfb_args[@]}" 3>"$display_file" >"$xvfb_log" 2>&1 &
	_smoke_xvfb_pid=$!
	local display_deadline=$((SECONDS + 30))
	while ((SECONDS < display_deadline)); do
		if IFS= read -r display_num <"$display_file" && [[ $display_num =~ ^[0-9]+$ ]]; then
			display=":$display_num"
			break
		fi
		kill -0 "$_smoke_xvfb_pid" 2>/dev/null || break
		sleep 0.2
	done
	if [[ -z $display ]]; then
		fail "$label: Xvfb did not report a display"
		_launch_smoke_cleanup
		return
	fi

	local -a runner=(setsid)
	if [[ -n $run_as ]]; then
		if ! chown "$run_as" "$cache_root"; then
			skip "$skip (cannot transfer smoke root ownership)"
			_launch_smoke_cleanup
			return
		fi
		# shellcheck disable=SC2016  # 意図どおり: $$ $1 $@ は内側のbash -cで展開させる
		runner+=(runuser -u "$run_as" -- setsid bash -c
			'printf "%s\\n" "$$" > "$1"; shift; exec "$@"'
			smoke-runner "$pgid_file")
	fi
	# 4つのXDGとHOMEをcache_rootの下に閉じ込める
	# ランチャーのログをテストが所有でき、実ユーザーの状態には触れない
	runner+=(env -u WAYLAND_DISPLAY -u CLAUDE_USE_WAYLAND
		"HOME=$cache_root"
		"XDG_CONFIG_HOME=$cache_root/config"
		"XDG_CACHE_HOME=$cache_root"
		"XDG_DATA_HOME=$cache_root/share"
		"XDG_STATE_HOME=$cache_root/state"
		"DISPLAY=$display"
		dbus-run-session -- "$@")

	"${runner[@]}" >"$xvfb_log" 2>&1 &
	_smoke_launch_pid=$!
	_smoke_group_pid="$_smoke_launch_pid"
	if [[ -n $run_as ]]; then
		# 外側のPIDと、runuserの内側で作成されるプロセスグループIDは別物である
		# 内側から書き出してもらい、確かめてから片付けの対象にする
		local pgid_deadline=$((SECONDS + 5))
		while ((SECONDS < pgid_deadline)) && [[ ! -s $pgid_file ]]; do
			sleep 0.1
		done
		if [[ -s $pgid_file ]]; then
			local candidate_group_pid run_as_uid
			read -r candidate_group_pid <"$pgid_file"
			run_as_uid=$(id -u "$run_as" 2>/dev/null) || run_as_uid=''
			if [[ $candidate_group_pid =~ ^[1-9][0-9]*$ \
				&& -n $run_as_uid \
				&& $(stat -c '%u' "/proc/$candidate_group_pid" \
					2>/dev/null) == "$run_as_uid" ]]; then
				_smoke_group_pid="$candidate_group_pid"
			fi
		fi
		if [[ $_smoke_group_pid == "$_smoke_launch_pid" ]]; then
			skip "$skip (inner runuser process group could not be verified)"
			_launch_smoke_cleanup
			return
		fi
	fi
	local smoke_pid="$_smoke_group_pid"

	local readiness_marker='Executing: ' # ブート完了を示すランチャーのログ行
	local readiness_timeout=30 grace=8 deadline saw_marker=0
	deadline=$((SECONDS + readiness_timeout))
	while ((SECONDS < deadline)); do
		if [[ -f $launcher_log ]] \
			&& grep -qF "$readiness_marker" "$launcher_log"; then
			saw_marker=1
			break
		fi
		kill -0 "$smoke_pid" 2>/dev/null || break
		sleep 0.5
	done

	# 起動直後に落ちていないか、猶予の間のみ様子を見る
	if ((saw_marker == 1)); then
		deadline=$((SECONDS + grace))
		while ((SECONDS < deadline)); do
			if [[ -f $launcher_log ]] && grep -qF \
				'Electron exited with code:' "$launcher_log"; then
				saw_marker=0
				break
			fi
			if ! kill -0 "$smoke_pid" 2>/dev/null; then
				saw_marker=0
				break
			fi
			sleep 0.5
		done
	fi

	if ((saw_marker == 1)); then
		pass "$label reached ready state under Xvfb"
		if ! command -v xdotool &>/dev/null; then
			skip "$label: window probe (xdotool missing)"
		else
			local wm_class pattern window_found=0 probe_deadline=$((SECONDS + 20))
			wm_class=$(sed -n 's/^StartupWMClass=//p' "$desktop_file")
			pattern=$(sed -E 's/[][^$.|?*+(){}\]/\\&/g' <<<"$wm_class")
			while [[ -n $wm_class ]] && ((SECONDS < probe_deadline)); do
				if DISPLAY="$display" xdotool search --onlyvisible --class "^$pattern$" &>/dev/null; then
					window_found=1
					break
				fi
				kill -0 "$smoke_pid" 2>/dev/null || break
				kill -0 "$_smoke_xvfb_pid" 2>/dev/null || break
				sleep 0.5
			done
			if ((window_found)); then
				pass "$label mapped an X11 window of class '$wm_class'"
			else
				fail "$label: no mapped X11 window of class '$wm_class' on $display"
			fi
		fi
	else
		local detail exit_code
		if kill -0 "$smoke_pid" 2>/dev/null; then
			detail="$label did not reach ready state within"
			detail+=" ${readiness_timeout}s"
		else
			wait "$_smoke_launch_pid" 2>/dev/null
			exit_code=$?
			detail="$label exited before reaching ready state"
			detail+=" (exit: $exit_code)"
		fi
		if [[ -f $launcher_log ]]; then
			echo '--- launcher.log (last 40 lines) ---' >&2
			tail -40 "$launcher_log" >&2
			echo '------------------------------------' >&2
		fi
		if [[ -s $xvfb_log ]]; then
			echo '--- launch stderr (last 20 lines) ---' >&2
			tail -20 "$xvfb_log" >&2
			echo '---------------------------------------' >&2
		fi
		if _smoke_sandbox_denied "$launcher_log" "$xvfb_log"; then
			skip "$label: Chromium sandbox cannot initialize in this container (namespace creation denied by seccomp/userns policy)"
		else
			fail "$detail"
		fi
	fi

	kill -TERM -- "-$_smoke_launch_pid" 2>/dev/null || true
	if [[ -n $_smoke_group_pid && $_smoke_group_pid != "$_smoke_launch_pid" ]]; then
		kill -TERM -- "-$_smoke_group_pid" 2>/dev/null || true
	fi
	sleep 1
	_launch_smoke_cleanup
}

#
# @brief 検査結果の内訳を表示し、失敗があれば終了コード1で終わる
# @global _pass_count、_fail_count、_skip_count (参照のみ)
# @note CIではARTIFACT_FAIL_ON_SKIP=1を設定する
#       ツールやデバイスが足りずにSKIPになった検査が残ったまま、
#       ジョブが緑になるのを防ぐため
#
print_summary() {
	echo
	echo '================================'
	printf 'Results: %d passed, %d failed\n' "$_pass_count" "$_fail_count"
	printf 'Skipped: %d\n' "$_skip_count"
	echo '================================'
	if [[ $_fail_count -gt 0 ]]; then
		exit 1
	fi
	if [[ ${ARTIFACT_FAIL_ON_SKIP:-0} == '1' && $_skip_count -gt 0 ]]; then
		printf '[FAIL] %d check(s) skipped and ARTIFACT_FAIL_ON_SKIP=1\n' \
			"$_skip_count" >&2
		exit 1
	fi
}
