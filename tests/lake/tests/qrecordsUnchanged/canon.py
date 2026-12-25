#!/usr/bin/env python3
"""Each module's `.qtrace` and `.qcontrib`, read by the independent reader (`tests/elab/usageTraceCodec.qrecords.py`,
which refuses any byte its layout does not allow), as one SHA-256 of all it read, the fields that name the toolchain
that wrote them left out: the trace's githash and runtime digest, and the contribution's output binding (the SHA-256s
of the module's parts, whose header holds the githash). Also each trace's question and command counts and the
contribution's row count, so that a record that holds nothing is seen."""
import hashlib
import importlib.util
import os
import sys

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location(
    "qrecords", os.path.join(here, "..", "..", "..", "elab", "usageTraceCodec.qrecords.py"))
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)

for m in sys.argv[1:]:
    t = q.read_trace(open(f"{m}.qtrace", "rb").read())
    t["githash"] = None
    t["runtime"] = None
    c = q.read_contrib(open(f"{m}.qcontrib", "rb").read())
    c["outputs"] = None
    rows = sum(len(v) for v in c["rows"].values())
    print(f"{m}.qtrace {hashlib.sha256(repr(t).encode()).hexdigest()} "
          f"{len(t['questions'])} questions, {len(t['commands'])} commands")
    print(f"{m}.qcontrib {hashlib.sha256(repr(c).encode()).hexdigest()} {rows} rows")
