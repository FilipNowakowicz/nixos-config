"""Compact status of the user's git repos, for an agent to read.

usage: python3 status.py [--fetch] [--stale-days N] [REPO...]
       python3 status.py --outside

Repos are the given paths, else those in $REPO_STATUS_REPOS (separated by
colons or whitespace), else every git checkout at most two levels under the
home folder, skipping hidden directories and ~/other. Per repo it prints the
branch and dirty files, linked worktrees (dirty, merged, stale or missing),
local branches that are merged but not deleted, and open pull requests with
their CI state from `gh`, and what one agent cannot see: instructions or
skills that only Claude Code or only Codex reads. The last line counts the
learning inbox.

Read-only: it never deletes, prunes or checks anything out. --fetch runs
`git fetch --prune` first so "merged" and "behind" are current.

--outside prints something else: the user's open pull requests in other
people's repos, one line each, those waiting on the user first.
"""

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

HOME = Path(os.path.expanduser("~"))
SKIP = {"other"}


def git(repo, *args):
    out = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    return out.stdout.strip() if out.returncode == 0 else None


def discover():
    found = []
    for first in sorted(HOME.iterdir()):
        if first.name.startswith(".") or first.name in SKIP or not first.is_dir():
            continue
        if (first / ".git").exists():
            found.append(first)
            continue
        try:
            children = sorted(first.iterdir())
        except OSError:
            continue
        found += [c for c in children if not c.name.startswith(".") and c.is_dir() and (c / ".git").exists()]
    return found


def default_branch(repo):
    ref = git(repo, "symbolic-ref", "--short", "refs/remotes/origin/HEAD")
    if ref:
        return ref
    for name in ("origin/main", "origin/master", "main", "master"):
        if git(repo, "rev-parse", "--verify", "--quiet", name):
            return name
    return None


def dirty(path):
    out = git(path, "status", "--porcelain")
    if out is None:
        return "?"
    lines = [l for l in out.splitlines() if l]
    if not lines:
        return ""
    untracked = sum(l.startswith("??") for l in lines)
    return f"{len(lines)} dirty" + (f" ({untracked} untracked)" if untracked else "")


def gh_json(repo, *args):
    if not shutil.which("gh"):
        return None
    try:
        out = subprocess.run(["gh", *args], cwd=repo, capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if out.returncode != 0:
        return None
    try:
        return json.loads(out.stdout or "null")
    except ValueError:
        return None


def ci(rollup):
    if not rollup:
        return "no checks"
    failed, pending = [], 0
    for c in rollup:
        state = (c.get("conclusion") or c.get("state") or "").upper()
        status = (c.get("status") or "").upper()
        if state in ("FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE"):
            failed.append(c.get("name") or c.get("context") or "?")
        elif state in ("", "PENDING", "EXPECTED") or status in ("IN_PROGRESS", "QUEUED", "PENDING", "WAITING"):
            pending += 1
    if failed:
        return "fail: " + ", ".join(sorted(set(failed))[:4])
    return f"pending ({pending})" if pending else "pass"


def clip(text, n=60):
    return text if len(text) <= n else text[: n - 1] + "…"


def age_days(repo, ref):
    stamp = git(repo, "log", "-1", "--format=%ct", ref)
    return int((time.time() - int(stamp)) / 86400) if stamp else None


def codex_reads_claude_md(repo):
    """Codex reads AGENTS.md; CLAUDE.md only through project_doc_fallback_filenames."""
    for config in (repo / ".codex/config.toml", HOME / ".codex/config.toml"):
        try:
            text = config.read_text()
        except OSError:
            continue
        if re.search(r'^project_doc_fallback_filenames\s*=.*"CLAUDE\.md"', text, re.M):
            return True
    return False


def skill_names(path):
    try:
        return {p.name for p in path.iterdir() if (p / "SKILL.md").is_file()}
    except OSError:
        return set()


def blind_spots(repo):
    """What only one agent can see. Claude Code reads CLAUDE.md (which may
    import @AGENTS.md) and .claude/skills; Codex reads AGENTS.md, CLAUDE.md as
    a configured fallback, and .agents/skills."""
    gaps = []
    claude_md, agents_md = repo / "CLAUDE.md", repo / "AGENTS.md"
    if claude_md.is_file() and agents_md.is_file():
        same = claude_md.resolve() == agents_md.resolve()
        imports = re.search(r"^@AGENTS\.md\s*$", claude_md.read_text(errors="replace"), re.M)
        if not same and not imports:
            gaps.append("Codex reads AGENTS.md, not CLAUDE.md (import it: CLAUDE.md = @AGENTS.md)")
    elif claude_md.is_file() and not codex_reads_claude_md(repo):
        gaps.append("Codex cannot see CLAUDE.md (no AGENTS.md, no CLAUDE.md fallback)")
    elif agents_md.is_file():
        gaps.append("Claude cannot see AGENTS.md (add CLAUDE.md = @AGENTS.md)")

    claude_dir, codex_dir = repo / ".claude/skills", repo / ".agents/skills"
    if not (claude_dir.exists() and codex_dir.exists() and claude_dir.resolve() == codex_dir.resolve()):
        claude, codex = skill_names(claude_dir), skill_names(codex_dir)
        if claude - codex:
            gaps.append(f"Codex cannot see skills: {', '.join(sorted(claude - codex))} (move to .agents/skills, link .claude/skills)")
        if codex - claude:
            gaps.append(f"Claude cannot see skills: {', '.join(sorted(codex - claude))} (link .claude/skills to ../.agents/skills)")
    return gaps


def report(repo, fetch, stale_days):
    name = str(repo.relative_to(HOME)) if repo.is_relative_to(HOME) else str(repo)
    if fetch:
        git(repo, "fetch", "--quiet", "--prune")
    branch = git(repo, "branch", "--show-current") or "(detached)"
    base = default_branch(repo)
    head = [name, branch, dirty(repo) or "clean"]
    if base and branch != "(detached)":
        upstream = git(repo, "rev-parse", "--abbrev-ref", "@{upstream}")
        if upstream:
            counts = git(repo, "rev-list", "--left-right", "--count", f"{upstream}...HEAD")
            if counts:
                behind, ahead = counts.split()
                if ahead != "0":
                    head.append(f"ahead {ahead}")
                if behind != "0":
                    head.append(f"behind {behind}")
    lines = ["  ".join(head)]
    gaps = blind_spots(repo)
    if gaps:
        lines.append("  agents: " + "; ".join(gaps))

    # Squash merges leave no ancestry, so a branch also counts as merged when
    # its PR was merged, or its upstream was deleted after a merge.
    prs = gh_json(repo, "pr", "list", "--state", "open", "--limit", "30",
                  "--json", "number,title,headRefName,isDraft,statusCheckRollup,reviewDecision")
    merged_prs = gh_json(repo, "pr", "list", "--state", "merged", "--limit", "100", "--json", "headRefName")
    merged_heads = {p["headRefName"] for p in merged_prs or []}
    open_heads = {p["headRefName"] for p in prs or []}
    ancestry = set()
    if base:
        out = git(repo, "branch", "--format=%(refname:short)", "--merged", base)
        ancestry = set(out.splitlines()) if out else set()
    gone = set()
    out = git(repo, "for-each-ref", "--format=%(refname:short)\t%(upstream:track)", "refs/heads")
    for row in (out or "").splitlines():
        ref, _, track = row.partition("\t")
        if track == "[gone]":
            gone.add(ref)
    base_name = base.split("/", 1)[-1] if base else ""
    base_tip = git(repo, "rev-parse", base) if base else None

    def merged(b):
        if b == base_name or b in open_heads:
            return False
        # A branch just made from the base is in it too, but holds no work yet.
        fresh = b in ancestry and git(repo, "rev-parse", b) == base_tip
        return (b in ancestry and not fresh) or b in merged_heads or b in gone

    worktrees, wt_branches = [], set()
    out = git(repo, "worktree", "list", "--porcelain") or ""
    for block in out.split("\n\n")[1:]:  # the first is the main checkout
        fields = dict(l.split(" ", 1) if " " in l else (l, "") for l in block.splitlines())
        path = fields.get("worktree", "?")
        b = fields.get("branch", "").removeprefix("refs/heads/")
        wt_branches.add(b)
        notes = []
        if "prunable" in fields or not os.path.isdir(path):
            notes.append("missing, prunable")
        else:
            d = dirty(path)
            if d:
                notes.append(d)
            if b and merged(b):
                notes.append("merged" + ("" if d else ", removable"))
            elif b not in open_heads:
                days = age_days(repo, b or path)
                if days is not None and days >= stale_days:
                    notes.append(f"stale {days}d, no PR")
            if b in open_heads:
                notes.append("open PR")
        label = Path(path).name + (f" [{b}]" if b and b != Path(path).name else "")
        worktrees.append(label + (f" ({', '.join(notes)})" if notes else ""))
    if worktrees:
        lines.append("  worktrees: " + "; ".join(worktrees))

    locals_ = (git(repo, "branch", "--format=%(refname:short)") or "").splitlines()
    leftover = [b for b in locals_ if b != branch and b not in wt_branches and merged(b)]
    if leftover:
        lines.append(f"  merged, not deleted: {', '.join(leftover[:12])}" + (f" (+{len(leftover) - 12})" if len(leftover) > 12 else ""))

    if prs is None:
        if git(repo, "remote", "get-url", "origin") and "github.com" in (git(repo, "remote", "get-url", "origin") or ""):
            lines.append("  PRs: unknown (gh unavailable)")
    else:
        for p in prs:
            bits = [f"#{p['number']}", clip(p["title"]), f"[{p['headRefName']}]", "ci " + ci(p.get("statusCheckRollup"))]
            if p.get("isDraft"):
                bits.append("draft")
            review = (p.get("reviewDecision") or "").lower().replace("_", " ")
            if review:
                bits.append(review)
            lines.append("  PR " + " ".join(bits))
    return lines


# Small pages: GitHub gives up on a query after about 10 seconds, and 50 of these took that long.
OUTSIDE_QUERY = """query($after: String) {
  viewer { login }
  search(query: "is:pr is:open archived:false author:@me -user:@me", type: ISSUE, first: 15, after: $after) {
    pageInfo { hasNextPage endCursor }
    nodes { ... on PullRequest {
      number title createdAt isDraft mergeable reviewDecision
      repository { nameWithOwner }
      comments(last: 20) { nodes { at: createdAt author { login __typename } } }
      reviews(last: 20) { nodes { at: submittedAt author { login __typename } } }
      commits(last: 10) { nodes { commit { at: committedDate author { user { login } } } } }
      head: commits(last: 1) { nodes { commit {
        statusCheckRollup { contexts(first: 100) { nodes {
          ... on CheckRun { status conclusion }
          ... on StatusContext { state }
        } } }
        checkSuites(first: 50) { nodes { conclusion checkRuns { totalCount } } }
      } } }
    } }
  }
}"""


def is_bot(author):
    # Some bots are ordinary accounts, known only by their name.
    return author["__typename"] == "Bot" or bool(re.search(r"(^|[-_])bot([-_]|$)|robot$", author["login"], re.I))


def outside_ci(commit):
    states = [c.get("conclusion") or c.get("state") or "PENDING"
              for c in (commit.get("statusCheckRollup") or {"contexts": {"nodes": []}})["contexts"]["nodes"]]
    # A workflow held for a maintainer's approval, or one that could not start,
    # has a suite but no check runs, so the rollup leaves it out.
    states += [s["conclusion"] for s in commit["checkSuites"]["nodes"]
               if s["conclusion"] in ("ACTION_REQUIRED", "STARTUP_FAILURE") and not s["checkRuns"]["totalCount"]]
    counts = {"failed": 0, "running": 0, "awaiting approval": 0, "passed": 0}
    for state in states:
        if state == "ACTION_REQUIRED":
            counts["awaiting approval"] += 1
        elif state in ("SUCCESS", "NEUTRAL", "SKIPPED"):
            counts["passed"] += 1
        elif state in ("PENDING", "EXPECTED"):
            counts["running"] += 1
        else:
            counts["failed"] += 1
    return ", ".join(f"{n} {what}" for what, n in counts.items() if n) or "none"


def outside():
    """The user's open PRs in other people's repos. A PR waits on the user when
    a person's comment or review is newer than the user's last one or commit."""
    prs, after = [], None
    while True:
        page = gh_json(HOME, "api", "graphql", "-f", f"query={OUTSIDE_QUERY}", *(["-f", f"after={after}"] if after else []))
        if page is None:
            return None
        me, search = page["data"]["viewer"]["login"], page["data"]["search"]
        prs += search["nodes"]
        if not search["pageInfo"]["hasNextPage"]:
            break
        after = search["pageInfo"]["endCursor"]

    def when(stamp):
        return datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()

    def days(stamp):
        return f"{int((time.time() - when(stamp)) / 86400)}d"

    waiting, rest = [], []
    for p in sorted(prs, key=lambda p: when(p["createdAt"])):
        ours, others = [p["createdAt"]], []
        for c in p["commits"]["nodes"]:
            # An unlinked commit email has no user; a known other login is a maintainer's push.
            user = c["commit"]["author"]["user"]
            if not user or user["login"] == me:
                ours.append(c["commit"]["at"])
        for c in p["comments"]["nodes"] + p["reviews"]["nodes"]:
            author = c["author"] or {"login": "ghost", "__typename": "User"}
            if not c["at"]:  # a review not submitted yet
                continue
            if author["login"] == me:
                ours.append(c["at"])
            else:
                others.append((c["at"], author))
        # GitHub's UTC stamps sort as text.
        new = [(at, a) for at, a in others if at > max(ours)]
        people = sorted((at, a["login"]) for at, a in new if not is_bot(a))
        bots = sum(is_bot(a) for _, a in new)
        bits = [f"{p['repository']['nameWithOwner']}#{p['number']}", clip(p["title"], 50), f"open {days(p['createdAt'])}"]
        if people:
            bits.insert(0, "WAITS ON US")
            bits.append(f"{people[-1][1]} wrote {days(people[-1][0])} ago")
        if p["isDraft"]:
            bits.append("draft")
        if p["mergeable"] != "MERGEABLE":
            bits.append("CONFLICT" if p["mergeable"] == "CONFLICTING" else "conflict unknown")
        bits.append((p["reviewDecision"] or "no review decision").lower().replace("_", " "))
        bits.append("ci " + outside_ci(p["head"]["nodes"][0]["commit"]))
        if bots:
            bits.append(f"{bots} new from bots")
        (waiting if people else rest).append("  ".join(bits))
    return waiting + rest + [f"{len(prs)} open outside, {len(waiting)} waiting on us"]


def inbox():
    state = Path(os.environ.get("XDG_STATE_HOME") or HOME / ".local/state") / "agent-learning"
    box = Path(os.environ.get("AGENT_LEARNING_INBOX") or state / "inbox")
    if not box.is_dir():
        return None
    count = len(list(box.glob("*.yml")))
    notes = state / "other-repos.jsonl"
    pending = sum(1 for l in notes.read_text().splitlines() if l.strip()) if notes.is_file() else 0
    line = f"learning inbox: {count} open candidate{'s' * (count != 1)}"
    return line + (f", {pending} note{'s' * (pending != 1)} for other repos" if pending else "")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("repos", nargs="*")
    ap.add_argument("--fetch", action="store_true", help="git fetch --prune each repo first")
    ap.add_argument("--stale-days", type=int, default=14)
    ap.add_argument("--outside", action="store_true", help="only list the user's open PRs in other people's repos")
    args = ap.parse_args()

    if args.outside:
        lines = outside()
        if lines is None:
            return "outside PRs: unknown (gh missing, offline or refused)"
        print("\n".join(lines))
        return 0

    given = args.repos or re.split(r"[:\s]+", os.environ.get("REPO_STATUS_REPOS", "").strip())
    repos = [Path(os.path.expanduser(r)).resolve() for r in given if r] or discover()
    repos = [r for r in repos if (r / ".git").exists()]
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        results = list(pool.map(lambda r: report(r, args.fetch, args.stale_days), repos))
    for lines in results:
        print("\n".join(lines))
    line = inbox()
    if line:
        print(line)


if __name__ == "__main__":
    sys.exit(main())
