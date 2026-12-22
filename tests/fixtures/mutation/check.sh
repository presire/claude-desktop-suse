# shellcheck shell=bash
# tests/mutation-test.bats用のフィクスチャ。is_big()は下のテストで
# 固定しているので、そのrelopミュータントはkilledになる。
# greeting()の文字列はどこでも検査しないので、空にするとsurviveする。

is_big() {
	[[ $1 -gt 10 ]]
}

greeting() {
	echo 'hello'
}
