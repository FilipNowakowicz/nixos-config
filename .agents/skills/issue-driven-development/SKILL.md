---
name: issue-driven-development
description: Use when taking a scoped GitHub issue, review finding, roadmap item, or bug report through implementation, validation, PR/CI, merge, cleanup, and optional learning capture.
---

# Issue-Driven Development

Use this workflow for non-trivial implementation work, especially when the task
starts from a scoped issue, review finding, CI failure, roadmap item, or bug.
If the source item is still vague, use `issue-tdd` first.

## Workflow

1. Establish the source item:
   - GitHub issue/PR review comment, local review note, roadmap entry, CI failure,
     or user-stated bug.
   - For a GitHub issue, run
     `.agents/scripts/agent-issue-readiness --issue <n>` to check it has the
     sections an implementation agent needs (problem/desired outcome or
     summary, acceptance criteria, non-goals, validation, risk/rollback). If it
     reports missing sections, use `issue-tdd` to fill them in before editing.
   - When resuming work that is missing from the current tree, or when the
     running/booted system differs from it, search other refs before
     reimplementing. Search with
     `git log --all --oneline -S '<distinctive-token>' -- <path>` and
     `git reflog --all`. A sibling branch can contain the change
     that produced the live generation. Inspect the matching diff first;
     a missing file on HEAD does not prove the work was lost.
2. Confirm or restate the acceptance criteria in concrete terms:
   - What behavior changes?
   - What must not change?
   - What command/check will prove completion?
   - What decisions are already answered or explicitly out of scope?
   - If the issue names specific identifiers/paths to keep, rename, or remove
     (common in architecture-review-derived issues), grep the repo for those
     names before applying them literally — the issue text itself can have
     stale or transposed names relative to actual usage.
3. Ask only outcome-changing questions before editing:
   - Ask about security posture, ownership, deploy risk, document ownership,
     product behavior, or PR split boundaries.
   - Do not ask permission to inspect, validate, or proceed through routine
     workflow steps.
4. Create or identify the failing check before editing when feasible:
   - Nix invariant, fixture, package check, profile test, smoke test, doc-link check,
     or a narrow command from `scripts/validate.sh`.
5. Create a targeted branch/worktree when useful for isolation.
   - Prefer `codex/<short-scope>` or the established branch prefix.
   - Keep one issue to one PR unless the scope clearly splits.
   - The agent session's GitHub PAT lacks the `workflow` OAuth scope: any
     `git push` (to any branch, not just `main`) that includes changes to
     `.github/workflows/*.yml` is rejected by GitHub before a PR can be
     opened, with no local workaround. If a task calls for workflow-file
     edits, either drop/defer that edit, scope the PR to the remaining files,
     and call out the deferred workflow-file change in the PR description
     (`Refs #NNN`), or flag it to the user upfront so a human/token with
     `workflow` scope can apply it.
6. Implement the smallest durable repo-side fix.
7. Run the acceptance check, then any broader validation justified by the touched surface.
8. Open or update the PR when the user wants the full loop.
   - Link the source issue.
   - Include validation evidence.
   - For Markdown-rich issue or PR bodies, prefer `gh ... --body-file -`
     with a single-quoted heredoc, or an equivalently quoted body file. Do not
     pass Markdown containing backticks through a double-quoted `--body`
     argument; the shell can evaluate those backticks before `gh` receives the
     text.
   - Use `Refs #NNN` when completion needs post-merge or live proof; use
     `Closes #NNN` only when the PR fully satisfies the issue.
   - If `gh pr create` aborts with "you must first push the current branch to
     a remote, or use the --head flag" despite a verified `git push -u`
     (branch pushed and tracked), retry the same command with explicit
     `--head <branch> --base <base-branch>`.
9. Treat long PR CI as asynchronous by default.
   - Do not wait for the full matrix merely because a PR was opened.
   - Watch CI only when the user asks to merge/finish, when repairing a failing
     check, or when the touched surface makes the long check the meaningful
     proof.
   - Read a failure with `.agents/scripts/ci-failure <run-id|pr>`: only the
     failing builds, or the last lines before the error, of each failed job.
   - For dependent follow-up work, prefer a stacked branch/PR over waiting for
     each intermediate PR to finish long checks.
10. Merge only when the requested gate is satisfied.
    - Never merge a PR whose `baseRefName` is not `main`; it lands in the
      feature branch, not `main`.
    - Land a stack of squash-merged PRs bottom-up. Before merging a PR,
      retarget the PR stacked on it (`gh pr edit <next> --base main`):
      `--delete-branch` closes, rather than retargets, PRs based on the
      deleted branch. After the squash, run
      `git rebase --onto origin/main <old-tip-of-merged-branch> <next-branch>`
      and `git push --force-with-lease`; do not merge `main` into the stack
      branch, which conflicts on every shared hunk. Wait for `merge-gate`,
      then repeat.
11. Cleanup merged worktrees/branches only after verifying the merge:
    `.agents/scripts/land-cleanup <branch>` (run from another checkout) checks
    the PR is MERGED, then removes the clean worktree, local and remote branch,
    skipping whatever is already gone.
12. Capture a learning candidate only for reusable, evidence-backed lessons.

## Output Expectations

- Summarize the issue/source item, implementation, validation, and residual risk.
- If no test/check can reasonably be added, say why and name the manual evidence used.
- For full-loop work, include branch/PR state, CI status, merge result, cleanup,
  and whether a learning candidate was warranted.
- Keep branch and PR work targeted; avoid bundling unrelated cleanup.
- If the PR is intentionally left for asynchronous CI, say which focused checks
  passed and whether any required check was already failing.

## Repo-Specific Notes

- Preserve user-owned planning/status docs unless explicitly asked to rewrite them.
- For this git-backed flake, stage newly created files before Nix eval/build checks
  that need to see them.
- Do not include `Co-Authored-By` trailers.
- Before launching an `isolation: "worktree"` subagent for issue/subagent work,
  commit or stash any intentional edits in the primary checkout first.
  Worktree isolation protects files the subagent writes, but the subagent
  shares this checkout's `.git` — a `git reset`/`checkout`/`clean` it runs
  against this checkout's path can still destroy staged/unstaged edits here
  (see learning candidate
  `2026-06-08-worktree-subagent-reset-clobbers-shared-checkout`). The repo's
  `.claude/hooks/guard-agent-dirty-checkout.sh` warns before such a spawn if
  this checkout has uncommitted, non-generated changes. When dispatching the
  subagent, explicitly tell it to operate only inside its assigned worktree
  path and never run git commands against the primary checkout.
- For sequential/stacked `isolation: "worktree"` dispatches (e.g. issue #300's
  subagent finishing before issue #301's is spawned, with #301 building on
  #300's branch), record the primary checkout's current branch and commit
  (`git rev-parse --abbrev-ref HEAD` and `git rev-parse HEAD`) immediately
  before each spawn. After each spawn completes — regardless of reported
  success or failure — verify the primary checkout is still on that branch and
  commit, and restore it (e.g. `git checkout main`) if not, before using it as
  the base for the next dispatch. A worktree-isolated subagent shares the
  primary checkout's `.git`, so a `git checkout`/`branch` operation it runs can
  leave the primary checkout on a foreign branch even when the subagent never
  touches the primary checkout's working-tree files and reports success (see
  learning candidate
  `2026-06-15-worktree-subagent-leaves-primary-checkout-on-foreign-branch`).
- Goals/roadmap cleanup checklist (e.g. `docs/goals/roadmap.md`,
  `docs/goals/*-goals.md`): remove shipped history, but first identify a
  durable-doc home for anything worth keeping (architecture/operations docs)
  before deleting it; keep only forward-looking items; `rg` for cross-references
  to removed sections from other goals/roadmap docs and update or drop them;
  then run `bash scripts/validate.sh docs`.
