#!/usr/bin/env bash
# PreToolUse guard for Bash. Companion to guard-edits.sh and the second half of
# the bypass-permissions safety net: it *asks* (one confirmation) before running
# unambiguously catastrophic, hard-to-undo operations.
#
# It keys on the *command name* of each statement, not on arbitrary text in the
# line — so a commit message, echo, or grep that merely mentions "mkfs"/"rm -rf
# /nix" does not trip it. Quoted strings are stripped before scanning for the
# same reason. Patterns are deliberately narrow: false silence beats nagging.
#
#   ask   — destructive block-device ops, LUKS format/erase, recursive rm of a
#           top-level path, a redirect into a raw disk device, or an admin
#           PR merge (`gh pr merge --admin` bypasses merge-gate and races the
#           homeserver deploy gate; only the user decides to force-merge)
#   deny  — a nix flake check, or a nix build too big to run here
#           (scripts/nix-build-size.sh), on a host that can offload to gcp-builder
#   allow — everything else falls through (exit 0, no output)
set -uo pipefail

builder_key=${GUARD_BASH_BUILDER_KEY:-/run/secrets/gcp_builder_build_key}
# Decides whether a build is small enough to run here; tests swap in a fake.
size_check=${GUARD_BASH_SIZE_CHECK:-$(dirname -- "${BASH_SOURCE[0]}")/../../scripts/nix-build-size.sh}

if [ "${1:-}" = --self-test ]; then
  script=$0 key=$(mktemp) size=$(mktemp)
  trap 'rm -f "$key" "$size"' EXIT
  # The fake calls a build small when its arguments mention "small".
  printf '%s\n' '#!/usr/bin/env bash' 'case "$*" in *small*) echo "small: fake"; exit 0 ;; esac' 'echo "large: fake"; exit 1' >"$size"
  decision() {
    local out
    out=$(jq -n --arg c "$1" '{tool_input:{command:$c}}' | GUARD_BASH_BUILDER_KEY=$key GUARD_BASH_SIZE_CHECK=$size bash "$script")
    if [ -z "$out" ]; then echo allow; else jq -r .hookSpecificOutput.permissionDecision <<<"$out"; fi
  }
  expect() { # $1=decision $2=command
    local got
    got=$(decision "$2")
    [ "$got" = "$1" ] || {
      printf 'guard-bash self-test: expected %s, got %s for: %s\n' "$1" "$got" "$2" >&2
      exit 1
    }
  }
  expect deny 'nix build .#checks.x86_64-linux.foo --no-link'
  expect deny 'cd /x && nix flake check'
  expect allow 'nix build .#foo --dry-run'
  expect allow 'nix build --help'
  expect allow 'nix build .#small --no-link'
  expect allow 'cd /tmp && nix build .#small'
  expect deny 'nix flake check .#small'
  # A quoted argument is dropped before scanning, so its size can't be checked.
  expect deny "nix build '.#small'"
  # Quotes in another statement leave this build's arguments intact.
  expect allow "S=\$(nix eval --raw .#small); nix build --no-link .#small 2>&1 | tail -3; grep -n 'a\\|b' x"
  expect deny "nix build --no-link .#big; grep -n 'small' x"
  expect allow 'LOCAL_BUILD=1 nix build .#foo'
  expect allow 'bash scripts/on-builder.sh nix build .#foo'
  expect allow 'nix eval .#foo'
  # Commit messages that mention a build on their own line (multi-line quotes
  # and heredoc bodies) are text, not commands.
  expect allow $'git commit -m "Fix it\n\nnix build .#foo passes now"'
  expect allow $'git commit -F - <<\'EOF\'\nFix it\n\nnix build .#foo passes now\nEOF'
  expect deny $'cat <<EOF >x\nbody\nEOF\nnix build .#foo'
  expect ask 'gh pr merge 12 --admin'
  reason=$(jq -n '{tool_input:{command:"nix build .#checks.x86_64-linux.foo"}}' |
    GUARD_BASH_BUILDER_KEY=$key GUARD_BASH_SIZE_CHECK=$size bash "$script" | jq -r .hookSpecificOutput.permissionDecisionReason)
  case "$reason" in
  *"bash scripts/on-builder.sh nix build .#checks.x86_64-linux.foo"*) ;;
  *)
    echo "guard-bash self-test: deny reason lacks the on-builder command: $reason" >&2
    exit 1
    ;;
  esac
  echo "guard-bash self-test passed"
  exit 0
fi

input=$(cat)

if command -v jq >/dev/null 2>&1; then
  cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty')
else
  cmd=$(printf '%s' "$input" | sed -n 's/.*"command"[[:space:]]*:[[:space:]]*"\(.*\)".*/\1/p')
fi

[ -z "${cmd:-}" ] && exit 0

emit() { # $1=permissionDecision  $2=reason
  local reason
  reason=$(printf '%s' "$2" | sed 's/\\/\\\\/g; s/"/\\"/g')
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"%s","permissionDecisionReason":"%s"}}\n' "$1" "$reason"
  exit 0
}

matches() { printf '%s' "$1" | grep -Eq "$2"; }

# Drop heredoc bodies and replace quoted spans (including multi-line ones,
# hence sed -z) with a marker, so words inside commit messages and strings
# can't be mistaken for a command, and a statement can tell whether it lost a
# quoted argument. Handles simple, non-escaped quoting — enough for this purpose.
mark=__guard_quoted__
dequoted=$(printf '%s\n' "$cmd" | awk '
  delim != "" { line = $0; sub(/^\t+/, "", line); if (line == delim) delim = ""; next }
  { print }
  match($0, /<<-?[[:space:]]*["\047]?[A-Za-z_][A-Za-z0-9_]*/) && substr($0, RSTART, 3) != "<<<" {
    delim = substr($0, RSTART, RLENGTH); sub(/^<<-?[[:space:]]*["\047]?/, "", delim)
  }' | sed -Ez "s/\"[^\"]*\"/$mark/g; s/'[^']*'/$mark/g")

# A redirect into a raw disk device, anywhere in the (de-quoted) command.
if matches "$dequoted" '>[[:space:]]*/dev/(sd|nvme|vd|mmcblk|disk)'; then
  emit ask "This redirects output into a raw disk device (/dev/...), which overwrites it. Confirm the target."
fi

# Inspect each statement's leading command name.
statements=$(printf '%s' "$dequoted" | sed -E 's/(\|\||&&|[;|&\n])/\n/g')
# Where a build runs: the last `cd` before it in the same command.
dir=$PWD
while IFS= read -r stmt; do
  # Quotes elsewhere in the command don't stop this statement's build being sized.
  quoted=""
  [[ $stmt == *"$mark"* ]] && quoted=1 stmt=${stmt//"$mark"/}
  read -ra words <<<"$stmt"
  i=0 name=""
  while [ "$i" -lt "${#words[@]}" ]; do
    name="${words[$i]}"
    case "$name" in
    sudo | doas | env | command | nice | ionice | nohup | time) ;;
    *=*) ;;
    *)
      break
      ;;
    esac
    i=$((i + 1))
    name=""
  done
  [ -z "$name" ] && continue
  base=$(basename -- "$name")

  if [ "$base" = cd ] && [ -n "${words[i + 1]:-}" ]; then
    case "${words[i + 1]}" in
    "~"*) dir=$HOME${words[i + 1]#"~"} ;;
    /*) dir=${words[i + 1]} ;;
    *) dir=$dir/${words[i + 1]} ;;
    esac
  fi

  # Heavy Nix work belongs on gcp-builder. A dry run, help, an explicitly
  # offloaded build, or a build the size check calls small runs here, and
  # LOCAL_BUILD=1 deliberately overrides this.
  if [ "$base" = nix ] && matches "$stmt" '(^|[[:space:]])nix[[:space:]]+(build|flake[[:space:]]+check)([[:space:]]|$)' &&
    ! matches "$stmt" '(--dry-run|--no-build|--help|--max-jobs[[:space:]]+0|-j[[:space:]]*0)([[:space:]]|$)' &&
    ! matches "$cmd" '(^|[[:space:];&|])LOCAL_BUILD=1[[:space:]]' &&
    [ -e "$builder_key" ]; then
    size=""
    # Only a plain build with every argument intact can be sized.
    if [ "${words[i + 1]:-}" = build ] && [ -z "$quoted" ]; then
      args=()
      for word in "${words[@]:i+2}"; do
        case "$word" in
        [0-9]*\>* | \>* | \<*) break ;;
        *) args+=("$word") ;;
        esac
      done
      if size=$(cd "$dir" 2>/dev/null && NIX_BUILD_SIZE_TIMEOUT=30 bash "$size_check" "${args[@]}"); then
        continue
      fi
    fi
    emit deny "Nothing in this command ran, including any edits before the build: rerun those in their own call first. Run heavy Nix work on gcp-builder: use scripts/validate.sh, or run: bash scripts/on-builder.sh ${words[*]:i}${quoted:+ (re-add any quoted arguments)}.${size:+ Size check: $size.} Small builds (scripts/nix-build-size.sh) run here by themselves. nix eval, path-info and --dry-run are not blocked. Prefix with LOCAL_BUILD=1 only if the builder is unavailable (for example no CPU quota free)."
  fi

  case "$base" in
  mkfs | mkfs.* | wipefs | blkdiscard | sgdisk | sfdisk)
    emit ask "'$base' is a destructive block-device / filesystem operation. Double-check the target device before proceeding."
    ;;
  parted | fdisk)
    matches "$stmt" '/dev/' && emit ask "'$base' on a /dev/ target can repartition a disk. Confirm the device."
    ;;
  dd)
    matches "$stmt" 'of=/dev/' && emit ask "dd writing to a raw device (of=/dev/...) overwrites it. Confirm the target device."
    ;;
  shred)
    matches "$stmt" '/dev/' && emit ask "shred against a /dev/ target destroys the device contents. Confirm the target."
    ;;
  cryptsetup)
    matches "$stmt" 'luksFormat|luksErase|luksRemoveKey|luksKillSlot|(^|[[:space:]])erase' &&
      emit ask "This cryptsetup command destroys LUKS data or key slots and is not reversible. Confirm the device and slot."
    ;;
  gh)
    matches "$stmt" '(^|[[:space:]])pr[[:space:]]+merge([[:space:]]|$)' &&
      matches "$stmt" '(^|[[:space:]])--admin([[:space:]=]|$)' &&
      emit ask "'gh pr merge --admin' bypasses branch protection and merge-gate. Only admin-merge when the user explicitly asked for it; otherwise merge normally or use --auto."
    ;;
  rm)
    if matches "$stmt" '(-[[:alnum:]]*[rR]|--recursive)' &&
      matches "$stmt" '(^|[[:space:]])/(nix|persist|home|boot)?(/?\*?)?([[:space:]]|$)'; then
      emit ask "This looks like a recursive rm targeting a top-level path (/, /nix, /persist, /home, or /boot). Confirm the target is what you intend."
    fi
    ;;
  esac
done <<<"$statements"

exit 0
