# shellcheck shell=bash
# Global PreToolUse guard for Claude Code and Codex, in every repository
# (home/agents/guards.nix merges it into ~/.claude/settings.json and
# ~/.codex/hooks.json). Repo hooks still run beside it.
#
#   deny  reading a secret file: .env files (not .env.example and the like), the
#         sops age key, SSH private keys, *.pem/*.key/*.p12, CLI credential
#         stores, /run/secrets. Claude's Read and Grep tools, and shell reads
#         (cat, grep, head, sed, jq, ...) by either agent. Using a key (ssh -i,
#         sops, age -i) is not reading it and passes.
#   deny  a commit, PR or issue text with agent attribution: a Co-Authored-By
#         naming an agent or its vendor, Claude-Session:, "Generated with",
#         or a claude.ai/code/session link. History stays single-author.
#   deny  a git command with an unbraced $var:path or $var:refs/... whose first
#         letter zsh reads as a modifier ($sha:refs/x becomes <sha>efs/x). The
#         agents' shell is zsh; "${var}:path" means the same in bash and zsh.
#   allow everything else (no output).
#
# Narrow on purpose: false silence beats nagging. It keys on the command name
# of each statement, so a commit message that merely mentions .env passes.
#
# usage: agent-guard < hook-input.json | agent-guard --self-test
# Nix runs it with errexit (writeShellApplication), so a test that fails must
# never be a statement's last word: every check is an if, and guard() and the
# script end in an explicit success.
set -euo pipefail

emit() { # $1=reason
  jq -cn --arg r "$1" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
  exit 0
}

# Is this path a secret? Matches on the path as written; ~ and $HOME count.
is_secret() {
  local p=${1%/} base
  p=${p/#\~/$HOME}
  p=${p/#\$HOME/$HOME}
  p=${p/#\$\{HOME\}/$HOME}
  base=${p##*/}
  case $base in
  .env.example | .env.sample | .env.template | .env.dist | .env.defaults | *.example | *.sample) return 1 ;;
  .env | .env.* | *.env) return 0 ;;
  *.pem | *.key | *.p12 | *.pfx | *.jks | *.keystore) return 0 ;;
  id_rsa | id_ecdsa | id_ed25519 | id_dsa | id_ecdsa_sk | id_ed25519_sk) return 0 ;;
  .netrc | .git-credentials | .pgpass) return 0 ;;
  esac
  case $p in
  */.config/sops/age/keys.txt | */.ssh/id_* | /etc/ssh/ssh_host_*_key) [[ $p != *.pub ]] && return 0 ;;
  */.aws/credentials | */.config/gh/hosts.yml | */.claude/.credentials.json | */.codex/auth.json) return 0 ;;
  */.config/gcloud/credentials.db | */.config/gcloud/application_default_credentials.json | */.config/gcloud/legacy_credentials/*) return 0 ;;
  /run/secrets/* | /run/user/*/secrets/*) return 0 ;;
  esac
  return 1
}

secret_reason() {
  emit "$1 holds secrets, so agents do not read it. Ask the user for the one value you need, read a template (.env.example) instead, or use the secret without printing it (sops exec-env, ssh -i, a path passed to the program)."
}

# Commands whose arguments are files they print or search.
readers=" cat tac less more head tail bat batcat nl od xxd hexdump strings base64 base32 grep egrep fgrep rg ag ack awk gawk sed jq yq dotenv source . diff cut sort uniq paste column fold vim vi nvim nano view emacs code "

attribution='(co-authored-by:.*(claude|anthropic|codex|openai|chatgpt|gpt-|gemini|copilot|cursor))|claude-session:|generated with \[?(claude|codex)|claude\.ai/code/session_'

check_attribution() { # $1=text
  grep -qiE "$attribution" <<<"$1" || return 0
  emit "This commit, PR or issue text carries agent attribution (Co-Authored-By an agent, Claude-Session, \"Generated with\", or a claude.ai/code/session link). The user's rule is single-author history: remove those lines and run it again."
}

# The letters are those zsh applies as modifiers after `$name:`; others, such as
# the d of $rev:docs, are left alone and pass. Single-quoted text never expands,
# and only git is checked: elsewhere ($f:A in LaTeX) the text is rarely a mistake.
zsh_modifier='\$[A-Za-z_][A-Za-z0-9_]*:[aAcefhlPqQrstuw]'

check_zsh_modifier() { # $1=command
  local text hit name
  # Join continued lines, then drop single-quoted strings.
  text=$(sed -E -e ':a' -e '/\\$/{N;s/\\\n/ /;ta' -e '}' <<<"$1" | sed -E "s/'[^']*'//g")
  hit=$(grep -oE "(^|[;&|(\`[:space:]])git[[:space:]]([^;&|]*[^\\;&|])?$zsh_modifier" <<<"$text" | head -n 1) || true
  if [[ -z $hit ]]; then return 0; fi
  name=${hit##*\$}
  name=${name%%:*}
  emit "zsh reads the letter after \$$name: as a modifier and changes the value (\$sha:refs/x becomes <sha>efs/x), so git would get a wrong ref or path. Brace the variable: \"\${$name}:...\"."
}

check_bash() { # $1=command
  local cmd=$1 stmt word base i words file
  # Attribution: the whole text, heredoc bodies included, plus any message file.
  if grep -qE '(^|[;&|[:space:]])(git([[:space:]]+-[cC][[:space:]]+[^[:space:]]+)*[[:space:]]+commit|gh[[:space:]]+(pr|issue)[[:space:]]+(create|edit|comment|merge))' <<<"$cmd"; then
    check_attribution "$cmd"
    while IFS= read -r file; do
      if [[ -n $file && $file != - && -r $file ]]; then check_attribution "$(head -c 200000 "$file")"; fi
    done < <(grep -oE '(-F|--file|--body-file)[ =][^ ;&|]+' <<<"$cmd" | sed -E 's/^(-F|--file|--body-file)[ =]//')
  fi
  check_zsh_modifier "$cmd"
  # Secrets: each statement's command name and its plain-word arguments. Quoted
  # strings are dropped so that text mentioning a file is not a read of it.
  local dequoted
  dequoted=$(sed -E "s/'[^']*'//g; s/\"[^\"]*\"//g" <<<"$cmd")
  while IFS= read -r stmt; do
    read -ra words <<<"$stmt"
    i=0
    # Skip VAR=value prefixes and wrappers.
    while [[ $i -lt ${#words[@]} ]] && [[ ${words[$i]} == *=* || ${words[$i]} =~ ^(sudo|env|command|exec|nice|time|xargs)$ ]]; do i=$((i + 1)); done
    [[ $i -lt ${#words[@]} ]] || continue
    base=${words[$i]##*/}
    for word in "${words[@]:$((i + 1))}"; do
      word=${word#<}
      if [[ $word == '<'* ]]; then word=${word#<}; fi
      [[ -n $word && $word != -* ]] || continue
      if [[ $readers == *" $base "* ]] && is_secret "$word"; then secret_reason "$word"; fi
    done
    # A redirect from a secret into anything: cmd < .env
    for word in "${words[@]}"; do
      if [[ $word == '<'?* ]] && is_secret "${word#<}"; then secret_reason "${word#<}"; fi
    done
    # Separate `<` token followed by the file.
    for ((j = 0; j < ${#words[@]} - 1; j++)); do
      if [[ ${words[$j]} == '<' ]] && is_secret "${words[$((j + 1))]}"; then secret_reason "${words[$((j + 1))]}"; fi
    done
  done < <(tr ';|&' '\n' <<<"$dequoted" | sed -E 's/^[[:space:]]*[({]*[[:space:]]*//; s/[[:space:]]*[)}][[:space:]]*$//')
}

guard() {
  local input tool path
  input=$(cat)
  tool=$(jq -r '.tool_name // empty' <<<"$input" 2>/dev/null) || return 0
  case $tool in
  Read | NotebookRead)
    path=$(jq -r '.tool_input.file_path // .tool_input.notebook_path // empty' <<<"$input")
    if [[ -n $path ]] && is_secret "$path"; then secret_reason "$path"; fi
    ;;
  Grep)
    path=$(jq -r '.tool_input.path // empty' <<<"$input")
    if [[ -n $path ]] && is_secret "$path"; then secret_reason "$path"; fi
    path=$(jq -r '.tool_input.glob // empty' <<<"$input")
    if [[ -n $path ]] && is_secret "$path"; then secret_reason "$path"; fi
    ;;
  Bash | shell | exec_command | local_shell)
    check_bash "$(jq -r '.tool_input.command | if type == "array" then join(" ") else (. // "") end' <<<"$input")"
    ;;
  esac
  return 0
}

# The commands under test hold $variables on purpose.
# shellcheck disable=SC2016
self_test() {
  local script=$0 failed=0
  decision() { # $1=tool $2=tool_input json
    local out
    # A hook that exits non-zero is reported as failed (and does not block).
    out=$(jq -cn --arg t "$1" --argjson i "$2" '{tool_name: $t, tool_input: $i}' | bash -euo pipefail "$script") || {
      echo "exit $?"
      return
    }
    if [[ -z $out ]]; then echo allow; else jq -r .hookSpecificOutput.permissionDecision <<<"$out"; fi
  }
  expect() { # $1=decision $2=tool $3=input
    local got
    got=$(decision "$2" "$3")
    [[ $got == "$1" ]] || {
      printf 'agent-guard self-test: expected %s, got %s for %s %s\n' "$1" "$got" "$2" "$3" >&2
      failed=1
    }
  }
  bash_() { jq -cn --arg c "$1" '{command: $c}'; }
  expect deny Read '{"file_path":"/repo/.env"}'
  expect deny Read '{"file_path":"/repo/.env.production"}'
  expect allow Read '{"file_path":"/repo/.env.example"}'
  expect allow Read '{"file_path":"/repo/environment.md"}'
  expect deny Read '{"file_path":"/home/u/.config/sops/age/keys.txt"}'
  expect deny Read '{"file_path":"/home/u/.ssh/id_ed25519"}'
  expect allow Read '{"file_path":"/home/u/.ssh/id_ed25519.pub"}'
  expect deny Read '{"file_path":"/run/secrets/ntfy_token"}'
  expect allow Read '{"file_path":"/repo/secrets/secrets.yaml"}'
  expect deny Grep '{"pattern":"KEY","path":".env"}'
  expect allow Grep '{"pattern":"KEY","path":"src"}'
  expect deny Bash "$(bash_ 'cat .env')"
  expect deny Bash "$(bash_ 'cd app && grep TOKEN .env.local | head')"
  expect deny Bash "$(bash_ 'head -5 ~/.ssh/id_ed25519')"
  expect deny Bash "$(bash_ 'python3 x.py < .env')"
  expect deny Bash "$(bash_ 'sudo cat /run/secrets/x')"
  expect allow Bash "$(bash_ 'cat .env.example')"
  expect allow Bash "$(bash_ 'echo hi')"
  expect allow Bash "$(bash_ 'cd ~/x && sed -i "s/a/b/" f && uv run ruff check .')"
  expect deny Bash "$(bash_ 'echo start; ls; cd app && cat .env')"
  expect allow Bash "$(bash_ 'ls -la .env')"
  expect allow Bash "$(bash_ 'ssh -i ~/.ssh/id_ed25519 host true')"
  expect allow Bash "$(bash_ 'git add .env.example && git commit -m "Ignore .env files"')"
  expect allow Bash "$(bash_ 'echo "do not cat .env"')"
  expect allow Bash "$(bash_ 'sops -d --extract x secrets.yaml >/dev/null')"
  expect deny Bash "$(bash_ $'git commit -m "Fix it" -m "Co-Authored-By: Claude <noreply@anthropic.com>"')"
  expect deny Bash "$(bash_ $'git commit -F - <<\'EOF\'\nFix it\n\nClaude-Session: https://claude.ai/code/session_x\nEOF')"
  expect deny Bash "$(bash_ $'gh pr create --title T --body "Body\n\nhttps://claude.ai/code/session_abc"')"
  expect deny Bash "$(bash_ 'gh pr create --title T --body "🤖 Generated with [Claude Code](https://claude.com/claude-code)"')"
  expect allow Bash "$(bash_ 'git commit -m "Co-Authored-By: Jane Doe <jane@example.com>"')"
  expect allow Bash "$(bash_ 'git log --grep Claude-Session')"
  expect deny Bash "$(bash_ 'git push -q origin HEAD:refs/heads/a $c:refs/heads/b 2>&1 | tail -1')"
  expect deny Bash "$(bash_ 'cd ~/x; git show "$rev:src/a.py" | head')"
  expect deny Bash "$(bash_ 'x=$(git show $r:flake.lock | jq .nodes)')"
  expect deny Bash "$(bash_ $'git push origin \\\n  $sha:refs/heads/main')"
  expect allow Bash "$(bash_ 'git push origin "${sha}:refs/heads/main"')"
  expect allow Bash "$(bash_ 'git show $rev:docs/a.md')"
  expect allow Bash "$(bash_ 'git show $rev:github/a.md')"
  expect allow Bash "$(bash_ 'git log --format="$a:$b"')"
  expect allow Bash "$(bash_ "bash -c 'git show \$rev:src/a.py'")"
  expect allow Bash "$(bash_ 'git status; echo "a map $f:A to B"')"
  local tmp
  tmp=$(mktemp)
  printf 'Body\n\nCo-authored-by: Codex <codex@openai.com>\n' >"$tmp"
  expect deny Bash "$(bash_ "gh pr create --title T --body-file $tmp")"
  rm -f "$tmp"
  expect allow Edit '{"file_path":"/repo/.env","old_string":"a","new_string":"b"}'
  [[ $failed -eq 0 ]] || exit 1
  echo "agent-guard self-test passed"
}

if [[ ${1:-} == --self-test ]]; then
  self_test
  exit
fi
guard
exit 0
