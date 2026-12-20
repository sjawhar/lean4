#!/usr/bin/env python3
"""Every input that Lake hands a native compile is in the object's key (LINUX-2693, layer 1).

A custom target compiles `sel.c` with `buildO` and the system C compiler `cc`. The C file holds `__DATE__`, which the
compiler takes from `SOURCE_DATE_EPOCH` when that variable is set, so the object's bytes name a date that the
environment chooses: state 0 sets 0 (1 January 1970), state 1 sets 86400 (2 January 1970). Sub-cases:
  env      `SOURCE_DATE_EPOCH` in Lake's environment, not declared to Lake
  envdecl  the same variable, declared in `LAKE_CC_ENV`
Each case builds state 0 and state 1 from scratch in trees of their own (the fresh values), then state 0 and state 1
one after the other in one tree. Its result is:
  GAP        the state-1 build in the shared tree exited 0, did not compile `sel.o`, and the object names another
             date than the fresh state-1 object: an object whose key missed the variable
  NO GAP     that object names the fresh state-1 date
  NOT HANDED both fresh objects name one date (the day of the build, not 1970): the variable does not reach the compile
  INVALID    a build failed, or no object names a date
The script exits 0 when every case is NO GAP or NOT HANDED.
"""
import json, os, re, shlex, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(tempfile.mkdtemp(prefix="work-", dir=Path.cwd()))
LAKE = shlex.split(os.environ.get("LAKE", "lake"))
ENV = os.environ.copy()
for k in ["SOURCE_DATE_EPOCH", "LAKE_CC_ENV", "LAKE_REMOTE_EXEC", "LAKE_REMOTE_CACHE"]:
    ENV.pop(k, None)
ENV.update(LAKE_CACHE_DIR="", LAKE_ARTIFACT_CACHE="false", LAKE_RESTORE_ARTIFACTS="false")
RESULTS = []
LAKEFILE = '''import Lake
open System Lake DSL

package p

target sel.o pkg : FilePath := do
  let srcJob ← inputTextFile <| pkg.dir / "sel.c"
  buildO (pkg.buildDir / "sel.o") srcJob #[] #[] "cc"
'''
SRC = 'const char built_on[] = "BUILT-ON " __DATE__;\n'


def make(p):
    p.mkdir(parents=True)
    (p / "lakefile.lean").write_text(LAKEFILE)
    (p / "sel.c").write_text(SRC)


def run(p, label, case, state):
    env = ENV | {"SOURCE_DATE_EPOCH": "86400" if state else "0"}
    if case == "envdecl":
        env["LAKE_CC_ENV"] = "SOURCE_DATE_EPOCH"
    cmd = LAKE + ["build", "-v", "sel.o"]
    print("COMMAND:", p, " ".join(cmd), json.dumps({k: env[k] for k in ("SOURCE_DATE_EPOCH", "LAKE_CC_ENV") if k in env}),
          flush=True)
    r = subprocess.run(cmd, cwd=p, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    (ROOT / (label + ".log")).write_text(r.stdout)
    print(r.stdout, end="", flush=True)
    print("EXIT:", label, r.returncode, flush=True)
    obj = p / ".lake/build/sel.o"
    m = re.search(rb"BUILT-ON ([A-Z][a-z]{2} [ 0-9][0-9] [0-9]{4})", obj.read_bytes()) if obj.exists() else None
    built = re.search(r"\bBuilt sel\.o(?:\s|$)", r.stdout) is not None
    return dict(exit=r.returncode, value=m.group(1).decode() if m else None, built=built)


def case(name):
    f0, f1, inc = [ROOT / f"{name}-{s}" for s in ("f0", "f1", "inc")]
    for p in (f0, f1, inc):
        make(p)
    b0, b1 = run(f0, name + "-f0", name, 0), run(f1, name + "-f1", name, 1)
    s0 = run(inc, name + "-s0", name, 0)
    s1 = run(inc, name + "-s1", name, 1)
    row = dict(name=name, fresh0=b0["value"], fresh1=b1["value"], observed=s1["value"], built=s1["built"],
               exit_codes=[b0["exit"], b1["exit"], s0["exit"], s1["exit"]])
    if any(x["exit"] or x["value"] is None for x in (b0, b1, s0, s1)):
        status = "INVALID"
    elif b0["value"] == b1["value"]:
        status = "NOT HANDED" if name == "env" and not b0["value"].endswith("1970") else "INVALID"
    elif not s1["built"] and s1["value"] != b1["value"]:
        status = "GAP"
    elif s1["value"] == b1["value"]:
        status = "NO GAP"
    else:
        status = "INVALID"
    row["status"] = status
    RESULTS.append(row)
    print(f"LAYER1-RESULT[native-{name}]: {status}: {json.dumps(row)}", flush=True)


for n in sys.argv[1:] or ["env", "envdecl"]:
    case(n)
(ROOT / "results.json").write_text(json.dumps(RESULTS, indent=2))
print("LAYER1-SUMMARY:", json.dumps([(r["name"], r["status"]) for r in RESULTS]), flush=True)
raise SystemExit(0 if RESULTS and all(r["status"] in ("NO GAP", "NOT HANDED") for r in RESULTS) else 1)
