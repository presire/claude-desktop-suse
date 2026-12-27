#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031 # Batsはテストごとにサブシェルで実行する
#
# @file claude-native-stub.bats
# @brief Linux向けスタブがWindowsのものと同じ呼び出し方に応答する様子を確認する
#
# Windowsのバンドルは、クラウド同期フォルダの検索 (レジストリ) や安全なファイル操作の
# 封じ込め (openRootDirと*Beneath) 、OS証明書の取得のために@ant/claude-nativeを呼び出す
# ここではバンドルが使用するのと同じ形でスタブを呼び出し、戻り値とエラーの種類を確かめる
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"          # このテストファイルがあるディレクトリ
STUB_JS="$SCRIPT_DIR/../scripts/claude-native-stub.js"                 # 検証対象のLinux向けスタブ

#
# @brief テスト用の一時ディレクトリを用意し、スタブのパスと合わせて環境変数へ出す
# @global TEST_TMP ファイル操作の検証に使用する一時ディレクトリ (本関数で設定する)
# @global STUB_JS 検証対象のスタブ (nodeの子プロセスからも参照できるようexportする)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export HOME="$TEST_TMP/home"
	export XDG_CONFIG_HOME="$TEST_TMP/xdg-config"
	export XDG_CACHE_HOME="$TEST_TMP/xdg-cache"
	export XDG_DATA_HOME="$TEST_TMP/xdg-data"
	export XDG_STATE_HOME="$TEST_TMP/xdg-state"
	export XDG_RUNTIME_DIR="$TEST_TMP/xdg-runtime"
	mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" \
		"$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR"
	export TEST_TMP STUB_JS
}

#
# @brief テスト用の一時ディレクトリを削除する
# @global TEST_TMP 削除する一時ディレクトリ (参照のみ)
# @note setupが途中で失敗してTEST_TMPが未定義でも失敗しないよう、存在を確認してから削除する
#
teardown() {
	if [[ -n ${TEST_TMP:-} && -d $TEST_TMP ]]; then
		rm -rf "$TEST_TMP"
	fi
}

@test "native stub: 20.3155.1 methods and registry enumerators answer safely" {
	run node -e '
		const n = require(process.env.STUB_JS);
		const found = [];
		for (const hive of ["HKCU", "HKLM"])
			for (const key of n.enumRegistrySubkeys(hive, "SOFTWARE\\SyncEngines\\Providers"))
				for (const v of n.enumRegistryValues(hive, key)) found.push(v.data);
		(async () => {
			const values = await n.enumRegistryValuesAsync("HKCU", "Control Panel\\Accessibility");
			console.log(JSON.stringify([found, values, n.lockScreen(), n.isSpeakerMuted(),
				n.watchPlayingSound(() => {}) === undefined, n.getDisplayUuid(1) === undefined]));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == '[[],[],false,null,true,true]' ]]
}

@test "native stub: safe-fs round trip and refuses symlinks and parent escapes with CODE: errors" {
	mkdir -p "$TEST_TMP/roundtrip" "$TEST_TMP/root/real" "$TEST_TMP/outside"
	ln -s ../outside "$TEST_TMP/root/dirlink"
	ln -s ../outside/secret "$TEST_TMP/root/leaflink"
	printf 'x' > "$TEST_TMP/outside/secret"
	run node -e '
		const fs = require("fs");
		const c = fs.constants;
		const n = require(process.env.STUB_JS);
		(async () => {
			const top = process.env.TEST_TMP + "/roundtrip";
			const root = await n.openRootDir(top);
			await n.mkdirBeneath(root, ["state"], 0o700);
			const fd = await n.openBeneath(root, ["state", "w.json.tmp"],
				c.O_WRONLY | c.O_CREAT | c.O_EXCL, 0o600);
			fs.writeSync(fd, "{}");
			fs.closeSync(fd);
			await n.renameBeneath(root, ["state", "w.json.tmp"], ["state", "w.json"]);
			// fileOnlyの場合、通常のファイル以外は移動しない
			const fileOnly = await n.renameBeneath(root, ["state"], ["moved"], true)
				.catch((e) => e.code);
			const st = await n.statBeneath(root, ["state", "w.json"]);
			const dir = await n.openBeneath(root, ["state"], c.O_RDONLY | c.O_DIRECTORY, 0);
			const dirIsDir = fs.fstatSync(dir).isDirectory();
			fs.closeSync(dir);
			const body = fs.readFileSync(top + "/state/w.json", "utf8");
			await n.unlinkBeneath(root, ["state", "w.json"]);
			await n.rmdirBeneath(root, ["state"]);
			fs.closeSync(root);
			console.log(["roundtrip", fileOnly, typeof root, st.size, dirIsDir, body,
				fs.existsSync(top + "/state")].join(","));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'roundtrip,EFTYPE,number,2,true,{},false' ]]

	run node -e '
		const c = require("fs").constants;
		const n = require(process.env.STUB_JS);
		const code = (e) => /^([A-Z]{3,12}): /.exec(String(e.message))?.[1];
		(async () => {
			const root = await n.openRootDir(process.env.TEST_TMP + "/root");
			const out = [];
			for (const segs of [["dirlink", "secret"], ["leaflink"], ["..", "outside"], ["real", ""]]) {
				try {
					await n.openBeneath(root, segs, c.O_RDONLY, 0);
					out.push("opened");
				} catch (e) {
					out.push(code(e) === e.code ? e.code : "bad-message");
				}
			}
			console.log(out.join(","));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'ENOTDIR,ELOOP,EXDEV,EINVAL' ]]
}

@test "native stub: symlinkBeneath creates valid links and refuses symlinked parents, escapes and existing entries" {
	mkdir -p "$TEST_TMP/root/real/sub" "$TEST_TMP/root/packages/a" \
		"$TEST_TMP/root/app/node_modules/@s" "$TEST_TMP/outside"
	ln -s ../outside "$TEST_TMP/root/dirlink"
	printf 'x' > "$TEST_TMP/root/real/file"
	printf 'a' > "$TEST_TMP/root/packages/a/name"
	run node -e '
		const fs = require("fs");
		const n = require(process.env.STUB_JS);
		const code = (e) => /^([A-Z]{3,12}): /.exec(String(e.message))?.[1];
		(async () => {
			const top = process.env.TEST_TMP + "/root";
			const root = await n.openRootDir(top);
			for (const [segs, target] of [
				[["app", "node_modules", "a"], "../../packages/a"],
				[["app", "node_modules", "@s", "a"], "../../../packages/a"],
				[["app", "node_modules", "top"], "../.."],
				[["app", "here"], "./node_modules"],
			]) {
				await n.symlinkBeneath(root, [...segs], target);
				const link = [top, ...segs].join("/");
				if (fs.readlinkSync(link) !== target || !fs.statSync(link).isDirectory()) {
					throw new Error("valid link failed: " + link);
				}
			}
			if (fs.readFileSync(top + "/app/node_modules/a/name", "utf8") !== "a") {
				throw new Error("valid link target unreadable");
			}
			const out = [];
			for (const [segs, target] of [
				[["dirlink", "new"], "x"],
				[["real", "..", "new"], "x"],
				[["..", "new"], "x"],
				[["real", "new"], process.env.TEST_TMP + "/outside"],
				[["real", "new"], "../../outside"],
				[["real", "new"], "sub/../../../outside"],
				[["new"], ".."],
				[["real", "new"], ""],
				[["real", "new"], undefined],
				[["real", "file"], "sub"],
				[["real", "sub"], "file"],
				[["dirlink"], "real"],
			]) {
				try {
					await n.symlinkBeneath(root, segs, target);
					out.push("linked");
				} catch (e) {
					out.push(code(e) === e.code ? e.code : "bad-message");
				}
			}
			console.log(out.join(",") + "|valid");
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'ENOTDIR,EXDEV,EXDEV,EXDEV,EXDEV,EXDEV,EXDEV,EINVAL,EINVAL,EEXIST,EEXIST,EEXIST|valid' ]]
	# 拒否された呼び出しは何も作成せず、既存の項目も置き換えない
	[[ -z $(find "$TEST_TMP/outside" -mindepth 1) ]]
	[[ ! -e $TEST_TMP/new && ! -L $TEST_TMP/root/real/new && ! -L $TEST_TMP/root/new ]]
	[[ $(< "$TEST_TMP/root/real/file") == 'x' && ! -L $TEST_TMP/root/real/file ]]
	[[ -d $TEST_TMP/root/real/sub && ! -L $TEST_TMP/root/real/sub ]]
	[[ $(readlink "$TEST_TMP/root/dirlink") == '../outside' ]]
}

@test "native stub: verifyLeafBeneath accepts the opened file and refuses a changed or shared name" {
	mkdir -p "$TEST_TMP/root/d"
	run node -e '
		const fs = require("fs");
		const n = require(process.env.STUB_JS);
		(async () => {
			const top = process.env.TEST_TMP + "/root";
			const root = await n.openRootDir(top);
			const out = [];
			const steps = {
				same: () => {},
				deleted: (p) => fs.unlinkSync(p),
				moved: (p) => fs.renameSync(p, p + ".old"),
				replaced: (p) => { fs.renameSync(p, p + ".old"); fs.writeFileSync(p, "new"); },
				symlinked: (p) => { fs.renameSync(p, p + ".old"); fs.symlinkSync(p + ".old", p); },
				shared: (p) => fs.linkSync(p, p + ".2"),
			};
			for (const [name, change] of Object.entries(steps)) {
				const segs = ["d", name];
				fs.writeFileSync([top, ...segs].join("/"), "x");
				const fd = await n.openBeneath(root, segs, fs.constants.O_RDONLY);
				change([top, ...segs].join("/"));
				out.push(await n.verifyLeafBeneath(root, segs, fd).then(() => "ok", (e) => e.message));
				fs.closeSync(fd);
			}
			console.log(out.join("|"));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'ok|ok|EMLINK: name-gone|EMLINK: name-other|EMLINK: name-not-regular|EMLINK: handle-links:2' ]]
}

@test "native stub: renameBeneathOntoFreeName and linkBeneath never replace an entry" {
	mkdir -p "$TEST_TMP/root/dir/sub" "$TEST_TMP/root/empty" "$TEST_TMP/outside"
	printf 'a' > "$TEST_TMP/root/a"
	printf 'b' > "$TEST_TMP/root/b"
	ln -s ../outside "$TEST_TMP/root/out"
	run node -e '
		const n = require(process.env.STUB_JS);
		(async () => {
			const root = await n.openRootDir(process.env.TEST_TMP + "/root");
			const out = [];
			for (const [fn, from, to] of [
				["renameBeneathOntoFreeName", ["a"], ["b"]],
				["renameBeneathOntoFreeName", ["dir"], ["empty"]],
				["renameBeneathOntoFreeName", ["a"], ["out", "a"]],
				["renameBeneathOntoFreeName", ["gone"], ["new"]],
				["linkBeneath", ["a"], ["b"]],
				["linkBeneath", ["a"], ["out", "a"]],
				["renameBeneathOntoFreeName", ["a"], ["a2"]],
				["renameBeneathOntoFreeName", ["dir"], ["dir2"]],
				["linkBeneath", ["b"], ["b2"]],
			]) out.push(await n[fn](root, from, to).then(() => "ok", (e) => e.code));
			console.log(out.join(","));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'EEXIST,EEXIST,ENOTDIR,ENOENT,EEXIST,ENOTDIR,ok,ok,ok' ]]
	[[ $(< "$TEST_TMP/root/a2") == 'a' && ! -e $TEST_TMP/root/a ]]
	[[ -d $TEST_TMP/root/dir2/sub && ! -e $TEST_TMP/root/dir ]]
	[[ $TEST_TMP/root/b -ef $TEST_TMP/root/b2 && $(< "$TEST_TMP/root/b") == 'b' ]]
	[[ -z $(find "$TEST_TMP/outside" -mindepth 1) ]]
}

@test "native stub: readTrustedRoots returns the OS certificates as DER buffers" {
	run node -e '
		const { X509Certificate } = require("crypto");
		const tls = require("tls");
		const pem = tls.rootCertificates.slice(0, 2);
		tls.getCACertificates = (type) => (type === "system" ? pem : []);
		const n = require(process.env.STUB_JS);
		(async () => {
			const roots = await n.readTrustedRoots();
			console.log(roots.length, roots.every((der, i) => Buffer.isBuffer(der) &&
				new X509Certificate(der).fingerprint256 === new X509Certificate(pem[i]).fingerprint256));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == '2 true' ]]
}

@test "native stub: links cannot leave the root through an existing link or another depth" {
	mkdir -p "$TEST_TMP/root/sub/deep" "$TEST_TMP/outside"
	ln -s ../outside "$TEST_TMP/root/out"
	ln -s sub "$TEST_TMP/root/in"
	ln -s loop "$TEST_TMP/root/loop"
	ln -s ../../outside "$TEST_TMP/root/sub/deep/rel"
	run node -e '
		const n = require(process.env.STUB_JS);
		(async () => {
			const root = await n.openRootDir(process.env.TEST_TMP + "/root");
			const out = [];
			for (const [segs, target] of [
				[["via"], "out/secret"], [["via"], "in/../out"], [["via"], "loop/x"],
				[["ok1"], "in/deep"], [["ok2"], "sub/not-yet/file"],
			]) out.push(await n.symlinkBeneath(root, segs, target).then(() => "ok", (e) => e.code));
			out.push(await n.linkBeneath(root, ["sub", "deep", "rel"], ["rel"]).then(() => "ok", (e) => e.code));
			console.log(out.join(","));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'EXDEV,EXDEV,ELOOP,ok,ok,ELOOP' ]]
	[[ ! -L $TEST_TMP/root/via && ! -L $TEST_TMP/root/rel ]]
}

@test "native stub: renameBeneathOntoFreeName keeps an entry that appears during the call" {
	# 移動元を調べた直後に、別の処理が移動先を作成した状態にする
	# ハードリンクを使用できないファイルシステムはlinkの失敗で再現する
	run node -e '
		const fs = require("fs");
		const fsp = fs.promises;
		const top = process.env.TEST_TMP + "/root";
		const lstat = fsp.lstat;
		let race = null;
		fsp.lstat = async (p, o) => {
			const st = await lstat(p, o).catch((e) => e);
			if (race) { const r = race; race = null; r(); }
			if (st instanceof Error) throw st;
			return st;
		};
		const link = fsp.link;
		let noLinks = false;
		fsp.link = async (...a) => {
			if (noLinks) throw Object.assign(new Error("EPERM"), { code: "EPERM" });
			return link(...a);
		};
		const n = require(process.env.STUB_JS);
		(async () => {
			fs.mkdirSync(top + "/dir", { recursive: true });
			fs.writeFileSync(top + "/dir/x", "x");
			fs.writeFileSync(top + "/file", "f");
			const root = await n.openRootDir(top);
			const move = (a, b) => n.renameBeneathOntoFreeName(root, [a], [b])
				.then(() => "ok", (e) => e.code);
			const out = [];
			race = () => fs.mkdirSync(top + "/newdir");
			out.push(await move("dir", "newdir"), fs.readdirSync(top + "/newdir").length);
			noLinks = true;
			race = () => fs.writeFileSync(top + "/newfile", "other");
			out.push(await move("file", "newfile"), fs.readFileSync(top + "/newfile", "utf8"));
			out.push(await move("file", "free"), fs.readFileSync(top + "/free", "utf8"));
			out.push(await move("dir", "freedir"), fs.readdirSync(top + "/freedir").length);
			out.push(await move("gone", "never"), fs.existsSync(top + "/never"));
			console.log(out.join(","));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'EEXIST,0,EEXIST,other,ok,f,ok,1,ENOENT,false' ]]
}

@test "native stub: readdirBeneath and lstatBeneath answer the safe-fs callers without following symlinks" {
	mkdir -p "$TEST_TMP/root/d/sub" "$TEST_TMP/outside"
	printf 'abc' > "$TEST_TMP/root/d/file"
	printf 'x' > "$TEST_TMP/outside/secret"
	ln -s ../../outside "$TEST_TMP/root/d/link"
	run node -e '
		const fs = require("fs");
		const n = require(process.env.STUB_JS);
		const code = (p) => p.then(() => "ok", (e) => e.code);
		(async () => {
			const top = process.env.TEST_TMP + "/root";
			const root = await n.openRootDir(top);
			const kind = (e) => e.name + ":" + [e.isDirectory, e.isFile, e.isSymbolicLink].map(Number).join("");
			const all = await n.readdirBeneath(root, ["d"]);
			const cut = await n.readdirBeneath(root, ["d"], 2);
			const top1 = await n.readdirBeneath(root, [], 1);
			console.log(all.entries.map(kind).sort().join(","), all.truncated,
				cut.entries.length, cut.truncated, top1.entries.map(kind).join(), top1.truncated);

			// lstatBeneathはNodeのlstatと同じ値を、秒とナノ秒に分けて返す
			for (const segs of [[], ["d", "file"], ["d", "link"]]) {
				const got = await n.lstatBeneath(root, segs);
				const want = fs.lstatSync([top, ...segs].join("/"), { bigint: true });
				const same = ["dev", "ino", "mode", "nlink", "uid", "gid", "rdev", "size", "blksize", "blocks"]
					.every((k) => got[k] === Number(want[k]));
				const times = ["atime", "mtime", "ctime", "birthtime"].every((k) =>
					BigInt(got[k + "Sec"]) * 1000000000n + BigInt(got[k + "Nsec"]) === want[k + "Ns"]);
				console.log(segs.join("/") || ".", same, times);
			}

			console.log([
				await code(n.readdirBeneath(root, ["d", "link"])),
				await code(n.readdirBeneath(root, ["d", "file"])),
				await code(n.readdirBeneath(root, ["d", "link", "x"])),
				await code(n.lstatBeneath(root, ["d", "link", "secret"])),
				await code(n.lstatBeneath(root, ["..", "outside"])),
				await code(n.lstatBeneath(root, ["d", "gone"])),
			].join(","));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]] || { echo "$output"; return 1; }
	[[ ${lines[0]} == 'file:010,link:001,sub:100 false 2 true d:100 false' ]] \
		|| { echo "$output"; return 1; }
	[[ ${lines[1]} == '. true true' && ${lines[2]} == 'd/file true true' \
		&& ${lines[3]} == 'd/link true true' ]] || { echo "$output"; return 1; }
	[[ ${lines[4]} == 'ENOTDIR,ENOTDIR,ENOTDIR,ENOTDIR,EXDEV,ENOENT' ]] \
		|| { echo "$output"; return 1; }
}
