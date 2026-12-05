#!/usr/bin/env bats
#
# test-soft-fail-convergence.bats
# Tests for configurable limits, oscillation detection, wall-clock timeout,
# and soft-fail behavior
#

load 'helpers/test-helper.bash'

setup() {
	setup_test_env

	export ISSUE_NUMBER=123
	export BASE_BRANCH=test
	export STATUS_FILE="$TEST_TMP/status.json"
	export LOG_BASE="$TEST_TMP/logs/test"
	export LOG_FILE="$LOG_BASE/orchestrator.log"
	export STAGE_COUNTER=0

	mkdir -p "$LOG_BASE/stages" "$LOG_BASE/context"

	# Wall-clock and soft-fail variables not sourced from platform.sh
	ORCHESTRATOR_START_EPOCH=$(date +%s)
	DEGRADED_STAGES=()

	source_orchestrator_functions
	init_status
}

teardown() {
	teardown_test_env
}

# =============================================================================
# CONFIGURABLE ITERATION LIMITS
# =============================================================================

@test "MAX_QUALITY_ITERATIONS can be overridden by env var" {
	# The ${VAR:-default} pattern means pre-exported env vars win.
	# Verify by setting before sourcing platform.sh in a subshell.
	local result
	result=$(
		export MAX_QUALITY_ITERATIONS=3
		source "$TEST_TMP/.claude/config/platform.sh" 2>/dev/null
		printf '%s' "$MAX_QUALITY_ITERATIONS"
	)
	[ "$result" -eq 3 ]
}

@test "MAX_TEST_ITERATIONS can be overridden by env var" {
	local result
	result=$(
		export MAX_TEST_ITERATIONS=4
		source "$TEST_TMP/.claude/config/platform.sh" 2>/dev/null
		printf '%s' "$MAX_TEST_ITERATIONS"
	)
	[ "$result" -eq 4 ]
}

@test "MAX_PR_REVIEW_ITERATIONS can be overridden by env var" {
	local result
	result=$(
		export MAX_PR_REVIEW_ITERATIONS=1
		source "$TEST_TMP/.claude/config/platform.sh" 2>/dev/null
		printf '%s' "$MAX_PR_REVIEW_ITERATIONS"
	)
	[ "$result" -eq 1 ]
}

@test "MAX_ORCHESTRATOR_WALL_TIME can be overridden by env var" {
	local result
	result=$(
		export MAX_ORCHESTRATOR_WALL_TIME=7200
		source "$TEST_TMP/.claude/config/platform.sh" 2>/dev/null
		printf '%s' "$MAX_ORCHESTRATOR_WALL_TIME"
	)
	[ "$result" -eq 7200 ]
}

@test "defaults are used when env vars not set" {
	# setup() already sourced with no overrides -- check default values
	[ "$MAX_QUALITY_ITERATIONS" -eq 5 ]
	[ "$MAX_TEST_ITERATIONS" -eq 7 ]
	[ "$MAX_PR_REVIEW_ITERATIONS" -eq 2 ]
	# platform.sh sets MAX_ORCHESTRATOR_WALL_TIME=10800 (3h) before the
	# orchestrator's own ${VAR:-14640} default runs, so the orchestrator
	# default is a no-op and the effective runtime value is platform's 10800.
	[ "$MAX_ORCHESTRATOR_WALL_TIME" -eq 10800 ]
}

@test "iteration limits are not declared readonly in orchestrator" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# These should use the ${VAR:-default} pattern, not readonly
	[[ "$script_content" != *'readonly MAX_QUALITY_ITERATIONS'* ]]
	[[ "$script_content" != *'readonly MAX_TEST_ITERATIONS'* ]]
	[[ "$script_content" != *'readonly MAX_PR_REVIEW_ITERATIONS'* ]]
	[[ "$script_content" != *'readonly MAX_ORCHESTRATOR_WALL_TIME'* ]]
}

@test "iteration limits use env-override pattern in orchestrator" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'MAX_QUALITY_ITERATIONS="${MAX_QUALITY_ITERATIONS:-5}"'* ]]
	[[ "$script_content" == *'MAX_TEST_ITERATIONS="${MAX_TEST_ITERATIONS:-7}"'* ]]
	[[ "$script_content" == *'MAX_PR_REVIEW_ITERATIONS="${MAX_PR_REVIEW_ITERATIONS:-2}"'* ]]
	[[ "$script_content" == *'MAX_ORCHESTRATOR_WALL_TIME="${MAX_ORCHESTRATOR_WALL_TIME:-14640}"'* ]]
}

# =============================================================================
# WALL-CLOCK TIMEOUT
# =============================================================================

@test "check_wall_timeout is defined" {
	[ "$(type -t check_wall_timeout)" = "function" ]
}

@test "check_wall_timeout returns 0 when within time limit" {
	ORCHESTRATOR_START_EPOCH=$(date +%s)
	MAX_ORCHESTRATOR_WALL_TIME=3600
	check_wall_timeout
}

@test "check_wall_timeout returns 1 when time exceeded" {
	ORCHESTRATOR_START_EPOCH=$(( $(date +%s) - 7200 ))
	MAX_ORCHESTRATOR_WALL_TIME=3600
	run check_wall_timeout
	[ "$status" -eq 1 ]
}

@test "check_wall_timeout returns 0 at exact boundary" {
	local now
	now=$(date +%s)
	# Set start to exactly MAX_ORCHESTRATOR_WALL_TIME ago
	# The check is strictly greater-than, so equal should pass.
	# Pass "$now" as the injected current time so the function reuses
	# this single clock read instead of calling `date +%s` again --
	# a second real-clock read here could tick past the 3600s boundary
	# between the two reads and make this test flaky.
	ORCHESTRATOR_START_EPOCH=$(( now - 3600 ))
	MAX_ORCHESTRATOR_WALL_TIME=3600
	check_wall_timeout "$now"
}

@test "check_wall_timeout returns 1 one second past boundary" {
	local now
	now=$(date +%s)
	ORCHESTRATOR_START_EPOCH=$(( now - 3601 ))
	MAX_ORCHESTRATOR_WALL_TIME=3600
	run check_wall_timeout
	[ "$status" -eq 1 ]
}

@test "check_wall_timeout accepts an injected current time instead of the clock" {
	# No dependency on the real clock: start epoch and "now" are both
	# fixed, arbitrary values far from the actual current time.
	ORCHESTRATOR_START_EPOCH=1000000000
	MAX_ORCHESTRATOR_WALL_TIME=3600

	# Injected now is within budget (elapsed == 3600, boundary passes).
	run check_wall_timeout 1000003600
	[ "$status" -eq 0 ]

	# Injected now is past budget (elapsed == 3601).
	run check_wall_timeout 1000003601
	[ "$status" -eq 1 ]
}

@test "check_wall_timeout falls back to the real clock when no time is injected" {
	ORCHESTRATOR_START_EPOCH=$(date +%s)
	MAX_ORCHESTRATOR_WALL_TIME=3600
	run check_wall_timeout
	[ "$status" -eq 0 ]
}

@test "check_wall_timeout excludes rate-limit sleep since the run started" {
	ORCHESTRATOR_START_EPOCH=1000000000
	MAX_ORCHESTRATOR_WALL_TIME=3600
	printf '%s %s\n' 1000000500 1000001500 > "$LOG_BASE/rate-limit-sleeps.log"

	# elapsed 4000 - slept 1000 = 3000 -> within budget
	run check_wall_timeout 1000004000
	[ "$status" -eq 0 ]
	[[ "$output" == *"excluded 1000s"* ]]
}

@test "check_wall_timeout still times out when sleep does not cover the overage" {
	ORCHESTRATOR_START_EPOCH=1000000000
	MAX_ORCHESTRATOR_WALL_TIME=3600
	printf '%s %s\n' 1000000500 1000000600 > "$LOG_BASE/rate-limit-sleeps.log"

	# elapsed 4000 - slept 100 = 3900 > 3600
	run check_wall_timeout 1000004000
	[ "$status" -eq 1 ]
	[[ "$output" == *"3900s elapsed"* ]]
}

@test "check_wall_timeout ignores sleeps that ended before the run started" {
	ORCHESTRATOR_START_EPOCH=1000000000
	MAX_ORCHESTRATOR_WALL_TIME=3600
	printf '%s %s\n' 999999000 1000000000 > "$LOG_BASE/rate-limit-sleeps.log"

	run check_wall_timeout 1000004000
	[ "$status" -eq 1 ]
}

# =============================================================================
# DEGRADED_STAGES TRACKING
# =============================================================================

@test "DEGRADED_STAGES array is initialized empty" {
	declare -a DEGRADED_STAGES=()
	[ ${#DEGRADED_STAGES[@]} -eq 0 ]
}

@test "DEGRADED_STAGES accumulates entries" {
	declare -a DEGRADED_STAGES=()
	DEGRADED_STAGES+=("quality:max_iterations:main:iter=5")
	DEGRADED_STAGES+=("test:max_iterations:iter=7")
	[ ${#DEGRADED_STAGES[@]} -eq 2 ]
	[[ "${DEGRADED_STAGES[0]}" == "quality:max_iterations:main:iter=5" ]]
	[[ "${DEGRADED_STAGES[1]}" == "test:max_iterations:iter=7" ]]
}

@test "DEGRADED_STAGES is declared as array in orchestrator" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'declare -a DEGRADED_STAGES=()'* ]]
}

@test "quality loop adds to DEGRADED_STAGES on max iterations" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'DEGRADED_STAGES+=("quality:max_iterations:'* ]]
}

@test "test loop adds to DEGRADED_STAGES on max iterations" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'DEGRADED_STAGES+=("test:max_iterations:'* ]]
}

@test "pr review adds to DEGRADED_STAGES on max iterations" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'DEGRADED_STAGES+=("pr_review:max_iterations:'* ]]
}

@test "wall timeout adds to DEGRADED_STAGES in quality loop" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'DEGRADED_STAGES+=("quality:wall_timeout:'* ]]
}

@test "wall timeout adds to DEGRADED_STAGES in test loop" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'DEGRADED_STAGES+=("test:wall_timeout:'* ]]
}

@test "wall timeout adds to DEGRADED_STAGES in pr review" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'DEGRADED_STAGES+=("pr_review:wall_timeout'* ]]
}

# =============================================================================
# NO MID-LOOP HARD EXIT (soft-fail replaces hard exit)
#
# Historically the quality/test/pr loops hard-failed with `exit 2` when they
# exceeded their iteration budget; that was replaced with the soft-fail pattern
# (break + DEGRADED_STAGES) so the pipeline continues to PR/merge reporting.
# Issue #577 reintroduces a TERMINAL `exit 2` at the merge gate for the
# completed_partial state (after the PR exists) — a distinct non-zero exit so
# batch metrics and operators can tell a partial delivery from an error or a
# full success.  Issue #583/#590 adds a SECOND terminal `exit 2` in the
# parent-shell budget guard (_halt_if_budget_exceeded → set_final_state
# "budget_exceeded"; exit 2), which halts the whole run when the token/cost
# ceiling is breached — again a run-halt, not a mid-loop hard-fail.  These
# tests guard the original invariant (loops soft-fail) while permitting those
# two terminal exits, and only those two.
# =============================================================================

@test "every exit 2 is a terminal run-halt (completed_partial or budget_exceeded)" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# Exactly two line-terminal `exit 2` sites may remain — the completed_partial
	# merge gate (#577) and the budget_exceeded run halt (#583/#590).
	local exit2_count
	exit2_count=$(grep -c 'exit 2$' "$ORCHESTRATOR_SCRIPT" || true)
	[ "$exit2_count" -eq 2 ]

	# Each terminal state's set_final_state must be immediately followed by an
	# `exit 2` (its next exit is exit 2), i.e. both exits are terminal run-halts
	# and neither is a mid-loop hard-fail.  Two accounted-for terminal exits +
	# a total count of exactly two ⇒ no unaccounted mid-loop exit 2 remains.
	local partial_pos budget_pos next_exit

	partial_pos=$(grep -n 'set_final_state "completed_partial"' <<< "$script_content" \
		| tail -1 | cut -d: -f1)
	next_exit=$(awk "NR>$partial_pos && /exit [0-9]/{ print; exit }" <<< "$script_content")
	[[ "$next_exit" == *'exit 2'* ]]

	budget_pos=$(grep -n 'set_final_state "budget_exceeded"' <<< "$script_content" \
		| tail -1 | cut -d: -f1)
	next_exit=$(awk "NR>$budget_pos && /exit [0-9]/{ print; exit }" <<< "$script_content")
	[[ "$next_exit" == *'exit 2'* ]]
}

@test "orchestrator uses soft-fail pattern in loops (not a mid-loop exit 2)" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# Soft-fail means the quality/test/pr loops break and add to DEGRADED_STAGES
	# rather than hard-exiting.
	[[ "$script_content" == *"DEGRADED_STAGES"* ]]
	[[ "$script_content" == *'DEGRADED_STAGES+=("quality:max_iterations:'* ]]
	[[ "$script_content" == *'DEGRADED_STAGES+=("quality:convergence_failure:'* ]]

	# No more than the two terminal run-halt exit 2 sites (completed_partial +
	# budget_exceeded) may exist; any third would be a mid-loop hard-fail.
	local exit2_count
	exit2_count=$(grep -c 'exit 2$' "$ORCHESTRATOR_SCRIPT" || true)
	[ "$exit2_count" -le 2 ]
}

# =============================================================================
# DEGRADED_STAGES REPORTING
# =============================================================================

@test "main function checks DEGRADED_STAGES length for final reporting" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'${#DEGRADED_STAGES[@]}'* ]]
}

@test "DEGRADED_STAGES are serialised to JSON for status reporting" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# The orchestrator converts DEGRADED_STAGES to JSON array
	[[ "$script_content" == *'DEGRADED_STAGES[@]}'* ]]
	[[ "$script_content" == *'jq'* ]]
}

# =============================================================================
# PR-CHANGED TEST FILE DETECTION ON BASH SCOPE (#636)
#
# The test loop only dispatches a fix agent for failures it believes belong to
# the PR.  Under `bash` scope changed_test_files used to be empty by
# construction, so every bats failure was reclassified "pre-existing" and the
# loop reported complete.  These tests pin the detection AND the inference:
# an empty changed_test_files may only mean "no PR-owned failures" when
# detection was actually attempted for the active scope.
# =============================================================================

# Build a throwaway git repo on `main` for run_test_loop to diff against.
_setup_test_loop_repo() {
	mkdir -p "$TEST_TMP/repo"
	cd "$TEST_TMP/repo" || return 1
	git init -q
	git config user.email "test@example.com"
	git config user.name "Test"
	git checkout -q -b main
	printf 'initial\n' > README.md
	git add README.md
	git commit -q -m "initial"
	export BASE_BRANCH=main
}

# Install a run_stage stub that fails the first test iteration with
# $1 (a JSON failures array) and passes every later iteration, recording
# fix-agent dispatch in $FIX_CALLED_FILE.
_install_failing_then_passing_run_stage() {
	local failures_json="$1"

	FIX_CALLED_FILE="$TEST_TMP/fix_called"
	TEST_ITER_FILE="$TEST_TMP/test_iters"
	export FIX_CALLED_FILE TEST_ITER_FILE
	printf 'false\n' > "$FIX_CALLED_FILE"
	printf '0\n' > "$TEST_ITER_FILE"

	STUB_FAILURES_JSON="$failures_json"
	export STUB_FAILURES_JSON

	run_stage() {
		local stage_name="$1"
		local count
		case "$stage_name" in
			test-iter-*)
				count=$(< "$TEST_ITER_FILE")
				count=$((count + 1))
				printf '%s\n' "$count" > "$TEST_ITER_FILE"
				if (( count <= 1 )); then
					printf '%s' "{\"status\":\"success\",\"output\":{\"result\":\"failed\",\"failures\":$STUB_FAILURES_JSON,\"summary\":\"failures\",\"validation_result\":\"skipped\"}}"
				else
					printf '%s' '{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"Validated"}}'
				fi
				;;
			fix-tests-*)
				printf 'true\n' > "$FIX_CALLED_FILE"
				printf '%s' '{"status":"success","output":{"summary":"Fixed"}}'
				;;
			*)
				printf '%s' '{"status":"success","output":{"summary":"noop"}}'
				;;
		esac
	}
	export -f run_stage

	comment_issue() { :; }
	export -f comment_issue
}

@test "bash scope: failure in a PR-changed .bats file dispatches the fix agent" {
	_setup_test_loop_repo
	git checkout -q -b feature-bats-red

	mkdir -p tests
	printf '@test "red" { false; }\n' > tests/new-suite.bats
	git add tests/new-suite.bats
	git commit -q -m "add failing bats suite"

	_install_failing_then_passing_run_stage \
		'[{"title":"new-suite","description":"not ok 1 red"}]'

	run_test_loop "$TEST_TMP/repo" "feature-bats-red" "" "bash"

	expect_ok "fix agent must be dispatched for a failure in a PR-changed .bats file" \
		test "$(< "$FIX_CALLED_FILE")" = "true"
	expect_not_ok "loop must not declare the failure pre-existing" \
		grep -q "All test failures are pre-existing" "$LOG_FILE"
}

@test "bash scope: failure in an untouched suite is still skipped as pre-existing" {
	_setup_test_loop_repo
	git checkout -q -b feature-bash-no-tests

	mkdir -p .claude/scripts
	printf '#!/usr/bin/env bash\ntrue\n' > .claude/scripts/helper.sh
	git add .claude/scripts/helper.sh
	git commit -q -m "shell change without touching any bats file"

	_install_failing_then_passing_run_stage \
		'[{"title":"untouched-suite","description":"not ok 1 pre-existing"}]'

	run_test_loop "$TEST_TMP/repo" "feature-bash-no-tests" "" "bash"

	expect_ok "fix agent must not be dispatched when the PR changed no .bats file" \
		test "$(< "$FIX_CALLED_FILE")" = "false"
	expect_ok "loop must log the pre-existing skip" \
		grep -q "pre-existing failure" "$LOG_FILE"
}

@test "bash scope: #631 replay — 5 failures with one in a PR-added bats file dispatch the fix agent" {
	# Replay of run issue-631-20260728-121943, which logged
	#   "No changed test files found — falling back to --changedSince=main"
	#   "Skipping 5 pre-existing failure(s)"
	#   "Test loop complete."
	# while one of the 5 was tests/marketplace-smoke.bats, added by that PR.
	_setup_test_loop_repo
	git checkout -q -b feature-631-replay

	mkdir -p tests .claude/scripts
	printf '@test "consumer" { false; }\n' > tests/marketplace-smoke.bats
	printf '#!/usr/bin/env bash\ntrue\n' > .claude/scripts/issue-body-lib.sh
	git add tests/marketplace-smoke.bats .claude/scripts/issue-body-lib.sh
	git commit -q -m "issue 631 tasks"

	_install_failing_then_passing_run_stage \
		'[{"title":"comment_issue","description":"pre-existing"},
		  {"title":"comment_pr","description":"pre-existing"},
		  {"title":"issue_num guard","description":"pre-existing"},
		  {"title":"writing-agents SKILL.md","description":"pre-existing"},
		  {"title":"bundle: issue-body-lib validates a consumer agent","description":"assert_issue_valid: unknown agent: consumer-only-agent"}]'

	run_test_loop "$TEST_TMP/repo" "feature-631-replay" "" "bash"

	expect_ok "fix agent must be dispatched when a PR-added bats suite is red" \
		test "$(< "$FIX_CALLED_FILE")" = "true"
	expect_not_ok "loop must not short-circuit as all-pre-existing" \
		grep -q "All test failures are pre-existing" "$LOG_FILE"
}

@test "pre-existing skip requires detection to have been attempted for the scope" {
	# `frontend` scope never populates changed_test_files, so an empty value
	# carries no information.  Inferring "no PR-owned failures" from emptiness
	# alone must not resurrect: failures have to reach the fix agent.
	_setup_test_loop_repo
	git checkout -q -b feature-scope-without-detection

	printf 'export const Button = () => null;\n' > Button.tsx
	git add Button.tsx
	git commit -q -m "frontend change"

	_install_failing_then_passing_run_stage \
		'[{"title":"Button","description":"render failure"}]'

	run_test_loop "$TEST_TMP/repo" "feature-scope-without-detection" "" "frontend"

	expect_ok "empty changed_test_files must not imply pre-existing when detection never ran" \
		test "$(< "$FIX_CALLED_FILE")" = "true"
}

# =============================================================================
# NARROWED BASH COMMAND ATTRIBUTION (#686)
#
# #686 narrows _build_bash_test_command to the PR-changed BATS suites instead
# of running the full 2,425-test suite every iteration. The failure-attribution
# logic above (#636) keys off changed_test_files alone, never off which
# command actually ran, so a narrowed command must be routed through that SAME
# path a full-suite run uses -- no separate "narrowed" skip branch may exist.
# _build_bash_test_command is stubbed here to stand in for the narrowed
# builder (tasks 1/2), so this pins the wiring ahead of/independent of that
# builder change: whatever command it returns must (a) reach the agent
# prompt verbatim and (b) have its reported failures dispatched to the fix
# agent with no pre-existing skip.
# =============================================================================

# Stand in for #686 tasks 1/2's narrowed builder: return a single targeted
# suite invocation instead of the full-directory glob.
#
# NOTE: the replacement command must be exported as a plain variable, not
# captured as a `local` -- a `local` goes out of scope the moment this
# function returns, so the nested function body would expand it to empty
# at call time rather than at definition time (bash has no closures).
_stub_narrowed_bash_test_command() {
	NARROWED_BASH_TEST_COMMAND="$1"
	export NARROWED_BASH_TEST_COMMAND
	_build_bash_test_command() { printf '%s\n' "$NARROWED_BASH_TEST_COMMAND"; }
	export -f _build_bash_test_command
}

# Like _install_failing_then_passing_run_stage, but also captures the
# test-iter-1 prompt (arg 2) so a test can assert the narrowed command was
# actually embedded in what the agent is told to run.
_install_failing_then_passing_run_stage_capture_prompt() {
	local failures_json="$1"

	FIX_CALLED_FILE="$TEST_TMP/fix_called"
	TEST_ITER_FILE="$TEST_TMP/test_iters"
	PROMPT_CAPTURE_FILE="$TEST_TMP/captured_prompt"
	export FIX_CALLED_FILE TEST_ITER_FILE PROMPT_CAPTURE_FILE
	printf 'false\n' > "$FIX_CALLED_FILE"
	printf '0\n' > "$TEST_ITER_FILE"
	: > "$PROMPT_CAPTURE_FILE"

	STUB_FAILURES_JSON="$failures_json"
	export STUB_FAILURES_JSON

	run_stage() {
		local stage_name="$1"
		local prompt="$2"
		local count
		case "$stage_name" in
			test-iter-*)
				count=$(< "$TEST_ITER_FILE")
				count=$((count + 1))
				printf '%s\n' "$count" > "$TEST_ITER_FILE"
				if (( count <= 1 )); then
					printf '%s' "$prompt" > "$PROMPT_CAPTURE_FILE"
					printf '%s' "{\"status\":\"success\",\"output\":{\"result\":\"failed\",\"failures\":$STUB_FAILURES_JSON,\"summary\":\"failures\",\"validation_result\":\"skipped\"}}"
				else
					printf '%s' '{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"Validated"}}'
				fi
				;;
			fix-tests-*)
				printf 'true\n' > "$FIX_CALLED_FILE"
				printf '%s' '{"status":"success","output":{"summary":"Fixed"}}'
				;;
			*)
				printf '%s' '{"status":"success","output":{"summary":"noop"}}'
				;;
		esac
	}
	export -f run_stage

	comment_issue() { :; }
	export -f comment_issue
}

@test "narrowed bash command: failure from a targeted suite is attributed to the PR, not skipped as pre-existing" {
	_setup_test_loop_repo
	git checkout -q -b feature-narrowed-bats

	mkdir -p tests
	printf '@test "red" { false; }\n' > tests/new-suite.bats
	git add tests/new-suite.bats
	git commit -q -m "add failing bats suite"

	_stub_narrowed_bash_test_command "bash run-tests.sh new-suite.bats && bats tests/new-suite.bats"
	_install_failing_then_passing_run_stage_capture_prompt \
		'[{"title":"new-suite","description":"not ok 1 red"}]'

	run_test_loop "$TEST_TMP/repo" "feature-narrowed-bats" "" "bash"

	expect_ok "the narrowed command must reach the agent verbatim" \
		grep -qF "bash run-tests.sh new-suite.bats && bats tests/new-suite.bats" \
			"$PROMPT_CAPTURE_FILE"
	expect_ok "fix agent must be dispatched for a failure surfaced by the narrowed command" \
		test "$(< "$FIX_CALLED_FILE")" = "true"
	expect_not_ok "no pre-existing skip path may fire for a narrowed-command failure" \
		grep -q "pre-existing failure" "$LOG_FILE"
	expect_not_ok "no pre-existing skip path may fire for a narrowed-command failure" \
		grep -q "All test failures are pre-existing" "$LOG_FILE"
}

# Unlike the test above (which stubs _build_bash_test_command to pin
# downstream attribution), this exercises the REAL builder end-to-end: the
# caller must pass changed_test_files into it, and the resulting command —
# not just the changed-file list — must be what gets logged and embedded in
# the agent prompt.
@test "bash scope: run_test_loop passes changed_test_files into the real builder and logs the narrowed command" {
	_setup_test_loop_repo

	# A pre-existing suite already on main, untouched by the PR.
	mkdir -p tests
	printf '@test "pre-existing" { true; }\n' > tests/other-suite.bats
	git add tests/other-suite.bats
	git commit -q -m "pre-existing suite on main"

	git checkout -q -b feature-narrowed-real-builder
	printf '@test "red" { false; }\n' > tests/new-suite.bats
	git add tests/new-suite.bats
	git commit -q -m "add failing bats suite"

	_install_failing_then_passing_run_stage_capture_prompt \
		'[{"title":"new-suite","description":"not ok 1 red"}]'

	run_test_loop "$TEST_TMP/repo" "feature-narrowed-real-builder" "" "bash"

	expect_ok "the real builder's narrowed command must reach the agent prompt" \
		grep -qF "tests/new-suite.bats" "$PROMPT_CAPTURE_FILE"
	expect_not_ok "the narrowed command must not fall back to the full tests/ glob" \
		grep -qF "tests/*.bats" "$PROMPT_CAPTURE_FILE"
	expect_not_ok "the narrowed command must not include the untouched pre-existing suite" \
		grep -qF "tests/other-suite.bats" "$PROMPT_CAPTURE_FILE"
	expect_ok "the log must show the narrowed command, not only the changed-file list" \
		grep -q "Narrowed BATS command" "$LOG_FILE"
	expect_ok "the logged narrowed command must target the changed suite" \
		grep -q "Narrowed BATS command:.*tests/new-suite.bats" "$LOG_FILE"
}

# No changed .bats file + runner present: the loop defers the suite to
# main()'s full-suite check. The test stage still runs (STEP 2 validation
# stays) with no suite command and bats_result 'skipped' requested.
@test "bash scope: deferred suite still runs the test stage with no suite command and bats_result skipped" {
	_setup_test_loop_repo
	mkdir -p .claude/scripts/implement-issue-test
	printf '#!/usr/bin/env bash\n' > .claude/scripts/implement-issue-test/run-tests.sh
	git add .claude
	git commit -q -m "runner on main"

	git checkout -q -b feature-deferred
	printf '#!/usr/bin/env bash\necho changed\n' > .claude/scripts/thing.sh
	git add .claude
	git commit -q -m "change a script only"

	STAGE_CALLS="$TEST_TMP/stage_calls"
	PROMPT_CAPTURE_FILE="$TEST_TMP/deferred_prompt"
	export STAGE_CALLS PROMPT_CAPTURE_FILE
	: > "$STAGE_CALLS"
	run_stage() {
		printf '%s\n' "$1" >> "$STAGE_CALLS"
		printf '%s' "$2" > "$PROMPT_CAPTURE_FILE"
		printf '%s' '{"status":"success","output":{"result":"passed","summary":"x","validation_result":"passed","bats_result":"skipped"}}'
	}
	export -f run_stage
	comment_issue() { :; }
	export -f comment_issue

	run_test_loop "$TEST_TMP/repo" "feature-deferred" "" "bash"
	local rc=$?

	[[ "$rc" -eq 0 ]]
	[[ "$(wc -l < "$STAGE_CALLS")" -eq 1 ]]
	[[ "${DEGRADED_STAGES[*]:-}" != *bats_incomplete* ]]
	grep -q "deferring the suite" "$LOG_FILE"
	grep -qF "NO SUITE COMMAND" "$PROMPT_CAPTURE_FILE"
	grep -qF "(the BATS suite is deferred)" "$PROMPT_CAPTURE_FILE"
	grep -qF "Set bats_result to 'skipped'" "$PROMPT_CAPTURE_FILE"
	grep -qF "STEP 2 — TEST VALIDATION" "$PROMPT_CAPTURE_FILE"
	expect_not_ok "deferred prompt must not name the root suite runner" \
		grep -qF "run-tests.sh" "$PROMPT_CAPTURE_FILE"
	expect_not_ok "deferred prompt must not carry a bats invocation" \
		grep -qE '(^|[^[:alnum:]_-])bats[[:space:]]' "$PROMPT_CAPTURE_FILE"
	expect_not_ok "deferred prompt must not carry a tests/*.bats glob" \
		grep -qF ".bats" "$PROMPT_CAPTURE_FILE"
}

# The deferred flag is per run_test_loop call: a second loop whose branch
# changes a .bats file must start with the flag false, not inherit the
# true left behind by an earlier deferred loop.
@test "bash scope: BATS_SUITE_DEFERRED is reset at the start of a second test loop" {
	_setup_test_loop_repo
	mkdir -p .claude/scripts/implement-issue-test tests
	printf '#!/usr/bin/env bash\n' > .claude/scripts/implement-issue-test/run-tests.sh
	git add .claude
	git commit -q -m "runner on main"

	git checkout -q -b feature-first-deferred
	printf '#!/usr/bin/env bash\necho changed\n' > .claude/scripts/thing.sh
	git add .claude
	git commit -q -m "change a script only"

	git checkout -q main
	git checkout -q -b feature-second-bats
	printf '@test "x" { true; }\n' > tests/second.bats
	git add tests
	git commit -q -m "add a bats suite"

	FLAG_AT_STAGE="$TEST_TMP/flag_at_stage"
	export FLAG_AT_STAGE
	: > "$FLAG_AT_STAGE"
	run_stage() {
		printf '%s\n' "$BATS_SUITE_DEFERRED" >> "$FLAG_AT_STAGE"
		printf '%s' '{"status":"success","output":{"result":"passed","summary":"x","validation_result":"passed","bats_result":"passed"}}'
	}
	export -f run_stage
	comment_issue() { :; }
	export -f comment_issue

	git checkout -q feature-first-deferred
	run_test_loop "$TEST_TMP/repo" "feature-first-deferred" "" "bash"
	expect_ok "first loop must run deferred" \
		test "$(< "$FLAG_AT_STAGE")" = "true"
	test "$BATS_SUITE_DEFERRED" = "true"

	: > "$FLAG_AT_STAGE"
	git checkout -q feature-second-bats
	run_test_loop "$TEST_TMP/repo" "feature-second-bats" "" "bash"
	expect_ok "second loop must start with the deferred flag false" \
		test "$(< "$FLAG_AT_STAGE")" = "false"
	test "$BATS_SUITE_DEFERRED" = "false"
}

# The wording that tells the operator the unmeasured result now blocks the
# merge is only logged when the suite was deferred.
@test "deferred suite: unmeasured and timed-out warnings say 'blocking: suite deferred'" {
	comment_issue() { :; }
	log_warn() { printf '%s\n' "$*" >> "$TEST_TMP/warn"; }

	BATS_SUITE_DEFERRED=true
	_bats_full_suite_outcome 124 "" "$TEST_TMP/l.log"
	expect_ok "timeout warning must carry the blocking wording" \
		grep -qF "blocking: suite deferred" "$TEST_TMP/warn"

	: > "$TEST_TMP/warn"
	_bats_full_suite_outcome 137 $'1..3\nok 1 a' "$TEST_TMP/l.log"
	expect_ok "unmeasured warning must carry the blocking wording" \
		grep -qF "blocking: suite deferred" "$TEST_TMP/warn"
}

@test "non-deferred suite: unmeasured warning says non-blocking, never 'blocking: suite deferred'" {
	comment_issue() { :; }
	log_warn() { printf '%s\n' "$*" >> "$TEST_TMP/warn"; }

	BATS_SUITE_DEFERRED=false
	_bats_full_suite_outcome 137 $'1..3\nok 1 a' "$TEST_TMP/l.log"
	expect_ok "warning must say non-blocking" \
		grep -qF "(non-blocking)" "$TEST_TMP/warn"
	expect_not_ok "warning must not claim the suite was deferred" \
		grep -qF "blocking: suite deferred" "$TEST_TMP/warn"
}

# A deferred suite runs no BATS command, so an agent that omits bats_result
# must not produce a test:bats_incomplete:iter mark.
@test "bash scope: deferred suite with missing bats_result adds no bats_incomplete mark" {
	_setup_test_loop_repo
	mkdir -p .claude/scripts/implement-issue-test
	printf '#!/usr/bin/env bash\n' > .claude/scripts/implement-issue-test/run-tests.sh
	git add .claude
	git commit -q -m "runner on main"

	git checkout -q -b feature-deferred-missing
	printf '#!/usr/bin/env bash\necho changed\n' > .claude/scripts/thing.sh
	git add .claude
	git commit -q -m "change a script only"

	run_stage() {
		printf '%s' '{"status":"success","output":{"result":"passed","summary":"x","validation_result":"passed"}}'
	}
	export -f run_stage
	comment_issue() { :; }
	export -f comment_issue

	run_test_loop "$TEST_TMP/repo" "feature-deferred-missing" "" "bash"
	local rc=$?

	[[ "$rc" -eq 0 ]]
	[[ "${DEGRADED_STAGES[*]:-}" != *bats_incomplete* ]]
	grep -q "deferring the suite" "$LOG_FILE"
}

@test "bash scope: no changed .bats but runner absent still runs the test stage" {
	_setup_test_loop_repo
	git checkout -q -b feature-no-runner
	mkdir -p .claude/scripts
	printf '#!/usr/bin/env bash\n' > .claude/scripts/thing.sh
	git add .claude
	git commit -q -m "change a script only"

	STAGE_CALLS="$TEST_TMP/stage_calls"
	export STAGE_CALLS
	: > "$STAGE_CALLS"
	run_stage() {
		printf '%s\n' "$1" >> "$STAGE_CALLS"
		printf '%s' '{"status":"success","output":{"result":"passed","summary":"x","validation_result":"skipped","bats_result":"passed"}}'
	}
	export -f run_stage
	comment_issue() { :; }
	export -f comment_issue

	run_test_loop "$TEST_TMP/repo" "feature-no-runner" "" "bash"

	grep -q "test-iter-1" "$STAGE_CALLS"
}

# =============================================================================
# FULL-SUITE CHECK: RUNNER SCOPE AND EXIT-STATUS CAPTURE (#905, #908)
# =============================================================================
#
# Two defects in the informational full-suite block, which lives inline in
# main() and is therefore unreachable by any function-level test (the seam
# tracked in #891). These are static assertions on the invocation lines:
# adequate for the defects in question — both are "is this token present" —
# but they do NOT exercise runtime behaviour. A functional test requires the
# block to be extracted into a named function first; that belongs to #891.
#
#   #905 — the BATS runner ran with no --ci, so it executed the four
#          CI_EXCLUDED_SUITES that CI deliberately skips. Two of them
#          (test-stage-runner.bats, cost-accounting.bats) are red on main,
#          so this check reported red on every run, which silently disabled
#          failed-task reconciliation through the tests_green gate.
#
#   #908 — the npm arm captured $? after an `|| true`. That makes the command
#          list succeed, so $? reads true's status and is always 0; the
#          failure branch was dead code and test:full_suite_red could never
#          be recorded. errexit is off in this script, so nothing needed
#          suppressing in the first place.

@test "#905: the full-suite BATS check invokes the runner with --ci" {
	local line
	line=$(grep -n 'bats_full_output=' "$ORCHESTRATOR_SCRIPT")

	expect_ok "the full-suite BATS invocation must still exist" \
		test -n "$line"
	expect_ok "the runner must be passed --ci so CI_EXCLUDED_SUITES are skipped" \
		grep -q 'bash "\$bats_runner" --ci' "$ORCHESTRATOR_SCRIPT"
}

@test "#908: the full-suite npm check captures \$? without an intervening || true" {
	local line
	line=$(grep 'bash -c "${TEST_UNIT_CMD:-npm test}"' "$ORCHESTRATOR_SCRIPT")

	expect_ok "the full-suite npm invocation must still exist" \
		test -n "$line"
	# `|| true` makes the list succeed, so the `full_scope_rc=$?` on the next
	# line would always read 0 and the failure branch would be unreachable.
	expect_not_ok "the npm invocation must not end in || true" \
		grep -q 'bash -c "${TEST_UNIT_CMD:-npm test}".*|| true' "$ORCHESTRATOR_SCRIPT"
}

@test "#908: the npm and BATS arms capture exit status the same way" {
	# Both arms must end the bounded invocation and read $? on the very next
	# line. The BATS arm was always correct; this pins them together so
	# they cannot drift apart again.
	expect_ok "npm arm must capture into full_scope_rc" \
		grep -A1 'bash -c "${TEST_UNIT_CMD:-npm test}"$' "$ORCHESTRATOR_SCRIPT" \
		| grep -q 'full_scope_rc=\$?'
	expect_ok "BATS arm must capture into bats_full_rc" \
		grep -A1 'bash "\$bats_runner" --ci$' "$ORCHESTRATOR_SCRIPT" \
		| grep -q 'bats_full_rc=\$?'
}

# =============================================================================
# FULL-SUITE CHECK: BOUNDED WALL TIME AND TIMEOUT MARKER (#926)
# =============================================================================
#
# Both informational full-suite arms (npm and BATS) run an unbounded
# subprocess: a hang in either one stalls the whole orchestrator run
# indefinitely, since this block sits ahead of the PR/merge stages. #926 runs
# each arm through _run_bounded_process_group with its own overridable budget,
# killing the whole process group on overrun (AC5), and — because a
# timeout (rc 124) is neither a real failure nor a pass — records it under a
# marker distinct from the existing `*_red` degraded-stage entries so the
# pipeline summary can tell "the suite failed" apart from "the suite never
# finished". Like the #905/#908 tests above, most are static assertions on
# the invocation lines: the block is inline in main() (the #891 seam), so it
# is not reachable by a function-level test. The shared helper itself is
# exercised functionally below through the npm arm's exact invocation.

@test "#926: the npm full-suite invocation is bounded with an overridable budget" {
	expect_ok "the npm arm must be bounded by an overridable FULL_SUITE_NPM_TIMEOUT" \
		grep -A2 -E '_run_bounded_process_group "\$\{FULL_SUITE_NPM_TIMEOUT:-[0-9]+\}"' \
			"$ORCHESTRATOR_SCRIPT" \
		| grep -qF 'bash -c "${TEST_UNIT_CMD:-npm test}"'
}

@test "#926: the BATS full-suite invocation is bounded with an overridable budget" {
	expect_ok "the BATS arm must be bounded by an overridable FULL_SUITE_BATS_TIMEOUT" \
		grep -A2 -E '_run_bounded_process_group "\$\{FULL_SUITE_BATS_TIMEOUT:-[0-9]+\}"' \
			"$ORCHESTRATOR_SCRIPT" \
		| grep -qF 'bash "$bats_runner" --ci'
}

# Faithful reproduction of main()'s npm full-suite arm: the same helper call,
# rc capture, and marker branch, with TEST_UNIT_CMD standing in for npm.
_repro_full_suite_npm_check() {
	local full_scope_output full_scope_rc=0 full_scope_tmp
	full_scope_tmp=$(mktemp)
	_run_bounded_process_group "${FULL_SUITE_NPM_TIMEOUT:-2700}" \
		"${FULL_SUITE_KILL_GRACE:-10}" "$full_scope_tmp" \
		bash -c "${TEST_UNIT_CMD:-npm test}" || full_scope_rc=$?
	full_scope_output=$(< "$full_scope_tmp")
	rm -f "$full_scope_tmp"
	FULL_SCOPE_OUTPUT="$full_scope_output"

	if (( full_scope_rc == 124 )); then
		DEGRADED_STAGES+=("test:full_suite_timeout")
	elif (( full_scope_rc != 0 )); then
		DEGRADED_STAGES+=("test:full_suite_red")
	fi
	return 0
}

@test "#926: a hung npm full-suite tree is killed, recorded as a timeout, and returns promptly" {
	local pid_file="$TEST_TMP/npm-descendants.pid"
	export FULL_SUITE_NPM_TIMEOUT=1
	export FULL_SUITE_KILL_GRACE=1
	# A test-runner shape: a TERM-ignoring parent with a worker and a
	# `sleep` descendant, all inheriting the output fd.
	export TEST_UNIT_CMD="trap '' TERM; sleep 300 & echo \$! > '$pid_file'; while :; do :; done"
	DEGRADED_STAGES=()

	local start_epoch elapsed
	start_epoch=$(date +%s)
	_repro_full_suite_npm_check
	elapsed=$(( $(date +%s) - start_epoch ))

	expect_ok "the check must return promptly despite surviving-descendant risk (took ${elapsed}s)" \
		test "$elapsed" -lt 8
	expect_ok "a timeout must record test:full_suite_timeout" \
		test "${DEGRADED_STAGES[*]}" = "test:full_suite_timeout"

	local sleep_pid waited=0
	sleep_pid=$(< "$pid_file")
	while kill -0 "$sleep_pid" 2>/dev/null && (( waited < 3 )); do
		sleep 1
		waited=$(( waited + 1 ))
	done
	if kill -0 "$sleep_pid" 2>/dev/null; then
		kill -KILL "$sleep_pid" 2>/dev/null
		fail "sleep descendant $sleep_pid survived the timeout kill (#926 AC5)"
	fi
}

@test "#926: npm full-suite arm passes the real exit status and output through" {
	export FULL_SUITE_NPM_TIMEOUT=10
	export TEST_UNIT_CMD="echo suite-ran; exit 3"
	DEGRADED_STAGES=()

	_repro_full_suite_npm_check

	expect_ok "a non-timeout failure must record test:full_suite_red" \
		test "${DEGRADED_STAGES[*]}" = "test:full_suite_red"
	expect_ok "the command's output must be captured" \
		test "$FULL_SCOPE_OUTPUT" = "suite-ran"
}

@test "#926: a timed-out npm full-suite check is recorded under a marker distinct from a real failure" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	expect_ok "a timeout-specific degraded-stage marker must exist for the npm arm" \
		grep -qF 'DEGRADED_STAGES+=("test:full_suite_timeout")' "$ORCHESTRATOR_SCRIPT"
	expect_ok "the npm arm must branch on the timeout exit code (124) to reach that marker" \
		grep -qE 'full_scope_rc.*==.*124' "$ORCHESTRATOR_SCRIPT"

	# The pre-existing red marker must still exist and remain a different
	# string, so a real failure and a timeout stay distinguishable downstream.
	[[ "$script_content" == *'DEGRADED_STAGES+=("test:full_suite_red")'* ]]
}

@test "#926: a timed-out BATS full-suite run records the timeout marker, never red" {
	comment_issue() { :; }
	BATS_SUITE_DEFERRED=true
	_bats_full_suite_outcome 124 $'ok 1 a\nnot ok 2 b' "$TEST_TMP/l.log"
	[[ "${DEGRADED_STAGES[*]}" == "test:bats_full_suite_timeout test:bats_incomplete:deferred" ]]
	[[ "${DEGRADED_STAGES[*]}" != *full_suite_red* ]]
}

@test "timed-out BATS full-suite run records no incomplete mark when not deferred" {
	comment_issue() { :; }
	BATS_SUITE_DEFERRED=false
	_bats_full_suite_outcome 124 "" "$TEST_TMP/l.log"
	[[ "${DEGRADED_STAGES[*]}" == "test:bats_full_suite_timeout" ]]
}

@test "unmeasured BATS full-suite run records incomplete:deferred only when deferred" {
	comment_issue() { :; }
	BATS_SUITE_DEFERRED=true
	_bats_full_suite_outcome 1 $'ok 1 a' "$TEST_TMP/l.log"
	[[ "${DEGRADED_STAGES[*]}" == "test:bats_full_suite_unmeasured test:bats_incomplete:deferred" ]]
}

@test "unmeasured BATS full-suite run records no incomplete mark when not deferred" {
	comment_issue() { :; }
	BATS_SUITE_DEFERRED=false
	_bats_full_suite_outcome 1 $'ok 1 a' "$TEST_TMP/l.log"
	[[ "${DEGRADED_STAGES[*]}" == "test:bats_full_suite_unmeasured" ]]
}

@test "#926: a timed-out npm full-suite check does not exit or return before the BATS check runs" {
	local marker_pos bound_pos window
	marker_pos=$(grep -n 'DEGRADED_STAGES+=("test:full_suite_timeout")' "$ORCHESTRATOR_SCRIPT" \
		| head -1 | cut -d: -f1)
	expect_ok "the npm timeout marker must exist" test -n "$marker_pos"

	bound_pos=$(grep -n 'NON-BLOCKING FULL-SUITE BATS CHECK' "$ORCHESTRATOR_SCRIPT" \
		| head -1 | cut -d: -f1)
	expect_ok "the following BATS full-suite check block must still exist" test -n "$bound_pos"

	window=$(sed -n "${marker_pos},${bound_pos}p" "$ORCHESTRATOR_SCRIPT")
	expect_not_ok "no exit/return may sit between the npm timeout marker and the BATS check" \
		grep -qE '^[[:space:]]*(exit|return)\b' <<< "$window"
}

@test "#926: a timed-out BATS full-suite check does not exit or return before the E2E guard runs" {
	local marker_pos bound_pos call_pos window func_body
	marker_pos=$(grep -n 'DEGRADED_STAGES+=("test:bats_full_suite_timeout")' "$ORCHESTRATOR_SCRIPT" \
		| head -1 | cut -d: -f1)
	expect_ok "the BATS timeout marker must exist" test -n "$marker_pos"

	# The outcome chain lives in _bats_full_suite_outcome: its only
	# return must be the trailing `return 0`, and no exit may appear.
	func_body=$(sed -n '/^_bats_full_suite_outcome() {/,/^}/p' "$ORCHESTRATOR_SCRIPT")
	expect_ok "the outcome function must exist" test -n "$func_body"
	expect_not_ok "the outcome function must never exit" \
		grep -qE '^[[:space:]]*exit\b' <<< "$func_body"
	expect_ok "the outcome function must always return 0" \
		grep -qE '^[[:space:]]*return 0$' <<< "$func_body"

	call_pos=$(grep -n '^[[:space:]]*_bats_full_suite_outcome "\$bats_full_rc"' "$ORCHESTRATOR_SCRIPT" \
		| head -1 | cut -d: -f1)
	expect_ok "main() must call the outcome function" test -n "$call_pos"

	bound_pos=$(grep -n 'E2E-UNVALIDATED GUARD' "$ORCHESTRATOR_SCRIPT" \
		| head -1 | cut -d: -f1)
	expect_ok "the following E2E-unvalidated guard block must still exist" test -n "$bound_pos"

	window=$(sed -n "${call_pos},${bound_pos}p" "$ORCHESTRATOR_SCRIPT")
	expect_not_ok "no exit/return may sit between the BATS outcome call and the E2E guard" \
		grep -qE '^[[:space:]]*(exit|return)\b' <<< "$window"
}

# =============================================================================
# FULL-SUITE BATS EXIT WITH NO FAILING TEST (UNMEASURED)
# =============================================================================

@test "_bats_full_suite_failure_count is 0 when output has no 'not ok' line" {
	local out
	out=$(_bats_full_suite_failure_count $'1..3\nok 1 a\nok 2 b\nok 3 c')
	[ "$out" = "0" ]
}

@test "_bats_full_suite_failure_count counts every 'not ok' line" {
	local out
	out=$(_bats_full_suite_failure_count $'1..3\nnot ok 1 a\nok 2 b\nnot ok 3 c')
	[ "$out" = "2" ]
}

@test "_bats_full_suite_failure_count ignores indented 'not ok' text" {
	local out
	out=$(_bats_full_suite_failure_count $'ok 1 a\n   # not ok in a comment')
	[ "$out" = "0" ]
}

# Runs _bats_full_suite_outcome RC OUTPUT with its two side channels captured:
# the comment title lands in $TEST_TMP/title and its body in $TEST_TMP/body,
# every warning in $TEST_TMP/warn. A run that posts no comment leaves no
# title file behind.
_bats_outcome_captured() {
	comment_issue() {
		printf '%s\n' "$1" > "$TEST_TMP/title"
		printf '%s\n' "$2" > "$TEST_TMP/body"
	}
	log_warn() { printf '%s\n' "$*" >> "$TEST_TMP/warn"; }
	_bats_full_suite_outcome "$1" "$2" "$TEST_TMP/l.log"
}

BATS_UNMEASURED_TITLE="Full-Suite BATS Check: pipeline tests UNMEASURED (no failing test)"
BATS_RED_TITLE="Full-Suite BATS Check: pipeline tests are RED (non-blocking)"

@test "BATS full-suite killed run (rc 137, no failing test) is unmeasured, not red" {
	BATS_SUITE_DEFERRED=true
	_bats_outcome_captured 137 $'1..3\nok 1 a'
	[ "${DEGRADED_STAGES[*]}" = "test:bats_full_suite_unmeasured test:bats_incomplete:deferred" ]
	[ "$(< "$TEST_TMP/title")" = "$BATS_UNMEASURED_TITLE" ]
}

@test "BATS full-suite setup error (rc 1, no TAP at all) is unmeasured, not red" {
	BATS_SUITE_DEFERRED=true
	_bats_outcome_captured 1 "bats: command not found"
	[ "${DEGRADED_STAGES[*]}" = "test:bats_full_suite_unmeasured test:bats_incomplete:deferred" ]
	[ "$(< "$TEST_TMP/title")" = "$BATS_UNMEASURED_TITLE" ]
}

@test "BATS full-suite failing test with a complete plan records exactly red" {
	_bats_outcome_captured 1 $'1..2\nok 1 a\nnot ok 2 broken'
	[ "${DEGRADED_STAGES[*]}" = "test:bats_full_suite_red" ]
	[ "$(< "$TEST_TMP/title")" = "$BATS_RED_TITLE" ]
}

@test "BATS full-suite failing test with a plan cut short is still red, not unmeasured" {
	_bats_outcome_captured 137 $'1..5\nok 1 a\nnot ok 2 broken'
	[ "${DEGRADED_STAGES[*]}" = "test:bats_full_suite_red" ]
	[ "$(< "$TEST_TMP/title")" = "$BATS_RED_TITLE" ]
}

@test "BATS full-suite timed-out run (rc 124) records only the timeout marker and posts no comment" {
	BATS_SUITE_DEFERRED=true
	_bats_outcome_captured 124 $'1..5\nok 1 a\nnot ok 2 broken'
	[ "${DEGRADED_STAGES[*]}" = "test:bats_full_suite_timeout test:bats_incomplete:deferred" ]
	[ ! -e "$TEST_TMP/title" ]
}

@test "BATS full-suite green run (rc 0) records no degraded marker and posts no comment" {
	_bats_outcome_captured 0 $'1..1\nok 1 a'
	[ "${#DEGRADED_STAGES[@]}" -eq 0 ]
	[ ! -e "$TEST_TMP/title" ]
}

@test "BATS full-suite unmeasured warning states results seen, plan size and log path" {
	_bats_outcome_captured 137 $'1..7\nok 1 a\nok 2 b'
	grep -qF 'Results seen: 2 ok, 0 not ok' "$TEST_TMP/warn"
	grep -qF 'TAP plan size: 7' "$TEST_TMP/warn"
	grep -qF "stage log: $TEST_TMP/l.log" "$TEST_TMP/warn"
}

@test "BATS full-suite unmeasured warning says so when no TAP plan was printed" {
	BATS_SUITE_DEFERRED=true
	_bats_outcome_captured 1 "bats: command not found"
	grep -qF 'Results seen: 0 ok, 0 not ok' "$TEST_TMP/warn"
	grep -qF 'TAP plan size: none reported' "$TEST_TMP/warn"
	grep -qF "stage log: $TEST_TMP/l.log" "$TEST_TMP/warn"
}

@test "BATS full-suite unmeasured comment carries the same evidence as the warning" {
	_bats_outcome_captured 137 $'1..7\nok 1 a\nok 2 b'
	grep -qF 'Results seen: 2 ok, 0 not ok' "$TEST_TMP/body"
	grep -qF 'TAP plan size: 7' "$TEST_TMP/body"
	grep -qF "stage log: $TEST_TMP/l.log" "$TEST_TMP/body"
}

# =============================================================================
# FULL-SUITE BATS OUTCOME CHAIN (_bats_full_suite_outcome)
# =============================================================================

@test "_bats_full_suite_outcome: rc 124 records the timeout marker" {
	comment_issue() { :; }
	BATS_SUITE_DEFERRED=true
	_bats_full_suite_outcome 124 "" "$TEST_TMP/l.log"
	[[ "${DEGRADED_STAGES[*]}" == "test:bats_full_suite_timeout test:bats_incomplete:deferred" ]]
}

@test "_bats_full_suite_outcome: non-zero rc with no failing test is unmeasured" {
	comment_issue() { :; }
	BATS_SUITE_DEFERRED=true
	_bats_full_suite_outcome 1 "runner aborted" "$TEST_TMP/l.log"
	[[ "${DEGRADED_STAGES[*]}" == "test:bats_full_suite_unmeasured test:bats_incomplete:deferred" ]]
}

@test "_bats_full_suite_outcome: failing test records red and names it" {
	comment_issue() { printf '%s' "$2" > "$TEST_TMP/comment"; }
	_bats_full_suite_outcome 1 $'ok 1 a\nnot ok 2 broken' "$TEST_TMP/l.log"
	[[ "${DEGRADED_STAGES[*]}" == "test:bats_full_suite_red" ]]
	grep -q 'not ok 2 broken' "$TEST_TMP/comment"
	grep -q '1 total' "$TEST_TMP/comment"
}

@test "_bats_full_suite_outcome: rc 0 records nothing" {
	comment_issue() { :; }
	_bats_full_suite_outcome 0 "ok 1 a" "$TEST_TMP/l.log"
	((${#DEGRADED_STAGES[@]} == 0))
}

@test "full-suite timeout and unmeasured both record a blocking bats_incomplete mark; red does not" {
	comment_issue() { :; }
	BATS_SUITE_DEFERRED=true
	local rc out
	for rc in 124 137; do
		DEGRADED_STAGES=()
		_bats_full_suite_outcome "$rc" $'1..3\nok 1 a' "$TEST_TMP/l.log"
		[[ "${DEGRADED_STAGES[*]}" == *"test:bats_incomplete:deferred"* ]]
	done
	DEGRADED_STAGES=()
	_bats_full_suite_outcome 1 $'1..2\nnot ok 1 a' "$TEST_TMP/l.log"
	[[ "${DEGRADED_STAGES[*]}" != *bats_incomplete* ]]
}

# =============================================================================
# BATS_SUITE_DEFERRED FLAG
# =============================================================================

@test "BATS_SUITE_DEFERRED is declared globally as false" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *$'\nBATS_SUITE_DEFERRED=false\n'* ]]
}

@test "run_test_loop resets BATS_SUITE_DEFERRED to false before the deferral" {
	local body
	body=$(sed -n '/^run_test_loop() {/,/^}/p' "$ORCHESTRATOR_SCRIPT")

	local before_reset="${body%%BATS_SUITE_DEFERRED=false*}"
	local before_true="${body%%BATS_SUITE_DEFERRED=true*}"

	[[ "$body" == *'BATS_SUITE_DEFERRED=false'* ]]
	[[ "$body" == *'BATS_SUITE_DEFERRED=true'* ]]
	((${#before_reset} < ${#before_true}))
	# The reset precedes the first early return from the loop.
	[[ "$before_reset" != *'return 0'* ]]
}

@test "BATS_SUITE_DEFERRED is set true once and the deferral falls through to the test stage" {
	local body
	body=$(sed -n '/^run_test_loop() {/,/^}/p' "$ORCHESTRATOR_SCRIPT")

	local count
	count=$(grep -c 'BATS_SUITE_DEFERRED=true' <<< "$body")
	((count == 1))

	local after="${body#*BATS_SUITE_DEFERRED=true}"
	local next_line
	next_line=$(sed -n '2p' <<< "BATS_SUITE_DEFERRED=true$after")
	[[ "$next_line" != *'return 0'* ]]
	[[ "$next_line" == "    fi" ]]
}
