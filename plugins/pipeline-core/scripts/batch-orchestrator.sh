#!/usr/bin/env bash
#
# batch-orchestrator.sh
# Orchestrates batch processing of GitHub issues using Claude Agent SDK
#
# Usage:
#   ./batch-orchestrator.sh --manifest <path>
#   ./batch-orchestrator.sh --issues "123,124,125" --branch "test"
#   ./batch-orchestrator.sh --manifest <path> --agent react-frontend-developer
#
# Agent Selection:
#   --agent <name>  Specify agent for implement-issue (e.g., react-frontend-developer,
#                   fastify-backend-developer). Process-pr always uses code-reviewer.
#
# Environment:
#   BATCH_FOLLOWUPS_ON_MERGE=0  Skip the followups-only pass that runs
#                   `/process-pr ... --followups-only` when a parked PR is
#                   seen merged (default 1). A failing pass (non-zero exit,
#                   timeout, no parseable result) or permission denials log a
#                   warning naming the PR and cause; the issue stays completed.
#
# Outputs:
#   - status.json: Real-time progress (read by handle-issues skill)
#   - logs/batch-<timestamp>/: Per-issue logs and final summary
#
# Exit codes:
#   0  - All issues processed successfully
#   1  - Some issues failed (check status.json)
#   2  - Batch halted early.  Independent breakers share this code and set a
#        distinct batch state before exiting:
#          * consecutive failures    -> state "circuit_breaker"
#          * per-batch token/cost cap -> state "budget_exceeded" (issue #583,
#            terminal: the batch is never resumed or retried on a budget halt)
#          * per-issue API-error halt -> state "api_error" (issue #949: no
#            failure is counted; resume re-runs the pending issues)
#   3  - Configuration/argument error
#

set -uo pipefail  # Note: not -e, we handle errors explicitly

# =============================================================================
# PORTABLE TIMEOUT (macOS does not ship GNU timeout)
# =============================================================================

if ! command -v timeout &>/dev/null; then
    timeout() {
        local duration="$1"; shift
        perl -e '
            use POSIX ":sys_wait_h";
            alarm shift @ARGV;
            $SIG{ALRM} = sub { kill 15, $pid; waitpid($pid, 0); exit 124 };
            $pid = fork // die "fork: $!";
            if ($pid == 0) { exec @ARGV; die "exec: $!" }
            waitpid($pid, 0);
            exit ($? >> 8);
        ' "$duration" "$@"
    }
fi

# =============================================================================
# PORTABLE SETSID (macOS / older systems may not ship setsid)
# =============================================================================

if ! command -v setsid &>/dev/null; then
    setsid() {
        # Call setsid(2) via perl then exec the target command so that the
        # caller's $! resolves to the exec'd process (pid == pgid == sid).
        #
        # Perl's `exec` RETURNS (rather than aborting the interpreter) when
        # the target can't be exec'd -- e.g. a missing exec bit -- so a bare
        # `exec @ARGV` falls through to the end of the program and perl
        # exits 0. That masked a non-executable orchestrator as a clean,
        # silent, zero-output run (issue #653). Detect the fallthrough
        # explicitly and exit 126 ("command found but not executable"),
        # matching the shell's own convention for this error class.
        exec perl -MPOSIX -e '
            POSIX::setsid();
            exec @ARGV;
            print STDERR "setsid: failed to execute $ARGV[0]: $!\n";
            exit 126;
        ' -- "$@"
    }
fi

# =============================================================================
# RE-EXEC FROM A PRIVATE COPY (issue #775)
# =============================================================================
#
# bash reads a top-level script incrementally by byte offset as execution
# proceeds. If a batch processes an issue that modifies and merges a change
# to this very file, the rewrite lands on disk underneath the running
# process -- bash then resumes at a now-meaningless offset and dies with a
# parse error, even though the file on disk is not corrupt (observed on
# issue #771: the batch's work had already completed, but the crash lost the
# terminal-state write and summary). Re-exec from a private, stable copy at
# startup so this process reads from a snapshot that a later rewrite of the
# real file cannot touch. Guarded so the re-exec fires at most once per
# invocation, whether the guard originates from this block or an ancestor
# shell. The copy path is also carried in its own exported var (rather than
# relied on via BASH_SOURCE[0] later) so the EXIT/TERM cleanup trap below can
# remove it deterministically -- including on failure -- without ever being
# able to target the real script file, even in the unlikely event `exec`
# itself fails to replace the process.
if [[ -z "${_BATCH_ORCHESTRATOR_REEXECED:-}" ]]; then
    # The XXXXXX placeholder must be the template's trailing characters:
    # BSD/macOS mktemp only substitutes a trailing run of Xs, so a suffix
    # placed after it (e.g. ".sh") would never be randomized -- the first
    # call would create a literal "...XXXXXX.sh" file and every later call
    # would fail with "File exists". bash does not care about a script's
    # extension, so the copy is left without one.
    _REEXEC_COPY=$(mktemp "${TMPDIR:-/tmp}/batch-orchestrator.XXXXXX") || {
        echo "FATAL: mktemp failed; cannot re-exec from a private copy" >&2
        exit 1
    }
    cp "${BASH_SOURCE[0]}" "$_REEXEC_COPY" || {
        echo "FATAL: failed to copy ${BASH_SOURCE[0]}" \
            "to $_REEXEC_COPY" >&2
        rm -f "$_REEXEC_COPY"
        exit 1
    }
    export _BATCH_ORCHESTRATOR_REEXECED=1
    export _BATCH_ORCHESTRATOR_REEXEC_COPY="$_REEXEC_COPY"
    # Capture the real script's directory before the re-exec repoints
    # BASH_SOURCE at the private copy. SCRIPT_DIR (below) resolves schemas
    # and sub-orchestrators, so it must stay anchored to this location, not
    # wherever the temp snapshot happens to live.
    _BATCH_ORCHESTRATOR_SCRIPT_DIR="$(
        cd "$(dirname "${BASH_SOURCE[0]}")" && pwd
    )"
    export _BATCH_ORCHESTRATOR_SCRIPT_DIR
    exec bash "$_REEXEC_COPY" "$@"
fi

# =============================================================================
# CONFIGURATION
# =============================================================================

# Prefer the directory captured before the re-exec above; BASH_SOURCE now
# points at the private temp copy, so falling back to it here would silently
# relocate schema/sub-orchestrator resolution to $TMPDIR.
SCRIPT_DIR="${_BATCH_ORCHESTRATOR_SCRIPT_DIR:-$(
    cd "$(dirname "${BASH_SOURCE[0]}")" && pwd
)}"
SCHEMA_DIR="$SCRIPT_DIR/schemas"
# shellcheck source=resolve-pipeline-root.sh
source "$SCRIPT_DIR/resolve-pipeline-root.sh"
# Pin THIS version's bin/ first on PATH so every session the batch dispatches
# resolves the pipeline-core-* shims to the running version, not a stale entry
# inherited from a long-lived session (#1158). No-op in the repo-local layout.
pipeline_pin_bin_first || true
PLATFORM_SH_FILE="$(resolve_consumer_file platform.sh)" || {
    echo "FATAL: platform.sh not found (checked \$PIPELINE_CONFIG_DIR," \
        "<repo-root>/.claude/config/, and the legacy fallback)." \
        "Cannot continue without consumer platform config." >&2
    exit 1
}
# shellcheck disable=SC1090
source "$PLATFORM_SH_FILE"
source "$SCRIPT_DIR/issue-body-lib.sh"
# claude-usage.sh provides is_model_exhausted / model_reset_at for the
# pre-flight log line. Sourcing is no-op when CLAUDE_USAGE_SESSION_KEY is
# unset (graceful fallback — see claude-usage.sh).
source "$SCRIPT_DIR/claude-usage.sh"
PLATFORM_DIR="$SCRIPT_DIR/platform"
LOG_BASE="logs/batch-$(date +%Y%m%d-%H%M%S)"
STATUS_FILE="status.json"
LOCK_FILE="logs/.batch-orchestrator.lock"

# pgid of the currently active per-issue orchestrator process group.
# Set by process_issue() before blocking on wait; cleared on exit.
# The batch-level TERM/EXIT cleanup trap uses this to kill the subtree.
ACTIVE_ORCH_PGID=""

# Skip reason set by validate_issue_for_processing(); read by process_issue()
# to log and record why an issue was skipped in status.json.
_SKIP_REASON=""

# Out-of-band preflight-skip signal set by process_issue() when
# validate_issue_for_processing() rejects an issue. process_issue() still
# returns 0 for a preflight skip (so consecutive_failures / the circuit
# breaker are unaffected — see issue #690), but callers need a way to tell
# a genuine "processed successfully" 0 apart from a "skipped without ever
# running" 0. Reset to false at the top of every process_issue() call; read
# by the caller immediately after process_issue() returns.
_PREFLIGHT_SKIPPED=false

# Epic-scope signal set by validate_issue_for_processing() when an issue is
# flagged as epic-scope (see EPIC_SCOPE_MAX_TASKS). Epic issues concentrate
# spend, so they are routed to split-first (skipped from a wholesale run)
# rather than implemented in a single expensive pass. Empty when not epic.
_EPIC_SCOPE=""

# Out-of-band terminal-status signal set by process_issue() (issue #809),
# mirroring the _PREFLIGHT_SKIPPED pattern above. process_issue() returns 0
# for several non-success terminal states (already_implemented,
# merge_blocked, budget_exceeded, api_error) so they stay out of
# consecutive_failures / the circuit breaker, but callers still need to tell
# those apart from a genuine success when emitting telemetry. Reset to "" at
# the top of every
# process_issue() call, set at each non-success return, and read by the
# caller immediately after process_issue() returns — before any other
# process_issue() invocation overwrites it.
_TERMINAL_STATUS=""

# API status and stage of an API-error halt (issue #949), set by
# process_issue() alongside _TERMINAL_STATUS=api_error and read by
# halt_on_api_error().
_API_ERROR_DETAIL=""

# Skip reason + merged-PR number set by check_issue_resolved_upstream();
# read by the batch loop immediately after the call. Kept separate from
# _SKIP_REASON (owned by validate_issue_for_processing()) so the two
# unrelated preflight gates never stomp on the same global.
_UPFRONT_SKIP_REASON=""
_UPFRONT_SKIP_PR=""

# Epic-scope task-count threshold: an issue whose body carries more than this
# many open tasks is treated as epic-scope regardless of labels. Set
# generously so ordinary multi-task issues are not flagged. Env-configurable.
EPIC_SCOPE_MAX_TASKS="${EPIC_SCOPE_MAX_TASKS:-20}"

# Per-batch cumulative token/cost budget ceiling (issue #583).  A second
# circuit breaker alongside MAX_CONSECUTIVE_FAILURES: after every processed
# issue the running batch tally is compared against these ceilings, and a hard
# breach halts the loop with batch state `budget_exceeded` (exit code 2),
# mirroring the consecutive-failure breaker.  Defaults are NON-BREAKING: 0 (or
# empty) = disabled, so existing batches are unaffected until an operator opts
# in.  A soft breach at BATCH_BUDGET_SOFT_PCT% of a ceiling warns once first.
# Env-overridable for tuning and tests.
MAX_BATCH_TOKENS="${MAX_BATCH_TOKENS:-0}"
MAX_BATCH_COST_USD="${MAX_BATCH_COST_USD:-0}"
BATCH_BUDGET_SOFT_PCT="${BATCH_BUDGET_SOFT_PCT:-80}"

# Cumulative batch spend tally.  Summed after each process_issue from the same
# per-issue cost_summary the batch already records (see process_issue).  Read
# by check_batch_budget().  _BATCH_BUDGET_SOFT_WARNED latches the one-shot warn.
_BATCH_TOKENS_USED=0
_BATCH_COST_USED=0
_BATCH_BUDGET_SOFT_WARNED=0

# Timeouts and limits
readonly ISSUE_TIMEOUT=10800  # 180 minutes per issue
readonly MAX_CONSECUTIVE_FAILURES=3
readonly RATE_LIMIT_BUFFER=60  # Extra seconds to wait after rate limit reset
readonly RATE_LIMIT_DEFAULT_WAIT=3600  # Default 1 hour if we can't determine wait time
# Maximum depth for auto-implementing follow-up issues.
# Depth 1 = direct follow-ups of the primary batch issues.
# Depth 2 = follow-ups of follow-ups.  Values >= 2 are surfaced as
# warnings but NOT auto-implemented to prevent unbounded recursion.
readonly MAX_FOLLOWUP_DEPTH=1

# Terminal issue statuses: the issue's work is done and a resumed batch must
# not redo it. already_implemented is the legacy name of already_done. This is
# the only place the set is listed; jq filters take it as $terminal (from
# batch_terminal_statuses_json) and shell code calls is_terminal_status.
readonly BATCH_TERMINAL_STATUSES=(completed already_done already_implemented)

# Print BATCH_TERMINAL_STATUSES as a JSON array for `jq --argjson terminal`.
batch_terminal_statuses_json() {
	printf '%s\n' "${BATCH_TERMINAL_STATUSES[@]}" | jq -R . | jq -sc .
}

# is_terminal_status <status> — true when the status is in the terminal set.
is_terminal_status() {
	local status="$1"
	local terminal
	for terminal in "${BATCH_TERMINAL_STATUSES[@]}"; do
		[[ "$status" == "$terminal" ]] && return 0
	done
	return 1
}

# =============================================================================
# ARGUMENT PARSING
# =============================================================================

MANIFEST=""
ISSUES=""
BRANCH=""
AGENT=""
ENRICH_FOLLOWUPS=false
ENRICH_ALL_NEEDS_EXPLORE=false
IMPLEMENT_FOLLOWUPS=false

usage() {
    echo "Usage: $0 --manifest <path>"
    echo "       $0 --issues \"123,124,125\" --branch \"test\""
    echo "       $0 --manifest <path> --agent react-frontend-developer"
    echo ""
    echo "Options:"
    echo "  --manifest <path>   Path to manifest.json with issues and branch"
    echo "  --issues <list>     Comma-separated list of issue numbers"
    echo "  --branch <name>     Base branch for PRs"
    echo "  --agent <name>      Agent for implement-issue stage (optional)"
    echo "  --enrich-followups  After batch, enrich needs-explore issues created"
    echo "                      during this run (calls /enrich-issue on each)"
    echo "  --enrich-all-needs-explore"
    echo "                      After batch, enrich ALL open needs-explore issues"
    echo "                      regardless of creation time (implies --enrich-followups)"
    echo "  --no-enrich-followups"
    echo "                      Disable auto-enrichment of needs-explore follow-up"
    echo "                      issues (overrides the default-on behaviour)"
    echo "  --implement-followups"
    echo "                      After batch, auto-implement follow-up issues created"
    echo "                      during this run as a second wave (implies"
    echo "                      --enrich-followups so needs-explore issues are"
    echo "                      enriched before implementation)"
    echo "  --no-implement-followups"
    echo "                      Disable auto-implementation of follow-up issues"
    echo "                      (overrides --implement-followups)"
    echo ""
    echo "Available agents:"
    echo "  react-frontend-developer        React, Next.js, shadcn/ui, Tailwind"
    echo "  fastify-backend-developer        TypeScript, Fastify, routes, services"
    echo "  (none specified)                Default claude behavior"
    echo ""
    echo "Note: process-pr stage always uses code-reviewer agent"
    exit 3
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --manifest)
            [[ -n "${2:-}" ]] || { echo "ERROR: --manifest requires a value" >&2; exit 3; }
            MANIFEST="$2"
            shift 2
            ;;
        --issues)
            [[ -n "${2:-}" ]] || { echo "ERROR: --issues requires a value" >&2; exit 3; }
            ISSUES="$2"
            shift 2
            ;;
        --branch)
            [[ -n "${2:-}" ]] || { echo "ERROR: --branch requires a value" >&2; exit 3; }
            BRANCH="$2"
            shift 2
            ;;
        --agent)
            [[ -n "${2:-}" ]] || { echo "ERROR: --agent requires a value" >&2; exit 3; }
            AGENT="$2"
            shift 2
            ;;
        --enrich-followups)
            ENRICH_FOLLOWUPS=true
            shift
            ;;
        --no-enrich-followups)
            ENRICH_FOLLOWUPS=false
            shift
            ;;
        --enrich-all-needs-explore)
            ENRICH_FOLLOWUPS=true
            ENRICH_ALL_NEEDS_EXPLORE=true
            shift
            ;;
        --implement-followups)
            IMPLEMENT_FOLLOWUPS=true
            ENRICH_FOLLOWUPS=true
            shift
            ;;
        --no-implement-followups)
            IMPLEMENT_FOLLOWUPS=false
            shift
            ;;
        --help|-h)
            usage
            ;;
        *)
            echo "Unknown option: $1"
            usage
            ;;
    esac
done

# Load from manifest if provided
if [[ -n "$MANIFEST" ]]; then
    if [[ ! -f "$MANIFEST" ]]; then
        echo "ERROR: Manifest file not found: $MANIFEST"
        exit 3
    fi
    ISSUES=$(jq -r '.issues | join(",")' "$MANIFEST")
    BRANCH=$(jq -r '.base_branch' "$MANIFEST")
    # Load agent from manifest if not specified on command line
    if [[ -z "$AGENT" ]]; then
        AGENT=$(jq -r '.agent // empty' "$MANIFEST")
    fi
fi

if [[ -z "$ISSUES" || -z "$BRANCH" ]]; then
    echo "ERROR: Must provide --manifest or both --issues and --branch"
    usage
fi

# Convert comma-separated to array
IFS=',' read -ra ISSUE_ARRAY <<< "$ISSUES"

# Load schemas as single-line JSON for CLI
# Note: implement-issue now uses its own orchestrator script with separate schemas
if [[ ! -f "$SCHEMA_DIR/process-pr.json" ]]; then
    echo "ERROR: Schema not found: $SCHEMA_DIR/process-pr.json"
    exit 3
fi

PROCESS_SCHEMA=$(jq -c . "$SCHEMA_DIR/process-pr.json")

# =============================================================================
# LOCKING
# =============================================================================

acquire_lock() {
    mkdir -p "$(dirname "$LOCK_FILE")"

    if [[ -f "$LOCK_FILE" ]]; then
        local lock_pid
        lock_pid=$(cat "$LOCK_FILE" 2>/dev/null)
        if [[ -n "$lock_pid" ]] && kill -0 "$lock_pid" 2>/dev/null; then
            echo "ERROR: Another batch is running (PID: $lock_pid)"
            echo "Lock file: $LOCK_FILE"
            echo "If stale, remove manually: rm $LOCK_FILE"
            exit 3
        fi
        echo "Removing stale lock file (PID $lock_pid not running)"
        rm -f "$LOCK_FILE"
    fi

    echo $$ > "$LOCK_FILE"
}

release_lock() {
    if [[ -f "$LOCK_FILE" ]] && [[ "$(cat "$LOCK_FILE" 2>/dev/null)" == "$$" ]]; then
        rm -f "$LOCK_FILE"
    fi
}

# cleanup_reexec_copy — remove the private re-exec snapshot created at
# startup (issue #775, AC4). Deletes the path recorded in the exported
# _BATCH_ORCHESTRATOR_REEXEC_COPY var rather than BASH_SOURCE[0]: even if
# `exec` itself ever failed to replace the process, that var still names
# only the private copy, never the real tracked script, so this can never
# delete the file out from under the batch. Silently no-ops when unset
# (never re-exec'd) or already removed.
cleanup_reexec_copy() {
    [[ -n "${_BATCH_ORCHESTRATOR_REEXEC_COPY:-}" ]] || return 0
    rm -f "$_BATCH_ORCHESTRATOR_REEXEC_COPY"
}

# mark_interrupted_if_active — record state "interrupted" in status.json when
# a signal ends a batch that was still live: this process holds the lock AND
# the recorded state is "running" or parked ("paused_on_pr"). Terminal states
# (completed*, circuit_breaker, budget_exceeded, ...) and a lock owned by
# another batch are left untouched. Never fails; returns 0 when it wrote
# "interrupted", 1 otherwise. With argument "exit" (EXIT trap, no signal
# seen) only "running" is rewritten: a normal exit parked on a PR keeps
# "paused_on_pr". Any other/no argument means a signal ended the batch.
mark_interrupted_if_active() {
	local mode="${1:-signal}"
	local holder=""
	local current=""

	[[ -f "$LOCK_FILE" ]] || return 1
	holder=$(cat "$LOCK_FILE" 2>/dev/null)
	[[ "$holder" == "$$" ]] || return 1
	[[ -f "$STATUS_FILE" ]] || return 1
	current=$(jq -r '.state // empty' "$STATUS_FILE" 2>/dev/null) \
		|| return 1

	case "$current" in
		running | paused_on_pr)
			if [[ "$current" == "paused_on_pr" && "$mode" == "exit" ]]; then
				return 1
			fi
			set_state "interrupted" 2>/dev/null || return 1
			return 0
			;;
	esac
	return 1
}

# cleanup — kill the active per-issue orchestrator process group (if any),
# release the lock file, and remove the re-exec private copy (if any).
# Called from both the TERM and EXIT traps so that a single signal to the
# batch always terminates the full orchestrator subtree and never leaks the
# temp snapshot, even on failure.
cleanup() {
    # Signal the per-issue group once: a second TERM would cut short the
    # orchestrator's own exit trap (#1067). Clear the id after signalling.
    if [[ -n "$ACTIVE_ORCH_PGID" ]]; then
        local pgid="$ACTIVE_ORCH_PGID"
        ACTIVE_ORCH_PGID=""
        kill -- -"$pgid" 2>/dev/null
    fi
    release_lock
    cleanup_reexec_copy
}

trap 'mark_interrupted_if_active; cleanup; exit 143' TERM
trap 'mark_interrupted_if_active exit; cleanup' EXIT
acquire_lock

# =============================================================================
# LOGGING
# =============================================================================

mkdir -p "$LOG_BASE"
LOG_FILE="$LOG_BASE/orchestrator.log"

log() {
    local msg="[$(date -Iseconds)] $*"
    printf '%s\n' "$msg" >> "$LOG_FILE"
    printf '%s\n' "$msg" >&2
}

log_error() {
    local msg="[$(date -Iseconds)] ERROR: $*"
    printf '%s\n' "$msg" >> "$LOG_FILE"
    printf '%s\n' "$msg" >&2
}

log_warn() {
    local msg="[$(date -Iseconds)] WARN: $*"
    printf '%s\n' "$msg" >> "$LOG_FILE"
    printf '%s\n' "$msg" >&2
}

# Log the running pipeline version and script dir, and WARN about conditions
# that make dispatched sessions run a different version than this batch:
#   - a stale PATH entry: another versioned plugin bin/ dir still on PATH
#     after pinning this version's bin/ first;
#   - a newer version sitting in the plugin cache (this run uses the old one).
# Advisory only: never fails the batch.
log_startup_environment() {
    local version root bin_dir entry newer my_name other_name
    local -a newer_versions=()
    local -a stale_bins=()
    version=$(pipeline_version 2>/dev/null) || version=""
    log "Pipeline version: ${version:-repo-local}" \
        "(script dir: $SCRIPT_DIR)"

    [[ -n "$version" ]] || return 0
    root=$(pipeline_plugin_root 2>/dev/null) || return 0
    bin_dir="$root/bin"
    my_name=$(jq -r '.name // empty' "$root/.claude-plugin/plugin.json" \
        2>/dev/null) || my_name=""

    local -a path_entries=()
    local -a removed_entries=()
    local -a leftover_bins=()
    # The "removed" warning names only what pipeline_pin_bin_first dropped.
    IFS=: read -r -a removed_entries <<< "${PIPELINE_PIN_REMOVED:-}"
    for entry in ${removed_entries[@]+"${removed_entries[@]}"}; do
        [[ -n "$entry" && "$entry" != "$bin_dir" ]] || continue
        stale_bins+=("$entry")
    done
    if ((${#stale_bins[@]} > 0)); then
        log_warn "Pipeline $version running; removed other-version bin" \
            "from PATH: ${stale_bins[*]}"
    fi

    # Other plugin bin dirs still on PATH after pinning were not removed.
    IFS=: read -r -a path_entries <<< "$PATH"
    for entry in "${path_entries[@]}"; do
        [[ -n "$entry" && "$entry" != "$bin_dir" ]] || continue
        [[ "$entry" == */bin && -f "${entry%/bin}/.claude-plugin/plugin.json" \
            && "${entry%/bin}" != "$root" ]] || continue
        # Warn only for another copy of this same plugin; a differently
        # named plugin's bin is legitimate. Unreadable name => stay silent.
        other_name=$(jq -r '.name // empty' \
            "${entry%/bin}/.claude-plugin/plugin.json" 2>/dev/null) || continue
        [[ -n "$my_name" && -n "$other_name" \
            && "$other_name" == "$my_name" ]] || continue
        leftover_bins+=("$entry")
    done
    if ((${#leftover_bins[@]} > 0)); then
        log_warn "Pipeline $version running; other plugin bin still" \
            "on PATH: ${leftover_bins[*]}"
    fi

    while IFS= read -r newer; do
        [[ -n "$newer" ]] && newer_versions+=("$newer")
    done < <(pipeline_newer_versions 2>/dev/null)
    if ((${#newer_versions[@]} > 0)); then
        log_warn "Newer pipeline version cached: ${newer_versions[*]}" \
            "(this batch runs $version); start a fresh session to use it"
    fi
}

# Mark an issue whose process-pr result carried permission denials but was
# reconciled as merged. Denials are the normal case for a stage that did its
# work, so this never changes status: it only sets follow_ups_unverified so
# the follow-up issues the stage may not have filed can be checked.
# Usage: mark_follow_ups_unverified <result_json> <issue_num> <pr_number>
mark_follow_ups_unverified() {
    local result_json="$1"
    local issue_num="$2"
    local pr_number="$3"
    local count

    count=$(printf '%s' "$result_json" |
        jq -r '(.permission_denials // []) | length' 2>/dev/null) || count=0
    [[ "$count" =~ ^[0-9]+$ ]] || count=0
    if ((count > 0)); then
        update_issue_field "$issue_num" "follow_ups_unverified" "true" "true"
        log_warn "Issue #$issue_num: PR #${pr_number:-?} merged but process-pr had $count permission denial(s); follow-up issues unverified"
    fi
}

# Log a WARN naming each tool denied in a claude result's permission_denials,
# followed by one line per denial naming its tool. A Bash denial shows the
# first line of the command cut to 160 characters; a denial without a command
# gets a line naming the tool alone. A denied Bash command naming an
# issue-creation call on ANY line is logged at ERROR: the issue was never
# created.
# Usage: warn_permission_denials <result_json> <stage> <issue_num>
warn_permission_denials() {
    local result_json="$1"
    local stage="$2"
    local issue_num="$3"
    local denials
    local tool
    local is_create
    local cmd_line
    local record
    local -a records=()

    denials=$(printf '%s' "$result_json" | jq -r '
        (.permission_denials // [])
        | map(.tool_name // "unknown") | join(", ")' 2>/dev/null) || denials=""
    if [[ -z "$denials" ]]; then
        return 0
    fi
    log_warn "Issue #$issue_num: $stage had permission_denials: $denials"

    # One tab-separated record per denial: tool, creation flag (any line of
    # the command names an issue-creation call), first line cut to 160 chars
    while IFS= read -r record; do
        records+=("$record")
    done < <(printf '%s' "$result_json" | jq -r '
        (.permission_denials // [])[]
        | (.tool_name // "unknown") as $tool
        | (if $tool == "Bash" then (.tool_input.command // "" | tostring)
           else "" end) as $cmd
        | [$tool,
           (if ($cmd | test("create-issue|create-followup-issue|gh issue create"))
            then "1" else "0" end),
           ($cmd | split("\n")[0] // "" | gsub("[\u0001-\u001f\u007f]"; " ") | .[0:160])]
        | join("\t")' 2>/dev/null)

    # ${arr[@]+...} guard: empty-array expansion fails on bash 3.2 (#1110)
    for record in ${records[@]+"${records[@]}"}; do
        IFS=$'\t' read -r tool is_create cmd_line <<< "$record"
        if [[ "$is_create" == "1" ]]; then
            log_error "Issue #$issue_num: $stage issue-creation denied: $tool: $cmd_line"
        elif [[ -n "$cmd_line" ]]; then
            log_warn "Issue #$issue_num: $stage denied $tool command: $cmd_line"
        else
            log_warn "Issue #$issue_num: $stage denied $tool"
        fi
    done
}

# =============================================================================
# STRUCTURED EVENT EMISSION
# =============================================================================
#
# emit_event <event_type> [key=value ...]
#
# Builds a JSON envelope with ts/run_id/event/stage and forwards it to
# event-emit.sh, which validates against schemas/pipeline-event.json and
# appends one JSONL line to $LOG_BASE/events.jsonl under flock.
#
# Design notes:
#   - Parallel to existing text logs: every text-log call site that maps to one
#     of the 8 event types (stage_start, stage_end, escalation, retry,
#     model_call, rate_limit_hit, schema_validation_fail, status_change) gets
#     a parallel emit_event call.  Text logs are retained verbatim for human
#     debugging — see issue #180.
#   - Safe-by-default: silently no-ops when event-emit.sh is missing or
#     LOG_BASE is unset (e.g. during early init or when the helper has not yet
#     landed in this branch).  A schema-invalid emit exits non-zero from
#     event-emit.sh but never crashes the orchestrator (stderr-redirected,
#     `|| true`).
#   - run_id is derived from the LOG_BASE basename which already encodes
#     issue+timestamp (e.g. "issue-180-20260502-183541").
emit_event() {
    local event_type="$1"
    shift

    # Parallel-task safety: if the helper hasn't been added yet (sub-issue
    # tasks land out of order), skip silently rather than break the pipeline.
    local emit_script="$SCRIPT_DIR/event-emit.sh"
    if [[ ! -x "$emit_script" ]]; then
        return 0
    fi

    # Skip if LOG_BASE isn't established yet (very early init paths).
    if [[ -z "${LOG_BASE:-}" ]]; then
        return 0
    fi

    local run_id="${LOG_BASE##*/}"

    local -a jq_args=(
        --arg ts "$(date -Iseconds)"
        --arg run_id "$run_id"
        --arg event "$event_type"
    )
    local filter='{ts: $ts, run_id: $run_id, event: $event}'

    local kv key value safe_key json_value
    for kv in "$@"; do
        # Support `key:=value` for JSON-typed values (numbers, booleans, null)
        # in addition to `key=value` for strings. Required because the schema
        # types fields like attempt/max_attempts/stage_attempt as integer.
        if [[ "$kv" == *":="* ]]; then
            key="${kv%%:=*}"
            value="${kv#*:=}"
            json_value=true
        else
            key="${kv%%=*}"
            value="${kv#*=}"
            json_value=false
        fi
        # Defensive: only allow alphanumeric/underscore in keys to keep the
        # generated jq filter safe.
        safe_key="${key//[^A-Za-z0-9_]/}"
        if [[ -z "$safe_key" ]]; then
            continue
        fi
        if $json_value; then
            jq_args+=(--argjson "$safe_key" "$value")
        else
            jq_args+=(--arg "$safe_key" "$value")
        fi
        filter+=" | .${safe_key} = \$${safe_key}"
    done

    local event_json
    event_json=$(jq -nc "${jq_args[@]}" "$filter" 2>/dev/null) || return 0

    LOG_DIR="$LOG_BASE" "$emit_script" "$event_json" >/dev/null 2>&1 || true
}

# =============================================================================
# STATUS FILE MANAGEMENT
# =============================================================================

init_status() {
    # Batch fingerprint (issue #781): scope resume preservation to the exact
    # batch that produced the prior status.json — same base branch and same
    # issue set. Without this, terminal state (completed/already_implemented)
    # was preserved for ANY matching issue number in a prior status.json, so
    # e.g. issue #42 completed in one batch and reopened into a later,
    # unrelated batch would silently inherit "completed" and get skipped.
    # Sorting the issue numbers makes the fingerprint independent of launch
    # order, so relaunching the same set in a different order still matches.
    local sorted_issues
    sorted_issues=$(printf '%s\n' "${ISSUE_ARRAY[@]}" \
        | sort -n -u | tr '\n' ',')
    local batch_fingerprint="${BRANCH}:${sorted_issues}"

    # Resume-awareness: when a status.json from a prior launch of this batch
    # exists, preserve per-issue terminal state (completed/already_implemented)
    # instead of resetting every issue to pending. Without this the
    # idempotency skip in the primary loop is dead code — each relaunch
    # would reset status to pending and re-run already-finished issues.
    #
    # Follow-up state is preserved too (issue #1270): status.json is the only
    # place sweep_implement_followups discovers follow-ups, and the skipped
    # completed parents never re-collect them. So is batch_started_at, which
    # keeps follow-ups filed before the halt inside the enrich sweep's window.
    local prior_rows="[]"
    local prior_started_at=""
    if [[ -f "$STATUS_FILE" ]]; then
        local prior_fingerprint
        prior_fingerprint=$(jq -r '.batch_fingerprint // empty' \
            "$STATUS_FILE" 2>/dev/null)
        if [[ "$prior_fingerprint" == "$batch_fingerprint" ]]; then
            prior_started_at=$(jq -r '.batch_started_at // empty' \
                "$STATUS_FILE" 2>/dev/null)
            # Carry over every prior row. Only terminal statuses survive;
            # the rest become pending so they re-run on resume. A row outside
            # the manifest is a follow-up row: its own follow_ups are depth-2,
            # so they move to deferred_follow_ups (issue #1281), which the
            # sweep never reads, or it would implement them.
            prior_rows=$(jq -c --arg manifest "${ISSUE_ARRAY[*]}" \
                --argjson terminal "$(batch_terminal_statuses_json)" '
                ($manifest | split(" ")) as $parents
                | [.issues[]?
                   | .number as $num
                   | ($parents | index($num) != null) as $is_parent
                   | {
                       number: $num,
                       is_parent: $is_parent,
                       status: (if (.status as $s | $terminal
                                    | index($s) != null)
                                then .status else "pending" end),
                       follow_ups:
                           (if $is_parent then .follow_ups // [] else [] end),
                       deferred_follow_ups:
                           (if $is_parent then []
                            else (.follow_ups // [])
                                + (.deferred_follow_ups // []) | unique
                            end)
                     }]' "$STATUS_FILE" 2>/dev/null) || prior_rows="[]"
            if [[ -z "$prior_rows" ]]; then
                prior_rows="[]"
            fi
        elif [[ -z "$prior_fingerprint" ]]; then
            # An ABSENT fingerprint is not evidence of a different batch — it
            # is a status.json written by a pipeline-core older than #781,
            # which recorded none. Reporting it as a "mismatch" would state
            # something unknowable, so it gets its own line.
            #
            # It still resets rather than preserving, and deliberately so: the
            # failure modes are asymmetric. Resetting reprocesses an issue that
            # was already done (wasteful, safe). Preserving on unverifiable
            # provenance is exactly the #781 defect — silently skipping work
            # that should run. This costs one non-resumed batch per consumer,
            # once, on the upgrade that introduces fingerprints.
            log "Prior status.json carries no batch fingerprint (written" \
                "before #781); cannot verify it belongs to this batch, so" \
                "resetting all issues to pending instead of resuming"
        else
            log "Batch fingerprint mismatch: prior status.json is from a" \
                "different batch (base branch or issue set changed);" \
                "resetting all issues to pending instead of resuming"
        fi
    fi

    # A resume keeps the first launch's start time. A fresh batch, or a prior
    # status.json that recorded none, uses this launch's.
    local now
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    BATCH_START_TIME="${prior_started_at:-${BATCH_START_TIME:-$now}}"

    # Manifest issues first, then any follow-up rows from the prior launch.
    local -a row_numbers=("${ISSUE_ARRAY[@]}")
    local issue
    while IFS= read -r issue; do
        [[ -n "$issue" ]] && row_numbers+=("$issue")
    done < <(printf '%s' "$prior_rows" \
        | jq -r '.[] | select(.is_parent | not) | .number')

    local issues_json="[]"
    for issue in "${row_numbers[@]}"; do
        local prior
        prior=$(printf '%s' "$prior_rows" \
            | jq -c --arg num "$issue" 'map(select(.number == $num))
                | first // {status: "pending", follow_ups: [],
                    deferred_follow_ups: []}')
        issues_json=$(printf '%s' "$issues_json" \
            | jq --arg num "$issue" --argjson prior "$prior" '. + [{
            "number": $num,
            "status": $prior.status,
            "stage": null,
            "pr": null,
            "session_id": null,
            "error": null,
            "follow_ups": $prior.follow_ups,
            "deferred_follow_ups": $prior.deferred_follow_ups,
            "deploy_verify_failed": false,
            "started_at": null,
            "stage_started_at": null,
            "completed_at": null,
            "cost_usd": 0,
            "input_tokens": 0,
            "output_tokens": 0,
            "cache_read_tokens": 0,
            "cache_creation_tokens": 0
        }]')
    done

    local completed_count
    completed_count=$(printf '%s' "$issues_json" \
        | jq --argjson terminal "$(batch_terminal_statuses_json)" \
            '[.[] | select(.status as $s | $terminal
                           | index($s) != null)] | length')

    jq -n \
        --arg state "running" \
        --arg branch "$BRANCH" \
        --argjson total "${#row_numbers[@]}" \
        --argjson completed "$completed_count" \
        --argjson issues "$issues_json" \
        --arg log_dir "$LOG_BASE" \
        --arg fingerprint "$batch_fingerprint" \
        --arg started_at "$BATCH_START_TIME" \
        '{
            state: $state,
            base_branch: $branch,
            batch_fingerprint: $fingerprint,
            batch_started_at: $started_at,
            current_issue: null,
            progress: {
                total: $total,
                completed: $completed,
                failed: 0,
                skipped: 0,
                merge_blocked: 0,
                pending: ($total - $completed),
                in_progress: 0
            },
            issues: $issues,
            cost_summary: {
                total_cost_usd: ($issues | map(.cost_usd // 0) | add // 0),
                total_input_tokens:
                    ($issues | map(.input_tokens // 0) | add // 0),
                total_output_tokens:
                    ($issues | map(.output_tokens // 0) | add // 0),
                total_cache_read_tokens:
                    ($issues | map(.cache_read_tokens // 0) | add // 0),
                total_cache_creation_tokens:
                    ($issues | map(.cache_creation_tokens // 0) | add // 0)
            },
            rate_limit: {
                waiting: false,
                resume_at: null,
                session_id: null
            },
            last_update: (now | todate),
            log_dir: $log_dir
        }' > "$STATUS_FILE"

    if ((completed_count > 0)); then
        log "Resuming batch: preserved $completed_count completed issue(s)"
    fi
    log "Initialized status file: $STATUS_FILE"
}

update_issue_field() {
    local issue_num="$1"
    local field="$2"
    local value="$3"
    local is_json="${4:-false}"

    if [[ "$is_json" == "true" ]]; then
        jq --arg num "$issue_num" \
           --arg field "$field" \
           --argjson val "$value" \
           '(.issues[] | select(.number == $num))[$field] = $val |
            .last_update = (now | todate)' \
           "$STATUS_FILE" > "${STATUS_FILE}.tmp" && mv "${STATUS_FILE}.tmp" "$STATUS_FILE"
    else
        jq --arg num "$issue_num" \
           --arg field "$field" \
           --arg val "$value" \
           '(.issues[] | select(.number == $num))[$field] = $val |
            .last_update = (now | todate)' \
           "$STATUS_FILE" > "${STATUS_FILE}.tmp" && mv "${STATUS_FILE}.tmp" "$STATUS_FILE"
    fi
}

# Record follow-up issue numbers on an issue as the union of those already
# recorded and the new ones, so a re-run that reports an empty or different
# list never erases an earlier number (issue #1279).
# Usage: record_follow_ups <issue_num> <follow_ups_json_array>
record_follow_ups() {
    local issue_num="$1"
    local new="${2:-[]}"
    local merged

    merged=$(jq -c --arg num "$issue_num" --argjson new "$new" \
        '([.issues[] | select(.number == $num) | .follow_ups[]?] + $new)
         | unique' "$STATUS_FILE") || {
        log_warn "record_follow_ups: issue #${issue_num}:" \
            "rejected malformed follow_ups input: ${new:0:200}"
        return 1
    }
    update_issue_field "$issue_num" "follow_ups" "$merged" "true"
}

update_progress() {
    jq --argjson terminal "$(batch_terminal_statuses_json)" \
        '.progress.completed =
            ([.issues[] | select(.status as $s | $terminal
                | index($s) != null)] | length) |
        .progress.failed =
            ([.issues[] | select(.status == "failed")] | length) |
        .progress.skipped =
            ([.issues[] | select(.status == "skipped")] | length) |
        .progress.merge_blocked =
            ([.issues[] | select(.status == "merge_blocked")] | length) |
        .progress.in_progress =
            ([.issues[] | select(.status == "in_progress")] | length) |
        .progress.pending =
            ([.issues[] | select(.status == "pending")] | length) |
        .cost_summary.total_cost_usd =
            ([.issues[] | (.cost_usd // 0)] | add // 0) |
        .cost_summary.total_input_tokens =
            ([.issues[] | (.input_tokens // 0)] | add // 0) |
        .cost_summary.total_output_tokens =
            ([.issues[] | (.output_tokens // 0)] | add // 0) |
        .cost_summary.total_cache_read_tokens =
            ([.issues[] | (.cache_read_tokens // 0)] | add // 0) |
        .cost_summary.total_cache_creation_tokens =
            ([.issues[] | (.cache_creation_tokens // 0)] | add // 0) |
        .last_update = (now | todate)' \
        "$STATUS_FILE" > "${STATUS_FILE}.tmp" && mv "${STATUS_FILE}.tmp" "$STATUS_FILE"
}

set_current_issue() {
    local issue_num="$1"
    jq --arg num "$issue_num" '.current_issue = $num | .last_update = (now | todate)' \
        "$STATUS_FILE" > "${STATUS_FILE}.tmp" && mv "${STATUS_FILE}.tmp" "$STATUS_FILE"
}

set_rate_limit() {
    local waiting="$1"
    local resume_at="${2:-null}"
    local session_id="${3:-null}"

    if [[ "$resume_at" == "null" || -z "$resume_at" ]]; then
        resume_at="null"
    else
        resume_at="\"$resume_at\""
    fi

    if [[ "$session_id" == "null" || -z "$session_id" ]]; then
        session_id="null"
    else
        session_id="\"$session_id\""
    fi

    jq --argjson waiting "$waiting" \
       --argjson resume "$resume_at" \
       --argjson session "$session_id" \
       '.rate_limit = {waiting: $waiting, resume_at: $resume, session_id: $session} |
        .last_update = (now | todate)' \
       "$STATUS_FILE" > "${STATUS_FILE}.tmp" && mv "${STATUS_FILE}.tmp" "$STATUS_FILE"
}

set_state() {
    local state="$1"
    jq --arg state "$state" '.state = $state | .last_update = (now | todate)' \
        "$STATUS_FILE" > "${STATUS_FILE}.tmp" && mv "${STATUS_FILE}.tmp" "$STATUS_FILE"
}

# Stop the batch after a per-issue API-error halt (issue #949).  The next
# issue would run into the same error, so set batch state api_error and
# exit_code 2; the caller must start no further issue.  No failure is counted.
#
# Arguments:
#   $1 - the halted issue number
halt_on_api_error() {
    local issue_num="$1"

    log_error "API ERROR HALT: Claude API error" \
        "(${_API_ERROR_DETAIL:-status and stage unknown})" \
        "on issue #$issue_num. Stopping batch. Check the API status and" \
        "the CLI login, then resume."
    set_state "api_error"
    emit_event "batch_paused" "reason=api_error" "issue_num=$issue_num" \
        "consecutive_failures:=${consecutive_failures:-0}" \
        "max_failures:=$MAX_CONSECUTIVE_FAILURES"
    exit_code=2
}

# Check the cumulative per-batch token/cost budget ceiling (issue #583).
#
# Uses the running tally accumulated in _BATCH_TOKENS_USED / _BATCH_COST_USED
# after each process_issue (summed from every issue's cost_summary — the same
# per-issue accounting the batch already records).  Returns:
#   0 — within budget, OR only a soft breach (one-shot warning emitted, batch
#       continues)
#   1 — HARD breach: the caller halts the loop with state budget_exceeded
#
# Disabled (always returns 0) when both ceilings are unset/0, so existing
# batches are unaffected.  Mirrors the consecutive-failure circuit breaker.
check_batch_budget() {
    local max_tokens="${MAX_BATCH_TOKENS:-0}"
    local max_cost="${MAX_BATCH_COST_USD:-0}"
    local soft_pct="${BATCH_BUDGET_SOFT_PCT:-80}"
    local used_tokens="${_BATCH_TOKENS_USED:-0}"
    local used_cost="${_BATCH_COST_USED:-0}"

    # Disabled unless at least one ceiling is a positive value.
    if awk -v t="$max_tokens" -v c="$max_cost" \
        'BEGIN { exit !((t+0) <= 0 && (c+0) <= 0) }'; then
        return 0
    fi

    local verdict
    verdict=$(awk -v ut="$used_tokens" -v uc="$used_cost" \
        -v mt="$max_tokens" -v mc="$max_cost" -v sp="$soft_pct" '
        BEGIN {
            hard = 0; soft = 0;
            if (mt + 0 > 0) {
                if (ut + 0 >= mt + 0) hard = 1;
                else if (ut + 0 >= (mt + 0) * (sp + 0) / 100) soft = 1;
            }
            if (mc + 0 > 0) {
                if (uc + 0 >= mc + 0) hard = 1;
                else if (uc + 0 >= (mc + 0) * (sp + 0) / 100) soft = 1;
            }
            if (hard) print "hard";
            else if (soft) print "soft";
            else print "ok";
        }')

    case "$verdict" in
        hard)
            log_error "BATCH BUDGET CEILING:" \
                "tokens=${used_tokens}/${max_tokens}" \
                "cost=\$${used_cost}/\$${max_cost} —" \
                "stopping batch (budget_exceeded)."
            return 1
            ;;
        soft)
            if (( ${_BATCH_BUDGET_SOFT_WARNED:-0} == 0 )); then
                _BATCH_BUDGET_SOFT_WARNED=1
                log_warn "Batch budget soft threshold reached (${soft_pct}%):" \
                    "tokens=${used_tokens}/${max_tokens}" \
                    "cost=\$${used_cost}/\$${max_cost}."
            fi
            return 0
            ;;
        *)
            return 0
            ;;
    esac
}

# =============================================================================
# RATE LIMIT DETECTION
# =============================================================================

detect_rate_limit() {
    local output="$1"
    local exit_code="${2:-0}"

    # Check structured output first (most reliable)
    local status
    status=$(printf '%s' "$output" | jq -r '.structured_output.status // empty' 2>/dev/null)

    # If structured output shows success, definitively NOT rate limited
    if [[ "$status" == "success" || "$status" == "merged" || "$status" == "changes_requested" ]]; then
        return 1
    fi

    # If structured output explicitly says rate_limit
    if [[ "$status" == "rate_limit" ]]; then
        return 0
    fi

    # Structured API error fields: usage_limit_reached or HTTP 429
    if printf '%s' "$output" | jq -e '
        (.is_error == true) and (
            ((.api_error_status // null) | tostring) == "429"
            or ((.api_error // null) | tostring
                | test("usage_limit_reached"))
        )
    ' >/dev/null 2>&1; then
        return 0
    fi

    # Only check text patterns if structured output is empty/error (fallback detection)
    # Check result text for rate limit indicators
    local result
    result=$(printf '%s' "$output" | jq -r '.result // empty' 2>/dev/null)
    if echo "$result" | grep -qiE 'rate.limit|429|too many requests|quota.exceeded|secondary rate'; then
        return 0
    fi

    # Check raw output only if JSON parsing failed (no valid structured_output)
    # Use word boundaries to avoid matching field names like "rate_limit" in JSON
    if [[ -z "$status" ]]; then
        if echo "$output" | grep -qiE '\brate limit\b|HTTP 429|\btoo many requests\b|quota exceeded'; then
            return 0
        fi
    fi

    return 1
}

# _wait_until_reset — parse "resets 3pm (America/New_York)" or
# "resets 3:30pm" from the text and print seconds until that wall-clock
# time. An unknown or missing zone falls back to local time. Prints nothing
# when no parseable time is present. A reset that passed less than an hour
# ago prints 0; an older one is taken to mean the same time tomorrow.
_wait_until_reset() {
    local text="$1"
    local re='[Rr]esets?[[:space:]]+(at[[:space:]]+)?([0-9]{1,2})(:([0-9]{2}))?[[:space:]]*([AaPp][Mm])([[:space:]]*\(([^)]*)\))?'
    [[ "$text" =~ $re ]] || return 0

    local hour="${BASH_REMATCH[2]}"
    local min="${BASH_REMATCH[4]:-00}"
    local ampm
    ampm=$(printf '%s' "${BASH_REMATCH[5]}" | tr '[:upper:]' '[:lower:]')
    local zone="${BASH_REMATCH[7]}"

    hour=$((10#$hour))
    min=$((10#$min))
    ((hour >= 1 && hour <= 12 && min <= 59)) || return 0
    ((hour == 12)) && hour=0
    [[ "$ampm" == pm ]] && hour=$((hour + 12))

    local -a tz_env=()
    if [[ "$zone" =~ ^[A-Za-z0-9_+/-]+$ && "$zone" != /* && "$zone" != *..* ]]; then
        local zdir
        for zdir in /usr/share/zoneinfo /usr/lib/zoneinfo /var/db/timezone/zoneinfo; do
            if [[ -f "$zdir/$zone" ]]; then
                tz_env=(env "TZ=$zone")
                break
            fi
        done
    fi

    local now_h now_m now_s
    read -r now_h now_m now_s < <(${tz_env[@]+"${tz_env[@]}"} date '+%H %M %S')
    local now_secs=$((10#$now_h * 3600 + 10#$now_m * 60 + 10#$now_s))
    local target=$((hour * 3600 + min * 60))
    local delta=$((target - now_secs))

    # Normalise to seconds-ahead on a 24h clock, then treat a reset that
    # passed under an hour ago as 0. Doing this after wrapping keeps it
    # correct across midnight (now 00:30, reset "11:45pm").
    ((delta < 0)) && delta=$((delta + 86400))
    ((delta > 86400 - 3600)) && delta=0
    printf '%s\n' "$delta"
}

extract_wait_time() {
    local output="$1"
    local result
    result=$(printf '%s' "$output" | jq -r '.result // empty' 2>/dev/null)

    # Combine result and raw output for searching
    local search_text="$result $output"

    # Try to find retry-after seconds
    local retry_after
    retry_after=$(echo "$search_text" | grep -oiE 'retry.after[^0-9]*([0-9]+)' | grep -oE '[0-9]+' | head -1)
    if [[ -n "$retry_after" ]] && (( retry_after > 0 )); then
        echo "$retry_after"
        return
    fi

    # Try to find "wait X minutes/hours"
    local wait_mins
    wait_mins=$(echo "$search_text" | grep -oiE 'wait[^0-9]*([0-9]+)[^0-9]*min' | grep -oE '[0-9]+' | head -1)
    if [[ -n "$wait_mins" ]] && (( wait_mins > 0 )); then
        echo $((wait_mins * 60))
        return
    fi

    local wait_hours
    wait_hours=$(echo "$search_text" | grep -oiE 'wait[^0-9]*([0-9]+)[^0-9]*hour' | grep -oE '[0-9]+' | head -1)
    if [[ -n "$wait_hours" ]] && (( wait_hours > 0 )); then
        echo $((wait_hours * 3600))
        return
    fi

    # Try "resets <time> (<zone>)" — seconds until the next wall-clock reset
    local reset_wait
    reset_wait=$(_wait_until_reset "$search_text")
    if [[ -n "$reset_wait" ]]; then
        echo "$reset_wait"
        return
    fi

    # Default to configured wait time
    echo "$RATE_LIMIT_DEFAULT_WAIT"
}

# =============================================================================
# COMPOSITION ROUTING
# =============================================================================
#
# dispatch_composition routes a claude invocation to one of two subprocess
# paths:
#
#   1. isolated  (isolated=true)  — worktree-isolated subprocess with
#      --dangerously-skip-permissions.  Used for implementation tasks that
#      need to modify files in a fresh git worktree.
#
#   2. standard  (isolated=false) — plain subprocess WITHOUT
#      --dangerously-skip-permissions.  Used for decision/review tasks like
#      process-pr that orchestrate via interactive tools.
#
# ARCHITECTURAL CONSTRAINT: bash cannot invoke the Skill tool.
# The Skill tool is a Claude Code API feature available only inside a Claude
# session; it cannot be called from a bash subprocess.  Both paths therefore
# call `claude -p` as a child process — the distinction is only in which
# permission flags are forwarded.  Any "skill-tool path" naming in prior
# versions of this file was aspirational and has been removed to avoid
# confusion.
#
# Usage:
#   dispatch_composition "<prompt>" [isolated] [extra claude args...]
#
# Arguments:
#   prompt   — slash-command prompt (e.g. "/process-pr 1 2 main")
#   isolated — "true" for isolated subprocess, "false"/omitted for standard
#   ...      — additional flags forwarded to the claude invocation
#
# Kill-switch: COMPOSITION_BACKEND env var overrides auto-routing.
#   subprocess — always use isolated subprocess path
#   skill      — always use standard (non-sandboxed) subprocess path
#                NOTE: "skill" is a legacy name; it does NOT invoke the Skill
#                tool.  It selects the standard subprocess without
#                --dangerously-skip-permissions.
#   (unset)    — auto-route based on the isolated argument

dispatch_composition() {
	local prompt="$1"
	local isolated="${2:-false}"
	local -a extra_args=()
	if (( $# > 2 )); then
		shift 2
		extra_args=("$@")
	fi

	local backend
	if [[ -n "${COMPOSITION_BACKEND:-}" ]]; then
		case "$COMPOSITION_BACKEND" in
			subprocess|skill)
				backend="$COMPOSITION_BACKEND"
				;;
			*)
				printf 'ERROR: unknown COMPOSITION_BACKEND value: %s\n' \
					"$COMPOSITION_BACKEND" >&2
				return 1
				;;
		esac
	elif [[ "$isolated" == "true" ]]; then
		backend="subprocess"
	else
		backend="skill"
	fi

	case "$backend" in
		subprocess)
			run_composition_subprocess "$prompt" "${extra_args[@]+"${extra_args[@]}"}"
			;;
		# "skill" is the legacy kill-switch value; routes to the standard
		# (non-sandboxed) subprocess path.  See ARCHITECTURAL CONSTRAINT note
		# above.
		skill)
			run_composition_standard "$prompt" "${extra_args[@]+"${extra_args[@]}"}"
			;;
	esac
}

# process_pr_allowed_tools — print the --allowedTools value for process-pr.
#
# process-pr runs non-interactively; without an explicit allowlist, gh, the
# platform scripts, and jq calls are blocked by the permission system.
# Prints a single comma-separated string (stdout only, no logging).
process_pr_allowed_tools() {
	local -a tools=(
		'Bash(gh *)'
		'Bash(*/pipeline-core/*/scripts/platform/*)'
		'Bash(pipeline-core-platform-dir*)'
		'Bash(pipeline-core-create-followup-issue*)'
		'Bash(*/pipeline-core/*/scripts/create-followup-issue.sh*)'
		'Bash(.claude/scripts/create-followup-issue.sh*)'
		'Bash(.claude/scripts/*)'
		'Bash(jq *)'
		'Read'
		'Grep'
		'Glob'
	)
	# Guard: an empty PLATFORM_DIR would yield Bash(/*), allowing any
	# absolute-path command.
	if [[ -n "${PLATFORM_DIR:-}" ]]; then
		tools+=("Bash($PLATFORM_DIR/*)")
	fi
	local IFS=,
	printf '%s' "${tools[*]}"
}

# context_mode_claude_args — print the claude(1) MCP flags for this arm.
#
# The ab-harness exports CONTEXT_MODE_ENABLED per arm (0 = control,
# 1 = treatment) so the two arms differ ONLY in whether the context-mode
# MCP plugin is active.  This translates that env var into claude flags;
# without it both arms invoke claude identically and the A/B experiment is a
# no-op — the original bug in issue #542.
#
#   CONTEXT_MODE_ENABLED=1   treatment: print nothing — the context-mode MCP
#                            plugin loads normally from the user's Claude
#                            config, so the arm runs WITH it enabled.
#   CONTEXT_MODE_ENABLED=0   control: print --strict-mcp-config so claude
#   (or unset)               ignores all externally configured MCP servers,
#                            suppressing the context-mode plugin so the arm
#                            runs WITHOUT it.
#
# Prints one flag per line (nothing for treatment); callers read the output
# into an array and splice it into the claude argv.  Pure: stdout only, no
# logging, so command substitution stays clean.
context_mode_claude_args() {
	if [[ "${CONTEXT_MODE_ENABLED:-0}" == "1" ]]; then
		return 0
	fi
	printf '%s\n' "--strict-mcp-config"
}

# run_composition_subprocess — invoke a skill as a worktree-isolated subprocess.
# Used for skills that require git worktree isolation (e.g. implement-issue).
run_composition_subprocess() {
	local prompt="$1"
	shift
	log "Composition dispatch → subprocess: $prompt"
	local -a ctx_args=()
	local _flag
	while IFS= read -r _flag; do
		[[ -n "$_flag" ]] && ctx_args+=("$_flag")
	done < <(context_mode_claude_args)
	timeout "$ISSUE_TIMEOUT" env -u CLAUDECODE claude -p "$prompt" \
		--dangerously-skip-permissions \
		--output-format json \
		${ctx_args[@]+"${ctx_args[@]}"} \
		"$@" \
		2>&1
}

# run_composition_standard — invoke claude as a standard (non-sandboxed) subprocess.
# Used for decision/review skills that do not require worktree isolation
# (e.g. process-pr, plan, review).
#
# ARCHITECTURAL CONSTRAINT: bash cannot invoke the Skill tool.
# This function is the successor to the former run_composition_skill(); it was
# renamed because the old name implied a Skill-tool invocation, which bash
# subprocesses cannot perform.  The implementation is a plain `claude -p`
# call — identical to run_composition_subprocess() except that it omits
# --dangerously-skip-permissions, allowing the spawned session to use
# interactive tools and AskUserQuestion.
#
# Output format is not forced here — callers that need structured JSON must
# pass --output-format json (and --json-schema) explicitly.
run_composition_standard() {
	local prompt="$1"
	shift
	log "Composition dispatch → standard: $prompt"
	local -a ctx_args=()
	local _flag
	while IFS= read -r _flag; do
		[[ -n "$_flag" ]] && ctx_args+=("$_flag")
	done < <(context_mode_claude_args)
	timeout "$ISSUE_TIMEOUT" env -u CLAUDECODE claude -p "$prompt" \
		${ctx_args[@]+"${ctx_args[@]}"} \
		"$@" \
		2>&1
}

# =============================================================================
# ISSUE PROCESSING
# =============================================================================

# revalidate_issue_after_enrich <issue_num>
#
# Re-fetch the issue body after an inline /enrich-issue run and re-check it
# against assert_issue_valid. Enrichment can return rc=0 while still leaving a
# body that fails structural validation; without this gate the orchestrator
# would proceed to spin up implement-issue on an unparseable issue.
#
# Returns:
#   0 — body now passes assert_issue_valid (proceed)
#   1 — body was successfully re-fetched but is still invalid (skip)
#
# A gh re-fetch failure (network/auth error) is treated as non-fatal: the
# function returns 0 so the orchestrator's own validation acts as the safety
# net — mirroring validate_issue_for_processing's gh-failure policy.
revalidate_issue_after_enrich() {
	local issue_num="$1"

	local issue_json
	issue_json=$(gh issue view "$issue_num" --json body \
		2>/dev/null) || return 0
	[[ -z "$issue_json" ]] && return 0

	local body
	body=$(printf '%s' "$issue_json" \
		| jq -r '.body // ""' 2>/dev/null) || return 0

	assert_issue_valid "$body" 2>/dev/null
}

# check_issue_resolved_upstream <issue_num>
#
# Up-front skip gate: has this issue already been resolved on GitHub —
# specifically, is the issue itself closed? Complements the status.json
# idempotency check in the batch loop by querying live platform state
# before spinning up the orchestrator. Only active when GIT_HOST=github;
# any other host is treated as "not resolved" (returns 1).
#
# A merged PR on "feature/issue-<num>" is NOT, by itself, treated as
# resolution while the issue is still open — reopened, partially
# implemented, reverted, or the branch name reused are all possible.
# Skipping on that evidence alone would silently drop open work with no
# supported way to re-run it (see #771), so a warning is logged and the
# issue proceeds to normal processing instead.
#
# Opt-in override: SKIP_ON_MERGED_PR=1 (any non-empty value) restores the
# pre-#771 skip-on-merged-PR-alone behavior, for operators who rely on it.
#
# stateReason is fetched too: a REOPENED issue bypasses the grace window
# below entirely — a deliberate reopen means partial work, not a
# propagation lag, regardless of merge recency (#781).
#
# #781: a merged PR younger than MERGED_PR_GRACE_SECONDS (default 120s)
# still skips, since the pipeline closes an issue on PR merge and a very
# recent merge is likely just awaiting that close webhook. An older merge
# is stale evidence per #771 and the issue proceeds; a missing or
# unparseable mergedAt also proceeds — unknown age is never fresh.
#
# A gh failure (network error, unauthenticated) is non-fatal: the empty
# result falls through to "not resolved" so the orchestrator's own
# already_implemented detection remains the safety net.
#
# Returns:
#   0 — issue is already resolved; caller should skip processing. Sets
#       _UPFRONT_SKIP_REASON. _UPFRONT_SKIP_PR is set to the merged PR
#       number under SKIP_ON_MERGED_PR or the grace window, otherwise
#       empty.
#   1 — not resolved upstream; proceed with processing.
check_issue_resolved_upstream() {
	local issue_num="$1"
	_UPFRONT_SKIP_REASON=""
	_UPFRONT_SKIP_PR=""

	[[ "${GIT_HOST:-github}" == "github" ]] || return 1

	local issue_meta=""
	issue_meta=$(gh issue view "$issue_num" --json state,stateReason \
		--jq '(.state // "") + "\t" + (.stateReason // "")' \
		2>/dev/null) || true

	local issue_state="" issue_state_reason=""
	IFS=$'\t' read -r issue_state issue_state_reason <<< "$issue_meta"

	if [[ "$issue_state" == "CLOSED" ]]; then
		_UPFRONT_SKIP_REASON="already closed on GitHub"
		return 0
	fi

	# number,mergedAt fetched together; tab-joined output, same pattern
	# as issue_meta above.
	local pr_meta=""
	pr_meta=$(gh pr list --state merged \
		--head "feature/issue-$issue_num" \
		--json number,mergedAt \
		--jq '(.[0].number // "" | tostring) + "\t" + (.[0].mergedAt // "")' \
		2>/dev/null) || true

	local merged_pr="" merged_at=""
	IFS=$'\t' read -r merged_pr merged_at <<< "$pr_meta"

	if [[ -n "$merged_pr" ]]; then
		if [[ -n "${SKIP_ON_MERGED_PR:-}" ]]; then
			log "Issue #$issue_num: SKIP_ON_MERGED_PR is set" \
				"— treating merged PR #$merged_pr on" \
				"feature/issue-$issue_num as resolution"
			_UPFRONT_SKIP_REASON="PR #$merged_pr already merged"
			_UPFRONT_SKIP_PR="$merged_pr"
			return 0
		fi

		if [[ "$issue_state_reason" == "REOPENED" ]]; then
			log "Issue #$issue_num is open (stateReason:" \
				"REOPENED) with merged PR #$merged_pr on" \
				"feature/issue-$issue_num — processing" \
				"anyway instead of skipping (#771)"
			return 1
		fi

		local grace_seconds="${MERGED_PR_GRACE_SECONDS:-120}"
		local merged_epoch="" merge_age="" now_epoch=""
		merged_epoch=$(_iso_to_epoch "$merged_at") || merged_epoch=""
		if [[ -n "$merged_epoch" ]]; then
			# EPOCHSECONDS (bash 5+) preferred; date +%s covers
			# macOS system bash 3.2, matching _epoch_ms's fallback
			# pattern elsewhere in the pipeline.
			now_epoch="${EPOCHSECONDS:-$(date +%s)}"
			merge_age=$((now_epoch - merged_epoch))
		fi

		if [[ -n "$merge_age" ]] \
			&& ((merge_age >= 0 && merge_age < grace_seconds)); then
			log "Issue #$issue_num is open but PR #$merged_pr" \
				"merged ${merge_age}s ago on" \
				"feature/issue-$issue_num — within the" \
				"${grace_seconds}s grace window, skipping" \
				"pending close propagation (#781)"
			_UPFRONT_SKIP_REASON="PR #$merged_pr merged"
			_UPFRONT_SKIP_REASON+=" ${merge_age}s ago, pending close"
			_UPFRONT_SKIP_PR="$merged_pr"
			return 0
		fi

		log "Issue #$issue_num is open but PR #$merged_pr" \
			"already merged on feature/issue-$issue_num" \
			"— processing anyway instead of skipping (#771)"
	fi

	return 1
}

# _iso_to_epoch <iso8601-timestamp>
#
# Normalise an ISO-8601 timestamp to epoch seconds on stdout. Both forms in
# play here are handled: GitHub's UTC "2026-08-13T20:44:24Z" and the
# local-offset "2026-08-17T14:01:41+10:00" that `date -Iseconds` writes into
# status.json. Converting both to a common epoch is what makes them
# comparable — string-comparing the two ISO forms silently orders a "Z"
# stamp against a "+10:00" one by its printed digits, not its instant.
#
# GNU date parses ISO-8601 directly; BSD date (macOS) has no -d and wants an
# explicit format with a colon-less offset, so try GNU first and fall back to
# `date -j -f` — the same pattern the pipeline uses elsewhere.
#
# Prints nothing and returns 1 when the value is absent or unparseable, so a
# caller can tell "unknown" apart from "old".
_iso_to_epoch() {
	local ts="$1"
	[[ -n "$ts" && "$ts" != "null" ]] || return 1

	# Both "…Z" and "…+10:00" become "…+1000" for BSD date's %z.
	case "$ts" in
		*Z) ts="${ts%Z}+0000" ;;
	esac
	case "$ts" in
		*[+-][0-9][0-9]:[0-9][0-9])
			ts="${ts%:*}${ts##*:}"
			;;
	esac

	local epoch=""
	epoch=$(date -d "$ts" +%s 2>/dev/null) \
		|| epoch=$(date -j -f "%Y-%m-%dT%H:%M:%S%z" "$ts" +%s \
			2>/dev/null) \
		|| epoch=""

	case "$epoch" in
		'' | *[!0-9]*) return 1 ;;
	esac
	printf '%s\n' "$epoch"
}

# _merged_pr_within_run <issue_num> <merged_at>
#
# The single definition of "this run" for check_issue_pr_merged: a merged
# PR's mergedAt is compared against the issue's started_at window, with
# one tolerance and one accept-on-unknown rule (#985). A CLOSED issue is
# not evidence on its own, so only the merged-PR branch calls this.
#
# #817: bound failure-site reconciliation by merge time. #740's rationale
# holds only for a PR merged during the run that just executed. A PR merged
# days earlier is stale evidence about *prior* work, and accepting it records
# `completed` for a run that did nothing — silently skipping the real work in
# exactly the artefact an operator checks.
#
# The window opens at the issue's own `started_at` (written to status.json
# when the issue entered processing), less RECONCILE_SKEW_SECS of tolerance
# for clock skew between GitHub and the runner. That tolerance is generous
# against skew and still orders of magnitude tighter than the multi-day gaps
# observed on the failing batches.
#
# A missing or unparseable timestamp on either side accepts and logs a WARN:
# reconciliation must degrade toward #740's safety, never away from it, so a
# parse failure can never re-arm the circuit breaker #740 fixed.
#
# Returns:
#   0 — the merge falls inside this run's window, or is unknown; reconcile
#   1 — the merge predates this run; the reported failure stands
_merged_pr_within_run() {
	local issue_num="$1"
	local merged_at="$2"
	local tolerance="${RECONCILE_SKEW_SECS:-120}"

	local started_at=""
	if [[ -n "${STATUS_FILE:-}" && -f "${STATUS_FILE:-}" ]]; then
		started_at=$(jq -r --arg num "$issue_num" \
			'(.issues[] | select(.number == $num)
				| .started_at) // empty' \
			"$STATUS_FILE" 2>/dev/null) || started_at=""
	fi

	local started_epoch=""
	started_epoch=$(_iso_to_epoch "$started_at") || started_epoch=""
	if [[ -z "$started_epoch" ]]; then
		log_warn "issue #$issue_num has no parseable started_at" \
			"(\"$started_at\") — accepting the merged PR mergedAt" \
			"reconciliation unbounded (#817)"
		return 0
	fi

	local merged_epoch=""
	merged_epoch=$(_iso_to_epoch "$merged_at") || merged_epoch=""
	if [[ -z "$merged_epoch" ]]; then
		log_warn "issue #$issue_num has no parseable" \
			"merged PR mergedAt (\"$merged_at\") — accepting the" \
			"reconciliation unbounded (#817)"
		return 0
	fi

	local cutoff=$((started_epoch - tolerance))
	if ((merged_epoch >= cutoff)); then
		return 0
	fi
	return 1
}

# check_issue_pr_merged <issue_num>
#
# Post-hoc failure-site reconciliation (#740): a stage reported a failure —
# did the work in fact land anyway? Unlike the up-front gate above, a
# merged PR on "feature/issue-<num>" IS treated as resolution here, and
# without any opt-in override.
#
# The two gates differ because the evidence means different things at each
# site. Up front, a merged branch PR is stale evidence about *prior* work
# on a still-open issue (see check_issue_resolved_upstream). At a failure
# site it is evidence about the run that just executed: #740 exists
# precisely because process-pr merged a PR and then timed out before the
# issue-close propagated, leaving an OPEN issue with a merged branch PR.
# Requiring a CLOSED issue here would record `failed`, increment
# consecutive_failures and re-arm the circuit breaker #740 fixed.
#
# #817 bounds that evidence in time without reversing #740. "The run that
# just executed" was always the intent of the comment above; the code never
# enforced it, so a PR merged days ago reconciled a failure from a run that
# did nothing. The most recently merged PR is now selected (by mergedAt,
# rather than whichever the API happened to list first) and it reconciles
# only when it merged at or after this issue's `started_at` — see
# _merged_pr_within_run for the tolerance and the accept-on-unknown rule.
#
# A gh failure (network error, unauthenticated) is non-fatal: the empty
# result falls through to "not resolved" so the reported failure stands.
#
# Returns:
#   0 — the work landed; caller should record `completed`. Sets
#       _RECONCILE_REASON, and _RECONCILE_PR when a merged PR was found.
#   1 — not resolved; caller should record the failure as reported.
check_issue_pr_merged() {
	local issue_num="$1"
	_RECONCILE_REASON=""
	_RECONCILE_PR=""

	[[ "${GIT_HOST:-github}" == "github" ]] || return 1

	# "<state>\t<closedAt>" — tab-joined, same pattern as the up-front gate.
	local issue_meta="" issue_state="" closed_at=""
	issue_meta=$(gh issue view "$issue_num" --json state,closedAt \
		--jq '(.state // "") + "\t" + (.closedAt // "")' \
		2>/dev/null) || true
	IFS=$'\t' read -r issue_state closed_at <<< "$issue_meta"

	# #985: a CLOSED issue is NOT evidence on its own. implement-issue closes
	# the issue in an earlier stage of the same run (the #208 incident: closed
	# ~50s in), so bounding closedAt by the run start still excuses a
	# process-pr that did nothing. Only a PR merged inside the run counts
	# (below); #740's merge-then-timeout case reconciles via that PR.
	if [[ "$issue_state" == "CLOSED" ]]; then
		log "Issue #$issue_num: closed at $closed_at — a close alone" \
			"is not evidence the failing stage did the work (#985)"
	fi

	# "<number> <mergedAt>" for the most recently merged PR on the branch.
	local merged_row=""
	merged_row=$(gh pr list --state merged \
		--head "feature/issue-$issue_num" \
		--json number,mergedAt \
		--jq 'if length == 0 then empty else
			(sort_by(.mergedAt // "") | last
			| "\(.number) \(.mergedAt // "")") end' \
		2>/dev/null) || true
	if [[ -n "$merged_row" ]]; then
		local merged_pr="${merged_row%% *}"
		local merged_at=""
		if [[ "$merged_row" == *" "* ]]; then
			merged_at="${merged_row#* }"
		fi

		if _merged_pr_within_run "$issue_num" "$merged_at"; then
			_RECONCILE_REASON="PR #$merged_pr already merged"
			_RECONCILE_PR="$merged_pr"
			return 0
		fi

		log "Issue #$issue_num: most recently merged PR" \
			"#$merged_pr merged at $merged_at, before this run" \
			"began — stale evidence, the reported failure" \
			"stands (#817)"
	fi

	return 1
}

# validate_issue_for_processing <issue_num>
#
# Preflight check: verify the issue has a parseable "## Implementation Tasks"
# section and no blocking "needs-explore" label before spinning up the
# implement-issue orchestrator.
#
# Returns:
#   0 — issue is valid (or was enriched inline); proceed with processing
#   1 — issue must be skipped; sets _SKIP_REASON with a human-readable reason
#
# When ENRICH_FOLLOWUPS=true and a skip condition is detected, the function
# calls /enrich-issue <num> inline instead of returning 1. If enrichment
# fails, it falls back to returning 1 (skip).
#
# A gh failure (network/auth error) is treated as non-fatal: the function
# returns 0 so the orchestrator's own issue-validation logic acts as the
# safety net.

validate_issue_for_processing() {
	local issue_num="$1"
	_SKIP_REASON=""

	local issue_json
	issue_json=$(gh issue view "$issue_num" --json body,labels \
		2>/dev/null) || return 0
	[[ -z "$issue_json" ]] && return 0

	# -----------------------------------------------------------------
	# Check 1: blocking needs-explore label
	# -----------------------------------------------------------------
	local has_needs_explore
	has_needs_explore=$(printf '%s' "$issue_json" \
		| jq -r '[.labels[].name] | any(. == "needs-explore")' \
		2>/dev/null) || has_needs_explore="false"

	if [[ "$has_needs_explore" == "true" ]]; then
		if [[ "$ENRICH_FOLLOWUPS" == true ]]; then
			log "Preflight #$issue_num: needs-explore label" \
				"— enriching inline"
			local enrich_out enrich_rc
			enrich_out=$(dispatch_composition \
				"/enrich-issue $issue_num" false 2>&1)
			enrich_rc=$?
			if (( enrich_rc != 0 )); then
				log_warn \
					"Preflight #$issue_num: enrich-issue" \
					"failed (rc=$enrich_rc) — skipping"
				[[ -n "$enrich_out" ]] && \
					log_warn \
						"Preflight #$issue_num:" \
						"enrich output: $enrich_out"
				_SKIP_REASON="needs-explore label (enrich-issue failed)"
				return 1
			fi
			if ! revalidate_issue_after_enrich "$issue_num"; then
				log_warn \
					"Preflight #$issue_num: enriched but" \
					"body still invalid — skipping"
				_SKIP_REASON="needs-explore label (still invalid after enrich)"
				return 1
			fi
			log "Preflight #$issue_num: enriched inline — proceeding"
			return 0
		fi
		_SKIP_REASON="needs-explore label"
		return 1
	fi

	# -----------------------------------------------------------------
	# Check 1b: epic-scope flag — route oversized issues to split-first
	#
	# Epic-scope issues concentrate spend (claude-spend: 48 epic-scope runs
	# used 35% of tokens). Detect them at preflight — via an `epic`/
	# `epic-scope` label or an oversized body (more than EPIC_SCOPE_MAX_TASKS
	# open tasks in the Implementation Tasks section; AC checkboxes are not
	# counted) — set _EPIC_SCOPE, and route to split-first by
	# skipping the wholesale run so the issue is broken into sub-issues first.
	# -----------------------------------------------------------------
	_EPIC_SCOPE=""
	local has_epic_label epic_body epic_task_count
	has_epic_label=$(printf '%s' "$issue_json" \
		| jq -r '[.labels[].name] | any(. == "epic" or . == "epic-scope")' \
		2>/dev/null) || has_epic_label="false"
	epic_body=$(printf '%s' "$issue_json" \
		| jq -r '.body // ""' 2>/dev/null) || epic_body=""
	epic_task_count=$(printf '%s' "$epic_body" \
		| awk '
			/^#+[[:space:]]/ {
				in_tasks = ($0 ~ /^#+[[:space:]]+Implementation Tasks/)
				next
			}
			in_tasks && /^[[:space:]]*[-*] \[ \]/ { n++ }
			END { print n + 0 }
		' 2>/dev/null) || epic_task_count=0

	if [[ "$has_epic_label" == "true" ]] \
		|| (( epic_task_count > EPIC_SCOPE_MAX_TASKS )); then
		if [[ "$has_epic_label" == "true" ]]; then
			_EPIC_SCOPE="epic label"
		else
			_EPIC_SCOPE="oversized body ($epic_task_count tasks > $EPIC_SCOPE_MAX_TASKS)"
		fi
		log_warn "Preflight #$issue_num: epic-scope ($_EPIC_SCOPE)" \
			"— routing to split-first"
		_SKIP_REASON="epic-scope — split into sub-issues first ($_EPIC_SCOPE)"
		return 1
	fi

	# -----------------------------------------------------------------
	# Check 2: missing or unparseable ## Implementation Tasks section
	# -----------------------------------------------------------------
	local body
	body=$(printf '%s' "$issue_json" \
		| jq -r '.body // ""' 2>/dev/null) || body=""

	if ! printf '%s' "$body" | grep -q '## Implementation Tasks'; then
		if [[ "$ENRICH_FOLLOWUPS" == true ]]; then
			log "Preflight #$issue_num: missing ## Implementation Tasks" \
				"— enriching inline"
			local enrich_out enrich_rc
			enrich_out=$(dispatch_composition \
				"/enrich-issue $issue_num" false 2>&1)
			enrich_rc=$?
			if (( enrich_rc != 0 )); then
				log_warn \
					"Preflight #$issue_num: enrich-issue" \
					"failed (rc=$enrich_rc) — skipping"
				[[ -n "$enrich_out" ]] && \
					log_warn \
						"Preflight #$issue_num:" \
						"enrich output: $enrich_out"
				_SKIP_REASON="missing ## Implementation Tasks (enrich-issue failed)"
				return 1
			fi
			if ! revalidate_issue_after_enrich "$issue_num"; then
				log_warn \
					"Preflight #$issue_num: enriched but" \
					"body still invalid — skipping"
				_SKIP_REASON="missing ## Implementation Tasks (still invalid after enrich)"
				return 1
			fi
			log "Preflight #$issue_num: enriched inline — proceeding"
			return 0
		fi
		_SKIP_REASON="missing ## Implementation Tasks"
		return 1
	fi

	# -----------------------------------------------------------------
	# Check 3: structural validation for pipeline-autocreated bodies
	# and any body that already carries ## Implementation Tasks.
	# Non-pipeline issues without that section are not subject to
	# assert_issue_valid — they may use prose task formats.
	# -----------------------------------------------------------------
	if printf '%s' "$body" \
		| grep -qE '<!-- pipeline-autocreated -->|## Implementation Tasks'; then
		local valid_errs valid_rc
		valid_errs=$(assert_issue_valid "$body" 2>&1 >/dev/null)
		valid_rc=$?
		if (( valid_rc != 0 )); then
			while IFS= read -r diag_line; do
				[[ -n "$diag_line" ]] && \
					log_warn "Preflight #$issue_num: $diag_line"
			done <<< "$valid_errs"
			# Distinguish an unresolvable agents dir from a genuinely
			# malformed body (issue #631 AC3): if every diagnostic is an
			# "unknown agent" error AND the agents dir itself never
			# resolved, the body is fine — the environment can't see the
			# consumer's .claude/agents/. Enrichment cannot fix that, so
			# skip immediately with a distinct reason naming the real
			# cause instead of misleadingly blaming the body.
			if ! printf '%s' "$valid_errs" \
				| grep -qvE '^unknown agent: |^[[:space:]]*$' \
				&& ! issue_body_agents_dir_resolved; then
				log_warn "Preflight #$issue_num: agents directory" \
					"unresolvable — cannot validate agent names" \
					"(body itself is not malformed)"
				_SKIP_REASON="agents directory unresolvable (not a malformed body)"
				return 1
			fi
			if [[ "$ENRICH_FOLLOWUPS" == true ]] \
				&& printf '%s' "$body" \
					| grep -q '<!-- pipeline-autocreated -->'; then
				log "Preflight #$issue_num: body failed structural" \
					"validation — enriching inline"
				local enrich_out enrich_rc
				enrich_out=$(dispatch_composition \
					"/enrich-issue $issue_num" false 2>&1)
				enrich_rc=$?
				if (( enrich_rc != 0 )); then
					log_warn \
						"Preflight #$issue_num: enrich-issue" \
						"failed (rc=$enrich_rc) — skipping"
					[[ -n "$enrich_out" ]] && \
						log_warn \
							"Preflight #$issue_num:" \
							"enrich output: $enrich_out"
					_SKIP_REASON="body failed structural validation (enrich-issue failed)"
					return 1
				fi
				if ! revalidate_issue_after_enrich "$issue_num"; then
					log_warn \
						"Preflight #$issue_num: enriched but" \
						"body still invalid — skipping"
					_SKIP_REASON="body failed structural validation (still invalid after enrich)"
					return 1
				fi
				log "Preflight #$issue_num: enriched inline — proceeding"
				return 0
			fi
			_SKIP_REASON="body failed structural validation"
			return 1
		fi
	fi

	return 0
}

# pr_recovery_allowed <stuck_stage>
#
# Gate for the PR-exists recovery heuristic in process_issue().  That
# heuristic was written for one thing: the orchestrator being killed or
# crashing *after* PR creation but before set_final_state.  There, an
# existing PR really is evidence the work got far enough to be credited.
#
# At the merge stages the premise inverts (issue #848).  PR existence was
# never in doubt at merge_pr — the PR is precisely what the merge was refused
# *for*.  merge-mr.sh declines to merge a PR whose required check concluded in
# failure (platform/merge-mr.sh:107) and exits non-zero without ever calling
# `gh pr merge`; the orchestrator then sets state=error while current_stage is
# still merge_pr.  Recovering that as success hands off to /process-pr, which
# merges — laundering an explicit refusal into a merge, which is how a PR with
# a failing E2E check reached main.  merge_pr_timeout (set by
# _handle_merge_pr_timeout) is the same class: the merge was never confirmed
# either way, so an existing PR says nothing about whether it landed.
#
# Returns:
#   0 — the heuristic may upgrade this error exit to success
#   1 — recovery is declined; the caller must leave impl_status at "error"
# perform_scripted_merge <issue_num> <pr_number>
#
# Merges an approved PR from SHELL, via the platform wrapper, rather than
# leaving the merge to a model following a SKILL.md instruction (issue #853).
#
# process-pr used to merge internally: SKILL.md Step 4b told the model to run
# merge-mr.sh, but nothing bound it, so the guard that refuses a PR whose
# required check concluded in failure applied only if the model chose to go
# through it. #848 showed the cost — merge-mr.sh refused at 13:51 and the PR
# merged at 13:54 with a failing e2e check. Performing the merge here removes
# the model from the decision: merge-mr.sh is the only path, and its refusal
# is this function's failure.
#
# Globals:
#   PLATFORM_DIR
# Returns:
#   0 when merge-mr.sh merged the PR, 1 on any refusal or error
perform_scripted_merge() {
	local issue_num="$1" pr_number="$2"

	local merge_script="$PLATFORM_DIR/merge-mr.sh"
	if [[ ! -x "$merge_script" ]]; then
		log_error "Issue #$issue_num: merge wrapper not executable:" \
			"$merge_script — refusing to merge PR #$pr_number by any" \
			"other means"
		return 1
	fi

	log "Issue #$issue_num: merging PR #$pr_number via merge-mr.sh"
	if "$merge_script" "$pr_number"; then
		return 0
	fi

	# merge-mr.sh already explained itself on stderr (a failed check, a
	# conflict, or a mergeability timeout). Do not retry and do not fall back
	# to a direct merge — a refusal is a decision, not a transient error.
	log_error "Issue #$issue_num: merge-mr.sh declined to merge PR" \
		"#$pr_number — leaving it open"
	return 1
}

pr_recovery_allowed() {
	local stuck_stage="$1"

	case "$stuck_stage" in
		merge_pr|merge_pr_*) return 1 ;;
	esac

	return 0
}

process_issue() {
    local issue_num="$1"
    local issue_log="$LOG_BASE/issue-$issue_num.log"

    # Reset the out-of-band preflight-skip signal for this call. Callers
    # must read _PREFLIGHT_SKIPPED immediately after process_issue()
    # returns, before any other process_issue() invocation overwrites it.
    _PREFLIGHT_SKIPPED=false

    # Reset the out-of-band terminal-status signal for this call (issue
    # #809). Callers must read _TERMINAL_STATUS immediately after
    # process_issue() returns, before any other process_issue()
    # invocation overwrites it.
    _TERMINAL_STATUS=""

    log "=========================================="
    log "Starting issue #$issue_num"
    log "=========================================="
    emit_event "issue_start" "issue_num=$issue_num"

    # ---------------------------------------------------------------
    # Preflight: validate issue has parseable tasks and no blocking
    # labels before spinning up the implement-issue orchestrator.
    # A validation failure is non-fatal (returns 0 to the caller) so
    # it does NOT increment consecutive_failures or trigger the
    # circuit breaker. When ENRICH_FOLLOWUPS=true the issue is
    # enriched inline rather than skipped. _PREFLIGHT_SKIPPED is set
    # out-of-band (issue #690) so the caller can distinguish this from
    # a genuine success while the return code stays 0.
    # ---------------------------------------------------------------
    if ! validate_issue_for_processing "$issue_num"; then
        log_warn \
            "Skipping issue #$issue_num:" \
            "${_SKIP_REASON:-preflight validation failed}"
        update_issue_field "$issue_num" "status" "skipped"
        update_issue_field \
            "$issue_num" "error" \
            "${_SKIP_REASON:-preflight validation failed}"
        update_progress
        _PREFLIGHT_SKIPPED=true
        return 0
    fi

    set_current_issue "$issue_num"
    update_issue_field "$issue_num" "status" "in_progress"
    update_issue_field "$issue_num" "started_at" "$(date -Iseconds)"
    update_issue_field "$issue_num" "stage" "implement-issue"
    update_issue_field "$issue_num" "stage_started_at" "$(date -Iseconds)"
    update_progress

    # Set up feature branch for this issue
    local feature_branch="feature/issue-$issue_num"
    log "Setting up feature branch: $feature_branch"
    git checkout "$BRANCH" 2>/dev/null
    git pull --ff-only 2>/dev/null || true
    if git show-ref --verify --quiet "refs/heads/$feature_branch" 2>/dev/null; then
        git checkout "$feature_branch" 2>/dev/null
    else
        git checkout -b "$feature_branch" "$BRANCH" 2>/dev/null
    fi

    # -------------------------------------------------------------------------
    # IMPLEMENT-ISSUE (via orchestrator script)
    # -------------------------------------------------------------------------
    local issue_status_file="$LOG_BASE/issue-$issue_num-status.json"

    local -a agent_args=()
    if [[ -n "$AGENT" ]]; then
        agent_args=(--agent "$AGENT")
    fi

    log "Running: implement-issue-orchestrator.sh --issue $issue_num --branch $BRANCH ${agent_args[@]+"${agent_args[@]}"}"

    local impl_exit=0
    local orch_pgid=""

    # Named pipe: lets tee fan orchestrator output to log and stdout
    # while keeping the orchestrator in its own tracked process group.
    local orch_out_fifo="$LOG_BASE/issue-$issue_num-out.fifo"
    rm -f "$orch_out_fifo"
    mkfifo "$orch_out_fifo" || {
        log_error "mkfifo failed: $orch_out_fifo — cannot track pgid"
        return 1
    }

    printf '%s\n' "=== implement-issue output ===" >> "$issue_log"

    # tee reads from the fifo: writes to log file and stdout for live view.
    tee -a "$issue_log" < "$orch_out_fifo" &
    local tee_pid=$!

    # Launch orchestrator in its own process group via setsid so the batch
    # can terminate the entire subtree with one signal.
    # After setsid the new process is its own session leader: pid == pgid.
    setsid "$SCRIPT_DIR/implement-issue-orchestrator.sh" \
        --issue "$issue_num" \
        --branch "$BRANCH" \
        ${agent_args[@]+"${agent_args[@]}"} \
        --status-file "$issue_status_file" \
        > "$orch_out_fifo" 2>&1 &
    local orch_pid=$!
    orch_pgid=$orch_pid  # setsid: pid == pgid for the new session leader
    ACTIVE_ORCH_PGID=$orch_pgid  # expose to batch-level TERM/EXIT trap (#394)

    log "Orchestrator PID=$orch_pid PGID=$orch_pgid (issue #$issue_num)"

    wait "$orch_pid"
    impl_exit=$?

    # Flush tee before reading status file. The orchestrator has already
    # exited, so tee should drain promptly. If the writer never opened the
    # fifo (e.g. setsid failed before the redirect), tee blocks forever on
    # open(), so bound the wait and kill it after a grace period.
    local tee_wait="${TEE_FLUSH_TIMEOUT:-30}"
    if [[ ! "$tee_wait" =~ ^[0-9]+$ ]]; then
        log_warn "TEE_FLUSH_TIMEOUT='$tee_wait' is not a non-negative integer; using 30"
        tee_wait=30
    fi
    # Force base 10 so a leading zero (e.g. 08) is not parsed as octal.
    tee_wait=$((10#$tee_wait))
    local tee_waited=0
    while kill -0 "$tee_pid" 2>/dev/null && ((tee_waited < tee_wait)); do
        sleep 1
        ((tee_waited++))
    done
    if kill -0 "$tee_pid" 2>/dev/null; then
        log_error "tee (PID=$tee_pid) did not exit ${tee_wait}s after orchestrator exit; killing (issue #$issue_num)"
        kill "$tee_pid" 2>/dev/null
    fi
    wait "$tee_pid" 2>/dev/null

    # Remove the fifo name only now. Both ends open it lazily in their
    # background children, so unlinking earlier can leave tee blocked
    # forever on a pipe the writer never found (#1116).
    rm -f "$orch_out_fifo"

    ACTIVE_ORCH_PGID=""  # Clear: orchestrator has exited
    printf '%s\n' "=== exit code: $impl_exit ===" >> "$issue_log"

    # Parse result from status file
    local impl_status="error"
    local pr_number=""
    local impl_error=""

    if [[ -f "$issue_status_file" ]]; then
        local state
        local allow_pr_recovery=true
        state=$(jq -r '.state' "$issue_status_file")

        # Map script states to expected values
        case "$state" in
            completed)
                impl_status="success"
                # Extract PR number from stages.pr or from the status file
                pr_number=$(jq -r '.stages.pr.pr_number // empty' "$issue_status_file" 2>/dev/null)
                ;;
            already_implemented)
                impl_status="already_implemented"
                ;;
            merge_blocked)
                impl_status="merge_blocked"
                pr_number=$(jq -r '.stages.pr.pr_number // empty' "$issue_status_file" 2>/dev/null)
                log "PR #${pr_number:-?} left open — merge blocked by quality gate"
                ;;
            completed_partial)
                # Issue #577: partial delivery (not all tasks completed, or the
                # PR review never approved).  Handle it like merge_blocked —
                # leave the PR open and record it — rather than letting it fall
                # to the *) error arm, where the PR-recovery logic below would
                # wrongly flip it to success because a PR number exists.
                impl_status="merge_blocked"
                pr_number=$(jq -r '.stages.pr.pr_number // empty' "$issue_status_file" 2>/dev/null)
                log "PR #${pr_number:-?} left open — partial delivery (not all tasks completed / review unresolved)"
                ;;
            budget_exceeded)
                # Issue #583: the per-run token/cost ceiling halted the
                # orchestrator cleanly before completion.  Treat it as terminal
                # like merge_blocked — leave any PR open, record it, and do NOT
                # let the recovery arm below flip it to success on a stray PR
                # number.  This is a spend-halt, never an escalate/retry.
                impl_status="budget_exceeded"
                pr_number=$(jq -r '.stages.pr.pr_number // empty' "$issue_status_file" 2>/dev/null)
                log "Issue #$issue_num halted — per-run budget ceiling exceeded (budget_exceeded)"
                ;;
            convergence_failure_quality|test_convergence_soft_exit|\
            test_failed_without_failures|test_fix_commit_guard|\
            test_oscillation_soft_exit|test_runner_not_started)
                # Issue #1017: soft-fail terminal states written by
                # set_final_state.  Handle them like merge_blocked — leave
                # the PR open and record the state — rather than letting
                # them reach *) where PR-recovery would flip them to success.
                impl_status="merge_blocked"
                pr_number=$(jq -r '.stages.pr.pr_number // empty' "$issue_status_file" 2>/dev/null)
                impl_error="Script exited with soft-fail state: $state"
                log "PR #${pr_number:-?} left open — soft-fail state: $state"
                ;;
            max_iterations_test|max_iterations_validation_fix|\
            wall_timeout_pr_review|wall_timeout_quality|wall_timeout_test)
                # Issue #1017: the work did not finish, so a PR number is not
                # evidence it landed.  Report an error naming the state and
                # bar the PR-recovery arm below from flipping it to success.
                impl_status="error"
                impl_error="Script exited with state: $state"
                allow_pr_recovery=false
                ;;
            error|max_iterations_quality|max_iterations_pr_review)
                impl_status="error"
                impl_error="Script exited with state: $state"
                # Issue #949: an API-error halt (#1072) says nothing about
                # the work.  Its own status keeps it out of the PR-recovery
                # arm below, which would flip an unfinished run to success.
                if [[ "$state" == "error" ]] \
                    && jq -e '.api_error_halt' "$issue_status_file" \
                        >/dev/null 2>&1; then
                    impl_status="api_error"
                fi
                ;;
            interrupted_during_*)
                local interrupted_stage="${state#interrupted_during_}"
                impl_status="error"
                impl_error="Orchestrator interrupted during: $interrupted_stage"
                log_warn "orchestrator interrupted during $interrupted_stage"
                ;;
            *)
                impl_status="error"
                impl_error="Unknown state: $state"
                # Fail closed: an unrecognised state is no evidence the
                # work landed, so a stray PR number must not flip it.
                allow_pr_recovery=false
                ;;
        esac

        # Prefer a persisted final_state_reason over the generic fallback
        # message: the sub-orchestrator knows WHY it stopped, the case arms
        # above only know the state name.
        if [[ -n "$impl_error" ]]; then
            local final_reason
            final_reason=$(jq -r '.final_state_reason // empty' \
                "$issue_status_file" 2>/dev/null)
            if [[ -n "$final_reason" ]]; then
                impl_error="$final_reason (state: $state)"
            fi
        fi

        # Recovery: if the orchestrator exited with a non-completed state but
        # stages.pr.pr_number was already written (PR created before crash),
        # treat it as recoverable success. Handles the case where the script is
        # killed or crashes after PR creation but before set_final_state("completed").
        # pr_recovery_allowed() withholds that credit at the stages where an
        # existing PR is not evidence the work landed (issue #848).
        if [[ "$impl_status" == "error" && "$allow_pr_recovery" == true ]]; then
            local recovered_pr stuck_stage
            recovered_pr=$(jq -r '.stages.pr.pr_number // empty' "$issue_status_file" 2>/dev/null)
            # Name the stage the orchestrator was on when it exited so a masked
            # hang is visibly diagnosed instead of silently absorbed.
            stuck_stage=$(jq -r '.current_stage // "unknown"' "$issue_status_file" 2>/dev/null)
            [[ -n "$stuck_stage" ]] || stuck_stage="unknown"
            if [[ -n "$recovered_pr" && "$recovered_pr" =~ ^[0-9]+$ ]]; then
                if pr_recovery_allowed "$stuck_stage"; then
                    log_warn "Orchestrator exited with state='$state' (stuck at: $stuck_stage) but PR #$recovered_pr exists — recovering as success"
                    impl_status="success"
                    pr_number="$recovered_pr"
                    impl_error=""
                else
                    # Issue #848: the merge itself was declined, so PR
                    # existence is not evidence the work landed. Keep
                    # impl_status at "error" — the !=success arm below
                    # reconciles against GitHub and records the issue as
                    # failed, which lands it in progress.failed and reports
                    # completed_with_errors rather than a false green. It also
                    # returns before the /process-pr dispatch, so nothing
                    # downstream gets a second chance to merge the PR.
                    log_error \
                        "Orchestrator exited with state='$state' (stuck at:" \
                        "$stuck_stage) — PR #$recovered_pr exists but the" \
                        "merge was declined; refusing PR-exists recovery"
                    pr_number="$recovered_pr"
                    impl_error="Merge declined at stage '$stuck_stage' for PR #$recovered_pr (state: $state) — not recovered as success"
                fi
            fi
        fi
    else
        # Distinguish "the orchestrator process never even started" from
        # "it ran but exited before writing a status file" -- the former
        # is a distinct, actionable failure (bad exec bit, bad interpreter,
        # etc.) and must not be reported with the same generic diagnostic
        # as the latter (issue #653).
        if (( impl_exit != 0 )); then
            impl_error="Orchestrator failed to execute (exit $impl_exit) — no status file was written"
            log_error \
                "Issue #$issue_num: implement-issue-orchestrator.sh failed" \
                "to execute (exit $impl_exit); check its file mode and" \
                "interpreter"
        else
            impl_error="Status file not created"
        fi
    fi

    log "implement-issue status: $impl_status, PR: ${pr_number:-none}"

    # Cost accounting: the sub-orchestrator aggregates the cost of every
    # CLI call it makes into a run-level cost_summary on its own status
    # file. Record it now — before any early return below — so partial
    # runs (skipped/merge_blocked/failed) still surface their spend in
    # the batch cost_summary rollup. `// 0` degrades to zero when the
    # field is absent rather than corrupting status.json.
    local impl_cost_usd="0"
    local impl_input_tokens="0" impl_output_tokens="0"
    local impl_cache_read_tokens="0" impl_cache_creation_tokens="0"
    if [[ -f "$issue_status_file" ]]; then
        impl_cost_usd=$(jq -r '.cost_summary.total_cost_usd // 0' \
            "$issue_status_file" 2>/dev/null) || impl_cost_usd="0"
        impl_input_tokens=$(jq -r '.cost_summary.total_input_tokens // 0' \
            "$issue_status_file" 2>/dev/null) || impl_input_tokens="0"
        impl_output_tokens=$(jq -r '.cost_summary.total_output_tokens // 0' \
            "$issue_status_file" 2>/dev/null) || impl_output_tokens="0"
        impl_cache_read_tokens=$(jq -r \
            '.cost_summary.total_cache_read_tokens // 0' \
            "$issue_status_file" 2>/dev/null) || impl_cache_read_tokens="0"
        impl_cache_creation_tokens=$(jq -r \
            '.cost_summary.total_cache_creation_tokens // 0' \
            "$issue_status_file" 2>/dev/null) || impl_cache_creation_tokens="0"
    fi
    update_issue_field "$issue_num" "cost_usd" "$impl_cost_usd" "true"
    update_issue_field "$issue_num" "input_tokens" \
        "$impl_input_tokens" "true"
    update_issue_field "$issue_num" "output_tokens" \
        "$impl_output_tokens" "true"
    update_issue_field "$issue_num" "cache_read_tokens" \
        "$impl_cache_read_tokens" "true"
    update_issue_field "$issue_num" "cache_creation_tokens" \
        "$impl_cache_creation_tokens" "true"

    # Feed the cumulative per-batch spend tally (issue #583) from the same
    # per-issue cost_summary read above.  Runs before every early return so
    # partial/failed/skipped issues still count toward the batch ceiling. The
    # tally is checked by check_batch_budget() in the main loop after this
    # function returns.  Tokens are integer; cost is a float summed via awk.
    local impl_tokens="0"
    if [[ -f "$issue_status_file" ]]; then
        impl_tokens=$(jq -r '(.cost_summary.total_input_tokens // 0) + (.cost_summary.total_output_tokens // 0) + (.cost_summary.total_cache_read_tokens // 0) + (.cost_summary.total_cache_creation_tokens // 0)' \
            "$issue_status_file" 2>/dev/null) || impl_tokens="0"
    fi
    [[ -n "$impl_tokens" ]] || impl_tokens=0
    _BATCH_TOKENS_USED=$(( ${_BATCH_TOKENS_USED:-0} + impl_tokens ))
    _BATCH_COST_USED=$(awk -v a="${_BATCH_COST_USED:-0}" -v b="${impl_cost_usd:-0}" \
        'BEGIN { printf "%.6f", (a + 0) + (b + 0) }')

    # Log location of metrics.json emitted by the orchestrator's EXIT trap
    if [[ -f "$issue_status_file" ]]; then
        local issue_log_dir
        issue_log_dir=$(jq -r '.log_dir // empty' "$issue_status_file" 2>/dev/null)
        if [[ -n "$issue_log_dir" && -f "$issue_log_dir/metrics.json" ]]; then
            log "Metrics available: $issue_log_dir/metrics.json"
        fi
    fi

    # Propagate non-blocking deploy-verify failure flag from per-issue
    # status file to batch status.json. The deploy-verify stage is
    # intentionally non-blocking: a failed deploy command does NOT fail
    # the issue, but the failure must surface in the batch post-run
    # summary so operators can investigate the deployment.
    # implement-issue-orchestrator.sh appends entries of the form
    # "deploy_verify:<reason>:..." to the .degraded_stages array when a
    # deploy-verify step fails (set by DEGRADED_STAGES in the orchestrator).
    if [[ -f "$issue_status_file" ]]; then
        local dv_cmd_failed
        dv_cmd_failed=$(jq -r \
            '[.degraded_stages[]? | select(startswith("deploy_verify:"))] | length > 0' \
            "$issue_status_file" 2>/dev/null) || dv_cmd_failed=false
        if [[ "$dv_cmd_failed" == "true" ]]; then
            log_warn \
                "Issue #$issue_num: deploy-verify command failed" \
                "(non-blocking — see issue comment for details)"
            update_issue_field \
                "$issue_num" "deploy_verify_failed" "true" "true"
        fi
    fi

    if [[ "$impl_status" == "already_implemented" ]]; then
        log "Issue #$issue_num was already implemented in a prior run — skipping PR creation."
        update_issue_field "$issue_num" "status" "already_done"
        update_progress
        git checkout "$BRANCH" 2>/dev/null || true
        _TERMINAL_STATUS="already_done"
        return 0
    fi

    if [[ "$impl_status" == "merge_blocked" ]]; then
        log "Issue #$issue_num PR #${pr_number:-?} left open — merge blocked by quality gate."
        update_issue_field "$issue_num" "status" "merge_blocked"
        if [[ -n "$pr_number" ]]; then
            update_issue_field "$issue_num" "pr" "$pr_number" "true"
        fi
        update_progress
        git checkout "$BRANCH" 2>/dev/null || true
        _TERMINAL_STATUS="merge_blocked"
        return 0
    fi

    if [[ "$impl_status" == "budget_exceeded" ]]; then
        # Issue #583: per-run budget ceiling halted this issue.  Record it as a
        # terminal spend-halt (not a failure) and leave any PR open, mirroring
        # merge_blocked.  Returning 0 keeps it out of consecutive_failures — the
        # per-BATCH ceiling (check_batch_budget) is what stops the whole batch;
        # a single over-budget issue does not, since the next issue starts fresh
        # against its own per-run ceiling.
        log "Issue #$issue_num PR #${pr_number:-?} left open — per-run budget ceiling exceeded."
        update_issue_field "$issue_num" "status" "budget_exceeded"
        if [[ -n "$pr_number" ]]; then
            update_issue_field "$issue_num" "pr" "$pr_number" "true"
        fi
        update_progress
        git checkout "$BRANCH" 2>/dev/null || true
        _TERMINAL_STATUS="budget_exceeded"
        return 0
    fi

    if [[ "$impl_status" != "success" ]]; then
        # Issue #1273: an API-error halt is not a counted failure, so it
        # must not log as one; its own arm below warns instead.
        if [[ "$impl_status" != "api_error" ]]; then
            log_error "implement-issue failed for #$issue_num:" \
                "${impl_error:-unknown error}"
        fi
        if check_issue_pr_merged "$issue_num"; then
            log "Issue #$issue_num: reported failure reconciled — $_RECONCILE_REASON"
            # Issue #1286: this return skips the api_error arm below, so
            # the halt reason must be logged here or it is lost.
            if [[ "$impl_status" == "api_error" ]]; then
                log_warn "Issue #$issue_num: stopped by a Claude API" \
                    "error — ${impl_error:-unknown error}"
            fi
            update_issue_field "$issue_num" "status" "completed"
            update_issue_field "$issue_num" "completed_at" "$(date -Iseconds)"
            if [[ -n "${_RECONCILE_PR:-$pr_number}" ]]; then
                update_issue_field "$issue_num" "pr" "${_RECONCILE_PR:-$pr_number}" "true"
            fi
            update_progress
            git checkout "$BRANCH" 2>/dev/null || true
            return 0
        fi
        if [[ "$impl_status" == "api_error" ]]; then
            # Issue #949: leave the issue pending so a resume re-runs it, and
            # return 0 to keep it out of consecutive_failures.
            log_warn "Issue #$issue_num: stopped by a Claude API error —" \
                "${impl_error:-unknown error}; left pending for resume"
            update_issue_field "$issue_num" "status" "pending"
            update_issue_field "$issue_num" "error" "$impl_error"
            update_progress
            git checkout "$BRANCH" 2>/dev/null || true
            _API_ERROR_DETAIL=$(jq -r '.api_error_halt
                | "status \(.status? // "unknown")"
                    + " at stage \(.stage? // "unknown")"' \
                "$issue_status_file" 2>/dev/null)
            _TERMINAL_STATUS="api_error"
            return 0
        fi
        update_issue_field "$issue_num" "status" "failed"
        update_issue_field "$issue_num" "error" "${impl_error:-implement-issue failed with status: $impl_status}"
        # Issue #870: a merge_pr-stage failure leaves the PR OPEN, but this arm
        # historically recorded only status+error. wait_for_pr_merged() keys off
        # .issues[].pr, so the batch forked the next issue on top of an open PR
        # — the exact conflict #861 was filed to stop. Record it here, as the
        # merge_blocked arm already does.
        if [[ -n "$pr_number" ]]; then
            update_issue_field "$issue_num" "pr" "$pr_number" "true"
        fi
        update_progress
        git checkout "$BRANCH" 2>/dev/null || true
        return 1
    fi

    if [[ -z "$pr_number" ]]; then
        log_error "implement-issue succeeded but no PR number found for #$issue_num"
        if check_issue_pr_merged "$issue_num"; then
            log "Issue #$issue_num: reported failure reconciled — $_RECONCILE_REASON"
            update_issue_field "$issue_num" "status" "completed"
            update_issue_field "$issue_num" "completed_at" "$(date -Iseconds)"
            if [[ -n "${_RECONCILE_PR:-$pr_number}" ]]; then
                update_issue_field "$issue_num" "pr" "${_RECONCILE_PR:-$pr_number}" "true"
            fi
            update_progress
            git checkout "$BRANCH" 2>/dev/null || true
            return 0
        fi
        update_issue_field "$issue_num" "status" "failed"
        update_issue_field "$issue_num" "error" "No PR number in status file or output"
        update_progress
        git checkout "$BRANCH" 2>/dev/null || true
        return 1
    fi
    log "implement-issue complete. PR #$pr_number created"
    update_issue_field "$issue_num" "pr" "$pr_number" "true"
    update_issue_field "$issue_num" "stage" "process-pr"

    # -------------------------------------------------------------------------
    # PROCESS-PR (always uses code-reviewer agent)
    # -------------------------------------------------------------------------
    log "Running: claude -p \"/process-pr $pr_number $issue_num $BRANCH\" --agent code-reviewer --json-schema ..."

    local proc_exit=0

    printf '%s\n' "=== process-pr output ===" >> "$issue_log"
    dispatch_composition "/process-pr $pr_number $issue_num $BRANCH" "false" \
        --agent code-reviewer \
        --allowedTools "$(process_pr_allowed_tools)" \
        --output-format json \
        --json-schema "$PROCESS_SCHEMA" \
        | tee -a "$issue_log"
    proc_exit=${PIPESTATUS[0]}
    printf '%s\n' "=== exit code: $proc_exit ===" >> "$issue_log"

    # Update session ID from last JSON line in log
    local session_id
    session_id=$(grep -E '^\{' "$issue_log" | tail -1 | jq -r '.session_id // empty' 2>/dev/null)
    if [[ -n "$session_id" ]]; then
        update_issue_field "$issue_num" "session_id" "$session_id"
    fi

    # Check for rate limit
    local proc_last_json
    proc_last_json=$(grep -E '^\{' "$issue_log" | tail -1)
    if detect_rate_limit "$proc_last_json" "$proc_exit"; then
        local wait_time
        wait_time=$(extract_wait_time "$proc_last_json")
        wait_time=$((wait_time + RATE_LIMIT_BUFFER))
        local resume_at
        resume_at=$(date -Iseconds -d "+${wait_time} seconds" 2>/dev/null || date -v+${wait_time}S -Iseconds 2>/dev/null)

        log "Rate limit hit during process-pr. Waiting ${wait_time}s"
        emit_event "rate_limit_hit" "stage=process-pr" "retry_after_seconds:=$wait_time"
        set_rate_limit "true" "$resume_at" "$session_id"

        sleep "$wait_time"

        set_rate_limit "false" "" ""

        # Resume — retry-with-backoff: parent already slept for the rate-limit
        # window; restart fresh rather than resuming with "please continue"
        # (the --resume subprocess is replaced by a clean retry here).
        printf '%s\n' "=== process-pr resume output ===" >> "$issue_log"
        dispatch_composition "/process-pr $pr_number $issue_num $BRANCH" "false" \
            --agent code-reviewer \
            --allowedTools "$(process_pr_allowed_tools)" \
            --output-format json \
            --json-schema "$PROCESS_SCHEMA" \
            | tee -a "$issue_log"
        proc_exit=${PIPESTATUS[0]}
        proc_last_json=$(grep -E '^\{' "$issue_log" | tail -1)
    fi

    # Check for timeout
    if (( proc_exit == 124 )); then
        log_error "Issue #$issue_num timed out during process-pr (${ISSUE_TIMEOUT}s)"
        if check_issue_pr_merged "$issue_num"; then
            log "Issue #$issue_num: reported failure reconciled — $_RECONCILE_REASON"
            update_issue_field "$issue_num" "status" "completed"
            update_issue_field "$issue_num" "completed_at" "$(date -Iseconds)"
            if [[ -n "${_RECONCILE_PR:-$pr_number}" ]]; then
                update_issue_field "$issue_num" "pr" "${_RECONCILE_PR:-$pr_number}" "true"
            fi
            update_progress
            git checkout "$BRANCH" 2>/dev/null || true
            return 0
        fi
        update_issue_field "$issue_num" "status" "failed"
        update_issue_field "$issue_num" "error" "Timeout after ${ISSUE_TIMEOUT}s during process-pr"
        update_progress
        git checkout "$BRANCH" 2>/dev/null || true
        return 1
    fi

    # Parse structured output
    local proc_status
    local follow_ups
    local proc_error

    proc_status=$(printf '%s' "$proc_last_json" | jq -r '.structured_output.status // "error"' 2>/dev/null)
    follow_ups=$(printf '%s' "$proc_last_json" | jq -c '.structured_output.follow_up_issues // []' 2>/dev/null)
    proc_error=$(printf '%s' "$proc_last_json" | jq -r '.structured_output.error // empty' 2>/dev/null)

    log "process-pr status: $proc_status"

    warn_permission_denials "$proc_last_json" "process-pr" "$issue_num"

    case "$proc_status" in
        approved)
            # The review passed and the skill deliberately did NOT merge
            # (issue #853). We perform the merge here, in shell, so the
            # concluded-check-failure guard inside merge-mr.sh is on the only
            # path to the base branch rather than on a path the model may or
            # may not take.
            if ! perform_scripted_merge "$issue_num" "$pr_number"; then
                # A declined merge is a real failure: record it as such so it
                # lands in progress.failed and the batch reports
                # completed_with_errors instead of a false green (#847).
                update_issue_field "$issue_num" "status" "failed"
                update_issue_field "$issue_num" "error" \
                    "PR #${pr_number:-?} approved but the merge was declined — see merge-mr.sh output"
                record_follow_ups "$issue_num" "$follow_ups"
                update_progress
                git checkout "$BRANCH" 2>/dev/null || true
                return 1
            fi
            log "Issue #$issue_num completed. PR #$pr_number merged."
            update_issue_field "$issue_num" "status" "completed"
            update_issue_field "$issue_num" "completed_at" "$(date -Iseconds)"
            record_follow_ups "$issue_num" "$follow_ups"
            # The issue is closed here rather than by the skill: the skill no
            # longer knows whether the merge succeeded.
            "$PLATFORM_DIR/transition-issue.sh" "$issue_num" 2>/dev/null || \
                log_warn "Issue #$issue_num: merged PR #$pr_number but could not close the issue"
            update_progress
            git checkout "$BRANCH" 2>/dev/null || true
            return 0
            ;;
        merged)
            log "Issue #$issue_num completed. PR #$pr_number merged."
            update_issue_field "$issue_num" "status" "completed"
            update_issue_field "$issue_num" "completed_at" "$(date -Iseconds)"
            record_follow_ups "$issue_num" "$follow_ups"
            # Push feature branch and return to base
            git push -u origin "$feature_branch" 2>/dev/null || true
            git checkout "$BRANCH" 2>/dev/null || true
            ;;
        changes_requested)
            # process-pr handles re-implementation internally by calling
            # implement-issue again, so reaching here does mean the
            # re-implementation cycle completed — but a completed cycle is not
            # a merged PR (#847). The review fix gets pushed, the push
            # restarts CI, and the PR is legitimately mid-flight. Crediting
            # completion here reported a clean batch over an OPEN PR and an
            # OPEN issue, and nothing merged it.
            #
            # Reconcile against GitHub with check_issue_pr_merged — the same
            # helper the error arm below already uses for exactly this — so
            # both arms agree on what "the work landed" means.
            log "Issue #$issue_num: changes were requested and addressed"
            if check_issue_pr_merged "$issue_num"; then
                log "Issue #$issue_num: merge confirmed — $_RECONCILE_REASON"
                update_issue_field "$issue_num" "status" "completed"
                update_issue_field "$issue_num" "completed_at" "$(date -Iseconds)"
                if [[ -n "${_RECONCILE_PR:-$pr_number}" ]]; then
                    update_issue_field "$issue_num" "pr" "${_RECONCILE_PR:-$pr_number}" "true"
                fi
                mark_follow_ups_unverified "$proc_last_json" "$issue_num" \
                    "${_RECONCILE_PR:-$pr_number}"
                update_progress
                git checkout "$BRANCH" 2>/dev/null || true
                return 0
            fi
            # Unresolved, not merely late: record it as a failure so it lands
            # in progress.failed and the batch reports completed_with_errors
            # rather than a false green. The error text names the merge, not
            # process-pr, since process-pr itself behaved correctly.
            log_error "Issue #$issue_num: PR #${pr_number:-?} not merged after changes were addressed"
            update_issue_field "$issue_num" "status" "failed"
            update_issue_field "$issue_num" "error" \
                "Changes requested and addressed, but PR #${pr_number:-?} is not merged"
            update_progress
            git checkout "$BRANCH" 2>/dev/null || true
            return 1
            ;;
        error|rate_limit|*)
            log_error "process-pr failed for #$issue_num: ${proc_error:-status was $proc_status}"
            if check_issue_pr_merged "$issue_num"; then
                log "Issue #$issue_num: reported failure reconciled — $_RECONCILE_REASON"
                update_issue_field "$issue_num" "status" "completed"
                update_issue_field "$issue_num" "completed_at" "$(date -Iseconds)"
                if [[ -n "${_RECONCILE_PR:-$pr_number}" ]]; then
                    update_issue_field "$issue_num" "pr" "${_RECONCILE_PR:-$pr_number}" "true"
                fi
                mark_follow_ups_unverified "$proc_last_json" "$issue_num" \
                    "${_RECONCILE_PR:-$pr_number}"
                update_progress
                git checkout "$BRANCH" 2>/dev/null || true
                return 0
            fi
            update_issue_field "$issue_num" "status" "failed"
            update_issue_field "$issue_num" "error" "${proc_error:-process-pr failed with status: $proc_status}"
            update_progress
            git checkout "$BRANCH" 2>/dev/null || true
            return 1
            ;;
    esac

    update_progress
    return 0
}

# =============================================================================
# POST-BATCH SWEEP: enrich needs-explore follow-up issues
# =============================================================================
#
# sweep_enrich_followups — called after the primary issue loop when
# --enrich-followups is set.  Queries gh for every open issue tagged
# needs-explore that was created since BATCH_START_TIME, then invokes
# /enrich-issue N on each one via dispatch_composition.
#
# Design notes:
#   - Scoped to this batch run via BATCH_START_TIME — avoids touching
#     follow-ups from prior batches.
#   - Failures are logged as warnings only; they do NOT increment
#     consecutive_failures and do NOT trigger the circuit breaker.
#   - Uses dispatch_composition (non-isolated path) so the enrich-issue
#     skill can use interactive tools (gh, MCP, etc.) without a worktree.

sweep_enrich_followups() {
	log "========================================"
	log "Post-batch sweep: needs-explore issues"
	log "========================================"
	log "Batch start time: $BATCH_START_TIME"

	local found_issues
	if [[ "$ENRICH_ALL_NEEDS_EXPLORE" == true ]]; then
		log "Sweep: --enrich-all-needs-explore set — including ALL open needs-explore issues"
		found_issues=$(gh issue list \
			--label needs-explore \
			--state open \
			--limit 1000 \
			--json number,createdAt \
			2>/dev/null \
			| jq -r '.[].number' \
			2>/dev/null) || found_issues=""
	else
		found_issues=$(gh issue list \
			--label needs-explore \
			--state open \
			--limit 1000 \
			--json number,createdAt \
			2>/dev/null \
			| jq -r --arg since "$BATCH_START_TIME" \
			'[.[] | select(.createdAt >= $since)] | .[].number' \
			2>/dev/null) || found_issues=""
	fi

	if [[ -z "$found_issues" ]]; then
		log "Sweep: no needs-explore issues found since $BATCH_START_TIME"
		return 0
	fi

	local issue_num
	while IFS= read -r issue_num; do
		[[ -z "$issue_num" ]] && continue
		log "Sweep: enriching issue #$issue_num"
		local enrich_output enrich_rc
		enrich_output=$(dispatch_composition \
			"/enrich-issue $issue_num" false 2>&1)
		enrich_rc=$?
		if (( enrich_rc != 0 )); then
			log_warn \
				"Sweep: enrich-issue #$issue_num failed (rc=$enrich_rc)" \
				"— skipping, batch unaffected"
			[[ -n "$enrich_output" ]] && \
				log_warn "Sweep: enrich-issue #$issue_num output: $enrich_output"
		else
			log "Sweep: enriched issue #$issue_num successfully"
		fi
	done <<< "$found_issues"

	log "Sweep: done"
}

# =============================================================================
# POST-BATCH SWEEP: implement follow-up issues (second wave)
# =============================================================================
#
# sweep_implement_followups — called after the primary issue loop (and after
# sweep_enrich_followups when ENRICH_FOLLOWUPS=true) when --implement-followups
# is set.  Collects follow_up issue numbers recorded in status.json during
# the primary batch, deduplicates them against the original ISSUE_ARRAY, and
# runs each remaining follow-up through process_issue().
#
# Design notes:
#   - Only depth-1 follow-ups (direct follow-ups of primary-batch issues) are
#     auto-implemented.  MAX_FOLLOWUP_DEPTH=1 enforces this — depth-2 issues
#     (follow-ups of follow-ups) are surfaced as warnings only.
#   - needs-explore follow-ups are skipped unless ENRICH_FOLLOWUPS=true.
#     --implement-followups implies ENRICH_FOLLOWUPS=true so that
#     sweep_enrich_followups enriches those issues before this sweep runs.
#   - Failures for individual follow-ups are logged as warnings only; they
#     do NOT increment consecutive_failures and do NOT trigger the circuit
#     breaker — the primary batch result is already finalised.
#   - The ISSUE_ARRAY check prevents re-processing issues that were already
#     handled in the primary loop.

sweep_implement_followups() {
	log "========================================"
	log "Post-batch sweep: implement follow-up issues"
	log "========================================"
	log "Max follow-up depth: $MAX_FOLLOWUP_DEPTH"

	# Collect all follow-up issue numbers across every completed primary issue.
	# follow_ups is a JSON array of issue-number strings set by process_issue()
	# in the merged) case arm via update_issue_field.
	local all_followups
	all_followups=$(jq -r \
		'[.issues[].follow_ups[]? | strings] | unique | .[]' \
		"$STATUS_FILE" 2>/dev/null) || all_followups=""

	if [[ -z "$all_followups" ]]; then
		log "Sweep: no follow-up issues found in status.json"
		return 0
	fi

	# Dedup against the original manifest (ISSUE_ARRAY).  Any follow-up that
	# was already in the primary batch does not need to be re-processed.
	local -a new_followups=()
	local issue_num
	while IFS= read -r issue_num; do
		[[ -z "$issue_num" ]] && continue

		local orig already_in_manifest=false
		for orig in "${ISSUE_ARRAY[@]}"; do
			if [[ "$orig" == "$issue_num" ]]; then
				already_in_manifest=true
				break
			fi
		done
		if $already_in_manifest; then
			log "Sweep: #$issue_num already in original manifest — skipping"
			continue
		fi

		new_followups+=("$issue_num")
	done <<< "$all_followups"

	if [[ ${#new_followups[@]} -eq 0 ]]; then
		log "Sweep: all follow-ups were already in the original manifest"
		return 0
	fi

	log "Sweep: ${#new_followups[@]} follow-up issue(s) to implement"

	# Depth guard: this sweep handles depth-1 follow-ups.  Any follow-ups
	# created by this wave would be at depth 2 — beyond MAX_FOLLOWUP_DEPTH —
	# and must NOT be auto-implemented.  Surface them as warnings instead.
	# (Checked again at the end of the sweep, after process_issue() runs.)

	# Register a placeholder row in status.json for each new follow-up so
	# that update_issue_field calls inside process_issue have a matching
	# target.  Without this, every jq select(.number == $num) matches
	# nothing: all field writes silently no-op, and the depth-2 follow_ups
	# query below yields empty because process_issue never records follow_ups
	# for unregistered issues.
	for issue_num in "${new_followups[@]}"; do
		local exists
		exists=$(jq -r --arg num "$issue_num" \
			'.issues[] | select(.number == $num) | .number' \
			"$STATUS_FILE" 2>/dev/null) || exists=""
		if [[ -z "$exists" ]]; then
			# Register the placeholder AND bump progress totals so the
			# wave-2 issue is reflected in .progress.  total/pending are
			# not recomputed by update_progress (which only derives
			# completed/failed/skipped/etc. from .issues[]), so they must
			# be incremented here to keep the snapshot consistent.
			jq --arg num "$issue_num" \
				'.issues += [{
					"number": $num,
					"status": "pending",
					"stage": null,
					"pr": null,
					"session_id": null,
					"error": null,
					"follow_ups": [],
					"deploy_verify_failed": false,
					"started_at": null,
					"stage_started_at": null,
					"completed_at": null,
					"cost_usd": 0
				}]
				| .progress.total = (.progress.total + 1)
				| .progress.pending = (.progress.pending + 1)
				| .last_update = (now | todate)' \
				"$STATUS_FILE" > "${STATUS_FILE}.tmp" \
				&& mv "${STATUS_FILE}.tmp" "$STATUS_FILE"
			log "Sweep: registered follow-up #$issue_num in status.json"
		fi
	done

	for issue_num in "${new_followups[@]}"; do
		# A resumed batch keeps follow-up rows (issue #1270): one that
		# already finished must not be implemented again.
		local row_status
		row_status=$(jq -r --arg num "$issue_num" \
			'.issues[] | select(.number == $num) | .status' \
			"$STATUS_FILE" 2>/dev/null) || row_status=""
		if is_terminal_status "$row_status"; then
			log "Sweep: #$issue_num row is $row_status — skipping"
			continue
		fi

		# When ENRICH_FOLLOWUPS is false, skip any follow-up that still
		# carries the needs-explore label — it was never enriched and
		# would likely fail the implement stage.
		# When ENRICH_FOLLOWUPS is true (implied by --implement-followups),
		# this check is bypassed entirely: every follow-up is passed to
		# process_issue regardless of its current labels.
		if [[ "$ENRICH_FOLLOWUPS" != true ]]; then
			local labels
			labels=$(timeout 30 gh issue view "$issue_num" --json labels \
				--jq '[.labels[].name] | join(",")' \
				2>/dev/null) || labels=""
			if [[ "$labels" == *"needs-explore"* ]]; then
				log "Sweep: #$issue_num has needs-explore label" \
					"and ENRICH_FOLLOWUPS is not set — skipping"
				continue
			fi
		fi

		log "Sweep: implementing follow-up #$issue_num"
		if process_issue "$issue_num"; then
			if [[ "${_TERMINAL_STATUS:-}" == "api_error" ]]; then
				halt_on_api_error "$issue_num"
				break
			elif [[ "$_PREFLIGHT_SKIPPED" == true ]]; then
				log "Sweep: follow-up #$issue_num skipped" \
					"(preflight): ${_SKIP_REASON:-unknown reason}"
			else
				log "Sweep: follow-up #$issue_num processed successfully"
			fi
		else
			log_warn \
				"Sweep: follow-up #$issue_num failed" \
				"— skipping, batch unaffected"
		fi
	done

	# Surface any depth-2 follow-ups (follow-ups of this sweep's issues) so
	# operators can triage them.  MAX_FOLLOWUP_DEPTH=1 means we do not
	# auto-implement beyond depth 1; anything deeper must be handled manually
	# or by re-running with an explicit --issues list.
	local depth2_raw=()
	local d2_issue orig2 already_known
	while IFS= read -r d2_issue; do
		[[ -z "$d2_issue" ]] && continue
		already_known=false
		for orig2 in "${ISSUE_ARRAY[@]}" "${new_followups[@]}"; do
			if [[ "$orig2" == "$d2_issue" ]]; then
				already_known=true
				break
			fi
		done
		$already_known || depth2_raw+=("$d2_issue")
	done < <(jq -r \
		'[.issues[].follow_ups[]? | strings] | unique | .[]' \
		"$STATUS_FILE" 2>/dev/null || true)

	if (( ${#depth2_raw[@]} > 0 )); then
		log_warn "========================================"
		log_warn "Depth-$(( MAX_FOLLOWUP_DEPTH + 1 )) follow-ups detected" \
			"(MAX_FOLLOWUP_DEPTH=$MAX_FOLLOWUP_DEPTH — NOT auto-implemented):"
		local d2
		for d2 in "${depth2_raw[@]}"; do
			log_warn "  #$d2"
		done
		log_warn "Run with --issues on these numbers to implement them."
		log_warn "========================================"
	fi

	log "Sweep: done"
}

# Warn when a resume carries follow-ups that this run will not sweep
# (issue #1282): without --implement-followups nothing reads them again, and
# the batch can still finish completed. Lists the numbers the sweep would act
# on: recorded follow_ups, outside the manifest, with no terminal row.
# Advisory only: never changes status.json or the exit code.
warn_unswept_followups() {
	[[ "$IMPLEMENT_FOLLOWUPS" == true ]] && return 0

	local unswept
	unswept=$(jq -r --arg manifest "${ISSUE_ARRAY[*]}" \
		--argjson terminal "$(batch_terminal_statuses_json)" '
		[.issues[]
		 | select(.status as $s | $terminal | index($s) != null)
		 | .number] as $finished
		| ([.issues[].follow_ups[]? | strings] | unique)
		  - ($manifest | split(" ")) - $finished
		| map("#" + .) | join(" ")' "$STATUS_FILE" 2>/dev/null) || return 0
	[[ -n "$unswept" ]] || return 0

	log_warn "Resume: follow-up issue(s) pending and not swept: $unswept." \
		"Relaunch with --implement-followups to implement them."
}

# =============================================================================
# WAIT FOR THE PREVIOUS PR TO MERGE (issue #861)
# =============================================================================
#
# "Sequential" used to mean sequential pipeline stages, not sequential merges:
# the loop advanced the moment process_issue returned, so issue N+1 forked its
# branch from a main that did not yet contain PR N. In beegee-farm-3 that
# produced same-file conflicts (#5980 vs #5979, #5992 vs #5991) and, once a PR
# went DIRTY, GitHub stopped running pull_request workflows on it at all — CI
# silently halted until a human noticed.
#
# So the loop now parks after each issue until that issue's PR reports MERGED.
# The park is bounded and legible while it waits:
#
#   * BATCH_WAIT_FOR_MERGE_MAX      seconds to wait (default 7200).
#                                   0 disables the wait entirely and restores
#                                   the pre-#861 immediate continuation.
#   * BATCH_WAIT_FOR_MERGE_INTERVAL poll interval in seconds (default 30).
#   * status.json                   state "paused_on_pr" plus .paused_on_pr
#                                   carrying the PR number.
#   * one comment                   posted on issue N when the park begins,
#                                   never once per poll.

# Current platform state of a PR: MERGED, CLOSED, OPEN, or UNKNOWN when the
# lookup fails. Data-returning — every diagnostic belongs in the caller's log,
# so nothing else may be written to stdout here.
pr_merge_state() {
	local pr="$1"
	local state=""

	state=$(timeout 30 gh pr view "$pr" --json state --jq '.state' \
		2>/dev/null) || state=""
	if [[ -z "$state" ]]; then
		state="UNKNOWN"
	fi

	printf '%s\n' "$state"
}

# Records (or clears, when passed an empty PR) the PR the batch is parked on.
set_paused_on_pr() {
	local pr="$1"
	local pr_json="null"

	if [[ -n "$pr" ]]; then
		pr_json="\"$pr\""
	fi

	jq --argjson pr "$pr_json" \
		'.paused_on_pr = $pr | .last_update = (now | todate)' \
		"$STATUS_FILE" > "${STATUS_FILE}.tmp" \
		&& mv "${STATUS_FILE}.tmp" "$STATUS_FILE"
}

# Posts the single "batch is parked" comment on the issue whose PR is open.
# Called exactly once per park, before the poll loop. A comment failure is a
# warning, never a batch failure.
comment_paused_on_pr() {
	local issue_num="$1" pr="$2" max="$3"
	local commenter="$PLATFORM_DIR/comment-issue.sh"

	if [[ ! -x "$commenter" ]]; then
		log_warn "Issue #$issue_num: $commenter is not executable —" \
			"skipping the paused_on_pr comment"
		return 0
	fi

	# Stamp with the attribution line comment_issue() uses so read-issue.sh's
	# chatter filter classifies this as pipeline status, not discussion.
	local body
	body=$'## Batch Paused\n###### *Posted by `batch-orchestrator`*\n\n'
	body+="Batch paused: waiting for PR #$pr to merge before the next issue"
	body+=" in this batch forks its branch. The batch waits up to"
	body+=" ${max}s, then stops with the remaining issues left pending."
	body+=" Set BATCH_WAIT_FOR_MERGE_MAX=0 to continue immediately"
	body+=" instead of waiting."

	"$commenter" "$issue_num" "$body" >/dev/null 2>&1 \
		|| log_warn "Issue #$issue_num: failed to post the" \
			"paused_on_pr comment (non-fatal)"
}

# Record an issue as completed once its parked PR is observed MERGED (#966).
# merge_blocked stays only for PRs still open or closed unmerged.
# Any error left by the failed run is cleared and logged once (#1223).
mark_issue_completed_on_merge() {
	local issue_num="$1" pr="$2"
	local prior="" cleared=""
	# Read BEFORE the write below: a run that already ended completed went
	# through the process-pr dispatch, so it has nothing left to file.
	prior=$(jq -r --arg num "$issue_num" \
		'.issues[] | select(.number == $num) | .status // empty' \
		"$STATUS_FILE" 2>/dev/null) || prior=""
	cleared=$(jq -r --arg num "$issue_num" \
		'.issues[] | select(.number == $num) | .error // empty' \
		"$STATUS_FILE" 2>/dev/null) || cleared=""
	update_issue_field "$issue_num" "status" "completed"
	update_issue_field "$issue_num" "completed_at" "$(date -Iseconds)"
	update_issue_field "$issue_num" "pr" "$pr" "true"
	update_issue_field "$issue_num" "error" "null" "true"
	if [[ -n "$cleared" ]]; then
		# Newlines are flattened so the history stays on one log line.
		log "Issue #$issue_num: cleared error after merge:" \
			"${cleared//$'\n'/ }"
	fi
	update_progress
	if [[ "$prior" == "completed" ]]; then
		return 0
	fi
	if [[ "${BATCH_FOLLOWUPS_ON_MERGE:-1}" == "0" ]]; then
		log "Issue #$issue_num: BATCH_FOLLOWUPS_ON_MERGE=0 —" \
			"skipping the followups-only pass"
		return 0
	fi
	# Non-fatal: a failed followups pass never un-completes the issue.
	_FOLLOWUPS_PASS_CAUSE=""
	dispatch_followups_only_pass "$issue_num" "$pr" \
		|| log_warn "Issue #$issue_num: followups-only pass for PR #$pr" \
			"failed (non-fatal): ${_FOLLOWUPS_PASS_CAUSE:-unknown cause}"
	return 0
}

# After a parked PR is seen merged, its follow-ups were never filed (the
# process-pr run that parked it did not merge). Dispatch the followups-only
# pass and record the created issue numbers in the issue's follow_ups.
# Skipped when follow_ups is already populated.
# Returns 0 on success (an empty follow-up list from a parseable result is
# success); returns 1 and sets _FOLLOWUPS_PASS_CAUSE on a non-zero exit
# (timeout for 124, rate limit when detected) or when no output line parses
# as a JSON object. Permission denials are reported via
# warn_permission_denials.
dispatch_followups_only_pass() {
	local issue_num="$1" pr="$2"
	local existing="" out="" last_json="" created="" rc=0
	local issue_log="$LOG_BASE/issue-$issue_num.log"

	existing=$(jq -r --arg num "$issue_num" \
		'.issues[] | select(.number == $num)
		| (.follow_ups // []) | length' \
		"$STATUS_FILE" 2>/dev/null) || existing=0
	if [[ "${existing:-0}" != "0" ]]; then
		return 0
	fi

	log "Issue #$issue_num: PR #$pr merged while parked —" \
		"running the followups-only pass"
	out=$(dispatch_composition \
		"/process-pr $pr $issue_num $BRANCH --followups-only" "false" \
		--agent code-reviewer \
		--allowedTools "$(process_pr_allowed_tools)" \
		--output-format json \
		--json-schema "$PROCESS_SCHEMA" 2>>"$issue_log") || rc=$?
	printf '%s\n' "=== followups-only output ===" >> "$issue_log"
	printf '%s\n' "$out" >> "$issue_log"

	# Last line starting with an open brace; written as a bracket class
	# built from a variable so the test loader's brace counting stays even.
	local open_brace=$'\x7b'
	last_json=$(grep -E "^[$open_brace]" <<< "$out" | tail -1)
	if [[ -n "$last_json" ]]; then
		warn_permission_denials "$last_json" "followups-only" \
			"$issue_num"
	fi
	if ((rc == 124)); then
		_FOLLOWUPS_PASS_CAUSE="timed out (exit 124)"
		return 1
	fi
	if detect_rate_limit "$last_json" "$rc"; then
		_FOLLOWUPS_PASS_CAUSE="rate limited (exit $rc)"
		return 1
	fi
	if ((rc != 0)); then
		_FOLLOWUPS_PASS_CAUSE="dispatch exited $rc"
		return 1
	fi
	if [[ -z "$last_json" ]] \
		|| ! jq -e 'type == "object"' <<< "$last_json" \
			>/dev/null 2>&1; then
		_FOLLOWUPS_PASS_CAUSE="no parseable result"
		return 1
	fi
	created=$(jq -c '.structured_output.follow_up_issues // []' \
		<<< "$last_json" 2>/dev/null) || created="[]"
	[[ -n "$created" ]] || created="[]"
	if [[ "$created" != "[]" ]]; then
		update_issue_field "$issue_num" "follow_ups" "$created" "true"
		log "Issue #$issue_num: recorded follow-ups $created"
	fi
	return 0
}

# Globals:
#   STATUS_FILE, PLATFORM_DIR
# Returns:
#   0 when the PR merged, was closed, there was nothing to wait for, or the
#     PR is held by REQUIRE_MANUAL_MERGE and BATCH_HALT_ON_MANUAL_MERGE=0
#   1 on timeout — the caller halts the batch like the circuit breaker does
#   2 when the PR is held open by REQUIRE_MANUAL_MERGE (merge_block_kind
#     "manual") — no wait is started; the caller halts with a distinct state
wait_for_pr_merged() {
	local issue_num="$1"
	local max="${BATCH_WAIT_FOR_MERGE_MAX:-7200}"
	local interval="${BATCH_WAIT_FOR_MERGE_INTERVAL:-30}"
	local elapsed=0
	local pr="" state=""

	if [[ "$max" == "0" ]]; then
		return 0
	fi

	pr=$(jq -r --arg num "$issue_num" \
		'.issues[] | select(.number == $num) | .pr // empty' \
		"$STATUS_FILE" 2>/dev/null) || pr=""
	# Defence in depth (#870): .pr is written by the arms that expect to leave
	# a PR open, so any path that misses that write would silently disable the
	# park. The orchestrator always records the PR it created in its own stage
	# file, so consult that before concluding there is nothing to wait for.
	if [[ -z "$pr" || "$pr" == "null" ]]; then
		pr=$(jq -r '.stages.pr.pr_number // empty' \
			"$LOG_BASE/issue-$issue_num-status.json" 2>/dev/null) || pr=""
	fi
	if [[ -z "$pr" || "$pr" == "null" ]]; then
		return 0
	fi

	# A PR held open BY CONFIGURATION (merge_block_kind "manual", issue #1006)
	# will not merge within any window, so the park's premise is false and
	# polling can only end in the timeout. The kind is read from the per-issue
	# status file the inner orchestrator persists, never from log text.
	# convergence/partial/e2e blocks fall through and park as before.
	local block_kind=""
	block_kind=$(jq -r '.merge_block_kind // empty' \
		"$LOG_BASE/issue-$issue_num-status.json" 2>/dev/null) || block_kind=""
	if [[ "$block_kind" == "manual" ]]; then
		if [[ "${BATCH_HALT_ON_MANUAL_MERGE:-1}" == "1" ]]; then
			log_error "Issue #$issue_num: PR #$pr was held open by" \
				"REQUIRE_MANUAL_MERGE=1 — not waiting for a merge that" \
				"is configured not to happen. Halting the batch" \
				"(BATCH_HALT_ON_MANUAL_MERGE=0 continues instead)."
			set_paused_on_pr "$pr"
			return 2
		fi
		log_warn "Issue #$issue_num: PR #$pr was held open by" \
			"REQUIRE_MANUAL_MERGE=1 — continuing without waiting" \
			"(BATCH_HALT_ON_MANUAL_MERGE=0)"
		return 0
	fi

	state=$(pr_merge_state "$pr")
	case "$state" in
		MERGED)
			mark_issue_completed_on_merge "$issue_num" "$pr"
			return 0
			;;
		CLOSED)
			log_warn "Issue #$issue_num: PR #$pr is CLOSED without a" \
				"merge — not waiting for it"
			return 0
			;;
	esac

	set_state "paused_on_pr"
	set_paused_on_pr "$pr"
	log "Issue #$issue_num: PR #$pr is still open (state: $state) —" \
		"pausing the batch for up to ${max}s before the next issue"
	comment_paused_on_pr "$issue_num" "$pr" "$max"

	while ((elapsed < max)); do
		sleep "$interval"
		elapsed=$((elapsed + interval))
		state=$(pr_merge_state "$pr")
		case "$state" in
			MERGED)
				log "Issue #$issue_num: PR #$pr merged after" \
					"${elapsed}s — resuming the batch"
				mark_issue_completed_on_merge "$issue_num" "$pr"
				set_paused_on_pr ""
				set_state "running"
				return 0
				;;
			CLOSED)
				log_warn "Issue #$issue_num: PR #$pr was CLOSED" \
					"without merging after ${elapsed}s —" \
					"resuming the batch"
				set_paused_on_pr ""
				set_state "running"
				return 0
				;;
		esac
		log "Waiting for PR #$pr to merge (state: $state," \
			"${elapsed}s/${max}s elapsed)"
	done

	# Leave .paused_on_pr set (the batch is stopping BECAUSE of this PR, and
	# the operator needs to see which one) but move the state off
	# "paused_on_pr", which is non-terminal: a batch that has stopped must
	# not look like one still waiting. "park_timeout" is the final state.
	set_state "park_timeout"
	log_error "WAIT-FOR-MERGE TIMEOUT: PR #$pr for issue #$issue_num is" \
		"still open after ${max}s. Stopping batch."
	return 1
}

# =============================================================================
# MAIN LOOP
# =============================================================================

log "=========================================="
log "Batch Orchestrator Starting"
log "=========================================="
log_startup_environment
# Tell the per-issue orchestrators the version/drift check has been logged.
export _PIPELINE_BATCH_LOGGED_STARTUP=1
log "Issues: ${ISSUE_ARRAY[*]}"
log "Branch: $BRANCH"
log "Implement agent: ${AGENT:-default}"
log "Process-PR agent: code-reviewer"
log "Log dir: $LOG_BASE"
log "Timeout per issue: ${ISSUE_TIMEOUT}s"
log "Max consecutive failures: $MAX_CONSECUTIVE_FAILURES"
log "Enrich follow-ups: $ENRICH_FOLLOWUPS"
log "Implement follow-ups: $IMPLEMENT_FOLLOWUPS"
emit_event "batch_start" "total_issues:=${#ISSUE_ARRAY[@]}" "branch=$BRANCH"

# Capture batch start time for scoping the post-batch follow-up sweep.
# Must be set before the primary issue loop so any needs-explore issues
# created during this run are in scope for sweep_enrich_followups.
# Use UTC with the trailing 'Z' to match the format gh emits for
# `createdAt` — this lets jq compare the two values lexicographically
# without timezone-offset skew (a local "+10:00" timestamp would never
# compare correctly against a UTC "Z" timestamp from gh).
# On a resume, init_status replaces this with the first launch's start time.
BATCH_START_TIME=$(date -u +%Y-%m-%dT%H:%M:%SZ)

init_status
warn_unswept_followups

# Pre-flight usage check. When the user has configured CLAUDE_USAGE_SESSION_KEY,
# log current per-model utilization + reset times so operators can see at a
# glance whether the batch will hit a wall. Per-stage escalation in the
# subprocess (implement-issue-orchestrator.sh) handles actual routing — this
# is an observability gate, not a control point.
if [[ -n "${CLAUDE_USAGE_SESSION_KEY:-}${CLAUDE_USAGE_SESSION_KEY_FILE:-}" ]] \
        && declare -F is_model_exhausted >/dev/null 2>&1; then
    for _m in sonnet opus; do
        _pct=$(usage_for_model "$_m" 2>/dev/null || echo "0")
        _reset=$(model_reset_at "$_m" 2>/dev/null || echo "unknown")
        if is_model_exhausted "$_m" 2>/dev/null; then
            log "Pre-flight: $_m exhausted (utilization ${_pct}%, resets $_reset) — subprocess will escalate"
        else
            log "Pre-flight: $_m available (utilization ${_pct}%, resets $_reset)"
        fi
    done
else
    log_warn "Pre-flight: CLAUDE_USAGE_SESSION_KEY unset — no usage check"
    log_warn "Pre-flight: export CLAUDE_USAGE_SESSION_KEY=<session-cookie>"
    log_warn "Pre-flight: export CLAUDE_USAGE_ORG_ID=<org-id> to enable"
fi

consecutive_failures=0
exit_code=0

for issue in "${ISSUE_ARRAY[@]}"; do
    # Check idempotency - skip if a previous run left a terminal status
    # (issue #1280). already_implemented is the legacy name of already_done.
    current_status=$(jq -r --arg num "$issue" '.issues[] | select(.number == $num) | .status' "$STATUS_FILE")

    if [[ "$current_status" == "completed" ]]; then
        log "Skipping issue #$issue (already completed)"
        continue
    fi

    if [[ "$current_status" == "already_done" \
        || "$current_status" == "already_implemented" ]]; then
        log "Skipping issue #$issue (already resolved: row is $current_status)"
        continue
    fi

    # ---------------------------------------------------------------
    # Up-front skip gate: issue closed on GitHub (via gh). A merged PR
    # on its branch is not treated as resolution while the issue is
    # still open — see check_issue_resolved_upstream() for why (#771).
    # ---------------------------------------------------------------
    if check_issue_resolved_upstream "$issue"; then
        log "Skipping issue #$issue ($_UPFRONT_SKIP_REASON)"
        update_issue_field "$issue" "status" "skipped"
        # Record the reason so the post-run skip summary attributes this
        # to the up-front gate rather than printing "unknown reason"
        # under the preflight-validation heading.
        update_issue_field "$issue" "error" "$_UPFRONT_SKIP_REASON"
        if [[ -n "$_UPFRONT_SKIP_PR" ]]; then
            update_issue_field "$issue" "pr" "$_UPFRONT_SKIP_PR" "true"
        fi
        update_progress
        # `continue` bypasses the terminal emit below, so emit here — every
        # issue must produce exactly one issue_end event for telemetry.
        emit_event "issue_end" "issue_num=$issue" "outcome=skipped"
        continue
    fi

    if process_issue "$issue"; then
        consecutive_failures=0
        if [[ "$_PREFLIGHT_SKIPPED" == true ]]; then
            log "Issue #$issue skipped (preflight): ${_SKIP_REASON:-unknown reason}"
            emit_event "issue_end" "issue_num=$issue" "outcome=skipped"
        elif [[ -n "$_TERMINAL_STATUS" ]]; then
            # already_done, merge_blocked, budget_exceeded (#809) — process_issue
            # returns 0 for these to keep them out of consecutive_failures, but
            # they are not a genuine success and must not be reported as one.
            log "Issue #$issue ended: $_TERMINAL_STATUS"
            emit_event "issue_end" "issue_num=$issue" "outcome=$_TERMINAL_STATUS"
        else
            log "Issue #$issue processed successfully"
            emit_event "issue_end" "issue_num=$issue" "outcome=success"
        fi
    else
        consecutive_failures=$((consecutive_failures + 1))
        exit_code=1
        log "Issue #$issue failed. Consecutive failures: $consecutive_failures / $MAX_CONSECUTIVE_FAILURES"
        emit_event "issue_end" "issue_num=$issue" "outcome=failed"

        if (( consecutive_failures >= MAX_CONSECUTIVE_FAILURES )); then
            log_error "CIRCUIT BREAKER: $MAX_CONSECUTIVE_FAILURES consecutive failures. Stopping batch."
            set_state "circuit_breaker"
            emit_event "batch_paused" "consecutive_failures:=$consecutive_failures" "max_failures:=$MAX_CONSECUTIVE_FAILURES"
            exit_code=2
            break
        fi
    fi

    # Issue #949: halt before waiting on a PR or starting another issue.
    if [[ "$_TERMINAL_STATUS" == "api_error" ]]; then
        halt_on_api_error "$issue"
        break
    fi

    # Do not fork the next issue while this issue's PR is still open (issue
    # #861). Applies to failures too: a merge_blocked issue leaves exactly
    # the open PR the next branch would conflict with. A timeout halts the
    # batch the way the circuit breaker does — exit_code=2, remaining issues
    # untouched and still `pending` in the manifest.
    _wait_rc=0
    wait_for_pr_merged "$issue" || _wait_rc=$?
    if ((_wait_rc == 2)); then
        # Held open by REQUIRE_MANUAL_MERGE (#1006): a deliberate halt with
        # its own state and exit code, distinct from the circuit breaker.
        set_state "halted_on_manual_merge"
        exit_code=3
        break
    elif ((_wait_rc != 0)); then
        exit_code=2
        break
    fi

    # Per-batch token/cost budget breaker (issue #583).  Checked after every
    # processed issue — success or failure — mirroring the consecutive-failure
    # circuit breaker above.  A HARD breach halts the batch with the terminal
    # budget_exceeded state (exit code 2); the batch is never resumed on a
    # budget halt.  Disabled by default, so no behaviour change until an
    # operator sets MAX_BATCH_TOKENS / MAX_BATCH_COST_USD.
    if ! check_batch_budget; then
        log_error "BATCH BUDGET BREAKER: cumulative token/cost ceiling exceeded. Stopping batch."
        set_state "budget_exceeded"
        emit_event "budget_exceeded" \
            "scope=batch" \
            "used_tokens:=${_BATCH_TOKENS_USED:-0}" \
            "max_tokens:=${MAX_BATCH_TOKENS:-0}" \
            "used_cost_usd:=${_BATCH_COST_USED:-0}" \
            "max_cost_usd:=${MAX_BATCH_COST_USD:-0}"
        exit_code=2
        break
    fi
done

# Post-batch sweep: enrich any needs-explore follow-up issues that were
# created during this run.  Runs even when the circuit breaker fired so
# that follow-ups from the issues that DID complete get enriched.
# Failures inside sweep_enrich_followups are warnings only — they never
# change exit_code or the batch state.  The exception is an API-error halt
# (issue #1271): every enrich dispatch would hit the same error, so skip.
if [[ "$ENRICH_FOLLOWUPS" == true ]]; then
	if [[ "$(jq -r '.state' "$STATUS_FILE")" == "api_error" ]]; then
		log_warn "Sweep: batch halted on API error — follow-ups not enriched"
	else
		sweep_enrich_followups
	fi
fi

# Post-batch sweep: implement follow-up issues created during this run as a
# second wave.  Runs after sweep_enrich_followups (above) so that any
# needs-explore follow-ups are enriched before being implemented.
# Failures inside sweep_implement_followups are warnings only — they never
# change exit_code or the batch state.  The exception is an API-error halt
# (issue #949), which stops the batch; after one, no follow-up is started.
if [[ "$IMPLEMENT_FOLLOWUPS" == true ]]; then
	if [[ "$(jq -r '.state' "$STATUS_FILE")" == "api_error" ]]; then
		log_warn "Sweep: batch halted on API error — follow-ups not started"
	else
		sweep_implement_followups
	fi
fi

# Final state (issue #690: a batch that skipped work is not fully clean,
# even when nothing outright failed — progress.skipped must be consulted
# here, not just progress.failed, so an all-skipped batch stops reporting
# "completed").
final_failed=$(jq '.progress.failed' "$STATUS_FILE")
final_skipped=$(jq '.progress.skipped' "$STATUS_FILE")
if (( exit_code == 2 || exit_code == 3 )); then
    # Circuit breaker / manual-merge / API-error halt already set state
    :
elif (( final_failed > 0 )); then
    set_state "completed_with_errors"
elif (( final_skipped > 0 )); then
    set_state "completed_with_skips"
else
    set_state "completed"
fi

log "=========================================="
log "Batch Complete"
log "=========================================="
log "Final state: $(jq -r '.state' "$STATUS_FILE")"
log "Progress: $(jq -c '.progress' "$STATUS_FILE")"

# Surface non-blocking deploy-verify failures so they are not silently
# missed across a multi-issue batch. The failures are recorded per-issue
# (deploy_verify_failed: true) by process_issue() when the implement-issue
# orchestrator sets stages.deploy_verify.deploy_cmd_failed = true.
_dv_failed_count=$(jq \
    '[.issues[] | select(.deploy_verify_failed == true)] | length' \
    "$STATUS_FILE" 2>/dev/null) || _dv_failed_count=0
if ((_dv_failed_count > 0)); then
    log_warn "=========================================="
    log_warn "DEPLOY-VERIFY FAILURES: $_dv_failed_count issue(s)"
    log_warn "(non-blocking — issue comment has details)"
    log_warn "=========================================="
    while IFS= read -r _dv_entry; do
        log_warn "  $_dv_entry"
    done < <(jq -r \
        '.issues[]
         | select(.deploy_verify_failed == true)
         | "Issue #\(.number) PR \(.pr // "N/A"): deploy command failed"' \
        "$STATUS_FILE" 2>/dev/null)
fi

# Surface preflight-skipped issues so operators can see which issues
# were skipped and why (missing tasks or needs-explore label).
# Skipped issues are non-fatal and excluded from consecutive_failures,
# but they must be visible in the post-run summary for triage.
_skipped_count=$(jq \
    '[.issues[] | select(.status == "skipped")] | length' \
    "$STATUS_FILE" 2>/dev/null) || _skipped_count=0
if ((_skipped_count > 0)); then
    log_warn "=========================================="
    log_warn "SKIPPED: $_skipped_count issue(s)"
    log_warn "(preflight validation, or already resolved upstream)"
    log_warn "=========================================="
    while IFS= read -r _skip_entry; do
        log_warn "  $_skip_entry"
    done < <(jq -r \
        '.issues[]
         | select(.status == "skipped")
         | "Issue #\(.number): \(.error // "unknown reason")"' \
        "$STATUS_FILE" 2>/dev/null)
fi

# Surface reconciled process-pr results that carried permission denials
# (follow_ups_unverified, #1135). Warning only: never changes batch state or
# the exit code.
_fu_unverified_count=$(jq \
    '[.issues[] | select(.follow_ups_unverified == true)] | length' \
    "$STATUS_FILE" 2>/dev/null) || _fu_unverified_count=0
if ((_fu_unverified_count > 0)); then
    log_warn "=========================================="
    log_warn "FOLLOW-UPS UNVERIFIED: $_fu_unverified_count issue(s)"
    log_warn "(process-pr had permission denials; check PR for follow-ups)"
    log_warn "=========================================="
    while IFS= read -r _fu_entry; do
        log_warn "  $_fu_entry"
    done < <(jq -r \
        '.issues[]
         | select(.follow_ups_unverified == true)
         | "Issue #\(.number) PR \(.pr // "N/A")"' \
        "$STATUS_FILE" 2>/dev/null)
fi

_batch_outcome=$(jq -r '.state' "$STATUS_FILE" 2>/dev/null)
[[ -z "$_batch_outcome" || "$_batch_outcome" == "null" ]] && _batch_outcome="failed"
emit_event "batch_end" "outcome=$_batch_outcome"

# -----------------------------------------------------------------------------
# COST/TOKEN TREND GUARD (advisory, non-blocking — issue #585)
#
# Evaluate this batch's MT/issue against a rolling baseline of recent batch
# summaries. The guard reads the batch cost_summary token totals (rolled up
# from #580's per-issue cost_summary) and NO-OPs cleanly when cost_summary is
# absent or carries only total_cost_usd (no token totals). Its
# verdict is attached to summary.json as cost_rollup / trend_warning and, when
# a drift is detected, surfaced on the event stream as cost_trend_warning.
# Every failure mode degrades to a benign noop verdict so the guard can never
# block or fail the batch.
# -----------------------------------------------------------------------------
_trend_verdict='{"status":"noop","warning":false}'
_trend_guard="$SCRIPT_DIR/cost-trend-guard.sh"
if [[ -x "$_trend_guard" ]]; then
    _trend_out=$("$_trend_guard" \
        --current "$STATUS_FILE" \
        --history-dir "$(dirname "$LOG_BASE")" 2>/dev/null) || _trend_out=""
    if [[ -n "$_trend_out" ]] && printf '%s' "$_trend_out" | jq empty 2>/dev/null; then
        _trend_verdict="$_trend_out"
    fi
fi

_trend_warn=$(printf '%s' "$_trend_verdict" | jq -r '.warning // false' 2>/dev/null)
if [[ "$_trend_warn" == "true" ]]; then
    _trend_msg=$(printf '%s' "$_trend_verdict" | jq -r '.message // "cost trend regression detected"')
    log_warn "Cost trend guard: $_trend_msg"
    emit_event "cost_trend_warning" \
        "latest_mt_per_issue:=$(printf '%s' "$_trend_verdict" | jq -c '.latest_mt_per_issue // 0')" \
        "baseline_mt_per_issue:=$(printf '%s' "$_trend_verdict" | jq -c '.baseline_mt_per_issue // 0')" \
        "factor:=$(printf '%s' "$_trend_verdict" | jq -c '.factor // 0')" \
        "window:=$(printf '%s' "$_trend_verdict" | jq -c '.window // 0')"
fi

# Write summary — include deploy_verify_failed and skipped counts in
# .progress so consumers can query them without iterating .issues[]. The
# cost_rollup / trend_warning fields carry the advisory trend guard verdict.
jq --argjson trend "$_trend_verdict" '{
    state: .state,
    base_branch: .base_branch,
    progress: (.progress + {
        deploy_verify_failed:
            ([.issues[] | select(.deploy_verify_failed == true)] | length),
        skipped:
            ([.issues[] | select(.status == "skipped")] | length),
        follow_ups_unverified:
            ([.issues[] | select(.follow_ups_unverified == true)] | length)
    }),
    issues: [.issues[] | {
        number, status, pr, follow_ups, error, deploy_verify_failed,
        follow_ups_unverified: (.follow_ups_unverified // false),
        deferred_follow_ups: (.deferred_follow_ups // [])
    }],
    cost_summary: (.cost_summary // null),
    cost_rollup: {
        latest_mt_per_issue: ($trend.latest_mt_per_issue // null),
        baseline_mt_per_issue: ($trend.baseline_mt_per_issue // null),
        window: ($trend.window // null),
        factor: ($trend.factor // null)
    },
    trend_warning: ($trend.warning // false),
    log_dir: .log_dir,
    completed_at: (now | todate)
}' "$STATUS_FILE" > "$LOG_BASE/summary.json"

log "Summary written to $LOG_BASE/summary.json"

exit $exit_code
