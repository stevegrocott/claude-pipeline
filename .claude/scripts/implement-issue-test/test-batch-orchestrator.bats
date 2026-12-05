#!/usr/bin/env bats
#
# test-batch-orchestrator.bats
# Tests for batch-orchestrator.sh state routing, specifically the merge_blocked
# state which must produce a distinct "PR left open" message instead of the
# "recovering as success" message.
#
# Issue #326: batch-orchestrator.sh must recognise merge_blocked as a deliberate
# terminal state (not a crash/interruption) and log accordingly.  Prior to the
# fix, merge_blocked fell into the catch-all *) branch, which set impl_status
# to "error" and then triggered the PR-recovery path — incorrectly upgrading a
# quality-gate block to a success.
#

load 'helpers/test-helper.bash'

# Path to the script under test (batch-orchestrator.sh lives alongside
# implement-issue-orchestrator.sh in .claude/scripts/).
BATCH_ORCHESTRATOR_SCRIPT="$SCRIPT_DIR/batch-orchestrator.sh"

setup() {
	setup_test_env

	export STATUS_FILE="$TEST_TMP/status.json"
	export LOG_BASE="$TEST_TMP/logs/test"
	export LOG_FILE="$LOG_BASE/orchestrator.log"

	mkdir -p "$LOG_BASE"
}

teardown() {
	teardown_test_env
}

# =============================================================================
# PRECONDITION: script exists
# =============================================================================

@test "batch-orchestrator.sh exists and is executable" {
	[[ -f "$BATCH_ORCHESTRATOR_SCRIPT" ]]
	[[ -x "$BATCH_ORCHESTRATOR_SCRIPT" ]]
}

# =============================================================================
# AC4: _extract_function_body — nested brace groups
# =============================================================================
# Verifies the brace-counting awk implementation captures the full function
# body even when the function contains a nested {…} group command whose
# closing brace appears alone on a line.  The old fragile awk range
# `/^func()/,/^\}$/` would have stopped at the first standalone `}`,
# silently truncating everything after it.

@test "_extract_function_body returns full body with nested brace groups" {
	# Synthesise a minimal script containing a function with an inner group
	# command whose closing brace sits alone on a line — exactly the pattern
	# that a naïve awk range misidentifies as the function's closing brace.
	local script_file="$TEST_TMP/nested-braces.sh"
	cat > "$script_file" << 'EOF'
#!/usr/bin/env bash
target_func() {
	echo "outer start"
	{
		echo "inner block"
	}
	echo "outer end"
}
EOF

	local body
	body=$(_extract_function_body target_func "$script_file")

	# Lines that appear before the nested closing brace must be present.
	[[ "$body" == *'echo "outer start"'* ]]
	[[ "$body" == *'echo "inner block"'* ]]
	# Lines that appear AFTER the nested closing brace must not be truncated.
	[[ "$body" == *'echo "outer end"'* ]]
	# Structural elements: the function header line and the outer closing brace
	# must both be captured — not just the inner body lines.
	[[ "$body" == *'target_func() {'* ]]
	[[ "$body" == *$'\n}'* ]]
}

# =============================================================================
# ISSUE #559: _extract_function_body declaration-line guarantee
# =============================================================================
# The output must START with the declaration line (not just contain it
# somewhere).  This is load-bearing: source_validate_issue_for_processing and
# source_revalidate_functions both run
#   grep -q '<func_name>' "$func_file"
# on the extracted body to confirm extraction succeeded.  If the declaration
# line were absent those helpers would return 1 and every downstream test
# would skip rather than execute.

@test "_extract_function_body first output line is the function declaration" {
	local script_file="$TEST_TMP/decl-line.sh"
	cat > "$script_file" << 'EOF'
#!/usr/bin/env bash
check_decl() {
	echo "body"
}
EOF
	local first_line
	first_line=$(_extract_function_body check_decl "$script_file" | head -1)
	[[ "$first_line" == 'check_decl() {' ]]
}

@test "_extract_function_body declaration line enables function-name grep used by source helpers" {
	# Mirrors the grep -q '<func>' "$func_file" guard in
	# source_validate_issue_for_processing / source_revalidate_functions.
	# Without the declaration line that grep returns 1, causing callers to skip.
	local script_file="$TEST_TMP/grep-guard.sh"
	cat > "$script_file" << 'EOF'
#!/usr/bin/env bash
my_target_func() {
	echo "implementation"
}
EOF
	local body
	body=$(_extract_function_body my_target_func "$script_file")
	grep -q 'my_target_func' <<< "$body"
}

@test "source_validate_issue_for_processing loads function without skipping (declaration line present)" {
	# This test would skip in every run if _extract_function_body did NOT
	# include the declaration line, because source_validate_issue_for_processing
	# calls _extract_function_body and then greps the output for the function
	# name — which only matches when the declaration line is included.
	source_validate_issue_for_processing \
		|| skip "source_validate_issue_for_processing prerequisites not met (lib absent)"
	declare -f validate_issue_for_processing > /dev/null
}

# =============================================================================
# ISSUE #690: preflight-skipped issues must not be logged/emitted as success
# =============================================================================
#
# process_issue() returns 0 on a preflight skip (see the validate_issue_for_
# processing tests below, ~line 1043) so a skip does not trip the consecutive-
# failure circuit breaker. That same 0 was indistinguishable from a real
# success to the caller loop's "if process_issue "$issue"; then" block
# (originally ":1961-1964", now ~:1983-1991 after the fix), which used to
# unconditionally log "processed successfully" and emit outcome=success.
#
# The call-site block lives in the top-level batch loop, not inside a
# function, so it cannot be sourced directly. It is extracted by anchor and
# exercised with mocked log/emit_event/process_issue, mirroring the
# up-front-skip-gate extraction technique used elsewhere in this file.
#
# Signal contract: process_issue() sets the dedicated global
# _PREFLIGHT_SKIPPED=true immediately before its preflight-skip `return 0`,
# and resets it to false at the top of every call (see batch-orchestrator.sh
# ~:108-118, :1183-1211). The caller reads _PREFLIGHT_SKIPPED right after
# process_issue() returns to distinguish a genuine success from a skip that
# also returned 0.
#
# MAINTENANCE NOTE: if the fix changes to a different signal (e.g. back to a
# non-empty _SKIP_REASON) or different wording than "outcome=skipped", update
# the mock setup / assertions below in lockstep — see the maintenance note
# above the up-front skip gate tests for the established convention this
# follows.

# Extracts the "if process_issue "$issue"; then ... fi" call-site block from
# the top-level batch loop. Returns 1 (without aborting) if the anchor is not
# found so callers can skip rather than false-fail on an unrelated script
# change.
_extract_process_issue_call_site() {
	local block_file="$TEST_TMP/process_issue_call_site.bash"
	awk '/^    if process_issue /,/^    fi$/' "$BATCH_ORCHESTRATOR_SCRIPT" \
		> "$block_file"
	grep -q 'process_issue' "$block_file" 2>/dev/null || return 1
	printf '%s\n' "$block_file"
}

# Sources the extracted block inside a one-shot for-loop (so `break`, used by
# the circuit-breaker arm, has a loop to break out of) with log/emit_event/
# process_issue/set_state mocked to capture their arguments to files instead
# of touching the real filesystem or git/gh.
_run_process_issue_call_site() {
	local block_file="$1"
	local process_issue_rc="$2"
	local preflight_skipped="${3:-false}"
	local skip_reason="${4:-}"

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	log_error() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	emit_event() { printf '%s\n' "$*" >> "$TEST_TMP/events.out"; }
	set_state() { printf '%s\n' "$*" >> "$TEST_TMP/state.out"; }
	# shellcheck disable=SC2317
	process_issue() { return "$process_issue_rc"; }

	: > "$TEST_TMP/log.out"
	: > "$TEST_TMP/events.out"
	: > "$TEST_TMP/state.out"

	# _PREFLIGHT_SKIPPED is the out-of-band signal process_issue() leaves
	# behind (see the maintenance note above); _SKIP_REASON is only used
	# for the human-readable skip reason in the log line.
	_PREFLIGHT_SKIPPED="$preflight_skipped"
	_SKIP_REASON="$skip_reason"
	issue=690
	consecutive_failures="${CF_IN:-0}"
	exit_code=0
	MAX_CONSECUTIVE_FAILURES="${MAX_CONSECUTIVE_FAILURES:-5}"

	for _once in 1; do
		# shellcheck disable=SC1090
		source "$block_file"
	done
}

@test "functional: process_issue call site does not log 'processed successfully' for a preflight skip" {
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	_run_process_issue_call_site \
		"$block_file" 0 true "body failed structural validation"

	! grep -q 'processed successfully' "$TEST_TMP/log.out"
}

@test "functional: process_issue call site logs a distinct skip message for a preflight skip" {
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	_run_process_issue_call_site \
		"$block_file" 0 true "body failed structural validation"

	grep -qi 'skip' "$TEST_TMP/log.out"
}

@test "functional: process_issue call site does not emit outcome=success for a preflight skip" {
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	_run_process_issue_call_site \
		"$block_file" 0 true "body failed structural validation"

	! grep -q 'outcome=success' "$TEST_TMP/events.out"
}

@test "functional: process_issue call site emits a skipped outcome for a preflight skip" {
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	_run_process_issue_call_site \
		"$block_file" 0 true "body failed structural validation"

	grep -q 'outcome=skipped' "$TEST_TMP/events.out"
}

@test "functional: process_issue call site still logs success for a real (non-skipped) success" {
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	_run_process_issue_call_site "$block_file" 0 false ""

	grep -q 'processed successfully' "$TEST_TMP/log.out"
	grep -q 'outcome=success' "$TEST_TMP/events.out"
}

@test "functional: process_issue call site still logs a failure and increments consecutive_failures" {
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	CF_IN=4 _run_process_issue_call_site "$block_file" 1 false ""

	grep -q 'outcome=failed' "$TEST_TMP/events.out"
	[[ "$consecutive_failures" -eq 5 ]]
}

# =============================================================================
# STATIC ANALYSIS: merge_blocked case arm
# =============================================================================

@test "batch-orchestrator.sh has a merge_blocked) case arm" {
	grep -qE '^\s+merge_blocked\)' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "merge_blocked case arm does NOT set impl_status to error" {
	# Extract the merge_blocked case arm and assert it sets a non-error status.
	local arm
	# Use [[:space:]] instead of \s for POSIX awk compatibility (BSD awk on macOS
	# does not recognise \s in regex patterns).
	arm=$(awk '/merge_blocked\)/,/^[[:space:]]+;;/' "$BATCH_ORCHESTRATOR_SCRIPT" 2>/dev/null)
	# The arm must not contain impl_status="error"
	[[ "$arm" != *'impl_status="error"'* ]]
}

@test "batch-orchestrator.sh logs a new merge-blocked message for merge_blocked state" {
	# The fix must log a message that mentions the PR being left open and the
	# quality gate block — NOT the generic "recovering as success" text.
	local script_content
	script_content=$(< "$BATCH_ORCHESTRATOR_SCRIPT")

	# New message must reference "merge blocked" (case-insensitive) and an open PR
	[[ "$script_content" == *'merge blocked by quality gate'* ]] || \
	[[ "$script_content" == *'left open'*'merge'* ]] || \
	[[ "$script_content" == *'merge_blocked'*'PR'* ]]
}

@test "batch-orchestrator.sh new merge-blocked message contains 'left open'" {
	grep -q 'left open' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "batch-orchestrator.sh new merge-blocked message contains 'quality gate'" {
	grep -q 'quality gate' "$BATCH_ORCHESTRATOR_SCRIPT"
}

# =============================================================================
# STATIC ANALYSIS: "recovering as success" is guarded by impl_status == error
# =============================================================================

@test "recovering-as-success log message is inside the impl_status==error guard" {
	# The recovery block must only fire when impl_status is "error".
	# Verify that the "recovering as success" string appears *after* an
	# if [[ "$impl_status" == "error" ]] guard in the file.
	local script_content
	script_content=$(< "$BATCH_ORCHESTRATOR_SCRIPT")

	local guard_line recovery_line
	guard_line=$(grep -n '"$impl_status" == "error"' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| tail -1 | cut -d: -f1)
	recovery_line=$(grep -n 'recovering as success' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| tail -1 | cut -d: -f1)

	# Both lines must be present and recovery must appear after the guard
	[[ -n "$guard_line" ]]
	[[ -n "$recovery_line" ]]
	(( recovery_line > guard_line ))
}

# =============================================================================
# FUNCTIONAL: state routing simulation
# =============================================================================
#
# These tests drive _run_state_dispatch, which extracts and runs the real
# process_issue state-routing block from batch-orchestrator.sh (no replica).

@test "merge_blocked state with PR number: impl_status is not error after routing" {
	_run_state_dispatch "merge_blocked" 42
	[[ "$d_status" == "merge_blocked" ]]
}

@test "merge_blocked state with PR number: recovery block is NOT triggered" {
	_run_state_dispatch "merge_blocked" 42
	[[ "$d_status" != "success" ]]
	[[ "$d_pr" == "42" ]]
	[[ "$(< "$d_log_file")" != *"recovering as success"* ]]
}

@test "merge_blocked state with PR number: new message contains 'merge blocked by quality gate'" {
	_run_state_dispatch "merge_blocked" 42
	[[ "$(< "$d_log_file")" == *"merge blocked by quality gate"* ]]
}

@test "merge_blocked state with PR number: new message contains 'left open'" {
	_run_state_dispatch "merge_blocked" 42
	[[ "$(< "$d_log_file")" == *"PR #42 left open"* ]]
}

@test "merge_blocked state with PR number: new message does NOT say 'recovering as success'" {
	_run_state_dispatch "merge_blocked" 42
	[[ "$(< "$d_log_file")" != *"recovering as success"* ]]
}

@test "merge_blocked state without PR number: still not treated as error needing recovery" {
	_run_state_dispatch "merge_blocked" ""
	[[ "$d_status" == "merge_blocked" ]]
	[[ "$(< "$d_log_file")" != *"recovering as success"* ]]
}

@test "completed state still routes correctly after merge_blocked arm is added" {
	_run_state_dispatch "completed" 7
	[[ "$d_status" == "success" ]]
	[[ "$d_pr" == "7" ]]
	[[ "$(< "$d_log_file")" != *"recovering as success"* ]]
}

@test "unknown state with PR fails closed instead of recovering as success (#1031)" {
	# An unrecognised state is no evidence the work landed, so a stray PR
	# number must not flip it to success.
	_run_state_dispatch "some_unknown_crash_state" 99
	[[ "$d_status" == "error" ]]
	[[ "$d_error" == *"Unknown state"* ]]
	[[ "$(< "$d_log_file")" != *"recovering as success"* ]]
}

# =============================================================================
# TASK 2: merge_blocked counted in its own progress column
# =============================================================================

# --- Static analysis: update_progress ---

@test "update_progress jq filter includes a merge_blocked progress field" {
	# The update_progress function must assign .progress.merge_blocked
	local body
	body=$(awk '/^update_progress\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'progress.merge_blocked'* ]]
}

@test "update_progress does not count merge_blocked under failed" {
	local body
	body=$(awk '/^update_progress\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	# Grab only the line that sets progress.failed
	local failed_line
	failed_line=$(printf '%s\n' "$body" | grep 'progress\.failed')
	# The failed selector must not also select merge_blocked issues
	[[ "$failed_line" != *'merge_blocked'* ]]
}

@test "update_progress does not count merge_blocked under completed" {
	local body
	body=$(awk '/^update_progress\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	local completed_line
	completed_line=$(printf '%s\n' "$body" | grep 'progress\.completed')
	[[ "$completed_line" != *'merge_blocked'* ]]
}

# --- Static analysis: init_status ---

@test "init_status progress object includes merge_blocked field" {
	local body
	body=$(awk '/^init_status\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'merge_blocked'* ]]
}

# =============================================================================
# ISSUE #781: batch fingerprint on init_status resume preservation
# =============================================================================
#
# init_status()'s resume path preserves completed/already_implemented status
# for any matching issue number in a prior status.json, with no check that
# the prior file came from the same batch launch. Running issue #42 in batch
# A (completed), then again in batch B because it was reopened, silently
# preserves "completed" and skips it. #781 scopes preservation to a batch
# fingerprint (base branch + sorted issue set) written into status.json:
# AC4 requires init_status to write the fingerprint, AC5 requires a mismatch
# to contribute no preserved terminal state (every issue starts pending,
# logged), and AC6 requires a matching fingerprint to keep today's resume
# behaviour unchanged.
#
# init_status() doesn't compute or check a fingerprint yet, so these tests
# are expected to fail (RED) until that scoping is added — the same
# "source the real function" harness exercises the real code the moment it
# exists.

# Sources the real init_status() out of batch-orchestrator.sh so these tests
# exercise production logic rather than a hand-copied re-implementation.
source_init_status() {
	local func_file="$TEST_TMP/init_status.bash"
	_extract_function_body init_status "$BATCH_ORCHESTRATOR_SCRIPT" \
		> "$func_file"
	grep -q 'init_status' "$func_file" 2>/dev/null || return 1
	# shellcheck disable=SC1090
	source "$func_file"
	load_terminal_status_def
}

@test "functional: init_status writes a batch_fingerprint field to status.json (AC4, #781)" {
	source_init_status || skip "init_status() not yet present"

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	BRANCH="main"
	ISSUE_ARRAY=(1 2 3)
	rm -f "$STATUS_FILE"

	init_status

	local fp
	fp=$(jq -r '.batch_fingerprint // empty' "$STATUS_FILE")
	[[ -n "$fp" ]] || fail "init_status did not write a batch_fingerprint"
}

@test "functional: init_status batch_fingerprint changes when the issue set changes (AC4, #781)" {
	source_init_status || skip "init_status() not yet present"

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	BRANCH="main"
	ISSUE_ARRAY=(1 2 3)
	rm -f "$STATUS_FILE"
	init_status
	local fp_a
	fp_a=$(jq -r '.batch_fingerprint // empty' "$STATUS_FILE")

	ISSUE_ARRAY=(1 2 4)
	rm -f "$STATUS_FILE"
	init_status
	local fp_b
	fp_b=$(jq -r '.batch_fingerprint // empty' "$STATUS_FILE")

	[[ -n "$fp_a" && -n "$fp_b" ]] || fail "batch_fingerprint missing"
	[[ "$fp_a" != "$fp_b" ]] \
		|| fail "batch_fingerprint did not change with a different issue set"
}

@test "functional: init_status batch_fingerprint changes when the base branch changes (AC4, #781)" {
	source_init_status || skip "init_status() not yet present"

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	ISSUE_ARRAY=(1 2 3)
	BRANCH="main"
	rm -f "$STATUS_FILE"
	init_status
	local fp_a
	fp_a=$(jq -r '.batch_fingerprint // empty' "$STATUS_FILE")

	BRANCH="develop"
	rm -f "$STATUS_FILE"
	init_status
	local fp_b
	fp_b=$(jq -r '.batch_fingerprint // empty' "$STATUS_FILE")

	[[ -n "$fp_a" && -n "$fp_b" ]] || fail "batch_fingerprint missing"
	[[ "$fp_a" != "$fp_b" ]] \
		|| fail "batch_fingerprint did not change with a different base branch"
}

@test "functional: init_status batch_fingerprint is stable regardless of issue array order (AC4, #781)" {
	source_init_status || skip "init_status() not yet present"

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	BRANCH="main"
	ISSUE_ARRAY=(3 1 2)
	rm -f "$STATUS_FILE"
	init_status
	local fp_a
	fp_a=$(jq -r '.batch_fingerprint // empty' "$STATUS_FILE")

	ISSUE_ARRAY=(1 2 3)
	rm -f "$STATUS_FILE"
	init_status
	local fp_b
	fp_b=$(jq -r '.batch_fingerprint // empty' "$STATUS_FILE")

	[[ -n "$fp_a" && -n "$fp_b" ]] || fail "batch_fingerprint missing"
	[[ "$fp_a" == "$fp_b" ]] \
		|| fail "batch_fingerprint depends on issue array order (should be sorted)"
}

@test "functional: init_status preserves completed status when the batch_fingerprint matches the prior status.json (AC6, #781)" {
	source_init_status || skip "init_status() not yet present"

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	BRANCH="main"
	ISSUE_ARRAY=(1 2)
	rm -f "$STATUS_FILE"
	init_status

	jq '(.issues[] | select(.number == "1")).status = "completed"' \
		"$STATUS_FILE" > "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"

	# Re-launch with the SAME base branch and issue set.
	init_status

	local status
	status=$(jq -r '.issues[] | select(.number == "1") | .status' \
		"$STATUS_FILE")
	[[ "$status" == "completed" ]] \
		|| fail "matching-fingerprint resume did not preserve completed status (got: $status)"
}

@test "functional: init_status resets a completed issue to pending when the prior status.json fingerprint does not match (AC5, #781)" {
	source_init_status || skip "init_status() not yet present"

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	BRANCH="main"
	ISSUE_ARRAY=(1 2)
	rm -f "$STATUS_FILE"
	init_status

	jq '(.issues[] | select(.number == "1")).status = "completed"' \
		"$STATUS_FILE" > "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"

	# Re-launch as a DIFFERENT batch: same branch, different issue set.
	ISSUE_ARRAY=(1 3)
	init_status

	local status
	status=$(jq -r '.issues[] | select(.number == "1") | .status' \
		"$STATUS_FILE")
	[[ "$status" == "pending" ]] \
		|| fail "mismatched-fingerprint resume preserved completed status (got: $status)"
}

@test "functional: init_status logs a fingerprint mismatch instead of silently resetting resume state (AC5, #781)" {
	source_init_status || skip "init_status() not yet present"

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	BRANCH="main"
	ISSUE_ARRAY=(1 2)
	rm -f "$STATUS_FILE"
	init_status

	jq '(.issues[] | select(.number == "1")).status = "completed"' \
		"$STATUS_FILE" > "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"

	: > "$TEST_TMP/log.out"
	ISSUE_ARRAY=(1 3)
	init_status

	grep -qi 'fingerprint' "$TEST_TMP/log.out" \
		|| fail "log did not mention the fingerprint mismatch"
}

@test "functional: init_status treats a pre-#781 status.json with no batch_fingerprint as a mismatch (AC5, #781)" {
	source_init_status || skip "init_status() not yet present"

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	BRANCH="main"
	ISSUE_ARRAY=(1 2)

	# A status.json in the shape init_status produced before #781 — no
	# batch_fingerprint field at all.
	jq -n '{
		state: "running",
		issues: [
			{number: "1", status: "completed"},
			{number: "2", status: "pending"}
		]
	}' > "$STATUS_FILE"

	init_status

	local status
	status=$(jq -r '.issues[] | select(.number == "1") | .status' \
		"$STATUS_FILE")
	[[ "$status" == "pending" ]] \
		|| fail "a pre-#781 status.json with no fingerprint was treated as a match (got: $status)"
}

# --- Issue #1270: follow-up state survives a fingerprint-matched resume ---

# Writes the status.json a first launch of batch main:1,2 leaves behind: a
# completed parent with follow-ups, a failed parent with follow-ups, and
# follow-up rows as appended by sweep_implement_followups.
_seed_followup_status() {
	log() { :; }
	BRANCH="main"
	ISSUE_ARRAY=(1 2)
	rm -f "$STATUS_FILE"
	init_status

	jq '(.issues[] | select(.number == "1")) |=
			(.status = "completed" | .follow_ups = ["950", "951", "952"])
		| (.issues[] | select(.number == "2")) |=
			(.status = "failed" | .follow_ups = ["953"])
		| .issues += [
			{number: "950", status: "completed", follow_ups: ["990"]},
			{number: "951", status: "already_implemented", follow_ups: []},
			{number: "952", status: "failed", error: "boom",
				stage: "implement-issue", follow_ups: []},
			{number: "953", status: "in_progress", follow_ups: []}
		]' "$STATUS_FILE" > "$STATUS_FILE.tmp" \
		&& mv "$STATUS_FILE.tmp" "$STATUS_FILE"
}

@test "functional: init_status resume keeps the parents' follow_ups (#1270)" {
	source_init_status
	_seed_followup_status

	init_status

	run jq -c '[.issues[] | select(.number == "1" or .number == "2")
		| [.number, .status, .follow_ups]]' "$STATUS_FILE"
	[[ "$output" == \
		'[["1","completed",["950","951","952"]],["2","pending",["953"]]]' ]] \
		|| fail "parents' follow_ups not kept (got: $output)"
}

@test "functional: init_status resume keeps follow-up rows, terminal status kept, others pending (#1270)" {
	source_init_status
	_seed_followup_status

	init_status

	run jq -c '[.issues[] | [.number, .status]]' "$STATUS_FILE"
	[[ "$output" == '[["1","completed"],["2","pending"],["950","completed"],["951","already_implemented"],["952","pending"],["953","pending"]]' ]] \
		|| fail "follow-up rows not kept (got: $output)"

	run jq -c '.issues[] | select(.number == "952") | [.error, .stage]' \
		"$STATUS_FILE"
	[[ "$output" == '[null,null]' ]] \
		|| fail "pending follow-up row kept stale fields (got: $output)"
}

@test "functional: init_status resume counts carried follow-up rows in progress (#1270)" {
	source_init_status
	_seed_followup_status

	init_status

	run jq -c '.progress | [.total, .completed, .pending]' "$STATUS_FILE"
	[[ "$output" == '[6,3,3]' ]] \
		|| fail "progress does not count follow-up rows (got: $output)"
}

# The sweep collects follow_ups from every row, so carrying a follow-up row's
# own follow_ups would auto-implement depth-2 issues on resume.
@test "functional: init_status resume does not carry depth-2 follow_ups (#1270)" {
	source_init_status
	_seed_followup_status

	init_status

	run jq -c '[.issues[].follow_ups[]] | unique' "$STATUS_FILE"
	[[ "$output" == '["950","951","952","953"]' ]] \
		|| fail "unexpected follow_ups after resume (got: $output)"
}

@test "functional: init_status fingerprint mismatch drops follow-up rows and follow_ups (#1270)" {
	source_init_status
	_seed_followup_status

	BRANCH="develop"
	init_status

	run jq -c '[.issues[] | [.number, .status, .follow_ups]]' "$STATUS_FILE"
	[[ "$output" == '[["1","pending",[]],["2","pending",[]]]' ]] \
		|| fail "mismatch did not reset follow-up state (got: $output)"
}

# --- Issue #1281: depth-2 numbers are kept in deferred_follow_ups ---

# Asserts row 950 holds 990 only in deferred_follow_ups.
_assert_950_deferred() {
	run jq -c '.issues[] | select(.number == "950")
		| [.follow_ups, .deferred_follow_ups]' "$STATUS_FILE"
	[[ "$output" == '[[],["990"]]' ]] \
		|| fail "row 950 did not defer 990 (got: $output)"
}

@test "functional: init_status resume moves depth-2 numbers to deferred_follow_ups (#1281)" {
	source_init_status
	_seed_followup_status

	init_status

	_assert_950_deferred
}

@test "functional: init_status second resume keeps deferred_follow_ups (#1281)" {
	source_init_status
	_seed_followup_status

	init_status
	init_status

	_assert_950_deferred
}

@test "functional: init_status fingerprint mismatch clears deferred_follow_ups (#1281)" {
	source_init_status
	_seed_followup_status
	init_status
	_assert_950_deferred

	BRANCH="develop"
	init_status

	run jq -c '[.issues[] | [.number, .deferred_follow_ups]]' "$STATUS_FILE"
	[[ "$output" == '[["1",[]],["2",[]]]' ]] \
		|| fail "mismatch did not clear deferred_follow_ups (got: $output)"
}

# process_issue writes already_done, not already_implemented, as the row
# status of an already-implemented issue (#1280).
@test "functional: init_status resume keeps already_done rows and counts them (#1280)" {
	source_init_status
	_seed_followup_status
	jq '(.issues[] | select(.number == "1" or .number == "950")).status
			= "already_done"' "$STATUS_FILE" > "$STATUS_FILE.tmp" \
		&& mv "$STATUS_FILE.tmp" "$STATUS_FILE"

	init_status

	run jq -c '[.issues[] | select(.number == "1" or .number == "950")
		| [.number, .status]]' "$STATUS_FILE"
	[[ "$output" == '[["1","already_done"],["950","already_done"]]' ]] \
		|| fail "already_done rows not kept (got: $output)"

	# 1 and 950 (already_done) plus 951 (already_implemented).
	run jq -c '.progress | [.total, .completed, .pending]' "$STATUS_FILE"
	[[ "$output" == '[6,3,3]' ]] \
		|| fail "already_done rows not counted (got: $output)"
}

# --- Issue #1282: warn when a resume will not sweep carried follow-ups ---

# Sources the real warn_unswept_followups() and writes the status.json of a
# resumed batch 901,902. Not swept and not terminal: 952 (failed earlier, now
# pending), 953 (pending) and 954 (recorded by a parent, no row yet).
_setup_unswept_followups() {
	local func_file="$TEST_TMP/warn_unswept_followups.bash"
	_extract_function_body warn_unswept_followups \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$func_file"
	grep -q 'warn_unswept_followups' "$func_file" 2>/dev/null || return 1
	# shellcheck disable=SC1090
	source "$func_file"
	load_terminal_status_def

	: > "$TEST_TMP/log.out"
	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	log_warn() { printf 'WARN: %s\n' "$*" >> "$TEST_TMP/log.out"; }
	ISSUE_ARRAY=(901 902)
	IMPLEMENT_FOLLOWUPS=false

	jq -n '{
		state: "running",
		issues: [
			{number: "901", status: "completed",
				follow_ups: ["902", "950", "951", "952", "954", "955"]},
			{number: "902", status: "pending", follow_ups: ["953"]},
			{number: "950", status: "completed", follow_ups: []},
			{number: "951", status: "already_implemented", follow_ups: []},
			{number: "952", status: "pending", follow_ups: []},
			{number: "953", status: "pending", follow_ups: []},
			{number: "955", status: "already_done", follow_ups: []}
		]
	}' > "$STATUS_FILE"
}

@test "functional: warn_unswept_followups names only carried non-terminal follow-ups (#1282)" {
	_setup_unswept_followups || fail "warn_unswept_followups() not found"

	warn_unswept_followups

	local warnings num
	warnings=$(grep '^WARN: ' "$TEST_TMP/log.out") \
		|| fail "no warning logged"
	for num in 952 953 954; do
		grep -qw "$num" <<< "$warnings" \
			|| fail "warning does not name $num: $warnings"
	done
	# Terminal rows, and 902 which is a manifest issue.
	for num in 902 950 951 955; do
		refute grep -qw "$num" <<< "$warnings"
	done
	[[ "$warnings" == *"--implement-followups"* ]] \
		|| fail "warning does not name the flag: $warnings"
}

@test "functional: warn_unswept_followups leaves status.json unchanged (#1282)" {
	_setup_unswept_followups || fail "warn_unswept_followups() not found"
	cp "$STATUS_FILE" "$TEST_TMP/status.before"

	warn_unswept_followups || fail "warn_unswept_followups returned $?"

	cmp "$TEST_TMP/status.before" "$STATUS_FILE" \
		|| fail "status.json changed: $(< "$STATUS_FILE")"
}

@test "functional: warn_unswept_followups is silent with --implement-followups (#1282)" {
	_setup_unswept_followups || fail "warn_unswept_followups() not found"
	IMPLEMENT_FOLLOWUPS=true

	warn_unswept_followups || fail "warn_unswept_followups returned $?"

	refute grep -q 'WARN: ' "$TEST_TMP/log.out"
}

@test "functional: warn_unswept_followups is silent when all carried follow-ups are terminal (#1282)" {
	_setup_unswept_followups || fail "warn_unswept_followups() not found"
	jq '(.issues[] | select(.number == "952" or .number == "953")).status
			= "completed"
		| .issues[0].follow_ups -= ["954"]' "$STATUS_FILE" \
		> "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"

	warn_unswept_followups || fail "warn_unswept_followups returned $?"

	refute grep -q 'WARN: ' "$TEST_TMP/log.out"
}

@test "functional: warn_unswept_followups is silent on a fresh batch (#1282)" {
	_setup_unswept_followups || fail "warn_unswept_followups() not found"
	source_init_status
	BRANCH="main"
	rm -f "$STATUS_FILE"
	init_status

	warn_unswept_followups || fail "warn_unswept_followups returned $?"

	refute grep -q 'WARN: ' "$TEST_TMP/log.out"
}

# --- Issue #1279: a re-run parent's follow-ups are merged, not replaced ---

# Sources the real record_follow_ups() and its writer, and seeds a parent row
# that already holds two follow-ups, plus a second row that must not change.
_setup_record_follow_ups() {
	local fn body
	for fn in update_issue_field record_follow_ups; do
		body=$(_extract_function_body "$fn" "$BATCH_ORCHESTRATOR_SCRIPT")
		[[ -n "$body" ]] || return 1
		eval "$body"
	done
	log() { :; }
	log_warn() { :; }

	jq -n '{issues: [
		{number: "901", status: "pending", follow_ups: ["950", "951"]},
		{number: "902", status: "pending", follow_ups: ["960"]}
	]}' > "$STATUS_FILE"
}

# Asserts the follow_ups of 901 (sorted, duplicates preserved) equal $1 and
# that row 902 is unchanged.
_assert_follow_ups_901() {
	local actual
	actual=$(jq -c '[(.issues[0].follow_ups | sort), .issues[1].follow_ups]' \
		"$STATUS_FILE") || fail "unreadable status.json"
	[[ "$actual" == "[$1,[\"960\"]]" ]] \
		|| fail "expected 901=$1 and 902 unchanged (got: $actual)"
}

@test "functional: record_follow_ups unions new numbers with existing ones (#1279)" {
	_setup_record_follow_ups || fail "record_follow_ups() not found"

	record_follow_ups 901 '["952","951"]'

	_assert_follow_ups_901 '["950","951","952"]'
}

@test "functional: record_follow_ups keeps earlier numbers when the new list is [] (#1279)" {
	_setup_record_follow_ups || fail "record_follow_ups() not found"

	record_follow_ups 901 '[]'

	_assert_follow_ups_901 '["950","951"]'
}

@test "functional: record_follow_ups records into a row without follow_ups (#1279)" {
	_setup_record_follow_ups || fail "record_follow_ups() not found"
	jq 'del(.issues[0].follow_ups)' "$STATUS_FILE" > "$STATUS_FILE.tmp" \
		&& mv "$STATUS_FILE.tmp" "$STATUS_FILE"

	record_follow_ups 901 '["952"]'

	_assert_follow_ups_901 '["952"]'
}

@test "functional: record_follow_ups leaves the old list untouched on malformed input (#1279)" {
	_setup_record_follow_ups || fail "record_follow_ups() not found"

	local input
	for input in '' 'not json' '["952"' '"952"' '{"a":"952"}'; do
		# The return code is not part of the contract; the file is.
		record_follow_ups 901 "$input" 2>/dev/null || true
		_assert_follow_ups_901 '["950","951"]'
	done
}

@test "functional: record_follow_ups warns naming the issue on malformed input, returns 1 (#1320)" {
	_setup_record_follow_ups || fail "record_follow_ups() not found"
	local warn_log="$TEST_TMP/warn.out"
	: > "$warn_log"
	log_warn() { printf '%s\n' "$*" >> "$warn_log"; }

	local input rc
	for input in 'not json' '["952"' '"952"' '{"a":"952"}'; do
		: > "$warn_log"
		rc=0
		record_follow_ups 901 "$input" 2>/dev/null || rc=$?
		[[ "$rc" -eq 1 ]] || fail "expected return 1 for '$input' (got: $rc)"
		grep -q '901' "$warn_log" \
			|| fail "warning does not name issue 901 for '$input' (got: $(cat "$warn_log"))"
		grep -qF -- "$input" "$warn_log" \
			|| fail "warning does not show rejected input '$input' (got: $(cat "$warn_log"))"
		_assert_follow_ups_901 '["950","951"]'
	done
}

@test "functional: record_follow_ups valid input produces no warning (#1320)" {
	_setup_record_follow_ups || fail "record_follow_ups() not found"
	local warn_log="$TEST_TMP/warn.out"
	: > "$warn_log"
	log_warn() { printf '%s\n' "$*" >> "$warn_log"; }

	local input
	for input in '[]' ''; do
		record_follow_ups 901 "$input" || fail "valid input '$input' returned non-zero"
		[[ ! -s "$warn_log" ]] \
			|| fail "unexpected warning for '$input' (got: $(cat "$warn_log"))"
	done
	_assert_follow_ups_901 '["950","951"]'
}

@test "functional: record_follow_ups drops overlap and repeats, per issue (#1279)" {
	_setup_record_follow_ups || fail "record_follow_ups() not found"

	record_follow_ups 901 '["951","952","952"]'
	_assert_follow_ups_901 '["950","951","952"]'

	record_follow_ups 902 '["960","961"]'
	[[ "$(jq -c '[(.issues[0].follow_ups | sort), (.issues[1].follow_ups | sort)]' \
		"$STATUS_FILE")" == '[["950","951","952"],["960","961"]]' ]] \
		|| fail "per-issue union leaked across rows"
}

# --- Functional simulation ---
#
# Build a mock status.json with mixed issue statuses and verify that the
# correct update_progress jq logic produces the expected per-column counts.
# The helper _simulate_update_progress replicates the post-fix jq filter.

_make_mixed_status_json() {
	local file="$1"
	jq -n '{
		state: "running",
		progress: {
			total: 5,
			completed: 0,
			failed: 0,
			pending: 0,
			in_progress: 0,
			merge_blocked: 0
		},
		issues: [
			{number: "1", status: "completed"},
			{number: "2", status: "merge_blocked"},
			{number: "3", status: "failed"},
			{number: "4", status: "merge_blocked"},
			{number: "5", status: "pending"}
		],
		last_update: "2024-01-01T00:00:00Z"
	}' > "$file"
}

_simulate_update_progress() {
	local status_file="$1"
	jq '.progress.completed = ([.issues[] | select(.status == "completed" or .status == "already_done")] | length) |
		.progress.failed = ([.issues[] | select(.status == "failed" or .status == "skipped")] | length) |
		.progress.merge_blocked = ([.issues[] | select(.status == "merge_blocked")] | length) |
		.progress.in_progress = ([.issues[] | select(.status == "in_progress")] | length) |
		.progress.pending = ([.issues[] | select(.status == "pending")] | length)' \
		"$status_file"
}

@test "progress simulation: merge_blocked issues counted in merge_blocked column" {
	local status_file="$TEST_TMP/sim-status.json"
	_make_mixed_status_json "$status_file"
	local result
	result=$(_simulate_update_progress "$status_file")
	local count
	count=$(printf '%s' "$result" | jq '.progress.merge_blocked')
	[[ "$count" == "2" ]]
}

@test "progress simulation: merge_blocked issues not counted under failed" {
	local status_file="$TEST_TMP/sim-status.json"
	_make_mixed_status_json "$status_file"
	local result
	result=$(_simulate_update_progress "$status_file")
	local count
	count=$(printf '%s' "$result" | jq '.progress.failed')
	[[ "$count" == "1" ]]
}

@test "progress simulation: merge_blocked issues not counted under completed" {
	local status_file="$TEST_TMP/sim-status.json"
	_make_mixed_status_json "$status_file"
	local result
	result=$(_simulate_update_progress "$status_file")
	local count
	count=$(printf '%s' "$result" | jq '.progress.completed')
	[[ "$count" == "1" ]]
}

# =============================================================================
# TASK 10: batch-level cost_summary rollup in init_status/update_progress
# =============================================================================

# --- Static analysis ---

@test "init_status seeds each issue object with a cost_usd field" {
	local body
	body=$(awk '/^init_status\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'"cost_usd": 0'* ]]
}

@test "init_status emits a cost_summary.total_cost_usd rollup" {
	local body
	body=$(awk '/^init_status\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'cost_summary'* ]]
	[[ "$body" == *'total_cost_usd'* ]]
}

@test "update_progress recomputes cost_summary.total_cost_usd" {
	local body
	body=$(awk '/^update_progress\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'.cost_summary.total_cost_usd'* ]]
}

@test "process_issue records per-issue cost_usd from the sub-run status" {
	grep -q 'cost_summary.total_cost_usd' "$BATCH_ORCHESTRATOR_SCRIPT"
	grep -q 'update_issue_field "\$issue_num" "cost_usd"' \
		"$BATCH_ORCHESTRATOR_SCRIPT"
}

# --- Functional simulation ---
#
# Verify the rollup jq sums each issue's cost_usd and degrades a missing
# cost_usd to zero via `// 0`, matching the filter used in update_progress.

_make_cost_status_json() {
	local file="$1"
	jq -n '{
		state: "running",
		issues: [
			{number: "1", status: "completed", cost_usd: 1.25},
			{number: "2", status: "failed", cost_usd: 0.50},
			{number: "3", status: "pending"}
		],
		cost_summary: {total_cost_usd: 0}
	}' > "$file"
}

_simulate_cost_rollup() {
	local status_file="$1"
	jq '.cost_summary.total_cost_usd =
			([.issues[] | (.cost_usd // 0)] | add // 0)' \
		"$status_file"
}

@test "cost simulation: rollup sums each issue's cost_usd" {
	local status_file="$TEST_TMP/cost-status.json"
	_make_cost_status_json "$status_file"
	local total
	total=$(_simulate_cost_rollup "$status_file" \
		| jq '.cost_summary.total_cost_usd')
	[[ "$total" == "1.75" ]]
}

@test "cost simulation: missing cost_usd degrades to zero, not null" {
	local status_file="$TEST_TMP/cost-status.json"
	_make_cost_status_json "$status_file"
	# Issue 3 has no cost_usd — the rollup must still be numeric.
	local total
	total=$(_simulate_cost_rollup "$status_file" \
		| jq -r '.cost_summary.total_cost_usd | type')
	[[ "$total" == "number" ]]
}

@test "cost simulation: all-zero issues roll up to zero" {
	local status_file="$TEST_TMP/cost-zero-status.json"
	jq -n '{issues: [{cost_usd: 0}, {cost_usd: 0}],
		cost_summary: {total_cost_usd: 99}}' > "$status_file"
	local total
	total=$(_simulate_cost_rollup "$status_file" \
		| jq '.cost_summary.total_cost_usd')
	[[ "$total" == "0" ]]
}

# =============================================================================
# TASK 3: pre-flight else-branch warns when session key is unset
# =============================================================================

@test "pre-flight block has an else branch" {
	# The if block at the session-key check must have a corresponding else
	# so operators receive a warning when CLAUDE_USAGE_SESSION_KEY is unset.
	local body
	body=$(awk '/Pre-flight usage check/,/^consecutive_failures/' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'else'* ]]
}

@test "pre-flight else branch emits a log_warn call" {
	local body
	body=$(awk '/Pre-flight usage check/,/^consecutive_failures/' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'log_warn'* ]]
}

@test "pre-flight else branch warns that session key is unset" {
	grep -q 'CLAUDE_USAGE_SESSION_KEY unset' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "pre-flight else branch includes export setup hint for session key" {
	grep -q 'export CLAUDE_USAGE_SESSION_KEY' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "pre-flight else branch includes export setup hint for org ID" {
	grep -q 'export CLAUDE_USAGE_ORG_ID' "$BATCH_ORCHESTRATOR_SCRIPT"
}

# =============================================================================
# TASK 5: --enrich-followups flag and post-batch needs-explore sweep
# =============================================================================

@test "--enrich-followups flag is recognised in argument parsing" {
	grep -qE '^\s+--enrich-followups\)' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "ENRICH_FOLLOWUPS variable is initialised before argument parsing" {
	grep -q 'ENRICH_FOLLOWUPS' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "usage documents the --enrich-followups flag" {
	local body
	body=$(awk '/^usage\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'enrich-followups'* ]]
}

@test "BATCH_START_TIME is captured before the main issue loop" {
	# Must be set before the main 'for issue in "${ISSUE_ARRAY[@]}"' loop so
	# that the sweep can filter to issues created during this batch run.
	# Pin to the ACTUAL assignment (BATCH_START_TIME=) — not comments — and
	# to the LAST occurrence of the for-loop, which is the main loop (other
	# matches are inside helper functions like init_status()).
	local start_line loop_line
	start_line=$(grep -n '^BATCH_START_TIME=' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| head -1 | cut -d: -f1)
	loop_line=$(grep -n 'for issue in.*ISSUE_ARRAY' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| tail -1 | cut -d: -f1)
	[[ -n "$start_line" ]]
	[[ -n "$loop_line" ]]
	(( start_line < loop_line ))
}

@test "sweep_enrich_followups function is defined in the script" {
	grep -qE '^sweep_enrich_followups\(\)' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "sweep_enrich_followups queries gh for needs-explore label" {
	local body
	body=$(awk '/^sweep_enrich_followups\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'needs-explore'* ]]
}

@test "sweep_enrich_followups filters by BATCH_START_TIME" {
	local body
	body=$(awk '/^sweep_enrich_followups\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'BATCH_START_TIME'* ]]
}

@test "sweep_enrich_followups invokes enrich-issue for each found issue" {
	local body
	body=$(awk '/^sweep_enrich_followups\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'enrich-issue'* ]]
}

@test "sweep_enrich_followups does not touch consecutive_failures" {
	# Enrichment errors must not trigger the circuit breaker.
	local body
	body=$(awk '/^sweep_enrich_followups\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" != *'consecutive_failures'* ]]
}

@test "main body calls sweep_enrich_followups when ENRICH_FOLLOWUPS is true" {
	# After the primary issue loop, the script must call the sweep function
	# conditionally on the flag.  Two independent file-wide greps would pass
	# even if the guard and call are in unrelated positions (e.g. inside the
	# function definition vs the call site).  Scope the assertion to the
	# post-loop section by capturing only the content after the LAST bare
	# 'done' line (which closes the main issue for-loop), then verifying both
	# the ENRICH_FOLLOWUPS conditional guard and the sweep_enrich_followups
	# call are present within that scoped block.
	local post_loop
	post_loop=$(awk 'BEGIN{n=0} /^done$/{n=NR} {lines[NR]=$0} END{for(i=n+1;i<=NR;i++) print lines[i]}' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$post_loop" == *'sweep_enrich_followups'* ]]
	[[ "$post_loop" == *'ENRICH_FOLLOWUPS'* ]]
}

# =============================================================================
# TASK 1 (i380): --no-enrich-followups opt-out flag
# TASK 2 (i385): ENRICH_FOLLOWUPS reverted to false (opt-in semantics)
# =============================================================================

@test "ENRICH_FOLLOWUPS defaults to false when no flag is passed" {
	# The default must be false so the sweep is opt-in.
	# Callers that want enrichment must pass --enrich-followups explicitly.
	grep -qE '^ENRICH_FOLLOWUPS=false' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "--no-enrich-followups flag is recognised in argument parsing" {
	grep -qE '^\s+--no-enrich-followups\)' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "--no-enrich-followups case sets ENRICH_FOLLOWUPS to false" {
	local body
	body=$(awk '/--no-enrich-followups\)/,/^\s+;;/' "$BATCH_ORCHESTRATOR_SCRIPT" 2>/dev/null)
	[[ "$body" == *'ENRICH_FOLLOWUPS=false'* ]]
}

@test "usage documents the --no-enrich-followups flag" {
	local body
	body=$(awk '/^usage\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'no-enrich-followups'* ]]
}

# =============================================================================
# TASK 2 (i393): up-front skip gate — closed issue OR merged PR via gh
# =============================================================================

@test "up-front skip gate: gh issue view check is present in main loop" {
	grep -qE "gh issue view.*--json state" "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "up-front skip gate: gh pr list merged check is present in main loop" {
	grep -qE "gh pr list.*--state merged" "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "up-front skip gate: gated on GIT_HOST=github" {
	# The check must be conditional on GIT_HOST to avoid running gh
	# commands on non-GitHub platforms (e.g. GitLab + Jira setups).
	grep -qE 'GIT_HOST.*github' "$BATCH_ORCHESTRATOR_SCRIPT"
}

# MAINTENANCE NOTE: the tests below anchor awk ranges and greps on exact log
# message text ('already closed on GitHub', 'already merged'). They will
# silently stop matching — passing vacuously or failing — if that wording is
# reworded in batch-orchestrator.sh. If you change a log string there, update
# the matching pattern here in lockstep. Where practical, prefer anchoring on
# code structure (e.g. 'gh issue view', 'status" "completed') over prose.
@test "up-front skip gate: closed issue triggers a log message" {
	grep -q 'already closed on GitHub' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "up-front skip gate: merged PR triggers a log message" {
	grep -q 'already merged' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "up-front skip gate: gh-resolved issue sets status to skipped" {
	# ISSUE #771: a skip recorded by this gate must report as "skipped",
	# not "completed" — resolving upstream (a closed issue, or the
	# opt-in merged-PR override) is not proof the work is done, and must
	# not count toward progress.completed. Anchor on the up-front
	# call-site's code structure (the call passes "$issue", distinct
	# from the "$issue_num" reconciliation call-sites inside
	# process_issue) rather than log message wording.
	local block
	block=$(awk '/if check_issue_resolved_upstream "\$issue"; then/,/^    fi$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" | head -15)
	[[ "$block" == *'update_issue_field'* ]]
	[[ "$block" == *'"status"'* ]]
	[[ "$block" == *'"skipped"'* ]]
}

@test "up-front skip gate: call-site stores the PR number when one is set" {
	# The PR field must be written so handle-issues progress table shows it.
	# Anchor on code structure (_UPFRONT_SKIP_PR) not log wording.
	local block
	block=$(awk '/if check_issue_resolved_upstream /,/^    fi$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" | head -15)
	[[ "$block" == *'_UPFRONT_SKIP_PR'* ]]
	[[ "$block" == *'update_issue_field'* ]]
	[[ "$block" == *'"pr"'* ]]
}

@test "check_issue_resolved_upstream: detects a closed issue" {
	local body
	body=$(_extract_function_body check_issue_resolved_upstream \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'CLOSED'* ]]
	[[ "$body" == *'_UPFRONT_SKIP_REASON'* ]]
}

@test "check_issue_resolved_upstream: detects a merged PR and records its number" {
	local body
	body=$(_extract_function_body check_issue_resolved_upstream \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'merged_pr'* ]]
	[[ "$body" == *'_UPFRONT_SKIP_PR'* ]]
}

@test "up-front skip gate: gh failures are non-fatal (|| true pattern)" {
	# Network errors from gh must not abort the batch; the gate must use
	# || true (or equivalent) to suppress non-zero exit codes.
	local body
	body=$(_extract_function_body check_issue_resolved_upstream \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'|| true'* ]]
}

@test "up-front skip gate: appears before process_issue call in the loop" {
	local upfront_line process_line
	upfront_line=$(grep -n "gh issue view.*--json state" \
		"$BATCH_ORCHESTRATOR_SCRIPT" | tail -1 | cut -d: -f1)
	process_line=$(grep -n "if process_issue" \
		"$BATCH_ORCHESTRATOR_SCRIPT" | tail -1 | cut -d: -f1)
	[[ -n "$upfront_line" ]]
	[[ -n "$process_line" ]]
	(( upfront_line < process_line ))
}

@test "up-front skip gate: complements not replaces the status.json check" {
	# Both checks must be present: status.json line AND the gh gate.
	grep -qE 'current_status.*completed' "$BATCH_ORCHESTRATOR_SCRIPT"
	grep -qE "gh issue view.*--json state" "$BATCH_ORCHESTRATOR_SCRIPT"
}

# --- Functional simulation: update_progress after gh-skip ---
#
# When the up-front gate sets status=completed for a skipped issue,
# update_progress must count it under .progress.completed, not under
# .progress.failed.

_make_gh_skip_status_json() {
	local file="$1"
	jq -n '{
		state: "running",
		progress: {
			total: 3,
			completed: 0,
			failed: 0,
			pending: 0,
			in_progress: 0,
			merge_blocked: 0
		},
		issues: [
			{number: "10", status: "completed"},
			{number: "11", status: "completed"},
			{number: "12", status: "pending"}
		],
		last_update: "2024-01-01T00:00:00Z"
	}' > "$file"
}

@test "gh-skipped issues (status=completed) counted in progress.completed" {
	local status_file="$TEST_TMP/gh-skip-status.json"
	_make_gh_skip_status_json "$status_file"
	local result count
	result=$(_simulate_update_progress "$status_file")
	count=$(printf '%s' "$result" | jq '.progress.completed')
	[[ "$count" == "2" ]]
}

@test "gh-skipped issues (status=completed) not counted in progress.failed" {
	local status_file="$TEST_TMP/gh-skip-status.json"
	_make_gh_skip_status_json "$status_file"
	local result count
	result=$(_simulate_update_progress "$status_file")
	count=$(printf '%s' "$result" | jq '.progress.failed')
	[[ "$count" == "0" ]]
}

# =============================================================================
# TASK 3 (i740): failure-site reconciliation — a stale `failed` verdict must
# flip to `completed` when the issue's feature branch PR already merged
# =============================================================================
#
# batch-orchestrator.sh records four failure sites unconditionally today:
# implement-issue failure (~:1500), missing PR number (~:1509), process-pr
# timeout (~:1576) and process-pr failure (~:1613, a case arm). None re-checks
# whether the work actually landed before writing "failed" — see issue #740.
# These sites call check_issue_pr_merged() before finalizing a verdict:
# when it reports the work landed, the site records `completed` with the
# PR number (if any) and returns 0 (success) instead of 1, so the
# call-site circuit breaker (see the "process_issue call site" tests
# above) naturally leaves consecutive_failures untouched — it only
# increments on a nonzero process_issue() return. A genuine failure (no
# merged PR, issue still open) must still record `failed` and return 1.
#
# ISSUE #771 split this gate from the up-front skip gate
# (check_issue_resolved_upstream). The up-front gate no longer treats a
# merged branch PR as resolution for a still-open issue, because there it
# is stale evidence about *prior* work. At these failure sites the same
# evidence is about the run that just executed — #740's canonical case is
# process-pr merging a PR then timing out before the issue-close
# propagated — so check_issue_pr_merged() still reconciles on a merged PR
# alone, with no opt-in required.
#
# These functional tests extract each failure site by its stable if/case
# guard — not by the (separately implemented) reconciliation call itself —
# so they stay valid regardless of the helper's internal name, and `skip`
# gracefully if a future refactor moves the guard.

# Extracts the implement-issue failure site's "if [[ "$impl_status" !=
# "success" ]]; then ... fi" block. Returns 1 (without aborting) if the
# anchor is not found so callers skip rather than false-fail on an unrelated
# script change.
_extract_impl_failure_block() {
	local block_file="$TEST_TMP/impl_failure_block.bash"
	awk '/^    if \[\[ "\$impl_status" != "success" \]\]; then$/,/^    fi$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$block_file"
	grep -q 'update_issue_field' "$block_file" 2>/dev/null || return 1
	printf '%s\n' "$block_file"
}

# Extracts the process-pr failure case arm ("error|rate_limit|*) ... ;;") and
# wraps it in its own "case "$proc_status" in ... esac" so it is valid,
# sourceable bash on its own (a bare case arm is not). The wildcard "*"
# pattern in the arm still matches any $proc_status. Same not-found contract
# as _extract_impl_failure_block.
_extract_process_pr_failure_block() {
	local block_file="$TEST_TMP/process_pr_failure_block.bash"
	{
		printf 'case "$proc_status" in\n'
		awk '/error\|rate_limit\|\*\)/,/^[[:space:]]+;;/' \
			"$BATCH_ORCHESTRATOR_SCRIPT"
		printf 'esac\n'
	} > "$block_file"
	grep -q 'update_issue_field' "$block_file" 2>/dev/null || return 1
	printf '%s\n' "$block_file"
}

# Extracts the "no PR number found" failure site's "if [[ -z "$pr_number"
# ]]; then ... fi" block. Same not-found contract as
# _extract_impl_failure_block.
_extract_no_pr_failure_block() {
	local block_file="$TEST_TMP/no_pr_failure_block.bash"
	awk '/^    if \[\[ -z "\$pr_number" \]\]; then$/,/^    fi$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$block_file"
	grep -q 'update_issue_field' "$block_file" 2>/dev/null || return 1
	printf '%s\n' "$block_file"
}

# Extracts the process-pr timeout failure site's "if (( proc_exit == 124 ));
# then ... fi" block. Same not-found contract as _extract_impl_failure_block.
_extract_timeout_failure_block() {
	local block_file="$TEST_TMP/timeout_failure_block.bash"
	awk '/^    if \(\( proc_exit == 124 \)\); then$/,/^    fi$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$block_file"
	grep -q 'update_issue_field' "$block_file" 2>/dev/null || return 1
	printf '%s\n' "$block_file"
}

# Sources an extracted failure-site block with gh mocked on PATH (caller sets
# PATH before calling) and log/log_error/update_issue_field/update_progress/
# git mocked to capture calls instead of touching the real filesystem or
# git/gh. Leaves the block's return code in _failure_block_rc (0 or 1).
# PROC_EXIT_IN (default 0) seeds $proc_exit, needed for the timeout site's
# "(( proc_exit == 124 ))" guard. PROC_STATUS_IN (default "error") seeds
# $proc_status so a case-arm block other than the error arm can be selected,
# and PR_NUMBER_IN (default "") seeds $pr_number for the arms that report it.
_run_failure_site_block() {
	local block_file="$1"

	log()                { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	log_error()          { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	# Mirrors production's WARN: prefix so the #817 accept-on-unknown
	# warnings are assertable from the captured log.
	log_warn()           { printf 'WARN: %s\n' "$*" >> "$TEST_TMP/log.out"; }
	update_issue_field() { printf '%s\n' "$*" >> "$TEST_TMP/update.out"; }
	update_progress()    { printf 'called\n' >> "$TEST_TMP/progress.out"; }
	# shellcheck disable=SC2317
	git()                { printf '%s\n' "git $*" >> "$TEST_TMP/git.out"; return 0; }

	: > "$TEST_TMP/log.out"
	: > "$TEST_TMP/update.out"
	: > "$TEST_TMP/progress.out"
	: > "$TEST_TMP/git.out"

	# The failure sites call the real check_issue_pr_merged() to reconcile
	# a reported failure against GitHub's actual state — source it so the
	# block under test exercises production reconciliation logic (and the
	# mocked `gh` on PATH) rather than skipping that call entirely.
	source_check_issue_pr_merged \
		|| { _failure_block_rc=1; return 1; }

	# ISSUE_NUM_IN lets a caller replay a specific issue number (#817
	# AC5) so status.json's per-issue started_at can be matched.
	issue_num="${ISSUE_NUM_IN:-695}"
	impl_status="error"
	impl_error="pr stage aborted: already exists"
	proc_status="${PROC_STATUS_IN:-error}"
	proc_error="status was error"
	pr_number="${PR_NUMBER_IN:-}"
	BRANCH="main"
	ISSUE_TIMEOUT=3600
	proc_exit="${PROC_EXIT_IN:-0}"

	_failure_block_rc=0
	source "$block_file" || _failure_block_rc=$?
}

# Mocked gh reporting the feature branch's PR as merged (issue #695 / PR #735
# from the issue's own evidence table).
_stub_gh_pr_merged() {
	local mock_bin="$TEST_TMP/mock-bin-merged-$$-$RANDOM"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
case "$1" in
	pr) printf '735\n' ;;
	issue) printf 'OPEN\n' ;;
esac
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
}

# Mocked gh reporting no merged PR and an open issue — a genuine failure.
_stub_gh_pr_not_merged() {
	local mock_bin="$TEST_TMP/mock-bin-open-$$-$RANDOM"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
case "$1" in
	pr) printf '' ;;
	issue) printf 'OPEN\n' ;;
esac
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
}

@test "functional: implement-issue failure site records completed with the PR number when the PR already merged" {
	local block_file
	block_file=$(_extract_impl_failure_block) \
		|| skip "implement-issue failure block not found (script changed)"
	_stub_gh_pr_merged

	_run_failure_site_block "$block_file"

	grep -qw 'completed' "$TEST_TMP/update.out"
	grep -q '735' "$TEST_TMP/update.out"
	refute grep -qw 'failed' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 0 ]]
}

@test "functional: implement-issue failure site still records failed when no PR merged" {
	local block_file
	block_file=$(_extract_impl_failure_block) \
		|| skip "implement-issue failure block not found (script changed)"
	_stub_gh_pr_not_merged

	_run_failure_site_block "$block_file"

	grep -qw 'failed' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 1 ]]
}

@test "functional: implement-issue failure site logs the reconciliation explicitly" {
	# AC4: a status flipping from failed to completed must be visible in the
	# run log, not silent. Anchor on the merged PR number rather than exact
	# wording so a future rewording of the log message doesn't false-fail.
	local block_file
	block_file=$(_extract_impl_failure_block) \
		|| skip "implement-issue failure block not found (script changed)"
	_stub_gh_pr_merged

	_run_failure_site_block "$block_file"

	grep -q '735' "$TEST_TMP/log.out"
	grep -qw 'completed' "$TEST_TMP/update.out"
}

@test "functional: process-pr failure site records completed with the PR number when the PR already merged" {
	# Mirrors issue #740's #5482 evidence: process-pr timed out/failed while
	# the PR had already merged moments earlier.
	local block_file
	block_file=$(_extract_process_pr_failure_block) \
		|| skip "process-pr failure block not found (script changed)"
	_stub_gh_pr_merged

	_run_failure_site_block "$block_file"

	grep -qw 'completed' "$TEST_TMP/update.out"
	grep -q '735' "$TEST_TMP/update.out"
	refute grep -qw 'failed' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 0 ]]
}

@test "functional: process-pr failure site still records failed when no PR merged" {
	local block_file
	block_file=$(_extract_process_pr_failure_block) \
		|| skip "process-pr failure block not found (script changed)"
	_stub_gh_pr_not_merged

	_run_failure_site_block "$block_file"

	grep -qw 'failed' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 1 ]]
}

@test "functional: no-PR-number failure site records completed with the PR number when the PR already merged" {
	local block_file
	block_file=$(_extract_no_pr_failure_block) \
		|| skip "no-PR-number failure block not found (script changed)"
	_stub_gh_pr_merged

	_run_failure_site_block "$block_file"

	grep -qw 'completed' "$TEST_TMP/update.out"
	grep -q '735' "$TEST_TMP/update.out"
	refute grep -qw 'failed' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 0 ]]
}

@test "functional: no-PR-number failure site still records failed when no PR merged" {
	local block_file
	block_file=$(_extract_no_pr_failure_block) \
		|| skip "no-PR-number failure block not found (script changed)"
	_stub_gh_pr_not_merged

	_run_failure_site_block "$block_file"

	grep -qw 'failed' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 1 ]]
}

@test "functional: process-pr timeout failure site records completed with the PR number when the PR already merged" {
	local block_file
	block_file=$(_extract_timeout_failure_block) \
		|| skip "process-pr timeout failure block not found (script changed)"
	_stub_gh_pr_merged

	PROC_EXIT_IN=124 _run_failure_site_block "$block_file"

	grep -qw 'completed' "$TEST_TMP/update.out"
	grep -q '735' "$TEST_TMP/update.out"
	refute grep -qw 'failed' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 0 ]]
}

@test "functional: process-pr timeout failure site still records failed when no PR merged" {
	local block_file
	block_file=$(_extract_timeout_failure_block) \
		|| skip "process-pr timeout failure block not found (script changed)"
	_stub_gh_pr_not_merged

	PROC_EXIT_IN=124 _run_failure_site_block "$block_file"

	grep -qw 'failed' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 1 ]]
}

@test "functional: a reconciled false failure (process_issue returns success) leaves consecutive_failures untouched" {
	# AC3: a failure site that reconciles a stale "failed" verdict must
	# return 0 like a genuine success (see the failure-site tests above), so
	# the circuit breaker — which only increments consecutive_failures on a
	# nonzero process_issue() return, per the "process_issue call site"
	# tests earlier in this file — cannot be tripped by a false failure that
	# already landed.
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	CF_IN=3 _run_process_issue_call_site "$block_file" 0 false ""

	[[ "$consecutive_failures" -eq 0 ]]
	! grep -q 'CIRCUIT BREAKER' "$TEST_TMP/log.out"
}

@test "functional: a genuine failure (process_issue returns failure) still increments consecutive_failures" {
	# Contrast case: establishes the circuit breaker still fires for a real
	# failure, so the reconciled-false-failure test above isn't vacuous.
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	CF_IN=3 _run_process_issue_call_site "$block_file" 1 false ""

	[[ "$consecutive_failures" -eq 4 ]]
}

# =============================================================================
# ISSUE #847: changes_requested must not credit completion without a merge
# =============================================================================
#
# The process-pr result handler's changes_requested arm recorded `completed`
# unconditionally, reasoning that reaching the arm proved the
# re-implementation cycle had finished. It does — but a finished cycle is not
# a merged PR. Observed live: process-pr applied a review fix and pushed it,
# the push restarted CI, and the batch reported
# state=completed/completed:1/failed:0 over a PR that was still OPEN and an
# issue that was still open. A human merged it by hand 25 minutes later.
#
# The fix reuses check_issue_pr_merged() — the same reconciliation helper the
# error arm immediately below already calls — rather than a second
# implementation, so both arms agree on what "the work landed" means. When
# the helper reports no merge the arm records an explicitly unresolved status
# (never `completed`) and returns 1, so the batch's final state is not
# `completed` either.
#
# Negative assertions here are written as `if grep ...; then fail ...; fi`
# rather than `! grep ...`: bash exempts a `!`-negated pipeline from errexit,
# so a bare `! grep` only fails the test when it happens to be the last
# command in the body.
#
# The arm is extracted by its stable case pattern and wrapped in its own
# `case`, mirroring _extract_process_pr_failure_block — a bare case arm is
# not sourceable bash on its own.

# Extracts one arm of the process-pr `case "$proc_status"` statement, wrapped
# in a standalone case. Same not-found contract as _extract_impl_failure_block.
# Usage: _extract_process_pr_case_arm <arm-pattern> <out-basename>
_extract_process_pr_case_arm() {
	local arm="$1"
	local block_file="$TEST_TMP/process_pr_$2_block.bash"
	{
		printf 'case "$proc_status" in\n'
		awk -v arm="$arm" \
			'$0 ~ "^[[:space:]]+"arm"\\)$" { capture = 1 }
			 capture { print }
			 capture && $0 ~ "^[[:space:]]+;;$" { capture = 0 }' \
			"$BATCH_ORCHESTRATOR_SCRIPT"
		printf 'esac\n'
	} > "$block_file"
	grep -q 'update_issue_field' "$block_file" 2>/dev/null || return 1
	printf '%s\n' "$block_file"
}

_extract_process_pr_changes_requested_block() {
	_extract_process_pr_case_arm changes_requested changes_requested
}

@test "functional: changes_requested records completed when the PR did merge" {
	# AC5(a): reconciliation confirms the merge, so completion is credited —
	# and with the merged PR number, matching the other reconciling sites.
	local block_file
	block_file=$(_extract_process_pr_changes_requested_block) \
		|| skip "changes_requested arm not found (script changed)"
	_stub_gh_pr_merged

	PROC_STATUS_IN=changes_requested PR_NUMBER_IN=735 \
		_run_failure_site_block "$block_file"

	if grep -qx '695 status failed' "$TEST_TMP/update.out"; then
		fail "a merged PR must not be recorded as failed"
	fi
	grep -qx '695 status completed' "$TEST_TMP/update.out"
	grep -q '735' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 0 ]]
}

@test "functional: changes_requested does not record completed when the PR is still open" {
	# AC5(b) / AC2: the observed bug. gh reports an OPEN issue and no merged
	# PR, so nothing landed — the arm must not write `completed`, nor stamp
	# a completed_at that would make the run look finished.
	local block_file
	block_file=$(_extract_process_pr_changes_requested_block) \
		|| skip "changes_requested arm not found (script changed)"
	_stub_gh_pr_not_merged

	PROC_STATUS_IN=changes_requested PR_NUMBER_IN=735 \
		_run_failure_site_block "$block_file"

	if grep -qx '695 status completed' "$TEST_TMP/update.out"; then
		fail "unmerged PR was credited as completed"
	fi
	if grep -q 'completed_at' "$TEST_TMP/update.out"; then
		fail "unmerged PR was stamped with completed_at"
	fi
}

@test "functional: changes_requested records an unresolved status when the PR is still open" {
	# AC2: not merely "not completed" — the issue must carry a status that
	# surfaces as unresolved, so the run does not present as silently clean.
	local block_file
	block_file=$(_extract_process_pr_changes_requested_block) \
		|| skip "changes_requested arm not found (script changed)"
	_stub_gh_pr_not_merged

	PROC_STATUS_IN=changes_requested PR_NUMBER_IN=735 \
		_run_failure_site_block "$block_file"

	grep -qx '695 status failed' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 1 ]]
}

@test "functional: changes_requested records why the unmerged PR was not credited" {
	# The recorded error must distinguish this from a process-pr crash:
	# process-pr behaved correctly here, the PR simply had not merged.
	local block_file
	block_file=$(_extract_process_pr_changes_requested_block) \
		|| skip "changes_requested arm not found (script changed)"
	_stub_gh_pr_not_merged

	PROC_STATUS_IN=changes_requested PR_NUMBER_IN=735 \
		_run_failure_site_block "$block_file"

	grep -q 'not merged' "$TEST_TMP/update.out"
	grep -q '735' "$TEST_TMP/update.out"
}

@test "functional: changes_requested reuses check_issue_pr_merged, not a second implementation" {
	# AC1: the arm must call the existing reconciliation helper. Asserted on
	# the extracted source so a hand-rolled `gh pr list` inline in the arm
	# fails this test even if it happened to produce the right verdict.
	local block_file
	block_file=$(_extract_process_pr_changes_requested_block) \
		|| skip "changes_requested arm not found (script changed)"

	grep -q 'check_issue_pr_merged' "$block_file"
	if grep -q 'gh pr list' "$block_file"; then
		fail "arm re-implements reconciliation instead of reusing the helper"
	fi
}

@test "AC3: a batch whose only changes_requested issue did not merge does not report completed" {
	# Chains production code end to end: the real update_progress jq filter
	# rolls up the status the arm wrote, and the real final-state block reads
	# that rollup. Guards the gap the bug hid in — a per-issue status that is
	# "not completed" but that the batch state never notices.
	local progress_block final_block arm_file arm_status
	arm_file=$(_extract_process_pr_changes_requested_block) \
		|| skip "changes_requested arm not found (script changed)"
	final_block=$(_extract_final_state_block) \
		|| skip "Final state block not found (script changed)"
	progress_block=$(_extract_function_body update_progress \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ -n "$progress_block" ]] || skip "update_progress not found"

	# The status the arm writes for an unmerged PR is read back out of the
	# arm itself rather than hardcoded, so this stays honest if the chosen
	# value changes. The last `status` write in the arm is the unmerged path.
	arm_status=$(awk -F'"' '/update_issue_field "\$issue_num" "status"/ {
		print $6 }' "$arm_file" | tail -1)
	[[ -n "$arm_status" ]]

	jq -n --arg st "$arm_status" '{
		state: "running",
		progress: {total: 1, completed: 0, failed: 0, skipped: 0,
			merge_blocked: 0, pending: 0, in_progress: 0},
		issues: [{number: "695", status: $st}],
		cost_summary: {}
	}' > "$STATUS_FILE"

	eval "$progress_block"
	load_terminal_status_def
	update_progress

	local final_failed final_skipped
	set_state() { printf '%s\n' "$*" >> "$TEST_TMP/final_state.out"; }
	: > "$TEST_TMP/final_state.out"
	exit_code=0
	# shellcheck disable=SC1090
	source "$final_block"

	[[ -s "$TEST_TMP/final_state.out" ]]
	if grep -qx 'completed' "$TEST_TMP/final_state.out"; then
		fail "batch state is 'completed' though its only issue never merged"
	fi
}

@test "AC4: the merged arm still credits completion without reconciliation" {
	# Regression guard: the fix must not leak a merge check into the `merged`
	# arm, which is already authoritative that the PR merged.
	local block_file
	block_file=$(_extract_process_pr_case_arm merged merged) \
		|| skip "merged arm not found (script changed)"

	grep -q 'status" "completed' "$block_file"
	if grep -q 'check_issue_pr_merged' "$block_file"; then
		fail "the merged arm must not re-verify a merge it already proved"
	fi
}

# =============================================================================
# ISSUE #690 (task 5): preflight skips must not affect the circuit breaker,
# and the pre-existing up-front skip gate must be unaffected by the fix
# =============================================================================
#
# AC4 (issue #690): "Skips still do not increment consecutive failures and
# still do not trip the circuit breaker — asserted directly, not inferred."
# The tests below reuse the real call-site block (via
# _extract_process_issue_call_site / _run_process_issue_call_site, defined
# above) so the circuit-breaker arithmetic and the `break` statement under
# test are the actual production code, not a re-implementation of it.
#
# AC5: "The up-front gate for already-closed issues and already-merged PRs
# still records completion and is unaffected." That gate (~:1958-1981) uses
# `continue` to bypass process_issue entirely, so it never sees
# _PREFLIGHT_SKIPPED — the tests below confirm that stays true.

@test "functional: a preflight skip does not increment consecutive_failures" {
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	CF_IN=2 _run_process_issue_call_site \
		"$block_file" 0 true "body failed structural validation"

	[[ "$consecutive_failures" -eq 0 ]]
}

@test "functional: a preflight skip at the failure threshold does not trip the circuit breaker" {
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	# consecutive_failures is already one below MAX_CONSECUTIVE_FAILURES —
	# the case most likely to falsely trip if a skip were ever miscounted
	# as a failure.
	MAX_CONSECUTIVE_FAILURES=3 CF_IN=2 _run_process_issue_call_site \
		"$block_file" 0 true "body failed structural validation"

	refute grep -q 'CIRCUIT BREAKER' "$TEST_TMP/log.out"
	[[ ! -s "$TEST_TMP/state.out" ]]
	refute grep -q 'batch_paused' "$TEST_TMP/events.out"
	[[ "$exit_code" -eq 0 ]]
}

@test "functional: repeated preflight skips beyond MAX_CONSECUTIVE_FAILURES never trip the circuit breaker" {
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	MAX_CONSECUTIVE_FAILURES=3
	local cf=0
	local i
	for ((i = 0; i < 5; i++)); do
		CF_IN="$cf" _run_process_issue_call_site \
			"$block_file" 0 true "body failed structural validation"
		cf="$consecutive_failures"
		refute grep -q 'CIRCUIT BREAKER' "$TEST_TMP/log.out"
		[[ "$exit_code" -eq 0 ]]
	done

	[[ "$cf" -eq 0 ]]
}

@test "functional: a real failure at the threshold still trips the circuit breaker (contrast case)" {
	# Establishes that the harness/circuit-breaker arithmetic can still
	# fire at all — otherwise the skip tests above would pass vacuously.
	local block_file
	block_file=$(_extract_process_issue_call_site) \
		|| skip "process_issue call-site block not found (script changed)"

	MAX_CONSECUTIVE_FAILURES=3 CF_IN=2 _run_process_issue_call_site \
		"$block_file" 1 false ""

	grep -q 'CIRCUIT BREAKER' "$TEST_TMP/log.out"
	grep -q 'circuit_breaker' "$TEST_TMP/state.out"
	[[ "$exit_code" -eq 2 ]]
}

# --- The pre-existing up-front skip gate must remain unaffected ---
#
# ISSUE #740: the closed-issue / merged-PR detection was extracted out of
# the main loop into check_issue_resolved_upstream(). It's now a real,
# independently-sourceable function, so it is unit tested directly (no
# block-extraction hack needed). The trivial call-site wiring that remains
# in the loop (update_issue_field / update_progress / continue) is still
# covered via the block-extraction approach below, since it isn't a
# standalone function.

# Sources the real check_issue_resolved_upstream() function extracted from
# batch-orchestrator.sh, so functional tests exercise the actual
# implementation rather than a hand-copied block.
source_check_issue_resolved_upstream() {
	local func_file="$TEST_TMP/check_issue_resolved_upstream.bash"
	{
		_extract_function_body check_issue_resolved_upstream \
			"$BATCH_ORCHESTRATOR_SCRIPT"
		# #781: the grace window compares a PR's mergedAt against "now",
		# which needs the same GNU-then-BSD epoch parsing check_issue_pr_merged
		# already relies on (#817) — source it so the gate can reuse it
		# instead of a hand-rolled second implementation.
		_extract_function_body _iso_to_epoch \
			"$BATCH_ORCHESTRATOR_SCRIPT"
	} > "$func_file"
	grep -q 'check_issue_resolved_upstream' "$func_file" 2>/dev/null \
		|| return 1
	# shellcheck disable=SC1090
	source "$func_file"
}

# Same contract for check_issue_pr_merged() — the failure-site
# reconciliation gate (#740), split from the up-front gate by #771 so a
# merged branch PR keeps reconciling a reported failure without also
# skipping still-open issues up front.
source_check_issue_pr_merged() {
	local func_file="$TEST_TMP/check_issue_pr_merged.bash"
	{
		_extract_function_body check_issue_pr_merged \
			"$BATCH_ORCHESTRATOR_SCRIPT"
		# #817: the gate delegates its merge-time bound to these two
		# helpers. Source them from the same script so the tests run
		# the shipped comparison rather than an undefined command.
		_extract_function_body _merged_pr_within_run \
			"$BATCH_ORCHESTRATOR_SCRIPT"
		_extract_function_body _iso_to_epoch \
			"$BATCH_ORCHESTRATOR_SCRIPT"
	} > "$func_file"
	grep -q 'check_issue_pr_merged' "$func_file" 2>/dev/null \
		|| return 1
	# shellcheck disable=SC1090
	source "$func_file"
}

@test "functional: check_issue_resolved_upstream (closed issue) returns 0 with a reason and no PR" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	local mock_bin="$TEST_TMP/mock-bin-upfront-closed"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
case "$1" in
	issue) printf 'CLOSED\n' ;;
	pr) printf '' ;;
esac
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
	GIT_HOST=github

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	[[ "$rc" -eq 0 ]]
	[[ "$_UPFRONT_SKIP_REASON" == *'closed'* ]]
	[[ -z "$_UPFRONT_SKIP_PR" ]]
}

@test "functional: check_issue_resolved_upstream (merged PR, issue still open) returns 1 and logs a warning (#771)" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	local mock_bin="$TEST_TMP/mock-bin-upfront-merged"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
case "$1" in
	issue) printf 'OPEN\n' ;;
	pr) printf '123\n' ;;
esac
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
	GIT_HOST=github

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	# #771: a merged PR on a branch does not, by itself, resolve an issue
	# that is still open on GitHub — proceed with processing instead of
	# skipping, but still surface the evidence via a log warning.
	[[ "$rc" -eq 1 ]]
	[[ -z "$_UPFRONT_SKIP_REASON" ]]
	[[ -z "$_UPFRONT_SKIP_PR" ]]
	grep -q '123' "$TEST_TMP/log.out"
}

@test "functional: check_issue_resolved_upstream (reopened issue, merged PR) names REOPENED in the log" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	local mock_bin="$TEST_TMP/mock-bin-upfront-reopened"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
case "$1" in
	issue) printf 'OPEN\tREOPENED\n' ;;
	pr) printf '123\n' ;;
esac
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
	GIT_HOST=github

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	# The issue's stateReason (REOPENED) is fetched alongside state and
	# named in the merged-PR gate log, so an operator scanning logs can
	# tell a reopened issue apart from one that was simply never closed.
	[[ "$rc" -eq 1 ]]
	[[ -z "$_UPFRONT_SKIP_REASON" ]]
	[[ -z "$_UPFRONT_SKIP_PR" ]]
	grep -q 'REOPENED' "$TEST_TMP/log.out"
	grep -q '123' "$TEST_TMP/log.out"
}

@test "functional: check_issue_resolved_upstream (SKIP_ON_MERGED_PR set) skips on a merged PR" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	local mock_bin="$TEST_TMP/mock-bin-upfront-override"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
case "$1" in
	issue) printf 'OPEN\n' ;;
	pr) printf '123\n' ;;
esac
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
	GIT_HOST=github
	SKIP_ON_MERGED_PR=1

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	# Opt-in override: restores the pre-#771 behavior of treating a
	# merged PR on the issue's branch as resolution.
	[[ "$rc" -eq 0 ]]
	[[ "$_UPFRONT_SKIP_REASON" == *'123'* ]]
	[[ "$_UPFRONT_SKIP_PR" == "123" ]]
	grep -q 'SKIP_ON_MERGED_PR' "$TEST_TMP/log.out"
}

@test "functional: check_issue_resolved_upstream (closed issue) still skips when SKIP_ON_MERGED_PR is set" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	# The CLOSED check runs first and returns before the merged-PR /
	# override check is ever reached, so SKIP_ON_MERGED_PR must have no
	# bearing on a closed issue — it already skips on its own (#771). A
	# mock that fails hard on "gh pr" proves the short-circuit: if the
	# override path were consulted, this test would fail instead of
	# passing vacuously.
	local mock_bin="$TEST_TMP/mock-bin-upfront-closed-override"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
case "$1" in
	issue) printf 'CLOSED\n' ;;
	pr)
		echo "gh pr list should not run once the issue is closed" >&2
		exit 1
		;;
esac
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
	GIT_HOST=github
	SKIP_ON_MERGED_PR=1

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	[[ "$rc" -eq 0 ]]
	[[ "$_UPFRONT_SKIP_REASON" == *'closed'* ]]
	[[ -z "$_UPFRONT_SKIP_PR" ]]
}

@test "functional: check_issue_resolved_upstream returns 1 when issue is open and no PR is merged" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	local mock_bin="$TEST_TMP/mock-bin-upfront-open"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
case "$1" in
	issue) printf 'OPEN\n' ;;
	pr) printf '' ;;
esac
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
	GIT_HOST=github

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ -z "$_UPFRONT_SKIP_PR" ]]
}

# =============================================================================
# ISSUE #781: close-propagation grace window and REOPENED on the up-front gate
# =============================================================================
#
# #771 made check_issue_resolved_upstream process an open issue with a merged
# branch PR instead of skipping it — correct for a stale merge, but it also
# reprocesses an issue whose PR merged moments ago and simply hasn't had the
# close webhook land yet. #781 narrows that: a merge younger than
# MERGED_PR_GRACE_SECONDS (default 120) still skips (AC2), a merge older than
# the window still processes exactly as #771 established (AC1), and an issue
# GitHub reports as `stateReason: REOPENED` always processes regardless of
# merge age, because that reason means someone deliberately reopened partial
# work rather than a propagation lag (AC3).
#
# check_issue_resolved_upstream() isn't written yet for any of this, so these
# tests are expected to fail (RED) until that gate is extended — the same
# "source the real function, skip if absent" harness already used above will
# start exercising the real code the moment it exists.

# Smart `gh` stub for the gate tests below. Real `gh ... --json F --jq E`
# resolves E against GitHub's live JSON; this stub builds the same shape from
# MOCK_ISSUE_STATE / MOCK_STATE_REASON / MOCK_PR_NUMBER / MOCK_PR_MERGED_AT
# and pipes it through the real `jq` binary using whatever --jq expression
# the caller passed. That keeps these tests bound only to the GitHub fields
# the gate reads, not to the exact jq filter the implementation writes.
_stub_gh_gate() {
	local mock_bin="$TEST_TMP/mock-bin-gate-$$-$RANDOM"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
subcmd="$1"
shift
jq_expr="."
while [[ $# -gt 0 ]]; do
	case "$1" in
		--jq) jq_expr="$2"; shift 2 ;;
		*) shift ;;
	esac
done

payload="null"
case "$subcmd" in
	issue)
		reason="null"
		[[ -n "${MOCK_STATE_REASON:-}" ]] && reason="\"$MOCK_STATE_REASON\""
		payload="{\"state\":\"${MOCK_ISSUE_STATE:-OPEN}\",\"stateReason\":$reason}"
		;;
	pr)
		if [[ -n "${MOCK_PR_NUMBER:-}" ]]; then
			merged="null"
			[[ -n "${MOCK_PR_MERGED_AT:-}" ]] \
				&& merged="\"$MOCK_PR_MERGED_AT\""
			payload="[{\"number\":${MOCK_PR_NUMBER},\"mergedAt\":$merged}]"
		else
			payload="[]"
		fi
		;;
esac

printf '%s' "$payload" | jq -r "$jq_expr"
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
}

# Prints an ISO-8601 UTC timestamp <offset> seconds before "now" — GNU-then-
# BSD fallback, mirroring _iso_to_epoch's own portability shim so a merge
# timestamp built here round-trips through the real function under test.
_iso_seconds_ago() {
	local offset="$1"
	local epoch=$((EPOCHSECONDS - offset))
	date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
		|| date -u -r "$epoch" +%Y-%m-%dT%H:%M:%SZ
}

@test "functional: check_issue_resolved_upstream skips a PR merged inside the grace window (AC2, #781)" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	export MOCK_ISSUE_STATE=OPEN
	export MOCK_PR_NUMBER=123
	export MOCK_PR_MERGED_AT=$(_iso_seconds_ago 10)
	_stub_gh_gate
	GIT_HOST=github
	unset SKIP_ON_MERGED_PR

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "a PR merged 10s ago was not skipped (rc=$rc)"
	[[ "$_UPFRONT_SKIP_PR" == "123" ]]
	[[ "$_UPFRONT_SKIP_REASON" == *'123'* ]]
}

@test "functional: check_issue_resolved_upstream processes an issue whose merged PR predates the grace window (AC1, #781)" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	export MOCK_ISSUE_STATE=OPEN
	export MOCK_PR_NUMBER=123
	export MOCK_PR_MERGED_AT=$(_iso_seconds_ago $((10 * 24 * 60 * 60)))
	_stub_gh_gate
	GIT_HOST=github
	unset SKIP_ON_MERGED_PR

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	# #771 preserved: an old merge is stale evidence, not resolution.
	[[ "$rc" -eq 1 ]] \
		|| fail "a 10-day-old merged PR was skipped instead of processed"
	[[ -z "$_UPFRONT_SKIP_REASON" ]]
	[[ -z "$_UPFRONT_SKIP_PR" ]]
	grep -q '123' "$TEST_TMP/log.out"
}

@test "functional: check_issue_resolved_upstream honors a custom MERGED_PR_GRACE_SECONDS window (#781)" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	export MOCK_ISSUE_STATE=OPEN
	export MOCK_PR_NUMBER=123
	export MOCK_PR_MERGED_AT=$(_iso_seconds_ago 30)
	_stub_gh_gate
	GIT_HOST=github
	unset SKIP_ON_MERGED_PR
	MERGED_PR_GRACE_SECONDS=5

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	# A merge 30s old falls outside a 5s window even though it would have
	# been inside the 120s default — the override must actually narrow it.
	[[ "$rc" -eq 1 ]] \
		|| fail "MERGED_PR_GRACE_SECONDS=5 did not shrink the window (rc=$rc)"
}

@test "functional: check_issue_resolved_upstream never skips a REOPENED issue inside the grace window (AC3, #781)" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	export MOCK_ISSUE_STATE=OPEN
	export MOCK_STATE_REASON=REOPENED
	export MOCK_PR_NUMBER=123
	export MOCK_PR_MERGED_AT=$(_iso_seconds_ago 10)
	_stub_gh_gate
	GIT_HOST=github
	unset SKIP_ON_MERGED_PR

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	# A merge this fresh would otherwise skip (see the grace-window test
	# above) — REOPENED must override the window, not merely widen it.
	[[ "$rc" -eq 1 ]] \
		|| fail "a REOPENED issue was skipped despite a fresh merge (rc=$rc)"
	[[ -z "$_UPFRONT_SKIP_REASON" ]]
	[[ -z "$_UPFRONT_SKIP_PR" ]]
	grep -qi 'reopen' "$TEST_TMP/log.out" \
		|| fail "log did not name REOPENED as the reason to proceed"
}

@test "functional: check_issue_pr_merged reconciles a merged PR on a still-open issue (#740)" {
	# The two gates diverge here and that divergence is the point of the
	# #771 split: the SAME gh state (issue OPEN, branch PR merged) makes
	# check_issue_resolved_upstream return 1 (proceed) up front, but makes
	# check_issue_pr_merged return 0 (reconcile) at a failure site — where
	# it is evidence about the run that just executed. #740's canonical
	# case is process-pr merging a PR then timing out before the
	# issue-close propagated.
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	_stub_gh_pr_merged
	GIT_HOST=github
	unset SKIP_ON_MERGED_PR

	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"

	local reconcile_rc=0
	check_issue_pr_merged 695 || reconcile_rc=$?
	[[ "$reconcile_rc" -eq 0 ]]
	[[ "$_RECONCILE_PR" == "735" ]]
	[[ "$_RECONCILE_REASON" == *'735'* ]]

	local upfront_rc=0
	check_issue_resolved_upstream 695 || upfront_rc=$?
	[[ "$upfront_rc" -eq 1 ]]
}

@test "functional: check_issue_pr_merged returns 1 when no PR merged and issue open" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	_stub_gh_pr_not_merged
	GIT_HOST=github

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ -z "$_RECONCILE_REASON" ]]
	[[ -z "$_RECONCILE_PR" ]]
}

@test "functional: check_issue_pr_merged does NOT reconcile a closed issue with no merged PR (#985)" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	local mock_bin="$TEST_TMP/mock-bin-reconcile-closed"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
case "$1" in
	issue) printf 'CLOSED\n' ;;
	pr) printf '' ;;
esac
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
	GIT_HOST=github

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ -z "$_RECONCILE_REASON" ]]
	[[ -z "$_RECONCILE_PR" ]]
}

@test "functional: check_issue_pr_merged is a no-op for a non-github GIT_HOST" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	local mock_bin="$TEST_TMP/mock-bin-reconcile-nongithub"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
echo "gh should not be called for a non-github GIT_HOST" >&2
exit 1
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
	GIT_HOST=gitlab

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 1 ]]
}

@test "functional: check_issue_resolved_upstream is a no-op for a non-github GIT_HOST" {
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	# gh must not even be invoked for a non-github host — a mock that fails
	# hard if called proves the short-circuit happens before any gh call.
	local mock_bin="$TEST_TMP/mock-bin-upfront-nongithub"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
echo "gh should not be called for a non-github GIT_HOST" >&2
exit 1
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
	GIT_HOST=gitlab

	local rc=0
	check_issue_resolved_upstream 690 || rc=$?

	[[ "$rc" -eq 1 ]]
}

# Extracts the call-site "if check_issue_resolved_upstream "$issue"; then
# ... fi" block from the main loop. Returns 1 (without aborting) if the
# anchor is not found so callers skip rather than false-fail on an
# unrelated script change.
_extract_upfront_call_site_block() {
	local block_file="$TEST_TMP/upfront_call_site.bash"
	awk '/^    if check_issue_resolved_upstream /,/^    fi$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$block_file"
	grep -q 'check_issue_resolved_upstream' "$block_file" 2>/dev/null \
		|| return 1
	printf '%s\n' "$block_file"
}

# Sources the extracted call-site block inside a one-shot for-loop (so
# `continue` has a loop to act on), with check_issue_resolved_upstream
# stubbed via CIRU_RC/CIRU_REASON/CIRU_PR (so this test exercises only the
# call-site wiring, not the gh queries — those are covered above) and
# log/update_issue_field/update_progress mocked to capture calls instead of
# touching the real filesystem. _process_issue_reached is set to true only
# if the block falls through without hitting `continue` — mirroring how the
# real loop would fall through to `if process_issue "$issue"; then`.
_run_upfront_call_site() {
	local block_file="$1"

	log()                { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	update_issue_field() { printf '%s\n' "$*" >> "$TEST_TMP/update.out"; }
	update_progress()    { printf 'called\n' >> "$TEST_TMP/progress.out"; }
	emit_event()         { printf '%s\n' "$*" >> "$TEST_TMP/events.out"; }
	check_issue_resolved_upstream() {
		_UPFRONT_SKIP_REASON="${CIRU_REASON:-}"
		_UPFRONT_SKIP_PR="${CIRU_PR:-}"
		return "${CIRU_RC:-1}"
	}

	: > "$TEST_TMP/log.out"
	: > "$TEST_TMP/update.out"
	: > "$TEST_TMP/progress.out"
	: > "$TEST_TMP/events.out"

	issue=690
	consecutive_failures="${CF_IN:-2}"
	_PREFLIGHT_SKIPPED="${PREFLIGHT_IN:-false}"
	_process_issue_reached=false

	for _once in 1; do
		# shellcheck disable=SC1090
		source "$block_file"
		_process_issue_reached=true
	done
}

@test "functional: call-site (resolved) does not set _PREFLIGHT_SKIPPED and leaves consecutive_failures untouched" {
	local block_file
	block_file=$(_extract_upfront_call_site_block) \
		|| skip "up-front call-site block not found (script changed)"

	CIRU_RC=0 CIRU_REASON="already closed on GitHub" CIRU_PR="" \
		PREFLIGHT_IN=false CF_IN=2 _run_upfront_call_site "$block_file"

	[[ "$_PREFLIGHT_SKIPPED" == false ]]
	[[ "$consecutive_failures" -eq 2 ]]
}

@test "functional: call-site (resolved) bypasses process_issue via continue and records skipped" {
	local block_file
	block_file=$(_extract_upfront_call_site_block) \
		|| skip "up-front call-site block not found (script changed)"

	CIRU_RC=0 CIRU_REASON="already closed on GitHub" CIRU_PR="" \
		_run_upfront_call_site "$block_file"

	[[ "$_process_issue_reached" == false ]]
	grep -q 'status' "$TEST_TMP/update.out"
	grep -q 'skipped' "$TEST_TMP/update.out"
	[[ -s "$TEST_TMP/progress.out" ]]
}

@test "functional: call-site (resolved) records the skip reason in the error field" {
	# The post-run skip summary prints "$.error // \"unknown reason\"" for
	# every skipped issue. Without this write an up-front skip would be
	# reported as "unknown reason" under the preflight-validation heading,
	# misattributing a closed-issue skip to a malformed issue body.
	local block_file
	block_file=$(_extract_upfront_call_site_block) \
		|| skip "up-front call-site block not found (script changed)"

	CIRU_RC=0 CIRU_REASON="already closed on GitHub" CIRU_PR="" \
		_run_upfront_call_site "$block_file"

	grep -q 'error' "$TEST_TMP/update.out"
	grep -q 'already closed on GitHub' "$TEST_TMP/update.out"
}

@test "functional: call-site (resolved) emits a terminal issue_end skipped event" {
	# The `continue` on this path bypasses the loop's own issue_end emit,
	# so the gate must emit its own — otherwise telemetry sees an issue
	# that started and never terminated.
	local block_file
	block_file=$(_extract_upfront_call_site_block) \
		|| skip "up-front call-site block not found (script changed)"

	CIRU_RC=0 CIRU_REASON="already closed on GitHub" CIRU_PR="" \
		_run_upfront_call_site "$block_file"

	grep -q 'issue_end' "$TEST_TMP/events.out"
	grep -q 'outcome=skipped' "$TEST_TMP/events.out"
}

@test "functional: call-site (merged PR) also records the PR number" {
	local block_file
	block_file=$(_extract_upfront_call_site_block) \
		|| skip "up-front call-site block not found (script changed)"

	CIRU_RC=0 CIRU_REASON="PR #123 already merged" CIRU_PR="123" \
		_run_upfront_call_site "$block_file"

	[[ "$_process_issue_reached" == false ]]
	grep -q 'pr' "$TEST_TMP/update.out"
	grep -q '123' "$TEST_TMP/update.out"
}

@test "functional: call-site falls through to process_issue when not resolved" {
	local block_file
	block_file=$(_extract_upfront_call_site_block) \
		|| skip "up-front call-site block not found (script changed)"

	CIRU_RC=1 PREFLIGHT_IN=false CF_IN=1 _run_upfront_call_site "$block_file"

	# No status write, and the block falls through to process_issue rather
	# than skipping — leaving the preflight-skip signal to process_issue().
	[[ "$_process_issue_reached" == true ]]
	[[ ! -s "$TEST_TMP/update.out" ]]
	[[ "$_PREFLIGHT_SKIPPED" == false ]]
	[[ "$consecutive_failures" -eq 1 ]]
}

@test "functional: open issue with merged PR is processed, not skipped, end to end (#771)" {
	# ISSUE #771: the two tests above each exercise one half of the gate —
	# check_issue_resolved_upstream() in isolation (mocked gh, real
	# function) and the call-site wiring in isolation (stubbed
	# check_issue_resolved_upstream). Neither proves the two halves work
	# together for the reported scenario. This test wires the REAL
	# check_issue_resolved_upstream() (sourced from the script, driven by
	# a mocked gh reporting an OPEN issue with a merged PR on its branch)
	# straight into the REAL call-site block, so it stands in for the
	# reported case: an open issue whose branch PR merged must be
	# processed, not silently recorded as resolved.
	source_check_issue_resolved_upstream \
		|| skip "check_issue_resolved_upstream() not yet present"

	local block_file
	block_file=$(_extract_upfront_call_site_block) \
		|| skip "up-front call-site block not found (script changed)"

	_stub_gh_pr_merged
	GIT_HOST=github

	log()                { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	update_issue_field() { printf '%s\n' "$*" >> "$TEST_TMP/update.out"; }
	update_progress()    { printf 'called\n' >> "$TEST_TMP/progress.out"; }
	emit_event()         { printf '%s\n' "$*" >> "$TEST_TMP/events.out"; }

	: > "$TEST_TMP/log.out"
	: > "$TEST_TMP/update.out"
	: > "$TEST_TMP/progress.out"
	: > "$TEST_TMP/events.out"

	issue=690
	consecutive_failures=0
	_PREFLIGHT_SKIPPED=false
	_process_issue_reached=false

	for _once in 1; do
		# shellcheck disable=SC1090
		source "$block_file"
		_process_issue_reached=true
	done

	# The real gate must fall through to process_issue rather than
	# recording a skip: no status/pr write, no progress update, and the
	# circuit-breaker counter left untouched.
	[[ "$_process_issue_reached" == true ]]
	[[ ! -s "$TEST_TMP/update.out" ]]
	[[ ! -s "$TEST_TMP/progress.out" ]]
	[[ "$consecutive_failures" -eq 0 ]]
	# The merged-PR evidence is still surfaced, just not acted on as a skip.
	grep -q '735' "$TEST_TMP/log.out"
}

# =============================================================================
# ISSUE #397: surface deploy-verify failures in batch post-run summary
# =============================================================================

# --- Static analysis: deploy_verify_failed field in per-issue structure ---

@test "init_status per-issue structure includes deploy_verify_failed field" {
	# Each issue entry built in init_status() must include
	# deploy_verify_failed: false so the field is always present in
	# status.json even before the orchestrator runs.
	local body
	body=$(awk '/^init_status\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'deploy_verify_failed'* ]]
}

@test "deploy_verify_failed initialised to false (not null or missing)" {
	# Must be boolean false, not null, so select(.deploy_verify_failed == true)
	# never matches an uninitialised field.
	local body
	body=$(awk '/^init_status\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'"deploy_verify_failed": false'* ]]
}

# --- Static analysis: flag propagation in process_issue ---

@test "process_issue detects deploy-verify failure via .degraded_stages in status file" {
	# Integration path: a per-issue status file with .degraded_stages containing
	# a "deploy_verify:..." entry must produce dv_cmd_failed=true when evaluated
	# with the same jq expression that process_issue uses. This exercises the
	# full chain from .degraded_stages (written by implement-issue-orchestrator)
	# to the deploy_verify_failed flag recorded in batch status.json.
	local status_file="$TEST_TMP/issue-status.json"
	printf '{"degraded_stages":["deploy_verify:deploy_failed:exit=1"]}' \
		> "$status_file"
	local dv_cmd_failed
	dv_cmd_failed=$(jq -r \
		'[.degraded_stages[]? | select(startswith("deploy_verify:"))] | length > 0' \
		"$status_file")
	[[ "$dv_cmd_failed" == "true" ]]
}

@test "process_issue updates deploy_verify_failed field in batch status.json" {
	# When deploy_cmd_failed is true the batch must record the failure in
	# the per-issue entry via update_issue_field "deploy_verify_failed".
	local body
	body=$(awk '/^process_issue\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'deploy_verify_failed'* ]]
}

@test "process_issue deploy-verify check does not set impl_status to error" {
	# A non-blocking deploy-verify failure must NOT change impl_status —
	# the issue still completes. Verify the flag-propagation block only
	# calls update_issue_field, not any impl_status assignment.
	local body
	body=$(awk '/Propagate non-blocking deploy-verify/,/already_implemented/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" 2>/dev/null)
	[[ "$body" != *'impl_status='* ]]
}

# --- Static analysis: post-run warning block ---

@test "batch complete section warns about deploy-verify failures" {
	# The post-run summary must log a warning when any issue has
	# deploy_verify_failed set, so operators cannot miss it.
	grep -qE 'DEPLOY-VERIFY FAILURES|deploy.verify.fail' \
		"$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "batch complete warning block checks deploy_verify_failed count" {
	# The warning must only fire when there are actual failures, not on
	# every batch run. Verify the count variable gates the warning block.
	grep -q '_dv_failed_count' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "batch complete warning appears after Batch Complete header" {
	# The deploy-verify failure block must be in the post-run section
	# (after the Batch Complete header), not inside a per-issue function.
	local bc_line dv_line
	bc_line=$(grep -n 'Batch Complete' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| tail -1 | cut -d: -f1)
	dv_line=$(grep -n '_dv_failed_count' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| tail -1 | cut -d: -f1)
	[[ -n "$bc_line" ]]
	[[ -n "$dv_line" ]]
	(( dv_line > bc_line ))
}

# --- Static analysis: summary.json includes deploy_verify_failed ---

@test "summary.json jq filter includes deploy_verify_failed per-issue field" {
	# The summary.json written at the end must expose deploy_verify_failed
	# so callers (handle-issues, CI, humans) can query failures without
	# parsing the full status.json.
	local body
	body=$(awk '/Write summary/,/log.*Summary written/' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'deploy_verify_failed'* ]]
}

@test "summary.json includes deploy_verify_failed count in progress" {
	# .progress.deploy_verify_failed must be emitted so consumers can see
	# the failure count at a glance without iterating over .issues[].
	local body
	body=$(awk '/Write summary.*include/,/log.*Summary written/' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'deploy_verify_failed'* ]]
}

# --- Functional simulation: deploy_verify_failed summary count ---

_make_deploy_verify_status_json() {
	local file="$1"
	jq -n '{
		state: "completed",
		progress: {
			total: 4,
			completed: 3,
			failed: 1,
			pending: 0,
			in_progress: 0,
			merge_blocked: 0
		},
		issues: [
			{number: "10", status: "completed", pr: 5,
			 deploy_verify_failed: true},
			{number: "11", status: "completed", pr: 6,
			 deploy_verify_failed: false},
			{number: "12", status: "completed", pr: 7,
			 deploy_verify_failed: true},
			{number: "13", status: "failed", pr: null,
			 deploy_verify_failed: false}
		],
		last_update: "2024-01-01T00:00:00Z"
	}' > "$file"
}

_simulate_dv_failed_count() {
	local status_file="$1"
	jq '[.issues[] | select(.deploy_verify_failed == true)] | length' \
		"$status_file"
}

@test "functional: deploy_verify_failed count is 2 from mixed-status batch" {
	local status_file="$TEST_TMP/dv-status.json"
	_make_deploy_verify_status_json "$status_file"
	local count
	count=$(_simulate_dv_failed_count "$status_file")
	[[ "$count" == "2" ]]
}

@test "functional: failed issues with deploy_verify_failed false not counted" {
	# A failed issue that did not reach deploy-verify must not inflate the count.
	local status_file="$TEST_TMP/dv-status.json"
	_make_deploy_verify_status_json "$status_file"
	local count
	count=$(jq \
		'[.issues[] | select(.status == "failed" and .deploy_verify_failed == true)] | length' \
		"$status_file")
	[[ "$count" == "0" ]]
}

@test "functional: summary progress deploy_verify_failed count computed correctly" {
	# Simulate the summary.json .progress computation and verify the count.
	local status_file="$TEST_TMP/dv-status.json"
	_make_deploy_verify_status_json "$status_file"
	local result count
	result=$(jq '(.progress + {
		deploy_verify_failed:
			([.issues[] | select(.deploy_verify_failed == true)] | length)
	})' "$status_file")
	count=$(printf '%s' "$result" | jq '.deploy_verify_failed')
	[[ "$count" == "2" ]]
}

# =============================================================================
# ISSUE #418 TASK 2: validate_issue_for_processing() preflight
# =============================================================================

# --- Static analysis: function definition ---

@test "validate_issue_for_processing function is defined in the script" {
	grep -qE '^validate_issue_for_processing\(\)' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "validate_issue_for_processing is called inside process_issue" {
	local body
	body=$(awk '/^process_issue\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'validate_issue_for_processing'* ]]
}

# --- Static analysis: skip detection conditions ---

@test "validate_issue_for_processing checks for needs-explore label" {
	local body
	body=$(_extract_function_body validate_issue_for_processing \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'needs-explore'* ]]
}

@test "validate_issue_for_processing checks for missing Implementation Tasks" {
	local body
	body=$(_extract_function_body validate_issue_for_processing \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'Implementation Tasks'* ]]
}

# --- Static analysis: Check 3 structural validation trigger ---

@test "Check 3 fires for bodies with ## Implementation Tasks (not only pipeline-autocreated)" {
	# The Check 3 grep condition must reference '## Implementation Tasks' so
	# that any body carrying that section is subject to assert_issue_valid,
	# not just bodies marked <!-- pipeline-autocreated -->.
	local fn_body check3_block
	fn_body=$(_extract_function_body validate_issue_for_processing \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	check3_block=$(printf '%s\n' "$fn_body" \
		| awk '/Check 3/,/^	fi$/' | head -15)
	[[ "$check3_block" == *'Implementation Tasks'* ]]
}

@test "Check 3 still fires for bodies with pipeline-autocreated marker" {
	local fn_body check3_block
	fn_body=$(_extract_function_body validate_issue_for_processing \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	check3_block=$(printf '%s\n' "$fn_body" \
		| awk '/Check 3/,/^	fi$/' | head -15)
	[[ "$check3_block" == *'pipeline-autocreated'* ]]
}

# --- Static analysis: enrich-inline path ---

@test "validate_issue_for_processing enriches inline when ENRICH_FOLLOWUPS is set" {
	local body
	body=$(_extract_function_body validate_issue_for_processing \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'ENRICH_FOLLOWUPS'* ]]
	[[ "$body" == *'enrich-issue'* ]]
}

# --- Static analysis: gh failure safety ---

@test "validate_issue_for_processing gh failure is non-fatal" {
	# A gh failure (network/auth error) must not cause the function to return
	# 1 — it must use || return 0 or || true so the orchestrator's own
	# issue-validation logic remains the safety net.
	local body
	body=$(_extract_function_body validate_issue_for_processing \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'|| return 0'* ]] || [[ "$body" == *'|| true'* ]]
}

# --- Static analysis: skipped status set in process_issue ---

@test "process_issue sets status to skipped on preflight failure" {
	local body
	body=$(awk '/^process_issue\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'"skipped"'* ]]
}

@test "process_issue logs skip reason on preflight failure" {
	local body
	body=$(awk '/^process_issue\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'_SKIP_REASON'* ]]
}

@test "process_issue returns 0 on preflight skip (non-fatal)" {
	# The skip path inside process_issue must return 0 so that
	# consecutive_failures is not incremented and the circuit breaker
	# is not triggered for preflight-skipped issues.
	local body skip_block
	body=$(awk '/^process_issue\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	skip_block=$(printf '%s\n' "$body" \
		| awk '/validate_issue_for_processing/,/return 0/' \
		| head -15)
	[[ "$skip_block" == *'return 0'* ]]
}

# --- Static analysis: progress.skipped counter ---

@test "update_progress includes a progress.skipped field" {
	local body
	body=$(awk '/^update_progress\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'progress.skipped'* ]]
}

@test "update_progress does not count skipped under failed" {
	local body failed_line
	body=$(awk '/^update_progress\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	failed_line=$(printf '%s\n' "$body" | grep 'progress\.failed')
	[[ "$failed_line" != *'skipped'* ]]
}

@test "init_status progress object includes skipped field" {
	local body
	body=$(awk '/^init_status\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'skipped'* ]]
}

@test "summary.json jq filter includes skipped in progress" {
	# The Write summary section must emit a skipped count so consumers
	# can query preflight-skipped issues without iterating .issues[].
	local body
	body=$(awk '/Write summary/,/log.*Summary written/' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'skipped'* ]]
}

@test "batch post-run section warns about skipped issues" {
	# The batch post-run log must surface skipped issues so operators can
	# see at a glance that issues were skipped and why.
	grep -qE 'SKIPPED: \$_skipped_count|preflight.skipped' \
		"$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "batch post-run skipped heading is not preflight-specific (#771)" {
	# Issues are now also skipped by the up-front resolved-upstream gate,
	# not just by preflight validation. A heading that names only
	# preflight misattributes a closed-issue skip to a malformed body.
	local heading
	heading=$(grep -A1 'SKIPPED: \$_skipped_count' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$heading" != *'PREFLIGHT SKIPPED'* ]]
	[[ "$heading" == *'resolved upstream'* ]]
}

@test "batch post-run skipped warning tracks count via _skipped_count" {
	grep -q '_skipped_count' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "batch post-run skipped warning appears after Batch Complete header" {
	local bc_line sk_line
	bc_line=$(grep -n 'Batch Complete' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| tail -1 | cut -d: -f1)
	sk_line=$(grep -n '_skipped_count' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| tail -1 | cut -d: -f1)
	[[ -n "$bc_line" ]]
	[[ -n "$sk_line" ]]
	(( sk_line > bc_line ))
}

# --- Functional simulation: skipped counted separately from failed ---

_make_skipped_preflight_status_json() {
	local file="$1"
	jq -n '{
		state: "running",
		progress: {
			total: 5,
			completed: 0,
			failed: 0,
			skipped: 0,
			pending: 0,
			in_progress: 0,
			merge_blocked: 0
		},
		issues: [
			{number: "1", status: "completed"},
			{number: "2", status: "skipped"},
			{number: "3", status: "failed"},
			{number: "4", status: "skipped"},
			{number: "5", status: "pending"}
		],
		last_update: "2024-01-01T00:00:00Z"
	}' > "$file"
}

_simulate_update_progress_v2() {
	local status_file="$1"
	jq '.progress.completed =
			([.issues[] | select(.status == "completed"
				or .status == "already_done")] | length) |
		.progress.failed =
			([.issues[] | select(.status == "failed")] | length) |
		.progress.skipped =
			([.issues[] | select(.status == "skipped")] | length) |
		.progress.merge_blocked =
			([.issues[] | select(.status == "merge_blocked")] | length) |
		.progress.in_progress =
			([.issues[] | select(.status == "in_progress")] | length) |
		.progress.pending =
			([.issues[] | select(.status == "pending")] | length)' \
		"$status_file"
}

@test "progress simulation v2: skipped issues counted in skipped field" {
	local status_file="$TEST_TMP/preflight-skipped-status.json"
	_make_skipped_preflight_status_json "$status_file"
	local result count
	result=$(_simulate_update_progress_v2 "$status_file")
	count=$(printf '%s' "$result" | jq '.progress.skipped')
	[[ "$count" == "2" ]]
}

@test "progress simulation v2: skipped issues NOT counted under failed" {
	local status_file="$TEST_TMP/preflight-skipped-status.json"
	_make_skipped_preflight_status_json "$status_file"
	local result count
	result=$(_simulate_update_progress_v2 "$status_file")
	count=$(printf '%s' "$result" | jq '.progress.failed')
	[[ "$count" == "1" ]]
}

@test "progress simulation v2: final_failed excludes skipped" {
	# When there are only skipped issues and no true failures,
	# progress.failed must be 0 so the batch state is 'completed'
	# not 'completed_with_errors'.
	local status_file="$TEST_TMP/all-skipped-status.json"
	jq -n '{
		state: "running",
		progress: {total: 3, completed: 0, failed: 0, skipped: 0,
		           pending: 0, in_progress: 0, merge_blocked: 0},
		issues: [
			{number: "1", status: "skipped"},
			{number: "2", status: "completed"},
			{number: "3", status: "skipped"}
		],
		last_update: "2024-01-01T00:00:00Z"
	}' > "$status_file"
	local result final_failed
	result=$(_simulate_update_progress_v2 "$status_file")
	final_failed=$(printf '%s' "$result" | jq '.progress.failed')
	[[ "$final_failed" == "0" ]]
}

# =============================================================================
# FUNCTIONAL: validate_issue_for_processing — Check 3 body-validation skip
# =============================================================================
#
# Extract and source validate_issue_for_processing from batch-orchestrator.sh
# along with its collaborator assert_issue_valid from issue-body-lib.sh so the
# function can be exercised end-to-end with a mocked gh CLI.
# Returns 1 without aborting when either artefact is absent (skip guard).

source_validate_issue_for_processing() {
	local lib="$SCRIPT_DIR/issue-body-lib.sh"
	[[ -f "$lib" ]] || return 1
	# shellcheck disable=SC1090
	source "$lib"

	local func_file="$TEST_TMP/validate_issue_for_processing.bash"
	_extract_function_body validate_issue_for_processing \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$func_file"
	grep -q 'validate_issue_for_processing' "$func_file" 2>/dev/null \
		|| return 1
	# shellcheck disable=SC1090
	source "$func_file"
}

@test "functional: validate_issue_for_processing returns 1 with body-validation _SKIP_REASON when assert_issue_valid fails" {
	# Arrange ----------------------------------------------------------------
	# Mock gh to return a body that has ## Implementation Tasks but no
	# parseable task lines and no ## Acceptance Criteria.
	# This satisfies Check 2 (section present) so execution enters Check 3,
	# where assert_issue_valid returns 1 — triggering the skip path.
	local mock_bin="$TEST_TMP/mock-bin"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
# Return body with ## Implementation Tasks that fails assert_issue_valid:
# no parseable task lines, no ## Acceptance Criteria section.
printf '%s\n' '{"body":"## Implementation Tasks\n\nThis is prose, not a task line.\n\n## Background\n\nSome context.","labels":[]}'
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"

	source_validate_issue_for_processing \
		|| skip "validate_issue_for_processing() not yet present"

	# Stub collaborators so no real shell-outs are attempted.
	log()                  { :; }
	log_warn()             { :; }
	dispatch_composition() { return 1; }
	export ENRICH_FOLLOWUPS=false
	unset DEPLOY_VERIFY_CMD

	# Act --------------------------------------------------------------------
	_SKIP_REASON=""
	local rc=0
	validate_issue_for_processing 99 || rc=$?

	# Assert -----------------------------------------------------------------
	# Function must return 1 (skip, not fatal).
	[[ "$rc" -eq 1 ]]
	# _SKIP_REASON must be set to a body-validation message.
	[[ -n "$_SKIP_REASON" ]]
	[[ "$_SKIP_REASON" == *"body failed structural validation"* ]]
}

# =============================================================================
# TASK 4: PR-recovery WARN names the stuck stage (current_stage from status.json)
# =============================================================================

# --- Static analysis: recovery block reads current_stage ---

@test "recovery block reads .current_stage from issue status file" {
	# The recovery block must parse current_stage so the WARN is informative.
	# Extract the recovery comment block and check for current_stage usage.
	local recovery_block
	recovery_block=$(awk \
		'/Recovery: if the orchestrator exited/,/^        fi$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" 2>/dev/null | head -25 || true)
	[[ "$recovery_block" == *'current_stage'* ]]
}

@test "recovery WARN log_warn message references the stuck stage variable" {
	# The log_warn call inside the recovery block must name the stage —
	# either via a stuck_stage variable or by embedding current_stage directly.
	local recovery_block
	recovery_block=$(awk \
		'/Recovery: if the orchestrator exited/,/^        fi$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" 2>/dev/null | head -25 || true)
	# Must contain a log_warn that references stage information
	[[ "$recovery_block" == *'stuck'* ]] || \
		[[ "$recovery_block" == *'current_stage'* && \
		   "$recovery_block" == *'log_warn'* ]]
}

# --- Functional tests: the real recovery block, run via _run_state_dispatch ---

@test "recovery dispatch: warn names the stuck stage when current_stage is set" {
	# pr_review is after pr and before merge_pr — the genuine post-PR crash
	# the heuristic exists for, so it still recovers and still names its stage.
	_run_state_dispatch "error" 99 "pr_review"
	[[ "$d_status" == "success" ]]
	grep -q "(stuck at: pr_review)" "$d_log_file"
}

@test "recovery dispatch: merge_pr is not recovered even with a PR (i848)" {
	_run_state_dispatch "error" 5857 "merge_pr"
	[[ "$d_status" == "error" ]]
	refute grep -q "recovering as success" "$d_log_file"
}

@test "recovery dispatch: merge_pr_timeout is not recovered either (i848)" {
	_run_state_dispatch "error" 99 "merge_pr_timeout"
	[[ "$d_status" == "error" ]]
	refute grep -q "recovering as success" "$d_log_file"
}

@test "recovery dispatch: warn names stuck stage for any error state with PR" {
	_run_state_dispatch "interrupted_during_quality" 55 "run_tests"
	[[ "$d_status" == "success" ]]
	grep -q "(stuck at: run_tests)" "$d_log_file"
}

@test "recovery dispatch: warn falls back to 'unknown' when current_stage absent" {
	_run_state_dispatch "error" 77 "__absent__"
	[[ "$d_status" == "success" ]]
	grep -q "(stuck at: unknown)" "$d_log_file"
}

@test "recovery dispatch: still recovers as success when current_stage is set" {
	_run_state_dispatch "error" 42 "pr_review"
	[[ "$d_status" == "success" ]]
	[[ "$d_pr" == "42" ]]
}

# =============================================================================
# TASK 6 (i436): --implement-followups flag and post-batch follow-up wave
# =============================================================================

@test "--implement-followups flag is recognised in argument parsing" {
	grep -qE '^\s+--implement-followups\)' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "IMPLEMENT_FOLLOWUPS variable is initialised before argument parsing" {
	local decl_block
	decl_block=$(awk \
		'/^while \[\[ \$# -gt 0 \]\]; do/{exit} {print}' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$decl_block" == *'IMPLEMENT_FOLLOWUPS=false'* ]]
}

@test "IMPLEMENT_FOLLOWUPS defaults to false when no flag is passed" {
	grep -qE '^IMPLEMENT_FOLLOWUPS=false' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "usage documents the --implement-followups flag" {
	local body
	body=$(awk '/^usage\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'implement-followups'* ]]
}

@test "--no-implement-followups flag is recognised in argument parsing" {
	grep -qE '^\s+--no-implement-followups\)' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "--no-implement-followups case sets IMPLEMENT_FOLLOWUPS to false" {
	local body
	body=$(awk '/--no-implement-followups\)/,/^\s+;;/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" 2>/dev/null)
	[[ "$body" == *'IMPLEMENT_FOLLOWUPS=false'* ]]
}

@test "sweep_implement_followups function is defined in the script" {
	grep -qE '^sweep_implement_followups\(\)' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "sweep_implement_followups deduplicates follow-ups against original manifest" {
	# The function must compare collected follow-up numbers against ISSUE_ARRAY
	# (the original manifest) to avoid re-processing issues that were already
	# handled in the primary loop.
	local body
	body=$(awk '/^sweep_implement_followups\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'ISSUE_ARRAY'* ]]
}

# Extract and source sweep_implement_followups() from batch-orchestrator.sh so
# it can be exercised behaviorally with mocked process_issue/log/log_warn.
# Mirrors the source_batch_dispatch_composition() pattern in
# test-orchestrator-composition.bats.  Returns 1 (without aborting) when the
# function is not yet present so callers can skip.
source_sweep_implement_followups() {
	local func_file="$TEST_TMP/sweep_implement_followups.bash"
	awk '/^sweep_implement_followups\(\)/,/^\}$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$func_file"
	grep -q 'sweep_implement_followups()' "$func_file" 2>/dev/null || return 1
	# shellcheck disable=SC1090
	source "$func_file"
	load_terminal_status_def
}

@test "sweep_implement_followups surfaces depth-2 follow-ups via log_warn but does NOT implement them" {
	source_sweep_implement_followups || skip "sweep_implement_followups() not yet present"

	export MAX_FOLLOWUP_DEPTH=1
	export ENRICH_FOLLOWUPS=true
	ISSUE_ARRAY=(1)

	# Primary issue #1 completed with a depth-1 follow-up #100.
	cat > "$STATUS_FILE" <<-'JSON'
	{
	  "progress": {"total": 1, "pending": 0, "completed": 1, "failed": 0},
	  "issues": [
	    {"number": "1", "status": "completed", "follow_ups": ["100"]}
	  ]
	}
	JSON

	# Mocks: capture log_warn output and process_issue call list; simulate
	# follow-up #100 spawning a depth-2 follow-up #200 when implemented.
	log()      { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	log_warn() { printf '%s\n' "$*" >> "$TEST_TMP/warn.out"; }
	process_issue() {
		printf '%s\n' "$1" >> "$TEST_TMP/process_issue.calls"
		if [[ "$1" == "100" ]]; then
			jq '(.issues[] | select(.number == "100") | .follow_ups) = ["200"]' \
				"$STATUS_FILE" > "${STATUS_FILE}.tmp" \
				&& mv "${STATUS_FILE}.tmp" "$STATUS_FILE"
		fi
		return 0
	}

	sweep_implement_followups

	# Depth-1 follow-up #100 WAS implemented.
	grep -qx '100' "$TEST_TMP/process_issue.calls"
	# Depth-2 follow-up #200 was NOT implemented (beyond MAX_FOLLOWUP_DEPTH).
	refute grep -qx '200' "$TEST_TMP/process_issue.calls"
	# Depth-2 follow-up #200 WAS surfaced as a warning for manual triage.
	grep -q '200' "$TEST_TMP/warn.out"
	grep -q 'MAX_FOLLOWUP_DEPTH' "$TEST_TMP/warn.out"
}

@test "sweep_implement_followups registers a placeholder row and bumps progress totals before implementing" {
	source_sweep_implement_followups || skip "sweep_implement_followups() not yet present"

	export MAX_FOLLOWUP_DEPTH=1
	export ENRICH_FOLLOWUPS=true
	ISSUE_ARRAY=(1)

	cat > "$STATUS_FILE" <<-'JSON'
	{
	  "progress": {"total": 1, "pending": 0, "completed": 1, "failed": 0},
	  "issues": [
	    {"number": "1", "status": "completed", "follow_ups": ["100"]}
	  ]
	}
	JSON

	log()      { :; }
	log_warn() { :; }
	# process_issue records whether the #100 row already existed when it ran —
	# proving the sweep's placeholder injection (not process_issue) registered it.
	process_issue() {
		jq -e --arg n "$1" '.issues[] | select(.number == $n)' "$STATUS_FILE" \
			> "$TEST_TMP/row_present_$1" 2>/dev/null
		return 0
	}

	sweep_implement_followups

	# A placeholder row for #100 existed by the time process_issue ran.
	[[ -s "$TEST_TMP/row_present_100" ]]
	# progress.total/pending were bumped to reflect the wave-2 issue.
	[[ "$(jq '.progress.total' "$STATUS_FILE")" == "2" ]]
	[[ "$(jq '.progress.pending' "$STATUS_FILE")" == "1" ]]
}

@test "sweep_implement_followups invokes process_issue for each follow-up" {
	local body
	body=$(awk '/^sweep_implement_followups\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'process_issue'* ]]
}

@test "main body calls sweep_implement_followups when IMPLEMENT_FOLLOWUPS is true" {
	# After the primary issue loop, the script must call the sweep function
	# conditionally on the flag.  Two independent file-wide greps would pass
	# even if the guard and call are in unrelated positions (e.g. inside the
	# function definition vs the call site).  Scope the assertion to the
	# post-loop section by capturing only the content after the LAST bare
	# 'done' line (which closes the main issue for-loop), then verifying both
	# the IMPLEMENT_FOLLOWUPS conditional guard and the
	# sweep_implement_followups call are present within that scoped block.
	local post_loop
	post_loop=$(awk \
		'BEGIN{n=0} /^done$/{n=NR} {lines[NR]=$0} END{for(i=n+1;i<=NR;i++) print lines[i]}' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$post_loop" == *'sweep_implement_followups'* ]]
	[[ "$post_loop" == *'IMPLEMENT_FOLLOWUPS'* ]]
}

@test "--implement-followups sets ENRICH_FOLLOWUPS to true" {
	# When --implement-followups is passed it must imply --enrich-followups so
	# that needs-explore issues are enriched before being implemented.
	# Scope to the case branch only to avoid matching unrelated assignments.
	local body
	body=$(awk '/--implement-followups\)/,/^\s+;;/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" 2>/dev/null)
	[[ "$body" == *'ENRICH_FOLLOWUPS=true'* ]]
}

@test "sweep_implement_followups bumps progress.total for each wave-2 issue" {
	# update_progress derives completed/failed/skipped/etc. from .issues[]
	# but never recomputes .progress.total, which is set once at init to the
	# original manifest count.  When the sweep registers a wave-2 follow-up as
	# a new .issues[] row it MUST also increment .progress.total so the totals
	# stay consistent with the wave-2 outcomes.  Without this, completed+failed
	# can exceed total and pending can go negative.
	local body
	body=$(awk '/^sweep_implement_followups\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'.progress.total = (.progress.total + 1)'* ]]
}

@test "sweep_implement_followups bumps progress.pending for each wave-2 issue" {
	# A freshly-registered wave-2 follow-up starts in the "pending" state, so
	# .progress.pending must be incremented alongside .progress.total to keep
	# the registration snapshot internally consistent before process_issue
	# transitions the issue out of pending.
	local body
	body=$(awk '/^sweep_implement_followups\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'.progress.pending = (.progress.pending + 1)'* ]]
}

@test "wave-2 follow-up totals are bumped via real jq transformation" {
	# Behavioural check: extract the registration jq filter and run it against a
	# representative status.json to prove .progress.total/.pending actually
	# increment by one per registered wave-2 issue (not just that the text is
	# present).
	local status="$TEST_TMP/status.json"
	cat > "$status" <<-'JSON'
		{
		  "progress": { "total": 2, "completed": 2, "pending": 0,
		    "failed": 0, "skipped": 0, "in_progress": 0 },
		  "issues": [
		    { "number": "10", "status": "completed" },
		    { "number": "11", "status": "completed" }
		  ]
		}
	JSON

	local out
	out=$(jq --arg num "12" \
		'.issues += [{ "number": $num, "status": "pending" }]
		 | .progress.total = (.progress.total + 1)
		 | .progress.pending = (.progress.pending + 1)' \
		"$status")

	[[ "$(jq -r '.progress.total' <<< "$out")" == "3" ]]
	[[ "$(jq -r '.progress.pending' <<< "$out")" == "1" ]]
	[[ "$(jq -r '.issues | length' <<< "$out")" == "3" ]]
}

# =============================================================================
# TIMEOUT: gh issue view label-check in sweep_implement_followups
# =============================================================================

@test "sweep_implement_followups: label-check gh call is wrapped with timeout" {
	# Static: the timeout command must appear immediately before gh issue view
	# in the ENRICH_FOLLOWUPS=false label-check block.
	local body
	body=$(awk '/^sweep_implement_followups\(\)/,/^\}$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'timeout 30 gh issue view'* ]]
}

@test "sweep_implement_followups: gh timeout falls back to empty labels; issue proceeds" {
	# Behavioural: when timeout kills gh (exit 124), the '|| labels=""' fallback
	# must prevent the issue from being skipped — process_issue should still run.
	source_sweep_implement_followups \
		|| skip "sweep_implement_followups() not yet present"

	export MAX_FOLLOWUP_DEPTH=1
	export ENRICH_FOLLOWUPS=false
	ISSUE_ARRAY=(1)

	cat > "$STATUS_FILE" <<-'JSON'
	{
	  "progress": {"total": 1, "pending": 0, "completed": 1, "failed": 0},
	  "issues": [
	    {"number": "1", "status": "completed", "follow_ups": ["100"]}
	  ]
	}
	JSON

	log()      { :; }
	log_warn() { :; }
	process_issue() {
		printf '%s\n' "$1" >> "$TEST_TMP/process_issue.calls"
		return 0
	}

	# Stub gh: exit 124 (timeout-alike) so the '|| labels=""' path is taken.
	local stub_bin="$TEST_TMP/stub-bin"
	mkdir -p "$stub_bin"
	printf '#!/usr/bin/env bash\nexit 124\n' > "$stub_bin/gh"
	chmod +x "$stub_bin/gh"
	# Stub timeout: pass through to the stub gh without actually waiting.
	printf '#!/usr/bin/env bash\nshift; "$@"\n' > "$stub_bin/timeout"
	chmod +x "$stub_bin/timeout"
	export PATH="$stub_bin:$PATH"

	sweep_implement_followups

	# process_issue must have been called for #100 — timeout did NOT skip it.
	grep -qx '100' "$TEST_TMP/process_issue.calls"
}

# =============================================================================
# TASK 1 (i452): behavioral dedup — follow-ups already in ISSUE_ARRAY are
# skipped; genuinely new follow-ups are passed to process_issue
# =============================================================================

@test "sweep_implement_followups skips follow-up already in ISSUE_ARRAY and processes genuinely new follow-up" {
	# Behavioural: exercise the ISSUE_ARRAY dedup path end-to-end.
	# A follow-up whose number already appears in the original manifest must
	# not reach process_issue; a follow-up with a new number must.
	source_sweep_implement_followups \
		|| skip "sweep_implement_followups() not yet present"

	export MAX_FOLLOWUP_DEPTH=1
	# ENRICH_FOLLOWUPS=true bypasses the gh label-check so this test
	# stays focused purely on the ISSUE_ARRAY dedup path.
	export ENRICH_FOLLOWUPS=true
	# #200 is already in the original manifest.  A follow-up with the same
	# number must be deduped and NOT dispatched to process_issue.
	ISSUE_ARRAY=(1 200)

	# Issue #1 completed and produced two follow-ups:
	#   #200 — already in ISSUE_ARRAY (must be skipped by dedup)
	#   #300 — genuinely new (must reach process_issue)
	cat > "$STATUS_FILE" <<-'JSON'
	{
	  "progress": {"total": 2, "pending": 0, "completed": 2, "failed": 0},
	  "issues": [
	    {"number": "1",   "status": "completed", "follow_ups": ["200", "300"]},
	    {"number": "200", "status": "completed", "follow_ups": []}
	  ]
	}
	JSON

	log()      { :; }
	log_warn() { :; }
	process_issue() {
		printf '%s\n' "$1" >> "$TEST_TMP/process_issue.calls"
		return 0
	}

	sweep_implement_followups

	# #300 is genuinely new — must have been dispatched to process_issue.
	grep -qx '300' "$TEST_TMP/process_issue.calls"
	# #200 was already in the original manifest — must NOT be re-processed.
	! grep -qx '200' "$TEST_TMP/process_issue.calls"
}

@test "sweep_implement_followups skips follow-up rows already completed or already_implemented (#1270)" {
	source_sweep_implement_followups \
		|| fail "sweep_implement_followups() not found"

	local MAX_FOLLOWUP_DEPTH=1 ENRICH_FOLLOWUPS=true
	local _PREFLIGHT_SKIPPED=false _TERMINAL_STATUS=""
	ISSUE_ARRAY=(1)

	cat > "$STATUS_FILE" <<-'JSON'
	{
	  "progress": {"total": 4, "pending": 1, "completed": 3, "failed": 0},
	  "issues": [
	    {"number": "1", "status": "completed",
	     "follow_ups": ["100", "101", "102"]},
	    {"number": "100", "status": "completed", "follow_ups": []},
	    {"number": "101", "status": "already_implemented", "follow_ups": []},
	    {"number": "102", "status": "pending", "follow_ups": []}
	  ]
	}
	JSON

	log()      { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	log_warn() { :; }
	process_issue() {
		printf '%s\n' "$1" >> "$TEST_TMP/process_issue.calls"
		return 0
	}

	sweep_implement_followups

	[[ "$(< "$TEST_TMP/process_issue.calls")" == "102" ]] \
		|| fail "processed: $(< "$TEST_TMP/process_issue.calls")"
	grep -q '#100 row is completed' "$TEST_TMP/log.out" \
		|| fail "no skip log for #100"
	grep -q '#101 row is already_implemented' "$TEST_TMP/log.out" \
		|| fail "no skip log for #101"
	jq -e '.progress.total == 4' "$STATUS_FILE" > /dev/null \
		|| fail "batch status: $(< "$STATUS_FILE")"
}

@test "sweep_implement_followups skips a follow-up row already already_done (#1280)" {
	source_sweep_implement_followups \
		|| fail "sweep_implement_followups() not found"

	local MAX_FOLLOWUP_DEPTH=1 ENRICH_FOLLOWUPS=true
	local _PREFLIGHT_SKIPPED=false _TERMINAL_STATUS=""
	ISSUE_ARRAY=(1)

	cat > "$STATUS_FILE" <<-'JSON'
	{
	  "progress": {"total": 3, "pending": 1, "completed": 2, "failed": 0},
	  "issues": [
	    {"number": "1", "status": "completed",
	     "follow_ups": ["100", "102"]},
	    {"number": "100", "status": "already_done", "follow_ups": []},
	    {"number": "102", "status": "pending", "follow_ups": []}
	  ]
	}
	JSON

	log()      { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	log_warn() { :; }
	process_issue() {
		printf '%s\n' "$1" >> "$TEST_TMP/process_issue.calls"
		return 0
	}

	sweep_implement_followups

	[[ "$(< "$TEST_TMP/process_issue.calls")" == "102" ]] \
		|| fail "processed: $(< "$TEST_TMP/process_issue.calls")"
	grep -q '#100 row is already_done' "$TEST_TMP/log.out" \
		|| fail "no skip log for #100"
}

@test "sweep_implement_followups: an API-error halt stops the sweep and counts no failure (#949)" {
	source_sweep_implement_followups \
		|| fail "sweep_implement_followups() not found"
	local fn
	for fn in halt_on_api_error set_state; do
		eval "$(_extract_function_body "$fn" "$BATCH_ORCHESTRATOR_SCRIPT")"
		declare -F "$fn" > /dev/null || fail "$fn() not found"
	done

	local MAX_FOLLOWUP_DEPTH=1 ENRICH_FOLLOWUPS=true
	local MAX_CONSECUTIVE_FAILURES=3 consecutive_failures=0 exit_code=0
	local _PREFLIGHT_SKIPPED=false _TERMINAL_STATUS=""
	ISSUE_ARRAY=(1)

	cat > "$STATUS_FILE" <<-'JSON'
	{
	  "state": "running",
	  "progress": {"total": 1, "pending": 0, "completed": 1, "failed": 0},
	  "issues": [
	    {"number": "1", "status": "completed", "follow_ups": ["100", "101"]}
	  ]
	}
	JSON

	log()       { :; }
	log_warn()  { :; }
	log_error() { :; }
	emit_event() { printf '%s\n' "$*" >> "$TEST_TMP/events.out"; }
	# Like the real one, process_issue returns 0 on an API-error halt.
	process_issue() {
		printf '%s\n' "$1" >> "$TEST_TMP/process_issue.calls"
		[[ "$1" != "100" ]] || _TERMINAL_STATUS="api_error"
		return 0
	}

	sweep_implement_followups

	[[ "$(< "$TEST_TMP/process_issue.calls")" == "100" ]] \
		|| fail "processed: $(< "$TEST_TMP/process_issue.calls")"
	jq -e '.state == "api_error" and .progress.failed == 0' \
		"$STATUS_FILE" > /dev/null \
		|| fail "batch status: $(< "$STATUS_FILE")"
	[[ "$exit_code" -eq 2 ]] || fail "exit_code=$exit_code, expected 2"
	[[ "$consecutive_failures" -eq 0 ]] \
		|| fail "consecutive_failures=$consecutive_failures"
	grep -q 'batch_paused reason=api_error issue_num=100' \
		"$TEST_TMP/events.out" \
		|| fail "no api_error batch_paused event"
}

# =============================================================================
# TASK 1 (i554): post-enrich re-validation
# After an inline /enrich-issue dispatch_composition call returns rc=0,
# validate_issue_for_processing must re-fetch the body via gh issue view and
# re-run assert_issue_valid. If the body is still invalid the function sets
# _SKIP_REASON and returns 1 instead of proceeding.
# =============================================================================

# --- Static analysis ---

@test "revalidate_issue_after_enrich helper function is defined" {
	grep -qE '^revalidate_issue_after_enrich\(\)' \
		"$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "revalidate_issue_after_enrich re-fetches body via gh issue view" {
	local body
	body=$(_extract_function_body revalidate_issue_after_enrich \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'gh issue view'* ]]
}

@test "revalidate_issue_after_enrich runs assert_issue_valid" {
	local body
	body=$(_extract_function_body revalidate_issue_after_enrich \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'assert_issue_valid'* ]]
}

@test "validate_issue_for_processing re-validates after a successful enrich" {
	# Both enrich-success paths must gate on revalidate_issue_after_enrich
	# before returning 0. Expect at least two call sites (needs-explore +
	# missing Implementation Tasks).
	local body count
	body=$(_extract_function_body validate_issue_for_processing \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	count=$(grep -c 'revalidate_issue_after_enrich' <<< "$body")
	(( count >= 2 ))
}

# --- Functional: source both functions with a mocked gh CLI ---

source_revalidate_functions() {
	local lib="$SCRIPT_DIR/issue-body-lib.sh"
	[[ -f "$lib" ]] || return 1
	# shellcheck disable=SC1090
	source "$lib"

	local f_helper="$TEST_TMP/revalidate_issue_after_enrich.bash"
	local f_main="$TEST_TMP/validate_issue_for_processing.bash"
	_extract_function_body revalidate_issue_after_enrich \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$f_helper"
	_extract_function_body validate_issue_for_processing \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$f_main"
	grep -q 'revalidate_issue_after_enrich' "$f_helper" || return 1
	grep -q 'validate_issue_for_processing' "$f_main" || return 1
	# shellcheck disable=SC1090
	source "$f_helper"
	# shellcheck disable=SC1090
	source "$f_main"
}

# Install a gh mock that returns one body on the initial --json body,labels
# fetch and a second body on the re-fetch (--json body).
_install_gh_two_phase_mock() {
	local initial="$1"
	local refetch="$2"
	local mock_bin="$TEST_TMP/mock-bin"
	mkdir -p "$mock_bin"
	export MOCK_INITIAL_JSON="$initial"
	export MOCK_REFETCH_JSON="$refetch"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
# Initial validate fetch passes "--json body,labels"; the post-enrich
# re-fetch passes "--json body". Branch on the presence of "labels".
if printf '%s ' "$@" | grep -q 'labels'; then
	printf '%s\n' "$MOCK_INITIAL_JSON"
else
	printf '%s\n' "$MOCK_REFETCH_JSON"
fi
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
}

@test "functional: enrich rc=0 but body still invalid → return 1 with skip reason" {
	# Initial body lacks ## Implementation Tasks → enters Check 2 enrich path.
	# Re-fetch after enrich still lacks tasks → assert_issue_valid fails.
	_install_gh_two_phase_mock \
		'{"body":"## Background\n\nNo tasks here.","labels":[]}' \
		'{"body":"## Background\n\nStill no tasks after enrich.","labels":[]}'

	source_revalidate_functions \
		|| skip "revalidate_issue_after_enrich() not yet present"

	log()                  { :; }
	log_warn()             { :; }
	dispatch_composition() { return 0; }
	export ENRICH_FOLLOWUPS=true
	unset DEPLOY_VERIFY_CMD

	_SKIP_REASON=""
	local rc=0
	validate_issue_for_processing 99 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ -n "$_SKIP_REASON" ]]
	[[ "$_SKIP_REASON" == *"still invalid after enrich"* ]]
}

@test "functional: enrich rc=0 and body now valid → return 0" {
	# Re-fetch after enrich returns a structurally valid body → proceed.
	_install_gh_two_phase_mock \
		'{"body":"## Background\n\nNo tasks here.","labels":[]}' \
		'{"body":"## Implementation Tasks\n\n- [ ] `[default]` do the thing — `.claude/scripts/x.sh`\n\n## Acceptance Criteria\n\n- it works","labels":[]}'

	source_revalidate_functions \
		|| skip "revalidate_issue_after_enrich() not yet present"

	log()                  { :; }
	log_warn()             { :; }
	dispatch_composition() { return 0; }
	export ENRICH_FOLLOWUPS=true
	unset DEPLOY_VERIFY_CMD

	_SKIP_REASON=""
	local rc=0
	validate_issue_for_processing 99 || rc=$?

	[[ "$rc" -eq 0 ]]
	[[ -z "$_SKIP_REASON" ]]
}

# =============================================================================
# TASK 2 (i555): Check 3 enrich-inline gate
# =============================================================================
#
# When Check 3 fails (body carries ## Implementation Tasks and/or the
# pipeline-autocreated marker but fails assert_issue_valid) AND
# ENRICH_FOLLOWUPS=true AND the body has the <!-- pipeline-autocreated -->
# marker, validate_issue_for_processing must dispatch /enrich-issue inline,
# re-fetch, and re-run assert_issue_valid before returning. Without the marker
# the enrich gate must NOT fire.

@test "functional: Check 3 fail + pipeline-autocreated + enrich → valid → return 0" {
	# Initial body satisfies Check 2 (## Implementation Tasks present) and
	# carries the pipeline-autocreated marker, but is prose-only so
	# assert_issue_valid fails — entering the Check 3 enrich gate. The
	# post-enrich re-fetch returns a structurally valid body → proceed.
	_install_gh_two_phase_mock \
		'{"body":"<!-- pipeline-autocreated -->\n## Implementation Tasks\n\nProse only, no task lines.","labels":[]}' \
		'{"body":"## Implementation Tasks\n\n- [ ] `[default]` do the thing — `.claude/scripts/x.sh`\n\n## Acceptance Criteria\n\n- it works","labels":[]}'

	source_revalidate_functions \
		|| skip "revalidate_issue_after_enrich() not yet present"

	log()      { :; }
	log_warn() { :; }
	# dispatch_composition is invoked in a command substitution (subshell),
	# so record calls to a file rather than an in-memory array.
	local enrich_log="$TEST_TMP/enrich-calls.log"
	dispatch_composition() { printf '%s\n' "$1" >> "$enrich_log"; return 0; }
	export ENRICH_FOLLOWUPS=true
	unset DEPLOY_VERIFY_CMD

	_SKIP_REASON=""
	local rc=0
	validate_issue_for_processing 99 || rc=$?

	[[ "$rc" -eq 0 ]]
	[[ -z "$_SKIP_REASON" ]]
	# /enrich-issue must have been dispatched for the issue.
	[[ -f "$enrich_log" ]]
	grep -q '/enrich-issue 99' "$enrich_log"
}

@test "functional: Check 3 fail + pipeline-autocreated + enrich still invalid → return 1" {
	# Re-fetch after enrich is still prose-only → assert_issue_valid fails
	# again → skip with the structural-validation reason.
	_install_gh_two_phase_mock \
		'{"body":"<!-- pipeline-autocreated -->\n## Implementation Tasks\n\nProse only.","labels":[]}' \
		'{"body":"<!-- pipeline-autocreated -->\n## Implementation Tasks\n\nStill prose after enrich.","labels":[]}'

	source_revalidate_functions \
		|| skip "revalidate_issue_after_enrich() not yet present"

	log()                  { :; }
	log_warn()             { :; }
	dispatch_composition() { return 0; }
	export ENRICH_FOLLOWUPS=true
	unset DEPLOY_VERIFY_CMD

	_SKIP_REASON=""
	local rc=0
	validate_issue_for_processing 99 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ "$_SKIP_REASON" == *"body failed structural validation"* ]]
	[[ "$_SKIP_REASON" == *"still invalid after enrich"* ]]
}

@test "functional: Check 3 fail without pipeline-autocreated marker does NOT enrich" {
	# Body fails assert_issue_valid but lacks the pipeline-autocreated marker.
	# Even with ENRICH_FOLLOWUPS=true the enrich gate must NOT fire — the
	# function skips with the plain structural-validation reason.
	local mock_bin="$TEST_TMP/mock-bin"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
printf '%s\n' '{"body":"## Implementation Tasks\n\nProse only, no marker.","labels":[]}'
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"

	source_validate_issue_for_processing \
		|| skip "validate_issue_for_processing() not yet present"

	log()      { :; }
	log_warn() { :; }
	# Record any dispatch to a file (call happens in a subshell, so an
	# in-memory flag would not survive). The file must NOT be created.
	local enrich_log="$TEST_TMP/enrich-calls.log"
	dispatch_composition() { printf '%s\n' "$1" >> "$enrich_log"; return 0; }
	export ENRICH_FOLLOWUPS=true
	unset DEPLOY_VERIFY_CMD

	_SKIP_REASON=""
	local rc=0
	validate_issue_for_processing 99 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ ! -f "$enrich_log" ]]
	[[ "$_SKIP_REASON" == "body failed structural validation" ]]
}

# =============================================================================
# TASK 1 (i555): Check 3 emits assert_issue_valid diagnostics via log_warn
# =============================================================================
#
# When assert_issue_valid fails in Check 3, each diagnostic line from its
# stderr must be forwarded through log_warn "Preflight #N: <line>" instead
# of being silently discarded to /dev/null.

@test "functional: Check 3 failure emits diagnostics via log_warn" {
	# Arrange: body has ## Implementation Tasks (satisfies Check 2) but fails
	# assert_issue_valid — no parseable task lines, no ## Acceptance Criteria.
	local mock_bin="$TEST_TMP/mock-bin"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
printf '%s\n' '{"body":"## Implementation Tasks\n\nProse only, no task lines.\n\n## Background\n\nContext.","labels":[]}'
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"

	source_validate_issue_for_processing \
		|| skip "validate_issue_for_processing() not yet present"

	log() { :; }
	local -a warn_calls=()
	log_warn() { warn_calls+=("$*"); }
	dispatch_composition() { return 1; }
	export ENRICH_FOLLOWUPS=false
	unset DEPLOY_VERIFY_CMD

	_SKIP_REASON=""
	local rc=0
	validate_issue_for_processing 99 || rc=$?

	# Must still return 1 and set _SKIP_REASON
	[[ "$rc" -eq 1 ]]
	[[ "$_SKIP_REASON" == *"body failed structural validation"* ]]

	# At least one log_warn call must carry the Preflight #N prefix.
	local found=false
	local call
	for call in "${warn_calls[@]}"; do
		if [[ "$call" == *"Preflight #99:"* ]]; then
			found=true
			break
		fi
	done
	[[ "$found" == "true" ]]
}

# =============================================================================
# ISSUE #653 (task 3): a failed exec of the orchestrator must be reported as
# a distinct non-zero failure, not silently as exit 0 with the generic
# "Status file not created" diagnostic.
#
# Root cause: on hosts without a real setsid(1) (e.g. macOS), the fallback
# defined here execs the target orchestrator via perl. Perl's `exec` RETURNS
# instead of aborting the interpreter when exec(2) fails (e.g. a missing
# exec bit), so a bare `exec @ARGV` falls through to the end of the perl
# program and the interpreter exits 0 -- reporting a failed exec as a
# clean, silent, zero-output run.
# =============================================================================

# Extract the "PORTABLE SETSID" fallback block verbatim and force its guard
# to true, so the fallback function is defined regardless of whether this
# test host happens to ship a real setsid(1).
_source_setsid_fallback() {
	local fallback_src="$TEST_TMP/setsid-fallback.bash"
	sed -n '/^# PORTABLE SETSID/,/^fi$/p' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| sed 's/^if ! command -v setsid.*/if true; then/' \
		> "$fallback_src"
	source "$fallback_src"
}

@test "setsid perl fallback exits non-zero when the target fails to exec" {
	local not_exec="$TEST_TMP/not-executable.sh"
	cat > "$not_exec" << 'EOF'
#!/usr/bin/env bash
echo "should never run"
EOF
	chmod -x "$not_exec"

	_source_setsid_fallback
	run setsid "$not_exec"

	[[ "$status" -ne 0 ]]
}

@test "setsid perl fallback exits 126 (found but not executable) on exec failure" {
	local not_exec="$TEST_TMP/not-executable.sh"
	cat > "$not_exec" << 'EOF'
#!/usr/bin/env bash
echo "should never run"
EOF
	chmod -x "$not_exec"

	_source_setsid_fallback
	run setsid "$not_exec"

	[[ "$status" -eq 126 ]]
}

@test "setsid perl fallback names the exec failure instead of running silently" {
	local not_exec="$TEST_TMP/not-executable.sh"
	cat > "$not_exec" << 'EOF'
#!/usr/bin/env bash
echo "should never run"
EOF
	chmod -x "$not_exec"

	_source_setsid_fallback
	run setsid "$not_exec"

	[[ "$output" == *"failed to execute"* ]]
}

@test "batch-orchestrator.sh setsid fallback no longer relies on a bare exec with no failure handling" {
	# Guard against regressing back to `exec @ARGV` alone (which silently
	# falls through to exit 0 on failure): the fallback must exit non-zero
	# explicitly after a failed exec.
	local fallback_block
	fallback_block=$(sed -n '/^# PORTABLE SETSID/,/^fi$/p' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$fallback_block" == *"exit 126"* ]]
}

# -----------------------------------------------------------------------
# The impl_error diagnostic set when the orchestrator's status file was
# never written must distinguish "the process itself failed to execute"
# (impl_exit != 0) from "it ran but produced nothing" (impl_exit == 0).
# -----------------------------------------------------------------------

# _run_missing_status_dispatch <impl_exit>
# Runs the real missing-status-file else-branch of process_issue (extracted
# verbatim from the script) and sets d_error / d_log in the caller.
_run_missing_status_dispatch() {
	local impl_exit="$1"
	local block="$TEST_TMP/missing-status-block.sh"
	awk '
		/# Distinguish "the orchestrator process never even started"/ { cap = 1 }
		cap { print }
		cap && /^        fi$/ { exit }
	' "$BATCH_ORCHESTRATOR_SCRIPT" > "$block"
	[[ -s "$block" ]] || { echo "missing-status block not found" >&2; return 1; }
	d_log_file="$TEST_TMP/missing-status-log.txt"
	: > "$d_log_file"
	local out
	out=$(
		log_error() { printf '%s\n' "$*" >> "$d_log_file"; }
		issue_num=653
		runner() {
			local impl_error=""
			# shellcheck disable=SC1090
			source "$block"
			printf '%s' "$impl_error"
		}
		runner
	) || return 1
	d_error="$out"
}

@test "missing status file with non-zero orchestrator exit names the exec failure" {
	_run_missing_status_dispatch 126
	[[ "$d_error" == *"failed to execute"* ]]
	grep -q "failed to execute (exit 126)" "$d_log_file"
}

@test "missing status file with non-zero orchestrator exit includes the exit code" {
	_run_missing_status_dispatch 126
	[[ "$d_error" == *"126"* ]]
}

@test "missing status file with non-zero orchestrator exit does NOT use the generic message" {
	_run_missing_status_dispatch 126
	[[ "$d_error" != "Status file not created" ]]
}

@test "missing status file with zero orchestrator exit keeps the generic message" {
	_run_missing_status_dispatch 0
	[[ "$d_error" == "Status file not created" ]]
	[[ ! -s "$d_log_file" ]]
}

@test "batch-orchestrator.sh distinguishes exec failure from generic missing-status-file case" {
	grep -q 'impl_exit != 0' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "batch-orchestrator.sh exec-failure diagnostic names the exit code" {
	grep -Fq 'Orchestrator failed to execute (exit $impl_exit)' \
		"$BATCH_ORCHESTRATOR_SCRIPT"
}

# =============================================================================
# ISSUE #690: preflight skip out-of-band signal (_PREFLIGHT_SKIPPED)
# =============================================================================
#
# process_issue() must keep returning 0 on a preflight skip (validate_issue_
# for_processing failure) so consecutive_failures / the circuit breaker stay
# unaffected. But a bare 0 does not let a caller tell "genuinely processed"
# apart from "skipped without ever running" — the main batch loop and
# sweep_implement_followups() were both logging/emitting a plain success for
# skipped issues. _PREFLIGHT_SKIPPED is the out-of-band fix: reset to false
# at the top of every process_issue() call, set true only in the preflight-
# skip branch immediately before `return 0`, and read by callers right after
# process_issue() returns.

# --- Static analysis: declaration, reset, and set-before-return ordering ---

@test "_PREFLIGHT_SKIPPED global is declared before process_issue" {
	local decl_line process_line
	decl_line=$(grep -n '^_PREFLIGHT_SKIPPED=' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| head -1 | cut -d: -f1)
	process_line=$(grep -n '^process_issue()' "$BATCH_ORCHESTRATOR_SCRIPT" \
		| head -1 | cut -d: -f1)
	[[ -n "$decl_line" && -n "$process_line" ]]
	(( decl_line < process_line ))
}

@test "process_issue resets _PREFLIGHT_SKIPPED to false at the top of the call" {
	local body
	body=$(awk '/^process_issue\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'_PREFLIGHT_SKIPPED=false'* ]]
}

@test "process_issue sets _PREFLIGHT_SKIPPED=true before returning 0 on preflight skip" {
	local body skip_block set_line return_line
	body=$(awk '/^process_issue\(\)/,/^\}$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	skip_block=$(printf '%s\n' "$body" \
		| awk '/validate_issue_for_processing/,/return 0/' \
		| head -15)
	[[ "$skip_block" == *'_PREFLIGHT_SKIPPED=true'* ]]
	set_line=$(printf '%s\n' "$skip_block" \
		| grep -n '_PREFLIGHT_SKIPPED=true' | head -1 | cut -d: -f1)
	return_line=$(printf '%s\n' "$skip_block" \
		| grep -n 'return 0' | head -1 | cut -d: -f1)
	[[ -n "$set_line" && -n "$return_line" ]]
	(( set_line < return_line ))
}

# --- Static analysis: callers read the signal instead of trusting rc alone ---

@test "main batch loop reads _PREFLIGHT_SKIPPED after calling process_issue" {
	local loop_block
	loop_block=$(awk '/^for issue in "\$\{ISSUE_ARRAY\[@\]\}"/,0' \
		"$BATCH_ORCHESTRATOR_SCRIPT" | head -80)
	[[ "$loop_block" == *'_PREFLIGHT_SKIPPED'* ]]
}

@test "main batch loop emits outcome=skipped for preflight-skipped issues" {
	grep -Fq 'outcome=skipped' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "main batch loop still emits outcome=success for genuine successes" {
	grep -Fq 'outcome=success' "$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "sweep_implement_followups reads _PREFLIGHT_SKIPPED after calling process_issue" {
	local body
	body=$(awk '/^sweep_implement_followups\(\)/,/^\}$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'_PREFLIGHT_SKIPPED'* ]]
}

# --- Functional: real validate_issue_for_processing + the real signal logic ---
#
# These replicate process_issue()'s preflight block verbatim (reset, call
# the real sourced validate_issue_for_processing(), branch, set-then-return)
# so the assertions exercise the actual validation function rather than a
# hand-rolled stand-in.

@test "functional: preflight skip sets _PREFLIGHT_SKIPPED=true while still returning 0" {
	local mock_bin="$TEST_TMP/mock-bin-signal-skip"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
printf '%s\n' '{"body":"No Implementation Tasks heading at all.","labels":[]}'
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"

	source_validate_issue_for_processing \
		|| skip "validate_issue_for_processing() not yet present"

	log()                { :; }
	log_warn()           { :; }
	update_issue_field() { :; }
	update_progress()    { :; }
	dispatch_composition() { return 1; }
	export ENRICH_FOLLOWUPS=false
	unset DEPLOY_VERIFY_CMD

	# Replicate process_issue()'s preflight block.
	_PREFLIGHT_SKIPPED=false
	local rc=0
	if ! validate_issue_for_processing 99; then
		update_issue_field 99 "status" "skipped"
		update_issue_field 99 "error" \
			"${_SKIP_REASON:-preflight validation failed}"
		update_progress
		_PREFLIGHT_SKIPPED=true
		rc=0
	fi

	[[ "$rc" -eq 0 ]]
	[[ "$_PREFLIGHT_SKIPPED" == true ]]
}

@test "functional: a valid issue body leaves _PREFLIGHT_SKIPPED=false" {
	local mock_bin="$TEST_TMP/mock-bin-signal-ok"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
printf '%s\n' '{"body":"## Implementation Tasks\n\n- [ ] `[default]` do the thing — `.claude/scripts/x.sh`\n\n## Acceptance Criteria\n\n- it works","labels":[]}'
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"

	source_validate_issue_for_processing \
		|| skip "validate_issue_for_processing() not yet present"

	log()                { :; }
	log_warn()           { :; }
	update_issue_field() { :; }
	update_progress()    { :; }
	dispatch_composition() { return 1; }
	export ENRICH_FOLLOWUPS=false
	unset DEPLOY_VERIFY_CMD
	# This test only sources the extracted validate_issue_for_processing
	# function body, not the whole script, so the top-level default
	# (batch-orchestrator.sh:129: EPIC_SCOPE_MAX_TASKS="${EPIC_SCOPE_MAX_TASKS:-20}")
	# never runs. Without it EPIC_SCOPE_MAX_TASKS is unset/0 and Check 1b
	# treats this body's single task checkbox as oversized, misrouting it
	# to the epic-scope skip path instead of exercising the valid-body case
	# under test. Set the same default explicitly.
	local EPIC_SCOPE_MAX_TASKS=20

	# Replicate process_issue()'s preflight block.
	_PREFLIGHT_SKIPPED=false
	local rc=0
	if ! validate_issue_for_processing 99; then
		update_issue_field 99 "status" "skipped"
		update_issue_field 99 "error" \
			"${_SKIP_REASON:-preflight validation failed}"
		update_progress
		_PREFLIGHT_SKIPPED=true
		rc=0
	fi

	[[ "$rc" -eq 0 ]]
	[[ "$_PREFLIGHT_SKIPPED" == false ]]
}

# =============================================================================
# ISSUE #690 (AC3): terminal-state decision must consult progress.skipped
# =============================================================================
#
# Prior to the fix, the "Final state" block at the bottom of the batch loop
# only inspected progress.failed: zero failures always produced state
# "completed", even when every issue in the batch had been preflight-skipped
# and nothing was actually implemented. The fix reads progress.skipped too,
# so a batch with skipped work — but no true failures — reports a distinct
# "completed_with_skips" state instead of presenting as fully clean.
#
# The block lives at the top level of the script (not inside a function), so
# it is extracted by anchor and sourced with set_state mocked to capture its
# argument, mirroring the process_issue-call-site extraction technique used
# above.

# Extracts the "# Final state ... fi" block from the bottom of the batch
# loop. Returns 1 (without aborting) if the anchor is not found so callers
# can skip rather than false-fail on an unrelated script change.
_extract_final_state_block() {
	local block_file="$TEST_TMP/final_state_block.bash"
	awk '/^# Final state/,/^fi$/' "$BATCH_ORCHESTRATOR_SCRIPT" > "$block_file"
	grep -q 'set_state' "$block_file" 2>/dev/null || return 1
	printf '%s\n' "$block_file"
}

# Sources the extracted block with set_state mocked to capture its argument
# to a file, and STATUS_FILE pointed at a fixture carrying the given
# progress.failed / progress.skipped counts.
_run_final_state_block() {
	local block_file="$1"
	local failed_count="$2"
	local skipped_count="$3"
	local exit_code_in="${4:-0}"

	set_state() { printf '%s\n' "$*" >> "$TEST_TMP/final_state.out"; }
	: > "$TEST_TMP/final_state.out"

	jq -n --argjson failed "$failed_count" --argjson skipped "$skipped_count" \
		'{progress: {failed: $failed, skipped: $skipped}}' \
		> "$STATUS_FILE"

	exit_code="$exit_code_in"

	# shellcheck disable=SC1090
	source "$block_file"
}

@test "final state: all-skipped batch does not set state to completed" {
	local block_file
	block_file=$(_extract_final_state_block) \
		|| skip "Final state block not found (script changed)"

	_run_final_state_block "$block_file" 0 2

	! grep -qx 'completed' "$TEST_TMP/final_state.out"
}

@test "final state: all-skipped batch sets a distinct completed_with_skips state" {
	local block_file
	block_file=$(_extract_final_state_block) \
		|| skip "Final state block not found (script changed)"

	_run_final_state_block "$block_file" 0 2

	grep -qx 'completed_with_skips' "$TEST_TMP/final_state.out"
}

@test "final state: failures still take priority over skips" {
	local block_file
	block_file=$(_extract_final_state_block) \
		|| skip "Final state block not found (script changed)"

	_run_final_state_block "$block_file" 1 2

	grep -qx 'completed_with_errors' "$TEST_TMP/final_state.out"
}

@test "final state: no failures and no skips still reports completed" {
	local block_file
	block_file=$(_extract_final_state_block) \
		|| skip "Final state block not found (script changed)"

	_run_final_state_block "$block_file" 0 0

	grep -qx 'completed' "$TEST_TMP/final_state.out"
}

@test "final state: circuit breaker exit code bypasses the skip/fail checks" {
	local block_file
	block_file=$(_extract_final_state_block) \
		|| skip "Final state block not found (script changed)"

	_run_final_state_block "$block_file" 0 2 2

	[[ ! -s "$TEST_TMP/final_state.out" ]]
}

# =============================================================================
# ISSUE #775 TASK 4: rewriting the script mid-run does not disturb the run
# =============================================================================
#
# batch-orchestrator.sh executes as top-level code, so bash historically read
# it incrementally by byte offset as execution proceeded. When a batch merged
# a change to the orchestrator itself, the rewrite landed underneath the
# running process and bash resumed reading at a now-meaningless offset, dying
# with a syntax error in the final summary block — after all the real work
# had already completed (issue #771's reproduction).
#
# The fix (tasks 1-3) copies the script to a private temp file at startup and
# re-execs from it, so the running process never reads the original file
# path again. This test proves that end to end against the REAL script: it
# starts a genuine batch-orchestrator.sh run, blocks it mid-run on the single
# up-front `gh` call the up-front skip gate makes, overwrites the on-disk
# script file with the exact broken snippet from the issue's crash log while
# the process is blocked, then releases it and asserts the run completes
# normally and writes its terminal state and summary (AC1, AC5) — never a
# syntax error, never a crash.
#
# The run executes against an isolated COPY of scripts/ (never the real repo
# file), so the corrupting overwrite below can never touch tracked source.

@test "real batch orchestrator: rewriting the script on disk mid-run does not crash the run or lose its summary" {
	# Isolated copy of the whole scripts/ tree: batch-orchestrator.sh plus
	# every sibling it sources (resolve-pipeline-root.sh, issue-body-lib.sh,
	# claude-usage.sh, schemas/, cost-trend-guard.sh, event-emit.sh, ...).
	# Running the real script from here means the rewrite-mid-run below
	# never touches the actual tracked file in the repo.
	local scripts_copy="$TEST_TMP/scripts_copy"
	mkdir -p "$scripts_copy"
	cp -r "$SCRIPT_DIR/." "$scripts_copy/"
	chmod +x "$scripts_copy"/*.sh

	# Consumer config (platform.sh) lives outside the bundle, in the real
	# repo's .claude/config/ — point resolve_consumer_file at it directly
	# instead of also copying it (see resolve-pipeline-root.sh docstring).
	export PIPELINE_CONFIG_DIR="$SCRIPT_DIR/../config"

	# Mock gh: the up-front skip gate (check_issue_resolved_upstream) makes
	# exactly one `gh issue view` call before the main loop reaches the
	# vulnerable tail (the post-loop summary block where issue #775 actually
	# crashed). Block there on a ready/release handshake so the test has a
	# deterministic window to rewrite the script file while the real process
	# is alive and mid-run, then resolve it CLOSED so the loop skips the
	# fake issue and falls straight through to that tail.
	local mock_bin="$TEST_TMP/mockbin"
	mkdir -p "$mock_bin"
	local ready_file="$TEST_TMP/gh_ready"
	local release_file="$TEST_TMP/gh_release"
	cat > "$mock_bin/gh" << MOCKGH
#!/usr/bin/env bash
if [[ "\$1 \$2" == "issue view" ]]; then
	touch "$ready_file"
	while [[ ! -f "$release_file" ]]; do
		sleep 0.1
	done
	echo "CLOSED"
	exit 0
fi
echo ""
exit 0
MOCKGH
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"

	# Launch the real script from the isolated copy, in its own cwd so
	# status.json / logs/ land under TEST_TMP instead of the real repo.
	# `exec` inside the subshell means $pid below is the script's own pid.
	(
		cd "$TEST_TMP" || exit 1
		exec "$scripts_copy/batch-orchestrator.sh" \
			--issues 999999 --branch test
	) > "$TEST_TMP/orch.out" 2>&1 &
	local pid=$!

	# Wait for the blocked gh call — confirms the run is genuinely mid-flight
	# (past argument parsing, locking, and init_status) before we rewrite.
	local i=0
	while [[ ! -f "$ready_file" ]] && ((i++ < 100)); do
		sleep 0.1
	done
	[[ -f "$ready_file" ]]

	# Rewrite the running process's own script file on disk — the exact
	# scenario from issue #775: a merge landing while the orchestrator is
	# executing it. Reuses the actual crash snippet from the issue's log so
	# a regression reproduces the original failure signature verbatim.
	cat > "$scripts_copy/batch-orchestrator.sh" << 'BROKEN'
#!/usr/bin/env bash
echo "this file was rewritten out from under the running process"
    '[.issues[] | select(.deploy_verify_failed == true)] | length' \
BROKEN

	# Release the blocked gh call so the run proceeds through the rest of
	# top-level code — including the tail past where the rewrite landed.
	touch "$release_file"

	local exit_status=0
	wait "$pid" || exit_status=$?

	# The corruption landed for real (rules out a silent no-op overwrite).
	grep -q "rewritten out from under" "$scripts_copy/batch-orchestrator.sh"

	# AC1: no crash. A pre-fix process reading the rewritten file at its
	# stale offset dies with "syntax error near unexpected token".
	local output
	output=$(cat "$TEST_TMP/orch.out")
	[[ "$output" != *"syntax error"* ]]
	[[ "$exit_status" -eq 0 ]]

	# AC5: terminal state and summary are still written, not lost mid-crash.
	local final_state
	final_state=$(jq -r '.state' "$TEST_TMP/status.json")
	[[ "$final_state" == "completed_with_skips" ]]

	local summary_dir
	summary_dir=$(find "$TEST_TMP/logs" -maxdepth 1 -name 'batch-*' \
		-type d | head -1)
	[[ -n "$summary_dir" ]]
	local summary_file="$summary_dir/summary.json"
	[[ -f "$summary_file" ]]
	[[ "$(jq -r '.state' "$summary_file")" == "completed_with_skips" ]]
}

# =============================================================================
# ISSUE #775 TASK 5: SCRIPT_DIR survives the re-exec; re-exec fires once
# =============================================================================
#
# The re-exec (tasks 1-3) repoints BASH_SOURCE[0] at a private temp copy
# before SCRIPT_DIR is derived from it. If the original directory is not
# carried across explicitly, SCRIPT_DIR silently resolves to the bare
# $TMPDIR the copy lives in instead of the real scripts/ directory — a
# failure mode the issue calls out as more dangerous than the crash it
# fixes, because it surfaces as unresolved schemas and sub-orchestrators
# rather than an obvious error (AC2).
#
# Both tests below run the REAL script from an isolated copy of scripts/
# (never the tracked repo file), exactly as the task 4 test does.
#
# Shared by the four re-exec cases below (plus their "...with the batch
# guard pre-set" counterparts under ISSUE #922): factored out so the
# duplicated setup can't drift between the pairs.
setup_batch_scripts_copy() {
	scripts_copy="$TEST_TMP/scripts_copy"
	mkdir -p "$scripts_copy"
	cp -r "$SCRIPT_DIR/." "$scripts_copy/"
	chmod +x "$scripts_copy"/*.sh

	export PIPELINE_CONFIG_DIR="$SCRIPT_DIR/../config"
}

# Non-blocking gh mock: resolve the single issue as already CLOSED so the
# up-front skip gate short-circuits it and the run reaches its terminal
# state (and the full EXIT trap) without doing any real work.
mock_gh_closed_issue() {
	local mock_bin="$TEST_TMP/mockbin"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'MOCKGH'
#!/usr/bin/env bash
if [[ "$1 $2" == "issue view" ]]; then
	echo "CLOSED"
	exit 0
fi
echo ""
exit 0
MOCKGH
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
}

count_batch_orchestrator_copies() {
	find "$1" -maxdepth 1 -name 'batch-orchestrator.*' -type f | wc -l
}

@test "real batch orchestrator: SCRIPT_DIR resolves to the real script directory after re-exec" {
	local scripts_copy
	setup_batch_scripts_copy

	# No args: usage() is the first exit path that only runs after every
	# SCRIPT_DIR-dependent sibling has already been sourced successfully
	# (resolve-pipeline-root.sh, platform.sh, issue-body-lib.sh,
	# claude-usage.sh — see batch-orchestrator.sh:118-131). Reaching it
	# proves SCRIPT_DIR resolved to a directory that actually holds those
	# siblings, not the bare $TMPDIR the private copy lives in.
	run "$scripts_copy/batch-orchestrator.sh"

	# If SCRIPT_DIR repoints at $TMPDIR, sourcing resolve-pipeline-root.sh
	# fails with "No such file or directory", resolve_consumer_file is
	# never defined, and the run dies early with a misleading "platform.sh
	# not found" FATAL (exit 1) instead of reaching argument parsing.
	[[ "$output" != *"No such file or directory"* ]]
	[[ "$output" != *"platform.sh not found"* ]]
	[[ "$output" == *"--manifest <path>"* ]]
	[[ "$status" -eq 3 ]]
}

@test "real batch orchestrator: re-exec creates exactly one private copy per invocation" {
	local scripts_copy
	setup_batch_scripts_copy

	# Isolate TMPDIR so the private copy the re-exec creates is the only
	# batch-orchestrator.* file that can appear here — a clean, direct
	# count of how many times the re-exec fired (AC3). A failed recursion
	# guard would keep re-execing (and thus keep re-copying) forever; a
	# regressed guard could also skip the re-exec (zero copies), which
	# would resurrect the original mid-run rewrite crash.
	local reexec_tmpdir="$TEST_TMP/reexec_tmp"
	mkdir -p "$reexec_tmpdir"
	export TMPDIR="$reexec_tmpdir"

	run "$scripts_copy/batch-orchestrator.sh"

	[[ "$(count_batch_orchestrator_copies "$reexec_tmpdir")" -eq 1 ]]
}

# =============================================================================
# ISSUE #775 TASK 3: the re-exec private copy is removed on exit (AC4)
# =============================================================================
#
# Task 1 leaves the private snapshot in $TMPDIR forever -- nothing ever
# removes it. Task 3 wires its cleanup into the same EXIT/TERM trap that
# already releases the batch lock file, so every completed run (success,
# skip, or failure) leaves $TMPDIR exactly as it found it.

@test "real batch orchestrator: the re-exec private copy is removed once the run exits" {
	local scripts_copy
	setup_batch_scripts_copy
	mock_gh_closed_issue

	# Isolate TMPDIR so the private copy is the only batch-orchestrator.* file
	# that can appear here -- a direct, unambiguous check for leftovers.
	local reexec_tmpdir="$TEST_TMP/reexec_tmp"
	mkdir -p "$reexec_tmpdir"
	export TMPDIR="$reexec_tmpdir"

	(
		cd "$TEST_TMP" || exit 1
		"$scripts_copy/batch-orchestrator.sh" --issues 999999 --branch test
	)

	[[ "$(count_batch_orchestrator_copies "$reexec_tmpdir")" -eq 0 ]]
}

# =============================================================================
# ISSUE #922: the two re-exec cases above still pass when the batch guard is
# already present in the environment that launched bats
# =============================================================================
#
# implement-issue-orchestrator.sh's full-suite check launches bats as a child
# of its own (already re-exec'd) process tree, so a prior batch-orchestrator.sh
# re-exec's exported _BATCH_ORCHESTRATOR_REEXECED / _REEXEC_COPY / SCRIPT_DIR
# can leak into every test's environment. setup_test_env() scrubs those three
# vars (see helpers/test-helper.bash) so each test starts from a clean re-exec
# state regardless of bats' own ancestry. These two cases simulate that leak
# directly -- exporting the guard (and a deliberately stale SCRIPT_DIR, so a
# missed scrub fails loudly rather than by accident resolving somewhere real)
# before re-running setup_test_env() -- and then repeat the exact assertions
# from the two tests above. Without the scrub, the first case would see
# copy_count=0 (the leaked guard makes the real script skip its own re-exec)
# and the second would error out resolving the stale SCRIPT_DIR.

preset_stale_batch_guard() {
	export _BATCH_ORCHESTRATOR_REEXECED=1
	export _BATCH_ORCHESTRATOR_REEXEC_COPY="/tmp/stale-batch-copy-$$"
	export _BATCH_ORCHESTRATOR_SCRIPT_DIR="/tmp/stale-batch-dir-$$"
	local old_tmp="$TEST_TMP"
	setup_test_env
	rm -rf "$old_tmp"
}

@test "real batch orchestrator: re-exec creates exactly one private copy per invocation with the batch guard pre-set" {
	preset_stale_batch_guard

	local scripts_copy
	setup_batch_scripts_copy

	local reexec_tmpdir="$TEST_TMP/reexec_tmp"
	mkdir -p "$reexec_tmpdir"
	export TMPDIR="$reexec_tmpdir"

	run "$scripts_copy/batch-orchestrator.sh"

	[[ "$(count_batch_orchestrator_copies "$reexec_tmpdir")" -eq 1 ]]
}

@test "real batch orchestrator: the re-exec private copy is removed once the run exits with the batch guard pre-set" {
	preset_stale_batch_guard

	local scripts_copy
	setup_batch_scripts_copy
	mock_gh_closed_issue

	local reexec_tmpdir="$TEST_TMP/reexec_tmp"
	mkdir -p "$reexec_tmpdir"
	export TMPDIR="$reexec_tmpdir"

	(
		cd "$TEST_TMP" || exit 1
		"$scripts_copy/batch-orchestrator.sh" --issues 999999 --branch test
	)

	[[ "$(count_batch_orchestrator_copies "$reexec_tmpdir")" -eq 0 ]]
}

# =============================================================================
# ISSUE #861 — the batch must not fork issue N+1 while PR N is still open
# =============================================================================
#
# "Sequential" meant sequential pipeline stages, not sequential merges: the
# loop advanced the moment process_issue returned, so issue N+1 branched off a
# main that did not contain PR N. In beegee-farm-3 that produced same-file
# conflicts (#5980 vs #5979, #5992 vs #5991) and, once a PR went DIRTY, GitHub
# ran no pull_request workflow on it at all — CI stopped silently.
#
# wait_for_pr_merged() parks the loop until the PR reports MERGED, bounded by
# BATCH_WAIT_FOR_MERGE_MAX, with state paused_on_pr, the PR number in
# status.json, and exactly one comment on the issue.

# Sources wait_for_pr_merged() and everything it calls out of the real script,
# with the collaborators the extracted functions cannot supply themselves:
# log*, a `timeout` shim (macOS ships none, and the script's own shim is
# top-level code this extraction skips) and a no-op sleep so the poll loop
# costs no real seconds while still advancing `elapsed` exactly as it does in
# production.
_load_wait_for_merge_functions() {
	local fn body
	for fn in set_state set_paused_on_pr comment_paused_on_pr \
		pr_merge_state wait_for_pr_merged; do
		body=$(_extract_function_body "$fn" "$BATCH_ORCHESTRATOR_SCRIPT")
		[[ -n "$body" ]] \
			|| fail "$fn() not defined in batch-orchestrator.sh"
		eval "$body"
	done

	log() { printf '%s\n' "$*" >> "$TEST_TMP/batch.log"; }
	log_warn() { printf '%s\n' "$*" >> "$TEST_TMP/batch.log"; }
	log_error() { printf '%s\n' "$*" >> "$TEST_TMP/batch.log"; }
	timeout() { shift; "$@"; }
	sleep() { :; }
	: > "$TEST_TMP/batch.log"
}

# status.json with issue 5980 carrying PR 1234, and two untouched issues
# after it — so a halt can be checked against a real manifest.
_seed_status_with_open_pr() {
	jq -n '{
		state: "running",
		issues: [
			{number: "5980", status: "completed", pr: "1234"},
			{number: "5981", status: "pending", pr: null},
			{number: "5982", status: "pending", pr: null}
		],
		progress: {total: 3, completed: 1, pending: 2, failed: 0}
	}' > "$STATUS_FILE"
}

# Stubs `gh pr view --json state`. Each queued line is consumed by one call;
# once the queue is empty the PR reports OPEN forever.
_stub_gh_pr_states() {
	mkdir -p "$TEST_TMP/bin"
	printf '%s\n' "$@" > "$TEST_TMP/pr-states"
	: > "$TEST_TMP/gh-calls.log"

	cat > "$TEST_TMP/bin/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$TEST_TMP/gh-calls.log"
state=\$(head -1 "$TEST_TMP/pr-states" 2>/dev/null)
tail -n +2 "$TEST_TMP/pr-states" > "$TEST_TMP/pr-states.next" 2>/dev/null
mv "$TEST_TMP/pr-states.next" "$TEST_TMP/pr-states" 2>/dev/null
[[ -n "\$state" ]] || state="OPEN"
printf '%s\n' "\$state"
exit 0
STUB
	chmod +x "$TEST_TMP/bin/gh"
	PATH="$TEST_TMP/bin:$PATH"
}

# Stubs the platform comment script, recording one line per invocation.
_stub_comment_issue() {
	export PLATFORM_DIR="$TEST_TMP/platform"
	mkdir -p "$PLATFORM_DIR"
	: > "$TEST_TMP/comments.log"

	# Newlines in the body are folded to spaces so the log keeps exactly one
	# line per invocation, whatever shape the body has.  Comment bodies became
	# multi-line in #970 (the pipeline-chatter attribution stamp), which made a
	# single comment look like three to any line-counting assertion below.
	cat > "$PLATFORM_DIR/comment-issue.sh" <<STUB
#!/usr/bin/env bash
printf '%s|%s\n' "\$1" "\$(printf '%s' "\$2" | tr '\n' ' ')" >> "$TEST_TMP/comments.log"
exit 0
STUB
	chmod +x "$PLATFORM_DIR/comment-issue.sh"
}

# grep -c prints 0 AND exits 1 on an empty file, so the count must be taken
# from the substitution rather than chained with `||` (which would print a
# second 0 and make every arithmetic comparison a syntax error).
_gh_call_count() {
	local n
	n=$(grep -c . "$TEST_TMP/gh-calls.log" 2>/dev/null) || n=0
	printf '%s\n' "$n"
}

@test "AC4(#861): the batch parks on an open PR and resumes once it is MERGED" {
	_load_wait_for_merge_functions
	_seed_status_with_open_pr
	_stub_comment_issue
	# OPEN on the pre-check and the first two polls, MERGED on the third.
	_stub_gh_pr_states OPEN OPEN OPEN MERGED

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]] \
		|| fail "wait_for_pr_merged failed on a PR that merged: $output"

	# It genuinely waited: the pre-check alone is one call, so more than one
	# means the poll loop ran before the PR reported MERGED.
	local calls
	calls=$(_gh_call_count)
	(( calls > 1 )) \
		|| fail "returned after $calls gh call(s) — it never polled"
	grep -q "merged after" "$TEST_TMP/batch.log" \
		|| fail "no 'merged' line in the batch log: $(cat "$TEST_TMP/batch.log")"
}

@test "AC4(#861): status.json carries paused_on_pr and the PR number" {
	_load_wait_for_merge_functions
	_seed_status_with_open_pr
	_stub_comment_issue
	_stub_gh_pr_states OPEN

	BATCH_WAIT_FOR_MERGE_MAX=3 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980

	local state pr
	state=$(jq -r '.state' "$STATUS_FILE")
	pr=$(jq -r '.paused_on_pr' "$STATUS_FILE")
	# #1033: the park times out here (MAX=3, PR stays OPEN), and park_timeout is
	# the final state recorded after a timeout; paused_on_pr must still carry
	# the PR number.
	[[ "$state" == "park_timeout" ]] \
		|| fail "state is \"$state\", expected park_timeout"
	[[ "$pr" == "1234" ]] \
		|| fail "paused_on_pr is \"$pr\", expected the PR number 1234"
}

@test "AC4(#861): exactly one comment is posted, however long the park runs" {
	_load_wait_for_merge_functions
	_seed_status_with_open_pr
	_stub_comment_issue
	_stub_gh_pr_states OPEN

	BATCH_WAIT_FOR_MERGE_MAX=10 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980

	# Ten polls, one comment.
	local comments
	comments=$(grep -c . "$TEST_TMP/comments.log")
	[[ "$comments" -eq 1 ]] \
		|| fail "posted $comments comments, expected exactly 1"
	grep -q '^5980|' "$TEST_TMP/comments.log" \
		|| fail "the comment did not go to issue 5980"
	grep -q 'PR #1234' "$TEST_TMP/comments.log" \
		|| fail "the comment does not name the PR being waited on"
}

@test "AC4(#861): an already-merged PR neither parks nor comments" {
	_load_wait_for_merge_functions
	_seed_status_with_open_pr
	_stub_comment_issue
	_stub_gh_pr_states MERGED

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]] || fail "refused to continue past a merged PR"
	[[ ! -s "$TEST_TMP/comments.log" ]] \
		|| fail "commented on an issue whose PR had already merged"
	[[ "$(jq -r '.state' "$STATUS_FILE")" == "running" ]] \
		|| fail "state was changed even though there was nothing to wait for"
}

@test "AC4(#861): an issue with no PR recorded does not park the batch" {
	_load_wait_for_merge_functions
	_seed_status_with_open_pr
	_stub_comment_issue
	_stub_gh_pr_states OPEN

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	# 5981 has pr: null.
	run wait_for_pr_merged 5981
	[[ "$status" -eq 0 ]] || fail "parked on an issue that opened no PR"
	[[ "$(_gh_call_count)" -eq 0 ]] \
		|| fail "queried the platform for a PR that does not exist"
	[[ "$(jq -r '.state' "$STATUS_FILE")" == "running" ]] \
		|| fail "state changed for an issue with no PR"
}

@test "AC4(#861): a PR closed without merging does not park the batch" {
	_load_wait_for_merge_functions
	_seed_status_with_open_pr
	_stub_comment_issue
	_stub_gh_pr_states CLOSED

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]] \
		|| fail "parked for the full timeout on a PR that can never merge"
	[[ ! -s "$TEST_TMP/comments.log" ]] \
		|| fail "commented about waiting for a PR that was closed"
}

@test "AC5(#861): the wait is bounded — it fails once the ceiling passes" {
	_load_wait_for_merge_functions
	_seed_status_with_open_pr
	_stub_comment_issue
	_stub_gh_pr_states OPEN

	BATCH_WAIT_FOR_MERGE_MAX=5 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 1 ]] \
		|| fail "expected a bounded failure, got status $status"
	grep -q "WAIT-FOR-MERGE TIMEOUT" "$TEST_TMP/batch.log" \
		|| fail "the timeout was not reported: $(cat "$TEST_TMP/batch.log")"
	# The halt state is distinct from the non-terminal paused_on_pr and
	# still names the PR the operator has to deal with.
	[[ "$(jq -r '.state' "$STATUS_FILE")" == "park_timeout" ]] \
		|| fail "the timeout did not record the park_timeout state"
	[[ "$(jq -r '.paused_on_pr' "$STATUS_FILE")" == "1234" ]] \
		|| fail "the timeout cleared the PR number"
}

# ---------------------------------------------------------------------------
# #966: with REQUIRE_MANUAL_MERGE=1 every issue is recorded merge_blocked, and
# nothing revised that when the operator merged the PR during the park — so a
# fully merged batch reported {completed: 0, merge_blocked: N}. The wait is the
# only place that sees the PR merge, so it owns the status correction.
# ---------------------------------------------------------------------------

# Loads the real status/progress writers the wait is expected to call on a
# merge. They are extracted from the script, not re-implemented here.
_load_status_writers() {
	load_terminal_status_def
	local fn body
	for fn in update_issue_field update_progress \
		mark_issue_completed_on_merge; do
		body=$(_extract_function_body "$fn" "$BATCH_ORCHESTRATOR_SCRIPT")
		[[ -n "$body" ]] \
			|| fail "$fn() not defined in batch-orchestrator.sh"
		eval "$body"
	done
}

# Issue 5980 parked as merge_blocked on PR 1234 (the REQUIRE_MANUAL_MERGE
# end state), with the progress counters as update_progress left them.
_seed_status_merge_blocked() {
	jq -n '{
		state: "running",
		issues: [
			{number: "5980", status: "merge_blocked", pr: "1234",
			 completed_at: null},
			{number: "5981", status: "pending", pr: null}
		],
		progress: {total: 2, completed: 0, pending: 1, failed: 0,
			merge_blocked: 1}
	}' > "$STATUS_FILE"
}

@test "#966: a held PR merged during the wait is recorded completed with its PR and completed_at" {
	_load_wait_for_merge_functions
	_load_status_writers
	_seed_status_merge_blocked
	_stub_comment_issue
	# OPEN on the pre-check, MERGED on the first poll.
	_stub_gh_pr_states OPEN MERGED

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]] \
		|| fail "wait_for_pr_merged failed on a PR that merged: $output"

	local row
	row=$(jq -c '.issues[] | select(.number == "5980")' "$STATUS_FILE")
	[[ "$(jq -r '.status' <<< "$row")" == "completed" ]] \
		|| fail "issue stayed $(jq -r '.status' <<< "$row") after its PR merged: $row"
	[[ "$(jq -r '.pr' <<< "$row")" == "1234" ]] \
		|| fail "the PR number was lost: $row"
	[[ "$(jq -r '.completed_at // empty' <<< "$row")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2} ]] \
		|| fail "completed_at was not stamped: $row"
}

@test "#966: a merge during the wait moves the batch counters from merge_blocked to completed" {
	_load_wait_for_merge_functions
	_load_status_writers
	_seed_status_merge_blocked
	_stub_comment_issue
	_stub_gh_pr_states OPEN MERGED

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]] || fail "wait failed: $output"

	[[ "$(jq -r '.progress.completed' "$STATUS_FILE")" == "1" ]] \
		|| fail "progress.completed is not 1: $(jq -c '.progress' "$STATUS_FILE")"
	[[ "$(jq -r '.progress.merge_blocked' "$STATUS_FILE")" == "0" ]] \
		|| fail "progress.merge_blocked is not 0: $(jq -c '.progress' "$STATUS_FILE")"
}

@test "#966: a held PR still open when the wait times out stays merge_blocked" {
	_load_wait_for_merge_functions
	_load_status_writers
	_seed_status_merge_blocked
	_stub_comment_issue
	_stub_gh_pr_states OPEN

	BATCH_WAIT_FOR_MERGE_MAX=5 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 1 ]] \
		|| fail "expected the timeout return, got status $status"

	[[ "$(jq -r '.issues[0].status' "$STATUS_FILE")" == "merge_blocked" ]] \
		|| fail "a still-open PR changed the issue to $(jq -r '.issues[0].status' "$STATUS_FILE")"
	[[ "$(jq -r '.issues[0].completed_at' "$STATUS_FILE")" == "null" ]] \
		|| fail "completed_at was stamped for an unmerged PR"
	[[ "$(jq -r '.progress.completed' "$STATUS_FILE")" == "0" ]] \
		|| fail "an unmerged PR was counted completed"
}

@test "#966: a held PR closed without merging stays merge_blocked" {
	_load_wait_for_merge_functions
	_load_status_writers
	_seed_status_merge_blocked
	_stub_comment_issue
	_stub_gh_pr_states OPEN CLOSED

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980

	[[ "$(jq -r '.issues[0].status' "$STATUS_FILE")" == "merge_blocked" ]] \
		|| fail "a closed-unmerged PR changed the issue to $(jq -r '.issues[0].status' "$STATUS_FILE")"
	[[ "$(jq -r '.progress.completed' "$STATUS_FILE")" == "0" ]] \
		|| fail "a closed-unmerged PR was counted completed"
}

# ---------------------------------------------------------------------------
# #870: a merge_pr-stage failure leaves the PR OPEN but reaches the batch as
# state:error, whose arm historically recorded only status+error. The park
# keyed off .issues[].pr, so the batch forked the next issue on top of it.
# ---------------------------------------------------------------------------

# Seeds status.json with the issue carrying NO .pr (the merge_pr-failure
# shape), plus the orchestrator's own stage record that does carry the PR.
_seed_merge_pr_failure() {
	jq -n '{
		state: "running",
		issues: [
			{number: "6010", status: "failed", pr: null,
			 error: "Merge declined at merge_pr for PR #6017"},
			{number: "6011", status: "pending", pr: null}
		],
		progress: {total: 2, completed: 0, pending: 1, failed: 1}
	}' > "$STATUS_FILE"
	jq -n '{state: "error", current_stage: "merge_pr",
		stages: {pr: {pr_number: "6017"}}}' \
		> "$LOG_BASE/issue-6010-status.json"
}

@test "AC1(#870): the failure arm records the open PR, not just the error" {
	# The fallback in wait_for_pr_merged() would mask a missing write here, so
	# assert the primary fix independently of it: the generic failure arm must
	# persist .pr the way the merge_blocked arm does.
	local body
	body=$(_extract_function_body process_issue "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ -n "$body" ]] || fail "process_issue() not defined in batch-orchestrator.sh"

	local failure_arm
	failure_arm=${body##*implement-issue failed with status: \$impl_status}
	failure_arm=${failure_arm%%return 1*}

	[[ "$failure_arm" == *'update_issue_field "$issue_num" "pr"'* ]] \
		|| fail "failure arm does not persist the PR number: $failure_arm"
	[[ "$failure_arm" == *'-n "$pr_number"'* ]] \
		|| fail "the PR write is not guarded by a non-empty check: $failure_arm"
}

@test "AC1(#870): a merge_pr failure with an OPEN PR parks the batch" {
	_load_wait_for_merge_functions
	_seed_merge_pr_failure
	_stub_gh_pr_states "OPEN" "OPEN" "MERGED"
	_stub_comment_issue

	run wait_for_pr_merged 6010
	[ "$status" -eq 0 ] || fail "expected park-then-resume, got: $output"

	# It genuinely polled rather than short-circuiting on an empty .pr.
	local calls
	calls=$(_gh_call_count)
	(( calls > 1 )) || fail "expected repeated polls, saw $calls gh call(s)"
}

@test "AC3(#870): the PR is recovered from the stage record when .pr is empty" {
	_load_wait_for_merge_functions
	_seed_merge_pr_failure
	_stub_gh_pr_states "MERGED"
	_stub_comment_issue

	run wait_for_pr_merged 6010
	[ "$status" -eq 0 ] || fail "expected success, got: $output"

	# The PR number can only have come from .stages.pr.pr_number.
	grep -q "6017" "$TEST_TMP/gh-calls.log" \
		|| fail "wait never queried PR 6017; gh-calls: $(cat "$TEST_TMP/gh-calls.log")"
}

@test "AC2(#870): a merge_pr failure whose PR is CLOSED does not park" {
	_load_wait_for_merge_functions
	_seed_merge_pr_failure
	_stub_gh_pr_states "CLOSED"
	_stub_comment_issue

	run wait_for_pr_merged 6010
	[ "$status" -eq 0 ] || fail "a CLOSED PR must not halt the batch: $output"

	# One state query and no park: no comment, state untouched.
	[ ! -s "$TEST_TMP/comments.log" ] \
		|| fail "CLOSED PR must not post a park comment: $(cat "$TEST_TMP/comments.log")"
	local st
	st=$(jq -r '.state' "$STATUS_FILE")
	[[ "$st" == "running" ]] || fail "state should stay running, got '$st'"
}

@test "AC5(#861): BATCH_WAIT_FOR_MERGE_MAX=0 restores immediate continuation" {
	_load_wait_for_merge_functions
	_seed_status_with_open_pr
	_stub_comment_issue
	_stub_gh_pr_states OPEN

	BATCH_WAIT_FOR_MERGE_MAX=0 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]] || fail "MAX=0 still blocked the batch"
	[[ "$(_gh_call_count)" -eq 0 ]] \
		|| fail "MAX=0 still polled the platform"
	[[ ! -s "$TEST_TMP/comments.log" ]] \
		|| fail "MAX=0 still commented on the issue"
	[[ "$(jq -r '.state' "$STATUS_FILE")" == "running" ]] \
		|| fail "MAX=0 still moved the batch into paused_on_pr"
}

@test "AC5(#861): the default ceiling is 7200s, not an unbounded wait" {
	local body
	body=$(_extract_function_body wait_for_pr_merged \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'BATCH_WAIT_FOR_MERGE_MAX:-7200'* ]] \
		|| fail "wait_for_pr_merged does not default the ceiling to 7200s"
}

# -----------------------------------------------------------------------------
# The call site: the main loop must consult the wait and halt like the
# circuit breaker when it times out.
# -----------------------------------------------------------------------------

# Extracts the real `if ! wait_for_pr_merged ...` block from the main loop, so
# the halt semantics below are checked against shipped source rather than a
# re-typed copy. Returns 1 if the anchor is gone so the caller can skip.
_extract_wait_call_block() {
	local block_file="$TEST_TMP/wait_call_block.bash"
	awk '/^    if ! wait_for_pr_merged /,/^    fi$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$block_file"
	grep -q 'wait_for_pr_merged' "$block_file" 2>/dev/null || return 1
	printf '%s\n' "$block_file"
}

@test "AC4(#861): the main loop calls wait_for_pr_merged after process_issue" {
	# The call must sit between the process_issue result handling and the end
	# of the loop body — not before it, where there would be no PR yet.
	local region
	region=$(awk '/^    if process_issue "\$issue"; then/,/^done$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ -n "$region" ]] || fail "main loop region not found"
	[[ "$region" == *'wait_for_pr_merged "$issue"'* ]] \
		|| fail "the main loop never waits for the issue's PR to merge"
}

@test "AC5(#861): a wait timeout halts the loop with exit_code 2" {
	local block_file
	block_file=$(_extract_wait_call_block) \
		|| skip "wait call block not found (script changed)"

	# Drive the real block through a stand-in loop over the manifest, with
	# the wait failing on the first issue exactly as a timeout does.
	wait_for_pr_merged() { return 1; }
	local exit_code=0 issue processed=""
	for issue in 5980 5981 5982; do
		processed="$processed $issue"
		# shellcheck disable=SC1090
		source "$block_file"
	done

	[[ "$exit_code" -eq 2 ]] \
		|| fail "expected exit_code 2 (circuit-breaker parity), got $exit_code"
	[[ "$processed" == " 5980" ]] \
		|| fail "the loop kept going after the timeout:$processed"
}

@test "AC5(#861): remaining issues are still pending after a wait timeout" {
	_seed_status_with_open_pr
	local block_file
	block_file=$(_extract_wait_call_block) \
		|| skip "wait call block not found (script changed)"

	wait_for_pr_merged() { return 1; }
	local exit_code=0 issue
	for issue in 5980 5981 5982; do
		# shellcheck disable=SC1090
		source "$block_file"
	done

	# The halt leaves the manifest untouched, so a resume re-runs them.
	local still_pending
	still_pending=$(jq -r \
		'[.issues[] | select(.status == "pending") | .number] | join(",")' \
		"$STATUS_FILE")
	[[ "$still_pending" == "5981,5982" ]] \
		|| fail "remaining issues are \"$still_pending\", expected 5981,5982"
}

@test "AC5(#861): a successful wait does not halt the loop" {
	local block_file
	block_file=$(_extract_wait_call_block) \
		|| skip "wait call block not found (script changed)"

	wait_for_pr_merged() { return 0; }
	local exit_code=0 issue processed=""
	for issue in 5980 5981 5982; do
		processed="$processed $issue"
		# shellcheck disable=SC1090
		source "$block_file"
	done

	[[ "$exit_code" -eq 0 ]] \
		|| fail "a merged PR halted the batch with exit_code $exit_code"
	[[ "$processed" == " 5980 5981 5982" ]] \
		|| fail "the loop stopped early:$processed"
}

# =============================================================================
# ISSUE #817: failure-site reconciliation must be bounded by merge time
# =============================================================================
#
# check_issue_pr_merged() reconciled a reported failure against ANY merged PR
# on feature/issue-<num>, with no bound on when it merged. A PR merged days
# earlier therefore reconciled a failure from a run that did nothing, and the
# issue was recorded `completed` — silently skipping the real work.
#
# #740 is not reversed here: a PR merged during the run still reconciles. The
# window simply opens at the issue's own started_at (less a skew tolerance),
# which is what "the run that just executed" in #740's own rationale always
# meant. When either timestamp is missing or unparseable the gate accepts and
# logs a WARN, so a parse failure can never re-arm #740's circuit breaker.

# Writes a minimal status.json carrying one issue's started_at, the timestamp
# the merge-time bound compares against. An empty started_at writes JSON null,
# which is what the field holds before an issue enters processing.
_write_status_started_at() {
	local issue_num="$1"
	local started_at="$2"
	jq -n --arg num "$issue_num" --arg started "$started_at" \
		'{issues: [{number: $num, started_at:
			(if $started == "" then null else $started end)}]}' \
		> "$STATUS_FILE"
}

# Mocked `gh` that behaves like the real one for the call that matters:
# `gh pr list --json number,mergedAt --jq <filter>` runs the PRODUCTION jq
# filter, through real jq, over the fixture PR list. Selection of the most
# recently merged PR is therefore performed by the shipped expression rather
# than by the stub — a stub that simply echoed a chosen number would assert
# nothing about AC3.
_stub_gh_with_pr_fixture() {
	local fixture_json="$1"
	local mock_bin="$TEST_TMP/mock-bin-fixture-$$-$RANDOM"
	mkdir -p "$mock_bin"
	printf '%s\n' "$fixture_json" > "$mock_bin/prs.json"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
mock_dir="$(cd "$(dirname "$0")" && pwd)"
if [[ "$1" == "issue" ]]; then
	printf '%s\n' "${GH_ISSUE_STATE:-OPEN}"
	exit 0
fi
if [[ "$1" == "pr" ]]; then
	filter=""
	while [[ $# -gt 0 ]]; do
		if [[ "$1" == "--jq" ]]; then
			filter="$2"
			break
		fi
		shift
	done
	if [[ -z "$filter" ]]; then
		echo "gh pr list called without --jq" >&2
		exit 1
	fi
	jq -r "$filter" "$mock_dir/prs.json"
	exit 0
fi
echo "unexpected gh invocation: $*" >&2
exit 1
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
}

# Captures log output so the WARN / stale-evidence messages can be asserted.
_capture_log() {
	log() { printf '%s\n' "$*" >> "$TEST_TMP/log.out"; }
	log_warn() { printf 'WARN: %s\n' "$*" >> "$TEST_TMP/log.out"; }
	log_error() { printf 'ERROR: %s\n' "$*" >> "$TEST_TMP/log.out"; }
	: > "$TEST_TMP/log.out"
}

@test "AC1(#817): a merge predating started_at does not reconcile" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# Merged three days before the run began — stale evidence.
	_stub_gh_with_pr_fixture \
		'[{"number":5657,"mergedAt":"2026-08-13T20:44:24Z"}]'
	_write_status_started_at 5634 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 5634 || rc=$?

	[[ "$rc" -eq 1 ]] \
		|| fail "stale merge reconciled the failure (rc=$rc)"
	[[ -z "$_RECONCILE_PR" ]] \
		|| fail "_RECONCILE_PR set to '$_RECONCILE_PR' for a stale merge"
	[[ -z "$_RECONCILE_REASON" ]] \
		|| fail "_RECONCILE_REASON set to '$_RECONCILE_REASON'"
	# The rejection must be visible in the run log, not silent.
	grep -q '5657' "$TEST_TMP/log.out" \
		|| fail "stale merge not reported in the log"
}

@test "AC2(#817): a merge after started_at still reconciles (#740 preserved)" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# started_at 14:01:41+10:00 is 04:01:41Z; this merge is four minutes
	# later — #740's canonical case (merge lands, run then times out).
	_stub_gh_with_pr_fixture \
		'[{"number":735,"mergedAt":"2026-08-17T04:05:00Z"}]'
	_write_status_started_at 695 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "an in-run merge failed to reconcile (rc=$rc)"
	[[ "$_RECONCILE_PR" == "735" ]] \
		|| fail "_RECONCILE_PR was '$_RECONCILE_PR', expected 735"
	[[ "$_RECONCILE_REASON" == *'735'* ]] \
		|| fail "_RECONCILE_REASON was '$_RECONCILE_REASON'"
}

@test "AC2(#817): a merge exactly at started_at reconciles" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# The boundary itself is inside the window: >= not >.
	_stub_gh_with_pr_fixture \
		'[{"number":735,"mergedAt":"2026-08-17T04:01:41Z"}]'
	_write_status_started_at 695 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "a merge at exactly started_at was rejected (rc=$rc)"
	[[ "$_RECONCILE_PR" == "735" ]] \
		|| fail "_RECONCILE_PR was '$_RECONCILE_PR', expected 735"
}

@test "AC2(#817): a merge inside the skew tolerance reconciles" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# 60s before started_at — inside the 120s clock-skew tolerance, so a
	# genuine in-run merge is not rejected because GitHub's clock leads
	# the runner's.
	_stub_gh_with_pr_fixture \
		'[{"number":735,"mergedAt":"2026-08-17T04:00:41Z"}]'
	_write_status_started_at 695 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "a merge inside the skew tolerance was rejected (rc=$rc)"
	[[ "$_RECONCILE_PR" == "735" ]] \
		|| fail "_RECONCILE_PR was '$_RECONCILE_PR', expected 735"
}

@test "AC1(#817): a merge just outside the skew tolerance does not reconcile" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# 121s before started_at — one second past the tolerance. Pairs with
	# the test above so the boundary is pinned from both sides and the
	# tolerance cannot silently widen to "any age".
	_stub_gh_with_pr_fixture \
		'[{"number":735,"mergedAt":"2026-08-17T03:59:40Z"}]'
	_write_status_started_at 695 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 1 ]] \
		|| fail "a merge outside the tolerance reconciled (rc=$rc)"
	[[ -z "$_RECONCILE_PR" ]] \
		|| fail "_RECONCILE_PR set to '$_RECONCILE_PR'"
}

@test "AC3(#817): the most recently merged PR is selected, not the first listed" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# The API order deliberately differs from merge order: the old
	# `.[0].number` selection would have named 5640.
	_stub_gh_with_pr_fixture \
		'[{"number":5640,"mergedAt":"2026-08-10T01:00:00Z"},
		  {"number":5662,"mergedAt":"2026-08-14T06:31:22Z"},
		  {"number":5657,"mergedAt":"2026-08-13T20:44:24Z"}]'
	# started_at well before every merge, so selection — not the time
	# bound — is what this test measures.
	_write_status_started_at 5634 "2026-08-01T00:00:00+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 5634 || rc=$?

	[[ "$rc" -eq 0 ]] || fail "expected reconciliation (rc=$rc)"
	[[ "$_RECONCILE_PR" == "5662" ]] \
		|| fail "selected PR was '$_RECONCILE_PR', expected 5662"
	[[ "$_RECONCILE_REASON" == *'5662'* ]] \
		|| fail "_RECONCILE_REASON was '$_RECONCILE_REASON'"
	[[ "$_RECONCILE_REASON" != *'5640'* ]] \
		|| fail "_RECONCILE_REASON named the first-listed PR 5640"
	[[ "$_RECONCILE_REASON" != *'5657'* ]] \
		|| fail "_RECONCILE_REASON named the older PR 5657"
}

@test "AC4(#817): a missing started_at accepts and logs a WARN" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# started_at is JSON null — the issue never reached processing, or
	# status.json predates the field. Rejecting here would re-arm the
	# circuit breaker #740 fixed, so the gate must accept.
	_stub_gh_with_pr_fixture \
		'[{"number":735,"mergedAt":"2026-08-13T20:44:24Z"}]'
	_write_status_started_at 695 ""
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "a missing started_at blocked reconciliation (rc=$rc)"
	[[ "$_RECONCILE_PR" == "735" ]] \
		|| fail "_RECONCILE_PR was '$_RECONCILE_PR', expected 735"
	grep -q 'WARN' "$TEST_TMP/log.out" \
		|| fail "no WARN logged for a missing started_at"
	grep -q 'started_at' "$TEST_TMP/log.out" \
		|| fail "the WARN does not name the missing field"
}

@test "AC4(#817): an unparseable started_at accepts and logs a WARN" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	_stub_gh_with_pr_fixture \
		'[{"number":735,"mergedAt":"2026-08-13T20:44:24Z"}]'
	_write_status_started_at 695 "not-a-timestamp"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "an unparseable started_at blocked reconciliation"
	[[ "$_RECONCILE_PR" == "735" ]] \
		|| fail "_RECONCILE_PR was '$_RECONCILE_PR', expected 735"
	grep -q 'WARN' "$TEST_TMP/log.out" \
		|| fail "no WARN logged for an unparseable started_at"
}

@test "AC4(#817): an absent status file accepts and logs a WARN" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# No status.json at all — nothing to compare against, so accept.
	rm -f "$STATUS_FILE"
	_stub_gh_with_pr_fixture \
		'[{"number":735,"mergedAt":"2026-08-13T20:44:24Z"}]'
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "an absent status file blocked reconciliation (rc=$rc)"
	[[ "$_RECONCILE_PR" == "735" ]] \
		|| fail "_RECONCILE_PR was '$_RECONCILE_PR', expected 735"
	grep -q 'WARN' "$TEST_TMP/log.out" \
		|| fail "no WARN logged for an absent status file"
}

@test "AC4(#817): a null mergedAt accepts and logs a WARN" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# GitHub reported a merged PR without a mergedAt. The age is unknown,
	# not old — degrade toward #740's safety and accept.
	_stub_gh_with_pr_fixture '[{"number":735,"mergedAt":null}]'
	_write_status_started_at 695 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "a null mergedAt blocked reconciliation (rc=$rc)"
	[[ "$_RECONCILE_PR" == "735" ]] \
		|| fail "_RECONCILE_PR was '$_RECONCILE_PR', expected 735"
	grep -q 'WARN' "$TEST_TMP/log.out" \
		|| fail "no WARN logged for a null mergedAt"
	grep -q 'mergedAt' "$TEST_TMP/log.out" \
		|| fail "the WARN does not name the missing field"
}

@test "AC4(#817): the legacy number-only gh response still reconciles" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# A gh build (or a stub) that returns only the PR number carries no
	# merge time. That is "unknown", not "old", so #740's reconciliation
	# must survive it.
	_stub_gh_pr_merged
	GIT_HOST=github
	_write_status_started_at 695 "2026-08-17T14:01:41+10:00"
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "a number-only gh response blocked reconciliation"
	[[ "$_RECONCILE_PR" == "735" ]] \
		|| fail "_RECONCILE_PR was '$_RECONCILE_PR', expected 735"
	grep -q 'WARN' "$TEST_TMP/log.out" \
		|| fail "no WARN logged for a missing merge time"
}

@test "AC1(#817): no merged PR at all still returns 1 without a WARN" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# An empty PR list must short-circuit before the time bound is
	# consulted — otherwise every genuine failure would emit a WARN.
	_stub_gh_with_pr_fixture '[]'
	_write_status_started_at 695 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 1 ]] || fail "an empty PR list reconciled (rc=$rc)"
	[[ -z "$_RECONCILE_PR" ]] \
		|| fail "_RECONCILE_PR set to '$_RECONCILE_PR'"
	refute grep -q 'WARN' "$TEST_TMP/log.out"
}

@test "AC5(#817): replaying the 2026-08-17 batch records failed, not completed" {
	# The reported case in full: issue #5634 started at 14:01:41+10:00,
	# with PRs #5657 and #5662 merged two and three days earlier. Driven
	# through the real implement-issue failure site, so the verdict that
	# reaches status.json is the one under test — not just the gate's
	# return code.
	local block_file
	block_file=$(_extract_impl_failure_block) \
		|| skip "implement-issue failure block not found (script changed)"

	_stub_gh_with_pr_fixture \
		'[{"number":5657,"mergedAt":"2026-08-13T20:44:24Z"},
		  {"number":5662,"mergedAt":"2026-08-14T06:31:22Z"}]'
	_write_status_started_at 5634 "2026-08-17T14:01:41+10:00"

	ISSUE_NUM_IN=5634 _run_failure_site_block "$block_file"

	grep -qw 'failed' "$TEST_TMP/update.out" \
		|| fail "issue #5634 was not recorded failed"
	refute grep -qw 'completed' "$TEST_TMP/update.out"
	# The stale PR must not be attached to the issue either.
	refute grep -q '5662' "$TEST_TMP/update.out"
	refute grep -q '5657' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 1 ]] \
		|| fail "the failure site returned $_failure_block_rc, expected 1"
}

@test "AC5(#817): the same replay with an in-run merge still records completed" {
	# The complement of the replay above: identical fixture except the
	# most recent merge lands after the run began. Without this pair, a
	# gate that rejected everything would pass the AC5 test.
	local block_file
	block_file=$(_extract_impl_failure_block) \
		|| skip "implement-issue failure block not found (script changed)"

	_stub_gh_with_pr_fixture \
		'[{"number":5657,"mergedAt":"2026-08-13T20:44:24Z"},
		  {"number":5662,"mergedAt":"2026-08-17T04:30:00Z"}]'
	_write_status_started_at 5634 "2026-08-17T14:01:41+10:00"

	ISSUE_NUM_IN=5634 _run_failure_site_block "$block_file"

	grep -qw 'completed' "$TEST_TMP/update.out" \
		|| fail "an in-run merge failed to reconcile at the failure site"
	grep -q '5662' "$TEST_TMP/update.out" \
		|| fail "the reconciling PR number was not recorded"
	refute grep -qw 'failed' "$TEST_TMP/update.out"
	[[ "$_failure_block_rc" -eq 0 ]] \
		|| fail "the failure site returned $_failure_block_rc, expected 0"
}

@test "AC1(#817): _iso_to_epoch normalises UTC and local-offset to one scale" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# 2026-08-17T14:01:41+10:00 and 2026-08-17T04:01:41Z are the same
	# instant. String comparison would order them by their printed digits
	# ("1" vs "0") and get the answer backwards; epoch comparison does not.
	local local_epoch utc_epoch
	local_epoch=$(_iso_to_epoch "2026-08-17T14:01:41+10:00") \
		|| fail "_iso_to_epoch rejected a local-offset timestamp"
	utc_epoch=$(_iso_to_epoch "2026-08-17T04:01:41Z") \
		|| fail "_iso_to_epoch rejected a UTC timestamp"

	[[ "$local_epoch" == "$utc_epoch" ]] \
		|| fail "same instant parsed as $local_epoch vs $utc_epoch"
	[[ "$local_epoch" =~ ^[0-9]+$ ]] \
		|| fail "_iso_to_epoch returned non-numeric '$local_epoch'"
}

@test "AC4(#817): _iso_to_epoch rejects empty, null and malformed input" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	refute _iso_to_epoch ""
	refute _iso_to_epoch "null"
	refute _iso_to_epoch "not-a-timestamp"
	refute _iso_to_epoch "2026-13-45T99:99:99Z"
}

# =============================================================================
# ISSUE #950: merged-branch reclaim, and worktree reclaim that spares a live
# run.
#
# The pipeline deletes the REMOTE branch on merge (--delete-branch in
# platform/merge-mr.sh) and prunes worktrees whose directory has already
# vanished (cleanup_stale_worktrees), but leaves two gaps open:
#
#   Gap 1 — the local `feature/issue-<n>` branch survives a merge. Deleting
#   it fails whenever a worktree still has it checked out, and the failure
#   is non-fatal, so the branch persists indefinitely.
#
#   Gap 2 — a worktree belonging to a run killed mid-flight (circuit
#   breaker, operator kill, crash) is never reclaimed: `git worktree prune`
#   only drops entries whose directory has disappeared, and this one's
#   directory is still there.
#
# The tests below specify the two functions these gaps need:
#
#   reclaim_merged_branch <branch_name> <base_branch>
#       Deletes $branch_name locally once it is fully reachable from
#       $base_branch (AC1). When it is NOT — the branch carries commits
#       base_branch does not have — the branch is KEPT, not deleted, and
#       the reason is logged; those commits are tagged via the existing
#       salvage_unmerged_commits() guard so they stay addressable even if
#       a later, less careful pass force-deletes the branch (AC4). Returns
#       0 when the branch was deleted (or never existed), 1 when it was
#       kept.
#
#   cleanup_stale_worktrees (extended)
#       In addition to its existing behaviour (deleting wt-i* branches
#       whose worktree entry is already gone), it now also inspects every
#       STILL-PRESENT worktree entry for a `wt-i*-t*` branch. Each such
#       worktree carries a `.claude-task.pid` file, written when the
#       worktree was created, naming the pid of the run that owns it. When
#       that pid is no longer running, the worktree and its branch are
#       reclaimed (through the same salvage-tag-then-delete pattern as the
#       existing stale-branch path). When the pid IS still running, the
#       worktree is a LIVE run's and must not be touched at all — no
#       removal, no branch delete, no log line about it (AC2).
#
# reclaim_merged_branch does not exist yet, so every test that depends on
# it skips with a clear reason until issue #950's implementation task adds
# it — this is the RED half of TDD, not a gap in this test file. The
# cleanup_stale_worktrees tests call the function that already exists
# today; the "reclaims a dead run" case is expected to fail until the
# liveness check above is added, and the "never touches a live run" case
# is a regression guard that must keep passing once it is.
# =============================================================================

# Shared fixture for the tests below: a throwaway git repo (independent of
# the repo this suite itself lives in) with one commit on `main`, plus the
# environment source_orchestrator_functions needs (mirrors the setup() in
# test-task-batching.bats). Not folded into this file's global setup()
# because it is unrelated to the ~200 batch-orchestrator.sh tests above.
_setup_950_repo() {
	mkdir -p "$TEST_TMP/repo"
	cd "$TEST_TMP/repo" || return 1
	git init -q
	git checkout -q -b main
	printf 'initial\n' > README.md
	git add README.md
	git commit -q -m "initial"

	export ISSUE_NUMBER=950
	export BASE_BRANCH=main
	export LOG_BASE="$TEST_TMP/logs/test"
	export LOG_FILE="$LOG_BASE/orchestrator.log"
	export STAGE_COUNTER=0
	mkdir -p "$LOG_BASE"

	# Removing a worktree rewrites the plugin registry (#1237); keep that
	# away from the developer's real one under $HOME (#1250).
	export PLUGIN_REGISTRY_FILE="$TEST_TMP/installed_plugins.json"

	source_orchestrator_functions
}

# Prints a pid that is guaranteed to no longer be running: a subshell that
# has already exited and been reaped by `wait`. Simulates a worktree whose
# owning run crashed or was killed.
_dead_pid() {
	( exit 0 ) &
	local pid="$!"
	wait "$pid" 2>/dev/null
	printf '%s' "$pid"
}

# =============================================================================
# AC1/AC4 (#950): reclaim_merged_branch
# =============================================================================

@test "issue #950 AC1: reclaim_merged_branch is defined in implement-issue-orchestrator.sh" {
	_setup_950_repo

	local msg="reclaim_merged_branch is not yet defined (issue #950"
	msg="$msg AC1/AC4: delete the local branch after a confirmed merge,"
	msg="$msg via the existing salvage guard)"
	declare -f reclaim_merged_branch > /dev/null || fail "$msg"
}

@test "issue #950 AC1: reclaim_merged_branch deletes a fully-merged local branch" {
	_setup_950_repo
	declare -f reclaim_merged_branch > /dev/null \
		|| skip "reclaim_merged_branch not yet implemented (issue #950)"

	git checkout -q -b feature/issue-950 main
	printf 'landed\n' > landed.txt
	git add landed.txt
	git commit -q -m "work that reached main"
	git checkout -q main
	git merge -q --no-edit feature/issue-950

	run reclaim_merged_branch feature/issue-950 main
	[ "$status" -eq 0 ]
	refute git rev-parse --verify --quiet refs/heads/feature/issue-950
}

@test "issue #950 AC1: reclaim_merged_branch is a no-op when the branch does not exist" {
	_setup_950_repo
	declare -f reclaim_merged_branch > /dev/null \
		|| skip "reclaim_merged_branch not yet implemented (issue #950)"

	run reclaim_merged_branch feature/issue-nonexistent main
	[ "$status" -eq 0 ]
}

@test "issue #950 AC1: reclaim_merged_branch deletes a branch even while checked out in another worktree" {
	_setup_950_repo
	declare -f reclaim_merged_branch > /dev/null \
		|| skip "reclaim_merged_branch not yet implemented (issue #950)"

	git checkout -q -b feature/issue-950 main
	git checkout -q main

	# Reproduces the exact production failure from issue #950's Gap 1:
	# "error: Cannot delete branch 'feature/issue-5961' checked out at
	# '<worktree path>'". The branch is checked out in a SEPARATE
	# worktree, not the one running the reclaim.
	local wt_path="$TEST_TMP/other-worktree"
	git worktree add -q "$wt_path" feature/issue-950

	run reclaim_merged_branch feature/issue-950 main
	[ "$status" -eq 0 ]
	refute git rev-parse --verify --quiet refs/heads/feature/issue-950

	git worktree remove --force "$wt_path" 2>/dev/null || true
}

# The worktree must not be removed before the branch is known to be going
# away, and never while it holds uncommitted/untracked work — the salvage
# tag only protects commits.
@test "issue #950 AC1/AC4: reclaim_merged_branch keeps a merged branch whose worktree has uncommitted work" {
	_setup_950_repo

	git checkout -q -b feature/issue-950 main
	git checkout -q main
	local wt_path="$TEST_TMP/dirty-worktree"
	git worktree add -q "$wt_path" feature/issue-950
	printf 'wip\n' > "$wt_path/untracked.txt"

	run reclaim_merged_branch feature/issue-950 main
	[ "$status" -ne 0 ]
	[ -f "$wt_path/untracked.txt" ]
	run git rev-parse --verify --quiet refs/heads/feature/issue-950
	[ "$status" -eq 0 ]

	git worktree remove --force "$wt_path" 2>/dev/null || true
}

@test "issue #950 AC1/AC4: reclaim_merged_branch keeps the worktree of a branch with unmerged commits" {
	_setup_950_repo

	git checkout -q -b feature/issue-950 main
	printf 'extra work\n' > extra.txt
	git add extra.txt
	git commit -q -m "unmerged"
	git checkout -q main
	local wt_path="$TEST_TMP/kept-worktree"
	git worktree add -q "$wt_path" feature/issue-950

	run reclaim_merged_branch feature/issue-950 main
	[ "$status" -ne 0 ]
	[ -d "$wt_path" ]

	git worktree remove --force "$wt_path" 2>/dev/null || true
}

@test "issue #950 AC1/AC4: reclaim_merged_branch keeps a branch with unmerged commits and salvage-tags them" {
	_setup_950_repo
	declare -f reclaim_merged_branch > /dev/null \
		|| skip "reclaim_merged_branch not yet implemented (issue #950)"

	git checkout -q -b feature/issue-950 main
	printf 'extra work\n' > extra.txt
	git add extra.txt
	git commit -q -m "committed locally after the PR was opened"
	local extra_sha
	extra_sha=$(git rev-parse feature/issue-950)
	git checkout -q main

	run reclaim_merged_branch feature/issue-950 main
	[ "$status" -ne 0 ]

	# The branch is kept, not deleted (AC1) ...
	run git rev-parse --verify --quiet refs/heads/feature/issue-950
	[ "$status" -eq 0 ]

	# ... and AC4: nothing is deleted without going through the existing
	# salvage_unmerged_commits() guard — the extra commit is tagged so it
	# stays addressable even if a later pass force-deletes the branch.
	run git rev-parse --verify --quiet refs/tags/salvage/feature-issue-950
	[ "$status" -eq 0 ]
	[ "$output" = "$extra_sha" ]

	run grep -F "Keeping local branch feature/issue-950" "$LOG_FILE"
	[ "$status" -eq 0 ]
}

# =============================================================================
# AC2/AC4 (#950): cleanup_stale_worktrees spares a live run, reclaims a dead
# one
# =============================================================================

@test "issue #950 AC2: cleanup_stale_worktrees reclaims a worktree whose owning run is no longer alive" {
	_setup_950_repo

	git checkout -q -b feature/issue-950 main
	local wt_path="$TEST_TMP/worktrees/task-1"
	create_task_worktree "$TEST_TMP/worktrees" "feature/issue-950" "1" "950" \
		> /dev/null

	# Marks the worktree as belonging to a run that has already died —
	# e.g. the circuit breaker killed it, or an operator killed -9'd it,
	# mid-task. The directory (and its branch) survive on disk; only the
	# pid marker distinguishes "abandoned" from "in flight".
	local dead
	dead=$(_dead_pid)
	printf '%s' "$dead" > "$wt_path/.claude-task.pid"

	cleanup_stale_worktrees

	[[ ! -d "$wt_path" ]] \
		|| fail "worktree for a dead run was not reclaimed"
	refute git rev-parse --verify --quiet refs/heads/wt-i950-t1
}

@test "issue #950 AC2: cleanup_stale_worktrees never touches a live run's worktree" {
	_setup_950_repo

	git checkout -q -b feature/issue-950 main
	local wt_path="$TEST_TMP/worktrees/task-2"
	create_task_worktree "$TEST_TMP/worktrees" "feature/issue-950" "2" "950" \
		> /dev/null

	# A run genuinely still in flight: its pid marker names a background
	# process that stays alive for the duration of this test.
	sleep 100 &
	local live_pid="$!"
	printf '%s' "$live_pid" > "$wt_path/.claude-task.pid"

	cleanup_stale_worktrees

	local msg="a LIVE run's worktree was destroyed — this would have"
	msg="$msg deleted in-flight work"
	[[ -d "$wt_path" ]] || fail "$msg"
	run git rev-parse --verify --quiet refs/heads/wt-i950-t2
	[ "$status" -eq 0 ]

	kill "$live_pid" 2>/dev/null
	wait "$live_pid" 2>/dev/null || true
}

# Implementation note (verified against a reference implementation while
# writing this test, not left in the tree): salvage_unmerged_commits()'s
# no-base path computes `git rev-list $branch --not --exclude=refs/heads/
# $branch --all`. While a worktree still has $branch checked out, --all
# resolves the worktree's HEAD to a ref --exclude cannot name, so the
# branch reads as reachable from --all and the tag is silently skipped.
# `git worktree remove` the worktree BEFORE calling salvage_unmerged_
# commits — matching the order the already-tested no-worktree stale-
# branch path uses — not after.
@test "issue #950 AC2/AC4: cleanup_stale_worktrees salvage-tags a dead run's unmerged commits before reclaiming it" {
	_setup_950_repo

	git checkout -q -b feature/issue-950 main
	local wt_path="$TEST_TMP/worktrees/task-3"
	create_task_worktree "$TEST_TMP/worktrees" "feature/issue-950" "3" "950" \
		> /dev/null

	printf 'unfinished work\n' > "$wt_path/unfinished.txt"
	git -C "$wt_path" add unfinished.txt
	git -C "$wt_path" commit -q -m "in-progress work, run then died"
	local unmerged_sha
	unmerged_sha=$(git -C "$wt_path" rev-parse wt-i950-t3)

	local dead
	dead=$(_dead_pid)
	printf '%s' "$dead" > "$wt_path/.claude-task.pid"

	cleanup_stale_worktrees

	run git rev-parse --verify --quiet refs/tags/salvage/issue-950-task3
	[ "$status" -eq 0 ]
	[ "$output" = "$unmerged_sha" ]
}

# Regression guard for the exact hazard AC2 exists to close: the pid marker
# must name the run that owns the worktree, not one task's own background
# subshell. A batch's subshell exits the moment that one task finishes, well
# before the run itself is done — it still waits on the rest of the batch,
# then merges every worktree. If the marker named that subshell's pid
# instead, a concurrent run's cleanup_stale_worktrees would see it as dead
# and reclaim (force-remove) the worktree during that gap, destroying work
# the owning run has not merged yet.
@test "issue #950 AC2: .claude-task.pid names the run, not a finished task's own subshell" {
	_setup_950_repo

	git checkout -q -b feature/issue-950-pidowner main
	mkdir -p "$LOG_BASE/stages" "$LOG_BASE/worktrees"

	# Task 1 finishes almost immediately, so its background subshell
	# exits (and its pid goes dead) well before task 2 — and the batch
	# as a whole — is done.
	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"
		cd "$wt_path" || return 1
		[[ "$task_id" == "2" ]] && sleep 2
		printf 'task %s\n' "$task_id" > "task-${task_id}.txt"
		git add "task-${task_id}.txt"
		git commit -q -m "task $task_id"
		local sha
		sha=$(git rev-parse --short HEAD)
		printf '{"status":"success","review_attempts":1,"commit":"%s","summary":"done"}' \
			"$sha" > "$result_file"
	}
	export -f run_task_in_worktree

	local tasks='[
		{"id":1,"description":"quick task","agent":"default","batch":1},
		{"id":2,"description":"slow task","agent":"default","batch":1}
	]'

	execute_batch_parallel 1 "$tasks" "feature/issue-950-pidowner" main \
		> "$TEST_TMP/batch_result.json" 2>/dev/null &
	local batch_pid="$!"

	# Poll for task 1's commit instead of a fixed sleep: proof that its
	# subshell has run to completion (and thus exited) while task 2 (and
	# the batch itself) is still in flight.
	local wt1="$LOG_BASE/worktrees/task-1"
	local waited=0
	while [[ ! -f "$wt1/task-1.txt" ]] && ((waited < 50)); do
		sleep 0.1
		waited=$((waited + 1))
	done
	[[ -f "$wt1/task-1.txt" ]] \
		|| fail "task 1 never completed within the timeout"
	# Let its background subshell/watchdog finish tearing down.
	sleep 0.3

	[[ -d "$wt1" ]] \
		|| fail "task 1's worktree is already gone -- the batch merges" \
			"after task 2, so it should still be here"

	local marker_pid
	marker_pid=$(<"$wt1/.claude-task.pid")
	[[ "$marker_pid" == "$$" ]] \
		|| fail "expected .claude-task.pid to hold the run's own pid" \
			"($$), got $marker_pid (a finished task's subshell pid" \
			"would already be dead)"

	# The actual hazard: a concurrent run's pre-flight must not reclaim
	# this worktree while the owning run is still alive and mid-batch.
	cleanup_stale_worktrees
	[[ -d "$wt1" ]] \
		|| fail "a live run's worktree was reclaimed -- the marker" \
			"named a dead task subshell instead of the live run"

	wait "$batch_pid" 2>/dev/null || true
}

# =============================================================================
# AC1/AC4 (#950): delete_merged_local_branch through the actual merge_pr call
# path, for a branch still checked out in another worktree.
#
# This is the scenario merge_pr hits in production, not an edge case: the
# orchestrator runs the feature/issue-<n> branch out of its own worktree, so
# by the time merge_pr calls delete_merged_local_branch, that branch is
# almost always checked out somewhere other than the process's own HEAD.
# 8abb6d4c wired that call site to reclaim_merged_branch instead of just
# logging and keeping the branch; these tests cover both outcomes of that
# wiring, complementing the direct reclaim_merged_branch coverage above.
# =============================================================================

@test "issue #950 AC1: delete_merged_local_branch reclaims a merged feature/issue-N branch checked out in another worktree" {
	_setup_950_repo

	git checkout -q -b feature/issue-950 main
	printf 'landed\n' > landed.txt
	git add landed.txt
	git commit -q -m "work that reached main"
	local tip
	tip=$(git rev-parse feature/issue-950)
	git checkout -q main
	git merge -q --no-edit feature/issue-950

	local wt_path="$TEST_TMP/wt-950"
	git worktree add -q "$wt_path" feature/issue-950

	run delete_merged_local_branch feature/issue-950 main "$tip"
	[ "$status" -eq 0 ]

	refute git rev-parse --verify --quiet refs/heads/feature/issue-950
	[[ ! -d "$wt_path" ]] \
		|| fail "worktree for the merged branch was not reclaimed"
}

@test "issue #950 AC1/AC4: delete_merged_local_branch keeps an unmerged feature/issue-N branch checked out in another worktree, salvage-tagging its commits" {
	_setup_950_repo

	git checkout -q -b feature/issue-950 main
	printf 'landed\n' > landed.txt
	git add landed.txt
	git commit -q -m "work that reached main"
	local tip
	tip=$(git rev-parse feature/issue-950)
	git checkout -q main
	git merge -q --no-edit feature/issue-950

	local wt_path="$TEST_TMP/wt-950"
	git worktree add -q "$wt_path" feature/issue-950

	# Committed locally, in the worktree, after the tip that was merged —
	# the exact "operator committed after merge" hazard AC1 calls out.
	printf 'late\n' > "$wt_path/late.txt"
	git -C "$wt_path" add late.txt
	git -C "$wt_path" commit -q -m "late local work"
	local extra_sha
	extra_sha=$(git -C "$wt_path" rev-parse feature/issue-950)

	run delete_merged_local_branch feature/issue-950 main "$tip"
	[ "$status" -eq 0 ]

	# The branch is kept, not deleted (AC1) ...
	run git rev-parse --verify --quiet refs/heads/feature/issue-950
	[ "$status" -eq 0 ]
	[ "$output" = "$extra_sha" ]

	# ... and so is its worktree: it is only removed when the branch is
	# actually going away, never for a branch that is kept.
	[[ -d "$wt_path" ]] \
		|| fail "worktree of a kept branch was removed"

	# ... and AC4: the extra commit is salvage-tagged before anything is
	# force-deleted, so it stays addressable even if a later, less
	# careful pass removes the branch.
	run git rev-parse --verify --quiet refs/tags/salvage/feature-issue-950
	[ "$status" -eq 0 ]
	[ "$output" = "$extra_sha" ]

	run grep -F "Keeping local branch feature/issue-950" "$LOG_FILE"
	[ "$status" -eq 0 ]
}

# =============================================================================
# AC3/AC4 (#950): reclaim_pr_scratch_branches removes review/check scratch
# branches once their PR is no longer open
# =============================================================================

# Stubs `gh pr view <n> --json state --jq '.state'` to return $1 regardless
# of which PR number is queried. Scratch-branch tests only ever create one
# such branch at a time, so a single fixed answer is enough and avoids the
# ordering fragility a queue would have against git's own branch ordering.
_stub_gh_pr_state_fixed() {
	local state="$1"
	mkdir -p "$TEST_TMP/bin"
	: > "$TEST_TMP/gh-calls.log"
	cat > "$TEST_TMP/bin/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$TEST_TMP/gh-calls.log"
printf '%s\n' "$state"
exit 0
STUB
	chmod +x "$TEST_TMP/bin/gh"
	PATH="$TEST_TMP/bin:$PATH"
}

@test "issue #950 AC3: reclaim_pr_scratch_branches deletes a pr-N-review branch once its PR is MERGED" {
	_setup_950_repo
	_stub_gh_pr_state_fixed MERGED

	git checkout -q -b pr-42-review main
	git checkout -q main

	run reclaim_pr_scratch_branches
	[ "$status" -eq 0 ]
	refute git rev-parse --verify --quiet refs/heads/pr-42-review
	grep -q "PR #42 is MERGED" "$LOG_FILE" \
		|| fail "reclaim was not logged with the PR number and state"
}

@test "issue #950 AC3: reclaim_pr_scratch_branches deletes a pr-N-check branch once its PR is CLOSED" {
	_setup_950_repo
	_stub_gh_pr_state_fixed CLOSED

	git checkout -q -b pr-7-check main
	git checkout -q main

	run reclaim_pr_scratch_branches
	[ "$status" -eq 0 ]
	refute git rev-parse --verify --quiet refs/heads/pr-7-check
}

@test "issue #950 AC3: reclaim_pr_scratch_branches keeps a scratch branch while its PR is OPEN" {
	_setup_950_repo
	_stub_gh_pr_state_fixed OPEN

	git checkout -q -b pr-9-review main

	run reclaim_pr_scratch_branches
	[ "$status" -eq 0 ]
	run git rev-parse --verify --quiet refs/heads/pr-9-review
	[ "$status" -eq 0 ]
}

@test "issue #950 AC3: reclaim_pr_scratch_branches keeps a scratch branch when gh reports nothing" {
	_setup_950_repo
	# Empty state — gh unavailable, PR not found, offline — must be treated
	# the same as "still open": the branch is kept rather than guessed at.
	_stub_gh_pr_state_fixed ""

	git checkout -q -b pr-13-review main

	run reclaim_pr_scratch_branches
	[ "$status" -eq 0 ]
	run git rev-parse --verify --quiet refs/heads/pr-13-review
	[ "$status" -eq 0 ]
}

@test "issue #950 AC3/AC4: reclaim_pr_scratch_branches salvage-tags a scratch branch's unique commits before deleting it" {
	_setup_950_repo
	_stub_gh_pr_state_fixed MERGED

	git checkout -q -b pr-55-review main
	printf 'scratch work\n' > scratch.txt
	git add scratch.txt
	git commit -q -m "work that only exists on the scratch branch"
	local scratch_sha
	scratch_sha=$(git rev-parse pr-55-review)
	git checkout -q main

	run reclaim_pr_scratch_branches
	[ "$status" -eq 0 ]

	# AC3: still deleted even though it carried commits — a scratch
	# review/check checkout is never a place work is meant to land.
	refute git rev-parse --verify --quiet refs/heads/pr-55-review

	# AC4: nothing is deleted without going through salvage_unmerged_commits
	# first — the commit is tagged so it stays addressable.
	run git rev-parse --verify --quiet refs/tags/salvage/pr-55-review
	[ "$status" -eq 0 ]
	[ "$output" = "$scratch_sha" ]
}

@test "issue #950 AC3: reclaim_pr_scratch_branches ignores branches that do not match the pr-N-review/pr-N-check pattern" {
	_setup_950_repo
	_stub_gh_pr_state_fixed MERGED

	git checkout -q -b feature/issue-950 main
	git checkout -q main

	run reclaim_pr_scratch_branches
	[ "$status" -eq 0 ]
	run git rev-parse --verify --quiet refs/heads/feature/issue-950
	[ "$status" -eq 0 ]
	[ ! -s "$TEST_TMP/gh-calls.log" ] \
		|| fail "queried gh for a branch that isn't a scratch branch"
}

# =============================================================================
# AC5 (#950): report_stashes reports the stash stack without ever touching it
# =============================================================================

@test "issue #950 AC5: report_stashes logs a zero count and touches nothing when the stash stack is empty" {
	_setup_950_repo

	run report_stashes
	[ "$status" -eq 0 ]
	run grep -F "No stashes present" "$LOG_FILE"
	[ "$status" -eq 0 ]
}

@test "issue #950 AC5: report_stashes logs the stash count without dropping, popping or applying any entry" {
	_setup_950_repo

	printf 'wip one\n' >> README.md
	git stash push -q -m "wip one"
	printf 'wip two\n' >> README.md
	git stash push -q -m "wip two"

	local before
	before=$(git stash list)

	run report_stashes
	[ "$status" -eq 0 ]

	local after
	after=$(git stash list)
	[ "$before" = "$after" ] \
		|| fail "the stash stack changed: before=[$before] after=[$after]"

	run grep -F "2 stash(es) present; not touched" "$LOG_FILE"
	[ "$status" -eq 0 ]
}

# =============================================================================
# AC6 (#950): RECLAIM_DRY_RUN lists what would be reclaimed without acting
# =============================================================================

@test "issue #950 AC6: reclaim_dry_run_enabled is false by default" {
	_setup_950_repo
	unset RECLAIM_DRY_RUN

	run reclaim_dry_run_enabled
	[ "$status" -ne 0 ]
}

@test "issue #950 AC6: reclaim_dry_run_enabled is true only when RECLAIM_DRY_RUN is exactly \"true\"" {
	_setup_950_repo

	RECLAIM_DRY_RUN=true run reclaim_dry_run_enabled
	[ "$status" -eq 0 ]

	RECLAIM_DRY_RUN=yes run reclaim_dry_run_enabled
	[ "$status" -ne 0 ]
}

@test "issue #950 AC6: dry-run reclaim_merged_branch reports a mergeable branch without deleting it" {
	_setup_950_repo

	git checkout -q -b feature/issue-950 main
	printf 'landed\n' > landed.txt
	git add landed.txt
	git commit -q -m "work that reached main"
	git checkout -q main
	git merge -q --no-edit feature/issue-950

	export RECLAIM_DRY_RUN=true
	run reclaim_merged_branch feature/issue-950 main
	[ "$status" -eq 0 ]

	run git rev-parse --verify --quiet refs/heads/feature/issue-950
	[ "$status" -eq 0 ] \
		|| fail "dry-run deleted the branch it should only have reported"

	run grep -F "[dry-run] would delete branch feature/issue-950" "$LOG_FILE"
	[ "$status" -eq 0 ]
}

@test "issue #950 AC6: dry-run cleanup_stale_worktrees reports a dead run's worktree without reclaiming it" {
	_setup_950_repo

	git checkout -q -b feature/issue-950 main
	local wt_path="$TEST_TMP/worktrees/task-6"
	create_task_worktree "$TEST_TMP/worktrees" "feature/issue-950" "6" "950" \
		> /dev/null

	local dead
	dead=$(_dead_pid)
	printf '%s' "$dead" > "$wt_path/.claude-task.pid"

	export RECLAIM_DRY_RUN=true
	cleanup_stale_worktrees

	[[ -d "$wt_path" ]] \
		|| fail "dry-run reclaimed a worktree it should only have reported"
	run git rev-parse --verify --quiet refs/heads/wt-i950-t6
	[ "$status" -eq 0 ]

	# Match on branch name rather than the full worktree path: TEST_TMP is
	# created via mktemp, and on macOS git resolves it through the
	# /var -> /private/var symlink, so the logged path is not always a
	# byte-for-byte match for $wt_path.
	run grep -F "[dry-run] would reclaim worktree" "$LOG_FILE"
	[ "$status" -eq 0 ]
	run grep -F "branch wt-i950-t6" "$LOG_FILE"
	[ "$status" -eq 0 ]
}

@test "issue #950 AC6: dry-run reclaim_pr_scratch_branches reports a reclaimable scratch branch without deleting it" {
	_setup_950_repo
	_stub_gh_pr_state_fixed MERGED

	git checkout -q -b pr-88-review main
	git checkout -q main

	export RECLAIM_DRY_RUN=true
	run reclaim_pr_scratch_branches
	[ "$status" -eq 0 ]

	run git rev-parse --verify --quiet refs/heads/pr-88-review
	[ "$status" -eq 0 ] \
		|| fail "dry-run deleted a scratch branch it should only have reported"

	run grep -F "[dry-run] would delete scratch branch pr-88-review" "$LOG_FILE"
	[ "$status" -eq 0 ]
}

@test "issue #950 AC6: dry-run never writes a salvage tag" {
	_setup_950_repo

	git checkout -q -b feature/issue-950 main
	printf 'extra work\n' > extra.txt
	git add extra.txt
	git commit -q -m "committed locally after the PR was opened"
	git checkout -q main

	export RECLAIM_DRY_RUN=true
	run reclaim_merged_branch feature/issue-950 main
	[ "$status" -ne 0 ]

	run git rev-parse --verify --quiet refs/tags/salvage/feature-issue-950
	[ "$status" -ne 0 ] \
		|| fail "dry-run wrote a salvage tag even though nothing is deleted"
}

# =============================================================================
# ISSUE #1237: the #950 reclaim paths drop the worktree's plugin-registry entry
# =============================================================================

# Point HOME at a throwaway directory holding a plugin registry that has a
# pipeline-core entry for the given worktree, plus entries that must survive:
# user scope, another project, a prefix-sharing path, and another plugin
# registered on the very same path. A byte copy is kept in
# $REGISTRY.before. Args: worktree path, exactly as git reports it.
_write_1237_registry() {
	local wt_path="$1"
	export HOME="$TEST_TMP/home"
	unset PLUGIN_REGISTRY_FILE
	REGISTRY="$HOME/.claude/plugins/installed_plugins.json"
	mkdir -p "${REGISTRY%/*}"
	cat > "$REGISTRY" <<EOF
{
  "version": 2,
  "plugins": {
    "pipeline-core@claude-pipeline": [
      {"scope":"project","projectPath":"$wt_path","version":"0.8.24"},
      {"scope":"user","version":"0.8.24"},
      {"scope":"project","projectPath":"/elsewhere/repo","version":"0.8.24"},
      {"scope":"project","projectPath":"${wt_path}-extra","version":"0.8.24"}
    ],
    "other@market": [
      {"scope":"project","projectPath":"$wt_path","version":"1.0"}
    ]
  }
}
EOF
	cp "$REGISTRY" "$REGISTRY.before"
}

# Assert the registry equals its snapshot minus exactly the pipeline-core
# entry for the given path.
_assert_1237_only_entry_removed() {
	local wt_path="$1"
	local expected
	expected=$(jq -S --arg p "$wt_path" \
		'.plugins["pipeline-core@claude-pipeline"]
			|= map(select(.projectPath != $p))' \
		"$REGISTRY.before")
	[[ "$(jq -S . "$REGISTRY")" == "$expected" ]] \
		|| fail "unexpected registry: $(cat "$REGISTRY")"
}

_assert_1237_registry_untouched() {
	cmp -s "$REGISTRY.before" "$REGISTRY" \
		|| fail "registry was rewritten: $(cat "$REGISTRY")"
}

# Task worktree owned by the given pid. Sets WT_PATH to the symlink-resolved
# path, which is what `git worktree list` reports (macOS /var).
_make_1237_task_wt() {
	local owner_pid="$1"
	git checkout -q -b feature/issue-950 main
	create_task_worktree "$TEST_TMP/worktrees" "feature/issue-950" "1" "950" \
		> /dev/null
	WT_PATH=$(cd "$TEST_TMP/worktrees/task-1" && pwd -P)
	printf '%s' "$owner_pid" > "$WT_PATH/.claude-task.pid"
}

# Merged feature branch checked out in a second worktree. Sets WT_PATH.
_make_1237_branch_wt() {
	git branch feature/issue-950 main
	git worktree add -q "$TEST_TMP/other-worktree" feature/issue-950
	WT_PATH=$(cd "$TEST_TMP/other-worktree" && pwd -P)
}

@test "#1237 cleanup_stale_worktrees: drops only the reclaimed worktree's registry entry" {
	_setup_950_repo
	_make_1237_task_wt "$(_dead_pid)"
	_write_1237_registry "$WT_PATH"

	cleanup_stale_worktrees

	[[ ! -d "$WT_PATH" ]] || fail "worktree was not reclaimed"
	_assert_1237_only_entry_removed "$WT_PATH"
}

@test "#1237 cleanup_stale_worktrees: dry-run leaves the registry byte-identical" {
	_setup_950_repo
	_make_1237_task_wt "$(_dead_pid)"
	_write_1237_registry "$WT_PATH"

	export RECLAIM_DRY_RUN=true
	cleanup_stale_worktrees

	[[ -d "$WT_PATH" ]] || fail "dry-run removed the worktree"
	_assert_1237_registry_untouched
}

@test "#1237 cleanup_stale_worktrees: a live owner leaves the registry byte-identical" {
	_setup_950_repo
	# $$ is this test's own shell: alive for as long as the assertion runs.
	_make_1237_task_wt "$$"
	_write_1237_registry "$WT_PATH"

	cleanup_stale_worktrees

	[[ -d "$WT_PATH" ]] || fail "a live run's worktree was removed"
	_assert_1237_registry_untouched
}

@test "#1237 reclaim_merged_branch: drops only the reclaimed worktree's registry entry" {
	_setup_950_repo
	_make_1237_branch_wt
	_write_1237_registry "$WT_PATH"

	run reclaim_merged_branch feature/issue-950 main

	[ "$status" -eq 0 ]
	[[ ! -d "$WT_PATH" ]] || fail "worktree was not reclaimed"
	_assert_1237_only_entry_removed "$WT_PATH"
}

@test "#1237 reclaim_merged_branch: dry-run leaves the registry byte-identical" {
	_setup_950_repo
	_make_1237_branch_wt
	_write_1237_registry "$WT_PATH"

	export RECLAIM_DRY_RUN=true
	run reclaim_merged_branch feature/issue-950 main

	[ "$status" -eq 0 ]
	[[ -d "$WT_PATH" ]] || fail "dry-run removed the worktree"
	_assert_1237_registry_untouched
}

@test "#1237 reclaim_merged_branch: a worktree kept for uncommitted changes leaves the registry byte-identical" {
	_setup_950_repo
	_make_1237_branch_wt
	printf 'wip\n' > "$WT_PATH/untracked.txt"
	_write_1237_registry "$WT_PATH"

	run reclaim_merged_branch feature/issue-950 main

	[ "$status" -ne 0 ]
	[[ -f "$WT_PATH/untracked.txt" ]] || fail "uncommitted work was lost"
	_assert_1237_registry_untouched
}

# =============================================================================
# TASK 6 (#891): a first end-to-end run of the batch driver loop
# =============================================================================
#
# Every test above drives batch-orchestrator.sh through extracted functions
# or static text assertions; none has ever executed the real top-level
# script. This is the first: it runs the actual batch-orchestrator.sh
# against a real (throwaway) git repo, with a fake inner orchestrator
# standing in for implement-issue-orchestrator.sh at the one seam
# process_issue() calls through — `setsid "$SCRIPT_DIR/implement-issue-
# orchestrator.sh" ...`. Replacing that file in a private copy of scripts/
# IS the seam (see issue #891's own prototype), so the real driver loop —
# init_status, the idempotency/upstream skip gates, process_issue, the
# process-pr dispatch, wait_for_pr_merged and final-state selection — all
# run for real.
#
# `gh` is stubbed to fail outright rather than omitted from PATH: that
# keeps the run deterministic regardless of whether the host machine has a
# real `gh` installed or authenticated to an unrelated repo.
# validate_issue_for_processing() and the upstream-resolution gate both
# treat a gh failure as "proceed" (never a skip) by design, so a failing
# stub exercises the exact codepath a real, unauthenticated CI runner hits.
# `claude` is stubbed to answer the one dispatch_composition call this path
# reaches (/process-pr) with a "merged" verdict — the cheapest terminal
# outcome that still reaches update_progress/set_state without touching
# perform_scripted_merge or transition-issue.sh, which are their own seam
# for a future test.

BATCH_E2E_REAL_SCRIPTS_DIR="$SCRIPT_DIR"
BATCH_E2E_REAL_CONFIG_DIR="$SCRIPT_DIR/../config"
BATCH_E2E_SCRIPTS_COPY=""
BATCH_E2E_ORCH_COPY=""

# Copies the real scripts/ tree into TEST_TMP so the fake inner orchestrator
# can be dropped in without ever touching tracked repo source. Sets
# BATCH_E2E_SCRIPTS_COPY / BATCH_E2E_ORCH_COPY. Mirrors test-reexec.bats's
# make_scripts_copy().
_make_batch_e2e_scripts_copy() {
	BATCH_E2E_SCRIPTS_COPY="$TEST_TMP/batch_e2e_scripts_copy"
	mkdir -p "$BATCH_E2E_SCRIPTS_COPY"
	cp -r "$BATCH_E2E_REAL_SCRIPTS_DIR/." "$BATCH_E2E_SCRIPTS_COPY/"
	chmod +x "$BATCH_E2E_SCRIPTS_COPY"/*.sh
	export PIPELINE_CONFIG_DIR="$BATCH_E2E_REAL_CONFIG_DIR"
	BATCH_E2E_ORCH_COPY="$BATCH_E2E_SCRIPTS_COPY/batch-orchestrator.sh"
}

# Overwrites the copy's implement-issue-orchestrator.sh — the exact file
# process_issue() setsid-launches — with a fake that records the issue
# number it was invoked with to FAKE_INNER_ORCH_CALL_LOG and writes a
# status file reporting state=completed with a PR number, mirroring what a
# real completed run leaves behind for process_issue() to parse.
_install_fake_inner_orchestrator() {
	cat > "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh" << 'FAKE_ORCH'
#!/usr/bin/env bash
set -uo pipefail
issue_num=""
status_file=""
while [[ $# -gt 0 ]]; do
	case "$1" in
		--issue) issue_num="$2"; shift 2 ;;
		--status-file) status_file="$2"; shift 2 ;;
		*) shift ;;
	esac
done

if [[ -n "${FAKE_INNER_ORCH_CALL_LOG:-}" ]]; then
	printf '%s\n' "$issue_num" >> "$FAKE_INNER_ORCH_CALL_LOG"
fi

pr_number="${FAKE_INNER_ORCH_PR_NUMBER:-101}"
jq -n --argjson pr "$pr_number" '{
	state: "completed",
	stages: {pr: {pr_number: $pr}},
	cost_summary: {total_cost_usd: 0}
}' > "$status_file"
FAKE_ORCH
	chmod +x "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh"
}

# Isolated throwaway git repo to run the batch from: STATUS_FILE, LOG_BASE
# and the lock file are all CWD-relative in batch-orchestrator.sh, so the
# CWD a batch runs from IS its workspace (see issue #891's research). Leaves
# the caller's CWD inside the repo, on a branch named "main", with one
# commit.
_init_batch_e2e_repo() {
	local repo="$TEST_TMP/batch_e2e_repo"
	mkdir -p "$repo"
	cd "$repo" || return 1
	git init -q
	git checkout -q -b main
	printf 'initial\n' > README.md
	git add README.md
	git commit -q -m "initial"
}

# Installs a `gh` that always fails (no output, exit 1) and a `claude` that
# answers the single /process-pr dispatch this path reaches with a "merged"
# verdict. Prepended to PATH ahead of any real gh/claude the host has
# installed, so the run never depends on host auth state or network access.
_install_batch_e2e_mocks() {
	local mock_bin="$TEST_TMP/batch_e2e_bin"
	mkdir -p "$mock_bin"

	printf '#!/usr/bin/env bash\nexit 1\n' > "$mock_bin/gh"
	chmod +x "$mock_bin/gh"

	cat > "$mock_bin/claude" << 'MOCK_CLAUDE'
#!/usr/bin/env bash
echo '{"result":"mocked process-pr","structured_output":{"status":"merged","follow_up_issues":[]}}'
MOCK_CLAUDE
	chmod +x "$mock_bin/claude"

	export PATH="$mock_bin:$PATH"
}

@test "real batch-orchestrator.sh: invokes the inner orchestrator for the named issue and summary.json reports completed" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator
	_install_batch_e2e_mocks
	_init_batch_e2e_repo

	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export FAKE_INNER_ORCH_PR_NUMBER=4242
	# Nothing to wait for in this harness — there is no real PR to poll via
	# gh, and the stubbed gh above always fails, so skip the merge-wait
	# poll entirely rather than have it fall through to a real sleep loop.
	export BATCH_WAIT_FOR_MERGE_MAX=0

	run "$BATCH_E2E_ORCH_COPY" --issues "777" --branch main

	[ "$status" -eq 0 ] || fail "batch-orchestrator.sh exited $status: $output"

	[[ -f "$FAKE_INNER_ORCH_CALL_LOG" ]] \
		|| fail "the inner orchestrator was never invoked at all"
	run cat "$FAKE_INNER_ORCH_CALL_LOG"
	[[ "$output" == *"777"* ]] \
		|| fail "inner orchestrator was not invoked for issue #777 (got: $output)"

	local summary
	summary=$(find "$PWD/logs" -name summary.json | head -1)
	[[ -n "$summary" ]] || fail "no summary.json was written"

	run jq -r '.state' "$summary"
	[ "$output" == "completed" ] \
		|| fail "summary.json reported state='$output', not 'completed' — an early exit or skipped issue must fail this test"

	# #1116: the per-issue output fifo is removed once the run is over.
	local leftover
	leftover=$(find "$PWD/logs" -name '*.fifo' | head -1)
	[[ -z "$leftover" ]] \
		|| fail "output fifo left behind after the run: $leftover"
}

# #1116: both fifo ends open lazily in background children, so the name must
# be unlinked only after tee has been waited on -- never right after launch.
@test "process_issue removes the output fifo only after waiting on tee" {
	local body
	body=$(_extract_function_body process_issue "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ -n "$body" ]] || fail "could not extract process_issue"

	local wait_line rm_line mkfifo_line stale_rm_line
	wait_line=$(grep -n 'wait "\$tee_pid"' <<< "$body" | head -1 | cut -d: -f1)
	mkfifo_line=$(grep -n 'mkfifo "\$orch_out_fifo"' <<< "$body" | head -1 | cut -d: -f1)
	[[ -n "$wait_line" ]] || fail "no wait on tee_pid found"
	[[ -n "$mkfifo_line" ]] || fail "no mkfifo found"

	# The pre-mkfifo stale cleanup: the first removal, before mkfifo.
	stale_rm_line=$(grep -n 'rm -f "\$orch_out_fifo"' <<< "$body" | head -1 | cut -d: -f1)
	[[ -n "$stale_rm_line" ]] || fail "no pre-mkfifo fifo removal found"
	((stale_rm_line < mkfifo_line)) \
		|| fail "stale removal (line $stale_rm_line) not before mkfifo (line $mkfifo_line)"

	# The final removal (last one) must come after waiting on tee.
	rm_line=$(grep -n 'rm -f "\$orch_out_fifo"' <<< "$body" | tail -1 | cut -d: -f1)
	((rm_line > wait_line)) \
		|| fail "fifo removed (line $rm_line) before wait on tee (line $wait_line)"

	# Exactly one removal (the stale cleanup) may precede the wait.
	local removals_before_wait
	removals_before_wait=$(grep -n 'rm -f "\$orch_out_fifo"' <<< "$body" \
		| cut -d: -f1 | awk -v w="$wait_line" '$1 < w' | wc -l | tr -d ' ')
	((removals_before_wait == 1)) \
		|| fail "expected 1 fifo removal before the tee wait, got $removals_before_wait"
}

# Fake inner orchestrator that leaves a background child holding the fifo's
# write end open, so tee never sees EOF after the orchestrator exits.
_install_fake_inner_orchestrator_holds_fifo() {
	cat > "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh" << 'FAKE_ORCH'
#!/usr/bin/env bash
set -uo pipefail
status_file=""
while [[ $# -gt 0 ]]; do
	case "$1" in
		--status-file) status_file="$2"; shift 2 ;;
		*) shift ;;
	esac
done
sleep 12 < /dev/null &
jq -n '{state: "completed", cost_summary: {total_cost_usd: 0}}' > "$status_file"
FAKE_ORCH
	chmod +x "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh"
}

@test "real batch-orchestrator.sh: TEE_FLUSH_TIMEOUT bounds the tee wait and kills a stuck tee" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_holds_fifo
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	export BATCH_WAIT_FOR_MERGE_MAX=0
	export TEE_FLUSH_TIMEOUT=2

	local start=$SECONDS
	run "$BATCH_E2E_ORCH_COPY" --issues "778" --branch main
	local elapsed=$((SECONDS - start))

	[[ "$output" == *"did not exit 2s after orchestrator exit"* ]] \
		|| fail "stuck tee was not reported/killed (output: $output)"
	((elapsed < 11)) \
		|| fail "batch waited ${elapsed}s; tee wait was not bounded by TEE_FLUSH_TIMEOUT"
}

# Fake inner orchestrator that exits at once but leaves a background child
# holding the fifo's write end; the child writes a marker line 2s later and
# then exits. The marker only reaches the issue log if the batch waits for tee.
_install_fake_inner_orchestrator_late_output() {
	cat > "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh" << 'FAKE_ORCH'
#!/usr/bin/env bash
set -uo pipefail
status_file=""
while [[ $# -gt 0 ]]; do
	case "$1" in
		--status-file) status_file="$2"; shift 2 ;;
		*) shift ;;
	esac
done
(sleep 2; printf '%s\n' 'LATE-OUTPUT-MARKER') &
jq -n '{state: "completed", stages: {pr: {pr_number: 101}},
	cost_summary: {total_cost_usd: 0}}' > "$status_file"
FAKE_ORCH
	chmod +x "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh"
}

@test "real batch-orchestrator.sh: output written after the inner orchestrator exits reaches the issue log with no tee kill message" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_late_output
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	export BATCH_WAIT_FOR_MERGE_MAX=0
	export TEE_FLUSH_TIMEOUT=10

	run "$BATCH_E2E_ORCH_COPY" --issues "780" --branch main

	[ "$status" -eq 0 ] || fail "batch exited $status: $output"
	[[ "$output" != *"did not exit"* ]] \
		|| fail "tee was killed although output arrived within the timeout (output: $output)"

	local issue_log
	issue_log=$(find "$PWD/logs" -name 'issue-780.log' | head -1)
	[[ -n "$issue_log" ]] || fail "no issue-780.log was written"
	grep -qF 'LATE-OUTPUT-MARKER' "$issue_log" \
		|| fail "late output never reached the issue log (log: $(cat "$issue_log"))"
}

@test "real batch-orchestrator.sh: non-integer TEE_FLUSH_TIMEOUT is rejected with a warning and the default is used" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	export BATCH_WAIT_FOR_MERGE_MAX=0
	export TEE_FLUSH_TIMEOUT=abc

	run "$BATCH_E2E_ORCH_COPY" --issues "779" --branch main

	[ "$status" -eq 0 ] || fail "batch exited $status: $output"
	[[ "$output" == *"TEE_FLUSH_TIMEOUT='abc' is not a non-negative integer"* ]] \
		|| fail "no rejection warning for non-integer value (output: $output)"
}

@test "real batch-orchestrator.sh: empty TEE_FLUSH_TIMEOUT uses the default with no warning" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	export BATCH_WAIT_FOR_MERGE_MAX=0
	export TEE_FLUSH_TIMEOUT=""

	run "$BATCH_E2E_ORCH_COPY" --issues "781" --branch main

	[ "$status" -eq 0 ] || fail "batch exited $status: $output"
	[[ "$output" != *"TEE_FLUSH_TIMEOUT"* ]] \
		|| fail "empty value should not warn (output: $output)"
}

@test "real batch-orchestrator.sh: negative TEE_FLUSH_TIMEOUT is rejected with a warning" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	export BATCH_WAIT_FOR_MERGE_MAX=0
	export TEE_FLUSH_TIMEOUT=-5

	run "$BATCH_E2E_ORCH_COPY" --issues "782" --branch main

	[ "$status" -eq 0 ] || fail "batch exited $status: $output"
	[[ "$output" == *"TEE_FLUSH_TIMEOUT='-5' is not a non-negative integer"* ]] \
		|| fail "no rejection warning for negative value (output: $output)"
}

@test "real batch-orchestrator.sh: TEE_FLUSH_TIMEOUT=08 is read as 8 seconds, not octal" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_holds_fifo
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	export BATCH_WAIT_FOR_MERGE_MAX=0
	export TEE_FLUSH_TIMEOUT=08

	run "$BATCH_E2E_ORCH_COPY" --issues "783" --branch main

	[[ "$output" != *"value too great for base"* ]] \
		|| fail "08 was parsed as octal (output: $output)"
	[[ "$output" != *"TEE_FLUSH_TIMEOUT="* ]] \
		|| fail "08 was rejected with a warning (output: $output)"
	[[ "$output" == *"did not exit 8s after orchestrator exit"* ]] \
		|| fail "08 was not read as 8 seconds (output: $output)"
}

# =============================================================================
# TASK 7 (#891): an end-to-end circuit-breaker case
# =============================================================================
#
# AC4: with an always-failing inner orchestrator and 4 issues, the run must
# exit 2, status.json.state must be "circuit_breaker", the 4th issue must
# still be "pending" (never attempted), and the fake inner orchestrator must
# have been invoked exactly 3 times — MAX_CONSECUTIVE_FAILURES (batch-
# orchestrator.sh:224) trips the breaker on the 3rd consecutive failure and
# `break`s the driver loop before a 4th issue is ever started.
#
# Overwrites the copy's implement-issue-orchestrator.sh with a fake that
# unconditionally reports state=error — unlike _install_fake_inner_orchestrator
# above (which always reports completed), this drives every issue through
# process_issue()'s failure arm so consecutive_failures actually climbs.
_install_fake_inner_orchestrator_always_fails() {
	cat > "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh" << 'FAKE_ORCH'
#!/usr/bin/env bash
set -uo pipefail
issue_num=""
status_file=""
while [[ $# -gt 0 ]]; do
	case "$1" in
		--issue) issue_num="$2"; shift 2 ;;
		--status-file) status_file="$2"; shift 2 ;;
		*) shift ;;
	esac
done

if [[ -n "${FAKE_INNER_ORCH_CALL_LOG:-}" ]]; then
	printf '%s\n' "$issue_num" >> "$FAKE_INNER_ORCH_CALL_LOG"
fi

jq -n '{
	state: "error",
	cost_summary: {total_cost_usd: 0}
}' > "$status_file"
FAKE_ORCH
	chmod +x "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh"
}

@test "real batch-orchestrator.sh: circuit breaker trips on the 3rd consecutive failure, exits 2, leaves the 4th issue pending" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_always_fails
	_install_batch_e2e_mocks
	_init_batch_e2e_repo

	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	# No PR is ever created by the always-failing fake, so there is nothing
	# to wait for — but set this anyway, matching the completed-path test,
	# so a future regression that does leave a PR open can't turn this into
	# a real sleep loop.
	export BATCH_WAIT_FOR_MERGE_MAX=0

	run "$BATCH_E2E_ORCH_COPY" --issues "801,802,803,804" --branch main

	[ "$status" -eq 2 ] \
		|| fail "batch-orchestrator.sh exited $status, expected 2 (circuit breaker): $output"

	[[ -f "$FAKE_INNER_ORCH_CALL_LOG" ]] \
		|| fail "the inner orchestrator was never invoked at all"
	local invocation_count
	invocation_count=$(wc -l < "$FAKE_INNER_ORCH_CALL_LOG" | tr -d ' ')
	[ "$invocation_count" -eq 3 ] \
		|| fail "inner orchestrator was invoked $invocation_count time(s), expected exactly 3 (log: $(cat "$FAKE_INNER_ORCH_CALL_LOG"))"

	local status_file="$PWD/status.json"
	[[ -f "$status_file" ]] || fail "no status.json was written"

	run jq -r '.state' "$status_file"
	[ "$output" == "circuit_breaker" ] \
		|| fail "status.json reported state='$output', not 'circuit_breaker'"

	run jq -r '.issues[] | select(.number == "804") | .status' "$status_file"
	[ "$output" == "pending" ] \
		|| fail "issue #804 (the 4th) reported status='$output', expected 'pending' — it must never have been attempted"
}

# =============================================================================
# #949: an API-error halt stops the whole batch, end to end
# =============================================================================

# Fake inner orchestrator whose issue FAKE_HALT_ISSUE (default 901) stops on an
# API-error halt (#1072). Any other issue would complete, so only the batch's
# own halt can keep a later one from running.
_install_fake_inner_orchestrator_api_halt() {
	cat > "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh" << 'FAKE_ORCH'
#!/usr/bin/env bash
set -uo pipefail
issue_num=""
status_file=""
while [[ $# -gt 0 ]]; do
	case "$1" in
		--issue) issue_num="$2"; shift 2 ;;
		--status-file) status_file="$2"; shift 2 ;;
		*) shift ;;
	esac
done

printf '%s\n' "$issue_num" >> "$FAKE_INNER_ORCH_CALL_LOG"

if [[ "$issue_num" != "${FAKE_HALT_ISSUE:-901}" ]]; then
	jq -n '{state: "completed", stages: {pr: {pr_number: 101}},
		cost_summary: {total_cost_usd: 0}}' > "$status_file"
	exit 0
fi

jq -n '{
	state: "error",
	final_state_reason:
		"api_error: Claude API error (status 403) at stage implement-task-1",
	api_error_halt: {stage: "implement-task-1", status: "403",
		detail: "Cloudflare"},
	cost_summary: {total_cost_usd: 0}
}' > "$status_file"
exit 1
FAKE_ORCH
	chmod +x "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh"
}

@test "real batch-orchestrator.sh: an API-error halt exits 2 in state api_error, starts no further issue and counts no failure (#949)" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_api_halt
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export BATCH_WAIT_FOR_MERGE_MAX=0

	run "$BATCH_E2E_ORCH_COPY" --issues "901,902,903" --branch main

	[[ "$status" -eq 2 ]] \
		|| fail "batch exited $status, expected 2: $output"
	[[ "$(< "$FAKE_INNER_ORCH_CALL_LOG")" == "901" ]] \
		|| fail "inner orchestrator calls: $(< "$FAKE_INNER_ORCH_CALL_LOG")"
	jq -e '.state == "api_error"
		and ([.issues[].status] == ["pending", "pending", "pending"])
		and (.issues[0].error | startswith("api_error:"))
		and .progress.failed == 0' status.json > /dev/null \
		|| fail "batch status: $(< status.json)"
	# The startup banner says "Max consecutive failures", so match the
	# capitalised per-failure line only.
	[[ "$output" != *"Consecutive failures:"* ]] \
		|| fail "a failure was counted: $output"
	[[ "$output" == *"status 403 at stage implement-task-1"* ]] \
		|| fail "halt line does not name status and stage: $output"
}

@test "real batch-orchestrator.sh: after an API-error halt --implement-followups starts no follow-up (#949)" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_api_halt
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	# 901 merges and records follow-up 950, so the sweep has work to do by
	# the time 902 halts the batch.
	cat > "$TEST_TMP/batch_e2e_bin/claude" << 'MOCK_CLAUDE'
#!/usr/bin/env bash
echo '{"result":"mocked process-pr","structured_output":{"status":"merged","follow_up_issues":["950"]}}'
MOCK_CLAUDE
	export FAKE_HALT_ISSUE=902
	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export BATCH_WAIT_FOR_MERGE_MAX=0

	run "$BATCH_E2E_ORCH_COPY" --issues "901,902" --branch main \
		--implement-followups

	[[ "$status" -eq 2 ]] \
		|| fail "batch exited $status, expected 2: $output"
	jq -e '.state == "api_error"
		and .issues[0].follow_ups == ["950"]
		and ([.issues[].number] == ["901", "902"])
		and .progress.failed == 0' status.json > /dev/null \
		|| fail "batch status: $(< status.json)"
	[[ "$output" == *"follow-ups not started"* ]] \
		|| fail "no 'follow-ups not started' warning: $output"
	[[ "$(< "$FAKE_INNER_ORCH_CALL_LOG")" == $'901\n902' ]] \
		|| fail "inner orchestrator calls: $(< "$FAKE_INNER_ORCH_CALL_LOG")"
}

@test "real batch-orchestrator.sh: after an API-error halt --enrich-followups dispatches no /enrich-issue (#1271)" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_api_halt
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	# The sweep has a needs-explore issue to find, so only the guard can
	# keep it from being dispatched.
	cat > "$TEST_TMP/batch_e2e_bin/gh" << 'MOCK_GH'
#!/usr/bin/env bash
if [[ "$*" == "issue list --label needs-explore"* ]]; then
	echo '[{"number":950,"createdAt":"9999-01-01T00:00:00Z"}]'
	exit 0
fi
exit 1
MOCK_GH
	cat > "$TEST_TMP/batch_e2e_bin/claude" << 'MOCK_CLAUDE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_CLAUDE_CALL_LOG"
echo '{"result":"mocked","structured_output":{"status":"merged","follow_up_issues":[]}}'
MOCK_CLAUDE
	export FAKE_CLAUDE_CALL_LOG="$TEST_TMP/claude-calls.log"
	: > "$FAKE_CLAUDE_CALL_LOG"
	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export BATCH_WAIT_FOR_MERGE_MAX=0

	run "$BATCH_E2E_ORCH_COPY" --issues "901,902" --branch main \
		--enrich-followups

	[[ "$status" -eq 2 ]] \
		|| fail "batch exited $status, expected 2: $output"
	jq -e '.state == "api_error"' status.json > /dev/null \
		|| fail "batch status: $(< status.json)"
	[[ "$(< "$FAKE_CLAUDE_CALL_LOG")" != *"/enrich-issue"* ]] \
		|| fail "enrich dispatched: $(< "$FAKE_CLAUDE_CALL_LOG")"
	[[ "$output" == *"follow-ups not enriched"* ]] \
		|| fail "no 'follow-ups not enriched' warning: $output"
}

# =============================================================================
# #1270: follow-ups survive a resume after an API-error halt, end to end
# =============================================================================

# Replaces the process-pr mock with one that reports the follow-ups in $1 (a
# JSON array) on its FIRST call only. A mock that repeats them on every call
# would re-record them on resume and mask lost follow-up state.
_install_batch_e2e_claude_first_call_followups() {
	export FAKE_CLAUDE_FOLLOWUPS="$1"
	export FAKE_CLAUDE_CALLED_MARKER="$TEST_TMP/claude-called"
	cat > "$TEST_TMP/batch_e2e_bin/claude" << 'MOCK_CLAUDE'
#!/usr/bin/env bash
follow_ups='[]'
if [[ ! -e "$FAKE_CLAUDE_CALLED_MARKER" ]]; then
	: > "$FAKE_CLAUDE_CALLED_MARKER"
	follow_ups="$FAKE_CLAUDE_FOLLOWUPS"
fi
printf '{"result":"mocked process-pr","structured_output":{"status":"merged","follow_up_issues":%s}}\n' "$follow_ups"
MOCK_CLAUDE
}

@test "real batch-orchestrator.sh: resume implements the follow-up of a parent completed before the halt and keeps the batch start time (#1270)" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_api_halt
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	_install_batch_e2e_claude_first_call_followups '["950"]'
	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export BATCH_WAIT_FOR_MERGE_MAX=0
	export FAKE_HALT_ISSUE=902

	run "$BATCH_E2E_ORCH_COPY" --issues "901,902" --branch main \
		--implement-followups

	[[ "$status" -eq 2 ]] \
		|| fail "run 1 exited $status, expected 2: $output"
	local recorded_start
	recorded_start=$(jq -r '.batch_started_at // empty' status.json)

	# Both runs can start within the same second, so backdate the recorded
	# start: only a run that reuses it can then report this value.
	local first_start="2000-01-01T00:00:00Z"
	jq --arg t "$first_start" '.batch_started_at = $t' status.json \
		> status.json.edit
	mv status.json.edit status.json
	export FAKE_HALT_ISSUE=none

	run "$BATCH_E2E_ORCH_COPY" --issues "901,902" --branch main \
		--implement-followups

	[[ "$status" -eq 0 ]] \
		|| fail "run 2 exited $status, expected 0: $output"
	[[ "$(< "$FAKE_INNER_ORCH_CALL_LOG")" == $'901\n902\n902\n950' ]] \
		|| fail "inner orchestrator calls: $(< "$FAKE_INNER_ORCH_CALL_LOG")"
	[[ -n "$recorded_start" ]] \
		|| fail "run 1 recorded no batch_started_at"
	jq -e --arg t "$first_start" '.batch_started_at == $t
		and .state == "completed"
		and .issues[0].follow_ups == ["950"]
		and ([.issues[] | [.number, .status]] == [["901", "completed"],
			["902", "completed"], ["950", "completed"]])
		and .progress.total == 3
		and .progress.pending == 0' status.json > /dev/null \
		|| fail "batch status: $(< status.json)"
	[[ "$output" == *"no needs-explore issues found since $first_start"* ]] \
		|| fail "enrich sweep did not use the first start time: $output"
}

@test "real batch-orchestrator.sh: resume re-runs a halted follow-up and not one already completed (#1270)" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_api_halt
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	# 940 completes in the sweep before 950 halts it.
	_install_batch_e2e_claude_first_call_followups '["940","950"]'
	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export BATCH_WAIT_FOR_MERGE_MAX=0
	export FAKE_HALT_ISSUE=950

	run "$BATCH_E2E_ORCH_COPY" --issues "901" --branch main \
		--implement-followups

	[[ "$status" -eq 2 ]] \
		|| fail "run 1 exited $status, expected 2: $output"
	[[ "$(< "$FAKE_INNER_ORCH_CALL_LOG")" == $'901\n940\n950' ]] \
		|| fail "run 1 inner calls: $(< "$FAKE_INNER_ORCH_CALL_LOG")"
	export FAKE_HALT_ISSUE=none
	: > "$FAKE_INNER_ORCH_CALL_LOG"

	run "$BATCH_E2E_ORCH_COPY" --issues "901" --branch main \
		--implement-followups

	[[ "$status" -eq 0 ]] \
		|| fail "run 2 exited $status, expected 0: $output"
	[[ "$(< "$FAKE_INNER_ORCH_CALL_LOG")" == "950" ]] \
		|| fail "run 2 inner calls: $(< "$FAKE_INNER_ORCH_CALL_LOG")"
	jq -e '.state == "completed"
		and .issues[0].follow_ups == ["940", "950"]
		and ([.issues[] | [.number, .status]] == [["901", "completed"],
			["940", "completed"], ["950", "completed"]])
		and .progress.total == 3
		and .progress.completed == 3
		and .progress.pending == 0
		and .progress.skipped == 0' status.json > /dev/null \
		|| fail "batch status: $(< status.json)"
}

# #1282: the resume warning, through the real script
@test "real batch-orchestrator.sh: resume without --implement-followups warns about the pending follow-up (#1282)" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_api_halt
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	# 940 completes in the sweep before 950 halts it.
	_install_batch_e2e_claude_first_call_followups '["940","950"]'
	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export BATCH_WAIT_FOR_MERGE_MAX=0
	export FAKE_HALT_ISSUE=950

	run "$BATCH_E2E_ORCH_COPY" --issues "901" --branch main \
		--implement-followups

	[[ "$status" -eq 2 ]] \
		|| fail "run 1 exited $status, expected 2: $output"
	refute grep -q 'WARN: .*--implement-followups' <<< "$output"
	export FAKE_HALT_ISSUE=none
	: > "$FAKE_INNER_ORCH_CALL_LOG"

	run "$BATCH_E2E_ORCH_COPY" --issues "901" --branch main

	[[ "$status" -eq 0 ]] \
		|| fail "run 2 exited $status, expected 0: $output"
	local warnings
	warnings=$(grep 'WARN: .*--implement-followups' <<< "$output") \
		|| fail "run 2 logged no warning: $output"
	# Drop the timestamp so its digits cannot match an issue number.
	warnings=${warnings#*WARN: }
	grep -qw '950' <<< "$warnings" \
		|| fail "warning does not name 950: $warnings"
	refute grep -qw '940' <<< "$warnings"
	[[ ! -s "$FAKE_INNER_ORCH_CALL_LOG" ]] \
		|| fail "run 2 inner calls: $(< "$FAKE_INNER_ORCH_CALL_LOG")"
	jq -e '.state == "completed"
		and ([.issues[] | [.number, .status]] == [["901", "completed"],
			["940", "completed"], ["950", "pending"]])' \
		status.json > /dev/null \
		|| fail "batch status: $(< status.json)"
}

# =============================================================================
# #1279: a re-run parent keeps the follow-ups it recorded earlier
# =============================================================================

@test "real batch-orchestrator.sh: a re-run parent reporting [] keeps follow-up 950 (#1279)" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	# The first process-pr approves and reports 950; later calls report [].
	cat > "$TEST_TMP/batch_e2e_bin/claude" << 'MOCK_CLAUDE'
#!/usr/bin/env bash
if [[ ! -e "$FAKE_CLAUDE_CALLED_MARKER" ]]; then
	: > "$FAKE_CLAUDE_CALLED_MARKER"
	echo '{"result":"mocked","structured_output":{"status":"approved","follow_up_issues":["950"]}}'
	exit 0
fi
echo '{"result":"mocked","structured_output":{"status":"merged","follow_up_issues":[]}}'
MOCK_CLAUDE
	# Decline the scripted merge, so the parent ends failed and is re-run.
	printf '#!/usr/bin/env bash\nexit 1\n' \
		> "$BATCH_E2E_SCRIPTS_COPY/platform/merge-mr.sh"
	chmod +x "$BATCH_E2E_SCRIPTS_COPY/platform/merge-mr.sh"
	export FAKE_CLAUDE_CALLED_MARKER="$TEST_TMP/claude-called"
	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export BATCH_WAIT_FOR_MERGE_MAX=0

	run "$BATCH_E2E_ORCH_COPY" --issues "901" --branch main

	jq -e '.issues[0].status == "failed"
		and .issues[0].follow_ups == ["950"]' status.json > /dev/null \
		|| fail "run 1 (exit $status) batch status: $(< status.json)"
	: > "$FAKE_INNER_ORCH_CALL_LOG"

	run "$BATCH_E2E_ORCH_COPY" --issues "901" --branch main \
		--implement-followups

	[[ "$status" -eq 0 ]] \
		|| fail "run 2 exited $status, expected 0: $output"
	jq -e '.issues[0].follow_ups == ["950"]' status.json > /dev/null \
		|| fail "run 2 lost follow-up 950: $(< status.json)"
	[[ "$(< "$FAKE_INNER_ORCH_CALL_LOG")" == $'901\n950' ]] \
		|| fail "run 2 inner calls: $(< "$FAKE_INNER_ORCH_CALL_LOG")"
	jq -e '[.issues[] | [.number, .status]]
		== [["901", "completed"], ["950", "completed"]]' \
		status.json > /dev/null \
		|| fail "run 2 batch status: $(< status.json)"
}

@test "real batch-orchestrator.sh: approved arm with a completed merge on a re-run reporting [] keeps follow-up 950 (#1367)" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	# Only the first process-pr call reports 950; every other call (any
	# non-process-pr dispatch, or a later process-pr) reports [].
	cat > "$TEST_TMP/batch_e2e_bin/claude" << 'MOCK_CLAUDE'
#!/usr/bin/env bash
is_process_pr=0
for arg in "$@"; do
	[[ "$arg" == */process-pr* ]] && is_process_pr=1
done
if [[ "$is_process_pr" -eq 1 && ! -e "$FAKE_CLAUDE_CALLED_MARKER" ]]; then
	: > "$FAKE_CLAUDE_CALLED_MARKER"
	echo '{"result":"mocked","structured_output":{"status":"approved","follow_up_issues":["950"]}}'
	exit 0
fi
echo '{"result":"mocked","structured_output":{"status":"approved","follow_up_issues":[]}}'
MOCK_CLAUDE
	# The scripted merge is declined until MERGE_OK_MARKER exists, so run 1
	# ends failed and run 2 reaches the approved arm's completed-merge path.
	export MERGE_OK_MARKER="$TEST_TMP/merge-ok"
	printf '#!/usr/bin/env bash\n[[ -e "$MERGE_OK_MARKER" ]]\n' \
		> "$BATCH_E2E_SCRIPTS_COPY/platform/merge-mr.sh"
	chmod +x "$BATCH_E2E_SCRIPTS_COPY/platform/merge-mr.sh"
	export FAKE_CLAUDE_CALLED_MARKER="$TEST_TMP/claude-called"
	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export BATCH_WAIT_FOR_MERGE_MAX=0

	run "$BATCH_E2E_ORCH_COPY" --issues "901" --branch main

	jq -e '.issues[0].status == "failed"
		and .issues[0].follow_ups == ["950"]' status.json > /dev/null \
		|| fail "run 1 (exit $status) batch status: $(< status.json)"

	: > "$MERGE_OK_MARKER"
	run "$BATCH_E2E_ORCH_COPY" --issues "901" --branch main

	jq -e '.issues[0].status == "completed"
		and .issues[0].follow_ups == ["950"]' status.json > /dev/null \
		|| fail "run 2 (exit $status) lost follow-up 950: $(< status.json)"
}

@test "#1367 mock claude: a non-process-pr call neither reports 950 nor consumes the first-dispatch marker" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator
	_install_batch_e2e_mocks
	# Reuse the #1367 mock verbatim, extracted from that test's heredoc.
	awk '/keeps follow-up 950 \(#1367\)/{f=1} f&&/<< .MOCK_CLAUDE.$/{g=1;next} g&&/^MOCK_CLAUDE$/{exit} g' \
		"$BATS_TEST_FILENAME" > "$TEST_TMP/batch_e2e_bin/claude"
	chmod +x "$TEST_TMP/batch_e2e_bin/claude"
	[[ -s "$TEST_TMP/batch_e2e_bin/claude" ]] || fail "mock not extracted"
	export FAKE_CLAUDE_CALLED_MARKER="$TEST_TMP/claude-called"

	run "$TEST_TMP/batch_e2e_bin/claude" -p "/plan 901"
	[[ "$output" != *950* ]] || fail "non-process-pr call reported 950: $output"
	[[ ! -e "$FAKE_CLAUDE_CALLED_MARKER" ]] \
		|| fail "non-process-pr call consumed the marker"

	run "$TEST_TMP/batch_e2e_bin/claude" -p "/process-pr 101 901 main"
	[[ "$output" == *'["950"]'* ]] || fail "first process-pr lost 950: $output"

	run "$TEST_TMP/batch_e2e_bin/claude" -p "/process-pr 101 901 main"
	[[ "$output" == *'"follow_up_issues":[]'* ]] \
		|| fail "second process-pr reported 950: $output"
}

# =============================================================================
# #1280: an already_done parent is terminal for the primary loop
# =============================================================================

# Replaces the copy's implement-issue-orchestrator.sh with a fake that reports
# issue 901 as already_implemented, which process_issue() records as an
# already_done row. Every other issue completes with a PR.
_install_fake_inner_orchestrator_already_implemented() {
	cat > "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh" << 'FAKE_ORCH'
#!/usr/bin/env bash
set -uo pipefail
issue_num=""
status_file=""
while [[ $# -gt 0 ]]; do
	case "$1" in
		--issue) issue_num="$2"; shift 2 ;;
		--status-file) status_file="$2"; shift 2 ;;
		*) shift ;;
	esac
done

printf '%s\n' "$issue_num" >> "$FAKE_INNER_ORCH_CALL_LOG"

if [[ "$issue_num" == "901" ]]; then
	jq -n '{state: "already_implemented",
		cost_summary: {total_cost_usd: 0}}' > "$status_file"
	exit 0
fi

jq -n '{state: "completed", stages: {pr: {pr_number: 101}},
	cost_summary: {total_cost_usd: 0}}' > "$status_file"
FAKE_ORCH
	chmod +x "$BATCH_E2E_SCRIPTS_COPY/implement-issue-orchestrator.sh"
}

@test "real batch-orchestrator.sh: resume does not re-run an already_done parent (#1280)" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_already_implemented
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export BATCH_WAIT_FOR_MERGE_MAX=0

	run "$BATCH_E2E_ORCH_COPY" --issues "901,902" --branch main

	[[ "$status" -eq 0 ]] \
		|| fail "run 1 exited $status, expected 0: $output"
	jq -e '.issues[0].status == "already_done"' status.json > /dev/null \
		|| fail "run 1 batch status: $(< status.json)"
	: > "$FAKE_INNER_ORCH_CALL_LOG"

	run "$BATCH_E2E_ORCH_COPY" --issues "901,902" --branch main

	[[ "$status" -eq 0 ]] \
		|| fail "run 2 exited $status, expected 0: $output"
	[[ -z "$(< "$FAKE_INNER_ORCH_CALL_LOG")" ]] \
		|| fail "run 2 inner calls: $(< "$FAKE_INNER_ORCH_CALL_LOG")"
	[[ "$output" == *"Skipping issue #901 (already resolved: row is already_done)"* ]] \
		|| fail "no skip log for #901: $output"
	jq -e '[.issues[] | [.number, .status]]
			== [["901", "already_done"], ["902", "completed"]]
		and .progress.completed == 2
		and .progress.pending == 0' status.json > /dev/null \
		|| fail "run 2 batch status: $(< status.json)"
}

@test "real batch-orchestrator.sh: resume skips a legacy already_implemented parent and counts it as completed (#1313)" {
	_make_batch_e2e_scripts_copy
	_install_fake_inner_orchestrator_already_implemented
	_install_batch_e2e_mocks
	_init_batch_e2e_repo
	export FAKE_INNER_ORCH_CALL_LOG="$TEST_TMP/inner-orch-calls.log"
	export BATCH_WAIT_FOR_MERGE_MAX=0

	run "$BATCH_E2E_ORCH_COPY" --issues "901,902" --branch main

	[[ "$status" -eq 0 ]] \
		|| fail "run 1 exited $status, expected 0: $output"

	# Seed the legacy row name and force 902 to be re-run, so the batch total
	# can only reach 2 if update_progress counts already_implemented.
	jq '(.issues[] | select(.number == "901") | .status) = "already_implemented"
		| (.issues[] | select(.number == "902") | .status) = "pending"' \
		status.json > status.json.edit
	mv status.json.edit status.json
	: > "$FAKE_INNER_ORCH_CALL_LOG"

	run "$BATCH_E2E_ORCH_COPY" --issues "901,902" --branch main

	[[ "$status" -eq 0 ]] \
		|| fail "run 2 exited $status, expected 0: $output"
	[[ "$(< "$FAKE_INNER_ORCH_CALL_LOG")" == "902" ]] \
		|| fail "run 2 inner calls: $(< "$FAKE_INNER_ORCH_CALL_LOG")"
	[[ "$output" == *"Skipping issue #901 (already resolved: row is already_implemented)"* ]] \
		|| fail "no skip log for #901: $output"
	jq -e '[.issues[] | [.number, .status]]
			== [["901", "already_implemented"], ["902", "completed"]]
		and .progress.completed == 2
		and .progress.pending == 0' status.json > /dev/null \
		|| fail "run 2 batch status: $(< status.json)"
}

# =============================================================================
# #1020: process-pr result with permission_denials produces a WARN
# =============================================================================

source_warn_permission_denials() {
	local func_file="$TEST_TMP/warn_permission_denials.bash"
	_extract_function_body warn_permission_denials \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$func_file"
	grep -q 'warn_permission_denials' "$func_file" 2>/dev/null \
		|| return 1
	# shellcheck disable=SC1090
	source "$func_file"
}

@test "AC3(#1020): a result with permission_denials logs a WARN naming each tool" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	local result_json
	result_json='{"result":"blocked","permission_denials":[{"tool_name":"Bash","tool_input":{"command":"gh pr view 175 --comments"}},{"tool_name":"Read"}]}'

	warn_permission_denials "$result_json" "process-pr" 174

	grep -q 'WARN' "$TEST_TMP/log.out" \
		|| fail "no WARN logged for a result with permission_denials"
	grep -q 'process-pr' "$TEST_TMP/log.out" \
		|| fail "the WARN does not name the stage"
	grep -q 'Bash' "$TEST_TMP/log.out" \
		|| fail "the WARN does not name the denied Bash tool"
	grep -q 'Read' "$TEST_TMP/log.out" \
		|| fail "the WARN does not name the denied Read tool"
}

@test "AC3(#1020): a result with empty permission_denials logs no WARN" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	warn_permission_denials \
		'{"result":"ok","permission_denials":[]}' "process-pr" 174

	[[ ! -s "$TEST_TMP/log.out" ]] \
		|| fail "WARN logged without denials: $(cat "$TEST_TMP/log.out")"
}

@test "AC3(#1020): a result without permission_denials, or non-JSON, logs no WARN" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	warn_permission_denials '{"result":"ok"}' "process-pr" 174
	warn_permission_denials 'not json at all' "process-pr" 174
	warn_permission_denials '' "process-pr" 174

	[[ ! -s "$TEST_TMP/log.out" ]] \
		|| fail "WARN logged without denials: $(cat "$TEST_TMP/log.out")"
}

@test "#1097: a denied Bash command is logged by its first line only" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	local result_json
	result_json=$(jq -nc '{permission_denials:[{tool_name:"Bash",tool_input:{command:"FOO=$(date)\nsecond-line-secret"}}]}')

	warn_permission_denials "$result_json" "process-pr" 174

	grep -q 'WARN: .*denied Bash command: FOO=\$(date)' "$TEST_TMP/log.out" \
		|| fail "first line of denied command not logged: $(cat "$TEST_TMP/log.out")"
	! grep -q 'second-line-secret' "$TEST_TMP/log.out" \
		|| fail "later lines of the command leaked into the log"
	! grep -q 'ERROR' "$TEST_TMP/log.out" \
		|| fail "non-issue-creation denial logged at ERROR"
}

@test "#1097: a denied issue-creation call is logged at ERROR" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	local result_json
	result_json=$(jq -nc '{permission_denials:[{tool_name:"Bash",tool_input:{command:"VAR=\"$(pipeline-core-platform-dir)\"/create-issue.sh --title x\nmore"}}]}')

	warn_permission_denials "$result_json" "process-pr" 174

	grep -q 'ERROR: .*issue-creation denied: Bash: .*create-issue.sh' \
		"$TEST_TMP/log.out" \
		|| fail "issue-creation denial not logged at ERROR: $(cat "$TEST_TMP/log.out")"
}

@test "#1111: a denial for a non-Bash tool gets a line naming the tool" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	local result_json
	result_json=$(jq -nc '{permission_denials:[{tool_name:"Edit",tool_input:{file_path:"/x"}}]}')

	warn_permission_denials "$result_json" "process-pr" 174

	grep -qE 'WARN: .*process-pr denied Edit$' "$TEST_TMP/log.out" \
		|| fail "no per-denial line for Edit: $(cat "$TEST_TMP/log.out")"
}

@test "#1111: one Bash and one Edit denial yield exactly two per-denial lines" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	local result_json
	result_json=$(jq -nc '{permission_denials:[{tool_name:"Bash",tool_input:{command:"FOO=$(date)"}},{tool_name:"Edit",tool_input:{file_path:"/x"}}]}')

	warn_permission_denials "$result_json" "process-pr" 174

	[[ "$(grep -c 'process-pr denied ' "$TEST_TMP/log.out")" == "2" ]] \
		|| fail "expected exactly 2 per-denial lines: $(cat "$TEST_TMP/log.out")"
}

@test "#1111: a creation denial logs one ERROR line and no per-denial WARN line" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	local result_json
	result_json=$(jq -nc '{permission_denials:[{tool_name:"Bash",tool_input:{command:"create-issue.sh --title x"}}]}')

	warn_permission_denials "$result_json" "process-pr" 174

	[[ "$(grep -c 'issue-creation denied' "$TEST_TMP/log.out")" == "1" ]] \
		|| fail "expected one ERROR line: $(cat "$TEST_TMP/log.out")"
	[[ "$(grep -c 'process-pr denied ' "$TEST_TMP/log.out")" == "0" ]] \
		|| fail "WARN line alongside ERROR: $(cat "$TEST_TMP/log.out")"
}

@test "#1111: a carriage return or tab in the command is stripped and yields one log line" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	local result_json
	result_json=$(jq -nc '{permission_denials:[{tool_name:"Bash",tool_input:{command:"\t\tfoo\rbar baz"}}]}')

	warn_permission_denials "$result_json" "process-pr" 174

	[[ "$(grep -c 'process-pr denied ' "$TEST_TMP/log.out")" == "1" ]] \
		|| fail "expected exactly 1 per-denial line: $(cat "$TEST_TMP/log.out")"
	! grep -q $'\r' "$TEST_TMP/log.out" \
		|| fail "carriage return leaked into log"
	grep -q 'denied Bash command: .*foo bar baz' "$TEST_TMP/log.out" \
		|| fail "command not logged: $(cat "$TEST_TMP/log.out")"
}

@test "#1111: the logged first line is cut to 160 characters" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	local long result_json
	long=$(printf 'a%.0s' {1..400})
	result_json=$(jq -nc --arg c "$long" '{permission_denials:[{tool_name:"Bash",tool_input:{command:$c}}]}')

	warn_permission_denials "$result_json" "process-pr" 174

	grep -q "denied Bash command: $(printf 'a%.0s' {1..160})\$" \
		"$TEST_TMP/log.out" \
		|| fail "line not cut to 160: $(cat "$TEST_TMP/log.out")"
}

@test "#1111: an issue-creation call on a later line is logged at ERROR" {
	source_warn_permission_denials \
		|| skip "warn_permission_denials() not yet present"
	_capture_log

	local result_json
	result_json=$(jq -nc '{permission_denials:[{tool_name:"Bash",tool_input:{command:"cd /tmp\ncreate-followup-issue.sh --title x"}}]}')

	warn_permission_denials "$result_json" "process-pr" 174

	grep -q 'ERROR: .*issue-creation denied: Bash: cd /tmp' \
		"$TEST_TMP/log.out" \
		|| fail "later-line creation not logged at ERROR: $(cat "$TEST_TMP/log.out")"
}

@test "AC3(#1020): process_issue wires warn_permission_denials to process-pr result" {
	local body
	body=$(_extract_function_body process_issue "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" =~ (^|$'\n')[[:space:]]*warn_permission_denials[[:space:]]+\"\$proc_last_json\"[[:space:]]+\"process-pr\"[[:space:]]+\"\$issue_num\" ]]
}

# =============================================================================
# ISSUE #1017: every terminal state is dispatched explicitly; unknown fails closed
# =============================================================================
#
# These tests execute the REAL state-dispatch + PR-recovery block extracted
# from process_issue (not a replica), so reverting the dispatch additions in
# batch-orchestrator.sh makes them fail.

# The 11 terminal states set_final_state writes that the dispatch once did not name.
_I1017_STATES=(
	convergence_failure_quality
	max_iterations_test
	max_iterations_validation_fix
	test_convergence_soft_exit
	test_failed_without_failures
	test_fix_commit_guard
	test_oscillation_soft_exit
	test_runner_not_started
	wall_timeout_pr_review
	wall_timeout_quality
	wall_timeout_test
)

# _run_state_dispatch <state> <pr_number|""> [current_stage] [reason] [halt_json]
# Runs the real case/recovery block against a synthetic status file and sets
# d_status, d_error, d_pr in the caller. log/log_warn/log_error output is
# captured to $d_log_file (truncated per call) for message assertions.
_run_state_dispatch() {
	local state="$1" pr="$2" stage="${3:-pr_review}" reason="${4:-}"
	local halt="${5:-}"
	d_log_file="$TEST_TMP/dispatch-log.txt"
	: > "$d_log_file"
	local issue_status_file="$TEST_TMP/dispatch-status.json"
	# stage "__absent__" omits current_stage from the status file entirely.
	if [[ -n "$pr" ]]; then
		jq -n --arg s "$state" --argjson pr "$pr" --arg cs "$stage" --arg r "$reason" \
			'{state: $s, current_stage: $cs, stages: {pr: {pr_number: $pr}}}
			 | if $cs == "__absent__" then del(.current_stage) else . end
			 | if $r != "" then .final_state_reason = $r else . end' \
			> "$issue_status_file"
	else
		jq -n --arg s "$state" --arg cs "$stage" --arg r "$reason" \
			'{state: $s, current_stage: $cs, stages: {}}
			 | if $r != "" then .final_state_reason = $r else . end' \
			> "$issue_status_file"
	fi
	# A non-empty halt_json is written as .api_error_halt (#1072).
	if [[ -n "$halt" ]]; then
		jq --argjson h "$halt" '.api_error_halt = $h' \
			"$issue_status_file" > "$issue_status_file.tmp" || return 1
		mv "$issue_status_file.tmp" "$issue_status_file"
	fi

	local block="$TEST_TMP/dispatch-block.sh"
	awk '
		/# Map script states to expected values/ { cap = 1 }
		cap && /^    else$/ { exit }
		cap { print }
	' "$BATCH_ORCHESTRATOR_SCRIPT" > "$block"
	[[ -s "$block" ]] || { echo "dispatch block not found" >&2; return 1; }

	local out
	out=$(
		log() { printf '%s\n' "$*" >> "$d_log_file"; }
		log_warn() { printf '%s\n' "$*" >> "$d_log_file"; }
		log_error() { printf '%s\n' "$*" >> "$d_log_file"; }
		eval "$(_extract_function_body pr_recovery_allowed "$BATCH_ORCHESTRATOR_SCRIPT")"
		issue_num=1017
		runner() {
			local impl_status="error" pr_number="" impl_error="" state
			local allow_pr_recovery=true
			state=$(jq -r '.state' "$issue_status_file")
			# shellcheck disable=SC1090
			source "$block"
			printf '%s|%s|%s\n' "$impl_status" "$impl_error" "$pr_number"
		}
		runner
	) || return 1
	# '|' is non-whitespace, so empty fields are preserved (a tab would collapse them).
	IFS='|' read -r d_status d_error d_pr <<<"$out"
}

@test "i1017: each of the 11 newly handled states is a non-success outcome with a PR present" {
	local s
	for s in "${_I1017_STATES[@]}"; do
		_run_state_dispatch "$s" 4242
		[[ "$d_status" != "success" ]] || { echo "state $s reported success" >&2; return 1; }
	done
}

@test "i1017: each of the 11 states is non-success without a PR too" {
	local s
	for s in "${_I1017_STATES[@]}"; do
		_run_state_dispatch "$s" ""
		[[ "$d_status" != "success" ]] || { echo "state $s reported success" >&2; return 1; }
	done
}

@test "i1017: each of the 11 states has a non-empty impl_error naming the state" {
	local s
	for s in "${_I1017_STATES[@]}"; do
		_run_state_dispatch "$s" 4242
		[[ -n "$d_error" ]] || { echo "state $s: empty impl_error" >&2; return 1; }
		[[ "$d_error" == *"$s"* ]] || { echo "state $s: impl_error '$d_error' omits state" >&2; return 1; }
	done
}

@test "i1017: none of the 11 states reaches the unknown-state arm" {
	local s
	for s in "${_I1017_STATES[@]}"; do
		# No PR: recovery cannot blank impl_error, so the arm taken is observable.
		_run_state_dispatch "$s" ""
		[[ "$d_error" != *"Unknown state"* ]] || { echo "state $s hit *) arm" >&2; return 1; }
	done
}

@test "i1017: wall_timeout_quality with a PR is not reported as success (AC2)" {
	_run_state_dispatch "wall_timeout_quality" 4242 "quality_loop"
	[[ "$d_status" != "success" ]]
	[[ -n "$d_error" ]]
}

@test "i1017: an unknown future state with a PR fails closed, not success (AC3)" {
	_run_state_dispatch "some_future_state" 4242 "pr_review"
	[[ "$d_status" != "success" ]]
	[[ "$d_error" == *"some_future_state"* ]]
}

@test "i1017: an unknown future state without a PR fails closed" {
	_run_state_dispatch "some_future_state" ""
	[[ "$d_status" != "success" ]]
	[[ "$d_error" == *"some_future_state"* ]]
}

@test "i1017: unknown state is not recovered even at every recoverable stage" {
	local stage
	for stage in pr_review run_tests quality_loop unknown; do
		_run_state_dispatch "some_future_state" 99 "$stage"
		[[ "$d_status" != "success" ]] || { echo "recovered at $stage" >&2; return 1; }
	done
}

@test "i1017: completed still maps to success with its PR number (AC5)" {
	_run_state_dispatch "completed" 77
	[[ "$d_status" == "success" ]]
	[[ "$d_pr" == "77" ]]
}

@test "i1017: already_implemented is unchanged (AC5)" {
	_run_state_dispatch "already_implemented" ""
	[[ "$d_status" == "already_implemented" ]]
}

@test "i1017: merge_blocked and completed_partial still map to merge_blocked (AC5)" {
	local s
	for s in merge_blocked completed_partial; do
		_run_state_dispatch "$s" 55
		[[ "$d_status" == "merge_blocked" ]] || { echo "$s -> $d_status" >&2; return 1; }
		[[ "$d_pr" == "55" ]]
	done
}

@test "i1017: budget_exceeded is unchanged and not recovered (AC5)" {
	_run_state_dispatch "budget_exceeded" 55
	[[ "$d_status" == "budget_exceeded" ]]
}

@test "i1017: plain error with a recoverable-stage PR still recovers (pre-existing behaviour kept)" {
	_run_state_dispatch "error" 42 "pr_review"
	[[ "$d_status" == "success" ]]
	[[ "$d_pr" == "42" ]]
}

# =============================================================================
# Issue #949: an API-error halt leaves the issue pending, not failed
# =============================================================================

_I949_HALT='{"stage":"implement-task-1","status":"403","detail":"Cloudflare"}'
_I949_REASON='api_error: Claude API error (status 403) at stage implement-task-1'

# _run_outcome_arm
# Feeds the d_status/d_error/d_pr left by _run_state_dispatch into the real
# non-success arm of process_issue, writing a real batch status file. Sets
# o_rc, o_terminal, o_status_file and o_log_file (every log/log_warn/log_error
# message) in the caller. STUB_MERGED_PR=<n> makes the stubbed
# check_issue_pr_merged report merged PR <n> (default: no merged PR).
_run_outcome_arm() {
	o_status_file="$TEST_TMP/batch-status.json"
	jq -n '{issues: [{number: "1017", status: "in_progress"}],
		progress: {}, cost_summary: {}}' > "$o_status_file"
	o_log_file="$TEST_TMP/outcome-log.txt"
	: > "$o_log_file"

	local block="$TEST_TMP/outcome-block.sh"
	awk '
		/^    if \[\[ "\$impl_status" != "success" \]\]; then$/ { cap = 1 }
		cap { print }
		cap && /^    fi$/ { exit }
	' "$BATCH_ORCHESTRATOR_SCRIPT" > "$block"
	[[ -s "$block" ]] || { echo "outcome block not found" >&2; return 1; }

	local out
	out=$(
		log() { printf '%s\n' "$*" >> "$o_log_file"; }
		log_warn() { printf '%s\n' "$*" >> "$o_log_file"; }
		log_error() { printf '%s\n' "$*" >> "$o_log_file"; }
		git() { :; }
		check_issue_pr_merged() {
			_RECONCILE_PR="${STUB_MERGED_PR:-}"
			[[ -n "$_RECONCILE_PR" ]] || return 1
			_RECONCILE_REASON="PR #$_RECONCILE_PR already merged"
		}
		eval "$(_extract_function_body update_issue_field \
			"$BATCH_ORCHESTRATOR_SCRIPT")"
		eval "$(_extract_function_body update_progress \
			"$BATCH_ORCHESTRATOR_SCRIPT")"
		load_terminal_status_def
		STATUS_FILE="$o_status_file"
		BRANCH=main
		issue_num=1017
		impl_status="$d_status" impl_error="$d_error" pr_number="$d_pr"
		_TERMINAL_STATUS=""
		runner() {
			# shellcheck disable=SC1090
			source "$block"
		}
		rc=0
		runner || rc=$?
		printf '%s|%s\n' "$rc" "$_TERMINAL_STATUS"
	) || return 1
	IFS='|' read -r o_rc o_terminal <<<"$out"
}

@test "i949: state error with api_error_halt yields terminal status api_error" {
	_run_state_dispatch "error" "" "implement" "$_I949_REASON" "$_I949_HALT"
	[[ "$d_status" == "api_error" ]] || fail "dispatch status: $d_status"

	_run_outcome_arm
	[[ "$o_terminal" == "api_error" ]] || fail "terminal: $o_terminal"
	[[ "$o_rc" == "0" ]] || fail "rc $o_rc would count as a failure"
}

@test "i949: an API-error halt leaves the issue pending with the reason" {
	_run_state_dispatch "error" "" "implement" "$_I949_REASON" "$_I949_HALT"
	_run_outcome_arm

	jq -e --arg r "$_I949_REASON" \
		'.issues[0].status == "pending"
		 and (.issues[0].error | startswith($r))
		 and .progress.pending == 1
		 and .progress.failed == 0' "$o_status_file" >/dev/null \
		|| fail "batch status: $(cat "$o_status_file")"
}

@test "i949: an API-error halt with a PR is not recovered as success" {
	_run_state_dispatch "error" 99 "pr_review" "$_I949_REASON" "$_I949_HALT"
	[[ "$d_status" == "api_error" ]] || fail "dispatch status: $d_status"
	[[ "$(< "$d_log_file")" != *"recovering as success"* ]] \
		|| fail "halted run was recovered: $(< "$d_log_file")"
}

@test "i949: an API-error halt is logged as stopped, not failed (#1273)" {
	_run_state_dispatch "error" "" "implement" "$_I949_REASON" "$_I949_HALT"
	_run_outcome_arm

	local logged
	logged=$(< "$o_log_file")
	[[ "$logged" == *"Issue #1017: stopped by a Claude API error"* ]] \
		|| fail "no API-error wording: $logged"
	[[ "$logged" == *"$_I949_REASON"* ]] || fail "reason not logged: $logged"
	[[ "$logged" != *"implement-issue failed for"* ]] \
		|| fail "halt logged as a failure: $logged"
}

@test "i949: an API-error halt whose PR already merged is completed (#1272)" {
	_run_state_dispatch "error" 99 "pr_review" "$_I949_REASON" "$_I949_HALT"
	[[ "$d_status" == "api_error" ]] || fail "dispatch status: $d_status"

	# The error dispatch arm never reads a PR number, so set the dispatched
	# one here. The merged PR differs from it, so only the reconciled number
	# satisfies the assertion (#1288).
	d_pr=99
	STUB_MERGED_PR=77 _run_outcome_arm
	[[ "$o_rc" == "0" ]] || fail "rc: $o_rc"
	[[ -z "$o_terminal" ]] || fail "terminal: $o_terminal"
	jq -e '.issues[0].status == "completed" and .issues[0].pr == 77' \
		"$o_status_file" >/dev/null \
		|| fail "batch status: $(cat "$o_status_file")"
}

@test "i949: a reconciled API-error halt also logs the API-error reason (#1286)" {
	_run_state_dispatch "error" 99 "pr_review" "$_I949_REASON" "$_I949_HALT"
	[[ "$d_status" == "api_error" ]] || fail "dispatch status: $d_status"

	STUB_MERGED_PR=77 _run_outcome_arm

	local logged
	logged=$(< "$o_log_file")
	[[ "$logged" == *"reported failure reconciled — PR #77 already merged"* ]] \
		|| fail "no reconcile line: $logged"
	[[ "$logged" == *"$_I949_REASON"* ]] || fail "reason not logged: $logged"
}

@test "i949: a reconciled plain failure logs no API-error line (#1286)" {
	_run_state_dispatch "error" "" "implement" "tests failed"
	[[ "$d_status" == "error" ]] || fail "dispatch status: $d_status"

	STUB_MERGED_PR=77 _run_outcome_arm

	local logged
	logged=$(< "$o_log_file")
	[[ "$logged" == *"reported failure reconciled — PR #77 already merged"* ]] \
		|| fail "no reconcile line: $logged"
	[[ "$logged" != *"API error"* ]] || fail "API-error line: $logged"
}

@test "i949: state error without api_error_halt is still a plain failure" {
	# The reason text alone must not trigger the halt path.
	_run_state_dispatch "error" "" "implement" "$_I949_REASON"
	[[ "$d_status" == "error" ]] || fail "dispatch status: $d_status"

	_run_outcome_arm
	[[ "$o_rc" == "1" ]] || fail "rc $o_rc would not count as a failure"
	[[ -z "$o_terminal" ]] || fail "terminal: $o_terminal"
	[[ "$(< "$o_log_file")" == *"implement-issue failed for #1017"* ]] \
		|| fail "no failure line: $(< "$o_log_file")"
	jq -e '.issues[0].status == "failed" and .progress.failed == 1
		and .progress.pending == 0' "$o_status_file" >/dev/null \
		|| fail "batch status: $(cat "$o_status_file")"
}

# =============================================================================
# Issue #1016: set_final_state persists a reason; the batch prefers it
# =============================================================================
#
# These tests run the REAL set_final_state (extracted from the orchestrator)
# and the REAL dispatch block (extracted from process_issue), so removing the
# reason argument / the batch preference makes them fail.

_source_set_final_state() {
	local out="$TEST_TMP/final_state_fns.bash" fn
	: > "$out"
	for fn in _status_lock_acquire _status_lock_release status_json_write \
		set_final_state; do
		_extract_function_body "$fn" "$ORCHESTRATOR_SCRIPT" >> "$out"
		printf '\n' >> "$out"
	done
	log() { :; }; log_warn() { :; }; log_error() { :; }
	emit_event() { :; }; sync_status_to_log() { :; }
	# shellcheck disable=SC1090
	source "$out"
}

@test "i1016: set_final_state error with a reason persists .final_state_reason and state" {
	_source_set_final_state
	jq -n '{state:"running", current_stage:"implement"}' > "$STATUS_FILE"
	set_final_state "error" "Failed to fetch issue #7 body"
	[[ "$(jq -r '.state' "$STATUS_FILE")" == "error" ]]
	[[ "$(jq -r '.final_state_reason' "$STATUS_FILE")" == "Failed to fetch issue #7 body" ]]
}

@test "i1016: set_final_state with no reason does not error under set -u" {
	_source_set_final_state
	jq -n '{state:"running", current_stage:"implement"}' > "$STATUS_FILE"
	set -u
	run set_final_state "completed"
	set +u
	[[ "$status" -eq 0 ]]
	[[ "$(jq -r '.state' "$STATUS_FILE")" == "completed" ]]
	[[ "$(jq -r '.final_state_reason // "absent"' "$STATUS_FILE")" == "absent" ]]
}

@test "i1016: a reason with a double quote and a newline round-trips intact" {
	_source_set_final_state
	jq -n '{state:"running", current_stage:"implement"}' > "$STATUS_FILE"
	local reason=$'bad "quoted" cause\nsecond line'
	set_final_state "error" "$reason"
	[[ "$(jq -r '.final_state_reason' "$STATUS_FILE")" == "$reason" ]]
}

@test "i1016: batch impl_error uses the persisted reason when present" {
	_run_state_dispatch "error" "" "implement" "Failed to fetch issue #7 body"
	[[ "$d_error" == *"Failed to fetch issue #7 body"* ]]
	[[ "$d_error" != *"Script exited with state: error"* ]]
}

@test "i1016: batch impl_error keeps the generic fallback when no reason is persisted" {
	_run_state_dispatch "error" "" "implement"
	[[ "$d_error" == "Script exited with state: error" ]]
}

# =============================================================================
# mark_interrupted_if_active — signal handling state (#1067)
# =============================================================================

source_mark_interrupted() {
	local func_file="$TEST_TMP/mark_interrupted.bash"
	_extract_function_body mark_interrupted_if_active \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$func_file"
	_extract_function_body set_state "$BATCH_ORCHESTRATOR_SCRIPT" \
		>> "$func_file"
	grep -q 'mark_interrupted_if_active' "$func_file" || return 1
	# shellcheck disable=SC1090
	source "$func_file"
	LOCK_FILE="$TEST_TMP/batch.lock"
}

@test "mark_interrupted_if_active sets interrupted when lock held and running" {
	source_mark_interrupted || fail "helper missing"
	printf '{"state":"running"}\n' > "$STATUS_FILE"
	printf '%s\n' "$$" > "$LOCK_FILE"

	mark_interrupted_if_active

	[[ "$(jq -r .state "$STATUS_FILE")" == "interrupted" ]]
}

@test "mark_interrupted_if_active sets interrupted when parked on a PR" {
	source_mark_interrupted || fail "helper missing"
	printf '{"state":"paused_on_pr","paused_on_pr":"7"}\n' > "$STATUS_FILE"
	printf '%s\n' "$$" > "$LOCK_FILE"

	mark_interrupted_if_active

	[[ "$(jq -r .state "$STATUS_FILE")" == "interrupted" ]]
	[[ "$(jq -r .paused_on_pr "$STATUS_FILE")" == "7" ]]
}

@test "mark_interrupted_if_active leaves a terminal state untouched" {
	source_mark_interrupted || fail "helper missing"
	printf '{"state":"completed"}\n' > "$STATUS_FILE"
	printf '%s\n' "$$" > "$LOCK_FILE"

	run mark_interrupted_if_active

	[[ "$status" -ne 0 ]]
	[[ "$(jq -r .state "$STATUS_FILE")" == "completed" ]]
}

@test "mark_interrupted_if_active ignores a lock held by another batch" {
	source_mark_interrupted || fail "helper missing"
	printf '{"state":"running"}\n' > "$STATUS_FILE"
	printf '%s\n' "999999" > "$LOCK_FILE"

	run mark_interrupted_if_active

	[[ "$status" -ne 0 ]]
	[[ "$(jq -r .state "$STATUS_FILE")" == "running" ]]
}

@test "mark_interrupted_if_active is a no-op without a lock file" {
	source_mark_interrupted || fail "helper missing"
	printf '{"state":"running"}\n' > "$STATUS_FILE"

	run mark_interrupted_if_active

	[[ "$status" -ne 0 ]]
	[[ "$(jq -r .state "$STATUS_FILE")" == "running" ]]
}

@test "TERM trap calls mark_interrupted_if_active before cleanup" {
	grep -qE "^trap 'mark_interrupted_if_active; cleanup; exit 143' TERM" \
		"$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "mark_interrupted_if_active exit mode rewrites running" {
	source_mark_interrupted || fail "helper missing"
	printf '{"state":"running"}\n' > "$STATUS_FILE"
	printf '%s\n' "$$" > "$LOCK_FILE"

	mark_interrupted_if_active exit

	[[ "$(jq -r .state "$STATUS_FILE")" == "interrupted" ]]
}

@test "mark_interrupted_if_active exit mode keeps paused_on_pr" {
	source_mark_interrupted || fail "helper missing"
	printf '{"state":"paused_on_pr"}\n' > "$STATUS_FILE"
	printf '%s\n' "$$" > "$LOCK_FILE"

	run mark_interrupted_if_active exit

	[[ "$status" -ne 0 ]]
	[[ "$(jq -r .state "$STATUS_FILE")" == "paused_on_pr" ]]
}

@test "EXIT trap marks interrupted before cleanup releases the lock" {
	grep -qE "^trap 'mark_interrupted_if_active exit; cleanup' EXIT" \
		"$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "cleanup clears the per-issue group id so it is signalled once" {
	local body
	body=$(_extract_function_body cleanup "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'ACTIVE_ORCH_PGID=""'* ]]
	[[ "$body" == *'kill -- -"$pgid"'* ]]
}

# =============================================================================
# Real batch + stub per-issue script: SIGTERM end state (#1067)
# =============================================================================

@test "real batch: SIGTERM leaves state interrupted, lock gone, stub signalled once" {
	local scripts_copy
	setup_batch_scripts_copy

	local mock_bin="$TEST_TMP/mockbin"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'MOCKGH'
#!/usr/bin/env bash
if [[ "$1 $2" == "issue view" ]]; then
	if [[ "$*" == *"body,labels"* ]]; then
		printf '%s\n' '{"body":"## Implementation Tasks\n\n- [ ] `[default]` do the thing — `.claude/scripts/x.sh`\n\n## Acceptance Criteria\n\n- it works","labels":[]}'
	else
		echo "OPEN"
	fi
fi
exit 0
MOCKGH
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"

	# Stub per-issue script: announce readiness, count each TERM it gets.
	# After a TERM it lingers ~1s before exiting, so a second TERM sent
	# during that window is caught and counted by the re-entered trap.
	cat > "$scripts_copy/implement-issue-orchestrator.sh" << 'STUB'
#!/usr/bin/env bash
: > "$STUB_DIR/terms"
trap 'printf "x\n" >> "$STUB_DIR/terms"; sleep 1; exit 143' TERM
: > "$STUB_DIR/ready"
while :; do
	sleep 0.1
done
STUB
	chmod +x "$scripts_copy/implement-issue-orchestrator.sh"
	export STUB_DIR="$TEST_TMP/stub"
	mkdir -p "$STUB_DIR"

	cd "$TEST_TMP" || fail "cd failed"
	git init -q . 2>/dev/null
	"$scripts_copy/batch-orchestrator.sh" --issues 999999 --branch test \
		> "$TEST_TMP/batch.out" 2>&1 &
	local batch_pid=$!

	local i
	for i in {1..300}; do
		[[ -f "$STUB_DIR/ready" ]] && break
		sleep 0.1
	done
	[[ -f "$STUB_DIR/ready" ]] || fail "stub never started: $(cat "$TEST_TMP/batch.out")"
	[[ -f logs/.batch-orchestrator.lock ]] || fail "lock not held while running"

	kill -TERM "$batch_pid"
	local batch_exit=0
	wait "$batch_pid" || batch_exit=$?
	sleep 1.5

	[[ "$batch_exit" -eq 143 ]]
	[[ "$(jq -r .state status.json)" == "interrupted" ]]
	[[ ! -e logs/.batch-orchestrator.lock ]]
	[[ "$(wc -l < "$STUB_DIR/terms" | tr -d ' ')" -eq 1 ]]
}

# =============================================================================
# Lock taken over mid-run: ownership check must refuse (#1067, #1092)
# =============================================================================

@test "real batch: lock taken over by live foreign pid, SIGTERM leaves state running and lock in place" {
	local scripts_copy
	setup_batch_scripts_copy

	local mock_bin="$TEST_TMP/mockbin"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/gh" << 'MOCKGH'
#!/usr/bin/env bash
if [[ "$1 $2" == "issue view" ]]; then
	if [[ "$*" == *"body,labels"* ]]; then
		printf '%s\n' '{"body":"## Implementation Tasks\n\n- [ ] `[default]` do the thing — `.claude/scripts/x.sh`\n\n## Acceptance Criteria\n\n- it works","labels":[]}'
	else
		echo "OPEN"
	fi
fi
exit 0
MOCKGH
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"

	cat > "$scripts_copy/implement-issue-orchestrator.sh" << 'STUB'
#!/usr/bin/env bash
trap 'exit 143' TERM
: > "$STUB_DIR/ready"
while :; do
	sleep 0.1
done
STUB
	chmod +x "$scripts_copy/implement-issue-orchestrator.sh"
	export STUB_DIR="$TEST_TMP/stub"
	mkdir -p "$STUB_DIR"

	cd "$TEST_TMP" || fail "cd failed"
	git init -q . 2>/dev/null
	"$scripts_copy/batch-orchestrator.sh" --issues 999999 --branch test \
		> "$TEST_TMP/batch.out" 2>&1 &
	local batch_pid=$!

	local i
	for i in {1..300}; do
		[[ -f "$STUB_DIR/ready" ]] && break
		sleep 0.1
	done
	[[ -f "$STUB_DIR/ready" ]] || fail "stub never started: $(cat "$TEST_TMP/batch.out")"
	[[ "$(cat logs/.batch-orchestrator.lock)" == "$batch_pid" ]] \
		|| fail "batch does not hold the lock while running"
	for i in {1..50}; do
		[[ "$(jq -r .state status.json 2>/dev/null)" == "running" ]] && break
		sleep 0.1
	done
	[[ "$(jq -r .state status.json)" == "running" ]] \
		|| fail "state never became running"

	# The lock changes hands to a live foreign process mid-run.
	sleep 60 &
	local holder_pid=$!
	printf '%s\n' "$holder_pid" > logs/.batch-orchestrator.lock

	kill -TERM "$batch_pid"
	local batch_exit=0
	wait "$batch_pid" || batch_exit=$?
	local lock_after
	lock_after=$(cat logs/.batch-orchestrator.lock 2>/dev/null)
	kill "$holder_pid" 2>/dev/null

	[[ "$batch_exit" -eq 143 ]]
	[[ "$(jq -r .state status.json)" == "running" ]]
	[[ "$lock_after" == "$holder_pid" ]]
}

# =============================================================================
# Lock-refused batch changes no state (#1067)
# =============================================================================

@test "real batch: lock refused leaves status.json and lock untouched" {
	local scripts_copy
	setup_batch_scripts_copy

	cd "$TEST_TMP" || fail "cd failed"
	git init -q . 2>/dev/null
	mkdir -p logs

	# A live foreign holder owns the lock; status.json says running.
	sleep 60 &
	local holder_pid=$!
	printf '%s\n' "$holder_pid" > logs/.batch-orchestrator.lock
	printf '%s\n' '{"state":"running","issues":[]}' > status.json
	local status_before lock_before
	status_before=$(cat status.json)
	lock_before=$(cat logs/.batch-orchestrator.lock)

	run "$scripts_copy/batch-orchestrator.sh" --issues 999999 --branch test
	kill "$holder_pid" 2>/dev/null

	[[ "$status" -eq 3 ]]
	[[ "$output" == *"Another batch is running"* ]]
	[[ "$(cat status.json)" == "$status_before" ]]
	[[ "$(jq -r .state status.json)" != "interrupted" ]]
	[[ "$(cat logs/.batch-orchestrator.lock)" == "$lock_before" ]]
}

@test "handle-issues skill Step 0 names interrupted as a resumable state" {
	local skill="$BATS_TEST_DIRNAME/../../../plugins/pipeline-core/skills/handle-issues/SKILL.md"
	[[ -f "$skill" ]]
	grep -q '"\$STATE" == "interrupted"' "$skill"
}

@test "handle-issues skill monitor terminal-state sentence names every terminal state" {
	local skill="$BATS_TEST_DIRNAME/../../../plugins/pipeline-core/skills/handle-issues/SKILL.md"
	[[ -f "$skill" ]]
	local sentence state
	sentence="$(grep -A3 'If `STATE` is \*\*not\*\*' "$skill" | tr '\n' ' ')"
	for state in completed completed_with_errors completed_with_skips circuit_breaker \
		budget_exceeded halted_on_manual_merge interrupted api_error; do
		[[ "$sentence" == *"\`$state\`"* ]]
		grep -q "^| \`$state\` | yes" "$skill"
	done
	grep -q '^| `paused_on_pr` | no |' "$skill"
	grep -q '`interrupted` is terminal' "$skill"
}

@test "handle-issues skill lists every terminal set_state value from batch-orchestrator.sh" {
	local skill="$BATS_TEST_DIRNAME/../../../plugins/pipeline-core/skills/handle-issues/SKILL.md"
	local script="$BATS_TEST_DIRNAME/../batch-orchestrator.sh"
	[[ -f "$skill" && -f "$script" ]]
	local sentence state states n=0
	sentence="$(grep -A3 'If `STATE` is \*\*not\*\*' "$skill" | tr '\n' ' ')"
	states="$(grep -oE '^[[:space:]]*set_state "[a-z_]+"' "$script" | sed -E 's/.*"([a-z_]+)"/\1/' | sort -u)"
	for state in $states; do
		# running and paused_on_pr are the two non-terminal values.
		[[ "$state" == running ]] && continue
		n=$((n + 1))
		if [[ "$state" == paused_on_pr ]]; then
			grep -q '^| `paused_on_pr` | no |' "$skill" || { echo "table must mark non-terminal: $state"; return 1; }
			[[ "$sentence" != *"\`$state\`"* ]] || { echo "sentence lists non-terminal: $state"; return 1; }
			continue
		fi
		[[ "$sentence" == *"\`$state\`"* ]] || { echo "sentence missing: $state"; return 1; }
		grep -q "^| \`$state\` | yes" "$skill" || { echo "table missing: $state"; return 1; }
	done
	((n >= 8))
}

@test "handle-issues skill api_error block says unfinished follow-up work was not run (#1284)" {
	local skill="$BATS_TEST_DIRNAME/../../../plugins/pipeline-core/skills/handle-issues/SKILL.md"
	[[ -f "$skill" ]]
	local block text
	block="$(sed -n '/^if \[\[ "\$STATE" == "api_error" \]\]; then$/,/^fi$/p' "$skill")"
	[[ -n "$block" ]] || fail "api_error block not found in SKILL.md"
	# Run the block and join its lines, so re-wrapping the echoes is harmless.
	# LOG_DIR holds no status files.
	text="$(STATE=api_error LOG_DIR="$BATS_TEST_TMPDIR" bash -c "$block" | tr '\n' ' ')"

	[[ "$text" == *"Any follow-up work not finished before the halt was not run."* ]] \
		|| fail "missing not-run sentence: $text"
	[[ "$text" == *"To have the resumed run handle them, pass the same follow-up flags as the first launch."* ]] \
		|| fail "missing resume-flags sentence: $text"
	[[ "$text" != *"neither enriched"* ]] \
		|| fail "block still claims follow-ups were neither enriched nor implemented: $text"
}

# -----------------------------------------------------------------------------
# Rate-limit envelope parity with implement-issue-orchestrator (#1088)
# -----------------------------------------------------------------------------

_source_batch_rate_limit() {
	source_batch_function detect_rate_limit
	source_batch_function _wait_until_reset
	source_batch_function extract_wait_time
	RATE_LIMIT_DEFAULT_WAIT=1234
}

@test "#1088: batch detect_rate_limit recognizes usage_limit_reached" {
	_source_batch_rate_limit
	local env='{"is_error":true,"api_error":"usage_limit_reached","result":"x"}'
	detect_rate_limit "$env" 1
}

@test "#1088: batch detect_rate_limit recognizes api_error_status 429" {
	_source_batch_rate_limit
	local env='{"is_error":true,"api_error_status":429,"result":"x"}'
	detect_rate_limit "$env" 1
}

@test "#1088: batch detect_rate_limit ignores api_error_status 500" {
	_source_batch_rate_limit
	local env='{"is_error":true,"api_error_status":500,"result":"boom"}'
	run detect_rate_limit "$env" 1
	[[ "$status" -eq 1 ]]
}

@test "#1088: batch extract_wait_time parses 'resets <time> (<zone>)'" {
	_source_batch_rate_limit
	local env='{"is_error":true,"api_error":"usage_limit_reached","result":"Limit reached - resets 3pm (UTC)"}'
	local wait
	wait=$(extract_wait_time "$env")
	[[ "$wait" =~ ^[0-9]+$ ]]
	((wait != 1234 && wait <= 86400))
}

@test "#1088: batch extract_wait_time falls back to default" {
	_source_batch_rate_limit
	[[ "$(extract_wait_time '{"result":"nothing"}')" == "1234" ]]
}

# -----------------------------------------------------------------------------
# bash 3.2 portability: empty-array expansion under set -u, no ${var,,} (#1110)
# -----------------------------------------------------------------------------

@test "#1110: _wait_until_reset runs under /bin/bash 3.2 -u with no zone and PM" {
	[[ -x /bin/bash ]] || skip "no /bin/bash"
	local func_file="$TEST_TMP/wur.bash"
	_extract_function_body _wait_until_reset \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$func_file"
	run /bin/bash -u -c 'source "$1"; _wait_until_reset "resets 3PM"' _ "$func_file"
	[[ "$status" -eq 0 ]]
	[[ "$output" =~ ^[0-9]+$ ]]
	[[ "$output" != *"bad substitution"* && "$output" != *"unbound"* ]]
}

@test "#1110: warn_permission_denials with no Bash denials survives bash -u" {
	[[ -x /bin/bash ]] || skip "no /bin/bash"
	local func_file="$TEST_TMP/wpd.bash"
	_extract_function_body warn_permission_denials \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$func_file"
	run /bin/bash -u -c 'log_warn() { :; }; log_error() { :; }; source "$1"; warn_permission_denials "{\"permission_denials\":[{\"tool_name\":\"Read\"}]}" process-pr 1; echo ok' _ "$func_file"
	[[ "$status" -eq 0 ]]
	[[ "$output" == *ok ]]
}

# =============================================================================
# ISSUE #985: the CLOSED-issue branch of failure-site reconciliation is bounded
# =============================================================================
#
# check_issue_pr_merged() returned 0 as soon as the issue read CLOSED, with no
# reference to the run. implement-issue merges and closes BEFORE process-pr
# runs, so a process-pr failure always saw a closed issue and was excused —
# a batch logged "processed successfully" for a stage that did nothing, and
# the follow-up issues it exists to create were silently dropped.
#
# #740 stays intact: process-pr merging a PR and then timing out still
# reconciles, because that merge falls inside the run.

# Mocked `gh` serving both reconciliation calls through the PRODUCTION jq
# filters: `gh issue view --json ... --jq <f>` runs <f> over an issue
# fixture ({state, closedAt}), and `gh pr list --jq <f>` over the PR list.
# Serving real JSON (rather than echoing CLOSED) keeps the test valid
# whichever fields the shipped code asks for.
_stub_gh_issue_and_prs() {
	local issue_json="$1"
	local prs_json="$2"
	local mock_bin="$TEST_TMP/mock-bin-985-$$-$RANDOM"
	mkdir -p "$mock_bin"
	printf '%s\n' "$issue_json" > "$mock_bin/issue.json"
	printf '%s\n' "$prs_json" > "$mock_bin/prs.json"
	cat > "$mock_bin/gh" << 'GHEOF'
#!/usr/bin/env bash
mock_dir="$(cd "$(dirname "$0")" && pwd)"
kind="$1"
filter="."
while [[ $# -gt 0 ]]; do
	if [[ "$1" == "--jq" ]]; then
		filter="$2"
		break
	fi
	shift
done
case "$kind" in
	issue) jq -r "$filter" "$mock_dir/issue.json" ;;
	pr) jq -r "$filter" "$mock_dir/prs.json" ;;
	*) echo "unexpected gh invocation: $kind" >&2; exit 1 ;;
esac
GHEOF
	chmod +x "$mock_bin/gh"
	export PATH="$mock_bin:$PATH"
}

@test "AC1(#985): process-pr failure is NOT reconciled by an issue closed before the run began" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# Closed (and its PR merged) three days before this run started: stale
	# evidence about prior work, exactly the #817 shape for the CLOSED branch.
	_stub_gh_issue_and_prs \
		'{"state":"CLOSED","closedAt":"2026-08-13T20:44:30Z"}' \
		'[{"number":211,"mergedAt":"2026-08-13T20:44:24Z"}]'
	_write_status_started_at 208 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 208 || rc=$?

	[[ "$rc" -eq 1 ]] \
		|| fail "a stale closed issue excused the failure (rc=$rc)"
	[[ -z "$_RECONCILE_PR" ]] \
		|| fail "_RECONCILE_PR set to '$_RECONCILE_PR'"
	[[ -z "$_RECONCILE_REASON" ]] \
		|| fail "_RECONCILE_REASON set to '$_RECONCILE_REASON'"
}

@test "AC1(#985): a closed issue with no merged PR from this run does not reconcile" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# Closed manually before the run, no PR on the branch at all: nothing
	# in this run resolved it, so the reported failure must stand.
	_stub_gh_issue_and_prs \
		'{"state":"CLOSED","closedAt":"2026-08-10T01:00:00Z"}' \
		'[]'
	_write_status_started_at 208 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 208 || rc=$?

	[[ "$rc" -eq 1 ]] \
		|| fail "a stale closed issue with no PR excused the failure (rc=$rc)"
}

@test "AC2(#985): #740 still reconciles - merge inside the run, close not yet propagated" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# process-pr merged PR 735 four minutes into the run, then timed out
	# before the close propagated: the issue still reads OPEN.
	_stub_gh_issue_and_prs \
		'{"state":"OPEN","closedAt":null}' \
		'[{"number":735,"mergedAt":"2026-08-17T04:05:00Z"}]'
	_write_status_started_at 695 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "#740 case no longer reconciles (rc=$rc)"
	[[ "$_RECONCILE_PR" == "735" ]] \
		|| fail "_RECONCILE_PR was '$_RECONCILE_PR', expected 735"
}

@test "AC1(#985): an issue closed by an earlier stage of the same run does not reconcile" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# #208 incident: implement-issue merged and closed ~50s into the run,
	# then process-pr failed. Everything is inside the run window, but the
	# close belongs to an earlier stage, not the failing one.
	_stub_gh_issue_and_prs \
		'{"state":"CLOSED","closedAt":"2026-08-17T04:02:31Z"}' \
		'[]'
	_write_status_started_at 208 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 208 || rc=$?

	[[ "$rc" -eq 1 ]] \
		|| fail "a same-run close excused the process-pr failure (rc=$rc)"
	[[ -z "$_RECONCILE_REASON" ]] \
		|| fail "_RECONCILE_REASON set to '$_RECONCILE_REASON'"
}

@test "AC2(#985): a closed issue whose PR merged inside the run still reconciles" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# Same #740 case once the close HAS propagated: the evidence belongs to
	# this run, so tightening the CLOSED branch must not reject it.
	_stub_gh_issue_and_prs \
		'{"state":"CLOSED","closedAt":"2026-08-17T04:05:05Z"}' \
		'[{"number":735,"mergedAt":"2026-08-17T04:05:00Z"}]'
	_write_status_started_at 695 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 0 ]] \
		|| fail "an in-run merge+close failed to reconcile (rc=$rc)"
}

@test "AC1(#985): the CLOSED check applies the same tolerance as the merged-PR check" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# One second outside the 120s skew tolerance for BOTH the close and the
	# merge: the two branches must agree on what "this run" means.
	_stub_gh_issue_and_prs \
		'{"state":"CLOSED","closedAt":"2026-08-17T03:59:40Z"}' \
		'[{"number":735,"mergedAt":"2026-08-17T03:59:40Z"}]'
	_write_status_started_at 695 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log

	local rc=0
	check_issue_pr_merged 695 || rc=$?

	[[ "$rc" -eq 1 ]] \
		|| fail "CLOSED branch accepted evidence outside the tolerance (rc=$rc)"
}

@test "AC1(#985): an unknown mergedAt accepts and the WARN names it" {
	source_check_issue_pr_merged \
		|| skip "check_issue_pr_merged() not yet present"

	# Unparseable mergedAt on an open issue: the merged-PR branch accepts
	# and its WARN names mergedAt.
	_stub_gh_issue_and_prs \
		'{"state":"OPEN","closedAt":null}' \
		'[{"number":211,"mergedAt":"garbage"}]'
	_write_status_started_at 208 "2026-08-17T14:01:41+10:00"
	GIT_HOST=github
	_capture_log
	local rc=0
	check_issue_pr_merged 208 || rc=$?
	[[ "$rc" -eq 0 ]] || fail "unknown mergedAt did not accept (rc=$rc)"
	grep -q 'merged PR mergedAt ("garbage")' "$TEST_TMP/log.out" \
		|| fail "WARN did not name mergedAt: $(cat "$TEST_TMP/log.out")"
}

# =============================================================================
# _wait_until_reset: clock-pinned reset math (issue #1156)
# =============================================================================

# Run the batch copy of _wait_until_reset with `date` pinned to HH MM SS.
_batch_wur_at() {
	local clock="$1" text="$2"
	local func_file="$TEST_TMP/wur-batch.bash"
	_extract_function_body _wait_until_reset "$BATCH_ORCHESTRATOR_SCRIPT" \
		> "$func_file"
	PINNED_CLOCK="$clock" bash -c 'date() { printf "%s\n" "$PINNED_CLOCK"; }
		source "$1"; _wait_until_reset "$2"' _ "$func_file" "$text" 2>&1
}

@test "batch _wait_until_reset: reset 45 minutes ago across midnight gives 0" {
	run _batch_wur_at "00 30 00" "resets 11:45pm"
	[ "$status" -eq 0 ]
	[ "$output" = "0" ]
}

@test "batch _wait_until_reset: reset 45 minutes ago same day gives 0" {
	run _batch_wur_at "15 30 00" "resets 2:45pm"
	[ "$status" -eq 0 ]
	[ "$output" = "0" ]
}

@test "batch _wait_until_reset: reset over an hour ago means tomorrow" {
	run _batch_wur_at "15 30 00" "resets 2:00pm"
	[ "$status" -eq 0 ]
	[ "$output" = "$((22 * 3600 + 1800))" ]
}

@test "batch _wait_until_reset: future reset across midnight counts forward" {
	run _batch_wur_at "23 30 00" "resets 1am"
	[ "$status" -eq 0 ]
	[ "$output" = "$((1 * 3600 + 1800))" ]
}

@test "_wait_until_reset body is identical in batch and implement-issue copies" {
	local a b
	a=$(_extract_function_body _wait_until_reset "$BATCH_ORCHESTRATOR_SCRIPT")
	b=$(_extract_function_body _wait_until_reset \
		"$SCRIPT_DIR/implement-issue-orchestrator.sh")
	[ -n "$a" ]
	[ "$a" = "$b" ]
}

# =============================================================================
# ISSUE #1158: start-up pins PATH, logs version/script dir, warns on drift
# =============================================================================

# Build <cache>/<version>/{bin,scripts,.claude-plugin/plugin.json} with a copy
# of the real resolver.
_make_plugin_version() {
	local cache="$1" version="$2"
	mkdir -p "$cache/$version/bin" "$cache/$version/scripts" \
		"$cache/$version/.claude-plugin"
	printf '{\n  "name": "%s",\n  "version": "%s"\n}\n' \
		"${PLUGIN_NAME_FIXTURE:-pipeline-core}" "$version" \
		> "$cache/$version/.claude-plugin/plugin.json"
	cp "$SCRIPT_DIR/resolve-pipeline-root.sh" "$cache/$version/scripts/"
}

# Run log_startup_environment from the plugin copy of <version> with PATH=<path>.
# Optional further args replace the default `bash` as the shell (#1246).
_run_startup_env() {
	local cache="$1" version="$2" path_value="$3"
	local fn="$TEST_TMP/fn.sh"
	local -a shell=(bash)
	(($# > 3)) && shell=("${@:4}")
	_extract_function_body log_startup_environment \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$fn"
	run "${shell[@]}" -c '
		scripts="$1"; fn="$2"; PATH="$3"
		source "$scripts/resolve-pipeline-root.sh"
		SCRIPT_DIR="$scripts"
		log() { printf "LOG: %s\n" "$*"; }
		log_warn() { printf "WARN: %s\n" "$*"; }
		source "$fn"
		pipeline_pin_bin_first
		log_startup_environment
		printf "PATH0=%s\n" "${PATH%%:*}"
	' _ "$cache/$version/scripts" "$fn" "$path_value"
}

@test "startup: pins running version bin first and logs version and script dir" {
	local cache="$TEST_TMP/cache"
	_make_plugin_version "$cache" 0.8.19
	_run_startup_env "$cache" 0.8.19 "/usr/bin:/bin"
	[ "$status" -eq 0 ]
	[[ "$output" == *"LOG: Pipeline version: 0.8.19 (script dir: $cache/0.8.19/scripts)"* ]]
	[ "$(grep -c 'LOG: Pipeline' <<< "$output")" -eq 1 ]
	[[ "$output" == *"PATH0=$cache/0.8.19/bin"* ]]
	[[ "$output" != *"WARN:"* ]]
}

@test "startup: warns on a stale PATH entry from another version" {
	local cache="$TEST_TMP/cache"
	_make_plugin_version "$cache" 0.8.19
	_make_plugin_version "$cache" 0.8.10
	_run_startup_env "$cache" 0.8.19 "$cache/0.8.10/bin:/usr/bin:/bin"
	[ "$status" -eq 0 ]
	[[ "$output" == *"WARN: Pipeline 0.8.19 running; removed other-version bin"*"$cache/0.8.10/bin"* ]]
	[[ "$output" != *"Note: inherited"* ]]
	[ "$(grep -c 'removed other-version bin' <<< "$output")" -eq 1 ]
	[[ "$output" == *"PATH0=$cache/0.8.19/bin"* ]]
}

@test "startup: no removed warning when nothing was removed from PATH" {
	local cache="$TEST_TMP/cache"
	_make_plugin_version "$cache" 0.8.19
	_run_startup_env "$cache" 0.8.19 "/usr/bin:/bin"
	[ "$status" -eq 0 ]
	[[ "$output" != *"removed other-version bin"* ]]
}

# /bin/bash is 3.2 on macOS, where an empty "${removed_entries[@]}" is unbound
# under set -u (#1246). A bare `bash` may resolve to a newer one that hides it.
@test "#1246: batch pin and start-up log survive /bin/bash -u with no sibling bin" {
	[[ -x /bin/bash ]] || skip "no /bin/bash"
	local cache="$TEST_TMP/cache"
	_make_plugin_version "$cache" 0.8.19
	_run_startup_env "$cache" 0.8.19 "/usr/bin:/bin" /bin/bash -u
	[ "$status" -eq 0 ]
	[[ "$output" == *"LOG: Pipeline version: 0.8.19 (script dir: $cache/0.8.19/scripts)"* ]]
	[[ "$output" != *"removed other-version bin"* ]]
	[[ "$output" != *"unbound"* ]]
	[[ "$output" == *"PATH0=$cache/0.8.19/bin"* ]]
}

@test "startup: other plugin bin left on PATH is warned on its own line" {
	local cache="$TEST_TMP/cache"
	local other="$TEST_TMP/other"
	_make_plugin_version "$cache" 0.8.19
	_make_plugin_version "$other" 0.8.19
	_run_startup_env "$cache" 0.8.19 "$other/0.8.19/bin:/usr/bin:/bin"
	[ "$status" -eq 0 ]
	[[ "$output" != *"removed other-version bin"* ]]
	[[ "$output" == *"WARN: Pipeline 0.8.19 running; other plugin bin still on PATH: $other/0.8.19/bin"* ]]
	[ "$(grep -c 'still on PATH' <<< "$output")" -eq 1 ]
}

@test "startup: differently named plugin bin left on PATH is not warned" {
	local cache="$TEST_TMP/cache"
	local other="$TEST_TMP/other"
	_make_plugin_version "$cache" 0.8.19
	PLUGIN_NAME_FIXTURE=some-other-plugin _make_plugin_version "$other" 0.8.19
	_run_startup_env "$cache" 0.8.19 "$other/0.8.19/bin:/usr/bin:/bin"
	[ "$status" -eq 0 ]
	[[ "$output" != *"still on PATH"* ]]
	[[ "$output" != *"WARN:"* ]]
}

@test "startup: warns when a newer version is cached" {
	local cache="$TEST_TMP/cache"
	_make_plugin_version "$cache" 0.8.19
	_make_plugin_version "$cache" 0.8.20
	_run_startup_env "$cache" 0.8.19 "/usr/bin:/bin"
	[ "$status" -eq 0 ]
	[[ "$output" == *"WARN: Newer pipeline version cached: 0.8.20"* ]]
}

@test "startup: no newer-version warning when running the newest" {
	local cache="$TEST_TMP/cache"
	_make_plugin_version "$cache" 0.8.19
	_make_plugin_version "$cache" 0.8.9
	_run_startup_env "$cache" 0.8.19 "/usr/bin:/bin"
	[ "$status" -eq 0 ]
	[[ "$output" != *"Newer pipeline version"* ]]
}

@test "startup: repo-local layout logs version repo-local with script dir, no warnings" {
	local fn="$TEST_TMP/fn.sh"
	_extract_function_body log_startup_environment \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$fn"
	run bash -c '
		source "$1/resolve-pipeline-root.sh"
		SCRIPT_DIR="$1"
		log() { printf "LOG: %s\n" "$*"; }
		log_warn() { printf "WARN: %s\n" "$*"; }
		source "$2"
		log_startup_environment
	' _ "$SCRIPT_DIR" "$fn"
	[ "$status" -eq 0 ]
	[[ "$output" == *"LOG: Pipeline version: repo-local (script dir: $SCRIPT_DIR)"* ]]
	[[ "$output" != *"unknown"* ]]
	[[ "$output" != *"WARN:"* ]]
}

# The batch's REAL pin line (grepped out of the script, not re-typed) plus the
# real dispatch_composition/run_composition_standard, with a stub `claude`
# that prints the PATH it was launched with. Removing the pin call from
# batch-orchestrator.sh must make this fail.
@test "startup: dispatch_composition launches claude with running version bin first on PATH (#1168)" {
	local cache="$TEST_TMP/cache"
	_make_plugin_version "$cache" 0.8.19
	_make_plugin_version "$cache" 0.8.10
	mkdir -p "$TEST_TMP/stub"
	printf '#!/usr/bin/env bash\nprintf "CLAUDE_PATH=%%s\\n" "$PATH"\n' \
		> "$TEST_TMP/stub/claude"
	chmod +x "$TEST_TMP/stub/claude"

	local pin_line="$TEST_TMP/pin.sh" fns="$TEST_TMP/dispatch.sh"
	grep -x 'pipeline_pin_bin_first || true' \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$pin_line"
	[ -s "$pin_line" ]
	awk '/^(run_composition_standard|dispatch_composition)\(\)/,/^\}$/' \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$fns"

	local stale_path="$cache/0.8.10/bin:$TEST_TMP/stub:/usr/bin:/bin"
	run bash -c '
		scripts="$1"; pin="$2"; fns="$3"; PATH="$4"
		source "$scripts/resolve-pipeline-root.sh"
		SCRIPT_DIR="$scripts"
		source "$pin"
		log() { :; }
		context_mode_claude_args() { :; }
		timeout() { shift; "$@"; }
		ISSUE_TIMEOUT=5
		unset COMPOSITION_BACKEND
		source "$fns"
		dispatch_composition "hello" false
	' _ "$cache/0.8.19/scripts" "$pin_line" "$fns" "$stale_path"
	[ "$status" -eq 0 ]
	[[ "$output" == *"CLAUDE_PATH=$cache/0.8.19/bin:"* ]]
	[[ "$output" != *"$cache/0.8.10/bin"* ]]
}

# ---------------------------------------------------------------------------
# #1157: a PR seen MERGED while parked never had its follow-ups filed, so the
# merge observation dispatches `/process-pr ... --followups-only` and records
# the created issue numbers in follow_ups. The pass is non-fatal.
# ---------------------------------------------------------------------------

_load_followups_pass() {
	_load_status_writers
	local body
	body=$(_extract_function_body dispatch_followups_only_pass \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ -n "$body" ]] \
		|| fail "dispatch_followups_only_pass() not defined"
	eval "$body"

	LOG_BASE="$TEST_TMP/logs"
	mkdir -p "$LOG_BASE"
	BRANCH=main
	PROCESS_SCHEMA='{}'
	log() { :; }
	log_warn() { printf '%s\n' "$*" >> "$TEST_TMP/warn.log"; }
	process_pr_allowed_tools() { printf '%s\n' 'Bash(gh *)'; }
	detect_rate_limit() { return 1; }
	warn_permission_denials() {
		printf 'denials:%s:%s\n' "$2" "$1" >> "$TEST_TMP/denials.log"
	}
	: > "$TEST_TMP/dispatch.log"
	: > "$TEST_TMP/warn.log"
	: > "$TEST_TMP/denials.log"
}

@test "#1157: a merge seen while parked dispatches --followups-only and records follow_ups" {
	_load_followups_pass
	_seed_status_merge_blocked
	dispatch_composition() {
		printf '%s\n' "$1" >> "$TEST_TMP/dispatch.log"
		printf '%s\n' '{"structured_output":{"status":"merged","follow_up_issues":["77","78"]}}'
	}

	mark_issue_completed_on_merge 5980 1234

	grep -q -- '/process-pr 1234 5980 main --followups-only' \
		"$TEST_TMP/dispatch.log" \
		|| fail "followups-only pass not dispatched: $(cat "$TEST_TMP/dispatch.log")"
	[[ "$(jq -c '.issues[] | select(.number == "5980") | .follow_ups' \
		"$STATUS_FILE")" == '["77","78"]' ]] \
		|| fail "follow_ups not recorded: $(cat "$STATUS_FILE")"
	[[ "$(jq -r '.issues[] | select(.number == "5980") | .status' \
		"$STATUS_FILE")" == "completed" ]]
}

@test "#1157: a failing followups pass is non-fatal and the issue stays completed" {
	_load_followups_pass
	_seed_status_merge_blocked
	dispatch_composition() { return 1; }

	run mark_issue_completed_on_merge 5980 1234
	[[ "$status" -eq 0 ]] || fail "failing pass was fatal: $output"
	[[ "$(jq -r '.issues[] | select(.number == "5980") | .status' \
		"$STATUS_FILE")" == "completed" ]]
	[[ "$(jq -c '.issues[] | select(.number == "5980") | .follow_ups // []' \
		"$STATUS_FILE")" == '[]' ]]
}

@test "#1190: a non-zero dispatch exit warns with PR and cause" {
	_load_followups_pass
	_seed_status_merge_blocked
	dispatch_composition() { return 7; }

	run mark_issue_completed_on_merge 5980 1234
	[[ "$status" -eq 0 ]]
	grep -q 'PR #1234' "$TEST_TMP/warn.log" \
		|| fail "no warning naming the PR: $(cat "$TEST_TMP/warn.log")"
	grep -q 'dispatch exited 7' "$TEST_TMP/warn.log" \
		|| fail "cause missing: $(cat "$TEST_TMP/warn.log")"
}

@test "#1190: a timed-out dispatch warns with the timeout cause" {
	_load_followups_pass
	_seed_status_merge_blocked
	dispatch_composition() { return 124; }

	mark_issue_completed_on_merge 5980 1234
	grep -q 'timed out' "$TEST_TMP/warn.log" \
		|| fail "timeout cause missing: $(cat "$TEST_TMP/warn.log")"
}

@test "#1190: unparseable output warns and records no follow-ups" {
	_load_followups_pass
	_seed_status_merge_blocked
	dispatch_composition() { printf '%s\n' 'not json at all'; }

	mark_issue_completed_on_merge 5980 1234
	grep -q 'no parseable result' "$TEST_TMP/warn.log" \
		|| fail "cause missing: $(cat "$TEST_TMP/warn.log")"
	[[ "$(jq -r '.issues[] | select(.number == "5980") | .status' \
		"$STATUS_FILE")" == "completed" ]]
}

@test "#1190: an empty follow-up list from a parseable result is success" {
	_load_followups_pass
	_seed_status_merge_blocked
	dispatch_composition() {
		printf '%s\n' 'chatter'
		printf '%s\n' '{"structured_output":{"status":"merged","follow_up_issues":[]}}'
		printf '%s\n' 'trailing non-json'
	}

	mark_issue_completed_on_merge 5980 1234
	[[ ! -s "$TEST_TMP/warn.log" ]] \
		|| fail "unexpected warning: $(cat "$TEST_TMP/warn.log")"
}

@test "#1190: a rate-limited pass logs the rate limit as the cause" {
	_load_followups_pass
	_seed_status_merge_blocked
	detect_rate_limit() { return 0; }
	dispatch_composition() {
		printf '%s\n' '{"structured_output":{"status":"rate_limit"}}'
	}

	mark_issue_completed_on_merge 5980 1234
	grep -q 'rate limited' "$TEST_TMP/warn.log" \
		|| fail "cause missing: $(cat "$TEST_TMP/warn.log")"
}

@test "#1190: permission denials in the pass are reported" {
	_load_followups_pass
	_seed_status_merge_blocked
	dispatch_composition() {
		printf '%s\n' '{"permission_denials":[{"tool_name":"Bash"}],"structured_output":{"status":"merged","follow_up_issues":[]}}'
	}

	mark_issue_completed_on_merge 5980 1234
	grep -q 'denials:followups-only:' "$TEST_TMP/denials.log" \
		|| fail "denials not reported: $(cat "$TEST_TMP/denials.log")"
}

@test "#1190: wait_for_pr_merged dispatches one followups pass when the pre-check sees MERGED" {
	_load_wait_for_merge_functions
	_load_followups_pass
	_seed_status_merge_blocked
	_stub_comment_issue
	_stub_gh_pr_states MERGED
	dispatch_composition() {
		printf '%s\n' "$1" >> "$TEST_TMP/dispatch.log"
		printf '%s\n' '{"structured_output":{"status":"merged","follow_up_issues":["77"]}}'
	}

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]] || fail "wait failed: $output"
	[[ "$(grep -c -- '--followups-only' "$TEST_TMP/dispatch.log")" == "1" ]] \
		|| fail "expected exactly one dispatch: $(cat "$TEST_TMP/dispatch.log")"
	[[ "$(jq -c '.issues[] | select(.number == "5980") | .follow_ups' \
		"$STATUS_FILE")" == '["77"]' ]] \
		|| fail "follow_ups not recorded: $(cat "$STATUS_FILE")"
}

@test "#1190: wait_for_pr_merged dispatches one followups pass when the poll sees MERGED" {
	_load_wait_for_merge_functions
	_load_followups_pass
	_seed_status_merge_blocked
	_stub_comment_issue
	_stub_gh_pr_states OPEN MERGED
	dispatch_composition() {
		printf '%s\n' "$1" >> "$TEST_TMP/dispatch.log"
		printf '%s\n' '{"structured_output":{"status":"merged","follow_up_issues":["78"]}}'
	}

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]] || fail "wait failed: $output"
	[[ "$(grep -c -- '--followups-only' "$TEST_TMP/dispatch.log")" == "1" ]] \
		|| fail "expected exactly one dispatch: $(cat "$TEST_TMP/dispatch.log")"
	[[ "$(jq -c '.issues[] | select(.number == "5980") | .follow_ups' \
		"$STATUS_FILE")" == '["78"]' ]] \
		|| fail "follow_ups not recorded: $(cat "$STATUS_FILE")"
}

@test "#1190: a failing pass through wait_for_pr_merged warns and the issue stays completed (pre-check arm)" {
	_load_wait_for_merge_functions
	_load_followups_pass
	_seed_status_merge_blocked
	_stub_comment_issue
	_stub_gh_pr_states MERGED
	dispatch_composition() { return 7; }

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]] || fail "failing pass was fatal: $output"
	grep -q 'dispatch exited 7' "$TEST_TMP/warn.log" \
		|| fail "no warning: $(cat "$TEST_TMP/warn.log")"
	[[ "$(jq -r '.issues[] | select(.number == "5980") | .status' \
		"$STATUS_FILE")" == "completed" ]]
}

@test "#1190: a failing pass through wait_for_pr_merged warns and the issue stays completed (poll arm)" {
	_load_wait_for_merge_functions
	_load_followups_pass
	_seed_status_merge_blocked
	_stub_comment_issue
	_stub_gh_pr_states OPEN MERGED
	dispatch_composition() { return 7; }

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]] || fail "failing pass was fatal: $output"
	grep -q 'dispatch exited 7' "$TEST_TMP/warn.log" \
		|| fail "no warning: $(cat "$TEST_TMP/warn.log")"
	[[ "$(jq -r '.issues[] | select(.number == "5980") | .status' \
		"$STATUS_FILE")" == "completed" ]]
}

@test "#1157: no second pass when follow_ups are already recorded" {
	_load_followups_pass
	jq -n '{state:"running", issues:[{number:"5980", status:"merge_blocked",
		pr:"1234", follow_ups:["9"]}],
		progress:{total:1, completed:0, pending:0, failed:0}}' > "$STATUS_FILE"
	dispatch_composition() { printf 'called\n' >> "$TEST_TMP/dispatch.log"; }

	mark_issue_completed_on_merge 5980 1234

	[[ ! -s "$TEST_TMP/dispatch.log" ]] \
		|| fail "pass re-dispatched despite recorded follow_ups"
}

@test "#1157: no pass when the issue was already completed" {
	_load_followups_pass
	jq -n '{state:"running", issues:[{number:"5980", status:"completed",
		pr:"1234", follow_ups:[]}],
		progress:{total:1, completed:1, pending:0, failed:0}}' > "$STATUS_FILE"
	dispatch_composition() { printf 'called\n' >> "$TEST_TMP/dispatch.log"; }

	mark_issue_completed_on_merge 5980 1234

	[[ ! -s "$TEST_TMP/dispatch.log" ]] \
		|| fail "pass dispatched for an already completed issue"
}

@test "#1157: no pass when the parked PR is closed unmerged" {
	_load_wait_for_merge_functions
	_load_followups_pass
	_seed_status_with_open_pr
	_stub_comment_issue
	_stub_gh_pr_states CLOSED
	dispatch_composition() { printf 'called\n' >> "$TEST_TMP/dispatch.log"; }

	BATCH_WAIT_FOR_MERGE_MAX=100 BATCH_WAIT_FOR_MERGE_INTERVAL=1
	export BATCH_WAIT_FOR_MERGE_MAX BATCH_WAIT_FOR_MERGE_INTERVAL

	run wait_for_pr_merged 5980
	[[ "$status" -eq 0 ]]
	[[ ! -s "$TEST_TMP/dispatch.log" ]] \
		|| fail "pass dispatched for a PR closed without merging"
	[[ "$(jq -r '.issues[] | select(.number == "5980") | .completed_at // "none"' \
		"$STATUS_FILE")" == "none" ]] \
		|| fail "issue was marked completed for a closed PR"
}

@test "#1157: no pass when BATCH_FOLLOWUPS_ON_MERGE=0 opts out" {
	_load_followups_pass
	_seed_status_merge_blocked
	dispatch_composition() { printf 'called\n' >> "$TEST_TMP/dispatch.log"; }

	BATCH_FOLLOWUPS_ON_MERGE=0 mark_issue_completed_on_merge 5980 1234

	[[ ! -s "$TEST_TMP/dispatch.log" ]] \
		|| fail "pass dispatched despite the opt-out"
	[[ "$(jq -r '.issues[] | select(.number == "5980") | .status' \
		"$STATUS_FILE")" == "completed" ]]
}

# =============================================================================
# #1135: reconciled process-pr result with permission denials sets
# follow_ups_unverified — never a failure
# =============================================================================
#
# Both reconciling arms (changes_requested and the error fallthrough) are
# driven with full result envelopes. Denials are the normal case for a stage
# that did its work, so they must record completed plus the mark; only an
# unmerged PR records failed, and it carries no mark.

source_mark_follow_ups_unverified() {
	local func_file="$TEST_TMP/mark_follow_ups_unverified.bash"
	_extract_function_body mark_follow_ups_unverified \
		"$BATCH_ORCHESTRATOR_SCRIPT" > "$func_file"
	grep -q 'mark_follow_ups_unverified' "$func_file" 2>/dev/null \
		|| return 1
	# shellcheck disable=SC1090
	source "$func_file"
}

# Runs one arm with $proc_last_json set to the given envelope.
# Usage: _run_marked_arm <changes_requested|error> <envelope-json>
_run_marked_arm() {
	local arm="$1"
	local block_file
	if [[ "$arm" == "error" ]]; then
		block_file=$(_extract_process_pr_failure_block) \
			|| skip "error arm not found (script changed)"
	else
		block_file=$(_extract_process_pr_changes_requested_block) \
			|| skip "changes_requested arm not found (script changed)"
	fi
	source_mark_follow_ups_unverified \
		|| skip "mark_follow_ups_unverified() not yet present"
	proc_last_json="$2"
	PROC_STATUS_IN="$arm" PR_NUMBER_IN=735 \
		_run_failure_site_block "$block_file"
}

_envelope_one_incidental_denial() {
	jq -nc '{type:"result",subtype:"success",is_error:false,
		result:"done",
		structured_output:{status:"merged",follow_up_issues:[]},
		permission_denials:[{tool_name:"Bash",tool_input:{command:
		"VAR=\"$(date)\" echo hi"}}]}'
}

_envelope_denied_follow_up_creations() {
	jq -nc '{type:"result",subtype:"success",is_error:false,
		result:"done",
		structured_output:{status:"error",follow_up_issues:[]},
		permission_denials:[
		{tool_name:"Bash",tool_input:{command:"create-issue.sh --title a"}},
		{tool_name:"Bash",tool_input:{command:"create-issue.sh --title b"}}]}'
}

_envelope_no_denials() {
	jq -nc '{type:"result",subtype:"success",is_error:false,
		result:"done",
		structured_output:{status:"merged",follow_up_issues:[]},
		permission_denials:[]}'
}

@test "functional: changes_requested with one incidental denial records completed plus the mark (#1135)" {
	_stub_gh_pr_merged
	_run_marked_arm changes_requested "$(_envelope_one_incidental_denial)"

	grep -qx '695 status completed' "$TEST_TMP/update.out"
	grep -qx '695 follow_ups_unverified true true' "$TEST_TMP/update.out"
	if grep -qx '695 status failed' "$TEST_TMP/update.out"; then
		fail "a denial must never record a failure"
	fi
	[[ "$_failure_block_rc" -eq 0 ]]
}

@test "functional: error arm with denied follow-up creations records completed plus the mark (#1135)" {
	_stub_gh_pr_merged
	_run_marked_arm error "$(_envelope_denied_follow_up_creations)"

	grep -qx '695 status completed' "$TEST_TMP/update.out"
	grep -qx '695 follow_ups_unverified true true' "$TEST_TMP/update.out"
	if grep -qx '695 status failed' "$TEST_TMP/update.out"; then
		fail "denied follow-up creations must never record a failure"
	fi
	grep -q 'WARN:.*2 permission denial' "$TEST_TMP/log.out"
	[[ "$_failure_block_rc" -eq 0 ]]
}

@test "functional: both arms with zero denials record completed and no mark (#1135)" {
	local arm
	for arm in changes_requested error; do
		: > "$TEST_TMP/update.out"
		_stub_gh_pr_merged
		_run_marked_arm "$arm" "$(_envelope_no_denials)"

		grep -qx '695 status completed' "$TEST_TMP/update.out"
		if grep -q 'follow_ups_unverified' "$TEST_TMP/update.out"; then
			fail "$arm arm marked an envelope with no denials"
		fi
	done
}

@test "functional: both arms with a non-JSON result record completed and no mark (#1135)" {
	local arm
	for arm in changes_requested error; do
		: > "$TEST_TMP/update.out"
		_stub_gh_pr_merged
		_run_marked_arm "$arm" 'Error: connection reset'

		grep -qx '695 status completed' "$TEST_TMP/update.out"
		if grep -q 'follow_ups_unverified' "$TEST_TMP/update.out"; then
			fail "$arm arm marked a non-JSON result"
		fi
	done
}

@test "functional: both arms with an unmerged PR record failed and no mark despite denials (#1135)" {
	local arm
	for arm in changes_requested error; do
		: > "$TEST_TMP/update.out"
		_stub_gh_pr_not_merged
		_run_marked_arm "$arm" "$(_envelope_denied_follow_up_creations)"

		grep -qx '695 status failed' "$TEST_TMP/update.out"
		if grep -q 'follow_ups_unverified' "$TEST_TMP/update.out"; then
			fail "$arm arm marked an unmerged PR"
		fi
		[[ "$_failure_block_rc" -eq 1 ]]
	done
}

# --- #1135: end-of-batch follow_ups_unverified reporting ---

@test "end-of-batch warning block lists follow_ups_unverified issues with PR (#1135)" {
	local body
	body=$(awk '/FOLLOW-UPS UNVERIFIED/,/^fi$/' "$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$body" == *'select(.follow_ups_unverified == true)'* ]]
	[[ "$body" == *'PR \(.pr // "N/A")'* ]]
	# Warning only: the block must not touch state or the exit code.
	[[ "$body" != *set_state* ]]
	[[ "$body" != *exit_code=* ]]
}

# Print the body of the summary.json jq filter (the text between the
# `jq --argjson trend` opener and the `summary.json"` redirect terminator),
# without the outer braces. Fails with a clear message when either marker is
# missing, so a reworded script cannot silently yield an empty filter.
_extract_summary_filter() {
	local out flags filter
	# One awk pass: flags record whether each marker was seen; the last output
	# line carries them so the body (everything before it) stays intact.
	out=$(awk '/^jq --argjson trend/{o=1; f=1; next}
		/summary.json"$/{t=1; f=0}
		f{print}
		END{printf "@@flags %d %d\n", o, t}' "$BATCH_ORCHESTRATOR_SCRIPT")
	flags=${out##*$'\n'}
	[[ "$flags" == "@@flags 1 "* ]] \
		|| { echo "_extract_summary_filter: opener '^jq --argjson trend' not found in $BATCH_ORCHESTRATOR_SCRIPT" >&2; return 1; }
	[[ "$flags" == "@@flags 1 1" ]] \
		|| { echo "_extract_summary_filter: terminator 'summary.json\"' not found in $BATCH_ORCHESTRATOR_SCRIPT" >&2; return 1; }
	filter=${out%$'\n'*}
	[[ "$out" == *$'\n'* && -n "$filter" ]] \
		|| { echo "_extract_summary_filter: filter body is empty" >&2; return 1; }
	printf '%s\n' "$filter"
}

@test "_extract_summary_filter fails clearly when opener or terminator is missing" {
	local real="$BATCH_ORCHESTRATOR_SCRIPT" fake="$TEST_TMP/fake-orch.sh"
	# Opener missing
	grep -v '^jq --argjson trend' "$real" > "$fake"
	BATCH_ORCHESTRATOR_SCRIPT="$fake" run _extract_summary_filter
	[ "$status" -ne 0 ]
	[[ "$output" == *"opener"* ]] || fail "no opener message: $output"
	# Terminator missing
	grep -v 'summary.json"$' "$real" > "$fake"
	BATCH_ORCHESTRATOR_SCRIPT="$fake" run _extract_summary_filter
	[ "$status" -ne 0 ]
	[[ "$output" == *"terminator"* ]] || fail "no terminator message: $output"
	# Real script works
	run _extract_summary_filter
	[ "$status" -eq 0 ]
	[[ "$output" == *deferred_follow_ups* ]]
	[[ "$output" == *follow_ups_unverified* ]] || fail "no follow_ups_unverified: $output"
}

@test "functional: summary.json carries per-issue mark and progress count (#1135)" {
	local filter status_file
	filter=$(_extract_summary_filter)
	filter="{${filter}}"
	status_file="$TEST_TMP/status.json"
	jq -n '{state:"completed",base_branch:"main",log_dir:"x",
		progress:{total:2,completed:2,failed:0},
		issues:[
			{number:1,status:"completed",pr:11,follow_ups_unverified:true},
			{number:2,status:"completed",pr:12}]}' > "$status_file"
	local trend='{"warning":false}'
	run jq --argjson trend "$trend" "$filter" "$status_file"
	[ "$status" -eq 0 ] || fail "filter failed: $output"
	[[ "$(jq -r '.progress.follow_ups_unverified' <<< "$output")" == 1 ]]
	[[ "$(jq -c '[.issues[].follow_ups_unverified]' <<< "$output")" == '[true,false]' ]]
	[[ "$(jq -r '.state' <<< "$output")" == completed ]]
}

@test "functional: summary.json issue rows carry deferred_follow_ups, [] default (#1315)" {
	local filter status_file
	filter=$(_extract_summary_filter)
	filter="{${filter}}"
	status_file="$TEST_TMP/status.json"
	jq -n '{state:"completed",base_branch:"main",log_dir:"x",
		progress:{total:2,completed:2,failed:0},
		issues:[
			{number:1,status:"completed",pr:11,deferred_follow_ups:[7,8]},
			{number:2,status:"completed",pr:12}]}' > "$status_file"
	run jq --argjson trend '{"warning":false}' "$filter" "$status_file"
	[ "$status" -eq 0 ] || fail "filter failed: $output"
	[[ "$(jq -c '[.issues[].deferred_follow_ups]' <<< "$output")" == '[[7,8],[]]' ]]
}

# =============================================================================
# #1223: a parked issue that recovers by merge must not keep the failed run's
# error in the status file or in summary.json
# =============================================================================

# Real status writers with a recording log(). The followups-only pass is
# stubbed out so the only possible log lines are the function's own.
_load_merge_recovery() {
	_load_status_writers
	log() { printf '%s\n' "$*" >> "$TEST_TMP/batch.log"; }
	log_warn() { log "$@"; }
	dispatch_followups_only_pass() { :; }
	: > "$TEST_TMP/batch.log"
}

# The #966 parked issue, with issue 5980's error set to the given JSON value.
# Usage: _seed_parked_with_error <json-value>
_seed_parked_with_error() {
	_seed_status_merge_blocked
	jq --argjson err "$1" \
		'(.issues[] | select(.number == "5980")).error = $err' \
		"$STATUS_FILE" > "$STATUS_FILE.seed"
	mv "$STATUS_FILE.seed" "$STATUS_FILE"
}

@test "#1223: merging a parked issue nulls its error and logs the old text once" {
	_load_merge_recovery
	_seed_parked_with_error '"CI failed on shard 3"'

	mark_issue_completed_on_merge 5980 1234

	local row
	row=$(jq -c '.issues[] | select(.number == "5980")' "$STATUS_FILE")
	[[ "$(jq -r '.status' <<< "$row")" == "completed" ]] \
		|| fail "issue not completed: $row"
	[[ "$(jq -c '[has("error"), .error]' <<< "$row")" == '[true,null]' ]] \
		|| fail "error not cleared to JSON null: $row"
	[[ "$(grep -c 'CI failed on shard 3' "$TEST_TMP/batch.log")" -eq 1 ]] \
		|| fail "old error not logged once: $(cat "$TEST_TMP/batch.log")"
	grep -q 'Issue #5980: cleared error after merge: CI failed on shard 3' \
		"$TEST_TMP/batch.log" \
		|| fail "unexpected log line: $(cat "$TEST_TMP/batch.log")"
}

@test "#1223: merging a parked issue with no error adds no log line" {
	_load_merge_recovery
	_seed_parked_with_error 'null'

	mark_issue_completed_on_merge 5980 1234

	[[ "$(jq -r '.issues[] | select(.number == "5980") | .status' \
		"$STATUS_FILE")" == "completed" ]]
	[[ ! -s "$TEST_TMP/batch.log" ]] \
		|| fail "unexpected log: $(cat "$TEST_TMP/batch.log")"
}

@test "#1223: the summary.json projection of a recovered issue shows error null" {
	_load_merge_recovery
	_seed_parked_with_error '"CI failed on shard 3"'
	mark_issue_completed_on_merge 5980 1234

	# The real summary filter, lifted from the script.
	local filter
	filter=$(_extract_summary_filter)

	run jq --argjson trend '{"warning":false}' "{${filter}}" "$STATUS_FILE"
	[[ "$status" -eq 0 ]] || fail "filter failed: $output"
	local row
	row=$(jq -c '.issues[] | select(.number == "5980")' <<< "$output")
	[[ "$(jq -c '[.status, has("error"), .error]' <<< "$row")" \
		== '["completed",true,null]' ]] \
		|| fail "summary still carries the error: $row"
}

# =============================================================================
# ISSUE #1317: one definition of the terminal status set
# =============================================================================

@test "#1317: terminal status set is defined once with the three statuses" {
	local defs
	defs=$(grep -c '^readonly BATCH_TERMINAL_STATUSES=' \
		"$BATCH_ORCHESTRATOR_SCRIPT")
	[[ "$defs" -eq 1 ]]
	grep -q '^readonly BATCH_TERMINAL_STATUSES=(completed already_done already_implemented)$' \
		"$BATCH_ORCHESTRATOR_SCRIPT"
}

@test "#1317: no literal terminal status list in the four functions" {
	local fn body
	for fn in init_status update_progress sweep_implement_followups \
		warn_unswept_followups; do
		body=$(awk -v f="$fn" '$0 ~ "^"f"\\(\\)"{p=1} p{print} p&&/^\}$/{exit}' \
			"$BATCH_ORCHESTRATOR_SCRIPT")
		[[ -n "$body" ]]
		[[ "$body" != *'== "already_done"'* ]]
		[[ "$body" != *'== "already_implemented"'* ]]
		[[ "$body" != *'already_done|already_implemented'* ]]
		[[ "$body" == *terminal* ]]
	done
}

# Reads code on stdin, prints lines holding a literal terminal status: any
# already_done/already_implemented word, a quoted "completed", or an unquoted
# `= completed`, `== completed` or `!= completed` comparison, or a
# `case completed)` form. `$completed` and jq `completed:` are not flagged.
_terminal_literal_hits() {
	grep -nE "(^|[^[:alnum:]_])(already_done|already_implemented)([^[:alnum:]_]|$)|[\"']completed[\"']|=[[:space:]]*completed([^[:alnum:]_]|$)|case[[:space:]]+completed[[:space:]]*\)" \
		|| true
}

@test "#1317: no terminal status name appears in code of the four functions" {
	local fn body hits
	for fn in init_status update_progress sweep_implement_followups \
		warn_unswept_followups; do
		# Drop whole-line comments, then look for any terminal status name
		# as a word or a quoted literal (jq filters, case labels, tests).
		body=$(awk -v f="$fn" '$0 ~ "^"f"\\(\\)"{p=1} p{print} p&&/^\}$/{exit}' \
			"$BATCH_ORCHESTRATOR_SCRIPT" | grep -vE '^[[:space:]]*#')
		[[ -n "$body" ]]
		hits=$(printf '%s\n' "$body" | _terminal_literal_hits)
		if [[ -n "$hits" ]]; then
			echo "literal terminal status in $fn:" >&3
			echo "$hits" >&3
		fi
		[[ -z "$hits" ]]
	done
}

@test "#1361: static guard flags unquoted = / == / != completed and case completed), not \$completed or completed:" {
	local hits line
	for line in \
		'	if [[ $row_status == completed ]]; then' \
		'	if [[ $row_status = completed ]]; then' \
		'	if [[ $row_status != completed ]]; then' \
		'	case completed) echo done ;; esac'; do
		hits=$(printf '%s\n' "$line" | _terminal_literal_hits)
		[[ -n "$hits" ]] || fail "not flagged: $line"
	done
	hits=$(printf '%s\n' '	jq --argjson completed "$n" ".progress.completed = $completed"' \
		'	jq -n "{completed: 1}"' | _terminal_literal_hits)
	[[ -z "$hits" ]]
}

@test "#1363: batch_terminal_statuses_json emits the compact array with one jq call" {
	load_terminal_status_def

	local shim_dir
	shim_dir=$(install_jq_counting_shim)

	local out
	out=$(PATH="$shim_dir:$PATH" batch_terminal_statuses_json)

	[[ "$out" == '["completed","already_done","already_implemented"]' ]] \
		|| fail "unexpected output: $out"
	local calls
	calls=$(wc -l < "$TEST_TMP/jq-calls" | tr -d ' ')
	[[ "$calls" -eq 1 ]] || fail "expected 1 jq call, saw $calls"
}

@test "#1405: install_jq_counting_shim exits non-zero naming TEST_TMP when it is unset" {
	local saved_tmp="$TEST_TMP"
	unset TEST_TMP
	run install_jq_counting_shim
	TEST_TMP="$saved_tmp"

	[[ "$status" -ne 0 ]] || fail "expected non-zero status, got $status: $output"
	[[ "$output" == *TEST_TMP* ]] || fail "message does not name TEST_TMP: $output"
	[[ "$output" != *jq-shim* ]] || fail "shim path was printed: $output"
}

@test "#1376: load_terminal_status_def defines the json function after a partial load" {
	# Array and is_terminal_status already present, json function missing.
	BATCH_TERMINAL_STATUSES=(completed already_done already_implemented)
	is_terminal_status() { :; }
	! declare -F batch_terminal_statuses_json >/dev/null 2>&1 \
		|| fail "precondition: json function already defined"

	load_terminal_status_def

	declare -F batch_terminal_statuses_json >/dev/null 2>&1 \
		|| fail "batch_terminal_statuses_json not defined after load"
}

@test "#1317: is_terminal_status accepts exactly the terminal statuses" {
	local fn
	fn=$(_extract_function_body is_terminal_status "$BATCH_ORCHESTRATOR_SCRIPT")
	local s
	run bash -c '
		BATCH_TERMINAL_STATUSES=(completed already_done already_implemented)
		'"$fn"'
		for s in completed already_done already_implemented; do
			is_terminal_status "$s" || exit 1
		done
		for s in pending failed skipped merge_blocked ""; do
			is_terminal_status "$s" && exit 2
		done
		exit 0'
	[[ "$status" -eq 0 ]]
}
