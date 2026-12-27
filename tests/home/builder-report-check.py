"""The builder subagent's report check blocks a report that GitHub or the build
server contradicts, once, and never blocks on what it cannot ask.

usage: python3 builder-report-check.py PATH/TO/builder-report-check.py
"""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

CHECK = os.path.abspath(sys.argv[1])
HEAD = "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678"
URL = "https://github.com/me/x/pull/7"

GOOD = f"""PR {URL} | CI pass | head {HEAD[:8]}
does: one thing
proof: test_x; failed before y; passes now y; on-worker job x-tests
untested: none
risk: a.py:3
on merge: none
"""


def run_of(name, conclusion="SUCCESS", started="2026-01-01T00:00:00Z"):
    return {"name": name, "workflowName": "ci", "conclusion": conclusion, "startedAt": started}


with tempfile.TemporaryDirectory() as tmp:
    bin_ = Path(tmp) / "bin"
    bin_.mkdir()
    for name, body in {
        "gh": f'cat "{tmp}/gh-out"; cat "{tmp}/gh-err" >&2; exit "$(cat "{tmp}/gh-exit")"',
        # The real one could start the VM if it found gcloud.
        "on-worker": 'command -v gcloud && exit 9\n'
                     f'while read -r line; do echo "$line"; done <"{tmp}/jobs"\nread -r rc <"{tmp}/jobs-exit"; exit "$rc"',
        "gcloud": "exit 0",
    }.items():
        (bin_ / name).write_text(f"#!/bin/sh\n{body}\n")
        (bin_ / name).chmod(0o755)

    def stop(report, checks=(run_of("build"),), head=HEAD, err="", job="done", worker_exit=0, **event):
        Path(tmp, "gh-out").write_text("" if err else json.dumps({"headRefOid": head, "statusCheckRollup": list(checks)}))
        Path(tmp, "gh-err").write_text(err)
        Path(tmp, "gh-exit").write_text("1" if err else "0")
        Path(tmp, "jobs").write_text(f"JOB STATE STARTED COMMAND\nx-tests {job} 2026-01-01 00:00 pytest\n")
        Path(tmp, "jobs-exit").write_text(f"{worker_exit}\n")
        event = {"agent_type": "builder", "stop_hook_active": False, "last_assistant_message": report, **event}
        out = subprocess.run([sys.executable, CHECK], input=json.dumps(event), capture_output=True, text=True,
                             env=dict(os.environ, PATH=f"{bin_}:{os.environ['PATH']}"))
        if out.returncode != 0 or out.stderr:
            sys.exit(f"hook failed ({out.returncode}): {out.stderr}")
        return json.loads(out.stdout or "{}")

    def passes(what, out):
        if out:
            sys.exit(f"FAIL: {what}: expected silence, got {out}")

    def blocks(what, out, *texts):
        if out.get("decision") != "block" or not all(t in out["reason"] for t in texts):
            sys.exit(f"FAIL: {what}: expected a block naming {texts}, got {out}")

    def notes(what, out, text):
        if "decision" in out or text not in out.get("systemMessage", ""):
            sys.exit(f"FAIL: {what}: expected a note with {text!r}, got {out}")

    passes("agrees", stop(GOOD))
    passes("agrees, in markdown", stop(GOOD.replace("does:", "- **does:**").replace(HEAD[:8], f"`{HEAD}`")))
    passes("a failure that a later run fixed", stop(GOOD, [run_of("build", "FAILURE"), run_of("build", started="2026-01-02T00:00:00Z")]))
    passes("an honest failure", stop(GOOD.replace("CI pass", "CI fail"), [run_of("build", "FAILURE")]))
    passes("no pull request, with a reason", stop("no PR: blocked, the test needs a decision"))
    passes("another agent", stop("done", agent_type="scout"))

    blocks("disagrees on the head", stop(GOOD, head="f" * 40), "the head on GitHub is ffff")
    blocks("disagrees on CI", stop(GOOD, [run_of("lint"), run_of("build", "FAILURE")]), "did not pass: build")
    blocks("still running", stop(GOOD, [run_of("lint"), run_of("build", "", None)]), "still running: build")
    blocks("no checks", stop(GOOD, []), "CI is none")
    blocks("no such pull request", stop(GOOD, err="GraphQL: Could not resolve to a PullRequest"), "no such pull request")
    blocks("missing fields", stop(GOOD.replace("risk: a.py:3\n", "").replace("untested: none", "untested:")), "missing untested, risk")
    blocks("malformed line", stop(GOOD.replace(" | head ", " ")), "this line is not")
    blocks("no report", stop("All done!"), "no PR: <reason>")
    blocks("a failed job", stop(GOOD, job="failed(1)"), "x-tests is failed(1)")

    passes("second attempt", stop("All done!", stop_hook_active=True))
    out = stop(GOOD, err="dial tcp: token=hunter2")
    notes("offline", out, "GitHub could not be reached")
    if "hunter2" in json.dumps(out):
        sys.exit("FAIL: gh's own output was repeated")
    notes("build server off", stop(GOOD, worker_exit=1), "server is off or unreachable")
    notes("broken input", stop(None, last_assistant_message=5), "not checked")

print("builder-report-check tests passed")
