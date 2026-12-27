# Global development preferences

## Git commits

Do not add `Co-Authored-By`, agent-session, or tool-attribution trailers to
commit messages. Do not mention Claude, Anthropic, Codex, OpenAI, Gemini, or
other agent tooling in commit messages, PR descriptions, or PR bodies. Commits
should show only the human author unless repository-specific instructions say
otherwise.

## Git worktrees

Put linked worktrees under `~/.local/share/worktrees/<repo>/<name>` (for
example `git worktree add ~/.local/share/worktrees/nix/fix-foo -b fix-foo`),
not in `/tmp`, inside the repository, or in a visible folder in `~`:

- `/tmp` is tmpfs on NixOS workstations and is wiped on reboot, so
  uncommitted work there is lost. It does not remove stale branches either,
  because branches live in the primary checkout's `.git`.
- Commit WIP before long-running validation in a worktree.
- Clean up after yourself: once the branch is merged and the merge is
  verified, `git worktree remove <path>` and delete the merged branch. Never
  remove a worktree another session is still using, or one with uncommitted
  changes you did not make.

## Python projects

Unless a repository explicitly declares a different workflow, use `uv` for
Python interpreter, environment, dependency, tool, and command management:

- Use `uv sync` to create or update the project `.venv` from `pyproject.toml`
  and its lockfile.
- Use `uv run <command>` for Python, tests, scripts, formatters, linters, and
  other project commands. Do not require manual virtualenv activation.
- Use a uv-managed Python interpreter. Do not build a project environment from
  whichever global `python` or `pip` happens to be on `PATH`.
- Keep project dependency metadata portable. `pyproject.toml`, `uv.lock`, and
  an optional `.python-version` are cross-platform Python files; keep `.venv/`
  ignored.
- Do not add `flake.nix`, `shell.nix`, `.envrc`, or ad-hoc `nix-shell`/
  `nix develop` commands solely to supply Python dependencies. NixOS runtime
  compatibility belongs in `~/nix`, not in otherwise portable Python repos.
- Do not silently migrate a repository that intentionally uses Poetry, Conda,
  a project-local Nix shell, or another documented workflow. Repository-local
  instructions and existing project policy take precedence.

If a native Python wheel fails to load on NixOS, diagnose the missing shared
library and fix the centralized `nix-ld`/workstation configuration when
appropriate instead of adding machine-specific linker paths to the project.

## Long CPU-heavy jobs

On `main`, run long CPU-bound work (calibrations, simulations, parameter
sweeps, large test matrices: anything over a few minutes at high CPU) on the
on-demand `gcp-builder` VM with `on-worker`, not on the laptop. It has 14 vCPUs,
shared with Nix builds for the fleet, which run at a lower CPU priority.
Keep short commands and quick tests local, since starting the VM adds about a
minute.

- `on-worker run -n NAME -- CMD...` syncs the current Git checkout (tracked plus
  untracked, non-ignored files) and starts CMD detached there. Use `-i PATH`
  for gitignored inputs. Python projects use `uv run` there as here.
- `on-worker wait NAME` follows a job and exits with its status;
  `on-worker status` lists jobs; `on-worker pull PATH...` copies results back.
- A finished job sends an ntfy notification. The VM powers itself off when
  idle, so never leave a shell open on it to keep it alive.

## Waiting for CI, builds and jobs

Do not guess with `sleep N` and look again. Use one command that exits when the work
does: `gh pr checks N --watch --fail-fast`, `gh run watch ID --exit-status` or
`on-worker wait NAME`; for anything else, an `until` loop with a time limit that also
ends on failure.

- Run it in the background and do whatever does not depend on the result. Do not poll a
  background task that reports its own completion. With nothing else to do, just wait.
- In a one-shot run (`claude -p`, `codex exec`), or when nothing will wake you, collect
  the result before you end your turn.
- Waiting this way never replaces the check. Before merging, deploying or reporting
  success, read the final state (`gh pr checks N`) and see every required check passed:
  a watch can end before a later check, such as a merge gate, has been registered.
- When the user is waiting on something that takes more than a few minutes, tell them what is
  running, what follows it, roughly how long (from recent runs, or say you don't know) and
  whether they can reboot meanwhile. If it overruns, check that it is not stuck and update them.

## Handing over a URL

Before calling a link ready, request that exact URL (path included) and say
where the probe ran. If the user's device can't be tested, call it unverified.

## Shell commands

zsh does not word-split `$var`: keep a reusable command prefix in an array,
`p=(nix shell nixpkgs#jq -c jq); "${p[@]}" ...`, never a string or `eval`.

Keep `rm -rf` out of commands that do other work: a blocked delete stops the whole
command. Write `"${dir:?}/sub"`, not `$dir/sub`, and leave `/tmp` scratch alone. If a
delete still needs approval, ask or report it; never delete another way.

## Work another agent owns

When another active agent owns the repo a change belongs in, send it the interface and
acceptance criteria rather than building it yourself; if unreachable, give the user the text.
