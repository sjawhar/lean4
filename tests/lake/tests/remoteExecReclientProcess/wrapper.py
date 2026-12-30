#!/usr/bin/env python3
"""Wrap the reclient test stand-in to stop at the probe or at an in-flight action."""
import os
from pathlib import Path
import subprocess
import sys
import time


def await_file(path):
    deadline = time.monotonic() + 20
    while not path.exists():
        if time.monotonic() >= deadline:
            raise RuntimeError(f"timed out waiting for {path}")
        time.sleep(0.01)


work = Path(os.environ["RECLIENT_TEST_DIR"])
mode = os.environ["RECLIENT_TEST_MODE"]
real = work / "real" / "rewrapper"
args = sys.argv[1:]
is_probe = "--command_id=verify Lean toolchain" in args
if is_probe and mode == "recheck":
    (work / "probe-ready").touch()
    await_file(work / "probe-release")
if is_probe and mode in ("missing", "denied"):
    status = subprocess.call([real, *args])
    if status == 0:
        if mode == "missing":
            Path(sys.argv[0]).unlink()
        else:
            Path(sys.argv[0]).chmod(0o644)
    sys.exit(status)
if not is_probe and mode in ("exit126", "exit127"):
    code = int(mode.removeprefix("exit"))
    print(f"rewrapper fixture exiting {code}", file=sys.stderr)
    sys.exit(code)
if not is_probe and mode == "timer":
    staging = Path.cwd().parent.parent
    (work / "staging-dir").write_text(str(staging))
    pid = os.getpid()
    if not Path(f"/proc/{pid}").is_dir():
        raise RuntimeError(f"could not read the live wrapper's /proc/{pid}")
    (work / "child-ready").write_text(str(pid))
    await_file(work / "timer-failed")
    if not staging.is_dir():
        raise RuntimeError("Lake removed the action's staging directory while rewrapper was running")
    status = subprocess.call([real, *args])
    if not staging.is_dir():
        raise RuntimeError("Lake removed the action's staging directory before rewrapper exited")
    sys.exit(status)
os.execv(real, [str(real), *args])
