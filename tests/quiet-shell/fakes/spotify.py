#!/usr/bin/env python3
"""A fake Spotify for scripts/spotify.py: the token endpoint and the two player calls.

Usage: spotify.py PORT. Tests import Spotify and change its state directly; over HTTP,
POST /test with JSON does the same. Access tokens are a-N and refresh tokens r-N; each
refresh retires the refresh token it was given, as Spotify does.
"""

import http.server
import json
import sys
import threading
import time
import urllib.parse


def device(id_, name, type_, active=False, restricted=False):
    return {"id": id_, "name": name, "type": type_, "is_active": active, "is_restricted": restricted}


class Spotify(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, port=0):
        super().__init__(("127.0.0.1", port), Handler)
        self.guard = threading.Lock()
        self.number = 1
        self.refresh = "r-1"
        self.access = "a-1"
        self.rotate = True
        self.slow = 0        # seconds a refresh takes
        self.lag = 1         # lists after a switch that still show the old device
        self.pending = None
        self.fail = {}       # "token", "list" or "switch" to [status, headers, body]
        self.log = []        # (name, form or body)
        self.devices = [
            device("laptop", "Laptop", "Computer", active=True),
            device("phone", "Phone", "Smartphone"),
            device("kitchen", "Kitchen speaker", "Speaker"),
            device("tv", "Living room TV", "TV"),
            device("car", "Car", "Automobile", restricted=True),
        ]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, code, body=None, headers=None):
        self.send_response(code)
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if body is not None:
            self.wfile.write(json.dumps(body).encode())

    def body(self):
        return self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()

    def failed(self, name):
        if name not in self.server.fail:
            return False
        code, headers, body = self.server.fail[name]
        self.reply(code, body, headers)
        return True

    def allowed(self):
        if self.headers.get("Authorization") == f"Bearer {self.server.access}":
            return True
        self.reply(401, {"error": {"status": 401, "message": "The access token expired"}})
        return False

    def do_POST(self):
        fake = self.server
        if self.path == "/test":
            for key, value in json.loads(self.body()).items():
                setattr(fake, key, value)
            return self.reply(204)
        form = dict(urllib.parse.parse_qsl(self.body()))
        time.sleep(fake.slow)
        with fake.guard:
            fake.log.append(("token", form))
            if self.failed("token"):
                return None
            if form["grant_type"] == "refresh_token" and form["refresh_token"] != fake.refresh:
                return self.reply(400, {"error": "invalid_grant", "error_description": "Refresh token revoked"})
            fake.number += 1
            fake.access = f"a-{fake.number}"
            reply = {"access_token": fake.access, "token_type": "Bearer", "expires_in": 3600}
            if fake.rotate or form["grant_type"] == "authorization_code":
                fake.refresh = reply["refresh_token"] = f"r-{fake.number}"
            return self.reply(200, reply)

    def do_GET(self):
        fake = self.server
        with fake.guard:
            fake.log.append(("list", None))
            if self.failed("list") or not self.allowed():
                return
            if fake.pending:
                target, left = fake.pending
                if left > 0:
                    fake.pending = (target, left - 1)
                else:
                    for d in fake.devices:
                        d["is_active"] = d["id"] == target
                    fake.pending = None
            self.reply(200, {"devices": fake.devices})

    def do_PUT(self):
        fake = self.server
        with fake.guard:
            body = json.loads(self.body())
            fake.log.append(("switch", body))
            if self.failed("switch") or not self.allowed():
                return
            target = body["device_ids"][0]
            if not any(d["id"] == target for d in fake.devices):
                self.reply(404, {"error": {"status": 404, "message": "Device not found"}})
                return
            fake.pending = (target, fake.lag)
            self.reply(204)


if __name__ == "__main__":
    Spotify(int(sys.argv[1])).serve_forever()
