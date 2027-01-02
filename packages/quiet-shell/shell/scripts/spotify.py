#!/usr/bin/env python3
"""List the Spotify devices and move playback between them, for the now-playing card.

  connect [CLIENT_ID]   sign in once, in a terminal (Authorization Code with PKCE)
  list                  the devices that are awake, as JSON
  switch DEVICE_ID      move playback there; done once Spotify lists it as active

list and switch print {"status", "message", "devices"} and exit 1 unless the status is
"ok". The message is what the card shows.

The login is this command's own, in spotify.json in the shell's state directory, and
shares nothing with fintrack's but the Spotify app. Spotify replaces the refresh token
as it is used and the old one stops working, so refreshing happens under a lock and the
new one is on disk before it is used.
"""

import base64
import contextlib
import fcntl
import hashlib
import http.client
import http.server
import json
import os
import pathlib
import secrets
import signal
import sys
import time
import tomllib
import urllib.error
import urllib.parse
import urllib.request

# Tests put a fake server here.
ACCOUNTS = os.environ.get("QUIET_SPOTIFY_ACCOUNTS", "https://accounts.spotify.com")
API = os.environ.get("QUIET_SPOTIFY_API", "https://api.spotify.com")
SCOPES = "user-read-playback-state user-modify-playback-state"
REDIRECT = "http://127.0.0.1:8766/callback"
CONNECT = "In a terminal, run:\nquiet-spotify connect"
CONNECT_TIMEOUT = 300

state = pathlib.Path(os.environ.get("XDG_STATE_HOME") or pathlib.Path.home() / ".local/state") / "quiet-shell"
token_file = state / "spotify.json"
fintrack = pathlib.Path(os.environ.get("XDG_CONFIG_HOME") or pathlib.Path.home() / ".config") / "fintrack/config.toml"


class Problem(Exception):
    """Something the card says instead of, or beside, the list."""

    def __init__(self, status, message, devices=None):
        super().__init__(message)
        self.result = {"status": status, "message": message}
        if devices is not None:
            self.result["devices"] = devices


def expired():
    return Problem("expired", f"The Spotify login has expired. {CONNECT}")


def load():
    try:
        token = json.loads(token_file.read_text())
    except (OSError, ValueError):
        return {}
    return token if isinstance(token, dict) else {}


def save(token):
    """Replace the login in one step, readable by the owner only. Call it under the lock."""
    tmp = token_file.with_suffix(".tmp")
    tmp.unlink(missing_ok=True)
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as out:
        json.dump(token, out)
        out.flush()
        os.fsync(out.fileno())
    tmp.replace(token_file)


@contextlib.contextmanager
def locked():
    """One refresh at a time, and none cut short: a shell restart between Spotify's answer
    and the save would lose the only valid token."""
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    with open(state / "spotify.lock", "w", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        before = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM, signal.SIGINT, signal.SIGHUP})
        try:
            yield
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, before)


def request(url, data=None, headers=None, method=None):
    """(HTTP status, headers, parsed body); only an unreachable Spotify raises."""
    req = urllib.request.Request(url, data, headers or {}, method=method)
    try:
        try:
            reply = urllib.request.urlopen(req, timeout=8)
        except urllib.error.HTTPError as error:
            reply = error
        with reply:
            code, head, body = reply.status, reply.headers, reply.read()
    except (OSError, http.client.HTTPException):
        raise Problem("offline", "Can't reach Spotify.") from None
    try:
        parsed = json.loads(body)
    except ValueError:
        parsed = {}
    return code, head, parsed if isinstance(parsed, dict) else {}


def check(code, head, body):
    """Raise what an unsuccessful answer means."""
    if code < 300:
        return
    if code == 429:
        wait = head.get("Retry-After", "")
        raise Problem("limited", "Spotify is limiting requests. Try again " + (f"in {wait} s." if wait.isdigit() else "later."))
    if code == 403:
        error = body.get("error")
        reason = error.get("message") if isinstance(error, dict) else ""
        raise Problem("refused", f"Spotify refused this{': ' + str(reason)[:80] if reason else '.'}")
    raise Problem("error", f"Spotify answered with an error ({code}).")


def ask_token(form):
    data = urllib.parse.urlencode(form).encode()
    return request(f"{ACCOUNTS}/api/token", data, {"Content-Type": "application/x-www-form-urlencoded"})


def keep(token, reply):
    """Save what a token request returned. A refresh may leave the refresh token out."""
    try:
        fresh = {
            **token,
            "refresh_token": reply.get("refresh_token") or token["refresh_token"],
            "access_token": reply["access_token"],
            "expires_at": time.time() + int(reply["expires_in"]),
        }
    except (KeyError, TypeError, ValueError):
        raise Problem("error", "Spotify's sign-in answer made no sense.") from None
    save(fresh)
    return fresh["access_token"]


def access_token(rejected=None):
    """The saved access token, or a new one if it ran out or Spotify `rejected` it."""
    with locked():
        token = load()
        if not token:
            raise Problem("not-connected", f"Spotify isn't connected yet. {CONNECT}")
        if not token.get("refresh_token"):
            raise expired()
        if token.get("access_token") not in (None, rejected) and token.get("expires_at", 0) > time.time() + 30:
            return token["access_token"]
        code, head, body = ask_token(
            {"grant_type": "refresh_token", "refresh_token": token["refresh_token"], "client_id": token["client_id"]}
        )
        if body.get("error") == "invalid_grant":
            # Asking again can't help. The app's id stays, for the next connect.
            save({"client_id": token["client_id"]})
            raise expired()
        check(code, head, body)
        return keep(token, body)


def call(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    token = access_token()
    for retry in (True, False):
        headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
        code, head, reply = request(API + path, data, headers, method)
        if code != 401:
            return code, head, reply
        if retry:
            token = access_token(rejected=token)
    raise expired()


def devices():
    code, head, body = call("GET", "/v1/me/player/devices")
    check(code, head, body)
    found = [
        {
            "id": d.get("id") or "",
            "name": d.get("name") or "Unnamed device",
            "type": (d.get("type") or "").lower(),
            "active": bool(d.get("is_active")),
            # Spotify takes no commands for these.
            "restricted": bool(d.get("is_restricted")) or not d.get("id"),
        }
        for d in body.get("devices") or []
    ]
    return sorted(found, key=lambda d: (d["name"].casefold(), d["id"]))


def listed(found):
    message = "" if found else "No devices. Spotify lists only those where it is open."
    return {"status": "ok", "message": message, "devices": found}


def switch(target):
    # Without "play", Spotify keeps playing or stays paused, whichever it was.
    code, head, body = call("PUT", "/v1/me/player", {"device_ids": [target]})
    if code == 404:
        raise Problem("gone", "That device is no longer available.", devices())
    check(code, head, body)
    # The answer only says Spotify took the request, so wait until the list shows it.
    for pause in (0.3, 0.6, 1, 1.5, 2):
        time.sleep(pause)
        found = devices()
        if any(d["active"] and d["id"] == target for d in found):
            return listed(found)
    if not any(d["id"] == target for d in found):
        raise Problem("gone", "That device is no longer available.", found)
    raise Problem("unconfirmed", "Spotify hasn't confirmed the switch.", found)


def callback(server, wanted):
    """Wait for the browser to come back with this login's `wanted` state; return its query."""
    answer = {}

    class Handler(http.server.BaseHTTPRequestHandler):
        timeout = 5

        def do_GET(self):
            url = urllib.parse.urlsplit(self.path)
            query = dict(urllib.parse.parse_qsl(url.query))
            ours = url.path == server.path and secrets.compare_digest(query.get("state", "").encode(), wanted.encode())
            if ours:
                answer.update(query)
            self.send_response(200 if ours else 404)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write(b"Done. Go back to the terminal." if ours else b"Not found.")

        def log_message(self, *_):
            """The request line holds the login code."""

    server.RequestHandlerClass = Handler
    end = time.monotonic() + CONNECT_TIMEOUT
    while not answer and time.monotonic() < end:
        server.timeout = max(0.1, end - time.monotonic())
        server.handle_request()
    return answer


def connect(client_id):
    try:
        config = tomllib.loads(fintrack.read_text()).get("spotify", {})
    except (OSError, ValueError):
        config = {}
    client_id = client_id or load().get("client_id") or config.get("client_id")
    if not client_id:
        sys.exit("Which Spotify app? Run: quiet-spotify connect CLIENT_ID (from developer.spotify.com/dashboard)")
    redirect = config.get("redirect_url") or REDIRECT
    address = urllib.parse.urlsplit(redirect)
    try:
        server = http.server.HTTPServer((address.hostname, address.port), http.server.BaseHTTPRequestHandler)
    except OSError as error:
        sys.exit(f"Can't listen on {redirect}: {error.strerror}")
    server.path = address.path
    verifier = secrets.token_urlsafe(64)
    wanted = secrets.token_urlsafe(16)
    query = {
        "client_id": client_id,
        "response_type": "code",
        "redirect_uri": redirect,
        "scope": SCOPES,
        "state": wanted,
        "code_challenge_method": "S256",
        "code_challenge": base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode(),
    }
    print(f"Open this link and agree:\n\n{ACCOUNTS}/authorize?{urllib.parse.urlencode(query)}\n", flush=True)
    with server:
        answer = callback(server, wanted)
    if "code" not in answer:
        sys.exit(f"Not connected: {answer.get('error', 'no answer within five minutes')}. Nothing was changed.")
    form = {"grant_type": "authorization_code", "code": answer["code"], "redirect_uri": redirect}
    with locked():
        code, head, body = ask_token({**form, "client_id": client_id, "code_verifier": verifier})
        if code == 400:
            sys.exit(f"Not connected: Spotify refused the sign-in ({body.get('error', code)}). Nothing was changed.")
        check(code, head, body)
        keep({"client_id": client_id}, body)
    print("Connected. The device list on the now-playing card works now.")


def main():
    match sys.argv[1:]:
        case ["connect", *rest] if len(rest) < 2:
            try:
                connect(rest[0] if rest else None)
            except Problem as problem:
                sys.exit(f"Not connected: {problem} Nothing was changed.")
            except KeyboardInterrupt:
                sys.exit("\nNot connected. Nothing was changed.")
            return
        case ["list"]:
            action = lambda: listed(devices())
        case ["switch", target]:
            action = lambda: switch(target)
        case _:
            sys.exit("Usage: quiet-spotify connect [CLIENT_ID] | list | switch DEVICE_ID")
    try:
        result = action()
    except Problem as problem:
        result = problem.result
    print(json.dumps(result))
    sys.exit(result["status"] != "ok")


if __name__ == "__main__":
    main()
