# The agents run commands with `zsh -c` but write them for bash. zsh aborts the
# whole line on a pattern that matches nothing (`grep --include=*.nix`,
# `gh api x?per_page=8`); bash passes the pattern on as written. Do the same in
# non-interactive shells, for both agents. Interactive shells keep zsh's error.
{
  programs.zsh.envExtra = ''
    [[ -o interactive ]] || setopt no_nomatch
  '';
}
