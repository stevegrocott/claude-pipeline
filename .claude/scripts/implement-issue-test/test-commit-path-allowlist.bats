#!/usr/bin/env bats
#
# test-commit-path-allowlist.bats
# Direct tests for guard_commit_path_allowlist() (issue #978): stylesheet
# admission, the non-overridable .github/workflows/** denylist, and the
# rejection message's extension + suggested EXTRA_COMMIT_PATHS override.
#
# The guard runs under `set -uo pipefail` in the real orchestrator, so each
# case calls it through a wrapper that enables the same options.

load 'helpers/test-helper.bash'

setup() {
    setup_test_env
    install_mocks

    export LOG_BASE="$TEST_TMP/logs/test"
    export LOG_FILE="$LOG_BASE/orchestrator.log"
    mkdir -p "$LOG_BASE"

    mkdir -p "$TEST_TMP/repo"
    cd "$TEST_TMP/repo"
    git init -q
    git checkout -q -b main
    echo "initial" > README.md
    git add README.md
    git commit -q -m "initial"

    source_orchestrator_functions
}

teardown() {
    teardown_test_env
}

# commit_paths <path>... — create each file and commit them together.
commit_paths() {
    local p
    cd "$TEST_TMP/repo"
    for p in "$@"; do
        mkdir -p "$(dirname "$p")"
        echo "content" > "$p"
        git add "$p"
    done
    git commit -q -m "add $*"
}

# run_guard [EXTRA_COMMIT_PATHS] — run the guard on HEAD under set -uo pipefail.
# An empty/absent argument leaves EXTRA_COMMIT_PATHS unset.
run_guard() {
    local extra="${1:-}"
    local wrapper="$TEST_TMP/guard_wrapper.sh"
    {
        echo '#!/usr/bin/env bash'
        echo 'set -uo pipefail'
        echo "source \"$TEST_TMP/orchestrator_functions.bash\""
        echo 'unset EXTRA_COMMIT_PATHS'
        [[ -n "$extra" ]] && printf 'export EXTRA_COMMIT_PATHS=%q\n' "$extra"
        echo "export LOG_FILE=\"$LOG_FILE\""
        echo "guard_commit_path_allowlist \"$TEST_TMP/repo\" HEAD"
    } > "$wrapper"
    chmod +x "$wrapper"
    run "$wrapper"
}

# =============================================================================
# Stylesheet admission (AC1, AC2)
# =============================================================================

@test "admits a .css-only commit with no EXTRA_COMMIT_PATHS" {
    commit_paths apps/frontend/src/app/globals.css
    run_guard
    [ "$status" -eq 0 ] || fail "Expected .css admitted. Got: $output"
}

@test "admits .scss, .sass, .less and .styl on the same basis" {
    local ext
    for ext in scss sass less styl; do
        commit_paths "styles/theme.$ext"
        run_guard
        [ "$status" -eq 0 ] || fail "Expected .$ext admitted. Got: $output"
    done
}

@test "admits a stylesheet committed alongside a .tsx file" {
    commit_paths src/Button.tsx src/Button.css
    run_guard
    [ "$status" -eq 0 ] || fail "Expected mixed commit admitted. Got: $output"
}

# =============================================================================
# Denylist precedence (AC3)
# =============================================================================

@test "rejects .github/workflows/** with no EXTRA_COMMIT_PATHS" {
    commit_paths .github/workflows/ci.yml
    run_guard
    [ "$status" -eq 1 ]
    [[ "$output" == *".github/workflows/ci.yml"* ]] || \
        fail "Expected workflow path flagged. Got: $output"
}

@test "rejects .github/workflows/** even when EXTRA_COMMIT_PATHS names it" {
    commit_paths .github/workflows/ci.yml
    run_guard '.github/workflows/**'
    [ "$status" -eq 1 ]
    [[ "$output" == *".github/workflows/ci.yml"* ]] || \
        fail "Expected workflow path still flagged. Got: $output"
}

@test "hard-denied path message does not advertise EXTRA_COMMIT_PATHS remedy" {
    commit_paths .github/workflows/ci.yml
    run_guard
    [ "$status" -eq 1 ]
    [[ "$output" == *"not overridable"* ]] || \
        fail "Expected not-overridable notice. Got: $output"
    [[ "$output" != *"EXTRA_COMMIT_PATHS='"* ]] || \
        fail "Hard-denied path advertised a remedy. Got: $output"
}

@test "mixed commit suggests EXTRA_COMMIT_PATHS only for the overridable path" {
    commit_paths .github/workflows/ci.yml data/x.csv
    run_guard
    [ "$status" -eq 1 ]
    [[ "$output" == *"EXTRA_COMMIT_PATHS='data/*.csv'"* ]] || \
        fail "Expected csv suggestion. Got: $output"
    [[ "$output" != *"workflows/*.yml"* ]] || \
        fail "Suggestion leaked the hard-denied path. Got: $output"
}

@test "rejects a workflow file even when the extension is otherwise allowlisted" {
    commit_paths .github/workflows/deploy.js
    run_guard '*'
    [ "$status" -eq 1 ]
}

@test "admitting a stylesheet does not admit a workflow in the same commit" {
    commit_paths src/app.css .github/workflows/ci.yml
    run_guard '.github/workflows/**'
    [ "$status" -eq 1 ]
    [[ "$output" == *".github/workflows/ci.yml"* ]] || \
        fail "Expected workflow path flagged. Got: $output"
    [[ "$output" != *"src/app.css"* ]] || \
        fail "Stylesheet must not be flagged. Got: $output"
}

# =============================================================================
# Rejection message (AC4)
# =============================================================================

@test "rejection message names the unrecognised extension" {
    commit_paths apps/frontend/data/seed.xyz
    run_guard
    [ "$status" -eq 1 ]
    # Strip the offending path so only a separately-named extension can match.
    local rest="${output//apps\/frontend\/data\/seed.xyz/}"
    [[ "$rest" == *"xyz"* ]] || \
        fail "Expected extension 'xyz' named apart from the path. Got: $output"
}

@test "rejection message includes a copy-pasteable EXTRA_COMMIT_PATHS value" {
    commit_paths apps/frontend/data/seed.csv
    run_guard
    [ "$status" -eq 1 ]
    [[ "$output" == *"EXTRA_COMMIT_PATHS='"*"*.csv'"* ]] || \
        fail "Expected EXTRA_COMMIT_PATHS='...*.csv' suggestion. Got: $output"
    [[ "$output" == *"apps/frontend/data"* ]] || \
        fail "Expected suggestion derived from the rejected directory. Got: $output"
}

@test "the suggested EXTRA_COMMIT_PATHS value actually admits the rejected path" {
    commit_paths apps/frontend/data/seed.csv
    run_guard
    [ "$status" -eq 1 ]

    local suggestion
    suggestion=$(printf '%s\n' "$output" \
        | grep -o "EXTRA_COMMIT_PATHS='[^']*'" | head -1)
    [[ -n "$suggestion" ]] || fail "No suggestion found. Got: $output"
    suggestion="${suggestion#EXTRA_COMMIT_PATHS=\'}"
    suggestion="${suggestion%\'}"

    # The refusal reset the branch past the denied commit; re-commit the path
    # so the override is exercised against it rather than the prior HEAD.
    commit_paths apps/frontend/data/seed.csv
    run_guard "$suggestion"
    [ "$status" -eq 0 ] || fail "Suggested override '$suggestion' did not admit path. Got: $output"
}

# =============================================================================
# Cross-gate agreement (issue #928 AC4)
#
# Intake (assert_issue_valid) and the commit guard must classify every path
# the same way: a path intake accepts must be committable, and a path the
# guard hard-denies must be refused at intake. Both gates are driven over one
# shared fixture set so a change to either side that makes them diverge fails
# here. issue-body-lib.sh is sourced in a separate bash process because the
# orchestrator deliberately does not share its namespace.
# =============================================================================

# Paths both gates must agree on. Format: <path>|<admit|deny>.
CROSS_GATE_FIXTURES=(
    "src/app.ts|admit"
    ".claude/scripts/implement-issue-test/helpers/test-helper.bash|admit"
    ".claude/scripts/foo.sh|admit"
    "docs/guide.md|admit"
    "styles/site.scss|admit"
    ".github/workflows/ci.yml|deny"
)

# Overridable-deny paths (class 1): refused by BOTH gates by default and
# admitted by BOTH once EXTRA_COMMIT_PATHS matches. Format: <path>|<override glob>.
OVERRIDABLE_FIXTURES=(
    "data/export.csv|data/*.csv"
    "config/app.yml|config/*.yml"
)

# intake_accepts <path> [EXTRA_COMMIT_PATHS] — (path must exist under the repo)
# 0 if assert_issue_valid accepts a body declaring it. Empty/absent override
# leaves EXTRA_COMMIT_PATHS unset, matching run_guard.
intake_accepts() {
    local path="$1" extra="${2:-}"
    local lib="${TEST_DIR}/../issue-body-lib.sh"
    local body
    body=$(printf '## Acceptance Criteria\n\n- [ ] It works\n\n## Implementation Tasks\n\n- [ ] `[default]` **(S)** Change it — `%s`\n' "$path")
    ISSUE_BODY_LIB="$lib" ISSUE_BODY_REPO_ROOT="$TEST_TMP/repo" BODY="$body" EXTRA="$extra" \
        run bash -c 'unset EXTRA_COMMIT_PATHS; [[ -n "$EXTRA" ]] && export EXTRA_COMMIT_PATHS="$EXTRA"; source "$ISSUE_BODY_LIB" && assert_issue_valid "$BODY"'
    return "$status"
}

@test "cross-gate: intake and commit guard agree on every shared fixture" {
    local fixture path expect intake_rc guard_rc mismatches=""
    for fixture in "${CROSS_GATE_FIXTURES[@]}"; do
        path="${fixture%%|*}"
        expect="${fixture##*|}"

        # Commit first: intake resolves declared paths against the repo root,
        # so an absent file would be refused for the wrong reason.
        commit_paths "$path"
        intake_accepts "$path" && intake_rc=0 || intake_rc=1

        run_guard
        guard_rc="$status"

        if [[ "$expect" == admit ]]; then
            { (( intake_rc == 0 )) && (( guard_rc == 0 )); } \
                || mismatches+="  $path: expected both to admit (intake=$intake_rc guard=$guard_rc)"$'\n'
        else
            { (( intake_rc != 0 )) && (( guard_rc != 0 )); } \
                || mismatches+="  $path: expected both to deny (intake=$intake_rc guard=$guard_rc)"$'\n'
        fi
    done
    [[ -z "$mismatches" ]] || fail "Gates disagree:"$'\n'"$mismatches"
}

@test "cross-gate: both gates agree under an empty and an admitting override" {
    local fixture path glob mismatches="" intake_rc guard_rc
    for fixture in "${OVERRIDABLE_FIXTURES[@]}"; do
        path="${fixture%%|*}"
        glob="${fixture##*|}"
        commit_paths "$path"

        # Admitting override: both gates must admit.
        intake_accepts "$path" "$glob" && intake_rc=0 || intake_rc=1
        run_guard "$glob"
        guard_rc="$status"
        { (( intake_rc == 0 )) && (( guard_rc == 0 )); } \
            || mismatches+="  $path: expected both to admit under override $glob (intake=$intake_rc guard=$guard_rc)"$'\n'

        # Empty override: both gates must refuse. Runs second because a
        # guard refusal reverts the commit, which would invalidate the fixture.
        intake_accepts "$path" && intake_rc=0 || intake_rc=1
        run_guard
        guard_rc="$status"
        { (( intake_rc != 0 )) && (( guard_rc != 0 )); } \
            || mismatches+="  $path: expected both to refuse with no override (intake=$intake_rc guard=$guard_rc)"$'\n'
    done
    [[ -z "$mismatches" ]] || fail "Gates disagree:"$'\n'"$mismatches"
}

# intake_verdict_with_class_override <path> <class-fn-body> — source the lib,
# then redefine committable_path_class and report intake's verdict. Proves the
# intake gate consults the shared class function rather than a private copy.
intake_verdict_with_class_override() {
    local path="$1" fn_body="$2"
    local lib="${TEST_DIR}/../issue-body-lib.sh"
    local body
    body=$(printf '## Acceptance Criteria\n\n- [ ] It works\n\n## Implementation Tasks\n\n- [ ] `[default]` **(S)** Change it — `%s`\n' "$path")
    ISSUE_BODY_LIB="$lib" ISSUE_BODY_REPO_ROOT="$TEST_TMP/repo" BODY="$body" FN_BODY="$fn_body" \
        run bash -c 'unset EXTRA_COMMIT_PATHS; source "$ISSUE_BODY_LIB"; eval "committable_path_class() { $FN_BODY; }"; assert_issue_valid "$BODY"'
}

@test "intake verdict follows a committable_path_class redefined after sourcing" {
    commit_paths data/export.csv

    # Baseline: the shipped class refuses .csv by default.
    intake_verdict_with_class_override data/export.csv 'case "$1" in *.csv) return 1 ;; esac; return 0'
    [ "$status" -ne 0 ] || fail "Expected refusal when class returns 1. Got: $output"

    # Redefined to admit (class 0): intake now accepts the same path.
    intake_verdict_with_class_override data/export.csv 'return 0'
    [ "$status" -eq 0 ] || fail "Intake did not follow class->0. Got: $output"

    # Redefined to hard-deny (class 2): intake refuses a normally-admitted path.
    commit_paths src/app.ts
    intake_verdict_with_class_override src/app.ts 'return 2'
    [ "$status" -ne 0 ] || fail "Intake did not follow class->2. Got: $output"
    [[ "$output" == *"src/app.ts"* ]] || fail "Expected path named. Got: $output"
}

@test "class redefined to 2 refuses an existing and a not-yet-existing path as hard-denied" {
    commit_paths src/app.ts

    # Existing path: refused with the hard-denied diagnostic.
    intake_verdict_with_class_override src/app.ts 'return 2'
    [ "$status" -ne 0 ] || fail "Existing path not refused. Got: $output"
    [[ "$output" == *"hard-denied path: src/app.ts"* ]] \
        || fail "Expected hard-denied diagnostic (existing). Got: $output"
    [[ "$output" != *"not-committable path:"* ]] \
        || fail "Hard-denied path also reported as not-committable. Got: $output"

    # Missing file whose parent directory exists (src/ was created above).
    [[ -d "$TEST_TMP/repo/src" && ! -e "$TEST_TMP/repo/src/missing.ts" ]]
    intake_verdict_with_class_override src/missing.ts 'return 2'
    [ "$status" -ne 0 ] || fail "Missing file in existing dir not refused. Got: $output"
    [[ "$output" == *"hard-denied path: src/missing.ts"* ]] \
        || fail "Expected hard-denied diagnostic (missing file, existing dir). Got: $output"
    [[ "$output" != *"not-committable path:"* ]] \
        || fail "Missing file reported as not-committable. Got: $output"
    [[ "$output" != *"unresolved path"* ]] \
        || fail "Missing file reported as unresolved. Got: $output"

    # Not-yet-existing path: same diagnostic, not an unresolved-path error.
    [[ ! -e "$TEST_TMP/repo/src/not-yet/created.ts" ]]
    intake_verdict_with_class_override src/not-yet/created.ts 'return 2'
    [ "$status" -ne 0 ] || fail "Missing path not refused. Got: $output"
    [[ "$output" == *"hard-denied path: src/not-yet/created.ts"* ]] \
        || fail "Expected hard-denied diagnostic (missing). Got: $output"
    [[ "$output" != *"unresolved path"* ]] \
        || fail "Missing path reported as unresolved. Got: $output"
}

@test "class redefined to 0 accepts an existing workflow file at intake" {
    commit_paths .github/workflows/ci.yml

    intake_verdict_with_class_override .github/workflows/ci.yml 'return 0'
    [ "$status" -eq 0 ] \
        || fail "Hard-deny branch ignored class->0 for a workflow path. Got: $output"
    [[ "$output" != *"hard-denied path:"* ]] \
        || fail "Workflow path still hard-denied under class->0. Got: $output"
}

# =============================================================================
# TypeScript ESM/CJS source extensions (issue #1448)
# =============================================================================

@test "committable_path_class returns 0 for src/server.mts and src/server.cts" {
    local p
    for p in src/server.mts src/server.cts; do
        run bash -c 'source "$1/.claude/scripts/committable-path-lib.sh"; committable_path_class "$2"' \
            _ "$BATS_TEST_DIRNAME/../../.." "$p"
        [ "$status" -eq 0 ] || fail "Expected $p class 0. Got status $status: $output"
    done
}

# =============================================================================
# PR-review fix commits (issue #1478)
#
# AC1: a fix touching .github/workflows/ is reverted, not pushed, and named.
# AC2: so is a non-allowlisted path, unless EXTRA_COMMIT_PATHS admits it.
# AC3: the denial leaves a degradation marker that the merge gate reports.
# =============================================================================

# Give the repo an origin and put it on a pushed feature branch, as it is when
# the PR review loop runs.
setup_review_branch() {
    unset EXTRA_COMMIT_PATHS REQUIRE_MANUAL_MERGE
    export BASE_BRANCH=main
    git init -q --bare "$TEST_TMP/origin.git"
    git remote add origin "$TEST_TMP/origin.git"
    git push -q origin main
    git checkout -q -b feature
    git push -q -u origin feature
    head_before=$(git rev-parse HEAD)
}

remote_feature_head() {
    git -C "$TEST_TMP/origin.git" rev-parse refs/heads/feature
}

# run_review_guard [EXTRA_COMMIT_PATHS] — run guard_review_fix_commits against
# $head_before under set -uo pipefail.
run_review_guard() {
    local wrapper="$TEST_TMP/review_guard_wrapper.sh"
    {
        echo '#!/usr/bin/env bash'
        echo 'set -uo pipefail'
        echo "source \"$TEST_TMP/orchestrator_functions.bash\""
        echo 'unset EXTRA_COMMIT_PATHS'
        [[ -n "${1:-}" ]] && printf 'export EXTRA_COMMIT_PATHS=%q\n' "$1"
        printf 'export BASE_BRANCH=main LOG_FILE=%q\n' "$LOG_FILE"
        echo "guard_review_fix_commits \"$head_before\""
    } > "$wrapper"
    chmod +x "$wrapper"
    run "$wrapper"
}

# Run the review loop's real hand-over text (from main) for a fix stage that
# has already committed, then print what the loop would carry forward. The
# loop's `break` needs the enclosing one-shot loop.
run_review_handover() {
    local block
    block=$(declare -f main | awk '
        /local fix_handle_rc=0/ { on=1 }
        on { print }
        on && /did not land its changes/ {
            for (i = 0; i < 3; i++) { getline; print }
            exit
        }')
    # The guard must run before the handler: the later bundle guard alone
    # would let a denied fix commit be reported as applied.
    local order='*guard_review_fix_commits*_handle_fix_stage_result*'
    [[ "$block" == $order ]] || return 99

    eval "_handover() {
        local pr_number=77 pr_iteration=1 branch=feature pr_approved=false
        local fix_head_before=\"$head_before\" review_comments=findings
        local fix_dirty_before=''
        local fix_result='{\"status\":\"success\",\"summary\":\"fixed\"}'
        while true; do
            $block
            break
        done
        printf 'pr_approved=%s\\n' \"\$pr_approved\"
        printf 'pending=%s\\n' \"\${PR_REVIEW_PUSH_PENDING:-0}\"
        printf 'degraded=%s\\n' \"\${DEGRADED_STAGES[*]-}\"
    }"
    run _handover
}

# Stub what the hand-over would send to GitHub, and seed status.json.
setup_review_handover() {
    setup_review_branch
    export STATUS_FILE="$TEST_TMP/status.json"
    echo '{"stages":{"pr":{"pr_number":77}}}' > "$STATUS_FILE"
    DEGRADED_STAGES=()
    comment_pr() { printf '%s\n' "$3" >> "$TEST_TMP/comments"; }
    comment_issue() { :; }
    sync_status_to_log() { :; }
    regenerate_bundle_if_needed() { :; }
}

# Run the real merge_pr block-reason gates; prints "<kind>|<reason>".
run_merge_gate() {
    local block
    block=$(awk '
        /local merge_blocked_reason=""$/ { grab=1 }
        grab && /log "merge_pr: merge_blocked_reason check done/ { exit }
        grab { print }
    ' "$ORCHESTRATOR_SCRIPT")
    [[ "$block" == *'Review fix failed at '* ]] || return 99

    eval "_merge_gate() {
        _e2e_verify_merge_block_reason() { return 1; }
        $block
        printf '%s|%s' \"\$merge_block_kind\" \"\$merge_blocked_reason\"
    }"
    run _merge_gate
}

assert_fix_not_pushed() {
    [[ "$(remote_feature_head)" == "$head_before" ]] \
        || fail "Denied fix reached origin. Got: $output"
    [[ "$(git rev-parse HEAD)" == "$head_before" ]] \
        || fail "Denied commit still on the branch. Got: $output"
    [[ "$output" == *"pending=0"* ]] \
        || fail "A push was armed. Got: $output"
    # Comment bodies go to the comments file, never to $output.
    if grep -q "Fixes applied" "$TEST_TMP/comments"; then
        fail "Denied fix reported as applied: $(cat "$TEST_TMP/comments")"
    fi
}

# assert_fix_commit_refused — the persisted reason and the refusal comment
# name the fix commit, not the bundle commit.
assert_fix_commit_refused() {
    local expected="fix commit refused by the commit-path guard"
    local reason comments
    reason=$(jq -r '.merge_blocked_reason // ""' "$STATUS_FILE")
    comments=$(cat "$TEST_TMP/comments")
    [[ "$reason" == *"$expected"* ]] \
        || fail "Persisted reason wrong. Got: $reason"
    [[ "$reason" != *"bundle commit refused"* ]] \
        || fail "Persisted reason blames the bundle. Got: $reason"
    [[ "$comments" == *"$expected"* ]] \
        || fail "Refusal comment wrong. Got: $comments"
    [[ "$comments" != *"bundle commit refused"* ]] \
        || fail "Refusal comment blames the bundle. Got: $comments"
}

@test "review guard reverts a workflow commit and logs the hard-denied path" {
    setup_review_branch
    commit_paths .github/workflows/ci.yml
    run_review_guard

    [ "$status" -eq 1 ]
    [[ "$output" == *"hard-denied paths: .github/workflows/ci.yml"* ]] \
        || fail "Expected hard-denied path named. Got: $output"
    grep -q "hard-denied paths: .github/workflows/ci.yml" "$LOG_FILE"
    [[ "$(git rev-parse HEAD)" == "$head_before" ]] \
        || fail "Commit not reverted. Got: $output"
    [ ! -e .github/workflows/ci.yml ]
}

@test "review guard rejects a workflow even when EXTRA_COMMIT_PATHS names it" {
    setup_review_branch
    commit_paths .github/workflows/ci.yml
    run_review_guard '.github/workflows/**'

    [ "$status" -eq 1 ]
    [[ "$(git rev-parse HEAD)" == "$head_before" ]] \
        || fail "Commit not reverted. Got: $output"
}

@test "review guard reverts a non-allowlisted path" {
    setup_review_branch
    commit_paths netlify.toml
    run_review_guard

    [ "$status" -eq 1 ]
    [[ "$output" == *"netlify.toml"* ]] \
        || fail "Expected path named. Got: $output"
    [[ "$(git rev-parse HEAD)" == "$head_before" ]] \
        || fail "Commit not reverted. Got: $output"
    [ ! -e netlify.toml ]
}

@test "review guard keeps a path that EXTRA_COMMIT_PATHS admits" {
    setup_review_branch
    commit_paths netlify.toml
    local fix_head
    fix_head=$(git rev-parse HEAD)
    run_review_guard 'netlify.toml'

    [ "$status" -eq 0 ] || fail "Expected admission. Got: $output"
    [[ "$(git rev-parse HEAD)" == "$fix_head" ]] \
        || fail "Admitted commit was reverted. Got: $output"
}

@test "review guard catches a denied commit under a later clean one" {
    setup_review_branch
    commit_paths .github/workflows/ci.yml
    commit_paths src/app.ts
    run_review_guard

    [ "$status" -eq 1 ]
    [[ "$(git rev-parse HEAD)" == "$head_before" ]] \
        || fail "Denied commit left on the branch. Got: $output"
    [ ! -e .github/workflows/ci.yml ]
}

@test "review guard ignores denied paths brought in by a base branch merge" {
    setup_review_branch
    commit_paths src/app.ts
    head_before=$(git rev-parse HEAD)
    git checkout -q main
    commit_paths .github/workflows/ci.yml
    git push -q origin main
    git checkout -q feature
    git merge -q --no-ff -m "merge main" main
    local merged_head
    merged_head=$(git rev-parse HEAD)
    run_review_guard

    [ "$status" -eq 0 ] || fail "Base merge rejected. Got: $output"
    [[ "$(git rev-parse HEAD)" == "$merged_head" ]] \
        || fail "Base merge was reverted. Got: $output"
}

@test "review guard falls back to a mixed reset when --keep aborts" {
    setup_review_branch
    commit_paths netlify.toml
    # An uncommitted edit to a file the reset would remove aborts --keep.
    echo "uncommitted" > netlify.toml
    if git reset --keep "$head_before" >/dev/null 2>&1; then
        fail "Precondition: --keep should abort"
    fi
    run_review_guard

    [ "$status" -eq 1 ]
    [[ "$(git rev-parse HEAD)" == "$head_before" ]] \
        || fail "Denied commit left on the branch. Got: $output"
    [[ "$(cat netlify.toml)" == "uncommitted" ]] \
        || fail "Uncommitted edit lost. Got: $output"
}

# assert_review_guard_refuses <head_before> — the commits cannot be listed.
assert_review_guard_refuses() {
    commit_paths src/app.ts
    local fix_head
    fix_head=$(git rev-parse HEAD)
    head_before="$1"
    run_review_guard

    [ "$status" -eq 1 ]
    [[ "$output" == *"refusing to push"* ]] \
        || fail "Expected refusal. Got: $output"
    [[ "$(git rev-parse HEAD)" == "$fix_head" ]] \
        || fail "Branch was moved. Got: $output"
}

@test "review guard refuses when head_before is empty" {
    setup_review_branch
    assert_review_guard_refuses ""
}

@test "review guard refuses when rev-list fails" {
    setup_review_branch
    assert_review_guard_refuses 0000000000000000000000000000000000000bad
}

@test "review loop: a workflow fix is not pushed and leaves a degradation" {
    setup_review_handover
    commit_paths .github/workflows/ci.yml
    run_review_handover

    [ "$status" -eq 0 ] || fail "Hand-over failed. Got: $output"
    assert_fix_not_pushed
    [[ "$output" == *".github/workflows/ci.yml"* ]] \
        || fail "Expected path named. Got: $output"
    [[ "$output" == *"degraded=quality:fix_failed:fix-pr-review-iter-1"* ]] \
        || fail "No degradation marker. Got: $output"
    assert_fix_commit_refused
}

@test "review loop: a non-allowlisted fix is not pushed" {
    setup_review_handover
    commit_paths netlify.toml
    run_review_handover

    [ "$status" -eq 0 ] || fail "Hand-over failed. Got: $output"
    assert_fix_not_pushed
    [[ "$output" == *"degraded=quality:fix_failed:fix-pr-review-iter-1"* ]] \
        || fail "No degradation marker. Got: $output"
    assert_fix_commit_refused
}

@test "review loop: an EXTRA_COMMIT_PATHS-admitted fix is pushed" {
    setup_review_handover
    export EXTRA_COMMIT_PATHS='netlify.toml'
    commit_paths netlify.toml
    local fix_head
    fix_head=$(git rev-parse HEAD)
    run_review_handover

    [ "$status" -eq 0 ] || fail "Hand-over failed. Got: $output"
    [[ "$(remote_feature_head)" == "$fix_head" ]] \
        || fail "Admitted fix not pushed. Got: $output"
    [[ "$(jq -r '.merge_blocked_reason // ""' "$STATUS_FILE")" == "" ]] \
        || fail "Admitted fix blocked the merge. Got: $output"
}

@test "review loop: a denied bundle commit stops the push" {
    setup_review_handover
    commit_paths src/app.ts
    regenerate_bundle_if_needed() { commit_paths netlify.toml; }
    run_review_handover

    [ "$status" -eq 0 ] || fail "Hand-over failed. Got: $output"
    [[ "$(remote_feature_head)" == "$head_before" ]] \
        || fail "Denied bundle commit reached origin. Got: $output"
    [[ "$output" == *"degraded=quality:fix_failed:fix-pr-review-iter-1"* ]] \
        || fail "No degradation marker. Got: $output"
}

@test "merge gate reports a denied review fix, in-run and on resume" {
    setup_review_handover
    commit_paths .github/workflows/ci.yml
    run_review_handover
    [ "$status" -eq 0 ] || fail "Hand-over failed. Got: $output"

    # The handover ran in a subshell, so DEGRADED_STAGES is empty here, as on
    # a resumed run: the persisted reason alone must hold the merge.
    run_merge_gate
    [ "$status" -eq 0 ] || fail "Gate failed. Got: $output"
    [[ "$output" == *"|Review fix failed at fix-pr-review-iter-1"* ]] \
        || fail "Persisted denial not reported. Got: $output"
    [[ "$output" == *"fix commit refused"* ]] \
        || fail "Cause not reported. Got: $output"

    # With only the in-memory marker the gate must still block.
    echo '{}' > "$STATUS_FILE"
    DEGRADED_STAGES=("quality:fix_failed:fix-pr-review-iter-1")
    run_merge_gate
    [ "$status" -eq 0 ] || fail "Gate failed. Got: $output"
    [[ "$output" == "partial|"*"quality:fix_failed:fix-pr-review-iter-1"* ]] \
        || fail "Marker not reported. Got: $output"
}
