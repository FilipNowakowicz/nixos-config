# Personal agent skills that apply in any repository (GitHub repo setup,
# release cleanup, ...). Each directory under agents/skills/ is
# linked into the user-level skill directory of both Claude Code and Codex,
# so the two agents share one versioned source.
#
# Only the individual skill directories are managed: ~/.claude/skills and
# ~/.codex/skills stay ordinary writable directories, because Claude Code
# syncs its own skills into ~/.claude/skills/synced and Codex keeps its
# bundled skills in ~/.codex/skills/.system.
#
# Claude Code also gets the subagent definitions in agents/subagents/ (scout,
# builder, reviewer), linked one by one for the same reason. Codex has its own
# format for these, so it does not get them. builder.md runs
# builder-report-check as its Stop hook, by name, so it is installed here too.
#
# Project-specific skills stay in their own repository (.claude/skills or
# .agents/skills there), next to the code they drive.
{ lib, pkgs, ... }:
let
  skillsDir = ../../agents/skills;
  skillNames = builtins.attrNames (
    lib.filterAttrs (_: type: type == "directory") (builtins.readDir skillsDir)
  );
  subagentsDir = ../../agents/subagents;
  agentSkillDirs = [
    ".claude/skills"
    ".codex/skills"
  ];
in
{
  home.packages = [
    (pkgs.writeShellApplication {
      name = "builder-report-check";
      # on-worker comes from the user profile on PATH.
      runtimeInputs = with pkgs; [
        coreutils
        gh
        python3
      ];
      text = "exec python3 ${../../agents/hooks/builder-report-check.py}";
    })
  ];

  home.file =
    lib.listToAttrs (
      lib.concatMap (
        dir: map (name: lib.nameValuePair "${dir}/${name}" { source = skillsDir + "/${name}"; }) skillNames
      ) agentSkillDirs
    )
    // lib.mapAttrs' (
      file: _: lib.nameValuePair ".claude/agents/${file}" { source = subagentsDir + "/${file}"; }
    ) (builtins.readDir subagentsDir);
}
