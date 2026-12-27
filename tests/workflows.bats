#!/usr/bin/env bats
#
# @file workflows.bats
# @brief .github/workflowsが固定バージョンと不変のアクション参照を使用することの確認
# @note 固定バージョンはscripts/setup/detect-host.shの既定値のみで指定する
#

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"
WORKFLOWS="$SCRIPT_DIR/.github/workflows"

@test "workflows: CI builds do not override the pinned Claude version" {
	run grep -n -- '--claude-version' "$WORKFLOWS"/*.yml
	[[ $status -eq 1 ]]
}

@test "workflows: remote actions use immutable commit SHAs" {
	local lines line value
	lines=$(grep -hE '^[[:space:]]*(-[[:space:]]*)?uses:' "$WORKFLOWS"/*.yml)
	[[ -n $lines ]]
	while IFS= read -r line; do
		value=${line#*uses:}
		value=${value%%#*}
		value=${value//[[:space:]]/}
		[[ $value == ./* || $value =~ ^[^@]+@[0-9a-f]{40}$ ]] || {
			echo "workflow action is not pinned to a full SHA: $line" >&2
			return 1
		}
	done <<< "$lines"
}
