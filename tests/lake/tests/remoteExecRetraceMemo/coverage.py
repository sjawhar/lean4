#!/usr/bin/env python3
"""A private import in a public request's summary closure (X) whose bytes change. On #28's line X kept a valid trace and
was promoted while the request (R) went on; on ours X reads a file that no declaration names, so its compile has no key:
X has no cache mapping and compiles on every build, and the final consumer compiles against X's changed service bytes
(LINUX-2693's architect, the same ruling as remoteExecRetraceMemo/retrace.py's late-closure)."""
import json

from retrace import BASE, REMOTE, WORK, rows, run


def check_case(name):
    tree = WORK / name
    (tree / "T").mkdir(parents=True)
    (tree / "lakefile.toml").write_text('name = "coverage"\n[[lean_lib]]\nname = "T"\n')
    value = tree / "value"
    value.write_text("one")
    sources = {
        "X": f"module\npublic def x : String := include_str {json.dumps(str(value))}\n",
        "Y": "module\nimport T.X\npublic def y : Nat := 7\n",
        "Z": "module\npublic def z : Nat := 9\n",
        "R": "module\npublic import T.Y\npublic import T.Z\npublic def r : Nat := y + z\n",
        "C": "import T.Y\ndef c : Nat := y\n",
        "Root": "import T.R\nimport T.C\nimport T.X\ndef root : Nat := r + c\n",
    }
    for stem, source in sources.items():
        (tree / f"T/{stem}.lean").write_text(source)
    env = dict(BASE, **REMOTE, LAKE_CACHE_DIR=str(tree / "cache"), FAKE_CAS=str(tree / "cas1"),
               FAKE_LOG=str(tree / "requests.jsonl"))
    targets = [f"T.{stem}:elabArts" for stem in sources]
    run(tree, env, "build", *targets)
    # X reads `value`, which no declaration names, so its compile gets no key (`Lake.ModuleReads`): no cache mapping, and
    # every build compiles it again
    x_trace = json.loads((tree / ".lake/build/lib/lean/T/X.trace").read_text())
    assert not list((tree / "cache/outputs").rglob(str(x_trace["depHash"]) + ".json")), \
        "X, whose read its key does not determine, got a cache mapping"
    for stem in ("Z", "R", "C"):
        trace_path = tree / f".lake/build/lib/lean/T/{stem}.trace"
        trace = json.loads(trace_path.read_text())
        record = trace.pop("remote")
        trace_path.write_text(json.dumps(trace))
        mappings = list((tree / "cache/outputs").rglob(str(trace["depHash"]) + ".json"))
        assert len(mappings) == 1
        mapping = json.loads(mappings[0].read_text())
        assert mapping["remote"] == record
        mapping.pop("remote")
        mappings[0].write_text(json.dumps(mapping))
    value.write_text("two")
    with (tree / "T/Root.lean").open("a") as source:
        source.write('example : x = "two" := rfl\n')
    # Not checked here: R's request going on while X's late promotion is held, and (private-corrupt) X's corrupted
    # mapping, neither of which can arise once an undeclared read gives X no key: X has no mapping and compiles on every
    # build, before Y and R, instead of keeping a stale trace
    env.update(FAKE_CAS=str(tree / "cas2"), FAKE_LOG=str(tree / "held-requests.jsonl"))
    output = run(tree, env, "build", "-v", "T.Root:elabArts")
    assert "MISMATCH" not in output
    sent = [r["params"]["target"] for r in rows(tree / "held-requests.jsonl") if r.get("method") == "run"]
    assert sent.count("T.X") == 1, sent
    # A build with no change compiles X again; its bytes are the same, so Root is not sent
    env.update(FAKE_LOG=str(tree / "again-requests.jsonl"))
    run(tree, env, "build", "T.Root:elabArts")
    again = [r["params"]["target"] for r in rows(tree / "again-requests.jsonl") if r.get("method") == "run"]
    assert again.count("T.X") == 1 and "T.Root" not in again, again
    print(f"PASS {name}: X, whose read its key does not determine, has no cache mapping and compiles on every build, "
          "and the consumer compiles against X's changed service bytes")


if __name__ == "__main__":
    # private-corrupt corrupted X's mapping on #28's line; X has none here, so both cases check the same outcome
    check_case("private-late")
    check_case("private-corrupt")
