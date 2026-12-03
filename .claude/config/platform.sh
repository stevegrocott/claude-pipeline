#!/bin/bash
# Platform configuration for this project
# Modified by /adapting-claude-pipeline during setup

# Issue tracker
TRACKER="${TRACKER:-github}"              # github | jira
TRACKER_CLI="${TRACKER_CLI:-gh}"          # gh | acli
JIRA_PROJECT="${JIRA_PROJECT:-}"          # Jira project key (e.g., KIN) — only used when TRACKER=jira
JIRA_DEFAULT_ISSUE_TYPE="${JIRA_DEFAULT_ISSUE_TYPE:-Task}"
JIRA_DONE_TRANSITION="${JIRA_DONE_TRANSITION:-Done}"
JIRA_IN_PROGRESS_TRANSITION="${JIRA_IN_PROGRESS_TRANSITION:-In Progress}"

# Git host
GIT_HOST="${GIT_HOST:-github}"            # github | gitlab
GIT_CLI="${GIT_CLI:-gh}"                  # gh | glab

# Merge strategy
MERGE_STYLE="${MERGE_STYLE:-squash}"      # squash | merge | rebase
# AUTO_MERGE: set to 1 to automatically merge the PR after all checks pass.
# MERGE_STYLE (above) controls the merge method used when AUTO_MERGE=1.
#
# AUTO_MERGE=0 does NOT hold a PR open under implement-issue or handle-issues.
# Those run merge_pr as an unconditional pipeline stage, so a PR can merge
# with AUTO_MERGE=0 set. Use REQUIRE_MANUAL_MERGE below to require review.
AUTO_MERGE="${AUTO_MERGE:-0}"             # 0 = manual merge | 1 = auto-merge when checks pass

# REQUIRE_MANUAL_MERGE: set to 1 to hold every PR open for a human.
# The merge_pr stage then reports merge_blocked, comments on the PR and the
# issue saying why, and exits 0 — a held PR is not counted as a failure.
# Use it where unreviewed code reaching the base branch is unacceptable,
# for example a repository whose code writes to a production system.
REQUIRE_MANUAL_MERGE="${REQUIRE_MANUAL_MERGE:-0}"   # 0 = pipeline may merge | 1 = human merges

# PR_REVIEW_MODEL: model for the PR review stage. Defaults to sonnet at every
# diff-size tier. Set to opus for a stronger reviewer.
# This is the only lever: the value used to be hard-coded in
# get_pr_review_config(), and model-config.sh does not govern this stage.
# Note the review also runs under an --agent, and that agent's own `model:`
# frontmatter (.claude/agents/code-reviewer.md) takes precedence, so change
# both if you want the review on opus.
PR_REVIEW_MODEL="${PR_REVIEW_MODEL:-sonnet}"        # sonnet | opus | haiku
# MERGE_MR_NON_BLOCKING_CHECKS: comma-separated CI check names whose failure must
# NOT block the merge (informational jobs — `continue-on-error`, a known-red
# baseline being burned down). GitHub reports such a PR as UNSTABLE; without
# this the merge gate refuses it even when every blocking check is green
# (issue #861). Matched exactly against the check-run name. Empty = none.
MERGE_MR_NON_BLOCKING_CHECKS="${MERGE_MR_NON_BLOCKING_CHECKS:-}"  # e.g. "frontend-unit-tests"

# Test commands (set during /adapt based on project stack)
TEST_UNIT_CMD="${TEST_UNIT_CMD:-}"        # e.g., "npm test", "vendor/bin/phpunit", "pytest"
# TEST_TS_RUNNER: which command the blocking test loop runs for the
# typescript, ts-frontend, frontend and mixed change scopes.
#   auto     (default) TEST_UNIT_CMD when it is set and the repo has no
#            tracked jest.config.* and no "jest" key in any tracked
#            package.json; otherwise Jest
#   jest     always Jest (incremental, changed test files only)
#   unit-cmd always TEST_UNIT_CMD (whole suite on every iteration)
TEST_TS_RUNNER="${TEST_TS_RUNNER:-auto}"  # auto | jest | unit-cmd
TEST_E2E_CMD="${TEST_E2E_CMD:-}"          # e.g., "npx playwright test" — empty if no E2E
TEST_E2E_BASE_URL="${TEST_E2E_BASE_URL:-}"
# E2E_CONTAINER_REBUILD: gates the docker-compose rebuild/health-check that
# rebuild_and_health_check() runs before E2E (test loop and e2e_verify stage).
# Default true — every consumer keeps today's behavior unless it opts out.
# Set to false for consumers whose test runner starts its own dev server
# (Playwright webServer, Vite preview, `next dev`) and has no docker-compose
# file — the rebuild is skipped, E2E still runs, and the skip is logged
# (e2e_rebuild_note at the test loop; rebuild_status/health_status=skipped
# at e2e_verify) instead of being inferred from silence.
E2E_CONTAINER_REBUILD="${E2E_CONTAINER_REBUILD:-true}"
# TDD reordering for E2E: default true when TEST_E2E_CMD is set; set false to keep smoke tests only without TDD reordering
if [[ -z "${E2E_TDD_ENABLED:-}" ]]; then
  [[ -n "${TEST_E2E_CMD:-}" ]] && E2E_TDD_ENABLED=true || E2E_TDD_ENABLED=false
fi

# Context Mode opt-in — https://github.com/mksglu/context-mode (ELv2 license)
# Claude Code plugin that sandboxes large tool outputs (~98% token reduction),
# persists session state to SQLite, and provides FTS5/BM25 markdown search.
# Enables `ctx doctor` / `ctx stats` health checks in context-mode-check.sh.
# When 0 (default), ctx checks are skipped gracefully when ctx is not installed.
# When 1, ctx MUST be installed — the health check exits non-zero when absent.
#
# Setup:    Inside a Claude Code session:
#             /plugin marketplace add mksglu/context-mode
#             /plugin install context-mode@context-mode
#             /reload-plugins
#           Then verify: /context-mode:ctx-doctor
# Enable:   CONTEXT_MODE_ENABLED=1 — upstream repo: set below.
#           Consumer repos: export in shell profile (~/.bashrc, ~/.zshrc)
#           or in a gitignored local env file (.claude/env.local) instead.
#           This file is seeded once by sync.sh and never overwritten, so
#           editing it is safe; env vars keep per-developer opt-ins out of git.
# Rollback: CONTEXT_MODE_ENABLED=0  (or unset CONTEXT_MODE_ENABLED)
#           Inside Claude Code: /plugin uninstall context-mode → /reload-plugins
#           Remove any Context Mode entries added to .claude/settings.local.json
#           (this file is gitignored).
CONTEXT_MODE_ENABLED="${CONTEXT_MODE_ENABLED:-0}"

# RTK (Rust Token Killer) opt-in — https://github.com/rtk-ai/rtk
# Rewrites verbose commands (git status, ls, grep, find, git diff, test
# runners) and filters/truncates output, cutting LLM token use 60-90%.
# Scoped to THIS repo only — never run `rtk init -g` (global hook).
#
# Setup:    brew install rtk
#           OR: curl -fsSL https://rtk.sh | sh
#           Set RTK_ENABLED=1 in your environment or export it before running.
# Enable:   RTK_ENABLED=1
# Rollback: RTK_ENABLED=0  (or unset RTK_ENABLED)
#           Remove the PreToolUse hook entry from .claude/settings.local.json
RTK_ENABLED="${RTK_ENABLED:-0}"

# Frontend path patterns — pipe-separated globs used by _matches_frontend_pattern()
# to decide whether a branch touches frontend code (gates E2E verification)
# e.g., "src/components/*|src/pages/*|tests/e2e/*"
FRONTEND_PATH_PATTERNS="${FRONTEND_PATH_PATTERNS:-}"

# E2E spec path patterns — pipe-separated globs used by
# _diff_includes_e2e_spec_paths() to decide whether a branch changes a
# Playwright/Cypress spec.  A match runs the e2e_verify stage on its own,
# independent of FRONTEND_PATH_PATTERNS: a PR whose only relevant change is a
# brand-new spec matches no frontend path, so without this the spec's first
# real execution is the repo's own CI after merge (issue #872).
# Defaults to "tests/e2e/*" in the orchestrator when unset here.
# e.g., "tests/e2e/*|e2e/*.spec.ts|cypress/e2e/*"
TEST_E2E_PATH_PATTERNS="${TEST_E2E_PATH_PATTERNS:-tests/e2e/*}"

# API route path patterns — pipe-separated globs used to recognise files that
# define HTTP API routes/endpoints; a match runs the acceptance-test stage.
# Each repo-relative path is matched with a leading "/" prepended, so patterns
# need a leading "*/" (e.g. "*/routes/*", not "src/routes/*").  Empty or unset
# falls back to this default (it never disables detection).
# Default mirrors _default_api_route_patterns() in the orchestrator: routes/
# files with a ts, tsx, js, mjs or cjs extension.
# e.g., "*/app/api/*.ts|*/pages/api/*.ts|*/routes/*.ts"
API_ROUTE_PATH_PATTERNS="${API_ROUTE_PATH_PATTERNS:-*/routes/*.ts|*/routes/*.tsx|*/routes/*.js|*/routes/*.mjs|*/routes/*.cjs}"

# Test path patterns — pipe-separated globs used by _undeclared_test_edits()
# to recognise test files.  An implement stage that modifies a PRE-EXISTING
# file matching one of these, which the task never declared, is recorded in
# DEGRADED_STAGES as implement:undeclared_test_edit:<path> (issue #969): the
# commonest way to force a green test loop is rewriting the failing assertion.
# Set to your repo's layout; empty disables the guard.
# e.g., "tests/*|*/tests/*|*.test.ts|*.spec.ts|*_test.py"
TEST_PATH_PATTERNS="${TEST_PATH_PATTERNS:-tests/*|test/*|*/tests/*|*/test/*|*/__tests__/*|*.test.*|*.spec.*|*_test.*|test_*|*.bats}"

# E2E_VERIFY_BLOCKING — when 1 (default), a PR that changes a file matching
# TEST_E2E_PATH_PATTERNS is not auto-merged while e2e_verify is degraded
# (no run on the branch reported a single test executing).  Set to 0 for a
# repo with no local stack, where e2e_verify can never measure anything.
E2E_VERIFY_BLOCKING="${E2E_VERIFY_BLOCKING:-1}"

# Migration path patterns — pipe-separated globs used by _select_deploy_cmd()
# to detect when a branch touches database migrations (schema changes, seeders,
# data fixes).  Matching files promote a Tier-3 backend deploy to Tier 2
# (local build first, then full remote deploy).
# e.g., "migrations/*|db/migrate/*|prisma/migrations/*"
MIGRATION_PATH_PATTERNS="${MIGRATION_PATH_PATTERNS:-}"

# Extra commit paths — pipe-separated globs of additional files that
# guard_commit_path_allowlist() (implement-issue-orchestrator.sh) admits
# beyond its built-in allowlist (tests/, docs/**, recognised source-code
# extensions, root-level markdown). Nested markdown outside docs/ — e.g. a
# project that keeps documentation in context/ or adr/ — falls through to
# the default arm and is rejected unless listed here, as are generated
# lockfiles, build manifests, or config snapshots that must travel with
# the change. Empty by default so nothing extra is staged.
# e.g., "context/**|package-lock.json|.claude/config/*.lock"
# Pipeline JSON schemas are source, not config: they constrain the structured
# output of the review/implement stages, so a change to a gate often requires
# changing the schema that carries its verdict. .json is not in the built-in
# allowlist, so without this the pipeline cannot commit its own schemas.
# Both copies are listed: ./sync.sh bundle mirrors each schema into the
# plugin bundle, and Bundle Parity fails if only the canonical copy lands.
EXTRA_COMMIT_PATHS="${EXTRA_COMMIT_PATHS:-.claude/scripts/schemas/*.json|plugins/pipeline-core/scripts/schemas/*.json}"

# Change-aware deploy tiers — _select_deploy_cmd() selects the deploy command
# based on which files changed in the merged commit (first match wins):
#
#   Tier 0  empty diff → DEPLOY_VERIFY_CMD (fail-safe; never downgrade)
#   Tier 1  no apps/backend or packages/ changes →
#           DEPLOY_VERIFY_CMD --health-only  (frontend-only; skip rebuild)
#   Tier 2  backend + MIGRATION_PATH_PATTERNS match →
#           DEPLOY_LOCAL_CMD && DEPLOY_VERIFY_CMD  (local first, then remote)
#           (falls back to DEPLOY_VERIFY_CMD when DEPLOY_LOCAL_CMD unset)
#   Tier 3  backend, no migration, DEPLOY_LOCAL_CMD set →
#           DEPLOY_LOCAL_CMD only  (~5-10 min vs 60-120 min remote deploy)
#           (falls back to DEPLOY_VERIFY_CMD when DEPLOY_LOCAL_CMD unset)
#
# Activate Tier-3 local-only deploys: set DEPLOY_LOCAL_CMD below.
# Promote Tier-3 to Tier-2 on migrations: set MIGRATION_PATH_PATTERNS above.
#
# DEPLOY_LOCAL_CMD — shell command that builds/starts the app locally
# (e.g., "npm run dev", "./scripts/start-local.sh", "docker compose up -d").
# Leave empty to skip local-launch steps entirely.
DEPLOY_LOCAL_CMD="${DEPLOY_LOCAL_CMD:-}"
# Set DEPLOY_VERIFY_CMD to a shell command that triggers a deploy to the target
# environment (e.g., "./scripts/deploy-test.sh").  Leave empty to skip the stage.
# Set DEPLOY_VERIFY_HEALTH_URL to the health-check endpoint of that environment;
# the orchestrator polls it at 10 s intervals for up to 15 min (90 retries).
DEPLOY_VERIFY_CMD="${DEPLOY_VERIFY_CMD:-}"
DEPLOY_VERIFY_HEALTH_URL="${DEPLOY_VERIFY_HEALTH_URL:-}"
DEPLOY_VERIFY_TIMEOUT_SECS="${DEPLOY_VERIFY_TIMEOUT_SECS:-900}"  # Max seconds to poll health URL (default 15 min)

# Claude CLI (resolve path for non-interactive shells where aliases aren't available)
if [[ -z "${CLAUDE_CLI:-}" ]]; then
  if [[ -x "$HOME/.claude/local/claude" ]]; then
    CLAUDE_CLI="$HOME/.claude/local/claude"
  else
    CLAUDE_CLI="claude"
  fi
fi

# Lint and format (set during /adapt)
# FORMAT_CMD is run by the pipeline on the worktree before the PR push, so
# formatting changes land in the PR. Leave empty to skip.
LINT_CMD="${LINT_CMD:-}"
FORMAT_CMD="${FORMAT_CMD:-}"

# Project context file — project teams write their patterns, conventions, and
# architecture notes here so that agents have consistent codebase context.
# The orchestrator injects this file into agent prompts when it exists.
PLATFORM_CONTEXT_FILE="${PLATFORM_CONTEXT_FILE:-.claude/config/context.md}"

# Orchestrator iteration limits (override defaults from implement-issue-orchestrator.sh)
MAX_QUALITY_ITERATIONS="${MAX_QUALITY_ITERATIONS:-5}"
MAX_TEST_ITERATIONS="${MAX_TEST_ITERATIONS:-7}"
MAX_PR_REVIEW_ITERATIONS="${MAX_PR_REVIEW_ITERATIONS:-2}"
MAX_VALIDATION_FIX_ITERATIONS="${MAX_VALIDATION_FIX_ITERATIONS:-2}"
MAX_E2E_FIX_ITERATIONS="${MAX_E2E_FIX_ITERATIONS:-2}"
# Bounded CI fix attempts when merge-mr fails on a failing check (#1141); 0 = off
MAX_CI_FIX_ITERATIONS="${MAX_CI_FIX_ITERATIONS:-1}"
MAX_ORCHESTRATOR_WALL_TIME="${MAX_ORCHESTRATOR_WALL_TIME:-10800}" # seconds (default 3 hours — long-running issues with many tasks or slow test suites can easily exceed 1 hour)
MAX_TASK_WALL_TIME_SECS="${MAX_TASK_WALL_TIME_SECS:-1800}"       # seconds per parallel task (default 30 min —
                                                                   # a floor beneath the complexity-derived ceiling:
                                                                   # get_stage_timeout() grants up to 3600s per
                                                                   # attempt for L-complexity tasks, and a task can
                                                                   # retry across several review attempts, so raise
                                                                   # this via env var for large/complex batches)
