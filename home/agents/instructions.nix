# The global instructions (agents/instructions.md) for each agent CLI installed
# here: Claude Code, Codex and Antigravity (`agy`, which reads ~/.gemini). One
# source keeps their commit, worktree and Python rules identical in every
# repository.
{ lib, pkgs, ... }:
let
  globalAgentInstructions = pkgs.writeText "global-agent-instructions.md" (
    builtins.readFile ../../agents/instructions.md
  );
in
{
  home.file = {
    ".claude/CLAUDE.md" = {
      force = true;
      source = globalAgentInstructions;
    };
    ".codex/AGENTS.md" = {
      force = true;
      source = globalAgentInstructions;
    };
    ".gemini/GEMINI.md" = {
      force = true;
      source = globalAgentInstructions;
    };
  };

  # The commit rule above is only an instruction, and the nix repo's
  # commit-msg hook only strips trailers there. Turn Claude Code's own
  # commit/PR attribution off so every repository starts clean. Claude Code
  # writes ~/.claude/settings.json itself, so set just this key in place.
  home.activation.claudeNoAttribution = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    settings="$HOME/.claude/settings.json"
    mkdir -p "$(dirname "$settings")"
    [ -s "$settings" ] || printf '{}\n' >"$settings"
    tmp=$(mktemp "$settings.XXXXXX")
    if ${lib.getExe pkgs.jq} '.attribution = {commit: "", pr: ""}' "$settings" >"$tmp"; then
      chmod --reference="$settings" "$tmp"
      run mv "$tmp" "$settings"
    else
      rm -f "$tmp"
      echo "claude-attribution: $settings is not valid JSON; attribution not disabled" >&2
    fi
  '';
}
