#!/usr/bin/env python3
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""Lazy record fetches go at once while fewer than K batches are in flight and wait together behind them otherwise;
a batch keeps its honest records and drops a forged one, and a canceled build drains every waiter."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

WORK = Path(sys.argv[1])
LAKE = os.environ["LAKE"]
MODULES = [f"T.L{i}" for i in range(4)]
# With casConcurrency 4, K = 1 record batch in flight (`materializeLimits`).
LIMITS = WORK / "k1"
LIMITS.mkdir(parents=True, exist_ok=True)
(LIMITS / "config.json").write_text('{"casConcurrency": 4}\n')
# A job goes from its last answer to the record queue with no request and no wait; this covers that step on a loaded
# machine.
QUEUE_GRACE_S = 1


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


def record_requests(path):
    return [r for r in requests(path) if any(f["path"].endswith(".service-reads.json") for f in r["params"]["files"])]


def stems(request):
    """The modules whose files a request names, as `L<i>`."""
    return {Path(f["path"]).name.split(".", 1)[0] for f in request["params"]["files"]}


def answered(path, suffix):
    """Whether a `materialize` of a file whose path ends with SUFFIX has been answered."""
    rs = rows(path)
    ids = {r["id"] for r in rs if r.get("method") == "materialize"
           and any(f["path"].endswith(suffix) for f in r["params"]["files"])}
    return any(r.get("answer") == "materialize" and r["id"] in ids for r in rs)


def await_condition(proc, condition, what):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        if condition():
            return
        assert proc.poll() is None, f"Lake exited before {what}"
        time.sleep(0.01)
    raise AssertionError(f"timed out waiting for {what}")


def fixture(label, cutoff="1"):
    tree = WORK / label
    (tree / "T").mkdir(parents=True)
    (tree / "lakefile.toml").write_text('name = "recordbatch"\n[[lean_lib]]\nname = "T"\n')
    for i in range(len(MODULES)):
        (tree / "T" / f"L{i}.lean").write_text(
            f'/-! Independent module {i} for record batching. -/\ndef l{i} : Nat := {i}\n')
    env = dict(os.environ, FAKE_CONCURRENT="1", LAKE_REMOTE_EXEC="grpc://fake:1",
               LAKE_REMOTE_EXEC_LAZY="1", LAKE_USAGE_CUTOFF=cutoff, BUILD_REMOTE_CONFIG_DIR=str(LIMITS),
               FAKE_CAS=str(WORK / f"{label}-cas"), LAKE_CACHE_DIR=str(WORK / f"{label}-cache"),
               FAKE_LOG=str(WORK / f"{label}.requests"),
               LAKE_REMOTE_EXEC_LOG=str(WORK / f"{label}.jsonl"))
    return tree, env, Path(env["FAKE_LOG"])


def build(label, tree, env, steps, releases, *args):
    """Runs `lake build -v ARGS` on TREE, calls each of STEPS with the running process, and returns its exit code.
    However it ends, each of RELEASES exists afterwards, so that no fake holds an answer for the test."""
    output = WORK / f"{label}.out"
    with output.open("w") as out:
        proc = subprocess.Popen([LAKE, "-d", str(tree), "build", "-v", *args], env=env,
                                stdout=out, stderr=subprocess.STDOUT)
        try:
            for step in steps:
                step(proc)
            code = proc.wait(timeout=120)
        finally:
            for release in releases:
                release.touch()
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    print(output.read_text(), end="", flush=True)
    return code


# wave: T.L0 runs first, the other modules' answers wait at the fake's run barrier, and the fake holds T.L0's record
# batch, the one batch that K = 1 lets fly. Once the other modules have answers and fetched their `.olean`, their
# records wait in the queue: no record request goes while T.L0's is held. When it returns, they go in one request,
# which holds T.L1's forged read record (`FAKE_READS_TARGET`) beside the honest records of T.L2 and T.L3.
tree, env, log = fixture("wave")
runs = WORK / "runs"
hold = WORK / "wave-hold"
env.update(FAKE_ANSWER_BARRIER=str(runs), FAKE_ANSWER_BARRIER_TARGET="*", FAKE_READS_TARGET="T.L1:forged",
           FAKE_MATERIALIZE_HOLD=f"/T/L0.service-reads.json:{hold}")
for target in ("T.L0", "T.L0:hashes"):
    Path(f"{runs}.{target}.answer").touch()
waiting = [Path(f"{runs}.{m}{kind}.answer") for m in MODULES[1:] for kind in ("", ":hashes")]


def first_batch_held(proc):
    await_condition(proc, lambda: Path(f"{hold}.held").exists(), "the hold of T.L0's record batch")


def others_wait(proc):
    for release in waiting:
        release.touch()
    await_condition(proc, lambda: all(answered(log, f"/T/L{i}.olean") for i in range(1, len(MODULES))),
                    "the .olean fetches of T.L1 to T.L3")
    time.sleep(QUEUE_GRACE_S)
    sent = record_requests(log)
    assert [stems(r) for r in sent] == [{"L0"}], ("a record batch went while K = 1 batches were in flight", sent)
    hold.touch()


assert build("wave", tree, env, [first_batch_held, others_wait], waiting + [hold], *MODULES) == 0
batches = record_requests(log)
assert len(batches) < len(MODULES), ("one read-record request per module", batches)
assert [stems(r) for r in batches] == [{"L0"}, {"L1", "L2", "L3"}], batches
assert all(len(r["params"]["files"]) <= 32 for r in requests(log)), requests(log)
rs = rows(log)
first_answer = next(i for i, r in enumerate(rs) if r.get("answer") == "materialize" and r["id"] == batches[0]["id"])
second_request = next(i for i, r in enumerate(rs) if r.get("method") == "materialize" and r["id"] == batches[1]["id"])
assert first_answer < second_request, ("the waiting records went before the batch in flight returned", rs)
lib = tree / ".lake/build/lib/lean/T"
for i in range(len(MODULES)):
    record = json.loads((lib / f"L{i}.reads.json").read_text())
    assert record["known"] == (i != 1), (i, record)
    assert not (lib / f"L{i}.service-reads.json").exists()
output = (WORK / "wave.out").read_text()
assert "T.L1: its read record could not be fetched from the build service" in output, output
assert "does not have the digest" in output, output
print(f"RECORD_BATCH requests={len(batches)} modules={len(MODULES)} batches={[sorted(stems(r)) for r in batches]}",
      flush=True)

# lone: one module, with K = 1 and nothing in flight: its read record goes at once in a materialize of its own, the next
# request after the answer of its hash action.
tree, env, log = fixture("lone", cutoff="0")
assert build("lone", tree, env, [], [], "T.L0") == 0
rs = rows(log)
hashed = next((i for i, r in enumerate(rs) if r.get("answer") == "run" and r.get("target") == "T.L0:hashes"), None)
assert hashed is not None, ("no hash action answered for T.L0", rs)
after = next(r for r in rs[hashed + 1:] if "method" in r)
assert after["method"] == "materialize" and [Path(f["path"]).name for f in after["params"]["files"]] == [
    "L0.service-reads.json"], ("the read record is not the next request after the hash answer", rs)
assert json.loads((tree / ".lake/build/lib/lean/T/L0.reads.json").read_text())["known"] is True
gap_ms = 1000 * (after["t"] - rs[hashed]["t"])
print(f"RECORD_LONE the read record is the next request after the hash answer, {gap_ms:.1f} ms later", flush=True)

# cancelled: the fake holds the first record batch after writing its first record, so with K = 1 the other modules'
# records wait behind it. A Lake target sets the build's own cancellation token; releasing the answer must drain every
# waiter and remove every record, including files that the fake already wrote.
tree, env, log = fixture("cancelled")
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
           RECORD_BATCH_HELD=f"{hold}.held", RECORD_BATCH_CANCELLED=str(cancelled))


def cancel_then_release(proc):
    await_condition(proc, cancelled.exists, "the cancellation")
    hold.touch()


assert build("cancelled", tree, env, [cancel_then_release], [hold], "--fail-fast", *MODULES, "cancelRecords") != 0
batches = record_requests(log)
assert batches, "no records were queued before cancellation"
answered_ids = {r["id"] for r in rows(log) if r.get("answer") == "materialize"}
assert all(r["id"] in answered_ids for r in batches), (batches, answered_ids)
for r in batches:
    for f in r["params"]["files"]:
        assert not Path(f["path"]).exists(), ("cancelled record remains", f)
lib = tree / ".lake/build/lib/lean/T"
for i in range(len(MODULES)):
    for ext in ("trace", "reads.json", "usepack", "usebind", "service-reads.json", "usekey.part", "usekey.views"):
        assert not (lib / f"L{i}.{ext}").exists(), (i, ext)
print(f"RECORD_BATCH_CANCELLED drained={len(batches)} no_published_records", flush=True)
