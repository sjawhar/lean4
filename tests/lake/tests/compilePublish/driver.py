#!/usr/bin/env python3
"""One compile's outputs, usage records and messages are published as one unit (LINUX-2693, layer 1, class 3).

Workspaces `a` and `b` require one path package `dep`, so their builds share `dep`'s build directory while each holds
only its own workspace's lock. `dep`'s module `T.N` names `T.b`, which `T.M` declares, and prints its type (`#check`);
it declares nothing, so its `.olean` has the same bytes whatever `T.b` is, and its source never changes between the
racing compiles. A compiles `T.N` against `T.b : Nat`, and a test-only scheduling interposer (`StallCompile.c`) stops
A's Lake after that compile wrote its outputs, before Lake reads its usage record. Then `T.b` becomes `Bool`, and B
compiles `T.N` while A waits. The sub-cases (red-team cases lakekeep-09 and lakekeep-07):
  control  no race: `T.N` builds against `T.b : Nat`, then `T.b` becomes `Bool` with an unrelated declaration, and the
           build must compile `T.N` (its record shows that it used `T.b`); BLIND otherwise, and the race cases cannot
           tell anything
  crash    B stops at the same point; A resumes and finishes; B is killed (SIGKILL, by process ID) before it can
           publish anything more
  nocrash  B finishes before A resumes (no crash, the ordinary race)
  stale    one build of `a`, killed (SIGKILL) at the gate: its compile's own directory stays behind; the next build
           of `T.N` compiles it, and must remove that directory (GAP if it stays; NO STAGE where the compile wrote
           into the build directory itself, so there is no directory of its own to leave)
  planted  no race: tree `x` builds `T.N` against `Nat`; a copy `y` builds it against `Bool`; `y`'s record of `T.N`
           (its `.usepack`, which another build wrote whole) is copied beside `x`'s trace and `.olean`, as a
           publication that two builds interleaved would leave it; then `x` builds with `T.b : Bool` and an unrelated
           declaration. This checks the binding of records to the trace's messages alone (it needs no gate). The
           script writes that one file of another build, which is all it plants.
Then `T.M` gains an unrelated declaration and `a` builds `T.N` again. The usage cutoff may keep `T.N` only if the
compile whose messages the trace replays read what its usage record says; A's messages (`Nat`) next to B's record
would be kept although a fresh build prints `Bool`. Result: GAP when that build exited 0, did not compile `T.N` and
printed another type than the fresh build; NO GAP when it printed the fresh build's type; INVALID when a step failed.
Neither the interposer nor this script writes any output or record of a build.

With MODULE_FIXTURES=1 (the sibling test `compilePublishModules`), every Lean file of `dep` is a `module` file
(`usageCutoffCompiled/modulize.py`), so that the builds decide under the module-file cutoff. Cases are the arguments,
else `CASES`, else every case.
"""
import importlib.util, json, os, re, shlex, subprocess, sys, tempfile, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = Path(tempfile.mkdtemp(prefix="work-", dir=Path.cwd()))
LAKE = shlex.split(os.environ.get("LAKE", "lake"))
GATE_LIB = str(Path("stall-compile.so").resolve())
MODULES = os.environ.get("MODULE_FIXTURES") == "1"
ENV = os.environ.copy()
for k in ["LAKE_REMOTE_EXEC", "LAKE_REMOTE_CACHE", "LD_PRELOAD", "COMPILE_GATE", "LAKE_LEAN_ENV", "MODULE_FIXTURES",
          "CASES"]:
    ENV.pop(k, None)
ENV.update(LAKE_CACHE_DIR="", LAKE_ARTIFACT_CACHE="false", LAKE_RESTORE_ARTIFACTS="false",
           LAKE_USAGE_CUTOFF="true", LAKE_USAGE_CUTOFF_TRACE="true")
if MODULES:
    # loaded from the checked-in tree, which gets no `__pycache__`
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("modulize", HERE.parent / "usageCutoffCompiled/modulize.py")
    modulize = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(modulize)
N = '''import T.M

example : T.b = T.b := rfl
#check T.b
'''
CMD = LAKE + ["build", "-v", "T.N"]
RESULTS = []


def put(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(modulize.convert(text, {}) if MODULES and path.suffix == ".lean" else text)


def make(root, state, edited=False):
    dep = root / "dep"
    put(dep / "lakefile.toml", 'name = "shared"\n[[lean_lib]]\nname = "T"\n')
    put(dep / "T/M.lean", 'def T.b : Bool := true\n' if state else 'def T.b : Nat := 2\n')
    put(dep / "T/N.lean", N + ('-- force a new compile\n' if edited else ''))
    for ws in ["a", "b"]:
        put(root / ws / "lakefile.toml", f'name = "{ws}"\n[[require]]\nname = "shared"\npath = "../dep"\n')


def values(text):
    found = re.findall(r'T\.b : ([^\s\r\n]+)', text)
    return found[-1] if found else None


def run(cwd, label):
    print("COMMAND:", cwd, " ".join(CMD), flush=True)
    r = subprocess.run(CMD, cwd=cwd, env=ENV, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    (ROOT / (label + ".log")).write_text(r.stdout)
    print(r.stdout, end="", flush=True)
    print("EXIT:", label, r.returncode, flush=True)
    return r.returncode, values(r.stdout), r.stdout


def start_gated(cwd, gate, label):
    logpath = ROOT / (label + ".log")
    log = logpath.open("w")
    print("COMMAND:", cwd, " ".join(CMD), "(scheduling gate", gate, ")", flush=True)
    p = subprocess.Popen(CMD, cwd=cwd, env=ENV | {"LD_PRELOAD": GATE_LIB, "COMPILE_GATE": str(gate)},
                         stdout=log, stderr=subprocess.STDOUT, text=True)
    return p, log, logpath


def await_gate(p, gate):
    ready = Path(str(gate) + ".ready")
    deadline = time.monotonic() + 120
    while not ready.exists():
        if p.poll() is not None or time.monotonic() > deadline:
            return None
        time.sleep(.02)
    time.sleep(.05)
    return ready.read_text()


class Invalid(Exception):
    pass


def control(name):
    """No race: the toolchain records that `T.N` used `T.b`, so a change of `T.b` compiles `T.N` again."""
    root = ROOT / name
    inc = root / "inc"
    make(inc, 0)
    seed = run(inc / "a", name + "-seed")
    put(inc / "dep/T/M.lean", 'def T.b : Bool := true\ndef T.unrelated : Nat := 7\n')
    rc, observed, log = run(inc / "a", name + "-after")
    built = re.search(r'\bBuilt T\.N(?:\s|$)', log) is not None
    detail = dict(seed=seed[1], observed=observed, built=built, exit_codes=[seed[0], rc])
    if seed[0] or rc or seed[1] != "Nat" or observed is None:
        raise Invalid(dict(reason="a build failed", **detail))
    if built and observed == "Bool":
        return "NO GAP", detail
    return "BLIND", detail


def planted(name):
    """Another compile's record beside this tree's trace, as a publication that two builds interleaved leaves it."""
    import shutil
    root = ROOT / name
    x, y = root / "x", root / "y"
    make(x, 0)
    seed = run(x / "a", name + "-x")
    shutil.copytree(x, y, symlinks=True)
    put(y / "dep/T/M.lean", 'def T.b : Bool := true\n')
    other = run(y / "a", name + "-y")
    if seed[0] or other[0] or seed[1] != "Nat" or other[1] != "Bool":
        raise Invalid(dict(reason="a build failed or read another type", x=seed[:2], y=other[:2]))
    pack = Path(".lake/build/lib/lean/T/N.usepack")
    shutil.copyfile(y / "dep" / pack, x / "dep" / pack)
    print("PLANTED:", y / "dep" / pack, "->", x / "dep" / pack, flush=True)
    put(x / "dep/T/M.lean", 'def T.b : Bool := true\ndef T.unrelated : Nat := 7\n')
    rc, observed, log = run(x / "a", name + "-after")
    built = re.search(r'\bBuilt T\.N(?:\s|$)', log) is not None
    detail = dict(observed=observed, built=built, after_exit=rc)
    if rc or observed is None:
        raise Invalid(dict(reason="the last build failed", **detail))
    if not built and observed != "Bool":
        return "GAP", detail
    if observed == "Bool":
        return "NO GAP", detail
    raise Invalid(dict(reason="the last build compiled and printed another type", **detail))


def stale(name):
    """A compile killed after it wrote its outputs leaves its own directory; the next compile of the module removes it."""
    root = ROOT / name
    inc = root / "inc"
    make(inc, 0)
    seed = run(inc / "a", name + "-seed")
    if seed[0]:
        raise Invalid(dict(reason="the seed build failed"))
    put(inc / "dep/T/N.lean", N + '-- force a new compile\n')
    gate = root / "gate"
    a, alog, _ = start_gated(inc / "a", gate, name + "-a")
    try:
        stopped = await_gate(a, gate)
        if stopped is None:
            raise Invalid(dict(reason="A did not reach its gate", a_exit=a.poll()))
        a.kill()
        a.wait(timeout=30)
    finally:
        Path(str(gate) + ".go").touch()
        if a.poll() is None:
            a.kill()
            a.wait(timeout=30)
        alog.close()
    left = Path(stopped).parent
    print("KILLED-COMPILE-DIR:", left, left.exists(), flush=True)
    if left.resolve() == (inc / "dep/.lake/build/lib/lean/T").resolve():
        return "NO STAGE", dict(left=str(left))
    if not left.exists():
        raise Invalid(dict(reason="the killed compile left no directory of its own", gate=stopped))
    rc, observed, log = run(inc / "a", name + "-after")
    built = re.search(r'\bBuilt T\.N(?:\s|$)', log) is not None
    detail = dict(left=str(left), observed=observed, built=built, after_exit=rc, still_there=left.exists())
    if rc or not built:
        raise Invalid(dict(reason="the next build did not compile T.N", **detail))
    return ("GAP" if left.exists() else "NO GAP"), detail


def race(name):
    root = ROOT / name
    f0, f1, inc = root / "f0", root / "f1", root / "inc"
    make(f0, 0, True)
    make(f1, 1, True)
    make(inc, 0)
    b0, b1, seed = run(f0 / "a", name + "-f0"), run(f1 / "a", name + "-f1"), run(inc / "a", name + "-seed")
    if any(x[0] or x[1] is None for x in [b0, b1, seed]) or b0[1] == b1[1]:
        raise Invalid(dict(reason="fresh control failed", fresh0=b0[:2], fresh1=b1[:2], seed=seed[:2]))
    put(inc / "dep/T/N.lean", N + '-- force a new compile\n')
    agate, bgate = root / "gate-a", root / "gate-b"
    a, alog, alogpath = start_gated(inc / "a", agate, name + "-a")
    bproc = blog = None
    detail = dict(fresh0=b0[1], fresh1=b1[1])
    try:
        stopped = await_gate(a, agate)
        if stopped is None:
            raise Invalid(dict(reason="A did not reach its gate", a_exit=a.poll()))
        print("A-GATE:", stopped, flush=True)
        put(inc / "dep/T/M.lean", 'def T.b : Bool := true\n')
        if name == "crash":
            bproc, blog, blogpath = start_gated(inc / "b", bgate, name + "-b")
            bstopped = await_gate(bproc, bgate)
            if bstopped is None:
                raise Invalid(dict(reason="B did not reach its gate", b_exit=bproc.poll()))
            print("B-GATE:", bstopped, flush=True)
            # B's compile wrote a whole usage record where B's Lake is about to read it
            busage = json.loads(Path(bstopped).read_text())
            print("B-USAGE:", json.dumps({k: busage.get(k) for k in ["noskip", "resolvedAll"]}), flush=True)
        else:
            bres = run(inc / "b", name + "-b")
            if bres[0] or bres[1] != b1[1]:
                raise Invalid(dict(reason="B failed or read another type", b=bres[:2]))
            detail["raced_b"] = bres[1]
        Path(str(agate) + ".go").touch()
        arc = a.wait(timeout=300)
        alog.close()
        atext = alogpath.read_text()
        print(atext, end="", flush=True)
        detail.update(raced_a=values(atext), a_exit=arc)
        if arc or values(atext) != b0[1]:
            raise Invalid(dict(reason="A failed or did not read the old type", **detail))
        if bproc is not None:
            if bproc.poll() is not None:
                raise Invalid(dict(reason="B left its gate before the intended crash", b_exit=bproc.returncode))
            bproc.kill()
            detail["b_exit"] = bproc.wait(timeout=30)
            print("INTENTIONAL-B-CRASH:", detail["b_exit"], flush=True)
            blog.close()
            print((ROOT / (name + "-b.log")).read_text(), end="", flush=True)
    finally:
        Path(str(agate) + ".go").touch()
        Path(str(bgate) + ".go").touch()
        for p in (a, bproc):
            if p is not None and p.poll() is None:
                p.kill()
                p.wait(timeout=30)
        for f in (alog, blog):
            if f is not None and not f.closed:
                f.close()
    # The import changes again without changing `T.b`: a keep must replay `Bool`, never A's `Nat` with B's record
    put(inc / "dep/T/M.lean", 'def T.b : Bool := true\ndef T.unrelated : Nat := 7\n')
    rc, observed, log = run(inc / "a", name + "-after")
    built = re.search(r'\bBuilt T\.N(?:\s|$)', log) is not None
    detail.update(observed=observed, built=built, after_exit=rc)
    if rc or observed is None:
        raise Invalid(dict(reason="the last build failed", **detail))
    if not built and observed != b1[1]:
        return "GAP", detail
    if observed == b1[1]:
        return "NO GAP", detail
    raise Invalid(dict(reason="the last build compiled and printed another type", **detail))


for name in sys.argv[1:] or os.environ.get("CASES", "").split() or ["control", "crash", "nocrash", "stale", "planted"]:
    try:
        status, detail = {"control": control, "stale": stale, "planted": planted}.get(name, race)(name)
    except Invalid as e:
        status, detail = "INVALID", e.args[0]
    RESULTS.append(dict(name=name, status=status, **detail))
    print(f"LAYER1-RESULT[{name}]: {status}: {json.dumps(detail)}", flush=True)
(ROOT / "results.json").write_text(json.dumps(RESULTS, indent=2))
print("LAYER1-SUMMARY:", json.dumps([(r["name"], r["status"]) for r in RESULTS]), flush=True)
raise SystemExit(0 if RESULTS and all(r["status"] in ("NO GAP", "NO STAGE") for r in RESULTS) else 1)
