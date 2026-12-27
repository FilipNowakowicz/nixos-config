# main Host

Primary workstation. Uses LUKS, Btrfs, impermanence, Lanzaboote Secure Boot,
Tailscale, Mullvad, USBGuard, Restic/B2 backups, and a full desktop stack.

Status: **active** — hardware-bound to the owner's laptop/workstation.

## Quick Reference

```bash
nh os switch --hostname main .
systemctl status rollback-root.service --no-pager
systemctl list-timers --all --no-pager | rg 'restic|btrfs|fstrim|nix'
journalctl -b -u rollback-root.service --no-pager
journalctl -b -1 -t freeze-sampler --no-pager   # top CPU/memory users before a freeze
sudo systemctl status btrbk-local.timer --no-pager
```

## Trying Hyprland Changes Live

Hyprland reads `~/.config/hypr/hyprland.lua` (from `home/files/hypr/`) and takes
more Lua at runtime, so a setting can be tried on the live session before
anything is committed. Ask the user first: it is their screen.

- `hyprctl eval "dofile('/path/try.lua')"` runs a file of `hl.config`, `hl.bind`,
  `hl.gesture`, … calls on top of the config. `hyprctl reload` drops all of it.
  A bind to `hl.dsp.reload_config()` gives the user the same undo.
- Binding a key that the config already binds adds a second bind; call
  `hl.unbind("SUPER + M")` first to replace it.
- `hyprctl eval` answers only `ok` or an error, never a value. To read one, have
  the Lua write it to a file (`io.open(path, "w")`).
- In `hyprctl -j` output a special workspace (`special:minimized`, the scratch
  space) has no `id`, in `workspaces` or in a client's `workspace`: match on `name`.
- The API's types ship with Hyprland:
  `$(dirname $(readlink -f $(which Hyprland)))/../share/hypr/stubs/hl.meta.lua`.
  `hyprctl descriptions` lists every option with its default and allowed values,
  and an invalid name passed to `hl.gesture` or `hl.animation` is rejected with
  an error, which is a quick way to check one.
- `Hyprland --verify-config -c home/files/hypr/hyprland.lua` checks the file
  before a commit. Verification can fire `config.reloaded` without a
  compositor, so that handler checks for active monitors before running the
  display helper.
- The theme switcher links `hypr-colors.lua` to `~/.config/hypr/colors.lua`,
  which the config loads; Hyprlock keeps its own
  colour format. A source change needs `validate.sh flake-eval`, the
  `theme-module` check and `validate.sh host main-ci`.

## Storage Model

- **Disk layout**: `hosts/main/disko.nix` targets the stable NVMe by-id path and creates an ESP plus LUKS-encrypted Btrfs.
- **Subvolumes**: `@root`, `@root-blank`, `@home`, `@nix`, and `@persist`.
- **Compression**: all primary subvolumes mount with `compress=zstd`.
- **Ephemeral root**: initrd systemd moves the current `@root` to top-level `old_roots/<timestamp>` and snapshots `@root-blank` back to `@root` on every boot.
- **Local snapshots**: `btrbk-local.timer` snapshots `@home` and `@persist` daily via the hidden `/.btrfs-root` mount, keeping at least 2 days and pruning after 14 days.
- **Persistent mounts**: `hosts/main/impermanence.nix` and `modules/nixos/profiles/impermanence-base.nix` bind state from `/persist`.
- **Boot-critical mounts**: `/nix` and `/persist` are `neededForBoot`; do not remove this without proving stage 1 still reaches stage 2.

## Persistent State

Every stateful path on `main` falls into one of three categories. Adding a new
stateful service means picking one of them deliberately.

### Persisted (bind-mounted from `/persist`)

Identity and crypto:

- `/etc/machine-id`
- `/etc/ssh/ssh_host_ed25519_key*`
- `/var/lib/sbctl` — Lanzaboote / Secure Boot PKI

Network and VPN identity:

- `/etc/NetworkManager/system-connections` — saved Wi-Fi / VPN profiles
- `/etc/mullvad-vpn`, `/var/cache/mullvad-vpn`
- `/var/lib/tailscale`
- `/var/lib/fail2ban` — banned-IP database

Hardware and desktop state:

- `/var/lib/bluetooth` — pairings
- `/var/lib/fprint` — fingerprint enrollments
- `/var/lib/tudor` — fingerprint sensor pairing data
- `/var/lib/usbguard` — rule hashes
- `/var/lib/systemd/backlight` — screen brightness across reboots
- `/var/lib/systemd/rfkill` — radio block state across reboots
- `/var/cache/tuigreet` — `--remember` last-user cache (the text login is the fallback)

Operational state:

- `/var/log` — journald and friends
- `/var/lib/nixos` — UID/GID stability across rebuilds
- Crash dumps are stored in the journal by `profiles/security.nix`, not
  persisted as flat files under `/var/lib/systemd/coredump`.
- `/var/lib/systemd/pstore` — kernel panic dumps `systemd-pstore` moves out of
  EFI pstore on the next boot; without it they vanish with the root rollback
- `/var/lib/systemd/timers` — `Persistent=true` timer catchup (e.g. `restic-check-local`)
- `/var/lib/systemd/credential.secret` — systemd-creds host key; libvirt's
  secrets key is encrypted with it. `credential-host-secret.service` creates it in
  `/persist` before impermanence mounts it.
- `/var/cache/restic-backups-local` — restic index/pack cache; loss means re-fetching from B2
- `/var/lib/node-exporter-durable` — `restic_backup.prom` and `restic_check.prom`
  last-success stamps. If a reboot erased them, the `*Stale` alerts would have
  no series to age, and `BackupEvidenceMissing` would fire until the next run.

### Declarative-regenerated (rebuilt by NixOS activation each boot)

Not persisted, but identical after every rebuild because Nix rewrites them
deterministically. Treat as code, not state:

- `/etc/*` not in the persisted list — pulled from `/run/current-system/etc`.
- `/var/lib/private/*` for `DynamicUser=yes` services (alloy) —
  the service unit recreates the runtime tree; only the WAL inside is lost.
- `/var/lib/NetworkManager/` runtime — _saved_ profiles are persisted via
  `/etc/NetworkManager/system-connections`; runtime DHCP leases are not.

### Intentionally ephemeral (reset on every boot, by design)

- `/root`, `/tmp`, `/var/tmp` — start clean.
- `/var/lib/fwupd`, `/var/cache/fwupd*` — refetched by `fwupd-refresh.timer`.
- `/var/lib/systemd/random-seed` — kernel reseeds from hardware entropy.
- `/var/lib/systemd/timesync` — NTP resyncs on boot.
- `/var/lib/upower`, `/var/lib/colord`, `/var/lib/AccountsService` — UX caches
  with no operator-visible loss.
- `/var/lib/node-exporter-textfiles` — per-boot metrics such as
  `system_metadata.prom`, rewritten at every activation. The backup and check
  success stamps live in `/var/lib/node-exporter-durable` instead (persisted).

### Adding a new stateful service

1. Decide which category fits. If it's persisted:
   ```bash
   sudo cp -a /var/lib/<thing> /persist/var/lib/   # snapshot live state first
   ```
   Skip the copy and the bind mount lands on an empty dir; the service loses
   its state at the next rollback boot.
2. Add the path to `environment.persistence."/persist".directories` (or
   `.files`) in `hosts/main/impermanence.nix`.
3. If the path also needs to survive disk loss, add it to
   `services.restic.backups.local.paths` in `hosts/main/backups.nix`. The
   `main backup paths are persisted or on a persistent fs` invariant in
   `hosts/main/checks.nix` enforces backup ⊆ persistence — a backed-up path that
   isn't persisted would silently lose state on rollback and back up the empty
   directory on the next run.
4. `nh os switch --hostname main .` to land the bind mount.

## Backups

`services.restic.backups.local` backs up selected home directories and
persistent service identity to the B2 repository in the `restic_repository`
sops secret on this host.

Important covered state:

- `~/.ssh`, `~/.gnupg`, browser/app profiles, Anki, KWallet, repo checkout.
- `~/.codex`, `~/.claude`, `~/.claude.json`.
- Wi-Fi profiles, Mullvad account/device state, Tailscale node identity,
  Bluetooth pairings, fingerprint enrollments, USBGuard state, Secure Boot PKI,
  machine-id, and SSH host identity.
- Project work that exists only here: `~/trading/secrets`, the research
  outputs in `~/trading/data/{s004,s004-effort,astra,s008,s009,s013}`, and anki-generator's
  `local/` workspace, config, study profile, generation runs and reviews. Its live `state.sqlite3` is never read. The
  prepare step writes a verified SQLite copy to `local/restic-snapshot/`, and
  that copy is what gets backed up. To restore, place it as
  `local/workspace/state.sqlite3`.
- fintrack: `~/.config/fintrack/{categories,config}.toml`, bank
  `state/sessions.json`, and verified copies of `ledger.sqlite` and
  `archive.sqlite` (browsing history) in `~/.local/share/fintrack/restic-snapshot/`
  (the live files are never read; the timer writes them at 07:00/19:00). To
  restore, place the copies under the same names and keep modes at 600. `enablebanking.pem` is left out: reissue
  it in the Enable Banking dashboard.
- Not covered by design: tracked code (on GitHub), linked worktrees,
  downloaded data (Betfair archives, course PDFs, lecture videos), and VM
  images (re-downloadable; they persist locally only).

`checks.main-backup-coverage` backs up a marker tree with the effective
paths and excludes, restores it, and fails if a covered marker is missing or
an excluded one comes back.

Manual verification:

```bash
sudo systemctl start btrbk-local.service
sudo systemctl status btrbk-local.timer --no-pager
sudo btrfs subvolume list /.btrfs-root | rg '\.snapshots'
sudo systemctl start restic-backups-local.service
sudo systemctl start restic-check-local.service
journalctl -u restic-backups-local.service -n 120 --no-pager
journalctl -u restic-check-local.service -n 120 --no-pager
```

The `main` host has scoped passwordless sudo for these snapshot and Restic
start/status commands so an interactive agent can run them after the rule is
deployed.

## Scoped Agent Maintenance Sudo

Normal `wheel` sudo still requires a password. A narrow `NOPASSWD` allowlist
(`agentMaintenanceCommands`, reviewed in `hosts/main/checks.nix`) covers the
btrbk/Restic, `bootctl`, `efibootmgr -b XXXX -B`, `nix-gc-14d` and
`nixos-switch-main [--remote] [--rev COMMIT]` commands above. Policy and the reasons:
[`docs/security.md`](../../docs/security.md#scoped-agent-maintenance-sudo).

## Automatic Updates

`nixos-auto-update.timer` (every 15 minutes, 10 minutes after boot, and on
resume for runs missed asleep) keeps `main` on `origin/main`
(`hosts/main/auto-update.nix`, module `modules/nixos/profiles/auto-update`).
It fetches into the root-owned mirror `/var/lib/nixos-auto-update/mirror.git`
(never `~/nix`), builds here at low priority (an update with more than 20 real
builds waits for AC; one with a very big build, such as a browser, goes to
`gcp-builder`, or waits and says so when that is off), and activates through the same
`nixos-activate` helper and lock as `nixos-switch-main`. It adds no sudo rule.

- **Switch or boot.** Live only on AC with the user away: the activity log's
  last presence line idle or locked for 3 minutes, a locked or idle logind
  session, or no one logged in. Otherwise `switch-to-configuration boot`
  stages it, and a later run switches live once away. A change to a switch
  inhibitor (dbus implementation, ...) is always staged. A new kernel is
  switched, with a message saying to reboot.
- **Health check after a live switch**: no new failed system units,
  switch-to-configuration exit 0, network (`nm-online`) and tailnet still up
  if they were before, and `quiet-shell`, `hypridle`, PipeWire, WirePlumber
  and the ntfy subscriber still running if they were. On failure it switches
  back and holds.
- **Holds.** Nothing happens while the running system is something
  `origin/main` does not contain: a branch tried with `nixos-switch-main --rev`
  or `nh os switch` (ends once that commit is on `main`, also as a squash-merged
  PR), a build of uncommitted changes, or an earlier generation picked by hand.
  A rollback or `sudo nixos-auto-update hold [REASON]` holds until
  `sudo nixos-auto-update release`, which also waives the check for the
  running system. A staged update that did not boot holds too, unless a later
  switch by hand replaced it.
- **Messages.** Every action posts once to ntfy as **Updates** (updated, staged
  for boot, held, rolled back, failed to build, needs the builder) and logs to
  the journal. So do 24 failed fetches in a row (about six hours
  switched on), unless ntfy cannot be reached either. A hold is posted again
  every three days.

```bash
nixos-auto-update status                    # running, origin/main, staged, held
journalctl -u nixos-auto-update -n 50 --no-pager
sudo systemctl start nixos-auto-update      # a run now
nixos-auto-update contains <commit>         # would main end a hold on it?
```

## Fleet Triage

Firing alerts, unit failures and a daily sweep are investigated unattended
by `fleet-triage.service` (user unit, `home/agents/triage.nix`), in a
bubblewrap sandbox with an empty root: one `incident` issue per problem in the
private `fleet-incidents` repo, and for an alert with a small evidenced fix a
draft PR labelled `skip-builder` (CI with credentials runs only after you mark
it ready and remove the label), never merged or deployed by triage. Runs are
capped per day and deduplicated for a week. `fleet-triage status` shows the queue, today's runs
and spend and the last runs; `fleet-triage pause` / `resume` stops and
restarts it without a switch. Details, the sandbox and the read-only query
path: [`docs/fleet-triage.md`](../../docs/fleet-triage.md).

## USBGuard: Adding a New USB Device

Runbook: [`runbooks/usbguard.md`](runbooks/usbguard.md)

## DisplayLink External Monitor (USB dock)

Runbook: [`runbooks/displaylink.md`](runbooks/displaylink.md)

`modules/nixos/hardware/displaylink.nix` adds the driver when
`hardware.displaylinkDock.enable = true` (off by default; also gated
`!profiles.ci` so the unfree blob stays out of `merge-gate`). Three manual prerequisites before
a dock works: prefetch the `requireFile` driver blob, add a USBGuard allow rule
for the dock, and connect it before logging into Hyprland.

General rule (this is the second instance after fprintd): any unfree/unfetchable
`requireFile` driver added to a CI-built host must be gated behind
`!config.profiles.ci`. The `merge-gate` `main-ci` build is the executable
backstop — an ungated blob makes that closure unfetchable and fails CI — so this
note is just to apply the gate up front rather than discover it via a red gate.

## Streaming to the Tablet

`hosts/main/tablet-streaming.nix`: Sunshine (always on, tailnet ports from
`acceptFrom.tablet` only) streams to Moonlight on the Galaxy Tab S8+. Capture
is wlr screencopy and encode is VA-API H.264 on the Intel iGPU
(`/dev/dri/by-path/pci-0000:00:02.0-render`); never NVENC or KMS capture, which crashed `main` in
May 2026. The **Tablet screen** app runs `tablet-screen on`: a headless `TABLET`
output at the client's mode, every other screen mirroring it, and
`hypr-display-mode` standing aside while it exists. `tablet-screen off` (the
app's undo, Sunshine's `ExecStopPost`, or by hand) removes it. Every stream
holds a lid/idle inhibitor (`tablet-stream-inhibit.service`).

- Pairing: open `https://localhost:47990` on `main` (web UI is local only),
  enter the PIN Moonlight shows. Pairing state lives in `~/.config/sunshine`.
- Logs: `journalctl --user -u sunshine`. `[wayland] Resolution:` is what the
  client asked for: a soft picture there at 1280x720 or 1920x1080 means
  Moonlight's resolution setting, not the encoder; it should be the tablet's
  native 2800x1752.
- Sunshine's ports (47984-48010) are reserved from the kernel's ephemeral
  range (`ip_local_reserved_ports`): on 2026-12-05 something took 48010 at boot,
  Sunshine hit `Couldn't bind RTSP server` and the tablet could not connect. The
  tray is off so such an error exits and `Restart=always` retries.
- Quitting the app in Moonlight runs the undo. A left stream (Moonlight in
  the background, the tablet asleep) keeps `TABLET` for 5 minutes without a
  client, or until the laptop wakes or its lid opens without one; then
  `tablet-screen-watch.service` runs `off` (its log:
  `journalctl --user -u tablet-screen-watch`). Hyprland only redraws a
  mirror when its source does and never restores one by itself: on
  2026-12-05 the laptop screen, still mirroring a client-less `TABLET`,
  stayed black after the lid was opened (13:13) and after a sleep (21:37)
  until the app was quit.
- A stream change works only if, after a minute connected, opening a window
  and switching workspaces still show on the tablet; a first frame proves
  nothing (a picture froze at ~30 s). If it freezes, read the Sunshine journal
  while the client is still connected.

## Battery Conservation

`hosts/main/battery-conservation.nix`: conservation mode (firmware stops charging at ~60-80%) is on after every boot through UPower; `battery-conservation off` charges to 100% until the next reboot or `on`, `status` shows it (no password from the active session). Limit Charging in the quiet shell's battery menu runs the same command.

## Boot Splash and Login Screen

- The boot menu is hidden (`loader.timeout = 0`): hold Space while the machine
  starts to pick a generation. Escape on the splash shows the boot messages.
- The disk passphrase prompt (when TPM2 does not unlock) reads the console, so it
  stays on Dvorak; `boot-splash.nix` explains the kernel parameter behind that.
- The login screen is `packages/quiet-shell/shell/greeter.qml`, started by
  `modules/nixos/profiles/login-screen`. Its messages are in
  `journalctl -t login-screen`. If it breaks, the same tty shows `tuigreet`.
- A finger and a password work at the same time: PAM runs `fingerprint.sh`, which
  stops waiting for the sensor once a password is submitted.
- `graphical-boot` (in `validate.sh smoke-quiet-shell`) tests all of this in a VM.

## Lid on Battery

`hosts/main/power.nix`: on battery with the lid closed, `lid-battery-suspend.service`
suspends within 2 minutes whatever idle locks are held (Claude Code sessions,
media), and again 2 minutes after any wake with the lid still shut. A lid
block of its own (Keep awake, a Sunshine stream) or an external display keeps
`main` up until 10%, then it suspends anyway. On AC it does nothing. Log:
`journalctl -u lid-battery-suspend`. UPower's 5% suspend fires only once per
crossing; on 2026-12-19 it woke within seconds and the battery ran flat.

## Boot Counting

Lanzaboote gives each new UKI 3 tries (`/boot/EFI/Linux/nixos-generation-N-…+LEFT-DONE.efi`);
how it works, and the commands to see which entry booted and whether it was
blessed, are in [`docs/operations.md`](../../docs/operations.md#boot-counting).
On `main`:

- A boot is good once every filesystem and persisted bind mount
  (`impermanence.nix`) is mounted, the persisted identity files and sops
  secrets exist, and journald, dbus, NetworkManager, sshd, tailscaled and the
  nix-daemon socket are active (`boot.nix`). It never waits for a graphical
  login, so a broken desktop does not count against a generation.
- Nothing reboots on its own: a bad generation is retried only when the user
  reboots. After 3 bad boots the previous generation boots instead, and is
  blessed if its own check passes.
- The fallback is signed with the same key, and the TPM unlock is bound to
  PCRs 0+7 (Secure Boot state), not to the UKI, so it still unlocks without
  the passphrase. The ephemeral root is rolled back on every try as usual.
- `configurationLimit` (5) never drops the last good generation: lanzaboote
  protects `/nix/var/nix/gcroots/boot-assessment/system`.

## Recovery Notes

Runbook: [`runbooks/recovery.md`](runbooks/recovery.md)

## Whonix KVM

Runbook: [`runbooks/whonix.md`](runbooks/whonix.md)

## Mullvad and Tailscale Coexistence

Four mechanisms keep both VPNs running simultaneously:

1. **nftables mark** (`tailscale-mullvad-compat` table, priority filter−1): sets
   both the conntrack mark (`ct mark 0x00000f41`, Mullvad's split-tunnel mark)
   and the packet mark (`meta mark 0x6d6f6c65`) on outgoing `tailscale0` packets
   before Mullvad's output chain runs (priority filter = 0). Mullvad's output
   chain accepts traffic with `ct mark 0x00000f41` and the return traffic is also
   accepted via the same conntrack mark propagated by Mullvad's prerouting chain.
   Setting only the packet mark is insufficient — Mullvad's output chain only
   checks the conntrack mark, not the packet mark. A `prerouting` chain in the
   same table marks connections peers open _to_ main (KDE Connect from the
   phone, SSH) on `tailscale0`, which Mullvad's input chain otherwise drops;
   `nixos-fw` still limits them to the `tailscale0` ports.
2. **Main-table route injection** (`tailscale-bypass-routing.service`): adds
   `100.64.0.0/10 dev tailscale0` and `fd7a:115c:a1e0::/48 dev tailscale0` to
   the main IPv4/IPv6 routing tables. Mullvad's own `lookup main
suppress_prefixlength 0` rule (at whatever pref Mullvad chooses) finds these
   routes and sends tailnet traffic to tailscale0 before Mullvad's catch-all
   fires. This is immune to Mullvad's pref number changes (observed: 112/113 →
   109/110 → 48/49 across restarts); a destination-based policy rule at a fixed
   pref can never reliably beat a moving target.
3. **Loose reverse-path filtering**: `firewall.checkReversePath = "loose"` to
   accept legitimate asymmetric tunneled return traffic.
4. **Direct WireGuard paths** (`tailscaled-udp` route chain at priority
   mangle + 1, after tailscaled's own mangle rule that would overwrite the ct
   mark, same table):
   packets from tailscaled's WireGuard socket (mark `0x80000`, UDP source port 41641) get Mullvad's marks and leave on the real interface, so peers such as
   the tablet connect directly instead of through a DERP relay. Keep the port
   match: tailscaled's DNS forwarder sends with the same mark, and without the
   port every MagicDNS lookup would bypass Mullvad. Tailscale and the peers see
   main's real public address; the control plane, DERP and all other traffic
   stay in the tunnel.

Both `tailscaled.postStart` and `mullvad-daemon.postStart` also run the bypass
script so routing is re-asserted whenever either daemon restarts. Mullvad's
skips it while `tailscale0` does not exist: at boot tailscaled starts only after
Mullvad and runs the script itself.

`mullvad-early-boot-blocking` puts Mullvad's firewall in its blocking state
before the network comes up; the daemon replaces it when it starts. It is
skipped while `/run/mullvad-vpn` exists (the daemon has run since boot), so a
switch or daemon restart cannot cut off a connected tunnel. If the network is
dead after boot with Mullvad stopped, `sudo systemctl start mullvad-daemon`
or `mullvad reconnect` restores it.

`mullvad-watch` (a user timer, every 10 minutes) warns 7, 3 and 1 days before the
account expires and reminds once a day while the VPN or kill switch is off. An
expired account leaves the internet blocked, also after a reboot; the
notification then has a "Go without VPN" button (`mullvad disconnect`, then
`mullvad lockdown-mode set off`). Nothing turns the kill switch off without that
click. After adding time: `mullvad connect && mullvad lockdown-mode set on`.

## Gotchas

- **disko changes are destructive** unless you are only changing metadata for a future reinstall.
- **Do not persist broad directories by default**; keep persistence minimal and service-owned.
- **OpenSSH uses only the persisted Ed25519 host key**; do not reintroduce volatile RSA host key generation.
- **Mullvad and Tailscale coexistence is fragile**; the three bypass mechanisms in `networking.nix` are load-bearing — do not remove the nftables table, the bypass service, or the loose reverse-path setting without understanding all three.
- **Old roots are not normal backups**; they are local forensic rollback artifacts retained for 7 days.
- **Whonix VMs require Gateway before Workstation**; starting Workstation without a running Gateway leaves it without a Tor route.
- **Under the Lua config (Hyprland 0.57+), `hyprctl keyword` is gone and
  `hyprctl dispatch` takes an `hl.dsp` expression**, e.g.
  `hyprctl dispatch "hl.dsp.dpms({ action = 'on' })"`; change options with
  `hyprctl eval 'hl.config({ ... })'` and confirm with `hyprctl getoption`.
  `.agents/learning/promotions/no-legacy-hyprctl-dispatch.sh` rejects the
  legacy forms. Never probe a togglable `hl.dsp` dispatcher live with guessed
  arguments: an unknown action means toggle and `hyprctl` still prints `ok`,
  so a dpms probe can blank the screen. Read Hyprland's
  `LuaBindingsDispatchers.cpp` instead.
- **`exec-once` helpers are not restarted on rebuild, or after a crash.**
  Hyprland `exec-once` fires only at session login, so `nh os switch` /
  `home-manager switch` leaves any changed helper running its pre-rebuild
  binary — and if the process dies for any other reason, nothing brings it
  back either, since `exec-once` has no `Restart=`. The old bar hit the
  crash case: its journal showed it periodically dying with
  "Error reading events from display: Broken pipe", correlating with
  `nixos-switch`/`switch-to-configuration` runs elsewhere on the system (a
  session-adjacent service restart, e.g. ACPI/DisplayLink, apparently severs
  the Wayland connection) — not, as first suspected, with charger/AC events.
  Long-running per-session processes — any GUI/Wayland client, not just
  background helper scripts (`quiet-shell` is the example) — belong in
  `systemd.user.services` bound to
  `graphical-session.target` with `Restart=always` so both a
  rebuild and a crash self-heal. Reserve `exec-once` for true one-shot startup
  commands. When restarting such a helper by hand: `pkill -f
<name>` self-matches the shell running the command (its argv contains
  the token) — kill by PID instead.

### Capturing a boot or resume DNS failure

Run `network-doctor main` at the first opportunity after a normal cold boot or
after resuming on a different network. Capture the first observation before
reconnecting either VPN. Keep the output local because it contains network
addresses and device names. For example, in a shell on main:

```sh
(
  umask 077
  dir="${XDG_STATE_HOME:-$HOME/.local/state}/network-doctor"
  mkdir -p "$dir"
  network-doctor main >"$dir/main-$(date -u +%Y%m%dT%H%M%SZ).log" 2>&1
)
```

Compare boot ID, uptime and physical link with the baseline. If a lookup
fails, inspect the route to AdGuard first. If it selects tailscale0, compare
the UDP and TCP answers. A direct answer with a failed system lookup points
toward resolver selection or the local proxy. If both direct queries time out,
the route lookup alone cannot distinguish a peer, ACL, firewall or listener
failure. On main, MagicDNS names should resolve through Tailscale. Either
Mullvad or the tailnet DNS path is acceptable for public names. Investigate
a public answer attributed to the physical Wi-Fi link. Evaluate direct
AdGuard probes independently, even when the public lookup succeeds.
