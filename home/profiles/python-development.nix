{ pkgs, lib, ... }:
let
  pythonShim =
    name:
    pkgs.writeShellScriptBin name ''
      exec ${lib.getExe pkgs.uv} run --no-project --quiet python "$@"
    '';
in
{
  home = {
    # `python3` and `python` on PATH run uv's managed interpreter (the 3.12 pin
    # below), not a Nix Python. Agents reach for `python3 - <<EOF` for quick
    # edits and checks, and `#!/usr/bin/env python3` scripts need it; without
    # these they failed with "command not found" in a bare shell. Projects still
    # use `uv run` for their own environment; a dev shell's python3 comes first.
    packages = [
      pkgs.uv
    ]
    ++ map pythonShim [
      "python3"
      "python"
    ];
  };

  xdg.configFile = {
    "uv/uv.toml".text = ''
      # Avoid the Nix profile's incidental Python executable. uv-managed
      # interpreters run through main's centrally configured nix-ld support.
      python-preference = "only-managed"
    '';

    # uv treats this as the user-global pin when a project has no closer
    # .python-version. 3.12 is the conservative scientific-Python default;
    # repositories remain free to declare another supported version.
    "uv/.python-version".text = ''
      3.12
    '';
  };
}
