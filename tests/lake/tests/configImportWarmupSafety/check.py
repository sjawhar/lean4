import json
from pathlib import Path
import sys


manifest = json.loads(Path("manifest.json").read_text())
modules = manifest["modules"]
parts = manifest["parts"]
paths = [Path(path) for path in manifest["paths"]]


def slot(module, part):
    return modules.index(module) * len(parts) + parts.index(part)


def state(label):
    result = json.loads(Path(f"{label}.json").read_text())
    print(f"{label}: {json.dumps(result, sort_keys=True)}", flush=True)
    assert result["gate_timeout"] == 0, f"{label}: read barrier timed out"
    assert result["barrier_seen"] == 1, f"{label}: eight real reads were not held together"
    assert result["started"] == result["ended"], f"{label}: a real read did not finish"
    assert result["peak_reads"] == 8, f"{label}: expected eight concurrent real advisory reads"
    assert 1 <= result["peak_fds"] <= 8, f"{label}: more than eight artifact handles were open"
    assert result["peak_tasks"] == 8, f"{label}: expected eight live advisory worker tasks"
    assert result["spawned"] >= 8, f"{label}: dedicated worker observation did not attach"
    assert result["nondedicated"] == 0, f"{label}: an advisory worker was not dedicated"
    assert result["task_overflow"] == 0, f"{label}: observer task capacity was exceeded"
    assert 0 < result["max_request"] <= 1048576, f"{label}: a read request exceeded 1 MiB"
    assert result["late_reads"] == 0, f"{label}: advisory reads continued into authoritative import"
    assert result["active_at_import"] == 0, f"{label}: importer began with active advisory reads"
    assert result["fds_at_import"] == 0, f"{label}: importer began with advisory handles still open"
    assert result["tasks_at_import"] == 0, f"{label}: importer began with unfinished advisory workers"
    assert result["returned_while_held"] == 0, f"{label}: loader returned while reads were held"
    for field in ["active_at_return", "fds_at_return", "tasks_at_return",
                  "active_after_join", "fds_after_join", "tasks_after_join"]:
        assert result[field] == 0, f"{label}: leaked loader resource {field}={result[field]}"
    if label in {"cancel", "cancel-special"}:
        for field in ["total_fds_at_return", "total_fds_after_join"]:
            assert result[field] == result["baseline_fds"], f"{label}: descriptor survived: {field}"
    assert result["before_import_bytes"] == result["bytes"] or label in {"cancel", "cancel-special"}, (
        f"{label}: reads were not complete before authoritative import"
    )
    return result


def validate_fixtures():
    for index in range(17):
        assert paths[slot(f"Safe{index:02}", "olean")].stat().st_size > 1048576, (
            "independent artifacts must exceed the permitted read request size"
        )
    for module in ["SafeModule", "SafeLeaf"]:
        for part in parts:
            assert paths[slot(module, part)].stat().st_size > 0, f"missing generated {module}.{part}"
    print("fixture: 17 independent artifacts exceed 1 MiB; both modules have five real parts", flush=True)


def complete_pass(result, module, part, label):
    index = slot(module, part)
    assert result["bytes"][index] == paths[index].stat().st_size, (
        f"{label}: {module}.{part} advisory bytes {result['bytes'][index]} != {paths[index].stat().st_size}"
    )


def direct(label):
    result = json.loads(Path(f"{label}.json").read_text())
    print(f"{label}: {json.dumps(result, sort_keys=True)}", flush=True)
    assert result["fds_after"] == result["fds_before"], f"{label}: the early reads left a descriptor open"
    regular = label in {"regular", "linked"}
    for index, part in enumerate(["lean", *parts]):
        # An open alone would let a writer that waits for the FIFO go on.
        assert result["opens"][index] == (label != "special"), f"{label}: .{part} opened {result['opens'][index]} times"
        assert result["replaced"][index] == (label == "replaced"), f"{label}: .{part} was not replaced as it was opened"
        assert result["bytes"][index] == (len("prelude\n") if regular else 0), (
            f"{label}: .{part} gave {result['bytes'][index]} bytes"
        )
        assert regular or result["reads"][index] == 0, f"{label}: .{part} was read, but is not regular"


def inspect():
    normal = state("normal")
    assert normal["normal_reads"] > 0, "normal: no authoritative import was observed"
    for index in range(17):
        complete_pass(normal, f"Safe{index:02}", "olean", "normal")
    for module in ["SafeModule", "SafeLeaf"]:
        for part in parts:
            complete_pass(normal, module, part, "normal")
            assert normal["normal"][slot(module, part)] > 0, (
                f"normal: importer did not load the authoritative {module}.{part}"
            )
    assert "normal-load: 153:sidecar:leaf" in Path("normal.out").read_text()
    for label in ["cancel", "cancel-special"]:
        cancel = state(label)
        assert cancel["normal_reads"] == 0, f"{label}: normal importer was called after task cancellation"
        output = Path(f"{label}.out").read_text()
        assert "canceled-load: interrupted" in output, f"{label}: no interrupted result"
        assert "loader-task: finished" in output, f"{label}: Lean task was not finished after IO.wait"
        assert "cancellation-flag: true" in output, f"{label}: Lean cancellation flag was not observed"
        assert "normal-load:" not in output, f"{label}: success path ran"
    for label in ["regular", "linked", "special", "replaced"]:
        direct(label)
    broken = state("malformed")
    assert broken["normal_reads"] > 0, "malformed: no authoritative import was observed"
    index = slot("SafeModule", "olean.private")
    assert broken["bytes"][index] == len(b"CORRUPT_SIDECAR_PAYLOAD"), (
        "malformed: advisory reader did not finish the actual malformed sidecar"
    )
    assert broken["normal"][slot("SafeModule", "olean.private")] > 0, (
        "malformed: importer never read the malformed private sidecar"
    )
    output = Path("malformed.out").read_text()
    assert "normal-load:" not in output, "malformed: malformed authoritative sidecar was accepted"
    print("PASS: cancellation joins, eight-reader/task/FD bound, and authoritative module sidecars", flush=True)


if sys.argv[1:] == ["fixtures"]:
    validate_fixtures()
elif not sys.argv[1:]:
    inspect()
else:
    raise SystemExit("usage: check.py [fixtures]")
