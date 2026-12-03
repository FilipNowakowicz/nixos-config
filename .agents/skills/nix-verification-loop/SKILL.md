---
name: nix-verification-loop
description: Use for changes in this NixOS flake to select and run the smallest meaningful validation command before broader checks.
---

# Nix Verification Loop

Use this workflow whenever editing Nix, shell scripts, host definitions, tests,
packages, deploy wiring, secrets boundaries, or generated data in this repo.

## Workflow

1. Identify the touched surface:
   - Flake/module wiring: start with `bash scripts/validate.sh flake-eval`.
   - Shared modules/profiles/lib helpers: add `bash scripts/validate.sh light`.
   - A single host: run `bash scripts/validate.sh host <name>` when closure risk matters.
   - Package outputs: run `bash scripts/validate.sh package <name>` or `package all`.
   - Profile behavior: run `bash scripts/validate.sh profile-test <name>`.
   - Homeserver routing: run `bash scripts/validate.sh smoke-homeserver-gcp` when endpoint behavior changes.
   - Quiet shell or desktop session: run `bash scripts/validate.sh smoke-quiet-shell` (KVM).
   - Any change, Markdown-only included: also run `bash scripts/validate.sh docs`,
     the CI lint job (statix, deadnix, formatting), which `light` skips.
2. If new files are created for a Nix flake check or build, stage them before
   expecting Nix to see them.
3. Prefer the narrow check first, then widen only when the touched surface justifies it.
4. Report any skipped validation explicitly with the reason.
5. For a wider tier (`hosts`, `package all`, `heavy`, `cve-reports`), consider
   running it via a subagent that redirects output to a file and returns only
   the exit status and tail — this keeps the noisy build entirely out of the
   main session's transcript instead of relying on truncation alone.

## Guardrails

- Do not run deploy commands unless the user asked for deployment or the task
  explicitly requires landing live host state.
- Treat `deploy-rs` silence in non-interactive sessions as a known behavior; if
  necessary, fall back to closure build/copy/switch instructions from `CLAUDE.md`.
- Never edit encrypted secrets directly. Use `sops`.
- `nix develop -c <tool>` / `nix develop --command <tool>` now pass through
  `<tool>`'s stdout and exit status: the default devShell shell hook only
  execs zsh for interactive sessions (`$-` containing `i`), not for `-c`
  invocations. Prefer tools already available in the current shell directly
  when possible, but `nix develop -c <cmd>` is valid proof a command ran.
- When backgrounding a validation command, join every step on one logical line
  with `&&`/`;` (or a single quoted `bash -c '...'`) — never rely on a literal
  newline between top-level statements. A backgrounded multi-line command can
  collapse onto one pipeline, e.g. turning `nix fmt FILE | tail -5` + a
  following `git add` line into `tail -5 git add FILE && git commit`, which
  hangs `tail` forever on an open pipe with empty output. Avoid piping
  `nix develop -c <cmd>` through `tail`/`head` in the background for the same
  reason; run such commands in the foreground or redirect to a file instead.

## Proving a refactor changes nothing

A module move or import restructuring should leave each host's toplevel
`drvPath` unchanged, but a plain comparison always differs:
`system.configurationRevision` embeds the flake's (dirty) short revision
(`flake/hosts.nix`). Force it to `null` on both sides and compare:

```sh
expr='c: (c.extendModules { modules = [ { system.configurationRevision = c.pkgs.lib.mkForce null; } ]; }).config.system.build.toplevel.drvPath'
nix eval --raw "git+file://$PWD?rev=$(git rev-parse origin/main)#nixosConfigurations.main-ci" --apply "$expr"
nix eval --raw ".#nixosConfigurations.main-ci" --apply "$expr"   # the worktree, dirty or not
```

Repeat per affected host. If they still differ, `nix shell nixpkgs#nix-diff -c
nix-diff <old.drv> <new.drv>` names the residue (moving an import earlier can
reorder `system-path` packages, a harmless difference you must still report).

## Static golden checks for heavy CLI contracts

When a golden/contract check targets a CLI entrypoint that itself shells out
to networked or build-heavy commands (e.g. `nix flake check`, `nix fmt`),
prefer a static source-assertion `pkgs.runCommand` — grep-based section/keyword
anchors and ordered-list diffs against the script source — over trying to
execute the real script in the Nix sandbox, which has no network/build access.

When such a check encodes a list, especially a negative/denylist, derive it
from its canonical source (e.g. `lib/hosts.nix`, flake outputs) rather than
hardcoding it, so a new entry is covered automatically instead of silently
rotting the check open.

See `tests/lib/doctor.nix` (a host denylist derived from `lib/hosts.nix`) for a
worked example. Prefer evaluating the real Nix value over grepping its source
when one exists: `mini-fleet-example-fixture` evaluates the example flake's
outputs instead of searching it for attribute names.

## Operational gotchas

- **A successful build is not a live switch.** In non-interactive sessions
  `nh os switch --hostname main .` can build the generation and then fail
  activation with `sudo: a terminal is required to read the password`, leaving
  the new services absent from the running generation. On `main`, switch
  non-interactively with `sudo -n nixos-switch-main` (NOPASSWD wrapper; add
  `--remote` to build on `gcp-builder`). Only if that fails, report the build
  as done and a user-authenticated switch as the remaining step.
- **`deploy-rs` runs broad flake checks before any remote activation.** A
  `deploy '.#homeserver-gcp'` can fail on an unrelated `main-ci` invariant or a
  repo-wide `pre-commit` check (`checks.x86_64-linux.invariants-main-ci`,
  `checks.x86_64-linux.pre-commit`) before the host is ever touched. Treat an
  early "Failed to check deployment" as a full-flake validation blocker: fix the
  named check first, then retry the host deploy.
- **Trust closure CVE scans, not live counts.** For security triage prefer
  `bash scripts/validate.sh cve-reports` (the current flake-built closure) over
  `vulnix_cve_total` from a deployed generation — live counts cause whitelist
  churn and false positives. The live homeserver timer intentionally exports
  only scanner freshness, not raw counts.
- **Never delete a defensive `VAR=` command prefix to silence a linter.**
  shellcheck SC1007 fires on the bare `var= cmd` form, but dropping `CDPATH=`
  from `script_dir=$(cd -- … && pwd)` is a regression: with `CDPATH` set in the
  env, `cd <relative>` echoes the resolved path into the capture and corrupts
  it. Rewrite as `CDPATH='' cd -- …` — the guard is preserved and SC1007 stops
  firing.
- **A source edit is not live until rebuilt.** Binaries in `PATH`
  (`$HOME/.nix-profile`, `/etc/profiles/per-user/<user>/bin`) point at the last
  built store path, so invoking the wrapper binary for `home/files/scripts/*`
  or `packages/*/src/**` after editing the source silently runs the old build
  with no error. Rebuild (`rebuild`/`nh os switch --hostname main .` or
  `home-manager switch`) before testing against the installed command, or run
  the interpreter directly against the source file (e.g. `python3
path/to/script.py`) for quick iteration without a full rebuild.
- **`nix build`/`flake check` only proves a transient unit's definition
  evaluates, not that systemd accepts it at runtime.** Sandbox/namespacing
  directives like `PrivateNetwork=` are service-only — `systemd-run --scope`
  rejects them with "Unknown assignment" at runtime even though the Nix
  expression type-checks fine (see `hosts/homeserver-gcp/restore-drill.nix`'s
  `runIsolated`, which uses `--pipe --wait` service units instead). Transient
  units also start with systemd's default `PATH` and without the env vars a
  NixOS module would normally inject, so `cat`/`${pkg}/bin/foo` invocations can
  fail in ways a build never surfaces. Any drill or check that spawns
  `systemd-run` units must be smoke-tested by actually starting it on a live
  host.
- **Literal backtick in a shell string: use `$'\x60'`, not an escaped
  backtick in a quoted literal.** ShellCheck SC2016 flags a literal backtick
  inside a single-quoted string as unexpanded command substitution, but
  `nix fmt` (treefmt/shfmt) rewrites an escaped backtick in a double-quoted
  string back into that single-quoted form — a formatter-vs-linter loop (see
  PR #310). Instead, build the string with `local backtick=$'\x60'` (or
  another ShellCheck-clean construction) and interpolate that variable. Run
  `nix fmt -- --fail-on-change` and ShellCheck together (not just one) before
  pushing a shell-script change to confirm both pass.
- **Don't `git checkout`/`git worktree` the working tree while a backgrounded
  `validate.sh` build is still running against it.** A dirty flake tree is
  evaluated straight from the working directory (no fixed commit), and `nix
build` re-reads sources lazily as it evaluates each derivation — switching
  branches mid-run feeds it a moving target. Hit this twice in one session:
  once when a foreground `validate.sh light` silently auto-backgrounded on
  timeout and a branch switch followed before noticing, and once by starting a
  background run and immediately branching for unrelated work. Both had to be
  killed and rerun. Wait for the background build to finish (poll with
  `TaskOutput`/check the process, don't just assume) before checking out a
  different branch in the same working tree, or use a separate worktree
  (`EnterWorktree`/`git worktree add`) for the unrelated work instead.
- **Dry-run the real binary against candidate config before a config-schema
  migration.** Build the exact package from the flake's `nixpkgs` input and
  validate the candidate configuration with that binary before editing the Nix
  module. Use its native config-check command when available, or a private
  throwaway runtime. This confirms the pinned version's schema and requirements
  more directly than documentation or a closure build. Historical evidence is
  retained in `docs/observability-stack.md`'s decision appendix.
- **An anonymous `evaluation warning:` (from `lib.warn`) carries no file/line,
  unlike `meta.problems.removal` warnings — and `--show-trace` doesn't attach
  a stack to it either.** To find the actual call site: copy the suspect flake
  input's source to a writable dir, edit the specific `lib.warn "<msg>" value`
  call to `throw "<msg>"`, then rerun `nix build --dry-run --no-eval-cache
--show-trace --override-input <input> path:<patched-copy>` — the resulting
  error carries a full call-stack trace pinpointing the offending
  `package.nix` line. Do this before concluding an unattributed warning is
  unfixable upstream noise; confirm the flake input is already pinned at its
  latest revision as the last step, not the first (see PR #400, where this
  traced a `stdenv.isLinux`/`isDarwin` deprecation warning to
  `oxalica/rust-overlay`'s `lib/mk-aggregated.nix` via the `lanzaboote` input).
