#!/usr/bin/env python3
"""Follow the one chat that is using the screen, for the caption (Caption.qml).

usage: caption.py PID...

The pids are the process that asked Agent Desktop for the screen and its parents
(`client_pids` in its events), so one of them is the chat's own client. Prints
one JSON line now and whenever something changes: what the chat last said, what
it is doing, whether it waits on the person and with which question. Reads the
same files as agents.py; a transcript is read again only once it has grown.
Ends with {"state": "gone"} when that client is no longer running, or at once
when none of the pids is one.
"""

import json
import os
import pathlib
import re
import sys
import time

import agents

EVERY = 0.7
WORDS = 700


def plain(text, size=WORDS):
    """An agent's Markdown as plain lines: no decoration, code blocks or tables."""
    lines, fenced = [], False
    for line in text.splitlines():
        if line.lstrip().startswith("```"):
            fenced = not fenced
            continue
        if fenced or line.lstrip().startswith("|"):
            continue
        line = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", line)
        line = re.sub(r"\*\*|__|`", "", line)
        line = re.sub(r"^\s*(#+|>)\s*", "", line)
        line = re.sub(r"^\s*[-*]\s+", "• ", line).strip()
        if line:
            lines.append(line)
    out = "\n".join(lines)
    return out if len(out) <= size else out[:size].rstrip() + "…"


def words(entries):
    """What the agent last wrote since the person's last prompt, in full, and the
    question it is asking, if its last tool call is one still unanswered; and how
    the agent described its last command."""
    said, question, options, described = "", "", [], ""
    for r in entries:
        if r.get("isSidechain"):
            continue
        content = (r.get("message") or {}).get("content")
        if r.get("type") == "user":
            question, options = "", []
            if agents.said(content) and not agents.automatic(r):
                said = ""
        elif r.get("type") == "assistant" and isinstance(content, list):
            for c in content:
                if not isinstance(c, dict):
                    continue
                if c.get("type") == "text" and c.get("text", "").strip():
                    said = plain(c["text"])
                elif c.get("type") == "tool_use":
                    described = str((c.get("input") or {}).get("description") or "")
                    if c.get("name") != "AskUserQuestion":
                        continue
                    asked = (c.get("input") or {}).get("questions")
                    asked = [q for q in asked if isinstance(q, dict)] if isinstance(asked, list) else []
                    question = "\n".join(str(q.get("question") or "") for q in asked)
                    # With several questions their options would run together.
                    if len(asked) == 1 and isinstance(asked[0].get("options"), list):
                        options = [str(o.get("label") or "") for o in asked[0]["options"] if isinstance(o, dict)]
    return said, question, options, described


def readable(doing, described=""):
    """What it is doing, with a command's description in place of the command."""
    return doing | {"text": described} if doing and doing["kind"] == "run" else doing


class Claude:
    """A Claude Code session, by its registry entry's pid."""

    def __init__(self, home, pid):
        self.home, self.pid = home, pid
        self.read = None
        self.seen = None

    def look(self):
        known = agents.registry(self.home / ".claude/sessions").get(self.pid)
        if not known:
            return {"state": "gone"}
        sid = known.get("sessionId") or ""
        log = agents.transcript(self.home / ".claude/projects", sid)
        mark = (log, log.stat().st_size) if log else None
        if self.seen is None or mark != self.read:
            entries = agents.records(log) if log else []
            self.seen, self.read = (agents.activity(entries), words(entries)), mark
        act, (said, question, options, described) = self.seen
        status = known.get("status")
        state = {"waiting": "waiting", "idle": "idle", "shell": "idle"}.get(status, "working")
        # Still "busy" while something it started in the background runs on.
        if state == "working" and act["ended"]:
            state = "idle"
        waiting = state == "waiting"
        return {
            "tool": "claude", "sid": sid, "cwd": known.get("cwd") or "",
            "name": known.get("name") or "", "state": state, "said": said,
            "question": question if waiting else "", "options": options if waiting else [],
            "waiting": (known.get("waitingFor") or "") if waiting else "",
            "doing": readable(act["doing"], described), "asked": act["asked"],
        }


class Codex:
    """A Codex session: its program's folder, then the newest log from there."""

    def __init__(self, home, pid, cwd):
        self.root = pathlib.Path(os.environ.get("CODEX_HOME") or home / ".codex") / "sessions"
        self.pid, self.cwd, self.log = pid, cwd, None
        self.started = agents.process_start(pid)

    def find(self):
        for log in agents.codex_logs(self.root, time.time()):
            try:
                with log.open() as f:
                    meta = json.loads(f.readline()).get("payload") or {}
            except (OSError, ValueError, AttributeError):
                continue
            if meta.get("cwd") == self.cwd:
                return log, str(meta.get("id") or "")
        return None

    def look(self):
        if agents.process_start(self.pid) != self.started:
            return {"state": "gone"}
        self.log = self.log or self.find()
        base = {"tool": "codex", "sid": "", "cwd": self.cwd, "name": "", "state": "working", "said": "",
                "question": "", "options": [], "waiting": "", "doing": None, "asked": None}
        if not self.log:
            return base
        log, sid = self.log
        act = agents.codex_activity(agents.tail(log))
        return base | {"sid": sid, "said": act["said"], "doing": readable(act["doing"]), "asked": act["asked"],
                       "state": "idle" if act["open"] is False else "working"}


def client(home, pids):
    """The chat's client among these processes, or None."""
    known = agents.registry(home / ".claude/sessions")
    for pid in pids:
        if pid in known:
            return Claude(home, pid)
        try:
            argv = pathlib.Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")[:2]
            if any(os.path.basename(a) in (b"codex", b"codex.js") for a in argv):
                return Codex(home, pid, os.readlink(f"/proc/{pid}/cwd"))
        except OSError:
            continue
    return None


def main():
    home = pathlib.Path(os.environ.get("HOME", "/nonexistent"))
    chat = client(home, [int(a) for a in sys.argv[1:]])
    before = None
    while True:
        try:
            now = chat.look() if chat else {"state": "gone"}
        except OSError:
            now = before  # a file replaced while being read; look again
        if now != before:
            print(json.dumps(now), flush=True)
            before = now
        if now and now["state"] == "gone":
            return
        time.sleep(EVERY)


if __name__ == "__main__":
    try:
        main()
    except (BrokenPipeError, KeyboardInterrupt):
        pass
