---
name: repo-status
description: Use when the user asks where things stand, what is open across their projects, or for the status of their repos; prints one compact report of every git repo under the home folder (dirty files, branch, worktrees, merged-but-undeleted branches, open PRs with CI state, instructions or skills only one agent can see) plus the learning inbox count. With --outside, lists the user's open pull requests in other people's repos and which wait on the user.
---

# Repo Status

One read-only report across the user's repos, instead of running `git status`,
`git worktree list` and `gh pr list` in each one.

## Run

```sh
python3 <this skill's directory>/status.py            # every repo under ~
python3 <this skill's directory>/status.py --fetch    # fetch first, for current merge state
python3 <this skill's directory>/status.py ~/nix ~/trading
python3 <this skill's directory>/status.py --outside  # open PRs in other people's repos
```

The skill directory is `~/.claude/skills/repo-status` for Claude Code and
`~/.codex/skills/repo-status` for Codex. Repos are found at most two levels
under `~` (so `~/academic/*` too), skipping hidden directories and `~/other`.
Paths given as arguments, or in `REPO_STATUS_REPOS` (colon or space separated),
replace that list. It needs `git`; without `gh` the PR lines are left out.

## Reading it

```text
trading  main  clean  ahead 1
  agents: Codex cannot see skills: lecture (move to .agents/skills, link .claude/skills)
  worktrees: s009 [study/S009] (3 dirty); old-scan (merged, removable)
  merged, not deleted: docs/foo, scan/bar
  PR #128 Title… [agent-setup] ci pass review required
learning inbox: 8 open candidates, 2 notes for other repos
```

- First line per repo: path under `~`, current branch, dirty count, and how
  far it is ahead of or behind its upstream.
- `agents:` what only one agent can see. Claude Code reads `CLAUDE.md`
  (which may be just `@AGENTS.md`) and `.claude/skills`; Codex reads
  `AGENTS.md`, `CLAUDE.md` through the `project_doc_fallback_filenames`
  fallback (set globally by nix), and `.agents/skills`. The standard layout is
  skills in `.agents/skills` with `.claude/skills` a symlink to it.
- Worktree notes: `merged` (its PR merged, ancestry, or upstream gone; squash
  merges count), `removable` (merged and clean), `stale Nd, no PR` (last
  commit at least 14 days old, `--stale-days` to change), `missing, prunable`.
- `merged, not deleted`: local branches with no worktree that are merged.
- PR lines: `ci pass`, `ci pending (n)`, `ci fail: <check names>`, or
  `ci no checks`, then draft and review state.
- Without `--fetch` merge state is as of the last fetch.

`--outside` prints one line per PR: age, conflict, review state and CI.

- `WAITS ON US` (listed first): a person's comment or review is newer than the
  user's last comment, review or commit. That may be an approval that needs no
  answer, so read it before saying so. Bots are only counted
  (`2 new from bots`); a bot under an ordinary account name counts as a person.
- `awaiting approval`: checks a maintainer has to allow; nothing for the user to
  fix. `running` can also be a check that never reports.

## Rules

- Report; do not act. Never comment on, close or merge an outside PR from
  here. Removing a worktree, deleting a branch or merging a PR
  is a separate step the user asks for, following that repo's own rules (some
  repos say never to remove a worktree another session uses, or one with
  changes you did not make).
- Summarise for the user by what needs them: failing CI, dirty work, PRs
  waiting for review, cleanup that is safe. Leave out repos with nothing open.
