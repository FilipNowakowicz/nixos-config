# Agent setup for every repo

What Claude Code and Codex get in every repository the user works in, kept in
one folder. Home Manager installs it on `main` through `home/agents/`;
nothing here is specific to this flake. This repo's own agent surface (its
skills, repo map, helper scripts and learning outputs) is in `.agents/`.

| Path                                          | What it is                                                                                                    | Installed by                     | Reaches the agents as                                                           |
| --------------------------------------------- | ------------------------------------------------------------------------------------------------------------- | -------------------------------- | ------------------------------------------------------------------------------- |
| `instructions.md`                             | Global instructions: commits, worktrees, Python, long jobs, URLs                                              | `home/agents/instructions.nix`   | `~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md` and `~/.gemini/GEMINI.md`           |
| `skills/`                                     | Personal skills (repo-status, capture-learning-candidate, release-cleanup, second-opinion, …)                 | `home/agents/skills.nix`         | each linked into `~/.claude/skills/` and `~/.codex/skills/`                     |
| `subagents/`                                  | Claude Code subagents with their report formats: `scout`, `builder`, `reviewer`                               | `home/agents/skills.nix`         | each linked into `~/.claude/agents/`                                            |
| `hooks/agent-guard.sh`                        | Denies reading secret files, agent attribution in commits, PRs and issues, and git arguments zsh would mangle | `home/agents/guards.nix`         | PreToolUse hook merged into `~/.claude/settings.json` and `~/.codex/hooks.json` |
| `hooks/agent-desktop-guard.sh`                | Asks before an agent takes the user's real screen                                                             | `home/agents/desktop.nix`        | PreToolUse hook in `~/.claude/settings.json`                                    |
| `hooks/builder-report-check.py`               | Compares a builder's report with GitHub and the build server; blocks once if they differ                      | `home/agents/skills.nix`         | Stop hook in `~/.claude/agents/builder.md`                                      |
| `hooks/agent-settings-merge.sh`, `hooks/*.jq` | Merge nix's entries into the CLIs' own settings files, keeping everything else                                | `home/agents/settings-merge.nix` | activation                                                                      |
| `usage/`                                      | Claude status line, usage snapshot, notification hook (read by quiet-shell)                                   | `home/agents/usage.nix`          | `~/.claude/settings.json`                                                       |
| `learning/`                                   | The learning loop: miner, review gate, reviewers, prompts, candidate format                                   | `home/agents/learning.nix`       | `agent-learning` CLI and user timers                                            |

The CLIs write their settings files themselves (permissions, trust state), so
those are merged in place on activation rather than owned by Home Manager.

## Where a change goes

- Applies in every repo: here. A rule goes in `instructions.md` only when it
  cannot be a skill or a hook.
- Applies to one repo: that repo's `CLAUDE.md`, `.agents/skills/` (with
  `.claude/skills` a symlink to it) and hooks wired in both
  `.claude/settings.json` and `.codex/hooks.json`. The repo-status skill flags
  a repo where one agent cannot see the other's instructions or skills.

Learning-loop PRs that change `learning/` auto-merge through `merge-gate`;
changes to the rest of this folder reach every repo, so they wait for the user.
