# The weekly `restic check` of every backed-up host (profiles/backup.nix).
#
# All hosts share one B2 account, whose daily download cap is 1 GB and resets at
# 00:00 UTC. Once it is used up, every B2 read fails with 403 for the rest of
# the day, backups and restore canaries included (2026-11-30: two 1 GiB checks
# on the same Monday). So each check reads a sample well under the cap, and
# hosts check on different days, which leaves room for a missed run that
# catches up on another host's day.
{
  readDataSubset = "300M";

  # How long backup and check wait for the other's repository lock. restic's
  # default is 0s: on 2026-12-03 main resumed from a 22 h suspend, both
  # Persistent timers caught up in the same second, the check took its
  # exclusive lock 1 s first, and the backup failed at once. The check unit is
  # also ordered after the backup, so this only has to cover a run that is
  # already in progress (a 300M check takes about a minute).
  retryLock = "30m";

  # Weekday of a host's check, from the registry's `backup.checkDay`.
  dayFor = hostMeta: hostMeta.backup.checkDay or "Mon";
}
