"""Stop hook of the builder subagent (agents/subagents/builder.md): checks its
report before the lead reads it.

- Every `PR <url> | CI <state> | head <sha>` block has all its fields.
- GitHub has that head, and "CI pass" means every check finished and passed.
- A build server job named in a proof that "passes now" is done, when the
  server is already up; this never boots it.

If something is wrong it blocks once with the reasons. The next stop
(stop_hook_active) always passes, so it cannot loop. What could not be asked is
said, not held against the report. gh's own output is never repeated.

usage: builder-report-check < hook-input.json
"""

import json
import os
import re
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

FIELDS = ("does", "proof", "untested", "risk", "on merge")
PR_LINE = re.compile(r"PR (https://github\.com/[\w.-]+/[\w.-]+/pull/\d+)\s*\|\s*CI ([^|]+)\|\s*head ([0-9a-f]{7,40})\b")
JOB = re.compile(r"on-worker job ([\w.-]*\w)")


def check_pr(url, claim, head):
    """Returns (problems, notes)."""
    try:
        out = subprocess.run(["gh", "pr", "view", url, "--json", "headRefOid,statusCheckRollup"],
                             capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return [], [f"{url} not checked: GitHub did not answer"]
    if out.returncode != 0:
        if "Could not resolve to a" in out.stderr:
            return [f"{url}: GitHub has no such pull request"], []
        return [], [f"{url} not checked: GitHub could not be reached or refused"]
    pr = json.loads(out.stdout)
    problems = []
    if not pr["headRefOid"].startswith(head):
        problems.append(f"{url}: the head on GitHub is {pr['headRefOid'][:12]}, not {head[:12]}")
    if re.match(r"(pass|green|success)", claim, re.I):
        running, latest = [], {}
        for c in sorted(pr["statusCheckRollup"], key=lambda c: c.get("startedAt") or ""):
            name, state = c.get("name") or c.get("context"), c.get("conclusion") or c.get("state")
            if state in (None, "", "PENDING", "EXPECTED"):
                running.append(name)
            else:  # one that finished twice counts by its latest run
                latest[c.get("workflowName"), name] = state
        failed = [name for (_, name), state in latest.items() if state not in ("SUCCESS", "NEUTRAL", "SKIPPED")]
        if failed:
            problems.append(f"{url}: CI did not pass: {', '.join(failed[:5])}")
        if running:
            problems.append(f"{url}: CI is still running: {', '.join(running[:5])}")
        if not latest and not running:
            problems.append(f"{url}: no CI check has reported, so CI is none, not pass")
    return problems, []


def check_jobs(names):
    on_worker, timeout = shutil.which("on-worker"), shutil.which("timeout")
    if not names or not on_worker or not timeout:
        return [], [f"build server job {n} not checked" for n in names]
    # `on-worker status` starts the VM when it cannot tell that it is off. It
    # needs gcloud or nix for that, so it gets a PATH without them.
    out = subprocess.run([timeout, "8", on_worker, "status"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, env={**os.environ, "PATH": "/var/empty"})
    if out.returncode != 0:
        return [], [f"build server job {n} not checked: the server is off or unreachable" for n in names]
    states = dict(line.split()[:2] for line in out.stdout.splitlines()[1:] if len(line.split()) > 1)
    return [f"build server job {n} is {states.get(n, 'unknown there')}, not done"
            for n in names if states.get(n) != "done"], []


def check(report):
    lines = [line.strip(" \t-*") for line in re.sub(r"[`*]", "", report).splitlines()]
    starts = [i for i, line in enumerate(lines) if line.startswith("PR http")]
    if not starts:
        if any(re.match(r"no PR: *\S", line, re.I) for line in lines):
            return [], []
        return ["no `PR <url> | CI <state> | head <sha>` line; without a pull request write `no PR: <reason>`"], []
    problems, prs, jobs = [], [], set()
    for start, end in zip(starts, starts[1:] + [len(lines)]):
        block = lines[start:end]
        match = PR_LINE.match(block[0])
        if match:
            prs.append(match.groups())
        else:
            problems.append(f"this line is not `PR <url> | CI <state> | head <sha>`: {block[0][:120]}")
        missing = [f for f in FIELDS if not any(re.match(rf"{f}: *\S", line, re.I) for line in block)]
        if missing:
            problems.append(f"{block[0].split()[1]}: missing {', '.join(missing)}")
        for line in block:
            if line.lower().startswith("proof:") and re.search(r"passes now:? y", line, re.I):
                jobs.update(JOB.findall(line))
    with ThreadPoolExecutor() as pool:
        results = [pool.submit(check_pr, *pr) for pr in prs] + [pool.submit(check_jobs, sorted(jobs))]
        found = [r.result() for r in results]
    return problems + [p for ps, _ in found for p in ps], [n for _, ns in found for n in ns]


def main():
    event = json.load(sys.stdin)
    if event.get("agent_type") != "builder" or event.get("stop_hook_active"):
        return
    if event.get("permission_mode") == "auto":
        # There the report goes through the SubagentHandback tool instead.
        print(json.dumps({"systemMessage": "builder report not checked: auto mode"}))
        return
    problems, notes = check(event.get("last_assistant_message") or "")
    if problems:
        reason = "Your report does not hold up:\n" + "\n".join(f"- {p}" for p in problems)
        reason += "\nFix the work or the report, then send the whole report again. This check does not repeat."
        print(json.dumps({"decision": "block", "reason": reason}))
    elif notes:
        print(json.dumps({"systemMessage": "builder report: " + "; ".join(notes)}))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:  # a broken check must not hold the agent
        print(json.dumps({"systemMessage": f"builder report not checked: {type(error).__name__}"}))
