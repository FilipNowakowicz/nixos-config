## This batch is for <REPO>

Your worktree is `<REPO>`, not the nix flake. The steps above that name the
flake (`scripts/validate.sh`, `nix-verification-loop`, `merge-gate`,
`scope: global`, the 6-line `CLAUDE.md` budget across the flake) do not apply
here; these do instead:

- Read this repo's `CLAUDE.md`, and `AGENTS.md` when `CLAUDE.md` imports it
  (`@AGENTS.md`), and follow what it says about tests, linting and workflow.
  Validate with this repo's own commands; its CI workflows under
  `.github/workflows/` show them. If it has none, check what you changed
  directly (run the script, render the file) and say so in `pr_summary`.
- Its PR never auto-merges: the user reads it. Keep it small and exact anyway.
- Change the agent surface (`CLAUDE.md`, `AGENTS.md`, skills, hooks, and the
  scripts and tests behind them). The repo's own content (coursework, research
  results, application materials, data) is the user's: touch it only for a
  `repo-fix` with clear evidence, and never rewrite it.
- Both agents work here. Skills belong in `.agents/skills/` with
  `.claude/skills` a symlink to it; hooks wired in `.claude/settings.json` and
  `.codex/hooks.json`. Follow the layout the repo already has; do not migrate
  it for one lesson.
- A lesson that turns out to apply to every repo: reject it and add it to
  `other_repos` with repo `nix (global)`.
- `secrets/`, `.env` files and personal data stay untouched, as above.
