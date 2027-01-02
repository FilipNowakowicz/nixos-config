"""digest.py reads sessions from every project, skips scratch ones, files each
under its project, and keeps every project within its share of the digest.

usage: python3 agent-learning-digest.py PATH/TO/digest.py
"""

import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

DIGEST = sys.argv[1]


def claude(path, cwd, prompt, failures=0):
    """A Claude transcript: one prompt, `failures` failing Bash calls."""
    path.parent.mkdir(parents=True, exist_ok=True)
    recs = [{"type": "user", "cwd": cwd, "message": {"role": "user", "content": prompt}}]
    for i in range(failures):
        recs.append({
            "type": "assistant", "cwd": cwd,
            "message": {"content": [{"type": "tool_use", "id": f"t{i}", "name": "Bash", "input": {"command": f"make {i}"}}]},
        })
        recs.append({
            "type": "user", "cwd": cwd,
            "message": {"content": [{"type": "tool_result", "tool_use_id": f"t{i}", "is_error": True, "content": "Exit code 2 " + "x" * 200}]},
        })
    path.write_text("\n".join(json.dumps(r) for r in recs) + "\n")


def codex(path, cwd, prompt, **meta):
    path.parent.mkdir(parents=True, exist_ok=True)
    recs = [
        {"type": "session_meta", "payload": {"cwd": cwd, **meta}},
        {"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": prompt}]}},
    ]
    path.write_text("\n".join(json.dumps(r) for r in recs) + "\n")


def run(home, *extra):
    out = subprocess.run(
        [sys.executable, "-I", DIGEST, "--repo", f"{home}/nix",
         "--worktrees", f"{home}/.local/share/worktrees/nix", "--home", str(home),
         "--claude-projects", f"{home}/.claude/projects", "--codex-sessions", f"{home}/.codex/sessions",
         "--since", str(time.time() - 3600), *extra],
        check=True, capture_output=True, text=True,
    )
    return out.stdout


def projects(digest):
    return [line.split(" (")[0][len("# Project "):] for line in digest.splitlines() if line.startswith("# Project ")]


def check(cond, what, digest):
    if not cond:
        sys.stderr.write(f"FAIL: {what}\n--- digest ---\n{digest}\n")
        sys.exit(1)


with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp)
    for repo in ("nix", "trading", "academic/algebra3", "internship-applications"):
        (home / repo / ".git").mkdir(parents=True)
    (home / "internship-applications" / "CoverLetter").mkdir()
    cp = home / ".claude" / "projects"
    claude(cp / "-home-nix" / "a.jsonl", f"{home}/nix", "fix the nix build", failures=1)
    claude(cp / "-home-wt" / "b.jsonl", f"{home}/.local/share/worktrees/nix/feature", "nix worktree work")
    claude(cp / "-home-trading" / "c.jsonl", f"{home}/trading", "trading backtest")
    claude(cp / "-home-cover" / "d.jsonl", f"{home}/internship-applications/CoverLetter", "cover letter")
    claude(cp / "-home-alg" / "e.jsonl", f"{home}/academic/algebra3", "algebra sheet")
    # Another repo's linked worktree counts as that repo.
    claude(cp / "-home-wt-trading" / "f.jsonl", f"{home}/.local/share/worktrees/trading/x", "trading worktree")
    # Scratch and test sessions are never read.
    claude(cp / "-tmp-scratch" / "g.jsonl", "/tmp/scratch", "SCRATCH-DIR")
    claude(cp / "-home-odd" / "h.jsonl", "/tmp/elsewhere", "TMP-CWD")
    claude(cp / "-home-state" / "i.jsonl", f"{home}/.local/state/agent-learning/runs/x", "HIDDEN-DIR")
    codex(home / ".codex" / "sessions" / "2026" / "j.jsonl", f"{home}/trading", "codex trading")
    codex(home / ".codex" / "sessions" / "2026" / "k.jsonl", "/tmp/x", "CODEX-TMP")
    # Codex's approval reviewer quotes another session and does no work itself;
    # an ordinary Codex subagent is read.
    codex(home / ".codex" / "sessions" / "2026" / "l.jsonl", f"{home}/nix", "CODEX-REVIEWER",
          source={"subagent": {"other": "guardian"}}, thread_source="guardian_review")
    codex(home / ".codex" / "sessions" / "2026" / "m.jsonl", f"{home}/nix", "codex subagent work",
          source={"subagent": {"thread_spawn": {"depth": 1}}}, thread_source="subagent")
    # Too old for this week.
    claude(cp / "-home-nix" / "old.jsonl", f"{home}/nix", "OLD-SESSION")
    old = time.time() - 30 * 86400
    os.utime(cp / "-home-nix" / "old.jsonl", (old, old))

    digest = run(home)
    found = projects(digest)
    check(found[0] == "nix", "this repo comes first", digest)
    check(set(found) == {"nix", "trading", "internship-applications", "academic/algebra3"}, f"projects: {found}", digest)
    for skipped in ("SCRATCH-DIR", "TMP-CWD", "HIDDEN-DIR", "CODEX-TMP", "CODEX-REVIEWER", "OLD-SESSION"):
        check(skipped not in digest, f"{skipped} is left out", digest)
    for kept in ("nix worktree work", "trading worktree", "codex trading", "codex subagent work", "cover letter", "algebra sheet"):
        check(kept in digest, f"{kept} is read", digest)
    check("(3 sessions" in digest.split("# Project trading")[1].splitlines()[0], "trading has 3 sessions", digest)

    only = run(home, "--only-repo")
    check(projects(only) == ["nix"], "--only-repo keeps this repo alone", only)
    check("nix worktree work" in only, "--only-repo keeps its worktrees", only)

    # Caps: other projects stop at --project-max-chars, this repo at
    # --repo-max-chars, the whole digest at --max-chars.
    for n in range(6):
        claude(cp / "-home-trading" / f"many{n}.jsonl", f"{home}/trading", f"trading many {n}", failures=2)
    capped = run(home, "--project-max-chars", "1500")
    trading = capped.split("# Project trading")[1].split("# Project ")[0]
    check(len(trading) < 1700, "trading stays within its cap", capped)
    check("left out for length" in trading.splitlines()[0], "the cut is reported", capped)
    check("fix the nix build" in capped, "this repo keeps its own, larger cap", capped)
    small = run(home, "--max-chars", "2000")
    check(len(small) < 2600, "the whole digest is bounded", small)

# Credentials are redacted; the session and its diagnostic stay.
with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp)
    (home / "nix" / ".git").mkdir(parents=True)
    cp = home / ".claude" / "projects" / "-home-nix"
    cp.mkdir(parents=True)
    cwd = f"{home}/nix"

    def bash_fail(i, cmd, out):
        return [
            {"type": "assistant", "cwd": cwd, "message": {"content": [{"type": "tool_use", "id": f"s{i}", "name": "Bash", "input": {"command": cmd}}]}},
            {"type": "user", "cwd": cwd, "message": {"content": [{"type": "tool_result", "tool_use_id": f"s{i}", "is_error": True, "content": out}]}},
        ]

    recs = [{"type": "user", "cwd": cwd, "message": {"role": "user", "content": "Use the sudo password Hx7#pq9 and the token ghp_" + "A" * 36}}]
    for i in range(3):
        recs += bash_fail(i, "printf '%s\\n' Hx7#pq9 | sudo -S -p '' tailscale debug netmap", "Exit code 1 netmap-diagnostic-error")
    (cp / "aaaa-pw-session-111111111111.jsonl").write_text("\n".join(json.dumps(r) for r in recs) + "\n")
    # Stated before the word, and used only in a command elsewhere.
    recs = [{"type": "user", "cwd": cwd, "message": {"role": "user", "content": "use the 4821 sudo password, rotate it later"}}]
    recs += bash_fail(9, "echo 9137 | sudo -S true", "Exit code 1 keyd-diagnostic-error")
    (cp / "bbbb-pw-session-222222222222.jsonl").write_text("\n".join(json.dumps(r) for r in recs) + "\n")

    digest = run(home)
    for secret in ("Hx7#pq9", "4821", "9137", "ghp_AAAA"):
        check(secret not in digest, f"{secret} is redacted", digest)
    for kept in ("111111111111", "222222222222", "netmap-diagnostic-error", "keyd-diagnostic-error", "tailscale debug netmap", "[redacted]"):
        check(kept in digest, f"{kept} is kept", digest)

# A private-key header with no END line (a clipped output) redacts its own
# block only, not the rest of the digest.
import importlib.util

spec = importlib.util.spec_from_file_location("digest", DIGEST)
digest_mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(digest_mod)
whole = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXk\n-----END OPENSSH PRIVATE KEY-----"
check(digest_mod.TOKEN_RE.sub("[redacted]", f"a {whole} b") == "a [redacted] b", "a whole key block is redacted", whole)
clipped = "Failed: -----BEGIN OPENSSH PRIVATE KEY----- b3BlbnNz\n\n## s2 useful lesson\n## s3 more"
out = digest_mod.TOKEN_RE.sub("[redacted]", clipped)
check("b3BlbnNz" not in out, "a clipped key is redacted", out)
check("## s2 useful lesson" in out and "## s3 more" in out, "later sessions survive a clipped key", out)
heading = "x -----BEGIN RSA PRIVATE KEY----- abc\n## next session"
check("## next session" in digest_mod.TOKEN_RE.sub("[redacted]", heading), "a heading ends a clipped key", heading)

# A fork's copy of its parent's history is counted once; its own work and a
# genuine retry are kept.
with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp)
    (home / "nix" / ".git").mkdir(parents=True)
    cwd = f"{home}/nix"
    sessions = home / ".codex" / "sessions" / "2026"
    sessions.mkdir(parents=True)

    def item(payload):
        return {"type": "response_item", "payload": payload}

    def call(cid, cmd, out):
        return [
            item({"type": "custom_tool_call", "call_id": cid, "input": f'exec_command({{cmd:"{cmd}"}})'}),
            item({"type": "custom_tool_call_output", "call_id": cid, "output": out}),
        ]

    root = {"type": "session_meta", "payload": {"id": "root", "session_id": "root", "cwd": cwd}}
    history = [root, item({"type": "message", "role": "user", "content": [{"type": "input_text", "text": "PARENT-ASK"}]})]
    history += call("c1", "sqlite3 db", "zsh: command not found: sqlite3")
    (sessions / "rollout-1-parent.jsonl").write_text("\n".join(json.dumps(r) for r in history) + "\n")
    for n, own in ((2, call("c2", "sqlite3 db", "zsh: command not found: sqlite3")), (3, call("c3", "make child3", "child3 error: boom"))):
        meta = {"type": "session_meta", "payload": {"id": f"child{n}", "session_id": "root", "forked_from_id": "root", "cwd": cwd}}
        recs = [meta, *history, *own]
        (sessions / f"rollout-{n}-child.jsonl").write_text("\n".join(json.dumps(r) for r in recs) + "\n")
    # Claude copies records with their uuid into a resumed session's file.
    cp = home / ".claude" / "projects" / "-home-nix"
    cp.mkdir(parents=True)
    rec = {"type": "user", "uuid": "u1", "cwd": cwd, "message": {"role": "user", "content": "CLAUDE-ASK"}}
    own = {"type": "user", "uuid": "u2", "cwd": cwd, "message": {"role": "user", "content": "CLAUDE-RESUMED"}}
    (cp / "a.jsonl").write_text(json.dumps(rec) + "\n")
    (cp / "b.jsonl").write_text(json.dumps(rec) + "\n" + json.dumps(own) + "\n")

    digest = run(home)
    check(digest.count("PARENT-ASK") == 1, "the parent's prompt is counted once", digest)
    check(digest.count("command not found: sqlite3") == 2, "the copied failure once, the genuine retry once", digest)
    check("child3 error" in digest, "the fork's own work is kept", digest)
    check(digest.count("CLAUDE-ASK") == 1 and "CLAUDE-RESUMED" in digest, "a resumed Claude session is counted once", digest)

print("agent-learning digest tests passed")
