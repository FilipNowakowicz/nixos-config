# The renewal reminder posts only when fintrack prints something, once a day,
# at low priority, and tries again after a failed post.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};

  uv = pkgs.writeShellScriptBin "uv" ''
    printf '%s' "$DUE"
  '';
  # Records its arguments, then exits with $CURL_STATUS.
  curl = pkgs.writeShellScriptBin "curl" ''
    printf '%s\n' "$@" >>"$STATE/argv"
    exit "''${CURL_STATUS:-0}"
  '';

  renewals = pkgs.writeShellApplication {
    name = "fintrack-renewals";
    # The stubs come first.
    runtimeInputs = [
      uv
      curl
      pkgs.coreutils
    ];
    text = builtins.readFile ../../home/files/scripts/fintrack-renewals.sh;
  };
in
pkgs.runCommand "fintrack-renewals-tests" { } ''
  set -euo pipefail
  export HOME=$PWD STATE=$PWD XDG_STATE_HOME=$PWD/state
  export NOTIFY_URL=http://ntfy.invalid/fleet NOTIFY_TAGS=source-jobs NOTIFY_TOKEN_FILE=$PWD/token
  echo secret >token
  r=${pkgs.lib.getExe renewals}

  DUE= $r
  [ ! -e argv ] || { echo "posted with nothing due" >&2; exit 1; }

  status=0; DUE=sub CURL_STATUS=22 $r || status=$?
  [ "$status" != 0 ] || { echo "a failed post must fail the unit" >&2; exit 1; }
  rm argv

  DUE=sub $r
  grep -qx 'Priority: low' argv
  grep -qx sub argv
  ! grep -q secret argv
  rm argv

  DUE=sub $r
  [ ! -e argv ] || { echo "posted twice in a day" >&2; exit 1; }

  touch $out
''
