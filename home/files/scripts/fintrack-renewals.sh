# shellcheck shell=bash
# Post the subscriptions renewing in the next 3 days to ntfy, at most once a
# day. Run in ~/finance-tracking by fintrack-renewals.service, which sets
# NOTIFY_URL, NOTIFY_TOKEN_FILE and NOTIFY_TAGS. --redact keeps names and
# amounts off the server.
stamp=${XDG_STATE_HOME:-$HOME/.local/state}/fintrack-renewals/last-sent
today=$(date +%F)
[[ ! -e $stamp || $(<"$stamp") != "$today" ]] || exit 0

due=$(uv run --frozen fintrack subscriptions --due 3 --redact)
[[ -n $due ]] || exit 0

token=$(<"$NOTIFY_TOKEN_FILE")
curl --fail --silent --show-error --max-time 10 --retry 2 --retry-delay 2 \
  --config <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
  -H "Title: Subscriptions renewing within 3 days" \
  -H "Priority: low" \
  -H "Tags: $NOTIFY_TAGS" \
  --data-binary "$due" \
  "$NOTIFY_URL" >/dev/null

mkdir -p "$(dirname "$stamp")"
printf '%s\n' "$today" >"$stamp"
