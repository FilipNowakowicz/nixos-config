# shellcheck shell=bash
# nixos-auto-update: keep this host on the newest commit of its branch.
# default.nix prepends the settings (STATE_DIR, REPOSITORY, ...) and the
# health_check function; docs are in that file and in hosts/main/CLAUDE.md.

mirror=$STATE_DIR/mirror.git
# The mirror is root's; `status` runs as any user, and git refuses a repository
# another user owns unless it is listed as safe.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0=$mirror
# What this tool last made live, what it staged for the next boot (path and
# time), every system it made live, a waiver for one running system, an
# explicit hold, and the commit -> system builds it has done.
live_file=$STATE_DIR/live
staged_file=$STATE_DIR/staged
history_file=$STATE_DIR/history
released_file=$STATE_DIR/released
hold_file=$STATE_DIR/hold
built_file=$STATE_DIR/built
failed_file=$STATE_DIR/failed
notified_file=$STATE_DIR/notified
# A hold that lasts is posted again this often, or it is forgotten.
remind_held_after=$((3 * 86400))
# The newest message ntfy could not take: priority, title, then the text.
unsent_file=$STATE_DIR/unsent
# Fetches that failed in a row, or "told" once that has been posted.
fetch_failures_file=$STATE_DIR/fetch-failures
# Post after this many: about six hours of the default timer with the computer
# on. Counted, not timed, so that a night asleep does not add to it.
fetch_failures_before_notice=24
# A failed build is retried after this long, or at once for a newer commit.
retry_failed_after=$((6 * 3600))
# On battery, an update with more builds than this waits for AC power.
battery_max_builds=20

# To stderr: build() runs in a command substitution, which would swallow what
# it logs on stdout, a failed build included.
log() { printf '%s\n' "$*" >&2; }

read_file() { [[ -r $1 ]] && printf '%s' "$(<"$1")"; }

# post PRIORITY TITLE MESSAGE: status 1 when ntfy could not take it.
post() {
  local token
  [[ -n $NTFY_URL ]] || return 0
  if ! token=$(read_file "${CREDENTIALS_DIRECTORY:-/nonexistent}/ntfy_token"); then
    log "no ntfy token; not posted"
    return 0
  fi
  curl --fail --silent --show-error --max-time 10 --retry 2 --retry-delay 2 \
    --config <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
    -H "Title: $2" -H "Priority: $1" -H "Tags: $NTFY_TAGS" \
    --data-binary "$3" "$NTFY_URL" >/dev/null
}

# notify KEY PRIORITY TITLE MESSAGE. A non-empty KEY is posted once: the same
# key again (held for the same reason, the same system staged) stays quiet
# until another message replaces it, except that a hold is posted again every
# few days. Every message also goes to the journal.
# One that cannot be posted is kept for the next run (post_unsent): most
# callers do not come back to the same message.
notify() {
  local key=$1 priority=$2 title=$3 message=$4
  log "$title: $message"
  if [[ -n $key && $(read_file "$notified_file") == "$key" ]] &&
    ! { [[ $key == held:* ]] && (($(date +%s) - $(stat -c %Y "$notified_file") >= remind_held_after)); }; then
    return 0
  fi
  if post "$priority" "$title" "$message"; then
    rm -f "$unsent_file"
  else
    log "could not post to ntfy; trying again next run"
    printf '%s\n' "$priority" "$title" "$message" >"$unsent_file"
  fi
  printf '%s\n' "$key" >"$notified_file"
}

post_unsent() {
  local priority title message
  [[ -s $unsent_file ]] || return 0
  {
    read -r priority
    read -r title
    message=$(cat)
  } <"$unsent_file"
  if post "$priority" "$title" "$message"; then
    rm -f "$unsent_file"
  else
    log "could not post to ntfy; trying again next run"
  fi
}

short() { printf '%s' "${1:0:7}"; }
subject() { git -C "$mirror" log -1 --format=%s "$1" 2>/dev/null || true; }

fetch() {
  if [[ ! -d $mirror ]]; then
    git init --quiet --bare "$mirror"
    git -C "$mirror" symbolic-ref HEAD "refs/heads/$BRANCH"
  fi
  # Pull request heads stay on GitHub after their branch is deleted; they
  # tell when a branch commit someone switched to has been squash-merged.
  git -C "$mirror" fetch --quiet --no-tags --prune "$REPOSITORY" \
    "+refs/heads/$BRANCH:refs/heads/$BRANCH" "+refs/pull/*/head:refs/pull/*/head"
}

# A fetch that keeps failing means no updates at all: say so, once until one
# works. Not through notify: when ntfy cannot be reached either, the computer is
# offline, which is no news, and is asked again next run.
fetch_failed() {
  local failures
  log "could not fetch $REPOSITORY; trying again next run"
  failures=$(read_file "$fetch_failures_file") || failures=0
  [[ $failures != told ]] || return 0
  failures=$((failures + 1))
  if ((failures >= fetch_failures_before_notice)) &&
    post high "$HOST gets no updates" \
      "The last $failures checks could not fetch $REPOSITORY. See journalctl -u nixos-auto-update. Said once until a fetch works."; then
    failures=told
  fi
  printf '%s\n' "$failures" >"$fetch_failures_file"
}

# The full commit for a revision string, if the mirror has it.
resolve() {
  [[ $1 =~ ^[0-9a-f]{7,40}$ ]] &&
    git -C "$mirror" rev-parse --quiet --verify "$1^{commit}" 2>/dev/null
}

# Is the commit in the branch: an ancestor of it, or in a pull request the
# branch has squash-merged (the merge commit's subject ends in "(#N)")?
contained() {
  local commit=$1 ref merged
  git -C "$mirror" merge-base --is-ancestor "$commit" "refs/heads/$BRANCH" && return 0
  merged=$(git -C "$mirror" log --format=%s "refs/heads/$BRANCH" | grep -oE '\(#[0-9]+\)$' | tr -d '(#)' || true)
  while read -r ref; do
    ref=${ref#refs/pull/}
    grep -qx "${ref%/head}" <<<"$merged" && return 0
  done < <(git -C "$mirror" for-each-ref --contains "$commit" --format='%(refname)' 'refs/pull/*/head')
  return 1
}

revision_of() { "$1/sw/bin/nixos-version" --configuration-revision 2>/dev/null || true; }

# When this boot started, in epoch seconds. Not `uptime --since`: coreutils
# ships an `uptime` without it, and it comes first on PATH.
boot_time() {
  local up
  read -r up _ </proc/uptime
  echo $(($(date +%s) - ${up%.*}))
}

# Was the running system installed by a switch made after the update was staged
# ($1: when)? Then that switch replaced the update, which was never meant to
# boot. Not after a fallback or a pick in the boot menu, which leave the system
# profile alone, nor after switching back to a system this tool had live.
replaced_staged() {
  local staged_at=$1 current=$2 profiles=/nix/var/nix/profiles
  [[ $(readlink -f "$profiles/system") == "$current" ]] &&
    # The profile's own link, system-N-link, is as old as that generation.
    (($(stat -c %Y "$profiles/$(readlink "$profiles/system")") > staged_at)) &&
    [[ $current != "$(read_file "$live_file")" ]] &&
    ! grep -qsxF "$current" "$history_file"
}

# Prints why updates are held, or nothing (status 1) when they may go ahead.
held() {
  local current rev commit staged staged_at booted
  if [[ -s $hold_file ]]; then
    printf '%s' "$(<"$hold_file")"
    return 0
  fi
  current=$(readlink -f /run/current-system)
  booted=$(readlink -f /run/booted-system)
  read -r staged staged_at < <(read_file "$staged_file" && echo) || true
  if [[ -n ${staged:-} && $current != "$staged" && $booted != "$staged" ]] &&
    ((staged_at < $(boot_time))) && ! replaced_staged "$staged_at" "$current"; then
    printf 'the update staged for boot (%s) did not boot: an older generation was chosen' \
      "$(revision_of "$staged")"
    return 0
  fi
  [[ $current == "$(read_file "$live_file")" || $current == "$(read_file "$released_file")" ]] && return 1
  [[ -n ${staged:-} && $current == "$staged" ]] && return 1
  if [[ -r $history_file ]] && grep -qxF "$current" "$history_file"; then
    printf 'an earlier generation was switched to by hand'
    return 0
  fi
  rev=$(revision_of "$current")
  case $rev in
  '') printf 'the running system has no recorded commit' ;;
  *-dirty) printf 'the running system was built from uncommitted changes (%s)' "$rev" ;;
  *)
    if ! commit=$(resolve "$rev"); then
      printf 'the running system is commit %s, which is not on GitHub' "$rev"
    elif contained "$commit"; then
      return 1
    else
      printf 'the running system is commit %s, which %s does not contain yet' "$rev" "$BRANCH"
    fi
    ;;
  esac
  return 0
}

builder_up() {
  local uri key
  read -r uri _ key _ <<<"$REMOTE_BUILDERS"
  timeout 20 nix store info --store "$uri?ssh-key=$key" >/dev/null 2>&1
}

# Prints the built system for a commit of the branch.
build() {
  local commit=$1 ref toplevel line failed_at size args=(--max-jobs 4 --cores 4)
  while read -r line; do
    toplevel=${line#* }
    [[ ${line%% *} == "$commit" && -e $toplevel ]] && {
      printf '%s' "$toplevel"
      return 0
    }
  done < <(read_file "$built_file" && echo)
  read -r line failed_at < <(read_file "$failed_file" && echo) || true
  if [[ ${line:-} == "$commit" ]] && (($(date +%s) - failed_at < retry_failed_after)); then
    log "$(short "$commit") failed to build recently; not retrying yet"
    return 1
  fi

  ref="git+file://$mirror?ref=refs/heads/$BRANCH&rev=$commit"
  if [[ -n $BUILD_COMMAND ]]; then
    toplevel=$("$BUILD_COMMAND" "$mirror" "$commit" 2>"$STATE_DIR/build.log")
  else
    # Sent to the builder, every small file of the system is built there and
    # copied back, which is slower than building here. So only something with a
    # single very big build (a browser, say) goes there.
    size=$("$BUILD_SIZE" "$ref#$ATTRIBUTE" 2>&1) || true
    if [[ $size =~ ^small:\ ([0-9]+)\ of ]] && ((BASH_REMATCH[1] > battery_max_builds)) && ! on_ac; then
      log "$(short "$commit") has ${BASH_REMATCH[1]} builds; waiting for AC power"
      return 1
    fi
    if [[ -n $REMOTE_BUILDERS && $size == large* ]]; then
      if builder_up; then
        args=(--max-jobs 0 --builders "$REMOTE_BUILDERS")
      else
        notify "large:$commit" default "Update for $HOST needs the builder" \
          "$(short "$commit") ($(subject "$commit")) is a large build (${size#large: }). Start gcp-builder (bash scripts/on-builder.sh true) and the next run builds it there, or switch by hand."
        return 1
      fi
    fi
    toplevel=$(nix build --out-link "$STATE_DIR/target" --print-out-paths "${args[@]}" \
      "$ref#$ATTRIBUTE" 2>"$STATE_DIR/build.log")
  fi || {
    printf '%s %s\n' "$commit" "$(date +%s)" >"$failed_file"
    notify "build-failed:$commit" high "Update for $HOST failed to build" \
      "$(short "$commit") ($(subject "$commit")): $(tail -n 5 "$STATE_DIR/build.log")"
    return 1
  }
  {
    tail -n 19 "$built_file" 2>/dev/null || true
    printf '%s %s\n' "$commit" "$toplevel"
  } >"$built_file.new"
  mv "$built_file.new" "$built_file"
  printf '%s' "$toplevel"
}

on_ac() {
  local supply battery=false
  for supply in "$POWER_DIR"/*; do
    [[ -r $supply/type ]] || continue
    case $(<"$supply/type") in
    Battery) battery=true ;;
    Mains | USB*) [[ -r $supply/online && $(<"$supply/online") == 1 ]] && return 0 ;;
    esac
  done
  ! $battery
}

# Prints why the user counts as away; status 1 when they may be at the keys.
away() {
  local session active=false line state t
  while read -r session; do
    [[ $(loginctl show-session "$session" -p Active --value) == yes ]] || continue
    active=true
    if [[ $(loginctl show-session "$session" -p LockedHint --value) == yes ]]; then
      printf 'the screen is locked'
      return 0
    fi
    if [[ $(loginctl show-session "$session" -p IdleHint --value) == yes ]]; then
      printf 'the session is idle'
      return 0
    fi
  done < <(loginctl list-sessions --json=short |
    jq -r --arg user "$USER_NAME" '.[] | select(.user == $user and .class == "user") | .session')
  if ! $active; then
    printf 'no one is logged in'
    return 0
  fi
  # logind's hints stay unset under Hyprland; the activity log sees input.
  # The last presence line decides. None in the recent log means present.
  [[ -n $ACTIVITY_DIR ]] || return 1
  line=$(find "$ACTIVITY_DIR" -maxdepth 1 -name 'events-*.jsonl' 2>/dev/null | sort | tail -n 1)
  [[ -n $line ]] || return 1
  line=$(tail -n 5000 "$line" | jq -cR 'fromjson? | select(.kind == "presence" and
    (.state | IN("idle", "active", "locked", "unlocked", "suspend", "resume")))' | tail -n 1)
  [[ -n $line ]] || return 1
  state=$(jq -r .state <<<"$line")
  t=$(jq -r '.t | floor' <<<"$line")
  if [[ $state =~ ^(idle|locked)$ ]] && (($(date +%s) - t >= IDLE_MINUTES * 60)); then
    printf 'no input since %s' "$(date -d "@$t" '+%H:%M')"
    return 0
  fi
  return 1
}

failed_units() {
  systemctl list-units --state=failed --plain --no-legend --full | awk '{ print $1 }' | sort
}

user_unit_active() {
  systemctl --user --machine "$USER_NAME@" is-active --quiet "$1" 2>/dev/null
}

# retry N COMMAND...: true when COMMAND succeeds within N tries, 10 s apart.
retry() {
  local tries=$1
  shift
  until "$@"; do
    ((--tries > 0)) || return 1
    sleep 10
  done
}

# Switch live, check health, and switch back when anything regressed.
switch_live() {
  local current=$1 toplevel=$2 commit=$3 check unit rc=0 problems=() passing=() sessions=()
  local before after new message
  before=$(failed_units)
  for check in "${HEALTH_CHECKS[@]}"; do
    health_check "$check" && passing+=("$check")
  done
  for unit in "${USER_UNITS[@]}"; do
    user_unit_active "$unit" && sessions+=("$unit")
  done

  log "switching to $toplevel"
  nixos-activate --expect-current "$current" "$toplevel" switch || rc=$?
  if ((rc == 75)); then
    log "the running system changed while deciding; trying again next run"
    return 0
  fi
  ((rc == 0)) || problems+=("switch-to-configuration exited with status $rc")
  sleep "$SETTLE_SECONDS"

  after=$(failed_units)
  new=$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep -v '^$' | paste -sd, - || true)
  [[ -z $new ]] || problems+=("units failed: $new")
  for check in "${passing[@]}"; do
    retry 6 health_check "$check" || problems+=("$check check failed")
  done
  for unit in "${sessions[@]}"; do
    retry 6 user_unit_active "$unit" || problems+=("$USER_NAME's $unit stopped")
  done

  if ((${#problems[@]} > 0)); then
    message="$(short "$commit") ($(subject "$commit")) failed its health check: $(printf '%s; ' "${problems[@]}")"
    message=${message%; }
    printf 'switched back after %s\n' "$message" >"$hold_file"
    rc=0
    nixos-activate "$current" switch || rc=$?
    printf '%s\n' "$current" >"$live_file"
    if ((rc == 0)); then
      message+=". Switched back to the previous generation."
    else
      message+=". Switching back exited with status $rc: check the system."
    fi
    notify "" high "Update on $HOST rolled back" \
      "$message Updates are held; resume with: sudo nixos-auto-update release"
    return 0
  fi

  printf '%s\n' "$toplevel" >"$live_file"
  {
    tail -n 49 "$history_file" 2>/dev/null || true
    printf '%s\n' "$toplevel"
  } >"$history_file.new"
  mv "$history_file.new" "$history_file"
  rm -f "$staged_file"
  message="$(short "$commit"): $(subject "$commit")"
  if [[ $(readlink -f "$toplevel/kernel") != "$(readlink -f /run/booted-system/kernel)" ||
    $(readlink -f "$toplevel/kernel-modules") != "$(readlink -f /run/booted-system/kernel-modules)" ]]; then
    message+=". It has a new kernel: reboot to use it."
  fi
  notify "" default "$HOST updated" "$message"
}

run() {
  local commit current toplevel reason inhibitor mode=switch
  exec 8>"$STATE_DIR/lock"
  flock --nonblock 8 || {
    log "another run is in progress"
    return 0
  }
  if ! fetch; then
    fetch_failed
    return 0
  fi
  rm -f "$fetch_failures_file"
  post_unsent
  commit=$(git -C "$mirror" rev-parse "refs/heads/$BRANCH")
  current=$(readlink -f /run/current-system)

  if reason=$(held); then
    notify "held:$reason" default "Updates on $HOST are held" \
      "Not updating to $(short "$commit"): $reason. Resume with: sudo nixos-auto-update release"
    return 0
  fi
  toplevel=$(build "$commit") || return 0

  if [[ $toplevel == "$current" ]]; then
    printf '%s\n' "$current" >"$live_file"
    rm -f "$staged_file"
    log "up to date at $(short "$commit")"
    return 0
  fi

  if ! on_ac; then
    mode=boot reason="running on battery"
  elif ! reason=$(away); then
    mode=boot reason="the computer is in use"
  elif ! "$toplevel/bin/switch-to-configuration" check >"$STATE_DIR/check.log" 2>&1; then
    mode=boot reason="it changes components that only a reboot can replace"
  fi

  if [[ $mode == switch ]]; then
    log "switching live: $reason"
    # An idle laptop suspends on its own; not halfway through a switch or
    # before a bad one is switched back.
    systemd-inhibit --what=sleep:shutdown --who=nixos-auto-update --mode=block \
      --why="Switching to an update and checking it" sleep infinity &
    inhibitor=$!
    switch_live "$current" "$toplevel" "$commit"
    kill "$inhibitor" 2>/dev/null || true
    return 0
  fi

  if [[ $(read_file "$staged_file") == "$toplevel "* &&
    $(readlink -f /nix/var/nix/profiles/system) == "$toplevel" ]]; then
    log "$(short "$commit") is already staged for the next boot ($reason)"
    return 0
  fi
  if nixos-activate --expect-current "$current" "$toplevel" boot; then
    printf '%s %s\n' "$toplevel" "$(date +%s)" >"$staged_file"
    notify "staged:$toplevel" default "Update for $HOST staged for the next boot" \
      "$(short "$commit"): $(subject "$commit"). Not switched live: $reason. It switches live once idle on AC, or at the next boot."
  else
    notify "stage-failed:$toplevel" high "Update for $HOST could not be staged" \
      "Staging $(short "$commit") for boot failed; see journalctl -u nixos-auto-update"
  fi
}

status() {
  local commit current
  current=$(readlink -f /run/current-system)
  printf 'running:  %s (%s)\n' "$current" "$(revision_of "$current")"
  if commit=$(git -C "$mirror" rev-parse --quiet --verify "refs/heads/$BRANCH" 2>/dev/null); then
    printf '%-9s %s %s\n' "$BRANCH:" "$(short "$commit")" "$(subject "$commit")"
  else
    printf '%-9s not fetched yet\n' "$BRANCH:"
  fi
  [[ -s $staged_file ]] && printf 'staged:   %s\n' "$(cut -d' ' -f1 "$staged_file")"
  if [[ -d $mirror ]] && reason=$(held); then
    printf 'held:     %s\n' "$reason"
  else
    printf 'held:     no\n'
  fi
  printf 'last run: %s\n' "$(systemctl show nixos-auto-update.service -p ExecMainExitTimestamp --value)"
}

need_root() {
  ((EUID == 0)) || {
    echo "nixos-auto-update $1: run it with sudo" >&2
    exit 1
  }
}

case ${1:-} in
run) run ;;
status) status ;;
contains)
  # Would the branch, as last fetched, end a hold on this commit?
  commit=$(resolve "${2:-}") || {
    echo "nixos-auto-update: no commit ${2:-} in the mirror" >&2
    exit 2
  }
  if contained "$commit"; then echo yes; else
    echo no
    exit 1
  fi
  ;;
hold)
  need_root hold
  shift
  printf 'held by hand%s\n' "${*:+: $*}" >"$hold_file"
  echo "Updates held. Resume with: sudo nixos-auto-update release"
  ;;
release)
  need_root release
  rm -f "$hold_file" "$failed_file" "$notified_file" "$staged_file"
  readlink -f /run/current-system >"$released_file"
  systemctl start --no-block nixos-auto-update.service
  echo "Updates resumed; a run has started (journalctl -fu nixos-auto-update)."
  ;;
*)
  echo "usage: nixos-auto-update run|status|hold [REASON]|release|contains COMMIT" >&2
  exit 2
  ;;
esac
