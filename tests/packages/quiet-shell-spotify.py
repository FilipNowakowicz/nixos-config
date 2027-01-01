"""Check spotify.py against a fake Spotify: every state the card shows, the login and its
rotation, and that no token is ever printed."""

import json
import os
import pathlib
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request

script, fakes = sys.argv[1:3]
sys.path.insert(0, fakes)
from spotify import Spotify  # noqa: E402


class SpotifyTest(unittest.TestCase):
    def setUp(self):
        self.fake = Spotify()
        threading.Thread(target=self.fake.serve_forever, daemon=True).start()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(self.fake.server_close)
        self.addCleanup(self.fake.shutdown)
        self.root = pathlib.Path(tmp.name)
        self.token = self.root / "state/quiet-shell/spotify.json"
        url = f"http://127.0.0.1:{self.fake.server_port}"
        self.env = {
            **os.environ,
            "XDG_STATE_HOME": str(self.root / "state"),
            "XDG_CONFIG_HOME": str(self.root / "config"),
            "QUIET_SPOTIFY_ACCOUNTS": url,
            "QUIET_SPOTIFY_API": url,
        }

    def connected(self, **changes):
        self.token.parent.mkdir(parents=True, exist_ok=True)
        login = {"client_id": "app", "refresh_token": "r-1", "access_token": "a-1", "expires_at": time.time() + 3000}
        self.token.write_text(json.dumps({**login, **changes}))

    def start(self, *args):
        return subprocess.Popen([sys.executable, script, *args], env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def finish(self, process):
        out, err = process.communicate(timeout=30)
        for secret in ("r-", "a-", "the-code", "Bearer"):
            self.assertNotIn(secret, out.replace("code_challenge_method", ""))
            self.assertNotIn(secret, err)
        return out, err

    def run_json(self, *args):
        process = self.start(*args)
        out, err = self.finish(process)
        self.assertEqual(err, "")
        result = json.loads(out)
        self.assertEqual(process.returncode, 0 if result["status"] == "ok" else 1)
        return result

    def saved(self):
        self.assertEqual(stat.S_IMODE(self.token.stat().st_mode), 0o600)
        return json.loads(self.token.read_text())

    def calls(self, name):
        return [body for call, body in self.fake.log if call == name]

    def active(self, result):
        return [d["id"] for d in result["devices"] if d["active"]]

    def test_not_connected(self):
        result = self.run_json("list")
        self.assertEqual(result["status"], "not-connected")
        self.assertIn("quiet-spotify connect", result["message"])
        self.assertEqual(self.fake.log, [])

    def test_lists_devices_without_a_refresh(self):
        self.connected()
        result = self.run_json("list")
        self.assertEqual([d["name"] for d in result["devices"]], ["Car", "Kitchen speaker", "Laptop", "Living room TV", "Phone"])
        self.assertEqual(self.active(result), ["laptop"])
        self.assertEqual([d["id"] for d in result["devices"] if d["restricted"]], ["car"])
        self.assertEqual(result["devices"][1]["type"], "speaker")
        self.assertEqual(self.calls("token"), [])

    def test_no_devices(self):
        self.connected()
        self.fake.devices = []
        result = self.run_json("list")
        self.assertEqual((result["status"], result["devices"]), ("ok", []))
        self.assertIn("No devices", result["message"])

    def test_offline(self):
        self.connected(expires_at=0)
        with socket.socket() as closed:
            closed.bind(("127.0.0.1", 0))
            url = f"http://127.0.0.1:{closed.getsockname()[1]}"
        self.env.update(QUIET_SPOTIFY_ACCOUNTS=url, QUIET_SPOTIFY_API=url)
        self.assertEqual(self.run_json("list")["status"], "offline")
        self.assertEqual(json.loads(self.token.read_text())["refresh_token"], "r-1")

    def test_refresh_saves_the_new_token(self):
        self.connected(expires_at=0)
        self.assertEqual(self.run_json("list")["status"], "ok")
        self.assertEqual(self.calls("token"), [{"grant_type": "refresh_token", "refresh_token": "r-1", "client_id": "app"}])
        saved = self.saved()
        self.assertEqual((saved["refresh_token"], saved["access_token"]), ("r-2", "a-2"))
        self.assertGreater(saved["expires_at"], time.time() + 3000)

    def test_refresh_without_a_new_token_keeps_the_old(self):
        self.connected(expires_at=0)
        self.fake.rotate = False
        self.assertEqual(self.run_json("list")["status"], "ok")
        self.assertEqual(self.saved()["refresh_token"], "r-1")

    def test_a_rejected_access_token_is_replaced_once(self):
        self.connected(access_token="a-old")
        self.assertEqual(self.run_json("list")["status"], "ok")
        self.assertEqual(len(self.calls("token")), 1)

    def test_two_at_once_refresh_once(self):
        self.connected(expires_at=0)
        self.fake.slow = 0.5
        both = [self.start("list"), self.start("list")]
        self.assertEqual([json.loads(self.finish(p)[0])["status"] for p in both], ["ok", "ok"])
        self.assertEqual(len(self.calls("token")), 1)
        self.assertEqual(self.saved()["refresh_token"], "r-2")

    def test_a_refresh_survives_being_stopped(self):
        self.connected(expires_at=0)
        self.fake.slow = 1
        process = self.start("list")
        time.sleep(0.6)
        process.terminate()
        self.finish(process)
        self.assertEqual(self.saved()["refresh_token"], "r-2")

    def test_expired_login(self):
        self.connected(refresh_token="r-0", expires_at=0)
        result = self.run_json("list")
        self.assertEqual(result["status"], "expired")
        self.assertIn("quiet-spotify connect", result["message"])
        self.assertEqual(self.saved(), {"client_id": "app"})
        # A dead token isn't sent again.
        self.assertEqual(self.run_json("list")["status"], "expired")
        self.assertEqual(len(self.calls("token")), 1)

    def test_a_failing_token_endpoint_keeps_the_login(self):
        for code, error in ((503, {}), (400, {"error": "invalid_client"}), (429, {})):
            self.connected(expires_at=0)
            self.fake.fail = {"token": [code, {}, error]}
            self.assertIn(self.run_json("list")["status"], ("error", "limited"))
            self.assertEqual(json.loads(self.token.read_text())["refresh_token"], "r-1")

    def test_refused_and_limited(self):
        self.connected()
        premium = {"error": {"status": 403, "message": "Player command failed: Premium required"}}
        self.fake.fail = {"switch": [403, {}, premium], "list": [429, {"Retry-After": "12"}, {}]}
        result = self.run_json("switch", "phone")
        self.assertEqual(result["status"], "refused")
        self.assertIn("Premium required", result["message"])
        result = self.run_json("list")
        self.assertEqual((result["status"], len(self.calls("list"))), ("limited", 1))
        self.assertIn("12 s", result["message"])

    def test_switch_waits_for_spotify_to_confirm(self):
        self.connected()
        self.fake.lag = 2
        result = self.run_json("switch", "phone")
        self.assertEqual((result["status"], self.active(result)), ("ok", ["phone"]))
        self.assertEqual(len(self.calls("list")), 3)
        # No "play": a paused song stays paused and a playing one goes on.
        self.assertEqual(self.calls("switch"), [{"device_ids": ["phone"]}])

    def test_switch_that_never_lands_is_not_called_done(self):
        self.connected()
        self.fake.lag = 99
        result = self.run_json("switch", "phone")
        self.assertEqual((result["status"], self.active(result)), ("unconfirmed", ["laptop"]))

    def test_device_gone_before_the_click(self):
        self.connected()
        self.fake.devices = self.fake.devices[:1]
        result = self.run_json("switch", "phone")
        self.assertEqual((result["status"], [d["id"] for d in result["devices"]]), ("gone", ["laptop"]))

    def begin(self, *args):
        """Start connect; return the process and the query of the link it prints."""
        process = self.start("connect", *args)
        for line in process.stdout:
            if line.startswith("http"):
                return process, dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(line.strip()).query))
        raise AssertionError(process.communicate())

    def configure(self):
        with socket.socket() as free:
            free.bind(("127.0.0.1", 0))
            redirect = f"http://127.0.0.1:{free.getsockname()[1]}/callback"
        config = self.root / "config/fintrack/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text(f'[spotify]\nclient_id = "fintrack-app"\nredirect_url = "{redirect}"\n')
        return redirect

    def visit(self, redirect, **query):
        with urllib.request.urlopen(f"{redirect}?{urllib.parse.urlencode(query)}", timeout=5) as reply:
            return reply.status

    def test_connect(self):
        redirect = self.configure()
        process, query = self.begin()
        self.assertEqual((query["client_id"], query["redirect_uri"]), ("fintrack-app", redirect))
        self.assertEqual(query["scope"], "user-read-playback-state user-modify-playback-state")
        # Another page's redirect is turned away and the wait goes on.
        with self.assertRaises(urllib.error.HTTPError) as wrong:
            self.visit(redirect, code="stolen", state="guess")
        wrong.exception.close()
        self.assertEqual(self.visit(redirect, code="the-code", state=query["state"]), 200)
        self.finish(process)
        self.assertEqual(process.returncode, 0)
        sent = self.calls("token")[0]
        self.assertEqual((sent["code"], sent["client_id"], sent["redirect_uri"]), ("the-code", "fintrack-app", redirect))
        self.assertEqual((self.saved()["client_id"], self.saved()["refresh_token"]), ("fintrack-app", "r-2"))
        self.assertEqual(self.run_json("list")["status"], "ok")

    def test_a_declined_connect_keeps_the_login(self):
        redirect = self.configure()
        self.connected()
        process, query = self.begin("other-app")
        self.assertEqual(query["client_id"], "other-app")
        self.visit(redirect, error="access_denied", state=query["state"])
        _, err = self.finish(process)
        self.assertEqual(process.returncode, 1)
        self.assertIn("access_denied", err)
        self.assertEqual(json.loads(self.token.read_text())["refresh_token"], "r-1")

    def test_connect_needs_an_app(self):
        process = self.start("connect")
        _, err = self.finish(process)
        self.assertIn("quiet-spotify connect CLIENT_ID", err)


unittest.main(argv=sys.argv[:1])
