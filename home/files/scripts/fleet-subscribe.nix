# One long-lived ntfy subscription that runs `command` once per message, with
# ntfy's NTFY_* environment. Shared by ntfy-notifications.nix and its test.
#
#   fleet-subscribe NAME URL [TOKEN_FILE]
#
# URL is the topic, or @FILE to read it from a secret file. The token, when
# there is one, reaches ntfy as NTFY_TOKEN. $NOTIFY_STATE_DIR/NAME.last-id
# holds the IDs of the messages already shown, newest last.
{ pkgs, command }:
let
  # `ntfy subscribe` reconnects with the --since it was started with, so after
  # every sleep or dropped connection the server sends all messages since then
  # again, oldest first. Knowing only the newest ID would not catch those.
  showOnce = pkgs.writeShellApplication {
    name = "fleet-show-once";
    runtimeInputs = with pkgs; [
      coreutils
      glib # gdbus
      gnugrep
    ];
    text = ''
      if [[ -e $NOTIFY_STATE_FILE ]] && grep -qxF -- "$NTFY_ID" "$NOTIFY_STATE_FILE"; then
        exit 0
      fi
      # Nothing shows a notification while the shell is still starting (at
      # login, this unit starts first) or restarting, and the message would
      # still be recorded as shown.
      gdbus wait --session --timeout 60 org.freedesktop.Notifications 2>/dev/null || true
      ${command} || true
      # Recorded after showing, so a crash repeats a message rather than losing
      # it. 1000 IDs is far more than the server's week of messages.
      mkdir -p "$(dirname "$NOTIFY_STATE_FILE")"
      {
        [[ ! -e $NOTIFY_STATE_FILE ]] || tail -n 999 "$NOTIFY_STATE_FILE"
        printf '%s\n' "$NTFY_ID"
      } >"$NOTIFY_STATE_FILE.new"
      mv "$NOTIFY_STATE_FILE.new" "$NOTIFY_STATE_FILE"
    '';
  };
in
pkgs.writeShellApplication {
  name = "fleet-subscribe";
  runtimeInputs = with pkgs; [
    coreutils
    ntfy-sh
  ];
  text = ''
    name=$1 url=$2 token_file=''${3:-}
    [[ $url != @* ]] || url=$(<"''${url#@}")
    if [[ -n $token_file ]]; then
      NTFY_TOKEN=$(<"$token_file")
      export NTFY_TOKEN
    fi
    export NOTIFY_STATE_FILE=$NOTIFY_STATE_DIR/$name.last-id
    since=1h
    [[ ! -s $NOTIFY_STATE_FILE ]] || since=$(tail -n 1 "$NOTIFY_STATE_FILE")
    exec ntfy subscribe --since="$since" "$url" ${showOnce}/bin/fleet-show-once
  '';
}
