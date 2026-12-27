# Fleet triage

Unattended investigation of fleet problems (#742), on `main`. The fleet already
detects problems (Alertmanager rules, `systemd-failure-notify`, the user
failure notifier, ntfy) and a click on **Investigate** opens an interactive
session. Triage does the same work without the click, and once a day looks for
problems nobody wrote an alert for.

Code: [`home/agents/triage.nix`](../home/agents/triage.nix)
(units and options), [`home/files/fleet-triage/`](../home/files/fleet-triage/)
(`triage.sh`, `query.sh`, prompts, output schema, replay fixtures). Runs share
the learning loop's headless runtime
([`agents/learning/scripts/headless.sh`](../agents/learning/scripts/headless.sh)).

## How it runs

```
ntfy message --(Investigate filter)--> queue/pending --> fleet-triage.service
daily timer -----------(sweep)-------> queue/pending        |
                                                  caps, dedup, budget reserved
                                                            |
                         export evidence, throwaway clone --> claude -p in bwrap
                                                            |
                                     answer (+ patch) --> queue/publish
                                                            |
           private incident (L0) + checked patch -> draft PR (L1) + ntfy summary
```

- **Triggers.** (a) Every ntfy message that would get the Investigate button
  (firing alerts and failures; `fleet-investigate offer`) is queued by the
  notification subscriber, which also replays the server's week of cache
  after a suspend. A `[RESOLVED]` message for the same problem
  (`fleet-investigate host`) cancels it while it is still queued. (b)
  `fleet-triage-sweep.timer` (09:00) queues one sweep run: the last 24 h of
  errors and warnings in Loki, failed units and switches, and the known
  anomaly logs (`touchpad-lid-revive` first-interrupt delays,
  `freeze-sampler`, unclean shutdowns). It reports at most 3 findings.
- **Queue.** `~/.local/state/fleet-triage/queue/{pending,running,publish,dead}`,
  one JSON file per item, moved between them with `mv`. A path unit starts
  the runner when something lands in `pending/`; an hourly timer retries what
  the caps or a backoff held back. The pause is checked before every item.
  Before a run, an alert is dropped when its event (ntfy's time, not when it
  was queued) is over 7 days old, when a resolution for it arrived later, or
  when Prometheus answers and no longer has it firing.
- **Durable states.** A run's answer is saved before publication. An
  interrupted run (reboot, stopped unit) is found in `running/` by the next
  drain and published if its answer was saved, else counted as a failed
  attempt. Publication is retried from the saved answer with backoff, up to
  12 times, without another model run; each step it finishes (issue, push,
  PR, notification) is recorded in the item, so a retry resumes after it.
- **Dedup.** Each problem has a fingerprint: the hash of host plus the alert
  title without its `[FIRING:n]` prefix and `(+N more)` suffix, or of host
  plus a sweep finding's signature. Only a run that returned an answer sets
  "investigated"; a fingerprint investigated in the last 7 days is not run
  again: the recurrence is counted and noted on its incident at most once a
  day, with no model run. A failed run goes back to the queue with backoff
  (1 h, 3 h); after 3 failed attempts it is filed as unfinished, and the
  fingerprint rests for a day. A sweep given up posts one notice, and no more
  until a sweep has worked again.
- **Caps and budget.** At most 6 runs and $10 per day (`maxRunsPerDay`,
  `maxSpendPerDayUsd`), 45 minutes per run, and no run while Claude's 5-hour
  usage is at 90% or more. Each run reserves its budget before it starts:
  `--max-budget-usd` is the smaller of `runBudgetUsd` (3) and what is left of
  the day's cap, so the cap cannot be overshot by a run. A run with no reported
  cost counts its whole reservation. Replays are counted apart. A capped item
  waits in the queue; one low-priority ntfy says so.
- **Run.** A throwaway clone of `origin/main` (up to 200 commits) in the run
  directory, with no remote or config of `~/nix`; Claude (Opus) with the
  host's runbook, the alert and the structured output schema. The script, not
  the agent, files the incident, applies the patch, pushes and opens the PR.

## Authority

- **L0, diagnose.** One issue per fingerprint, label `incident`, in the
  private repo `fleet.triage.incidentRepo` (default
  `FilipNowakowicz/fleet-incidents`), with what happened, evidence, likely
  cause and confidence; later runs and recurrences comment on it and reopen it
  if it was closed. Runs that did not finish leave their last output there. An
  ntfy summary (source "Agents") links it.
- **L1, fix.** For an alert whose cause is evidenced (medium or high
  confidence, with a validation record), the agent may change its clone. The
  sandbox exports that change as a patch; the script applies it in a second,
  clean clone of the recorded base commit (no system or global git config, no
  hooks) and checks the whole outgoing diff with NUL-delimited paths: both
  sides of renames, only add/modify/delete/rename, no symlinks, submodules,
  binaries or executable non-scripts, paths under `hosts/`, `modules/`,
  `home/`, `lib/`, `docs/`, `tests/` or `packages/` only and never `secrets/`,
  `.sops.yaml`, `disko.nix`, `boot.nix` or `CLAUDE.md`, at most 8 files and
  200 lines, and no secret-shaped content in the added lines (taken from the
  hunks only) or in any path: known secret values, tokens, keys, quoted
  password literals, URL credentials, email addresses. The export has its own
  2-minute timeout, and only a complete patch is kept. It then pushes
  `HEAD:refs/heads/triage-*` only and opens a **draft** PR with the
  `skip-builder` label in `fleet.triage.fixRepo`. Its title is the model's
  fix title only when that is a plain short sentence with no token-like word
  and nothing the redactor would change, otherwise `Fix triaged incident
<id>`; its body is fixed text and the private incident link. The model's
  write-up never goes to the public repo. A
  refused patch is noted on the incident with counts, not paths. Sweep
  findings are L0 only.
- **CI waits for a human.** The `builder` job (the only one with credentials:
  GCP, Tailscale, builder SSH) skips drafts and `skip-builder`. After reading
  the diff, `gh pr ready <n>` and `gh pr edit <n> --remove-label skip-builder`
  let it run (`ready_for_review` and `unlabeled` both trigger CI).
- **Lessons** the agent proposes are quarantined: written to
  `~/.local/state/fleet-triage/lessons/` and shown on the private incident for
  a human to promote. They never enter the shared learning inbox;
  `agent-learning status` lists the unread ones until they are moved to `read/`
  in that directory.
- **Never:** merge, deploy, switch, restart or SSH. Merged fixes reach `main`
  and the homeserver through their usual rollout.

## Boundaries

- **The sandbox starts from an empty root** (bubblewrap with
  `--unshare-all`, but `--share-net`; its own PID namespace, `--new-session`,
  `--die-with-parent`).
  It sees the Nix store and database read-only (no daemon socket, since the
  user is a trusted Nix user), a few `/etc` files (DNS, certificates,
  `passwd`, time zone, `nix.conf`), the claude-code package read-only, a
  tmpfs home and `/tmp`, the clone (`/work`, read-write), the evidence the
  script exported (`/evidence`, read-only) and the query password
  (`/secrets/query-password`, read-only). No `~`, no `$XDG_RUNTIME_DIR` (no
  session bus, user manager, Hyprland, kitty, gpg or ssh agent), no
  `~/nix/.git`, no GitHub, SSH, sops or cloud credentials, no journal.
  `NoNewPrivileges` holds inside (no sudo, not even the NOPASSWD allowlist).
  `fleet-triage check-sandbox` prints what a run sees, without a model call.
- **Environment allowlist.** The runner drops every variable and passes only
  `PATH` (store paths), `HOME`, locale, certificate and nix-ld paths, the
  read-only store settings, the query URL, user and password path, and
  `CLAUDE_CODE_OAUTH_TOKEN`.
- **The one credential inside is the Claude setup-token**
  (`agent-learning-claude-token`). The model needs it to run, and claude-code
  has no way to take it from a broker outside the sandbox. With it, code in
  the sandbox could spend the subscription's usage until the run's timeout,
  which the per-run budget and the daily cap do not stop outside claude
  itself. The query password is the other secret it can read, and it only
  reads Loki and Prometheus.
- **The network stays open**, for the model and the query path. A prompt
  injection could send what the sandbox holds (the evidence, the clone, the
  setup-token, the query password) elsewhere. Restricting egress to the API
  and the tailnet would need a network namespace with a proxy: not done here.
  For the same reason the query helper's limits (7 days, 1000 entries) are a
  convenience, not a boundary: with the password the sandbox can call nginx
  directly, bounded only by nginx's rate limits and Loki's and Prometheus's
  own query limits.
- **Evidence is read-only.** The runner exports `main`'s failed units, user
  timers, recent boots, the last day's warnings and the failed unit's or the
  sweep's anomaly logs to `/evidence`. Loki and Prometheus on homeserver-gcp
  are reached through `fleet-triage-query` (`query.sh`: fixed endpoints,
  validated parameters, ranges up to 7 days, at most 1000 entries) and nginx's
  `/obs/query/` (tailnet only): GET only, an allowlist of query, label,
  series, alert and rule APIs, behind the `triage` credential, at 1 request a
  second (burst 10) and 2 at a time per client, 60 s per request; Loki and
  Prometheus apply their own query limits. The password is
  `triage_query_password` in `home/users/user/secrets/agent-learning.yaml`
  (only the user's age key, on `main`, opens it); the server holds its bcrypt
  htpasswd line (`observability_query_htpasswd`);
  `bash scripts/rotate-secret.sh triage-query` rotates both together.
- **Redaction.** Everything published (issue titles and bodies, comments,
  PR titles and bodies, commit subjects, ntfy) passes through one redactor:
  the values of the triage, ntfy and Claude secrets, whole private-key blocks,
  whole `Authorization` headers, bearer and basic credentials, token- and
  key-shaped strings, password and token assignments, URL credentials and
  email addresses become `[redacted]`. Issues are private anyway; the public
  PR carries no evidence.

## Pause, resume, read

```bash
fleet-triage pause "reason"   # stop starting runs; alerts still queue (a week)
fleet-triage resume           # and start the runner
fleet-triage status [N]       # pause state, queue, today's runs and spend vs caps, last N runs
fleet-triage check-sandbox    # what a run's sandbox sees
```

To turn it off for good, set `fleet.triage.enable = false` in
`home/users/user/main.nix`; `fleet.triage.fixes = false` keeps L0 only.

Every run appends a start line (budget reserved) and an end line (fingerprint,
answered, fix proposed, tokens, cost, seconds) to
`~/.local/state/fleet-triage/metrics.jsonl`. Run directories (prompt, raw
answer, agent log, evidence, patch) are under `~/.local/state/fleet-triage/runs/`
(last 60); per-fingerprint state under `incidents/`; items that gave up under
`queue/dead/`.

## Replays

`fleet-triage replay [--list] [NAME...]` runs triage on past incidents with
known causes (`home/files/fleet-triage/fixtures/`: the touchpad freeze of
2026-12-04, the dbus notify-reload switch hang, the homeserver tailnet wedge
of 2026-06-21 and the ResticBackupStale page after a suspend). Each replay
clones the repo just before the cause was understood, gives the agent the
evidence of the time instead of live queries, and scores its likely cause
against the facts the real one names. Nothing is published. Each costs a model
run; run them after changing a prompt or the model.

The flake check `fleet-triage` (`tests/home/fleet-triage.nix`) runs the whole
path with stubbed `claude`, `gh`, `bwrap`, `curl` and `journalctl`: the
sandbox's arguments and environment, the redactor, the private incident and
draft PR, the patch checks, dedup and recurrence, caps and budget reservation,
the pause, failed runs and backoff, publication retries, an interrupted run,
resolved and expired alerts, the sweep, lesson quarantine and replay scoring.
`smoke-homeserver-gcp` checks the `/obs/query/` boundary, rate limits
included.
