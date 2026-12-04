#!/usr/bin/env bats
#
# test-full-suite-check.bats
# Crash-vs-failure classification for the informational Jest/npm full-suite
# check in implement-issue-orchestrator.sh (#977). Drives the REAL block,
# extracted from the orchestrator, over mocked runner output — a crashed
# runner (OOM / stack dump) must classify as unmeasured, not RED, and the
# captured detail must keep the cause line.

load 'helpers/test-helper.bash'

setup() {
	setup_test_env
	DEGRADED_STAGES=()
	COMMENT_FILE="$TEST_TMP/comment.txt"
	: > "$COMMENT_FILE"
	BASE_BRANCH=main
	branch_scope=typescript
	TEST_UNIT_CMD="bash $TEST_TMP/mock-runner.sh"
}

teardown() {
	teardown_test_env
}

# Extract the live npm full-suite block (from its opening `if` to the line
# before the BATS sibling's banner comment) and define it as a function.
_load_full_suite_block() {
	local orch="$BATS_TEST_DIRNAME/../implement-issue-orchestrator.sh"
	{
		echo '_full_suite_block() {'
		awk '
			/Running informational full-suite check/ { grab = 1; print "if true; then"; print; next }
			grab && /NON-BLOCKING FULL-SUITE BATS CHECK/ { exit }
			grab { print }
		' "$orch" | sed '$d' | sed '$d'
		echo '}'
	} > "$TEST_TMP/block.sh"
	# shellcheck disable=SC1091
	source "$TEST_TMP/block.sh"
	# Real helpers the block calls, extracted from the orchestrator.
	local fn
	for fn in _full_suite_runner_crashed _full_suite_cause_lines; do
		# shellcheck disable=SC1090
		source <(awk -v f="$fn" '$0 ~ "^"f"\\(\\) \\{" {g=1} g {print} g && /^}/ {exit}' "$orch")
	done

	log() { :; }
	log_warn() { :; }
	comment_issue() { printf '%s\n%s\n' "$1" "$2" >> "$COMMENT_FILE"; }
	# Mock bounded runner: run the command, capture output to $3, return rc.
	_run_bounded_process_group() {
		local out="$3"
		shift 3
		"$@" > "$out" 2>&1
	}
}

_write_runner() {
	local body="$1"
	printf '#!/usr/bin/env bash\n%s\n' "$body" > "$TEST_TMP/mock-runner.sh"
}

@test "block extraction finds the real full-suite check" {
	_load_full_suite_block
	grep -q '_run_bounded_process_group' "$TEST_TMP/block.sh"
	grep -q 'full_suite_red' "$TEST_TMP/block.sh"
}

@test "genuine Jest failure classifies RED with failing test names surfaced" {
	_write_runner 'cat <<OUT
 FAIL  src/services/crop.test.ts
  ● CropService › computes yield for wheat
    expect(received).toBe(expected)
Test Suites: 1 failed, 3 passed, 4 total
Tests:       1 failed, 20 passed, 21 total
OUT
exit 1'
	_load_full_suite_block
	_full_suite_block || true
	[[ " ${DEGRADED_STAGES[*]} " == *" test:full_suite_red "* ]]
	grep -q 'RED' "$COMMENT_FILE"
	grep -q 'computes yield for wheat' "$COMMENT_FILE"
}

@test "OOM crash dump classifies unmeasured, not RED, with FATAL ERROR surfaced" {
	_write_runner 'echo "FATAL ERROR: Reached heap limit Allocation failed - JavaScript heap out of memory"
for i in $(seq 1 30); do echo "$i: 0x1054e0bec Builtins_InterpreterEntryTrampoline [/opt/homebrew/Cellar/node/24.4.1/bin/node]"; done
exit 134'
	_load_full_suite_block
	_full_suite_block || true
	[[ " ${DEGRADED_STAGES[*]} " != *" test:full_suite_red "* ]]
	! grep -qw 'RED' "$COMMENT_FILE" || false
	! grep -qi 'review before merge' "$COMMENT_FILE" || false
	grep -qi 'unmeasured' "$COMMENT_FILE"
	grep -q 'FATAL ERROR' "$COMMENT_FILE"
}

@test "200 identical stack frames do not evict the cause line" {
	_write_runner 'echo "FATAL ERROR: Reached heap limit Allocation failed - JavaScript heap out of memory"
for i in $(seq 1 200); do echo "0x1054e0bec Builtins_InterpreterEntryTrampoline [/opt/homebrew/Cellar/node/24.4.1/bin/node]"; done
exit 134'
	_load_full_suite_block
	_full_suite_block || true
	grep -q 'FATAL ERROR' "$COMMENT_FILE"
	local frames
	frames=$(grep -c 'Builtins_InterpreterEntryTrampoline' "$COMMENT_FILE" || true)
	(( frames < 40 ))
}

@test "green run records no degraded stage and posts no comment" {
	_write_runner 'echo "Tests: 5 passed, 5 total"; exit 0'
	_load_full_suite_block
	_full_suite_block || true
	[ "${#DEGRADED_STAGES[@]}" -eq 0 ]
	[ ! -s "$COMMENT_FILE" ]
}

# =============================================================================
# GREEN BATS FULL SUITE SUPERSEDES bats_incomplete MARKS (#1152)
# =============================================================================

_load_bats_outcome_fns() {
	local orch="$BATS_TEST_DIRNAME/../implement-issue-orchestrator.sh"
	local fn
	for fn in _supersede_bats_incomplete_marks \
		_bats_full_suite_outcome _bats_full_suite_failure_count; do
		# shellcheck disable=SC1090
		source <(awk -v f="$fn" '$0 ~ "^"f"\\(\\) \\{" {g=1} g {print} g && /^}/ {exit}' "$orch")
	done
	log() { :; }
	log_warn() { :; }
	comment_issue() { printf '%s\n%s\n' "$1" "$2" >> "$COMMENT_FILE"; }
}

@test "green BATS full suite collapses bats_incomplete marks into exactly one superseded entry" {
	_load_bats_outcome_fns
	DEGRADED_STAGES=("test:bats_incomplete:iter=1" "test:other" \
		"test:bats_incomplete:iter=2")
	_bats_full_suite_outcome 0 "ok 1 a" "$TEST_TMP/log"
	[ "${#DEGRADED_STAGES[@]}" -eq 2 ]
	[ "${DEGRADED_STAGES[0]}" = "test:other" ]
	[ "${DEGRADED_STAGES[1]}" = "test:bats_incomplete_superseded" ]
	[ -s "$COMMENT_FILE" ]
	grep -q 'supersede' "$COMMENT_FILE"
}

@test "green BATS full suite syncs the superseded list to the status file" {
	_load_bats_outcome_fns
	STATUS_FILE="$TEST_TMP/status.json"
	echo '{"degraded_stages":["test:bats_incomplete:iter=1","test:other"]}' > "$STATUS_FILE"
	status_json_write() { local t; t=$(jq "$@" "$STATUS_FILE") && printf '%s' "$t" > "$STATUS_FILE"; }
	sync_status_to_log() { :; }
	DEGRADED_STAGES=("test:bats_incomplete:iter=1" "test:other")
	_bats_full_suite_outcome 0 "ok 1 a" "$TEST_TMP/log"
	[ "$(jq -c '.degraded_stages' "$STATUS_FILE")" = '["test:other","test:bats_incomplete_superseded"]' ]
}

@test "unmeasured BATS full suite leaves bats_incomplete marks intact and posts no supersede comment" {
	_load_bats_outcome_fns
	DEGRADED_STAGES=("test:bats_incomplete:iter=1")
	_bats_full_suite_outcome 1 "" "$TEST_TMP/log"
	[ "${DEGRADED_STAGES[0]}" = "test:bats_incomplete:iter=1" ]
	[ "${DEGRADED_STAGES[1]}" = "test:bats_full_suite_unmeasured" ]
	! grep -q 'supersede' "$COMMENT_FILE" || return 1
}

@test "red BATS full suite leaves bats_incomplete marks intact" {
	_load_bats_outcome_fns
	DEGRADED_STAGES=("test:bats_incomplete:iter=1")
	_bats_full_suite_outcome 1 "not ok 1 broken" "$TEST_TMP/log" r.sh x
	[ "${DEGRADED_STAGES[0]}" = "test:bats_incomplete:iter=1" ]
	[ "${DEGRADED_STAGES[1]}" = "test:bats_full_suite_red" ]
}

@test "timed-out BATS full suite leaves bats_incomplete marks intact" {
	_load_bats_outcome_fns
	DEGRADED_STAGES=("test:bats_incomplete:iter=1")
	_bats_full_suite_outcome 124 "" "$TEST_TMP/log"
	[ "${DEGRADED_STAGES[0]}" = "test:bats_incomplete:iter=1" ]
	[ "${DEGRADED_STAGES[1]}" = "test:bats_full_suite_timeout" ]
}

@test "green BATS full suite with empty DEGRADED_STAGES stays empty" {
	_load_bats_outcome_fns
	DEGRADED_STAGES=()
	_bats_full_suite_outcome 0 "ok 1 a" "$TEST_TMP/log"
	[ "${#DEGRADED_STAGES[@]}" -eq 0 ]
}

# =============================================================================
# DEFERRED-SUITE OUTCOME MARKS
# =============================================================================

@test "timed-out BATS full suite with the suite deferred adds the deferred mark" {
	_load_bats_outcome_fns
	BATS_SUITE_DEFERRED=true
	DEGRADED_STAGES=()
	_bats_full_suite_outcome 124 "" "$TEST_TMP/log"
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_full_suite_timeout "* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

@test "unmeasured BATS full suite with the suite deferred adds the deferred mark" {
	_load_bats_outcome_fns
	BATS_SUITE_DEFERRED=true
	DEGRADED_STAGES=()
	_bats_full_suite_outcome 1 "" "$TEST_TMP/log"
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_full_suite_unmeasured "* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

@test "green BATS full suite with the suite deferred adds no deferred mark" {
	_load_bats_outcome_fns
	BATS_SUITE_DEFERRED=true
	DEGRADED_STAGES=()
	_bats_full_suite_outcome 0 "ok 1 a" "$TEST_TMP/log"
	[[ " ${DEGRADED_STAGES[*]} " != *"bats_incomplete:deferred"* ]]
	[[ " ${DEGRADED_STAGES[*]} " != *"bats_full_suite_"* ]]
}

@test "timed-out BATS full suite without deferral adds no deferred mark" {
	_load_bats_outcome_fns
	BATS_SUITE_DEFERRED=false
	DEGRADED_STAGES=()
	_bats_full_suite_outcome 124 "" "$TEST_TMP/log"
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_full_suite_timeout "* ]]
	[[ " ${DEGRADED_STAGES[*]} " != *"bats_incomplete:deferred"* ]]
}

# =============================================================================
# ROOT tests/*.bats RUN (#1160)
# =============================================================================

# Load _run_root_bats_full_suite with a mock bounded runner that records the
# budget it was given and runs the mock command.
_load_root_run_fns() {
	_load_bats_outcome_fns
	local orch="$BATS_TEST_DIRNAME/../implement-issue-orchestrator.sh"
	# shellcheck disable=SC1090
	source <(awk '/^_run_root_bats_full_suite\(\) \{/ {g=1} g {print} g && /^}/ {exit}' "$orch")
	LOG_BASE="$TEST_TMP/logs"
	mkdir -p "$LOG_BASE/stages"
	BOUNDED_CALLS="$TEST_TMP/bounded-calls"
	: > "$BOUNDED_CALLS"
	next_stage_log() { echo "$1.log"; }
	_run_bounded_process_group() {
		local budget="$1" out="$3"
		shift 3
		printf '%s|%s\n' "$budget" "$*" >> "$BOUNDED_CALLS"
		"$@" > "$out" 2>&1
	}
	# Mock `bats` so no real suite runs; behaviour set via MOCK_BATS_RC/OUT.
	bats() { printf '%s\n' "${MOCK_BATS_OUT:-}"; return "${MOCK_BATS_RC:-0}"; }
}

@test "root run starts nothing when no tests/*.bats exists" {
	_load_root_run_fns
	_run_root_bats_full_suite bash
	[ ! -s "$BOUNDED_CALLS" ]
	[ "${#DEGRADED_STAGES[@]}" -eq 0 ]
}

@test "root run uses its own bound and stage log when tests/*.bats exists" {
	_load_root_run_fns
	mkdir tests
	: > tests/a.bats
	FULL_SUITE_ROOT_BATS_TIMEOUT=77
	MOCK_BATS_OUT="ok 1 a"
	_run_root_bats_full_suite bash
	[ "$(< "$BOUNDED_CALLS")" = "77|bats tests/" ]
	[ -f "$LOG_BASE/stages/bats_root_suite.log" ]
	grep -q 'exit code: 0' "$LOG_BASE/stages/bats_root_suite.log"
	[ "${#DEGRADED_STAGES[@]}" -eq 0 ]
}

@test "root run default bound is 600 seconds" {
	_load_root_run_fns
	mkdir tests
	: > tests/a.bats
	unset FULL_SUITE_ROOT_BATS_TIMEOUT
	_run_root_bats_full_suite bash
	[[ "$(< "$BOUNDED_CALLS")" == 600'|'* ]]
}

@test "failing root test records the red mark" {
	_load_root_run_fns
	mkdir tests
	: > tests/a.bats
	MOCK_BATS_RC=1
	MOCK_BATS_OUT="not ok 1 root broken"
	# The orchestrator runs without errexit; the mock's non-zero rc is data.
	set +e
	_run_root_bats_full_suite bash
	[ "${DEGRADED_STAGES[0]}" = "test:bats_full_suite_red" ]
	grep -q 'root broken' "$COMMENT_FILE"
}

@test "green root run does not supersede a runner timeout incomplete mark" {
	_load_root_run_fns
	mkdir tests
	: > tests/a.bats
	DEGRADED_STAGES=("test:bats_incomplete:deferred")
	MOCK_BATS_OUT="ok 1 a"
	_run_root_bats_full_suite bash
	[ "${DEGRADED_STAGES[*]}" = "test:bats_incomplete:deferred" ]
}

@test "orchestrator calls the root run after the runner-based check" {
	local orch="$BATS_TEST_DIRNAME/../implement-issue-orchestrator.sh"
	local runner_line root_line
	runner_line=$(grep -n '"\$bats_full_log" "\$bats_runner"' "$orch" | head -1 | cut -d: -f1)
	root_line=$(grep -n '^            _run_root_bats_full_suite "\$branch_scope"' "$orch" | head -1 | cut -d: -f1)
	[ -n "$runner_line" ]
	[ -n "$root_line" ]
	(( root_line > runner_line ))
}

@test "orchestrator starts the root run only inside the runner-exists guard" {
	local orch="$BATS_TEST_DIRNAME/../implement-issue-orchestrator.sh"
	local guard_line call_line fi_line
	guard_line=$(grep -n '^        if \[\[ -f "\$bats_runner" \]\]; then' "$orch" | head -1 | cut -d: -f1)
	call_line=$(grep -n '_run_root_bats_full_suite "\$branch_scope"' "$orch" | head -1 | cut -d: -f1)
	[ -n "$guard_line" ]
	[ -n "$call_line" ]
	# The first closing `fi` at guard indentation after the guard.
	fi_line=$(awk -v s="$guard_line" 'NR > s && /^        fi$/ {print NR; exit}' "$orch")
	(( call_line > guard_line ))
	(( call_line < fi_line ))
}

# =============================================================================
# DEFERRED MARK VERIFIED VIA CI (#1327)
# =============================================================================

# Load _verify_deferred_bats_via_ci with a stub read-mr-checks.sh that prints
# $TEST_TMP/checks.json. Log output is captured in $TEST_TMP/ci.log.
_load_ci_verify_fn() {
	local orch="$BATS_TEST_DIRNAME/../implement-issue-orchestrator.sh"
	# shellcheck disable=SC1090
	source <(awk '/^_verify_deferred_bats_via_ci\(\) \{/ {g=1} g {print} g && /^}/ {exit}' "$orch")
	PLATFORM_DIR="$TEST_TMP/platform"
	mkdir -p "$PLATFORM_DIR"
	cat > "$PLATFORM_DIR/read-mr-checks.sh" <<'STUB'
#!/usr/bin/env bash
cat "$TEST_TMP/checks.json"
STUB
	chmod +x "$PLATFORM_DIR/read-mr-checks.sh"
	export TEST_TMP
	: > "$TEST_TMP/ci.log"
	log() { printf '%s\n' "$*" >> "$TEST_TMP/ci.log"; }
	log_warn() { printf '%s\n' "$*" >> "$TEST_TMP/ci.log"; }
	sleep() { :; }
	export BATS_CI_WAIT_MAX=0 CI_FIX_RERUN_POLL_INTERVAL=0
	unset BATS_CI_CHECK_PATTERN
	DEGRADED_STAGES=("test:bats_full_suite_timeout" "test:bats_incomplete:deferred")
}

_ci_checks() {
	printf '{"head_sha":"abc","checks":[%s]}' "$1" > "$TEST_TMP/checks.json"
}

_ci_check() {
	printf '{"name":"%s","status":"%s","conclusion":"%s"}' "$1" "$2" "$3"
}

@test "deferred mark cleared when all matching BATS CI checks are green" {
	_load_ci_verify_fn
	_ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' completed success),$(_ci_check 'Bats Suite (shard 2/4)' completed success),$(_ci_check Lint completed failure)"
	_verify_deferred_bats_via_ci 7 || true
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_incomplete:deferred"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_deferred_ci_verified"* ]]
}

@test "deferred mark kept when a matching BATS CI check failed" {
	_load_ci_verify_fn
	_ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' completed success),$(_ci_check 'Bats Suite (shard 2/4)' completed failure)"
	_verify_deferred_bats_via_ci 7 || true
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_deferred_ci_verified"* ]]
	grep -qiE 'fail' "$TEST_TMP/ci.log"
}

@test "deferred mark kept when no check matches the BATS pattern" {
	_load_ci_verify_fn
	_ci_checks "$(_ci_check Lint completed success)"
	_verify_deferred_bats_via_ci 7 || true
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_deferred_ci_verified"* ]]
	grep -qiE 'no .*(check|match)|absent|none' "$TEST_TMP/ci.log"
}

@test "deferred mark kept when the checks list is empty" {
	_load_ci_verify_fn
	_ci_checks ""
	_verify_deferred_bats_via_ci 7 || true
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

@test "deferred mark kept when a matching check stays pending past the wait cap" {
	_load_ci_verify_fn
	_ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' completed success),$(_ci_check 'Bats Suite (shard 2/4)' in_progress '')"
	_verify_deferred_bats_via_ci 7 || true
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_deferred_ci_verified"* ]]
	grep -qiE 'pending|in_progress|still running|wait' "$TEST_TMP/ci.log"
}

@test "pending check that turns green within the wait cap clears the mark" {
	_load_ci_verify_fn
	export BATS_CI_WAIT_MAX=60
	_ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' in_progress '')"
	# Each poll sleeps; flip the checks to green on the first sleep.
	sleep() { _ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"; }
	_verify_deferred_bats_via_ci 7 || true
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_incomplete:deferred"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_deferred_ci_verified"* ]]
}

@test "BATS_CI_CHECK_PATTERN overrides the default check-name pattern" {
	_load_ci_verify_fn
	export BATS_CI_CHECK_PATTERN="unit-tests"
	_ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' completed success),$(_ci_check 'unit-tests' completed success)"
	_verify_deferred_bats_via_ci 7 || true
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_incomplete:deferred"* ]]
	# With the default-matching check failing, the override still ignores it.
	DEGRADED_STAGES=("test:bats_incomplete:deferred")
	_ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' completed failure),$(_ci_check 'unit-tests' completed success)"
	_verify_deferred_bats_via_ci 7 || true
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_incomplete:deferred"* ]]
}

@test "invalid BATS_CI_CHECK_PATTERN returns 1 at once, names the pattern and never sleeps" {
	_load_ci_verify_fn
	_fake_clock
	export BATS_CI_WAIT_MAX=600 CI_FIX_RERUN_POLL_INTERVAL=5
	export BATS_CI_CHECK_PATTERN='bats[unclosed'
	_ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	local rc=0
	_verify_deferred_bats_via_ci 7 || rc=$?
	[ "$rc" -eq 1 ]
	[[ "$BATS_CI_VERIFY_REASON" == *"bats[unclosed"* ]]
	[[ "$BATS_CI_VERIFY_REASON" == *"invalid"* ]]
	# No polling: zero sleeps and the whole wait cap untouched.
	[ "$(_slept_total)" -eq 0 ]
	[ "$FAKE_NOW" -eq 1000 ]
	# The deferred mark stands.
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred"* ]]
}

@test "non-deferred incomplete marks are untouched by the CI verification" {
	_load_ci_verify_fn
	DEGRADED_STAGES=("test:bats_incomplete:iter=1" "test:bats_incomplete:wall_timeout")
	_ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	_verify_deferred_bats_via_ci 7 || true
	[ "${DEGRADED_STAGES[*]}" = "test:bats_incomplete:iter=1 test:bats_incomplete:wall_timeout" ]
}

@test "other degraded marks survive when the deferred mark is cleared" {
	_load_ci_verify_fn
	DEGRADED_STAGES=("test:other" "test:bats_incomplete:deferred")
	_ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	_verify_deferred_bats_via_ci 7 || true
	[[ " ${DEGRADED_STAGES[*]} " == *" test:other "* ]]
}

# =============================================================================
# HEAD SHA HANDLING IN CI VERIFICATION (#1370)
# =============================================================================

# Checks JSON with an explicit head_sha (null when $1 is "null").
_ci_checks_at() {
	local head="$1" checks="$2"
	if [[ "$head" == "null" ]]; then
		printf '{"head_sha":null,"checks":[%s]}' "$checks" > "$TEST_TMP/checks.json"
	else
		printf '{"head_sha":"%s","checks":[%s]}' "$head" "$checks" > "$TEST_TMP/checks.json"
	fi
}

@test "null head_sha with empty checks gives none immediately without sleeping" {
	_load_ci_verify_fn
	export BATS_CI_WAIT_MAX=2
	: > "$TEST_TMP/sleeps"
	sleep() { echo "$*" >> "$TEST_TMP/sleeps"; }
	_ci_checks_at null ""
	_verify_deferred_bats_via_ci 7 abc || true
	[ ! -s "$TEST_TMP/sleeps" ]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
	[[ "$BATS_CI_VERIFY_REASON" == *"no CI check"* ]]
}

@test "non-null head differing from the passed sha with empty checks is a mismatch, not none" {
	_load_ci_verify_fn
	_ci_checks_at def ""
	_verify_deferred_bats_via_ci 7 abc || true
	[[ "$BATS_CI_VERIFY_REASON" == *"head mismatch: local abc vs PR def"* ]]
	[[ "$BATS_CI_VERIFY_REASON" != *"no CI check"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

@test "head mismatch is never reported as still pending and blocks after the mismatch wait" {
	_load_ci_verify_fn
	export BATS_CI_WAIT_MAX=600 BATS_CI_HEAD_MISMATCH_WAIT=0
	_ci_checks_at def "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	_verify_deferred_bats_via_ci 7 abc || true
	[[ "$BATS_CI_VERIFY_REASON" == *"head mismatch: local abc vs PR def"* ]]
	[[ "$BATS_CI_VERIFY_REASON" != *"still pending"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

@test "head that catches up within the mismatch wait lets the checks decide" {
	_load_ci_verify_fn
	export BATS_CI_WAIT_MAX=600 BATS_CI_HEAD_MISMATCH_WAIT=60
	_ci_checks_at def "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	sleep() { _ci_checks_at abc "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"; }
	_verify_deferred_bats_via_ci 7 abc || true
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_incomplete:deferred"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_deferred_ci_verified"* ]]
}

@test "with a sha, green checks on a different head_sha do not clear the mark" {
	_load_ci_verify_fn
	_ci_checks_at def "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	export BATS_CI_HEAD_MISMATCH_WAIT=0
	_verify_deferred_bats_via_ci 7 abc || true
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_deferred_ci_verified"* ]]
	[[ "$BATS_CI_VERIFY_REASON" == *"head mismatch: local abc vs PR def"* ]]
}

@test "with a sha, green checks on a matching head_sha clear the mark" {
	_load_ci_verify_fn
	_ci_checks_at abc "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	_verify_deferred_bats_via_ci 7 abc || true
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_incomplete:deferred"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_deferred_ci_verified"* ]]
}

# Fake clock: sleep advances it, date prints it, so the mismatch wait is
# measured in simulated seconds and records every requested sleep.
_fake_clock() {
	FAKE_NOW=1000
	: > "$TEST_TMP/sleeps"
	date() { echo "$FAKE_NOW"; }
	sleep() { echo "$*" >> "$TEST_TMP/sleeps"; FAKE_NOW=$((FAKE_NOW + $1)); }
}

_slept_total() { awk '{s += $1} END {print s + 0}' "$TEST_TMP/sleeps"; }

@test "head mismatch sleeps no longer than BATS_CI_HEAD_MISMATCH_WAIT" {
	_load_ci_verify_fn
	_fake_clock
	export BATS_CI_WAIT_MAX=600 BATS_CI_HEAD_MISMATCH_WAIT=10 CI_FIX_RERUN_POLL_INTERVAL=5
	_ci_checks_at def "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	_verify_deferred_bats_via_ci 7 abc || true
	local total
	total=$(_slept_total)
	[ "$total" -gt 0 ]
	[ "$total" -le 10 ]
	[[ "$BATS_CI_VERIFY_REASON" == *"head mismatch: local abc vs PR def"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

@test "head mismatch with poll interval above the wait never sleeps past the wait" {
	_load_ci_verify_fn
	_fake_clock
	export BATS_CI_WAIT_MAX=600 BATS_CI_HEAD_MISMATCH_WAIT=10 CI_FIX_RERUN_POLL_INTERVAL=15
	_ci_checks_at def "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	_verify_deferred_bats_via_ci 7 abc || true
	local total
	total=$(_slept_total)
	[ "$total" -gt 0 ]
	[ "$total" -le 10 ]
	[[ "$BATS_CI_VERIFY_REASON" == *"head mismatch: local abc vs PR def"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

@test "head mismatch with wait above BATS_CI_WAIT_MAX never sleeps past the cap" {
	_load_ci_verify_fn
	_fake_clock
	export BATS_CI_WAIT_MAX=20 BATS_CI_HEAD_MISMATCH_WAIT=600 CI_FIX_RERUN_POLL_INTERVAL=15
	_ci_checks_at def "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	_verify_deferred_bats_via_ci 7 abc || true
	local total
	total=$(_slept_total)
	[ "$total" -gt 0 ]
	[ "$total" -le 20 ]
	[[ "$BATS_CI_VERIFY_REASON" == *"head mismatch: local abc vs PR def"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

@test "head that catches up after some mismatch sleeps clears the mark" {
	_load_ci_verify_fn
	_fake_clock
	export BATS_CI_WAIT_MAX=600 BATS_CI_HEAD_MISMATCH_WAIT=30 CI_FIX_RERUN_POLL_INTERVAL=5
	_ci_checks_at def "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	sleep() {
		echo "$*" >> "$TEST_TMP/sleeps"
		FAKE_NOW=$((FAKE_NOW + $1))
		if [ "$(wc -l < "$TEST_TMP/sleeps")" -ge 2 ]; then
			_ci_checks_at abc "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
		fi
	}
	_verify_deferred_bats_via_ci 7 abc
	[ "$(_slept_total)" -le 30 ]
	[[ " ${DEGRADED_STAGES[*]} " != *"test:bats_incomplete:deferred"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_deferred_ci_verified"* ]]
}

@test "non-numeric BATS_CI_HEAD_MISMATCH_WAIT falls back to the 60 second default" {
	_load_ci_verify_fn
	_fake_clock
	export BATS_CI_WAIT_MAX=600 BATS_CI_HEAD_MISMATCH_WAIT=abc CI_FIX_RERUN_POLL_INTERVAL=15
	_ci_checks_at def "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	_verify_deferred_bats_via_ci 7 abc || true
	[ "$(_slept_total)" -eq 60 ]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

# =============================================================================
# PATTERN VALIDATION, UNREADABLE HEAD, SKIPPED/NEUTRAL (#1372)
# =============================================================================

@test "invalid BATS_CI_CHECK_PATTERN returns 1 at once naming the pattern, no sleep" {
	_load_ci_verify_fn
	export BATS_CI_WAIT_MAX=600 BATS_CI_CHECK_PATTERN='bats[('
	: > "$TEST_TMP/sleeps"
	sleep() { echo "$*" >> "$TEST_TMP/sleeps"; }
	_ci_checks "$(_ci_check 'Bats Suite' completed success)"
	run _verify_deferred_bats_via_ci 7
	[ "$status" -eq 1 ]
	_verify_deferred_bats_via_ci 7 || true
	[ ! -s "$TEST_TMP/sleeps" ]
	[[ "$BATS_CI_VERIFY_REASON" == *"bats[("* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

@test "null head_sha with checks present reports PR head unreadable" {
	_load_ci_verify_fn
	_ci_checks_at null "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	_verify_deferred_bats_via_ci 7 abc || true
	[[ "$BATS_CI_VERIFY_REASON" == *"PR head unreadable"* ]]
	[[ "$BATS_CI_VERIFY_REASON" != *"head mismatch"* ]]
	[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
}

@test "real differing head_sha with checks present still reports head mismatch" {
	_load_ci_verify_fn
	_ci_checks_at def "$(_ci_check 'Bats Suite (shard 1/4)' completed success)"
	_verify_deferred_bats_via_ci 7 abc || true
	[[ "$BATS_CI_VERIFY_REASON" == *"head mismatch: local abc vs PR def"* ]]
	[[ "$BATS_CI_VERIFY_REASON" != *"unreadable"* ]]
}

@test "skipped and neutral matching checks count as failed" {
	_load_ci_verify_fn
	local conclusion
	for conclusion in skipped neutral; do
		DEGRADED_STAGES=("test:bats_incomplete:deferred")
		_ci_checks "$(_ci_check 'Bats Suite (shard 1/4)' completed success),$(_ci_check 'Bats Suite (shard 2/4)' completed "$conclusion")"
		_verify_deferred_bats_via_ci 7 || true
		[[ " ${DEGRADED_STAGES[*]} " == *" test:bats_incomplete:deferred "* ]]
		[[ "$BATS_CI_VERIFY_REASON" == *"failed"* ]]
	done
}

@test "function header documents that skipped and neutral count as failed" {
	local orch="$BATS_TEST_DIRNAME/../implement-issue-orchestrator.sh"
	local hdr
	hdr=$(awk '/^# _verify_deferred_bats_via_ci PR/ {g=1} g && /^_verify_deferred_bats_via_ci\(\)/ {exit} g {print}' "$orch")
	[[ "$hdr" == *"skipped and neutral"* ]]
	[[ "$hdr" == *"failed"* ]]
}
