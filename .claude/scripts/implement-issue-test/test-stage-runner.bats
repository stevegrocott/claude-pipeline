#!/usr/bin/env bats
#
# test-stage-runner.bats
# Tests for the run_stage function
#

load 'helpers/test-helper.bash'

setup() {
    setup_test_env
    install_mocks
    install_decide_scripts

    # Set required variables
    export ISSUE_NUMBER=123
    export BASE_BRANCH=test
    export STATUS_FILE="$TEST_TMP/status.json"
    export LOG_BASE="$TEST_TMP/logs/test"
    export LOG_FILE="$LOG_BASE/orchestrator.log"
    export STAGE_COUNTER=0
    export _CONSECUTIVE_TIMEOUTS=0
    export SCHEMA_DIR="$TEST_TMP/schemas"

    mkdir -p "$LOG_BASE/stages" "$LOG_BASE/context"
    mkdir -p "$SCHEMA_DIR"

    # Create a valid test schema
    cat > "$SCHEMA_DIR/test-schema.json" << 'EOF'
{
    "type": "object",
    "properties": {
        "status": {"type": "string"},
        "result": {"type": "string"}
    }
}
EOF

    # Source the orchestrator functions
    source_orchestrator_functions
}

teardown() {
    teardown_test_env
}

# =============================================================================
# PORTABLE TIMEOUT — EXIT-124 SEMANTICS
#
# _timeout_perl_fallback is always defined in the orchestrator (regardless of
# host binaries) so BATS can call it directly to verify that the perl path
# exits 124 on timeout and passes through command exit codes on success.
# =============================================================================

@test "perl fallback exits 124 when command times out" {
    run _timeout_perl_fallback 1 sleep 5
    [ "$status" -eq 124 ]
}

@test "perl fallback leaves no surviving backgrounded child after timing out" {
    local pid_file="$TEST_TMP/bg.pid"
    # Not under `run`: its output capture masks a surviving orphan, which
    # made this assertion pass against the unfixed implementation.
    local rc=0
    _timeout_perl_fallback 1 bash -c \
        'sleep 30 & echo $! > "$1"; wait' _ "$pid_file" \
        >/dev/null 2>&1 </dev/null || rc=$?
    [ "$rc" -eq 124 ]
    [ -s "$pid_file" ]

    local bg_pid
    bg_pid=$(< "$pid_file")
    # Allow the signal a moment to land before asserting the child is gone.
    local i
    for i in {1..20}; do
        kill -0 "$bg_pid" 2>/dev/null || break
        sleep 0.1
    done
    if kill -0 "$bg_pid" 2>/dev/null; then
        kill "$bg_pid" 2>/dev/null
        echo "backgrounded child $bg_pid survived the timeout" >&2
        return 1
    fi
}

@test "perl fallback exits 0 when command completes within timeout" {
    run _timeout_perl_fallback 5 true
    [ "$status" -eq 0 ]
}

@test "perl fallback passes through non-zero exit code on success" {
    run _timeout_perl_fallback 5 bash -c "exit 42"
    [ "$status" -eq 42 ]
}

@test "run_stage kills a backgrounded grandchild when the stage times out (#1332)" {
    local pid_file="$TEST_TMP/grandchild.pid"
    mkdir -p "$TEST_TMP/hangbin"
    cat > "$TEST_TMP/hangbin/claude" <<EOS
#!/usr/bin/env bash
sleep 60 &
echo \$! > "$pid_file"
wait
EOS
    chmod +x "$TEST_TMP/hangbin/claude"
    export PATH="$TEST_TMP/hangbin:$PATH"
    CLAUDE_CLI="$TEST_TMP/hangbin/claude"

    # A timeout wrapper that enforces nothing (models the wrapper dying):
    # only run_stage's own watchdog and final reap can now kill the tree.
    timeout() { shift; "$@"; }

    # Not under `run`: its capture pipe would mask a surviving orphan.
    run_stage "test" "prompt" "test-schema.json" "" "" 2 >/dev/null 2>&1 </dev/null || true
    [ -s "$pid_file" ] || fail "mock claude never started its grandchild"

    local bg_pid i
    bg_pid=$(< "$pid_file")
    for i in {1..30}; do
        kill -0 "$bg_pid" 2>/dev/null || break
        sleep 0.1
    done
    if kill -0 "$bg_pid" 2>/dev/null; then
        kill -KILL "$bg_pid" 2>/dev/null
        fail "backgrounded grandchild $bg_pid survived stage timeout"
    fi
}

# =============================================================================
# SCHEMA VALIDATION
# =============================================================================

@test "run_stage fails with missing schema file" {
    run run_stage "test-stage" "test prompt" "nonexistent.json"

    # Never inspect the raw exit code (documented run_stage contract) —
    # assert on the emitted stage_result envelope instead.
    local emitted_envelope
    emitted_envelope=$(printf '%s' "$output" | grep '^{' | tail -1)
    [ -n "$emitted_envelope" ] || \
        fail "Expected run_stage to emit a stage_result envelope; got: $output"

    local envelope_status
    envelope_status=$(printf '%s' "$emitted_envelope" | jq -r '.status')
    [ "$envelope_status" = "error" ] || \
        fail "Expected envelope status=error, got: $envelope_status"

    # New stage_result envelope reports error_kind="schema_not_found"
    # (snake_case; see schemas/stage-result.json enum).
    local error_kind
    error_kind=$(printf '%s' "$emitted_envelope" | jq -r '.error_kind // empty')
    [ "$error_kind" = "schema_not_found" ] || \
        fail "Expected error_kind=schema_not_found, got: $error_kind"
}

@test "run_stage uses correct schema file" {
    # Create mock response file
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    echo '{"result":"ok","structured_output":{"status":"success","result":"done"}}' > "$MOCK_CLAUDE_RESPONSE"

    run run_stage "test-stage" "test prompt" "test-schema.json"
    [ "$status" -eq 0 ] || fail "run_stage failed: $output"

    # Check that the stage log was created
    local stage_log
    stage_log=$(ls "$LOG_BASE/stages/"*.log 2>/dev/null | head -1)
    [ -n "$stage_log" ]
}

# Issue #1074: an exported CLAUDE_CLI must not defeat the PATH mock claude.
@test "run_stage calls the PATH mock when CLAUDE_CLI was exported (#1074)" {
    local standin="$TEST_TMP/standin-claude"
    local marker="$TEST_TMP/standin-ran"
    printf '#!/usr/bin/env bash\ntouch "%s"\nexit 1\n' "$marker" > "$standin"
    chmod +x "$standin"

    # Simulate the leaked env a batch launch hands to bats, then re-run the
    # scrub the way every suite's setup() does.
    local outer_tmp="$TEST_TMP"
    export CLAUDE_CLI="$standin"
    setup_test_env
    rm -rf "$TEST_TMP"
    TEST_TMP="$outer_tmp"
    cd "$TEST_TMP" || fail "cd failed"
    # The orchestrator defaults CLAUDE_CLI to the bare command name.
    CLAUDE_CLI="${CLAUDE_CLI:-claude}"

    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    echo '{"result":"ok","structured_output":{"status":"success","result":"done"}}' > "$MOCK_CLAUDE_RESPONSE"

    run run_stage "test-stage" "test prompt" "test-schema.json"
    [ "$status" -eq 0 ] || fail "run_stage failed: $output"
    [[ ! -e "$marker" ]] || fail "stand-in CLAUDE_CLI ran despite the scrub"
    [[ "$output" == *'"status":"success"'* ]] || \
        fail "PATH mock result missing from output: $output"
}

# =============================================================================
# STAGE COUNTER AND LOGGING
# =============================================================================

@test "next_stage_log increments counter" {
    # Note: next_stage_log increments STAGE_COUNTER, but when called in a
    # subshell (via command substitution), the increment is lost to the parent.
    # This tests the function's output format, not the counter persistence.
    # Each call in a subshell sees its own incremented value.
    STAGE_COUNTER=0
    local log1
    log1=$(next_stage_log "setup")
    [ "$log1" = "01-setup.log" ]

    # For sequential numbering, we'd need to call without subshell
    # or increment manually. Test direct call instead:
    STAGE_COUNTER=1
    local log2
    log2=$(next_stage_log "implement")
    [ "$log2" = "02-implement.log" ]

    STAGE_COUNTER=2
    local log3
    log3=$(next_stage_log "review")
    [ "$log3" = "03-review.log" ]
}

@test "next_stage_log pads single digits" {
    STAGE_COUNTER=8
    local log
    log=$(next_stage_log "test")
    [ "$log" = "09-test.log" ]
}

@test "next_stage_log handles double digits" {
    STAGE_COUNTER=99
    local log
    log=$(next_stage_log "test")
    [ "$log" = "100-test.log" ]
}

# =============================================================================
# LOG FUNCTIONS
# =============================================================================

@test "log writes to log file" {
    log "Test message"
    grep -q "Test message" "$LOG_FILE"
}

@test "log includes timestamp" {
    log "Test message"
    # ISO 8601 format: YYYY-MM-DDTHH:MM:SS+TZ
    grep -qE '\[[0-9]{4}-[0-9]{2}-[0-9]{2}T' "$LOG_FILE"
}

@test "log_error writes to log file" {
    log_error "Error message" 2>/dev/null
    grep -q "ERROR: Error message" "$LOG_FILE"
}

# =============================================================================
# STRUCTURED OUTPUT EXTRACTION
# =============================================================================

@test "run_stage extracts structured_output" {
    # Create mock response file
    local mock_response="$TEST_TMP/mock-response.json"
    echo '{"result":"verbose text","structured_output":{"status":"success","data":"extracted"}}' > "$mock_response"

    # Override timeout and claude to return mock response directly
    timeout() {
        shift  # skip timeout value
        # Instead of running claude, just output mock response
        cat "$mock_response"
    }
    export -f timeout

    local result
    # run_stage outputs log lines followed by JSON on the last line
    # Extract just the JSON line (starts with '{')
    result=$(run_stage "test" "prompt" "test-schema.json" | grep '^{')
    [ -n "$result" ] || fail "run_stage returned no JSON output"

    # Envelope: .status reflects run-level outcome; .output carries the
    # parsed structured output from the agent (issue #178 PR-A).
    local extracted_status
    extracted_status=$(echo "$result" | jq -r '.output.status')
    [ "$extracted_status" = "success" ]
}

@test "run_stage returns error for missing structured_output" {
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    echo '{"result":"no structured output"}' > "$MOCK_CLAUDE_RESPONSE"

    run run_stage "test" "prompt" "test-schema.json"
    [ "$(printf "%s" "$output" | grep "^{" | tail -1 | jq -r ".status // empty")" = "error" ]
    # Envelope reports error_kind="no_structured_output" (snake_case enum).
    [[ "$output" == *"no_structured_output"* ]]
}

@test "run_stage classifies an API-error envelope as api_error" {
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    echo '{"is_error":true,"api_error_status":500,"result":"API Error: 500 internal"}' \
        > "$MOCK_CLAUDE_RESPONSE"

    export API_ERROR_RETRY_WAIT=0

    run run_stage "test" "prompt" "test-schema.json"
    # The first pass is classified api_error (not no_structured_output) and
    # decide-action.sh answers retry_same (task 2), after the back-off.
    [[ "$output" == *"API error envelope"* \
        && "$output" == *"action=retry_same"* ]] \
        || fail "Expected first-pass api_error classification; got: $output"
    [[ "$output" != *"Diagnostic fallback failure"* ]] \
        || fail "API error must not fall through to no_structured_output: $output"
}

@test "detect_api_error matches terminal_reason api_error without a status" {
    run detect_api_error '{"is_error":true,"terminal_reason":"api_error","result":"boom"}'
    [ "$status" -eq 0 ]
}

@test "detect_api_error matches a Failed to authenticate result" {
    run detect_api_error '{"is_error":true,"result":"Failed to authenticate. Token expired"}'
    [ "$status" -eq 0 ]
}

@test "detect_api_error does not match a mid-text Failed to authenticate" {
    run detect_api_error '{"is_error":true,"result":"Step 2: Failed to authenticate was logged"}'
    [ "$status" -eq 1 ]
}

@test "detect_api_error ignores terminal_reason api_error when is_error is false" {
    run detect_api_error '{"is_error":false,"terminal_reason":"api_error","result":"ok"}'
    [ "$status" -eq 1 ]
}

@test "run_stage waits API_ERROR_RETRY_WAIT seconds before an api_error retry_same" {
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    echo '{"is_error":true,"api_error_status":500,"result":"API Error: 500 internal"}' \
        > "$MOCK_CLAUDE_RESPONSE"
    export API_ERROR_RETRY_WAIT=7

    # Shadow sleep with a recorder so the test neither waits nor guesses.
    mkdir -p "$TEST_TMP/sleepbin"
    printf '#!/usr/bin/env bash\necho "$1" >> "%s/sleeps"\n' "$TEST_TMP" \
        > "$TEST_TMP/sleepbin/sleep"
    chmod +x "$TEST_TMP/sleepbin/sleep"
    PATH="$TEST_TMP/sleepbin:$PATH" run run_stage "test" "prompt" "test-schema.json"

    [[ "$output" == *"waiting 7s before same-model retry"* ]] \
        || fail "Expected api_error back-off log; got: $output"
    grep -qx '7' "$TEST_TMP/sleeps" \
        || fail "sleep 7 not invoked; sleeps: $(cat "$TEST_TMP/sleeps" 2>/dev/null)"
}

@test "retry also an API error fails with api_error, no third dispatch (#1072)" {
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    echo '{"is_error":true,"api_error_status":500,"result":"API Error: 500 internal"}' \
        > "$MOCK_CLAUDE_RESPONSE"
    export API_ERROR_RETRY_WAIT=0

    run run_stage "test" "prompt" "test-schema.json"

    [ "$status" -ne 0 ]
    [ "$(printf '%s' "$output" | grep '^{' | tail -1 | jq -r '.error_kind')" = "api_error" ] \
        || fail "Expected error_kind api_error; got: $output"
    [ "$(printf '%s' "$output" | grep -c 'action=retry_same')" = "1" ] \
        || fail "Expected exactly one retry_same dispatch; got: $output"
    [[ "$output" == *"Stage bailed: api_error: repeated API failure"* ]] \
        || fail "Expected the api_error bail line; got: $output"
    [[ "$output" != *"action=escalate"* ]] \
        || fail "api_error must not escalate: $output"
}

@test "run_stage succeeds when the API error clears on the retry (#1091)" {
    local counter_file="$TEST_TMP/call-counter.txt"
    printf '0' > "$counter_file"
    export API_ERROR_RETRY_WAIT=0
    timeout() {
        shift  # timeout value
        shift  # env
        shift  # -u
        shift  # CLAUDECODE
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        echo "$@" > "$TEST_TMP/call-$n-args.txt"
        if (( n == 1 )); then
            echo '{"is_error":true,"api_error_status":500,"result":"API Error: 500 internal"}'
        else
            echo '{"result":"ok","structured_output":{"status":"success"}}'
        fi
    }
    export -f timeout
    export counter_file

    run run_stage "test" "prompt" "test-schema.json"

    [ "$status" -eq 0 ] || fail "run_stage failed: $output"
    [ "$(cat "$counter_file")" = "2" ] \
        || fail "Expected exactly two dispatches, got: $(cat "$counter_file")"

    # Both dispatches stay on the same model (retry_same, no escalation).
    local first_model second_model
    first_model=$(grep -o -- '--model [a-z]*' "$TEST_TMP/call-1-args.txt")
    second_model=$(grep -o -- '--model [a-z]*' "$TEST_TMP/call-2-args.txt")
    [ -n "$first_model" ] || fail "no --model in first call"
    [ "$first_model" = "$second_model" ] \
        || fail "model changed on retry: $first_model -> $second_model"

    [ "$(printf '%s' "$output" | grep -c 'action=retry_same')" = "1" ] \
        || fail "Expected exactly one retry_same; got: $output"
    [[ "$output" != *"Stage bailed"* ]] \
        || fail "must not bail when the retry succeeds: $output"
    if [[ -f "$STATUS_FILE" ]]; then
        [ "$(jq 'has("api_error_halt")' "$STATUS_FILE")" = "false" ] \
            || fail "api_error_halt must not be recorded: $(cat "$STATUS_FILE")"
    fi
}

# _assert_api_error_envelope — run_stage on the envelope in $1 must classify
# it api_error: one retry_same, a bail, and never an escalation.
_assert_api_error_envelope() {
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    printf '%s\n' "$1" > "$MOCK_CLAUDE_RESPONSE"
    export API_ERROR_RETRY_WAIT=0

    run run_stage "test" "prompt" "test-schema.json"

    [ "$status" -ne 0 ]
    [ "$(printf '%s' "$output" | grep '^{' | tail -1 | jq -r '.error_kind')" = "api_error" ] \
        || fail "Expected error_kind api_error; got: $output"
    [ "$(printf '%s' "$output" | grep -c 'action=retry_same')" = "1" ] \
        || fail "Expected exactly one retry_same; got: $output"
    [[ "$output" == *"Stage bailed: api_error: repeated API failure"* ]] \
        || fail "Expected the api_error bail line; got: $output"
    [[ "$output" != *"action=escalate"* ]] \
        || fail "api_error must not escalate: $output"
    [[ "$output" != *"Diagnostic fallback failure"* ]] \
        || fail "must not fall through to no_structured_output: $output"
}

@test "run_stage handles the #1072 incident 403 envelope as api_error" {
    _assert_api_error_envelope '{"type":"result","subtype":"success","is_error":true,"api_error_status":403,"terminal_reason":"api_error","result":"Failed to authenticate. API Error: 403 forbidden"}'
}

@test "run_stage handles the no-status expired-login envelope as api_error" {
    _assert_api_error_envelope '{"type":"result","subtype":"success","is_error":true,"terminal_reason":"api_error","result":"Failed to authenticate: OAuth session expired and could not be refreshed"}'
}

@test "run_stage handles an expired-login envelope without terminal_reason as api_error" {
    _assert_api_error_envelope '{"type":"result","subtype":"success","is_error":true,"result":"Failed to authenticate: OAuth session expired and could not be refreshed"}'
}

@test "run_stage leaves a successful stage mentioning Failed to authenticate alone" {
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    echo '{"is_error":false,"result":"Failed to authenticate was fixed","structured_output":{"status":"success","summary":"ok"}}' \
        > "$MOCK_CLAUDE_RESPONSE"
    export API_ERROR_RETRY_WAIT=0

    run run_stage "test" "prompt" "test-schema.json"

    [ "$status" -eq 0 ]
    [[ "$output" != *"API error envelope"* ]] \
        || fail "success envelope misclassified: $output"
}

@test "run_stage keeps rate_limit ahead of api_error for a 429 envelope" {
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    echo '{"is_error":true,"api_error_status":429,"result":"API Error: 429 too many requests, retry-after 1"}' \
        > "$MOCK_CLAUDE_RESPONSE"

    run run_stage "test" "prompt" "test-schema.json"
    [[ "$output" != *"API error envelope"* ]] \
        || fail "429 must be rate_limit, not api_error: $output"
    [[ "$output" == *"rate_limit"* || "$output" == *"Rate limit"* \
        || "$output" == *"rate limit"* ]] \
        || fail "Expected rate_limit handling; got: $output"
}

@test "run_stage waits out a usage-limit envelope, retries same model (#1088)" {
    local counter_file="$TEST_TMP/ul-counter.txt"
    local sleeps="$TEST_TMP/ul-sleeps.txt"
    local claude_calls="$TEST_TMP/ul-calls.txt"
    printf '0' > "$counter_file"
    export counter_file sleeps claude_calls
    timeout() {
        shift; shift; shift; shift
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        echo "$@" >> "$claude_calls"
        if (( n == 1 )); then
            echo '{"type":"result","subtype":"success","is_error":true,"api_error_status":429,"api_error":"usage_limit_reached","api_error_origin":"first_party","terminal_reason":"api_error","result":"You'"'"'ve hit your 5-hour limit · resets 3pm (Region/City)","num_turns":1,"duration_ms":856}'
        else
            echo '{"result":"ok","structured_output":{"status":"success"}}'
        fi
    }
    export -f timeout
    sleep() { echo "$1" >> "$sleeps"; }
    export -f sleep
    date() {
        if [[ "$1" == "+%H %M %S" ]]; then
            echo "14 02 00"
        else
            command date "$@"
        fi
    }
    export -f date

    printf '%s' '{"issue":123,"branch":"b","current_stage":"implement","log_dir":"logs","state":"running","tasks":[{"id":1,"status":"pending"}],"stages":{},"escalations":[]}' \
        > "$STATUS_FILE"

    run run_stage "test" "prompt" "test-schema.json"

    # 3pm - 14:02 = 3480s, plus RATE_LIMIT_BUFFER (60)
    grep -qx "$((3480 + RATE_LIMIT_BUFFER))" "$sleeps" \
        || fail "Expected one sleep of 3540; sleeps: $(cat "$sleeps" 2>/dev/null)"
    [ "$(grep -cx "$((3480 + RATE_LIMIT_BUFFER))" "$sleeps")" -eq 1 ] \
        || fail "Expected exactly one rate-limit sleep: $(cat "$sleeps")"
    [[ "$output" == *"rate_limit"* || "$output" == *"Rate limit"* ]] \
        || fail "Expected rate_limit classification; got: $output"
    [[ "$output" != *"API error envelope"* ]] \
        || fail "Usage limit must not be an api_error: $output"
    [ "$(cat "$counter_file")" -eq 2 ] \
        || fail "Expected exactly 2 claude calls (retry same model)"
    local m1 m2
    m1=$(sed -n '1p' "$claude_calls" | grep -oE -- '--model [^ ]+')
    m2=$(sed -n '2p' "$claude_calls" | grep -oE -- '--model [^ ]+')
    [ -n "$m1" ] && [ "$m1" = "$m2" ] \
        || fail "Expected same model on retry; got '$m1' vs '$m2'"
    [ "$(printf '%s' "$output" | grep '^{' | tail -1 | jq -r '.status')" = "success" ] \
        || fail "Expected success result; got: $output"
    [ "$(jq 'has("api_error_halt")' "$STATUS_FILE")" = "false" ] \
        || fail "api_error_halt must not be recorded"
}

# =============================================================================
# FIELD-AWARE STRUCTURED OUTPUT RECOVERY
# =============================================================================

@test "run_stage fallback extracts pr_number from result text" {
	# No .structured_output, but .result contains PR number text
	timeout() {
		shift  # skip timeout value
		echo '{"result":"Created PR #42 successfully","is_error":false}'
	}
	export -f timeout

	local result
	result=$(run_stage "pr" "prompt" "test-schema.json" | grep '^{')
	[ -n "$result" ] || fail "run_stage returned no JSON output"

	local pr_number
	pr_number=$(printf '%s' "$result" | jq -r '.output.pr_number // empty')
	[ "$pr_number" = "42" ] || \
		fail "Expected pr_number=42, got: $pr_number (full output: $result)"
}

@test "run_stage fallback does NOT set pr_number from bare issue ref" {
	# A bare '#N' in an issue-reference context (e.g. 'Implemented issue #52')
	# must not be extracted as a PR number — hash_re is intentionally absent.
	timeout() {
		shift  # skip timeout value
		echo '{"result":"Implemented issue #52 on branch feature/issue-52","is_error":false}'
	}
	export -f timeout

	local result
	result=$(run_stage "implement" "prompt" "test-schema.json" | grep '^{')
	[ -n "$result" ] || fail "run_stage returned no JSON output"

	local pr_number
	pr_number=$(printf '%s' "$result" | jq -r '.output.pr_number // empty')
	[ -z "$pr_number" ] || \
		fail "pr_number should be empty for bare issue ref, got: $pr_number"
}

@test "run_stage fallback extracts branch from result text" {
	# No .structured_output, but .result contains branch name
	timeout() {
		shift  # skip timeout value
		echo '{"result":"Working on branch feature/issue-52 completed","is_error":false}'
	}
	export -f timeout

	local result
	result=$(run_stage "implement" "prompt" "test-schema.json" | grep '^{')
	[ -n "$result" ] || fail "run_stage returned no JSON output"

	local branch
	branch=$(printf '%s' "$result" | jq -r '.output.branch // empty')
	[ "$branch" = "feature/issue-52" ] || \
		fail "Expected branch=feature/issue-52, got: $branch (full output: $result)"
}

@test "run_stage fallback extracts tasks array from result text" {
	# No .structured_output, but .result contains embedded JSON tasks array
	local tasks_json='[{"id":1,"description":"Setup","agent":"dev"},{"id":2,"description":"Implement","agent":"dev"}]'
	local mock_file="$TEST_TMP/tasks-mock.json"
	jq -n --arg t "Tasks: $tasks_json" \
		'{result: $t, is_error: false}' > "$mock_file"
	timeout() {
		shift  # skip timeout value
		cat "$TEST_TMP/tasks-mock.json"
	}
	export -f timeout

	local result
	result=$(run_stage "parse" "prompt" "test-schema.json" | grep '^{')
	[ -n "$result" ] || fail "run_stage returned no JSON output"

	local tasks_count
	tasks_count=$(printf '%s' "$result" | jq -r 'if .output.tasks then (.output.tasks | length) else 0 end')
	[ "$tasks_count" = "2" ] || \
		fail "Expected 2 tasks, got: $tasks_count (full output: $result)"
}

@test "run_stage fallback with no extractable fields still succeeds" {
	# No .structured_output, .result is plain text with no parseable fields
	timeout() {
		shift  # skip timeout value
		echo '{"result":"Task completed successfully","is_error":false}'
	}
	export -f timeout

	local result
	result=$(run_stage "implement" "prompt" "test-schema.json" | grep '^{')
	[ -n "$result" ] || fail "run_stage returned no JSON output"

	# Envelope-level status reflects run-level success even when no fields
	# extracted from .result text — agent's status sits under .output.status.
	local status_val
	status_val=$(printf '%s' "$result" | jq -r '.output.status')
	[ "$status_val" = "success" ] || \
		fail "Expected output.status=success, got: $status_val (full output: $result)"
}

# =============================================================================
# TIMEOUT HANDLING
# =============================================================================

@test "run_stage returns timeout error on exit code 124" {
    # Override timeout to simulate timeout on both initial attempt and retry
    timeout() {
        shift  # skip timeout value
        return 124
    }
    export -f timeout

    run run_stage "test" "prompt" "test-schema.json"
    local error_kind
    error_kind=$(printf "%s" "$output" | grep "^{" | tail -1 \
        | jq -r ".error_kind // empty")
    [ "$(printf "%s" "$output" | grep "^{" | tail -1 | jq -r ".status // empty")" = "error" ]
    # Double timeout escalates to the fallback model, which also times out
    # with no output to extract — error_kind lands on no_structured_output,
    # not "timeout". Asserting the exact value catches drift that a bare
    # `[[ "$output" == *"timeout"* ]]` substring check would miss: that check
    # passed on nothing but an incidental "timed out after ...s" log line.
    [ "$error_kind" = "no_structured_output" ] \
        || fail "Expected error_kind 'no_structured_output'; got: $error_kind"
}

@test "run_stage retries with 20% longer timeout after initial timeout" {
    # Record which timeout values were used across calls
    local calls_file="$TEST_TMP/timeout-calls.txt"
    timeout() {
        local t="$1"
        printf '%s\n' "$t" >> "$calls_file"
        shift  # skip timeout value
        if [[ "$(wc -l < "$calls_file")" -eq 1 ]]; then
            return 124  # first call: simulate timeout
        fi
        # second call (retry): succeed with structured output
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    export calls_file

    run run_stage "test" "prompt" "test-schema.json"
    [ "$status" -eq 0 ]

    # Verify two timeout calls were made
    local call_count
    call_count=$(wc -l < "$calls_file")
    (( call_count == 2 )) || fail "Expected 2 timeout calls, got $call_count"

    # Verify retry timeout is 20% larger than initial timeout
    local first_timeout second_timeout expected_retry
    first_timeout=$(sed -n '1p' "$calls_file")
    second_timeout=$(sed -n '2p' "$calls_file")
    expected_retry=$(( first_timeout + first_timeout / 5 ))
    (( second_timeout == expected_retry )) || \
        fail "Expected retry timeout ${expected_retry}s, got ${second_timeout}s"
}

@test "parent watchdog fires when inner timeout wrapper hangs" {
    # Simulate an inner timeout(1) wrapper that never exits — the
    # parent-side watchdog must enforce stage_timeout independently
    # and return a stage failure.  A FIFO is used to block the first
    # call without spawning orphan sleep processes; a counter file
    # ensures the retry path returns 124 immediately (no infinite block).
    local hang_fifo="$TEST_TMP/hang.fifo"
    mkfifo "$hang_fifo"
    local wd_calls_file="$TEST_TMP/wd-calls.txt"
    export wd_calls_file
    timeout() {
        local _n
        _n=$(wc -l < "$wd_calls_file" 2>/dev/null || printf '0')
        printf '\n' >> "$wd_calls_file"
        if (( _n == 0 )); then
            # First call: block on FIFO until killed by the watchdog
            read -r _ < "$hang_fifo" 2>/dev/null || true
        else
            # Subsequent calls (retry): simulate timeout immediately
            return 124
        fi
    }
    export -f timeout
    export hang_fifo

    # Pass 1s as timeout_override (arg 6) so the test completes quickly
    run run_stage "test-stage" "prompt" "test-schema.json" "" "" "1"
    local error_kind
    error_kind=$(printf "%s" "$output" | grep "^{" | tail -1 \
        | jq -r ".error_kind // empty")
    [ "$(printf "%s" "$output" | grep "^{" | tail -1 | jq -r ".status // empty")" = "error" ]
    # Same double-timeout-then-failed-escalation outcome as the exit-124
    # case above: error_kind is no_structured_output, not "timeout". A bare
    # substring check on $output would pass on nothing but an incidental
    # "timed out after ...s" log line, so assert the exact value instead.
    [ "$error_kind" = "no_structured_output" ] \
        || fail "Expected error_kind 'no_structured_output'; got: $error_kind"
}

@test "unmarked SIGTERM (143) is reported as external termination, not timeout (#1047)" {
    # The CLI exits 143 immediately — no watchdog fired, so the exit must
    # not be mapped to 124 and no timeout retry may be launched.
    local ext_calls_file="$TEST_TMP/ext-calls.txt"
    export ext_calls_file
    timeout() {
        printf 'x\n' >> "$ext_calls_file"
        return 143
    }
    export -f timeout

    run run_stage "test-stage" "prompt" "test-schema.json" "" "" "30"
    [[ "$output" == *"terminated externally by SIGTERM after "*"s (budget 30s)"* ]] \
        || fail "Expected external-termination log with elapsed+budget; got: $output"
    [[ "$output" != *"timed out after"* ]] \
        || fail "External 143 must not be logged as a timeout: $output"
    [[ "$output" != *"timeout retry"* ]] \
        || fail "External 143 must not start a timeout retry: $output"
}

@test "watchdog-delivered SIGTERM is still handled as a timeout (#1047)" {
    # First call hangs until the watchdog kills it; the marker the watchdog
    # leaves must keep the 143 -> 124 mapping and start the timeout retry.
    local hang_fifo="$TEST_TMP/wdmark.fifo"
    mkfifo "$hang_fifo"
    local wdm_calls_file="$TEST_TMP/wdm-calls.txt"
    export wdm_calls_file hang_fifo
    timeout() {
        local _n
        _n=$(wc -l < "$wdm_calls_file" 2>/dev/null || printf '0')
        printf '\n' >> "$wdm_calls_file"
        if (( _n == 0 )); then
            read -r _ < "$hang_fifo" 2>/dev/null || true
        else
            return 124
        fi
    }
    export -f timeout

    run run_stage "test-stage" "prompt" "test-schema.json" "" "" "1"
    [[ "$output" == *"timed out after 1s"* ]] \
        || fail "Watchdog kill must be logged as a timeout; got: $output"
    [[ "$output" == *"retrying with"* ]] \
        || fail "Watchdog kill must trigger the timeout retry: $output"
    [[ "$output" != *"terminated externally"* ]] \
        || fail "Watchdog kill misreported as external: $output"
}

@test "external SIGTERM on the timeout retry is external after a real watchdog timeout (#1047)" {
    # First call hangs until the watchdog kills it (a genuine timeout, so the
    # timeout retry starts). The retry then exits 143 with no watchdog marker:
    # that is an external kill and must not be reported as a second timeout.
    local hang_fifo="$TEST_TMP/retryext.fifo"
    mkfifo "$hang_fifo"
    local rex_calls_file="$TEST_TMP/rex-calls.txt"
    export rex_calls_file hang_fifo
    timeout() {
        local _n
        _n=$(wc -l < "$rex_calls_file" 2>/dev/null || printf '0')
        printf '\n' >> "$rex_calls_file"
        if (( _n == 0 )); then
            read -r _ < "$hang_fifo" 2>/dev/null || true
        else
            return 143
        fi
    }
    export -f timeout

    run run_stage "test-stage" "prompt" "test-schema.json" "" "" "1"
    [[ "$output" == *"timed out after 1s"* ]] \
        || fail "First call must be logged as a real timeout; got: $output"
    [[ "$output" == *"retrying with"* ]] \
        || fail "Real timeout must start the retry: $output"
    [[ "$output" == *"retry terminated externally by SIGTERM after "*"s (budget 1"*"s)"* ]] \
        || fail "Unmarked 143 on retry must be external with elapsed+budget; got: $output"
}

@test "timeout-retry watchdog kill is a timeout, not external (#1047)" {
    # Both the initial attempt and the retry hang until their watchdog kills
    # them. The retry watchdog must write its marker before it kills, so the
    # resulting 143 is read as a timeout. Without the marker the retry would
    # be misreported as an external termination.
    local hang_fifo="$TEST_TMP/retrywd.fifo"
    mkfifo "$hang_fifo"
    local rwd_calls_file="$TEST_TMP/rwd-calls.txt"
    export rwd_calls_file hang_fifo
    timeout() {
        local _n
        _n=$(wc -l < "$rwd_calls_file" 2>/dev/null || printf '0')
        printf '\n' >> "$rwd_calls_file"
        if (( _n < 2 )); then
            read -r _ < "$hang_fifo" 2>/dev/null || true
        else
            return 124
        fi
    }
    export -f timeout

    run run_stage "test-stage" "prompt" "test-schema.json" "" "" "1"
    [[ "$output" == *"retry timed out"* || "$output" == *"timed out after"* ]] \
        || fail "Retry watchdog kill must be a timeout; got: $output"
    [[ "$output" != *"retry terminated externally"* ]] \
        || fail "Retry watchdog kill misreported as external: $output"
}

@test "both initial and retry watchdogs fire when stage subshell is childless and hung" {
    # Reproduce the original bug: perl alarm() wrapper and claude child are
    # both dead, leaving a childless subshell that blocks indefinitely.
    # Because timeout() is a bash function (not a subprocess), the stage
    # subshell has NO child processes from the moment it starts — it is
    # childless.  Unlike the "inner timeout wrapper hangs" test (which has
    # the retry return 124 immediately), here BOTH the initial attempt and
    # the retry block childlessly, exercising the retry-path watchdog too.
    # run_stage must return a failure within the wall-limit on both passes.
    local hang_fifo="$TEST_TMP/childless-hang.fifo"
    mkfifo "$hang_fifo"
    export hang_fifo
    local counter_file="$TEST_TMP/childless-call-counter.txt"
    printf '0' > "$counter_file"
    export counter_file

    timeout() {
        # bash function: no child processes exist — the stage subshell is
        # childless.  Block on a FIFO with no writer; only the parent
        # watchdog's SIGTERM can interrupt this read.  No output is emitted
        # so run_stage cannot recover structured data from either attempt.
        #
        # Scoped to the two dispatches this test names (initial + retry):
        # a double timeout drives decide-action.sh to `escalate` (model
        # isn't at the opus ceiling), which fires a THIRD, unnamed dispatch
        # here. Blocking that one too relies on the escalation watchdog
        # alone to ever return — any hiccup there wedges the whole suite.
        # Fail it immediately instead so only the two watchdogs this test
        # is about are actually exercised.
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        if (( n <= 2 )); then
            read -r _ < "$hang_fifo" 2>/dev/null || true
        else
            return 124
        fi
    }
    export -f timeout

    # 1s timeout_override keeps wall-time short (~2 s total: 1 s initial +
    # 1 s retry) while exercising both the initial and retry watchdogs.
    run run_stage "test-stage" "prompt" "test-schema.json" "" "" "1"
    [ "$(printf "%s" "$output" | grep "^{" | tail -1 | jq -r ".status // empty")" = "error" ] \
        || fail "Expected run_stage to fail (childless subshell wedge); status=$status output=$output"
    [[ "$output" == *"timeout"* ]] \
        || fail "Expected 'timeout' in output (childless subshell wedge); got: $output"
}

# =============================================================================
# RE-RUN WATCHDOG COVERAGE (issue #910)
#
# Unlike the primary and timeout-retry launches above, the escalation re-run
# (~line 3738) and retry_same re-run (~line 3864) dispatch the CLI in the
# foreground with no parent-side watchdog. These tests drive a hung CLI
# through each re-run path with a FIFO-blocked `timeout` mock, exactly like
# the childless-hang test above, so each one hangs (mirroring the bug) if its
# watchdog is missing or removed and completes within the wall-clock bound
# once the watchdog is in place.
# =============================================================================

@test "escalation re-run watchdog fires when stage subshell is childless and hung" {
    # First call drives decide-action.sh to `escalate` via no_structured_output
    # (same trigger as "empty output escalates to next model instead of
    # failing" above) — issue #900 generalized max_turns_exhausted into a
    # same-model uncapped retry regardless of complexity, so that error_kind
    # no longer reaches this escalate path and can't be used to drive it here
    # anymore. Second call is the escalation re-run itself — block childlessly
    # on a FIFO with no writer; only a parent-side watchdog's SIGTERM can free
    # it.
    local hang_fifo="$TEST_TMP/escalation-hang.fifo"
    mkfifo "$hang_fifo"
    export hang_fifo
    local counter_file="$TEST_TMP/esc-call-counter.txt"
    printf '0' > "$counter_file"
    export counter_file

    timeout() {
        shift; shift; shift; shift  # timeout value, env, -u, CLAUDECODE
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        if (( n == 1 )); then
            echo '{"is_error":true,"result":"gibberish"}'
        else
            read -r _ < "$hang_fifo" 2>/dev/null || true
        fi
    }
    export -f timeout

    # 1s timeout_override keeps the wall-clock bound tight; without a
    # watchdog guarding the escalation re-run this call never returns.
    run run_stage "test-iter-1" "prompt" "test-schema.json" "" "" "1"

    local emitted_envelope
    emitted_envelope=$(printf '%s' "$output" | grep '^{' | tail -1)
    [ -n "$emitted_envelope" ] \
        || fail "Expected run_stage to return a stage_result envelope (escalation re-run wedge); status=$status output=$output"

    local error_kind
    error_kind=$(printf '%s' "$emitted_envelope" | jq -r '.error_kind // empty')
    [ "$error_kind" = "no_structured_output" ] \
        || fail "Expected error_kind=no_structured_output once the wedged escalation call was terminated; got: $error_kind"
}

@test "retry_same re-run watchdog fires when stage subshell is childless and hung" {
    # First call drives decide-action.sh to `retry_same` via rate_limit with
    # no prior attempt at this model. Second call is the retry_same re-run
    # itself — block childlessly on a FIFO with no writer; only a
    # parent-side watchdog's SIGTERM can free it.
    local hang_fifo="$TEST_TMP/retry-same-hang.fifo"
    mkfifo "$hang_fifo"
    export hang_fifo
    local counter_file="$TEST_TMP/retry-same-call-counter.txt"
    printf '0' > "$counter_file"
    export counter_file

    timeout() {
        shift; shift; shift; shift  # timeout value, env, -u, CLAUDECODE
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        if (( n == 1 )); then
            echo '{"is_error":true,"result":"rate limit exceeded, please retry"}'
        else
            read -r _ < "$hang_fifo" 2>/dev/null || true
        fi
    }
    export -f timeout

    # detect_rate_limit(true) on the first call makes run_stage call
    # handle_rate_limit(), which sleeps for the parsed backoff (defaulting to
    # RATE_LIMIT_DEFAULT_WAIT=3600s when unparseable) before ever reaching
    # decide-action.sh. That backoff is orthogonal to the re-run watchdog
    # this test targets, so stub it out.
    sleep() { :; }
    export -f sleep

    # 1s timeout_override keeps the wall-clock bound tight; without a
    # watchdog guarding the retry_same re-run this call never returns.
    run run_stage "test-iter-1" "prompt" "test-schema.json" "" "" "1"

    local emitted_envelope
    emitted_envelope=$(printf '%s' "$output" | grep '^{' | tail -1)
    [ -n "$emitted_envelope" ] \
        || fail "Expected run_stage to return a stage_result envelope (retry_same re-run wedge); status=$status output=$output"

    local error_kind
    error_kind=$(printf '%s' "$emitted_envelope" | jq -r '.error_kind // empty')
    [ "$error_kind" = "no_structured_output" ] \
        || fail "Expected error_kind=no_structured_output once the wedged retry_same call was terminated; got: $error_kind"
}

@test "escalation re-run unmarked SIGTERM is external, watchdog SIGTERM is timeout (#1047)" {
    local hang_fifo="$TEST_TMP/esc-1047.fifo"
    mkfifo "$hang_fifo"
    local counter_file="$TEST_TMP/esc-1047-counter.txt"
    export hang_fifo counter_file

    timeout() {
        shift; shift; shift; shift
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        if (( n == 1 )); then
            echo '{"is_error":true,"result":"gibberish"}'
        elif [[ "$MODE_1047" == external ]]; then
            return 143
        else
            read -r _ < "$hang_fifo" 2>/dev/null || true
        fi
    }
    export -f timeout

    # External SIGTERM: no watchdog marker, exit stays 143.
    printf '0' > "$counter_file"
    MODE_1047=external
    export MODE_1047
    run run_stage "test-iter-1" "prompt" "test-schema.json" "" "" "30"
    [[ "$output" == *"Stage test-iter-1 escalation terminated"*"externally by SIGTERM after "*"s (budget 30s)"* ]] \
        || fail "Expected external-termination log; got: $output"
    [[ "$output" != *"CLI exited 124"* ]] \
        || fail "External 143 must not be mapped to 124: $output"

    # Watchdog SIGTERM: marker present, mapped to 124.
    printf '0' > "$counter_file"
    MODE_1047=watchdog
    export MODE_1047
    run run_stage "test-iter-1" "prompt" "test-schema.json" "" "" "1"
    [[ "$output" == *"CLI exited 124"* ]] \
        || fail "Watchdog kill must be mapped to 124; got: $output"
    [[ "$output" != *"terminated"*"externally"* ]] \
        || fail "Watchdog kill misreported as external: $output"
}

@test "retry_same re-run unmarked SIGTERM is external, watchdog SIGTERM is timeout (#1047)" {
    local hang_fifo="$TEST_TMP/rs-1047.fifo"
    mkfifo "$hang_fifo"
    local counter_file="$TEST_TMP/rs-1047-counter.txt"
    export hang_fifo counter_file
    # Stub only the long backoff; the watchdog polls `sleep 1` and needs it.
    sleep() { [[ "$1" == 1 ]] && command sleep 1; return 0; }
    export -f sleep
    timeout() {
        shift; shift; shift; shift
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        if (( n == 1 )); then
            echo '{"is_error":true,"result":"rate limit exceeded, please retry"}'
        elif [[ "$MODE_1047" == external ]]; then
            return 143
        else
            read -r _ < "$hang_fifo" 2>/dev/null || true
        fi
    }
    export -f timeout

    # External SIGTERM: no watchdog marker, exit stays 143.
    printf '0' > "$counter_file"
    MODE_1047=external
    export MODE_1047
    run run_stage "test-iter-1" "prompt" "test-schema.json" "" "" "30"
    [[ "$output" == *"Stage test-iter-1 same-model retry terminated"*"externally by SIGTERM after "*"s (budget 30s)"* ]] \
        || fail "Expected external-termination log; got: $output"
    grep -q 'retry exit code: 143' "$TEST_TMP"/logs/test/stages/*.log \
        || fail "External 143 must stay 143 in the stage log"

    # Watchdog SIGTERM: marker present, mapped to 124.
    printf '0' > "$counter_file"
    MODE_1047=watchdog
    export MODE_1047
    run run_stage "test-iter-1" "prompt" "test-schema.json" "" "" "1"
    grep -q 'retry exit code: 124' "$TEST_TMP"/logs/test/stages/*.log \
        || fail "Watchdog kill must be mapped to 124; got: $output"
    [[ "$output" != *"terminated"*"externally"* ]] \
        || fail "Watchdog kill misreported as external: $output"
}

# =============================================================================
# CASCADE TIMEOUT DETECTION
# =============================================================================

@test "cascade timeout: counter increments after definitive timeout" {
	timeout() {
		shift  # skip timeout value
		return 124  # always timeout (both initial and retry)
	}
	export -f timeout

	_CONSECUTIVE_TIMEOUTS=0
	run_stage "test-stage" "prompt" "test-schema.json" \
		>/dev/null 2>/dev/null || true
	[ "$_CONSECUTIVE_TIMEOUTS" -eq 1 ] || \
		fail "Expected counter=1 after one timeout, got $_CONSECUTIVE_TIMEOUTS"
}

@test "cascade timeout: no warning after single timeout" {
	timeout() {
		shift  # skip timeout value
		return 124  # always timeout
	}
	export -f timeout

	_CONSECUTIVE_TIMEOUTS=0
	run_stage "test-stage" "prompt" "test-schema.json" \
		>/dev/null 2>/dev/null || true

	! grep -q "Cascade timeout detected" "$LOG_FILE" || \
		fail "Should not warn after single timeout. Log: $(cat "$LOG_FILE")"
}

@test "cascade timeout: warning logged after 2 consecutive timeouts" {
	timeout() {
		shift  # skip timeout value
		return 124  # always timeout
	}
	export -f timeout

	_CONSECUTIVE_TIMEOUTS=0
	run_stage "stage-1" "prompt" "test-schema.json" \
		>/dev/null 2>/dev/null || true
	run_stage "stage-2" "prompt" "test-schema.json" \
		>/dev/null 2>/dev/null || true

	grep -q "Cascade timeout detected" "$LOG_FILE" || \
		fail "Expected cascade warning in log. Log: $(cat "$LOG_FILE")"
}

@test "cascade timeout: warning includes actionable suggestion" {
	timeout() {
		shift  # skip timeout value
		return 124  # always timeout
	}
	export -f timeout

	_CONSECUTIVE_TIMEOUTS=0
	run_stage "stage-1" "prompt" "test-schema.json" \
		>/dev/null 2>/dev/null || true
	run_stage "stage-2" "prompt" "test-schema.json" \
		>/dev/null 2>/dev/null || true

	grep -q "increasing timeout\|reducing complexity" "$LOG_FILE" || \
		fail "Expected suggestion in log. Log: $(cat "$LOG_FILE")"
}

@test "cascade timeout: warning includes timed-out stage names" {
	timeout() {
		shift  # skip timeout value
		return 124  # always timeout
	}
	export -f timeout

	_CONSECUTIVE_TIMEOUTS=0
	_TIMED_OUT_STAGE_NAMES=""
	run_stage "stage-1" "prompt" "test-schema.json" \
		>/dev/null 2>/dev/null || true
	run_stage "stage-2" "prompt" "test-schema.json" \
		>/dev/null 2>/dev/null || true

	grep -q "stage-1, stage-2" "$LOG_FILE" || \
		fail "Expected stage names in cascade warning. Log: $(cat "$LOG_FILE")"
}

@test "cascade timeout: counter resets to 0 after successful stage" {
	local calls_file="$TEST_TMP/cascade-calls.txt"
	printf '0' > "$calls_file"
	timeout() {
		local n
		n=$(cat "$calls_file")
		n=$((n + 1))
		printf '%s' "$n" > "$calls_file"
		shift  # skip timeout value
		if (( n <= 2 )); then
			# First two calls: initial attempt + retry for stage-1
			return 124
		fi
		echo '{"result":"ok","structured_output":{"status":"success"}}'
	}
	export -f timeout
	export calls_file

	_CONSECUTIVE_TIMEOUTS=0
	run_stage "stage-1" "prompt" "test-schema.json" \
		>/dev/null 2>/dev/null || true
	# counter = 1 after stage-1 definitively times out
	run_stage "stage-2" "prompt" "test-schema.json" >/dev/null 2>/dev/null
	# counter should be reset to 0 after stage-2 succeeds
	[ "$_CONSECUTIVE_TIMEOUTS" -eq 0 ] || \
		fail "Expected counter=0 after success, got $_CONSECUTIVE_TIMEOUTS"
}

@test "cascade timeout: counter stays 0 when initial timeout recovers" {
	# A timeout that recovers (structured output extracted from first attempt)
	# should NOT increment the counter — it did not definitively time out.
	local calls_file="$TEST_TMP/recover-calls.txt"
	printf '0' > "$calls_file"
	timeout() {
		local n
		n=$(cat "$calls_file")
		n=$((n + 1))
		printf '%s' "$n" > "$calls_file"
		shift  # skip timeout value
		# Return structured output AND exit 124 — simulates early-output timeout
		echo '{"result":"partial","structured_output":{"status":"success"}}'
		return 124
	}
	export -f timeout
	export calls_file

	_CONSECUTIVE_TIMEOUTS=0
	run_stage "stage-1" "prompt" "test-schema.json" \
		>/dev/null 2>/dev/null
	# Only one call made (early-output recovery), counter stays at 0
	[ "$_CONSECUTIVE_TIMEOUTS" -eq 0 ] || \
		fail "Expected counter=0 on recovery, got $_CONSECUTIVE_TIMEOUTS"
}

# =============================================================================
# AGENT SELECTION
# =============================================================================

@test "orchestrator declares _AGENT_SENTINEL_DEFAULT as readonly with value 'default'" {
	grep -qE '^[[:space:]]*readonly[[:space:]]+_AGENT_SENTINEL_DEFAULT="default"[[:space:]]*$' \
		"$ORCHESTRATOR_SCRIPT" || \
		fail "ORCHESTRATOR_SCRIPT must declare: readonly _AGENT_SENTINEL_DEFAULT=\"default\""
}

@test "run_stage passes agent when specified" {
    # Override timeout to intercept and record claude args
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift  # skip timeout value
        shift  # skip 'env'
        shift  # skip '-u'
        shift  # skip 'CLAUDECODE'
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # Use `run` so the assertion targets the recorded CLI args (written by the
    # mock before any post-launch action) rather than run_stage's exit status —
    # mirrors the 'default' sentinel test below.
    run run_stage "test" "prompt" "test-schema.json" "fastify-backend-developer"

    # Verify agent was passed to claude
    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--agent fastify-backend-developer" "$claude_calls" || \
        fail "Agent 'fastify-backend-developer' was not passed to claude. Calls: $(cat "$claude_calls")"
}

@test "run_stage omits --agent flag when agent sentinel is 'default'" {
    # 'default' is the sentinel _normalize_agent_name emits for unresolvable
    # agent names. run_stage must NOT pass --agent default to the CLI.
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift  # skip timeout value
        shift  # skip 'env'
        shift  # skip '-u'
        shift  # skip 'CLAUDECODE'
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run run_stage "test" "prompt" "test-schema.json" "default"
    [ "$status" -eq 0 ] || fail "run_stage failed: $output"

    # Claude must have been invoked (the mock timeout() wrote the call)
    [ -f "$claude_calls" ] || fail "Claude was not called"
    # --agent must NOT appear in the recorded call args
    if grep -q -- "--agent" "$claude_calls"; then
        fail "--agent must not be passed when sentinel is 'default'. Calls: $(cat "$claude_calls")"
    fi
}

@test "run_stage bails with agent_not_found when claude reports agent not found" {
    # Simulate the claude CLI exiting non-zero with the agent-not-found message
    # it emits when --agent names an unknown subtype.  run_stage must classify
    # this as agent_not_found and bail immediately without retrying.
    local calls_file="$TEST_TMP/claude-calls.txt"
    timeout() {
        printf -- "--agent 'bad-agent' not found\n"
        echo "called" >> "$calls_file"
        return 1
    }
    export -f timeout

    run run_stage "stage-1" "prompt" "test-schema.json" "bad-agent"

    # Never inspect the raw exit code (documented run_stage contract) —
    # assert on the emitted stage_result envelope instead.
    local emitted_envelope
    emitted_envelope=$(printf '%s' "$output" | grep '^{' | tail -1)
    [ -n "$emitted_envelope" ] || \
        fail "Expected run_stage to emit a stage_result envelope; got: $output"

    local envelope_status
    envelope_status=$(printf '%s' "$emitted_envelope" | jq -r '.status')
    [ "$envelope_status" = "error" ] || \
        fail "Expected envelope status=error, got: $envelope_status"

    # Stage result envelope must report error_kind=agent_not_found
    local error_kind
    error_kind=$(printf '%s' "$emitted_envelope" | jq -r '.error_kind // empty')
    [ "$error_kind" = "agent_not_found" ] || \
        fail "Expected error_kind=agent_not_found, got: $error_kind"

    # Must not retry — exactly one invocation of the claude CLI
    local call_count=0
    [[ -f "$calls_file" ]] && \
        call_count=$(wc -l < "$calls_file" | tr -d '[:space:]')
    [ "$call_count" -eq 1 ] || \
        fail "Expected exactly 1 claude invocation (no retry), got: $call_count"
}

# =============================================================================
# MODEL SELECTION
#
# BATS runs each @test in a forked subprocess. Exported functions survive the
# fork, but bash arrays (including readonly arrays) do not. model-config.sh
# defines _STAGE_PREFIXES as a readonly array, so we must re-source it at the
# top of every @test body that exercises model/tier resolution.
#
# The re-source MUST happen at the @test scope (not inside a helper function)
# because `readonly -a` inside a function creates a function-local variable
# that is invisible to the caller.
# =============================================================================

@test "run_stage passes --model to claude" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift  # timeout value
        shift  # env
        shift  # -u
        shift  # CLAUDECODE
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "implement-task-1" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--model" "$claude_calls" || \
        fail "--model was not passed to claude. Calls: $(cat "$claude_calls")"
}

@test "run_stage resolves opus for implement stage with L complexity" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # implement defaults to sonnet (standard tier); L complexity escalates it
    # to the advanced (opus) tier.
    run_stage "implement-task-1" "prompt" "test-schema.json" "" "L"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--model opus" "$claude_calls" || \
        fail "Expected --model opus for implement stage with L complexity. Calls: $(cat "$claude_calls")"
}

@test "run_stage resolves haiku for test stage" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # "test" is a light-tier stage → haiku. (test-iter is standard → sonnet.)
    run_stage "test" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--model haiku" "$claude_calls" || \
        fail "Expected --model haiku for test stage. Calls: $(cat "$claude_calls")"
}

@test "run_stage uses complexity hint to override model" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # implement defaults to opus, but M complexity overrides to sonnet
    run_stage "implement-task-1" "prompt" "test-schema.json" "" "M"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--model sonnet" "$claude_calls" || \
        fail "Expected --model sonnet with M complexity. Calls: $(cat "$claude_calls")"
}

@test "run_stage logs model in stage output" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "review-task-1-iter-1" "prompt" "test-schema.json" "" ""

    # Verify model was logged
    grep -q "Model: sonnet" "$LOG_FILE" || \
        fail "Model was not logged. Log: $(cat "$LOG_FILE")"
}

@test "run_stage logs complexity hint when provided" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "implement-task-1" "prompt" "test-schema.json" "" "L"

    # Verify complexity was logged
    grep -q "Complexity: L" "$LOG_FILE" || \
        fail "Complexity hint was not logged. Log: $(cat "$LOG_FILE")"
}

# =============================================================================
# TIMEOUT ESCALATION — STRUCTURED OUTPUT RECOVERY ON FIRST TIMEOUT
# =============================================================================

@test "run_stage uses structured output from timed-out first call without retrying" {
    # When the first call exits 124 but already emitted structured_output,
    # run_stage must use it and return 0 without making a second call.
    local calls_file="$TEST_TMP/timeout-calls.txt"
    timeout() {
        local t="$1"; shift
        printf 'CALLED\n' >> "$calls_file"
        echo '{"result":"partial","structured_output":{"status":"success","data":"early"}}'
        return 124
    }
    export -f timeout
    export calls_file

    local result
    result=$(run_stage "test" "prompt" "test-schema.json" | grep '^{')
    [ -n "$result" ] || fail "run_stage returned no JSON output"

    # Envelope-level status: run completed (recovered structured output).
    local status_val
    status_val=$(printf '%s' "$result" | jq -r '.status')
    [ "$status_val" = "success" ] || \
        fail "Expected status=success, got: $status_val (result: $result)"

    # Only one timeout call — no retry should have happened
    local call_count
    call_count=$(wc -l < "$calls_file")
    (( call_count == 1 )) || \
        fail "Expected 1 timeout call (no retry), got $call_count"
}

# =============================================================================
# TIMEOUT .RESULT FALLBACK
# =============================================================================

@test "run_stage uses .result fallback when timeout occurs with no structured_output" {
	# When exit 124 occurs but output has .is_error:false and .result (no
	# .structured_output), run_stage must use a fallback payload and return 0.
	local calls_file="$TEST_TMP/result-fallback-calls.txt"
	timeout() {
		local t="$1"; shift
		printf 'CALLED\n' >> "$calls_file"
		echo '{"result":"Summary of work done","is_error":false}'
		return 124
	}
	export -f timeout
	export calls_file

	local result
	result=$(run_stage "test" "prompt" "test-schema.json" | grep '^{')
	[ -n "$result" ] || fail "run_stage returned no JSON output"

	# Envelope-level status: run completed via .result-text fallback.
	local status_val
	status_val=$(printf '%s' "$result" | jq -r '.status')
	[ "$status_val" = "success" ] || \
		fail "Expected status=success, got: $status_val (result: $result)"

	# Agent-reported summary lives under .output.summary in the envelope.
	local summary_val
	summary_val=$(printf '%s' "$result" | jq -r '.output.summary')
	[ "$summary_val" = "Summary of work done" ] || \
		fail "Expected summary='Summary of work done', got: $summary_val"

	# Only one timeout call — no retry should happen
	local call_count
	call_count=$(wc -l < "$calls_file")
	(( call_count == 1 )) || \
		fail "Expected 1 timeout call (no retry on fallback), got $call_count"
}

@test "run_stage logs WARN when using .result fallback on timeout" {
	timeout() {
		shift
		echo '{"result":"Fallback content","is_error":false}'
		return 124
	}
	export -f timeout

	run_stage "test" "prompt" "test-schema.json" >/dev/null 2>/dev/null

	grep -q "produced .result" "$LOG_FILE" || \
		fail "Expected WARN about .result fallback in log. Log: $(cat "$LOG_FILE")"
}

@test "run_stage does not use .result fallback when is_error is true on timeout" {
	# When output has is_error:true the fallback must not trigger;
	# the retry path should be attempted instead.
	local calls_file="$TEST_TMP/no-fallback-calls.txt"
	timeout() {
		local t="$1"; shift
		printf 'CALLED\n' >> "$calls_file"
		echo '{"result":"some content","is_error":true}'
		return 124
	}
	export -f timeout
	export calls_file

	run run_stage "test" "prompt" "test-schema.json"
	[ "$(printf "%s" "$output" | grep "^{" | tail -1 | jq -r ".status // empty")" = "error" ]

	# Initial attempt, timeout retry, and double_timeout escalation must all
	# have been called (fallback skipped)
	local call_count
	call_count=$(wc -l < "$calls_file")
	(( call_count == 3 )) || \
		fail "Expected 3 timeout calls (fallback skipped, retry + escalation made), got $call_count"
}

# =============================================================================
# DIAGNOSTIC LOGGING
# =============================================================================

@test "run_stage logs diagnostic byte count when structured output extraction fails" {
	# Output has is_error:true — neither .structured_output nor .result fallback
	# will match, so the diagnostic log must fire before the error return.
	timeout() {
		shift
		echo '{"is_error":true,"result":"error occurred"}'
	}
	export -f timeout

	run run_stage "test" "prompt" "test-schema.json"
	[ "$(printf "%s" "$output" | grep "^{" | tail -1 | jq -r ".status // empty")" = "error" ]

	grep -q "Diagnostic fallback failure — Output byte count:" "$LOG_FILE" || \
		fail "Expected diagnostic byte count in log. Log: $(cat "$LOG_FILE")"
}

@test "run_stage logs diagnostic output preview when structured output extraction fails" {
	timeout() {
		shift
		echo '{"is_error":true,"result":"unique diagnostic content xyz"}'
	}
	export -f timeout

	run run_stage "test" "prompt" "test-schema.json"
	[ "$(printf "%s" "$output" | grep "^{" | tail -1 | jq -r ".status // empty")" = "error" ]

	grep -q "Diagnostic fallback failure — First 500 characters:" "$LOG_FILE" || \
		fail "Expected diagnostic preview in log. Log: $(cat "$LOG_FILE")"
}

@test "run_stage diagnostic log captures actual output content" {
	# The preview logged must include the raw output content, making it useful
	# for debugging what the model actually returned.
	timeout() {
		shift
		echo '{"is_error":true,"result":"recognizable-debug-marker-abc123"}'
	}
	export -f timeout

	run run_stage "test" "prompt" "test-schema.json"
	[ "$(printf "%s" "$output" | grep "^{" | tail -1 | jq -r ".status // empty")" = "error" ]

	grep -q "recognizable-debug-marker-abc123" "$LOG_FILE" || \
		fail "Diagnostic log must include actual output content. Log: $(cat "$LOG_FILE")"
}

# =============================================================================
# MODEL ESCALATION — error_max_turns
# =============================================================================

@test "run_stage retries same model (not opus) when output subtype is error_max_turns (generalized, issue #900)" {
    # BATS runs each @test in a forked subprocess — re-source model-config to
    # make readonly arrays available (same pattern as MODEL SELECTION tests).
    #
    # Issue #900 generalized the uncapped retry from an S-complexity-only
    # exception to any non-ceiling model, dropping the S-complexity gate —
    # so an empty-complexity sonnet stage now gets the same-model uncapped
    # retry instead of escalating to opus.
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local counter_file="$TEST_TMP/call-counter.txt"
    printf '0' > "$counter_file"
    timeout() {
        shift  # timeout value
        shift  # env
        shift  # -u
        shift  # CLAUDECODE
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        echo "$@" > "$TEST_TMP/call-$n-args.txt"
        if (( n == 1 )); then
            echo '{"subtype":"error_max_turns","is_error":false,"result":"Hit max turns"}'
        else
            echo '{"result":"ok","structured_output":{"status":"success"}}'
        fi
    }
    export -f timeout
    export counter_file

    # test-iter-1 resolves to sonnet; sonnet now retries uncapped at sonnet
    # on error_max_turns rather than escalating (gate dropped, issue #900)
    run_stage "test-iter-1" "prompt" "test-schema.json" "" ""

    local final_count
    final_count=$(cat "$counter_file")
    (( final_count == 2 )) || fail "Expected 2 claude calls, got $final_count"

    # Second call must stay at sonnet (same-model uncapped retry)
    local second_call_args
    second_call_args=$(cat "$TEST_TMP/call-2-args.txt" 2>/dev/null)
    [[ "$second_call_args" == *"--model sonnet"* ]] || \
        fail "Expected --model sonnet in uncapped retry. Args: $second_call_args"
    [[ "$second_call_args" != *"--model opus"* ]] || \
        fail "max_turns_exhausted must not promote to opus (issue #900)." \
            "Args: $second_call_args"
}

@test "run_stage fails with max_turns_exhausted_at_ceiling when opus hits error_max_turns" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        # Always return error_max_turns — opus is at ceiling, cannot escalate
        echo '{"subtype":"error_max_turns","is_error":false,"result":"Hit max turns"}'
    }
    export -f timeout

    # implement + L complexity resolves to opus, the ceiling model that
    # cannot escalate further on error_max_turns.
    run run_stage "implement-task-1" "prompt" "test-schema.json" "" "L"

    # Never inspect the raw exit code (documented run_stage contract) —
    # assert on the emitted stage_result envelope instead.
    local emitted_envelope
    emitted_envelope=$(printf '%s' "$output" | grep '^{' | tail -1)
    [ -n "$emitted_envelope" ] || \
        fail "Expected run_stage to emit a stage_result envelope; got: $output"

    local envelope_status
    envelope_status=$(printf '%s' "$emitted_envelope" | jq -r '.status')
    [ "$envelope_status" = "error" ] || \
        fail "Expected envelope status=error, got: $envelope_status"

    local error_kind
    error_kind=$(printf '%s' "$emitted_envelope" | jq -r '.error_kind // empty')
    [ "$error_kind" = "max_turns_exhausted_at_ceiling" ] || \
        fail "Expected error_kind=max_turns_exhausted_at_ceiling, got: $error_kind"
}

@test "run_stage does not include max-turns cap on error_max_turns escalation retry" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local counter_file="$TEST_TMP/call-counter.txt"
    printf '0' > "$counter_file"
    timeout() {
        shift  # timeout value
        shift  # env
        shift  # -u
        shift  # CLAUDECODE
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        echo "$@" > "$TEST_TMP/call-$n-args.txt"
        if (( n == 1 )); then
            echo '{"subtype":"error_max_turns","is_error":false,"result":"Hit max turns"}'
        else
            echo '{"result":"ok","structured_output":{"status":"success"}}'
        fi
    }
    export -f timeout
    export counter_file

    # haiku test stage gets --max-turns on first call; escalated retry must omit it
    run_stage "test-iter-1" "prompt" "test-schema.json" "" ""

    local second_call_args
    second_call_args=$(cat "$TEST_TMP/call-2-args.txt" 2>/dev/null)
    [[ -n "$second_call_args" ]] || fail "No second call was made"
    [[ "$second_call_args" != *"--max-turns"* ]] || \
        fail "Escalated retry should not include --max-turns. Args: $second_call_args"
}

# =============================================================================
# UNCAPPED RETRY — error_max_turns (issue #637, generalized from an
# S-complexity-only exception to any non-ceiling model by issue #900)
#
# A non-ceiling task must NOT be promoted to the next tier on
# max_turns_exhausted; it must instead get the cap-lift that the escalation
# path provides: exactly one same-model retry with no --max-turns, and a
# second exhaustion is terminal. The S-complexity case below remains a
# representative example now that the gate applies regardless of complexity.
# =============================================================================

@test "run_stage retries an S task at sonnet with no max-turns cap after error_max_turns" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local counter_file="$TEST_TMP/call-counter.txt"
    printf '0' > "$counter_file"
    timeout() {
        shift; shift; shift; shift
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        echo "$@" > "$TEST_TMP/call-$n-args.txt"
        if (( n == 1 )); then
            echo '{"subtype":"error_max_turns","is_error":false,"result":"Hit max turns"}'
        else
            echo '{"result":"ok","structured_output":{"status":"success"}}'
        fi
    }
    export -f timeout
    export counter_file

    run_stage "implement-task-1" "prompt" "test-schema.json" "" "S" "" "sonnet"

    local final_count
    final_count=$(cat "$counter_file")
    (( final_count == 2 )) || \
        fail "Expected 2 claude calls (one uncapped retry), got $final_count"

    local first_call_args second_call_args
    first_call_args=$(cat "$TEST_TMP/call-1-args.txt" 2>/dev/null)
    second_call_args=$(cat "$TEST_TMP/call-2-args.txt" 2>/dev/null)
    [[ "$first_call_args" == *"--max-turns"* ]] || \
        fail "First attempt should be capped. Args: $first_call_args"
    [[ "$second_call_args" != *"--max-turns"* ]] || \
        fail "Uncapped retry must omit --max-turns. Args: $second_call_args"
    [[ "$second_call_args" == *"--model sonnet"* ]] || \
        fail "Retry must stay at sonnet. Args: $second_call_args"
    [[ "$second_call_args" != *"--model opus"* ]] || \
        fail "S task must never be escalated to opus (#579). Args: $second_call_args"
}

@test "run_stage fails an S task after a second error_max_turns on the uncapped retry" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local counter_file="$TEST_TMP/call-counter.txt"
    printf '0' > "$counter_file"
    timeout() {
        shift; shift; shift; shift
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        echo "$@" > "$TEST_TMP/call-$n-args.txt"
        echo '{"subtype":"error_max_turns","is_error":false,"result":"Hit max turns"}'
    }
    export -f timeout
    export counter_file

    run run_stage "implement-task-1" "prompt" "test-schema.json" "" "S" "" "sonnet"
    # Never inspect the raw exit code (documented run_stage contract) —
    # terminality is asserted below via the envelope's status/error_kind.

    local final_count
    final_count=$(cat "$counter_file")
    (( final_count == 2 )) || \
        fail "Expected exactly 2 claude calls, got $final_count"

    local sr err_kind st
    sr=$(printf '%s\n' "$output" | grep '^{' | tail -1)
    st=$(printf '%s' "$sr" | jq -r '.status')
    err_kind=$(printf '%s' "$sr" | jq -r '.error_kind')
    [ "$st" = "error" ] || \
        fail "Expected error stage_result after second exhaustion, got: $sr"
    [ "$err_kind" = "max_turns_exhausted_at_ceiling" ] || \
        fail "Expected max_turns error_kind, got: $err_kind ($sr)"
}

@test "run_stage uncapped retry reuses stage_timeout unchanged (issue #900 AC6)" {
    # The plain-timeout retry path (see "retries with 20% longer timeout"
    # above) deliberately inflates the timeout on retry. The uncapped
    # max-turns retry must NOT: dropping --max-turns already buys the task
    # more room, so stage_timeout passed to `timeout` must be identical on
    # both the initial attempt and the uncapped retry.
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local timeout_values="$TEST_TMP/timeout-values.txt"
    local counter_file="$TEST_TMP/call-counter.txt"
    printf '0' > "$counter_file"
    timeout() {
        local t="$1"
        printf '%s\n' "$t" >> "$timeout_values"
        shift; shift; shift; shift
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        if (( n == 1 )); then
            echo '{"subtype":"error_max_turns","is_error":false,"result":"Hit max turns"}'
        else
            echo '{"result":"ok","structured_output":{"status":"success"}}'
        fi
    }
    export -f timeout
    export counter_file timeout_values

    run_stage "implement-task-1" "prompt" "test-schema.json" "" "S" "" "sonnet"

    local first_timeout second_timeout
    first_timeout=$(sed -n '1p' "$timeout_values")
    second_timeout=$(sed -n '2p' "$timeout_values")
    [ -n "$first_timeout" ] || fail "Initial attempt made no timeout()-wrapped call"
    [ -n "$second_timeout" ] || \
        fail "Uncapped retry made no timeout()-wrapped call — timeout wrapper may be missing"
    [ "$second_timeout" = "$first_timeout" ] || \
        fail "Uncapped retry must reuse stage_timeout unchanged. First: $first_timeout, second: $second_timeout"
}

@test "TASK_DESC_PROMOTE_CHARS default equals the explore skill's description limit" {
    local repo_root explore_skill orch
    repo_root=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)
    orch="$repo_root/.claude/scripts/implement-issue-orchestrator.sh"

    explore_skill="$repo_root/plugins/pipeline-core/skills/explore/SKILL.md"
    [[ -f "$explore_skill" ]] || \
        explore_skill="$repo_root/.claude/skills/explore/SKILL.md"
    [[ -f "$explore_skill" ]] || \
        fail "explore SKILL.md not found — cannot pin the threshold pair"

    local skill_limit promote_default
    skill_limit=$(grep -oE 'under ~?[0-9]+ characters' "$explore_skill" \
        | grep -oE '[0-9]+' | head -1)
    promote_default=$(grep -oE 'TASK_DESC_PROMOTE_CHARS:-[0-9]+' "$orch" \
        | grep -oE '[0-9]+' | head -1)

    [[ -n "$skill_limit" ]] || \
        fail "Could not read the explore skill's character limit"
    [[ -n "$promote_default" ]] || \
        fail "Could not read the TASK_DESC_PROMOTE_CHARS default"

    (( promote_default == skill_limit )) || \
        fail "TASK_DESC_PROMOTE_CHARS default ($promote_default) must equal the explore skill's ~${skill_limit}-char rule, or the two drift apart again (issue #746)"
}

# =============================================================================
# MODEL ESCALATION — structured_error
# =============================================================================

@test "run_stage escalates when structured_output.status is error without permission_denials" {
    # BATS runs each @test in a forked subprocess — re-source model-config to
    # make readonly arrays available (same pattern as MODEL SELECTION tests).
    source "$MODEL_CONFIG_ARRAYS_FILE"
    # record_escalation needs a minimal status.json to write into.
    cat > "$STATUS_FILE" << 'EOF'
{"escalations": [], "stages": {}}
EOF
    local counter_file="$TEST_TMP/call-counter.txt"
    printf '0' > "$counter_file"
    timeout() {
        shift  # timeout value
        shift  # env
        shift  # -u
        shift  # CLAUDECODE
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        echo "$@" > "$TEST_TMP/call-$n-args.txt"
        if (( n == 1 )); then
            # Structured error with no permission_denials — must escalate
            echo '{"result":"failed","structured_output":{"status":"error","error":"first attempt failed"}}'
        else
            # Escalated call: succeed
            echo '{"result":"ok","structured_output":{"status":"success","data":"recovered"}}'
        fi
    }
    export -f timeout
    export counter_file

    # test-iter-1 resolves to sonnet; sonnet escalates to opus on structured_error
    local result
    result=$(run_stage "test-iter-1" "prompt" "test-schema.json" "" "" | grep '^{')
    [ -n "$result" ] || fail "run_stage returned no JSON output"

    local final_count
    final_count=$(cat "$counter_file")
    (( final_count == 2 )) || fail "Expected 2 claude calls (original + escalated), got $final_count"

    # Second call must use escalated model (opus — next tier above sonnet)
    local second_call_args
    second_call_args=$(cat "$TEST_TMP/call-2-args.txt" 2>/dev/null)
    [[ "$second_call_args" == *"--model opus"* ]] || \
        fail "Expected --model opus in escalated retry. Args: $second_call_args"

    # Final envelope status must reflect the successful escalated run.
    # Both envelope .status and agent .output.status are "success" here
    # because the escalated agent returned status:"success".
    local status_val
    status_val=$(printf '%s' "$result" | jq -r '.status')
    [ "$status_val" = "success" ] || \
        fail "Expected 'success' after escalation, got: $status_val"

    local agent_status
    agent_status=$(printf '%s' "$result" | jq -r '.output.status')
    [ "$agent_status" = "success" ] || \
        fail "Expected output.status='success' after escalation, got: $agent_status"
}

@test "run_stage skips escalation and logs warning when permission_denials is non-empty" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    cat > "$STATUS_FILE" << 'EOF'
{"escalations": [], "stages": {}}
EOF
    local counter_file="$TEST_TMP/call-counter.txt"
    printf '0' > "$counter_file"
    timeout() {
        shift  # timeout value
        shift  # env
        shift  # -u
        shift  # CLAUDECODE
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        # status:error with non-empty permission_denials — escalation must be skipped
        echo '{"result":"blocked","structured_output":{"status":"error","error":"permission denied"},"permission_denials":[{"tool_name":"Edit"},{"tool_name":"Write"}]}'
    }
    export -f timeout
    export counter_file

    # permission_denied routes to bail (exit 1); capture via `run` so the
    # expected non-zero status does not trip BATS errexit.
    run run_stage "test-iter-1" "prompt" "test-schema.json" "" ""

    # Only one claude call should have been made — escalation was skipped
    local final_count
    final_count=$(cat "$counter_file")
    (( final_count == 1 )) || \
        fail "Expected 1 claude call (escalation skipped), got $final_count"

    # Warning log must name the denied tools and reference the permission hook
    grep -q "blocked by permission hook" "$LOG_FILE" || \
        fail "Expected permission-hook warning in log. Log: $(cat "$LOG_FILE")"
    grep -q "Edit" "$LOG_FILE" || \
        fail "Expected denied tool 'Edit' named in warning. Log: $(cat "$LOG_FILE")"
    grep -q "Write" "$LOG_FILE" || \
        fail "Expected denied tool 'Write' named in warning. Log: $(cat "$LOG_FILE")"

    # No escalation should have been recorded
    local escalation_count
    escalation_count=$(jq '.escalations | length' "$STATUS_FILE")
    [ "$escalation_count" = "0" ] || \
        fail "Expected 0 escalations recorded, got: $escalation_count"
}

@test "run_stage logs exactly one WARN naming denied tools on an accepted stage" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    cat > "$STATUS_FILE" << 'EOF'
{"escalations": [], "stages": {}}
EOF
    timeout() {
        shift 4
        echo '{"result":"ok","structured_output":{"status":"success"},"permission_denials":[{"tool_name":"Edit"},{"tool_name":"Bash"}]}'
    }
    export -f timeout

    run run_stage "test-iter-1" "prompt" "test-schema.json" "" ""

    local warn_count
    warn_count=$(grep -c "permission denials (tools: Edit, Bash)" "$LOG_FILE")
    (( warn_count == 1 )) || \
        fail "Expected exactly 1 denial WARN, got $warn_count. Log: $(cat "$LOG_FILE")"
}

@test "run_stage records structured_error escalation with reason 'structured_error'" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    cat > "$STATUS_FILE" << 'EOF'
{"escalations": [], "stages": {}}
EOF
    local counter_file="$TEST_TMP/call-counter.txt"
    printf '0' > "$counter_file"
    timeout() {
        shift  # timeout value
        shift  # env
        shift  # -u
        shift  # CLAUDECODE
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        if (( n == 1 )); then
            echo '{"result":"failed","structured_output":{"status":"error","error":"first attempt failed"}}'
        else
            echo '{"result":"ok","structured_output":{"status":"success"}}'
        fi
    }
    export -f timeout
    export counter_file

    run_stage "test-iter-1" "prompt" "test-schema.json" "" "" >/dev/null 2>/dev/null

    local reason
    reason=$(jq -r '.escalations[0].reason // empty' "$STATUS_FILE")
    [[ "$reason" == *"structured_error"* ]] || \
        fail "Expected escalation reason to contain 'structured_error', got: $reason (status.json: $(cat "$STATUS_FILE"))"

    # Escalation metadata should reflect sonnet → opus transition
    local from_model
    from_model=$(jq -r '.escalations[0].from_model // empty' "$STATUS_FILE")
    [[ "$from_model" == *"sonnet"* ]] || \
        fail "Expected from_model to contain 'sonnet', got: $from_model"

    local to_model
    to_model=$(jq -r '.escalations[0].to_model // empty' "$STATUS_FILE")
    [[ "$to_model" == *"opus"* ]] || \
        fail "Expected to_model to contain 'opus', got: $to_model"
}

# =============================================================================
# COMPLEXITY-AWARE MAX-TURNS LOGIC
# =============================================================================

@test "run_stage passes --max-turns 40 to sonnet with M-complexity" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "implement-task-1" "prompt" "test-schema.json" "" "M"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 40" "$claude_calls" || \
        fail "Expected --max-turns 40 for sonnet with M-complexity. Calls: $(cat "$claude_calls")"
}

@test "run_stage passes --max-turns 40 to sonnet with L-complexity" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # implement+L resolves to opus; use model_override to force sonnet + L hint
    run_stage "implement-task-1" "prompt" "test-schema.json" "" "L" "" "sonnet"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 40" "$claude_calls" || \
        fail "Expected --max-turns 40 for sonnet with L-complexity. Calls: $(cat "$claude_calls")"
}

@test "run_stage passes --max-turns 25 to sonnet with S-complexity" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # implement+S resolves to haiku; use model_override to force sonnet + S hint
    run_stage "implement-task-1" "prompt" "test-schema.json" "" "S" "" "sonnet"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 25" "$claude_calls" || \
        fail "Expected --max-turns 25 for sonnet with S-complexity. Calls: $(cat "$claude_calls")"
}

@test "run_stage passes --max-turns 25 to sonnet with empty complexity" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # review stage is standard tier — resolves naturally to sonnet with no complexity hint
    run_stage "review-task-1-iter-1" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 25" "$claude_calls" || \
        fail "Expected --max-turns 25 for sonnet with empty complexity. Calls: $(cat "$claude_calls")"
}

@test "run_stage passes --max-turns 10 to haiku for light-tier stage" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # parse is a light-tier stage
    run_stage "parse-issue" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 10" "$claude_calls" || \
        fail "Expected --max-turns 10 for haiku light-tier stage. Calls: $(cat "$claude_calls")"
}

@test "run_stage passes --max-turns 15 to haiku on a non-light stage" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # implement is a standard-tier stage; forcing it to haiku via the model
    # override exercises the "haiku but not inherently light" cap of 15 turns
    # (distinct from the 10-turn cap for inherently light stages).
    run_stage "implement-task-1" "prompt" "test-schema.json" "" "" "" "haiku"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 15" "$claude_calls" || \
        fail "Expected --max-turns 15 for haiku on a non-light stage. Calls: $(cat "$claude_calls")"
}

@test "run_stage logs max-turns value for sonnet with M-complexity" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "implement-task-1" "prompt" "test-schema.json" "" "M"

    grep -q "Max turns: 40 (sonnet with M/L complexity)" "$LOG_FILE" || \
        fail "Max turns logging not found in log. Log: $(cat "$LOG_FILE")"
}

@test "run_stage logs max-turns value for sonnet with S-complexity" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # implement+S resolves to haiku; use model_override to force sonnet + S hint
    run_stage "implement-task-1" "prompt" "test-schema.json" "" "S" "" "sonnet"

    grep -q "Max turns: 25 (sonnet with S/empty complexity)" "$LOG_FILE" || \
        fail "Max turns logging not found in log. Log: $(cat "$LOG_FILE")"
}

# -----------------------------------------------------------------------------
# Oversized S-task turn-budget promotion.
#
# An (S)-marked task whose description exceeds TASK_DESC_PROMOTE_CHARS is
# very likely mis-sized: 18 of 30 recorded max-turns failures died at exactly
# the 25-turn S cap.  Raise ONLY the turn budget to the M/L value — task_size
# itself is deliberately NOT promoted, because size also drives review
# attempts, the quality loop, model routing and docs skipping (issue #579
# cost policy).
# -----------------------------------------------------------------------------

@test "run_stage raises S-complexity turn budget when task description is oversized" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    _RUN_STAGE_DESC_LEN=250
    run_stage "implement-task-1" "prompt" "test-schema.json" "" "S" "" "sonnet"

    grep -q "Max turns: 40 (sonnet S-complexity, oversized description" "$LOG_FILE" || \
        fail "Expected raised turn budget for oversized S task. Log: $(cat "$LOG_FILE")"
}

@test "run_stage keeps the 25-turn S budget for a normally-sized description" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    _RUN_STAGE_DESC_LEN=120
    run_stage "implement-task-1" "prompt" "test-schema.json" "" "S" "" "sonnet"

    grep -q "Max turns: 25 (sonnet with S/empty complexity)" "$LOG_FILE" || \
        fail "Expected unchanged 25-turn budget. Log: $(cat "$LOG_FILE")"
}

@test "run_stage clears the description-length hint so it cannot leak to later stages" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    _RUN_STAGE_DESC_LEN=250
    run_stage "implement-task-1" "prompt" "test-schema.json" "" "S" "" "sonnet"

    [[ -z "${_RUN_STAGE_DESC_LEN:-}" ]] || \
        fail "_RUN_STAGE_DESC_LEN leaked after run_stage: '${_RUN_STAGE_DESC_LEN}'"

    : > "$LOG_FILE"
    run_stage "implement-task-2" "prompt" "test-schema.json" "" "S" "" "sonnet"
    grep -q "Max turns: 25 (sonnet with S/empty complexity)" "$LOG_FILE" || \
        fail "Second stage inherited the raised budget. Log: $(cat "$LOG_FILE")"
}

# -----------------------------------------------------------------------------
# pr budget is intentionally unchanged by the stage-type-aware override —
# verify it still gets its original cap (10) and that the new
# MAX_TURNS_SIMPLIFY / MAX_TURNS_FIX_REVIEW env vars do not affect it.
#
# pr-review has its own dedicated MAX_TURNS_PR_REVIEW env var (default 20) —
# verify it honours that var and ignores unrelated ones.
# -----------------------------------------------------------------------------

@test "run_stage passes --max-turns 10 to pr stage (unchanged)" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # pr is the exact match — PR creation budget is 10 turns (includes rebase headroom)
    run_stage "pr" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 10" "$claude_calls" || \
        fail "Expected --max-turns 10 for pr stage. Calls: $(cat "$claude_calls")"
}

@test "run_stage logs pr stage max-turns at default value (10)" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "pr" "prompt" "test-schema.json" "" ""

    grep -q "Max turns: 10 (PR creation" "$LOG_FILE" || \
        fail "Expected PR creation max-turns log. Log: $(cat "$LOG_FILE")"
}

@test "run_stage honours MAX_TURNS_PR env var for pr stage" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    export MAX_TURNS_PR=8

    run_stage "pr" "prompt" "test-schema.json" "" ""

    unset MAX_TURNS_PR
    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 8" "$claude_calls" || \
        fail "Expected --max-turns 8 when MAX_TURNS_PR=8. Calls: $(cat "$claude_calls")"
}

@test "run_stage MAX_TURNS_PR is independent of MAX_TURNS_SIMPLIFY" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    export MAX_TURNS_PR=8
    export MAX_TURNS_SIMPLIFY=3

    run_stage "pr" "prompt" "test-schema.json" "" ""

    unset MAX_TURNS_PR MAX_TURNS_SIMPLIFY
    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 8" "$claude_calls" || \
        fail "Expected --max-turns 8 (MAX_TURNS_PR=8 with MAX_TURNS_SIMPLIFY=3). Calls: $(cat "$claude_calls")"
    grep -q -- "--max-turns 3" "$claude_calls" && \
        fail "pr stage must not be affected by MAX_TURNS_SIMPLIFY" || true
}

@test "run_stage passes --max-turns 20 to pr-review stage (default)" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # pr-review matches the "pr-review" prefix — focused diff analysis = 20 turns
    run_stage "pr-review-iter-1" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 20" "$claude_calls" || \
        fail "Expected --max-turns 20 for pr-review stage. Calls: $(cat "$claude_calls")"
}

@test "run_stage logs pr-review stage max-turns at default value (20)" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "pr-review-iter-1" "prompt" "test-schema.json" "" ""

    grep -q "Max turns: 20 (PR review" "$LOG_FILE" || \
        fail "Expected PR review max-turns log. Log: $(cat "$LOG_FILE")"
}

@test "run_stage honours MAX_TURNS_PR_REVIEW env var for pr-review stage" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    export MAX_TURNS_PR_REVIEW=12

    run_stage "pr-review-iter-1" "prompt" "test-schema.json" "" ""

    unset MAX_TURNS_PR_REVIEW
    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 12" "$claude_calls" || \
        fail "Expected --max-turns 12 when MAX_TURNS_PR_REVIEW=12. Calls: $(cat "$claude_calls")"
}

@test "run_stage pr-review budget ignores MAX_TURNS_SIMPLIFY env var" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    export MAX_TURNS_SIMPLIFY=99

    run_stage "pr-review-iter-1" "prompt" "test-schema.json" "" ""

    unset MAX_TURNS_SIMPLIFY
    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 20" "$claude_calls" || \
        fail "Expected --max-turns 20 (pr-review unchanged by MAX_TURNS_SIMPLIFY). Calls: $(cat "$claude_calls")"
    grep -q -- "--max-turns 99" "$claude_calls" && \
        fail "pr-review should not honour MAX_TURNS_SIMPLIFY" || true
}

@test "run_stage pr budget ignores MAX_TURNS_SIMPLIFY env var" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    export MAX_TURNS_SIMPLIFY=99

    run_stage "pr" "prompt" "test-schema.json" "" ""

    unset MAX_TURNS_SIMPLIFY
    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 10" "$claude_calls" || \
        fail "Expected --max-turns 10 (pr unchanged by MAX_TURNS_SIMPLIFY). Calls: $(cat "$claude_calls")"
    grep -q -- "--max-turns 99" "$claude_calls" && \
        fail "pr should not honour MAX_TURNS_SIMPLIFY" || true
}

@test "run_stage pr-review budget ignores MAX_TURNS_FIX_REVIEW env var" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    export MAX_TURNS_FIX_REVIEW=99

    run_stage "pr-review-iter-1" "prompt" "test-schema.json" "" ""

    unset MAX_TURNS_FIX_REVIEW
    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 20" "$claude_calls" || \
        fail "Expected --max-turns 20 (pr-review unchanged by MAX_TURNS_FIX_REVIEW). Calls: $(cat "$claude_calls")"
    grep -q -- "--max-turns 99" "$claude_calls" && \
        fail "pr-review should not honour MAX_TURNS_FIX_REVIEW" || true
}

@test "run_stage pr-review retry_same keeps the pinned 20-turn cap (issue #900)" {
    # pr-review's cap is hard-wired (default 20, env: MAX_TURNS_PR_REVIEW),
    # not stage-type derived, so it must stay pinned through a same-model
    # retry (e.g. rate_limit) rather than being dropped the way an uncapped
    # max-turns retry drops --max-turns.
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    local counter_file="$TEST_TMP/call-counter.txt"
    printf '0' > "$counter_file"
    timeout() {
        shift; shift; shift; shift
        local n
        n=$(cat "$counter_file")
        n=$((n + 1))
        printf '%s' "$n" > "$counter_file"
        echo "$@" >> "$claude_calls"
        if (( n == 1 )); then
            echo '{"is_error":true,"result":"rate limit exceeded, please retry"}'
        else
            echo '{"result":"ok","structured_output":{"status":"success"}}'
        fi
    }
    export -f timeout
    export counter_file claude_calls

    # detect_rate_limit(true) drives handle_rate_limit()'s backoff sleep
    # before decide-action.sh is ever reached; stub it out so the test stays
    # fast (mirrors the existing retry_same watchdog test above).
    sleep() { :; }
    export -f sleep

    run_stage "pr-review-iter-1" "prompt" "test-schema.json" "" ""

    local final_count
    final_count=$(cat "$counter_file")
    (( final_count == 2 )) || \
        fail "Expected 2 claude calls (rate-limit retry_same), got $final_count"

    local second_call_args
    second_call_args=$(sed -n '2p' "$claude_calls")
    [[ "$second_call_args" == *"--max-turns 20"* ]] || \
        fail "pr-review retry must keep the pinned 20-turn cap. Args: $second_call_args"
}

# =============================================================================
# STAGE-TYPE-AWARE MAX-TURNS OVERRIDES (simplify + fix/fix-review-*)
# =============================================================================

@test "run_stage passes --max-turns 15 to haiku for simplify stage (default)" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # simplify is a light-tier stage — resolves to haiku
    run_stage "simplify-task-1-iter-1" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 15" "$claude_calls" || \
        fail "Expected --max-turns 15 for simplify haiku. Calls: $(cat "$claude_calls")"
}

@test "run_stage respects MAX_TURNS_SIMPLIFY env var for simplify stage" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    export MAX_TURNS_SIMPLIFY=8

    run_stage "simplify-task-1-iter-1" "prompt" "test-schema.json" "" ""

    unset MAX_TURNS_SIMPLIFY
    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 8" "$claude_calls" || \
        fail "Expected --max-turns 8 (MAX_TURNS_SIMPLIFY=8). Calls: $(cat "$claude_calls")"
}

@test "run_stage uses default --max-turns 15 for simplify when MAX_TURNS_SIMPLIFY is unset" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    unset MAX_TURNS_SIMPLIFY

    run_stage "simplify-task-1-iter-1" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 15" "$claude_calls" || \
        fail "Expected default --max-turns 15 when MAX_TURNS_SIMPLIFY is unset. Calls: $(cat "$claude_calls")"
}

@test "run_stage logs simplify haiku cap with env var name" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "simplify-task-1-iter-1" "prompt" "test-schema.json" "" ""

    grep -q "MAX_TURNS_SIMPLIFY" "$LOG_FILE" || \
        fail "Expected MAX_TURNS_SIMPLIFY in log. Log: $(cat "$LOG_FILE")"
}

@test "run_stage passes --max-turns 30 to sonnet for fix stage (default)" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # fix is standard tier — resolves to sonnet; model_override ensures sonnet
    run_stage "fix-iter-1" "prompt" "test-schema.json" "" "" "" "sonnet"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 30" "$claude_calls" || \
        fail "Expected --max-turns 30 for fix sonnet. Calls: $(cat "$claude_calls")"
}

@test "run_stage passes --max-turns 30 to sonnet for fix-review stage (default)" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # fix-review-* matches the "fix" prefix; model_override ensures sonnet
    run_stage "fix-review-task-1-iter-1" "prompt" "test-schema.json" "" "" "" "sonnet"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 30" "$claude_calls" || \
        fail "Expected --max-turns 30 for fix-review sonnet. Calls: $(cat "$claude_calls")"
}

@test "run_stage respects MAX_TURNS_FIX_REVIEW env var for fix stage" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    export MAX_TURNS_FIX_REVIEW=15

    run_stage "fix-iter-1" "prompt" "test-schema.json" "" "" "" "sonnet"

    unset MAX_TURNS_FIX_REVIEW
    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 15" "$claude_calls" || \
        fail "Expected --max-turns 15 (MAX_TURNS_FIX_REVIEW=15). Calls: $(cat "$claude_calls")"
}

@test "run_stage logs fix sonnet cap with env var name" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    timeout() {
        shift; shift; shift; shift
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "fix-iter-1" "prompt" "test-schema.json" "" "" "" "sonnet"

    grep -q "MAX_TURNS_FIX_REVIEW" "$LOG_FILE" || \
        fail "Expected MAX_TURNS_FIX_REVIEW in log. Log: $(cat "$LOG_FILE")"
}

@test "run_stage respects MAX_TURNS_FIX_REVIEW env var for fix-review stage" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    export MAX_TURNS_FIX_REVIEW=15

    run_stage "fix-review-task-1-iter-1" "prompt" "test-schema.json" "" "" "" "sonnet"

    unset MAX_TURNS_FIX_REVIEW
    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 15" "$claude_calls" || \
        fail "Expected --max-turns 15 (MAX_TURNS_FIX_REVIEW=15 for fix-review). Calls: $(cat "$claude_calls")"
}

@test "run_stage uses default --max-turns 30 for fix-review when MAX_TURNS_FIX_REVIEW is unset" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout
    unset MAX_TURNS_FIX_REVIEW

    run_stage "fix-review-task-1-iter-1" "prompt" "test-schema.json" "" "" "" "sonnet"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 30" "$claude_calls" || \
        fail "Expected default --max-turns 30 when MAX_TURNS_FIX_REVIEW is unset. Calls: $(cat "$claude_calls")"
}

@test "run_stage does not apply simplify cap when model is not haiku" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # simplify with model_override=sonnet must NOT get the 15-turn simplify cap
    run_stage "simplify-task-1-iter-1" "prompt" "test-schema.json" "" "" "" "sonnet"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 15" "$claude_calls" && \
        fail "Should not apply --max-turns 15 simplify cap when model is sonnet" || true
}

@test "run_stage does not apply fix cap when model is not sonnet" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    # fix with model_override=opus must NOT get the 30-turn fix cap
    run_stage "fix-iter-1" "prompt" "test-schema.json" "" "" "" "opus"

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 30" "$claude_calls" && \
        fail "Should not apply --max-turns 30 fix cap when model is opus" || true
}

# =============================================================================
# _APPLY_STAGE_ACTION — STAGE_RESULT ENVELOPE SHAPE
#
# The same 4 escalation behaviors (max_turns, timeout, empty, structured-error)
# expressed via the stage_result + _apply_stage_action interface
# (issue #178 PR-A, task 4). No behavior change — these tests verify the new
# dispatch surface is consistent with the run_stage test assertions above.
#
# Convention: bail exits 1 and emits the envelope; accept/escalate/retry_same
# exit 0 and emit the envelope.  The error_kind field in the envelope
# identifies which escalation path triggered the bail/escalate decision.
# =============================================================================

@test "_apply_stage_action: bail exits 1 and preserves error_kind for max_turns_exhausted_at_ceiling" {
	# max_turns behavior: run_stage calls _apply_stage_action with bail when
	# opus (ceiling) hits error_max_turns. The envelope must survive intact so
	# callers can inspect error_kind without re-running the stage.
	local stage_result
	stage_result=$(jq -nc '{
		status: "error",
		output: null,
		raw: "{\"subtype\":\"error_max_turns\"}",
		denials: [],
		model: "opus",
		error_kind: "max_turns_exhausted_at_ceiling",
		elapsed_ms: 5000
	}')

	run _apply_stage_action "$stage_result" "bail" "max_turns_exhausted_at_ceiling"
	[ "$status" -eq 1 ]

	# Envelope must be emitted on stdout so callers can inspect error_kind.
	local emitted_envelope
	emitted_envelope=$(printf '%s' "$output" | grep '^{' | tail -1)
	[ -n "$emitted_envelope" ] || \
		fail "_apply_stage_action bail must emit stage_result on stdout"

	local error_kind
	error_kind=$(printf '%s' "$emitted_envelope" | jq -r '.error_kind // empty')
	[ "$error_kind" = "max_turns_exhausted_at_ceiling" ] || \
		fail "Expected error_kind=max_turns_exhausted_at_ceiling, got: $error_kind"

	local envelope_status
	envelope_status=$(printf '%s' "$emitted_envelope" | jq -r '.status')
	[ "$envelope_status" = "error" ] || \
		fail "Expected envelope status=error, got: $envelope_status"
}

@test "_apply_stage_action: bail exits 1 and preserves error_kind for timeout" {
	# timeout behavior: run_stage calls _apply_stage_action with bail when
	# both initial attempt and retry time out at the ceiling model.
	local stage_result
	stage_result=$(jq -nc '{
		status: "error",
		output: null,
		raw: "",
		denials: [],
		model: "opus",
		error_kind: "timeout",
		elapsed_ms: 60000
	}')

	run _apply_stage_action "$stage_result" "bail" "timeout"
	[ "$status" -eq 1 ]

	local emitted_envelope
	emitted_envelope=$(printf '%s' "$output" | grep '^{' | tail -1)
	[ -n "$emitted_envelope" ] || \
		fail "_apply_stage_action bail must emit stage_result on stdout"

	local error_kind
	error_kind=$(printf '%s' "$emitted_envelope" | jq -r '.error_kind // empty')
	[ "$error_kind" = "timeout" ] || \
		fail "Expected error_kind=timeout, got: $error_kind"

	local envelope_status
	envelope_status=$(printf '%s' "$emitted_envelope" | jq -r '.status')
	[ "$envelope_status" = "error" ] || \
		fail "Expected envelope status=error, got: $envelope_status"
}

@test "_apply_stage_action: bail exits 1 and preserves error_kind for no_structured_output" {
	# empty behavior: run_stage calls _apply_stage_action with bail when no
	# structured output can be extracted even after escalation attempts.
	local stage_result
	stage_result=$(jq -nc '{
		status: "error",
		output: null,
		raw: "{\"result\":\"some text\",\"is_error\":true}",
		denials: [],
		model: "sonnet",
		error_kind: "no_structured_output",
		elapsed_ms: 10000
	}')

	run _apply_stage_action "$stage_result" "bail" "no_structured_output"
	[ "$status" -eq 1 ]

	local emitted_envelope
	emitted_envelope=$(printf '%s' "$output" | grep '^{' | tail -1)
	[ -n "$emitted_envelope" ] || \
		fail "_apply_stage_action bail must emit stage_result on stdout"

	local error_kind
	error_kind=$(printf '%s' "$emitted_envelope" | jq -r '.error_kind // empty')
	[ "$error_kind" = "no_structured_output" ] || \
		fail "Expected error_kind=no_structured_output, got: $error_kind"

	local envelope_status
	envelope_status=$(printf '%s' "$emitted_envelope" | jq -r '.status')
	[ "$envelope_status" = "error" ] || \
		fail "Expected envelope status=error, got: $envelope_status"
}

@test "_apply_stage_action: escalate exits 0 and emits envelope for structured_error" {
	# structured-error behavior: run_stage calls _apply_stage_action with
	# escalate when the agent returned status:error without permission_denials.
	# The shim emits the envelope and exits 0; the re-run lives in run_stage
	# (PR-A pass-through; PR-B will invoke escalation-policy skill here).
	local stage_result
	stage_result=$(jq -nc '{
		status: "error",
		output: {status: "error", error: "first attempt failed"},
		raw: "{\"structured_output\":{\"status\":\"error\"}}",
		denials: [],
		model: "haiku",
		error_kind: null,
		elapsed_ms: 3000
	}')

	run _apply_stage_action "$stage_result" "escalate" "structured_error"
	[ "$status" -eq 0 ]

	# Envelope must be emitted so callers can inspect output.status.
	local emitted_envelope
	emitted_envelope=$(printf '%s' "$output" | grep '^{' | tail -1)
	[ -n "$emitted_envelope" ] || \
		fail "_apply_stage_action escalate must emit stage_result on stdout"

	# The structured error's .output.status must survive in the emitted envelope
	# so the caller (run_stage / future PR-B skill) can act on the original result.
	local agent_status
	agent_status=$(printf '%s' "$emitted_envelope" | jq -r '.output.status // empty')
	[ "$agent_status" = "error" ] || \
		fail "Expected output.status=error in emitted envelope, got: $agent_status"
}

@test "_apply_stage_action: retry_same exits 0 and emits stage_result envelope unchanged" {
	# retry_same behavior: run_stage calls _apply_stage_action with retry_same
	# for rate-limit scenarios. The shim must emit the envelope and return 0 so
	# the caller can re-issue the stage; the envelope must survive intact.
	local stage_result
	stage_result=$(jq -nc '{
		status: "error",
		output: null,
		raw: "{\"result\":\"rate limited\",\"is_error\":true}",
		denials: [],
		model: "sonnet",
		error_kind: "rate_limit",
		elapsed_ms: 2000
	}')

	run _apply_stage_action "$stage_result" "retry_same" "rate_limit"
	[ "$status" -eq 0 ]

	# Envelope must be emitted on stdout so callers can inspect stage_result.
	local emitted_envelope
	emitted_envelope=$(printf '%s' "$output" | grep '^{' | tail -1)
	[ -n "$emitted_envelope" ] || \
		fail "_apply_stage_action retry_same must emit stage_result on stdout"

	# The error_kind must survive unchanged so the caller knows why retry was
	# requested (PR-B will use this to drive the retry decision).
	local error_kind
	error_kind=$(printf '%s' "$emitted_envelope" | jq -r '.error_kind // empty')
	[ "$error_kind" = "rate_limit" ] || \
		fail "Expected error_kind=rate_limit in emitted envelope, got: $error_kind"
}

# =============================================================================
# TASK-EXTRACTION — DEPTH-AGNOSTIC HEADING ACCEPTANCE
#
# The parse_issue stage slices the section via the shared _extract_tasks_section
# helper (real orchestrator code, sourced by source_orchestrator_functions), so
# these tests exercise the production matcher directly instead of a hand-copied
# awk literal — they cannot drift when the pattern changes.  The helper accepts
# any ATX heading depth (## and ###), mirroring _issue_body_tasks_section in
# issue-body-lib.sh (see ISSUE_TASKS_HEADING_ERE).
# =============================================================================

@test "task-extraction awk: ##-headed body yields non-empty tasks_section" {
	local body
	body=$(printf '%s\n' \
		'## Implementation Tasks' \
		'' \
		'- [ ] `[bash-script-craftsman]` Task one')

	local tasks_section
	tasks_section=$(_extract_tasks_section "$body")

	[[ -n "$tasks_section" ]] || \
		fail "##-headed body must yield non-empty tasks_section"
}

@test "task-extraction awk: ###-headed body yields non-empty tasks_section" {
	local body
	body=$(printf '%s\n' \
		'### Implementation Tasks' \
		'' \
		'- [ ] `[bash-script-craftsman]` Task one')

	local tasks_section
	tasks_section=$(_extract_tasks_section "$body")

	[[ -n "$tasks_section" ]] || \
		fail "###-headed body must yield non-empty tasks_section"
}

@test "task-extraction awk: ###-headed section ends at next heading" {
	# Section extraction must stop at the next ## or deeper heading so that
	# content from Acceptance Criteria and similar sections is not mistaken
	# for task lines.
	local body
	body=$(printf '%s\n' \
		'### Implementation Tasks' \
		'' \
		'- [ ] `[bash-script-craftsman]` Task one' \
		'' \
		'## Acceptance Criteria' \
		'' \
		'- [ ] All tasks complete')

	local tasks_section
	tasks_section=$(_extract_tasks_section "$body")

	[[ "$tasks_section" != *"All tasks complete"* ]] || \
		fail "Section extraction must stop at next heading"
	[[ "$tasks_section" == *"Task one"* ]] || \
		fail "tasks_section must contain task lines before the boundary"
}

# =============================================================================
# VALIDATE_PLAN GREP — DEPTH-AGNOSTIC HEADING ACCEPTANCE
#
# The validate_plan stage grep gate must accept any ATX heading depth
# (## and ###) for the Implementation Tasks section.  These tests assert
# against the real shared matcher ISSUE_TASKS_HEADING_ERE (grep -qiE), the same
# constant the production resume-path guard uses, so they cannot drift.
# =============================================================================

@test "validate_plan grep: ##-headed body file passes section check" {
	local issue_body_file="$TEST_TMP/issue-body.md"
	printf '%s\n' \
		'## Implementation Tasks' \
		'' \
		'- [ ] `[bash-script-craftsman]` Task one' \
		> "$issue_body_file"

	grep -qiE "$ISSUE_TASKS_HEADING_ERE" "$issue_body_file" || \
		fail "validate_plan grep must accept ##-headed Implementation Tasks"
}

@test "validate_plan grep: ###-headed body file passes section check" {
	local issue_body_file="$TEST_TMP/issue-body.md"
	printf '%s\n' \
		'### Implementation Tasks' \
		'' \
		'- [ ] `[bash-script-craftsman]` Task one' \
		> "$issue_body_file"

	grep -qiE "$ISSUE_TASKS_HEADING_ERE" "$issue_body_file" || \
		fail "validate_plan grep must accept ###-headed Implementation Tasks"
}

# =============================================================================
# GET_STAGE_TIMEOUT — test-iter
# =============================================================================

@test "get_stage_timeout returns 1500 for 'test-iter'" {
	local result
	result=$(get_stage_timeout "test-iter")
	[ "$result" -eq 1500 ] || \
		fail "Expected 1500 for test-iter, got: $result"
}

@test "get_stage_timeout returns 1500 for 'test-iter-1' (glob match)" {
	local result
	result=$(get_stage_timeout "test-iter-1")
	[ "$result" -eq 1500 ] || \
		fail "Expected 1500 for test-iter-1, got: $result"
}

@test "get_stage_timeout returns 1500 for 'test-iter-2' (glob match)" {
	local result
	result=$(get_stage_timeout "test-iter-2")
	[ "$result" -eq 1500 ] || \
		fail "Expected 1500 for test-iter-2, got: $result"
}

@test "calc_test_loop_budget derives from the raised test-iter timeout" {
	# Budget = get_stage_timeout("test-iter") × max(planned,1) + slack.
	# With the raised 1500s timeout the budget must widen accordingly.
	local result
	TEST_LOOP_WALL_BUDGET="" \
		TEST_LOOP_PLANNED_ITERATIONS=2 \
		TEST_ITER_WALL_TIME_SLACK=300 \
		result=$(calc_test_loop_budget)
	[ "$result" -eq 3300 ] || \
		fail "Expected 1500*2+300=3300, got: $result"
}

# =============================================================================
# _BUILD_BASH_TEST_COMMAND — parallelized bats with tests/*.bats
# =============================================================================

@test "_build_bash_test_command emits --jobs in tests/*.bats suffix when parallel available" {
	# Mock bats with --jobs support
	cat > "$TEST_TMP/bin/bats" << 'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--help" ]]; then
	printf '%s\n' "Usage: bats [OPTIONS] <tests>" \
		"  -j, --jobs <jobs>  Number of parallel jobs"
	exit 0
fi
exit 0
EOF
	chmod +x "$TEST_TMP/bin/bats"

	# Mock parallel backend so the --jobs guard passes
	printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/bin/parallel"
	chmod +x "$TEST_TMP/bin/parallel"

	mkdir -p "$TEST_TMP/tests"
	touch "$TEST_TMP/tests/foo.bats"

	local result
	result=$(_build_bash_test_command "$TEST_TMP")
	[[ "$result" == *" --jobs "* ]] || \
		fail "Expected '--jobs' in tests/*.bats suffix. Got: $result"
	[[ "$result" == *" tests/"*".bats" ]] || \
		fail "Expected 'tests/*.bats' in command. Got: $result"
}

@test "_build_bash_test_command tests/*.bats suffix omits --jobs when parallel unavailable" {
	# This test asserts the serial fallback when no parallel backend
	# exists. A host-installed parallel/rush (outside the mock bin)
	# would satisfy the guard and invalidate the assertion, so skip.
	if command -v parallel > /dev/null 2>&1 \
		|| command -v rush > /dev/null 2>&1; then
		skip "host has a parallel backend; serial fallback untestable"
	fi

	# Mock bats with --jobs support but no parallel/rush binary
	cat > "$TEST_TMP/bin/bats" << 'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--help" ]]; then
	printf '%s\n' "Usage: bats [OPTIONS] <tests>" \
		"  -j, --jobs <jobs>  Number of parallel jobs"
	exit 0
fi
exit 0
EOF
	chmod +x "$TEST_TMP/bin/bats"

	# Ensure parallel and rush are absent from PATH
	rm -f "$TEST_TMP/bin/parallel" "$TEST_TMP/bin/rush"

	mkdir -p "$TEST_TMP/tests"
	touch "$TEST_TMP/tests/foo.bats"

	local result
	result=$(_build_bash_test_command "$TEST_TMP")
	[[ "$result" != *" --jobs "* ]] || \
		fail "Should not include --jobs when no parallel backend. Got: $result"
	[[ "$result" == *" tests/"*".bats" ]] || \
		fail "Expected 'tests/*.bats' in command. Got: $result"
}

# =============================================================================
# _BUILD_BASH_TEST_COMMAND — targeted changed-suite list (issue #686)
#
# $2 (changed_bats_files) is an optional newline-separated list of
# repo-relative *.bats paths. When non-empty, the command narrows to just
# those suites instead of globbing every file. Roots are derived from the
# changed paths themselves rather than a fixed allowlist (issue #836):
#   - .claude/scripts/implement-issue-test/ — special-cased because it runs
#     via run-tests.sh, which cds into its own directory first, so it is
#     passed basenames only.
#   - anything else ending in *.bats — run directly via bats using its full
#     relative path, whatever directory it lives in (tests/, scripts/, or
#     any other root a consuming repo happens to use).
# Only the halves with at least one member are emitted: a change confined to
# one root must not invoke the other tool with zero arguments (that would run
# every suite instead of none). An empty list, or a list containing an entry
# that isn't even a *.bats path, falls back to the unchanged full-suite
# command.
# =============================================================================

@test "_build_bash_test_command targets a single implement-issue-test suite by basename" {
	mkdir -p "$TEST_TMP/.claude/scripts/implement-issue-test"
	printf '#!/usr/bin/env bash\nexit 0\n' \
		> "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"
	chmod +x "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"

	local result
	result=$(_build_bash_test_command "$TEST_TMP" \
		".claude/scripts/implement-issue-test/test-foo.bats")

	[[ "$result" == *"run-tests.sh test-foo.bats"* ]] || \
		fail "Expected run-tests.sh targeted with basename test-foo.bats. Got: $result"
	[[ "$result" != *"tests/"* ]] || \
		fail "Must not invoke the tests/ root when no changed file is under it. Got: $result"
}

@test "_build_bash_test_command joins multiple implement-issue-test suites as separate basenames" {
	mkdir -p "$TEST_TMP/.claude/scripts/implement-issue-test"
	printf '#!/usr/bin/env bash\nexit 0\n' \
		> "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"
	chmod +x "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"

	local changed
	changed=$(printf '%s\n' \
		".claude/scripts/implement-issue-test/test-foo.bats" \
		".claude/scripts/implement-issue-test/test-bar.bats")
	local result
	result=$(_build_bash_test_command "$TEST_TMP" "$changed")

	[[ "$result" == *"test-foo.bats"* ]] || \
		fail "Expected test-foo.bats in command. Got: $result"
	[[ "$result" == *"test-bar.bats"* ]] || \
		fail "Expected test-bar.bats in command. Got: $result"
	[[ "$result" != *"implement-issue-test/test-foo.bats"* ]] || \
		fail "Expected basename, not full path, passed to run-tests.sh. Got: $result"
}

@test "_build_bash_test_command targets a tests/ suite directly without invoking run-tests.sh" {
	mkdir -p "$TEST_TMP/tests"
	touch "$TEST_TMP/tests/bar.bats"

	local result
	result=$(_build_bash_test_command "$TEST_TMP" "tests/bar.bats")

	[[ "$result" == *"tests/bar.bats"* ]] || \
		fail "Expected tests/bar.bats targeted directly. Got: $result"
	[[ "$result" != *"implement-issue-test"* ]] || \
		fail "Must not invoke the implement-issue-test root with zero arguments. Got: $result"
	[[ "$result" != *"&&"* ]] || \
		fail "A single-root change must not compose the other root. Got: $result"
}

@test "_build_bash_test_command runs both halves when the changed list spans both roots" {
	mkdir -p "$TEST_TMP/.claude/scripts/implement-issue-test" "$TEST_TMP/tests"
	printf '#!/usr/bin/env bash\nexit 0\n' \
		> "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"
	chmod +x "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"
	touch "$TEST_TMP/tests/bar.bats"

	local changed
	changed=$(printf '%s\n' \
		".claude/scripts/implement-issue-test/test-foo.bats" \
		"tests/bar.bats")
	local result
	result=$(_build_bash_test_command "$TEST_TMP" "$changed")

	[[ "$result" == *"run-tests.sh test-foo.bats"* ]] || \
		fail "Expected the implement-issue-test half targeted. Got: $result"
	[[ "$result" == *"tests/bar.bats"* ]] || \
		fail "Expected the tests/ half targeted. Got: $result"
	[[ "$result" == *"&&"* ]] || \
		fail "Expected both root halves composed with &&. Got: $result"
}

@test "_build_bash_test_command falls back to the full suite when the changed list is empty" {
	mkdir -p "$TEST_TMP/tests"
	touch "$TEST_TMP/tests/foo.bats"

	local baseline targeted
	baseline=$(_build_bash_test_command "$TEST_TMP")
	targeted=$(_build_bash_test_command "$TEST_TMP" "")

	[ "$targeted" == "$baseline" ] || \
		fail "Empty changed list must fall back to the unchanged full-suite command." \
			"Baseline: $baseline / Targeted: $targeted"
}

@test "_build_bash_test_command falls back to the full suite when no entry matches a known root" {
	mkdir -p "$TEST_TMP/tests"
	touch "$TEST_TMP/tests/foo.bats"

	local baseline targeted
	baseline=$(_build_bash_test_command "$TEST_TMP")
	targeted=$(_build_bash_test_command "$TEST_TMP" \
		".claude/scripts/some-other-script.sh")

	[ "$targeted" == "$baseline" ] || \
		fail "A changed list with no entry under a known bats root must fall back" \
			"to the unchanged full-suite command. Baseline: $baseline / Targeted: $targeted"
}

@test "_build_bash_test_command targets a *.bats suite outside tests/ directly by path (issue #836)" {
	# A consuming repo whose suites sit at scripts/*.bats (outside both the
	# implement-issue-test and tests/ roots) must still get a narrowed
	# command that runs the changed suite, derived from its own path,
	# rather than falling back to the full suite or silently running
	# nothing. Running exactly this file is how #836's regression was
	# caught in the first place.
	mkdir -p "$TEST_TMP/tests"
	touch "$TEST_TMP/tests/foo.bats"

	local baseline targeted
	baseline=$(_build_bash_test_command "$TEST_TMP")
	targeted=$(_build_bash_test_command "$TEST_TMP" \
		"scripts/test-ha-energy-inventory.bats")

	[[ "$targeted" == *"scripts/test-ha-energy-inventory.bats"* ]] || \
		fail "Expected scripts/test-ha-energy-inventory.bats targeted" \
			"directly. Got: $targeted"
	[ "$targeted" != "$baseline" ] || \
		fail "A *.bats path outside the fixed roots must narrow, not fall" \
			"back to the unchanged full-suite command. Got: $targeted"
}

@test "_build_bash_test_command joins bats suites from different non-impl directories in one invocation" {
	# Roots are derived per-path, not from a fixed allowlist, so a tests/
	# suite and a scripts/ suite changing together must both run — joined
	# into the same bats invocation since neither needs run-tests.sh.
	mkdir -p "$TEST_TMP/tests"
	touch "$TEST_TMP/tests/bar.bats"

	local changed result
	changed=$(printf '%s\n' \
		"tests/bar.bats" \
		"scripts/test-ha-recorder-backfill.bats")
	result=$(_build_bash_test_command "$TEST_TMP" "$changed")

	[[ "$result" == *"tests/bar.bats"* ]] || \
		fail "Expected tests/bar.bats targeted. Got: $result"
	[[ "$result" == *"scripts/test-ha-recorder-backfill.bats"* ]] || \
		fail "Expected scripts/test-ha-recorder-backfill.bats targeted." \
			"Got: $result"
	[[ "$result" != *"implement-issue-test"* ]] || \
		fail "Must not invoke the implement-issue-test root with zero" \
			"arguments. Got: $result"
	[[ "$result" != *"&&"* ]] || \
		fail "Both non-impl suites belong in one bats invocation, not" \
			"composed halves. Got: $result"
}

@test "_build_bash_test_command falls back to the full suite when the changed list mixes a *.bats path with a non-bats path" {
	# A genuinely unresolved entry (not even a *.bats path) mixed with a
	# resolvable one must not silently narrow to only the resolvable file
	# and thereby omit the unresolved one from the run — it must fall back
	# to the full suite so nothing changed is skipped.
	mkdir -p "$TEST_TMP/tests"
	touch "$TEST_TMP/tests/bar.bats"

	local changed baseline targeted
	changed=$(printf '%s\n' \
		"tests/bar.bats" \
		".claude/scripts/some-other-script.sh")
	baseline=$(_build_bash_test_command "$TEST_TMP")
	targeted=$(_build_bash_test_command "$TEST_TMP" "$changed")

	[ "$targeted" == "$baseline" ] || \
		fail "A changed list mixing a resolvable *.bats path with a" \
			"non-bats path must fall back to the full-suite command rather" \
			"than a narrowed one that omits the unresolved file." \
			"Baseline: $baseline / Targeted: $targeted"
}

@test "_build_bash_test_command logs the unresolved file that forced the full-suite fallback" {
	# The full-suite fallback above silently widens the run, but nothing
	# names *which* changed file couldn't be narrowed. Without a log line
	# naming it, the omission from the narrowed command is invisible to
	# anyone reading the log (issue #836).
	mkdir -p "$TEST_TMP/tests"
	touch "$TEST_TMP/tests/bar.bats"

	local changed
	changed=$(printf '%s\n' \
		"tests/bar.bats" \
		".claude/scripts/some-other-script.sh")
	_build_bash_test_command "$TEST_TMP" "$changed" > /dev/null

	grep -qF ".claude/scripts/some-other-script.sh" "$LOG_FILE" || \
		fail "Expected the unresolved file" \
			".claude/scripts/some-other-script.sh to be named in $LOG_FILE" \
			"so the fallback's omission is visible. Log contents:" \
			"$(cat "$LOG_FILE" 2>/dev/null)"
}

# =============================================================================
# NON-BLOCKING FULL-SUITE BATS CHECK — runs for every scope, bash included
#
# Issue #686 narrows the bash-scope test loop to the PR's changed *.bats
# suites instead of the full run, so a broken suite outside that changed list
# (e.g. a long-red test-verdict-parsing.bats, #17/#524) would no longer be
# caught inside the loop for ANY scope, not just typescript/ts-frontend/mixed.
# To stop that from hiding, main() runs an informational, NON-BLOCKING
# full-suite BATS check via run-tests.sh unconditionally — no scope excludes
# it, bash included — and, on a red suite, records the degraded-stage signal
# `test:bats_full_suite_red` in DEGRADED_STAGES — mirroring the existing Jest
# full-suite check at L7441-7465.
#
# These tests pin that contract:
#   - static: the orchestrator wires the degraded signal into DEGRADED_STAGES
#     and runs the check unconditionally, with no scope gate excluding bash
#     (binds to the real source).
#   - functional: bash, typescript, and mixed scopes with a red suite all
#     record the signal and write it to status.json; a green suite records
#     nothing.
#
# The functional tests reproduce main()'s inline block (it is not a callable
# function) — the same pattern used by the deploy-verify degraded-flag tests in
# test-deploy-verify.bats.
# =============================================================================

# Faithful reproduction of main()'s non-blocking full-suite BATS check
# (issue #524, ungated for bash by #686). Runs the full bats suite
# unconditionally — scope is accepted only for call-site readability, it no
# longer gates anything; on a non-zero run it appends the degraded-stage
# signal. Never returns non-zero — the check is informational and must not
# halt the pipeline.
_repro_full_suite_bats_check() {
	local scope="$1"
	local run_tests_cmd="$2"
	eval "$run_tests_cmd" > /dev/null 2>&1 \
		|| DEGRADED_STAGES+=("test:bats_full_suite_red")
	return 0
}

@test "full-suite BATS check records test:bats_full_suite_red in DEGRADED_STAGES" {
	# Static: the orchestrator must wire the degraded-stage signal for the
	# non-blocking full-suite BATS check into DEGRADED_STAGES (issue #524).
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")
	[[ "$script_content" == *'DEGRADED_STAGES+=("test:bats_full_suite_red")'* ]] || \
		fail "Orchestrator must append test:bats_full_suite_red to DEGRADED_STAGES on a red full-suite BATS run"
}

@test "full-suite BATS check is not gated to non-bash scope and also runs for bash" {
	# Static: issue #686 narrows the bash test loop to the PR's changed
	# suites, so the full-suite check must stay reachable for EVERY scope,
	# bash included. Anchor on the call-site block in main() — from its
	# header banner to the _bats_full_suite_outcome call — and require each
	# landmark to be present and in order, so a moved or renamed block fails
	# loudly instead of the test inspecting an unrelated window (#1070).
	local -a landmarks=(
		'NON-BLOCKING FULL-SUITE BATS CHECK'
		'local bats_runner='
		'if [[ -f "$bats_runner" ]]; then'
		'_run_bounded_process_group'
		'bash "$bats_runner"'
		'_bats_full_suite_outcome "$bats_full_rc"'
	)
	local landmark
	local prev_line=0
	local line
	local start_line=0
	local end_line=0
	local i
	for i in "${!landmarks[@]}"; do
		landmark="${landmarks[$i]}"
		line=$(awk -v n="$prev_line" -v pat="$landmark" \
			'NR > n && index($0, pat) { print NR; exit }' \
			"$ORCHESTRATOR_SCRIPT")
		[ -n "$line" ] || \
			fail "Call-site landmark missing or out of order after line $prev_line: $landmark"
		((i == 0)) && start_line=$line
		end_line=$line
		prev_line=$line
	done

	local window
	window=$(awk -v s="$start_line" -v e="$end_line" \
		'NR >= s && NR <= e' "$ORCHESTRATOR_SCRIPT")
	[ -n "$window" ] || fail "Could not locate the full-suite BATS check block"
	[[ "$window" != *'!= "bash"'* ]] || \
		fail "Full-suite BATS check must no longer exclude the bash scope (#686). Window: $window"
	# Any scope condition (if/elif/case/[[ ]]/&&/||) in the executable lines
	# gates the check, whatever the variable name or operator (#1070).
	local scope_gate
	scope_gate=$(grep -v '^[[:space:]]*#' <<< "$window" | \
		grep -E '(\[\[|\bif\b|\belif\b|\bcase\b|&&|\|\|).*scope|scope.*(\]\]|&&|\|\||\bin\b)' || true)
	[ -z "$scope_gate" ] || \
		fail "Full-suite BATS check must not be gated on any scope condition. Offending: $scope_gate"
	[[ "$window" == *run-tests.sh* ]] || \
		fail "Full-suite BATS check must invoke run-tests.sh (full suite). Window: $window"
}

@test "non-bash scope with a red full-suite BATS run records the degraded signal" {
	# Functional: a red run-tests.sh on a typescript-scope branch must record
	# test:bats_full_suite_red without hard-failing (non-blocking), and the flag
	# must be written through to status.json so the batch summary surfaces it.
	local -a DEGRADED_STAGES=()
	local red_suite="$TEST_TMP/run-tests-red.sh"
	printf '#!/usr/bin/env bash\nexit 1\n' > "$red_suite"
	chmod +x "$red_suite"

	_repro_full_suite_bats_check "typescript" "bash '$red_suite'"
	local rc=$?

	# (a) Non-blocking: the check itself must not fail the pipeline.
	[ "$rc" -eq 0 ] || \
		fail "Full-suite BATS check must be non-blocking; got rc=$rc"

	# (b) The degraded-stage signal must be recorded in DEGRADED_STAGES.
	printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
		| grep -qx 'test:bats_full_suite_red' || \
		fail "Expected test:bats_full_suite_red in DEGRADED_STAGES; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"

	# (c) Visibility: the same recording block main() runs must persist the flag
	# to status.json (.degraded_stages) so it is not silently dropped.
	printf '{"state":"running"}\n' > "$STATUS_FILE"
	local degraded_json
	degraded_json=$(printf '%s\n' \
		"${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
		| jq -R . | jq -s .)
	jq --argjson degraded "$degraded_json" \
		'.degraded_stages = $degraded' "$STATUS_FILE" \
		> "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"

	run jq -r '.degraded_stages[]' "$STATUS_FILE"
	[ "$status" -eq 0 ]
	[[ "$output" == *"test:bats_full_suite_red"* ]] || \
		fail "Expected test:bats_full_suite_red in status.json .degraded_stages; got: $output"
}

@test "mixed scope with a red full-suite BATS run also records the degraded signal" {
	# Functional: the gate must trigger for every non-`bash` scope, not just
	# typescript — mixed is another scope that runs Jest, not the bats suite.
	local -a DEGRADED_STAGES=()
	local red_suite="$TEST_TMP/run-tests-red.sh"
	printf '#!/usr/bin/env bash\nexit 1\n' > "$red_suite"
	chmod +x "$red_suite"

	_repro_full_suite_bats_check "mixed" "bash '$red_suite'"

	printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
		| grep -qx 'test:bats_full_suite_red' || \
		fail "mixed scope must trigger the full-suite BATS check; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

@test "bash scope also runs the full-suite BATS check and records the degraded signal" {
	# Functional: issue #686 narrows the bash-scope test loop to the PR's
	# changed suites, so the informational full-suite check must now cover
	# bash too — a red run records test:bats_full_suite_red just like
	# typescript/mixed, closing the gap a narrowed command would otherwise
	# leave open.
	local -a DEGRADED_STAGES=()
	local red_suite="$TEST_TMP/run-tests-red.sh"
	printf '#!/usr/bin/env bash\nexit 1\n' > "$red_suite"
	chmod +x "$red_suite"

	_repro_full_suite_bats_check "bash" "bash '$red_suite'"

	printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
		| grep -qx 'test:bats_full_suite_red' || \
		fail "bash scope must trigger the full-suite BATS check; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

@test "non-bash scope with a green full-suite BATS run records no degraded signal" {
	# Functional: a passing suite must leave DEGRADED_STAGES untouched so green
	# branches are not falsely flagged.
	local -a DEGRADED_STAGES=()
	local green_suite="$TEST_TMP/run-tests-green.sh"
	printf '#!/usr/bin/env bash\nexit 0\n' > "$green_suite"
	chmod +x "$green_suite"

	_repro_full_suite_bats_check "typescript" "bash '$green_suite'"

	[ "${#DEGRADED_STAGES[@]}" -eq 0 ] || \
		fail "green full-suite BATS run must not record a degraded signal; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

# =============================================================================
# FULL-SUITE BATS CHECK — WALL-CLOCK TIMEOUT (FULL_SUITE_BATS_TIMEOUT)
#
# The informational full-suite check above (`bash "$bats_runner" --ci`) takes
# ~20-35 minutes on a healthy run (#799) and nothing previously bounded its
# OWN runtime, so a wedged suite (e.g. test-stage-runner.bats itself, per the
# deadlock this file documents at test 22) stalled the orchestrator
# indefinitely even though the check exists purely to surface unrelated red
# suites non-blockingly. It is now wrapped in `timeout` with an overridable
# budget (FULL_SUITE_BATS_TIMEOUT, default 2700s / 45 minutes — issue #926's
# evaluation section: generous headroom above the suite's normal 20-35
# minute range); on exit 124 it records a degraded-stage marker distinct
# from a confirmed-red run (test:bats_full_suite_timeout, not
# test:bats_full_suite_red — issue #926 AC3, since a suite that never
# finished is not proof it would have failed) plus an explicit log_warn
# naming the budget it exceeded, and always falls through non-blockingly.
# =============================================================================

@test "FULL_SUITE_BATS_TIMEOUT defaults to 2700 and is overridable" {
	# Static: pins the default-with-override idiom so a future edit cannot
	# hard-code the budget and silently drop the override hook.
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")
	[[ "$script_content" == *'FULL_SUITE_BATS_TIMEOUT="${FULL_SUITE_BATS_TIMEOUT:-2700}"'* ]] || \
		fail "Expected FULL_SUITE_BATS_TIMEOUT default-with-override assignment (default 2700s / 45min)"
}

@test "full-suite BATS check invocation is bounded by a process-group kill" {
	# Static: the actual bats_runner --ci invocation (not the run-tests.sh
	# repro below) must go through _run_bounded_process_group with the
	# FULL_SUITE_BATS_TIMEOUT budget — a bare `timeout CMD` only signals its
	# direct child and cannot reap surviving bats-exec-* descendants (#926
	# AC5). Anchored on the unique invocation line rather than
	# `bash "$bats_runner" --ci`, which also appears verbatim in the
	# CI_EXCLUDED_SUITES comment further up the file.
	local marker_line window start_line end_line
	marker_line=$(awk '/_run_bounded_process_group "\$\{FULL_SUITE_BATS_TIMEOUT:-[0-9]+\}"/{print NR; exit}' \
		"$ORCHESTRATOR_SCRIPT")
	[ -n "$marker_line" ] || \
		fail 'Could not locate the _run_bounded_process_group "${FULL_SUITE_BATS_TIMEOUT:-...}" call'
	start_line=$marker_line
	end_line=$(( marker_line + 3 ))
	window=$(awk -v s="$start_line" -v e="$end_line" \
		'NR >= s && NR <= e' "$ORCHESTRATOR_SCRIPT")
	[[ "$window" == *'bash "$bats_runner" --ci'* ]] || \
		fail "The bounded call must run bash \"\$bats_runner\" --ci. Window: $window"
}

# Faithful reproduction of main()'s bounded full-suite BATS check
# (post-#926-AC5 fix). Mirrors _repro_full_suite_bats_check above but runs
# the suite through the real _run_bounded_process_group helper and adds the
# rc==124 branch, which records a degraded-stage marker distinct from a
# confirmed-red run (test:bats_full_suite_timeout, not
# test:bats_full_suite_red) — a suite that never finished is not proof it
# would have failed.
_repro_full_suite_bats_check_with_timeout() {
	local run_tests_cmd="$1"
	local bats_full_output bats_full_rc=0
	local bats_full_tmp
	bats_full_tmp=$(mktemp)
	_run_bounded_process_group "${FULL_SUITE_BATS_TIMEOUT:-2700}" \
		"${FULL_SUITE_KILL_GRACE:-10}" "$bats_full_tmp" \
		bash -c "$run_tests_cmd" || bats_full_rc=$?
	bats_full_output=$(< "$bats_full_tmp")
	rm -f "$bats_full_tmp"

	if (( bats_full_rc == 124 )); then
		log_warn "Full-suite BATS check timed out after" \
			"${FULL_SUITE_BATS_TIMEOUT:-2700}s — treating as" \
			"unmeasured, not red (non-blocking)"
		DEGRADED_STAGES+=("test:bats_full_suite_timeout")
	elif (( bats_full_rc != 0 )); then
		DEGRADED_STAGES+=("test:bats_full_suite_red")
	fi
	return 0
}

@test "full-suite BATS check records a distinct timeout marker without hanging the orchestrator" {
	# Functional: a suite that runs past FULL_SUITE_BATS_TIMEOUT must be
	# killed at the budget, exit 124, and be recorded under its own
	# degraded-stage marker — not the confirmed-red marker a suite that
	# actually ran and failed gets (#926 AC3).
	local -a DEGRADED_STAGES=()
	export FULL_SUITE_BATS_TIMEOUT=1
	export FULL_SUITE_KILL_GRACE=1
	local hung_suite="$TEST_TMP/run-tests-hung.sh"
	printf '#!/usr/bin/env bash\nwhile :; do :; done\n' > "$hung_suite"
	chmod +x "$hung_suite"

	local start_epoch end_epoch elapsed
	start_epoch=$(date +%s)
	_repro_full_suite_bats_check_with_timeout "'$hung_suite'"
	local rc=$?
	end_epoch=$(date +%s)
	elapsed=$(( end_epoch - start_epoch ))

	# (a) Non-blocking: the check itself must not fail the pipeline.
	[ "$rc" -eq 0 ] || \
		fail "Timeout must be non-blocking to the caller; got rc=$rc"

	# (b) Must be bounded near the 1s budget, not run away unbounded.
	(( elapsed < 5 )) || \
		fail "Check did not respect FULL_SUITE_BATS_TIMEOUT=1; took ${elapsed}s"

	# (c) A distinct timeout marker must be recorded, not the red marker.
	printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
		| grep -qx 'test:bats_full_suite_timeout' || \
		fail "Expected test:bats_full_suite_timeout after a timeout; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
	if printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
		| grep -qx 'test:bats_full_suite_red'; then
		fail "A timeout must not also record the red marker; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
	fi
}

@test "full-suite BATS check kills a grandchild that outlives the direct child (#926 AC5)" {
	# Functional: reproduces the real #926 incident shape — a supervisor
	# process that forks both a busy-loop child and a `sleep` grandchild,
	# mirroring bats' formatter/bats-exec-* children. A bare `timeout CMD`
	# only signals the direct child, so these would keep running (and keep
	# any inherited fd held open) after the "timeout". This asserts every
	# descendant is actually dead afterward, not just that the check
	# returned — and that it returned promptly despite them (#926 AC5).
	local -a DEGRADED_STAGES=()
	export FULL_SUITE_BATS_TIMEOUT=1
	export FULL_SUITE_KILL_GRACE=1
	local grandchild_pid_file="$TEST_TMP/grandchild.pid"
	local hung_tree="$TEST_TMP/run-tests-hung-tree.sh"
	# The supervisor ignores TERM, so only the KILL escalation can end it.
	cat > "$hung_tree" <<EOF
#!/usr/bin/env bash
trap '' TERM
( while :; do :; done ) &
echo \$! > "$grandchild_pid_file"
sleep 300 &
echo \$! >> "$grandchild_pid_file"
while :; do :; done
EOF
	chmod +x "$hung_tree"

	local start_epoch elapsed rc=0
	start_epoch=$(date +%s)
	_repro_full_suite_bats_check_with_timeout "'$hung_tree'" || rc=$?
	elapsed=$(( $(date +%s) - start_epoch ))

	[ "$rc" -eq 0 ] || \
		fail "Timeout must be non-blocking to the caller; got rc=$rc"
	(( elapsed < 8 )) || \
		fail "Descendants held the check open; took ${elapsed}s"

	local -a descendant_pids=()
	[ -s "$grandchild_pid_file" ] || \
		fail "Descendants never recorded their PIDs; hung_tree.sh did not run as expected"
	while IFS= read -r pid; do
		descendant_pids+=("$pid")
	done < "$grandchild_pid_file"
	[ "${#descendant_pids[@]}" -eq 2 ] || \
		fail "Expected 2 descendant PIDs; got: ${descendant_pids[*]}"

	# KILL is delivered asynchronously; allow a brief window before calling
	# a still-running PID a true survivor rather than a delivery race.
	local pid waited
	for pid in "${descendant_pids[@]}"; do
		waited=0
		while kill -0 "$pid" 2>/dev/null && (( waited < 3 )); do
			sleep 1
			waited=$(( waited + 1 ))
		done
		if kill -0 "$pid" 2>/dev/null; then
			kill -KILL "$pid" 2>/dev/null
			fail "Descendant PID $pid survived the timeout kill (#926 AC5 violated)"
		fi
	done

	printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
		| grep -qx 'test:bats_full_suite_timeout' || \
		fail "Expected test:bats_full_suite_timeout after a timeout; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

@test "full-suite BATS check respects an overridden FULL_SUITE_BATS_TIMEOUT budget" {
	# Functional: FULL_SUITE_BATS_TIMEOUT must be overridable per-run, not
	# hard-coded — a suite that would time out at a low budget must pass
	# once the caller raises the budget above its true runtime.
	local -a DEGRADED_STAGES=()
	export FULL_SUITE_BATS_TIMEOUT=10
	local quick_suite="$TEST_TMP/run-tests-quick.sh"
	printf '#!/usr/bin/env bash\nsleep 1\nexit 0\n' > "$quick_suite"
	chmod +x "$quick_suite"

	_repro_full_suite_bats_check_with_timeout "'$quick_suite'"

	[ "${#DEGRADED_STAGES[@]}" -eq 0 ] || \
		fail "A suite finishing within the overridden budget must not be" \
			"treated as degraded; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

# =============================================================================
# _run_bounded_process_group — DEADLINE IS WALL-CLOCK, NOT A SLEEP COUNT (#996)
#
# The budget used to be a count of completed `sleep 1` iterations, so any stall
# that suspended the loop (laptop sleep, SIGSTOP, swap) stopped the budget
# advancing while real time kept moving. These tests make `sleep` under-count
# (each call burns ~0.05s instead of 1s) — the same effect as a suspended
# loop — and assert the budget is still measured against the real clock.
# =============================================================================

@test "_run_bounded_process_group returns 124 only after the real budget elapsed when sleeps under-count (#996 AC3/AC5)" {
	# RED against the iteration-counting implementation: 2 stubbed sleeps
	# take ~0.1s, so the old loop declared the budget spent and killed the
	# child almost immediately.
	sleep() { command sleep 0.05; }

	local out="$TEST_TMP/bounded-undercount.out"
	local start_epoch end_epoch elapsed rc=0
	start_epoch=$(date +%s)
	_run_bounded_process_group 2 1 "$out" bash -c 'while :; do :; done' || rc=$?
	end_epoch=$(date +%s)
	elapsed=$(( end_epoch - start_epoch ))
	unset -f sleep

	[ "$rc" -eq 124 ] || fail "Expected 124 on overrun; got rc=$rc"
	(( elapsed >= 2 )) || \
		fail "Budget of 2s must be measured on the real clock; function returned after ${elapsed}s"
	(( elapsed < 8 )) || \
		fail "Budget of 2s was not enforced; took ${elapsed}s"
}

@test "_run_bounded_process_group TERM grace is wall-clock too when sleeps under-count (#996 AC2)" {
	# The child ignores TERM, so only the post-grace KILL can end it. With
	# budget 1 + grace 2 the real elapsed time must be >= 3s even though the
	# stubbed sleeps account for only a fraction of that.
	sleep() { command sleep 0.05; }

	local out="$TEST_TMP/bounded-grace.out"
	local start_epoch end_epoch elapsed rc=0
	start_epoch=$(date +%s)
	_run_bounded_process_group 1 2 "$out" \
		bash -c 'trap "" TERM; while :; do :; done' || rc=$?
	end_epoch=$(date +%s)
	elapsed=$(( end_epoch - start_epoch ))
	unset -f sleep

	[ "$rc" -eq 124 ] || fail "Expected 124 on overrun; got rc=$rc"
	(( elapsed >= 3 )) || \
		fail "Grace of 2s after a 1s budget must be wall-clock; returned after ${elapsed}s"
	(( elapsed < 10 )) || \
		fail "Grace period was not enforced; took ${elapsed}s"
}

@test "_run_bounded_process_group returns the child's own exit code when it finishes within budget (#996 AC4)" {
	local out="$TEST_TMP/bounded-rc.out"
	local rc=0

	_run_bounded_process_group 10 1 "$out" bash -c 'echo hello; exit 0' || rc=$?
	[ "$rc" -eq 0 ] || fail "Expected child's exit 0; got rc=$rc"
	[ "$(< "$out")" = "hello" ] || fail "Child output not captured in outfile"

	rc=0
	_run_bounded_process_group 10 1 "$out" bash -c 'exit 7' || rc=$?
	[ "$rc" -eq 7 ] || fail "Expected child's exit 7 passed through unchanged; got rc=$rc"
}

# =============================================================================
# BLOCKING BATS GATE — bash scope blocks merge on red suite (issue #535)
#
# .claude/scripts/ changes route to bash scope via detect_change_scope.
# run_test_loop's bats_section must be BLOCKING for bash scope so that a
# failing implement-issue-test suite prevents the PR from merging.
#
# Mixed scope keeps the informational-only label so TS-heavy PRs with
# unrelated bash failures are not incorrectly blocked.
#
# These static tests pin the gate contract against the orchestrator source,
# using the same pattern as the full-suite BATS check tests above.
# =============================================================================

@test "bash scope bats_section is labelled BLOCKING in orchestrator" {
	# Static: run_test_loop must produce a blocking bats_section for bash scope.
	# The orchestrator must contain the BLOCKING label so a red suite fails
	# the stage rather than being recorded as informational only.
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")
	[[ "$script_content" == *'PIPELINE BATS TESTS (BLOCKING)'* ]] || \
		fail "Orchestrator must contain BLOCKING label for bash-scope bats_section"
}

@test "bash scope bats_section instructs agent to fail stage on BATS failure" {
	# Static: the bash-scope bats_section must tell the agent that BATS
	# failures ARE a test failure so the stage does not accept a red suite.
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")
	[[ "$script_content" == *'BATS failures ARE a test failure'* ]] || \
		fail "Orchestrator must instruct agent that BATS failures ARE a test failure for bash scope"
}

@test "mixed scope bats_section remains informational only in orchestrator" {
	# Static: mixed scope must keep its informational label — making it
	# blocking would break TS-heavy PRs that have unrelated bash failures.
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")
	[[ "$script_content" == *'informational only, non-blocking'* ]] || \
		fail "Orchestrator must retain informational-only label for mixed-scope bats_section"
}

# =============================================================================
# INTEGRATION: per-stage token/cost accumulator bridge (issue #580)
#
# Drives a real stage through run_stage with a stubbed CLI response carrying a
# usage block + total_cost_usd, then asserts the tokens/cost land on the stage
# entry (via set_stage_completed defaulting from the accumulator) and roll up
# into the run-level cost_summary (via export_metrics). Guards the blocking bug
# where every set_stage_completed call site passes only the stage name, so
# .stages[].tokens was never written and cost_summary was permanently zero.
# =============================================================================

@test "INTEGRATION: run_stage tokens/cost persist to stage entry + cost_summary (issue #580)" {
	init_status

	local mock_response="$TEST_TMP/mock-usage.json"
	cat > "$mock_response" << 'EOF'
{"result":"done","structured_output":{"status":"success","result":"done"},"usage":{"input_tokens":1234,"output_tokens":567,"cache_creation_input_tokens":10,"cache_read_input_tokens":20},"total_cost_usd":0.042}
EOF
	# Stub the CLI: bypass timeout(1)/claude and emit the usage-bearing JSON.
	timeout() { shift; cat "$mock_response"; }
	export -f timeout

	set_stage_started "triage"
	local result
	result=$(run_stage "triage" "prompt" "test-schema.json" | grep '^{')
	[ -n "$result" ] || fail "run_stage returned no JSON output"
	set_stage_completed "triage"

	# AC1: the stage entry carries the stubbed token counts.
	local in_tok out_tok cache_read
	in_tok=$(jq -r '.stages.triage.tokens.input_tokens' "$STATUS_FILE")
	out_tok=$(jq -r '.stages.triage.tokens.output_tokens' "$STATUS_FILE")
	cache_read=$(jq -r '.stages.triage.tokens.cache_read_input_tokens' "$STATUS_FILE")
	[ "$in_tok" = "1234" ] || fail "expected input_tokens 1234, got '$in_tok'"
	[ "$out_tok" = "567" ] || fail "expected output_tokens 567, got '$out_tok'"
	[ "$cache_read" = "20" ] || fail "expected cache_read 20, got '$cache_read'"

	# AC1: estimated_cost > 0 (prefers the CLI's reported total_cost_usd).
	local cost
	cost=$(jq -r '.stages.triage.estimated_cost' "$STATUS_FILE")
	awk -v c="$cost" 'BEGIN { exit !((c + 0) > 0) }' \
		|| fail "estimated_cost not > 0: '$cost'"

	# AC3 (issue #580): the TOP-LEVEL cost_summary on status.json is rolled up
	# LIVE during the run (not just in metrics.json) — this is the canonical
	# per-run cost source batch-orchestrator.sh reads. Guards the gap where it
	# stayed at the init_status-seeded zero.
	local sj_cost sj_input
	sj_cost=$(jq -r '.cost_summary.total_cost_usd' "$STATUS_FILE")
	sj_input=$(jq -r '.cost_summary.total_input_tokens' "$STATUS_FILE")
	awk -v t="$sj_cost" 'BEGIN { exit !((t + 0) > 0) }' \
		|| fail "status.json cost_summary.total_cost_usd not > 0: '$sj_cost'"
	[ "$sj_input" = "1234" ] \
		|| fail "status.json cost_summary.total_input_tokens expected 1234, got '$sj_input'"

	# AC2: export_metrics rolls the per-stage spend into a run-level total > 0.
	export_metrics
	[ -f "$LOG_BASE/metrics.json" ] || fail "metrics.json not written"
	local total_cost total_input
	total_cost=$(jq -r '.cost_summary.total_cost_usd' "$LOG_BASE/metrics.json")
	total_input=$(jq -r '.cost_summary.total_input_tokens' "$LOG_BASE/metrics.json")
	awk -v t="$total_cost" 'BEGIN { exit !((t + 0) > 0) }' \
		|| fail "cost_summary.total_cost_usd not > 0: '$total_cost'"
	[ "$total_input" = "1234" ] || fail "expected total_input_tokens 1234, got '$total_input'"
}

@test "INTEGRATION: multiple run_stage calls in one stage accumulate (issue #580)" {
	init_status

	local mock_response="$TEST_TMP/mock-usage.json"
	cat > "$mock_response" << 'EOF'
{"result":"done","structured_output":{"status":"success","result":"done"},"usage":{"input_tokens":1234,"output_tokens":567,"cache_creation_input_tokens":0,"cache_read_input_tokens":0},"total_cost_usd":0.042}
EOF
	timeout() { shift; cat "$mock_response"; }
	export -f timeout

	# One logical stage (test_loop), two run_stage iterations with distinct
	# run_stage names — both must ACCUMULATE, not last-wins.
	set_stage_started "test_loop"
	local r1 r2
	r1=$(run_stage "test-iter-1" "prompt" "test-schema.json" | grep '^{')
	r2=$(run_stage "test-iter-2" "prompt" "test-schema.json" | grep '^{')
	[ -n "$r1" ] && [ -n "$r2" ] || fail "run_stage returned no JSON output"
	set_stage_completed "test_loop"

	local in_tok
	in_tok=$(jq -r '.stages.test_loop.tokens.input_tokens' "$STATUS_FILE")
	[ "$in_tok" = "2468" ] || fail "expected accumulated input_tokens 2468, got '$in_tok'"
}

@test "INTEGRATION: skip-path set_stage_completed with no started reset records zero (issue #580)" {
	init_status

	# Prime an accumulator for a *different* stage, then complete a stage that
	# was never started — it must record zero, not the primed stage's spend.
	local mock_response="$TEST_TMP/mock-usage.json"
	cat > "$mock_response" << 'EOF'
{"result":"done","structured_output":{"status":"success","result":"done"},"usage":{"input_tokens":1234,"output_tokens":567,"cache_creation_input_tokens":0,"cache_read_input_tokens":0},"total_cost_usd":0.042}
EOF
	timeout() { shift; cat "$mock_response"; }
	export -f timeout

	set_stage_started "implement"
	run_stage "implement" "prompt" "test-schema.json" > /dev/null
	set_stage_completed "implement"
	# quality_loop is completed without ever being started (real config-skip path)
	set_stage_completed "quality_loop"

	# implement carries the real spend; quality_loop must be zero / no bleed.
	local impl_in ql_tokens
	impl_in=$(jq -r '.stages.implement.tokens.input_tokens' "$STATUS_FILE")
	[ "$impl_in" = "1234" ] || fail "expected implement input_tokens 1234, got '$impl_in'"
	ql_tokens=$(jq -r '.stages.quality_loop.tokens // "absent"' "$STATUS_FILE")
	[ "$ql_tokens" = "absent" ] || fail "quality_loop must not inherit spend, got '$ql_tokens'"
}

# =============================================================================
# ENVELOPE EXTRACTION THROUGH run_stage (issue #646)
#
# The helper being correct does not prove run_stage uses it. These drive the
# real stage path with a stream that carries a notice before the envelope —
# the untrusted-workspace warning that broke the claude-spend #64 run.
# =============================================================================

@test "(#646) run_stage parses an envelope preceded by the untrusted-workspace warning" {
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    {
        printf '%s\n' 'Ignoring 9 permissions.allow entries from .claude/settings.json: this workspace has not been trusted. Run Claude Code interactively here once and accept the trust dialog.'
        printf '%s\n' '{"is_error":false,"result":"ok","structured_output":{"status":"success","summary":"did the thing"}}'
    } > "$MOCK_CLAUDE_RESPONSE"

    run run_stage "test" "prompt" "test-schema.json"
    [ "$status" -eq 0 ] || {
        printf 'FAIL: polluted stream should still succeed. output:\n%s\n' "$output" >&2
        return 1
    }
    [[ "$output" != *"no_structured_output"* ]] || {
        printf 'FAIL: recorded no_structured_output despite a valid envelope\n' >&2
        return 1
    }
}

@test "(#646) run_stage still fails when the stream carries no envelope at all" {
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    printf '%s\n' 'just a warning, no JSON anywhere' > "$MOCK_CLAUDE_RESPONSE"

    run run_stage "test" "prompt" "test-schema.json"
    [ "$(printf "%s" "$output" | grep "^{" | tail -1 | jq -r ".status // empty")" = "error" ] || {
        printf 'FAIL: a stream with no envelope must still fail\n' >&2
        return 1
    }
}

# =============================================================================
# INCOMPLETE BATS VERDICT — degraded, non-blocking (issue #666)
#
# A BATS suite forced to report before it reaches an exit code has no honest
# way to say "passed" or "failed" — the schema's `incomplete` enum value
# (added for this issue) exists so it doesn't have to. run_test_loop checks
# bats_result on every iteration and, when it is 'incomplete', appends a
# `test:bats_incomplete:iter=N` marker to DEGRADED_STAGES and posts an issue
# comment — the same non-blocking DEGRADED_STAGES + comment_issue path the
# full-suite BATS guard above already uses for `test:bats_full_suite_red` —
# without touching test_status or loop_complete, so the run still finishes.
#
# These tests pin that contract:
#   - static: the marker string is wired into the orchestrator source.
#   - functional: driving the real run_test_loop with a stubbed run_stage
#     that reports bats_result: incomplete records the marker; the same loop
#     fed bats_result: passed or failed does NOT — proving "incomplete" is a
#     distinct, non-passing outcome rather than being folded into either.
# =============================================================================

@test "run_test_loop wires test:bats_incomplete degraded marker into DEGRADED_STAGES" {
	# Static: the orchestrator must append the bats-incomplete marker exactly
	# once bats_result is 'incomplete' (issue #666).
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")
	[[ "$script_content" == *'DEGRADED_STAGES+=("test:bats_incomplete:iter=$test_iteration")'* ]] || \
		fail "Orchestrator must append test:bats_incomplete:iter=N to DEGRADED_STAGES on an incomplete BATS verdict"
}

# Minimal git fixture run_test_loop needs for its own git-diff-based
# changed-file detection, independent of the pre-computed scope passed as its
# 4th argument. Mirrors the fixture in test-smart-test-targeting.bats.
_setup_bats_incomplete_repo() {
	local feature_branch="$1"
	mkdir -p "$TEST_TMP/repo"
	cd "$TEST_TMP/repo" || return 1
	git init -q
	git checkout -q -b "$BASE_BRANCH"
	echo "initial" > README.md
	git add README.md
	git commit -q -m initial
	git checkout -q -b "$feature_branch"
	echo "changed" > file.ts
	git add file.ts
	git commit -q -m "feature change"

	comment_issue() { :; }
	export -f comment_issue
}

# Shared driver for the scope rows below: they differ only in scope and in the
# stubbed agent response, so the identical run_stage stub lives here once.
# DEGRADED_STAGES stays declared in the caller — run_test_loop appends to it via
# dynamic scoping, which reaches into a subshell but not back out of one, so
# this must not be wrapped in `run` or $( ).
_run_loop_with_stubbed_test_response() {
	local branch="$1" scope="$2"
	export STUBBED_TEST_RESPONSE="$3"

	_setup_bats_incomplete_repo "$branch"

	run_stage() {
		case "$1" in
			test-iter-*) printf '%s\n' "$STUBBED_TEST_RESPONSE" ;;
		esac
	}
	export -f run_stage

	local loop_status=0
	run_test_loop "$TEST_TMP/repo" "$branch" "" "$scope" || loop_status=$?
	return "$loop_status"
}

# Number of bats_incomplete markers in the caller's DEGRADED_STAGES.
_count_bats_incomplete_markers() {
	printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
		| grep -c '^test:bats_incomplete:' || true
}

@test "run_test_loop records test:bats_incomplete when bats_result is 'incomplete'" {
	local -a DEGRADED_STAGES=()
	_setup_bats_incomplete_repo "feature-bats-incomplete"

	run_stage() {
		case "$1" in
			test-iter-*)
				echo '{"status":"success","output":{"result":"passed","summary":"651/2131 executed before forced report","validation_result":"skipped","bats_result":"incomplete","bats_summary":"651/2131 executed; 4 failures so far; remainder not run"}}'
				;;
		esac
	}
	export -f run_stage

	run_test_loop "$TEST_TMP/repo" "feature-bats-incomplete" "" "mixed"

	printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
		| grep -qx 'test:bats_incomplete:iter=1' || \
		fail "Expected test:bats_incomplete:iter=1 in DEGRADED_STAGES; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

# A BATS verdict that DID reach an exit code — pass or fail — must never be
# recorded as incomplete. Table-driven: both rows exercise the same branch
# with the only meaningful difference being the reported bats_result.
@test "run_test_loop records NO bats_incomplete marker for a BATS run that reached an exit code" {
	local row
	for row in "passed|2131/2131 executed, all green" \
	           "failed|3 observed failures, run completed"; do
		local verdict="${row%%|*}" summary="${row#*|}"
		local -a DEGRADED_STAGES=()
		_setup_bats_incomplete_repo "feature-bats-$verdict"

		eval "run_stage() {
			case \"\$1\" in
				test-iter-*)
					echo '{\"status\":\"success\",\"output\":{\"result\":\"passed\",\"summary\":\"$summary\",\"validation_result\":\"skipped\",\"bats_result\":\"$verdict\",\"bats_summary\":\"$summary\"}}'
					;;
			esac
		}"
		export -f run_stage

		run_test_loop "$TEST_TMP/repo" "feature-bats-$verdict" "" "mixed"

		local marker
		marker=$(printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" | grep -c '^test:bats_incomplete:' || true)
		[ "$marker" -eq 0 ] || \
			fail "bats_result '$verdict' completed its run and must not record test:bats_incomplete; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"

		rm -rf "$TEST_TMP/repo"
	done
}

# A scope that actually runs the BATS command (bash/mixed) but whose agent
# comes back with no bats_result at all — or an empty string — must be
# treated the same as an explicit 'incomplete' verdict. Silently defaulting
# a missing key to "" (as the `// ""` jq fallback alone would) lets that
# response fall straight past the incomplete check into the "TESTS PASSED"
# branch, reporting green with zero confirmed BATS pass/fail evidence.
#
# Table-driven over the scopes that build a bats_section — mixed, and bash
# whose section is labelled BLOCKING (distinct wording/behaviour, see the
# "bash scope bats_section is labelled BLOCKING" tests above) — plus one that
# never builds one (typescript), where a response with no bats_result key is
# simply the normal case rather than a degraded one. Adding a scope here is a
# one-line row.
@test "run_test_loop records bats_incomplete for an unreported BATS verdict on exactly the scopes that run BATS" {
	local no_key='{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"skipped"}}'
	local empty_key='{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"skipped","bats_result":"","bats_summary":""}}'

	# scope|label|stubbed agent response|expected bats_incomplete marker count
	local row
	for row in \
		"mixed|missing-key|$no_key|1" \
		"mixed|empty-string|$empty_key|1" \
		"bash|missing-key|$no_key|1" \
		"typescript|missing-key|$no_key|0"
	do
		local scope label response expected
		IFS='|' read -r scope label response expected <<< "$row"

		local -a DEGRADED_STAGES=()
		_run_loop_with_stubbed_test_response "feature-bats-$scope-$label" "$scope" "$response"

		local marker
		marker=$(_count_bats_incomplete_markers)
		[ "$marker" -eq "$expected" ] || \
			fail "scope '$scope' with a $label bats_result: expected $expected bats_incomplete marker(s), got $marker; DEGRADED_STAGES: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"

		rm -rf "$TEST_TMP/repo"
	done
}

# config scope is even more distinct: run_test_loop bails out at its own
# early "Config/markdown-only changes detected" check before bats_section is
# ever built or run_stage is ever invoked for a test iteration. A response
# reporting no bats_result at all must still leave the run passing clean —
# there is no BATS verdict to be missing because BATS was never asked for.
@test "run_test_loop still passes for a config-scope run reporting no bats_result" {
	local -a DEGRADED_STAGES=()
	local no_key='{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"skipped"}}'

	# `run` is intentionally not used here: it captures output via a
	# subshell, which would discard run_test_loop's writes to the DEGRADED_STAGES
	# array declared above (bash's dynamic scoping only reaches into
	# subshells, not back out of them), breaking the marker assertion below.
	# `|| loop_status=$?` captures a non-zero exit without a subshell and
	# without tripping bats' errexit abort, so the assertion below can
	# actually observe a failing exit code.
	local loop_status=0
	_run_loop_with_stubbed_test_response "feature-bats-config-scope" "config" "$no_key" || loop_status=$?

	[ "$loop_status" -eq 0 ] || \
		fail "Expected run_test_loop to pass (exit 0) for config scope; got exit $loop_status"

	local marker
	marker=$(_count_bats_incomplete_markers)
	[ "$marker" -eq 0 ] || \
		fail "config scope never runs BATS; must not record test:bats_incomplete; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

# AC4: the omission must be rejected at the CLI boundary, not only by the
# post-hoc guard above. run_stage hands its schema argument to the CLI as the
# output schema, so "rejected" is expressed as bats_result appearing in the
# schema's `required` list. Only the variant used by scopes that run the BATS
# command carries the constraint — the base schema must stay unchanged so a
# config/TypeScript-only run is not forced to report a verdict it was never
# asked to produce.
@test "the BATS-scope test schema requires bats_result and the base schema does not" {
	local base="$SCHEMA_DIR/implement-issue-test-validate.json"
	local bats_variant="$SCHEMA_DIR/implement-issue-test-validate-bats.json"

	[ -f "$bats_variant" ] || fail "Missing schema: $bats_variant"

	jq -e '.required | index("bats_result")' "$bats_variant" >/dev/null || \
		fail "implement-issue-test-validate-bats.json must list bats_result as required; got: $(jq -c '.required' "$bats_variant")"

	if jq -e '.required | index("bats_result")' "$base" >/dev/null; then
		fail "implement-issue-test-validate.json must NOT require bats_result — non-BATS scopes have no verdict to report; got: $(jq -c '.required' "$base")"
	fi

	# The two files are hand-maintained copies of one contract; only the
	# `required` list may differ, or the variant silently drops fields the
	# base gained.
	diff <(jq -S '.properties' "$base") <(jq -S '.properties' "$bats_variant") || \
		fail "The two test-validate schemas' properties have drifted apart"
}

# The constraint is only load-bearing if the loop actually selects the
# stricter schema for the scopes that run BATS — and leaves every other scope
# on the base schema.
@test "run_test_loop passes the bats_result-requiring schema only for scopes that run BATS" {
	local passing='{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"skipped","bats_result":"passed","bats_summary":"all green"}}'

	# scope|schema file run_stage must be handed
	local row
	for row in \
		"mixed|implement-issue-test-validate-bats.json" \
		"bash|implement-issue-test-validate-bats.json" \
		"typescript|implement-issue-test-validate.json"
	do
		local scope="${row%%|*}" expected_schema="${row##*|}"
		local -a DEGRADED_STAGES=()

		SCHEMA_CAPTURE="$TEST_TMP/schema-arg-$scope.txt"
		export SCHEMA_CAPTURE
		: > "$SCHEMA_CAPTURE"

		export STUBBED_TEST_RESPONSE="$passing"
		_setup_bats_incomplete_repo "feature-schema-$scope"

		run_stage() {
			case "$1" in
				test-iter-*)
					printf '%s\n' "$3" >> "$SCHEMA_CAPTURE"
					printf '%s\n' "$STUBBED_TEST_RESPONSE"
					;;
			esac
		}
		export -f run_stage

		run_test_loop "$TEST_TMP/repo" "feature-schema-$scope" "" "$scope"

		grep -qx "$expected_schema" "$SCHEMA_CAPTURE" || \
			fail "scope '$scope' must run the test stage against $expected_schema; got: $(cat "$SCHEMA_CAPTURE")"

		rm -rf "$TEST_TMP/repo"
	done
}

# AC3: the marker run_test_loop records must change a merge-gate decision,
# not just appear in status.json. reconcile_failed_tasks_with_branch_evidence
# is the shipped consumer — it refuses to promote a failed-but-evidenced task
# while the suite is not green, exactly as it does for test:*full_suite_red.
@test "the bats_incomplete marker run_test_loop records blocks branch-evidence promotion in the merge gate" {
	local -a DEGRADED_STAGES=()
	_setup_bats_incomplete_repo "feature-bats-incomplete-gate"

	run_stage() {
		case "$1" in
			test-iter-*)
				echo '{"status":"success","output":{"result":"passed","summary":"partial run","validation_result":"skipped","bats_result":"incomplete","bats_summary":"partial"}}'
				;;
		esac
	}
	export -f run_stage

	run_test_loop "$TEST_TMP/repo" "feature-bats-incomplete-gate" "" "mixed"

	# Fixture: one failed task whose declared file IS present on the branch
	# (file.ts, committed by _setup_bats_incomplete_repo). Without the marker
	# this task promotes to "completed"; the assertion below is on
	# reconcile's output, not on anything this test wrote.
	jq -n '{tasks: [{id: 1, description: "task one", status: "failed", affected_files: ["file.ts"]}]}' \
		> "$STATUS_FILE"

	local reconciled
	reconciled=$(reconcile_failed_tasks_with_branch_evidence "$BASE_BRANCH")
	[ "$reconciled" -eq 0 ] || \
		fail "An incomplete BATS run must block branch-evidence promotion; reconciled $reconciled task(s)"

	local task_status
	task_status=$(jq -r '(.tasks[] | select(.id == 1)).status' "$STATUS_FILE")
	[ "$task_status" = "failed" ] || \
		fail "Expected task 1 to stay failed while the BATS suite is incomplete; got: $task_status"
}

# AC1: the persisted test_loop stage status must be distinguishable from a
# genuinely finished run. Drives the shipped finalize_test_loop_stage_status()
# the orchestrator calls after the loop, not a test-local mirror.
@test "finalize_test_loop_stage_status records test_loop as degraded when a bats_incomplete marker is present" {
	printf '{"stages":{}}\n' > "$STATUS_FILE"
	local -a DEGRADED_STAGES=("test:bats_incomplete:iter=1")

	finalize_test_loop_stage_status

	local stage_status
	stage_status=$(jq -r '.stages.test_loop.status' "$STATUS_FILE")
	[ "$stage_status" = "degraded" ] || \
		fail "Expected test_loop status 'degraded' with an incomplete BATS run; got: $stage_status"
}

@test "finalize_test_loop_stage_status records test_loop as completed with no bats_incomplete marker" {
	printf '{"stages":{}}\n' > "$STATUS_FILE"
	local -a DEGRADED_STAGES=()

	finalize_test_loop_stage_status

	local stage_status
	stage_status=$(jq -r '.stages.test_loop.status' "$STATUS_FILE")
	[ "$stage_status" = "completed" ] || \
		fail "Expected test_loop status 'completed' for a finished run; got: $stage_status"
}

# =============================================================================
# ISSUE #872: e2e-verify's TURN BUDGET
#
# e2e-verify is a light-tier stage, so it inherited the blanket 10-turn cap
# for light-tier haiku stages — and 10 turns cannot bring up a stack and run
# a Playwright spec. On the observed runs the agent hit max_turns in ~90s
# with tests_run 0 and the stage recorded "degraded" without a browser ever
# starting. The direct TEST_E2E_CMD executor is what normally runs this
# stage now; this budget covers the fallback, which is reached only when the
# runner's output has no parseable summary — the harder case, not the easier
# one.
# =============================================================================

@test "run_stage gives e2e-verify a turn budget above the light-tier default" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "e2e-verify" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 25" "$claude_calls" || \
        fail "Expected --max-turns 25 for e2e-verify. Calls: $(cat "$claude_calls")"
}

@test "run_stage applies the e2e-verify budget to the rerun-after-fix stages too" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "e2e-verify-rerun-iter-1" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 25" "$claude_calls" || \
        fail "Expected --max-turns 25 for an e2e-verify rerun. Calls: $(cat "$claude_calls")"
}

@test "MAX_TURNS_E2E_VERIFY overrides the e2e-verify turn budget" {
    source "$MODEL_CONFIG_ARRAYS_FILE"
    export MAX_TURNS_E2E_VERIFY=40
    local claude_calls="$TEST_TMP/claude-calls.txt"
    timeout() {
        shift; shift; shift; shift
        echo "$@" >> "$claude_calls"
        echo '{"result":"ok","structured_output":{"status":"success"}}'
    }
    export -f timeout

    run_stage "e2e-verify" "prompt" "test-schema.json" "" ""

    [ -f "$claude_calls" ] || fail "Claude was not called"
    grep -q -- "--max-turns 40" "$claude_calls" || \
        fail "Expected --max-turns 40 from MAX_TURNS_E2E_VERIFY. Calls: $(cat "$claude_calls")"
}

@test "externally terminated stage is re-run once, same model and budget, no escalation (#1054)" {
    local calls_file="$TEST_TMP/ext-rerun-calls.txt"
    : > "$calls_file"
    export calls_file
    sleep() { [[ "$1" == 1 ]] && command sleep 1; return 0; }
    export -f sleep
    timeout() {
        local budget="$1" model="" prev="" a
        for a in "$@"; do
            [[ "$prev" == --model ]] && model="$a"
            prev="$a"
        done
        printf '%s %s\n' "$budget" "$model" >> "$calls_file"
        if (( $(wc -l < "$calls_file") == 1 )); then
            return 143
        fi
        echo '{"is_error":false,"structured_output":{"status":"success","summary":"ok"}}'
    }
    export -f timeout

    run run_stage "test-stage" "prompt" "test-schema.json" "" "" "30"

    [ "$(wc -l < "$calls_file" | tr -d ' ')" = "2" ] \
        || fail "Expected exactly 2 dispatches; got: $(cat "$calls_file")"
    [ "$(sed -n 1p "$calls_file")" = "$(sed -n 2p "$calls_file")" ] \
        || fail "Re-run must use same budget and model: $(cat "$calls_file")"
    [[ "$output" == *"action=retry_same"* ]] \
        || fail "Expected retry_same decision; got: $output"
    [[ "$output" != *"action=escalate"* ]] \
        || fail "External kill must not escalate: $output"
    [ "$(printf '%s' "$output" | grep '^{' | tail -1 | jq -r '.status')" = "success" ] \
        || fail "Re-run success must be a success result; got: $output"
}

@test "externally terminated stage is still re-run once when the run already escalated from that model (#1054)" {
    # The escalation history is run-wide. Earlier stages escalating away from
    # this stage's model must not be read as this stage's own prior attempt.
    jq -n '{state:"running", escalations:[
        {stage:"implement-task-1",from_model:"haiku",to_model:"sonnet",reason:"double_timeout"},
        {stage:"implement-task-2",from_model:"sonnet",to_model:"opus",reason:"double_timeout"}]}' \
        > "$STATUS_FILE"
    local calls_file="$TEST_TMP/ext-rerun-hist-calls.txt"
    : > "$calls_file"
    export calls_file
    sleep() { [[ "$1" == 1 ]] && command sleep 1; return 0; }
    export -f sleep
    timeout() {
        local budget="$1" model="" prev="" a
        for a in "$@"; do
            [[ "$prev" == --model ]] && model="$a"
            prev="$a"
        done
        printf '%s %s\n' "$budget" "$model" >> "$calls_file"
        if (( $(wc -l < "$calls_file") == 1 )); then
            return 143
        fi
        echo '{"is_error":false,"structured_output":{"status":"success","summary":"ok"}}'
    }
    export -f timeout

    run run_stage "test-stage" "prompt" "test-schema.json" "" "" "30"

    [ "$(wc -l < "$calls_file" | tr -d ' ')" = "2" ] \
        || fail "Expected exactly 2 dispatches; got: $(cat "$calls_file")"
    [ "$(sed -n 1p "$calls_file")" = "$(sed -n 2p "$calls_file")" ] \
        || fail "Re-run must use same budget and model: $(cat "$calls_file")"
    [[ "$output" == *"action=retry_same"* ]] \
        || fail "Expected retry_same decision; got: $output"
    [[ "$output" != *"action=escalate"* ]] \
        || fail "External kill must not escalate: $output"
    [ "$(printf '%s' "$output" | grep '^{' | tail -1 | jq -r '.status')" = "success" ] \
        || fail "Re-run success must be a success result; got: $output"
    [ "$(jq '.escalations | length' "$STATUS_FILE")" = "2" ] \
        || fail "Re-run must not record an escalation: $(jq -c '.escalations' "$STATUS_FILE")"
}

@test "externally terminated stage is still re-run once at the per-run escalation cap (#1054)" {
    # An external kill says nothing about the model, and its re-run records no
    # escalation, so the cap that stops further escalations must not stop it.
    export MAX_ESCALATIONS_PER_RUN=5
    jq -n '{state:"running", escalations:[
        {stage:"implement-task-1",from_model:"haiku",to_model:"sonnet",reason:"double_timeout"},
        {stage:"implement-task-2",from_model:"sonnet",to_model:"opus",reason:"double_timeout"},
        {stage:"implement-task-3",from_model:"haiku",to_model:"sonnet",reason:"double_timeout"},
        {stage:"implement-task-4",from_model:"sonnet",to_model:"opus",reason:"double_timeout"},
        {stage:"implement-task-5",from_model:"haiku",to_model:"sonnet",reason:"double_timeout"}]}' \
        > "$STATUS_FILE"
    local calls_file="$TEST_TMP/ext-rerun-cap-calls.txt"
    : > "$calls_file"
    export calls_file
    sleep() { [[ "$1" == 1 ]] && command sleep 1; return 0; }
    export -f sleep
    timeout() {
        local budget="$1" model="" prev="" a
        for a in "$@"; do
            [[ "$prev" == --model ]] && model="$a"
            prev="$a"
        done
        printf '%s %s\n' "$budget" "$model" >> "$calls_file"
        if (( $(wc -l < "$calls_file") == 1 )); then
            return 143
        fi
        echo '{"is_error":false,"structured_output":{"status":"success","summary":"ok"}}'
    }
    export -f timeout

    run run_stage "test-stage" "prompt" "test-schema.json" "" "" "30"

    [ "$(wc -l < "$calls_file" | tr -d ' ')" = "2" ] \
        || fail "Expected exactly 2 dispatches; got: $(cat "$calls_file")"
    [ "$(sed -n 1p "$calls_file")" = "$(sed -n 2p "$calls_file")" ] \
        || fail "Re-run must use same budget and model: $(cat "$calls_file")"
    [[ "$output" == *"action=retry_same"* ]] \
        || fail "Expected retry_same decision; got: $output"
    [ "$(printf '%s' "$output" | grep '^{' | tail -1 | jq -r '.status')" = "success" ] \
        || fail "Re-run success must be a success result; got: $output"
    [ "$(jq '.escalations | length' "$STATUS_FILE")" = "5" ] \
        || fail "Re-run must not record an escalation: $(jq -c '.escalations' "$STATUS_FILE")"
}

@test "re-run also killed externally fails with external_termination, no third dispatch (#1054)" {
    local calls_file="$TEST_TMP/ext-twice-calls.txt"
    : > "$calls_file"
    export calls_file
    sleep() { [[ "$1" == 1 ]] && command sleep 1; return 0; }
    export -f sleep
    timeout() {
        printf 'call\n' >> "$calls_file"
        return 143
    }
    export -f timeout

    run run_stage "test-stage" "prompt" "test-schema.json" "" "" "30"

    [ "$status" -ne 0 ]
    [ "$(wc -l < "$calls_file" | tr -d ' ')" = "2" ] \
        || fail "Expected exactly 2 dispatches; got: $(cat "$calls_file")"
    [ "$(printf '%s' "$output" | grep '^{' | tail -1 | jq -r '.error_kind')" = "external_termination" ] \
        || fail "Expected error_kind external_termination; got: $output"
    [[ "$output" != *"action=escalate"* ]] \
        || fail "External kill must not escalate: $output"
}

# =============================================================================
# API-ERROR HALT GUARD (#1072)
# =============================================================================

_seed_api_halt_status() {
    cat > "$STATUS_FILE" <<'JSON'
{"issue":123,"branch":"b","current_stage":"implement","log_dir":"logs",
 "state":"running","tasks":[{"id":1,"status":"pending"}],
 "stages":{},"escalations":[],
 "api_error_halt":{"stage":"implement-task-1","status":"403",
  "detail":"Failed to authenticate. API Error: 403"}}
JSON
}

@test "repeated API error records api_error_halt with the status code (#1072)" {
    export MOCK_CLAUDE_RESPONSE="$TEST_TMP/mock-response.json"
    echo '{"is_error":true,"api_error_status":403,"terminal_reason":"api_error","result":"Failed to authenticate. API Error: 403"}' \
        > "$MOCK_CLAUDE_RESPONSE"
    export API_ERROR_RETRY_WAIT=0

    run run_stage "test" "prompt" "test-schema.json"

    [ "$status" -ne 0 ]
    [ "$(jq -r '.api_error_halt.status' "$STATUS_FILE")" = "403" ] \
        || fail "halt not recorded: $(cat "$STATUS_FILE")"
    [[ "$(jq -r '.api_error_halt.detail' "$STATUS_FILE")" == \
        "Failed to authenticate"* ]] \
        || fail "halt detail wrong: $(cat "$STATUS_FILE")"
    [ "$(printf '%s' "$output" | grep -c 'action=retry_same')" = "1" ] \
        || fail "Expected exactly one retry_same; got: $output"
}

@test "_halt_if_api_error ends the run in error naming the API error (#1072)" {
    _seed_api_halt_status
    comment_issue() { printf '%s\n%s\n' "$1" "$2" > "$TEST_TMP/comment.txt"; }
    export -f comment_issue

    run _halt_if_api_error

    [ "$status" -eq 1 ]
    [ "$(jq -r '.state' "$STATUS_FILE")" = "error" ]
    [[ "$(jq -r '.final_state_reason' "$STATUS_FILE")" == "api_error:"*"403"* ]] \
        || fail "bad reason: $(jq -r '.final_state_reason' "$STATUS_FILE")"
    [ "$(jq -r '.tasks[0].status' "$STATUS_FILE")" = "pending" ]
    grep -q "403" "$TEST_TMP/comment.txt" || fail "comment lacks status code"
    grep -q "resume" "$TEST_TMP/comment.txt" || fail "comment lacks resume hint"
    ! grep -q "usually indicates a bug in the orchestrator" "$TEST_TMP/comment.txt" \
        || fail "comment blames the orchestrator"
}

@test "_halt_if_api_error comments once per halt record but exits 1 each time" {
    _seed_api_halt_status
    comment_issue() { printf 'x\n' >> "$TEST_TMP/comments.txt"; }
    export -f comment_issue

    run _halt_if_api_error
    [ "$status" -eq 1 ]
    run _halt_if_api_error
    [ "$status" -eq 1 ]

    [ "$(wc -l < "$TEST_TMP/comments.txt" | tr -d ' ')" = "1" ] \
        || fail "expected exactly one comment: $(cat "$TEST_TMP/comments.txt")"
    [ "$(jq -r '.state' "$STATUS_FILE")" = "error" ]
}

@test "_halt_if_api_error keeps the api_error: reason prefix on a repeated call" {
    _seed_api_halt_status
    comment_issue() { :; }
    export -f comment_issue

    run _halt_if_api_error
    [ "$status" -eq 1 ]
    [[ "$(jq -r '.final_state_reason' "$STATUS_FILE")" == "api_error:"*"403"* ]] \
        || fail "bad first reason: $(cat "$STATUS_FILE")"
    run _halt_if_api_error
    [ "$status" -eq 1 ]
    [[ "$(jq -r '.final_state_reason' "$STATUS_FILE")" == "api_error:"*"403"* ]] \
        || fail "bad repeated reason: $(cat "$STATUS_FILE")"
}

@test "_halt_if_api_error posts a new comment after resume and a second halt" {
    _seed_api_halt_status
    comment_issue() { printf 'x\n' >> "$TEST_TMP/comments.txt"; }
    export -f comment_issue

    run _halt_if_api_error
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$TEST_TMP/comments.txt" | tr -d ' ')" = "1" ]

    # Resume clears the record; a fresh halt record must comment again.
    load_resume_state "$STATUS_FILE"
    [ "$(jq 'has("api_error_halt")' "$STATUS_FILE")" = "false" ]
    jq '.state = "running"
        | .api_error_halt = {stage: "implement-task-1", status: "403",
            detail: "again"}' "$STATUS_FILE" > "$STATUS_FILE.t" \
        && mv "$STATUS_FILE.t" "$STATUS_FILE"

    run _halt_if_api_error
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$TEST_TMP/comments.txt" | tr -d ' ')" = "2" ] \
        || fail "expected a second comment: $(cat "$TEST_TMP/comments.txt")"
}

@test "_halt_if_api_error leaves halt uncommented when the comment fails" {
    _seed_api_halt_status
    comment_issue() { return 1; }
    export -f comment_issue

    run _halt_if_api_error

    [ "$status" -eq 1 ]
    [ "$(jq -r '.api_error_halt.commented // false' "$STATUS_FILE")" \
        = "false" ] \
        || fail "marked commented despite failed post: $(cat "$STATUS_FILE")"
    [ "$(jq -r '.state' "$STATUS_FILE")" = "error" ]
}

@test "_halt_if_api_error is a no-op without a halt record (#1072)" {
    _seed_api_halt_status
    jq 'del(.api_error_halt)' "$STATUS_FILE" > "$STATUS_FILE.t" \
        && mv "$STATUS_FILE.t" "$STATUS_FILE"

    run _halt_if_api_error

    [ "$status" -eq 0 ]
    [ "$(jq -r '.state' "$STATUS_FILE")" = "running" ]
}

@test "resume clears a previous run's api_error_halt (#1072)" {
    _seed_api_halt_status

    load_resume_state "$STATUS_FILE"
    run _halt_if_api_error

    [ "$status" -eq 0 ]
    [ "$(jq 'has("api_error_halt")' "$STATUS_FILE")" = "false" ]
}
