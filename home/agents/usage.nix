{ pkgs, lib, ... }:
let
  # Claude Code gives its usage limits only to the status line command, so the
  # status line also records them (and each running session) under
  # ~/.local/state/agent-usage for the quiet shell's agents card. Codex writes its
  # limits into its own session logs, which the card reads directly.
  statusline = pkgs.writeShellApplication {
    name = "claude-statusline";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gawk
      pkgs.jq
    ];
    # The status line must print even when a step fails.
    bashOptions = [ ];
    text = builtins.readFile ../../agents/usage/claude-statusline.sh;
  };

  # Tells the quiet shell when a turn ends or Claude needs you, at that moment;
  # the shell turns it into its one notification (packages/quiet-shell, AgentStatus).
  notifyHook = pkgs.writeShellApplication {
    name = "claude-notify-hook";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.jq
    ];
    bashOptions = [ ];
    text = builtins.readFile ../../agents/usage/claude-notify-hook.sh;
  };
in
{
  # Claude Code writes ~/.claude/settings.json itself, so Home Manager cannot own
  # it; set just the status line, the notification hooks and transcript retention
  # in place and keep everything else. Claude Code's own terminal notifications
  # are turned off: the hooks say the same things sooner, through the shell.
  # Transcripts are kept for 100 years instead of 30 days: they are the only
  # per-hour, per-project usage record. Earlier copies of the hooks are
  # replaced, so this can run again and again.
  home.activation.claudeStatusLine = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    settings="$HOME/.claude/settings.json"
    mkdir -p "$(dirname "$settings")"
    [ -s "$settings" ] || printf '{}\n' >"$settings"
    tmp=$(mktemp "$settings.XXXXXX")
    if ${lib.getExe pkgs.jq} --arg command ${lib.getExe statusline} --arg hook ${lib.getExe notifyHook} \
      -f ${../../agents/usage/claude-settings-usage.jq} "$settings" >"$tmp"; then
      chmod --reference="$settings" "$tmp"
      run mv "$tmp" "$settings"
    else
      rm -f "$tmp"
      echo "claude-statusline: $settings is not valid JSON; status line not set" >&2
    fi
  '';
}
