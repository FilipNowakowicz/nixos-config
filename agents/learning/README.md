# Learning Candidates

The learning loop for the agents (Claude Code and Codex), in this repo and every
other repo they work in.
Lessons become **candidates**; once enough wait, a reviewer model that did not write
them verifies each against the source and turns the good ones into durable
artifacts. Agents never self-edit `CLAUDE.md`, skills, hooks, or invariants from
a lesson; promotion is always a separate, reviewed step.

```
sessions --digest--> miner --+
                             +--> inbox --> reviewer --> one PR --> merge-gate
agent in a session ----------+
```

## Candidate vs. agent memory

A learning candidate is a **repo-shared, reviewed** proposal that improves the
artifacts every agent reads (checks, hooks, skills, docs). It is not the same as
an individual agent's private memory:

- Reusable lesson for **any agent working this repo** → learning candidate →
  promote to a check / hook / skill / doc.
- Cross-session context about **you and this project** (your preferences, who an
  agent is, where to navigate) → that agent's own memory store, not here.

If a fact would help a teammate's agent as much as your own, it is a candidate.

## Layout

The loop's machinery is here, in `agents/learning/`, with the rest of what nix
installs for every repo (see [`../README.md`](../README.md)). What it has
produced for this repo stays in this repo's own agent folder,
[`.agents/learning/`](../../.agents/learning/).

- **Inbox** (`~/.local/state/agent-learning/inbox/`, outside git): the open
  queue, one compact YAML file per lesson (`<date>-<slug>.yml`). Keeping it out
  of git means candidates never sit uncommitted in a checkout other agents
  share. `scripts/common.sh` resolves the path (`AGENT_LEARNING_INBOX`
  overrides it).
- `.agents/learning/candidates/archive/`: decided candidates for this repo (`promoted`,
  `rejected`, `superseded`) with a `resolution:` line, committed by the PR that
  decided them. Kept for dedup and audit. Decided candidates for other repos
  stay in `~/.local/state/agent-learning/processed/` (their PR body lists the
  decisions), so those repos collect no learning files; the miner dedupes
  against both.
- `TEMPLATE.yml`: the candidate format (schema v2).
- `prompts/`: the miner and reviewer prompts and their output schemas.
- `.agents/learning/promotions/`: regression checks promoted from candidates
  for this repo, run by `scripts/validate.sh`.
- `scripts/`:
  - `file-candidate.sh` validates and files one candidate.
  - `query-candidates.sh` searches the inbox and archive by metadata, so
    agents never read the queue to dedupe.
  - `review-candidates.sh` and `check-candidate-liveness.sh` are the
    reviewer's triage: grouping, expiry, and whether the evidence already
    landed.
  - `validate-candidates.sh` and `index-candidates.sh` back the others.
  - `digest.py`, `mine.sh`, `review.sh` and `status.sh` run the loop
    (`runtime.sh` holds what they share, and `headless.sh` what any
    unattended `claude -p` loop shares, fleet triage included). The flake check
    `agent-scripts` runs `tests/home/agent-learning-digest.py` against fake
    session stores: which sessions are read, how they are grouped, and the
    size caps.

## Scope: which repo, or every repo

One loop covers every repo with sessions; there is no per-repo copy (trading's
was retired in #698). A candidate names where it lands:

- **One repo** (`scope: repo` or none; `repo:` its path under `~`, such as
  `trading` or `academic/algebra3`, none meaning this repo): the reviewer works
  in a worktree of that repo's default branch
  (`~/.local/share/worktrees/<name>/`) and opens the PR there. Only this repo's
  PRs auto-merge (agent surface plus `merge-gate`); every other repo's PR
  waits for the user. The miner sets `repo:` from the digest's project name,
  and `agent-learning capture` from the current checkout.
- **Every repo** (`scope: global`): promoted into the global instruction file
  both agents read everywhere,
  [`agents/instructions.md`](../instructions.md),
  or a personal skill under `agents/skills/`. Those paths are not
  on the agent surface, so such a PR waits for the user.
- **A project the loop cannot open a PR in** (not a git checkout under `~`
  with a GitHub origin, or since deleted): a note in
  `~/.local/state/agent-learning/other-repos.jsonl`, listed under "For other
  repos" in the next PR for this repo for the user to carry over. Listed notes
  move to `other-repos-listed.jsonl`, which the miner reads so it does not
  repeat them.

## Schema v2

v2 adds the `tooling-wish` type: a skill, hook, check, script or subagent that
would have made the work cheaper. `cost` (optional, any type) records what its
absence cost, such as "4 failed calls in 3 sessions", so the reviewer can rank
wishes. Routes gain `promote-subagent`, and forms gain `subagent`. v1 files
still validate. The optional `scope` field (`repo` or `global`) says where the
lesson applies.

## Capture

Two sources feed the inbox:

- **The daily miner.** `digest.py` condenses the Claude and Codex
  sessions since the last pass in every project (each directory under `~/.claude/projects`, and
  every Codex session), not only `~/nix`: user prompts and corrections, failed
  tool calls, commands repeated three or more times, hook blocks, and session
  size. Sessions under `/tmp` (scratch and test runs, the `-tmp-*` project
  directories) and in hidden directories of `~` are skipped, and so are
  Codex's approval-reviewer transcripts, which only quote another session. Each session is
  filed under its git checkout, linked worktrees under their repo, and the
  digest is grouped by project with this repo first. To keep it bounded, this
  repo may fill 90k characters, any other project 30k, and the whole digest
  160k (about 40k tokens), most friction first. Likely credentials (a value
  piped into `sudo -S`, a token near "password") are redacted, and a fork's or
  resumed session's copy of its parent's history is counted once. The miner (Codex by default,
  Claude Sonnet as fallback, no tools) turns that into at most 8 candidates,
  deduplicated against the inbox and archive. It sees patterns across sessions
  that no single session can.
- **An agent in the moment**, in any repo, through the
  `capture-learning-candidate` personal skill (`agent-learning query`,
  `template` and `capture`), when it holds evidence the transcript would not
  show well. This is optional;
  there is no Stop hook prompting for it any more. That hook used to fire in
  almost every session.

## Promotion hierarchy (read before proposing a destination)

A candidate is routed by `type`, `route`, and `best_form`. A lesson written as
prose only _asks_ a future agent to remember. A lesson written as an executable
check _makes the mistake impossible_ and stays correct because it fails loudly
when the repo changes underneath it. Prefer, in order:

1. **assertion / test / CI gate** — `lib/invariants/`, a NixOS assertion, a
   profile/package/smoke test, a `scripts/validate.sh` check. Self-checking:
   `merge-gate` is the reviewer.
2. **hook**: `.claude/hooks/*`, wired in both `.claude/settings.json` and
   `.codex/hooks.json` (`.agents/scripts/check-agent-sync.sh` enforces it).
3. **skill** — `.agents/skills/*`, loaded on demand by both agents.
4. **subagent** — a focused agent definition for work that would flood the
   main context (research, broad audits).
5. **CLAUDE.md prose** — last resort. Permanent context-budget tax on every
   future invocation, and no safety net if it goes stale. Reserve for genuine
   non-executable judgment.

A candidate that _could_ be executable is not allowed to propose prose.

Use `route: implement-fix` for candidates that are really backlog items, such as
"make `merge-gate` require lint." Use `promote-*` routes for agent behavior
improvements.

## The loop (unattended)

[`home/agents/learning.nix`](../../home/agents/learning.nix)
runs it on `main` as user units; `agent-learning mine|review|status` runs the
same scripts by hand. Interactive Claude sign-ins expire, so the reviewer uses a
`claude setup-token` token from `home/users/user/secrets/agent-learning.yaml`
(`claude_token`; set it with `scripts/rotate-secret.sh set`).

1. **Mine, daily** (`agent-learning-mine.timer`, 10:00): `mine.sh` digests the
   sessions since `last-mined` (when the last pass began) and runs the miner. Neither CLI's agent
   instructions are sent: the miner gets a one-line system prompt, which cuts
   Codex's fixed overhead from ~26k to ~21k tokens and Claude's from ~86k to
   ~2k. Candidates are validated, then filed in one step, so the inbox watcher
   does not start the gate for each. When the miners fail and Claude is
   out of usage, the pass is tried again every hour, on the same sessions, and
   only fails with an alert once nothing has been mined for 3 days.
2. **Gate** (`review.sh`, the `agent-learning-review` unit): after each mining
   pass, and whenever the inbox changes (a path unit, so a session's capture
   counts), it starts a review when at least 5 candidates are reviewable, or at
   least one is and the last review was 7 or more days ago. Below that it exits
   at once. One review runs at a time.
3. **Review, in batches.** A batch holds one repo's candidates; up to 8 fit
   one reviewer. More are split by the area they target (the top directory of the first target), so two
   PRs rarely touch the same files, and at most 2 reviewers run at once; one
   when Claude's 5-hour usage is at 70% or more, none at 90%. Each reviewer is
   Claude Opus with fresh context in its own worktree of its repo's default
   branch, following [`prompts/reviewer.md`](prompts/reviewer.md) (plus
   [`prompts/reviewer-other-repo.md`](prompts/reviewer-other-repo.md) outside
   this repo): it verifies each
   candidate in its batch against the source and promotes (implements and
   validates), rejects, supersedes or defers it. It cannot commit, push or open
   PRs. The batch of a reviewer that crashes or is stopped waits two days. One
   whose repo has no checkout here is parked for 7 days without a reviewer; that
   alone does not fail the unit.
4. **PR per batch.** The script archives the decided candidates, commits,
   opens the PR in the batch's repo, and, for this repo only, enables
   auto-merge when every changed path is on the agent surface (`.agents/`,
   `.claude/`, `.codex/`, `agents/learning/`, `CLAUDE.md` files, `docs/`,
   `tests/`); `merge-gate` is then the gate. A PR that touches anything else
   waits for the user. ntfy (source "Agents") hears of each PR and of failures.
   A reviewer that ends without its structured decisions is not thrown away:
   its changes go to a draft PR (never auto-merged) with its last message, and
   its batch is deferred for 7 days pointing at that PR.
5. **Deferral.** A deferred candidate stays in the inbox with `status:
deferred`, `deferred_until` (30 days) and `deferred_reason`, and is not
   reviewable, nor counted by the gate, before that date.

Thresholds and the reviewer cap are options of `fleet.agentLearning`
(`reviewAt`, `reviewDays`, `maxReviewers`, `mineSchedule`).

### Measuring it

Every mining and review run appends one line to
`~/.local/state/agent-learning/metrics.jsonl`: sessions read, digest and
prompt size, tokens in and out, cost where the CLI reports it, duration, and
candidates filed or decided. `agent-learning status` prints the queue, what
the gate would do now, the recent runs and the next timer. Runs keep their
prompts, outputs and logs under `~/.local/state/agent-learning/runs/` (the
last 30). `agent-learning mine --replay <run dir>` sends a saved prompt to
the miner again and prints the candidates without filing them, so a prompt or
model change can be compared on the same input; `agent-learning review --plan`
shows the gate's decision and batches without running anything.

The `review-learning-candidates` skill is the same review done by hand.

## Lifecycle

- Open candidates live in the inbox until reviewed. One past its `expires`
  date (90 days) shows up in `review-candidates.sh`; the reviewer re-justifies
  or rejects it.
- Decided candidates leave the inbox when their PR is opened, and land in
  `.agents/learning/candidates/archive/` with `status` and `resolution`
  (this repo) or `processed/` (other repos).

Evidence should cite a durable pointer, such as a **PR number** or a SHA on
`main`, not a local branch name. This repo squash-merges, so a pre-merge SHA
stops being an ancestor of `main`. A `#NNN` reference is what
`check-candidate-liveness.sh` can verify.
