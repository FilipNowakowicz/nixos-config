# The desktop's ntfy subscription shows each message once: not again when the
# connection drops and ntfy replays everything since it started, and not again
# after a restart. A message that arrives before the notification daemon is up
# waits for it. Runs against a real ntfy server.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};

  show = pkgs.writeShellScript "show" ''
    printf '%s\n' "$NTFY_MESSAGE" >>"$SHOWN"
  '';
  subscribe = import ../../home/files/scripts/fleet-subscribe.nix {
    inherit pkgs;
    command = toString show;
  };
in
pkgs.runCommand "fleet-subscribe-tests"
  {
    nativeBuildInputs = [
      pkgs.curl
      pkgs.dbus
      pkgs.ntfy-sh
      subscribe
    ];
  }
  ''
    set -euo pipefail
    export HOME=$PWD SHOWN=$PWD/shown NOTIFY_STATE_DIR=$PWD/state
    touch "$SHOWN" server.yml
    url=http://127.0.0.1:2586

    start_server() {
      ntfy serve --config "$PWD/server.yml" --base-url "$url" \
        --listen-http 127.0.0.1:2586 --cache-file "$PWD/cache.db" >>server.log 2>&1 &
      server=$!
      for _ in $(seq 100); do
        curl -fs "$url/v1/health" >/dev/null && return
        sleep 0.1
      done
      cat server.log >&2
      exit 1
    }
    stop() {
      kill "$1"
      wait "$1" || true
    }
    post() { curl -fsS -d "$1" "$url/fleet" >/dev/null; }
    # Wait until $1 was shown, then compare everything shown with the rest.
    expect() {
      local last=$1 want
      shift
      want=$(printf '%s\n' "$@")
      for _ in $(seq 300); do
        grep -qx "$last" "$SHOWN" && break
        sleep 0.1
      done
      if [[ $(<"$SHOWN") != "$want" ]]; then
        echo "FAIL: shown:" >&2
        cat "$SHOWN" subscriber.log >&2
        exit 1
      fi
    }

    start_server
    fleet-subscribe fleet "$url/fleet" >>subscriber.log 2>&1 &
    subscriber=$!
    post one
    expect one one
    post two
    expect two one two

    # The connection drops and the same process reconnects (after 10 s). The
    # server replays one and two before it sends three.
    stop "$server"
    start_server
    post three
    expect three one two three

    # A new process continues after the newest message.
    stop "$subscriber"
    post four
    fleet-subscribe fleet "$url/fleet" >>subscriber.log 2>&1 &
    subscriber=$!
    expect four one two three four

    stop "$subscriber"

    # At login the subscription can be up before the shell owns the
    # notification name: nothing is shown until it does.
    dbus-daemon --config-file=${pkgs.dbus}/share/dbus-1/session.conf \
      --address="unix:path=$PWD/bus" --nofork --nopidfile >>bus.log 2>&1 &
    bus=$!
    export DBUS_SESSION_BUS_ADDRESS=unix:path=$PWD/bus
    for _ in $(seq 100); do
      [[ ! -S bus ]] || break
      sleep 0.1
    done
    fleet-subscribe fleet "$url/fleet" >>subscriber.log 2>&1 &
    subscriber=$!
    post five
    sleep 3
    if grep -qx five "$SHOWN"; then
      echo "FAIL: shown with no notification daemon" >&2
      exit 1
    fi
    dbus-test-tool echo --session --name=org.freedesktop.Notifications &
    daemon=$!
    expect five one two three four five

    stop "$subscriber"
    stop "$daemon"
    stop "$bus"
    stop "$server"
    touch $out
  ''
