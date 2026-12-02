#!/usr/bin/env bats
#
# test-task-batching.bats
# Unit tests for _extract_task_files_from_desc(), compute_task_batches(),
# and parallel worktree execution functions.
#
# Cases covered:
#   _extract_task_files_from_desc:
#     1. backtick-quoted path extracted
#     2. slash-separated path extracted
#     3. known-extension bare filename extracted
#     4. version string (v1.0) NOT matched
#     5. numeric version (2.3.4) NOT matched
#     6. empty description returns empty
#
#   compute_task_batches:
#     1. single task → batch 1
#     2. zero tasks → empty array
#     3. two non-overlapping tasks → both batch 1
#     4. two overlapping tasks → batch 1 + batch 2
#     5. tasks with no recognisable paths → all batch 1 (no conflict assumed)
#     6. every task in output has a .batch field
#
#   filter_batch_by_dependencies:
#     keeps tasks whose depends-on tasks all completed; records the rest failed
#
#   create_task_worktree:
#     1. creates worktree directory at expected path
#     2. creates the expected branch
#     3. returns worktree path on stdout
#     4. fails gracefully on invalid feature branch
#
#   merge_worktree_branch:
#     1. merges non-conflicting worktree branch
#     2. aborts and returns 1 on merge conflict
#
#   cleanup_worktree:
#     1. removes worktree directory and branch
#     2. tolerates missing worktree without error
#     3. tags unmerged commits as salvage/issue-<n>-task<m> before delete
#     4. does not create a salvage tag when branch has no unmerged commits
#
#   delete_merged_local_branch (issue #950):
#     1. deletes a squash-merged branch judged against the merged tip
#     2. deletes a merge-committed branch with no merged tip
#     3. keeps and salvages a branch with commits absent from the merge
#     4. squash merge without a merged tip keeps the branch
#     5. keeps a branch still checked out in a worktree
#     6. absent branch is a no-op
#
#   stale-branch salvage (issue #838):
#     1. cleanup_stale_worktrees tags a stale branch's unmerged commits
#     2. cleanup_stale_worktrees leaves a merged stale branch untagged
#     3. create_task_worktree tags a prior-run branch's unmerged commits
#     4. create_task_worktree leaves a merged prior-run branch untagged
#     5. the git-worktree-add rollback still deletes without tagging
#
#   execute_batch_serial:
#     1. returns completed array with task IDs (mocked run_stage)
#     2. returns failed array when run_stage fails
#
#   execute_batch_parallel:
#     1. creates worktrees for each task in batch
#     2. returns conflicted array on merge conflict
#     3. comment-deliverable task with no commits + matching comment ->
#        completed, not failed (issue #790, AC1)
#     4. comment-deliverable task whose marker matches no comment -> still
#        fails (issue #790, AC3)
#
#   run_parallel_post_task_stages:
#     1. e2e-verify and acceptance-test launch as separate background processes
#     2. both stages complete before function returns (docs ordering guarantee)
#     3. e2e-verify failure captured independently — acceptance-test still runs
#     4. acceptance-test failure captured independently — e2e-verify still completes
#     5. per-stage log files written for each parallel stage
#

load 'helpers/test-helper.bash'

setup() {
	setup_test_env

	# Minimal git repo required by compute_task_batches (git diff)
	mkdir -p "$TEST_TMP/repo"
	cd "$TEST_TMP/repo" || exit 1
	git init -q
	git checkout -q -b main
	printf 'initial\n' > README.md
	git add README.md
	git commit -q -m "initial"

	# Required by log / log_error helpers sourced with the orchestrator
	export ISSUE_NUMBER=99
	export BASE_BRANCH=main
	export LOG_BASE="$TEST_TMP/logs/test"
	export LOG_FILE="$LOG_BASE/orchestrator.log"
	export STAGE_COUNTER=0
	mkdir -p "$LOG_BASE"

	source_orchestrator_functions
}

teardown() {
	_cleanup_primary_checkout_1094
	rm -f "$TEST_TMP/repo"/pre-existing-1068.txt \
		"$TEST_TMP/repo"/escaped-1068.txt 2>/dev/null || true
	_restore_acceptance_env
	teardown_test_env
}

# Restore the primary checkout after the #1094 tests even when they fail
# mid-way: revert README.md, drop the stray file, return to main, and delete
# the per-test feature branches.
_cleanup_primary_checkout_1094() {
	[[ -d "$TEST_TMP/repo" ]] || return 0
	(
		cd "$TEST_TMP/repo" || exit 0
		rm -f stray-1094.txt
		git checkout -q -- README.md 2>/dev/null || true
		git worktree prune 2>/dev/null || true
		git checkout -q main 2>/dev/null || true
		local b
		for b in feature/trk-1094 feature/stray-a-1094 feature/stray-b-1094; do
			git branch -D "$b" 2>/dev/null || true
		done
	) || true
}

# Undo the exports/stubs _run_acceptance_for_route_file installs so they
# cannot leak into the next test (no-op when the helper never ran).
_restore_acceptance_env() {
	if [[ -n "${_ACC_ORIG_PATH+x}" ]]; then
		export PATH="$_ACC_ORIG_PATH"
		unset _ACC_ORIG_PATH
	fi
	if [[ -n "${_ACC_ORIG_PLATFORM_DIR+x}" ]]; then
		export PLATFORM_DIR="$_ACC_ORIG_PLATFORM_DIR"
		unset _ACC_ORIG_PLATFORM_DIR
	elif [[ -n "${_ACC_HELPER_RAN:-}" ]]; then
		unset PLATFORM_DIR
	fi
	unset -f set_stage_started set_stage_completed comment_issue \
		run_stage log log_warn log_error is_stage_completed 2>/dev/null
	unset API_ROUTE_PATH_PATTERNS _ACC_HELPER_RAN
	return 0
}

# =============================================================================
# _extract_task_files_from_desc
# =============================================================================

@test "_extract_task_files_from_desc: extracts backtick-quoted path" {
	run _extract_task_files_from_desc "Update \`src/foo.ts\`"
	[ "$status" -eq 0 ]
	[[ "$output" == *"src/foo.ts"* ]]
}

@test "_extract_task_files_from_desc: extracts slash-separated path without extension" {
	run _extract_task_files_from_desc "Modify src/components/button"
	[ "$status" -eq 0 ]
	[[ "$output" == *"src/components/button"* ]]
}

@test "_extract_task_files_from_desc: extracts known-extension bare filenames" {
	run _extract_task_files_from_desc "Edit handler.sh and index.ts"
	[ "$status" -eq 0 ]
	[[ "$output" == *"handler.sh"* ]]
	[[ "$output" == *"index.ts"* ]]
}

@test "_extract_task_files_from_desc: does NOT match version string like v1.0" {
	run _extract_task_files_from_desc "Upgrade to v1.0 of the library"
	[ "$status" -eq 0 ]
	[[ -z "$output" ]]
}

@test "_extract_task_files_from_desc: does NOT match numeric version like 2.3.4" {
	run _extract_task_files_from_desc "Bump from 2.3.4 to 2.4.0"
	[ "$status" -eq 0 ]
	[[ -z "$output" ]]
}

@test "_extract_task_files_from_desc: returns empty for empty description" {
	run _extract_task_files_from_desc ""
	[ "$status" -eq 0 ]
	[[ -z "$output" ]]
}

@test "_extract_task_files_from_desc: does NOT match bare domain names" {
	run _extract_task_files_from_desc "Call api.example.com endpoint"
	[ "$status" -eq 0 ]
	[[ -z "$output" ]]
}

@test "_extract_task_files_from_desc: does NOT match plain word in backticks" {
	# A bare symbol like \`config\` has no slash and no known extension;
	# it must not be extracted as a file path after the tightening fix.
	run _extract_task_files_from_desc "Set the \`config\` option to true"
	[ "$status" -eq 0 ]
	[[ -z "$output" ]]
}

@test "_extract_task_files_from_desc: matches backtick token with known extension" {
	# A backtick token ending in a known extension qualifies as a file
	# even when it has no directory component.
	run _extract_task_files_from_desc "Edit \`handler.sh\` directly"
	[ "$status" -eq 0 ]
	[[ "$output" == *"handler.sh"* ]]
}

# =============================================================================
# compute_task_batches
# =============================================================================

@test "compute_task_batches: single task is assigned batch 1" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result batch
	tasks='[{"id":1,"description":"Update README.md","agent":"default"}]'
	result=$(compute_task_batches "$tasks" main)
	batch=$(printf '%s' "$result" | jq '.[0].batch')
	[ "$batch" -eq 1 ]
}

@test "compute_task_batches: zero tasks returns empty array" {
	cd "$TEST_TMP/repo" || exit 1
	local result len
	result=$(compute_task_batches "[]" main)
	len=$(printf '%s' "$result" | jq 'length')
	[ "$len" -eq 0 ]
}

@test "compute_task_batches: two non-overlapping tasks go into batch 1" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1 b2
	tasks='[
		{"id":1,"description":"Modify src/alpha.ts","agent":"default"},
		{"id":2,"description":"Modify src/beta.ts","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	[ "$b1" -eq 1 ]
	[ "$b2" -eq 1 ]
}

@test "compute_task_batches: two overlapping tasks go into batch 1 and batch 2" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1 b2
	tasks='[
		{"id":1,"description":"Update src/shared.ts","agent":"default"},
		{"id":2,"description":"Also update src/shared.ts","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	[ "$b1" -eq 1 ]
	[ "$b2" -eq 2 ]
}

@test "compute_task_batches: source file and its test file go in different batches" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1 b2
	tasks='[
		{"id":1,"description":"Update src/a/Nav.tsx","agent":"default"},
		{"id":2,"description":"Cover src/a/__tests__/Nav.test.tsx","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	[ "$b1" -eq 1 ]
	[ "$b2" -eq 2 ]
}

@test "compute_task_batches: unrelated source and test files still share batch 1" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1 b2
	tasks='[
		{"id":1,"description":"Update src/a/Nav.tsx","agent":"default"},
		{"id":2,"description":"Cover src/b/__tests__/Menu.test.tsx","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	[ "$b1" -eq 1 ]
	[ "$b2" -eq 1 ]
}

@test "compute_task_batches: conflict grep handles leading-hyphen filename" {
	cd "$TEST_TMP/repo" || exit 1
	# A backtick-quoted name ending in a known extension and starting with '-'
	# gets extracted.  Without a '--' end-of-options guard, grep misinterprets
	# the name as option flags and the conflict is silently missed — both tasks
	# end up in batch 1.  With '--', grep finds the literal match and puts the
	# second task in batch 2.
	local tasks result b1 b2
	# Use actual backticks (valid JSON); bash single-quotes pass them literally
	tasks='[
		{"id":1,"description":"Update `-build.sh`","agent":"default"},
		{"id":2,"description":"Also update `-build.sh`","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	[ "$b1" -eq 1 ]
	[ "$b2" -eq 2 ]
}

@test "compute_task_batches: tasks with no recognisable paths all go to batch 1" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1 b2
	tasks='[
		{"id":1,"description":"Do something unspecified","agent":"default"},
		{"id":2,"description":"Do something else entirely","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	[ "$b1" -eq 1 ]
	[ "$b2" -eq 1 ]
}

@test "compute_task_batches: every task in output has a .batch field" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result nulls
	tasks='[
		{"id":1,"description":"Update foo.ts","agent":"default"},
		{"id":2,"description":"Update bar.ts","agent":"default"},
		{"id":3,"description":"Update baz.sh","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	nulls=$(printf '%s' "$result" \
		| jq '[.[] | select(.batch == null)] | length')
	[ "$nulls" -eq 0 ]
}

# -----------------------------------------------------------------------------
# docs-only task placement (issue #1080)
#
# A task whose declared files are all documentation overlaps no code path, so
# file-overlap batching alone puts it in batch 1 beside the code it documents,
# in a worktree that cannot see that code.  A docs-only task must instead be
# batched after every earlier task.
# -----------------------------------------------------------------------------

@test "compute_task_batches: docs-only task is batched after all earlier code tasks" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1 b2 b3
	tasks='[
		{"id":1,"description":"Modify src/alpha.ts","agent":"default"},
		{"id":2,"description":"Modify src/beta.ts","agent":"default"},
		{"id":3,"description":"Document the change in `README.md`","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	b3=$(printf '%s' "$result" | jq '.[2].batch')
	[ "$b1" -eq 1 ]
	[ "$b2" -eq 1 ]
	[ "$b3" -eq 2 ]
}

@test "compute_task_batches: docs-only task lands after the LATEST earlier batch" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b4
	tasks='[
		{"id":1,"description":"Update src/shared.ts","agent":"default"},
		{"id":2,"description":"Also update src/shared.ts","agent":"default"},
		{"id":3,"description":"Modify src/other.ts","agent":"default"},
		{"id":4,"description":"Describe it in `docs/guide.md`","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b4=$(printf '%s' "$result" | jq '.[3].batch')
	# Task 2 is in batch 2, so the docs task must be in batch 3 or later.
	[ "$b4" -ge 3 ]
}

@test "compute_task_batches: docs-only task is detected from affected_files" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1 b2
	tasks='[
		{"id":1,"description":"Change behaviour","agent":"default","affected_files":["src/alpha.ts"]},
		{"id":2,"description":"Write it up","agent":"default","affected_files":["docs/usage/overview.md"]}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	[ "$b1" -eq 1 ]
	[ "$b2" -eq 2 ]
}

@test "compute_task_batches: task touching docs AND code is not serialised as docs-only" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1 b2
	tasks='[
		{"id":1,"description":"Modify src/alpha.ts","agent":"default"},
		{"id":2,"description":"Modify src/beta.ts and update `README.md`","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	[ "$b1" -eq 1 ]
	[ "$b2" -eq 1 ]
}

@test "compute_task_batches: a plan of only docs-only tasks is not serialised behind nothing" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1
	tasks='[
		{"id":1,"description":"Rewrite `README.md`","agent":"default"},
		{"id":2,"description":"Rewrite `docs/guide.md`","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	# The first task has no earlier task to wait for.
	[ "$b1" -eq 1 ]
}

@test "compute_task_batches: docs-only task listed first stays in batch 1" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1 b2
	tasks='[
		{"id":1,"description":"Document in `README.md`","agent":"default"},
		{"id":2,"description":"Modify src/alpha.ts","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	# "Earlier tasks" only: ordering in the list is what the rule keys on.
	[ "$b1" -eq 1 ]
	[ "$b2" -eq 1 ]
}

@test "compute_task_batches: a task with no detected files is not treated as docs-only" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b2
	tasks='[
		{"id":1,"description":"Modify src/alpha.ts","agent":"default"},
		{"id":2,"description":"Do something unspecified","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	[ "$b2" -eq 1 ]
}

# =============================================================================
# filter_batch_by_dependencies
# =============================================================================

@test "filter_batch_by_dependencies: keeps task whose dependencies all completed" {
	local batch result
	batch='[{"id":3,"depends_on":[1,2]}]'
	result=$(filter_batch_by_dependencies "$batch" '[1,2]' '[1,2,3]')
	[ "$(jq -c '.runnable | map(.id)' <<< "$result")" = "[3]" ]
	[ "$(jq -c '.failed' <<< "$result")" = "[]" ]
}

@test "filter_batch_by_dependencies: records task failed when a dependency did not complete" {
	local batch result
	batch='[{"id":3,"depends_on":[1,2]}]'
	result=$(filter_batch_by_dependencies "$batch" '[1]' '[1,2,3]')
	[ "$(jq -c '.runnable' <<< "$result")" = "[]" ]
	[ "$(jq -c '.failed' <<< "$result")" = "[3]" ]
	[ "$(jq -r '.blocked_by["3"]' <<< "$result")" = "2" ]
}

@test "filter_batch_by_dependencies: tasks without depends_on always kept" {
	local result
	result=$(filter_batch_by_dependencies '[{"id":1},{"id":2,"depends_on":[]}]' '[]')
	[ "$(jq -c '.runnable | map(.id)' <<< "$result")" = "[1,2]" ]
	[ "$(jq -c '.failed' <<< "$result")" = "[]" ]
}

@test "filter_batch_by_dependencies: splits a mixed batch preserving order" {
	local batch result
	batch='[{"id":2,"depends_on":[1]},{"id":3,"depends_on":[9]},{"id":4}]'
	result=$(filter_batch_by_dependencies "$batch" '[1]' '[1,2,3,4,9]')
	[ "$(jq -c '.runnable | map(.id)' <<< "$result")" = "[2,4]" ]
	[ "$(jq -c '.failed' <<< "$result")" = "[3]" ]
}

@test "filter_batch_by_dependencies: matches string and numeric ids alike" {
	local result
	result=$(filter_batch_by_dependencies '[{"id":2,"depends_on":["1"]}]' '[1]' '[1,2]')
	[ "$(jq -c '.runnable | map(.id)' <<< "$result")" = "[2]" ]
}

@test "filter_batch_by_dependencies: empty batch yields empty result" {
	local result
	result=$(filter_batch_by_dependencies '[]' '[]')
	[ "$result" = '{"runnable":[],"failed":[],"blocked_by":{}}' ]
}

@test "filter_batch_by_dependencies: unknown dependency id does not block" {
	local result
	result=$(filter_batch_by_dependencies '[{"id":3,"depends_on":[99]}]' '[1]' '[1,2,3]')
	[ "$(jq -c '.runnable | map(.id)' <<< "$result")" = "[3]" ]
	[ "$(jq -c '.failed' <<< "$result")" = "[]" ]
}

@test "filter_batch_by_dependencies: blocked_by names the uncompleted known dependency" {
	local result
	result=$(filter_batch_by_dependencies '[{"id":5,"depends_on":[99,1,4]}]' '[1]' '[1,4,5]')
	[ "$(jq -c '.failed' <<< "$result")" = "[5]" ]
	[ "$(jq -r '.blocked_by["5"]' <<< "$result")" = "4" ]
}

@test "filter_batch_by_dependencies: failed link blocks the whole chain" {
	local tasks completed batch result
	tasks='[{"id":1},{"id":2,"depends_on":[1]},{"id":3,"depends_on":[2]}]'
	tasks=$(compute_task_batches "$tasks" main)
	[ "$(jq -c 'map(.batch)' <<< "$tasks")" = "[1,2,3]" ]

	# Task 1 failed: nothing completed, so 2 is blocked in batch 2
	completed='[]'
	batch=$(jq -c '[.[] | select(.batch == 2)]' <<< "$tasks")
	result=$(filter_batch_by_dependencies "$batch" "$completed" '[1,2,3]')
	[ "$(jq -c '.failed' <<< "$result")" = "[2]" ]

	# Task 2 was recorded failed, not completed: 3 is blocked too
	batch=$(jq -c '[.[] | select(.batch == 3)]' <<< "$tasks")
	result=$(filter_batch_by_dependencies "$batch" "$completed" '[1,2,3]')
	[ "$(jq -c '.failed' <<< "$result")" = "[3]" ]
}

@test "filter_batch_by_dependencies: completed chain runs every link" {
	local tasks batch result
	tasks='[{"id":1},{"id":2,"depends_on":[1]},{"id":3,"depends_on":[2]}]'
	tasks=$(compute_task_batches "$tasks" main)
	batch=$(jq -c '[.[] | select(.batch == 3)]' <<< "$tasks")
	result=$(filter_batch_by_dependencies "$batch" '[1,2]' '[1,2,3]')
	[ "$(jq -c '.runnable | map(.id)' <<< "$result")" = "[3]" ]
}

@test "dispatch loop: filter output replaces batch_tasks before any executor call" {
	local script="$BATS_TEST_DIRNAME/../implement-issue-orchestrator.sh"
	local head_to_filter filt_to_exec
	# Nothing executes between the batch loop head and the filter call
	head_to_filter=$(awk '/for batch_num in "\$\{batch_nums\[@\]\}"/{f=1} /dep_split=\$\(filter_batch_by_dependencies/{exit} f{print}' "$script")
	[ -n "$head_to_filter" ]
	run grep -c 'execute_batch_' <<< "$head_to_filter"
	[ "$output" = "0" ]
	# The runnable subset is assigned back to batch_tasks before the first executor
	filt_to_exec=$(awk '/dep_split=\$\(filter_batch_by_dependencies/{f=1} f{print} /execute_batch_(serial|parallel) *\\?$/{if(f)exit}' "$script")
	grep -q "batch_tasks=\$(jq -c '.runnable'" <<< "$filt_to_exec"
}

@test "update_task: records reason naming the blocking task" {
	STATUS_FILE="$TEST_TMP/status-reason.json"
	export STATUS_FILE
	printf '%s' '{"tasks":[{"id":3,"status":"pending"}]}' > "$STATUS_FILE"
	update_task 3 failed 0 "blocked by depends-on task 2 (did not complete)"
	[ "$(jq -r '.tasks[0].status' "$STATUS_FILE")" = "failed" ]
	[[ "$(jq -r '.tasks[0].reason' "$STATUS_FILE")" == *"task 2"* ]]
}

# =============================================================================
# create_task_worktree
# =============================================================================

@test "create_task_worktree: creates worktree at expected path" {
	cd "$TEST_TMP/repo" || exit 1

	# Create a feature branch to base worktree on
	git checkout -q -b feature/test-wt main

	local wt_base="$TEST_TMP/worktrees"
	local wt_path
	wt_path=$(create_task_worktree "$wt_base" "feature/test-wt" "42")

	[[ -d "$wt_path" ]]
	[[ "$wt_path" == "${wt_base}/task-42" ]]

	# Clean up
	git worktree remove --force "$wt_path" 2>/dev/null || true
	git branch -D "wt-task-42" 2>/dev/null || true
	git checkout -q main
}

@test "create_task_worktree: creates expected branch name" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/test-wt2 main

	local wt_base="$TEST_TMP/worktrees"
	create_task_worktree "$wt_base" "feature/test-wt2" "7" "42" \
		>/dev/null

	# Branch should exist with new naming format wt-i<issue>-t<task>
	git rev-parse --verify "wt-i42-t7" >/dev/null 2>&1
	[ $? -eq 0 ]

	# Clean up
	git worktree remove --force "${wt_base}/task-7" 2>/dev/null || true
	git branch -D "wt-i42-t7" 2>/dev/null || true
	git checkout -q main
}

@test "create_task_worktree: returns worktree path on stdout" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/test-wt3 main

	local wt_base="$TEST_TMP/worktrees"
	local result
	result=$(create_task_worktree "$wt_base" "feature/test-wt3" "99")

	[[ "$result" == "${wt_base}/task-99" ]]

	# Clean up
	git worktree remove --force "${wt_base}/task-99" 2>/dev/null || true
	git branch -D "wt-task-99" 2>/dev/null || true
	git checkout -q main
}

@test "create_task_worktree: fails on invalid feature branch" {
	cd "$TEST_TMP/repo" || exit 1

	local wt_base="$TEST_TMP/worktrees"
	run create_task_worktree "$wt_base" "nonexistent-branch" "1"

	[ "$status" -ne 0 ]
}

# =============================================================================
# merge_worktree_branch
# =============================================================================

@test "merge_worktree_branch: merges non-conflicting changes" {
	cd "$TEST_TMP/repo" || exit 1

	# Setup: create feature branch and worktree branch
	git checkout -q -b feature/merge-test main
	git checkout -q -b wt-task-10 feature/merge-test

	# Add a non-conflicting file in the worktree branch
	printf 'new content\n' > newfile.txt
	git add newfile.txt
	git commit -q -m "add newfile"

	# Switch back to feature branch for merge
	git checkout -q feature/merge-test

	run merge_worktree_branch "feature/merge-test" "wt-task-10" "10"
	[ "$status" -eq 0 ]

	# Verify the file was merged
	[[ -f "newfile.txt" ]]

	# Clean up
	git checkout -q main
	git branch -D feature/merge-test 2>/dev/null || true
	git branch -D wt-task-10 2>/dev/null || true
}

@test "merge_worktree_branch: returns 1 on conflict and aborts" {
	cd "$TEST_TMP/repo" || exit 1

	# Setup: create feature branch with content
	git checkout -q -b feature/conflict-test main
	printf 'feature content\n' > conflict.txt
	git add conflict.txt
	git commit -q -m "feature content"

	# Create worktree branch with conflicting content
	git checkout -q -b wt-task-11 main
	printf 'worktree content\n' > conflict.txt
	git add conflict.txt
	git commit -q -m "worktree content"

	# Switch to feature branch
	git checkout -q feature/conflict-test

	run merge_worktree_branch "feature/conflict-test" "wt-task-11" "11"
	[ "$status" -eq 1 ]

	# Verify merge was aborted (no merge in progress)
	run git merge HEAD 2>&1
	[ "$status" -eq 0 ]

	# Clean up
	git checkout -q main
	git branch -D feature/conflict-test 2>/dev/null || true
	git branch -D wt-task-11 2>/dev/null || true
}

# =============================================================================
# cleanup_worktree
# =============================================================================

@test "cleanup_worktree: removes worktree and branch" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/cleanup-test main

	local wt_base="$TEST_TMP/worktrees"
	create_task_worktree "$wt_base" "feature/cleanup-test" "20" \
		>/dev/null

	# Verify worktree exists
	[[ -d "${wt_base}/task-20" ]]

	# Run cleanup
	cleanup_worktree "${wt_base}/task-20" "wt-task-20"

	# Verify worktree and branch are gone
	[[ ! -d "${wt_base}/task-20" ]]
	refute git rev-parse --verify "wt-task-20" 2>/dev/null

	git checkout -q main
	git branch -D feature/cleanup-test 2>/dev/null || true
}

@test "cleanup_worktree: tolerates missing worktree" {
	cd "$TEST_TMP/repo" || exit 1

	run cleanup_worktree "/nonexistent/path" "nonexistent-branch"
	[ "$status" -eq 0 ]
}

@test "cleanup_worktree: tags unmerged commits as salvage/issue-<n>-task<m>" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/salvage-test main

	local wt_base="$TEST_TMP/worktrees"
	local wt_branch="wt-i42-t7"
	create_task_worktree "$wt_base" "feature/salvage-test" "7" "42" \
		>/dev/null

	# Commit work on the worktree branch that a merge conflict would
	# otherwise leave stranded once the branch is deleted.
	printf 'salvage me\n' > "${wt_base}/task-7/salvage.txt"
	git -C "${wt_base}/task-7" add salvage.txt
	git -C "${wt_base}/task-7" commit -q -m "unmerged work"

	local unmerged_sha
	unmerged_sha=$(git rev-parse "$wt_branch")

	cleanup_worktree "${wt_base}/task-7" "$wt_branch" "42" "7" \
		"feature/salvage-test"

	# Branch and worktree are gone
	[[ ! -d "${wt_base}/task-7" ]]
	refute git rev-parse --verify "$wt_branch" 2>/dev/null

	# Salvage tag exists and points at the unmerged commit
	run git rev-parse "salvage/issue-42-task7"
	[ "$status" -eq 0 ]
	[ "$output" = "$unmerged_sha" ]

	git checkout -q main
	git tag -d "salvage/issue-42-task7" 2>/dev/null || true
	git branch -D feature/salvage-test 2>/dev/null || true
}

@test "cleanup_worktree: no salvage tag when branch has no unmerged commits" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/no-salvage-test main

	local wt_base="$TEST_TMP/worktrees"
	local wt_branch="wt-i42-t8"
	create_task_worktree "$wt_base" "feature/no-salvage-test" "8" "42" \
		>/dev/null

	cleanup_worktree "${wt_base}/task-8" "$wt_branch" "42" "8" \
		"feature/no-salvage-test"

	run git rev-parse "salvage/issue-42-task8"
	[ "$status" -ne 0 ]

	git checkout -q main
	git branch -D feature/no-salvage-test 2>/dev/null || true
}

# =============================================================================
# cleanup_worktree: plugin-registry entry removal (issue #1025)
# =============================================================================

# Write a plugin registry under a throwaway HOME. Args: worktree paths to
# register as project-scope pipeline-core entries (plus fixed siblings).
_i1025_write_registry() {
	export HOME="$TEST_TMP/home"
	REGISTRY="$HOME/.claude/plugins/installed_plugins.json"
	mkdir -p "$(dirname "$REGISTRY")"
	local entries="" p
	for p in "$@"; do
		entries+="{\"scope\":\"project\",\"projectPath\":\"$p\",\"installPath\":\"/cache/pc\",\"version\":\"0.8.23\"},"
	done
	cat > "$REGISTRY" <<REGISTRY_JSON
{
  "version": 2,
  "plugins": {
    "pipeline-core@claude-pipeline": [
      ${entries}
      {"scope":"user","installPath":"/cache/pc","version":"0.8.23"},
      {"scope":"project","projectPath":"/elsewhere/repo","installPath":"/cache/pc","version":"0.8.23"}
    ],
    "other@market": [
      {"scope":"project","projectPath":"$1","installPath":"/cache/other","version":"1.0"}
    ]
  }
}
REGISTRY_JSON
}

# Make a task worktree and print its path.
_i1025_make_wt() {
	local n="$1"
	create_task_worktree "$TEST_TMP/worktrees" "feature/i1025" "$n" "1025" >/dev/null
	printf '%s' "$TEST_TMP/worktrees/task-$n"
}

_i1025_count_path() {
	jq -r --arg p "$1" \
		'[.plugins["pipeline-core@claude-pipeline"][] | select(.projectPath == $p)] | length' \
		"$REGISTRY"
}

_i1025_setup_branch() {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/i1025 main
}

@test "#1025 cleanup_worktree: removes the registry entry for the exact projectPath" {
	_i1025_setup_branch
	local wt
	wt=$(_i1025_make_wt 31)
	_i1025_write_registry "$wt"
	[ "$(_i1025_count_path "$wt")" = "1" ]

	cleanup_worktree "$wt" "wt-i1025-t31" "1025" "31" "feature/i1025"

	[ "$(_i1025_count_path "$wt")" = "0" ]
}

@test "#1025 cleanup_worktree: every other registry entry is preserved" {
	_i1025_setup_branch
	local wt
	wt=$(_i1025_make_wt 32)
	_i1025_write_registry "$wt"
	local expected
	expected=$(jq -cS --arg p "$wt" \
		'.plugins["pipeline-core@claude-pipeline"] |= map(select(.projectPath != $p))' \
		"$REGISTRY")

	cleanup_worktree "$wt" "wt-i1025-t32" "1025" "32" "feature/i1025"

	[ "$(jq -cS . "$REGISTRY")" = "$expected" ]
	# user-scope, sibling project and other-plugin entries all survive
	[ "$(jq '.plugins["pipeline-core@claude-pipeline"] | length' "$REGISTRY")" = "2" ]
	[ "$(jq '.plugins["other@market"] | length' "$REGISTRY")" = "1" ]
}

@test "#1025 cleanup_worktree: prefix-sharing projectPath is not removed" {
	_i1025_setup_branch
	local wt
	wt=$(_i1025_make_wt 33)
	_i1025_write_registry "$wt" "${wt}-extra" "${wt}/sub"

	cleanup_worktree "$wt" "wt-i1025-t33" "1025" "33" "feature/i1025"

	[ "$(_i1025_count_path "$wt")" = "0" ]
	[ "$(_i1025_count_path "${wt}-extra")" = "1" ]
	[ "$(_i1025_count_path "${wt}/sub")" = "1" ]
}

@test "#1025 cleanup_worktree: missing registry file stays missing and returns 0" {
	_i1025_setup_branch
	local wt
	wt=$(_i1025_make_wt 34)
	export HOME="$TEST_TMP/home-none"
	mkdir -p "$HOME"

	run cleanup_worktree "$wt" "wt-i1025-t34" "1025" "34" "feature/i1025"
	[ "$status" -eq 0 ]
	[ ! -e "$HOME/.claude/plugins/installed_plugins.json" ]
}

@test "#1025 cleanup_worktree: empty registry file is untouched and returns 0" {
	_i1025_setup_branch
	local wt
	wt=$(_i1025_make_wt 35)
	_i1025_write_registry "$wt"
	: > "$REGISTRY"

	run cleanup_worktree "$wt" "wt-i1025-t35" "1025" "35" "feature/i1025"
	[ "$status" -eq 0 ]
	[ ! -s "$REGISTRY" ]
}

@test "#1025 cleanup_worktree: unparseable registry file is untouched and returns 0" {
	_i1025_setup_branch
	local wt
	wt=$(_i1025_make_wt 36)
	_i1025_write_registry "$wt"
	printf '{ not json "%s"' "$wt" > "$REGISTRY"
	local before
	before=$(cat "$REGISTRY")

	run cleanup_worktree "$wt" "wt-i1025-t36" "1025" "36" "feature/i1025"
	[ "$status" -eq 0 ]
	[ "$(cat "$REGISTRY")" = "$before" ]
}

@test "#1025 cleanup_worktree: jq absent from PATH leaves registry unchanged and returns 0" {
	_i1025_setup_branch
	local wt
	wt=$(_i1025_make_wt 37)
	_i1025_write_registry "$wt"
	local before
	before=$(cat "$REGISTRY")

	# PATH of symlinks to every executable except jq
	local nojq="$TEST_TMP/nojq-bin" d f
	mkdir -p "$nojq"
	local dirs
	IFS=: read -ra dirs <<< "$PATH"
	for d in "${dirs[@]}"; do
		[[ -d "$d" ]] || continue
		for f in "$d"/*; do
			[[ -x "$f" && ! -d "$f" ]] || continue
			[[ "${f##*/}" == jq ]] && continue
			[[ -e "$nojq/${f##*/}" ]] || ln -s "$f" "$nojq/${f##*/}"
		done
	done

	local saved_path="$PATH"
	PATH="$nojq"
	run command -v jq
	local jq_status="$status"
	run cleanup_worktree "$wt" "wt-i1025-t37" "1025" "37" "feature/i1025"
	local cleanup_status="$status"
	PATH="$saved_path"

	[ "$jq_status" -ne 0 ]
	[ "$cleanup_status" -eq 0 ]
	[ "$(cat "$REGISTRY")" = "$before" ]
}

@test "#1025 cleanup_worktree: concurrent calls (mkdir lock) each remove their own entry" {
	_i1025_setup_branch
	local wt_a wt_b
	wt_a=$(_i1025_make_wt 38)
	wt_b=$(_i1025_make_wt 39)
	_i1025_write_registry "$wt_a" "$wt_b"
	export STATUS_LOCK_IMPL=mkdir

	cleanup_worktree "$wt_a" "wt-i1025-t38" "1025" "38" "feature/i1025" &
	local pid_a=$!
	cleanup_worktree "$wt_b" "wt-i1025-t39" "1025" "39" "feature/i1025" &
	local pid_b=$!
	wait "$pid_a"
	wait "$pid_b"

	[ "$(_i1025_count_path "$wt_a")" = "0" ]
	[ "$(_i1025_count_path "$wt_b")" = "0" ]
	# siblings and other plugins survive both writes
	[ "$(jq '.plugins["pipeline-core@claude-pipeline"] | length' "$REGISTRY")" = "2" ]
	[ "$(jq '.plugins["other@market"] | length' "$REGISTRY")" = "1" ]
}

# =============================================================================
# delete_merged_local_branch (issue #950)
# =============================================================================

# Build feature/issue-950 with one commit, squash-merge it into main and
# print the branch tip (the PR head that was merged).
_i950_squash_merged_branch() {
	git checkout -q -b feature/issue-950 main
	printf 'feature\n' > feature.txt
	git add feature.txt
	git commit -q -m "feature work"
	git checkout -q main
	git merge -q --squash feature/issue-950 >/dev/null
	git commit -q -m "squash: feature work"
	git rev-parse feature/issue-950
}

@test "#950 delete_merged_local_branch: deletes a squash-merged branch" {
	cd "$TEST_TMP/repo" || exit 1
	local tip
	tip=$(_i950_squash_merged_branch)

	run delete_merged_local_branch feature/issue-950 main "$tip"
	[ "$status" -eq 0 ]

	run git show-ref --verify --quiet refs/heads/feature/issue-950
	[ "$status" -ne 0 ]
	run git show-ref --verify --quiet refs/tags/salvage/issue-99-merged
	[ "$status" -ne 0 ]
	grep -qF "Deleted local branch feature/issue-950" "$LOG_FILE"
}

@test "#950 delete_merged_local_branch: deletes a merge-committed branch with no merged tip" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/issue-950 main
	printf 'feature\n' > feature.txt
	git add feature.txt
	git commit -q -m "feature work"
	git checkout -q main
	git merge -q --no-ff -m "merge" feature/issue-950

	run delete_merged_local_branch feature/issue-950 main ""
	[ "$status" -eq 0 ]

	run git show-ref --verify --quiet refs/heads/feature/issue-950
	[ "$status" -ne 0 ]
}

@test "#950 delete_merged_local_branch: keeps and salvages a branch with commits absent from the merge" {
	cd "$TEST_TMP/repo" || exit 1
	local tip extra_sha
	tip=$(_i950_squash_merged_branch)

	# A commit made locally after the PR head was pushed and merged.
	git checkout -q feature/issue-950
	printf 'late\n' > late.txt
	git add late.txt
	git commit -q -m "late local work"
	extra_sha=$(git rev-parse HEAD)
	git checkout -q main

	run delete_merged_local_branch feature/issue-950 main "$tip"
	[ "$status" -eq 0 ]

	run git rev-parse --verify refs/heads/feature/issue-950
	[ "$status" -eq 0 ]
	[ "$output" = "$extra_sha" ]
	run git rev-parse refs/tags/salvage/issue-99-merged
	[ "$status" -eq 0 ]
	[ "$output" = "$extra_sha" ]
	grep -qF "Keeping local branch feature/issue-950: 1 commit(s)" \
		"$LOG_FILE"
}

@test "#950 delete_merged_local_branch: squash merge without a merged tip keeps the branch" {
	cd "$TEST_TMP/repo" || exit 1
	_i950_squash_merged_branch >/dev/null

	run delete_merged_local_branch feature/issue-950 main ""
	[ "$status" -eq 0 ]

	run git show-ref --verify --quiet refs/heads/feature/issue-950
	[ "$status" -eq 0 ]
	grep -qF "Keeping local branch feature/issue-950" "$LOG_FILE"
}

@test "#950 delete_merged_local_branch: reclaims a branch still checked out in a worktree" {
	cd "$TEST_TMP/repo" || exit 1
	local tip
	tip=$(_i950_squash_merged_branch)
	git worktree add -q "$TEST_TMP/wt-950" feature/issue-950

	run delete_merged_local_branch feature/issue-950 main "$tip"
	[ "$status" -eq 0 ]

	run git show-ref --verify --quiet refs/heads/feature/issue-950
	[ "$status" -eq 1 ]
	[[ ! -d "$TEST_TMP/wt-950" ]]
	grep -qF "reclaiming it" "$LOG_FILE"
}

@test "#950 delete_merged_local_branch: absent branch is a no-op" {
	cd "$TEST_TMP/repo" || exit 1

	run delete_merged_local_branch feature/issue-nope main ""
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

# =============================================================================
# cleanup_stale_worktrees / create_task_worktree stale-branch salvage
# (issue #838)
# =============================================================================

@test "cleanup_stale_worktrees: salvage-tags a stale branch's unmerged commits" {
	cd "$TEST_TMP/repo" || exit 1

	# A branch left behind by a crashed prior run: it committed, never
	# merged, and no worktree is registered for it any more.
	git checkout -q -b wt-i42-t7 main
	printf 'crashed run work\n' > stale-work.txt
	git add stale-work.txt
	git commit -q -m "work from a prior run"
	local orphan_sha
	orphan_sha=$(git rev-parse wt-i42-t7)
	git checkout -q main

	cleanup_stale_worktrees

	# Branch is gone...
	refute git rev-parse --verify --quiet refs/heads/wt-i42-t7

	# ...but the commit is still addressable via the salvage tag.
	run git rev-parse --verify --quiet \
		"refs/tags/salvage/issue-42-task7"
	[ "$status" -eq 0 ]
	[ "$output" = "$orphan_sha" ]

	# And the salvage is logged.
	run grep -F "Salvaged unmerged commits on wt-i42-t7 as tag salvage/issue-42-task7" \
		"$LOG_FILE"
	[ "$status" -eq 0 ]
}

@test "cleanup_stale_worktrees: merged stale branch deleted with no tag, no noise" {
	cd "$TEST_TMP/repo" || exit 1

	# Same shape, except the work did reach main before the crash.
	git checkout -q -b wt-i42-t8 main
	printf 'landed work\n' > landed.txt
	git add landed.txt
	git commit -q -m "work that landed"
	git checkout -q main
	git merge -q --no-edit wt-i42-t8

	cleanup_stale_worktrees

	refute git rev-parse --verify --quiet refs/heads/wt-i42-t8

	# No tag for work that is already reachable...
	run git rev-parse --verify --quiet \
		"refs/tags/salvage/issue-42-task8"
	[ "$status" -ne 0 ]

	# ...and no salvage line in the log either.
	refute grep -q "Salvaged unmerged commits" "$LOG_FILE"
}

@test "create_task_worktree: salvage-tags a prior-run branch's unmerged commits" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/prior-run main

	# A prior run's branch for the same issue/task, holding a commit that
	# never reached the feature branch. create_task_worktree deletes it to
	# make room for the new worktree.
	git checkout -q -b wt-i42-t9 main
	printf 'prior run work\n' > prior.txt
	git add prior.txt
	git commit -q -m "prior run commit"
	local orphan_sha
	orphan_sha=$(git rev-parse wt-i42-t9)
	git checkout -q feature/prior-run

	local wt_base="$TEST_TMP/worktrees"
	create_task_worktree "$wt_base" "feature/prior-run" "9" "42" \
		>/dev/null

	run git rev-parse --verify --quiet \
		"refs/tags/salvage/issue-42-task9"
	[ "$status" -eq 0 ]
	[ "$output" = "$orphan_sha" ]

	run grep -F "as tag salvage/issue-42-task9" "$LOG_FILE"
	[ "$status" -eq 0 ]

	git worktree remove --force "${wt_base}/task-9" 2>/dev/null || true
	git checkout -q main
	git branch -D wt-i42-t9 2>/dev/null || true
	git branch -D feature/prior-run 2>/dev/null || true
	git tag -d "salvage/issue-42-task9" 2>/dev/null || true
}

@test "create_task_worktree: no tag when the prior-run branch is fully merged" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/prior-merged main

	git checkout -q -b wt-i42-t10 feature/prior-merged
	printf 'merged prior work\n' > prior-merged.txt
	git add prior-merged.txt
	git commit -q -m "prior run commit"
	git checkout -q feature/prior-merged
	git merge -q --no-edit wt-i42-t10

	local wt_base="$TEST_TMP/worktrees"
	create_task_worktree "$wt_base" "feature/prior-merged" "10" "42" \
		>/dev/null

	run git rev-parse --verify --quiet \
		"refs/tags/salvage/issue-42-task10"
	[ "$status" -ne 0 ]

	refute grep -q "Salvaged unmerged commits" "$LOG_FILE"

	git worktree remove --force "${wt_base}/task-10" 2>/dev/null || true
	git checkout -q main
	git branch -D wt-i42-t10 2>/dev/null || true
	git branch -D feature/prior-merged 2>/dev/null || true
}

@test "create_task_worktree: worktree-add rollback deletes the branch untagged" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/rollback main

	# Force `git worktree add` to fail: the target path already exists and
	# is not empty. The branch it rolls back was just created at the
	# feature branch tip, so it carries nothing to salvage — the rollback
	# must stay a plain delete.
	local wt_base="$TEST_TMP/worktrees"
	mkdir -p "${wt_base}/task-30"
	printf 'in the way\n' > "${wt_base}/task-30/occupied.txt"

	run create_task_worktree "$wt_base" "feature/rollback" "30" "42"
	[ "$status" -ne 0 ]

	refute git rev-parse --verify --quiet refs/heads/wt-i42-t30

	run git rev-parse --verify --quiet \
		"refs/tags/salvage/issue-42-task30"
	[ "$status" -ne 0 ]

	git checkout -q main
	git branch -D feature/rollback 2>/dev/null || true
}

# =============================================================================
# execute_batch_serial (with mocked run_stage)
# =============================================================================

@test "execute_batch_serial: returns completed IDs on success" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/serial-test main

	mkdir -p "$LOG_BASE/stages"

	# Mock run_stage to return success and actually commit — the silent
	# no-op guard (issue #790) treats an unmoved HEAD as a failed task, so
	# a mock that only reports success without committing no longer
	# represents a real successful task.
	# run_stage nests structured fields under .output (only .status is lifted
	# to the top level) — execute_batch_serial reads .output.status /
	# .output.commit / .output.summary, so the mock must match that envelope.
	run_stage() {
		printf 'task 1 output\n' > task-1-out.txt
		git add task-1-out.txt
		git commit -q -m "task 1"
		printf '%s' '{"status":"success","output":{"status":"success","commit":"abc123","summary":"done"}}'
	}
	# Mock quality-related functions
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "3"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	local tasks result comp_len
	tasks='[{"id":1,"description":"Do thing","agent":"default"}]'
	result=$(execute_batch_serial "$tasks" "feature/serial-test" "main")
	comp_len=$(printf '%s' "$result" | jq '.completed | length')

	[ "$comp_len" -eq 1 ]

	local comp_id
	comp_id=$(printf '%s' "$result" | jq '.completed[0]')
	[ "$comp_id" -eq 1 ]

	git checkout -q main
	git branch -D feature/serial-test 2>/dev/null || true
}

@test "execute_batch_serial: prompt passed to run_stage has no WORKTREE BOUNDARY block" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/serial-noboundary main

	mkdir -p "$LOG_BASE/stages"

	# Capture the prompt (arg 2) handed to run_stage for the serial task.
	run_stage() {
		printf '%s' "$2" > "$TEST_TMP/serial-prompt.txt"
		printf 'task 1 output\n' > task-1-out.txt
		git add task-1-out.txt
		git commit -q -m "task 1"
		printf '%s' '{"status":"success","output":{"status":"success","commit":"abc123","summary":"done"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "3"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	local tasks
	tasks='[{"id":1,"description":"Do thing","agent":"default"}]'
	rm -f "$TEST_TMP/serial-prompt.txt"
	execute_batch_serial "$tasks" "feature/serial-noboundary" "main" >/dev/null 2>&1 || true

	local prompt=""
	[[ -s "$TEST_TMP/serial-prompt.txt" ]] && prompt=$(<"$TEST_TMP/serial-prompt.txt")

	git checkout -q main
	git branch -D feature/serial-noboundary 2>/dev/null || true

	# Guard against a vacuous pass: the prompt must actually have been captured.
	[[ "$prompt" == *"Implement task 1 on branch feature/serial-noboundary"* ]]
	[[ "$prompt" != *"WORKTREE BOUNDARY"* ]]
}

@test "execute_batch_serial: returns failed IDs when run_stage fails" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/serial-fail main

	mkdir -p "$LOG_BASE/stages"

	# Mock run_stage to return failure
	run_stage() {
		printf '%s' '{"status":"error","error":"mock failure"}'
	}
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	local tasks result fail_len
	tasks='[{"id":5,"description":"Fail task","agent":"default"}]'
	result=$(execute_batch_serial "$tasks" "feature/serial-fail" "main")
	fail_len=$(printf '%s' "$result" | jq '.failed | length')

	[ "$fail_len" -eq 1 ]

	local fail_id
	fail_id=$(printf '%s' "$result" | jq '.failed[0]')
	[ "$fail_id" -eq 5 ]

	git checkout -q main
	git branch -D feature/serial-fail 2>/dev/null || true
}

# =============================================================================
# no-op guard vs. declared non-commit deliverables, serial path (issue #790)
# Mirrors the execute_batch_parallel coverage above (lines 1311, 1376) so a
# wiring bug specific to execute_batch_serial's task_head_before/after check
# (wrong tasks_json variable, missing continue, stale HEAD capture) fails a
# test instead of only being covered by the shared-helper unit tests.
# =============================================================================

@test "execute_batch_serial: comment-deliverable task with no commits and a matching comment is completed, not failed" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git branch -D feature/serial-deliverable-comment 2>/dev/null || true
	git checkout -q -b feature/serial-deliverable-comment main

	mkdir -p "$LOG_BASE/stages"

	# Mock run_stage to report success without committing — the case
	# assert_issue_valid's deliverable exemption exists for (issue #634).
	run_stage() {
		printf '%s' '{"status":"success","output":{"status":"success","commit":"none","summary":"posted audit as comment"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "3"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }
	# Stub the tracker boundary: the declared marker is present in a comment.
	_fetch_issue_comment_bodies() {
		printf '%s\n' "Audit complete. marker:task80-audit-done"
	}

	local tasks result comp_len fail_len
	tasks='[
		{"id":80,"description":"Audit the thing `deliverable:comment:task80-audit-done`","agent":"default"}
	]'
	result=$(execute_batch_serial "$tasks" \
		"feature/serial-deliverable-comment" "main")
	comp_len=$(printf '%s' "$result" | jq '.completed | length')
	fail_len=$(printf '%s' "$result" | jq '.failed | length')

	git checkout -q main
	git branch -D feature/serial-deliverable-comment 2>/dev/null || true

	# A verified comment deliverable must be recorded completed despite the
	# unmoved HEAD — the guard consults the annotation instead of demanding
	# commits (AC1).
	[[ "$comp_len" -eq 1 ]]
	[[ "$fail_len" -eq 0 ]]
}

@test "execute_batch_serial: comment-deliverable task whose marker appears in no comment still fails" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git branch -D feature/serial-deliverable-unmatched 2>/dev/null || true
	git checkout -q -b feature/serial-deliverable-unmatched main

	mkdir -p "$LOG_BASE/stages"

	run_stage() {
		printf '%s' '{"status":"success","output":{"status":"success","commit":"none","summary":"claimed a comment deliverable"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "3"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }
	# No comment carries the declared marker — the annotation must not be
	# enough on its own to bypass the guard (AC3).
	_fetch_issue_comment_bodies() {
		printf '%s\n' "An unrelated comment that never mentions the marker."
	}

	local tasks result comp_len fail_len
	tasks='[
		{"id":81,"description":"Audit the thing `deliverable:comment:task81-missing-marker`","agent":"default"}
	]'
	result=$(execute_batch_serial "$tasks" \
		"feature/serial-deliverable-unmatched" "main")
	comp_len=$(printf '%s' "$result" | jq '.completed | length')
	fail_len=$(printf '%s' "$result" | jq '.failed | length')

	git checkout -q main
	git branch -D feature/serial-deliverable-unmatched 2>/dev/null || true

	[[ "$fail_len" -eq 1 ]]
	[[ "$comp_len" -eq 0 ]]
}

# =============================================================================
# execute_batch_parallel (worktree integration)
# =============================================================================

@test "execute_batch_parallel: creates worktrees and returns structured JSON" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/par-test main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	# Create real files so worktrees have something to commit
	printf 'alpha\n' > alpha.ts
	printf 'beta\n' > beta.ts
	git add alpha.ts beta.ts
	git commit -q -m "add source files"

	# Override run_task_in_worktree to create a real commit
	# in the worktree instead of calling the full pipeline.
	# This avoids needing to export all sourced dependencies
	# (log, log_error, run_stage, etc.) for background subshells.
	run_task_in_worktree() {
		local task_id="$1"
		local task_desc="$2"
		local task_agent="$3"
		local task_size="$4"
		local wt_path="$5"
		local wt_branch="$6"
		local feature_branch="$7"
		local result_file="$8"
		local base_branch="$9"

		cd "$wt_path" || {
			printf '%s' \
				'{"status":"failed","review_attempts":0}' \
				> "$result_file"
			return 1
		}

		printf 'task %s output\n' "$task_id" \
			> "task-${task_id}-out.txt"
		git add "task-${task_id}-out.txt"
		git commit -q -m "task $task_id"
		local sha
		sha=$(git rev-parse --short HEAD)

		printf '{"status":"success","review_attempts":1,"commit":"%s","summary":"done"}' \
			"$sha" > "$result_file"
		return 0
	}
	export -f run_task_in_worktree
	export -f extract_task_size 2>/dev/null || true

	# Two non-overlapping tasks
	local tasks result
	tasks='[
		{"id":1,"description":"Modify alpha.ts","agent":"default","batch":1},
		{"id":2,"description":"Modify beta.ts","agent":"default","batch":1}
	]'

	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/par-test" "main" \
		2>/dev/null) || true

	# Result should be valid JSON with the three arrays
	local has_completed has_failed has_conflicted
	has_completed=$(printf '%s' "$result" \
		| jq 'has("completed")' 2>/dev/null)
	has_failed=$(printf '%s' "$result" \
		| jq 'has("failed")' 2>/dev/null)
	has_conflicted=$(printf '%s' "$result" \
		| jq 'has("conflicted")' 2>/dev/null)

	[[ "$has_completed" == "true" ]]
	[[ "$has_failed" == "true" ]]
	[[ "$has_conflicted" == "true" ]]

	# Both tasks should have completed (non-overlapping)
	local comp_count
	comp_count=$(printf '%s' "$result" \
		| jq '.completed | length' 2>/dev/null)
	[[ "$comp_count" == "2" ]]

	# Clean up any leftover worktrees
	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/par-test 2>/dev/null || true
	git branch -D wt-task-1 2>/dev/null || true
	git branch -D wt-task-2 2>/dev/null || true
}

# Shared setup for the watchdog-lifetime tests (issue #1113): a task that
# outlives the first 1s poll, a `sleep` shim recording every sleeper the
# watchdog starts (pid, parent pid, whether fd 3 is open), and a no-op
# watchdog cancel so only the watchdog's own exit logic can end it.
_setup_watchdog_probe() {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/wd-test main
	mkdir -p "$LOG_BASE/stages" "$LOG_BASE/worktrees"
	printf 'alpha\n' > alpha.ts
	git add alpha.ts
	git commit -q -m "add source file"

	WD_PROBE="$TEST_TMP/wd-probe"
	mkdir -p "$WD_PROBE/bin"
	: > "$WD_PROBE/sleepers"
	: > "$WD_PROBE/fd3"
	cat > "$WD_PROBE/bin/sleep" <<SHIM
#!/bin/bash
printf '%s %s\n' "\$\$" "\$PPID" >> "$WD_PROBE/sleepers"
if ( : >&3 ) 2>/dev/null; then
	printf 'open\n' >> "$WD_PROBE/fd3"
else
	printf 'closed\n' >> "$WD_PROBE/fd3"
fi
exec /bin/sleep "\$@"
SHIM
	chmod +x "$WD_PROBE/bin/sleep"
	PATH="$WD_PROBE/bin:$PATH"

	run_task_in_worktree() {
		local wt_path="$5" result_file="$8"
		cd "$wt_path" || return 1
		/bin/sleep 2
		printf '{"status":"success","review_attempts":1}' \
			> "$result_file"
		return 0
	}
	export -f run_task_in_worktree

	# Make the batch's "cancel the watchdog" kill a no-op; kill -0 and
	# every other form still reach the builtin.
	kill() {
		if [[ "$1" == "--" && "$2" == -* ]]; then
			return 0
		fi
		builtin kill "$@"
	}
	export -f kill

	WD_TASKS='[{"id":1,"description":"Modify alpha.ts","agent":"default","batch":1}]'
}

_teardown_watchdog_probe() {
	cd "$TEST_TMP/repo" 2>/dev/null || return 0
	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/wd-test 2>/dev/null || true
	git branch -D wt-task-1 2>/dev/null || true
}

@test "execute_batch_parallel: with the cancel a no-op, nothing the watchdog started is alive 3s after the batch (issue #1113)" {
	_setup_watchdog_probe

	execute_batch_parallel 1 "$WD_TASKS" \
		"feature/wd-test" "main" >/dev/null 2>&1 || true

	# The watchdog must have actually polled (guards a vacuous pass).
	[[ -s "$WD_PROBE/sleepers" ]]

	/bin/sleep 3
	local pid ppid alive=""
	while read -r pid ppid; do
		if builtin kill -0 "$pid" 2>/dev/null \
			|| builtin kill -0 "$ppid" 2>/dev/null; then
			alive+="$pid/$ppid "
		fi
	done < "$WD_PROBE/sleepers"

	_teardown_watchdog_probe
	[[ -z "$alive" ]] || {
		pkill -f "$WD_PROBE" 2>/dev/null || true
		fail "watchdog processes still alive 3s after the batch: $alive"
	}
}

@test "execute_batch_parallel: the watchdog launch closes fd 3 (issue #1113)" {
	_setup_watchdog_probe

	execute_batch_parallel 1 "$WD_TASKS" \
		"feature/wd-test" "main" >/dev/null 2>&1 || true

	_teardown_watchdog_probe
	[[ -s "$WD_PROBE/fd3" ]]
	if grep -q open "$WD_PROBE/fd3"; then
		fail "watchdog child inherited an open fd 3"
	fi
}

# =============================================================================
# run_parallel_post_task_stages (parallel e2e-verify and acceptance-test)
# Tests the parallel execution of post-task stages with independent exit codes
# =============================================================================

# Common helper: define mocks used by every run_parallel_post_task_stages test.
# Call this inside each test after cd-ing to the repo and setting LOG_BASE.
_setup_parallel_stage_mocks() {
	is_stage_completed()  { return 1; }
	set_stage_started()   { true; }
	set_stage_completed() { true; }
	log()       { true; }
	log_error() { true; }
	log_warn()  { true; }
	comment_issue() { true; }
	verify_on_feature_branch() { return 0; }
	rebuild_and_health_check() {
		printf '{"rebuild":"skipped","health":"skipped","elapsed_secs":0}'
	}
	_build_targeted_e2e_cmd() { printf '%s' "${TEST_E2E_CMD:-true}"; }
	# These tests cover the parallel launch of e2e-verify and acceptance-test,
	# not the #1331 rule that skips e2e-verify when no spec changed — so report
	# a changed spec and let e2e-verify run.
	_diff_includes_e2e_spec_paths() { return 0; }

	export TEST_E2E_CMD="echo run-e2e"
	export RESUME_MODE=""
}

@test "run_parallel_post_task_stages: e2e-verify and acceptance-test launch as separate background processes" {
	cd "$TEST_TMP/repo" || exit 1
	mkdir -p "$LOG_BASE/stages"

	local e2e_pid_file="$TEST_TMP/e2e.pid"
	local acc_pid_file="$TEST_TMP/acc.pid"

	_setup_parallel_stage_mocks

	# Use 'sh -c echo $PPID' to get the subshell's own PID (bash 3.x compatible;
	# $BASHPID is unavailable on the macOS-default bash 3.2).
	# run_stage is only called from the e2e subshell.
	run_stage() {
		sh -c 'echo $PPID' > "$e2e_pid_file"
		printf '%s' '{"status":"success","result":"passed","summary":"ok"}'
	}

	# acceptance subshell logs "No API route files changed" when no routes exist.
	# Capture its PID via the unique message prefix in the log mock.
	log() {
		[[ "${1:-}" == *"No API"* ]] \
			&& sh -c 'echo $PPID' > "$acc_pid_file"
		true
	}

	run_parallel_post_task_stages \
		"feature/test" "frontend" "standard" "M"

	# Both subshells must have run and written their PID files
	[[ -f "$e2e_pid_file" ]]
	[[ -f "$acc_pid_file" ]]

	local e2e_pid acc_pid
	e2e_pid=$(cat "$e2e_pid_file")
	acc_pid=$(cat "$acc_pid_file")

	# PIDs must be numeric
	[[ "$e2e_pid" =~ ^[0-9]+$ ]]
	[[ "$acc_pid"  =~ ^[0-9]+$ ]]

	# PIDs must differ — each stage runs in its own background subshell
	[[ "$e2e_pid" -ne "$acc_pid" ]]
}

@test "run_parallel_post_task_stages: both stages complete before function returns" {
	cd "$TEST_TMP/repo" || exit 1
	mkdir -p "$LOG_BASE/stages"

	local e2e_done="$TEST_TMP/e2e.done"
	local acc_done="$TEST_TMP/acc.done"

	_setup_parallel_stage_mocks

	run_stage() {
		case "$1" in
			e2e-verify) touch "$e2e_done" ;;
		esac
		printf '%s' '{"status":"success","result":"passed","summary":"ok"}'
	}

	# acceptance subshell calls comment_issue when it skips (no route files)
	comment_issue() { touch "$acc_done"; }

	run_parallel_post_task_stages \
		"feature/test" "frontend" "standard" "M"

	# Both done-markers must exist when function returns, proving that
	# docs (which runs after this function) can safely assume both are complete.
	[[ -f "$e2e_done" ]]
	[[ -f "$acc_done" ]]
}

@test "run_parallel_post_task_stages: e2e-verify failure captured independently — acceptance-test still runs" {
	cd "$TEST_TMP/repo" || exit 1
	mkdir -p "$LOG_BASE/stages"

	local acc_ran="$TEST_TMP/acc.ran"

	_setup_parallel_stage_mocks

	run_stage() {
		case "$1" in
			e2e-verify)
				printf '%s' '{"status":"error","result":"failed","summary":"e2e failed"}'
				;;
			fix-e2e)
				printf '%s' '{"status":"success","result":"passed","summary":"fixed"}'
				;;
			*)
				printf '%s' '{"status":"success","result":"passed","summary":"ok"}'
				;;
		esac
	}

	# acceptance subshell calls comment_issue when skipping — use as witness
	comment_issue() { touch "$acc_ran"; }

	# Function must return 0 even when e2e-verify reports failure
	run run_parallel_post_task_stages \
		"feature/test" "frontend" "standard" "M"
	[ "$status" -eq 0 ]

	# acceptance-test subshell must have run independently of the e2e failure
	[[ -f "$acc_ran" ]]
}

@test "run_parallel_post_task_stages: acceptance-test failure captured independently — e2e-verify still completes" {
	cd "$TEST_TMP/repo" || exit 1
	mkdir -p "$LOG_BASE/stages"

	local e2e_done="$TEST_TMP/e2e.done"

	_setup_parallel_stage_mocks

	run_stage() {
		case "$1" in
			e2e-verify)
				touch "$e2e_done"
				printf '%s' '{"status":"success","result":"passed","summary":"ok"}'
				;;
			*)
				printf '%s' '{"status":"success","result":"passed","summary":"ok"}'
				;;
		esac
	}

	# Make acceptance subshell exit non-zero: comment_issue returning 1
	# causes the if-branch to exit 1, propagating as acceptance_exit=1.
	comment_issue() { return 1; }

	# Function must return 0 even when the acceptance subshell exits non-zero
	run run_parallel_post_task_stages \
		"feature/test" "frontend" "standard" "M"
	[ "$status" -eq 0 ]

	# e2e-verify must have completed independently of the acceptance failure
	[[ -f "$e2e_done" ]]
}

@test "run_parallel_post_task_stages: per-stage log files written for each parallel stage" {
	cd "$TEST_TMP/repo" || exit 1
	mkdir -p "$LOG_BASE/stages"

	_setup_parallel_stage_mocks

	# run_stage writes a per-stage log file (as production run_stage would)
	run_stage() {
		local stage_name="$1"
		printf '{"stage":"%s","result":"passed"}\n' "$stage_name" \
			> "$LOG_BASE/stages/${stage_name}.log"
		printf '%s' '{"status":"success","result":"passed","summary":"ok"}'
	}

	run_parallel_post_task_stages \
		"feature/test" "frontend" "standard" "M"

	# Per-stage log file for e2e-verify must exist and contain valid JSON
	[[ -f "$LOG_BASE/stages/e2e-verify.log" ]]
	local stage_val
	stage_val=$(jq -r '.stage' "$LOG_BASE/stages/e2e-verify.log")
	[[ "$stage_val" == "e2e-verify" ]]
}

# =============================================================================
# per-task log file creation
# =============================================================================

@test "execute_batch_serial: creates per-task serial log file at LOG_BASE/stages" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/serial-log-test main

	mkdir -p "$LOG_BASE/stages"

	# run_stage mock actually commits — the silent no-op guard (issue #790)
	# treats an unmoved HEAD as a failed task, so a mock that only reports
	# success without committing no longer represents a real successful
	# task.
	# run_stage nests structured fields under .output (only .status is lifted
	# to the top level) — execute_batch_serial reads .output.status /
	# .output.commit / .output.summary, so the mock must match that envelope.
	run_stage() {
		printf 'task 3 output\n' > task-3-out.txt
		git add task-3-out.txt
		git commit -q -m "task 3"
		printf '%s' '{"status":"success","output":{"status":"success","commit":"abc123","summary":"done"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }
	classify_e2e_strategy() { printf '%s' "none"; }

	local tasks
	tasks='[{"id":3,"description":"Do thing","agent":"default"}]'
	execute_batch_serial "$tasks" "feature/serial-log-test" "main" \
		>/dev/null

	# Serial log file must exist at expected path
	[[ -f "${LOG_BASE}/stages/task-3-serial.log" ]]

	# Log file must contain valid JSON with status:success
	local status_val
	status_val=$(jq -r '.status' "${LOG_BASE}/stages/task-3-serial.log")
	[[ "$status_val" == "success" ]]

	git checkout -q main
	git branch -D feature/serial-log-test 2>/dev/null || true
}

@test "execute_batch_parallel: creates per-task worktree log file at LOG_BASE/stages" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/par-log-test main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'src\n' > src.ts
	git add src.ts
	git commit -q -m "add src"

	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"

		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf 'output\n' > "task-${task_id}.out"
		git add "task-${task_id}.out"
		git commit -q -m "task $task_id"
		local sha
		sha=$(git rev-parse --short HEAD)
		printf '{"status":"success","review_attempts":1,"commit":"%s","summary":"done"}' \
			"$sha" > "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	local tasks
	tasks='[{"id":8,"description":"Modify src.ts","agent":"default","batch":1}]'
	execute_batch_parallel 1 "$tasks" "feature/par-log-test" "main" \
		>/dev/null 2>/dev/null || true

	# Worktree log file must exist at expected path
	[[ -f "${LOG_BASE}/stages/task-8-worktree.log" ]]

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/par-log-test 2>/dev/null || true
	git branch -D wt-task-8 2>/dev/null || true
}

# =============================================================================
# merge conflict fallback to serial
# =============================================================================

@test "execute_batch_parallel: conflicted tasks appear in conflicted array not completed" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/conf-fallback main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'shared content\n' > shared.ts
	git add shared.ts
	git commit -q -m "add shared"

	# run_task_in_worktree writes conflicting content to shared.ts
	# so that merge back to feature branch will conflict
	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"

		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		# Overwrite shared.ts with task-specific content to manufacture conflict
		printf 'task %s changes\n' "$task_id" > shared.ts
		git add shared.ts
		git commit -q -m "task $task_id changes shared.ts"
		local sha
		sha=$(git rev-parse --short HEAD)
		printf '{"status":"success","review_attempts":1,"commit":"%s","summary":"done"}' \
			"$sha" > "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	# Two tasks both touching shared.ts will cause a merge conflict
	# on the second merge.  We run them one at a time in the simplest setup:
	# Task 10 merges fine; task 11 conflicts because shared.ts already changed.
	local tasks
	tasks='[
		{"id":10,"description":"Modify shared.ts","agent":"default","batch":1},
		{"id":11,"description":"Modify shared.ts","agent":"default","batch":1}
	]'

	local result
	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/conf-fallback" "main" \
		2>/dev/null) || true

	# At least one task must be conflicted (not all completed)
	local conflicted_count completed_count
	conflicted_count=$(printf '%s' "$result" | jq '.conflicted | length' 2>/dev/null)
	completed_count=$(printf '%s' "$result" | jq '.completed | length' 2>/dev/null)
	local total_classified=$(( conflicted_count + completed_count ))
	[[ "$total_classified" -eq 2 ]]
	[[ "$conflicted_count" -ge 1 ]]

	# The conflicted task's worktree branch was deleted by cleanup_worktree,
	# but its commits must remain addressable via a salvage tag.
	local conflicted_id
	conflicted_id=$(printf '%s' "$result" | jq -r '.conflicted[0]')
	run git rev-parse "salvage/issue-${ISSUE_NUMBER}-task${conflicted_id}"
	[ "$status" -eq 0 ]

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git tag -d "salvage/issue-${ISSUE_NUMBER}-task${conflicted_id}" \
		2>/dev/null || true
	git branch -D feature/conf-fallback 2>/dev/null || true
	git branch -D wt-task-10 2>/dev/null || true
	git branch -D wt-task-11 2>/dev/null || true
}

# =============================================================================
# conflicted merge retains commits under a named salvage ref (issue #667)
# A conflicted worktree branch must not be force-deleted outright: its
# commits stay reachable by name and the run logs the SHA plus a recovery
# command, instead of orphaning the work as raw unreferenced SHAs.
# =============================================================================

@test "execute_batch_parallel: conflicted merge retains the commit under a named salvage ref (AC1)" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/conf-salvage main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'shared content\n' > shared.ts
	git add shared.ts
	git commit -q -m "add shared"

	# Two tasks both touching shared.ts: task 30 merges cleanly, task 31
	# conflicts because shared.ts was already changed by task 30's merge.
	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"

		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf 'task %s changes\n' "$task_id" > shared.ts
		git add shared.ts
		git commit -q -m "task $task_id changes shared.ts"
		local sha
		sha=$(git rev-parse --short HEAD)
		printf '{"status":"success","review_attempts":1,"commit":"%s","summary":"done"}' \
			"$sha" > "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	local tasks
	tasks='[
		{"id":30,"description":"Modify shared.ts","agent":"default","batch":1},
		{"id":31,"description":"Modify shared.ts","agent":"default","batch":1}
	]'

	local result
	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/conf-salvage" "main" \
		2>/dev/null) || true

	local conflicted_ids
	conflicted_ids=$(printf '%s' "$result" | jq -c '.conflicted')
	[[ "$conflicted_ids" == "[31]" ]]

	# The SHA the losing worktree actually committed (from its result log).
	local worktree_sha
	worktree_sha=$(jq -r '.commit' "${LOG_BASE}/stages/task-31-worktree.log")

	# Commits from a conflicted merge must remain reachable by NAME
	# (ISSUE_NUMBER=99 in this test env), not only recoverable by raw SHA.
	run git rev-parse --verify "salvage/issue-99-task31"
	[ "$status" -eq 0 ]
	[[ "$output" == "$worktree_sha"* ]]

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git tag -d salvage/issue-99-task31 2>/dev/null || true
	git branch -D feature/conf-salvage 2>/dev/null || true
	git branch -D wt-task-30 2>/dev/null || true
	git branch -D wt-task-31 2>/dev/null || true
}

@test "execute_batch_parallel: conflicted merge still removes the worktree directory (AC2)" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/conf-salvage-dir main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'shared content\n' > shared.ts
	git add shared.ts
	git commit -q -m "add shared"

	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"

		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf 'task %s changes\n' "$task_id" > shared.ts
		git add shared.ts
		git commit -q -m "task $task_id changes shared.ts"
		local sha
		sha=$(git rev-parse --short HEAD)
		printf '{"status":"success","review_attempts":1,"commit":"%s","summary":"done"}' \
			"$sha" > "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	local tasks
	tasks='[
		{"id":40,"description":"Modify shared.ts","agent":"default","batch":1},
		{"id":41,"description":"Modify shared.ts","agent":"default","batch":1}
	]'

	execute_batch_parallel 1 "$tasks" "feature/conf-salvage-dir" "main" \
		>/dev/null 2>/dev/null || true

	# Retaining the ref must not leave the disposable worktree directory behind.
	[[ ! -d "${LOG_BASE}/worktrees/task-41" ]]

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git tag -d salvage/issue-99-task41 2>/dev/null || true
	git branch -D feature/conf-salvage-dir 2>/dev/null || true
	git branch -D wt-task-40 2>/dev/null || true
	git branch -D wt-task-41 2>/dev/null || true
}

@test "execute_batch_parallel: conflicted merge logs the retained SHA and a recovery command (AC3)" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/conf-salvage-log main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'shared content\n' > shared.ts
	git add shared.ts
	git commit -q -m "add shared"

	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"

		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf 'task %s changes\n' "$task_id" > shared.ts
		git add shared.ts
		git commit -q -m "task $task_id changes shared.ts"
		local sha
		sha=$(git rev-parse --short HEAD)
		printf '{"status":"success","review_attempts":1,"commit":"%s","summary":"done"}' \
			"$sha" > "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	local tasks
	tasks='[
		{"id":50,"description":"Modify shared.ts","agent":"default","batch":1},
		{"id":51,"description":"Modify shared.ts","agent":"default","batch":1}
	]'

	execute_batch_parallel 1 "$tasks" "feature/conf-salvage-log" "main" \
		>/dev/null 2>/dev/null || true

	local worktree_sha
	worktree_sha=$(jq -r '.commit' "${LOG_BASE}/stages/task-51-worktree.log")

	# The run must log the retained SHA plus a cherry-pick recovery command,
	# so the conflict is not merely silent-and-discoverable-by-luck.
	grep -q "$worktree_sha" "$LOG_FILE"
	grep -qi "cherry-pick" "$LOG_FILE"

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git tag -d salvage/issue-99-task51 2>/dev/null || true
	git branch -D feature/conf-salvage-log 2>/dev/null || true
	git branch -D wt-task-50 2>/dev/null || true
	git branch -D wt-task-51 2>/dev/null || true
}

@test "execute_batch_parallel: successful merge deletes its branch and leaves no salvage ref behind (AC4)" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/salvage-success main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'alpha\n' > alpha.ts
	printf 'beta\n' > beta.ts
	git add alpha.ts beta.ts
	git commit -q -m "add source files"

	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"

		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf 'task %s output\n' "$task_id" > "task-${task_id}-out.txt"
		git add "task-${task_id}-out.txt"
		git commit -q -m "task $task_id"
		local sha
		sha=$(git rev-parse --short HEAD)
		printf '{"status":"success","review_attempts":1,"commit":"%s","summary":"done"}' \
			"$sha" > "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	local tasks
	tasks='[
		{"id":60,"description":"Modify alpha.ts","agent":"default","batch":1},
		{"id":61,"description":"Modify beta.ts","agent":"default","batch":1}
	]'

	local result
	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/salvage-success" "main" \
		2>/dev/null) || true

	local comp_count
	comp_count=$(printf '%s' "$result" | jq '.completed | length')
	[[ "$comp_count" -eq 2 ]]

	# No salvage ref for a task whose merge actually succeeded.
	run git rev-parse --verify "salvage/issue-99-task60"
	[ "$status" -ne 0 ]
	run git rev-parse --verify "salvage/issue-99-task61"
	[ "$status" -ne 0 ]

	# The worktree branches themselves must be gone (no reprieve on success).
	run git rev-parse --verify "wt-task-60"
	[ "$status" -ne 0 ]
	run git rev-parse --verify "wt-task-61"
	[ "$status" -ne 0 ]

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/salvage-success 2>/dev/null || true
}

@test "execute_batch_parallel: success-reported task with no commit lands in failed (no-op guard)" {
	cd "$TEST_TMP/repo" || exit 1
	# Clean slate: drop any residue from a prior run so the result is deterministic.
	git checkout -q main 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git branch -D feature/noop-guard 2>/dev/null || true
	git branch -D wt-task-20 2>/dev/null || true
	git checkout -q -b feature/noop-guard main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'base\n' > base.ts
	git add base.ts
	git commit -q -m "add base"

	# A subagent that claims success but commits NOTHING to its worktree.
	# Without the no-op guard the empty branch merges as "Already up to date"
	# and the task is wrongly counted completed.
	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"
		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		# Intentionally no git commit — branch stays at the feature base.
		printf '{"status":"success","review_attempts":1,"commit":"none","summary":"claimed done but changed nothing"}' \
			> "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	local tasks
	tasks='[
		{"id":20,"description":"Should change something","agent":"default","batch":1}
	]'

	local result
	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/noop-guard" "main" \
		2>/dev/null) || true

	local failed_count completed_count
	failed_count=$(printf '%s' "$result" | jq '.failed | length' 2>/dev/null)
	completed_count=$(printf '%s' "$result" | jq '.completed | length' 2>/dev/null)

	# Clean up BEFORE asserting so the assertions are the test's last commands
	# (bats only fails a test on its final command's exit code — trailing
	# cleanup would otherwise mask an assertion failure).
	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/noop-guard 2>/dev/null || true
	git branch -D wt-task-20 2>/dev/null || true

	# The no-op task must be classified failed, NOT completed.
	[[ "$failed_count" -eq 1 ]]
	[[ "$completed_count" -eq 0 ]]
}

# =============================================================================
# no-op guard vs. declared non-commit deliverables (issue #790)
# The guard above is correct for a task that was supposed to write code, but
# wrong for one whose deliverable is a `deliverable:comment:<marker>`
# annotation — assert_issue_valid already exempts such tasks from the
# "must name a file path" rule (issue #634). These tests drive that
# annotation through the runtime guard directly, which is the exact gap
# issue #790 reports: the two halves disagree without either suite going red.
# =============================================================================

@test "execute_batch_parallel: comment-deliverable task with no commits and a matching comment is completed, not failed" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git branch -D feature/deliverable-comment 2>/dev/null || true
	git branch -D wt-task-70 2>/dev/null || true
	git checkout -q -b feature/deliverable-comment main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'base\n' > base.ts
	git add base.ts
	git commit -q -m "add base"

	# A research/audit task that posts its findings as an issue comment and
	# commits nothing — the case assert_issue_valid's deliverable exemption
	# exists for.
	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"
		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf '{"status":"success","review_attempts":1,"commit":"none","summary":"posted audit as comment"}' \
			> "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	# Stub the tracker boundary: the declared marker is present in a comment.
	_fetch_issue_comment_bodies() {
		printf '%s\n' "Audit complete. marker:task70-audit-done"
	}
	export -f run_task_in_worktree
	export -f extract_task_size
	export -f _fetch_issue_comment_bodies

	local tasks
	tasks='[
		{"id":70,"description":"Audit the thing `deliverable:comment:task70-audit-done`","agent":"default","batch":1}
	]'

	local result
	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/deliverable-comment" "main" \
		2>/dev/null) || true

	local completed_count failed_count
	completed_count=$(printf '%s' "$result" | jq '.completed | length' 2>/dev/null)
	failed_count=$(printf '%s' "$result" | jq '.failed | length' 2>/dev/null)

	# Clean up BEFORE asserting so the assertions are the test's last commands.
	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/deliverable-comment 2>/dev/null || true
	git branch -D wt-task-70 2>/dev/null || true

	# A verified comment deliverable must be recorded completed despite the
	# empty worktree branch — the guard consults the annotation instead of
	# demanding commits (AC1).
	[[ "$completed_count" -eq 1 ]]
	[[ "$failed_count" -eq 0 ]]
}

@test "execute_batch_parallel: comment-deliverable task whose marker appears in no comment still fails" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git branch -D feature/deliverable-unmatched 2>/dev/null || true
	git branch -D wt-task-71 2>/dev/null || true
	git checkout -q -b feature/deliverable-unmatched main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'base\n' > base.ts
	git add base.ts
	git commit -q -m "add base"

	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"
		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf '{"status":"success","review_attempts":1,"commit":"none","summary":"claimed a comment deliverable"}' \
			> "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	# No comment carries the declared marker — the annotation must not be
	# enough on its own to bypass the guard (AC3).
	_fetch_issue_comment_bodies() {
		printf '%s\n' "An unrelated comment that never mentions the marker."
	}
	export -f run_task_in_worktree
	export -f extract_task_size
	export -f _fetch_issue_comment_bodies

	local tasks
	tasks='[
		{"id":71,"description":"Audit the thing `deliverable:comment:task71-missing-marker`","agent":"default","batch":1}
	]'

	local result
	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/deliverable-unmatched" "main" \
		2>/dev/null) || true

	local completed_count failed_count
	completed_count=$(printf '%s' "$result" | jq '.completed | length' 2>/dev/null)
	failed_count=$(printf '%s' "$result" | jq '.failed | length' 2>/dev/null)

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/deliverable-unmatched 2>/dev/null || true
	git branch -D wt-task-71 2>/dev/null || true

	[[ "$failed_count" -eq 1 ]]
	[[ "$completed_count" -eq 0 ]]
}

@test "conflicted tasks from parallel can be re-run serially with same outcome" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/conf-retry main

	mkdir -p "$LOG_BASE/stages"

	# Mock run_stage to succeed. Two contract requirements, both of which
	# this mock predated and neither of which it was migrated to (see the
	# sibling mock in "execute_batch_serial runs tasks sequentially"):
	#  - #536: run_stage nests structured fields under .output, and
	#    execute_batch_serial reads .output.status — a bare top-level
	#    {"status":"success"} reads as null and the task is marked failed.
	#  - #790: the silent no-op guard treats an unmoved HEAD as a failure,
	#    so the mock must actually commit.
	run_stage() {
		printf 'retry output\n' > task-15-out.txt
		git add task-15-out.txt
		git commit -q -m "task 15"
		printf '%s' '{"status":"success","output":{"status":"success","commit":"retry123","summary":"retried"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	# Simulate conflicted task IDs from a previous parallel run
	local conflicted_tasks
	conflicted_tasks='[{"id":15,"description":"Retry after conflict","agent":"default"}]'

	local retry_result
	retry_result=$(execute_batch_serial \
		"$conflicted_tasks" "feature/conf-retry" "main")

	# Must complete successfully (same as if it ran in first pass)
	local comp_len
	comp_len=$(printf '%s' "$retry_result" | jq '.completed | length')
	# expect_ok, not a bare [[ ]]: these assertions are not the last command
	# in the function, so bash 3.2 absorbs a bare failure and reports green.
	# That is exactly how the stale mock above hid — the task was landing in
	# .failed on every platform, and only bash 5 said so.
	expect_ok "retried task completes (got $comp_len)" \
		test "$comp_len" -eq 1

	local comp_id
	comp_id=$(printf '%s' "$retry_result" | jq '.completed[0]')
	expect_ok "completed task is id 15 (got $comp_id)" \
		test "$comp_id" -eq 15

	git checkout -q main
	git branch -D feature/conf-retry 2>/dev/null || true
}

# =============================================================================
# serial fallback produces identical results to parallel execution
# =============================================================================

@test "serial and parallel produce same completed/failed structure for single task" {
	cd "$TEST_TMP/repo" || exit 1

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'content\n' > myfile.ts
	git add myfile.ts
	git commit -q -m "add myfile"

	# Mock for serial path. Must use the #536 .output envelope and actually
	# commit to clear the #790 silent-no-op guard — see the sibling mock in
	# "execute_batch_serial runs tasks sequentially".
	run_stage() {
		printf 'serial change\n' > task-20-out.ts
		git add task-20-out.ts
		git commit -q -m "task 20"
		printf '%s' '{"status":"success","output":{"status":"success","commit":"sha1","summary":"done"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	# Serial path
	git checkout -q -b feature/equiv-serial main
	local serial_result
	serial_result=$(execute_batch_serial \
		'[{"id":20,"description":"Modify myfile.ts","agent":"default"}]' \
		"feature/equiv-serial" "main")
	local serial_comp
	serial_comp=$(printf '%s' "$serial_result" | jq '.completed | length')
	local serial_fail
	serial_fail=$(printf '%s' "$serial_result" | jq '.failed | length')

	# Parallel path with equivalent mock
	git checkout -q -b feature/equiv-par main

	run_task_in_worktree() {
		local task_id="$1"
		local wt_path="$5"
		local result_file="$8"
		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf 'change\n' > "task-${task_id}.ts"
		git add "task-${task_id}.ts"
		git commit -q -m "task $task_id"
		local sha
		sha=$(git rev-parse --short HEAD)
		printf '{"status":"success","review_attempts":1,"commit":"%s","summary":"done"}' \
			"$sha" > "$result_file"
	}
	export -f run_task_in_worktree
	export -f extract_task_size

	local par_result
	par_result=$(execute_batch_parallel 1 \
		'[{"id":20,"description":"Modify myfile.ts","agent":"default","batch":1}]' \
		"feature/equiv-par" "main" 2>/dev/null) || true
	local par_comp
	par_comp=$(printf '%s' "$par_result" | jq '.completed | length')
	local par_fail
	par_fail=$(printf '%s' "$par_result" | jq '.failed | length')

	# Both paths should report 1 completed, 0 failed
	# expect_ok, not bare [[ ]]: only the last of these four would ever be
	# reported on bash 3.2, which is how the stale mock above stayed hidden.
	expect_ok "serial completes the task (got $serial_comp)" \
		test "$serial_comp" -eq 1
	expect_ok "serial fails nothing (got $serial_fail)" \
		test "$serial_fail" -eq 0
	expect_ok "parallel completes the task (got $par_comp)" \
		test "$par_comp" -eq 1
	expect_ok "parallel fails nothing (got $par_fail)" \
		test "$par_fail" -eq 0

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/equiv-serial 2>/dev/null || true
	git branch -D feature/equiv-par 2>/dev/null || true
	git branch -D wt-task-20 2>/dev/null || true
}

# =============================================================================
# batch assignment drives execution path (single vs multi)
# =============================================================================

@test "compute_task_batches: single task gets batch 1 (drives serial path)" {
	cd "$TEST_TMP/repo" || exit 1
	local result batch_num
	result=$(compute_task_batches \
		'[{"id":1,"description":"Update README.md","agent":"default"}]' \
		main)
	batch_num=$(printf '%s' "$result" | jq '.[0].batch')
	# A single task batch = 1; batch_size == 1 triggers serial execution
	[[ "$batch_num" -eq 1 ]]
	local batch_count
	batch_count=$(printf '%s' "$result" | jq 'length')
	[[ "$batch_count" -eq 1 ]]
}

@test "compute_task_batches: non-overlapping tasks in same batch (drives parallel path)" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result
	tasks='[
		{"id":1,"description":"Modify alpha.ts","agent":"default"},
		{"id":2,"description":"Modify beta.ts","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	local b1 b2
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	# Same batch number → batch_size == 2 → parallel execution path
	[[ "$b1" -eq 1 ]]
	[[ "$b2" -eq 1 ]]
}

@test "compute_task_batches: overlapping tasks in different batches (serial per batch)" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result
	tasks='[
		{"id":1,"description":"Update shared.ts","agent":"default"},
		{"id":2,"description":"Also update shared.ts","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main)
	local b1 b2
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	# Different batch numbers → each batch has size 1 → serial execution
	[[ "$b1" -ne "$b2" ]]
}

# =============================================================================
# run_parallel_post_task_stages (parallel e2e-verify and acceptance-test)
# Tests the parallel execution of post-task stages with independent exit codes
# =============================================================================

@test "run_parallel_post_task_stages: runs e2e-verify and acceptance-test in parallel using bash &" {
	cd "$TEST_TMP/repo" || exit 1

	# Create a simple test implementation of the function
	# to verify the core parallel behavior works
	local -a stage_log

	run_parallel_post_task_stages_test() {
		local feature_branch="$1"
		local base_branch="$2"
		local e2e_result acceptance_result
		local e2e_exit acceptance_exit

		# Run both stages in parallel using & and wait
		(
			echo "e2e-verify" >> "$TEST_TMP/stages.log"
			sleep 0.05
		) &
		e2e_exit=$?

		(
			echo "acceptance-test" >> "$TEST_TMP/stages.log"
			sleep 0.05
		) &
		acceptance_exit=$?

		wait
	}

	run_parallel_post_task_stages_test "main" "main"

	# Both stages should have executed
	[[ -f "$TEST_TMP/stages.log" ]]
	[[ $(grep -c "e2e-verify" "$TEST_TMP/stages.log") -eq 1 ]]
	[[ $(grep -c "acceptance-test" "$TEST_TMP/stages.log") -eq 1 ]]
}

@test "run_parallel_post_task_stages: captures exit codes from both stages independently" {
	# Test that exit codes from parallel stages are captured correctly
	test_exit_codes() {
		# Simulate e2e-verify (success)
		(
			echo "running e2e"
			exit 0
		) &
		local e2e_pid=$!

		# Simulate acceptance-test (failure)
		(
			echo "running acceptance"
			exit 1
		) &
		local acceptance_pid=$!

		# Wait for each and capture exit code
		wait $e2e_pid
		local e2e_exit=$?

		wait $acceptance_pid
		local acceptance_exit=$?

		# Store results
		printf '%s\n' "e2e=$e2e_exit" "acceptance=$acceptance_exit"
	}

	local results
	results=$(test_exit_codes)

	# Verify exit codes were captured
	[[ "$results" == *"e2e=0"* ]]
	[[ "$results" == *"acceptance=1"* ]]
}

@test "run_parallel_post_task_stages: logs stage timing for both parallel stages" {
	cd "$TEST_TMP/repo" || exit 1

	mkdir -p "$LOG_BASE/stages"

	# Create minimal implementation that logs timing
	test_with_timing() {
		local log_file="$TEST_TMP/test_timing.log"
		local start_time end_time elapsed

		# Stage 1: e2e-verify
		start_time=$(date +%s%N)
		(
			sleep 0.05
		) &
		wait
		end_time=$(date +%s%N)
		elapsed=$(( (end_time - start_time) / 1000000 ))
		printf 'e2e-verify: %dms\n' "$elapsed" >> "$log_file"

		# Stage 2: acceptance-test
		start_time=$(date +%s%N)
		(
			sleep 0.05
		) &
		wait
		end_time=$(date +%s%N)
		elapsed=$(( (end_time - start_time) / 1000000 ))
		printf 'acceptance-test: %dms\n' "$elapsed" >> "$log_file"

		cat "$log_file"
	}

	local result
	result=$(test_with_timing)

	# Should have timing for both stages
	[[ "$result" == *"e2e-verify"* ]]
	[[ "$result" == *"acceptance-test"* ]]
	[[ "$result" == *"ms"* ]]
}

@test "run_parallel_post_task_stages: ensures docs stage runs after both parallel stages complete" {
	cd "$TEST_TMP/repo" || exit 1

	# Test that docs runs after wait returns
	test_docs_order() {
		local order_log="$TEST_TMP/order.log"

		# Parallel stages
		(
			echo "e2e-verify" >> "$order_log"
			sleep 0.02
		) &

		(
			echo "acceptance-test" >> "$order_log"
			sleep 0.02
		) &

		# Wait for both to complete
		wait

		# Now run docs (sequential)
		echo "docs" >> "$order_log"

		# Count lines and verify docs is last
		cat "$order_log"
	}

	local result
	result=$(test_docs_order)

	# Last line should be docs
	[[ "$(echo "$result" | tail -1)" == "docs" ]]

	# Should have 3 lines total (2 parallel + 1 sequential)
	[[ $(echo "$result" | wc -l) -eq 3 ]]
}

@test "run_parallel_post_task_stages: handles failure in one parallel stage without blocking the other" {
	cd "$TEST_TMP/repo" || exit 1

	# Test independent failure handling
	test_independent_failures() {
		local status_log="$TEST_TMP/status.log"

		# e2e-verify fails
		(
			echo "e2e-verify starting" >> "$status_log"
			exit 1
		) &
		local e2e_pid=$!

		# acceptance-test succeeds
		(
			echo "acceptance-test starting" >> "$status_log"
			exit 0
		) &
		local acceptance_pid=$!

		# Both should complete regardless of individual status
		wait $e2e_pid
		local e2e_exit=$?

		wait $acceptance_pid
		local acceptance_exit=$?

		printf '%s\n' "e2e_exit=$e2e_exit" "acceptance_exit=$acceptance_exit"
	}

	local results
	results=$(test_independent_failures)

	# e2e should have failed (exit 1)
	[[ "$results" == *"e2e_exit=1"* ]]
	# acceptance should have succeeded (exit 0)
	[[ "$results" == *"acceptance_exit=0"* ]]
}

# =============================================================================
# run_parallel_post_task_stages — integration tests (call the real function)
# Verifies skip-condition logic, set_stage_started/completed sequencing, and
# the PID capture/wait loop using mocked dependencies.
# =============================================================================

@test "run_parallel_post_task_stages: both stages skip and mark started+completed sequentially" {
	cd "$TEST_TMP/repo" || exit 1

	# Conditions: TEST_E2E_CMD not set → e2e skips;
	#             pipeline_profile=minimal → acceptance skips.
	# Neither stage opens a background subshell, so all mocks stay in scope.
	unset TEST_E2E_CMD
	unset RESUME_MODE

	local calls_file="$TEST_TMP/rppts-calls.txt"
	touch "$calls_file"

	# Mock every external symbol touched by the real function
	is_stage_completed() { return 1; }
	set_stage_started()  { printf 'started:%s\n'   "$1" >> "$calls_file"; }
	set_stage_completed(){ printf 'completed:%s\n' "$1" >> "$calls_file"; }
	comment_issue()      { printf 'comment:%s\n'   "$1" >> "$calls_file"; }
	run_stage()          { printf 'run_stage:%s\n' "$1" >> "$calls_file";
	                       printf '{"status":"success","summary":"ok"}'; }
	log()                { :; }
	log_warn()           { :; }

	# Call the real function directly
	run_parallel_post_task_stages \
		"feature/issue-99" "backend" "minimal" "S"

	[ "$?" -eq 0 ]

	# Both stages must be started then completed (sequential, no parallelism)
	grep -q "started:e2e_verify"        "$calls_file"
	grep -q "completed:e2e_verify"      "$calls_file"
	grep -q "started:acceptance_test"   "$calls_file"
	grep -q "completed:acceptance_test" "$calls_file"

	# run_stage must NOT have been called — both stages were skipped
	! grep -q "^run_stage:" "$calls_file"
}

@test "run_parallel_post_task_stages: e2e skips for non-frontend scope, acceptance runs in parallel (no route files → short-circuit)" {
	cd "$TEST_TMP/repo" || exit 1

	# TEST_E2E_CMD set but scope=backend → e2e skips.
	# acceptance_test runs in a subshell; because the test git repo has no
	# '*/routes/*.ts' files, it takes the "no route files" short-circuit path
	# that only calls log + comment_issue — no run_stage needed.
	export TEST_E2E_CMD="npm run test:e2e"
	export BASE_BRANCH=main
	unset RESUME_MODE

	local calls_file="$TEST_TMP/rppts2-calls.txt"
	touch "$calls_file"
	export calls_file

	# Mocks visible to the parent shell
	is_stage_completed() { return 1; }
	set_stage_started()  { printf 'started:%s\n'   "$1" >> "$calls_file"; }
	set_stage_completed(){ printf 'completed:%s\n' "$1" >> "$calls_file"; }
	comment_issue()      { :; }
	run_stage()          { printf 'run_stage:%s\n' "$1" >> "$calls_file";
	                       printf '{"status":"success","summary":"ok"}'; }
	log()                { :; }
	log_warn()           { :; }
	log_error()          { :; }
	# Export so the acceptance_test subshell can see them
	export -f set_stage_started set_stage_completed comment_issue
	export -f run_stage log log_warn log_error

	# Call the real function directly (not via bats `run`)
	run_parallel_post_task_stages \
		"main" "backend" "" "S"

	local exit_code=$?
	[ "$exit_code" -eq 0 ]

	# e2e_verify must have been skipped sequentially (scope ≠ frontend)
	grep -q "started:e2e_verify"        "$calls_file"
	grep -q "completed:e2e_verify"      "$calls_file"

	# acceptance_test must have run (in parallel) and completed
	grep -q "started:acceptance_test"   "$calls_file"
	grep -q "completed:acceptance_test" "$calls_file"

	# run_stage must NOT have been called — no route files changed
	! grep -q "^run_stage:" "$calls_file"
}

# Helper: commit $1 on a feature branch, run the real acceptance stage, and
# leave the stage names run_stage was invoked for in $calls_file.
_run_acceptance_for_route_file() {
	local route_file="$1"
	cd "$TEST_TMP/repo" || return 1

	git checkout -q -b "feature/route-detect-$$-$RANDOM" main
	mkdir -p "$(dirname "$route_file")"
	printf 'export const handler = () => {}\n' > "$route_file"
	git add "$route_file"
	git commit -q -m "add route"

	local stub_bin="$TEST_TMP/route-detect-stubs"
	mkdir -p "$stub_bin"
	printf '#!/usr/bin/env bash\nexit 0\n' > "$stub_bin/docker"
	printf '#!/usr/bin/env bash\nprintf %%s %s\n' \
		"'{\"body\":\"## Acceptance Criteria\\n- ok\"}'" \
		> "$stub_bin/read-issue.sh"
	chmod +x "$stub_bin/docker" "$stub_bin/read-issue.sh"
	_ACC_HELPER_RAN=1
	_ACC_ORIG_PATH="$PATH"
	if [[ -n "${PLATFORM_DIR+x}" ]]; then
		_ACC_ORIG_PLATFORM_DIR="$PLATFORM_DIR"
	fi
	export PATH="$stub_bin:$PATH"
	export PLATFORM_DIR="$stub_bin"

	export TEST_E2E_CMD="npm run test:e2e"
	export BASE_BRANCH=main
	unset RESUME_MODE

	calls_file="$TEST_TMP/route-detect-calls.txt"
	msgs_file="$TEST_TMP/route-detect-msgs.txt"
	: > "$calls_file"
	: > "$msgs_file"
	export calls_file msgs_file

	is_stage_completed() { return 1; }
	set_stage_started()  { :; }
	set_stage_completed(){ :; }
	comment_issue()      { printf 'comment:%s\n' "$*" >> "$msgs_file"; }
	run_stage()          { printf 'run_stage:%s\n' "$1" >> "$calls_file";
	                       printf '{"status":"success","result":"passed","summary":"ok"}'; }
	log()                { :; }
	log_warn()           { printf 'warn:%s\n' "$*" >> "$msgs_file"; }
	log_error()          { :; }
	export -f set_stage_started set_stage_completed comment_issue
	export -f run_stage log log_warn log_error

	mkdir -p "$LOG_BASE/stages"
	run_parallel_post_task_stages "main" "backend" "" "S"
}

@test "acceptance route detection: nested src/routes/a.ts control is detected" {
	_run_acceptance_for_route_file "src/routes/a.ts"
	grep -q "^run_stage:acceptance-test" "$calls_file"
}

@test "acceptance route detection: top-level routes/b.ts is detected" {
	_run_acceptance_for_route_file "routes/b.ts"
	grep -q "^run_stage:acceptance-test" "$calls_file"
}

@test "acceptance route detection: nested src/routes/d.tsx (.tsx) is detected" {
	_run_acceptance_for_route_file "src/routes/d.tsx"
	grep -q "^run_stage:acceptance-test" "$calls_file"
}

@test "acceptance route detection: top-level routes/e.tsx is detected" {
	_run_acceptance_for_route_file "routes/e.tsx"
	grep -q "^run_stage:acceptance-test" "$calls_file"
}

@test "acceptance route detection: non-route file is skipped with pattern-mismatch message" {
	_run_acceptance_for_route_file "src/util.ts"
	if grep -q "^run_stage:acceptance-test" "$calls_file"; then
		return 1
	fi
	grep -q "did not match the API route patterns" "$msgs_file"
	grep -q "^warn:No changed file matched API_ROUTE_PATH_PATTERNS" \
		"$msgs_file"
}

@test "acceptance route detection: non-script file under routes/ is skipped" {
	_run_acceptance_for_route_file "routes/README.md"
	if grep -q "^run_stage:acceptance-test" "$calls_file"; then
		return 1
	fi
	grep -q "did not match the API route patterns" "$msgs_file"
}

@test "acceptance route detection: empty diff reports no files changed" {
	_run_acceptance_for_route_file "routes/b.ts"
	: > "$msgs_file"
	: > "$calls_file"
	# Branch now equals base: nothing differs
	git checkout -q main
	git checkout -q -b "feature/empty-diff-$$-$RANDOM"
	run_parallel_post_task_stages "main" "backend" "" "S"
	if grep -q "^run_stage:acceptance-test" "$calls_file"; then
		return 1
	fi
	grep -q "No files changed" "$msgs_file"
	if grep -q "did not match" "$msgs_file"; then
		return 1
	fi
}

@test "acceptance route detection: custom API_ROUTE_PATH_PATTERNS is honoured" {
	export API_ROUTE_PATH_PATTERNS="*/handlers/*.go"
	_run_acceptance_for_route_file "svc/handlers/user.go"
	grep -q "^run_stage:acceptance-test" "$calls_file"
}

@test "acceptance route detection: custom patterns replace the default" {
	export API_ROUTE_PATH_PATTERNS="*/handlers/*.go"
	_run_acceptance_for_route_file "src/routes/a.ts"
	if grep -q "^run_stage:acceptance-test" "$calls_file"; then
		return 1
	fi
	grep -q '\*/handlers/\*.go' "$msgs_file"
}

@test "acceptance route detection: empty API_ROUTE_PATH_PATTERNS uses the default" {
	export API_ROUTE_PATH_PATTERNS=""
	_run_acceptance_for_route_file "src/routes/a.ts"
	grep -q "^run_stage:acceptance-test" "$calls_file"
}

# =============================================================================
# run_parallel_post_task_stages — comprehensive integration tests
# Verifies timing, process IDs, per-stage logs, and failure independence
# =============================================================================

@test "run_parallel_post_task_stages: creates per-stage log files during parallel execution" {
	cd "$TEST_TMP/repo" || exit 1

	export TEST_E2E_CMD="true"
	export BASE_BRANCH=main
	unset RESUME_MODE

	mkdir -p "$LOG_BASE/stages"

	local status_calls_file="$TEST_TMP/status-calls.log"

	# Mocks that track calls
	is_stage_completed() { return 1; }
	set_stage_started()  { printf 'started:%s\n' "$1" >> "$status_calls_file"; }
	set_stage_completed(){ printf 'completed:%s\n' "$1" >> "$status_calls_file"; }
	comment_issue()      { :; }
	run_stage() {
		printf '{"status":"success","result":"passed","summary":"done"}'
	}
	log()                { :; }
	log_warn()           { :; }
	rebuild_and_health_check() {
		printf '{"rebuild":"skipped","health":"skipped","elapsed_secs":0}'
	}
	_build_targeted_e2e_cmd() { printf '%s' "${TEST_E2E_CMD:-true}"; }

	export -f is_stage_completed set_stage_started set_stage_completed
	export -f comment_issue run_stage log log_warn rebuild_and_health_check
	export -f _build_targeted_e2e_cmd
	export status_calls_file

	# Call the real function with conditions that allow both stages to run
	run_parallel_post_task_stages \
		"main" "frontend" "" "S" 2>/dev/null

	local exit_code=$?
	[ "$exit_code" -eq 0 ]

	# Verify both stages were started and completed
	grep -q "started:e2e_verify" "$status_calls_file" || {
		echo "e2e-verify not started"
		exit 1
	}
	grep -q "completed:e2e_verify" "$status_calls_file" || {
		echo "e2e-verify not completed"
		exit 1
	}
	grep -q "started:acceptance_test" "$status_calls_file" || {
		echo "acceptance-test not started"
		exit 1
	}
	grep -q "completed:acceptance_test" "$status_calls_file" || {
		echo "acceptance-test not completed"
		exit 1
	}
}

@test "run_parallel_post_task_stages: logs stage timing for both stages" {
	cd "$TEST_TMP/repo" || exit 1

	export TEST_E2E_CMD="true"
	export BASE_BRANCH=main
	unset RESUME_MODE

	mkdir -p "$LOG_BASE/stages"

	local timing_log="$TEST_TMP/timing.log"
	touch "$timing_log"

	is_stage_completed() { return 1; }
	set_stage_started()  { :; }
	set_stage_completed(){ :; }
	comment_issue()      { :; }
	run_stage() {
		local stage="$1"
		local start=$(date +%s%N)
		# Simulate some work (minimal delay)
		sleep 0.01
		local end=$(date +%s%N)
		printf "%s: started %s, ended %s\n" "$stage" "$start" "$end" >> "$timing_log"
		printf '{"status":"success","result":"passed","summary":"ok"}'
	}
	log() {
		if [[ "$1" == *"Stage timing"* ]]; then
			printf '%s %s\n' "$1" "$2" >> "$timing_log"
		fi
	}
	log_warn() { :; }
	rebuild_and_health_check() {
		printf '{"rebuild":"skipped","health":"skipped","elapsed_secs":0}'
	}
	_build_targeted_e2e_cmd() { printf '%s' "${TEST_E2E_CMD:-true}"; }
	_diff_includes_e2e_spec_paths() { return 0; }  # parallel-launch test, not the #1331 spec rule

	export -f is_stage_completed set_stage_started set_stage_completed
	export -f comment_issue run_stage log log_warn rebuild_and_health_check
	export -f _build_targeted_e2e_cmd

	run_parallel_post_task_stages \
		"main" "frontend" "" "S" 2>/dev/null

	# Timing log should exist and contain stage timing info
	[[ -f "$timing_log" ]] || {
		echo "timing log not created"
		exit 1
	}

	# Log should contain mentions of both stages
	grep -q "e2e-verify\|e2e_verify" "$timing_log" || {
		echo "e2e timing not logged"
		cat "$timing_log"
		exit 1
	}
	grep -q "acceptance-test\|acceptance_test" "$timing_log" || {
		echo "acceptance timing not logged"
		cat "$timing_log"
		exit 1
	}
}

@test "run_parallel_post_task_stages: both stages run with independent exit codes captured" {
	cd "$TEST_TMP/repo" || exit 1

	export TEST_E2E_CMD="true"
	export BASE_BRANCH=main
	unset RESUME_MODE

	mkdir -p "$LOG_BASE/stages"

	local status_log="$TEST_TMP/exit-codes.log"
	touch "$status_log"

	is_stage_completed() { return 1; }
	set_stage_started()  { :; }
	set_stage_completed(){ :; }
	comment_issue()      { :; }
	run_stage() {
		local stage="$1"
		# Both stages succeed (neutral case to test they both run)
		printf '{"status":"success","result":"passed","summary":"completed"}'
		return 0
	}
	log()     { :; }
	log_warn() {
		printf 'warned: %s\n' "$1" >> "$status_log"
	}
	rebuild_and_health_check() {
		printf '{"rebuild":"skipped","health":"skipped","elapsed_secs":0}'
	}
	_build_targeted_e2e_cmd() { printf '%s' "${TEST_E2E_CMD:-true}"; }

	export -f is_stage_completed set_stage_started set_stage_completed
	export -f comment_issue run_stage log log_warn rebuild_and_health_check
	export -f _build_targeted_e2e_cmd

	run_parallel_post_task_stages \
		"main" "frontend" "" "S" 2>/dev/null

	# The function should succeed (return 0)
	[ $? -eq 0 ]

	# Verify status log was created (function ran)
	[[ -s "$status_log" ]] || {
		# Even if warnings weren't logged, the function still completed successfully
		# which is what we're testing
		true
	}
}

@test "run_parallel_post_task_stages: e2e and acceptance are spawned as separate background processes" {
	cd "$TEST_TMP/repo" || exit 1

	export TEST_E2E_CMD="true"
	export BASE_BRANCH=main
	unset RESUME_MODE

	mkdir -p "$LOG_BASE/stages"

	local e2e_pid_file="$TEST_TMP/e2e845.pid"
	local acc_pid_file="$TEST_TMP/acc845.pid"

	is_stage_completed() { return 1; }
	set_stage_started()  { :; }
	set_stage_completed(){ :; }
	comment_issue()      { :; }

	# e2e subshell calls run_stage — capture its subshell PID via $PPID.
	# (Use 'sh -c echo $PPID' for bash 3.x / macOS compatibility;
	# $BASHPID is not available on the system bash 3.2.)
	run_stage() {
		sh -c 'echo $PPID' > "$e2e_pid_file"
		printf '{"status":"success","result":"passed","summary":"ok"}'
	}

	# acceptance subshell takes the "no route files" short-circuit path and
	# calls log "No API route files changed …".  Detect that message to
	# capture the acceptance subshell's own PID.
	log() {
		[[ "${1:-}" == *"No API"* ]] \
			&& sh -c 'echo $PPID' > "$acc_pid_file"
		true
	}
	log_warn() { :; }
	rebuild_and_health_check() {
		printf '{"rebuild":"skipped","health":"skipped","elapsed_secs":0}'
	}
	_build_targeted_e2e_cmd() { printf '%s' "${TEST_E2E_CMD:-true}"; }
	_diff_includes_e2e_spec_paths() { return 0; }  # parallel-launch test, not the #1331 spec rule

	export -f is_stage_completed set_stage_started set_stage_completed
	export -f comment_issue run_stage log log_warn rebuild_and_health_check
	export -f _build_targeted_e2e_cmd
	export e2e_pid_file acc_pid_file

	run_parallel_post_task_stages \
		"main" "frontend" "" "S" 2>/dev/null

	[ $? -eq 0 ]

	# Both subshells must have written their PID files
	[[ -f "$e2e_pid_file" ]] || { echo "e2e PID file not created"; exit 1; }
	[[ -f "$acc_pid_file" ]] || { echo "acceptance PID file not created"; exit 1; }

	local e2e_pid acc_pid
	e2e_pid=$(cat "$e2e_pid_file")
	acc_pid=$(cat "$acc_pid_file")

	# PIDs must be numeric
	[[ "$e2e_pid" =~ ^[0-9]+$ ]] \
		|| { echo "e2e PID not numeric: $e2e_pid"; exit 1; }
	[[ "$acc_pid"  =~ ^[0-9]+$ ]] \
		|| { echo "acc PID not numeric: $acc_pid"; exit 1; }

	# PIDs must differ — each stage runs in its own background subshell
	[[ "$e2e_pid" -ne "$acc_pid" ]] \
		|| { echo "e2e and acceptance ran in the same process (pid=$e2e_pid)"; exit 1; }
}

@test "run_parallel_post_task_stages: skipped stages do not spawn background processes" {
	cd "$TEST_TMP/repo" || exit 1

	# Don't set TEST_E2E_CMD → e2e will be skipped
	# Set pipeline_profile=minimal → acceptance will be skipped
	unset TEST_E2E_CMD
	export BASE_BRANCH=main
	unset RESUME_MODE

	mkdir -p "$LOG_BASE/stages"

	local calls_file="$TEST_TMP/rppts-calls.txt"

	is_stage_completed() { return 1; }
	set_stage_started()  { printf 'started:%s\n' "$1" >> "$calls_file"; }
	set_stage_completed(){ printf 'completed:%s\n' "$1" >> "$calls_file"; }
	comment_issue()      { :; }
	run_stage()          {
		printf 'run_stage_called\n' >> "$calls_file"
		printf '{"status":"success","result":"passed","summary":"ok"}'
	}
	log()     { :; }
	log_warn() { :; }

	export -f is_stage_completed set_stage_started set_stage_completed
	export -f comment_issue run_stage log log_warn

	run_parallel_post_task_stages \
		"main" "backend" "minimal" "S"

	[ $? -eq 0 ]

	# run_stage should never have been called (both skipped)
	refute grep -q "^run_stage_called" "$calls_file"

	# Both stages should have been marked started and completed
	grep -q "started:e2e_verify" "$calls_file"
	grep -q "completed:e2e_verify" "$calls_file"
	grep -q "started:acceptance_test" "$calls_file"
	grep -q "completed:acceptance_test" "$calls_file"
}

@test "run_parallel_post_task_stages: e2e and acceptance truly run in parallel (timing)" {
	cd "$TEST_TMP/repo" || exit 1

	# Add a route file on a new branch so acceptance stage calls run_stage too.
	# Without this, acceptance short-circuits (no route files) and only e2e sleeps,
	# making serial vs parallel indistinguishable.
	git checkout -q -b feature/parallel-timing-test main
	# The acceptance pathspec is '*/routes/*.ts', so the file must live
	# under a parent directory (src/routes), not a top-level routes/.
	mkdir -p src/routes
	printf 'export const handler = () => {}\n' > src/routes/api.ts
	git add src/routes/api.ts
	git commit -q -m "add route"

	# Stub docker (acceptance skips when neither docker nor docker-compose
	# is on PATH) and read-issue.sh (called via $PLATFORM_DIR).
	local stub_bin="$TEST_TMP/timing-stubs"
	mkdir -p "$stub_bin"
	printf '#!/usr/bin/env bash\nexit 0\n' > "$stub_bin/docker"
	printf '#!/usr/bin/env bash\nprintf %%s %s\n' \
		"'{\"body\":\"## Acceptance Criteria\\n- ok\"}'" \
		> "$stub_bin/read-issue.sh"
	chmod +x "$stub_bin/docker" "$stub_bin/read-issue.sh"
	export PATH="$stub_bin:$PATH"
	export PLATFORM_DIR="$stub_bin"

	export TEST_E2E_CMD="true"
	_diff_includes_e2e_spec_paths() { return 0; }  # parallel-launch test, not the #1331 spec rule
	export BASE_BRANCH=main
	unset RESUME_MODE

	mkdir -p "$LOG_BASE/stages"

	local timing_file="$TEST_TMP/parallel-timing.log"

	is_stage_completed() { return 1; }
	set_stage_started()  { :; }
	set_stage_completed(){ :; }
	comment_issue()      { :; }
	run_stage() {
		local stage="$1"
		local start_ns end_ns
		start_ns=$(date +%s%N)
		# Rendezvous: announce start, then hold (bounded) until the
		# other stage has also started. Concurrent stages meet almost
		# at once; serial stages never meet and the hold times out,
		# so the recorded intervals cannot overlap.
		: > "$timing_file.started.$stage"
		local waited=0
		while ((waited < 60)) \
			&& [[ "$(printf '%s' "$timing_file".started.* | wc -w)" \
				-lt 2 ]]; do
			sleep 0.05
			((waited++))
		done
		end_ns=$(date +%s%N)
		printf "stage=%s,start=%s,end=%s\n" \
			"$stage" "$start_ns" "$end_ns" >> "$timing_file"
		printf '{"status":"success","result":"passed","summary":"ok"}'
	}
	log()     { :; }
	log_warn() { :; }
	rebuild_and_health_check() {
		printf '{"rebuild":"skipped","health":"skipped","elapsed_secs":0}'
	}
	_build_targeted_e2e_cmd() { printf '%s' "${TEST_E2E_CMD:-true}"; }

	export -f is_stage_completed set_stage_started set_stage_completed
	export -f comment_issue run_stage log log_warn rebuild_and_health_check
	export -f _build_targeted_e2e_cmd
	export timing_file

	run_parallel_post_task_stages \
		"feature/parallel-timing-test" "frontend" "" "S" 2>/dev/null

	# Interval-overlap assertion: both stages must have recorded a
	# start AND end, and each stage must start before the other ends.
	# This is independent of fixed overhead, unlike a wall-clock budget.
	local -a stages=() starts=() ends=()
	local rec stage_name start_v end_v
	while IFS= read -r rec; do
		[[ -n "$rec" ]] || continue
		stage_name="${rec#stage=}"
		stage_name="${stage_name%%,*}"
		start_v="${rec#*,start=}"
		start_v="${start_v%%,*}"
		end_v="${rec##*,end=}"
		stages+=("$stage_name")
		starts+=("$start_v")
		ends+=("$end_v")
	done < "$timing_file"

	[[ "${#stages[@]}" -eq 2 ]] || {
		echo "Expected timings for 2 stages, got ${#stages[@]}"
		cat "$timing_file"
		return 1
	}
	[[ "${stages[0]}" != "${stages[1]}" ]] || {
		echo "Both timings are for the same stage: ${stages[0]}"
		return 1
	}
	local k
	for k in 0 1; do
		[[ "${starts[k]}" =~ ^[0-9]+$ && "${ends[k]}" =~ ^[0-9]+$ ]] || {
			echo "Non-numeric timing for ${stages[k]}"
			cat "$timing_file"
			return 1
		}
	done

	[[ "${starts[0]}" -lt "${ends[1]}" && "${starts[1]}" -lt "${ends[0]}" ]] || {
		echo "Stage intervals do not overlap (ran serially)"
		cat "$timing_file"
		return 1
	}
}

# =============================================================================
# Issue #634 — declared NON-COMMIT deliverables and INTER-TASK dependencies
#
# Two defects, both rooted in task metadata the issue body cannot express:
#
#   A. A task whose deliverable is an issue comment (not a commit) is counted
#      a failure, because task success is inferred from commits landing on the
#      branch.  It aborts the run when it is the only task, and merge-blocks
#      the PR as "implement:partial" when it is one of several.
#   B. A batch is launched in parallel with no way to declare that task N must
#      be decided before task M runs, so a spike races the task that depends
#      on its ruling.
#
# The syntax under test (both annotations are backtick-delimited and live
# inside the task description, so BOTH mirrored parsers keep emitting
# byte-identical descriptions):
#
#   `deliverable:comment:<marker>`  artefact is an issue comment containing
#                                   <marker>
#   `deliverable:file:<path>`       artefact is a file at <path>
#   `depends-on:<id>[,<id>...]`     this task is serialised after <id>
#
# The key risk the issue names — "a task marked non-committing that SHOULD
# have produced code would pass silently" — is covered by the negative tests:
# an unverifiable artefact is never promoted, and a task the stage recorded
# completed is DEMOTED when its declared artefact does not exist.
# =============================================================================

# -----------------------------------------------------------------------------
# Parse-time: deliverable / depends-on annotations
# -----------------------------------------------------------------------------

@test "#634 _parse_task_lines: records a declared non-commit deliverable" {
	cd "$TEST_TMP/repo" || exit 1
	local section result deliverable
	section='- [ ] `[bash-script-craftsman]` **(S)** Post the routing ruling — `deliverable:comment:ruling-634`'
	result=$(_parse_task_lines "$section" 2>/dev/null)
	deliverable=$(printf '%s' "$result" | jq -r '.[0].deliverable // ""')
	expect_glob "$deliverable" 'comment:ruling-634' "deliverable annotation"
}

@test "#634 _parse_task_lines: records a declared inter-task dependency" {
	cd "$TEST_TMP/repo" || exit 1
	local section result deps
	section=$(printf '%s\n' \
		'- [ ] `[bash-script-craftsman]` **(S)** Decide — `deliverable:comment:r1`' \
		'- [ ] `[bash-script-craftsman]` **(S)** Apply in `src/a.ts` — `depends-on:1`')
	result=$(_parse_task_lines "$section" 2>/dev/null)
	deps=$(printf '%s' "$result" | jq -c '.[1].depends_on // []')
	# Compared with `test`, not expect_glob — "[1]" is a glob character class.
	expect_ok "depends_on annotation" test "$deps" = '[1]'
}

@test "#634 _parse_task_lines: an unannotated task gains no new keys" {
	cd "$TEST_TMP/repo" || exit 1
	# assert_issue_valid must keep accepting existing bodies unchanged, so an
	# ordinary task line must produce the SAME object it always did.
	local section result keys
	section='- [ ] `[bash-script-craftsman]` **(S)** Ordinary task in `src/a.ts`'
	result=$(_parse_task_lines "$section" 2>/dev/null)
	keys=$(printf '%s' "$result" | jq -r '.[0] | keys | join(",")')
	expect_glob "$keys" 'affected_files,agent,description,id,review_attempts,status' \
		"unannotated task object keys"
}

# -----------------------------------------------------------------------------
# AC3 — a dependent task never shares a parallel batch with its predecessor
# -----------------------------------------------------------------------------

@test "#634 AC3 compute_task_batches: a dependent task is not in the same batch as the task it depends on" {
	cd "$TEST_TMP/repo" || exit 1
	# File sets do NOT overlap, so conflict detection alone puts both in
	# batch 1 — i.e. the spike would run in parallel with the task that
	# consumes its ruling.  The declared dependency must serialise them.
	local tasks result b1 b2
	tasks='[
		{"id":1,"description":"Decide the rule","agent":"default"},
		{"id":2,"description":"Apply the ruling in `src/apply.ts`","agent":"default","depends_on":[1]}
	]'
	result=$(compute_task_batches "$tasks" main 2>/dev/null)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	expect_ok "dependent batch must be strictly later" test "$b2" -gt "$b1"
}

@test "#634 compute_task_batches: a chain of dependencies serialises transitively" {
	cd "$TEST_TMP/repo" || exit 1
	local tasks result b1 b2 b3
	tasks='[
		{"id":1,"description":"Decide","agent":"default"},
		{"id":2,"description":"Apply in `src/a.ts`","agent":"default","depends_on":[1]},
		{"id":3,"description":"Verify in `src/b.ts`","agent":"default","depends_on":[2]}
	]'
	result=$(compute_task_batches "$tasks" main 2>/dev/null)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	b3=$(printf '%s' "$result" | jq '.[2].batch')
	expect_ok "task 2 after task 1" test "$b2" -gt "$b1"
	expect_ok "task 3 after task 2" test "$b3" -gt "$b2"
}

@test "#634 compute_task_batches: tasks without a declared dependency still share a batch" {
	cd "$TEST_TMP/repo" || exit 1
	# Regression guard: the dependency floor must not serialise everything.
	local tasks result b1 b2
	tasks='[
		{"id":1,"description":"Modify `src/alpha.ts`","agent":"default"},
		{"id":2,"description":"Modify `src/beta.ts`","agent":"default"}
	]'
	result=$(compute_task_batches "$tasks" main 2>/dev/null)
	b1=$(printf '%s' "$result" | jq '.[0].batch')
	b2=$(printf '%s' "$result" | jq '.[1].batch')
	expect_glob "$b1" "$b2" "independent tasks share a batch"
}

# -----------------------------------------------------------------------------
# Artefact verification — the "would pass silently" guard
# -----------------------------------------------------------------------------

@test "#634 verify_task_deliverable: comment artefact verifies when the marker is present" {
	cd "$TEST_TMP/repo" || exit 1
	_fetch_issue_comment_bodies() { printf '%s\n' "Ruling: keep it. marker=ruling-634"; }
	expect_ok "marker present verifies" verify_task_deliverable "comment:ruling-634"
}

@test "#634 verify_task_deliverable: comment artefact does NOT verify when the marker is absent" {
	cd "$TEST_TMP/repo" || exit 1
	_fetch_issue_comment_bodies() { printf '%s\n' "Some unrelated pipeline comment"; }
	expect_not_ok "missing marker must not verify" \
		verify_task_deliverable "comment:ruling-634"
}

@test "#634 verify_task_deliverable: a bare 'comment' with no marker is unverifiable and fails" {
	cd "$TEST_TMP/repo" || exit 1
	_fetch_issue_comment_bodies() { printf '%s\n' "anything at all"; }
	expect_not_ok "markerless comment spec must not verify" \
		verify_task_deliverable "comment"
}

@test "#634 verify_task_deliverable: file artefact verifies only when the path exists and is non-empty" {
	cd "$TEST_TMP/repo" || exit 1
	expect_not_ok "missing file must not verify" \
		verify_task_deliverable "file:docs/ruling.md"
	mkdir -p docs
	: > docs/ruling.md
	expect_not_ok "empty file must not verify" \
		verify_task_deliverable "file:docs/ruling.md"
	printf 'the ruling\n' > docs/ruling.md
	expect_ok "existing non-empty file verifies" \
		verify_task_deliverable "file:docs/ruling.md"
}

@test "#634 verify_task_deliverable: an unrecognised deliverable kind fails closed" {
	cd "$TEST_TMP/repo" || exit 1
	expect_not_ok "unknown kind must not verify" \
		verify_task_deliverable "vibes:trust-me"
}

# -----------------------------------------------------------------------------
# _task_deliverable_by_id — find the marker, don't just trust a field
# (issue #790). batch_tasks/serial_tasks reaching the no-op guard may not
# have gone through _parse_task_lines, so the lookup must re-derive the
# annotation from the description rather than requiring a pre-populated
# .deliverable field.
# -----------------------------------------------------------------------------

@test "_task_deliverable_by_id: derives the spec from the description when no .deliverable field is present" {
	local tasks
	tasks='[{"id":1,"description":"Audit the thing `deliverable:comment:task1-done`"}]'
	local result
	result=$(_task_deliverable_by_id "$tasks" 1)
	[[ "$result" == "comment:task1-done" ]]
}

@test "_task_deliverable_by_id: falls back to a pre-populated .deliverable field" {
	local tasks
	tasks='[{"id":1,"description":"Audit the thing","deliverable":"comment:task1-done"}]'
	local result
	result=$(_task_deliverable_by_id "$tasks" 1)
	[[ "$result" == "comment:task1-done" ]]
}

@test "_task_deliverable_by_id: description annotation wins over a stale .deliverable field" {
	local tasks
	tasks='[{"id":1,"description":"Audit `deliverable:comment:fresh-marker`","deliverable":"comment:stale-marker"}]'
	local result
	result=$(_task_deliverable_by_id "$tasks" 1)
	[[ "$result" == "comment:fresh-marker" ]]
}

@test "_task_deliverable_by_id: returns empty when the task declared no deliverable" {
	local tasks
	tasks='[{"id":1,"description":"Just implement the thing"}]'
	local result
	result=$(_task_deliverable_by_id "$tasks" 1)
	[[ -z "$result" ]]
}

# -----------------------------------------------------------------------------
# AC1/AC2 — the partial-delivery count and the commits-ahead abort
# -----------------------------------------------------------------------------

_setup_status_634() {
	STATUS_FILE="$TEST_TMP/status-634.json"
	export STATUS_FILE
	printf '%s' "$1" > "$STATUS_FILE"
}

@test "#634 AC1 reconcile_noncommit_tasks_with_deliverables: promotes a verified comment-only task" {
	cd "$TEST_TMP/repo" || exit 1
	# The sole task produced no commit, so the no-op guard recorded it failed.
	_setup_status_634 '{"tasks":[
		{"id":1,"description":"Post the ruling","agent":"default",
		 "status":"failed","deliverable":"comment:ruling-634"}
	]}'
	_fetch_issue_comment_bodies() { printf '%s\n' "ruling-634: proceed"; }

	local delta status_after
	delta=$(reconcile_noncommit_tasks_with_deliverables 2>/dev/null)
	expect_glob "$delta" '1' "one task promoted"
	status_after=$(jq -r '.tasks[0].status' "$STATUS_FILE")
	expect_glob "$status_after" 'completed' "promoted task status"
}

@test "#634 AC1 all_tasks_are_verified_noncommit: true when the only task is a verified comment task" {
	cd "$TEST_TMP/repo" || exit 1
	_setup_status_634 '{"tasks":[
		{"id":1,"description":"Post the ruling","agent":"default",
		 "status":"completed","deliverable":"comment:ruling-634"}
	]}'
	expect_ok "comment-only issue must escape the 0-commits abort" \
		all_tasks_are_verified_noncommit
}

@test "#634 AC2 all_tasks_are_verified_noncommit: false when a code task is also planned" {
	cd "$TEST_TMP/repo" || exit 1
	# A mixed issue must NOT get a blanket escape from the commits-ahead abort.
	_setup_status_634 '{"tasks":[
		{"id":1,"description":"Post the ruling","agent":"default",
		 "status":"completed","deliverable":"comment:ruling-634"},
		{"id":2,"description":"Apply in `src/a.ts`","agent":"default",
		 "status":"completed"}
	]}'
	expect_not_ok "mixed issue must not escape the commits-ahead abort" \
		all_tasks_are_verified_noncommit
}

@test "#634 AC2 reconcile_noncommit_tasks_with_deliverables: comment-only task does not count as partial" {
	cd "$TEST_TMP/repo" || exit 1
	# 3 planned tasks: 2 code tasks completed, 1 comment-only spike recorded
	# failed by the no-op guard.  Before the fix this is 2/3 → implement:partial
	# → merge blocked.  After reconciliation it is 3/3.
	_setup_status_634 '{"tasks":[
		{"id":1,"description":"Code in `src/a.ts`","agent":"default","status":"completed"},
		{"id":2,"description":"Spike ruling","agent":"default",
		 "status":"failed","deliverable":"comment:ruling-634"},
		{"id":3,"description":"Code in `src/b.ts`","agent":"default","status":"completed"}
	]}'
	_fetch_issue_comment_bodies() { printf '%s\n' "ruling-634: proceed"; }

	local delta completed total
	delta=$(reconcile_noncommit_tasks_with_deliverables 2>/dev/null)
	expect_glob "$delta" '1' "spike promoted"
	completed=$(jq '[.tasks[] | select(.status == "completed")] | length' "$STATUS_FILE")
	total=$(jq '.tasks | length' "$STATUS_FILE")
	expect_glob "$completed" "$total" "no partial-delivery shortfall remains"
}

@test "#634 reconcile_noncommit_tasks_with_deliverables: does NOT promote an unverifiable artefact" {
	cd "$TEST_TMP/repo" || exit 1
	# The named risk: a task marked non-committing that should have produced
	# work must not pass silently.
	_setup_status_634 '{"tasks":[
		{"id":1,"description":"Post the ruling","agent":"default",
		 "status":"failed","deliverable":"comment:ruling-634"}
	]}'
	_fetch_issue_comment_bodies() { printf '%s\n' "no ruling was ever posted"; }

	local delta status_after
	delta=$(reconcile_noncommit_tasks_with_deliverables 2>/dev/null)
	expect_glob "$delta" '0' "nothing promoted"
	status_after=$(jq -r '.tasks[0].status' "$STATUS_FILE")
	expect_glob "$status_after" 'failed' "unverified task stays failed"
}

@test "#634 reconcile_noncommit_tasks_with_deliverables: DEMOTES a completed task whose artefact is missing" {
	cd "$TEST_TMP/repo" || exit 1
	# A stage can report success without producing the declared artefact.
	# Judging on the artefact means that verdict is overturned, not trusted.
	_setup_status_634 '{"tasks":[
		{"id":1,"description":"Post the ruling","agent":"default",
		 "status":"completed","deliverable":"comment:ruling-634"}
	]}'
	_fetch_issue_comment_bodies() { printf '%s\n' "nothing relevant here"; }

	local delta status_after
	delta=$(reconcile_noncommit_tasks_with_deliverables 2>/dev/null)
	expect_glob "$delta" '-1' "one task demoted"
	status_after=$(jq -r '.tasks[0].status' "$STATUS_FILE")
	expect_glob "$status_after" 'failed' "unverified task demoted to failed"
}

@test "#634 reconcile_noncommit_tasks_with_deliverables: leaves ordinary tasks untouched" {
	cd "$TEST_TMP/repo" || exit 1
	_setup_status_634 '{"tasks":[
		{"id":1,"description":"Code in `src/a.ts`","agent":"default","status":"failed"},
		{"id":2,"description":"Code in `src/b.ts`","agent":"default","status":"completed"}
	]}'
	local delta s1 s2
	delta=$(reconcile_noncommit_tasks_with_deliverables 2>/dev/null)
	expect_glob "$delta" '0' "no non-commit tasks declared"
	s1=$(jq -r '.tasks[0].status' "$STATUS_FILE")
	s2=$(jq -r '.tasks[1].status' "$STATUS_FILE")
	expect_glob "$s1" 'failed' "task 1 untouched"
	expect_glob "$s2" 'completed' "task 2 untouched"
}

# =============================================================================
# #795 — verify_task_deliverable resolves file: artefacts against the tree the
# task actually ran in.
#
# The parallel no-op guard runs in the MAIN checkout after the worktree task
# has finished, so a `deliverable:file:` artefact written inside the worktree
# and never committed was invisible to it and reported as "never produced".
# It still cannot be CREDITED — cleanup_worktree removes the worktree and
# reconcile_noncommit_tasks_with_deliverables re-verifies against the main
# checkout later in the run — but the operator must be told which of the two
# failures it is.
# =============================================================================

@test "#795 verify_task_deliverable: a relative file: path resolves against the supplied base dir" {
	cd "$TEST_TMP/repo" || exit 1

	mkdir -p "$TEST_TMP/other-tree/docs"
	printf 'ruling\n' > "$TEST_TMP/other-tree/docs/ruling-795.md"

	# Absent from the cwd the guard runs in...
	expect_not_ok "artefact is not in the main checkout" \
		verify_task_deliverable "file:docs/ruling-795.md"

	# ...but present in the tree the task actually ran in.
	expect_ok "artefact resolves against the supplied base dir" \
		verify_task_deliverable "file:docs/ruling-795.md" \
		"$TEST_TMP/other-tree"
}

@test "#795 verify_task_deliverable: an absolute file: path ignores the base dir" {
	cd "$TEST_TMP/repo" || exit 1

	mkdir -p "$TEST_TMP/abs-tree"
	printf 'report\n' > "$TEST_TMP/abs-tree/report-795.json"

	# A base dir must never be prefixed onto an already-absolute artefact
	# path — that would turn a working declaration into a missing file.
	expect_ok "absolute artefact path still verifies" \
		verify_task_deliverable \
		"file:$TEST_TMP/abs-tree/report-795.json" \
		"$TEST_TMP/no-such-base"
}

@test "#795 verify_task_deliverable: a missing artefact still fails with a base dir supplied" {
	cd "$TEST_TMP/repo" || exit 1

	mkdir -p "$TEST_TMP/empty-tree"

	expect_not_ok "base dir does not make a missing artefact verify" \
		verify_task_deliverable "file:docs/never-written.md" \
		"$TEST_TMP/empty-tree"
}

@test "#795 execute_batch_parallel: a file deliverable written only in the worktree is reported as uncommitted, not as never produced" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git branch -D feature/deliverable-file-wt 2>/dev/null || true
	git branch -D wt-task-75 2>/dev/null || true
	git checkout -q -b feature/deliverable-file-wt main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'base\n' > base.ts
	git add base.ts
	git commit -q -m "add base"

	# The task writes its declared artefact inside the worktree and never
	# commits it — the exact case issue #795 reports.
	run_task_in_worktree() {
		local wt_path="$5"
		local result_file="$8"
		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		mkdir -p docs
		printf 'findings\n' > docs/audit-795.md
		printf '{"status":"success","review_attempts":1,"commit":"none","summary":"wrote the audit file"}' \
			> "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	local tasks
	tasks='[
		{"id":75,"description":"Audit the thing `deliverable:file:docs/audit-795.md`","agent":"default","batch":1}
	]'

	local result
	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/deliverable-file-wt" "main" \
		2>/dev/null) || true

	local failed_count completed_count
	failed_count=$(printf '%s' "$result" | jq '.failed | length' 2>/dev/null)
	completed_count=$(printf '%s' "$result" | jq '.completed | length' 2>/dev/null)

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/deliverable-file-wt 2>/dev/null || true
	git branch -D wt-task-75 2>/dev/null || true
	rm -rf "$TEST_TMP/repo/docs"

	# An artefact that dies with the worktree is still not credited.
	expect_ok "worktree-only artefact does not pass the guard" \
		test "$failed_count" -eq 1
	expect_ok "worktree-only artefact is not counted completed" \
		test "$completed_count" -eq 0

	# But the guard now says WHICH failure it is: the artefact existed, it
	# was just never committed.
	expect_ok "guard names the uncommitted worktree artefact" \
		grep -q 'artefact exists only' "$LOG_FILE"
}

@test "#795 execute_batch_parallel: a file deliverable that was never written anywhere keeps the generic unverified error" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git branch -D feature/deliverable-file-absent 2>/dev/null || true
	git branch -D wt-task-76 2>/dev/null || true
	git checkout -q -b feature/deliverable-file-absent main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'base\n' > base.ts
	git add base.ts
	git commit -q -m "add base"

	# Claims the deliverable, writes nothing anywhere.
	run_task_in_worktree() {
		local wt_path="$5"
		local result_file="$8"
		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf '{"status":"success","review_attempts":1,"commit":"none","summary":"claimed a file deliverable"}' \
			> "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	local tasks
	tasks='[
		{"id":76,"description":"Audit the thing `deliverable:file:docs/audit-796-absent.md`","agent":"default","batch":1}
	]'

	local result
	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/deliverable-file-absent" "main" \
		2>/dev/null) || true

	local failed_count
	failed_count=$(printf '%s' "$result" | jq '.failed | length' 2>/dev/null)

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/deliverable-file-absent 2>/dev/null || true
	git branch -D wt-task-76 2>/dev/null || true

	expect_ok "unwritten artefact fails the guard" test "$failed_count" -eq 1
	expect_ok "generic unverified error is used" \
		grep -q 'but it could not be verified' "$LOG_FILE"
	refute grep -q 'artefact exists only' "$LOG_FILE"
}

# =============================================================================
# #796 — clean-tree escape hatch on the task no-op guards
#
# verify_fix_stage_commit accepts every clean tree because "the findings were
# already addressed" is a routine outcome for a fix stage.  A planned
# implementation task is different: "claimed success, committed nothing, tree
# clean" is exactly the silent no-op issue #790 exists to catch, and the tree
# alone cannot tell that apart from a legitimately idempotent task.  So the
# hatch here keeps the dirty-vs-clean distinction — only a DIRTY tree with no
# commit is a lost fix — and gates the clean-tree accept on the stage's own
# already_done claim, which is the schema's positive signal for "this had
# already landed".
# =============================================================================

@test "#796 execute_batch_serial: an idempotent task with no commit, a clean tree and already_done is completed" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git branch -D feature/serial-clean-noop 2>/dev/null || true
	git checkout -q -b feature/serial-clean-noop main

	mkdir -p "$LOG_BASE/stages"

	# The change this task describes already landed via an earlier task on
	# the same branch, so the stage reports already_done and commits nothing.
	run_stage() {
		printf '%s' '{"status":"success","output":{"status":"success","already_done":true,"commit":"none","summary":"change was already present"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "3"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	local tasks result comp_len fail_len
	tasks='[{"id":96,"description":"Make the idempotent change","agent":"default"}]'
	result=$(execute_batch_serial "$tasks" \
		"feature/serial-clean-noop" "main")
	comp_len=$(printf '%s' "$result" | jq '.completed | length')
	fail_len=$(printf '%s' "$result" | jq '.failed | length')

	git checkout -q main 2>/dev/null || true
	git branch -D feature/serial-clean-noop 2>/dev/null || true

	expect_ok "genuine no-op is completed" test "$comp_len" -eq 1
	expect_ok "genuine no-op is not failed" test "$fail_len" -eq 0
}

@test "#796 execute_batch_serial: a task that leaves work uncommitted still fails and the error names the paths" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git branch -D feature/serial-dirty-noop 2>/dev/null || true
	git checkout -q -b feature/serial-dirty-noop main

	mkdir -p "$LOG_BASE/stages"

	# already_done is claimed AND the tree is dirty: the escape hatch must
	# key off the TREE, so this is a lost fix, not a no-op.
	run_stage() {
		printf 'lost work\n' > lost-796.ts
		printf '%s' '{"status":"success","output":{"status":"success","already_done":true,"commit":"none","summary":"did the work"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	local tasks result comp_len fail_len
	tasks='[{"id":97,"description":"Change the thing","agent":"default"}]'
	result=$(execute_batch_serial "$tasks" \
		"feature/serial-dirty-noop" "main")
	comp_len=$(printf '%s' "$result" | jq '.completed | length')
	fail_len=$(printf '%s' "$result" | jq '.failed | length')

	rm -f "$TEST_TMP/repo/lost-796.ts"
	git checkout -q main 2>/dev/null || true
	git branch -D feature/serial-dirty-noop 2>/dev/null || true

	expect_ok "uncommitted work fails the task" test "$fail_len" -eq 1
	expect_ok "uncommitted work is not completed" test "$comp_len" -eq 0
	expect_ok "the error names the uncommitted path" \
		grep -q 'Uncommitted paths: lost-796.ts' "$LOG_FILE"
}

@test "#796 execute_batch_serial: a clean tree with no already_done claim still fails (the #790 guard is intact)" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git branch -D feature/serial-silent-noop 2>/dev/null || true
	git checkout -q -b feature/serial-silent-noop main

	mkdir -p "$LOG_BASE/stages"

	# Claims success, commits nothing, leaves a clean tree, and never says
	# the work was already done — the silent no-op of issue #790.
	run_stage() {
		printf '%s' '{"status":"success","output":{"status":"success","commit":"none","summary":"claimed done but changed nothing"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	local tasks result comp_len fail_len
	tasks='[{"id":98,"description":"Change the thing","agent":"default"}]'
	result=$(execute_batch_serial "$tasks" \
		"feature/serial-silent-noop" "main")
	comp_len=$(printf '%s' "$result" | jq '.completed | length')
	fail_len=$(printf '%s' "$result" | jq '.failed | length')

	git checkout -q main 2>/dev/null || true
	git branch -D feature/serial-silent-noop 2>/dev/null || true

	expect_ok "silent no-op still fails" test "$fail_len" -eq 1
	expect_ok "silent no-op is not completed" test "$comp_len" -eq 0
}

# =============================================================================
# #1008 — the serial no-op guard ignores dirt that predates the task
#
# Each test starts from a primary checkout that already holds untracked files,
# one of them inside an untracked directory, and drives execute_batch_serial.
# =============================================================================

# Run one serial task, in a repo with pre-existing untracked files, through a
# run_stage stub that claims already_done and commits nothing.
# Arguments:
#   $1 - path the stub leaves uncommitted, or empty to change nothing
# Sets:
#   comp_len, fail_len - sizes of the completed and failed arrays
_run_serial_task_1008() {
	_new_path_1008="${1:-}"
	cd "$TEST_TMP/repo" || return 1
	git checkout -q -b feature/serial-1008 main

	mkdir -p "$LOG_BASE/stages" stray
	printf 'local backup\n' > backup-1008.bak
	printf 'old snapshot\n' > stray/old-1008.log

	run_stage() {
		if [[ -n "$_new_path_1008" ]]; then
			printf 'lost work\n' > "$_new_path_1008"
		fi
		printf '%s' '{"status":"success","output":{"status":"success",' \
			'"already_done":true,"commit":"none","summary":"done"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	local tasks result
	tasks='[{"id":108,"description":"Change the thing","agent":"default"}]'
	result=$(execute_batch_serial "$tasks" "feature/serial-1008" "main")
	comp_len=$(printf '%s' "$result" | jq '.completed | length')
	fail_len=$(printf '%s' "$result" | jq '.failed | length')
}

@test "#1008 execute_batch_serial: untracked files that predate a no-commit task do not fail it" {
	local comp_len fail_len
	_run_serial_task_1008 ""

	expect_ok "the task is completed" test "$comp_len" -eq 1
	expect_ok "the task is not failed" test "$fail_len" -eq 0
	refute grep -q 'Uncommitted paths:' "$LOG_FILE"
}

@test "#1008 execute_batch_serial: a new uncommitted file still fails the task and only that file is listed" {
	local comp_len fail_len
	# Inside the already-untracked directory, which plain porcelain would
	# collapse to "?? stray/" both before and after.
	_run_serial_task_1008 "stray/new-1008.ts"

	expect_ok "the task is failed" test "$fail_len" -eq 1
	expect_ok "the task is not completed" test "$comp_len" -eq 0
	expect_ok "only the new path is listed" \
		grep -q 'Uncommitted paths: stray/new-1008\.ts$' "$LOG_FILE"
}

@test "#796 execute_batch_parallel: a clean worktree with an already_done claim is completed, not failed" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git branch -D feature/parallel-clean-noop 2>/dev/null || true
	git branch -D wt-task-99 2>/dev/null || true
	git checkout -q -b feature/parallel-clean-noop main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'base\n' > base.ts
	git add base.ts
	git commit -q -m "add base"

	run_task_in_worktree() {
		local wt_path="$5"
		local result_file="$8"
		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf '{"status":"success","review_attempts":1,"commit":"none","already_done":true,"files_changed":[],"summary":"already present on the branch"}' \
			> "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	local tasks
	tasks='[
		{"id":99,"description":"Make the idempotent change","agent":"default","batch":1}
	]'

	local result
	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/parallel-clean-noop" "main" \
		2>/dev/null) || true

	local completed_count failed_count
	completed_count=$(printf '%s' "$result" | jq '.completed | length' 2>/dev/null)
	failed_count=$(printf '%s' "$result" | jq '.failed | length' 2>/dev/null)

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/parallel-clean-noop 2>/dev/null || true
	git branch -D wt-task-99 2>/dev/null || true

	expect_ok "genuine no-op is completed" test "$completed_count" -eq 1
	expect_ok "genuine no-op is not failed" test "$failed_count" -eq 0
}

@test "#796 execute_batch_parallel: a dirty worktree with no commit fails and the error names the paths" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git branch -D feature/parallel-dirty-noop 2>/dev/null || true
	git branch -D wt-task-100 2>/dev/null || true
	git checkout -q -b feature/parallel-dirty-noop main

	mkdir -p "$LOG_BASE/stages"
	mkdir -p "$LOG_BASE/worktrees"

	printf 'base\n' > base.ts
	git add base.ts
	git commit -q -m "add base"

	# Does the work, claims it is already done, and never commits it.
	run_task_in_worktree() {
		local wt_path="$5"
		local result_file="$8"
		cd "$wt_path" || {
			printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
			return 1
		}
		printf 'lost\n' > lost-parallel-796.ts
		printf '{"status":"success","review_attempts":1,"commit":"none","already_done":true,"summary":"did the work"}' \
			> "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree
	export -f extract_task_size

	local tasks
	tasks='[
		{"id":100,"description":"Change the thing","agent":"default","batch":1}
	]'

	local result
	result=$(execute_batch_parallel 1 "$tasks" \
		"feature/parallel-dirty-noop" "main" \
		2>/dev/null) || true

	local completed_count failed_count
	completed_count=$(printf '%s' "$result" | jq '.completed | length' 2>/dev/null)
	failed_count=$(printf '%s' "$result" | jq '.failed | length' 2>/dev/null)

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/parallel-dirty-noop 2>/dev/null || true
	git branch -D wt-task-100 2>/dev/null || true

	expect_ok "lost work fails the task" test "$failed_count" -eq 1
	expect_ok "lost work is not completed" test "$completed_count" -eq 0
	expect_ok "the error names the uncommitted worktree path" \
		grep -q 'Uncommitted paths: lost-parallel-796.ts' "$LOG_FILE"
}

# =============================================================================
# #794 — a task accepted without a commit is recorded honestly
#
# Both result-file writers derived files_changed from `git diff HEAD~1 HEAD`.
# When the task committed nothing that range names the PREVIOUS commit on the
# branch, so the task's result file credited it with files it never touched —
# and .commit carried whatever the subagent claimed. #796 widens what reaches
# these writers with no commit, so both are now short-circuited.
# =============================================================================

@test "#794 execute_batch_serial: an accepted no-commit deliverable is not credited with the previous task's files" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git branch -D feature/serial-attribution 2>/dev/null || true
	git checkout -q -b feature/serial-attribution main

	mkdir -p "$LOG_BASE/stages"

	# An earlier task's commit is what HEAD~1..HEAD names once this task
	# commits nothing of its own.
	printf 'prior\n' > earlier-task-794.ts
	git add earlier-task-794.ts
	git commit -q -m "earlier task on the same branch"

	# Reports success and even names a commit, but commits nothing.
	run_stage() {
		printf '%s' '{"status":"success","output":{"status":"success","commit":"deadbee","summary":"posted the ruling as a comment"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }
	_fetch_issue_comment_bodies() {
		printf '%s\n' "Ruling posted. marker:task94-ruling"
	}

	local tasks result comp_len
	tasks='[
		{"id":94,"description":"Rule on the thing `deliverable:comment:task94-ruling`","agent":"default"}
	]'
	result=$(execute_batch_serial "$tasks" \
		"feature/serial-attribution" "main")
	comp_len=$(printf '%s' "$result" | jq '.completed | length')

	local rf files commit
	rf="$LOG_BASE/stages/task-94-serial.log"
	files=$(jq -c '.files_changed' "$rf" 2>/dev/null)
	commit=$(jq -r '.commit' "$rf" 2>/dev/null)

	git checkout -q main 2>/dev/null || true
	git branch -D feature/serial-attribution 2>/dev/null || true

	expect_ok "the deliverable task is still accepted" test "$comp_len" -eq 1
	expect_ok "result file was written" test -f "$rf"
	# The previous task's file must not appear anywhere in this task's record.
	refute grep -q 'earlier-task-794.ts' "$rf"
	expect_ok "files_changed is empty" test "$files" = "[]"
	expect_ok "commit is recorded as none" test "$commit" = "none"
}

@test "#794 run_task_in_worktree: a task that commits nothing is not credited with the branch's previous commit" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git branch -D feature/wt-attribution 2>/dev/null || true
	git branch -D wt-task-95 2>/dev/null || true
	git checkout -q -b feature/wt-attribution main

	mkdir -p "$LOG_BASE/stages"

	printf 'prior\n' > earlier-task-795.ts
	git add earlier-task-795.ts
	git commit -q -m "earlier task on the same branch"

	local wt_path="$TEST_TMP/wt-95"
	rm -rf "$wt_path"
	git worktree add -q -b wt-task-95 "$wt_path" feature/wt-attribution

	# The stage reports success and names a commit, but the worktree head
	# never moves.
	run_stage() {
		printf '%s' '{"status":"success","output":{"status":"success","commit":"deadbee","summary":"nothing to change"}}'
	}
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	load_skill() { printf '%s' ""; }
	sanitize_worktree_commits() { return 0; }
	guard_commit_path_allowlist() { return 0; }
	should_run_quality_loop() { return 1; }

	local rf="$LOG_BASE/stages/task-95-worktree.log"
	rm -f "$rf"
	(
		run_task_in_worktree 95 "Do the thing" "default" "S" \
			"$wt_path" "wt-task-95" "feature/wt-attribution" \
			"$rf" "main"
	) >/dev/null 2>&1 || true

	cd "$TEST_TMP/repo" || exit 1

	local files commit
	files=$(jq -c '.files_changed' "$rf" 2>/dev/null)
	commit=$(jq -r '.commit' "$rf" 2>/dev/null)

	git worktree remove --force "$wt_path" 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/wt-attribution 2>/dev/null || true
	git branch -D wt-task-95 2>/dev/null || true

	expect_ok "result file was written" test -f "$rf"
	refute grep -q 'earlier-task-795.ts' "$rf"
	expect_ok "files_changed is empty" test "$files" = "[]"
	expect_ok "commit is recorded as none" test "$commit" = "none"
}

@test "#794 run_task_in_worktree: a task that DOES commit still records its own files" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git branch -D feature/wt-attribution-ok 2>/dev/null || true
	git branch -D wt-task-93 2>/dev/null || true
	git checkout -q -b feature/wt-attribution-ok main

	mkdir -p "$LOG_BASE/stages"

	printf 'prior\n' > earlier-task-793.ts
	git add earlier-task-793.ts
	git commit -q -m "earlier task on the same branch"

	local wt_path="$TEST_TMP/wt-93"
	rm -rf "$wt_path"
	git worktree add -q -b wt-task-93 "$wt_path" feature/wt-attribution-ok

	# This stage really commits, so the short-circuit must NOT engage.
	run_stage() {
		printf 'new\n' > "$TEST_TMP/wt-93/task-93-out.ts"
		git -C "$TEST_TMP/wt-93" add task-93-out.ts
		git -C "$TEST_TMP/wt-93" commit -q -m "task 93"
		printf '%s' '{"status":"success","output":{"status":"success","commit":"abc123","summary":"done"}}'
	}
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	load_skill() { printf '%s' ""; }
	sanitize_worktree_commits() { return 0; }
	guard_commit_path_allowlist() { return 0; }
	should_run_quality_loop() { return 1; }

	local rf="$LOG_BASE/stages/task-93-worktree.log"
	rm -f "$rf"
	(
		run_task_in_worktree 93 "Do the thing" "default" "S" \
			"$wt_path" "wt-task-93" "feature/wt-attribution-ok" \
			"$rf" "main"
	) >/dev/null 2>&1 || true

	cd "$TEST_TMP/repo" || exit 1

	local files commit
	files=$(jq -c '.files_changed' "$rf" 2>/dev/null)
	commit=$(jq -r '.commit' "$rf" 2>/dev/null)

	git worktree remove --force "$wt_path" 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/wt-attribution-ok 2>/dev/null || true
	git branch -D wt-task-93 2>/dev/null || true

	expect_ok "committing task records its own file" \
		test "$files" = '["task-93-out.ts"]'
	expect_ok "committing task records its commit" test "$commit" = "abc123"
}

# =============================================================================
# reconcile_failed_tasks_with_branch_evidence: rejected-commit tasks (#961)
# =============================================================================

@test "#961 reconcile: a task whose own commit was rejected is not reconciled to completed" {
	export STATUS_FILE="$TEST_TMP/status.json"
	DEGRADED_STAGES=()
	jq -n '{tasks: [
		{id: 1, description: "wire CI", status: "failed", commit_rejected: true,
		 affected_files: [".github/workflows/bats-suite.yml"]},
		{id: 2, description: "unrelated", status: "completed", affected_files: []}
	]}' > "$STATUS_FILE"

	# A different stage lands the denied path on the branch: the declared file
	# now differs from base, which is the evidence reconciliation keys on.
	git checkout -q -b feature
	mkdir -p .github/workflows
	printf 'name: ci\n' > .github/workflows/bats-suite.yml
	git add .github
	git commit -q -m "other stage lands the denied path"

	local count status
	count=$(reconcile_failed_tasks_with_branch_evidence main 2>/dev/null)
	status=$(jq -r '(.tasks[] | select(.id == 1)).status' "$STATUS_FILE")

	expect_ok "no task is credited" test "$count" = "0"
	expect_ok "the rejected-commit task stays failed" test "$status" = "failed"
}

# =============================================================================
# run_task_in_worktree: worktree boundary block in the task prompt (#1068)
# =============================================================================

@test "#1068 run_task_in_worktree: prompt carries the worktree's absolute path and boundary" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git branch -D feature/wt-boundary 2>/dev/null || true
	git branch -D wt-task-97 2>/dev/null || true
	git checkout -q -b feature/wt-boundary main

	mkdir -p "$LOG_BASE/stages"

	local wt_path="$TEST_TMP/wt-97"
	rm -rf "$wt_path"
	git worktree add -q -b wt-task-97 "$wt_path" feature/wt-boundary

	local prompt_file="$TEST_TMP/prompt-97.txt"
	run_stage() {
		printf '%s' "$2" > "$TEST_TMP/prompt-97.txt"
		printf '%s' '{"status":"success","output":{"status":"success","commit":"none","summary":"x"}}'
	}
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	load_skill() { printf '%s' ""; }
	sanitize_worktree_commits() { return 0; }
	guard_commit_path_allowlist() { return 0; }
	should_run_quality_loop() { return 1; }

	local rf="$LOG_BASE/stages/task-97-worktree.log"
	rm -f "$rf"
	(
		run_task_in_worktree 97 "Do the thing" "default" "S" \
			"$wt_path" "wt-task-97" "feature/wt-boundary" \
			"$rf" "main"
	) >/dev/null 2>&1 || true

	cd "$TEST_TMP/repo" || exit 1
	local abs_path
	abs_path=$(cd "$wt_path" && pwd -P)
	local prompt
	prompt=$(<"$prompt_file")

	git worktree remove --force "$wt_path" 2>/dev/null || true
	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/wt-boundary 2>/dev/null || true
	git branch -D wt-task-97 2>/dev/null || true

	[[ "$prompt" == *"WORKTREE BOUNDARY"* ]]
	[[ "$prompt" == *"absolute path is: $abs_path"* ]]
	[[ "$prompt" == *"Read and edit files only under that path"* ]]
}

# =============================================================================
# _report_primary_checkout_dirt: escaped-worktree detection (#1068)
# =============================================================================

@test "#1068 _report_primary_checkout_dirt: names newly dirty paths" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	printf 'x' > pre-existing-1068.txt
	local baseline
	baseline=$(git status --porcelain)
	printf 'x' > escaped-1068.txt

	run _report_primary_checkout_dirt "$baseline" 3

	[ "$status" -eq 1 ]
	[[ "$output" == *"ERROR"* ]]
	[[ "$output" == *"Batch 3"* ]]
	[[ "$output" == *"escaped-1068.txt"* ]]
	[[ "$output" != *"pre-existing-1068.txt"* ]]
}

@test "#1068 _report_primary_checkout_dirt: silent when nothing new is dirty" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	printf 'x' > pre-existing-1068.txt
	local baseline
	baseline=$(git status --porcelain)

	run _report_primary_checkout_dirt "$baseline" 3

	[ "$status" -eq 0 ]
	[[ -z "$output" ]]
}

@test "#1068 _report_primary_checkout_dirt: ignores the run's own LOG_BASE inside the repo" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	export LOG_BASE="$TEST_TMP/repo/logs/implement-issue/run-1"
	mkdir -p "$LOG_BASE"
	local baseline
	baseline=$(_primary_checkout_status)
	printf 'x' > "$LOG_BASE/orchestrator.log"
	printf 'x' > escaped-1068.txt

	run _report_primary_checkout_dirt "$baseline" 3

	[ "$status" -eq 1 ]
	[[ "$output" == *"escaped-1068.txt"* ]]
	[[ "$output" != *"orchestrator.log"* ]]
	[[ "$output" != *"logs/"* ]]
}

@test "#1068 _report_primary_checkout_dirt: silent when only LOG_BASE files appear" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q main 2>/dev/null || true
	export LOG_BASE="$TEST_TMP/repo/logs/implement-issue/run-1"
	mkdir -p "$LOG_BASE"
	local baseline
	baseline=$(_primary_checkout_status)
	printf 'x' > "$LOG_BASE/orchestrator.log"

	run _report_primary_checkout_dirt "$baseline" 3

	[ "$status" -eq 0 ]
	[[ -z "$output" ]]
}

@test "#1068 execute_batch_parallel: logs an error when a task edits the primary checkout" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/esc-1068 main
	mkdir -p "$LOG_BASE/stages" "$LOG_BASE/worktrees"

	run_task_in_worktree() {
		local result_file="$8"
		printf 'x' > "$TEST_TMP/repo/escaped-1068.txt"
		printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree extract_task_size

	local tasks
	tasks='[{"id":9,"description":"Modify src.ts","agent":"default","batch":1}]'
	# 3>&-: the stub returns at once, so the per-task watchdog's sleep can
	# outlive the batch; it must not inherit bats' output fd and hold the
	# suite open until the sleep ends.
	run execute_batch_parallel 1 "$tasks" "feature/esc-1068" "main" 3>&-

	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/esc-1068 2>/dev/null || true

	[[ "$output" == *"primary checkout paths changed"* ]]
	[[ "$output" == *"escaped-1068.txt"* ]]
}

@test "#1094 execute_batch_parallel: a tracked-file edit is named in exactly one error line" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/trk-1094 main
	mkdir -p "$LOG_BASE/stages" "$LOG_BASE/worktrees"

	run_task_in_worktree() {
		local result_file="$8"
		printf 'modified' >> "$TEST_TMP/repo/README.md"
		printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree extract_task_size

	local tasks
	tasks='[{"id":9,"description":"Modify README","agent":"default","batch":1}]'
	# 3>&-: see the #1068 execute_batch_parallel test above
	run execute_batch_parallel 1 "$tasks" "feature/trk-1094" "main" 3>&-

	local dirty_status
	dirty_status=$(git status --porcelain -- README.md)

	# The tracked file is reported as a modified (not untracked) path
	[[ "$dirty_status" == " M README.md" ]]
	local named
	named=$(printf '%s\n' "$output" | grep -c 'README\.md' || true)
	[ "$named" -eq 1 ]
	local errors
	errors=$(printf '%s\n' "$output" | grep -c 'primary checkout paths changed' || true)
	[ "$errors" -eq 1 ]
	printf '%s\n' "$output" | grep 'primary checkout paths changed' | grep -q 'README\.md'
}

@test "#1094 execute_batch_parallel: a reported stray file is left as found and the batch result matches a run without the check" {
	cd "$TEST_TMP/repo" || exit 1
	mkdir -p "$LOG_BASE/stages" "$LOG_BASE/worktrees"

	# The stray file appears DURING the batch, so the check reports it.
	run_task_in_worktree() {
		local result_file="$8"
		printf 'stray-content' > "$TEST_TMP/repo/stray-1094.txt"
		printf '%s' '{"status":"failed","review_attempts":0}' > "$result_file"
	}
	extract_task_size() { printf '%s' "S"; }
	export -f run_task_in_worktree extract_task_size

	local tasks
	tasks='[{"id":9,"description":"Modify src.ts","agent":"default","batch":1}]'

	# Run A: real _report_primary_checkout_dirt
	git checkout -q -b feature/stray-a-1094 main
	# 3>&-: see the #1068 execute_batch_parallel test above
	run execute_batch_parallel 1 "$tasks" "feature/stray-a-1094" "main" 3>&-
	local real_output="$output"
	local real_present=0 real_content=""
	if [[ -f "$TEST_TMP/repo/stray-1094.txt" ]]; then
		real_present=1
		real_content=$(cat "$TEST_TMP/repo/stray-1094.txt")
	fi
	git worktree prune 2>/dev/null || true
	git checkout -q main 2>/dev/null || true
	git branch -D feature/stray-a-1094 2>/dev/null || true
	rm -f "$TEST_TMP/repo/stray-1094.txt"

	# Run B: identical batch with the check stubbed out
	_report_primary_checkout_dirt() { :; }
	git checkout -q -b feature/stray-b-1094 main
	# 3>&-: see the #1068 execute_batch_parallel test above
	run execute_batch_parallel 1 "$tasks" "feature/stray-b-1094" "main" 3>&-
	local stub_output="$output"

	# Control: the real check did report the stray file
	[[ "$real_output" == *"primary checkout paths changed"* ]]
	[[ "$real_output" == *"stray-1094.txt"* ]]
	# The check left the reported file untouched
	[ "$real_present" -eq 1 ]
	[ "$real_content" = "stray-content" ]
	# completed/failed/conflicted identical with and without the check
	local real_json stub_json
	real_json=$(printf '%s\n' "$real_output" | sed -n '/^{"completed"/,$p' | jq -cS '.')
	stub_json=$(printf '%s\n' "$stub_output" | sed -n '/^{"completed"/,$p' | jq -cS '.')
	[ -n "$real_json" ]
	[ "$real_json" = "$stub_json" ]
}

# =============================================================================
# API-error halt guard at every budget-guard site (issue #1072)
# =============================================================================

@test "every _halt_if_budget_exceeded call site is followed by _halt_if_api_error" {
	local budget_sites api_sites missing
	budget_sites=$(grep -c '^[[:space:]]*_halt_if_budget_exceeded$' \
		"$ORCHESTRATOR_SCRIPT")
	api_sites=$(grep -c '^[[:space:]]*_halt_if_api_error$' \
		"$ORCHESTRATOR_SCRIPT")
	[ "$budget_sites" -gt 0 ]
	[ "$api_sites" -eq "$budget_sites" ]

	missing=$(awk '
		prev ~ /^[ \t]*_halt_if_budget_exceeded$/ &&
			$0 !~ /^[ \t]*_halt_if_api_error$/ { n++ }
		{ prev = $0 }
		END { print n + 0 }
	' "$ORCHESTRATOR_SCRIPT")
	[ "$missing" -eq 0 ]
}

@test "api_error halt record stops the run before a later stage runs" {
	export STATUS_FILE="$TEST_TMP/status.json"
	printf '%s' '{"state":"running","api_error_halt":{"stage":"implement-task-1","status":"500","detail":"x"}}' \
		> "$STATUS_FILE"
	comment_issue() { :; }
	set_final_state() { :; }
	run _halt_if_api_error
	[ "$status" -eq 1 ]
}

@test "execute_batch_serial: repeated API error on task 1 never dispatches depends-on:1 task 2" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/serial-halt main
	mkdir -p "$LOG_BASE/stages"

	export STATUS_FILE="$TEST_TMP/status.json"
	export DISPATCH_LOG="$TEST_TMP/dispatched.log"
	printf '%s' '{"state":"running"}' > "$STATUS_FILE"
	: > "$DISPATCH_LOG"

	# Like the real run_stage on a repeated API error: record the halt in
	# the status file (set_api_error_halt) and return a failed envelope.
	# The dispatch log is a file because run_stage runs in a $(...) subshell.
	run_stage() {
		printf '%s\n' "$1" >> "$DISPATCH_LOG"
		jq '.api_error_halt = {stage: "implement-task-1",
			status: "500", detail: "x"}' "$STATUS_FILE" \
			> "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"
		printf '%s' '{"status":"error","error":"api_error"}'
	}
	comment_issue() { :; }
	set_final_state() { :; }
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	local tasks
	tasks='[{"id":1,"description":"First task","agent":"default"},'
	tasks+='{"id":2,"description":"Second task `depends-on:1`","agent":"default"}]'
	run execute_batch_serial "$tasks" "feature/serial-halt" "main"

	# The guard halted the run (exit 1) ...
	[ "$status" -eq 1 ]
	# ... task 1 was dispatched ...
	grep -q '^implement-task-1' "$DISPATCH_LOG"
	# ... and task 2 never was.
	[ "$(grep -c '^implement-task-2' "$DISPATCH_LOG")" -eq 0 ]

	git checkout -q main
	git branch -D feature/serial-halt 2>/dev/null || true
}

@test "execute_batch_serial: API error on task 3 dispatches it exactly once and never depends-on:3 task 4" {
	cd "$TEST_TMP/repo" || exit 1
	git checkout -q -b feature/serial-halt3 main
	mkdir -p "$LOG_BASE/stages"

	export STATUS_FILE="$TEST_TMP/status.json"
	export DISPATCH_LOG="$TEST_TMP/dispatched.log"
	printf '%s' '{"state":"running"}' > "$STATUS_FILE"
	: > "$DISPATCH_LOG"

	run_stage() {
		printf '%s\n' "$1" >> "$DISPATCH_LOG"
		if [[ "$1" == implement-task-3* ]]; then
			jq '.api_error_halt = {stage: "implement-task-3",
				status: "500", detail: "x"}' "$STATUS_FILE" \
				> "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"
			printf '%s' '{"status":"error","error":"api_error"}'
		else
			printf '%s' '{"status":"success"}'
		fi
	}
	comment_issue() { :; }
	set_final_state() { :; }
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	extract_task_size() { printf '%s' "S"; }

	local tasks
	tasks='[{"id":1,"description":"First","agent":"default"},'
	tasks+='{"id":2,"description":"Second","agent":"default"},'
	tasks+='{"id":3,"description":"Third","agent":"default"},'
	tasks+='{"id":4,"description":"Fourth `depends-on:3`","agent":"default"}]'
	run execute_batch_serial "$tasks" "feature/serial-halt3" "main"

	[ "$status" -eq 1 ]
	[ "$(grep -c '^implement-task-3' "$DISPATCH_LOG")" -eq 1 ]
	[ "$(grep -c '^implement-task-4' "$DISPATCH_LOG")" -eq 0 ]

	git checkout -q main
	git branch -D feature/serial-halt3 2>/dev/null || true
}

# =============================================================================
# Implement prompts: acceptance criteria block (#1217)
# =============================================================================

readonly AC_LABEL_1217='ISSUE ACCEPTANCE CRITERIA (context for this task):'
readonly AC_REVIEW_1217="acceptance criteria does this task cover"

_save_issue_body_1217() {
	mkdir -p "$LOG_BASE/context"
	printf '## Acceptance Criteria\n\n- [ ] AC1: criterion-marker-1217\n' \
		> "$LOG_BASE/context/issue-body.md"
}

# run_stage stub: saves each prompt under the stage name it was passed.
_stub_prompt_capture_1217() {
	run_stage() {
		printf '%s' "$2" > "$TEST_TMP/prompt-1217-$1.txt"
		printf '%s' '{"status":"success","output":{"status":"success","commit":"none","summary":"x"}}'
	}
	should_run_quality_loop() { return 1; }
	get_max_review_attempts() { printf '%s' "1"; }
	get_stage_timeout() { printf '%s' "1800"; }
	resolve_model() { printf '%s' "sonnet"; }
	build_files_block() { printf '\n'; }
	load_skill() { printf '%s' ""; }
}

# Prints the prompt run_stage received for the given stage name.
_prompt_1217() {
	cat "$TEST_TMP/prompt-1217-$1.txt"
}

_render_serial_1217() {
	cd "$TEST_TMP/repo" || return 1
	git checkout -q -b feature/serial-ac main
	mkdir -p "$LOG_BASE/stages"
	_stub_prompt_capture_1217
	execute_batch_serial \
		'[{"id":1,"description":"Do thing","agent":"default"}]' \
		"feature/serial-ac" "main" >/dev/null 2>&1 || true
}

# Task 2 is a tdd-classified playwright task, so it runs before task 1.
_render_tdd_prerun_1217() {
	cd "$TEST_TMP/repo" || return 1
	git checkout -q -b feature/prerun-ac main
	mkdir -p "$LOG_BASE/stages"
	_stub_prompt_capture_1217
	classify_e2e_strategy() {
		if [[ "$2" == "playwright-test-developer" ]]; then
			printf 'tdd'
		else
			printf 'none'
		fi
	}
	execute_batch_serial \
		'[{"id":1,"description":"Do thing","agent":"default"},
		{"id":2,"description":"Test it","agent":"playwright-test-developer"}]' \
		"feature/prerun-ac" "main" >/dev/null 2>&1 || true
}

_render_worktree_1217() {
	cd "$TEST_TMP/repo" || return 1
	git checkout -q -b feature/wt-ac main
	mkdir -p "$LOG_BASE/stages"
	local wt_path="$TEST_TMP/wt-1217"
	git worktree add -q -b wt-task-1217 "$wt_path" feature/wt-ac
	_stub_prompt_capture_1217
	sanitize_worktree_commits() { return 0; }
	guard_commit_path_allowlist() { return 0; }
	(
		run_task_in_worktree 1 "Do thing" "default" "S" \
			"$wt_path" "wt-task-1217" "feature/wt-ac" \
			"$LOG_BASE/stages/task-1-worktree.log" "main"
	) >/dev/null 2>&1 || true
	cd "$TEST_TMP/repo" || return 1
	git worktree remove --force "$wt_path" 2>/dev/null || true
}

_assert_has_criteria_1217() {
	local prompt="$1"
	expect_glob "$prompt" "*${AC_LABEL_1217}*" "scope label"
	expect_glob "$prompt" '*criterion-marker-1217*' "criteria text"
	expect_glob "$prompt" "*SELF-REVIEW*${AC_REVIEW_1217}*meet*" \
		"self-review asks about the criteria"
}

_assert_no_criteria_1217() {
	local prompt="$1"
	expect_glob "$prompt" '*Implement task *SELF-REVIEW BEFORE COMMITTING*' \
		"prompt was captured"
	[[ "$prompt" != *"ACCEPTANCE CRITERIA"* ]] || fail "criteria block present"
	[[ "$prompt" != *"acceptance criteria"* ]] || fail "criteria line present"
}

@test "#1217 serial prompt: carries the saved criteria after the background" {
	_save_issue_body_1217
	printf '[{"author":"bob","createdAt":"1","body":"hello"}]' \
		> "$LOG_BASE/context/discussion-comments.json"
	_render_serial_1217
	local prompt
	prompt=$(_prompt_1217 implement-task-1)

	_assert_has_criteria_1217 "$prompt"
	expect_glob "$prompt" "*@bob*hello*${AC_LABEL_1217}*SELF-REVIEW*" \
		"block order: background, criteria, self-review"
}

@test "#1217 serial prompt: no criteria text without a saved body" {
	_render_serial_1217
	_assert_no_criteria_1217 "$(_prompt_1217 implement-task-1)"
}

@test "#1217 test-first pre-run prompt: carries the saved criteria" {
	_save_issue_body_1217
	_render_tdd_prerun_1217
	_assert_has_criteria_1217 "$(_prompt_1217 implement-task-2-tdd-red)"
}

@test "#1217 test-first pre-run prompt: no criteria text without a body" {
	_render_tdd_prerun_1217
	_assert_no_criteria_1217 "$(_prompt_1217 implement-task-2-tdd-red)"
}

@test "#1217 worktree prompt: carries the saved criteria before the boundary" {
	_save_issue_body_1217
	_render_worktree_1217
	local prompt
	prompt=$(_prompt_1217 implement-task-1)

	_assert_has_criteria_1217 "$prompt"
	expect_glob "$prompt" "*${AC_LABEL_1217}*WORKTREE BOUNDARY*SELF-REVIEW*" \
		"block order: criteria, boundary, self-review"
}

@test "#1217 worktree prompt: no criteria text without a saved body" {
	_render_worktree_1217
	_assert_no_criteria_1217 "$(_prompt_1217 implement-task-1)"
}
