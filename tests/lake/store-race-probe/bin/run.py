#!/usr/bin/python3 -I
"""run.py --tc DIR --fixture NAME --n N --cache off|on|warm --tag TAG [--env K=V ...] [--threads N] [--timeout S]

Each rep: a fresh copy of the fixture and (cold) a fresh LAKE_CACHE_DIR, then `nice -n 19 lake build` (default
targets). Detectors, per rep:
  dup      lines `dup <key>` in the instrumented Lake's store log (a creation that found the key stored by another
           creation between its lookup and its store); UNKNOWN when the Lake writes no store log
  creates  keys with more than one `create` line in the store log
  lean2x   `.olean` paths that `lean ... -o PATH` was run for more than once (wrapper log of bin/lean)
  cap2x    job captions printed more than once as `Built X`/`Building X`/`Replayed X`/`Fetched X`/`Restored X`
  mism     .olean/.ilean/.c files whose SHA-256 differs from the reference build (one build with one thread)
"""
import argparse, collections, hashlib, json, os, re, shutil, subprocess, sys, tempfile, time

R = "/work/storerace-scratch"
ap = argparse.ArgumentParser()
ap.add_argument("--tc", required=True)
ap.add_argument("--fixture", required=True)
ap.add_argument("--n", type=int, default=10)
ap.add_argument("--cache", choices=["off", "on", "warm"], default="off")
ap.add_argument("--tag", required=True)
ap.add_argument("--env", action="append", default=[])
ap.add_argument("--threads", type=int, default=0)
ap.add_argument("--timeout", type=int, default=600)
ap.add_argument("--keep", action="store_true")
ap.add_argument("--no-ref", action="store_true")
ap.add_argument("--target", action="append", default=[])
ap.add_argument("--incr", default="", help="prime build, append a def to this fixture file, then the measured build")
ap.add_argument("--remote", action="store_true",
                help="service mode against the release line's own fake service (tests/lake/tests/remoteExec)")
a = ap.parse_args()

tc = os.path.realpath(a.tc)
fixture = os.path.join(R, "fixtures", a.fixture)
out = os.path.join(R, "runs", a.tag)
os.makedirs(out, exist_ok=True)
extra = dict(kv.split("=", 1) for kv in a.env)

base_env = {k: v for k, v in os.environ.items()
            if not (k.startswith("LAKE") or k.startswith("LEAN") or k.startswith("ELAN") or k.startswith("STORE_RACE"))}
base_env["PATH"] = f"{tc}/bin:{R}/ldshim:" + base_env.get("PATH", "/usr/bin:/bin")

CAP = re.compile(r"\] (Built|Building|Replayed|Fetched|Restored|Running|Ran) (\S+)")


FAKE = "/work/wt-store-race-r25/tests/lake/tests/remoteExec/fake_lean_remote.py"


def build(wd, cache_dir, cache_on, logdir, threads, env_extra, remote=False):
    env = dict(base_env)
    env.update({"LAKE_CACHE_DIR": cache_dir, "LAKE_ARTIFACT_CACHE": "true" if cache_on else "false",
                "STORE_RACE_LEAN_LOG": f"{logdir}/lean.log", "LAKE_STORE_RACE_LOG": f"{logdir}/store.log"})
    if threads:
        env["LEAN_NUM_THREADS"] = str(threads)
    env.update(env_extra)
    if remote:
        env.update({"LAKE_REMOTE_EXEC": "grpc://fake:1", "LAKE_REMOTE_EXEC_CLIENT": FAKE,
                    "FAKE_CAS": f"{logdir}/cas", "FAKE_LOG": f"{logdir}/fake.log",
                    "LAKE_REMOTE_EXEC_TOOLCHAIN": "sha256:" + "0" * 63 + "1", "LAKE_REMOTE_EXEC_SYSROOT": tc,
                    "LAKE_REMOTE_EXEC_LOG": f"{logdir}/remote.jsonl"})
    t0 = time.monotonic()
    try:
        p = subprocess.run(["nice", "-n", "19", "timeout", str(a.timeout), f"{tc}/bin/lake", "build"] + a.target,
                           cwd=wd, env=env,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        rc, text = p.returncode, p.stdout
    except Exception as e:  # noqa
        rc, text = -1, repr(e)
    dt = time.monotonic() - t0
    with open(f"{logdir}/build.log", "w") as f:
        f.write(text)
    return rc, dt, text


def hashes(wd):
    res = {}
    b = os.path.join(wd, ".lake", "build")
    for dp, _, fs in os.walk(b):
        for fn in fs:
            if fn.endswith((".olean", ".ilean", ".c")):
                p = os.path.join(dp, fn)
                with open(p, "rb") as f:
                    res[os.path.relpath(p, b)] = hashlib.sha256(f.read()).hexdigest()
    return res


def detect(logdir, text):
    d = {}
    sl = f"{logdir}/store.log"
    if os.path.exists(sl):
        lines = open(sl).read().splitlines()
        d["store_lines"] = len(lines)
        tids = collections.Counter(l.rsplit(" tid=", 1)[1] for l in lines if l.startswith("create ") and " tid=" in l)
        lines = [l.rsplit(" tid=", 1)[0] for l in lines]
        d["dup"] = [l[4:] for l in lines if l.startswith("dup ")]
        d["wait"] = sum(1 for l in lines if l.startswith("wait "))
        c = collections.Counter(l[7:] for l in lines if l.startswith("create "))
        d["ncreates"] = sum(c.values())
        d["creates2x"] = sorted(k for k, v in c.items() if v > 1)
        # threads that ran creations: their count, and the share of creations on the busiest one
        d["create_tids"] = len(tids) if tids else None
        d["create_top_tid_share"] = round(max(tids.values()) / sum(tids.values()), 3) if tids else None
    else:
        d["store_lines"] = None
        d["dup"] = None
    ll = f"{logdir}/lean.log"
    c = collections.Counter()
    nlean = 0
    if os.path.exists(ll):
        for line in open(ll):
            nlean += 1
            m = re.search(r"(?:^| )-o (\S+\.olean)", line)
            if m:
                c[m.group(1)] += 1
    d["lean_runs"] = nlean
    d["lean_compiles"] = sum(c.values())
    d["lean2x"] = sorted(os.path.basename(k) for k, v in c.items() if v > 1)
    caps = collections.Counter(m.group(2) for m in CAP.finditer(text))
    d["caps"] = sum(caps.values())
    d["cap2x"] = sorted(k for k, v in caps.items() if v > 1)
    fl = f"{logdir}/fake.log"
    if os.path.exists(fl):
        runs = collections.Counter()
        for line in open(fl):
            try:
                e = json.loads(line)
            except ValueError:
                continue
            if e.get("method") == "run":
                runs[e.get("params", {}).get("target")] += 1
        d["fake_runs"] = sum(runs.values())
        d["run2x"] = sorted(str(k) for k, v in runs.items() if v > 1)
    return d


def fresh_copy(tag):
    wd = tempfile.mkdtemp(prefix=f"{tag}.", dir=out)
    shutil.copytree(fixture, os.path.join(wd, "p"))
    return wd


summary = {"tag": a.tag, "tc": tc, "fixture": a.fixture, "cache": a.cache, "env": extra, "threads": a.threads,
           "lake": subprocess.run([f"{tc}/bin/lake", "--version"], stdout=subprocess.PIPE, text=True).stdout.strip(),
           "start": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "reps": []}

ref = None
if not a.no_ref:
    wd = fresh_copy("ref")
    rc, dt, text = build(os.path.join(wd, "p"), os.path.join(wd, "cache"), False, wd, 1, {})
    if rc != 0:
        print(f"REF build failed rc={rc}; see {wd}/build.log", flush=True)
        sys.exit(2)
    ref = hashes(os.path.join(wd, "p"))
    summary["ref"] = {"dir": wd, "files": len(ref), "rc": rc, "secs": round(dt, 2), **detect(wd, text)}
    print(f"REF files={len(ref)} secs={dt:.1f} lean_compiles={summary['ref']['lean_compiles']}", flush=True)
    shutil.rmtree(os.path.join(wd, "p", ".lake"), ignore_errors=True)

warm_cache = None
if a.cache == "warm":
    wd = fresh_copy("prime")
    warm_cache = os.path.join(wd, "cache")
    rc, dt, text = build(os.path.join(wd, "p"), warm_cache, True, wd, 0, {})
    print(f"PRIME rc={rc} secs={dt:.1f}", flush=True)
    if rc != 0:
        sys.exit(3)
    shutil.rmtree(os.path.join(wd, "p", ".lake"), ignore_errors=True)

for i in range(a.n):
    wd = fresh_copy(f"r{i:02d}")
    cache = warm_cache or os.path.join(wd, "cache")
    if a.incr:
        os.makedirs(os.path.join(wd, "prime"), exist_ok=True)
        prc, _, ptext = build(os.path.join(wd, "p"), cache, a.cache != "off", os.path.join(wd, "prime"), a.threads,
                              extra, remote=a.remote)
        if prc != 0:
            print(f"  prime build failed rc={prc}: " + " | ".join(ptext.strip().splitlines()[-4:]), flush=True)
        with open(os.path.join(wd, "p", a.incr), "a") as f:
            f.write(f"\ndef incrEdit{i} : Nat := {i}\n")
    rc, dt, text = build(os.path.join(wd, "p"), cache, a.cache != "off", wd, a.threads, extra, remote=a.remote)
    h = hashes(os.path.join(wd, "p"))
    d = detect(wd, text)
    mism = None if ref is None else sorted(k for k in set(ref) | set(h) if ref.get(k) != h.get(k))
    rep = {"i": i, "dir": wd, "rc": rc, "secs": round(dt, 2), "files": len(h), "mism": mism, **d}
    summary["reps"].append(rep)
    hit = bool(d["dup"]) or bool(d["lean2x"]) or bool(d["cap2x"]) or rc != 0 or bool(mism)
    dupn = "UNKNOWN" if d["dup"] is None else len(d["dup"])
    print(f"rep {i:02d} rc={rc} secs={dt:.1f} files={len(h)} dup={dupn} wait={d.get('wait')} "
          f"creates={d.get('ncreates')} creates2x={len(d.get('creates2x') or [])} tids={d.get('create_tids')} "
          f"toptid={d.get('create_top_tid_share')} lean_compiles={d['lean_compiles']} "
          f"lean2x={d['lean2x']} caps={d['caps']} cap2x={d['cap2x']} mism={None if mism is None else len(mism)}"
          + (f" fake_runs={d['fake_runs']} run2x={d['run2x']}" if "fake_runs" in d else (" fake_runs=UNKNOWN" if a.remote else ""))
          + (f" dupkeys={sorted(set(d['dup']))[:8]}" if d["dup"] else ""), flush=True)
    if rc != 0:
        print("  tail: " + " | ".join(text.strip().splitlines()[-6:]), flush=True)
    if not a.keep:
        shutil.rmtree(os.path.join(wd, "p", ".lake"), ignore_errors=True)
        if a.cache != "warm":
            shutil.rmtree(cache, ignore_errors=True)
        shutil.rmtree(os.path.join(wd, "cas"), ignore_errors=True)

reps = summary["reps"]
def count(f):
    return sum(1 for r in reps if f(r))
summary["end"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
summary["totals"] = {
    "n": len(reps),
    "failed": count(lambda r: r["rc"] != 0),
    "dup_reps": None if any(r["dup"] is None for r in reps) else count(lambda r: r["dup"]),
    "lean2x_reps": count(lambda r: r["lean2x"]),
    "cap2x_reps": count(lambda r: r["cap2x"]),
    "mism_reps": None if ref is None else count(lambda r: r["mism"]),
    "creates_min": min((r.get("ncreates") or 0) for r in reps) if reps else 0,
    "lean_compiles_min": min(r["lean_compiles"] for r in reps) if reps else 0,
    "run2x_reps": count(lambda r: r.get("run2x")) if a.remote else None,
    "fake_runs_min": min((r.get("fake_runs") or 0) for r in reps) if (reps and a.remote) else None,
}
with open(os.path.join(out, "summary.json"), "w") as f:
    json.dump(summary, f, indent=1)
print("TOTALS " + json.dumps(summary["totals"]), flush=True)
