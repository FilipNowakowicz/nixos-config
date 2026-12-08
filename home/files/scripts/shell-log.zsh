# One line per command typed in an interactive shell, for looking at computer
# use later: start (epoch), seconds, exit status, folder, program.
#
# Only the program's name is kept, never its arguments, and only if the shell
# knows it: a password typed at the prompt by mistake is not a program. A
# command that starts with a space is left out, as it is from the history.
zmodload zsh/datetime
autoload -Uz add-zsh-hook

_shell_log_start() {
  emulate -L zsh
  _shell_log_cmd=
  [[ -z $1 || $1 == [[:space:]]* ]] && return
  local word
  for word in ${(z)1}; do
    [[ $word == [A-Za-z_]*=* ]] || break # skip VAR=value before the program
  done
  [[ $word == *=* ]] && return
  whence -- "$word" >/dev/null 2>&1 || return
  _shell_log_cmd=${word:t}
  _shell_log_dir=${PWD//[$'\t\n']/ }
  _shell_log_at=$EPOCHSECONDS
}

_shell_log_end() {
  local code=$?
  emulate -L zsh
  [[ -n $_shell_log_cmd ]] || return 0
  # >>| because the shell runs with noclobber.
  (
    umask 077
    print -r -- "$_shell_log_at"$'\t'"$((EPOCHSECONDS - _shell_log_at))"$'\t'"$code"$'\t'"$_shell_log_dir"$'\t'"$_shell_log_cmd" \
      >>| "${XDG_STATE_HOME:-$HOME/.local/state}/shell-log/commands.tsv"
  ) 2>/dev/null
  _shell_log_cmd=
  return 0
}

typeset -g _shell_log_cmd= _shell_log_dir= _shell_log_at=
add-zsh-hook preexec _shell_log_start
add-zsh-hook precmd _shell_log_end
