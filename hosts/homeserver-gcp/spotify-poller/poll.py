"""Keep Spotify's recently played tracks as raw API responses.

The Web API only returns the last 50 plays, so a timer runs this every 30
minutes. The laptop side is fintrack (FilipNowakowicz/finance-tracking,
src/fintrack/spotify.py): it installs token.json and pulls raw/ over SSH.

Files under the state directory:
  token.json  client_id, refresh_token, connected_at. Spotify rotates the
              refresh token on use, so this copy is the only valid one.
  raw/        response bodies, byte for byte, never changed once written
  state.json  last success, reminders sent, alerts not delivered yet
"""

import http.client
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

TOKEN_URL = "https://accounts.spotify.com/api/token"
RECENT_URL = "https://api.spotify.com/v1/me/player/recently-played?limit=50"

# The refresh token lives 180 days from connecting.
RECONNECT_AFTER = timedelta(days=170)
REMIND_EVERY = timedelta(days=3)
# Shorter outages cost nothing: 50 plays usually span more than this.
OUTAGE_LIMIT = timedelta(hours=2)

RECONNECT = "On the laptop, run `uv run fintrack spotify connect`, then `uv run fintrack spotify push-token`."


class Rejected(Exception):
    """Spotify refused the credentials, so retrying won't help."""


def fetch(url, form=None, headers=None):
    data = urllib.parse.urlencode(form).encode() if form else None
    request = urllib.request.Request(url, data, headers or {})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return response.read()
    except urllib.error.HTTPError as error:
        if error.code in (400, 401, 403):
            detail = error.read(300).decode(errors="replace")
            raise Rejected(f"HTTP {error.code}: {' '.join(detail.split())}") from None
        raise


def write(path, data, mode):
    """Replace path atomically. fintrack's rsync skips the dotfile."""
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.unlink(missing_ok=True)
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode), "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    directory = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def plays(body):
    """The plays in a response. Spotify writes played_at with or without milliseconds."""
    return {
        (datetime.fromisoformat(item["played_at"]), (item.get("track") or {}).get("uri"))
        for item in json.loads(body)["items"]
    }


class Poller:
    def __init__(self, root, send, now):
        self.root, self.send, self.now = root, send, now
        path = root / "state.json"
        self.state = json.loads(path.read_text()) if path.exists() else {}
        self.state.setdefault("reminded", {})
        self.state.setdefault("pending", [])

    def save_state(self):
        write(self.root / "state.json", json.dumps(self.state).encode(), 0o600)

    def alert(self, title, message):
        """Queue on disk first, so an alert survives ntfy being down."""
        self.state["pending"].append([title, message])
        self.save_state()

    def remind(self, kind, token, title, message):
        """Alert about this connection now, and again every few days until it is replaced."""
        connected_at, last = self.state["reminded"].get(kind, (None, None))
        if connected_at == token["connected_at"] and self.now - datetime.fromisoformat(last) < REMIND_EVERY:
            return
        self.state["reminded"][kind] = (token["connected_at"], self.now.isoformat())
        self.alert(title, message)

    def access_token(self, token):
        path = self.root / "token.json"
        reply = json.loads(
            fetch(
                TOKEN_URL,
                {
                    "grant_type": "refresh_token",
                    "refresh_token": token["refresh_token"],
                    "client_id": token["client_id"],
                },
            )
        )
        rotated = reply.get("refresh_token")
        # Keep a token that push-token installed while this run was under way.
        if rotated and json.loads(path.read_text()) == token:
            write(path, json.dumps({**token, "refresh_token": rotated}).encode(), 0o600)
        return reply["access_token"]

    def store(self, body):
        current = plays(body)
        raw = self.root / "raw"
        latest = max(raw.glob("[!.]*.json"), default=None)
        previous = plays(latest.read_bytes()) if latest else set()
        if not current - previous:
            return  # nothing new was played
        if previous and not current & previous:
            since = max(at for at, _ in previous)
            until = min(at for at, _ in current)
            self.alert(
                "Spotify plays may be missing",
                f"Nothing links the plays up to {since:%Y-%m-%d %H:%M} UTC to those from "
                f"{until:%Y-%m-%d %H:%M} UTC, so some in between may be lost. "
                "The full-history export from spotify.com fills the gap.",
            )
        write(raw / f"{self.now:%Y-%m-%dT%H%M%SZ}.json", body, 0o640)

    def poll(self):
        token = json.loads((self.root / "token.json").read_text())
        connected = datetime.fromisoformat(token["connected_at"])
        if self.now - connected >= RECONNECT_AFTER:
            self.remind(
                "expiring",
                token,
                "Reconnect Spotify soon",
                f"Connected on {connected:%Y-%m-%d}; the token stops working after 180 days. {RECONNECT}",
            )
        try:
            access = self.access_token(token)
            self.store(fetch(RECENT_URL, headers={"Authorization": f"Bearer {access}"}))
        except Rejected as error:
            print(f"Spotify refused the token: {error}", file=sys.stderr)
            self.remind(
                "rejected",
                token,
                "Spotify token stopped working",
                f"Plays are no longer being collected ({error}). {RECONNECT}",
            )
            return
        except (OSError, http.client.HTTPException, ValueError, KeyError) as error:
            last_ok = self.state.get("last_ok")
            since = max(connected, datetime.fromisoformat(last_ok)) if last_ok else connected
            if self.now - since > OUTAGE_LIMIT:
                raise  # the failed unit alerts through Prometheus
            print(f"Will retry on the next run: {error!r}", file=sys.stderr)
            return
        self.state["last_ok"] = self.now.isoformat()
        self.save_state()

    def deliver(self):
        while self.state["pending"]:
            self.send(*self.state["pending"][0])
            del self.state["pending"][0]
            self.save_state()

    def run(self):
        try:
            self.poll()
        finally:
            self.deliver()


def send_ntfy(title, message):
    token = Path(os.environ["CREDENTIALS_DIRECTORY"], "ntfy_token").read_text().strip()
    request = urllib.request.Request(
        os.environ["NTFY_URL"],
        message.encode(),
        {
            "Authorization": f"Bearer {token}",
            "Title": title,
            "Priority": "high",
            "Tags": os.environ["NTFY_TAGS"],
        },
    )
    urllib.request.urlopen(request, timeout=10).close()


if __name__ == "__main__":
    Poller(Path(sys.argv[1]), send_ntfy, datetime.now(timezone.utc)).run()
