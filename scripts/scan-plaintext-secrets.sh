#!/usr/bin/env bash
# Scan files for plaintext credentials. One implementation for both callers:
#
#   scan-plaintext-secrets.sh                 every tracked file, as it is in the
#                                             working tree (CI)
#   scan-plaintext-secrets.sh --staged PATH…  the staged copy of each PATH, with
#                                             the staged allowlist (the
#                                             no-plaintext-secrets pre-commit hook)
#
# PLAINTEXT_SECRET_PATTERN_FILE overrides the pattern file; the pre-commit hook
# sets it because its copy of this script is not next to scripts/lib/.
set -euo pipefail

# Resolve the shared pattern relative to this script before changing directory,
# so the single source of truth in scripts/lib/ stays authoritative even when
# the script runs from a different working tree (e.g. the Nix check fixtures).
script_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
pattern_file="${PLAINTEXT_SECRET_PATTERN_FILE:-$script_dir/lib/plaintext-secret-pattern.txt}"
pattern="$(<"$pattern_file")"

mode=tracked
if [[ ${1:-} == --staged ]]; then
  mode=staged
  shift
fi

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$repo_root"

allowlist_file=".plaintext-secrets-allowlist"

# Prints the content being checked: the index copy when staged, else the file.
content() {
  if [[ $mode == staged ]]; then
    git show ":$1" 2>/dev/null
  else
    # A redirect, not `cat -- "$1"`: cat reads a file named "-" as stdin.
    cat <"$1"
  fi
}

is_valid_secrets_path() {
  local path="$1"
  case "$path" in
  *.enc | *.age)
    return 0
    ;;
  *.yaml | *.yml)
    # Process substitution, not a pipe: with pipefail, grep -q exiting early
    # would SIGPIPE the writer and turn a match into a failure.
    grep -Eq '^[[:space:]]*sops:' < <(content "$path")
    return
    ;;
  *)
    return 1
    ;;
  esac
}

allowlist=()
if [[ $mode == staged ]]; then
  allowlist_text=$(git show ":$allowlist_file" 2>/dev/null || true)
elif [[ -f $allowlist_file ]]; then
  allowlist_text=$(<"$allowlist_file")
else
  allowlist_text=
fi
while IFS= read -r line; do
  [[ -z $line || $line =~ ^[[:space:]]*# ]] && continue
  allowlist+=("$line")
done <<<"$allowlist_text"

is_allowlisted() {
  local path="$1" entry
  for entry in "${allowlist[@]}"; do
    # shellcheck disable=SC2053
    if [[ $path == $entry ]]; then
      return 0
    fi
  done
  return 1
}

has_failed=0
check_path() {
  local path="$1"
  if [[ $mode == staged ]]; then
    # Deleted or unstaged paths have no index copy to scan.
    git cat-file -e ":$path" 2>/dev/null || return 0
  else
    [[ -f $path ]] || return 0
  fi

  case "$path" in
  hosts/*/secrets/*)
    if is_valid_secrets_path "$path"; then
      return 0
    fi
    echo "Invalid file under hosts/*/secrets/*: $path" >&2
    echo "Allowed file types are .enc, .age, and SOPS-managed .yaml/.yml." >&2
    has_failed=1
    return 0
    ;;
  esac

  case "$path" in
  *.enc | *.age | .sops.yaml | flake.lock | result | result-*)
    return 0
    ;;
  esac

  if is_allowlisted "$path"; then
    return 0
  fi

  # grep -c reads all of its input, so the reader never gets SIGPIPE and its
  # status means something: a file that cannot be read fails the scan rather
  # than passing it as clean.
  local status
  {
    content "$path" | grep -Eic -- "$pattern" >/dev/null
    status=("${PIPESTATUS[@]}")
  } || true
  if [[ ${status[0]} != 0 || ${status[1]} -gt 1 ]]; then
    echo "Could not scan: $path" >&2
    has_failed=1
  elif [[ ${status[1]} == 0 ]]; then
    echo "Potential plaintext secret in: $path" >&2
    if [[ $mode == staged ]]; then
      echo "Stage an entry in $allowlist_file and re-run the commit if this is intentional." >&2
    fi
    has_failed=1
  fi
}

if [[ $mode == staged ]]; then
  for path in "$@"; do
    [[ -n $path ]] && check_path "$path"
  done
else
  # NUL-separated, so names Git would quote (non-ASCII, say) are still found.
  # Listed to a file first, so a failing git ls-files fails the scan.
  file_list=$(mktemp)
  trap 'rm -f "$file_list"' EXIT
  git ls-files -z >"$file_list"
  while IFS= read -r -d '' path; do
    check_path "$path"
  done <"$file_list"
fi

exit "$has_failed"
