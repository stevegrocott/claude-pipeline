#!/usr/bin/env bats
#
# test-helper-functions.bats
# Dedicated tests for detect_change_scope(), should_run_quality_loop(),
# and get_max_review_attempts() helper functions.
#
# These tests focus on additional edge cases and integration behaviours
# not covered by existing test files.
#

load 'helpers/test-helper.bash'

setup() {
    setup_test_env
    install_mocks

    # Set required variables
    export ISSUE_NUMBER=123
    export BASE_BRANCH=main
    export STATUS_FILE="$TEST_TMP/status.json"
    export LOG_BASE="$TEST_TMP/logs/test"
    export LOG_FILE="$LOG_BASE/orchestrator.log"
    export STAGE_COUNTER=0
    export SCHEMA_DIR="$TEST_TMP/schemas"

    mkdir -p "$LOG_BASE/stages" "$LOG_BASE/context"
    mkdir -p "$SCHEMA_DIR"

    # Create required schemas
    for schema in implement-issue-implement implement-issue-test implement-issue-review implement-issue-fix implement-issue-simplify; do
        echo '{"type":"object"}' > "$SCHEMA_DIR/${schema}.json"
    done

    # Create a fake git repo for detect_change_scope to work with
    mkdir -p "$TEST_TMP/repo"
    cd "$TEST_TMP/repo"
    git init -q
    git checkout -q -b main
    echo "initial" > README.md
    git add README.md
    git commit -q -m "initial"

    # Source the orchestrator functions
    source_orchestrator_functions

    # Initialize status
    init_status
}

teardown() {
    teardown_test_env
}

# =============================================================================
# detect_change_scope() — additional extension coverage
# =============================================================================

@test "detect_change_scope returns 'typescript' for .mjs files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-mjs
    echo "export const x = 1;" > util.mjs
    git add util.mjs
    git commit -q -m "add mjs"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "detect_change_scope returns 'typescript' for .cjs files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-cjs
    echo "module.exports = {};" > util.cjs
    git add util.cjs
    git commit -q -m "add cjs"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "detect_change_scope returns 'typescript' for .jsx files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-jsx
    echo "export default () => null;" > comp.jsx
    git add comp.jsx
    git commit -q -m "add jsx"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "detect_change_scope returns 'config' for .toml files only" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-toml
    echo '[package]' > Cargo.toml
    git add Cargo.toml
    git commit -q -m "add toml"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "config" ]
}

@test "detect_change_scope returns 'config' for .env files only" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-env
    echo "SECRET=abc" > .env
    git add .env
    git commit -q -m "add env"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "config" ]
}

@test "detect_change_scope returns 'config' for .lock files only" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-lock
    echo "lockfileVersion: 1" > yarn.lock
    git add yarn.lock
    git commit -q -m "add lock"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "config" ]
}

@test "detect_change_scope returns 'config' for .gitignore files only" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-gitignore
    echo "node_modules/" > .gitignore
    git add .gitignore
    git commit -q -m "add gitignore"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "config" ]
}

@test "detect_change_scope returns 'bash' for .sh files only" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-bash
    echo "#!/usr/bin/env bash" > deploy.sh
    echo "echo hello" >> deploy.sh
    git add deploy.sh
    git commit -q -m "add sh"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .bats files only" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-bats
    echo "#!/usr/bin/env bats" > test-foo.bats
    git add test-foo.bats
    git commit -q -m "add bats"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'config' for empty diff (no changed files)" {
    cd "$TEST_TMP/repo"
    # HEAD == base → no changed files
    local scope
    scope=$(detect_change_scope "." "main" 2>/dev/null)
    [ "$scope" = "config" ]
}

# Retargeted in #965. This test asserted the defect: reporting a .py-only
# diff as "typescript" is exactly what routed it to `npx jest`, which could
# not start, whose startup failure was then counted a pre-existing failure.
@test "detect_change_scope returns 'unknown-code' for unknown code files (.py)" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-python
    echo "x = 1" > script.py
    git add script.py
    git commit -q -m "add py"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "unknown-code" ]
}

@test "detect_change_scope returns 'mixed' for ts + sh + config files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-mixed-with-config
    echo "export const x = 1;" > app.ts
    echo "#!/bin/bash" > deploy.sh
    echo "# changelog" > CHANGELOG.md
    git add app.ts deploy.sh CHANGELOG.md
    git commit -q -m "add ts sh and md"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "mixed" ]
}

@test "detect_change_scope returns 0 exit status and valid scope on success" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-exit-status
    echo "export const x = 1;" > app.ts
    git add app.ts
    git commit -q -m "add ts"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$?" -eq 0 ]
    [ "$scope" = "typescript" ]
}

# =============================================================================
# get_max_review_attempts() — edge cases
# =============================================================================

@test "get_max_review_attempts returns 1 for S-size" {
    local result
    result=$(get_max_review_attempts "S")
    [ "$result" -eq 1 ]
}

@test "get_max_review_attempts returns 2 for M-size" {
    local result
    result=$(get_max_review_attempts "M")
    [ "$result" -eq 2 ]
}

@test "get_max_review_attempts returns 3 for L-size" {
    local result
    result=$(get_max_review_attempts "L")
    [ "$result" -eq 3 ]
}

@test "get_max_review_attempts returns 3 for lowercase 's' (safe default)" {
    local result
    result=$(get_max_review_attempts "s" 2>/dev/null)
    [ "$result" -eq 3 ]
}

@test "get_max_review_attempts returns 3 for lowercase 'm' (safe default)" {
    local result
    result=$(get_max_review_attempts "m" 2>/dev/null)
    [ "$result" -eq 3 ]
}

@test "get_max_review_attempts returns 3 for lowercase 'l' (safe default)" {
    local result
    result=$(get_max_review_attempts "l" 2>/dev/null)
    [ "$result" -eq 3 ]
}

@test "get_max_review_attempts returns 3 for numeric string input (safe default)" {
    local result
    result=$(get_max_review_attempts "2" 2>/dev/null)
    [ "$result" -eq 3 ]
}

@test "get_max_review_attempts output is numeric (integer-comparable)" {
    local result
    result=$(get_max_review_attempts "M")
    # Arithmetic comparison fails if result is not a number
    [ "$result" -gt 0 ]
}

# =============================================================================
# should_run_quality_loop() — additional behaviours
# =============================================================================

@test "should_run_quality_loop returns 1 for S (same as get_max_review_attempts == 1)" {
    run should_run_quality_loop "S"
    [ "$status" -eq 1 ]
}

@test "should_run_quality_loop returns 0 for M (max_attempts > 1)" {
    run should_run_quality_loop "M"
    [ "$status" -eq 0 ]
}

@test "should_run_quality_loop returns 0 for L (max_attempts > 1)" {
    run should_run_quality_loop "L"
    [ "$status" -eq 0 ]
}

@test "should_run_quality_loop agrees with get_max_review_attempts for S: both indicate skip" {
    # get_max_review_attempts S == 1 means should_run_quality_loop S returns 1 (skip)
    local max
    max=$(get_max_review_attempts "S")
    run should_run_quality_loop "S"
    [ "$max" -eq 1 ]
    [ "$status" -eq 1 ]
}

@test "should_run_quality_loop agrees with get_max_review_attempts for M: both indicate run" {
    # get_max_review_attempts M == 2 means should_run_quality_loop M returns 0 (run)
    local max
    max=$(get_max_review_attempts "M")
    run should_run_quality_loop "M"
    [ "$max" -gt 1 ]
    [ "$status" -eq 0 ]
}

@test "should_run_quality_loop agrees with get_max_review_attempts for L: both indicate run" {
    local max
    max=$(get_max_review_attempts "L")
    run should_run_quality_loop "L"
    [ "$max" -gt 1 ]
    [ "$status" -eq 0 ]
}

@test "should_run_quality_loop returns 0 (run) for unrecognised size — safe default" {
    run should_run_quality_loop "XL"
    [ "$status" -eq 0 ]
}

@test "should_run_quality_loop returns 0 (run) for empty size — safe default" {
    run should_run_quality_loop ""
    [ "$status" -eq 0 ]
}

# =============================================================================
# is_stage_timeout() — timeout detection helper
# =============================================================================

# is_stage_timeout consumes the stage_result envelope (issue #178 PR-A).
# Envelope shape: {status, output, raw, denials, model, error_kind, elapsed_ms}.
# Timeout is signalled by status=="error" AND error_kind=="timeout".
@test "is_stage_timeout returns 0 (true) for timeout error JSON" {
    run is_stage_timeout '{"status":"error","output":null,"error_kind":"timeout"}'
    [ "$status" -eq 0 ]
}

@test "is_stage_timeout returns 1 (false) for successful result" {
    run is_stage_timeout '{"status":"success","output":{"result":"passed","summary":"All tests passed"},"error_kind":null}'
    [ "$status" -eq 1 ]
}

@test "is_stage_timeout returns 1 (false) for non-timeout error" {
    run is_stage_timeout '{"status":"error","output":null,"error_kind":"no_structured_output"}'
    [ "$status" -eq 1 ]
}

@test "is_stage_timeout returns 1 (false) for empty string" {
    run is_stage_timeout ''
    [ "$status" -eq 1 ]
}

@test "is_stage_timeout returns 1 (false) for schema-not-found error" {
    run is_stage_timeout '{"status":"error","output":null,"error_kind":"schema_not_found"}'
    [ "$status" -eq 1 ]
}

# =============================================================================
# _build_bash_test_command() — bash_test_command construction
# =============================================================================

@test "_build_bash_test_command uses run-tests.sh when it exists" {
    mkdir -p "$TEST_TMP/.claude/scripts/implement-issue-test"
    touch "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    [ "$result" = "bash .claude/scripts/implement-issue-test/run-tests.sh" ]
}

@test "_build_bash_test_command falls back to bats glob when run-tests.sh absent" {
    # Mock bats without --jobs support to test serial fallback
    cat > "$TEST_TMP/bin/bats" << 'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--help" ]] && { printf 'Usage: bats [OPTIONS] <tests>\n'; exit 0; }
exit 0
EOF
    chmod +x "$TEST_TMP/bin/bats"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    [ "$result" = "bats .claude/scripts/implement-issue-test/*.bats" ]
}

@test "_build_bash_test_command includes tests/*.bats suffix when tests dir has bats files" {
    # Mock bats without --jobs support to test serial fallback
    cat > "$TEST_TMP/bin/bats" << 'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--help" ]] && { printf 'Usage: bats [OPTIONS] <tests>\n'; exit 0; }
exit 0
EOF
    chmod +x "$TEST_TMP/bin/bats"

    mkdir -p "$TEST_TMP/.claude/scripts/implement-issue-test"
    touch "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"
    mkdir -p "$TEST_TMP/tests"
    touch "$TEST_TMP/tests/foo.bats"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    [[ "$result" == *"&& bats tests/*.bats" ]]
}

@test "_build_bash_test_command does not include tests/*.bats when tests dir is absent" {
    mkdir -p "$TEST_TMP/.claude/scripts/implement-issue-test"
    touch "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    [[ "$result" != *"&& bats tests/*.bats"* ]]
}

@test "_build_bash_test_command does not include tests/*.bats when tests dir exists but holds no bats files" {
    mkdir -p "$TEST_TMP/.claude/scripts/implement-issue-test"
    touch "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"
    mkdir -p "$TEST_TMP/tests"
    touch "$TEST_TMP/tests/helper.sh"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    [[ "$result" != *"&& bats tests/*.bats"* ]]
}

@test "_build_bash_test_command produces full expected string with run-tests.sh and tests dir" {
    # Mock bats without --jobs support to test serial fallback
    cat > "$TEST_TMP/bin/bats" << 'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--help" ]] && { printf 'Usage: bats [OPTIONS] <tests>\n'; exit 0; }
exit 0
EOF
    chmod +x "$TEST_TMP/bin/bats"

    mkdir -p "$TEST_TMP/.claude/scripts/implement-issue-test"
    touch "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"
    mkdir -p "$TEST_TMP/tests"
    touch "$TEST_TMP/tests/lint.bats"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    [ "$result" = "bash .claude/scripts/implement-issue-test/run-tests.sh && bats tests/*.bats" ]
}

@test "_build_bash_test_command produces full expected string with bats glob fallback and tests dir" {
    # Mock bats without --jobs support to test serial fallback
    cat > "$TEST_TMP/bin/bats" << 'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--help" ]] && { printf 'Usage: bats [OPTIONS] <tests>\n'; exit 0; }
exit 0
EOF
    chmod +x "$TEST_TMP/bin/bats"

    mkdir -p "$TEST_TMP/tests"
    touch "$TEST_TMP/tests/lint.bats"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    [ "$result" = "bats .claude/scripts/implement-issue-test/*.bats && bats tests/*.bats" ]
}

# =============================================================================
# _build_bash_test_command() — parallel bats (--jobs) support
# =============================================================================

@test "_build_bash_test_command uses parallel bats when bats supports --jobs" {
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

    # Mock parallel so the --jobs backend guard passes
    printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/bin/parallel"
    chmod +x "$TEST_TMP/bin/parallel"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    # cpu_count is evaluated at runtime (nproc / sysctl / 4 fallback)
    [[ "$result" == *" --jobs "* ]] || \
        fail "Expected '--jobs' in command. Got: $result"
    [[ "$result" == *".claude/scripts/implement-issue-test/"*".bats" ]] || \
        fail "Expected pipeline bats suite in command. Got: $result"
}

@test "_build_bash_test_command appends parallel bats to tests/*.bats when --jobs supported" {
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

    # Mock parallel so the --jobs backend guard passes
    printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/bin/parallel"
    chmod +x "$TEST_TMP/bin/parallel"

    mkdir -p "$TEST_TMP/tests"
    touch "$TEST_TMP/tests/foo.bats"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    # cpu_count is evaluated at runtime; just confirm --jobs precedes tests/*.bats
    [[ "$result" == *"&& bats --jobs "* ]] || \
        fail "Expected '&& bats --jobs' suffix. Got: $result"
    [[ "$result" == *" tests/"*".bats" ]] || \
        fail "Expected 'tests/*.bats' in command. Got: $result"
}

@test "_build_bash_test_command uses plain bats when bats does not support --jobs" {
    # Mock bats without --jobs in help output
    cat > "$TEST_TMP/bin/bats" << 'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--help" ]] && { printf 'Usage: bats [OPTIONS] <tests>\n'; exit 0; }
exit 0
EOF
    chmod +x "$TEST_TMP/bin/bats"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    [ "$result" = "bats .claude/scripts/implement-issue-test/*.bats" ]
}

@test "_build_bash_test_command run-tests.sh used but appended tests use parallel bats when --jobs supported" {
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

    # Mock parallel so the --jobs backend guard passes
    printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/bin/parallel"
    chmod +x "$TEST_TMP/bin/parallel"

    mkdir -p "$TEST_TMP/.claude/scripts/implement-issue-test"
    touch "$TEST_TMP/.claude/scripts/implement-issue-test/run-tests.sh"
    mkdir -p "$TEST_TMP/tests"
    touch "$TEST_TMP/tests/lint.bats"

    local result
    result=$(_build_bash_test_command "$TEST_TMP")
    # run-tests.sh prefix is unchanged; cpu_count is runtime-evaluated
    [[ "$result" == "bash .claude/scripts/implement-issue-test/run-tests.sh && bats --jobs "* ]] || \
        fail "Expected run-tests.sh prefix with parallel bats. Got: $result"
    [[ "$result" == *" tests/"*".bats" ]] || \
        fail "Expected 'tests/*.bats' in command. Got: $result"
}

# =============================================================================
# guard_commit_path_allowlist() — EXTRA_COMMIT_PATHS expansion (issue #669)
# =============================================================================
#
# guard_commit_path_allowlist() runs under `set -uo pipefail` in the real
# orchestrator, but bats itself does not enable `set -u`. These tests spawn a
# standalone wrapper script that sources the extracted functions and turns on
# `set -uo pipefail` explicitly, so a regression to the unguarded
# `for ep in "${_extra[@]}"` form is actually caught: on bash 3.2 (macOS
# system bash) expanding a completely empty array under `set -u` aborts the
# whole process with an "unbound variable" error before `bad+=("$path")`
# ever runs.

@test "guard_commit_path_allowlist flags an unexpected path when EXTRA_COMMIT_PATHS is unset" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-669-unset
    echo "some,csv,data" > data.csv
    git add data.csv
    git commit -q -m "add data.csv"

    local wrapper="$TEST_TMP/guard_unset_wrapper.sh"
    cat > "$wrapper" << WRAPPER
#!/usr/bin/env bash
set -uo pipefail
source "$TEST_TMP/orchestrator_functions.bash"
unset EXTRA_COMMIT_PATHS
export LOG_FILE="$LOG_FILE"
guard_commit_path_allowlist "$TEST_TMP/repo" HEAD
WRAPPER
    chmod +x "$wrapper"

    run "$wrapper"
    [ "$status" -eq 1 ]
    [[ "$output" == *"data.csv"* ]] || \
        fail "Expected bad path 'data.csv' flagged in output. Got: $output"
    [[ "$output" != *"unbound variable"* ]] || \
        fail "Regression: unguarded _extra[@] expansion errored. Got: $output"
}

@test "guard_commit_path_allowlist exempts a path matching a set EXTRA_COMMIT_PATHS" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-669-set
    echo "some,csv,data" > data.csv
    git add data.csv
    git commit -q -m "add data.csv"

    local wrapper="$TEST_TMP/guard_set_wrapper.sh"
    cat > "$wrapper" << WRAPPER
#!/usr/bin/env bash
set -uo pipefail
source "$TEST_TMP/orchestrator_functions.bash"
export EXTRA_COMMIT_PATHS="data.csv"
export LOG_FILE="$LOG_FILE"
guard_commit_path_allowlist "$TEST_TMP/repo" HEAD
WRAPPER
    chmod +x "$wrapper"

    run "$wrapper"
    [ "$status" -eq 0 ]
}

# =============================================================================
# guard_commit_path_allowlist() — root-level markdown docs (issue #789)
# =============================================================================
#
# AC4 decision (issue #789): root-level CLAUDE.md is admitted, not
# denylisted, on the same footing as README.md — markdown cannot execute
# or alter runtime behaviour the way .github/workflows/** can, and the
# commit is still reviewed on the PR before merge. Nested markdown outside
# the existing docs/**, .claude/skills/**, and
# plugins/pipeline-core/skills/** arms is still rejected by default (though
# still overridable via EXTRA_COMMIT_PATHS, like any other non-denylisted
# path), so the guard's intent of blocking unreviewed code/config changes
# is preserved.
#
# The "still rejects" tests below (non-doc, nested-md) also pass against
# main — they are regression guards for pre-existing behaviour, not RED
# tests for this change. The EXTRA_COMMIT_PATHS override test is the RED
# test for AC3: it failed before the fix in this PR.

# Writes an executable wrapper that sources the orchestrator functions and
# invokes guard_commit_path_allowlist against $TEST_TMP/repo at HEAD.
# $1: path to write the wrapper to
# $2: optional EXTRA_COMMIT_PATHS value (unset when omitted)
make_guard_wrapper() {
    local wrapper="$1"
    local extra="${2:-}"
    cat > "$wrapper" << WRAPPER
#!/usr/bin/env bash
set -uo pipefail
source "$TEST_TMP/orchestrator_functions.bash"
$( [[ -n "$extra" ]] && echo "export EXTRA_COMMIT_PATHS=\"$extra\"" || echo "unset EXTRA_COMMIT_PATHS" )
export LOG_FILE="$LOG_FILE"
guard_commit_path_allowlist "$TEST_TMP/repo" HEAD
WRAPPER
    chmod +x "$wrapper"
}

@test "guard_commit_path_allowlist admits a commit touching only root-level README.md" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-789-readme
    echo "corrected claim" > README.md
    git add README.md
    git commit -q -m "fix README claim"

    make_guard_wrapper "$TEST_TMP/guard_readme_wrapper.sh"

    run "$TEST_TMP/guard_readme_wrapper.sh"
    [ "$status" -eq 0 ]
}

@test "guard_commit_path_allowlist admits a commit touching only root-level CLAUDE.md" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-789-claude-md
    echo "updated instructions" > CLAUDE.md
    git add CLAUDE.md
    git commit -q -m "update CLAUDE.md"

    make_guard_wrapper "$TEST_TMP/guard_claude_md_wrapper.sh"

    run "$TEST_TMP/guard_claude_md_wrapper.sh"
    [ "$status" -eq 0 ]
}

@test "guard_commit_path_allowlist still rejects a root-level non-doc file with EXTRA_COMMIT_PATHS unset" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-789-nondoc
    echo "some,csv,data" > notes.csv
    git add notes.csv
    git commit -q -m "add notes.csv"

    make_guard_wrapper "$TEST_TMP/guard_nondoc_wrapper.sh"

    run "$TEST_TMP/guard_nondoc_wrapper.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"notes.csv"* ]] || \
        fail "Expected bad path 'notes.csv' flagged in output. Got: $output"
}

@test "guard_commit_path_allowlist still rejects nested markdown outside the docs/skills arms" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-789-nested-md
    mkdir -p notes
    echo "not under docs/ or .claude/skills/" > notes/plan.md
    git add notes/plan.md
    git commit -q -m "add nested markdown"

    make_guard_wrapper "$TEST_TMP/guard_nested_md_wrapper.sh"

    run "$TEST_TMP/guard_nested_md_wrapper.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"notes/plan.md"* ]] || \
        fail "Expected bad path 'notes/plan.md' flagged in output. Got: $output"
}

@test "guard_commit_path_allowlist admits nested markdown when EXTRA_COMMIT_PATHS allows it" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-789-nested-md-override
    mkdir -p notes
    echo "not under docs/ or .claude/skills/" > notes/plan.md
    git add notes/plan.md
    git commit -q -m "add nested markdown"

    make_guard_wrapper "$TEST_TMP/guard_nested_md_override_wrapper.sh" "notes/plan.md"

    run "$TEST_TMP/guard_nested_md_override_wrapper.sh"
    [ "$status" -eq 0 ]
}

@test "guard_commit_path_allowlist rejection message names EXTRA_COMMIT_PATHS as the remedy" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-835-remedy
    echo "some,csv,data" > notes.csv
    git add notes.csv
    git commit -q -m "add notes.csv"

    make_guard_wrapper "$TEST_TMP/guard_remedy_wrapper.sh"

    run "$TEST_TMP/guard_remedy_wrapper.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"EXTRA_COMMIT_PATHS"* ]] || \
        fail "Expected rejection message to name EXTRA_COMMIT_PATHS as the remedy. Got: $output"
}

# =============================================================================
# E2E_CONTAINER_REBUILD gating + the repaired e2e_verify skip guard (issue #801)
# =============================================================================
#
# Two call sites rebuild containers before E2E: run_test_loop() (site 1) and
# run_parallel_post_task_stages()'s e2e_verify subshell (site 2). Both must
# honour E2E_CONTAINER_REBUILD=false as an opt-out (default unset == true,
# identical to today's unconditional rebuild). Site 2 additionally has a
# dead skip guard: `rebuild_json=$(rebuild_and_health_check ...) || true`
# always sets `rebuild_rc=$?` to 0 (the exit status of `true`), so a failed
# rebuild is never detected and E2E runs anyway against a broken
# environment. The "guard fires" tests below are RED against an
# unpatched orchestrator — they only pass once the gate and guard repair
# land.

# Site 1 — run_test_loop()'s pre-E2E container rebuild.

@test "run_test_loop rebuilds containers by default (E2E_CONTAINER_REBUILD unset)" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-801-site1-default
    echo "export const Widget = () => null;" > widget.tsx
    mkdir -p e2e && echo "// spec" > e2e/widget.spec.ts
    git add widget.tsx e2e/widget.spec.ts
    git commit -q -m "add frontend widget"

    export TEST_E2E_CMD="echo run-e2e"
    unset E2E_CONTAINER_REBUILD

    local rebuild_calls="$TEST_TMP/site1_default_rebuild_calls"
    echo 0 > "$rebuild_calls"
    rebuild_and_health_check() {
        echo "$(($(cat "$rebuild_calls") + 1))" > "$rebuild_calls"
        printf '{"rebuild":"success","health":"healthy"}'
    }
    export -f rebuild_and_health_check

    local prompt_file="$TEST_TMP/site1_default_prompt"
    export prompt_file
    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"Validated"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-801-site1-default" "" "frontend"

    [ "$(cat "$rebuild_calls")" -eq 1 ]
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"Container rebuild: success."* ]] || \
        fail "Expected success rebuild note in prompt. Got: $captured"
    [[ "$captured" == *"STEP 1b"* ]] || \
        fail "Expected E2E step to be included in prompt. Got: $captured"
}

@test "run_test_loop skips the container rebuild and still runs E2E when E2E_CONTAINER_REBUILD=false" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-801-site1-gated-off
    echo "export const Widget = () => null;" > widget.tsx
    mkdir -p e2e && echo "// spec" > e2e/widget.spec.ts
    git add widget.tsx e2e/widget.spec.ts
    git commit -q -m "add frontend widget"

    export TEST_E2E_CMD="echo run-e2e"
    export E2E_CONTAINER_REBUILD=false

    local rebuild_calls="$TEST_TMP/site1_gated_off_rebuild_calls"
    echo 0 > "$rebuild_calls"
    rebuild_and_health_check() {
        echo "$(($(cat "$rebuild_calls") + 1))" > "$rebuild_calls"
        printf '{"rebuild":"success","health":"healthy"}'
    }
    export -f rebuild_and_health_check

    local prompt_file="$TEST_TMP/site1_gated_off_prompt"
    export prompt_file
    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"Validated"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-801-site1-gated-off" "" "frontend"

    [ "$(cat "$rebuild_calls")" -eq 0 ] || \
        fail "rebuild_and_health_check must not run when E2E_CONTAINER_REBUILD=false"
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"skipped"* && "$captured" == *"E2E_CONTAINER_REBUILD=false"* ]] || \
        fail "Expected skip note referencing E2E_CONTAINER_REBUILD=false. Got: $captured"
    [[ "$captured" == *"STEP 1b"* ]] || \
        fail "Expected E2E to still run when rebuild is gated off. Got: $captured"
}

@test "run_test_loop skips E2E (not just the rebuild) when rebuild_and_health_check fails" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-801-site1-failure
    echo "export const Widget = () => null;" > widget.tsx
    mkdir -p e2e && echo "// spec" > e2e/widget.spec.ts
    git add widget.tsx e2e/widget.spec.ts
    git commit -q -m "add frontend widget"

    export TEST_E2E_CMD="echo run-e2e"
    unset E2E_CONTAINER_REBUILD

    local rebuild_calls="$TEST_TMP/site1_failure_rebuild_calls"
    echo 0 > "$rebuild_calls"
    rebuild_and_health_check() {
        echo "$(($(cat "$rebuild_calls") + 1))" > "$rebuild_calls"
        printf '{"rebuild":"failed","health":"unreachable"}'
        return 1
    }
    export -f rebuild_and_health_check

    local warn_file="$TEST_TMP/site1_failure_warnings"
    : > "$warn_file"
    log_warn() { printf '%s\n' "$*" >> "$warn_file"; }
    export -f log_warn

    local prompt_file="$TEST_TMP/site1_failure_prompt"
    export prompt_file
    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"Validated"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-801-site1-failure" "" "frontend"

    [ "$(cat "$rebuild_calls")" -eq 1 ]
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" != *"STEP 1b"* ]] || \
        fail "E2E step must not run after a failed rebuild. Got: $captured"
    grep -q "health: unreachable" "$warn_file" || \
        fail "Expected rebuild failure warning with health status. Got: $(cat "$warn_file")"
}

# Site 2 — run_parallel_post_task_stages()'s e2e_verify subshell.
#
# Mirrors the mock set used for this function in test-task-batching.bats
# (rebuild_and_health_check, run_stage, comment_issue, the log family,
# verify_on_feature_branch, _build_targeted_e2e_cmd) so these gate/guard
# tests exercise the real function rather than a stand-in.

@test "run_parallel_post_task_stages rebuilds containers by default and reports success to e2e-verify" {
    cd "$TEST_TMP/repo"
    mkdir -p "$LOG_BASE/stages"

    is_stage_completed()  { return 1; }
    set_stage_started()   { true; }
    set_stage_completed() { true; }
    log()       { true; }
    log_error() { true; }
    log_warn()  { true; }
    comment_issue() { true; }
    verify_on_feature_branch() { return 0; }
    _build_targeted_e2e_cmd() { printf '%s' "${TEST_E2E_CMD:-true}"; }
    # The diff changes an E2E spec (#1331 skips e2e_verify otherwise).
    _diff_includes_e2e_spec_paths() { return 0; }

    export TEST_E2E_CMD="echo run-e2e"
    export RESUME_MODE=""
    unset E2E_CONTAINER_REBUILD

    local rebuild_calls="$TEST_TMP/site2_default_rebuild_calls"
    echo 0 > "$rebuild_calls"
    rebuild_and_health_check() {
        echo "$(($(cat "$rebuild_calls") + 1))" > "$rebuild_calls"
        printf '{"rebuild":"success","health":"healthy"}'
    }

    local prompt_file="$TEST_TMP/site2_default_prompt"
    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        [[ "$stage_name" == "e2e-verify" ]] && printf '%s' "$prompt" > "$prompt_file"
        printf '%s' '{"status":"success","result":"passed","summary":"ok"}'
    }

    run_parallel_post_task_stages "feature/801-site2-default" "frontend" "standard" "M"

    [ "$(cat "$rebuild_calls")" -eq 1 ]
    [[ -f "$prompt_file" ]] || fail "e2e-verify stage was never invoked"
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"Rebuild: success | Health: healthy"* ]] || \
        fail "Expected container status in e2e-verify prompt. Got: $captured"
}

@test "run_parallel_post_task_stages skips the rebuild but still runs e2e-verify when E2E_CONTAINER_REBUILD=false" {
    cd "$TEST_TMP/repo"
    mkdir -p "$LOG_BASE/stages"

    is_stage_completed()  { return 1; }
    set_stage_started()   { true; }
    set_stage_completed() { true; }
    log()       { true; }
    log_error() { true; }
    log_warn()  { true; }
    comment_issue() { true; }
    verify_on_feature_branch() { return 0; }
    _build_targeted_e2e_cmd() { printf '%s' "${TEST_E2E_CMD:-true}"; }
    # The diff changes an E2E spec (#1331 skips e2e_verify otherwise).
    _diff_includes_e2e_spec_paths() { return 0; }

    export TEST_E2E_CMD="echo run-e2e"
    export RESUME_MODE=""
    export E2E_CONTAINER_REBUILD=false

    local rebuild_calls="$TEST_TMP/site2_gated_off_rebuild_calls"
    echo 0 > "$rebuild_calls"
    rebuild_and_health_check() {
        echo "$(($(cat "$rebuild_calls") + 1))" > "$rebuild_calls"
        printf '{"rebuild":"success","health":"healthy"}'
    }

    local prompt_file="$TEST_TMP/site2_gated_off_prompt"
    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        [[ "$stage_name" == "e2e-verify" ]] && printf '%s' "$prompt" > "$prompt_file"
        printf '%s' '{"status":"success","result":"passed","summary":"ok"}'
    }

    run_parallel_post_task_stages "feature/801-site2-gated-off" "frontend" "standard" "M"

    [ "$(cat "$rebuild_calls")" -eq 0 ] || \
        fail "rebuild_and_health_check must not run when E2E_CONTAINER_REBUILD=false"
    [[ -f "$prompt_file" ]] || fail "e2e-verify stage must still run when rebuild is gated off"
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"Rebuild: skipped | Health: skipped"* ]] || \
        fail "Expected skipped container status in e2e-verify prompt. Got: $captured"
}

@test "run_parallel_post_task_stages guard fires: a failed rebuild skips e2e-verify and posts a Skipped comment" {
    cd "$TEST_TMP/repo"
    mkdir -p "$LOG_BASE/stages"

    is_stage_completed()  { return 1; }
    set_stage_started()   { true; }
    set_stage_completed() { true; }
    log()       { true; }
    log_error() { true; }
    log_warn()  { true; }
    verify_on_feature_branch() { return 0; }
    _build_targeted_e2e_cmd() { printf '%s' "${TEST_E2E_CMD:-true}"; }
    # The diff changes an E2E spec (#1331 skips e2e_verify otherwise).
    _diff_includes_e2e_spec_paths() { return 0; }

    export TEST_E2E_CMD="echo run-e2e"
    export RESUME_MODE=""
    unset E2E_CONTAINER_REBUILD

    rebuild_and_health_check() {
        printf '{"rebuild":"failed","health":"unreachable"}'
        return 1
    }

    local comment_titles="$TEST_TMP/site2_guard_comment_titles"
    : > "$comment_titles"
    comment_issue() { printf '%s\n' "$1" >> "$comment_titles"; }

    local e2e_verify_calls="$TEST_TMP/site2_guard_e2e_verify_calls"
    echo 0 > "$e2e_verify_calls"
    run_stage() {
        local stage_name="$1"
        if [[ "$stage_name" == "e2e-verify" ]]; then
            echo "$(($(cat "$e2e_verify_calls") + 1))" > "$e2e_verify_calls"
        fi
        printf '%s' '{"status":"success","result":"passed","summary":"ok"}'
    }

    run_parallel_post_task_stages "feature/801-site2-guard" "frontend" "standard" "M"

    # The dead `|| true` guard bug (rebuild_rc always 0) meant e2e-verify ran
    # anyway against a broken environment. The repaired guard must actually
    # skip Step 2/3 once the rebuild has failed.
    [ "$(cat "$e2e_verify_calls")" -eq 0 ] || \
        fail "e2e-verify stage must not run after a failed rebuild — guard did not fire"
    grep -qF "E2E Verification: Skipped" "$comment_titles" || \
        fail "Expected an 'E2E Verification: Skipped' comment. Got: $(cat "$comment_titles")"
}

# =============================================================================
# warn_if_frontend_patterns_missing() — empty FRONTEND_PATH_PATTERNS advisory
# =============================================================================
#
# Issue #802: an empty FRONTEND_PATH_PATTERNS makes _matches_frontend_pattern
# return non-zero for every path, so detect_change_scope can never yield
# "frontend"/"ts-frontend" and e2e_verify is silently unreachable. The fix is
# a startup warning gated on TEST_E2E_CMD being set (only then is the empty
# pattern list actually a misconfiguration rather than a legitimate
# backend-only setup).

@test "warn_if_frontend_patterns_missing warns when TEST_E2E_CMD is set and FRONTEND_PATH_PATTERNS is empty" {
    export TEST_E2E_CMD="npx playwright test"
    export FRONTEND_PATH_PATTERNS=""

    warn_if_frontend_patterns_missing 2>/dev/null

    grep -qi "FRONTEND_PATH_PATTERNS" "$LOG_FILE" || \
        fail "Expected a FRONTEND_PATH_PATTERNS warning in the log. Log: $(cat "$LOG_FILE")"
}

@test "warn_if_frontend_patterns_missing warning states the E2E and routing consequence" {
    export TEST_E2E_CMD="npx playwright test"
    export FRONTEND_PATH_PATTERNS=""

    warn_if_frontend_patterns_missing 2>/dev/null

    grep -qi "e2e" "$LOG_FILE" || \
        fail "Expected the warning to mention E2E. Log: $(cat "$LOG_FILE")"
    grep -qi "backend agent" "$LOG_FILE" || \
        fail "Expected the warning to name the backend-agent routing consequence. Log: $(cat "$LOG_FILE")"
}

@test "warn_if_frontend_patterns_missing warning names the fix file and an example pattern" {
    export TEST_E2E_CMD="npx playwright test"
    export FRONTEND_PATH_PATTERNS=""

    warn_if_frontend_patterns_missing 2>/dev/null

    grep -qF ".claude/config/platform.sh" "$LOG_FILE" || \
        fail "Expected the warning to name .claude/config/platform.sh. Log: $(cat "$LOG_FILE")"
    grep -qE '[[:alnum:]_/]+\*' "$LOG_FILE" || \
        fail "Expected the warning to include an example glob pattern. Log: $(cat "$LOG_FILE")"
}

@test "warn_if_frontend_patterns_missing is advisory only and does not abort the run" {
    export TEST_E2E_CMD="npx playwright test"
    export FRONTEND_PATH_PATTERNS=""

    run warn_if_frontend_patterns_missing
    [ "$status" -eq 0 ] || \
        fail "Expected warn_if_frontend_patterns_missing to exit 0. Got status=$status"
}

@test "warn_if_frontend_patterns_missing stays quiet when FRONTEND_PATH_PATTERNS is set" {
    export TEST_E2E_CMD="npx playwright test"
    export FRONTEND_PATH_PATTERNS="src/components/*|src/pages/*"

    warn_if_frontend_patterns_missing 2>/dev/null

    ! grep -qi "FRONTEND_PATH_PATTERNS" "$LOG_FILE" || \
        fail "Did not expect a warning when FRONTEND_PATH_PATTERNS is set. Log: $(cat "$LOG_FILE")"
}

@test "warn_if_frontend_patterns_missing stays quiet when TEST_E2E_CMD is empty" {
    export TEST_E2E_CMD=""
    export FRONTEND_PATH_PATTERNS=""

    warn_if_frontend_patterns_missing 2>/dev/null

    ! grep -qi "FRONTEND_PATH_PATTERNS" "$LOG_FILE" || \
        fail "Did not expect a warning for a backend-only consumer (TEST_E2E_CMD empty). Log: $(cat "$LOG_FILE")"
}

@test "warn_if_frontend_patterns_missing stays quiet when TEST_E2E_CMD is unset" {
    unset TEST_E2E_CMD
    export FRONTEND_PATH_PATTERNS=""

    warn_if_frontend_patterns_missing 2>/dev/null

    ! grep -qi "FRONTEND_PATH_PATTERNS" "$LOG_FILE" || \
        fail "Did not expect a warning when TEST_E2E_CMD is unset. Log: $(cat "$LOG_FILE")"
}


# =============================================================================
# HARNESS CONFIG EXTRACTION + TIMEOUT SHIM (issue #859)
#
# source_orchestrator_functions() used to keep only readonly/MAX_*/declare -a
# lines out of the orchestrator, so every other module-level config default
# arrived EMPTY. `timeout "$TEST_LOOP_GIT_TIMEOUT" git diff ...` then became
# `timeout "" git diff ...`, which GNU timeout rejects with exit 125 on Linux
# while the perl fallback silently ran with no alarm on macOS.
# =============================================================================

@test "extractor carries TEST_LOOP_GIT_TIMEOUT into the harness" {
    [ "$TEST_LOOP_GIT_TIMEOUT" = "30" ]
}

@test "extractor carries the other dropped config defaults" {
    [ "$MERGE_GIT_TIMEOUT" = "60" ]
    [ "$MERGE_COMMENT_TIMEOUT" = "60" ]
    # 3000 since #931: this wrapper must stay above merge-mr.sh's own
    # MERGE_MR_POLL_MAX (2700), or the outer timeout kills the script
    # mid-wait. test-scripted-merge.bats asserts that ordering directly.
    [ "$MERGE_MR_STEP_TIMEOUT" = "3000" ]
    [ "$VALIDATE_PLAN_GIT_TIMEOUT" = "30" ]
    [ "$IMPLEMENT_GIT_TIMEOUT" = "30" ]
    [ "$TEST_ITER_WALL_TIME_SLACK" = "120" ]
    [ "$PR_REVIEW_WALL_TIME_SLACK" = "120" ]
    [ "$TEST_LOOP_PLANNED_ITERATIONS" = "3" ]
    [ "$RUN_BUDGET_SOFT_PCT" = "80" ]
    [ "$STATUS_LOCK_TIMEOUT" = "10" ]
}

@test "extractor does not capture SCRIPT_PATH (default contains \$0)" {
    local extract="$TEST_TMP/orchestrator_functions.bash"
    [ -f "$extract" ]
    refute grep -q '^SCRIPT_PATH=' "$extract"
}

@test "extractor still captures the multi-line SCRIPT_DIR assignment" {
    local extract="$TEST_TMP/orchestrator_functions.bash"
    grep -q '^SCRIPT_DIR="\${_IMPLEMENT_ISSUE_ORCHESTRATOR_SCRIPT_DIR:-\$($' \
        "$extract" || fail "multi-line SCRIPT_DIR opener missing from extract"
    grep -q '^)}"$' "$extract" \
        || fail "multi-line SCRIPT_DIR closer missing from extract"
    # ...and the resume tests depend on it resolving to TEST_TMP.
    [ "$SCRIPT_DIR" = "$TEST_TMP" ]
}

# Issue #922: the pipeline's full-suite gate runs bats inside a live
# orchestrator, which exports these. A leaked SCRIPT_DIR repointed extracted
# functions at the plugin cache (8 of the 14 gate-only failures); a leaked
# SCRIPT_PATH plus guard made usage() name the ancestor's script (the 9th).
@test "setup_test_env scrubs inherited orchestrator path vars (#922)" {
    local outer_tmp="$TEST_TMP" var
    local -a leaked=(
        _IMPLEMENT_ISSUE_ORCHESTRATOR_SCRIPT_DIR
        _IMPLEMENT_ISSUE_ORCHESTRATOR_SCRIPT_PATH
        _IMPLEMENT_ISSUE_ORCHESTRATOR_REEXECED
        _IMPLEMENT_ISSUE_ORCHESTRATOR_REEXEC_COPY
        _BATCH_ORCHESTRATOR_SCRIPT_DIR
        _BATCH_ORCHESTRATOR_REEXECED
        _BATCH_ORCHESTRATOR_REEXEC_COPY
    )
    for var in "${leaked[@]}"; do
        export "$var=/stale/plugin-cache/$var"
    done

    setup_test_env
    rm -rf "$TEST_TMP"
    TEST_TMP="$outer_tmp"

    for var in "${leaked[@]}"; do
        [[ -z "${!var+set}" ]] || fail "$var survived setup_test_env"
    done
}

# Issue #1074: an exported CLAUDE_CLI leaking in from a batch launch defeats
# the mock CLI the suites install, so setup_test_env must scrub it.
@test "setup_test_env scrubs an inherited CLAUDE_CLI (#1074)" {
    local outer_tmp="$TEST_TMP"
    export CLAUDE_CLI=/stale/real/claude

    setup_test_env
    rm -rf "$TEST_TMP"
    TEST_TMP="$outer_tmp"

    [[ -z "${CLAUDE_CLI+set}" ]] || fail "CLAUDE_CLI survived setup_test_env"
}

@test "_timeout_perl_fallback rejects an empty duration with exit 125" {
    run _timeout_perl_fallback "" true
    [ "$status" -eq 125 ]
    [[ "$output" == *"invalid time interval"* ]]
}

@test "_timeout_perl_fallback rejects a non-numeric duration with exit 125" {
    run _timeout_perl_fallback abc true
    [ "$status" -eq 125 ]
    [[ "$output" == *"invalid time interval"* ]]
}

@test "_timeout_perl_fallback still passes a valid duration through" {
    run _timeout_perl_fallback 5 bash -c "exit 42"
    [ "$status" -eq 42 ]
}

@test "_timeout_perl_fallback still exits 124 when the command overruns" {
    run _timeout_perl_fallback 1 sleep 5
    [ "$status" -eq 124 ]
}

# =============================================================================
# guard_commit_path_allowlist() — intake/guard agreement (issue #928)
# =============================================================================
#
# assert_issue_valid accepts a task's declared paths at intake; this guard
# decides whether the resulting commit may land. When they disagree, an issue
# is filed, validated, scheduled and worked, and then its commit is rejected —
# the task is recorded `failed` despite reporting success, and because a failed
# task's worktree commit is never merged back, the branch-evidence
# reconciliation finds no diff and leaves it failed. Issue #909 lost two of
# three tasks exactly this way.

_guard_wrapper() {
    local wrapper="$TEST_TMP/guard_928_wrapper.sh"
    cat > "$wrapper" << WRAPPER
#!/usr/bin/env bash
set -uo pipefail
source "$TEST_TMP/orchestrator_functions.bash"
unset EXTRA_COMMIT_PATHS
export LOG_FILE="$LOG_FILE"
guard_commit_path_allowlist "$TEST_TMP/repo" HEAD
WRAPPER
    chmod +x "$wrapper"
    printf '%s' "$wrapper"
}

@test "guard_commit_path_allowlist allows a .bash test helper (issue #928)" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-928-bash
    mkdir -p .claude/scripts/implement-issue-test/helpers
    printf 'true\n' > .claude/scripts/implement-issue-test/helpers/test-helper.bash
    git add .claude/scripts/implement-issue-test/helpers/test-helper.bash
    git commit -q -m "edit the bats helper library"

    run "$(_guard_wrapper)"
    [ "$status" -eq 0 ] || \
        fail "a .bash shell source must be committable like .sh. Got: $output"
}

@test "guard_commit_path_allowlist still denies .github/workflows (issue #928)" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-928-workflows
    mkdir -p .github/workflows
    printf 'name: x\n' > .github/workflows/bats-suite.yml
    git add .github/workflows/bats-suite.yml
    git commit -q -m "edit CI workflow"

    run "$(_guard_wrapper)"
    # Deliberate and documented as non-overridable: a pipeline that can
    # rewrite the CI gating it is a hazard. This pins that it stays denied,
    # so the #928 .bash fix cannot be widened into the workflows arm.
    [ "$status" -eq 1 ] || \
        fail "workflows must stay denied. Got status=$status output=$output"
    [[ "$output" == *".github/workflows/bats-suite.yml"* ]] || \
        fail "the denial must name the offending path. Got: $output"
}

@test "guard_commit_path_allowlist agrees with assert_issue_valid on shell sources (issue #928)" {
    # Every extension the guard treats as a shell source must be one a task
    # can legitimately declare. This is the cross-gate check whose absence
    # let .bash diverge: each gate had tests, nothing compared them.
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-928-agree

    local ext
    for ext in sh bash bats; do
        printf 'true\n' > "sample.${ext}"
        git add "sample.${ext}"
        git commit -q -m "add sample.${ext}"

        run "$(_guard_wrapper)"
        [ "$status" -eq 0 ] || \
            fail "guard rejected .${ext}, which intake accepts. Got: $output"
    done
}

# ---------------------------------------------------------------------------
# Every committing stage guards, and a denied commit is reverted (issue #961)
# ---------------------------------------------------------------------------

# Prints the body of top-level function $1 from the orchestrator.
_orchestrator_function_body() {
    awk -v fn="$1" '
        index($0, fn "() {") == 1 { on = 1; start = NR }
        on { print }
        on && NR > start && /^[a-z_0-9]+\(\) *\{/ { exit }
    ' "$ORCHESTRATOR_SCRIPT"
}

@test "every function that commits stage output calls guard_commit_path_allowlist" {
    # The functions in which an agent stage may leave a commit on the branch.
    # run_test_loop was missing from this set before #961, so its fix-tests
    # stage could land .github/workflows/** that the task path refused.
    local fn body
    for fn in run_task_in_worktree run_quality_loop run_test_loop; do
        body=$(_orchestrator_function_body "$fn")
        [[ -n "$body" ]] || fail "$fn not found in $ORCHESTRATOR_SCRIPT"
        grep -q 'guard_commit_path_allowlist' <<< "$body" || \
            fail "$fn commits stage output but never calls guard_commit_path_allowlist"
    done
}

@test "a denied commit is reverted: the branch returns to the prior commit" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-961-revert
    local prior
    prior=$(git rev-parse HEAD)
    mkdir -p .github/workflows
    echo "name: ci" > .github/workflows/ci.yml
    git add .github/workflows/ci.yml
    git commit -q -m "touch workflow"

    local wrapper="$TEST_TMP/guard_revert_wrapper.sh"
    cat > "$wrapper" << WRAPPER
#!/usr/bin/env bash
set -uo pipefail
source "$TEST_TMP/orchestrator_functions.bash"
unset EXTRA_COMMIT_PATHS
export LOG_FILE="$LOG_FILE"
guard_commit_path_allowlist "$TEST_TMP/repo" HEAD
WRAPPER
    chmod +x "$wrapper"

    run "$wrapper"
    [ "$status" -eq 1 ]
    [ "$(git -C "$TEST_TMP/repo" rev-parse HEAD)" = "$prior" ] || \
        fail "denied commit still on the branch; HEAD != $prior"
    [ ! -e "$TEST_TMP/repo/.github/workflows/ci.yml" ] || \
        fail "denied file still present in the worktree"
}

# #1376: load_terminal_status_def must skip loading only when ALL three symbols
# (BATCH_TERMINAL_STATUSES, is_terminal_status, batch_terminal_statuses_json)
# already exist. A partial load (array + is_terminal_status only) used to be
# treated as fully loaded, leaving batch_terminal_statuses_json undefined.
@test "load_terminal_status_def defines batch_terminal_statuses_json on a partial load" {
    run bash -c '
        source "$1"
        BATCH_ORCHESTRATOR_SCRIPT_PATH="$2"
        TEST_TMP="$3"
        BATCH_TERMINAL_STATUSES=(completed)
        is_terminal_status() { :; }
        ! declare -F batch_terminal_statuses_json >/dev/null 2>&1 || exit 10
        load_terminal_status_def
        declare -F batch_terminal_statuses_json >/dev/null 2>&1
    ' _ "$BATS_TEST_DIRNAME/helpers/test-helper.bash" \
        "$BATCH_ORCHESTRATOR_SCRIPT_PATH" "$TEST_TMP"
    [ "$status" -eq 0 ] || fail "partial load left batch_terminal_statuses_json undefined (status=$status): $output"
}
