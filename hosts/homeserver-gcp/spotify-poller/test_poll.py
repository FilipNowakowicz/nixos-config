import json
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import poll

NOW = datetime(2026, 12, 7, 12, 0, tzinfo=timezone.utc)


def response(*minutes, ms=".000"):
    """A response with one play at each minute after midnight, newest first."""
    items = [
        {"played_at": f"2026-12-07T{m // 60:02d}:{m % 60:02d}:00{ms}Z", "track": {"uri": f"spotify:track:{m}"}}
        for m in sorted(minutes, reverse=True)
    ]
    # Odd spacing: the stored file has to keep it.
    return json.dumps({"items": items, "limit": 50}, indent=3).encode() + b"\n"


class Spotify(BaseHTTPRequestHandler):
    def reply(self, status, body):
        self.send_response(status)
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        self.server.forms.append(self.rfile.read(int(self.headers["Content-Length"])).decode())
        self.server.on_refresh()
        self.reply(*self.server.token)

    def do_GET(self):
        assert self.headers["Authorization"] == "Bearer access"
        self.reply(*self.server.recent)

    def log_message(self, *args):
        pass


class PollTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "raw").mkdir()
        self.server = HTTPServer(("127.0.0.1", 0), Spotify)
        self.server.forms, self.server.on_refresh = [], lambda: None
        self.server.token = (200, b'{"access_token": "access", "refresh_token": "second"}')
        self.server.recent = (200, response(1, 2, 3))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        base = f"http://127.0.0.1:{self.server.server_port}"
        poll.TOKEN_URL, poll.RECENT_URL = f"{base}/token", f"{base}/recent"
        self.sent = []
        self.connect(NOW)

    def connect(self, at, refresh="first"):
        token = {"client_id": "id", "refresh_token": refresh, "connected_at": at.isoformat()}
        (self.root / "token.json").write_text(json.dumps(token))

    def token(self):
        return json.loads((self.root / "token.json").read_text())

    def run_at(self, now, send=None):
        poll.Poller(self.root, send or (lambda title, message: self.sent.append(title)), now).run()

    def raw(self):
        return [f.name for f in sorted((self.root / "raw").iterdir())]

    def test_stores_the_response_unchanged_and_rotates_the_token(self):
        self.run_at(NOW)
        self.assertEqual(self.raw(), ["2026-12-07T120000Z.json"])
        self.assertEqual((self.root / "raw" / self.raw()[0]).read_bytes(), response(1, 2, 3))
        self.assertIn("refresh_token=first", self.server.forms[0])
        self.assertEqual(self.token()["refresh_token"], "second")
        self.assertEqual(self.token()["connected_at"], NOW.isoformat())
        self.assertEqual((self.root / "token.json").stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.sent, [])

    def test_stores_only_responses_with_new_plays(self):
        self.run_at(NOW)
        self.server.recent = (200, response(1, 2, 3, ms=""))
        self.run_at(NOW + timedelta(minutes=30))
        self.server.recent = (200, b'{"items": []}')
        self.run_at(NOW + timedelta(minutes=60))
        self.assertEqual(len(self.raw()), 1)
        self.server.recent = (200, response(2, 3, 4))
        self.run_at(NOW + timedelta(minutes=90))
        self.assertEqual(len(self.raw()), 2)
        self.assertEqual(self.sent, [])

    def test_alerts_when_two_responses_do_not_overlap(self):
        self.run_at(NOW)
        self.server.recent = (200, response(*range(10, 60)))
        self.run_at(NOW + timedelta(minutes=30))
        self.run_at(NOW + timedelta(minutes=60))
        self.assertEqual(self.sent, ["Spotify plays may be missing"])
        self.assertEqual(len(self.raw()), 2)

    def test_rejected_token_alerts_until_reconnected(self):
        self.server.token = (400, b'{"error":"invalid_grant"}')
        for hours in (0, 1, 71, 73):
            self.run_at(NOW + timedelta(hours=hours))
        self.assertEqual(self.sent, ["Spotify token stopped working"] * 2)
        self.connect(NOW + timedelta(hours=74))
        self.run_at(NOW + timedelta(hours=74))
        self.assertEqual(len(self.sent), 3)

    def test_refused_api_call_alerts_too(self):
        self.server.recent = (403, b"User not registered")
        self.run_at(NOW)
        self.assertEqual(self.sent, ["Spotify token stopped working"])

    def test_reminds_to_reconnect_after_170_days(self):
        self.run_at(NOW + timedelta(days=169, hours=23))
        self.assertEqual(self.sent, [])
        self.run_at(NOW + timedelta(days=170))
        self.run_at(NOW + timedelta(days=171))
        self.assertEqual(self.sent, ["Reconnect Spotify soon"])

    def test_short_outage_is_quiet_and_a_long_one_fails_the_unit(self):
        self.run_at(NOW)
        self.server.recent = (503, b"")
        self.run_at(NOW + timedelta(hours=2))
        with self.assertRaises(OSError):
            self.run_at(NOW + timedelta(hours=2, minutes=30))
        self.assertEqual(self.sent, [])

    def test_undelivered_alert_is_sent_by_the_next_run(self):
        def ntfy_down(title, message):
            raise OSError("ntfy is down")

        self.run_at(NOW)
        self.server.recent = (200, response(*range(10, 60)))
        with self.assertRaises(OSError):
            self.run_at(NOW + timedelta(minutes=30), ntfy_down)
        self.assertEqual(len(self.raw()), 2)
        self.run_at(NOW + timedelta(minutes=60))
        self.assertEqual(self.sent, ["Spotify plays may be missing"])

    def test_keeps_a_token_pushed_during_the_run(self):
        self.server.on_refresh = lambda: self.connect(NOW, "pushed")
        self.run_at(NOW)
        self.assertEqual(self.token()["refresh_token"], "pushed")


if __name__ == "__main__":
    unittest.main()
