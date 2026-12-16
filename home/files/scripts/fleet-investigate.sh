# shellcheck shell=bash disable=SC2154
# (SC2154: repo, hosts and source_hosts are set by the Nix wrapper.)
# The Investigate button on fleet alerts: offered on the desktop notification,
# and only a click on it opens a terminal running `claude` in the repo, asked
# to diagnose the alert with the host's runbook. Nothing starts on its own.
#
# usage: fleet-investigate offer SOURCE PRIORITY TITLE
#          prints the host the alert is about and succeeds if the button fits
#        fleet-investigate host SOURCE TITLE
#          prints the host any alert from a fleet source is about, resolved
#          ones included (fleet triage cancels queued alerts with them)
#        fleet-investigate prompt HOST APP TITLE MESSAGE
#        fleet-investigate open HOST APP TITLE MESSAGE
#
# The Nix wrapper sets, before this text:
#   repo          checkout the session starts in (~/nix)
#   hosts         array of host names in the registry
#   source_hosts  associative array: ntfy source -> host its alerts are about
#                 ("" for sources that never offer the button)

# An alert is about a host: the one its title names ("... on <host>"), else
# its source's.
host_of() { # $1=source $2=title
  local h
  for h in "${hosts[@]}"; do
    if [[ $2 =~ (^|[[:space:]])on[[:space:]]+$h([^[:alnum:]-]|$) ]]; then
      printf '%s\n' "$h"
      return
    fi
  done
  printf '%s\n' "${source_hosts[$1]:-}"
}

# Firing alerts and failures (high or urgent priority) get the button;
# resolved alerts, reports and job results do not.
offer() { # $1=source $2=priority $3=title
  [[ -n ${source_hosts[$1]:-} ]] || return 1
  [[ $3 == "[FIRING]"* || ${2:-3} -ge 4 ]] || return 1
  host_of "$1" "$3"
}

# Any alert from a source that is about a host, whatever its state.
host() { # $1=source $2=title
  [[ -n ${source_hosts[$1]:-} ]] || return 1
  host_of "$1" "$2"
}

prompt() { # $1=host $2=app $3=title $4=message
  local runbook=hosts/$1/CLAUDE.md
  [[ -f $repo/$runbook ]] || runbook=CLAUDE.md
  cat <<EOF
I clicked Investigate on this alert from $2:

Title: $3
Message: ${4:-(none)}

It is about the host $1. Read $runbook (its runbook) before anything else, then
find out what happened and why, using read-only checks first. Tell me what you
found and what you would do about it. Do not change, restart or deploy anything
until I say so.
EOF
}

# A transient user unit, so the terminal outlives a restart of the
# notification service that started it.
open_session() { # $1=host $2=app $3=title $4=message
  systemd-run --user --collect --quiet -- \
    kitty --directory "$repo" --title "Investigate: $3" \
    claude "$(prompt "$@")"
}

case ${1:-} in
offer)
  shift
  offer "$@"
  ;;
host)
  shift
  host "$@"
  ;;
prompt)
  shift
  prompt "$@"
  ;;
open)
  shift
  open_session "$@"
  ;;
*)
  echo "usage: fleet-investigate offer|host|prompt|open ..." >&2
  exit 2
  ;;
esac
