#!/usr/bin/env bats
#
# test-ci-fix.bats
# Tests for the merge-stage CI fix helpers (#1141): the failed-log excerpt
# and the bounded wait for a check to appear on a given head sha.
#

load 'helpers/test-helper.bash'

setup() {
	setup_test_env

	export ISSUE_NUMBER=123
	export BASE_BRANCH=test
	export STATUS_FILE="$TEST_TMP/status.json"
	export LOG_BASE="$TEST_TMP/logs/test"
	export LOG_FILE="$LOG_BASE/orchestrator.log"
	mkdir -p "$LOG_BASE/stages" "$LOG_BASE/context"

	source_orchestrator_functions

	# Stub platform directory with a read-mr-checks.sh driven by files.
	PLATFORM_DIR="$TEST_TMP/platform"
	mkdir -p "$PLATFORM_DIR"
	cat > "$PLATFORM_DIR/read-mr-checks.sh" <<'STUB'
#!/usr/bin/env bash
cat "$STUB_CHECKS_JSON"
STUB
	chmod +x "$PLATFORM_DIR/read-mr-checks.sh"
	export STUB_CHECKS_JSON="$TEST_TMP/checks.json"
	export CI_FIX_RERUN_POLL_INTERVAL=1
	export CI_FIX_RERUN_WAIT_MAX=2
}

teardown() {
	teardown_test_env
}

# Builds a 300-line log with one "not ok" block 150 lines from the end.
make_log() {
	local i
	for ((i = 1; i <= 300; i++)); do
		if ((i == 150)); then
			printf 'not ok 7 an incidental block still parks\n'
			printf '# (in test file x.bats, line 12)\n'
			printf "#   \`[[ \$x == y ]]' failed\n"
		elif ((i > 150 && i < 153)); then
			continue
		else
			printf 'ordinary line %d\n' "$i"
		fi
	done
}

# =============================================================================
# _ci_failure_excerpt
# =============================================================================

@test "excerpt keeps the not ok line and the # lines under it" {
	local log out
	log=$(make_log)
	out=$(_ci_failure_excerpt "$log")

	[[ "$out" == *'not ok 7 an incidental block still parks'* ]]
	[[ "$out" == *'# (in test file x.bats, line 12)'* ]]
	[[ "$out" == *"failed"* ]]
}

@test "excerpt is at most 80 lines and omits the plain tail" {
	local log out count
	log=$(make_log)
	out=$(_ci_failure_excerpt "$log")
	count=$(wc -l <<< "$out")

	((count <= 80))
	[[ "$out" != *'ordinary line 300'* ]]
}

@test "excerpt falls back to the last 80 lines without a signature" {
	local log out count
	log=$(for i in {1..200}; do printf 'plain %d\n' "$i"; done)
	out=$(_ci_failure_excerpt "$log")
	count=$(wc -l <<< "$out")

	((count == 80))
	[[ "$out" == *'plain 200'* ]]
	[[ "$out" == *'plain 121'* ]]
	[[ "$out" != *'plain 120'$'\n'* ]]
}

@test "excerpt caps many not ok blocks at 80 lines" {
	local log out count
	log=$(for i in {1..100}; do
		printf 'not ok %d t\n# detail %d\n' "$i" "$i"
	done)
	out=$(_ci_failure_excerpt "$log")
	count=$(wc -l <<< "$out")

	((count == 80))
}

@test "excerpt keeps ##[error], FAIL, FAILED, Error: and cross-mark lines" {
	local log out
	log=$(for i in {1..120}; do printf 'plain %d\n' "$i"; done
		printf '##[error]step blew up\n'
		printf 'FAIL src/a.test.js\n'
		printf 'FAILED tests/b.py::t\n'
		printf 'TypeError: x is undefined\n'
		printf '\xe2\x9c\x97 cross one\n'
		printf '\xe2\x9d\x8c cross two\n'
		printf '\xe2\x9c\x95 cross three\n'
		printf 'Failure-free plain line\n')
	out=$(_ci_failure_excerpt "$log")

	[[ "$out" == *'##[error]step blew up'* ]]
	[[ "$out" == *'FAIL src/a.test.js'* ]]
	[[ "$out" == *'FAILED tests/b.py::t'* ]]
	[[ "$out" == *'Error: x is undefined'* ]]
	[[ "$out" == *'cross one'* ]]
	[[ "$out" == *'cross two'* ]]
	[[ "$out" == *'cross three'* ]]
	[[ "$out" != *'plain 5'$'\n'* ]]
	[[ "$out" != *'Failure-free'* ]]
}

@test "excerpt of empty input prints nothing" {
	local out
	out=$(_ci_failure_excerpt "")

	[[ -z "$out" ]]
}

@test "excerpt keeps the whole not ok block after 100 Error: lines" {
	local log out block expected
	block=$(printf '%s\n' 'not ok 1 real cause' '# one' '# two' '# three')
	log=$(for i in {1..100}; do printf 'Error: noise %d\n' "$i"; done
		printf '%s\n' "$block")
	out=$(_ci_failure_excerpt "$log")

	# The earliest 76 marker lines, then all four block lines.
	expected=$(for i in {1..76}; do printf 'Error: noise %d\n' "$i"; done
		printf '%s\n' "$block")
	[[ "$out" == "$expected" ]]
}

@test "excerpt of 100 not ok lines leaves no marker lines" {
	local log out expected
	log=$(for i in {1..100}; do
		printf 'Error: noise %d\nnot ok %d t\n' "$i" "$i"
	done)
	out=$(_ci_failure_excerpt "$log")

	expected=$(for i in {1..80}; do printf 'not ok %d t\n' "$i"; done)
	[[ "$out" == "$expected" ]]
}

@test "excerpt prints a mixed log in log order" {
	local log out expected
	log=$(printf '%s\n' \
		'Error: first' 'plain a' 'not ok 1 t' '# detail 1' 'plain b' \
		'FAIL second' 'not ok 2 t' '# detail 2' 'Error: third')
	out=$(_ci_failure_excerpt "$log")

	expected=$(printf '%s\n' \
		'Error: first' 'not ok 1 t' '# detail 1' \
		'FAIL second' 'not ok 2 t' '# detail 2' 'Error: third')
	[[ "$out" == "$expected" ]]
}

@test "excerpt never exceeds 80 lines when blocks and markers mix" {
	local blocks log out count kept
	# Under, at and over the cap in block lines, with 100 markers each.
	for blocks in 1 39 40 41 100; do
		log=$(for ((i = 1; i <= 100; i++)); do
			printf 'Error: noise %d\n' "$i"
			if ((i <= blocks)); then
				printf 'not ok %d t\n# detail %d\n' "$i" "$i"
			fi
		done)
		out=$(_ci_failure_excerpt "$log")
		count=$(wc -l <<< "$out")
		kept=$(grep -c -E '^(not ok|#)' <<< "$out")

		((count == 80))
		((kept == (blocks < 40 ? blocks * 2 : 80)))
	done
}

# =============================================================================
# _wait_for_check_on_head
# =============================================================================

@test "wait returns 0 when the head sha and check name are present" {
	printf '%s\n' '{"head_sha":"abc","checks":[{"name":"Bats","status":"in_progress"}]}' \
		> "$STUB_CHECKS_JSON"

	run _wait_for_check_on_head 5 abc Bats
	[[ "$status" -eq 0 ]]
}

@test "wait returns 1 when the check name never appears" {
	printf '%s\n' '{"head_sha":"abc","checks":[{"name":"Other","status":"completed"}]}' \
		> "$STUB_CHECKS_JSON"

	run _wait_for_check_on_head 5 abc Bats
	[[ "$status" -eq 1 ]]
}

@test "wait returns 1 when the check is only on a different head sha" {
	printf '%s\n' '{"head_sha":"old","checks":[{"name":"Bats","status":"completed"}]}' \
		> "$STUB_CHECKS_JSON"

	run _wait_for_check_on_head 5 new Bats
	[[ "$status" -eq 1 ]]
}

@test "wait succeeds once the new head appears during polling" {
	printf '%s\n' '{"head_sha":"old","checks":[]}' > "$STUB_CHECKS_JSON"
	(
		sleep 1
		printf '%s\n' '{"head_sha":"new","checks":[{"name":"Bats","status":"queued"}]}' \
			> "$STUB_CHECKS_JSON"
	) &
	CI_FIX_RERUN_WAIT_MAX=6

	run _wait_for_check_on_head 5 new Bats
	[[ "$status" -eq 0 ]]
}

# =============================================================================
# _ci_fix_attempt
# =============================================================================

# Real git repo plus a run_stage stub. STUB_STAGE_ACTION picks what the fake
# fix stage does: commit, commit_workflow, commit_workflow_then_clean,
# commit_workflow_dirty, dirty, commit_dirty, commit_new_file or nothing.
fix_setup() {
	git init -q "$TEST_TMP/repo"
	cd "$TEST_TMP/repo" || return 1
	git config user.email t@example.com
	git config user.name t
	printf 'a\n' > a.sh
	git add a.sh
	git commit -q -m init

	cat > "$PLATFORM_DIR/read-mr-checks.sh" <<'STUB'
#!/usr/bin/env bash
[[ "$2" == "--failed-log" ]] || exit 0
printf '%s' "$STUB_FAILED_LOG"
STUB
	export STUB_FAILED_LOG
	STUB_FAILED_LOG=$(make_log)
	STAGE_NAME_FILE="$TEST_TMP/stage-name"
	STAGE_PROMPT_FILE="$TEST_TMP/stage-prompt"
	STAGE_SCHEMA_FILE="$TEST_TMP/stage-schema"
	STUB_STAGE_ACTION=commit

	_halt_if_budget_exceeded() { :; }
	_halt_if_api_error() { :; }
	run_stage() {
		printf '%s' "$1" > "$STAGE_NAME_FILE"
		printf '%s' "$2" > "$STAGE_PROMPT_FILE"
		printf '%s' "$3" > "$STAGE_SCHEMA_FILE"
		case "$STUB_STAGE_ACTION" in
			commit)
				printf 'b\n' >> a.sh
				git commit -q -am "fix ci"
				;;
			commit_workflow)
				mkdir -p .github/workflows
				printf 'x: 1\n' > .github/workflows/ci.yml
				git add .github
				git commit -q -m "touch workflow"
				;;
			commit_workflow_then_clean | commit_workflow_dirty)
				mkdir -p .github/workflows
				printf 'x: 1\n' > .github/workflows/ci.yml
				git add .github
				git commit -q -m "touch workflow"
				printf 'b\n' >> a.sh
				if [[ "$STUB_STAGE_ACTION" == commit_workflow_dirty ]]; then
					return 0
				fi
				git commit -q -am "fix ci"
				;;
			dirty)
				printf 'c\n' >> a.sh
				;;
			commit_dirty)
				printf 'b\n' >> a.sh
				git commit -q -am "fix ci"
				printf 'c\n' >> a.sh
				;;
			commit_new_file)
				printf 'b\n' >> a.sh
				git commit -q -am "fix ci"
				printf 'n\n' > new-leftover.sh
				;;
		esac
		printf '{"status":"success"}'
	}
}

@test "fix attempt saves the full log and runs a fix-ci-iter stage" {
	fix_setup

	run _ci_fix_attempt 7 "Bats Suite" 1
	[[ "$status" -eq 0 ]]

	[[ "$(< "$STAGE_NAME_FILE")" == fix-ci-iter-1 ]]
	[[ "$(< "$STAGE_SCHEMA_FILE")" == implement-issue-fix.json ]]
	local saved
	saved=$(< "$LOG_BASE/ci-failed-log-iter-1.log")
	[[ "$saved" == *'ordinary line 300'* ]]
}

@test "fix prompt carries the check, excerpt, log path and three rules" {
	fix_setup

	run _ci_fix_attempt 7 "Bats Suite" 1
	[[ "$status" -eq 0 ]]

	local prompt
	prompt=$(< "$STAGE_PROMPT_FILE")
	[[ "$prompt" == *'"Bats Suite"'* ]]
	[[ "$prompt" == *'not ok 7 an incidental block still parks'* ]]
	[[ "$prompt" == *"$LOG_BASE/ci-failed-log-iter-1.log"* ]]
	[[ "$prompt" == *'smallest change that fixes this failure'* ]]
	[[ "$prompt" == *'Change an existing test only where this issue deliberately changed the behaviour it asserts, and say so in the commit message'* ]]
	[[ "$prompt" == *'Change nothing if the failure is not caused by this branch'* ]]
}

@test "fix attempt fails without running a stage when the log is empty" {
	fix_setup
	STUB_FAILED_LOG=""

	run _ci_fix_attempt 7 "Bats Suite" 1
	[[ "$status" -ne 0 ]]
	[[ ! -e "$STAGE_NAME_FILE" ]]
}

# Empty log, STUB_ERR on stderr. Records the warning in WARN_FILE.
no_log_setup() {
	fix_setup
	cat > "$PLATFORM_DIR/read-mr-checks.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s' "$STUB_ERR" >&2
STUB
	export STUB_ERR=""
	WARN_FILE="$TEST_TMP/warn"
	log_warn() { printf '%s\n' "$*" >> "$WARN_FILE"; }
}

@test "no-log warning and result carry the first stderr line, capped" {
	no_log_setup
	local long
	long=$(printf '%0250d' 0)
	STUB_ERR="$long"$'\nsecond line\n'

	local rc=0 _ci_fix_result=""
	_ci_fix_attempt 7 "Bats Suite" 1 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ "$_ci_fix_result" == \
		"no failed-step log available: ${long:0:200}" ]]
	[[ "$(< "$WARN_FILE")" == \
		*"no CI fix attempt: ${long:0:200}" ]]
}

@test "no-log warning and result are unchanged when stderr is empty" {
	no_log_setup

	local rc=0 _ci_fix_result=""
	_ci_fix_attempt 7 "Bats Suite" 1 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ "$_ci_fix_result" == "no failed-step log available" ]]
	[[ "$(< "$WARN_FILE")" == \
		'No failed log for check "Bats Suite" — no CI fix attempt' ]]
}

@test "fix attempt fails when the stage commits nothing" {
	fix_setup
	STUB_STAGE_ACTION=nothing

	run _ci_fix_attempt 7 "Bats Suite" 1
	[[ "$status" -ne 0 ]]
}

@test "fix attempt fails when the stage leaves uncommitted changes" {
	fix_setup
	STUB_STAGE_ACTION=dirty

	run _ci_fix_attempt 7 "Bats Suite" 1
	[[ "$status" -ne 0 ]]
}

@test "fix attempt fails when the stage commits and leaves uncommitted changes" {
	fix_setup
	STUB_STAGE_ACTION=commit_dirty

	run _ci_fix_attempt 7 "Bats Suite" 1
	[[ "$status" -ne 0 ]]
}

@test "fix attempt fails when the path guard rejects the commit" {
	fix_setup
	STUB_STAGE_ACTION=commit_workflow

	run _ci_fix_attempt 7 "Bats Suite" 1
	[[ "$status" -ne 0 ]]
	[[ "$output" == *"hard-denied"* || "$output" == *"CI fix rejected"* ]]
}

# Runs a denied fix stage and checks the branch was put back. Called
# directly: `run` would lose _ci_fix_result.
assert_attempt_rejected_and_reset() {
	local before rc=0 _ci_fix_result=""
	before=$(git rev-parse HEAD)
	_ci_fix_attempt 7 "Bats Suite" 1 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ "$_ci_fix_result" == \
		"fix rejected: changed paths outside allowlist" ]]
	[[ "$(git rev-parse HEAD)" == "$before" ]]
	[[ ! -e .github/workflows/ci.yml ]]
}

@test "#1478: a denied CI fix commit is taken off the branch" {
	fix_setup
	STUB_STAGE_ACTION=commit_workflow

	assert_attempt_rejected_and_reset
}

@test "#1478: a denied CI fix commit under a later clean one is rejected" {
	fix_setup
	STUB_STAGE_ACTION=commit_workflow_then_clean

	assert_attempt_rejected_and_reset
}

@test "#1478: a denied commit with a dirty tree is reset, not left behind" {
	fix_setup
	STUB_STAGE_ACTION=commit_workflow_dirty

	assert_attempt_rejected_and_reset
	# The uncommitted edit survives the reset.
	[[ "$(< a.sh)" == $'a\nb' ]]
}

# Repo with untracked files already present before the fix stage runs.
untracked_setup() {
	fix_setup
	mkdir -p notes
	printf 'x\n' > old-leftover.txt
	printf 'y\n' > notes/old-notes.txt
}

# _ci_fix_attempt is called directly: `run` would lose _ci_fix_result.
@test "#1264: pre-existing untracked files and no commit is no change" {
	untracked_setup
	STUB_STAGE_ACTION=nothing

	local rc=0 _ci_fix_result=""
	_ci_fix_attempt 7 "Bats Suite" 1 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ "$_ci_fix_result" == "fix stage made no change" ]]
}

@test "#1264: pre-existing untracked files do not reject a committed fix" {
	untracked_setup
	STUB_STAGE_ACTION=commit

	local rc=0 _ci_fix_result=""
	_ci_fix_attempt 7 "Bats Suite" 1 || rc=$?

	[[ "$rc" -eq 0 ]]
	[[ -z "$_ci_fix_result" ]]
}

@test "#1264: a new untracked file after the commit is the only one reported" {
	untracked_setup
	STUB_STAGE_ACTION=commit_new_file
	local error_file="$TEST_TMP/error"
	log_error() { printf '%s\n' "$*" >> "$error_file"; }

	local rc=0 _ci_fix_result=""
	_ci_fix_attempt 7 "Bats Suite" 1 || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ "$_ci_fix_result" == "fix stage left uncommitted changes" ]]
	local errors
	errors=$(< "$error_file")
	[[ "$errors" == *'Uncommitted paths: new-leftover.sh' ]]
	[[ "$errors" != *'old-leftover.txt'* ]]
	[[ "$errors" != *'old-notes.txt'* ]]
}

# =============================================================================
# _ci_fix_push_and_wait
# =============================================================================

# Repo with a bare origin, one fix commit on top, comment_pr recorded.
push_setup() {
	git init -q --bare "$TEST_TMP/origin.git"
	git init -q -b feat "$TEST_TMP/prepo"
	cd "$TEST_TMP/prepo" || return 1
	git config user.email t@example.com
	git config user.name t
	git remote add origin "$TEST_TMP/origin.git"
	printf 'a\n' > a.sh
	git add a.sh
	git commit -q -m init
	git push -q origin feat
	PUSH_BEFORE=$(git rev-parse HEAD)
	printf 'b\n' >> a.sh
	printf 'n\n' > new.sh
	git add new.sh
	git commit -q -am "fix ci"

	COMMENT_FILE="$TEST_TMP/comment"
	comment_pr() { printf '%s\n%s' "$2" "$3" > "$COMMENT_FILE"; }
	printf '%s\n' "{\"head_sha\":\"$(git rev-parse HEAD)\",\"checks\":[{\"name\":\"Bats\",\"status\":\"queued\"}]}" \
		> "$STUB_CHECKS_JSON"
}

@test "push verified, comment lists changed files, rerun awaited" {
	push_setup

	run _ci_fix_push_and_wait 5 Bats 1 feat "$PUSH_BEFORE"
	[[ "$status" -eq 0 ]]

	[[ "$(git ls-remote origin refs/heads/feat | cut -f1)" == "$(git rev-parse HEAD)" ]]
	local c
	c=$(< "$COMMENT_FILE")
	[[ "$c" == *'CI Fix'* ]]
	[[ "$c" == *'`a.sh`'* ]]
	[[ "$c" == *'`new.sh`'* ]]
}

@test "format and bundle steps run before push and their commits are pushed" {
	push_setup
	export FORMAT_CMD="printf 'formatted\\n' >> a.sh"
	regenerate_bundle_if_needed() {
		printf 'bundle\n' > bundle.sh
		git add bundle.sh
		git commit -q -m "chore: bundle"
	}
	# The rerun appears on the NEW head (after format + bundle commits).
	git() {
		if [[ "$1" == push ]]; then
			command git push "${@:2}" || return 1
			printf '{"head_sha":"%s","checks":[{"name":"Bats","status":"queued"}]}\n' \
				"$(command git rev-parse HEAD)" > "$STUB_CHECKS_JSON"
			return 0
		fi
		command git "$@"
	}

	run _ci_fix_push_and_wait 5 Bats 1 feat "$PUSH_BEFORE"
	[[ "$status" -eq 0 ]]

	local remote_log
	remote_log=$(git --git-dir="$TEST_TMP/origin.git" log --format=%s feat)
	[[ "$remote_log" == *"style: format"* ]]
	[[ "$remote_log" == *"chore: bundle"* ]]
	[[ "$(git ls-remote origin refs/heads/feat | cut -f1)" == "$(git rev-parse HEAD)" ]]
	[[ -z "$(git status --porcelain)" ]]
}

@test "formatter failure returns 1 and does not push" {
	push_setup
	run_format_cmd_if_needed() { return 1; }

	run _ci_fix_push_and_wait 5 Bats 1 feat "$PUSH_BEFORE"
	[[ "$status" -eq 1 ]]
	[[ "$(command git --git-dir="$TEST_TMP/origin.git" rev-parse feat)" == "$PUSH_BEFORE" ]]
	[[ ! -e "$COMMENT_FILE" ]]
}

@test "bundle regeneration failure returns 1 and does not push" {
	push_setup
	regenerate_bundle_if_needed() { return 1; }

	run _ci_fix_push_and_wait 5 Bats 1 feat "$PUSH_BEFORE"
	[[ "$status" -eq 1 ]]
	[[ "$(command git --git-dir="$TEST_TMP/origin.git" rev-parse feat)" == "$PUSH_BEFORE" ]]
	[[ ! -e "$COMMENT_FILE" ]]
}

# Runs the push step expecting the commit-path guard to refuse it.
assert_push_refused() {
	local rc=0 _ci_fix_result=""
	_ci_fix_push_and_wait 5 Bats 1 feat "$PUSH_BEFORE" || rc=$?

	[[ "$rc" -eq 1 ]]
	[[ "$_ci_fix_result" == \
		"fix rejected: changed paths outside allowlist" ]]
	[[ "$(git --git-dir="$TEST_TMP/origin.git" rev-parse feat)" == \
		"$PUSH_BEFORE" ]]
	[[ ! -e "$COMMENT_FILE" ]]
}

@test "#1478: a denied bundle commit is not pushed" {
	push_setup
	unset EXTRA_COMMIT_PATHS
	regenerate_bundle_if_needed() {
		printf 'x\n' > netlify.toml
		git add netlify.toml
		git commit -q -m "chore: bundle"
	}

	assert_push_refused
}

@test "#1478: a denied formatter commit is not pushed" {
	push_setup
	unset EXTRA_COMMIT_PATHS
	# Stands in for the formatter step committing a denied path.
	run_format_cmd_if_needed() {
		printf 'x\n' > netlify.toml
		git add netlify.toml
		git commit -q -m "style: format"
	}

	assert_push_refused
}

@test "push failure returns 1 and posts no comment" {
	push_setup
	git remote set-url origin "$TEST_TMP/missing.git"

	run _ci_fix_push_and_wait 5 Bats 1 feat "$PUSH_BEFORE"
	[[ "$status" -eq 1 ]]
	[[ ! -e "$COMMENT_FILE" ]]
}

@test "remote head mismatch after push returns 1 and posts no comment" {
	push_setup
	git() {
		if [[ "$1" == ls-remote ]]; then
			printf 'deadbeef\trefs/heads/feat\n'
			return 0
		fi
		command git "$@"
	}

	run _ci_fix_push_and_wait 5 Bats 1 feat "$PUSH_BEFORE"
	[[ "$status" -eq 1 ]]
	[[ ! -e "$COMMENT_FILE" ]]
}

@test "returns 1 when the rerun never appears on the new head" {
	push_setup
	printf '%s\n' '{"head_sha":"old","checks":[]}' > "$STUB_CHECKS_JSON"

	run _ci_fix_push_and_wait 5 Bats 1 feat "$PUSH_BEFORE"
	[[ "$status" -eq 1 ]]
	[[ -e "$COMMENT_FILE" ]]
}

# =============================================================================
# _merge_with_ci_fix
# =============================================================================

# Stubs merge-mr.sh: declines with check_failed on the first STUB_DECLINES
# runs (writing MERGE_MR_DECLINE_FILE), then succeeds. Fix helpers are stubbed.
merge_setup() {
	export MERGE_MR_STEP_TIMEOUT=10
	MERGE_RUNS="$TEST_TMP/merge-runs"
	FIX_CALLS="$TEST_TMP/fix-calls"
	: > "$MERGE_RUNS"
	: > "$FIX_CALLS"
	export MERGE_RUNS STUB_DECLINES=1 STUB_KIND=check_failed
	cat > "$PLATFORM_DIR/merge-mr.sh" <<'STUB'
#!/usr/bin/env bash
printf 'run\n' >> "$MERGE_RUNS"
n=$(wc -l < "$MERGE_RUNS")
if ((n <= STUB_DECLINES)); then
	printf '%s\tBats\n' "$STUB_KIND" > "$MERGE_MR_DECLINE_FILE"
	exit 1
fi
exit 0
STUB
	chmod +x "$PLATFORM_DIR/merge-mr.sh"
	STUB_FIX_RC=0
	_ci_fix_attempt() { printf 'attempt %s %s %s\n' "$@" >> "$FIX_CALLS"; return "$STUB_FIX_RC"; }
	_ci_fix_push_and_wait() { printf 'push %s\n' "$3" >> "$FIX_CALLS"; return 0; }
}

@test "merge retries once after a CI fix and succeeds" {
	merge_setup
	local rc=0
	_merge_with_ci_fix 5 feat || rc=$?
	[[ "$rc" -eq 0 ]]
	[[ "$(wc -l < "$MERGE_RUNS")" -eq 2 ]]
	grep -q 'attempt 5 Bats 1' "$FIX_CALLS"
	grep -q 'push 1' "$FIX_CALLS"
}

@test "MAX_CI_FIX_ITERATIONS=0 never attempts a fix" {
	merge_setup
	MAX_CI_FIX_ITERATIONS=0
	local rc=0
	_merge_with_ci_fix 5 feat || rc=$?
	[[ "$rc" -eq 1 ]]
	[[ "$(wc -l < "$MERGE_RUNS")" -eq 1 ]]
	[[ ! -s "$FIX_CALLS" ]]
}

@test "merge stops after the iteration cap" {
	merge_setup
	STUB_DECLINES=5
	MAX_CI_FIX_ITERATIONS=2
	local rc=0
	_merge_with_ci_fix 5 feat || rc=$?
	[[ "$rc" -eq 1 ]]
	[[ "$(wc -l < "$MERGE_RUNS")" -eq 3 ]]
	[[ "$(grep -c '^attempt' "$FIX_CALLS")" -eq 2 ]]
}

@test "a non-CI decline is not retried" {
	merge_setup
	STUB_KIND=other
	local rc=0
	_merge_with_ci_fix 5 feat || rc=$?
	[[ "$rc" -eq 1 ]]
	[[ "$(wc -l < "$MERGE_RUNS")" -eq 1 ]]
	[[ ! -s "$FIX_CALLS" ]]
}

@test "a failed fix attempt returns the merge decline without retrying" {
	merge_setup
	STUB_FIX_RC=1
	local rc=0
	_merge_with_ci_fix 5 feat || rc=$?
	[[ "$rc" -eq 1 ]]
	[[ "$(wc -l < "$MERGE_RUNS")" -eq 1 ]]
}

@test "a merge timeout returns 124 with no fix attempt" {
	merge_setup
	cat > "$PLATFORM_DIR/merge-mr.sh" <<'STUB'
#!/usr/bin/env bash
printf 'run\n' >> "$MERGE_RUNS"
printf 'check_failed\tBats\n' > "$MERGE_MR_DECLINE_FILE"
exit 124
STUB
	local rc=0
	_merge_with_ci_fix 5 feat || rc=$?
	[[ "$rc" -eq 124 ]]
	[[ "$(wc -l < "$MERGE_RUNS")" -eq 1 ]]
	[[ ! -s "$FIX_CALLS" ]]
}

@test "a merge conflict decline writes no check_failed and no fix is attempted" {
	merge_setup
	cat > "$PLATFORM_DIR/merge-mr.sh" <<'STUB'
#!/usr/bin/env bash
printf 'run\n' >> "$MERGE_RUNS"
exit 1
STUB
	local rc=0
	_merge_with_ci_fix 5 feat || rc=$?
	[[ "$rc" -eq 1 ]]
	[[ "$(wc -l < "$MERGE_RUNS")" -eq 1 ]]
	[[ ! -s "$FIX_CALLS" ]]
	[[ -z "$_ci_fix_summary" ]]
}

@test "merged tip is re-read from origin after the CI fix push" {
	merge_setup
	push_setup
	git push -q origin HEAD:refs/heads/feat 2>/dev/null || true
	git update-ref refs/remotes/origin/feat "$PUSH_BEFORE"
	local fixed
	fixed=$(git rev-parse HEAD)
	_ci_fix_push_and_wait() {
		git update-ref refs/remotes/origin/feat "$fixed"
		return 0
	}
	local _merged_tip=""
	_merge_with_ci_fix 5 feat || true
	[[ "$_merged_tip" == "$fixed" ]]
}

# =============================================================================
# _ci_fix_summary (Merge: Failed comment and final reason)
# =============================================================================

@test "summary names the check and the fix result without paths" {
	merge_setup
	_ci_fix_attempt() {
		_ci_fix_result="fix stage made no change"
		return 1
	}
	local _ci_fix_summary=""
	_merge_with_ci_fix 5 feat || true
	[[ "$_ci_fix_summary" == 'check "Bats" failed; CI fix: fix stage made no change' ]]
	[[ "$_ci_fix_summary" != */* ]]
}

@test "summary says the fix was disabled when MAX_CI_FIX_ITERATIONS=0" {
	merge_setup
	MAX_CI_FIX_ITERATIONS=0
	local _ci_fix_summary=""
	_merge_with_ci_fix 5 feat || true
	[[ "$_ci_fix_summary" == *'check "Bats" failed'*'disabled'* ]]
}

@test "summary is empty for a non-CI decline" {
	merge_setup
	STUB_KIND=other
	local _ci_fix_summary="stale"
	_merge_with_ci_fix 5 feat || true
	[[ -z "$_ci_fix_summary" ]]
}

@test "summary is reported after the iteration cap is exhausted" {
	merge_setup
	STUB_DECLINES=5
	MAX_CI_FIX_ITERATIONS=1
	local _ci_fix_summary=""
	_merge_with_ci_fix 5 feat || true
	[[ "$_ci_fix_summary" == *'check "Bats" failed'*'still failing'* ]]
}

@test "summary keeps the pushed fix when the retry is declined for another reason" {
	merge_setup
	cat > "$PLATFORM_DIR/merge-mr.sh" <<'STUB'
#!/usr/bin/env bash
printf 'run\n' >> "$MERGE_RUNS"
if (($(wc -l < "$MERGE_RUNS") == 1)); then
	printf 'check_failed\tBats\n' > "$MERGE_MR_DECLINE_FILE"
fi
exit 1
STUB
	local _ci_fix_summary="" rc=0
	_merge_with_ci_fix 5 feat || rc=$?
	[[ "$rc" -eq 1 ]]
	[[ "$(wc -l < "$MERGE_RUNS")" -eq 2 ]]
	[[ "$_ci_fix_summary" == 'check "Bats" failed; CI fix: fix pushed but the merge was still declined' ]]
}

# =============================================================================
# merge_pr stage in main: the stage's own merge call and failure handling,
# extracted from the orchestrator and run under stubs
# =============================================================================

stage_setup() {
	local body
	body=$(awk '
		/set_stage_started "merge_pr"/ { stage = 1 }
		stage && /local _merge_exit _ci_fix_summary=""/ { on = 1 }
		on { print }
		on && /^        fi$/ { exit }
	' "$ORCHESTRATOR_SCRIPT")
	if [[ "$body" != *'_merge_with_ci_fix "$pr_number" "$branch"'*'        fi' ]]; then
		echo "merge_pr stage body not found: no _merge_with_ci_fix call" \
			"and failure handling in the merge_pr stage of $ORCHESTRATOR_SCRIPT" >&2
		return 1
	fi
	eval "merge_stage_body() {
$body
}"
	export MERGE_MR_STEP_TIMEOUT=10
	STAGE_OUT="$TEST_TMP/stage-out"
	: > "$STAGE_OUT"
	STUB_MERGE_RC=1 STUB_SUMMARY=""
	_merge_with_ci_fix() {
		printf 'merge|%s|%s\n' "$1" "$2" >> "$STAGE_OUT"
		_ci_fix_summary="$STUB_SUMMARY"
		return "$STUB_MERGE_RC"
	}
	comment_issue() { printf 'comment|%s|%s\n' "$1" "$2" >> "$STAGE_OUT"; }
	set_final_state() { printf 'final|%s|%s\n' "$1" "$2" >> "$STAGE_OUT"; }
	_handle_merge_pr_timeout() {
		printf 'timeout|%s|%s\n' "$1" "$2" >> "$STAGE_OUT"
		exit 1
	}
	pr_number=5 branch=feat
}

@test "merge_pr stage calls the merge function with the PR and branch" {
	stage_setup
	STUB_MERGE_RC=0

	run merge_stage_body
	[[ "$status" -eq 0 ]]
	[[ "$(< "$STAGE_OUT")" == 'merge|5|feat' ]]
}

@test "merge_pr stage puts the CI fix summary in the comment and final reason" {
	stage_setup
	STUB_SUMMARY='check "Bats" failed; CI fix: fix stage made no change'

	run merge_stage_body
	[[ "$status" -eq 1 ]]
	grep -qxF 'comment|Merge: Failed|❌ Failed to merge PR #5 (check "Bats" failed; CI fix: fix stage made no change). Manual intervention required.' "$STAGE_OUT"
	grep -qxF 'final|error|Failed to merge PR #5 (check "Bats" failed; CI fix: fix stage made no change)' "$STAGE_OUT"
}

@test "merge_pr stage failure reads as before when no check failure was recorded" {
	stage_setup

	run merge_stage_body
	[[ "$status" -eq 1 ]]
	grep -qxF 'comment|Merge: Failed|❌ Failed to merge PR #5. Manual intervention required.' "$STAGE_OUT"
	grep -qxF 'final|error|Failed to merge PR #5' "$STAGE_OUT"
}

@test "merge_pr stage sends exit 124 to the timeout handler" {
	stage_setup
	STUB_MERGE_RC=124

	run merge_stage_body
	[[ "$status" -eq 1 ]]
	grep -qxF 'timeout|merge-mr.sh|10' "$STAGE_OUT"
	run grep -c '^comment|' "$STAGE_OUT"
	[[ "$output" == 0 ]]
}

# =============================================================================
# Integration: _ci_fix_attempt against the REAL read-mr-checks.sh (mock gh)
# =============================================================================

# Points PLATFORM_DIR at a copy of the real read-mr-checks.sh and puts
# mockbin first on PATH. The caller writes $TEST_TMP/mockbin/gh and makes it
# executable.
real_wrapper_setup() {
	fix_setup
	local real_wrapper="$BATS_TEST_DIRNAME/../platform/read-mr-checks.sh"
	# The real wrapper resolves its helpers relative to itself, so run it from
	# a copy of the scripts tree rather than the stub platform directory.
	mkdir -p "$TEST_TMP/real/platform" "$TEST_TMP/cfg" "$TEST_TMP/mockbin"
	cp "$real_wrapper" "$TEST_TMP/real/platform/"
	cp "$BATS_TEST_DIRNAME/../resolve-pipeline-root.sh" "$TEST_TMP/real/"
	printf 'GIT_HOST=github\n' > "$TEST_TMP/cfg/platform.sh"
	export PIPELINE_CONFIG_DIR="$TEST_TMP/cfg"
	PLATFORM_DIR="$TEST_TMP/real/platform"
	PATH="$TEST_TMP/mockbin:$PATH"
}

@test "fix attempt fetches the failed log through the real read-mr-checks.sh" {
	real_wrapper_setup
	cat > "$TEST_TMP/mockbin/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "$TEST_TMP/gh-calls.log"
if [[ "$1" == pr ]]; then
	echo '{"headRefOid":"abc","statusCheckRollup":[{"name":"Bats Suite","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/o/r/actions/runs/222/job/7"}]}'
elif [[ "$1" == run ]]; then
	# gh's real shape: job, step and timestamp columns before the text, and
	# the cause well above the last 80 lines.
	printf 'Bats Suite\tRun bats\t2026-01-02T03:04:05.1234567Z not ok 1 real wrapper log\n'
	printf 'Bats Suite\tRun bats\t2026-01-02T03:04:05.2000000Z # (in test file x.bats, line 4)\n'
	for i in $(seq 1 100); do
		printf 'Bats Suite\tRun bats\t2026-01-02T03:04:06.0000000Z tail line %s\n' "$i"
	done
fi
GH
	chmod +x "$TEST_TMP/mockbin/gh"

	run _ci_fix_attempt 7 "Bats Suite" 1
	[[ "$status" -eq 0 ]]
	[[ "$(< "$LOG_BASE/ci-failed-log-iter-1.log")" == *'real wrapper log'* ]]
	grep -q 'gh run view 222 --log-failed --job 7' "$TEST_TMP/gh-calls.log"
	# The prompt's excerpt is the cause, not the tail: the columns were
	# stripped, so the excerpt helper could anchor on "not ok".
	grep -qx 'not ok 1 real wrapper log' "$STAGE_PROMPT_FILE"
	grep -qx '# (in test file x.bats, line 4)' "$STAGE_PROMPT_FILE"
	run grep -c 'tail line' "$STAGE_PROMPT_FILE"
	[[ "$output" == 0 ]]
}

@test "fix attempt uses the jobs API log when run view is refused" {
	real_wrapper_setup
	# gh while the run is in progress: run view prints only a refusal, and
	# the jobs API serves the finished job's log with a byte order mark and a
	# bare timestamp on each line.
	cat > "$TEST_TMP/mockbin/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "$TEST_TMP/gh-calls.log"
case "$1 $2" in
	'pr view')
		echo '{"headRefOid":"abc","statusCheckRollup":[{"name":"Bats Suite","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/o/r/actions/runs/222/job/7"}]}'
		;;
	'run view')
		echo 'run 222 is still in progress; logs will be available when it is complete' >&2
		exit 1
		;;
	'api repos/{owner}/{repo}/actions/jobs/7/logs')
		printf '\357\273\2772026-01-02T03:04:05.1234567Z not ok 1 jobs api log\n'
		printf '2026-01-02T03:04:05.2000000Z # (in test file x.bats, line 4)\n'
		for i in {1..100}; do
			printf '2026-01-02T03:04:06.0000000Z tail line %s\n' "$i"
		done
		;;
	*)
		exit 1
		;;
esac
GH
	chmod +x "$TEST_TMP/mockbin/gh"

	run _ci_fix_attempt 7 "Bats Suite" 1
	[[ "$status" -eq 0 ]]
	[[ "$(< "$STAGE_NAME_FILE")" == fix-ci-iter-1 ]]
	grep -qF 'gh run view 222 --log-failed --job 7' "$TEST_TMP/gh-calls.log"
	grep -qF 'gh api repos/{owner}/{repo}/actions/jobs/7/logs' \
		"$TEST_TMP/gh-calls.log"
	local saved="$LOG_BASE/ci-failed-log-iter-1.log"
	grep -qx 'not ok 1 jobs api log' "$saved"
	grep -qx 'tail line 100' "$saved"
	# The stage got the cause from that log, not its tail.
	grep -qx 'not ok 1 jobs api log' "$STAGE_PROMPT_FILE"
	grep -qx '# (in test file x.bats, line 4)' "$STAGE_PROMPT_FILE"
	run grep -c 'tail line' "$STAGE_PROMPT_FILE"
	[[ "$output" == 0 ]]
}
