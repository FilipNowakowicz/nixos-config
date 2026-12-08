{
  pkgs,
  git-hooks,
  system,
  treefmtEval,
}:
let
  treefmtWrapper = pkgs.writeShellScript "treefmt-wrapper" ''
    set -euo pipefail
    exec ${treefmtEval.config.build.wrapper}/bin/treefmt "$@"
  '';

  statixStaged = pkgs.writeShellScript "statix-staged" ''
    set -euo pipefail

    has_failed=0
    for path in "$@"; do
      ${pkgs.statix}/bin/statix check --format errfmt "$path" || has_failed=1
    done

    exit "$has_failed"
  '';

  # The same scanner CI runs over every tracked file, here over the staged
  # copies. Only the script and its pattern file are copied into the store, so
  # the pattern location is passed in.
  noPlaintextSecrets = pkgs.writeShellScript "no-plaintext-secrets" ''
    export PLAINTEXT_SECRET_PATTERN_FILE=${../scripts/lib/plaintext-secret-pattern.txt}
    exec ${pkgs.bash}/bin/bash ${../scripts/scan-plaintext-secrets.sh} --staged "$@"
  '';
in
git-hooks.lib.${system}.run {
  src = ../.;

  hooks = {
    treefmt = {
      enable = true;
      entry = "${treefmtWrapper}";
      language = "system";
      pass_filenames = false;
      files = "";
    };
    deadnix.enable = true;
    shellcheck = {
      enable = true;
      excludes = [ "\\.zsh$" ]; # shellcheck cannot parse zsh
    };

    statix-staged = {
      enable = true;
      name = "statix";
      entry = "${statixStaged}";
      language = "system";
      pass_filenames = true;
      files = "\\.nix$";
    };

    no-plaintext-secrets = {
      enable = true;
      name = "no-plaintext-secrets";
      entry = "${noPlaintextSecrets}";
      language = "system";
      pass_filenames = true;
      types = [ "text" ];
    };

    secrets-directory-enforcement = {
      enable = true;
      name = "secrets-directory-enforcement";
      entry = "${pkgs.bash}/bin/bash ${../scripts/check-secrets-directory.sh} --staged";
      language = "system";
      pass_filenames = false;
      files = "";
    };
  };
}
