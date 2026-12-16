## This run: an alert

One alert or unit failure fired (below). Find out what happened and why, and
return exactly one finding about it.

You may also propose a fix (level 1), when **all** of these hold:

- fixes are allowed in this run (below);
- the cause is evidenced with medium or high confidence;
- the fix is small and confined: a few files, a config value, a timeout, an
  alert rule, a missing dependency, no new services or secrets, nothing under
  `secrets/`, no `disko.nix`, boot loader or `flake.lock` change;
- you checked it in `/work` as far as the sandbox allows: `nixfmt` on the
  files you changed, `nix-instantiate --parse` on changed Nix files,
  `statix check` and `deadnix` where they apply, `bash -n` and `shellcheck`
  for scripts. The store is read-only here, so builds and flake
  evaluation do not work; CI builds the PR after a human approves it. Say
  exactly what you ran in `fix.validation`.

Only text files under `hosts/`, `modules/`, `home/`, `lib/`, `docs/`,
`tests/` or `packages/` may change, at most 8 files and 200 lines, no
renames into other places, no symlinks, binaries or executable non-scripts.

To propose one, edit the files in `/work` (do not commit), check, and set
`fix.status` to `proposed` with a PR title in the repo's style
(see `git log --oneline -20`: a plain sentence saying what changes, no prefix, no tool or
assistant names), a PR body (Summary, Why, Validation with the real commands
and results), and `fix.validation`. The script takes your uncommitted change as a
patch, re-checks it, and opens a draft PR that CI only builds after a human
approves it; it is never merged or deployed automatically. Otherwise leave
`/work` unchanged and set `fix.status` to `none` with `why_not`.
