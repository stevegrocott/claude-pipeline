#!/usr/bin/env bats
#
# test-merge-block-convergence.bats
# Tests for merge blocking on quality:convergence_failure degradation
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

	ORCHESTRATOR_START_EPOCH=$(date +%s)
	DEGRADED_STAGES=()

	source_orchestrator_functions
	init_status
}

teardown() {
	teardown_test_env
}

# =============================================================================
# STATIC ANALYSIS: DEGRADED_STAGES recording at convergence failure
# =============================================================================

@test "convergence-failure handler appends quality:convergence_failure entry to DEGRADED_STAGES" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# The exact DEGRADED_STAGES entry written in the >33% repeats branch
	[[ "$script_content" == *'DEGRADED_STAGES+=("quality:convergence_failure:$stage_prefix:iter=$loop_iteration")'* ]]
}

@test "quality-loop convergence branch calls set_final_state convergence_failure_quality" {
	# AC2: set_final_state "convergence_failure_quality" must be called in the
	# >33%-repeats branch so status.json reflects the convergence failure.
	# The merge stage overwrites it with "merge_blocked" if auto-merge is blocked.
	local conv_block
	conv_block=$(awk \
		'/if \(\( repeat_ratio > 33 \)\); then/,/loop_approved=true/' \
		"$ORCHESTRATOR_SCRIPT" 2>/dev/null || true)
	[[ "$conv_block" == *'set_final_state "convergence_failure_quality"'* ]]
}

# =============================================================================
# STATIC ANALYSIS: merge_blocked_reason persistence at convergence failure
# =============================================================================

@test "convergence failure handler persists merge_blocked_reason to status.json" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# After adding to DEGRADED_STAGES, the script must write merge_blocked_reason
	[[ "$script_content" == *'merge_blocked_reason'* ]]
}

@test "convergence failure writes merge_blocked_reason via jq --arg" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'.merge_blocked_reason = $reason'* ]]
}

@test "merge_blocked_reason includes repeat_ratio and stage context" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# Block reason must embed the ratio and stage prefix
	[[ "$script_content" == *'${repeat_ratio}% of issues repeating at $stage_prefix'* ]]
}

@test "merge_blocked_reason includes repeating issues when present" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# The block reason should include the repeat_issues text
	[[ "$script_content" == *'Repeating issues:'* ]]
}

# =============================================================================
# STATIC ANALYSIS: BLOCK_MERGE_ON_CONVERGENCE_FAILURE gate in merge stage
# =============================================================================

@test "merge stage checks BLOCK_MERGE_ON_CONVERGENCE_FAILURE env var" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'BLOCK_MERGE_ON_CONVERGENCE_FAILURE:-1'* ]]
}

@test "BLOCK_MERGE_ON_CONVERGENCE_FAILURE defaults to 1 (blocking enabled)" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# Default must be 1, not 0
	[[ "$script_content" == *'BLOCK_MERGE_ON_CONVERGENCE_FAILURE:-1'* ]]
	[[ "$script_content" != *'BLOCK_MERGE_ON_CONVERGENCE_FAILURE:-0'* ]]
}

@test "merge stage reads merge_blocked_reason from status.json" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'.merge_blocked_reason // empty'* ]]
}

@test "merge stage falls back to scanning DEGRADED_STAGES array" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# Fallback loop checks entries starting with quality:convergence_failure:
	[[ "$script_content" == *'quality:convergence_failure:*'* ]]
}

@test "merge stage calls comment_pr when merge is blocked" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'Merge Blocked — Unresolved Quality Feedback'* ]]
}

@test "merge stage sets final state to merge_blocked when blocked" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'set_final_state "merge_blocked"'* ]]
}

@test "merge stage exits 0 (not error) when merge is blocked" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# Blocked merge must exit 0 (leave PR open, not fail the pipeline).
	# Find the line number of set_final_state "merge_blocked", then check
	# that the next exit statement in the same block is exit 0.
	local block_pos next_exit
	block_pos=$(grep -n 'set_final_state "merge_blocked"' <<< "$script_content" \
		| tail -1 | cut -d: -f1)
	next_exit=$(awk "NR>$block_pos && /exit [0-9]/{ print; exit }" <<< "$script_content")
	[[ "$next_exit" == *'exit 0'* ]]
}

@test "merge stage block check precedes merge-mr.sh call" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# BLOCK_MERGE_ON_CONVERGENCE_FAILURE check must appear before merge-mr.sh
	local block_pos merge_pos
	block_pos=$(grep -n 'BLOCK_MERGE_ON_CONVERGENCE_FAILURE' <<< "$script_content" \
		| tail -1 | cut -d: -f1)
	merge_pos=$(grep -n 'merge-mr.sh' <<< "$script_content" \
		| tail -1 | cut -d: -f1)

	(( block_pos < merge_pos ))
}

@test "merge stage logs bypass message when BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0 — skipping merge-block check'* ]]
}

# =============================================================================
# FUNCTIONAL: merge_blocked_reason written to status.json
# =============================================================================

@test "status.json gains merge_blocked_reason when jq command is run" {
	# Simulate what the convergence failure handler does
	local block_reason="Quality loop convergence failure: 75% of issues repeating at main (iter=3)"
	jq --arg reason "$block_reason" \
		'.merge_blocked_reason = $reason | .last_update = (now | todate)' \
		"$STATUS_FILE" > "${STATUS_FILE}.tmp" \
		&& mv "${STATUS_FILE}.tmp" "$STATUS_FILE"

	local stored
	stored=$(jq -r '.merge_blocked_reason' "$STATUS_FILE")
	[[ "$stored" == "$block_reason" ]]
}

@test "status.json merge_blocked_reason includes repeating issues" {
	local block_reason
	block_reason=$(printf 'Quality loop convergence failure: 60%% of issues repeating at pre-commit (iter=2)\nRepeating issues:\n- Missing null check\n- Unused import')
	jq --arg reason "$block_reason" \
		'.merge_blocked_reason = $reason' \
		"$STATUS_FILE" > "${STATUS_FILE}.tmp" \
		&& mv "${STATUS_FILE}.tmp" "$STATUS_FILE"

	local stored
	stored=$(jq -r '.merge_blocked_reason' "$STATUS_FILE")
	[[ "$stored" == *"Repeating issues"* ]]
}

# =============================================================================
# FUNCTIONAL: merge stage block check logic
# =============================================================================

@test "blocked_reason is read from merge_blocked_reason field in status.json" {
	# Write a merge_blocked_reason to status.json
	jq '.merge_blocked_reason = "test block reason"' \
		"$STATUS_FILE" > "${STATUS_FILE}.tmp" \
		&& mv "${STATUS_FILE}.tmp" "$STATUS_FILE"

	local blocked_reason
	blocked_reason=$(jq -r '.merge_blocked_reason // empty' "$STATUS_FILE" 2>/dev/null)
	[[ "$blocked_reason" == "test block reason" ]]
}

@test "DEGRADED_STAGES fallback detects quality:convergence_failure entry" {
	declare -a test_stages=("quality:max_iterations:main:iter=5" \
		"quality:convergence_failure:main:iter=3")

	local blocked_reason=""
	local _ds
	for _ds in "${test_stages[@]}"; do
		if [[ "$_ds" == quality:convergence_failure:* ]]; then
			blocked_reason="Quality loop convergence failure recorded in degraded_stages: $_ds"
			break
		fi
	done

	[[ -n "$blocked_reason" ]]
	[[ "$blocked_reason" == *"quality:convergence_failure:main:iter=3"* ]]
}

@test "DEGRADED_STAGES fallback returns empty when no convergence failure present" {
	declare -a test_stages=("quality:max_iterations:main:iter=5" \
		"test:max_iterations:iter=7")

	local blocked_reason=""
	local _ds
	for _ds in "${test_stages[@]}"; do
		if [[ "$_ds" == quality:convergence_failure:* ]]; then
			blocked_reason="Quality loop convergence failure recorded in degraded_stages: $_ds"
			break
		fi
	done

	[[ -z "$blocked_reason" ]]
}

@test "BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0 disables block check" {
	export BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0

	# Even with a blocked reason in status.json, setting the flag to 0
	# should bypass the check
	jq '.merge_blocked_reason = "should be ignored"' \
		"$STATUS_FILE" > "${STATUS_FILE}.tmp" \
		&& mv "${STATUS_FILE}.tmp" "$STATUS_FILE"

	# The gate: if flag is 0, skip reading blocked_reason
	local blocked_reason=""
	if [[ "${BLOCK_MERGE_ON_CONVERGENCE_FAILURE:-1}" != "0" ]]; then
		blocked_reason=$(jq -r '.merge_blocked_reason // empty' "$STATUS_FILE" 2>/dev/null)
	fi

	[[ -z "$blocked_reason" ]]
}

@test "BLOCK_MERGE_ON_CONVERGENCE_FAILURE=1 enables block check by default" {
	# Unset so the default kicks in
	unset BLOCK_MERGE_ON_CONVERGENCE_FAILURE

	jq '.merge_blocked_reason = "block is active"' \
		"$STATUS_FILE" > "${STATUS_FILE}.tmp" \
		&& mv "${STATUS_FILE}.tmp" "$STATUS_FILE"

	local blocked_reason=""
	if [[ "${BLOCK_MERGE_ON_CONVERGENCE_FAILURE:-1}" != "0" ]]; then
		blocked_reason=$(jq -r '.merge_blocked_reason // empty' "$STATUS_FILE" 2>/dev/null)
	fi

	[[ "$blocked_reason" == "block is active" ]]
}

# =============================================================================
# FUNCTIONAL: merge stage skipped when merge_blocked_reason is set
# =============================================================================

@test "merge stage gate returns blocked_reason when merge_blocked_reason in status.json" {
	# Simulate the merge gate: with BLOCK_MERGE_ON_CONVERGENCE_FAILURE=1 (default)
	# and merge_blocked_reason persisted in status.json, the gate must return a
	# non-empty blocked_reason — meaning merge-mr.sh would be skipped.
	jq --arg r "Quality loop convergence failure: 75% of issues repeating at pre-commit (iter=2)" \
		'.merge_blocked_reason = $r' \
		"$STATUS_FILE" > "${STATUS_FILE}.tmp" \
		&& mv "${STATUS_FILE}.tmp" "$STATUS_FILE"

	unset BLOCK_MERGE_ON_CONVERGENCE_FAILURE  # ensure default (1) is used

	local blocked_reason=""
	if [[ "${BLOCK_MERGE_ON_CONVERGENCE_FAILURE:-1}" != "0" ]]; then
		blocked_reason=$(jq -r '.merge_blocked_reason // empty' \
			"$STATUS_FILE" 2>/dev/null)
	fi

	[[ -n "$blocked_reason" ]]
	[[ "$blocked_reason" == *"pre-commit"* ]]
}

@test "merge stage gate skips merge-mr.sh when DEGRADED_STAGES has convergence entry and no status.json field" {
	# Fallback path: no merge_blocked_reason in status.json but DEGRADED_STAGES
	# has a quality:convergence_failure entry.  The gate must still produce a
	# non-empty blocked_reason so merge-mr.sh is skipped.
	declare -a deg=("quality:convergence_failure:main:iter=3")

	local blocked_reason=""
	local _ds
	for _ds in "${deg[@]}"; do
		if [[ "$_ds" == quality:convergence_failure:* ]]; then
			blocked_reason="Quality loop convergence failure recorded in degraded_stages: $_ds"
			break
		fi
	done

	[[ -n "$blocked_reason" ]]
	[[ "$blocked_reason" == *"quality:convergence_failure:main:iter=3"* ]]
}

# =============================================================================
# FUNCTIONAL: BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0 restores old merge behavior
# =============================================================================

@test "BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0 allows merge even when DEGRADED_STAGES has convergence failure" {
	# Old (pre-fix) behavior: merge proceeds regardless of convergence failure.
	# With =0 the gate is bypassed — merge_blocked_reason must stay empty.
	export BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0
	DEGRADED_STAGES=("quality:convergence_failure:main:iter=2")

	jq '.merge_blocked_reason = "should be bypassed"' \
		"$STATUS_FILE" > "${STATUS_FILE}.tmp" \
		&& mv "${STATUS_FILE}.tmp" "$STATUS_FILE"

	local blocked_reason=""
	if [[ "${BLOCK_MERGE_ON_CONVERGENCE_FAILURE:-1}" != "0" ]]; then
		blocked_reason=$(jq -r '.merge_blocked_reason // empty' "$STATUS_FILE" 2>/dev/null)
		if [[ -z "$blocked_reason" ]]; then
			local _ds
			for _ds in "${DEGRADED_STAGES[@]}"; do
				if [[ "$_ds" == quality:convergence_failure:* ]]; then
					blocked_reason="Quality loop convergence failure recorded in degraded_stages: $_ds"
					break
				fi
			done
		fi
	fi

	# Gate bypassed — blocked_reason must be empty so merge-mr.sh is reached
	[[ -z "$blocked_reason" ]]
}

# =============================================================================
# FUNCTIONAL: pr_review:max_iterations blocks merge (issue #594)
# =============================================================================
# A PR-review loop that exhausts its iterations without an approved verdict
# records "pr_review:max_iterations:*" in degraded_stages. The merge gate must
# treat this as a blocking condition (review never converged), same as a
# quality:convergence_failure, and leave the PR OPEN instead of auto-merging.

@test "orchestrator merge gate scans DEGRADED_STAGES for pr_review:max_iterations" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# The merge-gate fallback loop must match a pr_review:max_iterations entry
	[[ "$script_content" == *'pr_review:max_iterations:*'* ]]
}

@test "pr_review:max_iterations in degraded_stages produces a merge block" {
	# Mirror the merge-gate fallback scan (Gate B): a pr_review:max_iterations
	# entry must yield a non-empty blocked_reason so merge-mr.sh is skipped.
	declare -a deg=("pr_review:max_iterations:iter=3")

	local blocked_reason=""
	local _dsp
	for _dsp in "${deg[@]}"; do
		if [[ "$_dsp" == pr_review:max_iterations:* || "$_dsp" == pr_review:wall_timeout ]]; then
			blocked_reason="PR review loop ended without an approved verdict (degraded_stages: $_dsp)."
			break
		fi
	done

	[[ -n "$blocked_reason" ]]
	[[ "$blocked_reason" == *"pr_review:max_iterations:iter=3"* ]]
}

@test "quality:convergence_failure still blocks when pr_review entry absent (regression)" {
	# AC2: existing convergence blocking behaviour is unaffected.
	declare -a deg=("quality:convergence_failure:main:iter=3")

	local blocked_reason=""
	local _ds
	for _ds in "${deg[@]}"; do
		if [[ "$_ds" == quality:convergence_failure:* ]]; then
			blocked_reason="Quality loop convergence failure recorded in degraded_stages: $_ds"
			break
		fi
	done

	[[ -n "$blocked_reason" ]]
	[[ "$blocked_reason" == *"quality:convergence_failure:main:iter=3"* ]]
}

@test "process-pr SKILL.md falls back to degraded_stages scan for pr_review:max_iterations" {
	local skill_file
	# Prefer the post-git-mv plugin layout; fall back to the legacy layout.
	skill_file="$(dirname "$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")")/plugins/pipeline-core/skills/process-pr/SKILL.md"
	[[ -f "$skill_file" ]] || skill_file="$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")/skills/process-pr/SKILL.md"

	[[ -f "$skill_file" ]]
	# Skill must document the pr_review:max_iterations fallback path (AC4: no
	# orchestrator<->process-pr drift).
	grep -q 'pr_review:max_iterations' "$skill_file"
}

@test "process-pr SKILL.md falls back to degraded_stages scan for quality:fix_failed" {
	local skill_file
	skill_file="$(dirname "$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")")/plugins/pipeline-core/skills/process-pr/SKILL.md"
	[[ -f "$skill_file" ]] || skill_file="$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")/skills/process-pr/SKILL.md"

	[[ -f "$skill_file" ]]
	# Skill-drift guard: the orchestrator partial gate blocks on this token, so
	# Step 4a must too.
	grep -q 'startswith("quality:fix_failed")' "$skill_file"
	grep -q 'quality:fix_failed' "$ORCHESTRATOR_SCRIPT"
}

# =============================================================================
# STATIC ANALYSIS: process-pr schema includes merge_blocked status
# =============================================================================

@test "process-pr schema allows merge_blocked as a valid status" {
	local schema_file
	schema_file="$SCRIPT_DIR/schemas/process-pr.json"

	[[ -f "$schema_file" ]]
	grep -q '"merge_blocked"' "$schema_file"
}

# =============================================================================
# BEHAVIORAL: process-pr SKILL.md contains AC4 merge-block gate logic
# =============================================================================
# SKILL_FILE is derived from ORCHESTRATOR_SCRIPT (set at load time, real path).
# SCRIPT_DIR is re-set by sourced orchestrator functions and points to TEST_TMP.

@test "process-pr SKILL.md reads merge_blocked_reason from status.json before merging" {
	local skill_file
	# Prefer the post-git-mv plugin layout; fall back to the legacy layout.
	skill_file="$(dirname "$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")")/plugins/pipeline-core/skills/process-pr/SKILL.md"
	[[ -f "$skill_file" ]] || skill_file="$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")/skills/process-pr/SKILL.md"

	[[ -f "$skill_file" ]]
	grep -q '\.merge_blocked_reason // empty' "$skill_file"
}

@test "process-pr SKILL.md block check precedes merge-mr.sh invocation" {
	local skill_file
	# Prefer the post-git-mv plugin layout; fall back to the legacy layout.
	skill_file="$(dirname "$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")")/plugins/pipeline-core/skills/process-pr/SKILL.md"
	[[ -f "$skill_file" ]] || skill_file="$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")/skills/process-pr/SKILL.md"

	[[ -f "$skill_file" ]]

	# The skill no longer merges (issue #853): it returns `approved` and the
	# orchestrator performs the merge in shell via merge-mr.sh, so the guard
	# refusing a PR with a failed check sits on the only path rather than on a
	# path the model may or may not take. The ordering invariant this test
	# exists for is unchanged — the merge block must be evaluated BEFORE the
	# skill hands off for merging — but the handoff is now the `approved`
	# return rather than a merge-mr.sh invocation.
	local block_line handoff_line
	block_line=$(grep -n 'merge_blocked_reason // empty' "$skill_file" | head -1 | cut -d: -f1)
	handoff_line=$(grep -n '^### Step 4b:' "$skill_file" | head -1 | cut -d: -f1)

	[[ -n "$block_line" ]]
	[[ -n "$handoff_line" ]]
	(( block_line < handoff_line ))
}

@test "process-pr SKILL.md does not merge — the orchestrator does (issue #853)" {
	local skill_file
	skill_file="$(dirname "$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")")/plugins/pipeline-core/skills/process-pr/SKILL.md"
	[[ -f "$skill_file" ]] || skill_file="$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")/skills/process-pr/SKILL.md"

	[[ -f "$skill_file" ]]

	# An executable merge-mr.sh invocation must not reappear in the skill: that
	# is what made the merge contingent on model compliance.
	if grep -qE '^"\$PLATFORM_DIR/merge-mr\.sh" "\$PR_NUMBER"' "$skill_file"; then
		fail "SKILL.md instructs the model to merge again — see #853"
	fi
	grep -q 'approved' "$skill_file"
}

@test "process-pr SKILL.md exits without merging when MERGE_BLOCKED_REASON is set" {
	local skill_file
	# Prefer the post-git-mv plugin layout; fall back to the legacy layout.
	skill_file="$(dirname "$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")")/plugins/pipeline-core/skills/process-pr/SKILL.md"
	[[ -f "$skill_file" ]] || skill_file="$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")/skills/process-pr/SKILL.md"

	[[ -f "$skill_file" ]]
	# Skill must document a non-merge exit path when the block reason is populated
	grep -q 'MERGE BLOCKED' "$skill_file"
	grep -q 'Leave the PR open' "$skill_file"
}

@test "process-pr SKILL.md supports BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0 override" {
	local skill_file
	# Prefer the post-git-mv plugin layout; fall back to the legacy layout.
	skill_file="$(dirname "$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")")/plugins/pipeline-core/skills/process-pr/SKILL.md"
	[[ -f "$skill_file" ]] || skill_file="$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")/skills/process-pr/SKILL.md"

	[[ -f "$skill_file" ]]
	grep -q 'BLOCK_MERGE_ON_CONVERGENCE_FAILURE' "$skill_file"
}

@test "process-pr SKILL.md falls back to degraded_stages scan when merge_blocked_reason absent" {
	local skill_file
	# Prefer the post-git-mv plugin layout; fall back to the legacy layout.
	skill_file="$(dirname "$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")")/plugins/pipeline-core/skills/process-pr/SKILL.md"
	[[ -f "$skill_file" ]] || skill_file="$(dirname "$(dirname "$ORCHESTRATOR_SCRIPT")")/skills/process-pr/SKILL.md"

	[[ -f "$skill_file" ]]
	# Skill must document the degraded_stages fallback path
	grep -q 'degraded_stages' "$skill_file"
	grep -q 'quality:convergence_failure' "$skill_file"
}

# =============================================================================
# STATIC ANALYSIS: max-iterations check runs after that iteration's review
# (issue #651 — budget the verdict, not the round-trip)
# =============================================================================
# The check must sit in the changes_requested (else) branch, after the PR
# comment for the current iteration's review has already been posted — so a
# fix applied on iteration N is always followed by a review on iteration N+1
# before the loop can block on max_iterations. A check at the top of the
# loop (before that iteration's review runs) would let the loop exit without
# ever re-reviewing the final fix, which is the bug #651 fixed.

@test "max_iterations check is inside the changes_requested branch, not at loop top" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# The review-verdict branch and the max_iterations check must both be
	# present, and the check must reference the current iteration's fix
	# guard (pr_iteration >= pr_review_max_iter), not the pre-#651
	# strictly-greater-than top-of-loop form.
	[[ "$script_content" == *'if (( pr_iteration >= pr_review_max_iter )); then'* ]]
}

@test "max_iterations check follows the current-iteration PR review comment (re-review before block)" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# Two `if (( pr_iteration >= pr_review_max_iter )); then` guards exist
	# (issue #651 follow-up): an earlier one in the review-timeout retry
	# branch (bounds repeated timeouts, runs before any verdict), and the
	# verdict-based one in the changes_requested branch this test targets
	# — take the LAST occurrence to reach the latter.
	local review_comment_pos maxiter_check_pos
	review_comment_pos=$(grep -n 'comment_pr "\$pr_number" "PR Review (Iteration \$pr_iteration)"' \
		<<< "$script_content" | head -1 | cut -d: -f1)
	maxiter_check_pos=$(grep -n 'if (( pr_iteration >= pr_review_max_iter )); then' \
		<<< "$script_content" | tail -1 | cut -d: -f1)

	[[ -n "$review_comment_pos" ]]
	[[ -n "$maxiter_check_pos" ]]
	# The check must come AFTER the review comment for the same iteration,
	# proving the review already ran before the loop can block.
	(( maxiter_check_pos > review_comment_pos ))
}

@test "max_iterations check is guarded by review_verdict != approved" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# Extract the review-verdict branch and confirm the max_iterations
	# check lives in the else (changes_requested) arm, not the approved arm.
	local verdict_block
	verdict_block=$(awk \
		'/if \[\[ "\$review_verdict" == "approved" \]\]; then/,/log "PR review requested changes\. Fixing\.\.\."/' \
		"$ORCHESTRATOR_SCRIPT" 2>/dev/null || true)

	[[ "$verdict_block" == *'pr_approved=true'* ]]
	[[ "$verdict_block" == *'if (( pr_iteration >= pr_review_max_iter )); then'* ]]
	[[ "$verdict_block" == *'pr_review:max_iterations:iter=$pr_iteration'* ]]
}

@test "no stale top-of-loop max_iterations check precedes the current-iteration review (regression)" {
	# Pre-#651 bug: a strictly-greater-than check ran at the top of the loop,
	# before that iteration's review, so a fix could go unreviewed. Guard
	# against reintroducing a check that fires before the review comment.
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	local loop_start_pos review_comment_pos
	loop_start_pos=$(grep -n 'while \[\[ "\$pr_approved" != "true" \]\]; do' \
		<<< "$script_content" | head -1 | cut -d: -f1)
	review_comment_pos=$(grep -n 'comment_pr "\$pr_number" "PR Review (Iteration \$pr_iteration)"' \
		<<< "$script_content" | head -1 | cut -d: -f1)

	local between
	between=$(sed -n "${loop_start_pos},${review_comment_pos}p" "$ORCHESTRATOR_SCRIPT")

	[[ "$between" != *'pr_iteration > pr_review_max_iter'* ]]
}

@test "review-timeout retry branch bounds pr_iteration before its continue (issue #651 follow-up)" {
	# Moving the max_iterations check into the changes_requested branch left
	# the timeout branch unbounded: it `continue`s without ever reaching a
	# verdict, so repeated review timeouts could burn more review stages than
	# max_iter and exit as pr_review:wall_timeout instead of max_iterations.
	local script_content timeout_start continue_pos timeout_block
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	timeout_start=$(grep -n 'log_warn "PR review timed out on iteration \$pr_iteration' \
		<<< "$script_content" | head -1 | cut -d: -f1)
	[[ -n "$timeout_start" ]]

	# First `continue` at or after the timeout log ends this branch.
	continue_pos=$(awk -v s="$timeout_start" \
		'NR >= s && $1 == "continue" { print NR; exit }' "$ORCHESTRATOR_SCRIPT")
	[[ -n "$continue_pos" ]]

	timeout_block=$(sed -n "${timeout_start},${continue_pos}p" "$ORCHESTRATOR_SCRIPT")

	[[ "$timeout_block" == *'if (( pr_iteration >= pr_review_max_iter )); then'* ]]
	[[ "$timeout_block" == *'pr_review:max_iterations:iter=$pr_iteration'* ]]
	[[ "$timeout_block" == *'pr_approved=true'* ]]
}

@test "persisted pr_review_iterations are re-checked on resume before the loop runs a review" {
	# pr_review_iterations survives in status.json across runs. Without an
	# entry guard, every resume increments and performs one more full review
	# before the in-branch check can block, so repeated resumes each buy an
	# extra review beyond the configured cap.
	local script_content loop_start_pos entry_guard_pos before_loop
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	loop_start_pos=$(grep -n 'while \[\[ "\$pr_approved" != "true" \]\]; do' \
		<<< "$script_content" | head -1 | cut -d: -f1)
	entry_guard_pos=$(grep -n 'pr_review_iterations_at_entry >= pr_review_max_iter' \
		<<< "$script_content" | head -1 | cut -d: -f1)

	[[ -n "$entry_guard_pos" ]]
	# The guard must run BEFORE the loop, not inside it.
	(( entry_guard_pos < loop_start_pos ))

	before_loop=$(sed -n "1,${loop_start_pos}p" "$ORCHESTRATOR_SCRIPT")
	[[ "$before_loop" == *'.pr_review_iterations // 0'* ]]
	[[ "$before_loop" == *'pr_review:max_iterations:iter=$pr_review_iterations_at_entry'* ]]
}

# =============================================================================
# FUNCTIONAL + STATIC: the two block reasons (max_iterations vs wall_timeout)
# are textually and structurally distinguishable (issue #651)
# =============================================================================

@test "max_iterations and wall_timeout block-reason messages are distinct strings" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'"PR review loop ended without an approved verdict after max iterations (pr_review:max_iterations:iter=$pr_iteration)."'* ]]
	[[ "$script_content" == *'"PR review loop hit the global orchestrator wall-clock timeout${wall_timeout_clause} — budget exhausted without re-review, not a confirmed reviewer rejection (pr_review:wall_timeout)."'* ]]
	[[ "$script_content" == *'"PR review loop hit its own PR-review wall-clock budget${pr_review_wall_timeout_clause} — budget exhausted without re-review, not a confirmed reviewer rejection (pr_review:wall_timeout)."'* ]]
}

@test "wall_timeout messages name budget-exhaustion-without-re-review; max_iterations names rejection (issue #651 AC4)" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	# wall_timeout: the situation is budget exhaustion before a
	# confirming re-review ran — explicitly NOT a reviewer rejection.
	[[ "$script_content" == *'budget exhausted without re-review, not a confirmed reviewer rejection (pr_review:wall_timeout)'* ]]

	# max_iterations: the situation is that every review iteration ran
	# and re-reviewed the last fix, yet none approved — a genuine
	# rejection outcome, not a budget artifact.
	[[ "$script_content" == *'after max iterations (pr_review:max_iterations:iter=$pr_iteration)'* ]]
	[[ "$script_content" == *'after re-reviewing the last fix'* ]]
}

@test "max_iterations and wall_timeout DEGRADED_STAGES tags use distinct prefixes" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")

	[[ "$script_content" == *'DEGRADED_STAGES+=("pr_review:max_iterations:iter=$pr_iteration")'* ]]
	[[ "$script_content" == *'DEGRADED_STAGES+=("pr_review:wall_timeout")'* ]]
}

@test "persisted max_iterations and wall_timeout reasons are distinguishable by glob in the merge gate" {
	# Mirrors the Gate B fallback scan (merge_pr): both tags are recognised,
	# but the interpolated $_dsp preserves which situation actually fired.
	local -a max_iter_case=("pr_review:max_iterations:iter=3")
	local -a wall_timeout_case=("pr_review:wall_timeout")

	local reason=""
	local _dsp
	for _dsp in "${max_iter_case[@]}"; do
		if [[ "$_dsp" == pr_review:max_iterations:* || "$_dsp" == pr_review:wall_timeout ]]; then
			reason="PR review loop ended without an approved verdict (degraded_stages: $_dsp)."
			break
		fi
	done
	local max_iter_reason="$reason"

	reason=""
	for _dsp in "${wall_timeout_case[@]}"; do
		if [[ "$_dsp" == pr_review:max_iterations:* || "$_dsp" == pr_review:wall_timeout ]]; then
			reason="PR review loop ended without an approved verdict (degraded_stages: $_dsp)."
			break
		fi
	done
	local wall_timeout_reason="$reason"

	[[ -n "$max_iter_reason" ]]
	[[ -n "$wall_timeout_reason" ]]
	# Both reach the same generic prefix, but the embedded tag still
	# distinguishes which situation occurred.
	[[ "$max_iter_reason" != "$wall_timeout_reason" ]]
	[[ "$max_iter_reason" == *"pr_review:max_iterations:iter=3"* ]]
	[[ "$wall_timeout_reason" == *"pr_review:wall_timeout"* ]]
}

@test "persist_merge_blocked_reason stores distinct text for max_iterations vs wall_timeout" {
	persist_merge_blocked_reason \
		"PR review loop ended without an approved verdict after max iterations (pr_review:max_iterations:iter=2)."

	local stored
	stored=$(jq -r '.merge_blocked_reason' "$STATUS_FILE")

	[[ "$stored" == *"max iterations"* ]]
	[[ "$stored" == *"pr_review:max_iterations:iter=2"* ]]
	[[ "$stored" != *"wall-clock"* ]]
}

@test "persist_merge_blocked_reason stores distinct text for wall_timeout vs max_iterations" {
	persist_merge_blocked_reason \
		"PR review loop hit its wall-clock budget before the last fix could be re-reviewed — budget exhausted without re-review, not a confirmed reviewer rejection (pr_review:wall_timeout)."

	local stored
	stored=$(jq -r '.merge_blocked_reason' "$STATUS_FILE")

	[[ "$stored" == *"wall-clock budget"* ]]
	[[ "$stored" == *"pr_review:wall_timeout"* ]]
	[[ "$stored" == *"without re-review"* ]]
	[[ "$stored" != *"max iterations"* ]]
}

# =============================================================================
# FUNCTIONAL: wall-clock budget re-derived for the verdict-budgeted worst
# case — max_iter reviews AND (max_iter-1) fixes (issue #651 AC3)
# =============================================================================

@test "calc_orchestrator_wall_time includes the fix term so wall_timeout doesn't replace max_iterations as the block kind" {
	# Worst case per the #651 accounting: MAX_PR_REVIEW_ITERATIONS reviews,
	# MAX_PR_REVIEW_ITERATIONS-1 fixes (the final rejected review blocks
	# immediately instead of buying one more unreviewed fix). Omitting the
	# fix term undercounts the loop's real wall-clock need.
	export MAX_PR_REVIEW_ITERATIONS=2
	unset PR_REVIEW_WALL_BUDGET TEST_LOOP_WALL_BUDGET

	local pr_fix_timeout test_budget expected total
	pr_fix_timeout=$(get_stage_timeout "fix-pr-review-iter" "")
	test_budget=$(calc_test_loop_budget)
	# pr_budget = 1200 * 2 reviews + pr_fix_timeout * 1 fix + slack
	expected=$(( test_budget \
		+ (1200 * 2 + pr_fix_timeout * 1 + PR_REVIEW_WALL_TIME_SLACK) \
		+ 5700 ))

	total=$(calc_orchestrator_wall_time)

	[ "$total" -eq "$expected" ]
}

@test "calc_orchestrator_wall_time grows with MAX_PR_REVIEW_ITERATIONS (fix term scales with iterations, not just reviews)" {
	unset PR_REVIEW_WALL_BUDGET TEST_LOOP_WALL_BUDGET

	export MAX_PR_REVIEW_ITERATIONS=1
	local total_one
	total_one=$(calc_orchestrator_wall_time)

	export MAX_PR_REVIEW_ITERATIONS=3
	local total_three
	total_three=$(calc_orchestrator_wall_time)

	# Going from 1 to 3 iterations adds 2 more reviews AND 2 more fixes
	# (max_iter-1 fixes), so the delta must exceed just the review term.
	local review_only_delta=$(( 1200 * 2 ))
	local actual_delta=$(( total_three - total_one ))

	(( actual_delta > review_only_delta ))
}

# =============================================================================
# FUNCTIONAL: test-loop degradation markers block merge (issue #969)
# =============================================================================
# These run the REAL Gate A block extracted from the orchestrator, not a
# hand-copied mirror, so a drift in the case patterns turns them red.

# Evaluate the orchestrator's Gate A against the current DEGRADED_STAGES and
# status.json; prints "<kind>|<reason>" (both empty when merge is allowed).
run_gate_a() {
	local block
	block=$(awk '
		/if \[\[ "\$\{BLOCK_MERGE_ON_CONVERGENCE_FAILURE:-1\}" == "0" \]\]; then/ { grab=1 }
		grab { print }
		grab && /^        fi$/ { exit }
	' "$ORCHESTRATOR_SCRIPT")
	[[ -n "$block" && "$block" == *'test:oscillation:*'* ]] || return 99

	eval "_gate_a() {
		local merge_blocked_reason='' merge_block_kind=''
		local _persisted
		_persisted=\$(jq -r '.merge_blocked_reason // empty' \"\$STATUS_FILE\")
		log() { :; }
		$block
		printf '%s|%s' \"\$merge_block_kind\" \"\$merge_blocked_reason\"
	}"
	_gate_a
}

@test "Gate A blocks merge for every test-loop degradation marker" {
	local marker
	for marker in \
		"test:wall_timeout:iter=2" \
		"test:wall_timeout_budget:iter=2" \
		"test:max_iterations:iter=5" \
		"test:bats_incomplete:iter=1" \
		"test:oscillation:iter=3"; do
		DEGRADED_STAGES=("$marker")
		run run_gate_a
		[ "$status" -eq 0 ]
		[[ "$output" == "convergence|Test loop convergence failure recorded in degraded_stages: $marker" ]]
	done
}

@test "Gate A: superseded bats_incomplete mark does not block merge (#1152)" {
	DEGRADED_STAGES=("test:bats_incomplete_superseded:iter=1")
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == "|" ]]
}

@test "Gate A appends the CI state suffix only for the deferred mark with a non-empty reason (#1392)" {
	local reason="head mismatch: local aaa vs PR bbb"

	# Deferred mark + non-empty reason -> suffix carries the reason text.
	DEGRADED_STAGES=("test:bats_incomplete:deferred")
	BATS_CI_VERIFY_REASON="$reason"
	run run_gate_a
	if [ "$status" -eq 99 ]; then
		echo "Gate A arm could not be extracted from $ORCHESTRATOR_SCRIPT (anchor drift)" >&2
		return 1
	fi
	[ "$status" -eq 0 ]
	[[ "$output" == "convergence|Test loop convergence failure recorded in degraded_stages: test:bats_incomplete:deferred (CI state: $reason)" ]]

	# Deferred mark + empty reason -> no suffix.
	BATS_CI_VERIFY_REASON=""
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == "convergence|Test loop convergence failure recorded in degraded_stages: test:bats_incomplete:deferred" ]]
	[[ "$output" != *"CI state"* ]]

	# Non-deferred bats_incomplete mark + non-empty reason -> no suffix.
	BATS_CI_VERIFY_REASON="$reason"
	DEGRADED_STAGES=("test:bats_incomplete:iter=1")
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == "convergence|Test loop convergence failure recorded in degraded_stages: test:bats_incomplete:iter=1" ]]
	[[ "$output" != *"CI state"* ]]
}

_load_bats_outcome_for_gate() {
	local fn
	for fn in _supersede_bats_incomplete_marks \
		_bats_full_suite_outcome _bats_full_suite_failure_count; do
		eval "$(awk -v f="$fn" '$0 ~ "^"f"\\(\\) \\{" {g=1} g {print} g && /^}/ {exit}' "$ORCHESTRATOR_SCRIPT")"
	done
	log() { :; }
	log_warn() { :; }
	comment_issue() { :; }
}

@test "Gate A: bats_incomplete mark is not blocked after a green full suite (#1152)" {
	_load_bats_outcome_for_gate
	DEGRADED_STAGES=("test:bats_incomplete:iter=1")
	run run_gate_a
	[[ "$output" == convergence\|* ]]

	_bats_full_suite_outcome 0 "ok 1 a" "$BATS_TEST_TMPDIR/log"
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == "|" ]]
}

@test "Gate A: bats_incomplete mark stays blocked after a timed-out full suite (#1152)" {
	_load_bats_outcome_for_gate
	DEGRADED_STAGES=("test:bats_incomplete:iter=1")
	_bats_full_suite_outcome 124 "" "$BATS_TEST_TMPDIR/log"
	run run_gate_a
	[[ "$output" == convergence\|*test:bats_incomplete:iter=1 ]]
}

@test "Gate A: bats_incomplete mark stays blocked after an unmeasured full suite (#1152)" {
	_load_bats_outcome_for_gate
	DEGRADED_STAGES=("test:bats_incomplete:iter=1")
	_bats_full_suite_outcome 1 "" "$BATS_TEST_TMPDIR/log"
	run run_gate_a
	[[ "$output" == convergence\|*test:bats_incomplete:iter=1 ]]
}

@test "Gate A: max_iterations still blocks after a green full suite supersedes bats_incomplete (#1152)" {
	_load_bats_outcome_for_gate
	DEGRADED_STAGES=("test:bats_incomplete:iter=1" "test:max_iterations:iter=5")
	_bats_full_suite_outcome 0 "ok 1 a" "$BATS_TEST_TMPDIR/log"
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == "convergence|Test loop convergence failure recorded in degraded_stages: test:max_iterations:iter=5" ]]
}

@test "Gate A: bats_incomplete mark stays blocked when the full suite was not green (#1152)" {
	DEGRADED_STAGES=("test:bats_incomplete:iter=1" "test:bats_full_suite_red")
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == "convergence|Test loop convergence failure recorded in degraded_stages: test:bats_incomplete:iter=1" ]]
}

@test "Gate A does not block on non-loop test markers or an empty DEGRADED_STAGES" {
	DEGRADED_STAGES=()
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == "|" ]]

	DEGRADED_STAGES=("test:e2e_unvalidated" "test:full_suite_red")
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == "|" ]]
}

@test "Gate A: BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0 overrides a test-loop block" {
	export BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0
	DEGRADED_STAGES=("test:max_iterations:iter=5")
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == "|" ]]
}

@test "Gate A: BLOCK_MERGE_ON_CONVERGENCE_FAILURE=1 still blocks a test-loop marker" {
	export BLOCK_MERGE_ON_CONVERGENCE_FAILURE=1
	DEGRADED_STAGES=("test:oscillation:iter=3")
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == convergence\|* ]]
}

@test "Gate A: quality:convergence_failure still blocks alongside test markers (regression)" {
	DEGRADED_STAGES=("quality:convergence_failure:main:iter=3")
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == "convergence|Quality loop convergence failure"* ]]
}

# =============================================================================
# FUNCTIONAL: five previously-ungated degradation markers block merge (#1014)
# =============================================================================

@test "Gate A blocks merge for each of the five previously-ungated markers (#1014 AC1/AC2)" {
	local marker
	for marker in \
		"quality:oscillation:main:iter=3" \
		"quality:wall_timeout:iter=2" \
		"quality:max_iterations:main:iter=5" \
		"validation_fix:max_iterations:iter=4" \
		"test:commit_guard:iter=2"; do
		DEGRADED_STAGES=("$marker")
		# Gate A persists the first reason (first-write-wins); clear it so each
		# marker is evaluated fresh rather than reading the prior iteration's.
		jq 'del(.merge_blocked_reason)' "$STATUS_FILE" > "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"
		run run_gate_a
		[ "$status" -eq 0 ]
		# Non-empty kind, and the reason names the exact marker.
		[[ "$output" == *"|"* ]]
		[[ "${output%%|*}" == "convergence" ]]
		[[ "${output#*|}" == *"$marker"* ]]
	done
}

@test "Gate A: BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0 overrides the five new markers (#1014)" {
	export BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0
	local marker
	for marker in \
		"quality:oscillation:main:iter=3" \
		"quality:wall_timeout:iter=2" \
		"quality:max_iterations:main:iter=5" \
		"validation_fix:max_iterations:iter=4" \
		"test:commit_guard:iter=2"; do
		DEGRADED_STAGES=("$marker")
		run run_gate_a
		[ "$status" -eq 0 ]
		[[ "$output" == "|" ]]
	done
}

@test "a run whose only degraded marker is test:commit_guard:iter=2 is blocked, not completed (#1014 AC4)" {
	DEGRADED_STAGES=("test:commit_guard:iter=2")
	run run_gate_a
	[ "$status" -eq 0 ]
	[[ "$output" == convergence\|* ]]
	[[ "$output" != "|" ]]
}

@test "quality-loop oscillation bail exits the loop without setting loop_approved=true (#1014 AC3)" {
	local block
	block=$(awk '
		/if \[\[ "\$oscillation_detected" == "true" \]\]; then/ { grab=1 }
		grab { print }
		grab && /^            fi$/ { exit }
	' "$ORCHESTRATOR_SCRIPT")
	[[ -n "$block" ]]
	[[ "$block" == *'quality:oscillation:'* ]]
	# Still leaves the loop rather than iterating further.
	[[ "$block" == *'break'* ]]
	# ...but no longer reports approval on feedback it never resolved.
	[[ "$block" != *'loop_approved=true'* ]]
}

# =============================================================================
# FUNCTIONAL: undeclared pre-existing test edits are recorded (issue #969)
# =============================================================================

_undeclared_repo() {
	export TEST_PATH_PATTERNS='tests/*|*.bats'
	cd "$TEST_TMP" || return 1
	rm -rf repo && mkdir repo && cd repo || return 1
	git init -q -b test . && git config user.email t@t && git config user.name t
	mkdir tests src
	echo a > tests/old.bats; echo a > tests/other.bats; echo a > src/x.sh
	git add -A && git commit -qm base
	git checkout -qb feat
	echo b >> tests/old.bats; echo b >> src/x.sh; echo n > tests/new.bats
	git add -A && git commit -qm change
}

@test "undeclared edit to a pre-existing test file is recorded in DEGRADED_STAGES" {
	_undeclared_repo
	jq '.tasks = [{id:1,status:"completed",description:"Edit x",affected_files:["src/x.sh"]}]' \
		"$STATUS_FILE" > "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"
	DEGRADED_STAGES=()
	_record_undeclared_test_edits test
	[ "${#DEGRADED_STAGES[@]}" -eq 1 ]
	[ "${DEGRADED_STAGES[0]}" = "implement:undeclared_test_edit:tests/old.bats" ]
	# idempotent
	_record_undeclared_test_edits test
	[ "${#DEGRADED_STAGES[@]}" -eq 1 ]
}

@test "declared test edit is not recorded" {
	_undeclared_repo
	jq '.tasks = [{id:1,status:"completed",description:"Edit",affected_files:["src/x.sh","tests/old.bats"]}]' \
		"$STATUS_FILE" > "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"
	DEGRADED_STAGES=()
	_record_undeclared_test_edits test
	[ "${#DEGRADED_STAGES[@]}" -eq 0 ]
}

_set_tasks() {
	jq --argjson t "$1" '.tasks = $t' "$STATUS_FILE" > "$STATUS_FILE.tmp" \
		&& mv "$STATUS_FILE.tmp" "$STATUS_FILE"
}

@test "scope guard: empty TEST_PATH_PATTERNS records nothing" {
	_undeclared_repo
	export TEST_PATH_PATTERNS=''
	_set_tasks '[{"id":1,"description":"Edit","affected_files":["src/x.sh"]}]'
	DEGRADED_STAGES=()
	_record_undeclared_test_edits test
	[ "${#DEGRADED_STAGES[@]}" -eq 0 ]
}

@test "scope guard: a task with no declared scope skips the guard" {
	_undeclared_repo
	_set_tasks '[{"id":1,"description":"no files mentioned here"}]'
	DEGRADED_STAGES=()
	_record_undeclared_test_edits test
	[ "${#DEGRADED_STAGES[@]}" -eq 0 ]
}

@test "scope guard: newly added test files are not flagged" {
	_undeclared_repo
	_set_tasks '[{"id":1,"description":"Edit","affected_files":["src/x.sh"]}]'
	run _undeclared_test_edits test 1
	[ "$status" -eq 0 ]
	[[ "$output" == "tests/old.bats" ]]
}

@test "scope guard: a declared directory covers files under it" {
	_undeclared_repo
	_set_tasks '[{"id":1,"description":"Edit","affected_files":["src/x.sh","tests/"]}]'
	DEGRADED_STAGES=()
	_record_undeclared_test_edits test
	[ "${#DEGRADED_STAGES[@]}" -eq 0 ]
}

@test "scope guard: a file declared by any one task is not recorded" {
	_undeclared_repo
	_set_tasks '[{"id":1,"description":"A","affected_files":["src/x.sh"]},{"id":2,"description":"B","affected_files":["./tests/old.bats"]}]'
	DEGRADED_STAGES=()
	_record_undeclared_test_edits test
	[ "${#DEGRADED_STAGES[@]}" -eq 0 ]
}

@test "_task_declared_files prefers affected_files and normalises paths" {
	_set_tasks '[{"id":1,"description":"Touch `other/ignored.sh`","affected_files":["./src/a.sh","/lib/b.sh"]}]'
	run _task_declared_files 1
	[ "$status" -eq 0 ]
	[[ "$output" == $'src/a.sh\nlib/b.sh' ]]
}

@test "_task_declared_files falls back to the description when affected_files is empty" {
	_set_tasks '[{"id":1,"description":"Edit `src/foo.sh` please","affected_files":[]},{"id":2,"description":"Edit `src/bar.sh`"}]'
	run _task_declared_files 1
	[[ "$output" == "src/foo.sh" ]]
	run _task_declared_files 2
	[[ "$output" == "src/bar.sh" ]]
}

@test "_task_declared_files is empty for an unknown task or file-less description" {
	_set_tasks '[{"id":1,"description":"nothing"}]'
	run _task_declared_files 1
	[ -z "$output" ]
	run _task_declared_files 99
	[ -z "$output" ]
}

# =============================================================================
# OVERRIDE HINT: review-verdict reasons name both overrides
# =============================================================================

@test "override hint names both overrides for a persisted review-fix reason" {
	run _convergence_override_hint "Review fix failed at quality (error_kind=x)"
	[ "$status" -eq 0 ]
	[[ "$output" == *'BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0'* ]]
	[[ "$output" == *'BLOCK_MERGE_ON_PARTIAL=0'* ]]
}

@test "override hint names both overrides for pr_review max_iterations reason" {
	run _convergence_override_hint "PR review ended (pr_review:max_iterations:3)"
	[[ "$output" == *'BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0'* ]]
	[[ "$output" == *'BLOCK_MERGE_ON_PARTIAL=0'* ]]
}

@test "override hint names only the convergence override for a convergence reason" {
	run _convergence_override_hint "Quality loop convergence failure: 50% of issues repeating"
	[[ "$output" == *'BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0'* ]]
	[[ "$output" != *'BLOCK_MERGE_ON_PARTIAL'* ]]
}

@test "convergence comment uses the override hint function" {
	local script_content
	script_content=$(< "$ORCHESTRATOR_SCRIPT")
	[[ "$script_content" == *'$(_convergence_override_hint "$merge_blocked_reason")'* ]]
}

# =============================================================================
# #1327: CI verification of a deferred BATS suite precedes Gate A
# =============================================================================

@test "merge_pr calls _verify_deferred_bats_via_ci before Gate A blocks on the deferred mark" {
	# Helper must be defined, and invoked (not just mentioned in a comment)
	# inside merge_pr, after the branch-evidence recheck and before Gate A's
	# test:bats_incomplete:* case arm that sets the convergence block.
	declare -F _verify_deferred_bats_via_ci >/dev/null

	local call_line gate_line recheck_line
	call_line=$(grep -nE '^[[:space:]]*_verify_deferred_bats_via_ci([[:space:]]|$)' \
		"$ORCHESTRATOR_SCRIPT" | tail -1 | cut -d: -f1)
	[[ -n "$call_line" ]]

	recheck_line=$(grep -nE '^[[:space:]]*revalidate_partial_block_against_branch "\$BASE_BRANCH"' \
		"$ORCHESTRATOR_SCRIPT" | tail -1 | cut -d: -f1)
	gate_line=$(grep -n '# Gate A — quality-loop convergence failure' \
		"$ORCHESTRATOR_SCRIPT" | tail -1 | cut -d: -f1)
	[[ -n "$recheck_line" && -n "$gate_line" ]]

	(( recheck_line < call_line ))
	(( call_line < gate_line ))
}

@test "merge_pr call of _verify_deferred_bats_via_ci precedes Gate A's bypass branch" {
	# A call placed inside Gate A's else arm (after the gate decision) would
	# run too late to clear the mark.
	local call_line else_line
	call_line=$(grep -nE '^[[:space:]]*_verify_deferred_bats_via_ci([[:space:]]|$)' \
		"$ORCHESTRATOR_SCRIPT" | tail -1 | cut -d: -f1)
	else_line=$(grep -n 'BLOCK_MERGE_ON_CONVERGENCE_FAILURE:-1.*== "0"' \
		"$ORCHESTRATOR_SCRIPT" | tail -1 | cut -d: -f1)
	[[ -n "$call_line" && -n "$else_line" ]]
	(( call_line < else_line ))
}

# Extract the deferred-BATS CI block from a file (default: the orchestrator).
# Anchored on the MERGE GATE banner, not on indentation: the block runs from
# the _bats_ci_deferred declaration up to the banner, minus trailing comment
# and blank lines. Returns 99 when the block lacks the elif (which also
# covers an empty block), the skip log line or the helper call, or when
# the MERGE GATE banner is never reached.
extract_deferred_ci_block() {
	local file="${1:-$ORCHESTRATOR_SCRIPT}" block
	block=$(awk '
		/local _bats_ci_deferred=false/ { grab=1 }
		grab && /# MERGE GATE/ { reached=1; exit }
		grab { buf[++n]=$0 }
		END {
			if (!reached) exit 1
			while (n > 0 && buf[n] ~ /^[[:space:]]*(#.*)?$/) n--
			for (i = 1; i <= n; i++) print buf[i]
		}
	' "$file") || return 99
	grep -Eq '^[[:space:]]*elif[[:space:]]' <<<"$block" || return 99
	[[ "$block" == *'Skipping deferred BATS CI check'* ]] || return 99
	[[ "$block" == *'_verify_deferred_bats_via_ci'* ]] || return 99
	printf '%s\n' "$block"
}

# Evaluate the REAL deferred-BATS CI block from merge_pr against the current
# DEGRADED_STAGES, with the helper and log stubbed. Prints the recorded
# helper calls and log lines so a test can assert skipped-vs-called.
run_deferred_ci_block() {
	local block seed
	block=$(extract_deferred_ci_block "${1:-$ORCHESTRATOR_SCRIPT}") || return 99
	# %q-escape so a seed containing a single quote cannot break the eval.
	printf -v seed '%q' "${SEED_CI_REASON-}"

	eval "_ci_block() {
		local pr_number=42
		BATS_CI_VERIFY_REASON=$seed
		_verify_deferred_bats_via_ci() { echo \"HELPER_CALLED \$*\"; }
		log() { echo \"LOG \$*\"; }
		log_warn() { echo \"WARN \$*\"; }
		git() { echo deadbeef; }
		$block
		echo \"REASON=[\$BATS_CI_VERIFY_REASON]\"
	}"
	_ci_block
}

@test "merge_pr skips _verify_deferred_bats_via_ci and logs when BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0" {
	DEGRADED_STAGES=("test:bats_incomplete:deferred")
	export BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0
	run run_deferred_ci_block
	[ "$status" -eq 0 ]
	[[ "$output" != *HELPER_CALLED* ]]
	[[ "$output" == *'Skipping deferred BATS CI check'* ]]
}

@test "merge_pr skip branch clears a stale BATS_CI_VERIFY_REASON (#1397)" {
	DEGRADED_STAGES=("test:bats_incomplete:deferred")
	export BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0
	SEED_CI_REASON="stale reason from an earlier call" run run_deferred_ci_block
	[ "$status" -eq 0 ]
	[[ "$output" == *'Skipping deferred BATS CI check'* ]]
	[[ "$output" == *'REASON=[]'* ]]
}

@test "merge_pr skip branch handles a single-quoted seed reason" {
	DEGRADED_STAGES=("test:bats_incomplete:deferred")
	export BLOCK_MERGE_ON_CONVERGENCE_FAILURE=0
	SEED_CI_REASON="it's a stale reason" run run_deferred_ci_block
	[ "$status" -eq 0 ]
	[[ "$output" == *'Skipping deferred BATS CI check'* ]]
	[[ "$output" == *'REASON=[]'* ]]
}

@test "merge_pr still calls _verify_deferred_bats_via_ci without the bypass when the deferred mark is present" {
	DEGRADED_STAGES=("test:bats_incomplete:deferred")
	unset BLOCK_MERGE_ON_CONVERGENCE_FAILURE
	run run_deferred_ci_block
	[ "$status" -eq 0 ]
	[[ "$output" == *'HELPER_CALLED 42 deadbeef'* ]]
	[[ "$output" != *'Skipping deferred BATS CI check'* ]]
}

@test "extract_deferred_ci_block returns only the block from a tab-reindented copy" {
	local copy="$BATS_TEST_TMPDIR/reindented.sh"
	sed 's/^        /\t/' "$ORCHESTRATOR_SCRIPT" > "$copy"
	run extract_deferred_ci_block "$copy"
	[ "$status" -eq 0 ]
	[[ "$output" == *'local _bats_ci_deferred=false'* ]]
	[[ "$output" == *'_verify_deferred_bats_via_ci'* ]]
	[[ "$output" != *'MERGE GATE'* ]]
	[[ "$output" != *'merge_blocked_reason'* ]]
}

@test "extract_deferred_ci_block returns 99 when the block has no elif line" {
	local f="$BATS_TEST_TMPDIR/bad.sh"
	printf 'local _bats_ci_deferred=false\nif x; then\n  log "Skipping deferred BATS CI check"\nelse\n  _verify_deferred_bats_via_ci\nfi\n# MERGE GATE\n' > "$f"
	run extract_deferred_ci_block "$f"
	[ "$status" -eq 99 ]
}

@test "extract_deferred_ci_block returns 99 when the block has only a comment-only elif" {
	local f="$BATS_TEST_TMPDIR/bad.sh"
	printf 'local _bats_ci_deferred=false\nif x; then\n  log "Skipping deferred BATS CI check"\n# elif y; then\nelse\n  _verify_deferred_bats_via_ci\nfi\n# MERGE GATE\n' > "$f"
	run extract_deferred_ci_block "$f"
	[ "$status" -eq 99 ]
}

@test "extract_deferred_ci_block returns 99 when the block has no skip log line" {
	local f="$BATS_TEST_TMPDIR/bad.sh"
	printf 'local _bats_ci_deferred=false\nif x; then\n  :\nelif y; then\n  :\nelse\n  _verify_deferred_bats_via_ci\nfi\n# MERGE GATE\n' > "$f"
	run extract_deferred_ci_block "$f"
	[ "$status" -eq 99 ]
}

@test "extract_deferred_ci_block returns 99 when the block has no helper call" {
	local f="$BATS_TEST_TMPDIR/bad.sh"
	printf 'local _bats_ci_deferred=false\nif x; then\n  :\nelif y; then\n  log "Skipping deferred BATS CI check"\nfi\n# MERGE GATE\n' > "$f"
	run extract_deferred_ci_block "$f"
	[ "$status" -eq 99 ]
}

@test "extract_deferred_ci_block returns 99 when the MERGE GATE banner is never reached" {
	local f="$BATS_TEST_TMPDIR/nobanner.sh"
	printf 'local _bats_ci_deferred=false\nif x; then\n  :\nelif y; then\n  log "Skipping deferred BATS CI check"\nelse\n  _verify_deferred_bats_via_ci\nfi\n' > "$f"
	run extract_deferred_ci_block "$f"
	[ "$status" -eq 99 ]
}

@test "extract_deferred_ci_block returns 99 with empty output for an empty file" {
	local f="$BATS_TEST_TMPDIR/empty.sh"
	: > "$f"
	run extract_deferred_ci_block "$f"
	[ "$status" -eq 99 ]
	[ -z "$output" ]
}

@test "extract_deferred_ci_block returns 99 for a non-empty file with no _bats_ci_deferred anchor" {
	local f="$BATS_TEST_TMPDIR/noanchor.sh"
	printf 'if x; then\n  :\nelif y; then\n  log "Skipping deferred BATS CI check"\nelse\n  _verify_deferred_bats_via_ci\nfi\n# MERGE GATE\n' > "$f"
	run extract_deferred_ci_block "$f"
	[ "$status" -eq 99 ]
	[ -z "$output" ]
}

# =============================================================================
# FUNCTIONAL: persisted unverified-AC reason at the merge gate (issue #1336)
# =============================================================================
# Runs the REAL gate region of merge_pr (every gate, not only Gate A), so Gate
# A claiming the persisted AC reason as its own turns these red.

# Persist the AC reason with the real PR-review writer, then evaluate the
# merge gates against it; prints "<kind>|<reason>" (both empty when merge is
# allowed). Returns 99 when the gate region cannot be extracted.
run_merge_gates_with_unverified_ac() {
	local block
	block=$(awk '
		/local merge_blocked_reason=""/ { grab=1 }
		/log "merge_pr: merge_blocked_reason check done/ { reached=1; exit }
		grab { print }
		END { if (!reached) exit 1 }
	' "$ORCHESTRATOR_SCRIPT") || return 99
	[[ "$block" == *'BLOCK_MERGE_ON_UNVERIFIED_AC'* \
		&& "$block" == *'BLOCK_MERGE_ON_CONVERGENCE_FAILURE'* ]] || return 99

	log() { :; }
	log_warn() { :; }
	# No E2E run is under test, so Gate C has nothing to report.
	_e2e_verify_merge_block_reason() { return 1; }
	_pr_review_persist_unverified_ac \
		$'unverified\n2\tunverifiable\tSecond criterion\tneeds a deploy'

	eval "_merge_gates() {
		$block
		printf '%s|%s' \"\$merge_block_kind\" \"\$merge_blocked_reason\"
	}"
	_merge_gates
}

@test "persisted unverified-AC reason blocks the merge with kind ac (#1336)" {
	local reason="Unverified acceptance criteria: 2"
	reason+=" (positions in the issue's Acceptance Criteria list)."
	unset BLOCK_MERGE_ON_UNVERIFIED_AC BLOCK_MERGE_ON_CONVERGENCE_FAILURE

	run run_merge_gates_with_unverified_ac

	[ "$status" -eq 0 ]
	[ "$output" = "ac|$reason" ]
}

@test "BLOCK_MERGE_ON_UNVERIFIED_AC=0 allows the merge and clears the persisted AC reason (#1336)" {
	export BLOCK_MERGE_ON_UNVERIFIED_AC=0
	unset BLOCK_MERGE_ON_CONVERGENCE_FAILURE

	run run_merge_gates_with_unverified_ac

	[ "$status" -eq 0 ]
	[ "$output" = "|" ]
	run jq -r '.merge_blocked_reason' "$STATUS_FILE"
	[ "$output" = "null" ]
}
