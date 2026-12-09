# Log when and where each program was run from an interactive shell. The zsh
# history cannot answer that: it keeps only the latest of repeated commands.
# What is and is not recorded: home/files/scripts/shell-log.zsh.
_: {
  programs.zsh.initContent = builtins.readFile ../files/scripts/shell-log.zsh;

  # Created empty, never overwritten; the restic backup lists it.
  systemd.user.tmpfiles.rules = [
    "d %h/.local/state/shell-log 0700 - - -"
    "f %h/.local/state/shell-log/commands.tsv 0600 - - -"
  ];
}
