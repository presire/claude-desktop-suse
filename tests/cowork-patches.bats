#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031 # JavaScriptは文字列リテラルとして渡す、Batsはテストごとにサブシェルで動く
#
# @file cowork-patches.bats
# @brief cowork向けパッチ (scripts/patches/cowork.sh) の検証
#
# 固定データはClaude 20.3155.1のminify済み形状を模している
# パッチ適用後は、scripts/cowork-patch-markers.tsvにあるマーカーが、
# 完全なバンドル構造を必要とする2件を除いてすべて揃っていなければならない
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"           # このテストファイルがあるディレクトリ
COWORK_SH="$SCRIPT_DIR/../scripts/patches/cowork.sh"                    # 検証対象のcowork向けパッチ
MARKERS_TSV="$SCRIPT_DIR/../scripts/cowork-patch-markers.tsv"           # 適用後に確認するマーカー一覧

# 固定データの暖機ダウンロード処理
WARM_GATE='let t=await ugn();if(t.status!=="supported"){J.info("[warm] Skipping VM warm download");return}'

#
# @brief テスト用の一時ディレクトリとパッチ対象のindex.jsを用意し、cowork.shを読み込む
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global main_js パッチ対象のメインプロセス側バンドル (本関数で設定する)
# @global project_root リポジトリのルート (本関数で設定する)
#
setup() {
	TEST_TMP=$(mktemp -d)
	export TEST_TMP
	export HOME="$TEST_TMP/home" XDG_RUNTIME_DIR="$TEST_TMP/xdg-run"
	export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache"
	export XDG_DATA_HOME="$HOME/.local/share" XDG_STATE_HOME="$HOME/.local/state"
	main_js="$TEST_TMP/index.js"
	project_root="$SCRIPT_DIR/.."
	# shellcheck source-path=SCRIPTDIR/.. source=scripts/patches/cowork.sh
	source "$COWORK_SH"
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

#
# @brief 20.3155.1系のminify済み形状を持つindex.jsを書き出す
# @global main_js 書き出すindex.jsのパス (参照のみ)
# @note パッチのアンカーになる文字列を1つのファイルにまとめ、焦点を絞った固定データにしている
#       ダウンロードドライバは早期returnする否定形で、
#       smol-binのコピーは結果のログのみを持ち、getDownloadStatusは非同期メソッドである
#
write_cowork_fixture() {
	printf '%s' \
		'let r=Lz();if(r.status!=="supported"){J.warn(`[startVM] VM not supported`) }' \
		'function Lhn(){let e=process.platform;if(e!=="darwin"&&e!=="win32")return{status:"unsupported",reason:q().formatMessage({defaultMessage:"Cowork is not currently supported on {platform}"})}}' \
		'async function HY(e,t=new AbortController,r={}){if(await _P(),xP().status!=="supported")return!1;if(So((0,n.join)(Fz(),Vnn),LN.sha).catch((()=>void 0)),TY)return tcl?.join(r),TY;let i=vzr("[downloadVM] The download",r);return work(i)}' \
		'async function jFn(){let t=await ugn();if(t.status!=="supported"){J.info("[warm] Skipping VM warm download");return}}' \
		'async function SUt(){return Ir()?(J.info("vmClient (TypeScript)"),client):null}var pipe="\\\\.\\pipe\\cowork-vm-service";function gz(e){switch(e){case"linux":return"unix"}}' \
		'var ewn="ERR_VM_PIPE_CLOSED",twn="VM service not running";var fwn=!1;async function pwn(e,t){let n=Ci()?.connectNamedPipeSystemOwned;if(typeof n!="function"){if(a.app.isPackaged)throw Object.assign(Error("@ant/claude-native is unavailable or does not provide connectNamedPipeSystemOwned; refusing to connect to the VM service pipe without server-identity verification. Reinstall Claude to restore it."),{code:nwn});return fwn||(fwn=!0,Z.warn("[win-vm] claude-native connectNamedPipeSystemOwned unavailable in this dev build; falling back to net.createConnection")),mwn(e,t)}let r;try{r=await n(e,!a.app.isPackaged)}catch(e){throw QCn(e)}return new g.Socket({fd:r,readable:!0,writable:!0})}function mwn(e,t){return new Promise(((n,r)=>{let i=g.createConnection(e);t.onSocketCreated?.(i);i.once("error",r),i.once("connect",(()=>n(i)))}))}' \
		'var _endConnect=1;var _Tn=5,vTn=20,yTn=1e3,Zk=`${twn}. The service failed to start.`;' \
		'async function bTn(e,t){let n=await zk();return n}async function xTn(e,t){let n=_Tn;for(let a=0;a<=n;a++){try{return await bTn(e,t)}catch(e){let t=(e instanceof Error&&"code"in e?e.code:void 0)==="ENOENT"||!1;if(!t||a===n)throw t?Error(Zk):e;await Hm(yTn)}}}throw Error(Zk);' \
		'var CYr="efivars.fd";function aJ(){return[]}function dXr(){let e=aJ().map((e=>({file:e.name,origin:`.${e.name}.origin`})));return(process.platform==="darwin"||process.platform==="linux")&&e.push({file:CYr}),process.platform==="win32"&&e.push({file:dyc}),e}' \
		'let E=!1;E||(E=!0,IT({name:"cowork-vm-shutdown",fn:async()=>{}}));' \
		'async function start(){let i="bundle",g={};if(J.info(`[VM:start] memory=${memory}GB`),process.platform==="win32"){let e=nU(),t=(0,n.join)(process.resourcesPath,`smol-bin.${e}.vhdx`),r=(0,n.join)(i,QAn);if((0,u.existsSync)(t)){D6="copy_smol_bin";let i=await t_c(t,r,void 0);J.info(`[VM:start] smol-bin.${e}.vhdx: ${i}`),i==="kept_stale"&&(E6.smol_bin_stale=!0)}else J.warn(`[VM:start] smol-bin.${e}.vhdx not found at ${t}`);D6="post_download_setup",await C,g.configure&&(J.info("[VM:start] Configuring Windows VM service..."),await g.configure(),J.info("[VM:start] Windows VM service configured"))}await C,process.platform==="linux"&&g.configure&&(D6="configure",J.info("[VM:start] Configuring Linux VM helper..."),await g.configure(),J.info("[VM:start] Linux VM helper configured"))}' \
		'let api={async getDownloadStatus(){let e=await xS();return e!==zb.NotDownloaded||!lP?e:(await lP,xS())}};' \
		> "$main_js"
}

#
# @brief 固定データの暖機ダウンロード処理のみを差し替える
# @param $1 暖機ダウンロードの処理として埋め込むJavaScript
# @global main_js 固定データの書き出し先 (参照のみ)
# @note 差し替え元の文字列が無ければ失敗させ、固定データのずれを黙って通さない
#
write_warm_fixture() {
	local code
	write_cowork_fixture
	code=$(<"$main_js")
	[[ $code == *"$WARM_GATE"* ]] || return 1
	printf '%s' "${code/"$WARM_GATE"/"$1"}" > "$main_js"
}

@test "cowork: every sub-patch applies to the current shape and a rerun is byte-identical" {
	write_cowork_fixture
	run patch_cowork_linux
	[[ $status -eq 0 ]] || { printf '%s\n' "$output"; false; }
	[[ $output == *'Applied 13 cowork patches'* ]]
	[[ $output != *'Some patches failed'* ]]
	[[ $output == *'Patched early-return VM-download driver to skip on Linux'* ]]
	[[ $output == *'Reused upstream smol-bin copy block on Linux'* ]]
	[[ $output == *'Patched async getDownloadStatus to return NotDownloaded on Linux'* ]]
	[[ $output == *'Expanded wrapped ENOENT check to include ECONNREFUSED on Linux'* ]]
	[[ $output == *'Added service daemon auto-launch on Linux'* ]]
	grep -qF 'if(await _P(),process.platform==="linux"||xP().status!=="supported")return!1;' "$main_js"
	grep -qF 'D6="copy_smol_bin";let i=await t_c(t,r,void 0);J.info(`[VM:start] Copying smol-bin.${e}.vhdx to bundle (Linux): ${i}`),i==="kept_stale"&&(E6.smol_bin_stale=!0)}else J.warn(`[VM:start] smol-bin.${e}.vhdx not found at ${t}`);}await C,process.platform==="linux"&&' "$main_js"
	# win32側のログは書き換えない
	[[ $(grep -oF 'J.info(`[VM:start] smol-bin.${e}.vhdx: ${i}`)' "$main_js" | wc -l) -eq 1 ]]
	grep -qF 'async getDownloadStatus(){if(process.platform==="linux")return zb.NotDownloaded;let e=await xS();' "$main_js"
	# 起動のクールダウン制御はループ関数側に付く
	grep -qF 'xTn._lastSpawn' "$main_js"
	# 上流のwin32 pushは残り、復旧用の2つはその後ろ、末尾の,e}の前に入る
	grep -qF 'process.platform==="win32"&&e.push({file:dyc}),e.push({file:"sessiondata.img"}),e.push({file:"rootfs.img.zst",origin:".rootfs.img.zst.origin"}),e}' "$main_js"
	node --check "$main_js"

	# 適用結果は、製品の検証と同じパターンで照合する
	local name pattern _sample checked=0
	while IFS=$'\t' read -r name pattern _sample; do
		[[ -z $name || $name == '#'* ]] && continue
		# 次の2つは完全なバンドル構造を必要とし、この焦点を絞った固定データでは表現できない
		case "$name" in
			asar-adddir-filter | asar-file-drop-guard)
				continue
				;;
		esac
		grep -qP -- "$pattern" "$main_js" || {
			echo "missing marker: $name"
			return 1
		}
		checked=$((checked + 1))
	done < "$MARKERS_TSV"
	[[ $checked -gt 0 ]]

	local before
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_cowork_linux
	[[ $status -eq 0 ]]
	[[ $output == *'VM-download Linux block already applied (Patch 1c-A)'* ]]
	[[ $output == *'Linux smol-bin copy block already present'* ]]
	[[ $(sha256sum "$main_js" | cut -d' ' -f1) == "$before" ]]
}

# Patch 6b: Claude 20.10192.0は、mapへ渡すアロー関数を囲む括弧を省いて出力する
@test "cowork: the reinstall list is patched when its map arrow has no parentheses" {
	local code
	write_cowork_fixture
	code=$(<"$main_js")
	code="${code/'.map((e=>({file:e.name,origin:`.${e.name}.origin`})))'/'.map(e=>({file:e.name,origin:`.${e.name}.origin`}))'}"
	[[ $code == *'aJ().map(e=>({'* ]]
	printf '%s' "$code" > "$main_js"
	run patch_cowork_linux
	[[ $status -eq 0 ]] || { printf '%s\n' "$output"; false; }
	grep -qF 'e.push({file:"sessiondata.img"}),e.push({file:"rootfs.img.zst",origin:".rootfs.img.zst.origin"}),e}' "$main_js"
	node --check "$main_js"
}

# 括弧の有無が異なる候補が並ぶ場合も、先頭を選ばずに失敗させる
@test "cowork: an ambiguous reinstall list fails closed without writing" {
	local before
	write_cowork_fixture
	printf '%s' '/*function zz(){let e=aJ().map(e=>({file:e.name,origin:`.${e.name}.origin`}));return(process.platform==="darwin"||process.platform==="linux")&&e.push({file:CYr}),e}*/' \
		| cat - "$main_js" > "$main_js.new"
	mv "$main_js.new" "$main_js"
	before=$(sha256sum "$main_js" | cut -d' ' -f1)
	run patch_cowork_linux
	[[ $status -ne 0 ]]
	[[ $output == *'Patch 6b (reinstall list)'* ]]
	[[ $(sha256sum "$main_js" | cut -d' ' -f1) == "$before" ]]
}

# Patch 3b: 2.37337.1以降は、claude-nativeのWindowsパイプ識別呼び出しを持たない状態で、
# パッケージ済みアプリからVMサービスへ接続することを拒否する
# パッチを当てた接続処理を実際のソケットに対して動かして確認する
# 接続できるのは、このuidが所有し、他のユーザーが変更できない正規のパスにあるソケットのみである
# パスは親のみでなく、すべての上位ディレクトリを確認する
# ソケットが無い場合は、デーモンの自動起動が動くようENOENTで拒否しなければならない
# それ以外の検索失敗 (ENOTDIR、ELOOP) は、検証用のエラーコードで拒否しなければならない
@test "VM connect: Linux socket check gates the plain connect" {
	write_cowork_fixture
	# 拒否メッセージが変わっても、Windows専用APIの呼び出し位置にパッチが当たる
	sed -i 's/does not provide connectNamedPipeSystemOwned/refuses to identify the pipe server/' \
		"$main_js"
	grep -qF 'refuses to identify the pipe server' "$main_js"
	run patch_cowork_linux
	[[ $status -eq 0 ]]
	[[ $output == *'Patched VM service connect to verify the Unix socket on Linux (fn: pwn)'* ]]
	[[ $(grep -o '_cdd_vs_fs=require' "$main_js" | wc -l) -eq 1 ]]

	run env MAIN_JS="$main_js" node -e '
		const fs = require("fs");
		const net = require("net");
		const path = require("path");
		const code = fs.readFileSync(process.env.MAIN_JS, "utf8");
		const src = code.slice(code.indexOf("async function pwn("),
			code.indexOf("var _endConnect"));
		const pwn = new Function("a", "g", "Z", "nwn", "fwn", "Ci", "QCn",
			"require", src + ";return pwn")({ app: { isPackaged: true } }, net,
			{ warn() {} }, "ERR_VM_NATIVE_VERIFY_UNAVAILABLE", false,
			() => null, (e) => e, require);
		const attempt = (p) => pwn(p, {}).then(
			(s) => { s.destroy(); return "connected"; }, (e) => e.code);
		const listen = (p) => new Promise((resolve) => {
			const srv = net.createServer((c) => c.end());
			srv.listen(p, () => resolve(srv));
		});
		(async () => {
			const own = path.join(process.env.TEST_TMP, "run");
			fs.mkdirSync(own, { mode: 0o700 });
			const sock = path.join(own, "cowork-vm-service.sock");
			const srv = await listen(sock);
			fs.writeFileSync(path.join(own, "plain"), "");
			fs.symlinkSync(sock, path.join(own, "link.sock"));
			const open = path.join(process.env.TEST_TMP, "open");
			fs.mkdirSync(open);
			fs.chmodSync(open, 0o777);
			const openSock = path.join(open, "s.sock");
			const openSrv = await listen(openSock);
			const shared = path.join(process.env.TEST_TMP, "shared");
			const sharedRun = path.join(shared, "run");
			fs.mkdirSync(sharedRun, { recursive: true, mode: 0o700 });
			fs.chmodSync(shared, 0o777);
			const sharedSock = path.join(sharedRun, "s.sock");
			const sharedSrv = await listen(sharedSock);
			fs.symlinkSync(own, path.join(process.env.TEST_TMP, "alias"));
			fs.symlinkSync("loop", path.join(own, "loop"));
			const out = [
				await attempt(sock),
				await attempt(path.join(own, "missing.sock")),
				await attempt(path.join(own, "plain")),
				await attempt(path.join(own, "link.sock")),
				await attempt(openSock),
				await attempt(sharedSock),
				await attempt(path.join(own, "plain", "s.sock")),
				await attempt(path.join(own, "loop", "s.sock")),
				await attempt(path.join(process.env.TEST_TMP, "alias",
					"cowork-vm-service.sock")),
			];
			fs.chmodSync(open, 0o1777);
			out.push(await attempt(openSock));
			srv.close();
			openSrv.close();
			sharedSrv.close();
			console.log(out.join(","));
		})();
	'
	[[ $status -eq 0 ]]
	local verify=ERR_VM_NATIVE_VERIFY_UNAVAILABLE
	[[ $output == "connected,ENOENT,$verify,$verify,$verify,$verify,$verify,$verify,connected,connected" ]]
}

@test "quit handler: a daemon that ignores SIGTERM is killed, one that exits is not" {
	write_cowork_fixture
	run patch_cowork_linux
	[[ $status -eq 0 ]]

	# 15秒のタイマーは実時間では待機せず、子プロセスがSIGTERMを受け取った時に発火させる
	run timeout 30 env MAIN_JS="$main_js" node -e '
		const { spawn } = require("child_process");
		const { once } = require("events");
		const code = require("fs").readFileSync(process.env.MAIN_JS, "utf8");
		const at = code.indexOf("process.platform===\"linux\"&&IT({name:\"cowork-linux-daemon-shutdown\"");
		const tail = ")})}})";
		const end = code.indexOf(tail, code.indexOf("\"SIGTERM\"", at)) + tail.length;
		const quit = (daemon, timers) => {
			let handler;
			new Function("IT", "global", "setTimeout", "clearTimeout",
				code.slice(at, end))((h) => { handler = h; },
				{ __coworkDaemon: daemon }, timers.set, timers.clear);
			return handler.fn();
		};
		const run = async (onTerm) => {
			const child = spawn(process.execPath, ["-e",
				`process.on("disconnect",()=>process.exit());process.on("SIGTERM",()=>{${onTerm}});process.send("ready");setInterval(()=>{},1e3)`],
				{ stdio: ["ignore", "ignore", "inherit", "ipc"] });
			await once(child, "message");
			const exited = once(child, "exit");
			let fire, ms, cleared = false;
			const done = quit(child, {
				set: (f, t) => { fire = f; ms = t; return 1; },
				clear: () => { cleared = true; },
			});
			child.once("message", () => fire());
			await done;
			const [exit, signal] = await exited;
			await quit(child, { set() { throw Error("handled twice"); } });
			return [ms, exit, signal, cleared].join(" ");
		};
		(async () => {
			console.log(await run("process.send(1)"));
			console.log(await run("process.exit(0)"));
		})();
	'
	[[ $status -eq 0 ]] || { printf '%s\n' "$output"; false; }
	[[ ${lines[0]} == '15000  SIGKILL true' ]]
	[[ ${lines[1]} == '15000 0  true' ]]
}

# 必須のサブパッチが1つでも当てられない場合は、何も書き換えずに失敗する
# 識別確認のメッセージの不在を「不要」と読み替えて、Windows専用APIを残したまま
# 成功扱いにしてはいけない
# smol-binの適用済みの目印にするログを作成できない場合は、再実行で2重に挿入されるため書き込まない
@test "a missing required anchor fails closed before writing" {
	# 3つ組: ケース名、固定データを壊すsedの式、期待する診断
	local -a cases=(
		'quit handler'
		's/cowork-vm-shutdown/cowork-vm-shutdown-removed/'
		'missing required sub-patch(es): Patch 10 (quit handler)'
		'support evaluator'
		's/let e=process\.platform;if(e!=="darwin"/let e=process.platform;if(!1/'
		'Patch 1b (support evaluator)'
		'unprovable Windows identity check'
		's/does not provide connectNamedPipeSystemOwned/refuses to identify the pipe server/;s/mwn(e,t)/mwn(e)/'
		'Patch 3b (socket identity)'
		'download driver log'
		's/\[downloadVM\] The download/[downloadVM] renamed/'
		'Patch 1c-A (VM download driver)'
		'warm prefetch gate'
		's/if(t\.status!=="supported"){J\.info("\[warm\]/if(!1){J.info("[warm]/'
		'Patch 1c-B (warm prefetch)'
		'smol-bin copy result log'
		's/\[VM:start\] smol-bin\.${e}\.vhdx: ${i}/[VM:start] smol-bin result ${i}/'
		'Patch 9 (smol-bin Linux copy)'
	)
	local i before
	for (( i = 0; i < ${#cases[@]}; i += 3 )); do
		write_cowork_fixture
		before=$(sha256sum "$main_js" | cut -d' ' -f1)
		sed -i "${cases[i + 1]}" "$main_js"
		if [[ $(sha256sum "$main_js" | cut -d' ' -f1) == "$before" ]]; then
			echo "case: ${cases[i]}: fixture anchor missing"
			return 1
		fi
		before=$(sha256sum "$main_js" | cut -d' ' -f1)
		run patch_cowork_linux
		if [[ $status -eq 0 || $output != *"${cases[i + 2]}"* ||
			$output != *'Refusing to ship a bundle with partial Cowork support.'* ||
			$(sha256sum "$main_js" | cut -d' ' -f1) != "$before" ]]; then
			echo "case: ${cases[i]}: $output"
			return 1
		fi
	done
}

# 暖機ダウンロード (autoDownloadInBackground) の判定 (パッチ1c-B)
@test "warm gate: only the check nearest the warm log is widened" {
	local pad
	pad=$(printf 'p%.0s' $(seq 1 300))
	write_warm_fixture \
		"if(zzz.status!==\"supported\"){J.info(\"decoy\")}var pad=\"$pad\";$WARM_GATE"
	run patch_cowork_linux
	[[ $status -eq 0 ]]
	[[ $output == *'Applied 13 cowork patches'* ]]

	# 離れた位置にある対照用の判定は、広げずに元の形のまま残る
	grep -qF -- 'if(zzz.status!=="supported"){' "$main_js"
	# 暖機ダウンロードのログに隣接する判定のみが広がる
	grep -qF -- \
		'if(process.platform==="linux"||t.status!=="supported"){' \
		"$main_js"
	node --check "$main_js"
}
