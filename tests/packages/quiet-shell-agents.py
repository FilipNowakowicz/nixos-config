"""Check agents.py against made-up Claude status-line records and Codex logs."""

import base64
import datetime
import json
import os
import pathlib
import socket
import subprocess
import sys
import tempfile
import threading

script = sys.argv[1]
NOW = 1_800_000_000


def run(home, *flags):
    # Its own runtime directory, so the real kitty windows here are never asked.
    runtime = home / "runtime"
    runtime.mkdir(exist_ok=True)
    env = {"HOME": str(home), "XDG_RUNTIME_DIR": str(runtime),
           "PATH": f"{home / 'bin'}:{os.environ.get('PATH', '')}"}
    out = subprocess.run([sys.executable, script, str(NOW), *flags], env=env, capture_output=True, text=True, check=True)
    return json.loads(out.stdout)


def touch(path, at):
    os.utime(path, (at, at))


def fake_codex_daemon(path, rate_limits):
    """A Codex app-server control socket that answers one client: the WebSocket
    upgrade, then account/rateLimits/read with `rate_limits`."""
    server = socket.socket(socket.AF_UNIX)
    server.bind(str(path))
    server.listen(1)

    def frames(conn, buf):
        """Masked client frames, each shorter than 64 KiB."""
        def need(n):
            nonlocal buf
            while len(buf) < n:
                buf += conn.recv(65536)
        while True:
            need(2)
            n, at = buf[1] & 0x7F, 2
            if n == 126:
                need(4)
                n, at = int.from_bytes(buf[2:4], "big"), 4
            need(at + 4 + n)
            mask, data, buf = buf[at:at + 4], buf[at + 4:at + 4 + n], buf[at + 4 + n:]
            yield json.loads(bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def serve():
        conn, _ = server.accept()
        with conn, server:
            buf = b""
            while b"\r\n\r\n" not in buf:
                buf += conn.recv(4096)
            conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
            for message in frames(conn, buf.split(b"\r\n\r\n", 1)[1]):
                if message.get("method") == "account/rateLimits/read":
                    reply = json.dumps({"id": message["id"], "result": {"rateLimits": rate_limits}}).encode()
                    conn.sendall(bytes([0x81, 126]) + len(reply).to_bytes(2, "big") + reply)
                    return

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    return thread


with tempfile.TemporaryDirectory() as tmp:
    home = pathlib.Path(tmp)

    # Nothing recorded yet: every limit is null and nothing is running.
    empty = run(home)
    assert empty["claude"] == {"five_hour": None, "week": None, "seen": None, "paid": None}, empty
    assert empty["codex"] == {"five_hour": None, "week": None, "seen": None, "paid": None}, empty
    assert empty["sessions"] == [], empty

    usage = home / ".local/state/agent-usage"
    (usage / "claude-sessions").mkdir(parents=True)
    # The five-hour window already reset; the week has not.
    (usage / "claude.json").write_text(json.dumps({"at": NOW - 600, "rate_limits": {
        "five_hour": {"used_percentage": 97, "resets_at": NOW - 60},
        "seven_day": {"used_percentage": 41.6, "resets_at": NOW + 3600},
    }}))
    # Session records name the process that runs them; real processes stand in.
    boot = pathlib.Path("/proc/sys/kernel/random/boot_id").read_text().strip()

    def started(pid):
        return pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[19]

    def record(name, at, **fields):
        path = usage / f"claude-sessions/{name}.json"
        path.write_text(json.dumps({"id": name, **fields}))
        touch(path, at)

    def owned(pid):
        return {"pid": pid, "started": started(pid), "boot": boot}

    sleeper = subprocess.Popen(["sleep", "60"])
    finished = subprocess.Popen(["true"])
    finished.wait()
    me = os.getpid()
    record("a", NOW - 30, cwd="/home/u/nix", project="/home/u/nix", model="Opus", context=12, **owned(me))
    # A resume first reports under a fresh id from the same process; only the newest record counts.
    record("a-phantom", NOW - 600, cwd="/home/u/nix", **owned(me))
    # Idle for longer than Codex sessions are shown, but its process still runs.
    record("b", NOW - 7 * 3600, cwd="/home/u/notes", model="Sonnet", context=None, **owned(sleeper.pid))
    # Closed: the process is gone. Older boot: the pid may be reused. Old format: no process at all.
    record("closed", NOW - 60, cwd="/home/u/old", pid=finished.pid, started="1", boot=boot)
    record("old-boot", NOW - 60, cwd="/home/u/old", pid=me, started=started(me), boot="another-boot")
    record("no-pid", NOW - 60, cwd="/home/u/old")
    (usage / "claude-sessions/broken.json").write_text("{not json")

    # Claude Code's own registry says the long-quiet session is busy after all; an
    # entry for a pid that is gone, or a broken one, changes nothing.
    registry = home / ".claude/sessions"
    registry.mkdir(parents=True)
    (registry / f"{sleeper.pid}.json").write_text(json.dumps(
        {"pid": sleeper.pid, "procStart": started(sleeper.pid), "status": "busy", "name": "notes-7"}))
    (registry / f"{finished.pid}.json").write_text(json.dumps(
        {"pid": finished.pid, "procStart": "1", "status": "busy", "name": "gone"}))
    (registry / "junk.json").write_text("[]")

    # A Codex log from two days ago, with a cut-off last line after the limits.
    day = home / ".codex/sessions/2027/01/13"
    day.mkdir(parents=True)
    log = day / "rollout-x.jsonl"
    log.write_text("\n".join([
        json.dumps({"type": "session_meta", "payload": {"id": "x", "cwd": "/home/u/app"}}),
        json.dumps({"type": "event_msg", "payload": {"rate_limits": {
            "primary": {"used_percent": 19.0, "window_minutes": 300, "resets_at": NOW - 100},
            "secondary": {"used_percent": 12.0, "window_minutes": 10080, "resets_at": NOW + 86400},
            "plan_type": "plus",
        }}}),
        # The credits-only bucket Codex logs once the plan's limit is spent: no
        # windows. It comes last but must not hide the windows above.
        json.dumps({"type": "event_msg", "payload": {"rate_limits": {
            "limit_id": "premium", "primary": None, "secondary": None, "plan_type": "plus",
        }}}),
        '{"type": "event_msg", "payl',
    ]))
    touch(log, NOW - 2 * 86400)

    got = run(home)
    # The log says plus and nothing newer disagrees.
    assert got["codex"]["paid"] is True, got["codex"]
    assert got["claude"]["paid"] is None, got["claude"]
    assert got["claude"]["five_hour"] == {"used": 0, "resets": None}, got["claude"]
    assert got["claude"]["week"] == {"used": 42, "resets": NOW + 3600}, got["claude"]
    assert got["codex"]["five_hour"] == {"used": 0, "resets": None}, got["codex"]
    assert got["codex"]["week"] == {"used": 12, "resets": NOW + 86400}, got["codex"]

    # Limits spent elsewhere (another device, an ephemeral exec) are in no log
    # here, but Codex's app-server daemon knows them: when it runs, its answer
    # is newer than the log above and wins, and it is
    # kept for a minute, so a gone daemon still shows it within that minute.
    control = home / ".codex/app-server-control"
    control.mkdir(parents=True)
    answered = fake_codex_daemon(control / "app-server-control.sock", {
        "primary": {"usedPercent": 84, "windowDurationMins": 300, "resetsAt": NOW + 3000},
        "secondary": {"usedPercent": 13, "windowDurationMins": 10080, "resetsAt": NOW + 9000},
        "planType": "plus",
    })
    got = run(home)
    answered.join(5)
    assert got["codex"]["five_hour"] == {"used": 84, "resets": NOW + 3000}, got["codex"]
    assert got["codex"]["week"] == {"used": 13, "resets": NOW + 9000}, got["codex"]
    assert got["codex"]["seen"] == NOW and got["codex"]["paid"] is True, got["codex"]
    (control / "app-server-control.sock").unlink()
    assert run(home)["codex"]["five_hour"]["used"] == 84
    (home / "runtime/quiet-shell-codex-limits.json").unlink()
    # No daemon and nothing kept: back to the log.
    assert run(home)["codex"]["five_hour"] == {"used": 0, "resets": None}
    # Newest first; only running Claude sessions, and not the old Codex log.
    assert [(s["id"], s["state"], s["project"], s["name"]) for s in got["sessions"]] == [
        ("a", "working", "nix", ""),
        ("b", "working", "notes", "notes-7"),
    ], got["sessions"]
    # No kitty listening yet, so nothing to type into.
    assert [s["terminal"] for s in got["sessions"]] == [None, None], got["sessions"]
    assert all("pid" not in s for s in got["sessions"]), got["sessions"]

    # A kitty whose window runs this test, so the sleeper it started is inside it.
    # Another socket's kitty fails; a plain file named like a socket is not asked.
    runtime = home / "runtime"
    listening = socket.socket(socket.AF_UNIX)
    listening.bind(str(runtime / "kitty-4242"))
    broken = socket.socket(socket.AF_UNIX)
    broken.bind(str(runtime / "kitty-5151"))
    (runtime / "kitty-99").write_text("")
    (home / "bin").mkdir()
    fake = home / "bin/kitty"
    fake.write_text(f"""#!{sys.executable}
import json, sys
to = sys.argv[sys.argv.index("--to") + 1]
assert "kitty-99" not in to, to
if to.endswith("kitty-5151"):
    sys.exit(1)
print(json.dumps([{{"tabs": [{{"windows": [
    {{"id": 1, "pid": 1, "foreground_processes": []}},
    {{"id": 7, "pid": {os.getppid()}, "title": "claude", "foreground_processes": [{{"pid": {os.getpid()}}}]}},
]}}]}}]))
""")
    fake.chmod(0o755)
    got = run(home)
    # Session a's process is this test itself, b's is its child: both are in window 7.
    assert [s["terminal"] for s in got["sessions"]] == [
        {"socket": str(runtime / "kitty-4242"), "window": 7, "kitty": 4242, "title": "claude"}] * 2, got["sessions"]
    listening.close()
    broken.close()

    # A usage limit ended a's last turn, and a is switched on to resume; b was
    # stopped by one too but carried on since. Only the transcript's end counts.
    projects = home / ".claude/projects"

    def transcript(project, sid, lines):
        d = projects / project
        d.mkdir(parents=True, exist_ok=True)
        (d / f"{sid}.jsonl").write_text("\n".join(json.dumps(r) for r in lines) + "\n")

    def limit(uuid, resets):
        return {"type": "assistant", "uuid": uuid, "error": "rate_limit", "isApiErrorMessage": True,
                "apiErrorParams": {"rate_limit_info": {"resetsAt": resets, "rateLimitType": "five_hour"}}}

    (registry / f"{me}.json").write_text(json.dumps(
        {"pid": me, "procStart": started(me), "status": "idle", "sessionId": "sess-a"}))
    (registry / f"{sleeper.pid}.json").write_text(json.dumps(
        {"pid": sleeper.pid, "procStart": started(sleeper.pid), "status": "idle", "sessionId": "sess-b"}))
    transcript("-home-u-nix", "sess-a", [
        {"type": "user", "uuid": "u1"}, limit("l1", NOW + 3600),
        {"type": "system", "subtype": "turn_duration"}, {"type": "file-history-snapshot"}])
    transcript("-home-u-notes", "sess-b", [limit("l0", NOW - 600), {"type": "user", "uuid": "u2"}])
    key = f"{me}-{started(me)}"
    (usage / "resume").mkdir()
    (usage / "resume" / key).touch()
    by = {s["id"]: s for s in run(home)["sessions"]}
    assert (by["a"]["limited"], by["a"]["resume"], by["a"]["key"]) == (NOW + 3600, True, key), by["a"]
    assert (by["b"]["limited"], by["b"]["resume"]) == (None, False), by["b"]
    # The brief look the bar's face uses sees the same limits.
    quick = {s["id"]: s for s in run(home, "--brief")["sessions"]}
    assert (quick["a"]["limited"], quick["b"]["limited"]) == (NOW + 3600, None), quick
    # Past its reset, a limit still on the transcript's end reads as due now.
    transcript("-home-u-nix", "sess-a", [{"type": "user", "uuid": "u1"}, limit("l1", NOW - 30)])
    assert {s["id"]: s for s in run(home)["sessions"]}["a"]["limited"] == 0

    # What a session is doing, from its transcript: the person's prompt (not a
    # reminder, a tool result or a subagent's record), its last words, its tool
    # calls, how full its context is, and a tool call still running.
    def at(seconds):
        return datetime.datetime.fromtimestamp(NOW + seconds, datetime.timezone.utc).isoformat().replace("+00:00", "Z")

    def tool(name, args, when):
        return {"type": "assistant", "timestamp": at(when), "message": {"content": [
            {"type": "tool_use", "name": name, "input": args}],
            "usage": {"input_tokens": 2, "cache_read_input_tokens": 90000, "cache_creation_input_tokens": 8}}}

    transcript("-home-u-nix", "sess-a", [
        {"type": "ai-title", "aiTitle": "First idea"},
        {"type": "user", "timestamp": at(-300), "gitBranch": "work", "message": {"content": "Tidy the **bar** up"}},
        {"type": "user", "isMeta": True, "message": {"content": "a reminder"}},
        {"type": "user", "isSidechain": True, "message": {"content": "a subagent's prompt"}},
        {"type": "assistant", "timestamp": at(-250), "message": {"content": [{"type": "text", "text": "## Plan\nLooking at `Top.qml` first."}]}},
        tool("Read", {"file_path": "/home/u/nix/shell/Top.qml"}, -200),
        {"type": "user", "message": {"content": [{"type": "tool_result", "content": "..."}]}},
        tool("Bash", {"command": "nix build .#main-ci\nmore"}, -20),
        {"type": "ai-title", "aiTitle": "Tidy the bar"},
    ])
    # Claude Code's placeholder name gives way to the transcript's title; it waits on you.
    (registry / f"{me}.json").write_text(json.dumps(
        {"pid": me, "procStart": started(me), "status": "waiting", "waitingFor": "dialog open",
         "sessionId": "sess-a", "name": "nix-9d", "nameSource": "derived", "statusUpdatedAt": (NOW - 15) * 1000}))
    # Its subagents: one running, one finished a moment ago, one finished long ago.
    subs = projects / "-home-u-nix/sess-a/subagents"
    subs.mkdir(parents=True)
    for name, meta, when in [("agent-run", {"description": "Build it", "agentType": "general-purpose", "finished": False}, -10),
                             ("agent-done", {"description": "Look around", "agentType": "Explore", "finished": True}, -60),
                             ("agent-old", {"description": "Long gone", "finished": True}, -3600)]:
        (subs / f"{name}.meta.json").write_text(json.dumps(meta))
        (subs / f"{name}.jsonl").write_text(json.dumps(
            {**tool("Grep", {"pattern": "Icon {"}, when), "isSidechain": True}) + "\n")
        touch(subs / f"{name}.meta.json", NOW + when)
        touch(subs / f"{name}.jsonl", NOW + when)
    a = {s["id"]: s for s in run(home)["sessions"]}["a"]
    assert (a["name"], a["state"], a["waiting"], a["since"]) == ("Tidy the bar", "waiting", "dialog open", NOW - 15), a
    assert (a["prompt"], a["said"], a["branch"], a["steps"]) == ("Tidy the bar up", "Looking at Top.qml first.", "work", 2), a
    assert a["doing"] == {"at": NOW - 20, "tool": "Bash", "kind": "run", "text": "nix build .#main-ci"}, a["doing"]
    assert [r["text"] for r in a["recent"]] == ["shell/Top.qml", "nix build .#main-ci"], a["recent"]
    assert a["tokens"] == 90010, a
    assert [(x["id"], x["state"], x["title"]) for x in a["subagents"]] == [
        ("agent-run", "working", "Build it"), ("agent-done", "done", "Look around")], a["subagents"]
    assert a["subagents"][0]["doing"]["text"] == "Icon {", a["subagents"][0]
    # Waiting on you sorts first; the brief answer has no transcript in it.
    assert run(home)["sessions"][0]["id"] == "a"
    quick = {s["id"]: s for s in run(home, "--brief")["sessions"]}["a"]
    assert quick["state"] == "waiting" and "doing" not in quick and quick["subagents"] == [], quick
    # A name a person chose stays.
    (registry / f"{me}.json").write_text(json.dumps(
        {"pid": me, "procStart": started(me), "status": "busy", "sessionId": "sess-a", "name": "mine", "nameSource": "user"}))
    assert {s["id"]: s for s in run(home)["sessions"]}["a"]["name"] == "mine"
    # Busy by the registry, but its last reply ended the turn: only a background
    # task runs on, so it waits for you. Both a full and a brief look see it.
    # A brief look at a busy session still says what it is doing, for the bar's face.
    quick = {s["id"]: s for s in run(home, "--brief")["sessions"]}["a"]
    assert (quick["state"], quick["doing"]["kind"]) == ("working", "run"), quick
    log_a = projects / "-home-u-nix/sess-a.jsonl"
    before = log_a.read_text()
    with log_a.open("a") as f:
        f.write(json.dumps({"type": "user", "message": {"content": [{"type": "tool_result", "content": "ok"}]}}) + "\n")
        f.write(json.dumps({"type": "assistant", "timestamp": at(-5), "message": {
            "stop_reason": "end_turn", "content": [{"type": "text", "text": "Built it."}]}}) + "\n")
    for flags in ((), ("--brief",)):
        a = {s["id"]: s for s in run(home, *flags)["sessions"]}["a"]
        assert (a["state"], a["behind"]) == ("idle", True), (flags, a)
    # Claude Code's own word for a turn over with a background shell still running.
    reg = json.loads((registry / f"{me}.json").read_text())
    (registry / f"{me}.json").write_text(json.dumps({**reg, "status": "shell"}))
    a = {s["id"]: s for s in run(home, "--brief")["sessions"]}["a"]
    assert (a["state"], a["behind"]) == ("idle", True), a
    (registry / f"{me}.json").write_text(json.dumps(reg))
    # A background task reporting back opens a new turn.
    with log_a.open("a") as f:
        f.write(json.dumps({"type": "user", "origin": {"kind": "task-notification"},
                            "message": {"content": "<task-notification>done</task-notification>"}}) + "\n")
    a = {s["id"]: s for s in run(home)["sessions"]}["a"]
    assert (a["state"], a["behind"]) == ("working", False), a
    log_a.write_text(before)

    # A background job its state file calls done is finished, though its process lives on.
    (registry / f"{sleeper.pid}.json").write_text(json.dumps(
        {"pid": sleeper.pid, "procStart": started(sleeper.pid), "status": "idle", "sessionId": "sess-b",
         "kind": "bg", "jobId": "job1", "statusUpdatedAt": (NOW - 60) * 1000}))
    (home / ".claude/jobs/job1").mkdir(parents=True)
    (home / ".claude/jobs/job1/state.json").write_text(json.dumps(
        {"state": "done", "detail": "**merged** the PR\nmore", "fan": [{"kind": "shell", "label": "sleep 600", "doneAt": 1}], "tokens": 5}))
    b = {s["id"]: s for s in run(home)["sessions"]}["b"]
    assert (b["state"], b["background"], b["job"]) == ("done", True, {"state": "done", "detail": "merged the PR", "tasks": [], "tokens": 5}), b
    # Hooks name it by its transcript's id.
    assert b["sid"] == "sess-b", b
    # Finished a while ago, it is left out altogether.
    (registry / f"{sleeper.pid}.json").write_text(json.dumps(
        {"pid": sleeper.pid, "procStart": started(sleeper.pid), "status": "idle", "sessionId": "sess-b",
         "kind": "bg", "jobId": "job1", "statusUpdatedAt": (NOW - 20 * 60) * 1000}))
    assert "b" not in {s["id"] for s in run(home)["sessions"]}
    sleeper.kill()


    # A sign-in token refreshed after that session says the subscription ended.
    def signed(plan, refreshed):
        claims = {"https://api.openai.com/auth": {"chatgpt_plan_type": plan}}
        body = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
        stamp = datetime.datetime.fromtimestamp(refreshed, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.123456789Z")
        (home / ".codex/auth.json").write_text(json.dumps({
            "auth_mode": "chatgpt", "last_refresh": stamp, "tokens": {"access_token": f"h.{body}.sig"}}))

    # A Codex session's own account: its title, the command it ran, and its context.
    (home / ".codex/session_index.jsonl").write_text(json.dumps({"id": "y", "thread_name": "Review the CV"}) + "\n")
    today = home / f".codex/sessions/{datetime.date.fromtimestamp(NOW):%Y/%m/%d}"
    today.mkdir(parents=True)
    log = today / "rollout-y.jsonl"
    log.write_text("\n".join(json.dumps(r) for r in [
        {"type": "session_meta", "payload": {"id": "y", "cwd": "/home/u/cv"}},
        {"type": "event_msg", "payload": {"type": "task_started"}},
        {"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"text": "Check the page"}]}},
        {"type": "response_item", "payload": {"type": "custom_tool_call", "name": "exec",
                                              "input": "text(await tools.exec_command({cmd:`pdftoppm cv.pdf page`}))"}},
        {"type": "event_msg", "payload": {"type": "token_count", "info": {
            "last_token_usage": {"input_tokens": 51680}, "model_context_window": 258400}}},
    ]) + "\n")
    touch(log, NOW - 30)
    y = {s["id"]: s for s in run(home)["sessions"]}["y"]
    assert (y["name"], y["state"], y["prompt"], y["context"]) == ("Review the CV", "working", "Check the page", 20), y
    assert y["doing"]["text"] == "pdftoppm cv.pdf page" and y["doing"]["kind"] == "run", y["doing"]
    # Quiet for an hour with no Codex open in its folder: it was closed.
    touch(log, NOW - 3600)
    assert "y" not in {s["id"] for s in run(home)["sessions"]}
    # A Codex still open there keeps it, idle.
    log.write_text(log.read_text().replace("/home/u/cv", str(home)))
    touch(log, NOW - 3600)
    opened = subprocess.Popen(["bash", "-c", "exec -a codex bash -c 'sleep 60; :'"], cwd=home, start_new_session=True)
    while not pathlib.Path(f"/proc/{opened.pid}/cmdline").read_bytes().startswith(b"codex"):
        pass
    try:
        y = {s["id"]: s for s in run(home)["sessions"]}["y"]
        assert y["state"] == "idle", y
    finally:
        os.killpg(opened.pid, 9)

    signed("free", NOW - 86400)
    assert run(home)["codex"]["paid"] is False
    # An older token loses to the newer session log.
    signed("free", NOW - 3 * 86400)
    assert run(home)["codex"]["paid"] is True
    # Signed in with an API key instead: no plan to go by, so the log decides.
    (home / ".codex/auth.json").write_text(json.dumps({"auth_mode": "apikey"}))
    assert run(home)["codex"]["paid"] is True

print("quiet-shell agents.py: ok")
