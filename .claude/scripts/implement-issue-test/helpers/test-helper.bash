#!/usr/bin/env bash
#
# test-helper.bash
# Common test setup and helper functions for implement-issue-orchestrator tests
#

# =============================================================================
# TEST ENVIRONMENT SETUP
# =============================================================================

# Directory where the script under test lives
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Path to script under test
ORCHESTRATOR_SCRIPT="$SCRIPT_DIR/implement-issue-orchestrator.sh"

# Stable path to batch-orchestrator.sh captured at load time. SCRIPT_DIR is
# clobbered to TEST_TMP once source_orchestrator_functions() sources the
# extracted SCRIPT_DIR= line, so resume tests must not resolve the batch
# script through SCRIPT_DIR after setup runs.
BATCH_ORCHESTRATOR_SCRIPT_PATH="$SCRIPT_DIR/batch-orchestrator.sh"

# Temp directory for test artifacts
TEST_TMP=""

# Extract `readonly -a NAME=(...)` array declarations out of a script file
# and wrap each one in a `declare -p NAME >/dev/null 2>&1 || { ... }` guard,
# so re-sourcing the result is a no-op when NAME is already global and
# readonly, and still populates it when it is not (see MODEL_CONFIG_ARRAYS_FILE
# below for the full cross-platform rationale).
#
# Handles both declaration styles found in model-config.sh:
#
#     readonly -a _FOO=(
#         a b c
#     )
#     readonly -a _BAR=(a b c)
#
# The guard's closing brace is emitted the moment a captured line ends in
# a closing paren, rather than requiring the closing paren to be alone on
# its own line at column 0. A single-line declaration's opening line IS
# its closing line — matching only `/^\)/` (line starts with `)`) never
# fires for it, so the guard's `{` is opened but never closed and the
# generated file has unbalanced braces. Matching `/\)[[:space:]]*$/`
# (line ends with `)`) instead catches both the single-line case (closes
# on the same line it opens) and the multi-line case (closes on the
# dedicated `)` line), since that line also ends in `)`.
# Usage: _extract_readonly_array_guards <script_file>
_extract_readonly_array_guards() {
    local script_file="$1"

    awk '
        /^readonly -a / {
            name = $3
            sub(/=.*/, "", name)
            print "declare -p " name " >/dev/null 2>&1 || {"
            capture = 1
        }
        capture { print }
        capture && /\)[[:space:]]*$/ { print "}"; capture = 0 }
    ' "$script_file"
}

# Create isolated test environment
setup_test_env() {
    # Both orchestrators export their re-exec guard (and the temp-copy path
    # alongside it) once they've re-exec'd themselves from a private copy
    # (issue #775). When bats itself runs inside such an orchestrator's own
    # process tree, these vars leak into every test's environment: a test
    # that then launches the real script inherits an already-set guard, the
    # script skips its re-exec, and any assertion expecting a fresh private
    # copy sees none. Scrub them here so each test starts from a clean
    # re-exec state regardless of the ancestry bats was launched from; a
    # test that specifically wants an inherited guard sets it explicitly in
    # its own body (see test-reexec.bats's "inherited guard" test). The
    # carried-over SCRIPT_DIR is scrubbed too: a leaked value repoints a
    # launched script's siblings at the ancestor's (e.g. plugin-cache) tree.
    #
    # Issue #922 bisect: a leaked _SCRIPT_DIR would repoint an
    # extracted-function suite at the plugin cache (e.g. "Schema file not
    # found: .../pipeline-core/0.8.10/..."), and a leaked _SCRIPT_PATH
    # together with the guard would make usage() name the ancestor's
    # script. The issue's single-variable probes ruled out each of these
    # alone; whether the two together explain any of AC6's remaining 9
    # failures is an unverified hypothesis, not a confirmed finding -- no
    # reproduction has tied this combination to those specific cases.
    # Scrub both here anyway, not just in source_orchestrator_functions(),
    # so no suite depends on which extractor it happens to use.
    unset _BATCH_ORCHESTRATOR_REEXECED _BATCH_ORCHESTRATOR_REEXEC_COPY \
        _BATCH_ORCHESTRATOR_SCRIPT_DIR
    unset _IMPLEMENT_ISSUE_ORCHESTRATOR_REEXECED \
        _IMPLEMENT_ISSUE_ORCHESTRATOR_REEXEC_COPY \
        _IMPLEMENT_ISSUE_ORCHESTRATOR_SCRIPT_DIR \
        _IMPLEMENT_ISSUE_ORCHESTRATOR_SCRIPT_PATH

    # An exported CLAUDE_CLI (e.g. from a batch launch) would defeat the
    # mock CLI each test installs; scrub it so tests start from a clean CLI
    # resolution. Tests that need it set it explicitly in their own body.
    unset CLAUDE_CLI

    # The batch orchestrator exports _PIPELINE_BATCH_LOGGED_STARTUP=1 so child
    # orchestrators stay silent about start-up; inherited into a test, it
    # would suppress the start-up LOG/WARN lines those tests assert. Scrub it;
    # the "batch marked startup as logged" test sets it explicitly.
    unset _PIPELINE_BATCH_LOGGED_STARTUP

    TEST_TMP=$(mktemp -d)
    export TEST_TMP

    # e2e_verify's direct-execution path (issue #872) runs TEST_E2E_CMD for
    # real. Every existing suite sets TEST_E2E_CMD to a placeholder like
    # "npx playwright test" purely to get past the stage's skip guard, so
    # leaving the executor enabled would have those tests shell out to a
    # package manager — slow, network-dependent, and machine-dependent.
    # Default it off here so a suite exercises the agent path unless it
    # explicitly opts in (export E2E_DIRECT_EXEC=1) with a stub command.
    export E2E_DIRECT_EXEC=0

    # Create minimal directory structure
    mkdir -p "$TEST_TMP/logs"
    mkdir -p "$TEST_TMP/schemas"

    # Copy schemas from real location
    if [[ -d "$SCRIPT_DIR/schemas" ]]; then
        cp -r "$SCRIPT_DIR/schemas/"* "$TEST_TMP/schemas/" 2>/dev/null || true
    fi

    # Copy model-config.sh so run_stage can resolve models
    if [[ -f "$SCRIPT_DIR/model-config.sh" ]]; then
        cp "$SCRIPT_DIR/model-config.sh" "$TEST_TMP/model-config.sh"

        # Extract the stage-tier arrays into a standalone file so @test
        # bodies can repopulate them regardless of whether
        # source_orchestrator_functions()'s own model-config.sh source (run
        # from setup()) left them declared — bash scopes a `readonly -a`
        # declared inside a function differently across versions.  See
        # MODEL_CONFIG_ARRAYS_FILE for the full rationale.  Only the
        # `readonly -a ...=( ... )` blocks are pulled out — sourcing the
        # whole config would trip the idempotent guard and the surviving
        # readonly scalars.
        #
        # Each extracted block is wrapped in `declare -p <name> || { ... }`
        # so the re-source is a no-op when the array is already global and
        # readonly (Linux) and still populates it fresh when it is not
        # (macOS) — instead of assuming the unset state that only holds on
        # one platform. A trailing non-empty check turns a future
        # regression (e.g. the awk extraction breaking silently) into a
        # named diagnostic instead of downstream assertion noise.
        MODEL_CONFIG_ARRAYS_FILE="$TEST_TMP/model-config-arrays.sh"
        export MODEL_CONFIG_ARRAYS_FILE
        {
            _extract_readonly_array_guards "$TEST_TMP/model-config.sh"

            cat <<'ARRAYS_NONEMPTY_CHECK'
if [[ ${#_LIGHT_STAGES[@]} -eq 0 ]]; then
    echo "FATAL: _LIGHT_STAGES is empty after" \
        "MODEL_CONFIG_ARRAYS_FILE re-source" >&2
    return 1
fi
if [[ ${#_STANDARD_STAGES[@]} -eq 0 ]]; then
    echo "FATAL: _STANDARD_STAGES is empty after" \
        "MODEL_CONFIG_ARRAYS_FILE re-source" >&2
    return 1
fi
if [[ ${#_STAGE_PREFIXES[@]} -eq 0 ]]; then
    echo "FATAL: _STAGE_PREFIXES is empty after" \
        "MODEL_CONFIG_ARRAYS_FILE re-source" >&2
    return 1
fi
ARRAYS_NONEMPTY_CHECK
        } > "$MODEL_CONFIG_ARRAYS_FILE"
    fi

    # Copy platform config (sourced by orchestrator functions)
    # Preserve directory structure: TEST_TMP/.claude/config/platform.sh
    if [[ -f "$SCRIPT_DIR/../config/platform.sh" ]]; then
        mkdir -p "$TEST_TMP/.claude/config"
        cp "$SCRIPT_DIR/../config/platform.sh" "$TEST_TMP/.claude/config/platform.sh"
    fi

    # Copy resolve-pipeline-root.sh — every platform/*.sh wrapper sources
    # "$SCRIPT_DIR/../resolve-pipeline-root.sh" (one level up from platform/),
    # so it must live at TEST_TMP/.claude/scripts/resolve-pipeline-root.sh
    # for comment-issue.sh / comment-mr.sh to source successfully.
    # Unrelated to #652 — pre-existing test-infra gap found while running the
    # full suite for this branch; called out here rather than split out since
    # it's additive and guarded by the -f check below.
    if [[ -f "$SCRIPT_DIR/resolve-pipeline-root.sh" ]]; then
        mkdir -p "$TEST_TMP/.claude/scripts"
        cp "$SCRIPT_DIR/resolve-pipeline-root.sh" "$TEST_TMP/.claude/scripts/resolve-pipeline-root.sh"
    fi

    # Copy platform wrapper scripts
    # Preserve directory structure: TEST_TMP/.claude/scripts/platform/
    if [[ -d "$SCRIPT_DIR/platform" ]]; then
        mkdir -p "$TEST_TMP/.claude/scripts"
        cp -r "$SCRIPT_DIR/platform" "$TEST_TMP/.claude/scripts/platform"
    fi

    # Create symlink for backward compatibility: TEST_TMP/config and TEST_TMP/platform
    # (in case any code still references the old flattened structure)
    [[ -d "$TEST_TMP/.claude/config" ]] && ln -s "./.claude/config" "$TEST_TMP/config" 2>/dev/null || true
    [[ -d "$TEST_TMP/.claude/scripts/platform" ]] && ln -s "./.claude/scripts/platform" "$TEST_TMP/platform" 2>/dev/null || true

    # Change to test directory
    cd "$TEST_TMP" || exit 1
}

# Clean up test environment
teardown_test_env() {
    if [[ -n "$TEST_TMP" && -d "$TEST_TMP" ]]; then
        rm -rf "$TEST_TMP"
    fi
}

# =============================================================================
# PORTABLE TIMEOUT (macOS does not ship GNU timeout)
# =============================================================================

#
# This stub must stay behaviourally identical to _timeout_perl_fallback() in
# implement-issue-orchestrator.sh, INCLUDING its exit-125 rejection of an
# empty / non-numeric duration. Without that rejection the stub silently runs
# with no alarm at all, so a config variable the extractor fails to carry into
# the harness (see source_orchestrator_functions) produces a green macOS run
# and exit 125 in Linux CI — issue #859.

if ! command -v timeout &>/dev/null; then
    timeout() {
        local _fg=0
        if [[ "${1:-}" == "--foreground" ]]; then _fg=1; shift; fi
        local duration="$1"; shift
        local _duration_re='^[0-9]+(\.[0-9]+)?[smhd]?$'
        if [[ ! "$duration" =~ $_duration_re ]]; then
            printf "timeout: invalid time interval '%s'\n" "$duration" >&2
            return 125
        fi
        perl -e '
            use POSIX ":sys_wait_h";
            my $fg = shift @ARGV;
            my $d = shift @ARGV;
            my %mult = (s => 1, m => 60, h => 3600, d => 86400);
            $d = $1 * $mult{$2} if $d =~ /^([0-9.]+)([smhd])$/;
            alarm $d;
            $SIG{ALRM} = sub { kill -15, $pid; kill 15, $pid; select(undef, undef, undef, 0.2); kill -9, $pid; waitpid($pid, 0); exit 124 };
            $pid = fork // die "fork: $!";
            if ($pid == 0) { setpgrp(0, 0) unless $fg; exec @ARGV; die "exec: $!" }
            waitpid($pid, 0);
            exit ($? >> 8);
        ' "$_fg" "$duration" "$@"
    }
    export -f timeout
fi

# =============================================================================
# MOCK FUNCTIONS
# =============================================================================

# Mock for claude CLI
mock_claude() {
    local response_file="${MOCK_CLAUDE_RESPONSE:-}"
    local exit_code="${MOCK_CLAUDE_EXIT_CODE:-0}"

    if [[ -n "$response_file" && -f "$response_file" ]]; then
        cat "$response_file"
    else
        echo '{"result": "mock response", "structured_output": {"status": "success"}}'
    fi

    return "$exit_code"
}

# Mock for gh CLI
mock_gh() {
    local exit_code="${MOCK_GH_EXIT_CODE:-0}"
    echo "Mock gh: $*"
    return "$exit_code"
}

# Mock for git CLI
mock_git() {
    local exit_code="${MOCK_GIT_EXIT_CODE:-0}"
    echo "Mock git: $*"
    return "$exit_code"
}

# Install mocks into PATH
install_mocks() {
    local mock_bin="$TEST_TMP/bin"
    mkdir -p "$mock_bin"

    # Create mock claude
    cat > "$mock_bin/claude" << 'MOCK_EOF'
#!/usr/bin/env bash
source "${BASH_SOURCE%/*}/../mock_functions.bash"
mock_claude "$@"
MOCK_EOF
    chmod +x "$mock_bin/claude"

    # Create mock gh
    cat > "$mock_bin/gh" << 'MOCK_EOF'
#!/usr/bin/env bash
source "${BASH_SOURCE%/*}/../mock_functions.bash"
mock_gh "$@"
MOCK_EOF
    chmod +x "$mock_bin/gh"

    # Export mock functions
    cat > "$TEST_TMP/mock_functions.bash" << 'FUNC_EOF'
mock_claude() {
    local response_file="${MOCK_CLAUDE_RESPONSE:-}"
    if [[ -n "$response_file" && -f "$response_file" ]]; then
        cat "$response_file"
    else
        echo '{"result": "mock response", "structured_output": {"status": "success"}}'
    fi
    return "${MOCK_CLAUDE_EXIT_CODE:-0}"
}

mock_gh() {
    echo "Mock gh: $*"
    return "${MOCK_GH_EXIT_CODE:-0}"
}

mock_git() {
    echo "Mock git: $*"
    return "${MOCK_GIT_EXIT_CODE:-0}"
}
FUNC_EOF

    # Prepend mock bin to PATH
    export PATH="$mock_bin:$PATH"
}

# Make the real bash-backend escalation scripts reachable from TEST_TMP.
#
# run_stage funnels every outcome through a single decide-action.sh call,
# invoked as `bash "$SCRIPT_DIR/decide-action.sh" ...`.  Inside the test
# harness SCRIPT_DIR resolves to TEST_TMP (the extracted functions file
# lives there), so without these copies the invocation fails and run_stage
# bails on every stage — masking the CLI-argument and escalation assertions
# the stage-runner suite actually exercises.
#
# The bash backend (the default) is pure shell with no LLM dependency, so
# copying the three decide-* scripts plus model-config.sh yields a fully
# deterministic decision: success -> accept, structured_error -> escalate,
# ceiling/permission/no-output -> bail, rate_limit -> retry_same.  Schemas
# already land in TEST_TMP/schemas via setup_test_env.
install_decide_scripts() {
    local script
    for script in decide-action.sh decide-retry.sh decide-model-fallback.sh; do
        [[ -f "$SCRIPT_DIR/$script" ]] || {
            echo "FATAL: $script missing from $SCRIPT_DIR" >&2
            return 1
        }
        cp "$SCRIPT_DIR/$script" "$TEST_TMP/$script"
        chmod +x "$TEST_TMP/$script"
    done

    # Pin the bash backend so no decision path reaches for the live CLI.
    export ESCALATION_POLICY_BACKEND=bash
    export RETRY_POLICY_BACKEND=bash
    export MODEL_FALLBACK_BACKEND=bash
}

# Path to the array-only extract of model-config.sh, generated by
# setup_test_env (see MODEL_CONFIG_ARRAYS_FILE below).  @test bodies that
# exercise model/tier resolution must re-source this at @test scope with:
#
#     source "$MODEL_CONFIG_ARRAYS_FILE"
#
# Why this exists, and why it must be a bare `source` at @test scope rather
# than a helper function:
#
# CORRECTED (issue #743): there is no setup()->@test fork. bats-exec-test
# (bats-core 1.13.0/1.14.0) runs `{ setup "$@"; "$@"; } >>"$BATS_OUT" 2>&1`
# in bats_perform_test — a brace group, not a subshell — so setup() and the
# @test body execute back to back in the very same bash process. What
# differs cross-platform is not fork survival but whether bash treats a
# `readonly -a` declared *inside a function* as global or function-local.
#
# setup() calls source_orchestrator_functions(), which is a function that
# itself `source`s model-config.sh (to pull in resolve_model()). That file
# declares _STAGE_PREFIXES / _STANDARD_STAGES / _LIGHT_STAGES with
# `readonly -a`, plus the scalar guard `readonly _MODEL_CONFIG_LOADED=1`.
# Minimal repro of what happens to those declarations once the function
# returns:
#
#     inner() { readonly _S=1; readonly -a _A=(x y z); }
#     inner
#     declare -p _S   # -> declare -r _S="1"           (bash 3.2 AND 5.x)
#     declare -p _A   # bash 3.2.57 (macOS's frozen, pre-GPLv3 /bin/bash):
#                     #   "declare: _A: not found" -- local to inner(), gone
#                     # bash 5.3.x (Linux, and any non-Apple bash):
#                     #   declare -ar _A=([0]="x" [1]="y" [2]="z") -- global
#
# The readonly *scalar* is global on both platforms; only the readonly
# *array* is scoped to the function on bash 3.2 and escapes it on bash
# 4.x+/5.x. Confirmed against the actual harness by probing state right
# after setup() returns, before the @test body's re-source runs:
#   macOS bash 3.2.57  -> _MODEL_CONFIG_LOADED declared, _LIGHT_STAGES unset
#   Linux bash 5.3.9/15 -> both declared; _LIGHT_STAGES already readonly
#
# So on macOS, source_orchestrator_functions()'s own model-config.sh source
# leaves the arrays unset once it returns (function-local, discarded), and
# the @test body's `source "$MODEL_CONFIG_ARRAYS_FILE"` is the *first* time
# they're declared — it succeeds. On Linux the same source call leaves them
# already global and readonly, so the identical re-source hits
# `readonly variable` and aborts under BATS's `set -eET`, leaving
# _STAGE_PREFIXES / _STANDARD_STAGES / _LIGHT_STAGES empty for every
# subsequent test in the run. With the prefix table empty,
# _match_stage_prefix matches nothing and resolve_model collapses every
# stage to the advanced (opus) fallback tier, breaking model and max-turns
# assertions.
#
# model-config.sh's idempotent source guard (readonly _MODEL_CONFIG_LOADED,
# which — per above — survives on both platforms) means re-sourcing the
# whole file is not a fix either: on Linux the guard short-circuits and
# never reaches the array blocks; on macOS the scalar's own re-declaration
# would abort first. setup_test_env instead extracts just the
# `readonly -a ...=( ... )` blocks into MODEL_CONFIG_ARRAYS_FILE, with each
# block wrapped in `declare -p <name> >/dev/null 2>&1 || { ... }` so the
# re-declaration is skipped when the array is already global (Linux) and
# still runs when it is not (macOS) — instead of assuming either state.
# A trailing check asserts all three arrays are non-empty once the file is
# sourced, so a broken extraction fails with a named diagnostic instead of
# empty-array symptoms downstream.
#
# The source MUST run at @test scope: `readonly -a` inside a function
# creates a function-local array invisible to the caller (the same rule
# documented above), so wrapping it in a helper would silently leave the
# global arrays empty.
MODEL_CONFIG_ARRAYS_FILE=""

# =============================================================================
# ASSERTION HELPERS
# =============================================================================

# Assert file exists
assert_file_exists() {
    local file="$1"
    local msg="${2:-File should exist: $file}"

    if [[ ! -f "$file" ]]; then
        echo "FAIL: $msg"
        return 1
    fi
    return 0
}

# Assert directory exists
assert_dir_exists() {
    local dir="$1"
    local msg="${2:-Directory should exist: $dir}"

    if [[ ! -d "$dir" ]]; then
        echo "FAIL: $msg"
        return 1
    fi
    return 0
}

# Assert file contains string
assert_file_contains() {
    local file="$1"
    local pattern="$2"
    local msg="${3:-File should contain: $pattern}"

    if ! grep -q "$pattern" "$file" 2>/dev/null; then
        echo "FAIL: $msg"
        return 1
    fi
    return 0
}

# Assert JSON field equals value
assert_json_field() {
    local file="$1"
    local field="$2"
    local expected="$3"
    local msg="${4:-JSON field $field should equal $expected}"

    local actual
    actual=$(jq -r "$field" "$file" 2>/dev/null)

    if [[ "$actual" != "$expected" ]]; then
        echo "FAIL: $msg (got: $actual)"
        return 1
    fi
    return 0
}

# Assert exit code
assert_exit_code() {
    local actual="$1"
    local expected="$2"
    local msg="${3:-Exit code should be $expected}"

    if [[ "$actual" -ne "$expected" ]]; then
        echo "FAIL: $msg (got: $actual)"
        return 1
    fi
    return 0
}

# Assert string equals
assert_equals() {
    local actual="$1"
    local expected="$2"
    local msg="${3:-Values should be equal}"

    if [[ "$actual" != "$expected" ]]; then
        echo "FAIL: $msg"
        echo "  Expected: $expected"
        echo "  Actual:   $actual"
        return 1
    fi
    return 0
}

# Assert string contains
assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-String should contain: $needle}"

    if [[ "$haystack" != *"$needle"* ]]; then
        echo "FAIL: $msg"
        return 1
    fi
    return 0
}

# Fail with message (compatible with bats-assert)
fail() {
    printf 'FAIL: %s\n' "$1" >&2
    return 1
}

# refute <command> [args...]
#
# Asserts the command FAILS. Use this instead of `! cmd` (issue #854).
#
# Bash exempts a `!`-negated pipeline from errexit:
#
#     bash -c 'set -e; ! true; echo REACHED'   # prints REACHED
#
# bats takes a test's status from the LAST command in its body, so `! cmd`
# anywhere else cannot fail the test regardless of what it finds — a hollow
# assertion. refute reports the failure explicitly, so it bites wherever it
# appears.
#
# `! cmd || fail "..."` is also sound and does not need converting: the `||`
# handler runs when the negation yields 1.
refute() {
    if "$@"; then
        fail "expected to fail, but it succeeded: $*"
    fi
}

# Assert string not empty
assert_not_empty() {
    local value="$1"
    local msg="${2:-Value should not be empty}"

    if [[ -z "$value" ]]; then
        echo "FAIL: $msg"
        return 1
    fi
    return 0
}

# =============================================================================
# HARD ASSERTIONS (expect_*)
#
# A bare failing `[[ ... ]]` mid-body is NOT inert — bats runs test bodies
# under `set -e`, so a failing `[[ ... ]]` statement aborts the test via
# errexit the same as any other failing command. Measured on bats 1.13.0:
#
#     @test "intermediate failing assertion" {
#         [[ "abc" == "xyz" ]]   # <- aborts the test here via errexit
#         [[ "abc" == "abc" ]]
#     }                          # -> reported "not ok"
#
# errexit IS suppressed, and a failing `[[ ... ]]` there IS genuinely inert,
# inside a function invoked via `run`, or inside an `if`/`&&`/`||` condition —
# those contexts intentionally swallow the exit status. A negated command
# (`! cmd`) mid-body is also genuinely inert for the same reason and is
# caught separately by the `bats-negated-assertion` lint rule.
#
# The real advantage of the expect_* helpers below is not inertness — it's
# that they print a diagnostic message on failure (actual vs. expected),
# where a bare `[[ ... ]]` failure just reports "not ok" with no context.
# Prefer these over bare `[[ ... ]]` when a diagnostic would help debug a
# failure, and always inside `run`/conditional contexts where a bare
# `[[ ... ]]` would be silently swallowed.
# =============================================================================

# expect_glob <actual> <pattern> [label]
# Fail unless <actual> matches the bash glob <pattern>.  The pattern is left
# unquoted at the match site, so *, ?, and [...] are wildcards.
expect_glob() {
    local actual="$1"
    local pattern="$2"
    local label="${3:-value should match pattern}"

    if [[ "$actual" != $pattern ]]; then
        printf 'FAIL: %s\n  expected pattern: %s\n  actual:           %s\n' \
            "$label" "$pattern" "$actual" >&2
        exit 1
    fi
}

# expect_ok <label> <command...>
# Fail unless <command> exits 0.
expect_ok() {
    local label="$1"
    shift

    if ! "$@"; then
        printf 'FAIL: %s\n  expected success from: %s\n' "$label" "$*" >&2
        exit 1
    fi
}

# expect_not_ok <label> <command...>
# Fail unless <command> exits non-zero.
expect_not_ok() {
    local label="$1"
    shift

    if "$@"; then
        printf 'FAIL: %s\n  expected failure from: %s\n' "$label" "$*" >&2
        exit 1
    fi
}

# =============================================================================
# SOURCE SCRIPT FUNCTIONS
# =============================================================================

# Source only the functions from the orchestrator (not main execution)
source_orchestrator_functions() {
    # The real orchestrator exports _IMPLEMENT_ISSUE_ORCHESTRATOR_SCRIPT_DIR
    # when it re-execs from a private copy (issue #778). If a developer ran
    # it directly in this shell before invoking bats, the value leaks in via
    # inherited environment and the extracted SCRIPT_DIR= line below resolves
    # to that stale path instead of falling back to TEST_TMP, which every
    # test in this file that reads $SCRIPT_DIR depends on. Unset it so this
    # harness's SCRIPT_DIR is deterministic regardless of ambient shell state.
    unset _IMPLEMENT_ISSUE_ORCHESTRATOR_SCRIPT_DIR

    # Extract just the functions, not the main execution or argument parsing
    local func_file="$TEST_TMP/orchestrator_functions.bash"

    # Start with shebang
    cat > "$func_file" << 'HEADER'
#!/usr/bin/env bash
# Extracted functions for testing - DO NOT RUN DIRECTLY
HEADER

    # Use awk to extract only function definitions, constants, and config vars
    # This skips argument parsing and immediate execution code
    awk '
        # Extract readonly constant declarations
        /^readonly [A-Z_]+=/ { print; next }

        # Extract configurable limit declarations (MAX_* and ORCHESTRATOR_START_EPOCH)
        /^MAX_[A-Z_]+=/ { print; next }
        /^ORCHESTRATOR_START_EPOCH=/ { print; next }

        # Extract module-level config defaults of the exact shape
        #
        #     NAME="${NAME:-<literal>}"
        #
        # These are the env-overridable knobs (timeouts, budgets, slacks,
        # kill-switches). Without this rule only the MAX_* subset survived
        # extraction and every other one was EMPTY inside the harness, so a
        # call like `timeout "$TEST_LOOP_GIT_TIMEOUT" git ...` became
        # `timeout "" git ...` — which GNU timeout rejects with exit 125 on
        # Linux while the perl fallback silently ran with no alarm on macOS
        # (issue #859). Re-sourcing is safe because the :- form preserves a
        # value a test already set.
        #
        # The pattern is deliberately narrow. It requires the default to be
        # a literal: no dollar sign, backtick, or embedded double quote, and
        # the assignment must CLOSE on the same line ("}" then the quote then
        # end-of-line). That is what keeps SCRIPT_DIR= and SCRIPT_PATH= out
        # of it. SCRIPT_DIR spans several lines and its default is a $(...)
        # command substitution; SCRIPT_PATH defaults to $0. Both contain a
        # dollar sign, so neither can match, and SCRIPT_DIR keeps its own
        # dedicated multi-line rule further down (the resume tests depend on
        # SCRIPT_DIR being extracted and clobbered to TEST_TMP).
        #
        # NOTE: this awk program is inside a single-quoted shell string, so
        # no comment here may contain an apostrophe.
        # The colon is optional: `${NAME-literal}` (unset-only default) is the
        # correct form for a knob whose EMPTY value means "disabled", so that
        # the default cannot silently override an explicit opt-out — see
        # TEST_PATH_PATTERNS and issue #987.  Accepting both keeps every
        # existing `:-` line extracted exactly as before.
        /^[A-Z_][A-Z_0-9]*="\$\{[A-Z_][A-Z_0-9]*:?-[^$`"]*\}"$/ { print; next }

        # Extract array declarations (DEGRADED_STAGES)
        /^declare -a [A-Z_]+=/ { print; next }

        # Skip the argument parsing section entirely
        /^while \[\[.*\$#.*\]\]; do$/,/^done$/ { next }

        # Skip the validation check and its block
        /^if \[\[ -z "\$ISSUE_NUMBER"/ { next }

        # Skip variable initializations that are not readonly
        /^ISSUE_NUMBER=""$/ { next }
        /^BASE_BRANCH=""$/ { next }
        /^AGENT=""$/ { next }
        /^STATUS_FILE=.*status\.json/ { next }

        # Skip LOG_BASE line that uses ISSUE_NUMBER at runtime
        /^LOG_BASE=.*ISSUE_NUMBER/ { next }

        # Skip the echo header lines
        /^echo "Implement Issue/ { next }
        /^echo "Issue:/ { next }
        /^echo "Branch:/ { next }
        /^echo "Agent:/ { next }
        /^echo "Status file:/ { next }
        /^echo "Log dir:/ { next }

        # Skip mkdir for LOG_BASE (done in test setup)
        /^mkdir -p "\$LOG_BASE/ { next }

        # Skip LOG_FILE assignment (set in test defaults)
        /^LOG_FILE="\$LOG_BASE/ { next }

        # Skip STAGE_COUNTER init (set in test defaults)
        /^STAGE_COUNTER=0$/ { next }

        # Skip _CONSECUTIVE_TIMEOUTS and _TIMED_OUT_STAGE_NAMES init (set in test defaults)
        /^_CONSECUTIVE_TIMEOUTS=0$/ { next }
        /^_TIMED_OUT_STAGE_NAMES=""$/ { next }

        # Skip main invocation
        /^main "\$@"$/ { next }

        # Extract function definitions (function_name() { ... })
        /^[a-z_][a-z_0-9]*\(\) \{$/,/^\}$/ { print; next }

        # Skip platform config sourcing (test setup creates platform.sh in the right place)
        /^source "\$SCRIPT_DIR\/\.\.\/config\/platform\.sh"/ { next }

        # Extract SCRIPT_DIR, SCHEMA_DIR, PLATFORM_DIR, and REPO
        #
        # SCRIPT_DIR spans multiple lines since the re-exec-from-a-private-
        # copy fix (issue #778): it prefers the directory carried across in
        # _IMPLEMENT_ISSUE_ORCHESTRATOR_SCRIPT_DIR and only falls back to a
        # `$(cd ... && pwd)` substitution, which does not fit in 80 columns
        # on one line:
        #
        #     SCRIPT_DIR="${_IMPLEMENT_ISSUE_ORCHESTRATOR_SCRIPT_DIR:-$(
        #         cd "$(dirname "${BASH_SOURCE[0]}")" && pwd
        #     )}"
        #
        # Printing only the first line would emit an unterminated assignment
        # and every consumer of this extract would die with a syntax error
        # near an unexpected open-paren token while sourcing it. So when the
        # line ends with an unclosed command substitution, keep printing
        # until it closes. Single-line forms are unaffected.
        #
        # NOTE: this awk program is inside a single-quoted shell string, so
        # no comment here may contain an apostrophe.
        /^SCRIPT_DIR=/ {
            print
            if ($0 ~ /\$\($/) {
                while ((getline nextline) > 0) {
                    print nextline
                    if (nextline ~ /^\)/) break
                }
            }
            next
        }
        /^SCHEMA_DIR=/ { print; next }
        /^PLATFORM_DIR=/ { print; next }
        /^REPO=/ { print; next }
    ' "$ORCHESTRATOR_SCRIPT" >> "$func_file"

    # Add test default variables at the end
    cat >> "$func_file" << 'EOF'

# Test defaults - override these in tests before calling functions
ISSUE_NUMBER="${ISSUE_NUMBER:-123}"
BASE_BRANCH="${BASE_BRANCH:-test}"
AGENT="${AGENT:-}"
STATUS_FILE="${STATUS_FILE:-status.json}"
LOG_BASE="${LOG_BASE:-logs/test}"
LOG_FILE="${LOG_FILE:-$LOG_BASE/orchestrator.log}"
STAGE_COUNTER="${STAGE_COUNTER:-0}"
_CONSECUTIVE_TIMEOUTS="${_CONSECUTIVE_TIMEOUTS:-0}"
_TIMED_OUT_STAGE_NAMES="${_TIMED_OUT_STAGE_NAMES:-}"
QUIET="${QUIET:-false}"
CLAUDE_CLI="${CLAUDE_CLI:-claude}"
EOF

    # The orchestrator sources committable-path-lib.sh at top level, which
    # the extraction above skips. Put the source line in the extracted file
    # itself so subprocess wrappers that source only that file still get
    # committable_path_class (issue #928).
    printf 'source "%s/committable-path-lib.sh"\n' "$SCRIPT_DIR" \
        >> "$func_file"

    # Source model-config.sh first (provides resolve_model, _next_model_up)
    if [[ -f "$TEST_TMP/model-config.sh" ]]; then
        source "$TEST_TMP/model-config.sh"
    fi

    # Source platform config (provides TRACKER, GIT_HOST, etc.)
    if [[ -f "$TEST_TMP/config/platform.sh" ]]; then
        source "$TEST_TMP/config/platform.sh"
    fi

    # Source it
    source "$func_file"

    # Source model-config for resolve_model() and related functions
    if [[ -f "$TEST_TMP/model-config.sh" ]]; then
        source "$TEST_TMP/model-config.sh"
    fi
}

# Load the script-level terminal status definition from batch-orchestrator.sh
# (BATCH_TERMINAL_STATUSES array, batch_terminal_statuses_json, and
# is_terminal_status; #1317) into the caller. These live outside any function,
# so harnesses that extract a single function never see them. Idempotent: the
# array is readonly, so re-sourcing would fail; skip when already loaded.
load_terminal_status_def() {
    local batch_script="$BATCH_ORCHESTRATOR_SCRIPT_PATH"
    if declare -p BATCH_TERMINAL_STATUSES >/dev/null 2>&1 \
        && declare -F is_terminal_status >/dev/null 2>&1; then
        return 0
    fi
    local defs_file="$TEST_TMP/batch_terminal_defs.bash"
    {
        grep '^readonly BATCH_TERMINAL_STATUSES=' "$batch_script"
        _extract_function_body batch_terminal_statuses_json "$batch_script"
        _extract_function_body is_terminal_status "$batch_script"
    } > "$defs_file"
    # shellcheck disable=SC1090
    source "$defs_file"
}

# Install a jq shim that appends one line to "$TEST_TMP/jq-calls" per
# invocation, then execs the real jq. Prints the shim directory; callers
# prepend it to PATH for the command under test and read the count with
# wc -l "$TEST_TMP/jq-calls".
install_jq_counting_shim() {
    local real_jq shim_dir
    real_jq=$(command -v jq)
    shim_dir="$TEST_TMP/jq-shim"
    mkdir -p "$shim_dir"
    cat > "$shim_dir/jq" <<EOF
#!/usr/bin/env bash
echo x >> "$TEST_TMP/jq-calls"
exec "$real_jq" "\$@"
EOF
    chmod +x "$shim_dir/jq"
    : > "$TEST_TMP/jq-calls"
    printf '%s\n' "$shim_dir"
}

# Source a single named function from batch-orchestrator.sh in isolation,
# without running its top-level argument parsing or main loop. Used to
# functionally test resume behaviour (init_status) without spinning up a
# full batch. The closing brace must be at column 0 (the project style),
# so the awk range captures exactly one function body.
source_batch_function() {
    local func_name="$1"
    local batch_script="$BATCH_ORCHESTRATOR_SCRIPT_PATH"
    local func_file="$TEST_TMP/batch_${func_name}.bash"

    awk -v fn="$func_name" '
        $0 ~ "^"fn"\\(\\) \\{$" { capture = 1 }
        capture { print }
        capture && /^\}$/ { capture = 0 }
    ' "$batch_script" > "$func_file"

    # Provide harmless stand-ins for collaborators init_status touches so the
    # extracted function runs without the rest of the script. Tests may
    # override these after sourcing.
    log() { :; }

    load_terminal_status_def

    source "$func_file"
}

# Extract the body of a named function from a script file.
# Uses brace counting so nested blocks with closing braces at
# column 0 do not prematurely end the capture.
#
# OUTPUT INCLUDES THE FUNCTION DECLARATION LINE: awk evaluates all
# matching rules in order for each input line.  Rule 1 matches the
# declaration (e.g. `foo() {`) and sets capture=1; rule 2 then fires
# for that same line (capture is now true) and prints it.  Consequently
# the output starts with `func_name() {` — not just the body lines.
# Callers that grep the output for the function name (e.g.
# source_validate_issue_for_processing) rely on this guarantee.
#
# Brace-style assumption: the function header must appear on a single
# line matching /^name\(\) *\{$/ — that is, the opening brace must be
# on the same line as the parameter list (K&R / one-true-brace style),
# with zero or more spaces between ')' and '{'. Multi-line headers or
# Allman-style braces (brace on the next line) are NOT supported.
# Usage: _extract_function_body <func_name> <file>
_extract_function_body() {
	local func_name="$1"
	local script_file="$2"
	awk -v fn="$func_name" '
		$0 ~ "^"fn"\\(\\) *\\{$" { capture = 1; depth = 0 }
		capture {
			print
			depth += split($0, _o, /\{/) - 1
			depth -= split($0, _c, /\}/) - 1
			if (depth <= 0) capture = 0
		}
	' "$script_file"
}

# =============================================================================
# WHOLE-SCRIPT RUNNER
# =============================================================================

# run_whole_script <log_file> <gh_stub_body> <script> [args...]
#
# Runs <script> end-to-end through bats `run` — not through a function
# extracted out of it and called through `run`. That distinction is the
# whole point of this helper: `run` captures the exit status of whatever it
# invokes directly, so a bare command inside <script> that aborts under its
# own `set -e` shows up here as a non-zero $status. An extracted-function
# test can never observe that: `run some_extracted_function` traps the
# abort at the function-call boundary bats itself installed, not at the
# real top-level `set -e` the production script runs under. That gap is
# exactly how the #876 regression shipped green — see the #876 regression
# case in test-scripted-merge.bats, the first caller of this helper and the
# reason it exists.
#
# Writes a `gh` stub to $TEST_TMP/bin/gh so <script> can call `gh` without
# touching the network or GitHub, appends one line per invocation
# ("$*") to <log_file> for call-count/content assertions, and prepends
# $TEST_TMP/bin to PATH for the duration of the run only (PATH is restored
# once this function returns, since the modified PATH is local to the `run`
# command's own environment, not exported here).
#
# <gh_stub_body> is the stub's body ONLY — the part after the shebang and
# the call-logging line. Callers write just the behaviour specific to their
# scenario (matching on "$1 $2", a fixed payload, a scripted per-call
# sequence, …) and never repeat the logging boilerplate. It is spliced into
# the generated script verbatim, so it must be valid bash once written to
# file; pass it single-quoted at the call site so "$@"/"$1"/"$*" reach the
# generated stub literally instead of expanding against this function's own
# arguments.
#
# Any env vars <script> itself must see (e.g. GIT_HOST=bitbucket) have to be
# exported BEFORE calling this helper — PATH is the only variable this
# helper sets. Sets $status/$output/$lines exactly as `run` does; <log_file>
# remains on disk afterward.
#
# Usage:
#   run_whole_script "$TEST_TMP/gh-e2e.log" '
#       case "$1 $2" in
#         "pr merge") printf "merged\n"; exit 0 ;;
#       esac
#       printf "{}\n"
#   ' "$MERGE_MR" 5979
#   [[ "$status" -eq 0 ]] || fail "aborted: $output"
#   grep -q "pr merge" "$TEST_TMP/gh-e2e.log" || fail "never merged"
run_whole_script() {
	local log_file="$1"
	local gh_stub_body="$2"
	shift 2

	mkdir -p "$TEST_TMP/bin"
	: > "$log_file"

	{
		printf '#!/usr/bin/env bash\n'
		printf 'printf '\''%%s\n'\'' "$*" >> %q\n' "$log_file"
		printf '%s\n' "$gh_stub_body"
	} > "$TEST_TMP/bin/gh"
	chmod +x "$TEST_TMP/bin/gh"

	PATH="$TEST_TMP/bin:$PATH" run "$@"
}

# install_jq_call_counter
#
# Installs a counting jq shim in "$TEST_TMP/jq-shim" and truncates
# "$TEST_TMP/jq-calls". Each jq process started through the shim appends
# one line to the log, then execs the real jq. The shim only counts when
# "$JQ_SHIM_DIR" is first on PATH, so callers prefix the command under
# test:
#   install_jq_call_counter
#   out=$(PATH="$JQ_SHIM_DIR:$PATH" some_function)
#   (($(jq_call_count) == 1 )) || fail "expected one jq call"
install_jq_call_counter() {
	local real_jq
	real_jq=$(command -v jq) || return 1
	JQ_SHIM_DIR="$TEST_TMP/jq-shim"
	JQ_CALLS_LOG="$TEST_TMP/jq-calls"
	mkdir -p "$JQ_SHIM_DIR"
	{
		printf '#!/usr/bin/env bash\n'
		printf 'echo x >> %q\n' "$JQ_CALLS_LOG"
		printf 'exec %q "$@"\n' "$real_jq"
	} > "$JQ_SHIM_DIR/jq"
	chmod +x "$JQ_SHIM_DIR/jq"
	: > "$JQ_CALLS_LOG"
	export JQ_SHIM_DIR JQ_CALLS_LOG
}

# jq_call_count — prints the number of jq calls the shim has recorded.
jq_call_count() {
	local n
	n=$(wc -l < "$JQ_CALLS_LOG") || return 1
	printf '%s\n' "${n//[[:space:]]/}"
}
