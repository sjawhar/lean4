import json
from pathlib import Path
import sys


def config_state(directory):
    files = sorted(Path(directory).rglob("lakefile.olean"))
    assert len(files) == 3, f"expected root and two dependency configurations, got {files}"
    return {
        str(path): [path.stat().st_ino, path.stat().st_size, path.stat().st_mtime_ns]
        for path in files
    }


def inspect_reads(sysroot):
    names = ["StartupA", "StartupB", "StartupC", "StartupD", "StartupE"]
    sizes = [(Path("artifacts") / f"{name}.olean").stat().st_size for name in names]
    sizes.append((Path(sysroot) / "lib/lean/Init/Prelude.olean").stat().st_size)
    for index in [0, 1, 3]:
        assert sizes[index] > 1048576, "fixture must exceed the permitted read request bound"
    special = ["fifo-source", "linked-source", "replaced-source", "fifo-parts", "endless-part"]
    for label in ["fresh", "cached", "in-memory", "missing-source", "stale-source", "missing-artifact", "precedence",
                  *special]:
        state = json.loads(Path(f"{label}.json").read_text())
        print(f"{label}: {json.dumps(state, sort_keys=True)}", flush=True)
        assert state["normal_reads"] > 0, f"{label}: no authoritative importer observation"
        if label in {"fresh", "cached"}:
            assert state["overlap"] == 1, (
                f"{label}: advisory artifact overlap before normal import: "
                f"{state['overlap']}; want two independent real reads held together"
            )
            assert state["gate_timeout"] == 0, f"{label}: overlap barrier deadlocked"
        if label in {"fresh", "cached", *special}:
            for index in [0, 1, 3, 5]:
                assert state["bytes"][index] == sizes[index], (
                    f"{label}: artifact {index} read {state['bytes'][index]} bytes; "
                    f"want exactly one complete pass of {sizes[index]} bytes"
                )
            assert state["before_import_bytes"] == state["bytes"], (
                f"{label}: advisory reads did not complete before authoritative import"
            )
        assert state["calls"][6] == 0, f"{label}: a file that is not regular was read"
        # An open alone would let a writer that waits for the FIFO go on.
        assert state["replaced"] == state["special_opens"] == (label == "replaced-source"), (
            f"{label}: replaced={state['replaced']}, special_opens={state['special_opens']}; "
            "only a file replaced after its check may be opened"
        )
        if label == "in-memory":
            assert max(state["bytes"]) <= 65536, "in-memory: an artifact was read past its first block"
            # Lake decides at the 48th artifact. The other readers end at their next check, so scheduling sets how
            # many more they read. A pass that does not stop reads thousands.
            assert 48 <= state["artifact_reads"] < 96, (
                f"in-memory: {state['artifact_reads']} advisory reads; want the pass to stop at its sample"
            )
        if label == "precedence":
            assert state["bytes"][4] == sizes[4], "first source root was not followed to StartupE"
            assert state["bytes"][3] == 0, "lower-priority StartupA source header was followed"
        assert state["bytes"][2] == 0, f"{label}: later different-array miss warmed StartupC"
        if label != "precedence":
            assert state["bytes"][4] == 0, f"{label}: unrelated StartupE was warmed"
        assert state["max_request"] <= 1048576, f"{label}: artifact read request exceeds 1 MiB"
        assert state["late_reads"] == 0, f"{label}: advisory reads continued after normal import began"
        assert state["active_at_import"] == 0, f"{label}: advisory read was not joined before normal import"
        assert state["extra_fds_at_import"] == 0, f"{label}: advisory artifact descriptor survived into import"
        assert state["active_at_exit"] == 0, f"{label}: advisory read survived command completion"
        assert state["artifact_fds_at_exit"] == 0, f"{label}: artifact descriptor leaked"


if len(sys.argv) == 4 and sys.argv[1] == "snapshot":
    Path(sys.argv[3]).write_text(json.dumps(config_state(sys.argv[2]), sort_keys=True))
elif len(sys.argv) == 4 and sys.argv[1] == "unchanged":
    assert config_state(sys.argv[2]) == json.loads(Path(sys.argv[3]).read_text()), (
        "valid configuration artifacts were rewritten instead of loaded from cache"
    )
elif len(sys.argv) == 3 and sys.argv[1] == "reads":
    inspect_reads(sys.argv[2])
else:
    raise SystemExit("usage: check.py snapshot|unchanged CONFIG_DIR SNAPSHOT | reads SYSROOT")
