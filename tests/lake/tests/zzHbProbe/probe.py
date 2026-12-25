#!/usr/bin/env python3
"""Probe for usageHeartbeatExact's run time (never merged): each kind of compile the test makes, once, timed, with
Lean's cumulative profile; while a compile runs past 20 s, its stacks every 30 s (gdb, when it can attach)."""
import os
import shutil
import subprocess
import sys
import tempfile
import time

elab = sys.argv[1]
gdb = shutil.which("gdb")
print(f"gdb {gdb}; ptrace_scope {open('/proc/sys/kernel/yama/ptrace_scope').read().strip() if os.path.exists('/proc/sys/kernel/yama/ptrace_scope') else 'n/a'}; nproc {os.cpu_count()}", flush=True)
print("perf", shutil.which("perf"), "eu-stack", shutil.which("eu-stack"), flush=True)
refuse = {"LEAN_USAGE_HEAP_RESERVE_TEST": "4611686018427387904"}
fallback = {"LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST": "1"}
heap = {"LEAN_USAGE_HEAP_COMPILE_HEAP_TEST": "1"}
cases = []
for f in ["simpAutoUnfold.lean", "unfoldr.lean", "simpSInt.lean", "instantiateMVarsShadow.lean", "grind_11086.lean"]:
    cases += [(f, False, {}), (f, True, {})]
cases += [(f, True, {"LEAN_USAGE_HB_PLANT": "1"}) for f in ["grind_11086.lean"]]
for f in ["simprocEval3.lean", "heartbeatReportProbe.lean"]:
    cases += [(f, False, refuse), (f, True, refuse), (f, True, {**refuse, **fallback})]
for f in ["simpSInt.lean", "heartbeatReportProbe.lean"]:
    cases += [(f, True, heap), (f, True, {**refuse, **fallback, **heap})]


def sample(pid, label):
    if not gdb:
        return
    out = subprocess.run([gdb, "-p", str(pid), "-batch", "-ex", "set pagination off",
                          "-ex", "thread apply all bt 40"], capture_output=True, text=True, timeout=120)
    lines = [l for l in (out.stdout + out.stderr).splitlines() if l.startswith(("#", "Thread", "ptrace", "Could not"))]
    print(f"--- stacks of {label} ({len(lines)} lines)")
    print("\n".join(lines[:400]), flush=True)


total = 0.0
for f, usage, env in cases:
    d = tempfile.mkdtemp()
    args = ["lean", "--root=..", "-DprintMessageEndPos=true", "-Dlinter.all=false", "-DElab.inServer=true",
            "-Dcompiler.postponeCompile=false", "-DElab.async=false", "-Dprofiler=true", "-Dprofiler.threshold=50",
            "-o", f"{d}/M.olean"]
    if usage:
        args += [f"--qtrace={d}/M.qtrace", f"--qcontrib={d}/M.qcontrib", f"--qtimes={d}/M.qtimes",
                 "--qtrace-identity=" + "0" * 64]
    args.append(f)
    label = f"{f} usage={usage} env={sorted(env)}"
    t0 = time.monotonic()
    p = subprocess.Popen(args, cwd=elab, env={**os.environ, "LEAN_HEARTBEAT_REPORT": "1", **env},
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    nxt = 20
    while p.poll() is None:
        time.sleep(1)
        el = time.monotonic() - t0
        if el >= nxt:
            sample(p.pid, f"{label} at {int(el)} s")
            nxt += 30
        if el > 900:
            p.kill()
    out = p.stdout.read()
    el = time.monotonic() - t0
    total += el
    lines = out.splitlines()
    k = next((i for i, l in enumerate(lines) if l.startswith("cumulative profiling times")), None)
    prof = [l.strip() for l in lines[k + 1:] if l.startswith(("\t", " "))] if k is not None else ["(no profile)"]
    print(f"=== {label}: exit {p.returncode}, {el:.1f} s", flush=True)
    print("\n".join("    " + l for l in prof[:40]), flush=True)
    shutil.rmtree(d, ignore_errors=True)
print(f"total {total:.0f} s over {len(cases)} compiles", flush=True)
