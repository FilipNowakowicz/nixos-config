# Guards for Claude Code and Codex in every repository, not only ~/nix: one
# script (agents/hooks/agent-guard.sh) denies reading secret files and
# commit, PR or issue texts with agent attribution. It is merged into each
# CLI's user-level hook file, beside whatever hooks a repository adds.
#
# Both CLIs write those files themselves (permissions, trust state), so they
# are edited in place on activation rather than owned by Home Manager.
#
# Codex also gets CLAUDE.md as its project-doc fallback, so it reads the same
# instructions as Claude Code in a repo that has no AGENTS.md. The repo-status
# skill flags repos where one agent still cannot see them.
{ pkgs, lib, ... }:
let
  guard = pkgs.writeShellApplication {
    name = "agent-guard";
    runtimeInputs = with pkgs; [
      coreutils
      gnugrep
      gnused
      jq
    ];
    text = builtins.readFile ../../agents/hooks/agent-guard.sh;
  };

  merge = pkgs.writeShellApplication {
    name = "agent-settings-merge";
    runtimeInputs = with pkgs; [
      coreutils
      jq
    ];
    text = builtins.readFile ../../agents/hooks/agent-settings-merge.sh;
  };
in
{
  home.packages = [ guard ];

  home.activation.agentGuards = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${lib.getExe merge} "$HOME/.claude/settings.json" ${lib.getExe guard} \
      ${../../agents/hooks/claude-settings-agent-guard.jq}
    run ${lib.getExe merge} "$HOME/.codex/hooks.json" ${lib.getExe guard} \
      ${../../agents/hooks/codex-hooks-agent-guard.jq}

    codex_config=$HOME/.codex/config.toml
    if ! ${pkgs.gnugrep}/bin/grep -qE '^project_doc_fallback_filenames[[:space:]]*=' "$codex_config" 2>/dev/null; then
      # Top-level keys must come before the first [table].
      run mkdir -p "$HOME/.codex"
      tmp=$(mktemp "$HOME/.codex/config.toml.XXXXXX")
      { echo 'project_doc_fallback_filenames = ["CLAUDE.md"]'; cat "$codex_config" 2>/dev/null || true; } >"$tmp"
      run mv "$tmp" "$codex_config"
    fi
  '';
}
