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

  # Weekday of a host's check, from the registry's `backup.checkDay`.
  dayFor = hostMeta: hostMeta.backup.checkDay or "Mon";
}
