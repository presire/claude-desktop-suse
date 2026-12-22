#!/usr/bin/env bash
#
# @file flaky-check.sh
# @brief Batsスイートを条件を変えて実行し、条件間で結果が変わるテストを報告する
#
# グリーンなスイートは1つの環境、1つの順序で通ったことしか示さない
# このツールは同じテストを、ファイル順の反転、シャッフル、並列実行、
# TZ、ロケール、umask、空白を含むTMPDIRとHOME、環境変数を削った環境、
# デスクトップセッションの変数を注いだ環境で実行し直す
# 各実行のJUnitレポートを file<TAB>test<TAB>pass|fail|skip に還元し、
# 全実行で状態が一致しないテストを、食い違った実行とともに列挙する
#
# 反転は、テストが自分で用意していない何かに依存していることを意味する
# 実行順、タイミング、環境、マシンにインストールされているもののいずれかである
# これはCIでは通るが開発者の環境では落ちる、あるいはその逆のテストや、
# 誤った理由でグリーンになっているテストを見つけるためのもの
#
# 使い方 : tools/flaky-check.sh [options] [bats files...]
#   --conditions LIST  カンマ区切りの条件、`--list`を参照 (既定: $FLAKY_DEFAULT)
#   --runs N           各条件をN回繰り返す (既定: 1)
#   --seed N           `shuffle`のシード (既定: 1)
#   --jobs N           `jobs`条件の並列度 (既定: 4)
#   --out DIR          結果をここに残す (既定: 一時ディレクトリ)
#   --prefix NAME      実行名に付ける接頭辞 (複数マシンの結果をまとめるとき)
#   --compare DIR...   指定ディレクトリにある*.tsvだけを比較する
#   --strict           どんなテストでも反転していれば終了コード1
#   --list             条件の一覧を出して終了
# ファイル指定を省略すると tests/*.bats を対象にする
#
# tests/flaky-check.batsからsourceして、解析と差分のヘルパーを使う
# 終了コード : 0 = 完了 (--strictでない限り差分があっても0)
#              1 = オプションの誤り、実行の失敗、または--strictで差分あり
#

FLAKY_DEFAULT='baseline,reverse,shuffle,tz-east,tz-west,locale-c'
FLAKY_DEFAULT+=',umask-077,space-paths,clean-env,session-env'

# 各条件と、何を変えるか
# `isolate`はテストごとに1つのbatsプロセスを立てる
# 同じファイルの前のテストが通って初めて通るテストを見つけるが遅いので既定には含めない
flaky_conditions() {
	cat << 'EOF'
baseline     the suite as CI runs it
reverse      file order reversed
shuffle      file order shuffled (--seed)
jobs         bats --jobs N across and within files (needs GNU parallel)
isolate      every test in its own bats process (slow)
tz-east      TZ=Pacific/Kiritimati (UTC+14)
tz-west      TZ=Etc/GMT+12 (UTC-12)
locale-c     LC_ALL=C
locale-tr    LC_ALL=tr_TR.UTF-8 (dotted/dotless i), if the locale exists
umask-077    umask 077
space-paths  TMPDIR and HOME under a directory with spaces in its name
clean-env    env -i: only PATH, HOME, TERM and LANG survive
session-env  a desktop session's variables injected (DISPLAY, WAYLAND_DISPLAY,
             XDG_*, CLAUDE_*, ...)
EOF
}

#--- JUnit -> TSV -------------------------------------------------------------

# batsのJUnitレポートを標準入力から読み、テストごとに
# file<TAB>name<TAB>status を出す
# statusはpass|fail|skip
# nameはXMLのエスケープを保つ
# どの実行でも同じ表記なので、キーとしてそのまま比較に使え、復号は要らない
flaky_parse_junit() {
	awk '
		# 先頭の空白があるので、classnameの中のnameには一致しない
		function attr(line, key) {
			if (match(line, " " key "=\"[^\"]*\""))
				return substr(line, RSTART + length(key) + 3,
					RLENGTH - length(key) - 4)
			return ""
		}
		function emit() { printf "%s\t%s\t%s\n", file, name, status; open = 0 }
		/<testcase / {
			if (open) emit()
			file = attr($0, "classname"); name = attr($0, "name")
			# batsは呼び出し方によって絶対パスか相対パスをclassnameに入れるので
			# basenameをキーにする
			# スイートに同じbasenameはない
			sub(/.*\//, "", file)
			status = "pass"; open = 1
			if ($0 ~ /\/>[[:space:]]*$/) emit()
			next
		}
		open && /<failure/ { status = "fail" }
		open && /<error/ { status = "fail" }
		open && /<skipped/ { status = "skip" }
		open && /<\/testcase>/ { emit() }
		END { if (open) emit() }
	'
}

#--- Comparing runs -----------------------------------------------------------

# $@ = 実行ごとのTSVファイル
# ファイル名から.tsvを除いたものが実行名になる
# 全実行で状態が一致しないテストを1行ずつ出す
#   file<TAB>name<TAB>run=status;run=status;...
# ある実行に存在しないテストは、そこでmissingとして数える (クラッシュ、中断、絞り込み)
flaky_diff() {
	awk -F '\t' '
		FNR == 1 {
			run = FILENAME; sub(/^.*\//, "", run); sub(/\.tsv$/, "", run)
			runs[++nruns] = run
		}
		NF >= 3 {
			key = $1 "\t" $2
			if (!(key in seen)) { seen[key] = 1; order[++nkeys] = key }
			st[key, run] = $3
		}
		END {
			for (k = 1; k <= nkeys; k++) {
				key = order[k]; first = ""; differs = 0; out = ""
				for (r = 1; r <= nruns; r++) {
					s = ((key, runs[r]) in st) ? st[key, runs[r]] : "missing"
					if (r == 1) first = s
					else if (s != first) differs = 1
					out = out (r > 1 ? ";" : "") runs[r] "=" s
				}
				if (differs) print key "\t" out
			}
		}
	' "$@"
}

# $@ = TSVファイル
# 実行ごとの集計 run<TAB>pass<TAB>fail<TAB>skip
flaky_totals() {
	local f run
	for f in "$@"; do
		run=${f##*/}
		run=${run%.tsv}
		awk -F '\t' -v run="$run" '
			{ n[$3]++ }
			END { printf "%s\t%d\t%d\t%d\n", run, n["pass"], n["fail"], n["skip"] }
		' "$f"
	done
}

# 差分の行を標準入力から、実行ごとの集計を$1から読み、Markdownレポートを出す
flaky_report() {
	local totals=$1 diffs
	diffs=$(cat)
	echo '## Flaky / environment-dependent tests'
	echo
	if [[ -z $diffs ]]; then
		echo 'No test changed outcome between runs.'
	else
		echo "$(grep -c . <<< "$diffs") test(s) changed outcome between runs:"
		echo
		echo '| File | Test | Outcomes |'
		echo '|---|---|---|'
		# 多数派の結果と食い違う実行だけを出し、12回に1回の反転も読みやすくする
		awk -F '\t' '{
			n = split($3, parts, ";"); delete count; best = ""; bestn = 0
			for (i = 1; i <= n; i++) {
				split(parts[i], kv, "="); count[kv[2]]++
				if (count[kv[2]] > bestn) { bestn = count[kv[2]]; best = kv[2] }
			}
			odd = ""
			for (i = 1; i <= n; i++) {
				split(parts[i], kv, "=")
				if (kv[2] != best) odd = odd (odd ? ", " : "") "**" kv[1] "**: " kv[2]
			}
			gsub(/\|/, "\\|", $2)
			printf "| %s | %s | %s elsewhere; %s |\n", $1, $2, best, odd
		}' <<< "$diffs"
	fi
	echo
	echo '| Run | pass | fail | skip |'
	echo '|---|---|---|---|'
	awk -F '\t' '{ printf "| %s | %s | %s | %s |\n", $1, $2, $3, $4 }' "$totals"
}

#--- Running conditions -------------------------------------------------------

# batsの実行コマンドを決める
# BATS環境変数は引数を含めてよい (例: "npx bats")
_flaky_bats() {
	if [[ -n ${BATS:-} ]]; then
		# shellcheck disable=SC2206  # BATS may carry arguments, e.g. "npx bats"
		_flaky_bats_cmd=($BATS)
	elif command -v bats > /dev/null; then
		_flaky_bats_cmd=(bats)
	else
		_flaky_bats_cmd=(npx --yes bats)
	fi
}

# 標準入力の行をシードに従って決定的にシャッフルする
# shuf --random-source の移植性を気にせずに済む
_flaky_shuffle() {
	# srand()/rand()ではなくPark-Miller法を使う
	# mawk (Ubuntuの既定awk、つまりCI) はsrand(seed)に関係なく時計で再シードするため
	# 実行ごとに順序が変わってしまう
	# 積は2^53未満に収まるので、どのawkでも同じ列になる
	awk -v seed="$1" '
		BEGIN { x = (seed % 2147483646) + 1 }
		{ x = (x * 48271) % 2147483647; printf "%010d\t%s\n", x, $0 }' \
		| sort -n | cut -f2-
}

# 1つの条件を実行する
# $1 = 条件、$2 = 実行名、残り = batsファイル
# $out/junit/<run>.xml、$out/<run>.tsv、$out/logs/<run>.log を書く
# その環境では実行できないときは2を返す (skippedに記録し、TSVは書かない)
_flaky_run() {
	local cond=$1 run=$2
	shift 2
	local -a files=("$@") env_cmd=(env) bats_args=()
	local xml="$out/junit/$run.xml" log="$out/logs/$run.log"

	case $cond in
		baseline) ;;
		reverse)
			mapfile -t files < <(printf '%s\n' "${files[@]}" | tac)
			;;
		shuffle)
			mapfile -t files < <(printf '%s\n' "${files[@]}" \
				| _flaky_shuffle "$seed")
			;;
		jobs)
			if ! command -v parallel > /dev/null; then
				echo "skip $cond: GNU parallel not installed" >> "$out/skipped"
				return 2
			fi
			bats_args=(--jobs "$jobs")
			;;
		isolate)
			_flaky_isolate "$run" "${files[@]}"
			_flaky_require_rows "$run"
			return
			;;
		tz-east) env_cmd+=(TZ=Pacific/Kiritimati) ;;
		tz-west) env_cmd+=(TZ=Etc/GMT+12) ;;
		locale-c) env_cmd+=(LC_ALL=C LANG=C) ;;
		locale-tr)
			if ! locale -a 2> /dev/null | grep -qi '^tr_TR\.utf-\?8$'; then
				echo "skip $cond: tr_TR.UTF-8 locale not installed" \
					>> "$out/skipped"
				return 2
			fi
			env_cmd+=(LC_ALL=tr_TR.UTF-8 LANG=tr_TR.UTF-8)
			;;
		umask-077) ;;
		space-paths)
			local sp="$out/space dir/run $run"
			mkdir -p "$sp/tmp" "$sp/home"
			env_cmd+=("TMPDIR=$sp/tmp" "HOME=$sp/home")
			;;
		clean-env)
			env_cmd=(env -i "PATH=$PATH" "HOME=$HOME" TERM=dumb
				"LANG=${LANG:-C.UTF-8}")
			;;
		session-env)
			env_cmd+=(DISPLAY=:0 WAYLAND_DISPLAY=wayland-0
				XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=GNOME
				XDG_SESSION_DESKTOP=gnome DESKTOP_SESSION=gnome
				XDG_RUNTIME_DIR=/run/user/1000
				"XDG_DATA_DIRS=/usr/local/share:/usr/share:/var/lib/flatpak/exports/share"
				"XDG_CONFIG_DIRS=/etc/xdg"
				DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus
				GTK_IM_MODULE=ibus QT_IM_MODULE=ibus
				CLAUDE_USE_WAYLAND=1 CLAUDE_DISABLE_GPU=1
				CLAUDE_TRAY_USE_DARK_ICON=1 ELECTRON_OZONE_PLATFORM_HINT=auto)
			;;
		*)
			echo "unknown condition: $cond (see --list)" >&2
			return 1
			;;
	esac

	(
		[[ $cond == umask-077 ]] && umask 077
		"${env_cmd[@]}" "${_flaky_bats_cmd[@]}" "${bats_args[@]}" \
			--formatter junit "${files[@]}" > "$xml" 2> "$log"
	) || true
	flaky_parse_junit < "$xml" > "$out/$run.tsv"
	_flaky_require_rows "$run"
}

# JUnitの行が1つもない実行 (batsが死んだ、条件の下で起動しなかった) を
# 比較から消してはいけない
# 空のTSVを落とすと、何も変わっていないというレポートになってしまう
# skippedとして記録し、読むべきログを示す
_flaky_require_rows() {
	local run=$1
	[[ -s $out/$run.tsv ]] && return 0
	rm -f "$out/$run.tsv"
	echo "no results from $run (bats wrote no JUnit rows); see logs/$run.log" \
		>> "$out/skipped"
	return 2  # スキップした条件と同じ扱いにし、他の実行は数える
}

# $1 = JUnitでエスケープされたテスト名
# その名前だけに一致する固定されたEREを出す
flaky_name_regex() {
	local name=$1
	name=${name//&lt;/<}
	name=${name//&gt;/>}
	name=${name//&quot;/\"}
	name=${name//&#39;/\'}
	# &ではなく\&にする
	# bash 5.2のpatsub_replacementでは、置換文字列の裸の&が一致部分を意味する
	name=${name//&amp;/\&}
	printf '^%s$' "$(printf '%s' "$name" | sed -e 's/[][\\.^$*+?(){}|/]/\\&/g')"
}

# isolate: テストごとに1つのbatsプロセスを立て、xargsで並列に走らせる
_flaky_isolate() {
	local run=$1
	shift
	local f list="$out/logs/$run.tests"
	: > "$list"
	# 各ファイルを通常の1回走らせてテストを列挙する
	for f in "$@"; do
		"${_flaky_bats_cmd[@]}" --formatter junit "$f" 2> /dev/null \
			| flaky_parse_junit | cut -f2 \
			| while IFS= read -r name; do
				printf '%s\t%s\n' "$f" "$name"
			done >> "$list"
	done
	mkdir -p "$out/isolate-$run"
	# 各行は file<TAB>name
	# nameはXMLエスケープ済みなので、5つのエンティティを戻し、
	# --filterで完全一致させるため正規表現としてエスケープする
	local i=0 one re
	# shellcheck disable=SC2016  # expanded by the inner bash, per test
	one='$BATS_CMD --formatter junit --filter "$3" "$2" \
		> "$OUT/isolate-$RUN/$1.xml" 2> /dev/null || true'
	while IFS=$'\t' read -r f name; do
		i=$((i + 1))
		re=$(flaky_name_regex "$name")
		printf '%s\0%s\0%s\0' "$i" "$f" "$re"
	done < "$list" | xargs -0 -n 3 -P "${jobs:-4}" bash -c "$one" _
	cat "$out/isolate-$run"/*.xml 2> /dev/null | flaky_parse_junit \
		> "$out/$run.tsv"
}

#--- Main ---------------------------------------------------------------------

main() {
	local conditions=$FLAKY_DEFAULT runs=1 strict=false prefix=''
	local compare=false
	local -a files=() log_dirs=()
	seed=1 jobs=4 out=''
	repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

	while (($#)); do
		case $1 in
			--conditions | --runs | --seed | --jobs \
				| --out | --prefix)
				if (($# < 2)); then
					echo "$1 needs a value" >&2
					return 1
				fi
				;;
		esac
		case $1 in
			--conditions) conditions=$2; shift 2 ;;
			--runs) runs=$2; shift 2 ;;
			--seed) seed=$2; shift 2 ;;
			--jobs) jobs=$2; shift 2 ;;
			--out) out=$2; shift 2 ;;
			--prefix) prefix=$2; shift 2 ;;
			--compare) compare=true; shift ;;
			--strict) strict=true; shift ;;
			--list) flaky_conditions; return 0 ;;
			-h | --help)
				sed -n '2,/^#====/p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'
				return 0
				;;
			-*) echo "unknown option: $1" >&2; return 1 ;;
			*) files+=("$(readlink -f "$1")"); shift ;;
		esac
	done

	if $compare; then
		# 位置引数は以前の実行の結果ディレクトリ
		[[ -n $out ]] || out=$(mktemp -d "${TMPDIR:-/tmp}/flaky-check.XXXXXX")
		mkdir -p "$out"
		: > "$out/skipped"
		local d
		local -a tsvs=()
		for d in "${files[@]}"; do
			tsvs+=("$d"/*.tsv)
			[[ -s $d/skipped ]] && cat "$d/skipped" >> "$out/skipped"
		done
		log_dirs=("${files[@]}")
		_flaky_finish "${tsvs[@]}"
		return
	fi

	if ((${#files[@]} == 0)); then
		files=("$repo"/tests/*.bats)
	fi
	[[ -n $out ]] || out=$(mktemp -d "${TMPDIR:-/tmp}/flaky-check.XXXXXX")
	out=$(readlink -f "$out")
	mkdir -p "$out/junit" "$out/logs"
	: > "$out/skipped"

	_flaky_bats
	export BATS_CMD="${_flaky_bats_cmd[*]}" OUT="$out"

	local cond i run
	local IFS=,
	for cond in $conditions; do
		IFS=$' \t\n'
		for ((i = 1; i <= runs; i++)); do
			run=${prefix:+$prefix-}$cond
			((runs > 1)) && run="$run.$i"
			export RUN="$run"
			echo "[flaky-check] $run ..." >&2
			_flaky_run "$cond" "$run" "${files[@]}" || {
				(($? == 1)) && return 1
			}
		done
		IFS=,
	done
	IFS=$' \t\n'

	log_dirs=("$out")
	_flaky_finish "$out"/*.tsv
}

# 与えたTSVを比較し、totals、diff、report.mdを$outに書く
_flaky_finish() {
	local -a tsvs=()
	local t
	for t in "$@"; do
		# 再利用したディレクトリには前の比較結果が残っている
		case ${t##*/} in totals.tsv | diff.tsv) continue ;; esac
		[[ -s $t ]] && tsvs+=("$t")
	done
	if ((${#tsvs[@]} == 0)); then
		echo 'no results' >&2
		return 1
	fi
	flaky_totals "${tsvs[@]}" > "$out/totals.tsv"
	flaky_diff "${tsvs[@]}" > "$out/diff.tsv"
	# batsはテストを数えてから実行する
	# ヒアドキュメント内の@test行をbats 1.10が登録して見つけられない場合など、
	# 実行されなかったテストはJUnitレポートに出ないので差分にも現れない
	# 実行ログに出るbats自身の警告だけが手掛かりになる
	local d log
	: > "$out/warnings"
	for d in "${log_dirs[@]}"; do
		for log in "$d"/logs/*.log; do
			[[ -f $log ]] || continue
			grep -hE 'instead of expected|unknown test name' "$log" \
				| sed "s|^|$(basename "$log" .log): |" >> "$out/warnings"
		done
	done
	{
		flaky_report "$out/totals.tsv" < "$out/diff.tsv"
		if [[ -s $out/warnings ]]; then
			echo
			echo 'bats warnings (tests counted but not run):'
			sort -u "$out/warnings" | sed 's/^/- /'
		fi
		if [[ -s $out/skipped ]]; then
			echo
			echo 'Not run here:'
			sed 's/^/- /' "$out/skipped"
		fi
	} > "$out/report.md"
	cat "$out/report.md"
	echo >&2
	echo "[flaky-check] results in $out" >&2
	if $strict && [[ -s $out/diff.tsv ]]; then
		return 1
	fi
	return 0
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -o pipefail
	main "$@"
	exit
fi
