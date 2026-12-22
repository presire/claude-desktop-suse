#!/usr/bin/env bats
#
# @file check.bats
# @brief ミューテーションテスト用フィクスチャのテスト (../check.sh参照)

setup() {
	# shellcheck source=tests/fixtures/mutation/check.sh
	source "$BATS_TEST_DIRNAME/../check.sh"
}

@test "is_big: 20 is big" {
	is_big 20
}

@test "is_big: 5 is not big" {
	! is_big 5
}

@test "greeting: prints something" {
	run greeting
	[[ $status -eq 0 ]]
}
