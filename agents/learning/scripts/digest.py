"""Digest recent Claude Code and Codex sessions across projects for the miner.

usage: python3 -I digest.py --repo PATH [--worktrees DIR] [--since EPOCH]
                           [--max-chars N] [--repo-max-chars N]
                           [--project-max-chars N] [--only-repo] > digest.md

Sessions from every project the agents worked in are read: each project
directory under ~/.claude/projects and every Codex session, except those
started under /tmp (scratch and test sessions) or in a hidden directory of
the home folder, and Codex's approval-reviewer transcripts, which only quote
another session. Each session is filed under its project: the git checkout
its working directory is in, with linked worktrees
(~/.local/share/worktrees/<repo>/<name>) counted as their repo. --repo is
this repo; its sessions and those in --worktrees are labelled with its name.
--only-repo keeps only those, as the digest did before it read other projects.

Per session it keeps only what a lesson can come from: what the user asked or
corrected, tool calls that failed, commands repeated three or more times, hook
blocks, and the size of the session (calls, output tokens). Assistant prose and
successful tool output are left out. Sessions with the most friction come
first. This repo may fill --repo-max-chars and any other project
--project-max-chars, so one busy repo cannot crowd out the rest; the whole
digest stops at --max-chars (near 40k tokens). The
output is grouped by project, so the miner can tell a lesson for this repo
from one for every repo or for another repo alone.

Likely credentials are kept from the miner: a value piped into `sudo -S`, a
word with a digit or symbol near "password" or "passphrase", and well-known
token formats are replaced by [redacted] wherever they appear in the digest.
A letters-only password stated in prose alone is not caught. Events a forked or
resumed session copied from another transcript (same Claude record uuid, same
Codex call_id, or the same message under the same Codex root session) are kept
only in the first transcript read, so a parent's history is not counted again
in every fork.

Only the standard library is used, so the script runs with `python3 -I`.
"""

import argparse
import collections
import json
import os
import re
import sys
import time
from pathlib import Path

FAIL_RE = re.compile(
    r"(exit code:? [1-9]|\"exit_code\":[1-9]|Process exited with code [1-9]|Exit code [1-9]"
    r"|command not found|No such file or directory|Traceback|error:)",
    re.IGNORECASE,
)
# Text an agent harness injects as a "user" message rather than the person.
INJECTED = (
    "<",
    "# AGENTS.md",
    "Caveat:",
    "[Request interrupted",
    "This session is being continued",
    "Base directory for this skill",
)
REDACTED = "[redacted]"
# PASS in `echo PASS | sudo -S` or `printf '%s\n' PASS | sudo -S -p '' ...`.
SUDO_STDIN_RE = re.compile(
    r"\b(?:echo|printf)\s+(?:(['\"])%s[^'\"]*\1\s+)?(['\"]?)([^\s'\"|;&$]{3,})\2\s*\|\s*sudo\b"
    r"[^|;&\n]*?\s(?:-S|--stdin)\b"
)
PASSWORD_WORD_RE = re.compile(r"(?i)\b(?:password|passwd|passphrase|passcode)\b")
# Well-known token formats and private-key blocks.
TOKEN_RE = re.compile(
    r"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_\w{20,}|sk-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}"
    r"|AGE-SECRET-KEY-1[0-9A-Z]{20,}|xox[abprs]-[\w-]{10,})"
    r"|-----BEGIN [A-Z ]*PRIVATE KEY-----.*?"
    # A clipped key has no END line: stop at a blank line or the next heading
    # instead of swallowing the rest of the digest.
    r"(?:-----END [A-Z ]*PRIVATE KEY-----|(?=\n\s*\n|\n#)|\Z)",
    re.DOTALL,
)


def clip(text, n):
    text = " ".join(str(text).split())
    return text if len(text) <= n else text[: n - 1] + "…"


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(
            part.get("text", "") for part in content if isinstance(part, dict)
        )
    return ""


def piped_to_sudo(text):
    return {m.group(3) for m in SUDO_STDIN_RE.finditer(text)}


def stated_passwords(prompt):
    """Words with a digit or symbol within four words of "password" in what
    the user wrote."""
    found = set()
    words = prompt.split()
    for i, word in enumerate(words):
        if not PASSWORD_WORD_RE.search(word):
            continue
        for near in words[max(0, i - 4) : i + 5]:
            near = near.strip(".,;:?!\"'`()[]{}")
            if len(near) >= 4 and re.search(r"[0-9!@#$%^&*]", near) and not PASSWORD_WORD_RE.search(near):
                found.add(near)
    return found


def redact(text, secrets):
    text = TOKEN_RE.sub(REDACTED, text)
    for value in sorted(secrets, key=len, reverse=True):
        text = re.sub(rf"(?<![A-Za-z0-9]){re.escape(value)}(?![A-Za-z0-9])", REDACTED, text)
    return text


class Inherited:
    """Whether an event was already read from another transcript: forks and
    resumed sessions copy their parent's history, which would otherwise be
    counted once per copy."""

    def __init__(self):
        self.owner = {}

    def __call__(self, key, path):
        return bool(key and key[-1]) and self.owner.setdefault(key, path) != path


def read_jsonl(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try:
                    yield json.loads(line)
                except ValueError:
                    continue
    except OSError:
        return


class Session:
    def __init__(self, agent, path):
        self.agent, self.path = agent, path
        self.cwd = ""
        self.project = ""
        self.title = ""
        self.prompts, self.failures, self.hooks = [], [], []
        self.commands = collections.Counter()
        self.calls = 0
        self.output_tokens = 0

    def friction(self):
        repeated = sum(1 for n in self.commands.values() if n >= 3)
        return 3 * len(self.failures) + 2 * len(self.hooks) + repeated + len(self.prompts) // 3

    def render(self):
        out = [
            f"## {self.agent} session {Path(self.path).stem[-12:]} ({self.title or 'untitled'})",
            f"cwd: {self.cwd}; tool calls: {self.calls}; output tokens: {self.output_tokens}",
        ]
        if self.prompts:
            out.append("User said:")
            out += [f"- {p}" for p in self.prompts[:8]]
        if self.failures:
            out.append("Failed tool calls:")
            out += [f"- {f}" for f in self.failures[:10]]
        repeated = [(c, n) for c, n in self.commands.most_common(5) if n >= 3]
        if repeated:
            out.append("Repeated commands:")
            out += [f"- {n}x {clip(c, 160)}" for c, n in repeated]
        if self.hooks:
            out.append("Hook messages:")
            out += [f"- {h}" for h in self.hooks[:5]]
        return "\n".join(out)


def claude_session(path, inherited):
    s = Session("claude", path)
    pending = {}
    for rec in read_jsonl(path):
        kind = rec.get("type")
        s.cwd = rec.get("cwd") or s.cwd
        if kind == "ai-title":
            s.title = clip(rec.get("aiTitle") or rec.get("title") or "", 80)
        if rec.get("isSidechain") or inherited(("claude", rec.get("uuid")), path):
            continue
        msg = rec.get("message") or {}
        content = msg.get("content")
        if kind == "assistant":
            s.output_tokens += (msg.get("usage") or {}).get("output_tokens", 0) or 0
            for part in content if isinstance(content, list) else []:
                if part.get("type") != "tool_use":
                    continue
                s.calls += 1
                inp = part.get("input") or {}
                summary = inp.get("command") or inp.get("file_path") or inp.get("pattern") or ""
                pending[part.get("id")] = f"{part.get('name')}: {clip(summary, 160)}"
                if part.get("name") == "Bash" and inp.get("command"):
                    s.commands[inp["command"].strip()] += 1
        elif kind == "user":
            if rec.get("isMeta"):
                text = text_of(content)
                if "hook" in text.lower() and not text.startswith("Base directory"):
                    s.hooks.append(clip(text, 240))
                continue
            if isinstance(content, str) or (
                isinstance(content, list)
                and all(p.get("type") == "text" for p in content if isinstance(p, dict))
            ):
                text = text_of(content).strip()
                if text and not text.startswith(INJECTED):
                    s.prompts.append(clip(text, 500))
                continue
            for part in content if isinstance(content, list) else []:
                if part.get("type") != "tool_result":
                    continue
                body = text_of(part.get("content"))
                if part.get("is_error") or FAIL_RE.search(body[:2000]):
                    call = pending.get(part.get("tool_use_id"), "?")
                    s.failures.append(f"{call} -> {clip(body, 240)}")
    return s


def is_codex_reviewer(meta):
    """Codex's automatic approval reviewer files a transcript of its own per
    reviewed session: a prompt quoting that session, and no work."""
    source = meta.get("source")
    subagent = source.get("subagent") if isinstance(source, dict) else None
    return meta.get("thread_source") == "guardian_review" or (
        isinstance(subagent, dict) and subagent.get("other") == "guardian"
    )


def codex_session(path, wanted, inherited):
    s = Session("codex", path)
    last, root = "?", None
    for rec in read_jsonl(path):
        kind, p = rec.get("type"), rec.get("payload") or {}
        if kind == "session_meta":
            # A fork repeats its parent's session_meta; the first one is its own.
            if root is None:
                if is_codex_reviewer(p):
                    return None
                root = p.get("session_id") or p.get("id") or str(path)
                s.cwd = p.get("cwd", "")
            if not wanted(s.cwd):
                return None
        elif kind == "event_msg" and p.get("type") == "token_count":
            usage = ((p.get("info") or {}).get("total_token_usage") or {})
            s.output_tokens = usage.get("output_tokens", s.output_tokens) or s.output_tokens
        elif kind == "response_item":
            t = p.get("type")
            if p.get("call_id"):
                key = ("codex-call", p["call_id"])
            elif t == "message":
                key = ("codex-msg", root, p.get("role"), text_of(p.get("content")))
            else:
                key = None
            if inherited(key, path):
                continue
            if t == "message" and p.get("role") == "user":
                text = text_of(p.get("content")).strip()
                if text and not text.startswith(INJECTED):
                    s.prompts.append(clip(text, 500))
            elif t in ("custom_tool_call", "function_call"):
                s.calls += 1
                arg = p.get("input") or p.get("arguments") or ""
                for cmd in re.findall(r'cmd:\s*"((?:[^"\\]|\\.)*)"', str(arg)) or [str(arg)]:
                    s.commands[clip(cmd, 300)] += 1
                last = clip(arg, 160)
            elif t in ("custom_tool_call_output", "function_call_output"):
                out = p.get("output")
                body = out if isinstance(out, str) else text_of(out)
                if "blocked by PreToolUse hook" in body:
                    s.hooks.append(clip(body[body.find("blocked by"):], 240))
                elif FAIL_RE.search(body[:4000]):
                    s.failures.append(f"{last} -> {clip(body, 240)}")
    return s if s.cwd else None


def under(path, root):
    return path == root or path.startswith(root + "/")


class Projects:
    """Names the project a working directory belongs to, or None to skip it."""

    def __init__(self, home, repo, worktrees, only_repo):
        self.home = home.rstrip("/")
        self.repo = repo.rstrip("/")
        self.worktrees = worktrees.rstrip("/")
        self.only_repo = only_repo
        self.repo_name = Path(self.repo).name
        self.worktree_root = f"{self.home}/.local/share/worktrees"
        self.cache = {}

    def __call__(self, cwd):
        cwd = (cwd or "").rstrip("/")
        if cwd not in self.cache:
            self.cache[cwd] = self.name(cwd)
        return self.cache[cwd]

    def name(self, cwd):
        if not cwd:
            return None
        if under(cwd, self.repo) or (self.worktrees and under(cwd, self.worktrees)):
            return self.repo_name
        if self.only_repo:
            return None
        if under(cwd, self.worktree_root) and cwd != self.worktree_root:
            return cwd[len(self.worktree_root) + 1 :].split("/")[0]
        if not under(cwd, self.home):
            return None if under(cwd, "/tmp") else cwd
        if cwd == self.home:
            return "~"
        rel = cwd[len(self.home) + 1 :].split("/")
        if rel[0].startswith("."):
            return None
        # The git checkout it is in, when the directory still exists.
        for depth in range(len(rel), 0, -1):
            if os.path.exists(os.path.join(self.home, *rel[:depth], ".git")):
                return "/".join(rel[:depth])
        # Gone: a directory of repos (~/academic) names the repo inside it.
        if len(rel) > 1 and not os.path.exists(os.path.join(self.home, rel[0], ".git")):
            return "/".join(rel[:2])
        return rel[0]


def select(sessions, cap, total_max):
    """Most friction first, at most cap(project) characters per project."""
    used, kept, left_out = collections.Counter(), [], collections.Counter()
    total = 0
    for s in sorted(sessions, key=Session.friction, reverse=True):
        n = len(s.render()) + 1
        if used[s.project] + n > cap(s.project) or total + n > total_max:
            left_out[s.project] += 1
            continue
        used[s.project] += n
        total += n
        kept.append(s)
    return kept, left_out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--worktrees", default="")
    ap.add_argument("--since", type=float, default=time.time() - 7 * 86400)
    ap.add_argument("--max-chars", type=int, default=160_000)
    ap.add_argument("--repo-max-chars", type=int, default=90_000)
    ap.add_argument("--project-max-chars", type=int, default=30_000)
    ap.add_argument("--only-repo", action="store_true")
    ap.add_argument("--home", default=os.path.expanduser("~"))
    ap.add_argument("--claude-projects", default=os.path.expanduser("~/.claude/projects"))
    ap.add_argument("--codex-sessions", default=os.path.expanduser("~/.codex/sessions"))
    args = ap.parse_args()

    project_of = Projects(args.home, args.repo, args.worktrees, args.only_repo)
    inherited = Inherited()

    def recent(path):
        try:
            return path.stat().st_mtime >= args.since
        except OSError:
            return False

    sessions = []
    projects = Path(args.claude_projects)
    if projects.is_dir():
        for d in sorted(projects.iterdir()):
            # Claude names a project directory after its path with / and .
            # replaced by -; scratch sessions under /tmp are not work.
            if d.is_dir() and not d.name.startswith("-tmp-"):
                sessions += [claude_session(f, inherited) for f in sorted(d.glob("*.jsonl")) if recent(f)]
    codex = Path(args.codex_sessions)
    if codex.is_dir():
        for f in sorted(codex.rglob("*.jsonl")):
            if recent(f):
                # Rollout names start with their time, so a parent is read
                # before its forks.
                s = codex_session(f, lambda cwd: project_of(cwd) is not None, inherited)
                if s:
                    sessions.append(s)

    for s in sessions:
        s.project = project_of(s.cwd)
    sessions = [s for s in sessions if s.project and (s.prompts or s.failures)]
    kept, left_out = select(
        sessions,
        lambda p: args.repo_max_chars if p == project_of.repo_name else args.project_max_chars,
        args.max_chars,
    )

    counts = collections.Counter(s.project for s in sessions)
    # This repo first, then the rest by how many sessions they had.
    order = sorted(counts, key=lambda p: (p != project_of.repo_name, -counts[p], p))
    out = [
        f"# Agent session digest since {time.strftime('%Y-%m-%d', time.localtime(args.since))}\n"
        f"{len(sessions)} sessions ({sum(s.agent == 'claude' for s in sessions)} Claude, "
        f"{sum(s.agent == 'codex' for s in sessions)} Codex) in {len(counts)} projects; "
        f"this repo is {project_of.repo_name}. Most friction first within each project.\n"
    ]
    for project in order:
        mine = [s for s in kept if s.project == project]
        note = f", {left_out[project]} lower-friction left out for length" if left_out[project] else ""
        out.append(f"# Project {project} ({counts[project]} sessions{note})\n")
        out += [s.render() + "\n" for s in mine]
    text = "\n".join(out)
    secrets = piped_to_sudo(text)
    for s in sessions:
        for cmd in s.commands:
            secrets |= piped_to_sudo(cmd)
        for prompt in s.prompts:
            secrets |= piped_to_sudo(prompt) | stated_passwords(prompt)
    sys.stdout.write(redact(text, secrets))


if __name__ == "__main__":
    main()
