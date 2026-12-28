import gzip
import json
import tempfile
import threading
import unittest
from datetime import timedelta
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import capture


def response(drop=None, steps=range(-24, 960)):
    """An export with one row for each quarter-hour from now."""
    now = capture.utcnow()
    rows = [{field: 1.5 for field in capture.FIELDS} | {"datetime": (now + n * capture.STEP).isoformat()} for n in steps]
    for row in rows:
        row.pop(drop, None)
    # Odd spacing: the stored file has to keep it.
    return json.dumps(rows, indent=3).encode() + b"\n"


class Elia(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.agents.append(self.headers["User-Agent"])
        replies = self.server.replies
        status, body = replies.pop(0) if len(replies) > 1 else replies[0]
        self.send_response(status)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class CaptureTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "raw").mkdir()
        self.server = HTTPServer(("127.0.0.1", 0), Elia)
        self.server.agents = []
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        capture.URL = f"http://127.0.0.1:{self.server.server_port}/export"
        capture.WAITS = (0, 0, 0)
        # Each capture in a run gets its own second, as the real waits ensure.
        self.start, self.calls = capture.utcnow(), 0
        real = capture.utcnow
        self.addCleanup(setattr, capture, "utcnow", real)
        capture.utcnow = self.tick

    def tick(self):
        self.calls += 1
        return self.start + timedelta(seconds=self.calls)

    def run_with(self, *replies):
        self.server.replies = list(replies)
        capture.main(self.root)

    def raw(self):
        return sorted((self.root / "raw").iterdir())

    def good(self):
        return (self.root / "last-good").exists()

    def test_stores_the_response_unchanged_with_its_times_and_url(self):
        body = response()
        self.run_with((200, body))
        [path] = self.raw()
        self.assertRegex(path.name, r"^\d{4}-\d\d-\d\dT\d{6}Z\.json\.gz$")
        first, stored = gzip.decompress(path.read_bytes()).split(b"\n", 1)
        self.assertEqual(stored, body)
        about = json.loads(first)
        self.assertEqual(about["url"], capture.URL)
        self.assertTrue(about["captured_at"].endswith("+00:00"))
        self.assertTrue(about["server_date"].endswith("GMT"))
        self.assertEqual(self.server.agents, ["forecast-archiver"])
        self.assertTrue(self.good())

    def test_wrong_responses_are_stored_and_fail_the_unit(self):
        for body in (
            b"[]",
            b'[{"datetime": ',
            b'{"error_code": "x"}',
            response(drop="mostrecentconfidence90"),
            response(steps=range(-24, 334)),
            response(steps=[*range(-24, 334), *range(400, 960)]),
        ):
            with self.subTest(body=body[:40]):
                before = len(self.raw())
                with self.assertRaises(SystemExit) as failed:
                    self.run_with((200, body))
                self.assertEqual(failed.exception.code, 1)
                self.assertEqual(len(self.raw()), before + 3)
                stored = gzip.decompress(self.raw()[-1].read_bytes()).split(b"\n", 1)[1]
                self.assertEqual(stored, body)
                self.assertFalse(self.good())

    def test_retries_until_a_good_response(self):
        self.run_with((503, b""), (200, b"[]"), (200, response()))
        self.assertEqual(len(self.raw()), 2)
        self.assertTrue(self.good())

    def test_an_outage_is_quiet_but_leaves_no_good_mark(self):
        self.run_with((503, b""))
        self.assertEqual(len(self.server.agents), 3)
        self.assertEqual(self.raw(), [])
        self.assertFalse(self.good())

    def test_never_replaces_a_file(self):
        now = capture.utcnow()
        path = capture.save(self.root / "raw", now, "date", "url", b"first")
        with self.assertRaises(FileExistsError):
            capture.save(self.root / "raw", now, "date", "url", b"second")
        self.assertTrue(gzip.decompress(path.read_bytes()).endswith(b"\nfirst"))


if __name__ == "__main__":
    unittest.main()
