"""Tests .agents/scripts/ci-failure on made-up logs: ci-failure.py <script>."""

import pathlib
import subprocess
import sys
import tempfile

STAMP = "2026-12-19T21:29:48.1234567Z "


def log(job, *lines):
    return "".join(f"{job}\tUNKNOWN STEP\t{STAMP}{line}\n" for line in lines)


def run(text):
    with tempfile.TemporaryDirectory() as tmp:
        path = pathlib.Path(tmp, "log")
        path.write_text(text)
        return subprocess.run(
            [sys.executable, sys.argv[1], "--log", str(path)], check=True, capture_output=True, text=True
        ).stdout


block = [
    "\x1b[31;1merror:^[[0m Cannot build '/nix/store/aaa-vm-test-run-shell.drv'.",
    "       Reason: builder failed with exit code 1.",
    "       Last 2 log lines:",
    "       > the test failed here",
    "       For full logs, run:",
    "         nix log /nix/store/aaa-vm-test-run-shell.drv",
]
out = run(
    log(
        "builder",
        "copying path '/nix/store/bbb-libgpg-error-1.61' from cache",
        "FAIL shell-smoke (exit 1)",
        *block,
        *block,
        "error: Cannot build '/nix/store/ccc-depends-on-it.drv'.",
        "       Reason: 1 dependency failed.",
        "##[error]Process completed with exit code 1.",
        "Post job cleanup.",
    )
    + log("merge-gate", "FAIL: builder expected success, got failure", "##[error]Process completed")
)
assert "### builder\nFAIL shell-smoke (exit 1)\nerror: Cannot build '/nix/store/aaa" in out, out
assert out.count("> the test failed here") == 1, out
for noise in ("libgpg-error", "depends-on-it", "merge-gate", "cleanup", "\x1b", "^[", STAMP.strip()):
    assert noise not in out, (noise, out)

# No failed build: the last lines before the error, not the clean-up after it.
out = run(
    log("lint", "##[group]Run shellcheck", "env:", "##[endgroup]", *(f"line {i}" for i in range(100)), "SC2148 (error): add a shebang", "##[error]exit 1", "Post job cleanup.")
)
assert "SC2148 (error)" in out and "line 99" in out and "env:" not in out, out
assert "line 50\n" not in out and "cleanup" not in out, out

assert "no failed job log" in run("")
