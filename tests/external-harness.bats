#!/usr/bin/env bats
#
# @file external-harness.bats
# @brief 外部ハーネスの判定と、L2のウィンドウとトレイの照合のテスト
#
# 画面が無い場合やRPMが未導入の場合は、失敗ではなくSKIPとして理由を残すこと
# 記録はJSONL形式で、各レコードが決められた項目を満たすこと
# ウィンドウとトレイの項目は、起動したプロセスグループのPIDで照合すること
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"  # このテストファイルがあるディレクトリ
HARNESS="$SCRIPT_DIR/../scripts/external-harness.sh"         # 検証対象の外部ハーネス

#
# @brief 偽のAppImageとその展開先、結果の出力先を一時領域に用意する
# @global TEST_TMP テスト専用の一時ディレクトリ (本関数で設定する)
# @global RESULTS 結果を書き出すJSONLファイル (本関数で設定する)
# @global FAKE_APPIMAGE 偽のAppImage (本関数で設定する)
# @note AppImageは--appimage-extractでfake-appdirを展開し、
#       通常起動では子プロセスを作成してそのPIDをchild.pidに残す
#
setup() {
	TEST_TMP=$(mktemp -d)
	export HOME="$TEST_TMP/home"
	export XDG_CONFIG_HOME="$TEST_TMP/config"
	export XDG_CACHE_HOME="$TEST_TMP/cache"
	export XDG_DATA_HOME="$TEST_TMP/data"
	export XDG_STATE_HOME="$TEST_TMP/state"
	export XDG_RUNTIME_DIR="$TEST_TMP/runtime"
	mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
	chmod 700 "$XDG_RUNTIME_DIR"
	RESULTS="$TEST_TMP/results.jsonl"
	FAKE_APPIMAGE="$TEST_TMP/fake.AppImage"
	mkdir -p "$TEST_TMP/fake-appdir/usr/lib/node_modules/electron/dist/resources"
	mkdir -p "$TEST_TMP/fake-appdir/usr/lib/claude-desktop"
	printf "readonly WM_CLASS='Claude'\n" \
		> "$TEST_TMP/fake-appdir/usr/lib/claude-desktop/launcher-common.sh"
	printf 'fake asar\n' > "$TEST_TMP/fake-appdir/usr/lib/node_modules/electron/dist/resources/app.asar"
	cat > "$TEST_TMP/fake-appdir/io.github.presire.claude-desktop-suse.desktop" <<'EOF'
[Desktop Entry]
Name=Claude
StartupWMClass=io.github.presire.claude-desktop-suse
EOF
	cat > "$FAKE_APPIMAGE" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == --appimage-extract ]]; then
	cp -a "$(dirname "$0")/fake-appdir" squashfs-root
	exit 0
fi
sleep 30 &
echo "$!" > "$(dirname "$0")/child.pid"
wait
EOF
	chmod +x "$FAKE_APPIMAGE"
}

#
# @brief テスト用の一時ディレクトリを削除する
# @global TEST_TMP 削除する一時ディレクトリ (参照のみ)
#
teardown() {
	rm -rf "$TEST_TMP"
}

#
# @brief 偽のAppImageの子プロセスが持つウィンドウを1つ返すxpropを用意する
# @global TEST_TMP テスト専用の一時ディレクトリ (参照のみ)
#
write_xprop_stub() {
	mkdir -p "$TEST_TMP/bin"
	cat > "$TEST_TMP/bin/xprop" <<EOF
#!/usr/bin/env bash
case "\$*" in
	-help) exit 0 ;;
	'-root _NET_CLIENT_LIST') echo '_NET_CLIENT_LIST(WINDOW): window id # 0x1' ;;
	'-id 0x1 _NET_WM_PID') echo "_NET_WM_PID(CARDINAL) = \$(<'$TEST_TMP/child.pid')" ;;
	'-id 0x1 _NET_WM_NAME') echo '_NET_WM_NAME(UTF8_STRING) = "Claude"' ;;
	'-id 0x1 WM_CLASS') echo 'WM_CLASS(STRING) = "io.github.presire.claude-desktop-suse", "io.github.presire.claude-desktop-suse"' ;;
	*) exit 1 ;;
esac
EOF
	chmod +x "$TEST_TMP/bin/xprop"
}

@test "emits JSONL schema and explicit no-display skips" {
	unset DISPLAY WAYLAND_DISPLAY
	run "$HARNESS" --artifact "$FAKE_APPIMAGE" --results "$RESULTS"
	[[ $status -eq 77 ]]
	[[ -s $RESULTS ]]
	python3 - "$RESULTS" <<'PY'
import json
import sys

required = {
    "schema_version", "probe_id", "probe", "expected", "actual",
    "exit_code", "status", "skip_reason", "log_path", "timestamp",
    "duration_ms",
}
records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
assert records
for record in records:
    assert required <= record.keys()
    assert record["status"] in {"PASS", "FAIL", "SKIP"}
    if record["status"] == "SKIP":
        assert record["skip_reason"]
status = {r["probe_id"]: r["status"] for r in records}
for probe in ("launcher", "desktop_entry", "app_asar", "desktop_wm_class"):
    assert status[probe] == "PASS", (probe, status)
assert status["launch_process"] == "SKIP", status
PY
}

@test "window owned by an Electron child of the launcher is reachable" {
	write_xprop_stub
	printf '#!/usr/bin/env bash\nexit 1\n' > "$TEST_TMP/bin/dbus-send"
	chmod +x "$TEST_TMP/bin/dbus-send"
	run env PATH="$TEST_TMP/bin:/usr/bin:/bin" DISPLAY=':99' WAYLAND_DISPLAY='' \
		"$HARNESS" --artifact "$FAKE_APPIMAGE" --results "$RESULTS"
	[[ -s $TEST_TMP/child.pid ]]
	python3 - "$RESULTS" <<'PY'
import json
import sys

records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
window = next(r for r in records if r["probe_id"] == "window_reachability")
assert window["status"] == "PASS", window
PY
}

@test "a window without a title is reachable but fails the title probe" {
	write_xprop_stub
	sed -i 's/echo .*_NET_WM_NAME(UTF8_STRING).*;;$/echo "_NET_WM_NAME:  not found." ;;/' \
		"$TEST_TMP/bin/xprop"
	printf '#!/usr/bin/env bash\nexit 1\n' > "$TEST_TMP/bin/dbus-send"
	chmod +x "$TEST_TMP/bin/dbus-send"
	run env PATH="$TEST_TMP/bin:/usr/bin:/bin" DISPLAY=':99' WAYLAND_DISPLAY='' \
		HARNESS_WINDOW_TIMEOUT=2 \
		"$HARNESS" --artifact "$FAKE_APPIMAGE" --results "$RESULTS"
	[[ $status -eq 1 ]]
	python3 - "$RESULTS" <<'PY'
import json
import sys

records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
status = {r["probe_id"]: r["status"] for r in records}
assert status["window_reachability"] == "PASS", status
assert status["window_title"] == "FAIL", status
PY
}

@test "json_escape keeps control characters valid JSON" {
	run bash -c 'source "$1"; json_escape "$2"' _ "$HARNESS" $'a\e[0m\001"\\\n'
	[[ $status -eq 0 ]]
	python3 -c 'import json, sys
assert json.loads("\"" + sys.argv[1] + "\"") == "a\x1b[0m\x01\"\\\n", sys.argv[1]' "$output"
}

@test "RPM input does not install and reports explicit launch skip" {
	touch "$TEST_TMP/fake.rpm"
	run "$HARNESS" --artifact "$TEST_TMP/fake.rpm" --results "$RESULTS"
	[[ $status -eq 1 || $status -eq 77 ]]
	python3 - "$RESULTS" <<'PY'
import json
import sys

records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
launch = next(r for r in records if r["probe_id"] == "launch_process")
assert launch["status"] == "SKIP"
assert "RPM" in launch["skip_reason"]
PY
}

@test "tray item registered under a unique bus name is matched by its owner PID" {
	write_xprop_stub
	# 別アプリの一意バス名 (:1.100) が整列後に先に並び、起動したプロセスグループの項目 (:1.42) は後になる
	# 18.xの上流はトレイを遅れて作成するため、最初の2回の問い合わせでは項目を返さない
	cat > "$TEST_TMP/bin/dbus-send" <<EOF
#!/usr/bin/env bash
case "\$*" in
	*RegisteredStatusNotifierItems*)
		count=\$(( \$(cat '$TEST_TMP/watcher.count' 2>/dev/null || echo 0) + 1 ))
		echo "\$count" > '$TEST_TMP/watcher.count'
		if (( count < 3 )); then
			printf '   variant       array [\n      ]\n'
		else
			printf '   variant       array [\n         string ":1.100/StatusNotifierItem"\n         string ":1.42/StatusNotifierItem"\n      ]\n'
		fi ;;
	*'string::1.100') echo '   uint32 1' ;;
	*'string::1.42') echo "   uint32 \$(<'$TEST_TMP/child.pid')" ;;
	*) exit 1 ;;
esac
EOF
	chmod +x "$TEST_TMP/bin/dbus-send"
	run env PATH="$TEST_TMP/bin:/usr/bin:/bin" DISPLAY=':99' WAYLAND_DISPLAY='' \
		HARNESS_TRAY_TIMEOUT=10 \
		"$HARNESS" --artifact "$FAKE_APPIMAGE" --results "$RESULTS"
	[[ $(<"$TEST_TMP/watcher.count") -ge 3 ]]
	python3 - "$RESULTS" "$TEST_TMP/child.pid" <<'PY'
import json
import sys

records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
tray = next(r for r in records if r["probe_id"] == "tray_sni")
assert tray["status"] == "PASS", tray
child = open(sys.argv[2], encoding="utf-8").read().strip()
assert f"PID {child} " in tray["actual"], tray
PY
}
