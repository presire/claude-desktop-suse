#
# @file telemetry.sh
# @brief Linuxでエラー報告と利用統計の送信を止めるパッチ (D-009)
#
# 上流のバンドルは、次の2か所の判定で送信の可否を決める
#
#   1. エラー報告の判定 (index.pre.js)
#      Sentryの初期化とcrashReporterの起動 (メモリダンプの送信) を囲む
#      Linuxでは常に偽を返し、どちらも起動しない
#   2. 利用統計の判定 (メインプロセスのチャンク)
#      イベントの記録と送信、および匿名の障害報告 (user_id:"anonymous") が参照する
#      Linuxでは常に偽を返し、記録も送信もしない
#
# どちらの偽も、上流がCIやエンタープライズ設定で使用する状態と同じである
# 機能フラグの取得と通信ヘッダーは、機能の動作が依存するため変更しない
#
# 読み込み元: build.sh
# 参照するグローバル変数: main_js、project_root
# 変更するグローバル変数: なし
#
# @note minifyされた識別子は使用せず、構造のみをアンカーにする
# @note どちらかが一意に定まらない場合は、何も書き換えずに失敗する
#

#
# @brief Linuxでエラー報告と利用統計の送信を止める
# @global main_js (参照のみ) パッチ対象のメインプロセス用チャンク
# @global project_root (参照のみ) 異常終了時に戻る先
# @stdout 各ガードの適用結果
# @return 0: 適用した、または適用済み、1: アンカーが一意に定まらない
# @note エラー報告の判定と同じ形の関数がメインプロセスのチャンクにもあるが、
#       利用者が用意したサーバへ件数を渡す処理のため、index.pre.jsのみを対象にする
#
patch_disable_telemetry() {
	echo 'Patching error reports and usage statistics to stay off on Linux...'
	MAIN_JS="$main_js" PRE_JS="$(dirname "$main_js")/index.pre.js" \
		node << 'TELEMETRY_PATCH'
const fs = require('fs');

const id = '[$\\w]+';
const nameRe = new RegExp(`function\\s+(${id})`);
const guard = 'if(process.platform==="linux")return!1;';
const guardRe = '(if\\(process\\.platform==="linux"\\)return!1;)?';

const targets = [
    {
        name: 'crash-report gate',
        file: process.env.PRE_JS,
        // function wq(e){return!e()&&!process.env.CI}
        pattern: `(function\\s+${id}\\s*\\(\\s*(${id})\\s*\\)\\s*\\{)${guardRe}` +
            '(\\s*return\\s*!\\s*\\2\\s*\\(\\s*\\)\\s*&&\\s*' +
            '!\\s*process\\.env\\.CI\\s*;?\\s*\\})',
        guardGroup: 3,
        // if(wq(Jte)){...v.crashReporter.start(...)}
        sender: (gate) => `if\\s*\\(\\s*${gate}\\s*\\(\\s*${id}\\s*\\)\\s*\\)` +
            '[\\s\\S]{0,6000}?\\.crashReporter\\.start\\b',
    },
    {
        name: 'usage-statistics gate',
        file: process.env.MAIN_JS,
        // function py(){return!J().telemetry.disableNonessential}
        pattern: `(function\\s+${id}\\s*\\(\\s*\\)\\s*\\{)${guardRe}` +
            `(\\s*return\\s*!\\s*${id}\\s*\\(\\s*\\)\\s*\\.telemetry` +
            '\\.disableNonessential\\s*;?\\s*\\})',
        guardGroup: 2,
        // if(!py())return"off";if(process.env.CI)return U.info("[EventLogging] CI run: ...
        sender: (gate) => `if\\s*\\(\\s*!\\s*${gate}\\s*\\(\\s*\\)\\s*\\)\\s*` +
            'return\\s*["\'`]off["\'`][^{}]{0,200}\\[EventLogging\\] CI run',
    },
];

const failures = [];
const writes = [];
for (const target of targets) {
    let code;
    try {
        code = fs.readFileSync(target.file, 'utf8');
    } catch (e) {
        failures.push(`${target.name}: cannot read ${target.file}: ${e.message}`);
        continue;
    }
    const hits = [...code.matchAll(new RegExp(target.pattern, 'g'))];
    if (hits.length !== 1) {
        failures.push(`${target.name}: expected 1 site, found ${hits.length}`);
        continue;
    }
    const hit = hits[0];
    // 同じ形の未使用の関数を書き換えても送信は止まらないため、
    // 送信側がこの関数を呼び出すことを確かめる
    const gate = `(?<![$\\w.])${hit[1].match(nameRe)[1].replace(/\$/g, '\\$&')}`;
    if (!new RegExp(target.sender(gate)).test(code)) {
        failures.push(`${target.name}: the sender does not call the matched function`);
        continue;
    }
    if (hit[target.guardGroup] !== undefined) {
        console.log(`  ${target.name}: Linux guard already present`);
        continue;
    }
    const at = hit.index + hit[1].length;
    writes.push({
        name: target.name,
        file: target.file,
        code: code.slice(0, at) + guard + code.slice(at),
    });
}

if (failures.length > 0) {
    for (const failure of failures) {
        console.error('ERROR: telemetry patch anchor failed: ' + failure);
    }
    process.exit(1);
}
for (const write of writes) {
    fs.writeFileSync(write.file, write.code);
    console.log(`  ${write.name}: always off on Linux`);
}
TELEMETRY_PATCH
	local status=$?
	if (( status != 0 )); then
		echo 'ERROR: refusing to ship a bundle that still sends' \
			'error reports or usage statistics.' >&2
		cd "$project_root" 2>/dev/null || true
		return 1
	fi
}
