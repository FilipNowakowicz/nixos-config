"""The repo-status skill's script finds the repos, and reports dirty files,
worktrees, merged branches (squash merges too) and PRs with their CI state.

usage: python3 repo-status.py PATH/TO/status.py
"""

import json
import os
import subprocess
import sys
import tempfile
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

    repo(home / "academic" / "algebra3")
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

    report = run(REPO_STATUS_REPOS=str(home / "academic" / "algebra3"))
    check(report.startswith("academic/algebra3  main  clean\n") and "nix" not in report, "override list")

print("repo-status tests passed")
