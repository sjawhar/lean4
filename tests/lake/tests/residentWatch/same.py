#!/usr/bin/env python3
"""Compare a build of the resident process with a fresh Lake's build of a copy of the same tree.

same.py LIVE FRESH LIVE_OUT FRESH_OUT [--service] [--jobs-only]

Equal job lines (Lake.Monitor.reportJob, src/lake/Lake/Build/Run.lean: each caption with its verdict, less its
counter and time), equal outputs (every file under each tree's .lake/build and each output directory outside it that
LAKE_WATCH_OUTPUT_DIRS names, relative to the tree, with its SHA-256), and with --service equal LAKE_REMOTE_EXEC_LOG
lines (LIVE/<log> and FRESH/<log>, <log> being SAME_REMOTE_LOG, default remote.jsonl) less their times and invocation
ids. Traces, `.hash` files, stamps,
setup files and Lake's bookkeeping hold inode identities, absolute paths or times of their tree, so they are not
compared; no output byte is normalized.
"""

import collections
import hashlib
import json
import os
from pathlib import Path
import re
import sys

JOB = re.compile(
    r"^\S+ \[\d+/\d+\](?: \(Optional\))? "
    r"(Ran|Running|Reused|Reusing|Replayed|Replaying|Unpacked|Unpacking|"
    r"Fetched|Fetching|Checked|Checking|Built|Building|Canceled) (\S+)"
    r"(?: \((?:with|without) exports\))?(?: \([0-9.]+(?:ms|s)\))?$"
)
BOOKKEEPING = re.compile(
    r"(?:\.trace|\.hash|\.stamps|\.stamps\.lock|\.stamps\.tmp|\.setup\.json|\.irsetup\.json|\.rsp|\.lock|"
    r"module-times\.tsv|usage-digests[^/]*|remote-status-read\.json)$"
)
TIMES = ("wallMs", "startMs", "invocationId", "invocation")


def jobs(path):
    text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", Path(path).read_text())
    return collections.Counter(m.groups() for line in text.splitlines() if (m := JOB.fullmatch(line)))


def outputs(root):
    root = Path(root)
    dirs = [root / ".lake/build"] + [root / d for d in os.environ.get("LAKE_WATCH_OUTPUT_DIRS", "").split() if d]
    result = {}
    for d in dirs:
        for path in sorted(d.rglob("*")):
            if path.is_file() and not path.is_symlink() and not BOOKKEEPING.search(path.name):
                result[path.relative_to(root).as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
    return result


def service(path):
    rows = [json.loads(line) for line in Path(path).read_text().splitlines() if line.strip()]
    assert rows, f"empty LAKE_REMOTE_EXEC_LOG: {path}"
    for row in rows:
        for k in TIMES:
            row.pop(k, None)
    return sorted(json.dumps(row, sort_keys=True) for row in rows)


def equal(label, left, right):
    if left != right:
        raise AssertionError(f"{label} differ\nresident: {left}\nfresh: {right}")


def main():
    live, fresh, live_log, fresh_log, *flags = sys.argv[1:]
    assert set(flags) <= {"--service", "--jobs-only"}, flags
    live_jobs, fresh_jobs = jobs(live_log), jobs(fresh_log)
    equal("job captions and verdicts", live_jobs, fresh_jobs)
    live_outputs, fresh_outputs = ({}, {}) if "--jobs-only" in flags else (outputs(live), outputs(fresh))
    equal("output paths and SHA-256s", live_outputs, fresh_outputs)
    if "--service" in flags:
        log = os.environ.get("SAME_REMOTE_LOG", "remote.jsonl")
        equal("LAKE_REMOTE_EXEC_LOG lines less times", service(Path(live) / log), service(Path(fresh) / log))
    print(f"same: {sum(live_jobs.values())} job verdicts, {len(live_outputs)} output SHA-256s")


if __name__ == "__main__":
    main()
