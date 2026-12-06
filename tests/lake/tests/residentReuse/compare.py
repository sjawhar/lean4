#!/usr/bin/env python3
"""LINUX-2856: compare job verdicts, raw output SHA-256s, and optional service log lines.

Monitor syntax: Lake.Monitor.reportJob in src/lake/Lake/Build/Run.lean.
Artifact kinds: ModuleOutputArtifacts in src/lake/Lake/Build/ModuleArtifacts.lean.
Stamps, traces, hash sidecars, and compiler setup files are build bookkeeping, not
output artifacts: they hold inode identities or absolute paths of the two trees.
No output bytes are normalized before hashing.
"""

import collections
import hashlib
import json
from pathlib import Path
import re
import sys


JOB = re.compile(
    r"^\S+ \[\d+/\d+\](?: \(Optional\))? "
    r"(Ran|Running|Reused|Reusing|Replayed|Replaying|Unpacked|Unpacking|"
    r"Fetched|Fetching|Checked|Checking|Built|Building|Canceled) (\S+)"
    r"(?: \((?:with|without) exports\))?(?: \([0-9.]+(?:ms|s)\))?$"
)
ARTIFACT = re.compile(
    r"(?:\.olean(?:\.server|\.private)?|\.ilean|\.ir(?:\.sig)?|\.c|\.bc|"
    r"\.(?:c\.|bc\.)?o(?:\.export|\.noexport)?|\.so|\.dylib|\.dll|\.a|"
    r"\.ltar|\.usepack|\.usage|\.resolved|\.usekey)$"
)


def jobs(path):
    text = Path(path).read_text()
    text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", text)
    return collections.Counter(m.groups() for line in text.splitlines() if (m := JOB.fullmatch(line)))


def outputs(root):
    build = Path(root) / ".lake/build"
    result = {}
    for path in sorted(build.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(build).as_posix()
        if ARTIFACT.search(rel):
            result[rel] = hashlib.sha256(path.read_bytes()).hexdigest()
        elif not (rel.endswith((".trace", ".hash", ".stamps", ".stamps.lock", ".setup.json", ".irsetup.json",
                                ".rsp"))):
            raise AssertionError(f"unclassified build file: {path}")
    return result


def service(path):
    # The log's only times are ModuleLine.wallMs and ModuleLine.startMs; all other
    # fields, including verdicts, digests, signals, and resource limits must match.
    rows = [json.loads(line) for line in Path(path).read_text().splitlines() if line.strip()]
    assert rows, f"empty LAKE_REMOTE_EXEC_LOG: {path}"
    for row in rows:
        assert "wallMs" in row and "startMs" in row, row
        del row["wallMs"], row["startMs"]
    keys = [(r["kind"], r["target"]) for r in rows]
    assert len(keys) == len(set(keys)), f"duplicate service lines: {path}"
    assert {r["target"] for r in rows if r["kind"] == "lean"} == {"P", "P.A", "P.B"}, rows
    return sorted(json.dumps(row, sort_keys=True) for row in rows)


def equal(label, left, right):
    if left != right:
        raise AssertionError(f"{label} differ\nresident: {left}\nreference: {right}")


def main():
    live, reference, live_log, reference_log, *flags = sys.argv[1:]
    assert set(flags) <= {"--service", "--failed"}, flags
    live_jobs, reference_jobs = jobs(live_log), jobs(reference_log)
    assert live_jobs, "parity parsed no job verdicts"
    equal("job captions and verdicts", live_jobs, reference_jobs)
    live_outputs, reference_outputs = outputs(live), outputs(reference)
    # Lake clears a module's outputs before it compiles it, so a failed build (`--failed`) can leave none.
    assert live_outputs or "--failed" in flags, "parity compared no output artifacts"
    equal("output paths and SHA-256s", live_outputs, reference_outputs)
    if "--service" in flags:
        equal("LAKE_REMOTE_EXEC_LOG lines less times", service(Path(live) / "remote.jsonl"),
              service(Path(reference) / "remote.jsonl"))
    print(f"parity: {sum(live_jobs.values())} job verdicts, {len(live_outputs)} output SHA-256s")


if __name__ == "__main__":
    main()
