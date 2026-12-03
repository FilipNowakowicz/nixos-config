---
name: review-learning-candidates
description: Use when reviewing the learning-candidate inbox by hand, deduplicating candidates, rejecting weak ones, or promoting strong ones into executable checks, hooks, skills, subagents or docs. The unattended learning review (agent-learning review) does the same.
---

# Review Learning Candidates

Review compact learning candidates in the inbox
(`~/.local/state/agent-learning/inbox/`, outside git; see
`.agents/learning/scripts/common.sh`). The learning review (`agent-learning review`)
does this unattended with `.agents/learning/prompts/reviewer.md`; use this
skill when the user asks for a review by hand. Do not run it as part of normal
task wrap-up.

End state of a review pass: every candidate touched is either implemented in a
PR (and `promoted`), `superseded`, `rejected`, or consciously left in the inbox
with a reason. Decided candidates are archived in the repo under
`.agents/learning/candidates/archive/` in the same PR as the promotion, and
removed from the inbox once the PR is open.

## Goal

Turn candidate proposals into the strongest useful repo artifact:

1. assertion / test / CI gate
2. hook (wired for both Claude and Codex)
3. skill
4. subagent
5. doc
6. rejection

Prefer executable enforcement over prose. A candidate that can become a check,
test, or invariant should not be promoted to `CLAUDE.md`.

For candidates already promoted by review and routed `implement-fix` with
`best_form: test`, `best_form: assertion`, `best_form: invariant`, or
`best_form: check`, use
`.agents/learning/scripts/scaffold-promotion-check.sh` to create the failing
check stub and `scripts/validate.sh` wiring before writing prose. The generated
stub is intentionally red until you replace its TODO body with the real
assertion, and it keeps a back-reference to the candidate for audit.

## Workflow

### 1. Triage from metadata

1. Run `bash .agents/learning/scripts/validate-candidates.sh`.
2. Run `bash .agents/learning/scripts/review-candidates.sh` — read status counts,
   the route/form grouping, and the **Expired open candidates** list.
3. Run `bash .agents/learning/scripts/check-candidate-liveness.sh` — it flags
   open candidates whose evidence already landed (PR merged / commit on HEAD).
4. Choose a small batch by `route`, `best_form`, or related `targets`. Open only
   the candidate files in that batch.

### 2. Decide one outcome per candidate

Resolve liveness first: if `check-candidate-liveness.sh` reports **LIKELY
RESOLVED**, or you confirm by hand that the fix already landed, the route is
moot — mark it `superseded` and do not re-implement. `NO SIGNAL` is not a clean
bill of health (the evidence just lacks a pointer); judge it from evidence and
targets. Treat an `implement-fix` candidate as "is a fix still needed?", never
as "a fix is owed" — the fix is often already in tree.

**LIKELY RESOLVED only proves the evidence commits landed, not that the
candidate's `proposed_upgrade` was fully realized — this applies to every
route, not just `implement-fix`.** A commit can patch the reported symptom
while leaving a described structural/systemic fix (e.g. "stop duplicating this
list — derive it from one source") undone, or can simply narrate an
observation in its commit message without ever writing the doc/skill update
the candidate actually asked for. For any candidate whose `proposed_upgrade`
asks for something beyond a value/config fix, diff the current code — or, for
`promote-skill`/`promote-doc`/`promote-hook` routes, `grep` the file(s) in
`targets:` for the actual proposed content — against that specific ask before
marking `superseded`; don't rely on the verdict alone. (Caught live on
`2026-07-24-backup-policy-invariant-drift`: the evidence commits had already
fixed the missing `--group-by host`, but `flake/checks.nix` still hand-duplicated
`backup.nix`'s prune-policy list instead of sharing one source, exactly what the
candidate asked to fix. Caught again on `2026-08-16-trace-anonymous-eval-warning-source`,
a `promote-skill` candidate: its evidence PR #400 merged, but the diff was an
unrelated package swap — the commit body only narrated the tracing technique,
`nix-verification-loop/SKILL.md` never got it, so the candidate still needed
promoting.)

For everything that still needs action:

- `implement-fix`: implement the repo fix, or leave it as explicit backlog if
  the user only asked for triage. If the fix should become a repo check, first
  run the promotion scaffold helper so the PR has a concrete failing assertion
  path instead of a prose reminder.
- `promote-hook`: update a hook and validate it with direct hook tests.
- `promote-skill`: update or create a skill and validate any helper scripts.
- `promote-doc`: update the smallest relevant doc only if no stronger form fits.
- `promote-memory`: use only for low-drift repo navigation or preference facts
  that are too broad for a skill or check.
- `reject`: mark stale, duplicate, unsupported, or low-signal candidates.

### 3. Compact the batch into PRs

Do not open one PR per candidate. Group the decided work so each PR is a single
coherent unit:

- **One PR for executable changes** (invariant / test / CI gate / hook /
  validator script). These are self-checking via `merge-gate` and deserve to be
  reviewed apart from prose.
- **Separate PR(s) for prose** (skill / doc), grouped by the file they touch —
  e.g. all `nix-verification-loop` skill additions together, all
  `docs/operations.md` additions together.

Keep PRs off `main` (branch first) and conflict-free: group so two open PRs
never edit the same file. If a candidate's promotion needs validation, use the
`nix-verification-loop` skill to pick the smallest meaningful check.

### 4. Bookkeep in the same branch

In the PR that implements a promotion, also:

- copy the candidate from the inbox to `candidates/archive/` with its `status`
  flipped (`promoted` / `rejected` / `superseded`) and a `resolution:` line,
  and
- once the PR is open, delete it from the inbox. The archive stays greppable
  (`query-candidates.sh` searches it too) for later dedup and audit.

`status` values:

- `promoted` — implemented in this branch.
- `rejected` — no durable action should be taken.
- `superseded` — another candidate or artifact (often an already-merged fix)
  covers it.
- `open` — still needs later work; leave it in the inbox (do not archive).

## Guardrails

- Do not scan the whole candidate directory before choosing a batch from the
  metadata index.
- Do not promote more than one unrelated batch at once unless the user asks.
- Do not put secrets, host credentials, or transient session facts into docs or
  memory.
- If promotion changes repo behavior, use the `nix-verification-loop` skill to
  pick the smallest meaningful validation.
- Review by a different agent than the one that filed the candidate. The
  unattended review's PRs auto-merge through `merge-gate` when they only touch the
  agent surface; in a hand review, do not merge unless the user asks.
