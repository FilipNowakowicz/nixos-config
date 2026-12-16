# Security Model

This document captures the current security-relevant design. It is descriptive,
not a substitute for reviewing the NixOS modules before deploying sensitive
changes.

## Secrets

Secrets are managed by `sops-nix` with age recipients configured in `.sops.yaml`.

Current recipient groups:

| Group                  | Purpose                                                  |
| :--------------------- | :------------------------------------------------------- |
| `&user`                | Personal operator key; root secret for all repo secrets. |
| `&main_host`           | `main` SSH-host-derived age identity.                    |
| `&homeserver_gcp_host` | `homeserver-gcp` SSH-host-derived age identity.          |

Host behavior:

- `main` and `homeserver-gcp` use SSH-host-derived age identities through `sops.age.sshKeyPaths`.
- `homeserver-gcp` uses a pre-baked encrypted SSH host key committed to the repo. During `scripts/deploy-gcp.sh`, the key is decrypted only into a local temporary directory, installed on the bootstrap VM over SSH, verified with `ssh-keyscan`, and copied into the installed NixOS root with `nixos-anywhere --extra-files`; OpenTofu never receives the private key as a variable, metadata value, output, or state value. The temporary local copy is removed by the deploy script exit trap.
- Planned Home Manager user-secret backups under `home/users/user/secrets/` are encrypted only to `&user`; hosts do not decrypt them automatically.
- `boot.initrd.secrets` must point only at sops-managed `/run/secrets/*` paths; this is enforced by a native NixOS assertion in the shared SOPS profile.
- Intentional plaintext exceptions must be narrow entries in `.plaintext-secrets-allowlist`.

`&user` is the root secret for this repository. It is intentionally broad so the
operator can recover and maintain every encrypted file from one personal age
identity, but exposing that private key exposes every repo secret reachable
through `.sops.yaml`. If the personal age key is copied to an untrusted machine,
included in a public artifact, logged, backed up to an untrusted location, or
otherwise suspected compromised, rotate the personal key and re-encrypt all repo
secrets. Also rotate the underlying credentials that were decryptable by the old
key unless the exposure window can be ruled out.

Because `&user` is the root secret, _losing_ it (not just exposing it) is its own
single point of failure: the key is copied into the B2 backup, but reading that
backup needs the restic password, which is itself encrypted to the key. An
out-of-band escrow copy breaks that circular dependency. See
[`docs/key-escrow.md`](key-escrow.md) for the escrow locations, verification, and
the blank-machine recovery procedure.

Structured SOPS files under `home/users/user/secrets/` are accepted even though
their cleartext keys disclose provider and account shape, such as which tools
have restorable auth state and the visible GitHub hostname/username nesting in
the GitHub CLI backup. Token values must still be encrypted, and the repository
check rejects plaintext JSON/YAML auth backups in that directory.

### `DynamicUser` services and sops secrets

A systemd unit with `DynamicUser = true` only has its `alertmanager`/`adguardhome`/etc.
user and group resolvable via `nss-systemd` while the unit is running. During
activation, `sops-install-secrets` runs with the unit stopped, so a secret
`owner`/`group` set to the dynamic user's name cannot be resolved and the
default `root:root 0400` is used instead — `preStart`/`ExecStart` then fails to
read it.

The fix is a static supplementary group, not a dynamic owner:

- Leave the secret root-owned with `mode = "0440"`.
- Declare a static `users.groups.<name> = { }`.
- Add `systemd.services.<unit>.serviceConfig.SupplementaryGroups = [ "<name>" ]`
  — systemd adds the dynamic user to this group at start, and
  `sops-install-secrets` can resolve the static group at activation time.

See `ntfy_token_homeserver`/`alertmanager-webhook` and
`adguardhome_admin_password`/`adguardhome-secrets` in
`hosts/homeserver-gcp/default.nix` and `hosts/homeserver-gcp/adguard.nix` for
worked examples. A smoke test that doesn't import the affected module (e.g.
`checks-light`) will not catch a missing supplementary group — verify with the
host's own smoke test or a live `systemctl status`/`journalctl` check after
deploy.

## Host Key Rotation

Rotating a host identity requires both the host material and the sops recipient
set to change together.

For SSH-host-derived identities:

1. Generate or capture the new SSH host public key.
2. Convert it with `ssh-to-age < /etc/ssh/ssh_host_ed25519_key.pub`.
3. Update the relevant recipient in `.sops.yaml`.
4. Run `sops updatekeys <secret-file>` for every affected secret file.
5. Deploy only after the target can access the new private key at boot.

For `homeserver-gcp`, rotate the dedicated age key by regenerating the encrypted
key pair, updating `&homeserver_gcp_host` in `.sops.yaml`, and re-encrypting
every file under `hosts/homeserver-gcp/secrets/` in the same change. Because
older bootstrap flows put the host private key in GCE instance metadata and
local OpenTofu state, rotation should also verify that `ssh-host-key-b64` is
absent from instance metadata, ignored `infra/*.tfstate*`, logs, and backups; if
that cannot be proven, also rotate credentials decryptable by
`&homeserver_gcp_host`, including Tailscale, Grafana, restic/B2, and service
password material.

## Secret Rotation Ritual

Rotation of an individual sops _value_ (as opposed to a host identity, above) is
mostly mechanical, and the mechanical part is where this repo has been bitten:
`sops --set` fed through `$(cat key)` strips a value's trailing newline so
OpenSSH rejects the key, and treefmt then reformats `secrets.yaml` and reddens
the lint gate. `scripts/rotate-secret.sh` bottles that envelope — it sets values
byte-for-byte, runs `nix fmt` on the touched file, and re-verifies the stored
value round-trips before returning. Run it inside `nix develop`.

What the helper can generate locally vs. what you must obtain out of band splits
the inventory into three kinds:

- **self** — value generated locally; the helper rotates it end to end.
- **provider** — value issued by an external console; you mint it, then pipe it
  through `rotate-secret.sh set` for the byte-safe write + verify.
- **capture** — value is the output of an interactive CLI login; re-run the
  login, then capture the file into sops (no meaningful automation).

### Inventory

| Secret                                                                  | Owner host(s)                     | Kind     | Rotate with                                                                        |
| :---------------------------------------------------------------------- | :-------------------------------- | :------- | :--------------------------------------------------------------------------------- |
| `user_password`                                                         | all                               | self     | `rotate-secret.sh password <file> <key>`                                           |
| `observability_ingest_password` (+`_htpasswd`)                          | `main` / `homeserver-gcp`         | self     | `rotate-secret.sh observability` (rotates the pair)                                |
| `triage_query_password` / `observability_query_htpasswd`                | `main` (user) / `homeserver-gcp`  | self     | `rotate-secret.sh triage-query` (rotates the pair)                                 |
| `adguard_admin_password`                                                | `homeserver-gcp`                  | self     | `rotate-secret.sh random`                                                          |
| `grafana_admin_password`                                                | `homeserver-gcp`                  | self     | `rotate-secret.sh random` — **but** set it in Grafana too; see caveats             |
| `grafana_secret_key`                                                    | `homeserver-gcp`                  | self     | `rotate-secret.sh random` — **caveat:** re-encrypts datasource secrets             |
| `restic_password`                                                       | `main`,`homeserver-gcp`           | self     | `restic key add/remove` first, _then_ `rotate-secret.sh set`; see caveats          |
| `initrd_ssh_host_ed25519_key`                                           | `main`                            | self     | `rotate-secret.sh sshkey <file> <key>`                                             |
| `tailscale_auth_key`                                                    | `homeserver-gcp`                  | provider | Tailscale admin console → `rotate-secret.sh set`                                   |
| `b2_credentials` / `restic_repository`                                  | `main`,`homeserver-gcp`           | provider | Backblaze B2 console / `b2` CLI → `rotate-secret.sh set`                           |
| `ntfy_fallback_url` (+`topic_url` in `ntfy.yaml`)                       | `homeserver-gcp` / `&user`        | self     | `rotate-secret.sh ntfy-fallback`, then GitHub `NTFY_TOPIC_URL` and healthchecks.io |
| `ntfy_token_*` (+ client copies `token`, `builder_token`, `ntfy_token`) | `homeserver-gcp`, `main`, `&user` | self     | `rotate-secret.sh ntfy-token <main\|builder\|homeserver>` (writes every copy)      |
| `ntfy_phone_password`                                                   | `homeserver-gcp`                  | self     | `rotate-secret.sh random`, then re-enter it in the phone's ntfy app                |
| `heartbeat_ping_url`                                                    | `homeserver-gcp`                  | provider | regenerate at the heartbeat service → `rotate-secret.sh set`                       |
| `claude-credentials.json`, gcloud ADC, gemini oauth, `gh-hosts.yaml`    | `&user`                           | capture  | re-run the tool's login, capture the file into sops                                |
| `git_user_name` / `git_user_email`                                      | `&user`                           | —        | static identity, not a rotating credential                                         |

**Trigger** for any entry: suspected exposure (logged, copied to an untrusted
host, leaked artifact), a planned periodic rotation, or staff/device change. A
host-key or `&user`-key compromise additionally triggers the host-key /
root-secret rotations described above and re-encryption of everything that key
could read.

### Caveats — these are not a blind value swap

- **`restic_password`** encrypts the repository; snapshots stay readable only
  under the key they were written with. Rotate with `restic key add` then
  `restic key remove` against the live repo _before_ updating the sops value, or
  you lose access to existing snapshots.
- **`grafana_secret_key`** encrypts datasource credentials stored in Grafana's
  database; replacing it without re-encrypting those breaks them. Rotate through
  Grafana's own procedure, not just the sops value.
- **`grafana_admin_password`** is consumed at first DB init; changing the sops
  value does not retroactively reset an existing admin user — update it in
  Grafana as well.
- **Host SSH / age keys** are not in scope for this helper: see
  [Host Key Rotation](#host-key-rotation) (`sops updatekeys` + `.sops.yaml`).

## Initrd SSH Recovery

`main` exposes initrd SSH on port `2222` only during stage 1 as a fallback for
TPM/LUKS unlock failures.

Constraints:

- Recovery requires wired Ethernet; WiFi is not available in stage 1.
- Authorized keys come from `lib/recovery-pubkeys.nix`.
- Day-to-day SSH access remains on the standard `lib/pubkeys.nix` path.
- The initrd SSH host key is stored as a sops secret.
- `flush-network-before-stage2` tears down non-loopback interfaces before stage 2.

Recovery key management:

- Keep the recovery private key offline; it is not part of normal SSH access.
- Rotate recovery access by updating `lib/recovery-pubkeys.nix`, removing the old
  public key, and redeploying `main` before relying on the new key.

Recovery flow:

```bash
ssh -i /path/to/id_ed25519_recovery -p 2222 root@<host-ip>
```

Then enter the LUKS passphrase when prompted.

## Impermanence And Local State

`main` uses an impermanent Btrfs root. The encrypted filesystem contains
separate `@root`, `@home`, `@nix`, and `@persist` subvolumes. During initrd,
`rollback-root.service` moves the current `@root` aside to top-level
`old_roots/<timestamp>` and recreates `@root` from the empty `@root-blank`
snapshot. Anything not on `/home`, `/nix`, `/persist`, or explicitly
bind-mounted from `/persist` is disposable.

Persistent `main` state is intentionally explicit:

- machine identity and SSH host keys;
- NetworkManager Wi-Fi/VPN profiles;
- Mullvad account/device state and relay cache;
- Tailscale node identity;
- Bluetooth, fingerprint, USBGuard, Secure Boot PKI, logs, coredumps, and NixOS state.

Adding a persistent path is a security decision. Copy live service state into
`/persist` first, then add the path to `hosts/main/impermanence.nix`; otherwise
the next rollback boot may bind an empty directory over the live path.

## Network Exposure

Tailscale is the primary remote-access layer.

- `homeserver-gcp` exposes SSH and HTTPS only on `tailscale0`; it does not globally open TCP `22` or `443`.
- Terraform adds a high-priority GCP firewall deny for public TCP `22` on the
  default VPC, so the tailnet-only SSH boundary is enforced at the cloud edge as
  well as by the in-guest firewall.
- `homeserver-gcp` obtains TLS material through `tailscale-cert.service`; ACME is not used.
- `homeserver-gcp` exposes HTTPS on the tailnet FQDN from `lib/hosts.nix`.
- Observability ingest is limited to exact push endpoints protected with basic auth sourced from sops:
  `/obs/loki/loki/api/v1/push` and `/obs/prometheus/api/v1/write`. Broader `/obs/*` API paths are denied so ingest
  credentials cannot read or query Loki or Prometheus APIs through nginx.
- Fleet triage reads through `/obs/query/` with its own `triage` credential: GET only, only Loki's and
  Prometheus's query, label, series, alert and rule APIs, rate- and concurrency-limited
  ([fleet-triage](fleet-triage.md#boundaries)). Its runs are sandboxed from an empty root with the Claude
  setup-token as the one credential inside; incidents go to a private repo, and its fix PRs are drafts with
  `skip-builder`, so the credentialed `builder` CI job runs only once a maintainer marks them ready.
- `homeserver-gcp` runs blackbox probes from inside the tailnet boundary against `https://<tailnet-fqdn>/grafana/` (Grafana auth-proxy path; expect `200` from the server's tailnet node identity).
- `main` enables SSH but does not open the normal firewall path for general LAN access.

Tailscale ACL output is generated by `lib/acl.nix`. Access is derived from
registry metadata in `lib/hosts.nix`: `tailscale.acceptFrom` defines approved
inbound TCP ports per source tag. Same-tag peer access is not inferred from tag
reuse; it must be modeled with `acceptFrom` on the destination host. The
generated rules preserve destination port lists and do not add reverse wildcard
rules for return traffic. `tailnetFQDN` is used when host-specific destinations
need a stable tailnet name.

`autogroup:admin` intentionally owns generated tags and keeps `*:*` tailnet
break-glass access. This means a Tailscale admin can assign node tags and bypass
normal service ACLs during recovery. That is accepted for this personal
single-operator tailnet; deployments that separate platform administration from
day-to-day service access should replace this with narrower owner groups and
non-wildcard admin ACLs.

Drift between the rendered ACL and the live tailnet policy is checked by
`.github/workflows/tailscale-acl-drift.yml` via
`scripts/check-tailscale-acl-drift.sh`.

Grafana is exposed through nginx at `/grafana/` with Tailscale identity resolved
by a localhost auth helper. Grafana's auth-proxy listener trusts requests from
`127.0.0.1`, so local processes and SSH users on `homeserver-gcp` can reach the
Grafana listener directly and spoof auth-proxy headers. This is an accepted
local break-glass boundary for the current host model. If untrusted shell users
or untrusted local services are added later, move the nginx-to-Grafana boundary
to a Unix socket or equivalent nginx-only channel before relying on Grafana
roles as a local security boundary.

## Binary Cache Trust

`homeserver-gcp` and `gcp-builder` trust the `main.local` cache served by
`main`, in addition to `cache.nixos.org`. All three hosts also substitute from the
`fleet` attic cache on `homeserver-gcp`, which `gcp-builder` feeds. Public keys are defined in
[`lib/binary-cache.nix`](../lib/binary-cache.nix). CI uses `cache.nixos.org`
and optional GitHub Actions store caching; it does not publish binary caches.

### `main.local` cache (`homeserver-gcp`, `gcp-builder`)

`hosts/homeserver-gcp/default.nix` and `hosts/gcp-builder/default.nix` trust
`lib/binary-cache.nix`'s `mainLocalPublicKey`
(`main.local:fSo1pk+WU1RU7vpv+GTbzldKn4MMtBS46vQasXJ2oeQ=`) for a cache served
by `main` itself. This is a much smaller trust delta: `main` (the user's own dev
workstation) is already the deploy and admin source of truth for both of those
hosts, so trusting its cache does not add a new principal — it just lets them
substitute from a host they already implicitly trust.

### `fleet` attic cache (`main`, `homeserver-gcp`, `gcp-builder`)

`modules/nixos/profiles/fleet-cache.nix` makes all three hosts substitute from
the attic cache on `homeserver-gcp` and trust `fleetCache.publicKey`
(`fleet-cache-1:…`) from `lib/binary-cache.nix`. The server signs every path
it accepts, so whoever can push can place content `main` will install:

- **Push** — only `gcp-builder`'s token (`--push fleet`). The builder is
  already trusted with `main`'s remote builds, whose outputs `main` accepts
  unsigned, so this adds no new principal. The token is never on the builder's
  disk outside the root-only seed file, and it cannot create, configure or
  delete caches.
- **Server** — `homeserver-gcp` holds the signing key and JWT secret in sops
  (`hosts/homeserver-gcp/secrets/attic.yaml`). It is already root-equivalent
  for its own deploys; a compromise of it now also reaches `main` through
  substitution.
- **Storage** — the GCS bucket is private (`public_access_prevention`
  enforced) and only the `attic-cache` service account can touch its
  objects. Its HMAC key is created outside Terraform, so it is not in state.
  Chunks are not signed on their own; narinfo signatures cover the NAR hash
  Nix checks after download, so tampering in the bucket makes the
  substitution fail rather than install.
- **Reads** — the cache is public inside the tailnet port grant
  (`tag:workstation`, `tag:builder`). Store paths must not hold secrets anyway
  (sops decrypts at activation), so pulls need no token.

CI keeps cache.nixos.org only (`scripts/check-cache-config.sh`); its builds run
on `gcp-builder`, which substitutes from the cache.

## Shielded VM

`homeserver-gcp` runs as a GCE Shielded VM. `infra/main.tf` sets
`shielded_instance_config` with vTPM and integrity monitoring enabled, giving a
hardware root of trust and a boot-integrity baseline that flags unexpected boot
measurement changes in the GCP console.

Secure Boot is deliberately left **off**: stock NixOS produces no signed boot
artifacts, so enabling it would leave the VM unbootable until the image adopts
lanzaboote-style signing. The Terraform block enforces these values rather than
inheriting them as an unmanaged provider default, and the drift guard
(`bash scripts/validate.sh tf-drift`) catches any future regression in live
state.

## USBGuard

`main` uses USBGuard with a deny-default posture. The checked-in policy should
only allow devices that are intentionally trusted. Adding a new USB device
should be done by vendor/product ID and reviewed as a security change.

## Systemd Hardening

The `services.hardened` DSL in `modules/nixos/services/hardened.nix` applies a
baseline sandbox to selected services. Service-specific relaxations should be
documented in the host module near the service they affect.

Units written in this repo use it by default: the homeserver's timers and
helpers (`heartbeat-ping`, `tailnet-presence`, `restic-restore-canary-b2`,
`atticd-init`, `grafana-tailscale-auth`) and the observability stack's Loki and
Alloy. Two are left out on purpose: `lynis-audit` has to see the whole system
to audit it, and `restore-drill-b2` starts throwaway service instances of its
own. To check a unit before changing it, run its `ExecStart` once on the host
as a transient unit with the same properties (`systemd-run --wait --pipe -p
…`), then compare `systemd-analyze security <unit>` before and after deploy.

The public module contract and examples live in
`docs/modules/services-hardened.md`.

Validation coverage includes:

- native NixOS assertions for local module safety contracts, such as SOPS-backed initrd secret paths and hardening DSL usage;
- invariant checks for high-level host expectations;
- `profile-hardening` NixOS test for sandbox behavior;
- service-specific smoke tests for GCP homeserver paths.

## Validation Model

Security validation is split by where each rule belongs:

- Native NixOS assertions fail normal host evaluation for local module
  contracts. Use them when a module defines or consumes the option and an
  invalid value should block `nixos-rebuild`, such as SOPS-backed initrd secret
  paths, SSH/fail2ban coupling, or exact per-host Nix trusted users.
- Native NixOS warnings are for suspicious settings that should be visible but
  may be valid during a deliberate exception, such as globally exposed SSH on a
  tailnet-first host.
- Flake invariant checks cover fleet-level policy, host registry consistency,
  backup coverage, and generated-output expectations where the NixOS module
  system is not the natural owner.
- NixOS VM tests and smoke tests cover behavior that must be observed at
  runtime rather than inferred from evaluated options.

## Scoped Agent Maintenance Sudo

`main` keeps `security.sudo.wheelNeedsPassword = true`. It also declares a
narrow `security.sudo.extraRules` allowlist for the primary user so interactive
agents can perform repeat maintenance without a password prompt. The allowlist
lives in `agentMaintenanceCommands` in `hosts/main/agent-maintenance.nix`, and its
reviewed copy, `mainExpectedAgentMaintenanceCommands` in `hosts/main/checks.nix`,
is the authoritative list: widening it means changing both, and the
`invariants-main` check fails if they differ. It covers starting and checking
the local btrbk and Restic units, `bootctl` status/cleanup, deleting a named
EFI entry, the fixed-argument `nix-gc-14d` wrapper, and the
`nixos-switch-main` wrapper, which accepts only `--remote` and `--rev COMMIT`
(a commit already in the repository).

Do not broaden this to full passwordless sudo. Additions should be exact-command
maintenance operations and should keep normal interactive sudo passworded.
The `nixos-switch-main` exception is root-equivalent because it activates from
the user-writable `/home/user/nix` checkout; keep it as the only passwordless
switch path unless a future reviewed immutable activation flow replaces it.

`nixos-auto-update` is not such a path for users: it is a root timer that
builds only `origin/main` from GitHub (where `merge-gate` is required) into a
root-owned mirror, and adds no sudo rule. Its `hold` and `release` commands
need the normal passworded sudo.

## Deploy And Bootstrap Sudo

Some non-`main` paths intentionally keep broad passwordless root after SSH
access because the current deploy flow depends on it:

- `hosts/homeserver-gcp` sets `security.sudo.wheelNeedsPassword = false` for
  deploy-rs activation over Tailscale-scoped SSH.
- The stock GCP bootstrap image creates a temporary `bootstrap` user with
  `NOPASSWD:ALL` so `nixos-anywhere` can install NixOS.

This is a deliberate deploy convenience tradeoff: whoever obtains one of those
SSH identities effectively obtains root on that target. Do not use these
profiles for multi-user or untrusted-shell hosts without replacing broad wheel
sudo with a dedicated deploy user and a reviewed command allowlist.

For the GCP bootstrap path, `scripts/deploy-gcp.sh` removes and verifies removal
of the bootstrap-only metadata keys after a successful install. Removing the
startup-script metadata prevents the temporary bootstrap user and sudoers entry
from being recreated by later OpenTofu applies; the bootstrap OS itself is
replaced by the installed NixOS system.

## Audit Timeline In Loki

Security-relevant host events are shipped to Loki through the existing Alloy
journald pipeline.

The general journal stream keeps broad operational coverage under
`job="systemd-journal"`. A second narrow stream keeps incident-focused events
under `job="audit-journal"` with stable labels:

- `audit_event_type` for the event class, currently `sudo`, `ssh`, or `service_failure`;
- `audit_scope` for the operational area, such as `operator-actions` or `remote-access`;
- `audit_source` for the configured selector name;
- `unit`, `syslog_identifier`, `priority`, and `comm` when journald exposes them.

Current built-in selectors intentionally stay narrow:

- `SYSLOG_IDENTIFIER=sudo`
- `_SYSTEMD_UNIT=sshd.service`
- `SYSLOG_IDENTIFIER=systemd PRIORITY=3`

Use host-specific `profiles.observability.collectors.audit.extraSources` only
for additional high-signal selectors. This is the extension point for things
like a stable secret-materialization unit if a host exposes one; do not turn it
into a broad "ship every auth-related log twice" rule set.

Common LogQL queries:

- `{job="audit-journal"}`
- `{job="audit-journal",audit_event_type="sudo"}`
- `{job="audit-journal",audit_event_type="ssh"}`
- `{job="audit-journal",audit_event_type="service_failure"}`
- `{job="audit-journal",host="main"} |= "session opened"`

Grafana renders these through the `Security Events` dashboard on
`homeserver-gcp`.

## Backups

Policy comes from `hostMeta.backup.class` in `lib/hosts.nix` and
`modules/nixos/profiles/backup.nix`. Retention classes, per-host coverage and
known gaps are in [`backups.md`](backups.md); how backups are proven
restorable is in [`backup-validation.md`](backup-validation.md). Secrets-relevant
point: `main`'s backup carries persistent identities (SSH host key, Tailscale
node key, Secure Boot PKI, machine-id), so B2 read access plus the restic
password is identity-level access to the workstation.

## Mullvad and Tailscale Coexistence

`main` runs Mullvad and Tailscale together. The kill switch stays intact for
clearnet traffic: only `tailscale0` packets, peer connections into main on
`tailscale0` (still limited by `nixos-fw` to its ports), and tailscaled's
WireGuard UDP socket get Mullvad's split-tunnel marks. Reverse-path filtering is
`loose` for the asymmetric tunnel return path. Tailscale peers see main's real
public address on direct WireGuard paths; MagicDNS lookups and everything else
stay in the Mullvad tunnel. Mechanisms and debugging:
[`hosts/main/CLAUDE.md`](../hosts/main/CLAUDE.md#mullvad-and-tailscale-coexistence).

## Whonix KVM

Whonix runs as persistent KVM VMs on `main`, kept on purpose as the configured,
updated anonymity appliance. Tor Browser state therefore accumulates across
sessions (use "New Identity" for separation); per-session amnesia is a possible
future hardening step, not configured. Operation:
[`hosts/main/runbooks/whonix.md`](../hosts/main/runbooks/whonix.md).
