#!/usr/bin/env python3
"""
@file coverage-diff.py
@brief プルリクエストの変更行のカバレッジを算出する (Coverageワークフロー向け)

PRで追加か変更した行 (`git diff --unified=0`) とCoverageワークフローが計測した行カバレッジを照合して、
$GITHUB_STEP_SUMMARY向けのMarkdownレポートを出力する

入力は、BATSでテストするシェルスクリプト向けのkcovのCobertura XMLと
Coworkデーモン (scripts/cowork-vm-service.js) 向けのc8のLCOV

カバレッジツールが実行可能と報告した行のみを数える

ただし、c8はJavaScriptの空行とコメントのみの行も、kcovはシェルスクリプトのヒアドキュメントの本文も報告するため、
これらはソースを読み込んで除外する

その他の報告されない変更行 (`fi`等) は、数値に影響しない

計測対象の変更ファイルがどのレポートにもない場合は、"not measured"として列挙する
--not-measuredで指定したファイルも同様に扱う

これは、数値はあってもテストの内容を正しく反映しないファイル向け
例えば、scripts/launcher-common.shは、テストが一時パスのコピーを実行するため、kcovはそのパスに記録する

レポートはkcov/c8の記録のみを示し、テストの有無は示さない
「ヒットの記録なし」には、テストが実行してもツールがそのファイルに記録しなかった場合を含む

tools/coverage-summary.shと同じく情報提供専用
問題があればレポートに1行追加し、終了コードは常に0

使用方法:
  coverage-diff.py --diff pr.diff [--cobertura FILE]... [--lcov FILE]...
                   [--scope PREFIX]... [--exclude PREFIX]...
                   [--not-measured PATH=REASON]... [--root DIR] [--json OUT]
                   [--annotations OUT]

--annotationsは、ヒットの記録がない変更行の連続区間ごとに、`::notice`ワークフローコマンドを1行ずつOUTに記述する
(GitHubの1ステップの上限に合わせて最大10件)

ワークフローがOUTをcatし、PRのFilesタブに通知を表示する
標準出力はMarkdownレポート専用
"""

import argparse
import json
import os
import re
import sys
import xml.etree.ElementTree as ET

HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
# GitHubが1ステップに表示するnoticeの上限
MAX_ANNOTATIONS = 10
SNIPPET_WIDTH = 72


def _diff_path(target):
    """---/+++ヘッダのパスから、接頭辞のa/とb/を除く

    Gitはcore.quotePathが有効な場合、非ASCIIバイト、引用符、バックスラッシュを含む名前をC言語形式で引用する
    ("b/scripts/\\303\\251.sh")

    引用を解かないと、そのファイルが通知なくレポートから漏れる
    """
    target = target.split("\t", 1)[0]
    if len(target) >= 2 and target[0] == '"' and target[-1] == '"':
        raw = target[1:-1].encode("latin-1", "backslashreplace")
        target = raw.decode("unicode_escape").encode(
            "latin-1", "replace").decode("utf-8", "replace")
    if target == "/dev/null":
        return None
    return target[2:] if target[:2] in ("a/", "b/") else target


def parse_diff(text):
    """追加か変更した行を{パス: 新しい行番号の集合}で返す"""
    changed = {}
    path = None
    # 現在のハンク本文の未読の行数
    # 追加行の内容が"++ ..."だと本文の行が"+++ "で始まるため、ヘッダはハンクの外でのみ認識する
    old_left = new_left = 0
    for line in text.splitlines():
        if old_left > 0 or new_left > 0:
            tag = line[:1]
            if tag == "\\":
                continue
            if tag in ("+", " "):
                new_left -= 1
            if tag in ("-", " "):
                old_left -= 1
            if tag in ("+", "-", " "):
                continue
            old_left = new_left = 0
        if line.startswith("diff --git "):
            path = None
            continue
        if line.startswith("+++ "):
            path = _diff_path(line[4:])
            if path is not None:
                changed.setdefault(path, set())
            continue
        if path is None:
            continue
        match = HUNK_RE.match(line)
        if match:
            start = int(match.group(3))
            count = int(match.group(4)) if match.group(4) is not None else 1
            old_left = int(match.group(2)) if match.group(2) is not None else 1
            new_left = count
            changed[path].update(range(start, start + count))
    return {p: lines for p, lines in changed.items() if lines}


def _rel(path, roots):
    path = path.replace("\\", "/")
    for root in roots:
        if root and path.startswith(root):
            return path[len(root):].lstrip("/")
    return path[2:] if path.startswith("./") else path


def _merge(cov, path, number, hits):
    lines = cov.setdefault(path, {})
    lines[number] = max(lines.get(number, 0), hits)


# ヒアドキュメントの認識規則は、tools/mutation-test.pyと同じ
# `<<<`は先読みで除外する
# `<<-`と引用符の有無に対応し、
# タグは英字かアンダースコアで始まる英数字とアンダースコアに限る
HEREDOC_RE = re.compile(
    r"(?<!<)<<(?!<)(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")


def _source_lines(root, path, notes):
    """ソースを行のリストで返す

    読み込めなければnotesに記録し、Noneを返す
    """
    try:
        with open(os.path.join(root, path), encoding="utf-8",
                  errors="replace") as fh:
            return fh.read().split("\n")
    except OSError as err:
        note = f"Source `{path}` unreadable, filtering skipped: {err}"
        if note not in notes:
            notes.append(note)
        return None


def _heredoc_lines(lines):
    """シェルのヒアドキュメントの本文と終端の行番号 (1始まり) を返す

    終端行がない`<<`は算術シフト等とみなし、何も除外しない
    """
    inside = set()
    number = 0
    while number < len(lines):
        line = lines[number]
        number += 1
        match = (None if line.lstrip().startswith("#")
                 else HEREDOC_RE.search(line))
        if not match:
            continue
        for end in range(number, len(lines)):
            body = lines[end].lstrip("\t") if match.group(1) else lines[end]
            if body == match.group(3):
                inside.update(range(number + 1, end + 2))
                number = end + 1
                break
    return inside


def _js_noncode_lines(lines):
    """JavaScriptの空行とコメントのみの行の番号 (1始まり) を返す

    構文解析はせず、行頭から始まるコメントのみを対象にする
    コードの後ろで始まるブロックコメントの続きと、閉じない`/*`は除外しない
    テンプレートリテラル内のコメントに見える行は、区別できない
    """
    noncode = set()
    number = 0
    while number < len(lines):
        text = lines[number].strip()
        number += 1
        if not text or text.startswith("//"):
            noncode.add(number)
        elif text.startswith("/*"):
            start, end, rest = number, number, text[2:]
            while "*/" not in rest and end < len(lines):
                rest = lines[end]
                end += 1
            if "*/" not in rest:
                continue
            # 閉じた後ろにコードがあれば、その行は残す
            after = rest.split("*/", 1)[1].strip()
            code_after = bool(after) and not after.startswith(("//", "/*"))
            noncode.update(range(start, end + (not code_after)))
            number = end
    return noncode


def load_cobertura(file, cov, roots, notes):
    try:
        tree = ET.parse(file)
    except (OSError, ET.ParseError) as err:
        notes.append(f"Cobertura report `{file}` unreadable: {err}")
        return
    sources = [s.text.rstrip("/") + "/" for s in tree.iter("source") if s.text]
    skip_cache = {}
    for cls in tree.iter("class"):
        name = cls.get("filename")
        if not name:
            continue
        path = _rel(name, sources + roots)
        if path not in skip_cache:
            skip_cache[path] = set()
            if path.endswith((".sh", ".bash")):
                lines = _source_lines(roots[0], path, notes)
                if lines is not None:
                    skip_cache[path] = _heredoc_lines(lines)
        skip = skip_cache[path]
        for line in cls.iter("line"):
            try:
                number = int(line.get("number"))
                if number not in skip:
                    _merge(cov, path, number,
                           int(line.get("hits", "0")))
            except (TypeError, ValueError):
                continue


def load_lcov(file, cov, roots, notes):
    try:
        with open(file, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError as err:
        notes.append(f"LCOV report `{file}` unreadable: {err}")
        return
    path = None
    skip = set()
    for line in text.splitlines():
        if line.startswith("SF:"):
            path = _rel(line[3:], roots)
            cov.setdefault(path, {})
            lines = _source_lines(roots[0], path, notes)
            skip = _js_noncode_lines(lines) if lines is not None else set()
        elif line.startswith("DA:") and path is not None:
            parts = line[3:].split(",")
            try:
                number = int(parts[0])
                if number not in skip:
                    _merge(cov, path, number, int(parts[1]))
            except (IndexError, ValueError):
                continue
        elif line == "end_of_record":
            path = None
            skip = set()


def in_scope(path, scope, exclude):
    if any(path == e or path.startswith(e) for e in exclude):
        return False
    return not scope or any(path == s or path.startswith(s) for s in scope)


def runs(numbers):
    """ソート済みの整数を、(開始、終了)の連続区間にまとめる"""
    out = []
    for n in sorted(numbers):
        if out and n == out[-1][1] + 1:
            out[-1][1] = n
        else:
            out.append([n, n])
    return [tuple(r) for r in out]


def fmt_runs(numbers):
    return ", ".join(f"{a}" if a == b else f"{a}–{b}" for a, b in runs(numbers))


def md_code(text):
    """textをMarkdownのコードスパンにし、早期終了や表の崩れを防ぐ

    PRが指定するファイル名もここを通る
    """
    text = text.replace("\r", " ").replace("\n", " ")
    return "`" + text.replace("`", "'").replace("|", "\\|") + "`"


def notice_property(value):
    """ワークフローコマンドのプロパティ値を、GitHubの規則でエスケープする"""
    return (value.replace("%", "%25").replace("\r", "%0D")
            .replace("\n", "%0A").replace(":", "%3A").replace(",", "%2C"))


def snippet(root, path, number):
    try:
        with open(os.path.join(root, path), encoding="utf-8",
                  errors="replace") as fh:
            for i, text in enumerate(fh, 1):
                if i == number:
                    text = text.strip()
                    if len(text) > SNIPPET_WIDTH:
                        text = text[:SNIPPET_WIDTH - 1] + "…"
                    return text.replace("`", "'").replace("|", "\\|")
    except OSError:
        pass
    return ""


def analyse(changed, cov, scope, exclude, not_measured=None):
    """(files, unmeasured)を返す

    unmeasuredは(パス、理由)のリスト
    """
    not_measured = not_measured or {}
    files = []
    unmeasured = []
    for path in sorted(changed):
        if not in_scope(path, scope, exclude):
            continue
        if path in not_measured:
            unmeasured.append((path, not_measured[path]))
            continue
        lines = cov.get(path)
        if lines is None:
            unmeasured.append((path, None))
            continue
        executable = sorted(n for n in changed[path] if n in lines)
        covered = [n for n in executable if lines[n] > 0]
        uncovered = [n for n in executable if lines[n] == 0]
        files.append({"path": path, "changed": len(changed[path]),
                      "executable": len(executable),
                      "covered": covered, "uncovered": uncovered})
    return files, unmeasured


def render(files, unmeasured, notes, root):
    total = sum(f["executable"] for f in files)
    hit = sum(len(f["covered"]) for f in files)
    out = ["## Changed-lines coverage (informational, no threshold)", ""]
    if total:
        out.append(f"**kcov/c8 recorded a hit on {hit} of {total} changed "
                   f"executable lines ({100 * hit / total:.1f}%).** Excluded: "
                   "lines they do not count as executable, JavaScript blank "
                   "and comment-only lines, and shell heredoc bodies and "
                   "terminators.")
    elif not files and not unmeasured:
        out.append("No changed lines in measured scope.")
    else:
        out.append("No changed executable lines in the coverage reports.")
    out.append("")
    if files:
        out += ["| File | Changed | Executable | Hit | No hit recorded |",
                "|---|---:|---:|---:|---|"]
        for f in files:
            unc = fmt_runs(f["uncovered"]) if f["uncovered"] else "–"
            out.append(f"| {md_code(f['path'])} | {f['changed']} | "
                       f"{f['executable']} | {len(f['covered'])} | {unc} |")
        out.append("")
        missed = [f for f in files if f["uncovered"]]
        if missed:
            out += ["<details><summary>Changed lines with no recorded hit"
                    "</summary>", ""]
            for f in missed:
                out.append(md_code(f['path']))
                out.append("")
                for n in f["uncovered"]:
                    out.append(f"- {n}: `{snippet(root, f['path'], n)}`")
                out.append("")
            out += ["</details>", ""]
    nodata = [p for p, why in unmeasured if why is None]
    if nodata:
        out.append("Changed but not in any coverage report (no line data): "
                   + ", ".join(md_code(p) for p in nodata))
        out.append("")
    known = [(p, why) for p, why in unmeasured if why is not None]
    if known:
        out.append("Changed but not measured here:")
        out.append("")
        out += [f"- {md_code(p)}: {why}" for p, why in known]
        out.append("")
    for note in notes:
        out.append(f"> {note}")
    return "\n".join(out).rstrip() + "\n"


def annotations(files):
    lines = []
    for f in files:
        for a, b in runs(f["uncovered"]):
            if len(lines) == MAX_ANNOTATIONS:
                return lines
            end = f",endLine={b}" if b != a else ""
            lines.append(f"::notice file={notice_property(f['path'])},"
                         f"line={a}{end},"
                         "title=No coverage hit recorded::"
                         "kcov/c8 recorded no hit for this changed line "
                         "in the BATS suite or protocol smoke runs "
                         "(Coverage workflow, informational).")
    return lines


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--diff", required=True)
    ap.add_argument("--cobertura", action="append", default=[])
    ap.add_argument("--lcov", action="append", default=[])
    ap.add_argument("--scope", action="append", default=[])
    ap.add_argument("--exclude", action="append", default=[])
    ap.add_argument("--not-measured", action="append", default=[],
                    metavar="PATH=REASON",
                    help="list PATH as not measured, with REASON, even "
                         "when a report has figures for it")
    ap.add_argument("--root", default=".")
    ap.add_argument("--json")
    ap.add_argument("--annotations",
                    help="write ::notice commands here (default: none)")
    args = ap.parse_args(argv)

    notes = []
    root = os.path.abspath(args.root)
    roots = [root.rstrip("/") + "/"]
    try:
        with open(args.diff, encoding="utf-8", errors="replace") as fh:
            changed = parse_diff(fh.read())
    except OSError as err:
        sys.stdout.write("## Changed-lines coverage\n\n"
                         f"> Diff `{args.diff}` unreadable: {err}\n")
        return 0

    cov = {}
    for file in args.cobertura:
        load_cobertura(file, cov, roots, notes)
    for file in args.lcov:
        load_lcov(file, cov, roots, notes)
    if not cov:
        notes.append("No coverage report was readable, so every changed "
                     "file shows as not measured.")

    not_measured = {}
    for item in args.not_measured:
        path, _, reason = item.partition("=")
        not_measured[path] = reason or "excluded from the figures"
    files, unmeasured = analyse(changed, cov, args.scope, args.exclude,
                                not_measured)
    sys.stdout.write(render(files, unmeasured, notes, root))

    if args.json:
        total = sum(f["executable"] for f in files)
        hit = sum(len(f["covered"]) for f in files)
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump({"executable": total, "covered": hit,
                       "files": files,
                       "unmeasured": [p for p, _ in unmeasured],
                       "not_measured_reasons": {
                           p: why for p, why in unmeasured if why},
                       }, fh,
                      indent=2)
    if args.annotations:
        with open(args.annotations, "w", encoding="utf-8") as fh:
            for line in annotations(files):
                fh.write(line + "\n")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit as err:  # argparse: 使用方法の誤りを報告し、0で終了
        if err.code not in (None, 0):
            sys.stdout.write("\n> coverage-diff.py: bad arguments "
                             f"(exit {err.code}), no report\n")
        sys.exit(0)
    except Exception as err:  # 情報提供専用のため、ステップは失敗させない
        sys.stdout.write(f"\n> coverage-diff.py failed: {err}\n")
        sys.exit(0)
