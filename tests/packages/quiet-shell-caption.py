"""Check caption.py against a made-up Claude session: a transcript that grows, a
registry entry whose status changes, and the end of its process."""

import json
import os
import pathlib
import subprocess
import sys
import tempfile

script = sys.argv[1]


def start_of(pid):
    return pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[19]


def say(*content, **more):
    return {"type": "assistant", "message": {"content": list(content), **more}}


def text(words):
    return {"type": "text", "text": words}


with tempfile.TemporaryDirectory() as tmp:
    home = pathlib.Path(tmp)
    log = home / ".claude/projects/p/abc-1.jsonl"
    entry = home / ".claude/sessions/1.json"
    log.parent.mkdir(parents=True)
    entry.parent.mkdir(parents=True)
    # Stands in for the chat's client, so its end can be tested.
    chat = subprocess.Popen(["sleep", "600"])

    def status(word, **more):
        new = entry.with_suffix(".new")
        new.write_text(json.dumps({"pid": chat.pid, "procStart": start_of(chat.pid), "sessionId": "abc-1",
                                   "cwd": "/x", "name": "Fix it", "status": word, **more}))
        new.replace(entry)

    def write(*records):
        # In one go, as a reader must never see half of it as a change of its own.
        with log.open("a") as f:
            f.write("".join(json.dumps(r) + "\n" for r in records))

    write({"type": "user", "message": {"content": "fix the page"}},
          say(text("**Reloading** the [page](http://x).\n\n```\ncode\n```\n- one"),
              {"type": "tool_use", "name": "mcp__agent-desktop__desktop_click", "input": {}}))
    status("busy")
    env = {"HOME": tmp, "PATH": os.environ.get("PATH", ""), "PYTHONDONTWRITEBYTECODE": "1"}
    # The first pid is a server or command the client started, which is no client.
    follow = subprocess.Popen([sys.executable, script, str(os.getpid()), str(chat.pid)],
                              env=env, stdout=subprocess.PIPE, text=True)

    def until(**wanted):
        for line in follow.stdout:
            got = json.loads(line)
            if all(got.get(k) == v for k, v in wanted.items()):
                return got
        raise AssertionError(f"ended without {wanted}")

    try:
        got = until(state="working")
        assert got["said"] == "Reloading the page.\n• one", got
        assert got["doing"]["tool"] == "mcp__agent-desktop__desktop_click", got
        assert (got["sid"], got["name"], got["question"]) == ("abc-1", "Fix it", ""), got

        # Looking at the screen puts a large picture in the transcript, more than
        # agents.py reads of its end; what was said before it stays.
        picture = {"type": "image", "source": {"data": "x" * 1_200_000}}
        look = {"type": "tool_use", "name": "mcp__agent-desktop__desktop_screenshot", "input": {}}
        write(say(text("Looking.")), say(look))
        until(state="working", said="Looking.")
        write({"type": "user", "message": {"content": [{"type": "tool_result", "content": [picture]}]}})
        while (got := until(state="working"))["doing"]["kind"] != "think":
            pass
        assert got["said"] == "Looking.", got
        write(say(look))
        while (got := until(state="working"))["doing"]["kind"] == "think":
            pass
        assert got["said"] == "Looking.", got

        # A short note filed in place of the message counts; reasoning does not.
        write(say({"type": "thinking", "thinking": ""}, {"type": "thinking", "thinking": "Found it, fixing."}))
        until(state="working", said="Found it, fixing.")
        write(say({"type": "thinking", "thinking": "hm " * 300}), say(look))
        assert until(state="working")["said"] == "Found it, fixing."

        # A command shows by its description, never as raw shell.
        for args, shown in (({"command": "cd /x"}, ""), ({"command": "cd /x", "description": "Look around"}, "Look around")):
            write(say({"type": "tool_use", "name": "Bash", "input": args}))
            while (doing := until(state="working")["doing"])["tool"] != "Bash":
                pass
            assert doing["text"] == shown, doing

        write({"type": "user", "message": {"content": [{"type": "tool_result"}]}},
              say({"type": "tool_use", "name": "AskUserQuestion", "input": {"questions": [
                  {"question": "Which account?", "options": [{"label": "Work"}, {"label": "Home"}]}]}}))
        status("waiting", waitingFor="input needed")
        got = until(state="waiting", question="Which account?")
        assert got["options"] == ["Work", "Home"], got

        # Answered. The turn is over although something in the background runs on.
        write({"type": "user", "message": {"content": [{"type": "tool_result"}]}},
              say(text("All done."), stop_reason="end_turn"))
        status("busy")
        got = until(state="idle", said="All done.")
        assert got["question"] == "" and got["options"] == [], got

        chat.kill()
        chat.wait()
        until(state="gone")
        assert follow.wait(5) == 0
    finally:
        chat.kill()
        follow.kill()

    out = subprocess.run([sys.executable, script, "1"], env=env, capture_output=True, text=True, timeout=10, check=True)
    assert json.loads(out.stdout) == {"state": "gone"}, out

print("ok")
