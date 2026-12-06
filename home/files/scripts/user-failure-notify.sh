# shellcheck shell=bash
# Post "a user unit failed" to ntfy. Run by notify-failure@<unit>.service, which
# a job's OnFailure= starts. The unit name is $1; NOTIFY_URL, NOTIFY_TOKEN_FILE
# and NOTIFY_TAGS come from the service's environment.
#
# The message carries the unit name and the journal command only: a job's own
# output stays in its journal. The token reaches curl through a --config pipe,
# not its command line.
unit=${1:?usage: user-failure-notify UNIT}
name=${unit%.service}
host=$(uname -n)
token=$(<"$NOTIFY_TOKEN_FILE")

curl --fail --silent --show-error --max-time 10 --retry 2 --retry-delay 2 \
  --config <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
  -H "Title: $name failed on $host" \
  -H "Priority: high" \
  -H "Tags: $NOTIFY_TAGS" \
  --data-binary "[$(date '+%F %T')] $name failed. Check: journalctl --user -u $name" \
  "$NOTIFY_URL" >/dev/null
