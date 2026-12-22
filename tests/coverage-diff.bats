#!/usr/bin/env bats
# shellcheck disable=SC2016 # バッククォートはMarkdownの文字列リテラルで、展開しない
#
# @file coverage-diff.bats
# @brief tools/coverage-diff.pyの変更行カバレッジ差分の検証
#
# `git diff --unified=0` とCoverageワークフローのkcov Cobertura / c8 LCOVから、
# PRの変更行カバレッジを出す。
#
# フィクスチャのリポジトリは手で数えられる大きさ:
#   scripts/a.sh   変更 2-4; kcovの一覧は2 (命中), 3 (未命中), 4は一覧に無い
#   scripts/b.sh   変更 1-3; kcovの一覧は1, 3 (どちらも未命中)
#   scripts/cowork-vm-service.js  変更 10-12; c8の一覧は10 (未命中),
#                                 11 (命中), 12は一覧に無い
#   scripts/new.sh  追加、スコープ内、どのレポートにも無い
#   tests/x.bats    変更、スコープ外
#   scripts/excluded/smoke.js  変更、スコープ内だが--exclude対象
#   scripts/gone.sh 削除
# したがって変更された実行可能行6行のうち2行がカバー済み。

setup() {
	tool="$BATS_TEST_DIRNAME/../tools/coverage-diff.py"
	# テスト実行でtools/__pycache__に.pycを残さない
	export PYTHONDONTWRITEBYTECODE=1
	repo="$BATS_TEST_TMPDIR/repo"
	mkdir -p "$repo/scripts/excluded" "$repo/tests"
	printf '%s\n' '#!/bin/bash' 'echo hit' 'echo `missed` | x' \
		'# comment' 'echo five' 'exit 0' > "$repo/scripts/a.sh"
	printf '%s\n' 'b1' 'b2' 'b3' > "$repo/scripts/b.sh"
	printf 'line%d\n' {1..12} > "$repo/scripts/cowork-vm-service.js"
	cat > "$BATS_TEST_TMPDIR/cobertura.xml" << EOF
<?xml version="1.0" ?>
<coverage line-rate="0.5" lines-covered="3" lines-valid="6">
	<sources><source>$repo/</source></sources>
	<packages><package name=""><classes>
		<class name="a_sh" filename="scripts/a.sh"><lines>
			<line number="2" hits="1"/>
			<line number="3" hits="0"/>
			<line number="5" hits="2"/>
		</lines></class>
		<class name="b_sh" filename="$repo/scripts/b.sh"><lines>
			<line number="1" hits="0"/>
			<line number="3" hits="0"/>
		</lines></class>
	</classes></package></packages>
</coverage>
EOF
	cat > "$BATS_TEST_TMPDIR/lcov.info" << 'EOF'
TN:
SF:scripts/cowork-vm-service.js
DA:10,0
DA:11,4
end_of_record
EOF
	cat > "$BATS_TEST_TMPDIR/pr.diff" << 'EOF'
diff --git a/scripts/a.sh b/scripts/a.sh
--- a/scripts/a.sh
+++ b/scripts/a.sh
@@ -2,0 +2,3 @@ echo hit
+echo hit
+echo `missed` | x
+# comment
@@ -9,2 +11,0 @@ deletion-only hunk adds no new lines
diff --git a/scripts/b.sh b/scripts/b.sh
--- a/scripts/b.sh
+++ b/scripts/b.sh
@@ -1 +1,3 @@
+b1
+b2
+b3
diff --git a/scripts/cowork-vm-service.js b/scripts/cowork-vm-service.js
--- a/scripts/cowork-vm-service.js
+++ b/scripts/cowork-vm-service.js
@@ -10,0 +10,3 @@
diff --git a/scripts/new.sh b/scripts/new.sh
new file mode 100755
--- /dev/null
+++ b/scripts/new.sh
@@ -0,0 +1,2 @@
diff --git a/tests/x.bats b/tests/x.bats
--- a/tests/x.bats
+++ b/tests/x.bats
@@ -1 +1 @@
diff --git a/scripts/excluded/smoke.js b/scripts/excluded/smoke.js
--- a/scripts/excluded/smoke.js
+++ b/scripts/excluded/smoke.js
@@ -4 +4,2 @@
diff --git a/scripts/gone.sh b/scripts/gone.sh
deleted file mode 100755
--- a/scripts/gone.sh
+++ /dev/null
@@ -1,4 +0,0 @@
EOF
}

#
# @brief フィクスチャのdiffとレポートを対象にcoverage-diff.pyを実行する
# @param $@ coverage-diff.pyへ追加で渡す引数
#
_run_diff() {
	run python3 "$tool" --diff "$BATS_TEST_TMPDIR/pr.diff" \
		--cobertura "$BATS_TEST_TMPDIR/cobertura.xml" \
		--lcov "$BATS_TEST_TMPDIR/lcov.info" \
		--scope scripts/ --scope build.sh --scope tools/ \
		--exclude scripts/excluded/ \
		--root "$repo" "$@"
}

@test "coverage-diff: totals count only executable changed lines" {
	_run_diff
	[[ $status -eq 0 ]]
	[[ $output == *'**kcov/c8 recorded a hit on 2 of 6 changed executable lines (33.3%).**'* ]]
}

@test "coverage-diff: per-file row separates changed from executable" {
	# a.sh: 変更3行のうち実行可能は2行 (4行目はkcovが一覧に出さないコメント)、
	# カバー済み1行、未カバーは3行目。
	# b.shは絶対パスでCoberturaに載っているが、diffのリポジトリ相対パスと
	# 一致しなければならない。
	_run_diff
	[[ $output == *'| `scripts/a.sh` | 3 | 2 | 1 | 3 |'* ]]
	[[ $output == *'| `scripts/b.sh` | 3 | 2 | 0 | 1, 3 |'* ]]
	[[ $output == *'| `scripts/cowork-vm-service.js` | 3 | 2 | 1 | 10 |'* ]]
}

@test "coverage-diff: in-scope file with no coverage data is listed as not measured" {
	_run_diff
	[[ $output == *'not in any coverage report'*'`scripts/new.sh`'* ]]
}

@test "coverage-diff: out-of-scope, excluded and deleted files are ignored" {
	# smoke.jsはscripts/スコープの下にあるが--excludeの接頭辞に当たる。
	# 除外しなければ"not measured"として出てしまう。
	_run_diff
	[[ $output != *'tests/x.bats'* ]]
	[[ $output != *'smoke.js'* ]]
	[[ $output != *'gone.sh'* ]]
}

@test "coverage-diff: uncovered lines show an escaped source snippet" {
	_run_diff
	[[ $output == *'<summary>Changed lines with no recorded hit</summary>'* ]]
	# ソース中のバッククォートとパイプでMarkdownを壊してはいけない。
	[[ $output == *"- 3: \`echo 'missed' \\| x\`"* ]]
}

@test "coverage-diff: annotations mark each uncovered run, with endLine for ranges" {
	_run_diff --annotations "$BATS_TEST_TMPDIR/notices"
	[[ $status -eq 0 ]]
	grep -qx '::notice file=scripts/a.sh,line=3,title=No coverage hit recorded::.*' \
		"$BATS_TEST_TMPDIR/notices"
	grep -q '^::notice file=scripts/b.sh,line=1,' "$BATS_TEST_TMPDIR/notices"
	grep -q '^::notice file=scripts/b.sh,line=3,' "$BATS_TEST_TMPDIR/notices"
	[[ $(wc -l < "$BATS_TEST_TMPDIR/notices") -eq 4 ]]
	# カバー済みの行にはnoticeを出さない。`! grep`ではなく件数で数える
	# (否定したコマンドはbatsでは失敗するアサーションにならない、SC2314)。
	[[ $(grep -c 'line=2,' "$BATS_TEST_TMPDIR/notices") -eq 0 ]]
}

@test "coverage-diff: consecutive uncovered lines become one ranged notice" {
	cat > "$BATS_TEST_TMPDIR/pr.diff" << 'EOF'
+++ b/scripts/b.sh
@@ -0,0 +1,3 @@
EOF
	sed -i 's|<line number="3" hits="0"/>|<line number="2" hits="0"/><line number="3" hits="0"/>|' \
		"$BATS_TEST_TMPDIR/cobertura.xml"
	_run_diff --annotations "$BATS_TEST_TMPDIR/notices"
	[[ $(cat "$BATS_TEST_TMPDIR/notices") == '::notice file=scripts/b.sh,line=1,endLine=3,'* ]]
	[[ $(wc -l < "$BATS_TEST_TMPDIR/notices") -eq 1 ]]
	[[ $output == *'| 1–3 |'* ]]
}

@test "coverage-diff: notices stop at GitHub's 10-per-step limit" {
	{
		echo '+++ b/scripts/b.sh'
		echo '@@ -0,0 +1,40 @@'
	} > "$BATS_TEST_TMPDIR/pr.diff"
	local missed='' n
	for ((n = 1; n <= 40; n += 2)); do
		missed+="<line number=\"$n\" hits=\"0\"/>"
	done
	sed -i "s|<line number=\"1\" hits=\"0\"/>|$missed|" \
		"$BATS_TEST_TMPDIR/cobertura.xml"
	_run_diff --annotations "$BATS_TEST_TMPDIR/notices"
	[[ $(wc -l < "$BATS_TEST_TMPDIR/notices") -eq 10 ]]
}

@test "coverage-diff: JSON output carries the same counts" {
	_run_diff --json "$BATS_TEST_TMPDIR/out.json"
	python3 - "$BATS_TEST_TMPDIR/out.json" << 'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert (d["covered"], d["executable"]) == (2, 6), d
assert d["unmeasured"] == ["scripts/new.sh"], d
EOF
}

@test "coverage-diff: no changed lines in scope says so" {
	printf '%s\n' '+++ b/docs/x.md' '@@ -1 +1 @@' > "$BATS_TEST_TMPDIR/pr.diff"
	_run_diff
	[[ $status -eq 0 ]]
	[[ $output == *'No changed lines in measured scope.'* ]]
}

@test "coverage-diff: unreadable reports and diff never fail the step" {
	run python3 "$tool" --diff "$BATS_TEST_TMPDIR/pr.diff" \
		--cobertura "$BATS_TEST_TMPDIR/missing.xml" \
		--lcov "$BATS_TEST_TMPDIR/missing.info" --scope scripts/ \
		--root "$repo"
	[[ $status -eq 0 ]]
	[[ $output == *'unreadable'* ]]
	[[ $output == *'not in any coverage report'* ]]

	run python3 "$tool" --diff "$BATS_TEST_TMPDIR/no.diff"
	[[ $status -eq 0 ]]
	[[ $output == *'unreadable'* ]]

	printf 'not xml' > "$BATS_TEST_TMPDIR/cobertura.xml"
	_run_diff
	[[ $status -eq 0 ]]
	[[ $output == *'Cobertura report'*'unreadable'* ]]
}

@test "coverage-diff: notices claim only what kcov recorded" {
	# テストがコピー経由で行を実行すると、kcovがそのファイルに帰属
	# させないことがある (ランチャーのスイートがそう)。「どのテストも
	# 実行していない」と書くと嘘になる。
	_run_diff --annotations "$BATS_TEST_TMPDIR/notices"
	[[ $(grep -c 'recorded no hit for this changed line' \
		"$BATS_TEST_TMPDIR/notices") -eq 4 ]]
	[[ $(grep -ci 'no test' "$BATS_TEST_TMPDIR/notices") -eq 0 ]]
	[[ $output != *'No test'* ]]
}

@test "coverage-diff: --not-measured lists a file with its reason, not its figures" {
	_run_diff --not-measured 'scripts/b.sh=suite runs a copy' \
		--annotations "$BATS_TEST_TMPDIR/notices" \
		--json "$BATS_TEST_TMPDIR/out.json"
	[[ $status -eq 0 ]]
	[[ $output == *'- `scripts/b.sh`: suite runs a copy'* ]]
	[[ $output != *'| `scripts/b.sh` |'* ]]
	[[ $output == *'**kcov/c8 recorded a hit on 2 of 4 changed executable lines'* ]]
	[[ $(grep -c 'file=scripts/b.sh' "$BATS_TEST_TMPDIR/notices") -eq 0 ]]
	python3 - "$BATS_TEST_TMPDIR/out.json" << 'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["unmeasured"] == ["scripts/b.sh", "scripts/new.sh"], d
assert d["not_measured_reasons"] == {"scripts/b.sh": "suite runs a copy"}, d
PY
}

@test "coverage-diff: an internal error still exits 0" {
	# ステップはcontinue-on-errorだが、docstringはツール自身に
	# 失敗させない約束をしている。レポートの後の書き込み失敗も捕捉する。
	_run_diff --json "$BATS_TEST_TMPDIR/no/such/dir/out.json"
	[[ $status -eq 0 ]]
	[[ $output == *'coverage-diff.py failed:'* ]]
}


@test "coverage-diff: a C-quoted (non-ASCII) path is unquoted, not dropped" {
	printf 'x\ny\n' > "$repo/scripts/é.sh"
	cat > "$BATS_TEST_TMPDIR/q.diff" << 'EOF2'
diff --git "a/scripts/\303\251.sh" "b/scripts/\303\251.sh"
--- "a/scripts/\303\251.sh"
+++ "b/scripts/\303\251.sh"
@@ -1,0 +2,1 @@
+y
EOF2
	run python3 "$tool" --diff "$BATS_TEST_TMPDIR/q.diff" \
		--root "$repo" --scope scripts/
	[[ $status -eq 0 ]]
	[[ $output == *'`scripts/é.sh`'* ]]
}

@test "coverage-diff: an added line starting with ++ is not a file header" {
	cat > "$BATS_TEST_TMPDIR/pp.diff" << 'EOF2'
diff --git a/scripts/a.sh b/scripts/a.sh
--- a/scripts/a.sh
+++ b/scripts/a.sh
@@ -1,0 +2,2 @@
+++ b/scripts/other.sh
+echo hit
\ No newline at end of file
@@ -9,0 +5,1 @@
+echo five
EOF2
	run python3 "$tool" --diff "$BATS_TEST_TMPDIR/pp.diff" \
		--cobertura "$BATS_TEST_TMPDIR/cobertura.xml" --root "$repo" \
		--scope scripts/ --json "$BATS_TEST_TMPDIR/pp.json"
	[[ $status -eq 0 ]]
	[[ $output != *'other.sh'* ]]
	python3 - "$BATS_TEST_TMPDIR/pp.json" << 'PY'
import json, sys
f = {x["path"]: x for x in json.load(open(sys.argv[1]))["files"]}
assert list(f) == ["scripts/a.sh"], f
assert f["scripts/a.sh"]["changed"] == 3, f
PY
}

@test "coverage-diff: a hostile file name cannot break the summary or the notice" {
	local name='scripts/x`|y,line=1::z%.sh'
	printf 'a\n' > "$repo/$name"
	printf '%s\n' "diff --git a/$name b/$name" "--- a/$name" "+++ b/$name" \
		'@@ -0,0 +1,1 @@' '+a' > "$BATS_TEST_TMPDIR/h.diff"
	printf '%s\n' 'TN:' "SF:$name" 'DA:1,0' 'end_of_record' \
		> "$BATS_TEST_TMPDIR/h.info"
	run python3 "$tool" --diff "$BATS_TEST_TMPDIR/h.diff" \
		--lcov "$BATS_TEST_TMPDIR/h.info" --root "$repo" --scope scripts/ \
		--annotations "$BATS_TEST_TMPDIR/h.notices"
	[[ $status -eq 0 ]]
	[[ $output == *"| \`scripts/x'\\|y,line=1::z%.sh\` |"* ]]
	[[ "$(cat "$BATS_TEST_TMPDIR/h.notices")" == \
		"::notice file=scripts/x\`|y%2Cline=1%3A%3Az%25.sh,line=1,title="* ]]
}

@test "coverage-diff: a non-UTF-8 LCOV report keeps the report" {
	printf 'SF:scripts/cowork-vm-service.js\n\xff\xfe\nDA:10,1\nend_of_record\n' \
		> "$BATS_TEST_TMPDIR/bad.info"
	run python3 "$tool" --diff "$BATS_TEST_TMPDIR/pr.diff" \
		--lcov "$BATS_TEST_TMPDIR/bad.info" --root "$repo" \
		--scope scripts/
	[[ $status -eq 0 ]]
	[[ $output != *'failed'* ]]
	[[ $output == *'cowork-vm-service.js'* ]]
}

@test "coverage-diff: bad arguments still exit 0" {
	run python3 "$tool" --no-such-flag
	[[ $status -eq 0 ]]
	[[ $output == *'bad arguments'* ]]
}

@test "coverage-diff: JavaScript blank and comment-only lines are not counted" {
	cat > "$repo/scripts/mixed.js" << 'JS'
// line comment

/* block
 * block body
 */
/* note */ call();
const product = a
  * factor;
const obj = {
  *name() { yield 1; },
};
code(); /* opened after code
still counted */
  /* closed */ // and more

/* closed before code
*/ afterBlock();
const re = /[/*]/;
afterRegex();
const s = '// not comment';
const s2 = "/* not comment */";
/* only comment */
call(); // trailing comment
/* never closed
afterUnclosed();
JS
	{
		printf '%s\n' 'diff --git a/scripts/mixed.js b/scripts/mixed.js' \
			'--- /dev/null' '+++ b/scripts/mixed.js' '@@ -0,0 +1,25 @@'
		local n
		for ((n = 1; n <= 25; n++)); do
			echo '+'
		done
	} > "$BATS_TEST_TMPDIR/mixed.diff"
	{
		printf '%s\n' 'TN:' 'SF:scripts/mixed.js'
		local n
		for ((n = 1; n <= 25; n++)); do
			case $n in
				1|2|3|4|5|14|15|16|22) echo "DA:$n,0" ;;
				*) echo "DA:$n,1" ;;
			esac
		done
		echo 'end_of_record'
	} > "$BATS_TEST_TMPDIR/mixed.info"
	run python3 "$tool" --diff "$BATS_TEST_TMPDIR/mixed.diff" \
		--lcov "$BATS_TEST_TMPDIR/mixed.info" --root "$repo" \
		--scope scripts/ --json "$BATS_TEST_TMPDIR/mixed.json"
	[[ $status -eq 0 ]]
	[[ $output == *'| `scripts/mixed.js` | 25 | 16 | 16 | – |'* ]]
	[[ $output == *'JavaScript blank and comment-only lines'* ]]
	python3 - "$BATS_TEST_TMPDIR/mixed.json" << 'PY'
import json, sys
d = json.load(open(sys.argv[1]))
f = {x["path"]: x for x in d["files"]}
assert (d["covered"], d["executable"]) == (16, 16), d
assert f["scripts/mixed.js"]["uncovered"] == [], f
PY
}

@test "coverage-diff: heredoc bodies are not counted but lines after them are" {
	printf '%s\n' '#!/bin/bash' "cat <<'EOF'" 'body one' 'EOF' \
		'echo after quoted' 'cat <<-END' $'\tbody two' $'\tEND' \
		'echo after dash' "python3 - <<'py_1'" 'print("body")' 'py_1' \
		'echo after python' 'cat <<< "not heredoc"' \
		'echo after herestring' 'cat <<END' 'END ' 'END' \
		'echo after trailing space' 'cat << EOF' 'body' ' EOF' 'EOF' \
		'echo $(( 1 << n ))' 'echo done' > "$repo/scripts/here.sh"
	{
		printf '%s\n' 'diff --git a/scripts/here.sh b/scripts/here.sh' \
			'--- /dev/null' '+++ b/scripts/here.sh' '@@ -0,0 +1,25 @@'
		local n
		for ((n = 1; n <= 25; n++)); do
			echo '+'
		done
	} > "$BATS_TEST_TMPDIR/here.diff"
	{
		printf '%s\n' '<?xml version="1.0" ?>' \
			'<coverage line-rate="1" lines-covered="25" lines-valid="25">' \
			"	<sources><source>$repo/</source></sources>" \
			'	<packages><package name=""><classes>' \
			'		<class name="here_sh" filename="scripts/here.sh"><lines>'
		local n
		for ((n = 1; n <= 25; n++)); do
			printf '\t\t\t<line number="%d" hits="1"/>\n' "$n"
		done
		printf '%s\n' '		</lines></class>' \
			'	</classes></package></packages>' '</coverage>'
	} > "$BATS_TEST_TMPDIR/here.xml"
	run python3 "$tool" --diff "$BATS_TEST_TMPDIR/here.diff" \
		--cobertura "$BATS_TEST_TMPDIR/here.xml" --root "$repo" \
		--scope scripts/ --json "$BATS_TEST_TMPDIR/here.json"
	[[ $status -eq 0 ]]
	[[ $output == *'| `scripts/here.sh` | 25 | 14 | 14 | – |'* ]]
	python3 - "$BATS_TEST_TMPDIR/here.json" << 'PY'
import json, sys
d = json.load(open(sys.argv[1]))
f = {x["path"]: x for x in d["files"]}
assert (d["covered"], d["executable"]) == (14, 14), d
assert f["scripts/here.sh"]["uncovered"] == [], f
PY
}

@test "coverage-diff: missing or non-UTF-8 sources do not fail" {
	printf '// \xff comment\n\ncall();\n' > "$repo/scripts/bad.js"
	cat > "$BATS_TEST_TMPDIR/src.diff" << 'EOF'
diff --git a/scripts/bad.js b/scripts/bad.js
--- /dev/null
+++ b/scripts/bad.js
@@ -0,0 +1,3 @@
+
+
+
diff --git a/scripts/missing.js b/scripts/missing.js
--- /dev/null
+++ b/scripts/missing.js
@@ -0,0 +1,2 @@
+
+
EOF
	cat > "$BATS_TEST_TMPDIR/src.info" << 'EOF'
TN:
SF:scripts/bad.js
DA:1,0
DA:2,0
DA:3,1
end_of_record
TN:
SF:scripts/missing.js
DA:1,0
DA:2,1
end_of_record
EOF
	run python3 "$tool" --diff "$BATS_TEST_TMPDIR/src.diff" \
		--lcov "$BATS_TEST_TMPDIR/src.info" --root "$repo" \
		--scope scripts/ --json "$BATS_TEST_TMPDIR/src.json"
	[[ $status -eq 0 ]]
	[[ $output != *'failed'* ]]
	[[ $output == *'> Source `scripts/missing.js` unreadable'* ]]
	python3 - "$BATS_TEST_TMPDIR/src.json" << 'PY'
import json, sys
d = json.load(open(sys.argv[1]))
f = {x["path"]: x for x in d["files"]}
assert (d["covered"], d["executable"]) == (2, 3), d
assert (len(f["scripts/bad.js"]["covered"]),
        f["scripts/bad.js"]["executable"]) == (1, 1), f
assert (len(f["scripts/missing.js"]["covered"]),
        f["scripts/missing.js"]["executable"]) == (1, 2), f
PY
}

@test "ci: coverage diff runs on pull requests only and cannot fail the job" {
	local wf="$BATS_TEST_DIRNAME/../.github/workflows/coverage.yml"
	awk '/- name: Changed-lines coverage$/{f=1} f&&/^      - name: /&&!/Changed-lines/{exit} f' \
		"$wf" > "$BATS_TEST_TMPDIR/step"
	grep -q "if: github.event_name == 'pull_request'" "$BATS_TEST_TMPDIR/step"
	grep -q 'continue-on-error: true' "$BATS_TEST_TMPDIR/step"
	grep -q 'timeout-minutes: ' "$BATS_TEST_TMPDIR/step"
	grep -q 'tools/coverage-diff.py' "$BATS_TEST_TMPDIR/step"
	grep -q -- '--scope scripts/ --scope build.sh --scope tools/' \
		"$BATS_TEST_TMPDIR/step"
	# ランチャーの数値はテストのカバレッジではない
	grep -q -- '--not-measured "scripts/launcher-common.sh=' "$BATS_TEST_TMPDIR/step"
	grep -q 'coverage/changed-lines.json' "$wf"
	# HEAD^1がマージコミット内のPRのベースなので、checkoutには
	# 2コミット分の履歴が要る。
	grep -q 'fetch-depth: 2' "$wf"
}
