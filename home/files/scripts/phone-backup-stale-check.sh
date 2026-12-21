# shellcheck shell=bash
# Daily: say so when no phone backup has succeeded for 7 days, and tell an
# absent phone from a broken backup.
#
#   last-success  written by phone-backup after a backup
#   last-seen     written by phone-backup whenever KDE Connect reports the
#                 phone reachable, charging or not
#   first-seen    written here on the first run, so "never succeeded" alerts
#                 too, a week after the job was installed
#
# Seen since the last success (or ever, before the first one): the phone was
# here and the backup still did not happen, a fault worth a high-priority
# alert (which offers Investigate and triage). Not seen: the phone was away
# from the laptop, as when travelling, so a low-priority note that it is
# waiting; it backs up by itself once the phone is back.
#
# Environment: STATE_DIR, NTFY_TOKEN_FILE, NTFY_TOPIC_URL, NTFY_TAGS.
mkdir -p "$STATE_DIR"
[[ -s $STATE_DIR/first-seen ]] || date +%s >"$STATE_DIR/first-seen"

ref=$STATE_DIR/last-success
[[ -s $ref ]] || ref=$STATE_DIR/first-seen
now=$(date +%s)
age_days=$(((now - $(<"$ref")) / 86400))
((age_days >= 7)) || exit 0

seen=$STATE_DIR/last-seen
if [[ -s $seen ]] && (($(<"$seen") >= $(<"$ref"))); then
  seen_days=$(((now - $(<"$seen")) / 86400))
  title="Phone backup is stale"
  priority=high
  body="No successful phone backup for $age_days days, though KDE Connect saw the phone $seen_days days ago. Leave it charging on the tailnet, or check: journalctl --user -u phone-backup"
else
  title="Phone away: backup waiting"
  priority=low
  body="No phone backup for $age_days days; KDE Connect has not seen the phone since. Expected while the phone is away from the laptop: it backs up once both are on the tailnet and it is charging. If the phone was here, check kdeconnect-cli -l."
fi

curl -fsS --retry 3 \
  --config <(printf 'header = "Authorization: Bearer %s"\n' "$(<"$NTFY_TOKEN_FILE")") \
  -H "Title: $title" \
  -H "Priority: $priority" \
  -H "Tags: $NTFY_TAGS" \
  -d "$body" \
  "$NTFY_TOPIC_URL" >/dev/null
