#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031 # Batsはテストごとにサブシェルで実行する
#
# @file claude-native-stub.bats
# @brief Linux向けスタブがWindows版と同じ呼び出し方に応答する様子を確認する
#
# Windowsのバンドルは、クラウド同期フォルダの検索(レジストリ)、安全なファイル操作の封じ込め(openRootDirと*Beneath)、
# プロセスのメモリ情報のために@ant/claude-nativeを呼び出す
# ここではバンドルが使うのと同じ形でスタブを呼び出し、戻り値とエラーの種類を確かめる
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"          # このテストファイルがあるディレクトリ
STUB_JS="$SCRIPT_DIR/../scripts/claude-native-stub.js"                 # 検証対象のLinux向けスタブ

#
# @brief テスト用の一時ディレクトリを用意し、スタブのパスと合わせて環境変数へ出す
# @global TEST_TMP ファイル操作の検証に使う一時ディレクトリ (本関数で設定する)
# @global STUB_JS 検証対象のスタブ (nodeの子プロセスからも参照できるようexportする)
#
setup() {
	TEST_TMP=$(mktemp -d)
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

@test "native stub: registry enumerators are iterable for the folder picker" {
	run node -e '
		const n = require(process.env.STUB_JS);
		const found = [];
		for (const hive of ["HKCU", "HKLM"])
			for (const key of n.enumRegistrySubkeys(hive, "SOFTWARE\\SyncEngines\\Providers"))
				for (const v of n.enumRegistryValues(hive, key)) found.push(v.data);
		console.log(JSON.stringify(found));
	'
	[[ $status -eq 0 ]]
	[[ $output == '[]' ]]
}

@test "native stub: 20.3155.1 methods answer without claiming a result" {
	run node -e '
		const n = require(process.env.STUB_JS);
		(async () => {
			const values = await n.enumRegistryValuesAsync("HKCU", "Control Panel\\Accessibility");
			console.log(JSON.stringify([values, n.lockScreen(), n.isSpeakerMuted(),
				n.watchPlayingSound(() => {}) === undefined, n.getDisplayUuid(1) === undefined]));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == '[[],false,null,true,true]' ]]
}

@test "native stub: safe-fs round trip below an opened root" {
	run node -e '
		const fs = require("fs");
		const c = fs.constants;
		const n = require(process.env.STUB_JS);
		(async () => {
			const root = await n.openRootDir(process.env.TEST_TMP);
			await n.mkdirBeneath(root, ["state"], 0o700);
			const fd = await n.openBeneath(root, ["state", "w.json.tmp"],
				c.O_WRONLY | c.O_CREAT | c.O_EXCL, 0o600);
			fs.writeSync(fd, "{}");
			fs.closeSync(fd);
			await n.renameBeneath(root, ["state", "w.json.tmp"], ["state", "w.json"]);
			const st = await n.statBeneath(root, ["state", "w.json"]);
			const dir = await n.openBeneath(root, ["state"], c.O_RDONLY | c.O_DIRECTORY, 0);
			const dirIsDir = fs.fstatSync(dir).isDirectory();
			fs.closeSync(dir);
			const body = fs.readFileSync(process.env.TEST_TMP + "/state/w.json", "utf8");
			await n.unlinkBeneath(root, ["state", "w.json"]);
			await n.rmdirBeneath(root, ["state"]);
			fs.closeSync(root);
			console.log([typeof root, st.size, dirIsDir, body,
				fs.existsSync(process.env.TEST_TMP + "/state")].join(","));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'number,2,true,{},false' ]]
}

@test "native stub: safe-fs refuses symlinks and parent escapes with CODE: errors" {
	mkdir -p "$TEST_TMP/root/real" "$TEST_TMP/outside"
	ln -s ../outside "$TEST_TMP/root/dirlink"
	ln -s ../outside/secret "$TEST_TMP/root/leaflink"
	printf 'x' > "$TEST_TMP/outside/secret"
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

@test "native stub: openRootDir on a missing directory rejects with a code" {
	run node -e '
		const n = require(process.env.STUB_JS);
		n.openRootDir(process.env.TEST_TMP + "/missing")
			.then(() => console.log("opened"), (e) => console.log(e.code));
	'
	[[ $status -eq 0 ]]
	[[ $output == 'ENOENT' ]]
}

@test "native stub: readProcessTree returns the root and its children" {
	run node -e '
		const { spawn } = require("child_process");
		const n = require(process.env.STUB_JS);
		const child = spawn("sleep", ["5"]);
		(async () => {
			const rows = await n.readProcessTree(process.pid);
			child.kill();
			const self = rows.find((r) => r.pid === process.pid);
			const kid = rows.find((r) => r.pid === child.pid);
			console.log([rows[0].pid === process.pid,
				typeof self.workingSetBytes, typeof self.cpuSeconds,
				typeof self.creationTime, kid?.parentPid === process.pid,
				rows.every((r) => r.pid === process.pid || rows.some((p) => p.pid === r.parentPid))
			].join(","));
		})().catch((e) => { child.kill(); console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'true,number,number,number,true,true' ]]
}

@test "native stub: readProcessFootprints keeps order and nulls gone pids" {
	run node -e '
		const n = require(process.env.STUB_JS);
		(async () => {
			const [self, gone] = await n.readProcessFootprints([process.pid, 2147483646]);
			const [again] = await n.readProcessFootprints([process.pid]);
			console.log([typeof self.footprintBytes, self.commitBytes,
				self.creationTime === again.creationTime, gone].join(","));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'number,,true,' ]]
}

@test "native stub: quit watchdog and search exclusion neither throw nor end the process" {
	run node -e '
		const n = require(process.env.STUB_JS);
		(async () => {
			n?.exitWithin(0, 15000);
			await n?.leaveTypeScriptOutOfSearch(process.env.TEST_TMP);
			console.log("alive");
			process.exitCode = 7;
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 7 ]]
	[[ $output == 'alive' ]]
}

@test "native stub: print orientation reports synchronously that it was not set" {
	run node -e '
		const n = require(process.env.STUB_JS);
		console.log([n?.setNextPrintLandscape(true), n?.setNextPrintLandscape(false)].join(","));
	'
	[[ $status -eq 0 ]]
	[[ $output == 'false,false' ]]
}

@test "native stub: symlinkBeneath creates relative links that stay below the root" {
	mkdir -p "$TEST_TMP/root/packages/a" "$TEST_TMP/root/app/node_modules/@s"
	printf 'a' > "$TEST_TMP/root/packages/a/name"
	run node -e '
		const fs = require("fs");
		const n = require(process.env.STUB_JS);
		(async () => {
			const top = process.env.TEST_TMP + "/root";
			const root = await n.openRootDir(top);
			const out = [];
			for (const [segs, target] of [
				[["app", "node_modules", "a"], "../../packages/a"],
				[["app", "node_modules", "@s", "a"], "../../../packages/a"],
				[["app", "node_modules", "top"], "../.."],
				[["app", "here"], "./node_modules"],
			]) {
				await n.symlinkBeneath(root, [...segs], target);
				const link = [top, ...segs].join("/");
				out.push(fs.readlinkSync(link) === target && fs.statSync(link).isDirectory());
			}
			out.push(fs.readFileSync(top + "/app/node_modules/a/name", "utf8"));
			console.log(out.join(","));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'true,true,true,true,a' ]]
}

@test "native stub: symlinkBeneath refuses symlinked parents, escapes and existing entries" {
	mkdir -p "$TEST_TMP/root/real/sub" "$TEST_TMP/outside"
	ln -s ../outside "$TEST_TMP/root/dirlink"
	printf 'x' > "$TEST_TMP/root/real/file"
	run node -e '
		const n = require(process.env.STUB_JS);
		const code = (e) => /^([A-Z]{3,12}): /.exec(String(e.message))?.[1];
		(async () => {
			const root = await n.openRootDir(process.env.TEST_TMP + "/root");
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
			console.log(out.join(","));
		})().catch((e) => { console.error(e); process.exit(1); });
	'
	[[ $status -eq 0 ]]
	[[ $output == 'ENOTDIR,EXDEV,EXDEV,EXDEV,EXDEV,EXDEV,EXDEV,EINVAL,EINVAL,EEXIST,EEXIST,EEXIST' ]]
	# 拒否された呼び出しは何も作らず、既存の項目も置き換えない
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
	# 移動元を調べた直後に、別の処理が移動先を作った状態にする
	# ハードリンクを使えないファイルシステムはlinkの失敗で再現する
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
