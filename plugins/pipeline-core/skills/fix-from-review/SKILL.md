---
name: fix-from-review
description: Use when applying code review feedback — reads specific file and line locations from review comments and applies targeted fixes
inputs:
  - name: review_feedback
    type: string
    required: true
    description: Code review comments containing file paths, line numbers, and descriptions of what to fix
outputs:
  - name: fixes_applied
    type: json
    description: Summary of each review item and the fix applied
  - name: commit_sha
    type: string
    description: SHA of the single commit containing all fixes
side_effects:
  - modifies_source_files
  - runs_lint_on_changed_files
  - creates_git_commit
composes: []
failure_modes:
  - id: fix_requires_broad_context
    mitigation: For minor issues defer and note in the summary. For major issues read the minimum additional context needed.
  - id: review_item_ambiguous
    mitigation: Note the item as ambiguous in the summary. Do not guess at the file or line location.
  - id: fix_needs_protected_path
    mitigation: Do not edit the path. Report the item in the summary as needing a human.
---

# Fix From Review

Address code review feedback by making targeted fixes. Work from the review comments — do not explore.

## Rules

1. **The review feedback is provided in the prompt.** It contains file paths, line numbers, and descriptions of what to fix.
2. **For each issue: read only the specific file and line mentioned.** Do not read the whole file unless the fix requires understanding a function signature not visible in the immediate context.
3. **Do NOT explore the repository.** No `ls`, no `find`, no `glob`, no `grep` for patterns. The review tells you exactly where to look.
4. **Do NOT read files not mentioned in the review.** If the review says "fix line 42 of foo.php", read foo.php around line 42. Do not read bar.php "for context".
5. **Do NOT refactor or improve** code beyond what the review requested. Fix only what was flagged.
6. **Commit after all fixes are applied.** One commit, not one per fix.
7. **Never edit hard-denied or non-allowlisted paths**, even when the review asks for it. See [Protected Paths](#protected-paths).

## Protected Paths

The pipeline checks every path in your commit. **One denied path reverts the whole commit**, including your valid fixes, so check each file before you edit, create, or delete it.

| Class | Paths | Can you edit it? |
|---|---|---|
| Hard-denied | `.github/workflows/**` | Never. No setting overrides this. |
| Allowlisted | Root-level `*.md`; `tests/**`, `docs/**`, `prisma/**` (also nested); `docker-compose*.yml`; `.claude/agents/**`, `.claude/skills/**`, `plugins/pipeline-core/skills/**`; source files `.ts .tsx .mts .cts .js .jsx .mjs .cjs .sh .bash .bats .py .go .rb .java .rs .c .cpp .h .hpp .css .scss .sass .less .styl` | Yes |
| Everything else | Config, manifests, lock files, etc. (e.g. `netlify.toml`, `package.json`) | Only if it matches a glob in `EXTRA_COMMIT_PATHS` |

`EXTRA_COMMIT_PATHS` is a pipe-separated list of globs. To check it, read its value in `.claude/config/platform.sh` or the environment (this is allowed despite rule 4). Do not add to it or change it yourself.

When a fix needs a protected path:

- Do not edit it, and do not move the change into another file to get around the rule.
- Apply and commit the other fixes. If none remain, do not create a commit.
- In `summary`, list the item as `NEEDS HUMAN: <path> — <requested change>`. Do not list it in `fixes_applied`.

## Process

```
1. Parse the review feedback — extract file, line, issue for each item
2. For each issue (in file order to minimize reads):
   a. Read the specific file section (±10 lines around the flagged line)
   b. Apply the fix (skip protected paths and mark them NEEDS HUMAN)
3. Run `php -l` (or equivalent lint) on each changed file
4. Stage only allowed files by name (never `git add -A`), then commit all fixes with message: "fix: address PR review feedback"
5. Output summary of fixes applied
```

**Target: 2-4 turns maximum.** Turn 1: read review, read first file. Turn 2-3: apply fixes. Turn 4: commit.

## Severity Handling

- **major issues** — Must fix. These block merge. The exception is a protected path, which you report as needing a human.
- **minor issues** — Fix if trivial (< 2 lines changed). Skip if the fix would require reading additional files or understanding broader context — note as "deferred" in your summary.

## Anti-Patterns

| Temptation | Why it wastes time | Do instead |
|---|---|---|
| Read the full file to "understand context" | Review already provides context | Read only the flagged lines |
| Search for similar patterns elsewhere | Out of scope — review flagged specific locations | Fix only flagged locations |
| Refactor surrounding code | Scope creep — creates new review findings | Fix only what was flagged |
| Run the full test suite | Not your job — test stage handles this | Just lint the changed files |
| Read the issue description | You're fixing review feedback, not re-implementing | Work from the review comments |

## Why This Skill Exists

Without this skill, the fix agent reads the full codebase to "understand context" before making targeted fixes. On AGD-52, the fix stage cost $0.98 and took 9 minutes — Sonnet hit 26 turns exploring before Opus finished in 10 turns. The review feedback already contains everything needed: file, line, what's wrong.
