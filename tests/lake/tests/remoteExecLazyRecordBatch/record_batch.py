#!/usr/bin/env python3
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Lazy record batches retain honest siblings, reject forged bytes, and drain on cancellation."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

WORK = Path(sys.argv[1])
LAKE = os.environ["LAKE"]
MODULES = [f"T.L{i}" for i in range(4)]


def rows(path):
    if not path.exists():
        return []
    lines = path.read_text().splitlines()
    # The bridge can still be appending its last request line.
    if lines and not path.read_bytes().endswith(b"\n"):
        lines.pop()
    return [json.loads(line) for line in lines if line]


def requests(path):
    return [r for r in rows(path) if r.get("method") == "materialize"]


def await_condition(proc, condition, what):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        if condition():
            return
        assert proc.poll() is None, f"Lake exited before {what}"
        time.sleep(0.01)
    raise AssertionError(f"timed out waiting for {what}")


def fixture(label):
    tree = WORK / label
    (tree / "T").mkdir(parents=True)
    (tree / "lakefile.toml").write_text('name = "recordbatch"\n[[lean_lib]]\nname = "T"\n')
    for i in range(len(MODULES)):
        (tree / "T" / f"L{i}.lean").write_text(
            f'/-! Independent module {i} for record batching. -/\ndef l{i} : Nat := {i}\n')
    env = dict(os.environ, FAKE_CONCURRENT="1", LAKE_REMOTE_EXEC="grpc://fake:1",
               LAKE_REMOTE_EXEC_LAZY="1", LAKE_USAGE_CUTOFF="1",
               FAKE_CAS=str(WORK / f"{label}-cas"), LAKE_CACHE_DIR=str(WORK / f"{label}-cache"),
               FAKE_LOG=str(WORK / f"{label}.requests"),
               LAKE_REMOTE_EXEC_LOG=str(WORK / f"{label}.jsonl"))
    return tree, env


def run_held(label, tree, env, ready, release, *targets):
    output = WORK / f"{label}.out"
    with output.open("w") as log:
        proc = subprocess.Popen([LAKE, "-d", str(tree), "build", "-v", *targets], env=env,
                                stdout=log, stderr=subprocess.STDOUT)
        try:
            await_condition(proc, lambda: ready(proc), label)
            release.touch()
            code = proc.wait(timeout=120)
        finally:
            release.touch()
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    print(output.read_text(), end="", flush=True)
    return code


tree, env = fixture("forged")
hold = WORK / "oleans"
env.update(FAKE_READS_TARGET="T.L1:forged", FAKE_MATERIALIZE_HOLD=f".olean:{hold}")
log = Path(env["FAKE_LOG"])


def oleans_held(proc):
    sent = {f["path"] for r in requests(log) for f in r["params"]["files"]
            if f["path"].endswith(".olean")}
    return len(sent) == len(MODULES) and hold.with_suffix(".held").exists()


assert run_held("forged", tree, env, oleans_held, hold, *MODULES) == 0
batches = [r for r in requests(log) if any(
    f["path"].endswith(".service-reads.json") for f in r["params"]["files"])]
read_files = [f for r in batches for f in r["params"]["files"] if f["path"].endswith(".service-reads.json")]
assert len(read_files) == len(MODULES), read_files
assert len(batches) < len(MODULES), ("one read-record request per module", batches)
assert all(len(r["params"]["files"]) <= 32 for r in requests(log)), requests(log)
forged_batch, = [r for r in batches if any(
    f["path"].endswith("/T/L1.service-reads.json") for f in r["params"]["files"])]
siblings = {Path(f["path"]).name.removesuffix(".service-reads.json")
            for f in forged_batch["params"]["files"] if f["path"].endswith(".service-reads.json")}
assert len(siblings) > 1, ("the forged record must share its batch with another module", forged_batch)
lib = tree / ".lake/build/lib/lean/T"
for i in range(len(MODULES)):
    record = json.loads((lib / f"L{i}.reads.json").read_text())
    assert record["known"] == (i != 1), (i, record)
    assert not (lib / f"L{i}.service-reads.json").exists()
output = (WORK / "forged.out").read_text()
assert "T.L1: its read record could not be fetched from the build service" in output, output
assert "does not have the digest" in output, output
print(f"RECORD_BATCH requests={len(batches)} modules={len(MODULES)} honest_siblings={sorted(siblings - {'L1'})}",
      flush=True)

# The fake holds a batch after writing its first record. A Lake target sets the build's own cancellation token;
# releasing the answer must drain every waiter and remove every record, including files already written by the fake.
tree, env = fixture("cancelled")
(tree / "lakefile.toml").unlink()
(tree / "lakefile.lean").write_text('''import Lake
/-! Cancel a record batch through the build's cooperative cancellation token. -/
open System Lake DSL
package recordbatch
lean_lib T
target cancelRecords : Unit := Job.async (prio := .dedicated) do
  let held := FilePath.mk ((← IO.getEnv "RECORD_BATCH_HELD").getD "")
  for _ in [0:6000] do
    if ← held.pathExists then break
    IO.sleep 10
  unless ← held.pathExists do error "no record batch reached its cancellation point"
  let some tk := (← getBuildContext).cancelTk? | error "the build has no cancellation token"
  tk.set
  IO.FS.writeFile (FilePath.mk ((← IO.getEnv "RECORD_BATCH_CANCELLED").getD "")) "cancelled"
  error "intentional record-batch cancellation"
''')
hold = WORK / "cancel-records"
cancelled = WORK / "cancelled.marker"
env.update(FAKE_MATERIALIZE_HOLD=f".service-reads.json:{hold}",
           RECORD_BATCH_HELD=str(hold) + ".held", RECORD_BATCH_CANCELLED=str(cancelled))
assert run_held("cancelled", tree, env, lambda proc: cancelled.exists(), hold,
                "--fail-fast", *MODULES, "cancelRecords") != 0
log = Path(env["FAKE_LOG"])
batches = [r for r in requests(log) if any(
    f["path"].endswith(".service-reads.json") for f in r["params"]["files"])]
assert batches, "no records were queued before cancellation"
answered = {r["id"] for r in rows(log) if r.get("answer") == "materialize"}
assert all(r["id"] in answered for r in batches), (batches, answered)
for r in batches:
    for f in r["params"]["files"]:
        assert not Path(f["path"]).exists(), ("cancelled record remains", f)
lib = tree / ".lake/build/lib/lean/T"
for i in range(len(MODULES)):
    for ext in ("trace", "reads.json", "usepack", "usebind", "service-reads.json", "usekey.part", "usekey.views"):
        assert not (lib / f"L{i}.{ext}").exists(), (i, ext)
print(f"RECORD_BATCH_CANCELLED drained={len(batches)} no_published_records", flush=True)
