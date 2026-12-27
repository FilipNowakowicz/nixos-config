## This run: the daily sweep

No alert fired. Look over the last 24 hours across the fleet for problems
nobody wrote an alert for, and report **at most 3** findings, most costly
first. Report none when nothing stands out: an empty list is a good answer.

Start with these, then follow what you find:

- Failed units now and in the last day, on every host: `/evidence/state.txt`
  and the journal warnings in `/evidence/`, and Loki
  `{priority=~"error|crit|alert|emerg"}` counted by `host` and `unit`.
- Failed switches and deploys: Loki for `nixos-switch-main`,
  `home-manager-*` and `switch-to-configuration` errors on every host.
- Known anomaly logs on `main`, exported to `/evidence/`:
  - `touchpad-lid-revive.txt`: a line `first interrupt Ns after the cycle`
    with N over about 30, or `no interrupt for 10 min`, means the touchpad
    stayed dead after a lid open (hosts/main/touchpad.nix);
  - `freeze-sampler.txt` (this boot and the previous one): the top CPU and
    memory users before a freeze (modules/nixos/profiles/freeze-sampler.nix);
  - unclean shutdowns: the boots in `state.txt` and `previous-boot-end.txt`.
- Warnings that repeat: the same message more than a few times an hour on one
  host, timers that did not run (`state.txt`, and Loki for other hosts),
  services restarting in a loop.

Ignore noise that is expected and harmless (one-off network blips while the
laptop slept, known chatty warnings that repeat every day without effect).
The open incidents below are already tracked: when you see one of them again,
give the same host and signature so it is counted as a recurrence, and only report it if
there is something new.

This run never proposes a fix: set `fix.status` to `none`.
