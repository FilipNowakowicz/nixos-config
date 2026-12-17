<h1>
  NixOS Fleet Flake
  <img src="https://raw.githubusercontent.com/NixOS/nixos-artwork/master/logo/nix-snowflake-colours.svg" align="right" width="96" alt="NixOS snowflake logo">
</h1>

A single, reproducible NixOS and Home Manager flake for a secure workstation, a
cloud homeserver, and an on-demand remote builder.

This is not a generic starter template. It is working, multi-host personal
infrastructure, published to a quality bar that documents the patterns, checks,
and operational boundaries needed to keep real machines reproducible over time.
The reusable building blocks are exposed as flake outputs; the host
assemblies stay personal and hardware-bound. For the fleet topology in one
glance, jump to the [System At A Glance](#system-at-a-glance) diagram; for what
to take from this repo, start at [Reusable Outputs](#reusable-outputs) and
[What To Copy First](#what-to-copy-first) below.

First time here? Clone the repo and run `nix run .#doctor` — it walks a clean
checkout through the same documentation, evaluation, and formatting checks
`merge-gate` runs, explaining each one in plain terms (missing Nix, an
unsupported platform, dirty formatting, a broken doc link, an evaluation
error) so you can tell a real problem from noise before going further.

---

## Reusable Outputs

The fleet is split into modules first for its own maintenance: each module
imports what it depends on, and the personal hosts import them by their
exported names. Publishing them is the second benefit. Every export evaluates
on its own (`public-modules-standalone`), but only the supported tier carries
a compatibility promise.

**Supported.** Documented usage and behavioural fixtures; breaking changes are
called out in the PR that makes them.

| Output                                        | What it gives you                                                                      | Docs                                                                  |
| :-------------------------------------------- | :------------------------------------------------------------------------------------- | :-------------------------------------------------------------------- |
| `nixosModules.services-hardened`              | Systemd sandboxing DSL with forced baselines, explicit relaxations, and tests.         | [services-hardened](docs/modules/services-hardened.md)                |
| `nixosModules.observability-stack`            | Grafana, Prometheus, Loki, blackbox probes, dashboards, and alerts as Nix.             | [observability-stack](docs/observability-stack.md)                    |
| `nixosModules.observability-client`           | Collectors and authenticated remote shipping into the stack; imports the stack itself. | [observability-stack](docs/observability-stack.md#remote-client-mode) |
| `nixosModules.profiles-security`              | Firewall, SSH, fail2ban, kernel sysctl and coredump baseline with evaluation guards.   | [profiles-security](docs/modules/profiles-security.md)                |
| `lib.acl`, `lib.dashboards`, `lib.generators` | Tailscale ACLs from a host registry, Grafana dashboards and service configs as Nix.    | [lib-helpers](docs/modules/lib-helpers.md)                            |

**Personal presets.** The maintainer's own setup, exported so it stays
importable and can be read or copied, but free to change without notice:
`nixosModules.profiles-base`, `nixosModules.profiles-desktop`, and
`homeModules.profiles-base`, `profiles-desktop`, `profiles-workflow-packs`,
`neovim` and `runtime-theme` ([theme docs](docs/theme.md#public-module-homemodulesruntime-theme)).

The [`examples/mini-fleet`](examples/mini-fleet) flake shows the supported
modules and a preset layered on two fake hosts. Support tiers and the public
contract are in [`docs/public-adoption.md`](docs/public-adoption.md).

## What To Copy First

If you are borrowing from this repo, start with the supported outputs instead
of the host directories:

1. `nixosModules.services-hardened` if you want a tested systemd hardening
   baseline for existing NixOS services.
2. `nixosModules.observability-stack` and `observability-client` if you want a
   declarative single-node monitoring stack with remote collectors.
3. `nixosModules.profiles-security` for a host baseline that fails evaluation
   when SSH loses its fail2ban protection.
4. `lib.acl` with a host registry shaped like `lib/hosts.nix`, as a pattern for
   keeping deploy metadata, inventory, and Tailscale policy in one source of
   truth.

Want to see what the registry pattern produces before adopting it? Two
generated samples are committed, and CI checks that they match their
generators:
[`docs/samples/inventory.sample.json`](docs/samples/inventory.sample.json)
(the `nix run .#inventory-json` schema for a synthetic host) and
[`docs/samples/tailscale-acl.sample.json`](docs/samples/tailscale-acl.sample.json)
(`nix run .#tailscale-acl`). See
[`docs/public-adoption.md`](docs/public-adoption.md#sample-artifacts) for how
to regenerate them.

Treat `hosts/` as reference implementation: disk layouts, hardware configs,
hostnames, secrets, and deploy targets are intentionally personal. Issues and
PRs are welcome for the reusable pieces above; treat anything under `hosts/` as
read-only reference rather than something this project will adapt to your
hardware — see [Support Boundary](#support-boundary).

---

## System At A Glance

```mermaid
%%{init: {"flowchart": {"curve": "monotoneX"}, "theme": "dark"}}%%
flowchart LR
  main("main<br/>workstation / impermanent root")
  builder("gcp-builder<br/>on-demand builds + batch jobs")
  homeserver("homeserver-gcp<br/>AdGuard / LGTM")
  tailnet(("Tailscale"))
  b2("Backblaze B2<br/>restic backups")
  snapshots("GCP snapshots<br/>fast rollback")

  main --> builder
  main --> tailnet
  homeserver --> tailnet
  main --> b2
  homeserver --> b2
  homeserver --> snapshots

  classDef primary fill:#18212b,stroke:#82aaff,color:#f4f7fb,stroke-width:1.5px
  classDef secondary fill:#21252b,stroke:#aab4be,color:#eef1f4
  classDef storage fill:#2a261b,stroke:#d2ae63,color:#fff7df
  classDef network fill:#102f35,stroke:#58d0c9,color:#f0ffff,stroke-width:2px
  class main,homeserver primary
  class builder secondary
  class b2,snapshots storage
  class tailnet network
```

| Host             | Role                 | Highlights                                                                             |
| :--------------- | :------------------- | :------------------------------------------------------------------------------------- |
| `main`           | Primary workstation  | Secure Boot, LUKS, impermanent root, Hyprland, USBGuard, Restic/B2                     |
| `homeserver-gcp` | Cloud homeserver     | AdGuard, Nginx, Grafana/Loki/Prometheus, restore canary, Tailscale ingress             |
| `gcp-builder`    | Builder + batch jobs | Normally off, started for heavy builds and `on-worker` jobs, self-powers-off when idle |

Host lifecycle status is owned by `lib/hosts.nix`; this table documents that
registry. `installer` is a utility ISO outside the host registry.

---

## What Makes This Different

- **Impermanent workstation with explicit persistence.** `main` rolls its root
  back to a blank Btrfs snapshot on every boot. Host identity, service state,
  backups, Secure Boot material, and selected desktop state are deliberately
  persisted on `/persist`; everything else is regenerated declaratively.
- **A real secrets and deployment model.** sops-nix, deploy-rs, disko,
  Tailscale, TPM + initrd-SSH LUKS recovery, and per-host runbooks are wired
  into one flake. Encrypted secrets are committed; private keys and live
  credentials are not.
- **Self-hosted observability as code.** Grafana, Prometheus, Loki,
  Alertmanager, blackbox probes, dashboards, and alert rules are configured
  declaratively, with client hosts shipping over authenticated `/obs/*` routes.
  Because every on-box alerting component dies with the VM, an off-box
  dead-man's-switch pings an external healthcheck so total host death is still
  noticed.
- **Security policy that is testable.** Custom Nix invariants check fail2ban,
  persisted backup paths, host-registry assumptions, plaintext-secret
  boundaries, and service hardening expectations as part of CI.
- **Backups that are proven, not assumed.** A daily restore canary restores a
  known marker from B2 _and_ restores the Grafana database to run
  `PRAGMA integrity_check`, emitting freshness metrics; weekly integrity checks
  and stale alerts catch silent drift; invariants enforce the contract.
- **A single source of truth for the fleet.** `lib/hosts.nix` drives deploy
  targets, Tailscale ACLs, backup policy, observability labels, and inventory
  export — host metadata is defined once, not scattered across files.

---

## Reusable Patterns

A taste of the supported modules; the [table above](#reusable-outputs) links
each one's docs.

`services.hardened` (`nixosModules.services-hardened`) applies a strong sandbox
baseline to a systemd service and makes every relaxation explicit:

```nix
services.hardened.nginx = {
  relaxBase = [ "MemoryDenyWriteExecute" ];
  extraConfig.AmbientCapabilities = "CAP_NET_BIND_SERVICE";
};
```

Forced settings win unless named in `relaxBase`; `extraConfig` overrides
non-forced defaults; null values are rejected.

- **Generated Tailscale ACLs** (`lib.acl`): tag owners, tag-to-tag port rules
  and exit-node approvals from the host registry, checked against the live
  tailnet on a schedule ([docs](docs/tailscale-acl.md)).
- **Runtime theming** (`homeModules.runtime-theme`): Nix renders every theme's
  assets at build time and `theme-switch` only relinks them, so a rebuild and a
  runtime switch produce identical colours ([docs](docs/theme.md)).
- **Host registry** (`lib/hosts.nix`): one definition feeds deploy targets,
  ACLs, backup policy, observability labels and inventory
  ([docs](docs/host-registry.md)).

---

## Flake Outputs

```bash
# Apps — run from a clean clone
nix run .#doctor           # clean-clone documentation, eval, and format checks
nix run .#tailscale-acl    # print the generated Tailscale ACL JSON
nix run .#inventory-json   # print the generated host inventory JSON

# Packages
nix build .#quiet-shell
nix build .#tailscale-acl
nix build .#inventory-data
nix build .#installer-iso
```

On `main`, ordinary Python repositories use the centrally managed `uv`
workflow instead: Home Manager installs `uv`, defaults unpinned projects to a
uv-managed Python 3.12 interpreter, and keeps NixOS linker compatibility out of
project repositories. A project only needs portable Python metadata such as
`pyproject.toml`, `uv.lock`, and optionally `.python-version`; run commands with
`uv sync` and `uv run <command>`.

The `nixosModules` and `homeModules` outputs are listed once, as paths, in
[`flake/public-modules.nix`](flake/public-modules.nix); see
[Reusable Outputs](#reusable-outputs) for which are supported.

Two dev shells are provided: `default` (deploy-rs, nixos-anywhere, sops, nixd,
and the pre-commit toolchain) and `security` (network/web/password/analysis
tooling).

---

## Repository Layout

```text
.
├── flake.nix          # Flake entry point and public outputs
├── flake/             # Host, deploy, dev-shell, and check wiring
├── hosts/             # Host assemblies, their checks, and per-host runbooks
├── modules/nixos/     # Reusable NixOS profiles, services, hardware modules
├── home/              # Home Manager modules, profiles, dotfiles, themes
├── packages/          # Repo-owned packages and generated artifacts
├── lib/               # Pure helpers: host registry, ACLs, dashboards, invariants
├── tests/             # Pure tests, flake fixtures, and NixOS profile tests
├── scripts/           # Validation, deployment, CI planning, drift checks (`fleet` runs them)
├── docs/              # Architecture, operations, security, restore drills
└── infra/             # Cloud infrastructure for homeserver rollback support
```

Adding a host: add an entry to `lib/hosts.nix` (role, system, Home Manager and
backup metadata), create `hosts/<name>/default.nix` from the appropriate
profiles, document any checked-in `hardware-configuration.nix` with a regeneration
header, and add the host's sops recipient and secrets. Host-specific invariants
go in `hosts/<name>/checks.nix`, which `flake/checks.nix` picks up by name. See
[`docs/architecture.md`](docs/architecture.md) for the layering rules.

---

## Deployment

| Host             | Command                          | Notes                                                                |
| ---------------- | -------------------------------- | -------------------------------------------------------------------- |
| `main`           | `nh os switch --hostname main .` | Active impermanent workstation rebuild.                              |
| `homeserver-gcp` | `deploy '.#homeserver-gcp'`      | Active GCP homeserver; see `scripts/deploy-gcp.sh` for provisioning. |
| `gcp-builder`    | `deploy '.#gcp-builder'`         | On-demand remote builder; start the VM first. See its `CLAUDE.md`.   |

Agents and other non-interactive sessions switch `main` with
`sudo nixos-switch-main [--remote]`. On `main`, `fleet` (`packages/fleet`) runs
the operator scripts with their tools on PATH: `fleet rebuild [--remote]`,
`fleet validate light`, `fleet rotate-secret`, `fleet drift`, `fleet acl check`;
elsewhere, `nix run .#fleet -- help`. `scripts/deploy-gcp.sh` is for
provisioning/reinstall only (Terraform apply + `nixos-anywhere`), not an
ongoing-deploy alias. See
[`docs/operations.md`](docs/operations.md) for the full deploy and recovery
runbook.

---

## Validation

Expected to work from a clean clone, with no hardware or secrets:

```bash
bash scripts/validate.sh flake-eval   # fast evaluation gate (nix flake check --no-build)
bash scripts/validate.sh docs         # Formatting, Markdown links, self-tests
bash scripts/validate.sh light        # every flake check except pre-commit
bash scripts/doctor.sh                # clean-clone documentation/eval/format bundle
nix fmt -- --fail-on-change           # treefmt-nix formatting check
bash scripts/validate.sh package all  # build CI package outputs and the installer ISO
```

`bash scripts/validate.sh --help` lists the rest. Requires extra local capability:

- NixOS smoke/profile tests require KVM (`bash scripts/validate.sh heavy`).
- Switching `main` or `homeserver-gcp` requires the corresponding
  hardware, credentials, and sops access.
- The fleet binary cache (attic on `homeserver-gcp`, fed by `gcp-builder`)
  needs tailnet access; see `hosts/homeserver-gcp/CLAUDE.md`.

`nix flake check` here is intentionally evaluation-oriented: booted NixOS tests
and CVE reports live under `legacyPackages` so path-gated CI can skip the
expensive jobs. Formatting is unified behind `nix fmt` via `treefmt-nix`, and
`nix develop` installs the pre-commit hook set (treefmt, shellcheck, statix,
deadnix, and a high-signal plaintext-secret detector).

---

## Continuous Integration

GitHub Actions path-filters work via `scripts/ci-plan.sh`: dependency and core
changes (`flake.nix`, `flake.lock`, `lib/`, CI wiring) run the full suite, while
role-specific changes only build the affected host closures and tests, and
docs-only changes run lint and link checks. A single `merge-gate` status
consolidates flake evaluation, light checks, package builds, host builds, and
selected smoke/profile tests for branch protection; weekly `flake.lock` updates
auto-merge when it passes. CI uses cache.nixos.org and optional GitHub Actions
store caching.

---

## Documentation

**Architecture & operations**

- [Architecture](docs/architecture.md) — layer boundaries, global imports, and host-registry rules.
- [Operations](docs/operations.md) — deployment, validation, and recovery runbook.
- [Host Registry](docs/host-registry.md) — the host metadata schema and its consumers.
- [Remote Builder](docs/remote-builder.md) — on-demand cloud Nix builder: offload, idle self-shutdown, trust boundary.

**Security & backups**

- [Security Model](docs/security.md) — sops recipients, initrd SSH, Tailscale exposure, USBGuard, and hardening.
- [Backup Inventory](docs/backups.md) — configured coverage, recovery dependencies, and findings for human review.
- [Backup Validation](docs/backup-validation.md) — proven-restore pattern: retention, freshness metrics, restore canary, invariants.
- [Restore Drill](docs/restore-drill.md) — quarterly manual restore from the B2 restic repository.

**Subsystems**

- [Systemd Hardening DSL](docs/modules/services-hardened.md) — the `services.hardened` option contract.
- [Observability Stack](docs/observability-stack.md) — monitoring stack modes and ingest routes.
- [Fleet Triage](docs/fleet-triage.md) — unattended investigation of alerts and a daily log sweep: incidents, fix PRs, caps, pausing.
- [Tailscale ACLs](docs/tailscale-acl.md) — metadata contract, validation, and drift detection.
- [Theming](docs/theme.md) — runtime color contract and public module usage.
- [Neovim](docs/neovim.md) — editor module layout and generated-config contract.
- [Public Surface](docs/public-adoption.md) — support tiers, reusable contract, clean-clone commands, and generated samples.

**Roadmap**

- [Roadmap & Backlog](docs/goals/roadmap.md) — cross-cutting deferred work.

Host-local runbooks (gotchas, recovery, install) live next to each host's
config: [`hosts/main/CLAUDE.md`](hosts/main/CLAUDE.md),
[`hosts/homeserver-gcp/CLAUDE.md`](hosts/homeserver-gcp/CLAUDE.md),
[`hosts/gcp-builder/CLAUDE.md`](hosts/gcp-builder/CLAUDE.md).

---

## Support Boundary

This is personal infrastructure maintained to a publishable quality bar, not a
drop-in NixOS distribution.

- `x86_64-linux` is the only supported system today.
- You can reuse the modules, packages, tests, and structure freely. You should
  expect to edit host-registry entries, disk layouts, hardware configs, secrets,
  and network identity before reusing any host assembly directly.
- Disk provisioning and reinstall workflows are destructive and operator-only;
  review the target device before running `disko` or `nixos-anywhere`.

---

## License & Security

- [`LICENSE`](LICENSE) — repository content is published under the MIT license.
- [`SECURITY.md`](SECURITY.md) — private vulnerability disclosure intake.
