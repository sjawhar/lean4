#!/usr/bin/env python3
"""Probe (never merged): heartbeatReportProbe.lean compiled with recording on in the normal mode, whole and with its
whole-closure probes removed (the `site.header.moduleData` read, which asks allConsts; the `site.resolve.all` read,
which asks allResolved), each timed with Lean's cumulative profile; and a file that only folds all constants."""
import os
import shutil
import subprocess
import sys
import tempfile
import time

elab = sys.argv[1]
src = open(os.path.join(elab, "heartbeatReportProbe.lean")).read()
lines = src.splitlines(keepends=True)


def without(*actions):
    return "".join(l for l in lines if not any(l.rstrip().endswith(f"runs {a}") or l.rstrip() == f"hbprobe_warm {a}"
                                              for a in actions))


variants = {
    "whole": src,
    "no-moduleData": without("site.header.moduleData"),
    "no-resolveAll": without("site.resolve.all"),
    "neither": without("site.header.moduleData", "site.resolve.all"),
    "fold-only": "import Lean\nopen Lean\n#eval show CoreM Unit from do\n"
                 "  let n := (← getEnv).constants.fold (fun n _ _ => n + 1) 0\n  IO.println s!\"{decide (n > 0)}\"\n",
}
for name, text in variants.items():
    for usage in [False, True]:
        d = tempfile.mkdtemp()
        f = os.path.join(elab, f"zzHbSplit_{name.replace('-', '_')}.lean")
        open(f, "w").write(text)
        args = ["lean", "--root=..", "-DElab.async=false", "-Dprofiler=true", "-Dprofiler.threshold=50", "-o", f"{d}/M.olean"]
        if usage:
            args += [f"--qtrace={d}/M.qtrace", f"--qcontrib={d}/M.qcontrib", "--qtrace-identity=" + "0" * 64]
        args.append(os.path.basename(f))
        t0 = time.monotonic()
        p = subprocess.run(args, cwd=elab, capture_output=True, text=True, timeout=900)
        el = time.monotonic() - t0
        out = (p.stdout + p.stderr).splitlines()
        k = next((i for i, l in enumerate(out) if l.startswith("cumulative profiling times")), None)
        prof = [l.strip() for l in out[k + 1:] if l.startswith(("\t", " "))] if k is not None else out[-20:]
        keep = [l for l in prof if l.split(" ")[0] in ("question", "import", "elaboration", "interpretation", ".olean")]
        print(f"=== {name} usage={usage}: exit {p.returncode}, {el:.1f} s: " + "; ".join(keep), flush=True)
        os.remove(f)
        shutil.rmtree(d, ignore_errors=True)
