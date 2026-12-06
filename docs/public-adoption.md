# Public Surface

What this repository promises to people who reuse parts of it. The adoption
work behind it (reusable modules, `doctor`, `examples/mini-fleet`, committed
samples) is done; see [the roadmap](goals/roadmap.md#settled--wont-do). The
host assemblies stay personal reference implementations, not copy-paste deploy
targets.

## Support tiers (#579)

Modularisation exists first to keep the fleet maintainable; publishing is the
second benefit. So every export is a self-contained module that the personal
hosts import by its exported name (`self.nixosModules.*`,
`self.homeModules.*`), and `public-modules-standalone` evaluates each one with
nothing else imported. Only part of that surface carries a promise to
outside users:

| Tier            | Outputs                                                                                                                                                 | Promise                                                                                                           |
| :-------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------ | :---------------------------------------------------------------------------------------------------------------- |
| Supported       | `nixosModules.services-hardened`, `observability-stack`, `observability-client`, `profiles-security`; `lib.acl`, `lib.dashboards`, `lib.generators`     | One documented invocation, behavioural fixtures through the exported name, breaking changes called out in the PR. |
| Personal preset | `nixosModules.profiles-base`, `profiles-desktop`; `homeModules.profiles-base`, `profiles-desktop`, `profiles-workflow-packs`, `neovim`, `runtime-theme` | Evaluates on its own; behaviour follows the maintainer's setup and may change without notice.                     |

The list itself lives in [`flake/public-modules.nix`](../flake/public-modules.nix).
Exports are paths, so importing a module both by name and through another
module that depends on it does not declare its options twice. No export was
removed when the tiers were introduced: narrowing the promise first keeps any
unobserved consumer working.

## Public contract

Every reusable component should have the same minimum contract:

- a named flake output (`nixosModules.*`, `homeModules.*`, `packages.*`,
  `apps.*`, `templates.*`, or `checks.*`);
- a short public doc with usage, option boundaries, and non-goals;
- at least one clean-clone validation command;
- fixtures or tests that prove it works outside the personal host assembly;
- no dependency on private hostnames, keys, age identities, disk IDs, or
  credentials.

Anything without that contract may still be public as reference infrastructure,
but it should not be marketed as reusable.

## Clean-clone commands

These run without secrets or hardware; `doctor` explains failures in
public-reader terms (missing Nix, unsupported platform, dirty formatting,
broken docs, evaluation errors):

```bash
nix run .#doctor
nix run .#tailscale-acl
nix run .#inventory-json
nix build .#quiet-shell
bash scripts/validate.sh light
```

## Sample Artifacts

Two generated samples are committed under `docs/samples/` so visitors can see
the shape of the generated outputs without cloning and building:

- [`docs/samples/inventory.sample.json`](samples/inventory.sample.json) — the
  inventory schema for one synthetic host, including the `drift` and `health`
  sub-objects.
- [`docs/samples/tailscale-acl.sample.json`](samples/tailscale-acl.sample.json) —
  the complete `nix run .#tailscale-acl` output for this fleet.

The `docs-samples` check (`bash scripts/validate.sh light`) compares both
files with their generators as JSON, so a stale sample fails CI.

### How each sample is generated

`apps.tailscale-acl` only ever emits `tagOwners`, tag-to-tag `acls` and
exit-node `autoApprovers` (see [`docs/tailscale-acl.md`](tailscale-acl.md)),
with no hostnames, keys, or per-node identifiers, so its sample is the real
fleet output, verbatim. It changes when a host's Tailscale tag, `acceptFrom`
or `exitNodeCanProvide` changes, which is the point of committing it.

`apps.inventory-json` describes the real hosts, including store paths, the
real tailnet suffix, backup paths and the current nixpkgs revision. A sample
taken from it changed with almost every host edit. The committed sample
instead runs the same generator, `lib/inventory-data.nix`, over the
[`examples/mini-fleet`](../examples/mini-fleet) server with a synthetic
registry entry (`server-example.example.ts.net`, an SSH-over-Tailscale deploy
and one Restic job). Its closure path is a fixed placeholder, so flake lock
updates do not touch it. It changes when the inventory schema, the
invariants, or the example change.

Regenerate after such a change:

```bash
cp "$(nix build --no-link --print-out-paths .#samples.inventory)" docs/samples/inventory.sample.json
nix run .#tailscale-acl | jq -S . > docs/samples/tailscale-acl.sample.json
nix fmt  # treefmt reformats the generated JSON to the repo's canonical style
```

Both files are also covered by `lib-scan-plaintext-secrets`, which scans every
tracked file for credential-shaped strings.

## Kept as reference, not exported

The #127 extraction survey settled these; reopen only with a new reason:

- `packages/quiet-shell` and the Hyprland scripts
  (`home/files/scripts/{theme-switch.sh,hypr-display-mode.sh}`): shaped around
  this fleet's desktop, so they are showcases rather than importable modules.
- The shared host baseline profiles beyond the exported presets, and
  `gcp-builder`: fleet-specific.
- The pubkey lists: rejected (personal identifiers).
