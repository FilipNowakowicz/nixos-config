"""The repo-status skill's script finds the repos, and reports dirty files,
worktrees, merged branches (squash merges too) and PRs with their CI state;
--outside sorts the PRs in other people's repos by who has to act.

usage: python3 repo-status.py PATH/TO/status.py
"""

import json
import os
import subprocess
import sys
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

STATUS = os.path.abspath(sys.argv[1])

with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp) / "home"
    home.mkdir()
    bin_ = Path(tmp) / "bin"
    bin_.mkdir()
    env = dict(
        os.environ,
        HOME=str(home),
        XDG_STATE_HOME=str(home / ".local/state"),
        GIT_CONFIG_GLOBAL=str(Path(tmp) / "gitconfig"),
        GIT_CONFIG_NOSYSTEM="1",
        GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t",
        PATH=f"{bin_}:{os.environ['PATH']}",
    )
    env.pop("REPO_STATUS_REPOS", None)
    env.pop("AGENT_LEARNING_INBOX", None)
    Path(env["GIT_CONFIG_GLOBAL"]).write_text("[init]\n\tdefaultBranch = main\n")

    def git(cwd, *args):
        subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, env=env)

    # gh answers from files: open PRs and merged PRs per repo directory name.
    (bin_ / "gh").write_text(f"""#!/bin/sh
name=$(basename "$PWD")
case "$*" in
  "api graphql"*) cat "{tmp}/gh-outside" ;;
  *"--state open"*) cat "{tmp}/gh-open-$name" 2>/dev/null || echo '[]' ;;
  *"--state merged"*) cat "{tmp}/gh-merged-$name" 2>/dev/null || echo '[]' ;;
esac
""")
    (bin_ / "gh").chmod(0o755)

    def repo(path):
        origin = Path(tmp) / "origins" / path.name
        origin.mkdir(parents=True)
        git(origin, "init", "-q", "--bare")
        path.mkdir(parents=True)
        git(path, "init", "-q")
        git(path, "remote", "add", "origin", f"https://github.com/x/{path.name}")
        git(path, "commit", "-q", "--allow-empty", "-m", "first")
        git(path, "update-ref", "refs/remotes/origin/main", "HEAD")
        git(path, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
        return path

    nix = repo(home / "nix")
    # A branch merged by ancestry, one squash-merged (only its PR says so),
    # one with an open PR, and one just made from main.
    git(nix, "checkout", "-q", "-b", "ff-merged")
    git(nix, "commit", "-q", "--allow-empty", "-m", "ff")
    git(nix, "checkout", "-q", "main")
    git(nix, "merge", "-q", "--ff-only", "ff-merged")
    git(nix, "commit", "-q", "--allow-empty", "-m", "main moves on")
    git(nix, "update-ref", "refs/remotes/origin/main", "HEAD")
    git(nix, "checkout", "-q", "-b", "squashed")
    git(nix, "commit", "-q", "--allow-empty", "-m", "squash me")
    git(nix, "checkout", "-q", "-b", "open-work")
    git(nix, "commit", "-q", "--allow-empty", "-m", "open")
    git(nix, "checkout", "-q", "main")
    git(nix, "branch", "fresh")
    wt = home / ".local/share/worktrees/nix"
    git(nix, "worktree", "add", "-q", str(wt / "open-work"), "open-work")
    git(nix, "worktree", "add", "-q", str(wt / "squashed"), "squashed")
    (wt / "open-work" / "scratch.txt").write_text("x")
    (nix / "untracked.txt").write_text("x")
    Path(tmp, "gh-merged-nix").write_text(json.dumps([{"headRefName": "squashed"}]))
    Path(tmp, "gh-open-nix").write_text(json.dumps([{
        "number": 7, "title": "Open work", "headRefName": "open-work", "isDraft": False,
        "reviewDecision": "REVIEW_REQUIRED",
        "statusCheckRollup": [
            {"name": "merge-gate", "status": "COMPLETED", "conclusion": "FAILURE"},
            {"name": "lint", "status": "COMPLETED", "conclusion": "SUCCESS"},
            {"context": "external", "state": "PENDING"},
        ],
    }]))

    algebra = repo(home / "academic" / "algebra3")
    # Instructions and a skill only Claude Code can see.
    (algebra / "CLAUDE.md").write_text("x\n")
    (algebra / ".claude/skills/lecture").mkdir(parents=True)
    (algebra / ".claude/skills/lecture/SKILL.md").write_text("x\n")
    git(algebra, "add", "-A")
    git(algebra, "commit", "-q", "-m", "agent files")
    repo(home / "other" / "archived")
    repo(home / ".hidden")
    inbox = home / ".local/state/agent-learning/inbox"
    inbox.mkdir(parents=True)
    for n in range(3):
        (inbox / f"c{n}.yml").write_text("x")
    (inbox.parent / "other-repos.jsonl").write_text('{"repo":"trading"}\n')

    def run(*args, **extra):
        out = subprocess.run([sys.executable, STATUS, *args], cwd=home, env=dict(env, **extra),
                             capture_output=True, text=True)
        if out.returncode != 0:
            sys.exit(f"status.py failed:\n{out.stderr}")
        return out.stdout

    report = run()

    def check(cond, what):
        if not cond:
            sys.exit(f"FAIL: {what}\n--- report ---\n{report}")

    firsts = [l.split("  ")[0] for l in report.splitlines() if not l.startswith((" ", "learning"))]
    check(firsts == ["academic/algebra3", "nix"], f"repos found: {firsts}")
    check("nix  main  1 dirty (1 untracked)" in report, "dirty count")
    check("open-work (1 dirty (1 untracked), open PR)" in report, "dirty worktree with an open PR")
    check("squashed (merged, removable)" in report, "a squash-merged worktree is removable")
    check("merged, not deleted: ff-merged" in report, "a branch merged by ancestry")
    check("fresh" not in report, "a branch just made from main is not merged")
    check("PR #7 Open work [open-work] ci fail: merge-gate draft" not in report, "not a draft")
    check("PR #7 Open work [open-work] ci fail: merge-gate review required" in report, "PR line with CI state")
    check(report.rstrip().endswith("learning inbox: 3 open candidates, 1 note for other repos"), "inbox line")

    check("  agents: Codex cannot see CLAUDE.md (no AGENTS.md, no CLAUDE.md fallback); "
          "Codex cannot see skills: lecture" in report, "blind spots")
    check(report.count("agents:") == 1, "nix has no agent files, so no blind spots")

    # The global Codex fallback and shared skills clear them.
    (home / ".codex").mkdir()
    (home / ".codex/config.toml").write_text('project_doc_fallback_filenames = ["CLAUDE.md"]\n')
    (algebra / ".agents").mkdir()
    (algebra / ".claude/skills").rename(algebra / ".agents/skills")
    (algebra / ".claude/skills").symlink_to("../.agents/skills")
    report = run(str(algebra))
    check("agents:" not in report, "fallback and linked skills leave nothing to flag")
    (algebra / "AGENTS.md").write_text("y\n")
    report = run(str(algebra))
    check("Codex reads AGENTS.md, not CLAUDE.md" in report, "separate AGENTS.md")
    (algebra / "CLAUDE.md").write_text("@AGENTS.md\n")
    report = run(str(algebra))
    check("agents:" not in report, "CLAUDE.md importing AGENTS.md")
    git(algebra, "checkout", "-q", "--", "CLAUDE.md")
    (algebra / "AGENTS.md").unlink()

    def ago(days):
        return (datetime.now(timezone.utc) - timedelta(days=days, hours=1)).strftime("%Y-%m-%dT%H:%M:%SZ")

    def said(login, days, kind="User"):
        return {"at": ago(days), "author": {"login": login, "__typename": kind}}

    def outside_pr(number, comments=(), reviews=(), checks=(), suites=(), committer="me", **extra):
        return {
            "number": number, "title": "T", "createdAt": ago(9), "isDraft": False, "mergeable": "MERGEABLE",
            "reviewDecision": None, "repository": {"nameWithOwner": "them/x"},
            "comments": {"nodes": list(comments)}, "reviews": {"nodes": list(reviews)},
            "commits": {"nodes": [{"commit": {"at": ago(5), "author": {"user": {"login": committer}}}}]},
            "head": {"nodes": [{"commit": {
                "statusCheckRollup": {"contexts": {"nodes": list(checks)}} if checks else None,
                "checkSuites": {"nodes": [{"conclusion": c, "checkRuns": {"totalCount": n}} for c, n in suites]},
            }}]},
            **extra,
        }

    def done(conclusion):
        return {"status": "COMPLETED", "conclusion": conclusion}

    Path(tmp, "gh-outside").write_text(json.dumps({"data": {"viewer": {"login": "me"}, "search": {
        "pageInfo": {"hasNextPage": False, "endCursor": None},
        "nodes": [
            # Answered by a commit; held workflows have a suite but no runs.
            outside_pr(1, comments=[said("ann", 6)], suites=[("ACTION_REQUIRED", 0), ("SUCCESS", 3)]),
            outside_pr(2, comments=[said("helper", 1, "Bot"), said("k8s-ci-robot", 1)],
                       checks=[done("SUCCESS"), done("SKIPPED"), done("FAILURE"), done("ACTION_REQUIRED"),
                               {"status": "IN_PROGRESS", "conclusion": None}, {"state": "PENDING"}]),
            outside_pr(3, comments=[said("me", 4)], reviews=[said("bob", 2)],
                       mergeable="CONFLICTING", reviewDecision="CHANGES_REQUESTED"),
            # A maintainer's push is not our answer.
            outside_pr(4, comments=[said("cat", 6)], committer="cat"),
            outside_pr(5, comments=[said("dan", 3), said("me", 2)]),
        ]}}}))
    report = run("--outside")
    check(report.splitlines() == [
        "WAITS ON US  them/x#3  T  open 9d  bob wrote 2d ago  CONFLICT  changes requested  ci none",
        "WAITS ON US  them/x#4  T  open 9d  cat wrote 6d ago  no review decision  ci none",
        "them/x#1  T  open 9d  no review decision  ci 1 awaiting approval",
        "them/x#2  T  open 9d  no review decision  ci 1 failed, 2 running, 1 awaiting approval, 2 passed  2 new from bots",
        "them/x#5  T  open 9d  no review decision  ci none",
        "5 open outside, 2 waiting on us",
    ], "PRs in other people's repos")

    report = run(REPO_STATUS_REPOS=str(home / "academic" / "algebra3"))
    check(report.startswith("academic/algebra3  main  ") and "nix" not in report, "override list")

print("repo-status tests passed")
