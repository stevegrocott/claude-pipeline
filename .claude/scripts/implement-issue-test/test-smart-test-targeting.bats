#!/usr/bin/env bats
#
# test-smart-test-targeting.bats
# Tests for detect_change_scope() and smart test targeting in run_test_loop()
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

# _step1_command <prompt_file>
# Prints the command line under the exact em-dash header "STEP 1 — TEST EXECUTION"
# / "Run the following command:" and returns 0. The header comes from the
# step1_section text in run_test_loop; if that header changes, this helper
# returns 1. Prints nothing and returns 1 for a missing header, the
# NO SUITE COMMAND variant, a missing "Run" line, an empty command line, or an
# empty/unreadable file. Builtins only; not a test.
_step1_command() {
    local file="$1" line state=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$state" in
            0) [[ "$line" == "STEP 1 — TEST EXECUTION" ]] && state=1 ;;
            1)
                [[ "$line" == "Run the following command:" ]] || return 1
                state=2
                ;;
            2)
                [[ -n "$line" ]] || return 1
                printf '%s\n' "$line"
                return 0
                ;;
        esac
    done < "$file" 2>/dev/null
    return 1
}

# =============================================================================
# detect_change_scope() FUNCTION EXISTS
# =============================================================================

@test "detect_change_scope function is defined" {
    [ "$(type -t detect_change_scope)" = "function" ]
}

# =============================================================================
# detect_change_scope() RETURNS CORRECT SCOPE
# =============================================================================

@test "detect_change_scope returns 'typescript' for .ts files only" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts
    echo "export const x = 1;" > app.ts
    git add app.ts
    git commit -q -m "add ts"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "detect_change_scope returns 'typescript' for .tsx files only" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-tsx
    echo "export default () => <div/>;" > comp.tsx
    git add comp.tsx
    git commit -q -m "add tsx"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "#1448: detect_change_scope returns 'typescript' for a lone server.mts" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-1448-mts
    echo "export const x = 1;" > server.mts
    git add server.mts
    git commit -q -m "add mts"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "#1448: detect_change_scope returns 'typescript' for a lone a.test.cts" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-1448-test-cts
    echo "test('x', () => {});" > a.test.cts
    git add a.test.cts
    git commit -q -m "add test cts"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "detect_change_scope returns 'bash' for .sh files only" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-sh
    echo "#!/bin/bash" > script.sh
    git add script.sh
    git commit -q -m "add sh"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .bats files only" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-bats
    echo "@test 'hello' { true; }" > test.bats
    git add test.bats
    git commit -q -m "add bats"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'config' for markdown-only changes" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-md
    echo "# Updated" > CHANGELOG.md
    git add CHANGELOG.md
    git commit -q -m "add md"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "config" ]
}

@test "detect_change_scope returns 'config' for json-only changes" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-json
    echo '{"key":"value"}' > config.json
    git add config.json
    git commit -q -m "add json"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "config" ]
}

@test "detect_change_scope returns 'config' for yaml-only changes" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-yaml
    echo "key: value" > config.yaml
    git add config.yaml
    git commit -q -m "add yaml"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "config" ]
}

@test "detect_change_scope returns 'mixed' for ts + sh files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-mixed
    echo "export const x = 1;" > app.ts
    echo "#!/bin/bash" > script.sh
    git add app.ts script.sh
    git commit -q -m "add both"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "mixed" ]
}

@test "detect_change_scope returns 'typescript' for ts + config files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-config
    echo "export const x = 1;" > app.ts
    echo "# notes" > NOTES.md
    git add app.ts NOTES.md
    git commit -q -m "add ts and md"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "detect_change_scope returns 'bash' for sh + config files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-sh-config
    echo "#!/bin/bash" > deploy.sh
    echo "# notes" > NOTES.md
    git add deploy.sh NOTES.md
    git commit -q -m "add sh and md"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'typescript' for .js files (treated as testable code)" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-js
    echo "module.exports = {};" > util.js
    git add util.js
    git commit -q -m "add js"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "detect_change_scope returns 'unknown-code' for unknown code extensions like .css" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-css
    echo "body { color: red; }" > style.css
    git add style.css
    git commit -q -m "add css"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "unknown-code" ]
}

@test "detect_change_scope returns 'unknown-code' for .sql files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-sql
    echo "SELECT 1;" > query.sql
    git add query.sql
    git commit -q -m "add sql"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "unknown-code" ]
}

@test "detect_change_scope returns 'unknown-code' for extensionless files like Makefile" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-makefile
    echo "all: build" > Makefile
    git add Makefile
    git commit -q -m "add Makefile"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "unknown-code" ]
}

@test "detect_change_scope returns 'unknown-code' for extensionless files like Dockerfile" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-dockerfile
    echo "FROM node:18" > Dockerfile
    git add Dockerfile
    git commit -q -m "add Dockerfile"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "unknown-code" ]
}

@test "detect_change_scope returns 'config' when no files changed" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-empty
    # No changes from main

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "config" ]
}

# =============================================================================
# detect_change_scope() .claude/scripts/ ROUTING
# These tests verify fix for: .claude/scripts/*.sh and *.bats files must route
# to has_bash=true, not be silently skipped as "pipeline files".
# =============================================================================

@test "detect_change_scope returns 'bash' for .claude/scripts/*.sh" {
	cd "$TEST_TMP/repo"
	git checkout -q -b feature-claude-scripts-sh
	mkdir -p .claude/scripts
	printf '#!/usr/bin/env bash\n' > .claude/scripts/my-script.sh
	git add .claude/scripts/my-script.sh
	git commit -q -m "add .claude/scripts script"

	local scope
	scope=$(detect_change_scope "." "main")
	[ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .claude/scripts/ subdirectory .sh" {
	cd "$TEST_TMP/repo"
	git checkout -q -b feature-claude-scripts-subdir-sh
	mkdir -p .claude/scripts/implement-issue-test
	printf '#!/usr/bin/env bash\n' \
		> .claude/scripts/implement-issue-test/helper.sh
	git add .claude/scripts/implement-issue-test/helper.sh
	git commit -q -m "add nested .claude/scripts script"

	local scope
	scope=$(detect_change_scope "." "main")
	[ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .claude/scripts/*.bats" {
	cd "$TEST_TMP/repo"
	git checkout -q -b feature-claude-scripts-bats
	mkdir -p .claude/scripts/implement-issue-test
	printf "@test 'hello' { true; }\n" \
		> .claude/scripts/implement-issue-test/test-foo.bats
	git add .claude/scripts/implement-issue-test/test-foo.bats
	git commit -q -m "add .claude/scripts bats"

	local scope
	scope=$(detect_change_scope "." "main")
	[ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .claude/hooks/*.sh files" {
	cd "$TEST_TMP/repo"
	git checkout -q -b feature-claude-hooks-sh
	mkdir -p .claude/hooks
	printf '#!/usr/bin/env bash\n' > .claude/hooks/pre-commit.sh
	git add .claude/hooks/pre-commit.sh
	git commit -q -m "add .claude/hooks script"

	local scope
	scope=$(detect_change_scope "." "main")
	[ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .claude/config/*.sh files" {
	cd "$TEST_TMP/repo"
	git checkout -q -b feature-claude-config-sh
	mkdir -p .claude/config
	printf '#!/usr/bin/env bash\n' > .claude/config/setup.sh
	git add .claude/config/setup.sh
	git commit -q -m "add .claude/config script"

	local scope
	scope=$(detect_change_scope "." "main")
	[ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .claude/hooks/hook.sh" {
	cd "$TEST_TMP/repo"
	git checkout -q -b feature-claude-hooks-hook-sh
	mkdir -p .claude/hooks
	printf '#!/usr/bin/env bash\n' > .claude/hooks/hook.sh
	git add .claude/hooks/hook.sh
	git commit -q -m "add .claude/hooks/hook.sh"

	local scope
	scope=$(detect_change_scope "." "main")
	[ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .claude/config/platform.sh" {
	cd "$TEST_TMP/repo"
	git checkout -q -b feature-claude-config-platform-sh
	mkdir -p .claude/config
	printf '#!/usr/bin/env bash\n' > .claude/config/platform.sh
	git add .claude/config/platform.sh
	git commit -q -m "add .claude/config/platform.sh"

	local scope
	scope=$(detect_change_scope "." "main")
	[ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .claude/scripts/platform/*.sh" {
	cd "$TEST_TMP/repo"
	git checkout -q -b feature-claude-platform-sh
	mkdir -p .claude/scripts/platform
	printf '#!/usr/bin/env bash\n' > .claude/scripts/platform/foo.sh
	git add .claude/scripts/platform/foo.sh
	git commit -q -m "add .claude/scripts/platform script"

	local scope
	scope=$(detect_change_scope "." "main")
	[ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .claude/scripts/implement-issue-test/*.bats" {
	cd "$TEST_TMP/repo"
	git checkout -q -b feature-claude-iit-foo-bats
	mkdir -p .claude/scripts/implement-issue-test
	printf "@test 'hello' { true; }\n" \
		> .claude/scripts/implement-issue-test/foo.bats
	git add .claude/scripts/implement-issue-test/foo.bats
	git commit -q -m "add .claude/scripts/implement-issue-test bats"

	local scope
	scope=$(detect_change_scope "." "main")
	[ "$scope" = "bash" ]
}

# =============================================================================
# run_test_loop() SMART ROUTING - STRUCTURE TESTS
# =============================================================================

@test "run_test_loop calls detect_change_scope" {
    local func_def
    func_def=$(declare -f run_test_loop)

    [[ "$func_def" == *"detect_change_scope"* ]]
}

@test "run_test_loop skips tests for config-only scope" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-config-skip
    echo "# Updated readme" > NOTES.md
    git add NOTES.md
    git commit -q -m "config only"

    # Mock comment_issue
    comment_issue() { :; }
    export -f comment_issue

    # Mock run_stage - should NOT be called for config scope
    local stage_call_file="$TEST_TMP/stage_calls"
    echo "0" > "$stage_call_file"
    export stage_call_file

    run_stage() {
        local count
        count=$(cat "$stage_call_file")
        echo "$((count + 1))" > "$stage_call_file"
        echo '{"status":"success","result":"passed","summary":"Tests passed"}'
    }
    export -f run_stage

    run_test_loop "$TEST_TMP/repo" "feature-config-skip" ""

    local calls
    calls=$(cat "$stage_call_file")
    [ "$calls" -eq 0 ]
}

@test "run_test_loop uses jest --findRelatedTests when no test files changed" {
    local func_def
    func_def=$(declare -f run_test_loop)

    # Pin the command string itself, not just the flag's presence
    [[ "$func_def" == *'jest_command="npx jest --passWithNoTests --findRelatedTests $related_src"'* ]]
}

@test "run_test_loop references bats for bash scope" {
    local func_def
    func_def=$(declare -f run_test_loop)

    [[ "$func_def" == *"bats"* ]] || [[ "$func_def" == *"BATS"* ]] || [[ "$func_def" == *".bats"* ]]
}

# =============================================================================
# EXPLICIT CHANGED-FILE TEST EXECUTION
# =============================================================================

@test "run_test_loop computes explicit changed test files via git diff" {
    local func_def
    func_def=$(declare -f run_test_loop)

    # Must grep for test/spec file patterns in changed files
    [[ "$func_def" == *'\.test\.'* ]]
    [[ "$func_def" == *'\.spec\.'* ]]
}

@test "run_test_loop excludes .integration.test files from explicit list" {
    local func_def
    func_def=$(declare -f run_test_loop)

    # Must filter out integration test files
    [[ "$func_def" == *'integration'* ]]
}

@test "run_test_loop passes explicit test files to jest when test files changed" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-testfiles

    # Add an implementation file and a test file that exercises it
    echo "export const add = (a, b) => a + b;" > math.ts
    echo "import { add } from './math';
test('adds', () => expect(add(2, 3)).toBe(5));" > math.test.ts
    git add math.ts math.test.ts
    git commit -q -m "add ts with test"

    # Track the test command passed to run_stage
    local prompt_file="$TEST_TMP/test_prompt"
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

    run_test_loop "$TEST_TMP/repo" "feature-ts-testfiles" "" "typescript"

    # The prompt should contain the test file directly
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"math.test.ts"* ]]
}

@test "run_test_loop runs jest on a lone foo.test.mjs instead of NO SUITE COMMAND" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-mjs-only

    echo "test('mjs', () => {});" > foo.test.mjs
    git add foo.test.mjs
    git commit -q -m "add mjs test only"

    local prompt_file="$TEST_TMP/mjs_prompt"
    export prompt_file

    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"OK"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-mjs-only" "" "typescript"

    local captured jest_line
    captured=$(< "$prompt_file")
    jest_line=$(echo "$captured" | grep "npx jest" || true)
    [[ "$jest_line" == *"foo.test.mjs"* ]]
    [[ "$captured" != *"NO SUITE COMMAND"* ]]
}

@test "run_test_loop uses findRelatedTests when only impl files changed" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-no-testfiles

    # Only add an implementation file (no test files)
    echo "export const sub = (a, b) => a - b;" > utils.ts
    git add utils.ts
    git commit -q -m "add ts without test"

    # Track the test command passed to run_stage
    local prompt_file="$TEST_TMP/fallback_prompt"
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

    run_test_loop "$TEST_TMP/repo" "feature-ts-no-testfiles" "" "typescript"

    # AC1: related-tests targeting on the changed source, not --changedSince
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"--findRelatedTests utils.ts"* ]]
    [[ "$captured" != *"changedSince"* ]]
}

@test "run_test_loop falls back to --changedSince and warns when BASE_BRANCH is unresolvable" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-bad-base

    echo "export const mul = (a, b) => a * b;" > mul.ts
    git add mul.ts
    git commit -q -m "add ts"

    # A ref that does not exist makes `git diff <ref>...HEAD` fail (not time
    # out), so the changed-file list is unknown rather than empty.
    export BASE_BRANCH="no-such-ref-1420"

    local prompt_file="$TEST_TMP/bad_base_prompt"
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

    # Exit status is not under test here; the prompt and log are.
    run_test_loop "$TEST_TMP/repo" "feature-ts-bad-base" "" "typescript" || true

    local step1_cmd
    step1_cmd=$(_step1_command "$prompt_file") || fail "no STEP 1 command in prompt"
    [[ "$step1_cmd" == "cd $TEST_TMP/repo && npx jest --passWithNoTests --changedSince=no-such-ref-1420" ]] || {
        echo "unexpected STEP 1 command: $step1_cmd" >&2
        return 1
    }
    expect_ok "a warning naming the git diff failure must be logged" \
        grep -qiE "WARN.*git diff (failed|error)" "$LOG_FILE"
    # git's own stderr must be on that same single warning line
    expect_ok "the git diff failed warning must carry git's stderr on one line" \
        grep -qiE "WARN.*git diff failed.*unknown revision.*--changedSince fallback" "$LOG_FILE"
}

# _run_rerun_scenario <label> <shim_case_arms>
# Shared setup for the related-tests diff tests. Commits a lone mod.ts on a new
# branch, puts a git shim first on PATH and runs run_test_loop with a stubbed
# run_stage. The shim counts `BASE...HEAD --name-only` calls: call 1 is the
# changed-test detection, call 2 the related-tests diff, call 3 the stderr
# rerun. <shim_case_arms> is the body of a `case $n in ... esac` over that
# call number (e.g. `2) exit 128 ;;`); pass "" for no failing arm, so every
# call passes through to real git. Sets RERUN_CALLS (call-count file) and
# RERUN_PROMPT (captured test-stage prompt). Not a test.
#
# Side effects on the caller's shell, none of which are restored:
#   exported env vars:  PATH (shim dir prepended), BASE_BRANCH,
#                       TEST_LOOP_GIT_TIMEOUT, prompt_file
#   exported functions: run_stage, comment_issue (stubs)
# It also leaves the shell in $TEST_TMP/repo. The tests rely on per-test bats
# isolation (each @test runs in its own process) to undo these.
_run_rerun_scenario() {
    local label="$1" arms="$2"

    cd "$TEST_TMP/repo"
    git checkout -q -b "feature-ts-$label"
    echo "export const mod = (a, b) => a % b;" > mod.ts
    git add mod.ts
    git commit -q -m "add ts"

    local real_git
    real_git=$(command -v git)
    local shim_dir="$TEST_TMP/$label-bin"
    RERUN_CALLS="$TEST_TMP/$label-calls"
    RERUN_PROMPT="$TEST_TMP/${label}_prompt"
    mkdir -p "$shim_dir"

    cat > "$shim_dir/git" <<SHIM
#!/bin/bash
args=" \$* "
if [[ "\$args" == *" diff "* && "\$args" == *"...HEAD"* && "\$args" == *" --name-only "* ]]; then
    echo x >> "$RERUN_CALLS"
    n=\$(( \$(wc -l < "$RERUN_CALLS") ))
    case \$n in
$arms
    esac
fi
exec "$real_git" "\$@"
SHIM
    chmod +x "$shim_dir/git"

    local prompt_file="$RERUN_PROMPT"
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

    export BASE_BRANCH="main"
    export TEST_LOOP_GIT_TIMEOUT=2
    export PATH="$shim_dir:$PATH"

    # Exit status is not under test here; the prompt and log are.
    run_test_loop "$TEST_TMP/repo" "feature-ts-$label" "" "typescript" || true
}

@test "run_test_loop names a timed-out stderr rerun in the git diff failed warning and falls back to --changedSince" {
    # Call 2 fails with 128; call 3 (the rerun) hangs until `timeout` kills it.
    _run_rerun_scenario rerun-timeout '        2) echo "fatal: simulated failure" >&2; exit 128 ;;
        3) exec sleep 5 ;;'

    # The shim must have seen all three diffs; otherwise the rerun never
    # happened and the assertions below would not be about the rerun.
    local diff_call_count
    diff_call_count=$(wc -l < "$RERUN_CALLS" 2>/dev/null || echo 0)
    (( diff_call_count >= 3 )) || {
        echo "expected at least 3 --name-only diff calls, saw $diff_call_count" >&2
        return 1
    }

    local step1_cmd
    step1_cmd=$(_step1_command "$RERUN_PROMPT") || fail "no STEP 1 command in prompt"
    [[ "$step1_cmd" == "cd $TEST_TMP/repo && npx jest --passWithNoTests --changedSince=main" ]] || {
        echo "unexpected STEP 1 command: $step1_cmd" >&2
        return 1
    }
    expect_ok "the warning must say the stderr rerun timed out" \
        grep -qF "git diff failed (exit 128: stderr rerun timed out) — using --changedSince fallback" "$LOG_FILE"
}

@test "run_test_loop names a successful stderr rerun in the git diff failed warning and falls back to --changedSince" {
    # Call 2 fails with 128; call 3 (the rerun) passes through and exits 0.
    _run_rerun_scenario rerun-ok '        2) echo "fatal: simulated failure" >&2; exit 128 ;;'

    local diff_call_count
    diff_call_count=$(wc -l < "$RERUN_CALLS" 2>/dev/null || echo 0)
    (( diff_call_count >= 3 )) || {
        echo "expected at least 3 --name-only diff calls, saw $diff_call_count" >&2
        return 1
    }

    local step1_cmd
    step1_cmd=$(_step1_command "$RERUN_PROMPT") || fail "no STEP 1 command in prompt"
    [[ "$step1_cmd" == "cd $TEST_TMP/repo && npx jest --passWithNoTests --changedSince=main" ]] || {
        echo "unexpected STEP 1 command: $step1_cmd" >&2
        return 1
    }
    expect_ok "the warning must say the rerun succeeded and the failure was transient" \
        grep -qF "git diff failed (exit 128: rerun succeeded, failure was transient) — using --changedSince fallback" "$LOG_FILE"
}

@test "run_test_loop runs the related-tests git diff exactly once when it succeeds" {
    # No failing arm: every diff passes through to real git.
    _run_rerun_scenario rerun-none ""

    # One iteration makes three such diffs: changed-test detection (1), the
    # related-tests diff (2) and the per-iteration validation file list (3).
    # A fourth call would be the failure-path stderr rerun running on success.
    local diff_call_count
    diff_call_count=$(wc -l < "$RERUN_CALLS" 2>/dev/null || echo 0)
    (( diff_call_count == 3 )) || {
        echo "expected exactly 3 --name-only diff calls, saw $diff_call_count" >&2
        return 1
    }

    local step1_cmd
    step1_cmd=$(_step1_command "$RERUN_PROMPT") || fail "no STEP 1 command in prompt"
    [[ "$step1_cmd" == "cd $TEST_TMP/repo && npx jest --passWithNoTests --findRelatedTests mod.ts" ]] || {
        echo "unexpected STEP 1 command: $step1_cmd" >&2
        return 1
    }
    expect_ok "no git diff warning on the success path" \
        bash -c '! grep -qi "git diff \(failed\|timed out\)" "$1"' _ "$LOG_FILE"
}

@test "run_test_loop leaves no related-diff-err file in TMPDIR when SIGTERMed during the related-tests git diff" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-sigterm

    echo "export const div = (a, b) => a / b;" > div.ts
    git add div.ts
    git commit -q -m "add ts"

    local real_git
    real_git=$(command -v git)
    local shim_dir="$TEST_TMP/sigterm-bin"
    local private_tmp="$TEST_TMP/sigterm-tmp"
    local reached="$TEST_TMP/related-diff-reached"
    mkdir -p "$shim_dir" "$private_tmp"

    # git shim: the related-tests diff (BASE...HEAD --name-only) announces
    # itself and then hangs, so SIGTERM lands while that diff is in flight.
    # Every other git invocation passes through to the real git.
    cat > "$shim_dir/git" <<SHIM
#!/bin/bash
args=" \$* "
if [[ "\$args" == *" diff "* && "\$args" == *"...HEAD"* && "\$args" == *" --name-only "* ]]; then
    # The first such call is the changed-test-file detection; the second is
    # the related-tests diff under test.
    echo x >> "$TEST_TMP/diff-calls"
    if (( \$(wc -l < "$TEST_TMP/diff-calls") >= 2 )); then
        echo \$\$ > "$reached"
        exec sleep 30
    fi
fi
exec "$real_git" "\$@"
SHIM
    chmod +x "$shim_dir/git"

    run_stage() { echo '{"result":"passed","summary":"ok","validation_result":"passed","validation_summary":"ok"}'; }
    export -f run_stage
    comment_issue() { :; }
    export -f comment_issue

    (
        export PATH="$shim_dir:$PATH"
        export TMPDIR="$private_tmp"
        run_test_loop "$TEST_TMP/repo" "feature-ts-sigterm" "" "typescript" \
            >/dev/null 2>&1
    ) &
    local loop_pid=$!

    local i
    for (( i = 0; i < 100; i++ )); do
        [[ -e "$reached" ]] && break
        sleep 0.1
    done
    [[ -e "$reached" ]] || {
        kill -KILL "$loop_pid" 2>/dev/null || true
        echo "related-tests git diff was never reached" >&2
        return 1
    }

    kill -TERM "$loop_pid" 2>/dev/null || true
    # A shell defers or ignores TERM while its foreground child runs, so give
    # it a moment to die, then force it: the assertion is about what the loop
    # leaves behind when it is cut off mid-diff, not about how it exits.
    for (( i = 0; i < 10; i++ )); do
        kill -0 "$loop_pid" 2>/dev/null || break
        sleep 0.1
    done
    kill -KILL "$loop_pid" 2>/dev/null || true
    kill "$(< "$reached")" 2>/dev/null || true
    wait "$loop_pid" 2>/dev/null || true

    # The stand-in must have seen both diffs (changed-test detection, then the
    # related-tests diff); otherwise a skipped related diff would leave no
    # temp file and pass this test vacuously.
    local diff_call_count
    diff_call_count=$(wc -l < "$TEST_TMP/diff-calls" 2>/dev/null || echo 0)
    (( diff_call_count == 2 )) || {
        echo "expected 2 --name-only diff calls, saw $diff_call_count" >&2
        return 1
    }

    local leaked
    leaked=$(find "$private_tmp" -name 'related-diff-err.*' 2>/dev/null)
    [[ -z "$leaked" ]] || {
        echo "stderr temp file leaked: $leaked" >&2
        return 1
    }
}

@test "run_test_loop excludes integration test files from explicit jest list" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-integration

    # Add an integration test file and a regular test file
    echo "test('int', () => {});" > auth.integration.test.ts
    echo "test('unit', () => {});" > auth.test.ts
    git add auth.integration.test.ts auth.test.ts
    git commit -q -m "add tests with integration"

    local prompt_file="$TEST_TMP/integration_prompt"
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

    run_test_loop "$TEST_TMP/repo" "feature-ts-integration" "" "typescript"

    local captured
    captured=$(< "$prompt_file")
    # Should contain the regular test file
    [[ "$captured" == *"auth.test.ts"* ]]
    # The jest command line (npx jest) should NOT contain the integration test file
    # (the CHANGED FILES section may list it for validation, but jest must not run it)
    local jest_line
    jest_line=$(echo "$captured" | grep "npx jest" || true)
    [[ "$jest_line" != *"integration.test.ts"* ]]
}

@test "run_test_loop runs no Jest when only integration test files changed" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-only-integration

    # Add ONLY an integration test file (no regular test files)
    echo "test('int', () => {});" > db.integration.test.ts
    echo "export const connect = () => {};" > db.ts
    git add db.integration.test.ts db.ts
    git commit -q -m "add only integration test"

    local prompt_file="$TEST_TMP/only_integration_prompt"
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

    run_test_loop "$TEST_TMP/repo" "feature-ts-only-integration" "" "typescript"

    # Hard assertions (expect_*) — a bare [[ ]] here is inert: bats takes the
    # test status from the LAST command only, and under bash 3.2 a failing
    # [[ ]] mid-body is swallowed entirely. Both of these must bite.
    #
    # The integration test file must appear NOWHERE in the prompt: not in the
    # jest command (it is excluded from the run) and not in the CHANGED FILES
    # validation scope either, since asking the validator to assess coverage
    # for a file that was never executed is incoherent.
    expect_not_ok "prompt must not mention the integration test file" \
        grep -qF "integration.test.ts" "$prompt_file"
    # No non-integration test or source files exist, so no Jest command
    expect_not_ok "prompt must not carry a changedSince fallback" \
        grep -qF "changedSince" "$prompt_file"
}

@test "run_test_loop runs no Jest when only a .yaml and a .json file changed" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-yaml-json-only

    # Non-code files only: neither may reach the Jest command or the
    # CHANGED FILES validation scope.
    echo "key: value" > settings.yaml
    echo '{"key":"value"}' > settings.json
    git add settings.yaml settings.json
    git commit -q -m "add yaml and json"

    local prompt_file="$TEST_TMP/yaml_json_prompt"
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

    run_test_loop "$TEST_TMP/repo" "feature-ts-yaml-json-only" "" "typescript"

    expect_ok "test-iter prompt must have been captured" test -f "$prompt_file"
    expect_not_ok "prompt must not run Jest" grep -qF "npx jest" "$prompt_file"
    expect_not_ok "prompt must not mention settings.yaml" grep -qF "settings.yaml" "$prompt_file"
    expect_not_ok "prompt must not mention settings.json" grep -qF "settings.json" "$prompt_file"
    expect_ok "prompt must be the no-suite STEP 1" \
        grep -qF "STEP 1 — TEST EXECUTION: NO SUITE COMMAND" "$prompt_file"
    expect_ok "prompt must give the Jest-skip reason" \
        grep -qF "so Jest is skipped" "$prompt_file"
}

@test "run_test_loop handles mixed scope with explicit test files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-mixed-testfiles

    # Add a TS implementation file, a test file that exercises it, and a
    # bash script
    echo "export const add = (a, b) => a + b;" > math.ts
    echo "import { add } from './math';
test('adds', () => expect(add(2, 3)).toBe(5));" > math.test.ts
    echo "#!/bin/bash" > deploy.sh
    git add math.ts math.test.ts deploy.sh
    git commit -q -m "add mixed with test"

    local prompt_file="$TEST_TMP/mixed_prompt"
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

    run_test_loop "$TEST_TMP/repo" "feature-mixed-testfiles" "" "mixed"

    # Should contain the explicit test file and bats
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"math.test.ts"* ]]
}

# =============================================================================
# docs stage: conditional on detect_change_scope()
# =============================================================================

@test "docs stage is skipped for bash scope — run_stage not called" {
    # Behavioral integration test: when branch_scope is 'bash', the docs stage
    # must be skipped. We verify this by checking that should_run_docs_stage
    # returns 1 (skip) for 'bash', and that the orchestrator docs block guards
    # on its result (not an inverted condition). An inverted guard would call
    # run_stage for 'bash' — confirmed absent by mocking run_stage and checking.

    # Verify should_run_docs_stage correctly returns 1 (skip) for bash
    run should_run_docs_stage "bash"
    [ "$status" -eq 1 ]

    # Verify the guard in main() uses should_run_docs_stage (not inlined logic)
    local main_def
    main_def=$(declare -f main)
    [[ "$main_def" == *"should_run_docs_stage"* ]]

    # Verify the condition is a negation (skip when it returns non-zero)
    # "! should_run_docs_stage" means: if should_run_docs_stage returns 1, skip
    [[ "$main_def" == *"! should_run_docs_stage"* ]]
}

# =============================================================================
# should_run_docs_stage() BEHAVIORAL TESTS
# These test the actual decision function, not string patterns in main().
# A negated condition in main() would still be caught by these tests.
# =============================================================================

@test "should_run_docs_stage returns 0 (run) for typescript scope" {
    run should_run_docs_stage "typescript"
    [ "$status" -eq 0 ]
}

@test "should_run_docs_stage returns 0 (run) for mixed scope" {
    run should_run_docs_stage "mixed"
    [ "$status" -eq 0 ]
}

@test "should_run_docs_stage returns 1 (skip) for bash scope" {
    run should_run_docs_stage "bash"
    [ "$status" -eq 1 ]
}

@test "should_run_docs_stage returns 1 (skip) for config scope" {
    run should_run_docs_stage "config"
    [ "$status" -eq 1 ]
}

@test "should_run_docs_stage returns 0 (run) for unknown scope (safe default)" {
    run should_run_docs_stage "unknown"
    [ "$status" -eq 0 ]
}

# =============================================================================
# PRE-EXISTING FAILURE FILTERING — Task 2 (#20)
# =============================================================================

@test "run_test_loop uses pr_failures variable for pre-existing failure filtering" {
    local func_def
    func_def=$(declare -f run_test_loop)

    # Must declare pr_failures (assignment, not just a mention in a comment)
    [[ "$func_def" == *'pr_failures='* ]]
    # Must use pr_failures for the failure count check
    [[ "$func_def" == *'pr_failures'*'jq'*'length'* ]]
}

@test "run_test_loop logs informational message when skipping pre-existing failures" {
    local func_def
    func_def=$(declare -f run_test_loop)

    # Must log a message specifically about skipping pre-existing failures
    # using the log function (not just in a comment or echo)
    [[ "$func_def" == *'log'*'pre-existing failure'* ]]
    # Must also log when all failures are pre-existing
    [[ "$func_def" == *'All test failures are pre-existing'* ]]
}

@test "fix-agent not dispatched when all failures are pre-existing in fallback mode" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-fallback-preexisting

    # Only add an implementation file (no test files → fallback --changedSince mode)
    echo "export const foo = () => {};" > src.ts
    git add src.ts
    git commit -q -m "impl without tests"

    local fix_called="$TEST_TMP/fix_preexist_called"
    echo "false" > "$fix_called"
    export fix_called

    local test_loop_reached="$TEST_TMP/test_loop_reached"
    echo "false" > "$test_loop_reached"
    export test_loop_reached

    run_stage() {
        local stage_name="$1"
        case "$stage_name" in
            test-iter-*)
                echo "true" > "$test_loop_reached"
                echo '{"result":"failed","failures":[{"test":"PreExisting.test","message":"pre-existing failure"}],"summary":"1 pre-existing failure","validation_result":"skipped"}'
                ;;
            fix-tests-*)
                echo "true" > "$fix_called"
                echo '{"status":"success","summary":"Fixed"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-fallback-preexisting" "" "typescript"
    local exit_status=$?

    # Verify the test loop stage was actually reached
    [ "$(cat "$test_loop_reached")" = "true" ] || fail "run_stage test-iter was never called"
    # Verify run_test_loop exited successfully (pre-existing failures don't block)
    [ "$exit_status" -eq 0 ] || fail "run_test_loop should exit 0 when all failures are pre-existing"
    # Verify fix-agent was NOT dispatched
    [ "$(cat "$fix_called")" = "false" ] || fail "Fix-agent should not be dispatched for pre-existing failures in fallback mode"
}

@test "fix-agent dispatched when failures are from PR-changed test files in explicit mode" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-pr-test-failures

    # Add a test file (so explicit mode is used)
    echo "test('fails', () => { throw new Error('PR introduced failure'); });" > failing.test.ts
    git add failing.test.ts
    git commit -q -m "add failing PR test"

    local fix_called="$TEST_TMP/fix_explicit_called"
    echo "false" > "$fix_called"
    export fix_called

    local call_count_file="$TEST_TMP/test_loop_count"
    echo "0" > "$call_count_file"
    export call_count_file

    run_stage() {
        local stage_name="$1"
        case "$stage_name" in
            test-iter-*)
                local count
                count=$(cat "$call_count_file")
                count=$((count + 1))
                echo "$count" > "$call_count_file"
                if (( count <= 1 )); then
                    echo '{"status":"success","output":{"result":"failed","failures":[{"test":"failing.test","message":"PR introduced failure"}],"summary":"1 PR failure","validation_result":"skipped"}}'
                else
                    echo '{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"Validated"}}'
                fi
                ;;
            fix-tests-*)
                echo "true" > "$fix_called"
                echo '{"status":"success","summary":"Fixed"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-pr-test-failures" "" "typescript"
    local exit_status=$?

    # Verify run_test_loop completed successfully
    [ "$exit_status" -eq 0 ] || fail "run_test_loop should exit 0 after fix-agent resolves failures"
    # Verify fix-agent WAS dispatched for PR-changed test file failures
    [ "$(cat "$fix_called")" = "true" ] || fail "Fix-agent should be dispatched for PR-changed test file failures"
    # Verify test loop ran more than once (first fail, then pass after fix)
    local final_count
    final_count=$(cat "$call_count_file")
    [ "$final_count" -ge 2 ] || fail "Test loop should have iterated at least twice (fail then pass)"
}

@test "run_test_loop exits gracefully when fallback mode returns failed with empty failures array" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-empty-failures

    # Only impl file → fallback mode
    echo "export const bar = () => {};" > lib.ts
    git add lib.ts
    git commit -q -m "impl only"

    local fix_called="$TEST_TMP/fix_empty_failures"
    echo "false" > "$fix_called"
    export fix_called

    run_stage() {
        local stage_name="$1"
        case "$stage_name" in
            test-iter-*)
                # Failed result but with empty failures array
                echo '{"result":"failed","failures":[],"summary":"0 failures","validation_result":"skipped"}'
                ;;
            fix-tests-*)
                echo "true" > "$fix_called"
                echo '{"status":"success","summary":"Fixed"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-empty-failures" "" "typescript"
    local exit_status=$?

    # Should exit gracefully — zero failures means nothing to fix
    [ "$exit_status" -eq 0 ] || fail "run_test_loop should exit 0 when failures array is empty"
    # Fix-agent should NOT be dispatched for empty failures
    [ "$(cat "$fix_called")" = "false" ] || fail "Fix-agent should not be dispatched when failures array is empty"
}

# =============================================================================
# _matches_frontend_pattern() TESTS
# =============================================================================

@test "_matches_frontend_pattern function is defined" {
    [ "$(type -t _matches_frontend_pattern)" = "function" ]
}

@test "_matches_frontend_pattern matches configured patterns" {
    export FRONTEND_PATH_PATTERNS="web/src/components/*|web/src/pages/*|web/e2e/*"

    run _matches_frontend_pattern "web/src/components/Button.tsx"
    [ "$status" -eq 0 ]

    run _matches_frontend_pattern "web/src/pages/Home.tsx"
    [ "$status" -eq 0 ]

    run _matches_frontend_pattern "web/e2e/login.spec.ts"
    [ "$status" -eq 0 ]
}

@test "_matches_frontend_pattern rejects non-matching paths" {
    export FRONTEND_PATH_PATTERNS="web/src/components/*|web/src/pages/*"

    run _matches_frontend_pattern "src/api/routes/users.ts"
    [ "$status" -eq 1 ]

    run _matches_frontend_pattern "server/index.ts"
    [ "$status" -eq 1 ]
}

@test "_matches_frontend_pattern returns 1 when FRONTEND_PATH_PATTERNS is empty" {
    export FRONTEND_PATH_PATTERNS=""

    run _matches_frontend_pattern "web/src/components/Button.tsx"
    [ "$status" -eq 1 ]
}

@test "_matches_frontend_pattern returns 1 when FRONTEND_PATH_PATTERNS is unset" {
    unset FRONTEND_PATH_PATTERNS

    run _matches_frontend_pattern "web/src/components/Button.tsx"
    [ "$status" -eq 1 ]
}

@test "_matches_frontend_pattern is not corrupted by matching files on disk" {
    # Regression test: the pattern loop iterates over an unquoted,
    # word-split expansion of FRONTEND_PATH_PATTERNS. Without `set -f`,
    # a glob pattern that happens to match real files in the cwd gets
    # replaced by those literal filenames before the case match runs —
    # so the loop variable is no longer the intended glob at all.
    export FRONTEND_PATH_PATTERNS="web/src/components/*"
    mkdir -p web/src/components
    touch web/src/components/Alpha.tsx

    # Beta.tsx does not exist on disk, but it still falls under the
    # web/src/components/* glob and must be reported as a match.
    run _matches_frontend_pattern "web/src/components/Beta.tsx"
    [ "$status" -eq 0 ] || fail \
        "pattern should match Beta.tsx even though only Alpha.tsx exists on disk"
}

@test "_matches_frontend_pattern restores globbing on every exit path" {
    export FRONTEND_PATH_PATTERNS="web/src/components/*"
    mkdir -p web/src/components
    touch web/src/components/Alpha.tsx

    # Call directly (not via `run`) so any leaked `set -f` would affect
    # this shell.
    _matches_frontend_pattern "web/src/components/Alpha.tsx"

    case "$-" in
        *f*) fail "set -f (noglob) leaked out of _matches_frontend_pattern" ;;
    esac

    # A non-matching call (early-return path) must restore it too.
    unset FRONTEND_PATH_PATTERNS
    _matches_frontend_pattern "web/src/components/Alpha.tsx" || true

    case "$-" in
        *f*) fail "set -f (noglob) leaked out of the empty-pattern exit path" ;;
    esac
}

# =============================================================================
# warn_if_frontend_patterns_missing() TESTS
# =============================================================================

@test "warn_if_frontend_patterns_missing function is defined" {
    [ "$(type -t warn_if_frontend_patterns_missing)" = "function" ]
}

@test "warn_if_frontend_patterns_missing warns when patterns are empty and TEST_E2E_CMD is set" {
    export FRONTEND_PATH_PATTERNS=""
    export TEST_E2E_CMD="npx playwright test"

    run warn_if_frontend_patterns_missing
    [[ "$output" == *"WARNING"* ]]
    [[ "$output" == *"TEST_E2E_CMD"* ]]
    [[ "$output" == *"FRONTEND_PATH_PATTERNS"* ]]
}

@test "warn_if_frontend_patterns_missing warns when patterns are unset and TEST_E2E_CMD is set" {
    unset FRONTEND_PATH_PATTERNS
    export TEST_E2E_CMD="npx playwright test"

    run warn_if_frontend_patterns_missing
    [[ "$output" == *"WARNING"* ]]
}

@test "warn_if_frontend_patterns_missing is silent when FRONTEND_PATH_PATTERNS is set" {
    export FRONTEND_PATH_PATTERNS="web/src/components/*"
    export TEST_E2E_CMD="npx playwright test"

    run warn_if_frontend_patterns_missing
    [ -z "$output" ]
}

@test "warn_if_frontend_patterns_missing is silent when TEST_E2E_CMD is unset" {
    export FRONTEND_PATH_PATTERNS=""
    unset TEST_E2E_CMD

    run warn_if_frontend_patterns_missing
    [ -z "$output" ]
}

@test "warn_if_frontend_patterns_missing is silent when both are unset" {
    unset FRONTEND_PATH_PATTERNS
    unset TEST_E2E_CMD

    run warn_if_frontend_patterns_missing
    [ -z "$output" ]
}

# =============================================================================
# _matches_frontend_pattern() DISK-PREFIX REGRESSION TESTS (issue #650)
#
# The existing cases above all use a "web/..." prefix that never exists on
# disk in the test sandbox, so an unquoted pattern list has nothing to
# pathname-expand and the bug stays invisible. These cases create the
# pattern's prefix directory for real (cwd is $TEST_TMP/repo, a git repo)
# so a regression to unquoted expansion is caught: bash would replace the
# pattern with literal directory entries before `case` ever sees it, and
# any nested path would silently stop matching.
# =============================================================================

@test "_matches_frontend_pattern matches a nested path when the pattern's prefix exists on disk" {
    export FRONTEND_PATH_PATTERNS="apps/frontend/*"

    mkdir -p apps/frontend/src/components apps/backend
    touch apps/frontend/components.json apps/frontend/Containerfile

    run _matches_frontend_pattern "apps/frontend/src/components/Foo.tsx"
    [ "$status" -eq 0 ] || fail \
        "nested path under an on-disk prefix should match; got status $status"
}

@test "_matches_frontend_pattern still matches a top-level path when the prefix exists on disk" {
    export FRONTEND_PATH_PATTERNS="apps/frontend/*"

    mkdir -p apps/frontend/src/components apps/backend
    touch apps/frontend/components.json apps/frontend/Containerfile

    run _matches_frontend_pattern "apps/frontend/components.json"
    [ "$status" -eq 0 ] || fail \
        "top-level path under an on-disk prefix should match; got status $status"
}

@test "_matches_frontend_pattern still rejects a non-matching path when the prefix exists on disk" {
    export FRONTEND_PATH_PATTERNS="apps/frontend/*"

    mkdir -p apps/frontend/src/components apps/backend/src/routes
    touch apps/frontend/components.json apps/frontend/Containerfile

    run _matches_frontend_pattern "apps/backend/src/routes/crops.ts"
    [ "$status" -eq 1 ] || fail \
        "non-matching path should still be rejected; got status $status"
}

@test "_matches_frontend_pattern restores pathname expansion after a match" {
    export FRONTEND_PATH_PATTERNS="apps/frontend/*"

    mkdir -p apps/frontend/src/components
    touch apps/frontend/components.json apps/frontend/Containerfile

    # Not wrapped in `run`: a direct non-zero return would fail the test
    # body itself, and only the post-call shell option state (`$-`) is
    # under test here — the match outcome is covered separately above.
    _matches_frontend_pattern "apps/frontend/src/components/Foo.tsx" || true

    [[ "$-" != *f* ]] || fail \
        "globbing (set -f) should be restored after a matching call"
}

@test "_matches_frontend_pattern restores pathname expansion after a non-match" {
    export FRONTEND_PATH_PATTERNS="apps/frontend/*"

    mkdir -p apps/frontend/src/components apps/backend
    touch apps/frontend/components.json apps/frontend/Containerfile

    # Not wrapped in `run`: a direct non-zero return would fail the test
    # body itself, and only the post-call shell option state (`$-`) is
    # under test here — the reject outcome is covered separately above.
    _matches_frontend_pattern "apps/backend/index.ts" || true

    [[ "$-" != *f* ]] || fail \
        "globbing (set -f) should be restored after a non-matching call"
}

# =============================================================================
# detect_change_scope() FRONTEND SCOPE TESTS
# =============================================================================

@test "detect_change_scope returns 'frontend' for CSS-only changes with frontend patterns" {
    export FRONTEND_PATH_PATTERNS="web/src/components/*|web/src/*.css"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-css-frontend
    mkdir -p web/src
    echo "body { color: red; }" > web/src/style.css
    git add web/src/style.css
    git commit -q -m "add css in frontend path"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "frontend" ]
}

@test "detect_change_scope returns 'ts-frontend' for TSX changes matching frontend patterns" {
    export FRONTEND_PATH_PATTERNS="web/src/components/*|web/src/pages/*"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-tsx-frontend
    mkdir -p web/src/components
    echo "export default () => <div/>;" > web/src/components/Button.tsx
    git add web/src/components/Button.tsx
    git commit -q -m "add tsx component"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "ts-frontend" ]
}

@test "detect_change_scope returns 'typescript' for TS changes when FRONTEND_PATH_PATTERNS is empty" {
    export FRONTEND_PATH_PATTERNS=""

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-no-patterns
    mkdir -p web/src/components
    echo "export default () => <div/>;" > web/src/components/Button.tsx
    git add web/src/components/Button.tsx
    git commit -q -m "add tsx without patterns"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "detect_change_scope returns 'typescript' for non-frontend TS changes" {
    export FRONTEND_PATH_PATTERNS="web/src/components/*|web/src/pages/*"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-backend
    mkdir -p src/api
    echo "export const handler = () => {};" > src/api/handler.ts
    git add src/api/handler.ts
    git commit -q -m "add backend ts"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "typescript" ]
}

@test "detect_change_scope returns 'mixed' when ts + bash even with frontend patterns" {
    export FRONTEND_PATH_PATTERNS="web/src/components/*"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-mixed-frontend
    mkdir -p web/src/components
    echo "export default () => <div/>;" > web/src/components/App.tsx
    echo "#!/bin/bash" > deploy.sh
    git add web/src/components/App.tsx deploy.sh
    git commit -q -m "add tsx and sh"

    local scope
    scope=$(detect_change_scope "." "main")
    # mixed takes precedence (ts + bash = mixed regardless of frontend)
    [ "$scope" = "mixed" ]
}

# =============================================================================
# ISSUE #659: detect_change_scope() + e2e_verify STAGE SELECTION INTEGRATION
# (AC3/AC4 of issue #650's fix, PR #656)
#
# The _matches_frontend_pattern() glob-corruption bug (fixed in #656) let an
# unquoted `for pattern in $FRONTEND_PATH_PATTERNS` expansion get
# pathname-expanded against files that already existed on disk under the
# pattern's own prefix, silently replacing the intended glob with literal
# filenames before a nested path was ever compared. That misclassified a
# nested frontend file as non-frontend, and because bash/.sh extensions are
# checked independently of the frontend match, the file fell through to
# scope=bash — which in turn made run_parallel_post_task_stages() SKIP
# e2e_verify instead of running it.
#
# This test drives both detect_change_scope() and the real
# run_parallel_post_task_stages() skip-condition logic end-to-end, using an
# on-disk prefix (mirroring the #650 regression setup) so any regression to
# unquoted glob expansion would be caught here too.
# =============================================================================

# Install spies around run_parallel_post_task_stages() so the stage-selection
# decision is observable without running any real agent, container rebuild, or
# issue comment. Every call is appended to $1 as a "kind:value" line so tests
# can assert on ORDER, not just presence.
#
# Only the stage's collaborators are stubbed — the skip/run decision logic
# under test is the real orchestrator code.
_install_e2e_stage_spies() {
    local calls_file="$1"
    : > "$calls_file"
    export E2E_SPY_CALLS="$calls_file"

    is_stage_completed()   { return 1; }
    set_stage_started()    { printf 'started:%s\n'   "$1" >> "$E2E_SPY_CALLS"; }
    set_stage_completed()  { printf 'completed:%s\n' "$1" >> "$E2E_SPY_CALLS"; }
    log()                  { printf 'log:%s\n' "$*"  >> "$E2E_SPY_CALLS"; }
    log_warn()             { printf 'log:%s\n' "$*"  >> "$E2E_SPY_CALLS"; }
    log_error()            { printf 'log:%s\n' "$*"  >> "$E2E_SPY_CALLS"; }
    comment_issue()            { :; }
    verify_on_feature_branch() { return 0; }
    rebuild_and_health_check() {
        printf '{"rebuild":"skipped","health":"skipped","elapsed_secs":0}'
    }
    # A diff that changed a spec yields the targeted command, never the
    # bare full TEST_E2E_CMD (a bare command now means "no spec changed",
    # which skips the stage).
    # Opt-in (E2E_SPY_SPEC_CHANGED=1): the diff changes an E2E spec, so
    # e2e_verify has something to run (#1331 skips it otherwise).
    if [[ "${E2E_SPY_SPEC_CHANGED:-}" == 1 ]]; then
        _diff_includes_e2e_spec_paths() { return 0; }
    fi
    if [[ "${E2E_SPY_REAL_TARGETING:-}" != 1 ]]; then
        _build_targeted_e2e_cmd()  {
            printf '%s -- tests/e2e/changed.spec.ts' "$TEST_E2E_CMD"
        }
    fi

    # Shape must match what the orchestrator parses (.output.result /
    # .output.summary); a flat object would read back as null and mask a
    # regression in the result handling.
    #
    # $2/$3/$4 (prompt/schema/agent) are captured to sidecar files rather
    # than appended to $E2E_SPY_CALLS: the prompt is multi-line, and folding
    # it into the calls file would corrupt the "one call = one line"
    # ordering assertions that key off run_stage:e2e-verify. Sidecar files
    # keep those assertions intact while still letting callers verify the
    # real args the orchestrator hands to run_stage for e2e_verify.
    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        printf '%s' "$2" > "$E2E_SPY_CALLS.prompt"
        printf '%s' "$3" > "$E2E_SPY_CALLS.schema"
        printf '%s' "$4" > "$E2E_SPY_CALLS.agent"
        printf '{"output":{"result":"passed","summary":"e2e ok"}}'
    }
}

# Read a prompt/schema/agent sidecar file written by the run_stage() spy
# above. A missing sidecar means the spy's run_stage() was never invoked at
# all (e2e_verify was skipped, or the orchestrator called run_stage with a
# different stage first) -- reading it with plain `$(< file)` would instead
# fail silently, returning an empty string that only surfaces later as a
# confusing "got ''" mismatch against the expected value. Fail here with the
# missing path and the reason, so the real cause is obvious immediately.
_read_e2e_sidecar() {
    local calls_file="$1"
    local kind="$2"
    local sidecar="$calls_file.$kind"
    local msg

    if [ ! -f "$sidecar" ]; then
        msg="missing $kind sidecar file '$sidecar' -- run_stage() was"
        msg+=" never invoked for e2e-verify (the stage likely didn't run)"
        fail "$msg"
        return 1
    fi

    cat "$sidecar"
}

# Shared assertion logic for the 'frontend' and 'ts-frontend' e2e_verify
# skip-guard test cases below. The skip guard in
# run_parallel_post_task_stages() checks
# `branch_scope != "frontend" && branch_scope != "ts-frontend"`, so both
# scopes must exercise the exact same run/ordering/schema/agent
# assertions -- only the branch name, scope, and calls file differ per
# test. Callers that need additional scope-specific assertions (e.g. the
# 'frontend' test's prompt-content checks) can read $calls_file again
# afterward via _read_e2e_sidecar().
_assert_e2e_verify_runs_for_scope() {
    local branch_name="$1"
    local scope="$2"
    local calls_file="$3"

    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    E2E_SPY_SPEC_CHANGED=1 _install_e2e_stage_spies "$calls_file"

    local exit_code=0
    run_parallel_post_task_stages \
        "$branch_name" "$scope" "minimal" "S" || exit_code=$?
    [ "$exit_code" -eq 0 ] || {
        fail "run_parallel_post_task_stages exited $exit_code, expected 0"
        return 1
    }

    # ORDERING, not mere presence: the skip path also emits
    # started:e2e_verify followed immediately by completed:e2e_verify, so
    # grepping for those alone would pass even when the stage is skipped.
    # Requiring run_stage:e2e-verify BETWEEN them is only satisfiable by
    # the real run path.
    local sequence expected run_msg
    sequence=$(tr '\n' ' ' < "$calls_file")
    expected='*started:e2e_verify*run_stage:e2e-verify*completed:e2e_verify*'
    run_msg="e2e_verify was skipped for scope '$scope', expected it to"
    run_msg+=" run. Call sequence: $sequence"
    # shellcheck disable=SC2254
    [[ "$sequence" == $expected ]] || {
        fail "$run_msg"
        return 1
    }

    # The orchestrator must hand run_stage the real e2e-validate schema and
    # the playwright-test-developer agent for this scope -- not just call
    # it with any args. A regression that swapped in the wrong
    # schema/agent (or lost them) would still satisfy the "run_stage was
    # called" assertion above, so assert the actual $3/$4 values captured
    # by the spy.
    local captured_schema captured_agent
    captured_schema=$(_read_e2e_sidecar "$calls_file" schema) || return 1
    captured_agent=$(_read_e2e_sidecar "$calls_file" agent) || return 1

    local schema_msg agent_msg
    schema_msg="expected schema implement-issue-e2e-validate.json, got"
    schema_msg+=" '$captured_schema'"
    agent_msg="expected agent playwright-test-developer, got"
    agent_msg+=" '$captured_agent'"

    [ "$captured_schema" = "implement-issue-e2e-validate.json" ] || {
        fail "$schema_msg"
        return 1
    }
    [ "$captured_agent" = "playwright-test-developer" ] || {
        fail "$agent_msg"
        return 1
    }

    # Structural skip marker: every skip branch records started:e2e_verify
    # immediately followed by completed:e2e_verify with no run_stage call
    # between them (see the skip-handling block in
    # run_parallel_post_task_stages()). Assert that adjacent pair is
    # absent instead of matching any particular log wording -- its
    # presence would mean a skip branch fired even though the ordering
    # check above passed.
    local skip_msg
    skip_msg="e2e_verify hit a skip branch for scope '$scope' (started"
    skip_msg+=" immediately followed by completed, no run_stage in"
    skip_msg+=" between): $sequence"
    [[ "$sequence" != *'started:e2e_verify completed:e2e_verify'* ]] \
        || fail "$skip_msg"
}

@test "detect_change_scope classifies a nested frontend file as frontend (not bash), and e2e_verify runs instead of being skipped" {
    export FRONTEND_PATH_PATTERNS="web/e2e/*"

    cd "$TEST_TMP/repo"

    # Pre-populate sibling files under the pattern's own prefix on disk —
    # reproduces the exact conditions of the #650 glob-corruption bug.
    mkdir -p web/e2e/flows
    touch web/e2e/existing-spec.js

    git checkout -q -b feature-issue-659-e2e

    # A nested frontend file with a .sh extension: if _matches_frontend_pattern
    # regresses, this file's extension alone (*.sh) would classify it "bash"
    # instead of "frontend".
    printf '#!/usr/bin/env bash\nnpx playwright test login\n' \
        > web/e2e/flows/login-flow.sh
    git add web/e2e/flows/login-flow.sh
    git commit -q -m "add nested e2e flow script"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "frontend" ] || fail \
        "expected nested frontend file to classify as 'frontend', got '$scope'"

    # --- e2e_verify stage selection ------------------------------------
    # Feed the real computed scope into run_parallel_post_task_stages() and
    # assert the e2e-verify stage actually runs (calls run_stage) rather
    # than being marked skipped. See _assert_e2e_verify_runs_for_scope()
    # above for the shared run/ordering/schema/agent assertions -- also
    # exercised by the ts-frontend companion test below.
    local calls_file="$TEST_TMP/e2e-stage-calls.txt"
    _assert_e2e_verify_runs_for_scope \
        "feature-issue-659-e2e" "$scope" "$calls_file" || return 1

    # Prompt must actually be built from this run's context (issue number
    # and the targeted E2E command), not a stale/hardcoded string. This
    # check is specific to the 'frontend' scope (driven by the real
    # detect_change_scope output above), so it stays out of the shared
    # helper.
    local captured_prompt
    captured_prompt=$(_read_e2e_sidecar "$calls_file" prompt) || return 1

    [[ "$captured_prompt" == *"issue #$ISSUE_NUMBER"* ]] || fail \
        "expected prompt to reference issue #$ISSUE_NUMBER: $captured_prompt"
    [[ "$captured_prompt" == *"$TEST_E2E_CMD -- tests/e2e/changed.spec.ts"* ]] \
        || fail \
        "expected prompt to include the targeted E2E command '$TEST_E2E_CMD -- tests/e2e/changed.spec.ts': $captured_prompt"
}

# Negative control for the test above. Without this, an e2e_verify stage
# that ran unconditionally (ignoring scope entirely) would still satisfy
# the positive assertions. A non-frontend nested path must still skip.
@test "detect_change_scope classifies a non-frontend nested file as bash, and e2e_verify is skipped" {
    export FRONTEND_PATH_PATTERNS="web/e2e/*"

    cd "$TEST_TMP/repo"
    mkdir -p tools/deploy
    git checkout -q -b feature-issue-659-nonfe

    printf '#!/usr/bin/env bash\necho deploy\n' > tools/deploy/release.sh
    git add tools/deploy/release.sh
    git commit -q -m "add deploy script"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "bash" ] || fail \
        "expected non-frontend .sh file to classify as 'bash', got '$scope'"

    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-stage-calls-skip.txt"
    _install_e2e_stage_spies "$calls_file"

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-659-nonfe" "$scope" "minimal" "S" || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    if grep -q "^run_stage:e2e-verify$" "$calls_file"; then
        fail "e2e_verify ran for non-frontend scope '$scope' — it must skip"
    fi

    # Structural skip marker: a skipped stage records started:e2e_verify
    # immediately followed by completed:e2e_verify with no run_stage call
    # between them (see the skip-handling block in
    # run_parallel_post_task_stages()). Assert on that call-order marker
    # instead of matching the log message's exact wording.
    local sequence skip_msg
    sequence=$(tr '\n' ' ' < "$calls_file")
    skip_msg="expected e2e_verify to be skipped (started immediately"
    skip_msg+=" followed by completed, no run_stage call) for"
    skip_msg+=" non-frontend scope, got: $sequence"
    [[ "$sequence" == *'started:e2e_verify completed:e2e_verify'* ]] \
        || fail "$skip_msg"
}

# Companion coverage for the 'frontend' branch tested above: the skip guard
# in run_parallel_post_task_stages() checks
# `branch_scope != "frontend" && branch_scope != "ts-frontend"`, so a
# regression that dropped the "ts-frontend" arm would still pass every test
# above (they only ever exercise "frontend" and "bash") while silently
# skipping e2e_verify for TS+frontend projects. detect_change_scope's own
# mapping to "ts-frontend" is already covered elsewhere (see the TSX test
# above), so this test supplies the scope directly and asserts on the
# skip-guard's behavior in isolation.
@test "run_parallel_post_task_stages runs e2e_verify for ts-frontend scope (not just frontend)" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-712-ts-frontend

    # See _assert_e2e_verify_runs_for_scope() above for the shared
    # run/ordering/schema/agent assertions -- same as the 'frontend' test.
    local calls_file="$TEST_TMP/e2e-stage-calls-ts-frontend.txt"
    _assert_e2e_verify_runs_for_scope \
        "feature-issue-712-ts-frontend" "ts-frontend" "$calls_file" \
        || return 1
}

# =============================================================================
# ISSUE #837 (task 2): A SKIPPED STAGE MUST BE RECORDED AS "skipped", NOT
# "completed"
#
# Before this fix, every skip branch in run_parallel_post_task_stages()
# called set_stage_started + set_stage_completed and nothing else, so
# status.json recorded a plain "completed" for a stage that never actually
# ran -- indistinguishable from a genuine pass (a false green). The tests
# below run the real (non-stubbed) set_stage_started/set_stage_completed/
# update_stage/is_stage_completed so status.json is actually written, then
# assert on .stages.<stage>.status directly.
# =============================================================================

# Genuine skip (condition never evaluated, nothing measured): TEST_E2E_CMD
# unset skips e2e_verify, and "minimal" profile skips acceptance_test. Both
# must land in status.json as "skipped", not "completed".
@test "run_parallel_post_task_stages records e2e_verify and acceptance_test as 'skipped' (not 'completed') when their conditions are not met" {
    unset TEST_E2E_CMD
    unset RESUME_MODE
    export BASE_BRANCH=main

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-837-skip-status

    # comment_issue shells out to $PLATFORM_DIR/comment-issue.sh, which
    # isn't wired up in this unit-test harness; stub it since this test
    # only asserts on status.json, not on issue comments.
    comment_issue() { :; }

    run_parallel_post_task_stages \
        "feature-issue-837-skip-status" "bash" "minimal" "S"

    local e2e_status acceptance_status
    e2e_status=$(jq -r '.stages.e2e_verify.status' "$STATUS_FILE")
    acceptance_status=$(jq -r '.stages.acceptance_test.status' "$STATUS_FILE")

    [ "$e2e_status" = "skipped" ] || fail \
        "expected e2e_verify status 'skipped' (TEST_E2E_CMD unset)," \
        "got '$e2e_status' -- a skipped stage must not read as a false" \
        "green 'completed'"
    [ "$acceptance_status" = "skipped" ] || fail \
        "expected acceptance_test status 'skipped' (minimal profile)," \
        "got '$acceptance_status' -- a skipped stage must not read as a" \
        "false green 'completed'"
}

# Issue #1331: a ts-frontend diff that changes no Playwright spec must record
# e2e_verify as "skipped" with a reason, run no E2E command, and post that
# reason on the issue. The real _build_targeted_e2e_cmd runs against a real
# git diff (no spec changed), so the skip decision is not hand-fed.
@test "e2e_verify is skipped with a reason and a comment when a ts-frontend diff changes no spec" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-1331-nospec
    mkdir -p src
    printf 'export const a = 1;\n' > src/widget.tsx
    git add src/widget.tsx
    git commit -q -m "change a component, no spec"

    local calls_file="$TEST_TMP/e2e-nospec-calls.txt"
    E2E_SPY_REAL_TARGETING=1 _install_e2e_stage_spies "$calls_file"
    comment_issue() { printf 'comment:%s|%s\n' "$1" "$2" >> "$E2E_SPY_CALLS"; }
    update_stage() { :; }

    run_parallel_post_task_stages \
        "feature-issue-1331-nospec" "ts-frontend" "minimal" "S"

    local sequence
    sequence=$(tr '\n' ' ' < "$calls_file")
    [[ "$sequence" != *'run_stage:e2e-verify'* ]] || fail \
        "E2E ran although no spec changed: $sequence"
    [[ "$sequence" == *'comment:'*[Ss]kipped*'spec'* ]] || fail \
        "expected a skip comment naming the missing spec change: $sequence"
}

# Issue #1331 AC2: a diff that changes a spec still runs e2e_verify against
# only that spec (real helper, real git diff).
@test "e2e_verify still runs only the changed spec for a ts-frontend diff" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-1331-spec
    mkdir -p tests/e2e
    printf 'test("x", () => {});\n' > tests/e2e/changed.spec.ts
    git add tests/e2e/changed.spec.ts
    git commit -q -m "change a spec"

    local calls_file="$TEST_TMP/e2e-spec-calls.txt"
    E2E_SPY_REAL_TARGETING=1 _install_e2e_stage_spies "$calls_file"

    run_parallel_post_task_stages \
        "feature-issue-1331-spec" "ts-frontend" "minimal" "S"

    local sequence prompt
    sequence=$(tr '\n' ' ' < "$calls_file")
    [[ "$sequence" == *'run_stage:e2e-verify'* ]] || fail \
        "E2E did not run for a changed spec: $sequence"
    prompt=$(_read_e2e_sidecar "$calls_file" prompt) || return 1
    [[ "$prompt" == *"npx playwright test -- tests/e2e/changed.spec.ts"* ]] \
        || fail "expected only the changed spec in the command: $prompt"
}

# Resume exception: when RESUME_MODE finds the stage already marked
# "completed" from a PRIOR run, that is a real pass being re-observed, not a
# fresh skip. Overwriting it to "skipped" here would erase a genuine result
# and defeat the whole point of this fix (distinguishing real passes from
# unmeasured stages). It must stay "completed".
@test "run_parallel_post_task_stages leaves e2e_verify and acceptance_test as 'completed' when RESUME_MODE finds them already completed" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    export RESUME_MODE=1

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-837-resume-status

    printf '{"stages":{"e2e_verify":{"status":"completed"},' \
        > "$STATUS_FILE"
    printf '"acceptance_test":{"status":"completed"}}}' >> "$STATUS_FILE"

    run_parallel_post_task_stages \
        "feature-issue-837-resume-status" "frontend" "standard" "S"

    local e2e_status acceptance_status
    e2e_status=$(jq -r '.stages.e2e_verify.status' "$STATUS_FILE")
    acceptance_status=$(jq -r '.stages.acceptance_test.status' "$STATUS_FILE")

    [ "$e2e_status" = "completed" ] || fail \
        "expected e2e_verify to stay 'completed' on resume of an" \
        "already-completed stage, got '$e2e_status' -- a real prior pass" \
        "must not be relabeled 'skipped'"
    [ "$acceptance_status" = "completed" ] || fail \
        "expected acceptance_test to stay 'completed' on resume of an" \
        "already-completed stage, got '$acceptance_status' -- a real" \
        "prior pass must not be relabeled 'skipped'"
}

# =============================================================================
# ISSUE #837: e2e_verify MUST RUN WHEN THE DIFF INCLUDES FRONTEND PATHS, NOT
# ONLY WHEN change_scope IS EXCLUSIVELY "frontend"/"ts-frontend"
#
# detect_change_scope() folds frontend files into "mixed" whenever
# TypeScript AND bash files are both present in the diff (has_ts && has_bash
# short-circuits ahead of the has_frontend check). A PR that legitimately
# touches frontend code alongside a backend/bash change was therefore scoped
# "mixed" and silently skipped e2e_verify even though frontend files were in
# the diff. The fix adds a diff-level frontend check
# (_diff_includes_frontend_paths) that runs e2e_verify whenever any changed
# file matches FRONTEND_PATH_PATTERNS, regardless of the overall scope
# label.
# =============================================================================

@test "run_parallel_post_task_stages runs e2e_verify for mixed scope when the diff includes a frontend path" {
    export FRONTEND_PATH_PATTERNS="web/src/*"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-837-mixed-fe

    # Diff has both a frontend file and a bash file — detect_change_scope
    # would classify this "mixed", not "frontend"/"ts-frontend".
    mkdir -p web/src
    echo "export const Button = () => null" > web/src/Button.tsx
    printf '#!/usr/bin/env bash\necho deploy\n' > deploy.sh
    git add web/src/Button.tsx deploy.sh
    git commit -q -m "add frontend component and deploy script"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "mixed" ] || fail \
        "expected scope 'mixed' for a TS+bash diff, got '$scope'"

    # See _assert_e2e_verify_runs_for_scope() above for the shared
    # run/ordering/schema/agent assertions.
    local calls_file="$TEST_TMP/e2e-stage-calls-mixed-fe.txt"
    _assert_e2e_verify_runs_for_scope \
        "feature-issue-837-mixed-fe" "$scope" "$calls_file" \
        || return 1
}

# Negative control for the test above: a "mixed" diff with no file matching
# FRONTEND_PATH_PATTERNS must still skip e2e_verify. Without this, a
# regression that ran e2e_verify unconditionally for "mixed" scope (ignoring
# the diff-content check entirely) would still satisfy the positive
# assertion above.
@test "run_parallel_post_task_stages still skips e2e_verify for mixed scope when the diff has no frontend paths" {
    export FRONTEND_PATH_PATTERNS="web/src/*"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-837-mixed-nonfe

    # Diff has TS and bash files, neither under web/src/ — still "mixed",
    # but no frontend path present.
    mkdir -p src
    echo "export const add = (a, b) => a + b" > src/math.ts
    printf '#!/usr/bin/env bash\necho deploy\n' > deploy.sh
    git add src/math.ts deploy.sh
    git commit -q -m "add backend helper and deploy script"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "mixed" ] || fail \
        "expected scope 'mixed' for a TS+bash diff, got '$scope'"

    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-stage-calls-mixed-nonfe.txt"
    _install_e2e_stage_spies "$calls_file"

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-837-mixed-nonfe" "$scope" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    if grep -q "^run_stage:e2e-verify$" "$calls_file"; then
        fail "e2e_verify ran for mixed scope '$scope' with no frontend" \
            "paths in the diff — it must skip"
    fi

    local sequence skip_msg
    sequence=$(tr '\n' ' ' < "$calls_file")
    skip_msg="expected e2e_verify to be skipped (started immediately"
    skip_msg+=" followed by completed, no run_stage call) for a mixed"
    skip_msg+=" scope diff with no frontend paths, got: $sequence"
    [[ "$sequence" == *'started:e2e_verify completed:e2e_verify'* ]] \
        || fail "$skip_msg"
}

# =============================================================================
# ISSUE #837 (task 3): SKIP LOG MUST NAME THE PATHS THAT CLASSIFIED THE SCOPE
#
# The e2e_verify skip message only named branch_scope, not which changed
# files led to it -- when the skip is unexpected (e.g. a frontend file was
# renamed and no longer matches FRONTEND_PATH_PATTERNS), there was nothing
# in the log to compare against the configured patterns. The skip log line
# must include the actual diff paths so the cause is diagnosable from the
# log alone, without re-running detect_change_scope by hand.
# =============================================================================

@test "run_parallel_post_task_stages logs the changed file paths when skipping e2e_verify for non-frontend scope" {
    export FRONTEND_PATH_PATTERNS="web/src/*"
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-837-skip-log-paths

    mkdir -p src
    echo "export const add = (a, b) => a + b" > src/math.ts
    git add src/math.ts
    git commit -q -m "add backend helper"

    local calls_file="$TEST_TMP/e2e-stage-calls-skip-log-paths.txt"
    _install_e2e_stage_spies "$calls_file"

    run_parallel_post_task_stages \
        "feature-issue-837-skip-log-paths" "typescript" "minimal" "S"

    grep -q "src/math.ts" "$calls_file" || fail \
        "expected the e2e_verify skip log to name the changed file" \
        "'src/math.ts' so an unexpected skip can be diagnosed against" \
        "FRONTEND_PATH_PATTERNS -- log contents:" \
        "$(cat "$calls_file")"
}

# =============================================================================
# ISSUE #745: E2E VERDICT UNSUPPORTED BY ITS OWN COUNTS -> UNMEASURED
#
# A self-reported 'failed' with tests_run: 0 means the run never finished --
# not that it observed a real failure. Trusting it verbatim burns fix
# iterations and container rebuilds chasing a verdict nothing measured (the
# issue-5536 evidence in #745: the same zero-count 'failed' payload was
# repeated verbatim through a whole fix iteration before a real result ever
# arrived). run_parallel_post_task_stages() must cross-check the initial
# e2e-verify verdict against tests_run/tests_passed/tests_failed and, when
# the counts don't support it, record a non-blocking `e2e_verify:unmeasured`
# DEGRADED_STAGES marker -- the same pattern #666 established for
# test:bats_incomplete -- instead of entering the fix-dispatch loop at all.
# =============================================================================

@test "run_parallel_post_task_stages records unmeasured and dispatches no fix for a failed verdict with zero tests run" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-unmeasured-calls.txt"
    E2E_SPY_SPEC_CHANGED=1 _install_e2e_stage_spies "$calls_file"

    # Replay the issue-5536 payload verbatim: result "failed" but
    # tests_run/tests_passed/tests_failed are all 0 -- an unfinished run,
    # not a measured failure. Any run_stage call beyond the initial
    # e2e-verify (a fix or rerun stage) means the fix loop was entered,
    # which is exactly what must NOT happen here.
    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"failed","summary":"E2E test execution for issue #5536 is currently running in the background. A wakeup has been scheduled to check results upon completion.","tests_run":0,"tests_passed":0,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call '$1' -- an unmeasured" \
                    "verdict must dispatch no fix iteration"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-745-unmeasured" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    # No fix iteration and no rerun dispatched -- only the single initial
    # e2e-verify call should appear in the log.
    local calls
    calls=$(tr '\n' ' ' < "$calls_file")
    if grep -q '^run_stage:fix-e2e-iter-1$' "$calls_file"; then
        fail "an unmeasured verdict (tests_run: 0) must not dispatch a" \
            "fix iteration; calls: $calls"
    fi
    if grep -q '^run_stage:e2e-verify-rerun-iter-1$' "$calls_file"; then
        fail "an unmeasured verdict must not enter the rerun path" \
            "either; calls: $calls"
    fi
    [[ "$calls" == *'run_stage:e2e-verify'* ]] || fail \
        "expected the initial e2e-verify call to still run; calls: $calls"

    printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -qx 'e2e_verify:unmeasured:initial' || fail \
        "Expected e2e_verify:unmeasured:initial in DEGRADED_STAGES;" \
        "got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

# Negative control: a genuinely measured failure (counts fully support the
# verdict) must still enter the fix loop and dispatch a fix iteration -- the
# unmeasured guard above must not swallow real failures too (AC6).
@test "run_parallel_post_task_stages still dispatches a fix for a measured failed verdict" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    export MAX_E2E_FIX_ITERATIONS=1
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-measured-fail-calls.txt"
    E2E_SPY_SPEC_CHANGED=1 _install_e2e_stage_spies "$calls_file"

    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"failed","summary":"3 specs failed on checkout","tests_run":12,"tests_passed":9,"tests_failed":3}}'
                ;;
            fix-e2e-iter-1)
                printf '{"output":{"summary":"Fix applied"}}'
                ;;
            e2e-verify-rerun-iter-1)
                printf '{"output":{"result":"passed","summary":"all green","tests_run":12,"tests_passed":12,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call: $1"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-745-measured-fail" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    grep -qx 'run_stage:fix-e2e-iter-1' "$calls_file" || fail \
        "a measured failed verdict (12 run, 9 passed, 3 failed) must" \
        "still dispatch a fix iteration; calls: $(tr '\n' ' ' < "$calls_file")"

    local marker
    marker=$(printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -c '^e2e_verify:unmeasured$' || true)
    [ "$marker" -eq 0 ] || fail \
        "a measured failure must not be recorded as unmeasured; got:" \
        "${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

# A self-reported 'passed' whose passed+failed total falls short of
# tests_run means part of the suite never ran -- not that it observed a
# clean pass. Trusting it verbatim closes the issue with its E2E
# acceptance criteria unverified (the issue-5531 evidence in #745: 6 of
# 12 specs ran, tests_failed: 0, browsers missing for the rest, verdict
# still reported 'passed'). This must be swept up by the same
# e2e_verify:unmeasured guard as the failed/zero-tests case above (AC2).
@test "run_parallel_post_task_stages records unmeasured and dispatches no fix for a passed verdict with skipped specs" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-skipped-specs-calls.txt"
    E2E_SPY_SPEC_CHANGED=1 _install_e2e_stage_spies "$calls_file"

    # Replay the issue-5531 payload verbatim: result "passed" but only
    # 6 of the 12 targeted specs ran (tests_passed + tests_failed = 6 <
    # tests_run = 12) because the browser executables were missing. Any
    # run_stage call beyond the initial e2e-verify (a fix or rerun
    # stage) means the fix loop was entered, which must NOT happen for
    # an unmeasured verdict.
    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"passed","summary":"Tests skipped: 6 (due to missing browser executables)","tests_run":12,"tests_passed":6,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call '$1' -- an unmeasured" \
                    "verdict must dispatch no fix iteration"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-745-skipped-specs" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    # No fix iteration and no rerun dispatched -- only the single initial
    # e2e-verify call should appear in the log.
    local calls
    calls=$(tr '\n' ' ' < "$calls_file")
    if grep -q '^run_stage:fix-e2e-iter-1$' "$calls_file"; then
        fail "a passed verdict unsupported by its counts (6+0 of 12" \
            "specs) must not dispatch a fix iteration; calls: $calls"
    fi
    if grep -q '^run_stage:e2e-verify-rerun-iter-1$' "$calls_file"; then
        fail "an unmeasured verdict must not enter the rerun path" \
            "either; calls: $calls"
    fi
    [[ "$calls" == *'run_stage:e2e-verify'* ]] || fail \
        "expected the initial e2e-verify call to still run; calls: $calls"

    printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -qx 'e2e_verify:unmeasured:initial' || fail \
        "Expected e2e_verify:unmeasured:initial in DEGRADED_STAGES (a" \
        "passed verdict with only 6+0 of 12 specs run must not record" \
        "a pass); got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

# Negative control for the test above (AC4): a run that legitimately
# matched no specs at all (0 run, 0 passed, 0 failed) must still be
# recorded as a pass, not swept up with the partly-skipped payload just
# above. Nothing failed, and passed+failed (0) is not short of
# tests_run (0) -- the unmeasured guard is keyed on that count
# consistency, not on a bare `tests_run == 0`, so this legitimate pass
# stands.
@test "run_parallel_post_task_stages still records a pass for a genuine no-specs run" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-no-specs-calls.txt"
    E2E_SPY_SPEC_CHANGED=1 _install_e2e_stage_spies "$calls_file"

    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"passed","summary":"No E2E specs matched this change.","tests_run":0,"tests_passed":0,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call '$1' -- a genuine" \
                    "no-specs pass must not dispatch a fix iteration"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-745-no-specs" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    local calls
    calls=$(tr '\n' ' ' < "$calls_file")
    if grep -q '^run_stage:fix-e2e-iter-1$' "$calls_file"; then
        fail "a genuine no-specs pass must not dispatch a fix" \
            "iteration; calls: $calls"
    fi
    if grep -q '^run_stage:e2e-verify-rerun-iter-1$' "$calls_file"; then
        fail "a genuine no-specs pass must not enter the rerun path" \
            "either; calls: $calls"
    fi
    [[ "$calls" == *'run_stage:e2e-verify'* ]] || fail \
        "expected the initial e2e-verify call to still run; calls: $calls"

    local marker
    marker=$(printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -c '^e2e_verify:unmeasured$' || true)
    [ "$marker" -eq 0 ] || fail \
        "a genuine zero-spec pass must not be recorded as unmeasured;" \
        "got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

# =============================================================================
# ISSUE #745 TASK 4: AN UNMEASURED RERUN VERDICT MUST STOP THE FIX LOOP
#
# The rerun cross-check overrides rerun_status to "unmeasured" for display,
# but on its own that only changes the icon/comment -- the while loop only
# breaks on "passed". An unmeasured rerun fell through to the generic
# not-yet-fixed branch: it overwrote e2e_fail_summary and looped again,
# dispatching another fix-e2e iteration (and, if Docker files changed,
# another container rebuild) chasing a verdict nothing measured -- the same
# waste #745 documents for the initial verdict, just one iteration later.
# run_parallel_post_task_stages() must stop spending the fix budget the
# moment a rerun comes back unmeasured, record the same non-blocking
# `e2e_verify:unmeasured` DEGRADED_STAGES marker the initial-verdict path
# uses, and must not report it as a generic "Soft Failure".
# =============================================================================

@test "run_parallel_post_task_stages stops the fix loop and records unmeasured when a rerun verdict is unsupported by its counts" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    export MAX_E2E_FIX_ITERATIONS=2
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-unmeasured-rerun-calls.txt"
    E2E_SPY_SPEC_CHANGED=1 _install_e2e_stage_spies "$calls_file"

    local comments_file="$TEST_TMP/e2e-unmeasured-rerun-comments.txt"
    : > "$comments_file"
    comment_issue() { printf '%s\n' "$1" >> "$comments_file"; }

    # Initial e2e-verify is a genuine measured failure (12 run, 9 passed,
    # 3 failed) -- it must still enter the fix loop and dispatch a fix,
    # exactly like the negative control above. The rerun then replays the
    # issue-5536 payload verbatim: result "failed" but
    # tests_run/tests_passed/tests_failed are all 0 -- an unfinished
    # run, not a second measured failure. A second fix iteration
    # (fix-e2e-iter-2 or e2e-verify-rerun-iter-2) would mean the fix
    # budget kept being spent on a verdict nothing measured, which must
    # NOT happen.
    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"failed","summary":"3 specs failed on checkout","tests_run":12,"tests_passed":9,"tests_failed":3}}'
                ;;
            fix-e2e-iter-1)
                printf '{"output":{"summary":"Fix applied"}}'
                ;;
            e2e-verify-rerun-iter-1)
                printf '{"output":{"result":"failed","summary":"E2E test execution is currently running in the background. A wakeup has been scheduled to check results upon completion.","tests_run":0,"tests_passed":0,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call '$1' -- an unmeasured" \
                    "rerun verdict must not dispatch a second fix" \
                    "iteration"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-745-unmeasured-rerun" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    local calls
    calls=$(tr '\n' ' ' < "$calls_file")
    grep -qx 'run_stage:fix-e2e-iter-1' "$calls_file" || fail \
        "expected the first fix iteration to run for a measured" \
        "failure; calls: $calls"
    grep -qx 'run_stage:e2e-verify-rerun-iter-1' "$calls_file" || fail \
        "expected the first rerun to run; calls: $calls"

    if grep -q '^run_stage:fix-e2e-iter-2$' "$calls_file"; then
        fail "an unmeasured rerun verdict must not dispatch a second" \
            "fix iteration; calls: $calls"
    fi
    if grep -q '^run_stage:e2e-verify-rerun-iter-2$' "$calls_file"; then
        fail "an unmeasured rerun verdict must not dispatch a second" \
            "rerun either; calls: $calls"
    fi

    printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -qx 'e2e_verify:unmeasured:rerun:iter=1' || fail \
        "Expected e2e_verify:unmeasured:rerun:iter=1 in DEGRADED_STAGES" \
        "after an unmeasured rerun (tagged 'rerun', not 'initial' --" \
        "AC6); got:" \
        "${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"

    if grep -qx 'E2E Verification: Soft Failure' "$comments_file"; then
        fail "an unmeasured rerun must not be reported as a generic" \
            "Soft Failure; comments: $(tr '\n' '|' < "$comments_file")"
    fi
}

# =============================================================================
# ISSUE #763 AC5: PERSISTED e2e_verify STATUS MUST SURVIVE RESUME AS DEGRADED
#
# Both unmeasured paths above append `e2e_verify:unmeasured` to
# DEGRADED_STAGES, but run_parallel_post_task_stages used to call the bare
# set_stage_completed("e2e_verify") unconditionally afterward -- so
# status.json read "completed" for a run whose own verdict was never
# measured, exactly the gap #666 already closed for test_loop /
# bats_incomplete. finalize_e2e_verify_stage_status() (the shipped
# orchestrator function run_parallel_post_task_stages now calls, not a
# test-local mirror) must downgrade the persisted status to "degraded"
# whenever this run's DEGRADED_STAGES carries the marker, and must still
# record "completed" for a run that never earned the downgrade.
# =============================================================================

@test "finalize_e2e_verify_stage_status records e2e_verify as degraded when an unmeasured marker is present" {
    printf '{"stages":{}}\n' > "$STATUS_FILE"
    local -a DEGRADED_STAGES=("e2e_verify:unmeasured")

    finalize_e2e_verify_stage_status

    local stage_status
    stage_status=$(jq -r '.stages.e2e_verify.status' "$STATUS_FILE")
    [ "$stage_status" = "degraded" ] || \
        fail "Expected e2e_verify status 'degraded' with an unmeasured" \
            "verdict; got: $stage_status"
}

@test "finalize_e2e_verify_stage_status records e2e_verify as completed with no unmeasured marker" {
    printf '{"stages":{}}\n' > "$STATUS_FILE"
    local -a DEGRADED_STAGES=()

    finalize_e2e_verify_stage_status

    local stage_status
    stage_status=$(jq -r '.stages.e2e_verify.status' "$STATUS_FILE")
    [ "$stage_status" = "completed" ] || \
        fail "Expected e2e_verify status 'completed' for a measured run;" \
            "got: $stage_status"
}

@test "finalize_e2e_verify_stage_status ignores unrelated DEGRADED_STAGES markers and still records completed" {
    printf '{"stages":{}}\n' > "$STATUS_FILE"
    local -a DEGRADED_STAGES=(
        "test:bats_incomplete:iter=1" "acceptance_test:unmeasured"
    )

    finalize_e2e_verify_stage_status

    local stage_status
    stage_status=$(jq -r '.stages.e2e_verify.status' "$STATUS_FILE")
    [ "$stage_status" = "completed" ] || \
        fail "Expected e2e_verify status 'completed' when only unrelated" \
            "markers are present; got: $stage_status"
}

# End-to-end: drive the real run_parallel_post_task_stages() (not
# finalize_e2e_verify_stage_status in isolation) with an unmeasured verdict,
# leaving set_stage_completed/update_stage as the real orchestrator
# functions, and assert the persisted status.json reflects "degraded" --
# confirming finalize_e2e_verify_stage_status is actually wired into the
# completion call and not just correct on its own.
@test "run_parallel_post_task_stages persists e2e_verify as degraded in status.json for an unmeasured verdict" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-status-persist-calls.txt"
    : > "$calls_file"

    # Deliberately does NOT reuse _install_e2e_stage_spies: that helper
    # stubs out set_stage_completed, which would hide the exact wiring
    # this test exists to check. Only the side-effecting/non-essential
    # collaborators are stubbed here.
    is_stage_completed()       { return 1; }
    log()                      { :; }
    log_warn()                 { :; }
    log_error()                { :; }
    comment_issue()            { :; }
    verify_on_feature_branch() { return 0; }
    rebuild_and_health_check() {
        printf '{"rebuild":"skipped","health":"skipped","elapsed_secs":0}'
    }
    _diff_includes_e2e_spec_paths() { return 0; }
    _build_targeted_e2e_cmd()  { printf '%s' "$TEST_E2E_CMD"; }

    # Replay the issue-5536 zero-count payload verbatim: an unfinished
    # run, not a measurement.
    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$calls_file"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"failed","summary":"still running","tests_run":0,"tests_passed":0,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call '$1'"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-763-status-persist" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    local stage_status
    stage_status=$(jq -r '.stages.e2e_verify.status' "$STATUS_FILE")
    [ "$stage_status" = "degraded" ] || fail \
        "Expected status.json .stages.e2e_verify.status = 'degraded'" \
        "after an unmeasured verdict; got: $stage_status"
}

# =============================================================================
# ISSUE #763: THREE PAYLOADS THAT STILL READ GREEN
#
# The #745 cross-check above closed two false verdicts, but its own review
# (#763) found three more payload shapes that still slip past it and leave
# the e2e_verify stage looking green:
#
#   AC1 - a 'passed' verdict whose own counts show real failures
#         (tests_failed > 0) is accepted verbatim, because
#         passed + failed == tests_run is internally consistent -- the
#         short-of-tests_run branch above never fires, so a verdict that
#         is flat-out wrong, not merely unsupported, sails through
#         unchecked.
#   AC2 - the DEGRADED_STAGES marker relies on
#         `[[ -s "$e2e_unmeasured_file" ]]`. jq's `//` fallback only
#         substitutes for a *missing* ".output.summary" field, not an
#         empty-string one -- a payload with `"summary": ""` still gets
#         classified 'unmeasured' internally (the subshell exits 1), but
#         writes a 0-byte file, so the non-empty check drops the marker
#         and the comment never posts.
#   AC3 - a non-integer count feeds `-eq`/`((...))` directly, with no
#         validation that it is actually a number first. A malformed
#         count (a string instead of a number) is silently coerced by
#         bash's untyped arithmetic instead of tripping the unmeasured
#         guard -- the same class of false green as AC1/AC2, just
#         triggered by a type error instead of a semantic one.
# =============================================================================

@test "run_parallel_post_task_stages does not accept a passed verdict whose own counts show real failures" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    export MAX_E2E_FIX_ITERATIONS=1
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-passed-with-failures-calls.txt"
    E2E_SPY_SPEC_CHANGED=1 _install_e2e_stage_spies "$calls_file"

    # Same counts as the measured-failure negative control above (12 run,
    # 9 passed, 3 failed) -- but self-reported as "passed" instead of
    # "failed". passed + failed (12) == tests_run (12), so the existing
    # short-of-tests_run branch never fires and the false 'passed' label
    # sails through unchecked (AC1). Stub both the fix and rerun stages
    # in case the fix is routed through the existing fix-dispatch loop.
    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"passed","summary":"3 specs failed on checkout","tests_run":12,"tests_passed":9,"tests_failed":3}}'
                ;;
            fix-e2e-iter-1)
                printf '{"output":{"summary":"Fix applied"}}'
                ;;
            e2e-verify-rerun-iter-1)
                printf '{"output":{"result":"passed","summary":"all green","tests_run":12,"tests_passed":12,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call: $1"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-763-passed-with-failures" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    # The verdict must not be accepted as an unconditional pass. The
    # chosen behavior (both call sites, now that the rerun cross-check
    # carries the same AC1 downgrade as the initial one) is: downgrade
    # 'passed' to 'failed' and route into the fix loop -- not flag it
    # 'unmeasured'. Pin that specific outcome instead of accepting
    # either, so a regression that silently falls back to the
    # 'unmeasured' branch (or drops the downgrade entirely) is caught.
    local dispatched_fix=false
    grep -qx 'run_stage:fix-e2e-iter-1' "$calls_file" && dispatched_fix=true

    local recorded_unmeasured=false
    printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -q '^e2e_verify:unmeasured' && recorded_unmeasured=true

    $dispatched_fix || fail \
        "a 'passed' verdict carrying 3 real failures (12 run, 9 passed," \
        "3 failed) must be downgraded to 'failed' and routed into the" \
        "fix loop; calls: $(tr '\n' ' ' < "$calls_file")"

    $recorded_unmeasured && fail \
        "a 'passed' verdict carrying 3 real failures is a downgrade to" \
        "'failed', not an unmeasured run -- it must not be recorded in" \
        "DEGRADED_STAGES: ${DEGRADED_STAGES[*]}"

    # The rerun stage (e2e-verify-rerun-iter-1) reports a genuine 12/12/0
    # pass with no failures -- the fix loop must recognize it as fixed
    # and stop, not loop again or misclassify it as unmeasured.
    grep -qx 'run_stage:e2e-verify-rerun-iter-1' "$calls_file" || fail \
        "expected the fix loop to dispatch a rerun after the fix" \
        "iteration; calls: $(tr '\n' ' ' < "$calls_file")"
}

@test "run_parallel_post_task_stages still records the unmeasured marker for an empty verdict summary" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-empty-summary-calls.txt"
    E2E_SPY_SPEC_CHANGED=1 _install_e2e_stage_spies "$calls_file"

    # Same zero-count "unfinished run" shape as the very first #745 test
    # above, but with an empty ".output.summary" instead of a
    # descriptive one. Classification already produces 'unmeasured' here
    # (jq's // fallback only substitutes for a *missing* summary field,
    # not an empty-string one) -- the bug is downstream: the summary is
    # written verbatim to $e2e_unmeasured_file, and an empty file fails
    # the `[[ -s ... ]]` non-empty check that gates the DEGRADED_STAGES
    # marker (AC2).
    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"failed","summary":"","tests_run":0,"tests_passed":0,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call '$1' -- an unmeasured" \
                    "verdict must dispatch no fix iteration"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-763-empty-summary" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    if grep -q '^run_stage:fix-e2e-iter-1$' "$calls_file"; then
        fail "an unmeasured verdict with an empty summary must not" \
            "dispatch a fix iteration; calls:" \
            "$(tr '\n' ' ' < "$calls_file")"
    fi

    printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -qx 'e2e_verify:unmeasured:initial' || fail \
        "Expected e2e_verify:unmeasured:initial in DEGRADED_STAGES" \
        "even though the verdict summary was empty; got:" \
        "${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

@test "run_parallel_post_task_stages records unmeasured for a verdict with a non-integer count" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    local calls_file="$TEST_TMP/e2e-nonint-count-calls.txt"
    E2E_SPY_SPEC_CHANGED=1 _install_e2e_stage_spies "$calls_file"

    # tests_run is a string instead of a number -- a malformed agent
    # payload, not a legitimate zero-spec run. passed (0) + failed (0)
    # compared against a non-numeric tests_run must not be silently
    # coerced into "0 < 0" (false) and left standing as a bare 'passed'
    # (AC3).
    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"passed","summary":"E2E tests completed","tests_run":"unknown","tests_passed":0,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call '$1' -- a malformed" \
                    "count must not dispatch a fix iteration"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()

    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-763-nonint-count" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0"

    printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -qx 'e2e_verify:unmeasured:initial' || fail \
        "Expected e2e_verify:unmeasured:initial in DEGRADED_STAGES for" \
        "a non-integer tests_run count ('unknown'); got:" \
        "${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

# =============================================================================
# ISSUE #763 AC4: INITIAL AND RERUN PATHS MUST CLASSIFY ONE PAYLOAD IDENTICALLY
#
# The initial e2e-verify cross-check exempts a genuine zero-spec pass (0
# run, 0 passed, 0 failed, status "passed") from the unmeasured guard --
# nothing failed, and passed+failed (0) is not short of tests_run (0); see
# "still records a pass for a genuine no-specs run" above. The rerun
# cross-check is a second, independently written copy of that same rule,
# keyed on a bare `rerun_tests_run == 0` with no counts-consistency check --
# so the identical 0/0/0 "passed" payload that is exempted on the initial
# path is swept into `e2e_verify:unmeasured` when it shows up as the rerun
# verdict instead. Both call sites read the same three counts off the same
# verdict shape; AC4 requires them to reach the same classification
# "exactly as on the initial path".
# =============================================================================

@test "run_parallel_post_task_stages classifies a genuine zero-spec pass identically whether it arrives as the initial or the rerun verdict" {
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    export MAX_E2E_FIX_ITERATIONS=2
    unset RESUME_MODE

    # --- Scenario 1: the payload IS the initial verdict. This is the
    # comparison baseline -- the initial path is already known to exempt
    # it (see the negative control above); re-asserted here so the two
    # scenarios are measured against each other, not against a hardcoded
    # assumption. ---
    local calls_initial="$TEST_TMP/e2e-identical-initial-calls.txt"
    _install_e2e_stage_spies "$calls_initial"

    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"passed","summary":"No E2E specs matched this change.","tests_run":0,"tests_passed":0,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call '$1' on the initial-path" \
                    "scenario"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()
    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-763-identical-initial" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0" \
        "(initial-path scenario)"

    local initial_unmeasured=false
    printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -qx 'e2e_verify:unmeasured' && initial_unmeasured=true

    # --- Scenario 2: the SAME 0/0/0 "passed" payload arrives as the rerun
    # verdict instead, after a genuine measured initial failure dispatches
    # one fix iteration. ---
    local calls_rerun="$TEST_TMP/e2e-identical-rerun-calls.txt"
    _install_e2e_stage_spies "$calls_rerun"

    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        case "$1" in
            e2e-verify)
                printf '{"output":{"result":"failed","summary":"3 specs failed on checkout","tests_run":12,"tests_passed":9,"tests_failed":3}}'
                ;;
            fix-e2e-iter-1)
                printf '{"output":{"summary":"Fix applied -- removed the failing spec from scope"}}'
                ;;
            e2e-verify-rerun-iter-1)
                # Identical 0/0/0 "passed" payload as scenario 1, just
                # arriving through the rerun call site instead of the
                # initial one.
                printf '{"output":{"result":"passed","summary":"No E2E specs matched this change.","tests_run":0,"tests_passed":0,"tests_failed":0}}'
                ;;
            *)
                fail "unexpected run_stage call '$1' on the rerun-path" \
                    "scenario"
                ;;
        esac
    }

    local -a DEGRADED_STAGES=()
    exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-763-identical-rerun" "frontend" "minimal" "S" \
        || exit_code=$?
    [ "$exit_code" -eq 0 ] || fail \
        "run_parallel_post_task_stages exited $exit_code, expected 0" \
        "(rerun-path scenario)"

    local rerun_unmeasured=false
    printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -qx 'e2e_verify:unmeasured' && rerun_unmeasured=true

    if grep -q '^run_stage:fix-e2e-iter-2$' "$calls_rerun"; then
        fail "a genuine zero-spec pass on the rerun path must stop the" \
            "fix loop, not dispatch a second fix iteration; calls:" \
            "$(tr '\n' ' ' < "$calls_rerun")"
    fi

    [ "$initial_unmeasured" = "$rerun_unmeasured" ] || fail \
        "initial and rerun paths classified the identical 0/0/0" \
        "'passed' payload differently: initial" \
        "unmeasured=$initial_unmeasured, rerun" \
        "unmeasured=$rerun_unmeasured -- AC4 requires the same" \
        "exemption rule on both paths"

    [ "$rerun_unmeasured" = "false" ] || fail \
        "a genuine zero-spec pass must not be recorded as unmeasured" \
        "on the rerun path (AC4), matching the initial path's" \
        "exemption"
}

# =============================================================================
# E2E PROMPT INJECTION TESTS
# =============================================================================

@test "run_test_loop includes E2E section in prompt for ts-frontend scope" {
    export TEST_E2E_CMD="cd web && npx playwright test"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-e2e-prompt
    mkdir -p web/src/components tests/e2e
    echo "export default () => <div/>;" > web/src/components/Button.tsx
    echo "test('a', () => {});" > tests/e2e/a.spec.ts
    git add web/src/components/Button.tsx tests/e2e/a.spec.ts
    git commit -q -m "add component and spec"

    local prompt_file="$TEST_TMP/e2e_prompt"
    export prompt_file

    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"Validated","e2e_result":"passed","e2e_summary":"E2E passed"}}'
                ;;
        esac
    }
    export -f run_stage

    # E2E injection now gates on a successful container rebuild — stub it.
    rebuild_and_health_check() {
        echo '{"rebuild":"success","health":"healthy","elapsed_secs":1}'
    }
    export -f rebuild_and_health_check

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-e2e-prompt" "" "ts-frontend"

    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"E2E TEST EXECUTION"* ]]
    [[ "$captured" == *"playwright test"* ]]
}

# Issue #1330 AC1: the test loop must run only the specs the diff changed,
# not the consumer's whole E2E suite (about 20 minutes per frontend issue).
@test "run_test_loop scopes the E2E command to the changed spec only" {
    export TEST_E2E_CMD="cd web && npx playwright test"

    cd "$TEST_TMP/repo"
    # b.spec.ts already exists on main, so it is NOT part of the diff.
    mkdir -p tests/e2e
    echo "test('b', () => {});" > tests/e2e/b.spec.ts
    git add tests/e2e/b.spec.ts
    git commit -q -m "existing spec"
    git checkout -q -b feature-e2e-scoped-spec
    mkdir -p web/src/components
    echo "export default () => <div/>;" > web/src/components/Button.tsx
    echo "test('a', () => {});" > tests/e2e/a.spec.ts
    git add web/src/components/Button.tsx tests/e2e/a.spec.ts
    git commit -q -m "add component and spec"

    local prompt_file="$TEST_TMP/e2e_scoped_prompt"
    export prompt_file

    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"Validated","e2e_result":"passed","e2e_summary":"E2E passed"}}'
                ;;
        esac
    }
    export -f run_stage

    rebuild_and_health_check() {
        echo '{"rebuild":"success","health":"healthy","elapsed_secs":1}'
    }
    export -f rebuild_and_health_check

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-e2e-scoped-spec" "" "ts-frontend"

    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"E2E TEST EXECUTION"* ]] \
        || fail "E2E section missing when a spec changed; got: $captured"
    [[ "$captured" == *"playwright test -- tests/e2e/a.spec.ts"* ]] \
        || fail "E2E command must name the changed spec; got: $captured"
    [[ "$captured" != *"b.spec.ts"* ]] \
        || fail "E2E command must not name unchanged specs"
}

# Issue #1330 AC2: a frontend diff that changes no spec has no E2E step in
# the test loop; e2e-verify and CI own the full suite.
@test "run_test_loop omits E2E step for ts-frontend diff with no spec change" {
    export TEST_E2E_CMD="cd web && npx playwright test"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-e2e-no-spec-change
    mkdir -p web/src/components
    echo "export default () => <div/>;" > web/src/components/Button.tsx
    git add web/src/components/Button.tsx
    git commit -q -m "add component"

    local prompt_file="$TEST_TMP/e2e_nospec_prompt"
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

    rebuild_and_health_check() {
        echo '{"rebuild":"success","health":"healthy","elapsed_secs":1}'
    }
    export -f rebuild_and_health_check

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-e2e-no-spec-change" "" \
        "ts-frontend"

    [[ -f "$prompt_file" ]] || fail "test-iter stage never ran"
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" != *"E2E TEST EXECUTION"* ]] \
        || fail "E2E step must be omitted when no spec changed"
    [[ "$captured" != *"playwright test"* ]] \
        || fail "full-suite E2E command leaked into the prompt"
}

# Issue #763 AC7: the schema has accepted e2e_result: 'unmeasured' since
# #745, but the prompt itself never told the agent the value existed or
# when to use it — the value was only ever synthesised by the
# orchestrator's own post-hoc counts cross-check, never emitted directly
# by the agent. The prompt must both list 'unmeasured' among the valid
# e2e_result values and explain when an inconclusive run warrants it,
# so the agent can report it directly instead of a misleading
# 'passed'/'failed' guess.
@test "run_test_loop tells the agent when to report e2e_result unmeasured" {
    export TEST_E2E_CMD="cd web && npx playwright test"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-e2e-unmeasured-prompt
    mkdir -p web/src/components tests/e2e
    echo "export default () => <div/>;" > web/src/components/Button.tsx
    echo "test('a', () => {});" > tests/e2e/a.spec.ts
    git add web/src/components/Button.tsx tests/e2e/a.spec.ts
    git commit -q -m "add component and spec"

    local prompt_file="$TEST_TMP/e2e_unmeasured_prompt"
    export prompt_file

    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"Validated","e2e_result":"passed","e2e_summary":"E2E passed"}}'
                ;;
        esac
    }
    export -f run_stage

    # E2E injection gates on a successful container rebuild — stub it.
    rebuild_and_health_check() {
        echo '{"rebuild":"success","health":"healthy","elapsed_secs":1}'
    }
    export -f rebuild_and_health_check

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-e2e-unmeasured-prompt" "" \
        "ts-frontend"

    local captured
    captured=$(< "$prompt_file")

    [[ "$captured" == *"e2e_result ('passed', 'failed', 'skipped', or 'unmeasured')"* ]] \
        || fail "E2E section must list 'unmeasured' as a valid e2e_result" \
            "value; got: $captured"
    [[ "$captured" == *"'unmeasured'"*"do NOT report 'passed' or 'failed'"* ]] \
        || fail "E2E section must tell the agent to report 'unmeasured'" \
            "instead of guessing 'passed'/'failed' for an inconclusive run"
    [[ "$captured" == *"e2e_result: 'passed', 'failed', 'skipped', or 'unmeasured'"* ]] \
        || fail "Output field list must document 'unmeasured' for" \
            "e2e_result alongside the other values"
}

@test "run_test_loop omits E2E section for typescript scope" {
    export TEST_E2E_CMD="cd web && npx playwright test"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-no-e2e-prompt
    echo "export const x = 1;" > app.ts
    git add app.ts
    git commit -q -m "add ts"

    local prompt_file="$TEST_TMP/no_e2e_prompt"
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

    run_test_loop "$TEST_TMP/repo" "feature-no-e2e-prompt" "" "typescript"

    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" != *"E2E TEST EXECUTION"* ]]
}

@test "run_test_loop omits E2E section when TEST_E2E_CMD is empty" {
    export TEST_E2E_CMD=""

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-no-e2e-cmd
    mkdir -p web/src/components
    echo "export default () => <div/>;" > web/src/components/Button.tsx
    git add web/src/components/Button.tsx
    git commit -q -m "add component"

    local prompt_file="$TEST_TMP/no_cmd_prompt"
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

    run_test_loop "$TEST_TMP/repo" "feature-no-e2e-cmd" "" "ts-frontend"

    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" != *"E2E TEST EXECUTION"* ]]
}

@test "run_test_loop includes E2E section for frontend scope" {
    export TEST_E2E_CMD="cd web && npx playwright test"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-e2e-frontend-only
    mkdir -p web/src tests/e2e
    echo "body { color: blue; }" > web/src/app.css
    echo "test('a', () => {});" > tests/e2e/a.spec.ts
    git add web/src/app.css tests/e2e/a.spec.ts
    git commit -q -m "add css and spec"

    local prompt_file="$TEST_TMP/frontend_e2e_prompt"
    export prompt_file

    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"Validated","e2e_result":"passed","e2e_summary":"E2E passed"}}'
                ;;
        esac
    }
    export -f run_stage

    # E2E injection now gates on a successful container rebuild — stub it.
    rebuild_and_health_check() {
        echo '{"rebuild":"success","health":"healthy","elapsed_secs":1}'
    }
    export -f rebuild_and_health_check

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-e2e-frontend-only" "" "frontend"

    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"E2E TEST EXECUTION"* ]]
}

# =============================================================================
# run_test_loop() scope validation accepts new scopes
# =============================================================================

@test "run_test_loop accepts 'frontend' as valid pre-computed scope" {
    export TEST_E2E_CMD=""
    export FRONTEND_PATH_PATTERNS="web/src/*"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-frontend-scope
    mkdir -p web/src
    echo "body {}" > web/src/style.css
    git add web/src/style.css
    git commit -q -m "css only"

    run_stage() {
        echo '{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"OK"}'
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    # Should not fail or recompute — "frontend" is a valid scope
    run run_test_loop "$TEST_TMP/repo" "feature-frontend-scope" "" "frontend"
    [ "$status" -eq 0 ]
}

@test "run_test_loop accepts 'ts-frontend' as valid pre-computed scope" {
    export TEST_E2E_CMD=""
    export FRONTEND_PATH_PATTERNS="web/src/components/*"

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-ts-frontend-scope
    mkdir -p web/src/components
    echo "export default () => <div/>;" > web/src/components/App.tsx
    git add web/src/components/App.tsx
    git commit -q -m "add component"

    run_stage() {
        echo '{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"OK"}'
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run run_test_loop "$TEST_TMP/repo" "feature-ts-frontend-scope" "" "ts-frontend"
    [ "$status" -eq 0 ]
}

# =============================================================================
# .claude/ PIPELINE FILES EXCLUDED FROM SCOPE (claude-pipeline#41)
# =============================================================================

@test "detect_change_scope returns 'bash' for .claude/scripts/*.sh files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-claude-sh
    mkdir -p .claude/scripts
    echo "#!/bin/bash" > .claude/scripts/helper.sh
    git add .claude/scripts/helper.sh
    git commit -q -m "add pipeline script"

    local scope
    scope=$(detect_change_scope "." "main")
    # .claude/scripts/ shell scripts MUST trigger bash scope (they have bats tests)
    [ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'bash' for .claude/ bats files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-claude-bats
    mkdir -p .claude/scripts/implement-issue-test
    echo "@test 'hello' { true; }" > .claude/scripts/implement-issue-test/test-new.bats
    git add .claude/scripts/implement-issue-test/test-new.bats
    git commit -q -m "add pipeline test"

    local scope
    scope=$(detect_change_scope "." "main")
    # ALL bats files MUST trigger bash scope regardless of location
    [ "$scope" = "bash" ]
}

@test "detect_change_scope returns 'mixed' when .claude/scripts/ and app TS files both change" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-claude-plus-ts
    mkdir -p .claude/scripts
    echo "#!/bin/bash" > .claude/scripts/helper.sh
    echo "export const x = 1;" > app.ts
    git add .claude/scripts/helper.sh app.ts
    git commit -q -m "add both"

    local scope
    scope=$(detect_change_scope "." "main")
    # Should be mixed: .claude/scripts/*.sh triggers bash + app.ts triggers typescript
    [ "$scope" = "mixed" ]
}

@test "detect_change_scope still returns 'bash' for non-.claude/ sh files" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-app-sh
    echo "#!/bin/bash" > deploy.sh
    git add deploy.sh
    git commit -q -m "add app script"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "bash" ]
}

# =============================================================================
# filter_implementation_files() TESTS (claude-pipeline#41)
# =============================================================================

@test "filter_implementation_files function is defined" {
    [ "$(type -t filter_implementation_files)" = "function" ]
}

@test "filter_implementation_files excludes .claude/ files" {
    local result
    result=$(printf '%s\n' ".claude/scripts/orchestrator.sh" "src/app.ts" ".claude/config/platform.sh" | filter_implementation_files)
    [[ "$result" == *"src/app.ts"* ]]
    [[ "$result" != *".claude/"* ]]
}

@test "filter_implementation_files excludes docs/ files" {
    local result
    result=$(printf '%s\n' "docs/README.md" "src/index.ts" "docs/architecture.md" | filter_implementation_files)
    [[ "$result" == *"src/index.ts"* ]]
    [[ "$result" != *"docs/"* ]]
}

@test "filter_implementation_files excludes config file extensions" {
    local result
    result=$(printf '%s\n' "package.json" "config.yaml" "src/app.ts" "README.md" "docker-compose.yml" | filter_implementation_files)
    [[ "$result" == *"src/app.ts"* ]]
    [[ "$result" != *".json"* ]]
    [[ "$result" != *".yaml"* ]]
    [[ "$result" != *".md"* ]]
    [[ "$result" != *".yml"* ]]
}

@test "filter_implementation_files preserves source code files" {
    local result
    result=$(printf '%s\n' "src/routes/api.ts" "tests/unit/api.test.ts" "lib/utils.js" | filter_implementation_files)
    [[ "$result" == *"src/routes/api.ts"* ]]
    [[ "$result" == *"tests/unit/api.test.ts"* ]]
    [[ "$result" == *"lib/utils.js"* ]]
}

# =============================================================================
# _is_playwright_spec() TESTS (claude-pipeline#41)
# =============================================================================

@test "_is_playwright_spec function is defined" {
    [ "$(type -t _is_playwright_spec)" = "function" ]
}

@test "_is_playwright_spec identifies tests/e2e/ specs" {
    run _is_playwright_spec "tests/e2e/login.spec.ts"
    [ "$status" -eq 0 ]
}

@test "_is_playwright_spec identifies nested e2e/ specs" {
    run _is_playwright_spec "tests/e2e/bugs/test-killingworth.spec.ts"
    [ "$status" -eq 0 ]
}

@test "_is_playwright_spec rejects Jest test files" {
    run _is_playwright_spec "src/services/auth.test.ts"
    [ "$status" -eq 1 ]
}

@test "_is_playwright_spec rejects non-e2e spec files" {
    run _is_playwright_spec "src/components/Button.spec.ts"
    [ "$status" -eq 1 ]
}

# =============================================================================
# PLAYWRIGHT SPEC EXCLUSION FROM JEST (claude-pipeline#41)
# =============================================================================

@test "run_test_loop excludes Playwright specs from Jest command" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-playwright-split

    # Add both a Jest test and a Playwright spec
    echo "test('unit', () => {});" > math.test.ts
    mkdir -p tests/e2e
    echo "import { test } from '@playwright/test';" > tests/e2e/login.spec.ts
    git add math.test.ts tests/e2e/login.spec.ts
    git commit -q -m "add mixed test types"

    local prompt_file="$TEST_TMP/playwright_split_prompt"
    export prompt_file

    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"OK"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-playwright-split" "" "typescript"

    local captured
    captured=$(< "$prompt_file")
    # Jest command should contain the unit test
    local jest_line
    jest_line=$(echo "$captured" | grep "npx jest" || true)
    [[ "$jest_line" == *"math.test.ts"* ]]
    # Jest command should NOT contain the Playwright spec
    [[ "$jest_line" != *"login.spec.ts"* ]]
}

@test "run_test_loop logs Playwright specs as excluded from Jest" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-playwright-log

    mkdir -p tests/e2e
    echo "import { test } from '@playwright/test';" > tests/e2e/smoke.spec.ts
    echo "test('unit', () => {});" > util.test.ts
    git add tests/e2e/smoke.spec.ts util.test.ts
    git commit -q -m "add e2e and unit test"

    run_stage() {
        echo '{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"OK"}'
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-playwright-log" "" "typescript"

    # Check log for Playwright exclusion message
    grep -q "Playwright specs detected" "$LOG_FILE"
}

@test "#1448: a lone e2e/login.spec.mts is logged as a Playwright spec and gets no Jest line" {
    unset TEST_UNIT_CMD
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-1448-spec-mts

    mkdir -p e2e
    echo "import { test } from '@playwright/test';" > e2e/login.spec.mts
    git add e2e/login.spec.mts
    git commit -q -m "add mts playwright spec"

    local prompt_file="$TEST_TMP/spec_mts_prompt"
    export prompt_file
    run_stage() {
        case "$1" in
            test-iter-*)
                printf '%s' "$2" > "$prompt_file"
                echo '{"status":"success","output":{"result":"passed","summary":"ok","validation_result":"passed","validation_summary":"ok"}}'
                ;;
            *) echo '{"status":"success","output":{"result":"passed","summary":"ok"}}' ;;
        esac
    }
    export -f run_stage
    comment_issue() { :; }
    export -f comment_issue

    local exit_status=0
    run_test_loop "$TEST_TMP/repo" "feature-1448-spec-mts" "" "typescript" || exit_status=$?
    [ "$exit_status" -eq 0 ] || fail "run_test_loop should exit 0, got $exit_status"

    grep -q "Playwright specs detected (excluded from Jest): e2e/login.spec.mts" "$LOG_FILE" \
        || fail "spec not logged as Playwright; log: $(cat "$LOG_FILE")"
    expect_ok "test-iter prompt must have been captured" test -f "$prompt_file"
    expect_not_ok "no 'npx jest' may appear anywhere in the prompt" grep -q "npx jest" "$prompt_file"
    expect_ok "prompt must carry the NO SUITE COMMAND STEP 1 header" \
        grep -qF "STEP 1 — TEST EXECUTION: NO SUITE COMMAND" "$prompt_file"
}

# =============================================================================
# BATS NON-BLOCKING IN MIXED SCOPE (claude-pipeline#41)
# =============================================================================

@test "run_test_loop does not include BATS in main test_command for mixed scope" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-mixed-no-bats

    echo "export const x = 1;" > app.ts
    echo "#!/bin/bash" > deploy.sh
    git add app.ts deploy.sh
    git commit -q -m "mixed changes"

    local prompt_file="$TEST_TMP/mixed_no_bats_prompt"
    export prompt_file

    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"OK","bats_result":"passed","bats_summary":"OK"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-mixed-no-bats" "" "mixed"

    local captured
    captured=$(< "$prompt_file")
    # STEP 1 (Jest) should NOT contain run-tests.sh or bats
    local step1_cmd step1_body
    step1_cmd=$(_step1_command "$prompt_file") || fail "no STEP 1 command in prompt"
    [[ "$step1_cmd" == *"npx jest"* ]] || fail "STEP 1 is not Jest: $step1_cmd"
    # Strip the "cd <tmp>/repo && " prefix: the temp dir name may contain "bats".
    step1_body="${step1_cmd#*&& }"
    [[ "$step1_body" != *"run-tests.sh"* && "$step1_body" != *"bats"* ]] || fail \
        "BATS leaked into STEP 1: $step1_cmd"
    # But BATS should appear as STEP 1c (informational)
    [[ "$captured" == *"STEP 1c"* ]]
    [[ "$captured" == *"informational only"* ]]
}

@test "run_test_loop includes BATS section as non-blocking for mixed scope" {
    local func_def
    func_def=$(declare -f run_test_loop)

    # Must reference bats_section or bats_result
    [[ "$func_def" == *"bats_section"* ]]
    [[ "$func_def" == *"bats_result"* ]]
}

# =============================================================================
# FILTERED CHANGED FILES IN VALIDATION (claude-pipeline#41)
# =============================================================================

@test "run_test_loop filters .claude/ files from validation scope" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-filtered-validation

    echo "export const x = 1;" > app.ts
    mkdir -p .claude/scripts
    echo "#!/bin/bash" > .claude/scripts/helper.sh
    git add app.ts .claude/scripts/helper.sh
    git commit -q -m "app + pipeline"

    local prompt_file="$TEST_TMP/filtered_validation_prompt"
    export prompt_file

    run_stage() {
        local stage_name="$1"
        local prompt="$2"
        case "$stage_name" in
            test-iter-*)
                printf '%s' "$prompt" > "$prompt_file"
                echo '{"result":"passed","summary":"Tests passed","validation_result":"passed","validation_summary":"OK"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-filtered-validation" "" "typescript"

    local captured
    captured=$(< "$prompt_file")
    # Validation scope should contain app.ts but NOT .claude/ files
    [[ "$captured" == *"app.ts"* ]]
    [[ "$captured" != *".claude/scripts/helper.sh"* ]]
}

# =============================================================================
# COMPLEXITY PASSTHROUGH TO FIX STAGES IN TEST LOOP
# =============================================================================

@test "run_test_loop passes complexity arg to fix-tests run_stage call" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-fix-tests-complexity

    # Add a test file so scope is 'typescript' (not config-only)
    echo "test('x', () => expect(1).toBe(1));" > app.test.ts
    git add app.test.ts
    git commit -q -m "add test file"

    local complexity_file="$TEST_TMP/fix_tests_complexity"
    export complexity_file

    run_stage() {
        local stage_name="$1"
        local complexity_arg="$5"
        case "$stage_name" in
            test-iter-*)
                # Return failed with a PR-introduced failure to trigger fix-tests path
                echo '{"status":"success","output":{"result":"failed","summary":"1 test failed","failures":[{"test":"app.test.ts > x","error":"Expected 2"}],"validation_result":"skipped","validation_summary":""}}'
                ;;
            fix-tests-iter-*)
                # Capture the complexity arg passed to run_stage
                printf '%s' "$complexity_arg" > "$complexity_file"
                echo '{"status":"success","summary":"Fixed"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    # Pass complexity "L" as arg 5 to run_test_loop.
    # Max iterations uses soft-fail (DEGRADED_STAGES + break), but we still
    # run in a subshell for isolation.
    # The fix-tests stage runs before convergence triggers, so the complexity file is written.
    ( run_test_loop "$TEST_TMP/repo" "feature-fix-tests-complexity" "" "typescript" "L" ) || true

    [[ -f "$complexity_file" ]] || fail "fix-tests stage was not called"
    local captured_complexity
    captured_complexity=$(< "$complexity_file")
    [ "$captured_complexity" = "L" ] || fail "Expected complexity 'L' passed to fix-tests run_stage, got '$captured_complexity'"
}

@test "run_test_loop passes complexity arg to fix-test-quality run_stage call" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-fix-test-quality-complexity

    # Add a test file so scope is 'typescript' (not config-only)
    echo "test('y', () => expect(1).toBe(1));" > svc.test.ts
    git add svc.test.ts
    git commit -q -m "add test file"

    local complexity_file="$TEST_TMP/fix_test_quality_complexity"
    export complexity_file

    run_stage() {
        local stage_name="$1"
        local complexity_arg="$5"
        case "$stage_name" in
            test-iter-*)
                # Tests passed but validation failed — triggers fix-test-quality path
                echo '{"status":"success","output":{"result":"passed","summary":"Tests passed","validation_result":"failed","validation_summary":"Missing assertions","validation_issues":"Add assertion coverage"}}'
                ;;
            fix-test-quality-iter-*)
                # Capture the complexity arg passed to run_stage
                printf '%s' "$complexity_arg" > "$complexity_file"
                echo '{"status":"success","summary":"Fixed"}'
                ;;
        esac
    }
    export -f run_stage

    comment_issue() { :; }
    export -f comment_issue

    # Pass complexity "M" as arg 5 to run_test_loop.
    # Run in a subshell for isolation (max iterations uses soft-fail via DEGRADED_STAGES).
    ( run_test_loop "$TEST_TMP/repo" "feature-fix-test-quality-complexity" "" "typescript" "M" ) || true

    [[ -f "$complexity_file" ]] || fail "fix-test-quality stage was not called"
    local captured_complexity
    captured_complexity=$(< "$complexity_file")
    [ "$captured_complexity" = "M" ] || fail "Expected complexity 'M' passed to fix-test-quality run_stage, got '$captured_complexity'"
}

# =============================================================================
# RTK-REWRITE HOOK BEHAVIORAL TESTS (issue-381)
# Tests for .claude/hooks/rtk-rewrite.sh — the opt-in RTK command-rewrite hook.
# Hook contract:
#   - Reads PreToolUse JSON from stdin: {"tool_name":"Bash","tool_input":{"command":"..."}}
#   - No-ops (exit 0, empty stdout) when RTK_ENABLED != 1 or rtk binary is absent
#   - When enabled, rewrites allowlisted commands by prepending "rtk" and outputs
#     modified tool_input JSON; passes parse-sensitive and non-allowlisted commands
#     through unchanged (exit 0, empty stdout)
# =============================================================================

_rtk_hook() {
    echo "${BATS_TEST_DIRNAME}/../../hooks/rtk-rewrite.sh"
}

_rtk_bash_input() {
    local cmd="$1"
    printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$cmd"
}

_rtk_mock_bin() {
    mkdir -p "$TEST_TMP/bin"
    cat > "$TEST_TMP/bin/rtk" << 'EOF'
#!/usr/bin/env bash
echo "rtk-mock: $*"
EOF
    chmod +x "$TEST_TMP/bin/rtk"
}

@test "rtk-rewrite.sh hook file exists" {
    [[ -f "$(_rtk_hook)" ]]
}

@test "rtk-rewrite.sh hook is executable" {
    [[ -x "$(_rtk_hook)" ]]
}

@test "rtk-rewrite hook no-ops when RTK_ENABLED is unset" {
    local out exit_code
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"git status"}}' \
        | env -u RTK_ENABLED bash "$(_rtk_hook)" 2>/dev/null)
    exit_code=$?
    [ "$exit_code" -eq 0 ]
    [[ -z "$out" ]]
}

@test "rtk-rewrite hook no-ops when RTK_ENABLED=0" {
    local out exit_code
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"git status"}}' \
        | RTK_ENABLED=0 bash "$(_rtk_hook)" 2>/dev/null)
    exit_code=$?
    [ "$exit_code" -eq 0 ]
    [[ -z "$out" ]]
}

@test "rtk-rewrite hook no-ops when rtk binary absent even if RTK_ENABLED=1" {
    local out exit_code
    # Use a PATH that contains no rtk binary
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"git status"}}' \
        | RTK_ENABLED=1 PATH="/usr/bin:/bin" bash "$(_rtk_hook)" 2>/dev/null)
    exit_code=$?
    [ "$exit_code" -eq 0 ]
    [[ -z "$out" ]]
}

@test "rtk-rewrite hook no-ops for non-Bash tool calls" {
    _rtk_mock_bin
    local out exit_code
    out=$(printf '{"tool_name":"Read","tool_input":{"file_path":"/etc/hosts"}}' \
        | RTK_ENABLED=1 PATH="$TEST_TMP/bin:$PATH" bash "$(_rtk_hook)" 2>/dev/null)
    exit_code=$?
    [ "$exit_code" -eq 0 ]
    [[ -z "$out" ]]
}

@test "rtk-rewrite hook rewrites 'git status' when enabled and rtk present" {
    _rtk_mock_bin
    local out
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"git status"}}' \
        | RTK_ENABLED=1 PATH="$TEST_TMP/bin:$PATH" bash "$(_rtk_hook)" 2>/dev/null)
    [ $? -eq 0 ]
    [[ "$out" == *"rtk git status"* ]]
}

@test "rtk-rewrite hook rewrites 'git diff' when enabled and rtk present" {
    _rtk_mock_bin
    local out
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"git diff HEAD"}}' \
        | RTK_ENABLED=1 PATH="$TEST_TMP/bin:$PATH" bash "$(_rtk_hook)" 2>/dev/null)
    [ $? -eq 0 ]
    [[ "$out" == *"rtk git diff"* ]]
}

@test "rtk-rewrite hook rewrites 'ls' when enabled and rtk present" {
    _rtk_mock_bin
    local out
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"ls -la"}}' \
        | RTK_ENABLED=1 PATH="$TEST_TMP/bin:$PATH" bash "$(_rtk_hook)" 2>/dev/null)
    [ $? -eq 0 ]
    [[ "$out" == *"rtk ls"* ]]
}

@test "rtk-rewrite hook rewrites 'grep' when enabled and rtk present" {
    _rtk_mock_bin
    local out
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"grep -r pattern src/"}}' \
        | RTK_ENABLED=1 PATH="$TEST_TMP/bin:$PATH" bash "$(_rtk_hook)" 2>/dev/null)
    [ $? -eq 0 ]
    [[ "$out" == *"rtk grep"* ]]
}

@test "rtk-rewrite hook rewrites 'find' when enabled and rtk present" {
    _rtk_mock_bin
    local out
    # Use printf '%s' so the embedded \" escapes survive as literal backslash-quote
    # (a format-string printf drops them, yielding invalid JSON the hook rejects).
    out=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"find . -name \"*.ts\""}}' \
        | RTK_ENABLED=1 PATH="$TEST_TMP/bin:$PATH" bash "$(_rtk_hook)" 2>/dev/null)
    [ $? -eq 0 ]
    [[ "$out" == *"rtk find"* ]]
}

@test "rtk-rewrite hook passes through non-allowlisted commands unchanged" {
    _rtk_mock_bin
    local out exit_code
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"npm run build"}}' \
        | RTK_ENABLED=1 PATH="$TEST_TMP/bin:$PATH" bash "$(_rtk_hook)" 2>/dev/null)
    exit_code=$?
    [ "$exit_code" -eq 0 ]
    [[ -z "$out" ]]
}

@test "rtk-rewrite hook passes through commands piped to jq (parse-sensitive)" {
    _rtk_mock_bin
    local out exit_code
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"git status | jq ."}}' \
        | RTK_ENABLED=1 PATH="$TEST_TMP/bin:$PATH" bash "$(_rtk_hook)" 2>/dev/null)
    exit_code=$?
    [ "$exit_code" -eq 0 ]
    [[ -z "$out" ]]
}

@test "rtk-rewrite hook passes through commands piped to gh (parse-sensitive)" {
    _rtk_mock_bin
    local out exit_code
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"git log | gh api /repos"}}' \
        | RTK_ENABLED=1 PATH="$TEST_TMP/bin:$PATH" bash "$(_rtk_hook)" 2>/dev/null)
    exit_code=$?
    [ "$exit_code" -eq 0 ]
    [[ -z "$out" ]]
}

@test "rtk-rewrite hook outputs valid JSON when rewriting a command" {
    _rtk_mock_bin
    local out
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"git status"}}' \
        | RTK_ENABLED=1 PATH="$TEST_TMP/bin:$PATH" bash "$(_rtk_hook)" 2>/dev/null)
    [ $? -eq 0 ]
    [[ -n "$out" ]]
    # Output must be valid JSON parseable by python3 or jq
    if command -v python3 &>/dev/null; then
        python3 -c "import json,sys; json.loads(sys.stdin.read())" <<< "$out"
    elif command -v jq &>/dev/null; then
        jq . <<< "$out" > /dev/null
    fi
}

# =============================================================================
# ISSUE #872: A SPEC-ONLY DIFF MUST TRIGGER e2e_verify, AND THE STAGE MUST
# EXECUTE THE SPEC RATHER THAN ASK AN AGENT TO
#
# The skip guard in run_parallel_post_task_stages() consulted
# _diff_includes_frontend_paths() alone, which reads FRONTEND_PATH_PATTERNS.
# A PR whose only relevant change is a brand-new tests/e2e/** spec matches no
# frontend path, so the stage was skipped on exactly the PRs that ship an
# unproven spec -- five consecutive ones on a consumer repo, every spec first
# executing in that repo's own CI ~25 minutes after the PR opened and every
# one failing there.  When the stage DID run, a 10-turn haiku agent hit
# max_turns in ~90s with tests_run 0 and the run continued to merge anyway,
# because "degraded" was not a blocking state.
# =============================================================================

@test "_matches_e2e_spec_pattern matches specs under the default tests/e2e pattern" {
    export TEST_E2E_PATH_PATTERNS="tests/e2e/*"

    expect_ok "a top-level spec must match" \
        _matches_e2e_spec_pattern "tests/e2e/login.spec.ts"
    expect_ok "a nested spec must match" \
        _matches_e2e_spec_pattern "tests/e2e/flows/checkout.spec.ts"
    expect_not_ok "a src file must not match" \
        _matches_e2e_spec_pattern "src/app/page.tsx"
    expect_not_ok "a unit test outside the pattern must not match" \
        _matches_e2e_spec_pattern "tests/unit/login.test.ts"
}

@test "_matches_e2e_spec_pattern honours a multi-pattern list and never matches when unset" {
    export TEST_E2E_PATH_PATTERNS="tests/e2e/*|cypress/e2e/*"
    expect_ok "the second pattern must be reachable" \
        _matches_e2e_spec_pattern "cypress/e2e/smoke.cy.ts"

    export TEST_E2E_PATH_PATTERNS=""
    expect_not_ok "an empty pattern list must never match" \
        _matches_e2e_spec_pattern "tests/e2e/login.spec.ts"
}

# Regression guard mirroring the #650 glob-corruption bug: without the
# `set -f` around the unquoted pattern expansion, bash pathname-expands each
# pattern against real files in the cwd, replacing "tests/e2e/*" with the
# spec that already exists on disk -- so a DIFFERENT, newly added spec stops
# matching and the stage goes back to being skipped.
@test "_matches_e2e_spec_pattern is not corrupted by on-disk files under the pattern prefix" {
    cd "$TEST_TMP/repo"
    mkdir -p tests/e2e
    touch tests/e2e/already-here.spec.ts

    export TEST_E2E_PATH_PATTERNS="tests/e2e/*"
    expect_ok "a newly added spec must still match with siblings on disk" \
        _matches_e2e_spec_pattern "tests/e2e/brand-new.spec.ts"
}

@test "_diff_includes_e2e_spec_paths sees a spec added on the branch and ignores a non-spec diff" {
    cd "$TEST_TMP/repo"
    export TEST_E2E_PATH_PATTERNS="tests/e2e/*"

    git checkout -q -b feature-issue-872-diff-nonspec
    mkdir -p src
    printf 'export const a = 1;\n' > src/thing.ts
    git add src/thing.ts
    git commit -q -m "add a ts file"
    expect_not_ok "a diff with no spec must not trigger" \
        _diff_includes_e2e_spec_paths "main"

    git checkout -q main
    git checkout -q -b feature-issue-872-diff-spec
    mkdir -p tests/e2e
    printf 'test("smoke", async () => {});\n' > tests/e2e/smoke.spec.ts
    git add tests/e2e/smoke.spec.ts
    git commit -q -m "add e2e smoke spec"
    expect_ok "a diff that adds a spec must trigger" \
        _diff_includes_e2e_spec_paths "main"
}

# AC1 (end to end): the real skip guard, driven with FRONTEND_PATH_PATTERNS
# empty -- exactly the consumer configuration where every spec-adding PR was
# silently skipped.
@test "run_parallel_post_task_stages runs e2e_verify for a diff whose only change is a new tests/e2e spec" {
    export FRONTEND_PATH_PATTERNS=""
    export TEST_E2E_PATH_PATTERNS="tests/e2e/*"
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-872-spec-only
    mkdir -p tests/e2e
    printf 'test("smoke", async () => {});\n' > tests/e2e/smoke.spec.ts
    git add tests/e2e/smoke.spec.ts
    git commit -q -m "add e2e smoke spec"

    local scope
    scope=$(detect_change_scope "." "main")
    expect_glob "$scope" "typescript" \
        "a lone .ts spec classifies as typescript, so scope alone can never run e2e_verify"

    local calls_file="$TEST_TMP/e2e-872-spec-only-calls.txt"
    _install_e2e_stage_spies "$calls_file"
    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        printf '%s' '{"output":{"result":"passed","summary":"ok","tests_run":2,"tests_passed":2,"tests_failed":0}}'
    }

    local -a DEGRADED_STAGES=()
    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-872-spec-only" "$scope" "minimal" "S" || exit_code=$?
    expect_glob "$exit_code" "0" "run_parallel_post_task_stages must return 0"

    local sequence
    sequence=$(tr '\n' ' ' < "$calls_file")
    expect_glob "$sequence" \
        '*started:e2e_verify*run_stage:e2e-verify*completed:e2e_verify*' \
        "e2e_verify must run for a spec-only diff. Calls: $sequence"
    # The skip branches all emit started immediately followed by completed
    # with no run_stage between them.  Written as an explicit `exit 1`
    # rather than `[[ ... ]]` or `! grep`: a bare test in the middle of a
    # bats body is inert, and `!` is exempt from errexit (#854).
    if [[ "$sequence" == *'started:e2e_verify completed:e2e_verify'* ]]; then
        printf 'FAIL: a skip branch fired for a spec-only diff.\n  calls: %s\n' \
            "$sequence" >&2
        exit 1
    fi
}

# Negative control for AC1: the new trigger must not run e2e_verify for a
# diff that touches no spec and no frontend path.  Without this, a trigger
# that fired unconditionally would satisfy the test above.
@test "run_parallel_post_task_stages still skips e2e_verify when the diff has neither a frontend path nor a spec" {
    export FRONTEND_PATH_PATTERNS=""
    export TEST_E2E_PATH_PATTERNS="tests/e2e/*"
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-872-no-spec
    mkdir -p src
    printf 'export const a = 1;\n' > src/thing.ts
    git add src/thing.ts
    git commit -q -m "add a ts file"

    local calls_file="$TEST_TMP/e2e-872-no-spec-calls.txt"
    _install_e2e_stage_spies "$calls_file"
    run_stage() {
        printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"
        printf '%s' '{"output":{"result":"passed","summary":"ok","tests_run":1,"tests_passed":1,"tests_failed":0}}'
    }

    local -a DEGRADED_STAGES=()
    local exit_code=0
    run_parallel_post_task_stages \
        "feature-issue-872-no-spec" "typescript" "minimal" "S" || exit_code=$?
    expect_glob "$exit_code" "0" "run_parallel_post_task_stages must return 0"

    local sequence
    sequence=$(tr '\n' ' ' < "$calls_file")
    expect_glob "$sequence" '*started:e2e_verify completed:e2e_verify*' \
        "expected the skip branch for a diff with no spec and no frontend path. Calls: $sequence"
}

# -----------------------------------------------------------------------
# AC2: the stage executes the spec itself and reads the runner's own counts
# -----------------------------------------------------------------------

@test "_parse_e2e_report_counts reads a Playwright summary" {
    local out counts
    out=$(printf '%s\n' \
        "Running 3 tests using 1 worker" \
        "  1 failed" \
        "    tests/e2e/smoke.spec.ts:3:1 > smoke" \
        "  2 passed (4.2s)")

    counts=$(_parse_e2e_report_counts "$out")
    expect_glob "$counts" "3 2 1" \
        "expected 'run passed failed' = '3 2 1' from the Playwright summary"
}

@test "_parse_e2e_report_counts counts a flaky test as run and passed, never as failed" {
    local counts
    counts=$(_parse_e2e_report_counts "$(printf '%s\n' \
        "  1 flaky" "  2 passed (4.2s)")")
    expect_glob "$counts" "3 3 0" \
        "a flaky test passed on retry: it must count toward run+passed only"
}

@test "_parse_e2e_report_counts reads a Jest/Vitest summary" {
    local counts
    counts=$(_parse_e2e_report_counts "$(printf '%s\n' \
        "Test Suites: 1 failed, 1 passed, 2 total" \
        "Tests:       1 failed, 2 passed, 3 total" \
        "Time:        4.2 s")")
    expect_glob "$counts" "3 2 1" \
        "expected 'run passed failed' = '3 2 1' from the Jest summary"
}

@test "_parse_e2e_report_counts fails rather than inventing counts when there is no summary" {
    expect_not_ok "a crash with no summary must not parse" \
        _parse_e2e_report_counts \
        "Error: browserType.launch: Executable doesn't exist"
}

# Writes a fake E2E runner to $1 that prints the lines in $3.. and exits $2.
_write_e2e_stub() {
    local path="$1" rc="$2"
    shift 2
    {
        printf '#!/usr/bin/env bash\n'
        local line
        for line in "$@"; do
            printf 'printf %%s\\\\n %q\n' "$line"
        done
        printf 'exit %s\n' "$rc"
    } > "$path"
    chmod +x "$path"
}

@test "_e2e_direct_verify runs the command and reports the runner's own counts" {
    log_warn() { :; }
    local stub="$TEST_TMP/e2e-stub-pass.sh"
    _write_e2e_stub "$stub" 0 "Running 2 tests using 1 worker" "  2 passed (1.0s)"

    local json
    json=$(_e2e_direct_verify "$stub" "$TEST_TMP/e2e-direct.log")

    expect_glob "$(printf '%s' "$json" | jq -r '.output.result')" "passed" \
        "a clean run must report passed"
    expect_glob "$(printf '%s' "$json" | jq -r '.output.tests_run')" "2" \
        "tests_run must come from the runner's summary"
    expect_glob "$(printf '%s' "$json" | jq -r '.output.tests_failed')" "0" \
        "tests_failed must come from the runner's summary"
    expect_ok "the raw runner output must be written to the log path" \
        test -s "$TEST_TMP/e2e-direct.log"
}

@test "_e2e_direct_verify reports failed with the runner's failure count" {
    log_warn() { :; }
    local stub="$TEST_TMP/e2e-stub-fail.sh"
    _write_e2e_stub "$stub" 1 "  1 failed" "  2 passed (1.0s)"

    local json
    json=$(_e2e_direct_verify "$stub" "")
    expect_glob "$(printf '%s' "$json" | jq -r '.output.result')" "failed" \
        "a run with counted failures must report failed"
    expect_glob "$(printf '%s' "$json" | jq -r '.output.tests_failed')" "1" \
        "tests_failed must be the runner's own count"
}

@test "_e2e_direct_verify reports unmeasured when the runner executed nothing" {
    log_warn() { :; }
    local stub="$TEST_TMP/e2e-stub-zero.sh"
    _write_e2e_stub "$stub" 0 "  0 passed (0.4s)"

    local json
    json=$(_e2e_direct_verify "$stub" "")
    expect_glob "$(printf '%s' "$json" | jq -r '.output.result')" "unmeasured" \
        "zero tests executed is not a pass"
}

@test "_e2e_direct_verify reports unmeasured when the runner exits non-zero without counting a failure" {
    log_warn() { :; }
    local stub="$TEST_TMP/e2e-stub-broken.sh"
    _write_e2e_stub "$stub" 1 "  2 passed (1.0s)"

    local json
    json=$(_e2e_direct_verify "$stub" "")
    expect_glob "$(printf '%s' "$json" | jq -r '.output.result')" "unmeasured" \
        "a non-zero exit with no counted failure is an unfinished run"
}

@test "_e2e_direct_verify returns non-zero so the caller can fall back to the agent" {
    log_warn() { :; }
    local stub="$TEST_TMP/e2e-stub-unparseable.sh"
    _write_e2e_stub "$stub" 1 "Error: browserType.launch: Executable doesn't exist"

    expect_not_ok "an unparseable report must not produce a verdict" \
        _e2e_direct_verify "$stub" ""
}

# AC2 end to end: with a stubbed TEST_E2E_CMD the stage runs the command
# itself, reports the runner's counts, and never spends an agent turn.
@test "e2e_verify executes TEST_E2E_CMD directly and does not call the agent when the report parses" {
    export FRONTEND_PATH_PATTERNS=""
    export TEST_E2E_PATH_PATTERNS="tests/e2e/*"
    export BASE_BRANCH=main
    export E2E_DIRECT_EXEC=1
    unset RESUME_MODE

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-872-direct
    mkdir -p tests/e2e
    printf 'test("smoke", async () => {});\n' > tests/e2e/smoke.spec.ts
    git add tests/e2e/smoke.spec.ts
    git commit -q -m "add e2e smoke spec"

    local stub="$TEST_TMP/e2e-stub-integration.sh"
    _write_e2e_stub "$stub" 0 "Running 2 tests using 1 worker" "  2 passed (1.0s)"
    export TEST_E2E_CMD="$stub"

    local calls_file="$TEST_TMP/e2e-872-direct-calls.txt"
    _install_e2e_stage_spies "$calls_file"
    run_stage() { printf 'run_stage:%s\n' "$1" >> "$E2E_SPY_CALLS"; }

    local -a DEGRADED_STAGES=()
    local exit_code=0
    # Scope "frontend" so the direct-executor coverage does not depend on
    # the spec-diff trigger fix — each fix must be revertible on its own
    # and show up as a distinct failure.
    run_parallel_post_task_stages \
        "feature-issue-872-direct" "frontend" "minimal" "S" || exit_code=$?
    expect_glob "$exit_code" "0" "run_parallel_post_task_stages must return 0"

    local sequence
    sequence=$(tr '\n' ' ' < "$calls_file")
    expect_glob "$sequence" '*started:e2e_verify*completed:e2e_verify*' \
        "the stage must still run. Calls: $sequence"
    refute grep -q '^run_stage:e2e-verify$' "$calls_file"
    expect_ok "the direct runner's output must be captured" \
        test -s "$LOG_BASE/e2e-verify-direct.log"
    expect_glob "${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}" "" \
        "a measured pass must record no degraded marker"
}

# AC2 (second half): "completed" must be impossible with tests_run == 0 once
# the branch changes a spec.  #763 AC4 deliberately lets a genuine zero-spec
# run stand as a pass; that exemption cannot hold when the diff adds the very
# spec that did not run.
@test "e2e_verify cannot complete with tests_run == 0 when the branch changes a spec" {
    export FRONTEND_PATH_PATTERNS=""
    export TEST_E2E_PATH_PATTERNS="tests/e2e/*"
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-872-zero-run
    mkdir -p tests/e2e
    printf 'test("smoke", async () => {});\n' > tests/e2e/smoke.spec.ts
    git add tests/e2e/smoke.spec.ts
    git commit -q -m "add e2e smoke spec"

    # Only the side-effecting collaborators are stubbed: set_stage_completed
    # and update_stage stay real so the persisted status is the thing under
    # test (same idiom as the #763 persistence test above).
    is_stage_completed()       { return 1; }
    log()                      { :; }
    log_warn()                 { :; }
    log_error()                { :; }
    comment_issue()            { :; }
    verify_on_feature_branch() { return 0; }
    rebuild_and_health_check() {
        printf '%s' '{"rebuild":"skipped","health":"skipped","elapsed_secs":0}'
    }
    _build_targeted_e2e_cmd()  { printf '%s' "$TEST_E2E_CMD"; }

    # The observed payload: the agent hit max_turns and self-reported a
    # pass over zero tests.
    run_stage() {
        case "$1" in
            e2e-verify)
                printf '%s' '{"output":{"result":"passed","summary":"Reached maximum number of turns (10)","tests_run":0,"tests_passed":0,"tests_failed":0}}'
                ;;
            *) fail "unexpected run_stage call '$1'" ;;
        esac
    }

    local -a DEGRADED_STAGES=()
    local exit_code=0
    # Scope "frontend" deliberately: the stage would run on the scope gate
    # alone, so this test covers the zero-run classification and the
    # blocking marker INDEPENDENTLY of the spec-diff trigger. Reverting one
    # fix must not be masked by the other still being in place.
    run_parallel_post_task_stages \
        "feature-issue-872-zero-run" "frontend" "minimal" "S" || exit_code=$?
    expect_glob "$exit_code" "0" "run_parallel_post_task_stages must return 0"

    local stage_status
    stage_status=$(jq -r '.stages.e2e_verify.status' "$STATUS_FILE")
    expect_glob "$stage_status" "degraded" \
        "a zero-test run on a spec-adding branch must not persist as completed"
    expect_glob "${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}" \
        "*e2e_verify:blocking:spec_changed*" \
        "the merge-blocking marker must be recorded. Got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"
}

# Guard on the narrowing: the #763 zero-spec exemption must survive for a
# branch that changes no spec, so this fix cannot be mistaken for a blanket
# "tests_run == 0 is always a failure" rule.
@test "a zero-test e2e_verify still passes when the branch changes no spec" {
    export FRONTEND_PATH_PATTERNS=""
    export TEST_E2E_PATH_PATTERNS="tests/e2e/*"
    export TEST_E2E_CMD="npx playwright test"
    export BASE_BRANCH=main
    unset RESUME_MODE

    cd "$TEST_TMP/repo"
    git checkout -q -b feature-issue-872-zero-run-nospec
    mkdir -p src
    printf 'export const a = 1;\n' > src/thing.ts
    git add src/thing.ts
    git commit -q -m "add a ts file"

    is_stage_completed()       { return 1; }
    log()                      { :; }
    log_warn()                 { :; }
    log_error()                { :; }
    comment_issue()            { :; }
    verify_on_feature_branch() { return 0; }
    rebuild_and_health_check() {
        printf '%s' '{"rebuild":"skipped","health":"skipped","elapsed_secs":0}'
    }
    _build_targeted_e2e_cmd()  { printf '%s' "$TEST_E2E_CMD"; }
    run_stage() {
        printf '%s' '{"output":{"result":"passed","summary":"No E2E specs matched this change.","tests_run":0,"tests_passed":0,"tests_failed":0}}'
    }

    local -a DEGRADED_STAGES=()
    local exit_code=0
    # scope "frontend" so the stage runs on the scope gate alone.
    run_parallel_post_task_stages \
        "feature-issue-872-zero-run-nospec" "frontend" "minimal" "S" \
        || exit_code=$?
    expect_glob "$exit_code" "0" "run_parallel_post_task_stages must return 0"

    local stage_status
    stage_status=$(jq -r '.stages.e2e_verify.status' "$STATUS_FILE")
    # #1331: a diff that changes no spec has nothing to run, so the stage
    # is skipped rather than completing with zero tests.
    expect_glob "$stage_status" "skipped" \
        "a non-spec diff skips e2e_verify (#1331)"
    expect_glob "${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}" "" \
        "no blocking marker for a branch that changes no spec"
}

# _build_targeted_e2e_cmd appends the changed specs straight from
# `git diff --name-only`, one per LINE. That is harmless in an agent prompt
# but a newline is a command separator to `bash -c`, so the direct executor
# must fold the command back onto one line — otherwise only the first spec
# is ever passed to the runner and the rest are run as commands of their own.
@test "_e2e_direct_verify runs a multi-spec targeted command as a single invocation" {
    log_warn() { :; }
    local stub="$TEST_TMP/e2e-stub-args.sh"
    cat > "$stub" <<'STUB'
#!/usr/bin/env bash
printf 'args: %s\n' "$*"
printf '  %d passed (1.0s)\n' "$#"
STUB
    chmod +x "$stub"

    local specs cmd
    specs=$(printf '%s\n%s' "tests/e2e/a.spec.ts" "tests/e2e/b.spec.ts")
    cmd=$(printf '%s -- %s' "$stub" "$specs")

    local json
    json=$(_e2e_direct_verify "$cmd" "")

    # The stub reports its own argc as the passed count: 3 ("--" plus both
    # specs) when the command survived intact, 2 if the newline split it.
    expect_glob "$(printf '%s' "$json" | jq -r '.output.tests_run')" "3" \
        "every changed spec must reach the runner in one invocation"
}

# Real-repo coverage for _build_targeted_e2e_cmd: no stubbed git, the
# command it builds is executed through bash -c to prove each spec path
# arrives as exactly one argument.
_run_built_e2e_cmd() {
	local cmd="$1"
	bash -c "$cmd"
}

@test "_build_targeted_e2e_cmd passes spec paths with spaces and UTF-8 as single args" {
	log() { :; }
	log_warn() { :; }
	cd "$TEST_TMP/repo"
	local stub="$TEST_TMP/argv-stub.sh"
	printf '#!/usr/bin/env bash\nfor a in "$@"; do printf "[%%s]\\n" "$a"; done\n' \
		> "$stub"
	chmod +x "$stub"
	export TEST_E2E_CMD="$stub"

	git checkout -q -b feature-1153-e2e-paths main
	mkdir -p tests/e2e
	printf 'x\n' > "tests/e2e/with space.spec.ts"
	printf 'x\n' > "tests/e2e/"$'caf\xc3\xa9'".spec.ts"
	printf 'x\n' > "tests/e2e/plain.spec.ts"
	git add tests/e2e
	git commit -q -m "add specs"

	local cmd out
	cmd=$(_build_targeted_e2e_cmd main)
	[[ "$cmd" != *$'\n'* ]]
	out=$(_run_built_e2e_cmd "$cmd")
	[[ "$out" == *"[--]"* ]]
	[[ "$out" == *"[tests/e2e/with space.spec.ts]"* ]]
	[[ "$out" == *"[tests/e2e/café.spec.ts]"* ]]
	[[ "$out" == *"[tests/e2e/plain.spec.ts]"* ]]
}

@test "_build_targeted_e2e_cmd keeps semicolon, substitution, quote and newline names as one argument each and runs nothing" {
	log() { :; }
	log_warn() { :; }
	cd "$TEST_TMP/repo"
	local argv_file="$TEST_TMP/argv.out"
	local stub="$TEST_TMP/argv-nul-stub.sh"
	printf '#!/usr/bin/env bash\nprintf "%%s\\0" "$@" > "%s"\n' \
		"$argv_file" > "$stub"
	chmod +x "$stub"
	export TEST_E2E_CMD="$stub"

	git checkout -q -b feature-1189-e2e-hostile main
	mkdir -p tests/e2e
	local -a names=(
		'tests/e2e/a;touch SEMI_RAN;b.spec.ts'
		'tests/e2e/$(touch SUBST_RAN).spec.ts'
		'tests/e2e/`touch TICK_RAN`.spec.ts'
		"tests/e2e/it's \"q\".spec.ts"
		$'tests/e2e/line\nbreak.spec.ts'
	)
	local name
	for name in "${names[@]}"; do
		printf 'x\n' > "$name"
	done
	git add tests/e2e
	git commit -q -m "add hostile specs"

	local cmd
	cmd=$(_build_targeted_e2e_cmd main)
	[[ "$cmd" != *$'\n'* ]]
	_run_built_e2e_cmd "$cmd"

	local -a got=()
	while IFS= read -r -d '' name; do
		got+=("$name")
	done < "$argv_file"

	# "--" plus exactly one argument per spec
	[[ "${#got[@]}" -eq $((${#names[@]} + 1)) ]]
	[[ "${got[0]}" == "--" ]]
	local expected found
	for expected in "${names[@]}"; do
		found=false
		for name in "${got[@]:1}"; do
			[[ "$name" == "$expected" ]] && found=true
		done
		[[ "$found" == true ]] || {
			printf 'missing argument: %q\n' "$expected" >&2
			return 1
		}
	done

	# Nothing in a name was executed
	[[ ! -e SEMI_RAN && ! -e SUBST_RAN && ! -e TICK_RAN ]]
	[[ ! -e tests/e2e/SEMI_RAN && ! -e tests/e2e/SUBST_RAN ]]
	[[ ! -e tests/e2e/TICK_RAN ]]
}

@test "_build_targeted_e2e_cmd returns the full command when no spec changed" {
	log() { :; }
	log_warn() { :; }
	cd "$TEST_TMP/repo"
	export TEST_E2E_CMD="npx playwright test"
	git checkout -q -b feature-1153-e2e-nospec main
	printf 'x\n' > other.txt
	git add other.txt
	git commit -q -m "non-spec"

	local cmd
	cmd=$(_build_targeted_e2e_cmd main)
	[[ "$cmd" == "npx playwright test" ]]
}

@test "_build_targeted_e2e_cmd falls back to the full command when git diff fails" {
	log() { :; }
	local warned="$TEST_TMP/warned"
	log_warn() { printf '%s\n' "$*" >> "$warned"; }
	cd "$TEST_TMP/repo"
	export TEST_E2E_CMD="npx playwright test"

	local cmd
	cmd=$(_build_targeted_e2e_cmd no-such-branch-1153)
	[[ "$cmd" == "npx playwright test" ]]
	grep -q "falling back" "$warned"
}

# =============================================================================
# Issue #965 — the blocking test loop must run the repo's real test command,
# and a runner that never started must not be laundered into "pre-existing"
# =============================================================================
#
# The reported shape: a Python consumer whose platform.sh sets
# TEST_UNIT_CMD="uv run pytest" had `npx jest --passWithNoTests
# --changedSince=main` run as its BLOCKING gate, because a .py-only diff
# classified as scope "typescript". Jest could not start, the failure was
# counted pre-existing (no changed *.test.ts files were found, which is
# always true on a Python PR), and the loop exited reporting success. The
# configured pytest ran only at the non-blocking full-suite check, whose red
# result does not block a merge — so those PRs merged with nothing behind
# them but code review.
#
# Helper: commit $1, run the real run_test_loop at scope $2, and leave the
# test-stage prompt in $prompt_file so the command under test is observable.
LOOP_PROMPT_NAME="loop_prompt_965"
_capture_loop_prompt_for() {
    local changed_file="$1" scope="$2"
    cd "$TEST_TMP/repo" || return 1

    git checkout -q -b "feature-965-$$-$RANDOM" main
    mkdir -p "$(dirname "$changed_file")"
    printf 'x\n' > "$changed_file"
    git add "$changed_file"
    git commit -q -m "add $changed_file"

    prompt_file="$TEST_TMP/$LOOP_PROMPT_NAME"
    export prompt_file

    run_stage() {
        case "$1" in
            test-iter-*)
                printf '%s' "$2" > "$prompt_file"
                echo '{"status":"success","output":{"result":"passed","summary":"ok","validation_result":"passed","validation_summary":"ok"}}'
                ;;
            *) echo '{"status":"success","output":{"result":"passed","summary":"ok"}}' ;;
        esac
    }
    export -f run_stage
    comment_issue() { :; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "$(git branch --show-current)" "" "$scope"
}

# Helper: commit file $1 with content $2 on main, so it is part of the repo
# under test rather than of the branch diff _capture_loop_prompt_for creates.
_commit_on_main() {
    local path="$1" content="$2"
    cd "$TEST_TMP/repo" || return 1

    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$content" > "$path"
    git add "$path"
    git commit -q -m "add $path"
}

# Helpers: assert which blocking command reached the test-stage prompt.
_assert_prompt_runs_jest() {
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"npx jest --passWithNoTests"* ]] || fail \
        "expected the incremental Jest command in the test prompt"
    [[ -z "${TEST_UNIT_CMD:-}" || "$captured" != *"$TEST_UNIT_CMD"* ]] \
        || fail "TEST_UNIT_CMD must not appear when Jest is the runner"
}

_assert_prompt_runs_unit_cmd() {
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"&& $TEST_UNIT_CMD"* ]] || fail \
        "expected TEST_UNIT_CMD ('$TEST_UNIT_CMD') as the blocking command"
    [[ "$captured" != *"npx jest"* ]] || fail \
        "Jest must not run when TEST_UNIT_CMD is the runner"
}

@test "#965 AC1: unknown-code scope with TEST_UNIT_CMD runs that command as the blocking gate" {
    export TEST_UNIT_CMD="uv run pytest"
    _capture_loop_prompt_for "src/app/main.py" "unknown-code"

    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"uv run pytest"* ]] || fail \
        "the blocking test command must be TEST_UNIT_CMD for unclassified" \
        "code; prompt did not mention 'uv run pytest'"
    [[ "$captured" != *"npx jest"* ]] || fail \
        "Jest must not drive the blocking gate on a Python repo"
}

@test "#965 AC1: a .py-only diff classifies as unknown-code, not typescript" {
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-965-pyscope main
    mkdir -p src
    echo "print(1)" > src/app.py
    git add src/app.py
    git commit -q -m "add python"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "unknown-code" ] || fail \
        "a Python-only diff must not report 'typescript' — that is what" \
        "routed it to Jest (#965); got '$scope'"
}

@test "#965 AC3: a TypeScript scope without TEST_UNIT_CMD keeps incremental Jest" {
    unset TEST_UNIT_CMD
    _capture_loop_prompt_for "src/lib/thing.ts" "typescript"

    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"npx jest --passWithNoTests"* ]] || fail \
        "TS consumers must keep the incremental Jest command unchanged"
    [[ "$captured" == *"--findRelatedTests src/lib/thing.ts"* ]] || fail \
        "TS scopes must target related tests of the changed source"
}

@test "#1393 AC2: a config-only diff runs no Jest and logs why" {
    unset TEST_UNIT_CMD
    rm -f "$TEST_TMP/$LOOP_PROMPT_NAME"
    run _capture_loop_prompt_for "docker-compose.yml" "typescript"

    [[ -f "$TEST_TMP/$LOOP_PROMPT_NAME" ]] || fail \
        "the helper did not write the capture file $LOOP_PROMPT_NAME; got: $output"
    local captured
    captured=$(< "$TEST_TMP/$LOOP_PROMPT_NAME")
    [[ "$captured" != *"npx jest"* ]] || fail \
        "a diff with no Jest-relevant file must not run Jest"
    [[ "$output" == *"skipping Jest"* ]] || fail \
        "the loop must log why Jest was skipped; got: $output"
    [[ "$captured" == *"NO SUITE COMMAND"* ]] || fail \
        "the test-iter prompt must be the no-suite prompt; got: $captured"
    [[ "$captured" == *"so Jest is skipped"* ]] || fail \
        "the prompt must give the Jest-skip reason; got: $captured"
    [[ "$captured" != *"BATS suite is deferred"* ]] || fail \
        "a typescript-scope config diff must not claim the BATS suite" \
        "is deferred; got: $captured"
}

@test "#1420: .mjs .cjs .mts .cts sources reach --findRelatedTests; .d.* do not" {
    unset TEST_UNIT_CMD
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-1420-exts main

    local f
    for f in a.mjs b.cjs c.mts d.cts types.d.ts types.d.mts types.d.cts; do
        printf 'x\n' > "$f"
        git add "$f"
    done
    git commit -q -m "add module-flavoured sources"

    local prompt_file="$TEST_TMP/exts_prompt"
    export prompt_file

    run_stage() {
        case "$1" in
            test-iter-*)
                printf '%s' "$2" > "$prompt_file"
                echo '{"status":"success","output":{"result":"passed","summary":"ok","validation_result":"passed","validation_summary":"ok"}}'
                ;;
            *) echo '{"status":"success","output":{"result":"passed","summary":"ok"}}' ;;
        esac
    }
    export -f run_stage
    comment_issue() { :; }
    export -f comment_issue

    local exit_status=0
    run_test_loop "$TEST_TMP/repo" "feature-1420-exts" "" "typescript" || exit_status=$?
    [ "$exit_status" -eq 0 ] || fail "run_test_loop should exit 0, got $exit_status"

    local cmd
    cmd=$(_step1_command "$prompt_file") || fail "no STEP 1 command in prompt"
    [[ "$cmd" == *"npx jest --passWithNoTests --findRelatedTests"* ]] || fail \
        "no findRelatedTests command in STEP 1: $cmd"
    for f in a.mjs b.cjs c.mts d.cts; do
        [[ "$cmd" == *"$f"* ]] || fail "$f missing from: $cmd"
    done
    [[ "$cmd" != *"types.d.ts"* ]] || fail ".d.ts leaked into: $cmd"
    [[ "$cmd" != *"types.d.mts"* ]] || fail ".d.mts leaked into: $cmd"
    [[ "$cmd" != *"types.d.cts"* ]] || fail ".d.cts leaked into: $cmd"
}

@test "#1423: a .d.ts-only diff runs no Jest" {
    unset TEST_UNIT_CMD
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-1423-dts-only main

    printf 'export type X = string;\n' > types.d.ts
    git add types.d.ts
    git commit -q -m "add declaration file only"

    local prompt_file="$TEST_TMP/dts_only_prompt"
    export prompt_file

    run_stage() {
        case "$1" in
            test-iter-*)
                printf '%s' "$2" > "$prompt_file"
                echo '{"status":"success","output":{"result":"passed","summary":"ok","validation_result":"passed","validation_summary":"ok"}}'
                ;;
            *) echo '{"status":"success","output":{"result":"passed","summary":"ok"}}' ;;
        esac
    }
    export -f run_stage
    comment_issue() { :; }
    export -f comment_issue

    local exit_status=0
    run_test_loop "$TEST_TMP/repo" "feature-1423-dts-only" "" "typescript" || exit_status=$?
    [ "$exit_status" -eq 0 ] || fail "run_test_loop should exit 0, got $exit_status"

    [[ -f "$prompt_file" ]] || fail "test-iter prompt was not captured"
    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" != *"npx jest"* ]] || fail \
        "a .d.ts-only diff must not run Jest; got: $captured"
    [[ "$captured" == *"STEP 1 — TEST EXECUTION: NO SUITE COMMAND"* ]] || fail \
        "a .d.ts-only diff must get the no-suite STEP 1; got: $captured"
    [[ "$captured" == *"so Jest is skipped"* ]] || fail \
        "the prompt must give the Jest-skip reason; got: $captured"
}

@test "#1423: a path with a space reaches --findRelatedTests escaped" {
    unset TEST_UNIT_CMD
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-1423-space main

    mkdir -p "src dir"
    printf 'x\n' > "src dir/my file.ts"
    git add "src dir/my file.ts"
    git commit -q -m "add source with a space in its path"

    local prompt_file="$TEST_TMP/space_prompt"
    export prompt_file

    run_stage() {
        case "$1" in
            test-iter-*)
                printf '%s' "$2" > "$prompt_file"
                echo '{"status":"success","output":{"result":"passed","summary":"ok","validation_result":"passed","validation_summary":"ok"}}'
                ;;
            *) echo '{"status":"success","output":{"result":"passed","summary":"ok"}}' ;;
        esac
    }
    export -f run_stage
    comment_issue() { :; }
    export -f comment_issue

    local exit_status=0
    run_test_loop "$TEST_TMP/repo" "feature-1423-space" "" "typescript" || exit_status=$?
    [ "$exit_status" -eq 0 ] || fail "run_test_loop should exit 0, got $exit_status"

    local cmd
    cmd=$(_step1_command "$prompt_file") || fail "no STEP 1 command in prompt"
    [[ "$cmd" == *"npx jest --passWithNoTests --findRelatedTests"* ]] || fail \
        "no findRelatedTests command in STEP 1: $cmd"
    local expected
    expected="--findRelatedTests $(printf '%q' 'src dir/my file.ts')"
    [[ "$cmd" == *"$expected"* ]] || fail \
        "path with a space must be escaped; expected '$expected' in: $cmd"
}

@test "#1432: yaml and json beside a .ts source give findRelatedTests on the .ts only" {
    unset TEST_UNIT_CMD
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-1432-mixed main

    printf 'a: 1\n' > settings.yaml
    printf '{}\n' > settings.json
    printf 'export const x = 1;\n' > widget.ts
    git add settings.yaml settings.json widget.ts
    git commit -q -m "add yaml, json and a ts source"

    local prompt_file="$TEST_TMP/mixed_prompt"
    export prompt_file

    run_stage() {
        case "$1" in
            test-iter-*)
                printf '%s' "$2" > "$prompt_file"
                echo '{"status":"success","output":{"result":"passed","summary":"ok","validation_result":"passed","validation_summary":"ok"}}'
                ;;
            *) echo '{"status":"success","output":{"result":"passed","summary":"ok"}}' ;;
        esac
    }
    export -f run_stage
    comment_issue() { :; }
    export -f comment_issue

    run run_test_loop "$TEST_TMP/repo" "feature-1432-mixed" "" "typescript"
    [ "$status" -eq 0 ]

    [[ -f "$prompt_file" ]] || fail "test-iter prompt was not captured"
    local cmd
    cmd=$(_step1_command "$prompt_file") || fail "no STEP 1 command in prompt"
    local expected="cd $TEST_TMP/repo && npx jest --passWithNoTests --findRelatedTests widget.ts"
    [[ "$cmd" == "$expected" ]] || fail "STEP 1 command mismatch; expected '$expected', got: $cmd"
    [[ "$cmd" != *"settings.yaml"* ]] || fail "settings.yaml leaked into: $cmd"
    [[ "$cmd" != *"settings.json"* ]] || fail "settings.json leaked into: $cmd"
}

@test "#965 AC4: a TypeScript scope WITH TEST_UNIT_CMD still keeps incremental Jest" {
    # The fix must not change loop behaviour for a TS consumer who happens
    # to configure TEST_UNIT_CMD for the non-blocking full-suite check. The
    # incremental path passes explicit changed test files, and the
    # pre-existing filter depends on that explicit mode to decide which
    # failures the PR owns; a full-suite substitution would lose it.
    export TEST_UNIT_CMD="npm test"
    export TEST_TS_RUNNER=auto
    _commit_on_main jest.config.js 'module.exports = {};'
    _capture_loop_prompt_for "src/lib/other.ts" "typescript"

    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"npx jest --passWithNoTests"* ]] || fail \
        "setting TEST_UNIT_CMD must not take a TS consumer off the" \
        "incremental Jest path (#965 AC4)"
}

@test "#1010: TypeScript scope with no Jest runs TEST_UNIT_CMD" {
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=auto
    _capture_loop_prompt_for "src/lib/thing.ts" "typescript"

    _assert_prompt_runs_unit_cmd
}

@test "#1010: TypeScript scope with no Jest and no TEST_UNIT_CMD runs Jest" {
    unset TEST_UNIT_CMD
    export TEST_TS_RUNNER=auto
    _capture_loop_prompt_for "src/lib/thing.ts" "typescript"

    _assert_prompt_runs_jest
}

@test "#1010: ts-frontend scope with no Jest runs TEST_UNIT_CMD" {
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=auto
    _capture_loop_prompt_for "src/lib/thing.tsx" "ts-frontend"

    _assert_prompt_runs_unit_cmd
}

@test "#1010: frontend scope with no Jest runs TEST_UNIT_CMD" {
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=auto
    _capture_loop_prompt_for "src/app/page.css" "frontend"

    _assert_prompt_runs_unit_cmd
}

@test "#1010: mixed scope with no Jest runs TEST_UNIT_CMD" {
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=auto
    _capture_loop_prompt_for "src/lib/thing.ts" "mixed"

    _assert_prompt_runs_unit_cmd
}

@test "#1010: mixed scope with a tracked Jest config keeps Jest" {
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=auto
    _commit_on_main jest.config.js 'module.exports = {};'
    _capture_loop_prompt_for "src/lib/thing.ts" "mixed"

    _assert_prompt_runs_jest
}

@test "#1010: a \"jest\" key in package.json keeps Jest" {
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=auto
    _commit_on_main package.json '{"name":"fixture","jest":{}}'
    _capture_loop_prompt_for "src/lib/thing.ts" "typescript"

    _assert_prompt_runs_jest
}

@test "#1010: TEST_TS_RUNNER=jest forces Jest in a repo with no Jest" {
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=jest
    _capture_loop_prompt_for "src/lib/thing.ts" "typescript"

    _assert_prompt_runs_jest
}

@test "#1010: TEST_TS_RUNNER=unit-cmd overrides a tracked Jest config" {
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=unit-cmd
    _commit_on_main jest.config.js 'module.exports = {};'
    _capture_loop_prompt_for "src/lib/thing.ts" "typescript"

    _assert_prompt_runs_unit_cmd
}

@test "#1010: TEST_TS_RUNNER=unit-cmd with TEST_UNIT_CMD unset keeps Jest and warns" {
    unset TEST_UNIT_CMD
    export TEST_TS_RUNNER=unit-cmd
    _capture_loop_prompt_for "src/lib/thing.ts" "typescript"

    _assert_prompt_runs_jest
    grep -qF 'TEST_TS_RUNNER=unit-cmd but TEST_UNIT_CMD is unset — keeping Jest' \
        "$LOG_FILE" || fail "expected the 'keeping Jest' warning in the log"
}

@test "#1010: an unknown TEST_TS_RUNNER value warns and detects as auto (no Jest)" {
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=vitest
    _capture_loop_prompt_for "src/lib/thing.ts" "typescript"

    _assert_prompt_runs_unit_cmd
    grep -qF "Unknown TEST_TS_RUNNER value 'vitest'" "$LOG_FILE" \
        || fail "expected the unknown-value warning in the log"
}

@test "#1010: an unknown TEST_TS_RUNNER value detects as auto (Jest repo)" {
    # Together with the no-Jest case this rules out an unknown value being
    # treated as either of the explicit settings.
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=vitest
    _commit_on_main jest.config.js 'module.exports = {};'
    _capture_loop_prompt_for "src/lib/thing.ts" "typescript"

    _assert_prompt_runs_jest
}

@test "#1010: a nested jest.config.* counts as Jest" {
    _commit_on_main packages/app/jest.config.ts 'export default {};'

    _repo_uses_jest "$TEST_TMP/repo" \
        || fail "a jest.config.* below the root must be detected"
}

@test "#1010: a \"jest\" key in a nested package.json counts as Jest" {
    _commit_on_main package.json '{"name":"root"}'
    _commit_on_main packages/app/package.json '{"name":"app","jest":{}}'

    _repo_uses_jest "$TEST_TMP/repo" \
        || fail "a nested package.json \"jest\" key must be detected"
}

@test "#1010: a subdirectory loop_dir sees a root-level Jest config" {
    _commit_on_main jest.config.js 'module.exports = {};'
    _commit_on_main packages/app/index.ts 'export const x = 1;'

    _repo_uses_jest "$TEST_TMP/repo/packages/app" \
        || fail "the whole repository must be searched, not just loop_dir"
}

@test "#1010: a subdirectory loop_dir sees a sibling package.json \"jest\" key" {
    # The manifest path comes back relative to loop_dir (../other/...), and
    # must still resolve when it is read.
    _commit_on_main packages/app/index.ts 'export const x = 1;'
    _commit_on_main packages/other/package.json '{"name":"other","jest":{}}'

    _repo_uses_jest "$TEST_TMP/repo/packages/app" \
        || fail "a sibling package's \"jest\" key must be detected"
}

@test "#1010: untracked Jest config and \"jest\" key are ignored" {
    cd "$TEST_TMP/repo"
    mkdir -p node_modules/dep
    echo 'module.exports = {};' > jest.config.js
    echo '{"name":"fixture","jest":{}}' > package.json
    echo 'module.exports = {};' > node_modules/dep/jest.config.js

    run _repo_uses_jest "$TEST_TMP/repo"
    [ "$status" -eq 1 ] || fail \
        "only tracked files may signal Jest; got status $status"
}

@test "#1010: a TEST_UNIT_CMD failure with no changed test file is not pre-existing" {
    # Detection runs for this scope and finds no changed *.test.ts files,
    # which is what arms the pre-existing skip. TEST_UNIT_CMD runs the whole
    # suite, so the PR can still own the failure: it must reach the fix agent.
    export TEST_UNIT_CMD="node --test src/"
    export TEST_TS_RUNNER=auto
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-1010-unit-cmd-fail main
    mkdir -p src
    echo "export const x = 1;" > src/x.ts
    git add src/x.ts
    git commit -q -m "impl without tests"

    prompt_file="$TEST_TMP/loop_prompt_1010"
    count_file="$TEST_TMP/test_iter_count_1010"
    fix_file="$TEST_TMP/fix_called_1010"
    msgs_file="$TEST_TMP/comments_1010"
    echo 0 > "$count_file"
    : > "$msgs_file"
    export prompt_file count_file fix_file msgs_file

    # Fails once, then passes, so a loop that dispatches a fix terminates.
    run_stage() {
        case "$1" in
            test-iter-*)
                local count
                count=$(< "$count_file")
                echo $((count + 1)) > "$count_file"
                if (( count == 0 )); then
                    printf '%s' "$2" > "$prompt_file"
                    echo '{"status":"success","output":{"result":"failed","summary":"1 failure","failures":[{"test":"adds numbers","message":"expected 4 but received 5"}],"validation_result":"skipped"}}'
                else
                    echo '{"status":"success","output":{"result":"passed","summary":"ok","validation_result":"passed","validation_summary":"ok"}}'
                fi
                ;;
            fix-tests-*)
                : > "$fix_file"
                echo '{"status":"success","output":{"status":"success","summary":"fixed"}}'
                ;;
            *) echo '{"status":"success","output":{"result":"passed","summary":"ok"}}' ;;
        esac
    }
    export -f run_stage
    comment_issue() { printf '%s\n' "$*" >> "$msgs_file"; }
    export -f comment_issue

    run_test_loop "$TEST_TMP/repo" "feature-1010-unit-cmd-fail" "" "typescript"

    _assert_prompt_runs_unit_cmd
    grep -q 'Pre-existing Failures' "$msgs_file" && fail \
        "a whole-suite failure must not be dismissed as pre-existing;" \
        "comments: $(< "$msgs_file")"
    [[ -f "$fix_file" ]] || fail \
        "the failure must be dispatched to the fix agent"
    (( $(< "$count_file") >= 2 )) || fail \
        "the loop must re-test after the fix instead of exiting on a failure"
}

@test "#965: unknown-code with TEST_UNIT_CMD unset falls back to Jest and warns" {
    unset TEST_UNIT_CMD
    _capture_loop_prompt_for "src/app/other.py" "unknown-code"

    local captured
    captured=$(< "$prompt_file")
    [[ "$captured" == *"npx jest"* ]] || fail \
        "with no configured runner the historical Jest command must remain," \
        "so behaviour is unchanged for repos that set nothing"
}

@test "#965 AC2/AC5: a runner that cannot start is blocking, not pre-existing" {
    # The exact reported failure text. Detection IS attempted for this scope
    # and finds no changed *.test.ts files, so both halves of the
    # pre-existing skip's condition hold — this is the shape that used to
    # exit the loop reporting success.
    unset TEST_UNIT_CMD
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-965-nostart main
    mkdir -p src
    echo "print(1)" > src/app.py
    git add src/app.py
    git commit -q -m "add python"

    run_stage() {
        case "$1" in
            test-iter-*)
                echo '{"status":"success","output":{"result":"failed","summary":"jest could not start","failures":[{"test":"suite","message":"Could not find a config file based on provided values"}]}}'
                ;;
            *) echo '{"status":"success","output":{"result":"passed","summary":"ok"}}' ;;
        esac
    }
    export -f run_stage

    local msgs_file="$TEST_TMP/nostart-comments.txt"
    : > "$msgs_file"
    export msgs_file
    comment_issue() { printf '%s\n' "$*" >> "$msgs_file"; }
    export -f comment_issue

    local -a DEGRADED_STAGES=()

    run_test_loop "$TEST_TMP/repo" "feature-965-nostart" "" "typescript" || true

    printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -q '^test:runner_not_started:' || fail \
        "a runner that never started must record test:runner_not_started so" \
        "Gate A can block the merge; got:" \
        "${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"

    # The skip path posts a title containing "Pre-existing Failures"; the
    # new path's own text says "not a pre-existing failure", so match the
    # title rather than the bare word.
    grep -qi 'Pre-existing Failures' "$msgs_file" && fail \
        "a non-starting runner must never be reported via the pre-existing" \
        "skip path; comments: $(cat "$msgs_file")"
    grep -qi 'Runner Did Not Start' "$msgs_file" || fail \
        "the failure must be surfaced on the issue; comments:" \
        "$(cat "$msgs_file")"
    grep -qF 'TEST_TS_RUNNER' "$msgs_file" || fail \
        "the runner-did-not-start comment must name TEST_TS_RUNNER;" \
        "comments: $(cat "$msgs_file")"
}

@test "#965 AC2: a genuine assertion failure is still treated as a test failure" {
    # Negative control. The startup classifier must be narrow enough that a
    # real failing test does not trip it, or every red suite would become a
    # merge-blocking "runner not started".
    local -a DEGRADED_STAGES=()
    _failures_indicate_runner_not_started \
        '[{"test":"adds two numbers","message":"expected 4 but received 5"}]' \
        && fail "a plain assertion failure must not be classified as a" \
                "runner-startup fault"
    return 0
}

@test "#965 AC2: the startup classifier matches the reported phrasings" {
    _failures_indicate_runner_not_started \
        '[{"test":"s","message":"Could not find a config file based on provided values"}]' \
        || fail "jest's missing-config message must be recognised"
    _failures_indicate_runner_not_started \
        '[{"test":"s","message":"/bin/sh: uv: command not found"}]' \
        || fail "a missing runner binary must be recognised"
    _failures_indicate_runner_not_started \
        '[{"test":"s","message":"ERROR: no tests ran in 0.01s"}]' \
        || fail "a zero-test run must be recognised"
    _failures_indicate_runner_not_started '[]' \
        && fail "an empty failures array must not be classified"
    return 0
}

@test "#965 AC2: the classifier does not fire on failures that merely mention files" {
    # Guards the deliberate narrowing: these are real assertion failures a
    # filesystem, module-resolution or CLI test produces, and classifying
    # any of them as a startup fault would block a merge on a suite that
    # genuinely ran. Each phrasing was explicitly dropped from the pattern.
    _failures_indicate_runner_not_started \
        '[{"test":"reads a missing file","message":"ENOENT: no such file or directory, open \u0027/tmp/x\u0027"}]' \
        && fail "an ENOENT assertion must not be read as a startup fault"
    _failures_indicate_runner_not_started \
        '[{"test":"rejects a bad import","message":"Cannot find module \u0027./missing\u0027"}]' \
        && fail "a module-resolution assertion must not be read as a startup fault"
    _failures_indicate_runner_not_started \
        '[{"test":"rejects a bad flag","message":"unrecognized option --nope"}]' \
        && fail "a CLI-parsing assertion must not be read as a startup fault"
    return 0
}

@test "#965 AC6: a failure with an empty failures array is unverified, not green" {
    unset TEST_UNIT_CMD
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-965-empty main
    mkdir -p src
    echo "export const x = 1;" > src/x.ts
    git add src/x.ts
    git commit -q -m "add ts"

    run_stage() {
        case "$1" in
            test-iter-*)
                echo '{"status":"success","output":{"result":"failed","summary":"something went wrong","failures":[]}}'
                ;;
            *) echo '{"status":"success","output":{"result":"passed","summary":"ok"}}' ;;
        esac
    }
    export -f run_stage

    local msgs_file="$TEST_TMP/empty-comments.txt"
    : > "$msgs_file"
    export msgs_file
    comment_issue() { printf '%s\n' "$*" >> "$msgs_file"; }
    export -f comment_issue

    local -a DEGRADED_STAGES=()

    run_test_loop "$TEST_TMP/repo" "feature-965-empty" "" "typescript" || true

    printf '%s\n' "${DEGRADED_STAGES[@]+"${DEGRADED_STAGES[@]}"}" \
        | grep -q '^test:failed_without_failures:' || fail \
        "a failed stage that lists no failures must be recorded, not" \
        "silently accepted; got: ${DEGRADED_STAGES[*]+"${DEGRADED_STAGES[*]}"}"

    [[ -s "$msgs_file" ]] || fail \
        "the silent path must now say something on the issue"
}

@test "#965 AC5: Gate A blocks on both new markers" {
    # Guards the wiring rather than the loop: a marker nothing blocks on is
    # just a log line. Asserts the literal case arm, since that is the only
    # place the mapping from marker to merge block exists.
    local orch="$ORCHESTRATOR_SCRIPT"
    [[ -f "$orch" ]] || fail "orchestrator source not found at '$orch'"
    local gate_line
    gate_line=$(grep -n 'test:wall_timeout:\*|test:wall_timeout_budget:\*' "$orch" \
        | head -1)
    [[ -n "$gate_line" ]] || fail "could not locate the Gate A case arm"
    [[ "$gate_line" == *"test:runner_not_started:*"* ]] || fail \
        "test:runner_not_started must be in Gate A's blocking case; got:" \
        "$gate_line"
    [[ "$gate_line" == *"test:failed_without_failures:*"* ]] || fail \
        "test:failed_without_failures must be in Gate A's blocking case;" \
        "got: $gate_line"
}

@test "#965 AC7/AC8: the full-suite check is scope-gated and says so" {
    # AC8: the comment claimed the check "runs unconditionally in main()",
    # which is how the .py + .sh gap stayed invisible.
    local orch="$ORCHESTRATOR_SCRIPT"
    [[ -f "$orch" ]] || fail "orchestrator source not found at '$orch'"
    local npm_comment
    npm_comment=$(awk '/informational full-suite npm/,/^FULL_SUITE_NPM_TIMEOUT=/' \
        "$orch")
    [[ -n "$npm_comment" ]] || fail \
        "could not locate the FULL_SUITE_NPM_TIMEOUT comment block"
    [[ "$npm_comment" != *"runs unconditionally in"* ]] || fail \
        "the full-suite npm check comment must no longer claim it is" \
        "unconditional — it is gated on branch_scope (#965 AC8)"
    [[ "$npm_comment" == *"branch_scope"* ]] || fail \
        "the comment must name the gate it is actually subject to (AC8)"

    # AC7: the .py + .sh shape classifies as bash, so the check must be
    # reachable for bash scope when a runner is explicitly configured.
    grep -q 'typescript|mixed|ts-frontend|unknown-code)' "$orch" || fail \
        "unknown-code must still reach the full-suite check, which is the" \
        "only place a Python repo's TEST_UNIT_CMD ran before #965"
}

@test "#965 AC7: a .py plus .sh diff still classifies as bash" {
    # Records the shape the AC7 decision is about: has_bash wins, so the
    # blocking loop runs bats and the Python half relies on the full-suite
    # check being reachable for bash scope.
    cd "$TEST_TMP/repo"
    git checkout -q -b feature-965-pysh main
    mkdir -p src
    echo "print(1)" > src/app.py
    echo "echo hi" > run.sh
    git add src/app.py run.sh
    git commit -q -m "add python and shell"

    local scope
    scope=$(detect_change_scope "." "main")
    [ "$scope" = "bash" ] || fail \
        "expected 'bash' for a .py + .sh diff (has_bash wins); got '$scope'"
}
