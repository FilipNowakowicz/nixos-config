# mullvad-watch warns once per stage before the account expires, never turns the
# kill switch off without a click, reminds once a day while the VPN is off, and
# keeps to Mullvad's lookup limit.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};

  # Answers from files in $FAKE, and records what changes something.
  mullvad = pkgs.writeShellScriptBin "mullvad" ''
    case "$*" in
      "status -j") printf '{"state":"%s"}\n' "$(<"$FAKE/tunnel")" ;;
      "lockdown-mode get") echo "Block traffic when the VPN is disconnected: $(<"$FAKE/lockdown")" ;;
      "account get")
        echo lookup >>"$FAKE/lookups"
        echo "Mullvad account:    1234567890123456"
        [ -e "$FAKE/expires" ] || exit 1
        echo "Expires at:         $(<"$FAKE/expires")" ;;
      *) echo "mullvad $*" >>"$FAKE/calls" ;;
    esac
  '';
  # Prints the clicked action, if any.
  notify = pkgs.writeShellScriptBin "notify-send" ''
    while [ "$1" != -- ]; do shift; done
    printf '%s\n' "$2" >>"$FAKE/shown"
    cat "$FAKE/click" 2>/dev/null || true
  '';
  systemctl = pkgs.writeShellScriptBin "systemctl" ''
    echo "systemctl $*" >>"$FAKE/calls"
  '';

  watch = pkgs.writeShellApplication {
    name = "mullvad-watch";
    runtimeInputs = [
      mullvad
      notify
      systemctl
    ]
    ++ (with pkgs; [
      coreutils
      gnugrep
      gnused
      jq
    ]);
    text = builtins.readFile ../../home/files/scripts/mullvad-watch.sh;
  };
in
pkgs.runCommand "mullvad-watch-tests" { } ''
  set -euo pipefail
  export FAKE=$PWD/fake
  w=${pkgs.lib.getExe watch}
  fail() { echo "$1" >&2; echo "shown: $(cat "$FAKE/shown" 2>/dev/null)" >&2; echo "calls: $(cat "$FAKE/calls" 2>/dev/null)" >&2; exit 1; }
  # fresh TUNNEL LOCKDOWN EXPIRES: a machine that has never run it
  n=0
  fresh() {
    n=$((n + 1))
    export XDG_STATE_HOME=$PWD/state$n XDG_RUNTIME_DIR=$PWD/run$n
    mkdir -p "$FAKE" "$XDG_RUNTIME_DIR"
    rm -f "$FAKE"/*
    s=$XDG_STATE_HOME/mullvad-watch r=$XDG_RUNTIME_DIR/mullvad-watch
    echo "$1" >"$FAKE/tunnel"
    echo "$2" >"$FAKE/lockdown"
    [ -z "$3" ] || expires "$3"
  }
  expires() { date -d "$1" '+%F %T %:z' >"$FAKE/expires"; }
  ago() { echo $(($(date +%s) - $1)); }
  shown() { cat "$FAKE/shown" 2>/dev/null || true; }
  calls() { cat "$FAKE/calls" 2>/dev/null || true; }
  lookups() { wc -l <"$FAKE/lookups"; }

  # All well: silent, one lookup for many checks, no account number kept.
  fresh connected on "+30 days"
  $w check; $w check; $w check
  [ -z "$(shown)$(calls)" ] || fail "a healthy VPN was reported"
  [ "$(lookups)" = 1 ] || fail "asked Mullvad on every check"
  ! grep -rq 1234567890123456 "$s" || fail "the account number was kept"

  # Each stage once.
  for days in 6 2; do
    expires "+$days days"
    ago 30000 >"$s/asked"
    $w check; $w check
  done
  [ "$(shown | grep -c 'Mullvad expires soon')" = 2 ] || fail "wanted one warning per stage"

  # Refused lookups are not repeated at once, and change nothing.
  fresh connected on ""
  $w check; $w check
  [ "$(lookups)" = 1 ] || fail "asked again right after a refusal"
  [ -z "$(shown)" ] || fail "a refused lookup was reported"

  # Expired and blocked: offered, and nothing is turned off by itself.
  for tunnel in error connecting disconnected; do
    fresh $tunnel on "-1 hour"
    $w check
    [ "$(calls)" = "systemctl --user start --no-block mullvad-offer.service" ] || fail "$tunnel: wanted only the offer"
  done
  # Dismissed: nothing changes, and it stays away for a while.
  rm "$FAKE/calls"
  $w offer
  $w check
  [ -z "$(calls)" ] || fail "a dismissed offer changed something or came back at once"
  ago 30000 >"$r/offered"
  $w check
  calls | grep -q mullvad-offer || fail "the offer must come back after 6 hours"

  # Clicked: the VPN goes off, then the kill switch.
  rm "$FAKE/calls"
  echo bypass >"$FAKE/click"
  $w offer
  [ "$(calls)" = "$(printf 'mullvad disconnect\nmullvad lockdown-mode set off')" ] || fail "wrong bypass"
  rm "$FAKE/calls"
  # Clicked after the VPN came back: nothing changes.
  echo connected >"$FAKE/tunnel"
  $w offer
  [ -z "$(calls)" ] || fail "a late click dropped a working VPN"

  # Expired and open: a reminder, once a day.
  fresh disconnected off "-1 hour"
  $w check; $w check
  [ "$(shown)" = "Mullvad has expired" ] || fail "wanted one reminder"
  ago 90000 >"$s/reminded"
  $w check
  [ "$(shown | wc -l)" = 2 ] || fail "wanted a reminder the next day"

  # Off with time left: only after 30 minutes. The same for the kill switch alone.
  fresh disconnected off "+30 days"
  $w check
  [ -z "$(shown)" ] || fail "reported at once"
  ago 1900 >"$r/off-since"
  $w check; $w check
  [ "$(shown)" = "Mullvad is not connected" ] || fail "wanted one reminder about the VPN"
  fresh connected off "+30 days"
  $w check
  ago 1900 >"$r/off-since"
  $w check
  [ "$(shown)" = "Mullvad's kill switch is off" ] || fail "wanted a reminder about the kill switch"

  touch $out
''
