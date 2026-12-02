#!/usr/bin/env bats
#
# test-fix-e2e-no-new-ui.bats
# Issue #1333: the fix-e2e prompt must forbid adding unrequested
# user-visible UI and tell the agent to adjust the spec instead.

load 'helpers/test-helper.bash'

setup() {
	setup_test_env
	PROMPT_BLOCK=$(awk '/e2e_fix_prompt="E2E tests for issue/,/^Commit your changes\."$/' \
		"$ORCHESTRATOR_SCRIPT")
}

@test "fix-e2e prompt block is extractable" {
	[[ -n "$PROMPT_BLOCK" ]]
}

@test "fix-e2e prompt states the no-new-UI rule" {
	[[ "$PROMPT_BLOCK" == *"NEVER add a user-visible UI element"* ]]
}

@test "fix-e2e prompt allows adjusting the spec instead" {
	[[ "$PROMPT_BLOCK" == *"adjust the spec instead"* ]]
}
