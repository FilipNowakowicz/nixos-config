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


def codex(path, cwd, prompt):
    path.parent.mkdir(parents=True, exist_ok=True)
    recs = [
        {"type": "session_meta", "payload": {"cwd": cwd}},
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
    # Too old for this week.
    claude(cp / "-home-nix" / "old.jsonl", f"{home}/nix", "OLD-SESSION")
    old = time.time() - 30 * 86400
    os.utime(cp / "-home-nix" / "old.jsonl", (old, old))

    digest = run(home)
    found = projects(digest)
    check(found[0] == "nix", "this repo comes first", digest)
    check(set(found) == {"nix", "trading", "internship-applications", "academic/algebra3"}, f"projects: {found}", digest)
    for skipped in ("SCRATCH-DIR", "TMP-CWD", "HIDDEN-DIR", "CODEX-TMP", "OLD-SESSION"):
        check(skipped not in digest, f"{skipped} is left out", digest)
    for kept in ("nix worktree work", "trading worktree", "codex trading", "cover letter", "algebra sheet"):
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

print("agent-learning digest tests passed")
