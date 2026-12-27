#!/usr/bin/env bash
# Read-only evidence for fleet triage: Loki and Prometheus on homeserver-gcp,
# through the GET-only /obs/query/ paths nginx opens for the triage
# credential. Only validated, bounded queries: no raw curl arguments.
#
# usage: fleet-triage-query loki LOGQL [--since DUR] [--limit N]
#        fleet-triage-query loki-labels [LABEL]
#        fleet-triage-query prom PROMQL
#        fleet-triage-query prom-range PROMQL [--since DUR] [--step DUR]
#        fleet-triage-query prom-alerts | prom-rules
#   DUR is Nm, Nh or Nd, at most 7d; N at most 1000 (default 200).
#   A LOGQL priority is one of: emerg alert crit error warning notice info debug
#
# Environment: FLEET_TRIAGE_QUERY_URL, FLEET_TRIAGE_QUERY_USER,
# FLEET_TRIAGE_QUERY_PASSWORD_FILE.
set -euo pipefail

die() {
  echo "fleet-triage-query: $*" >&2
  exit 2
}
usage() { sed -n '/^# usage:/,/^# Environment/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; }

[[ -n ${FLEET_TRIAGE_QUERY_URL:-} && -r ${FLEET_TRIAGE_QUERY_PASSWORD_FILE:-/nonexistent} ]] ||
  die "no query credential here; work from the local evidence instead"

seconds() { # DUR -> seconds, at most 7 days
  local n unit
  [[ $1 =~ ^([0-9]{1,4})([mhd])$ ]] || die "bad duration '$1' (Nm, Nh or Nd)"
  n=${BASH_REMATCH[1]} unit=${BASH_REMATCH[2]}
  case $unit in
  m) n=$((n * 60)) ;;
  h) n=$((n * 3600)) ;;
  d) n=$((n * 86400)) ;;
  esac
  ((n > 0 && n <= 7 * 86400)) || die "duration '$1' is over 7 days"
  printf '%s\n' "$n"
}

checked_query() {
  [[ -n $1 && ${#1} -le 2000 ]] || die "the query must be 1 to 2000 characters"
  [[ $1 != *$'\n'* ]] || die "the query must be one line"
}

# Loki answers a selector for a value that does not exist with an empty result,
# which reads as "nothing wrong". The priority label holds journald's keywords
# (__journal_priority_keyword, observability/collectors.nix), so refuse any
# other word: `err` hid every error line until 2026-12.
checked_priorities() {
  local rest=$1 value word
  # shellcheck disable=SC2016 # literal backticks
  local matcher='[{,][[:space:]]*priority[[:space:]]*(=~|!~|!=|=)[[:space:]]*("[^"]*"|`[^`]*`)'
  while [[ $rest =~ $matcher ]]; do
    rest=${rest#*"${BASH_REMATCH[0]}"}
    value=${BASH_REMATCH[2]:1:-1}
    # The alternatives of a regex; one with other regex syntax is left to Loki.
    while IFS= read -r word; do
      [[ $word =~ ^[A-Za-z0-9]+$ ]] || continue
      case $word in
      emerg | alert | crit | error | warning | notice | info | debug) ;;
      *) die "no priority '$word' in Loki; use emerg, alert, crit, error, warning, notice, info or debug" ;;
      esac
    done < <(tr -d '()^$' <<<"$value" | tr '|' '\n')
  done
}

get() { # API path, then name=value pairs to URL-encode
  local path=$1 pair
  shift
  local args=()
  for pair in "$@"; do args+=(--data-urlencode "$pair"); done
  curl -fsS -G --max-time 60 --max-filesize 20000000 \
    --config <(printf 'user = "%s:%s"\n' "${FLEET_TRIAGE_QUERY_USER:-triage}" "$(tr -d '\n' <"$FLEET_TRIAGE_QUERY_PASSWORD_FILE")") \
    "${args[@]}" "$FLEET_TRIAGE_QUERY_URL/$path"
}

kind=${1:-}
[[ $# -gt 0 ]] && shift
since=86400 limit=200 step=300
query=
if [[ $kind == loki || $kind == prom || $kind == prom-range ]]; then
  query=${1:-}
  checked_query "$query"
  [[ $kind != loki ]] || checked_priorities "$query"
  shift
fi
while [[ $# -gt 0 ]]; do
  case $1 in
  --since) since=$(seconds "${2:-}") ;;
  --step) step=$(seconds "${2:-}") ;;
  --limit)
    if ! [[ ${2:-} =~ ^[0-9]{1,4}$ ]] || ((10#$2 < 1 || 10#$2 > 1000)); then die "--limit takes 1 to 1000"; fi
    limit=$((10#$2))
    ;;
  *) break ;;
  esac
  shift 2
done
end=$(date +%s)
start=$((end - since))

case $kind in
loki) get loki/loki/api/v1/query_range "query=$query" "start=$start" "end=$end" "limit=$limit" ;;
loki-labels)
  if [[ -n ${1:-} ]]; then
    [[ $1 =~ ^[A-Za-z0-9_]{1,64}$ ]] || die "bad label name"
    get "loki/loki/api/v1/label/$1/values" "start=$start" "end=$end"
  else
    get loki/loki/api/v1/labels "start=$start" "end=$end"
  fi
  ;;
prom) get prometheus/api/v1/query "query=$query" ;;
prom-range)
  ((since / step <= 2000)) || die "too many points: raise --step"
  get prometheus/api/v1/query_range "query=$query" "start=$start" "end=$end" "step=$step"
  ;;
prom-alerts) get prometheus/api/v1/alerts ;;
prom-rules) get prometheus/api/v1/rules ;;
*)
  usage
  exit 2
  ;;
esac
