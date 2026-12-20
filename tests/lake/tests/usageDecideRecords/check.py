#!/usr/bin/env python3
"""check.py FILE MODULES EXPECT...: checks a build's usage-cutoff decision records (LAKE_USAGE_DECISIONS, LINUX-2693).

FILE is the JSON-lines file the build wrote; MODULES is a comma-separated list of the modules the build has jobs for:
each must have exactly one terminal record, with a known result (a module with none, or two, fails). Every record must
carry the format version 1 (Lake.DecisionRecord.formatVersion; a record of another version, or with none, fails),
name its module as a component array and have a known kind. Each EXPECT is one of:

  M:terminal=RESULT[@CANDIDATE]   M's terminal result (and its candidate: `trace` or `index`, which matches any entry);
                                  RESULT may list alternatives, as `traceReuse|inputHashRestore`
  M:terminal!=RESULT              M's terminal result is not RESULT
  M:attempt=DECISION@CANDIDATE    M has an attempt with that decision (`keep`/`compile`) on that candidate kind
  M:noattempt                     M has no attempt record
  M:site.rule=RULE                M's last attempt refused with that rule
  M:site.module=NAME              ... at that module
  M:facts.FACT=STATUS             M's last attempt read FACT with that status (`ok`, `error`, `absent`, `notRead`)
  M:keepRejected=BY               M has a keepRejected record by BY (`keepOutputs`, `sourceChanged`)
  M:noVerdict                     M has a noVerdict record
  M:order=KIND,KIND,...           M's records of these kinds appear in this order (other kinds are skipped)
  M:envelope=CANDIDATE            M has exactly one line in the merge-queue gate's envelope shape: kind `attempt`,
                                  `version` 1 as its last key, the module as a component array, a candidate of kind
                                  CANDIDATE, decision `keep`, and `site` and `reason` null (the gate compiles on zero
                                  such lines or two)

Prints the failures and exits 1 if any, else prints `records: ok`.
"""
import json, sys

KINDS = {"attempt", "noVerdict", "keepRejected", "mode", "terminal"}
# Lake.DecisionRecord.formatVersion: a record of another version, or with none, is refused
VERSION = 1
RESULTS = {"traceReuse", "inputHashRestore", "archiveUnpack", "serviceHit", "indexRestore", "kept", "compiled",
           "compileFailed", "otherFailure", "blocked"}


def name_of(j):
    if not isinstance(j, list) or not j or not all(isinstance(c, (str, int)) for c in j):
        return None
    return ".".join(str(c) for c in j)


def main():
    path, modules, expects = sys.argv[1], sys.argv[2].split(","), sys.argv[3:]
    fails = []
    recs = {}
    raw = {}
    try:
        lines = open(path).read().splitlines()
    except OSError as e:
        print(f"FAIL: cannot read {path}: {e}")
        sys.exit(1)
    if not lines:
        fails.append("the file holds no record")
    for i, line in enumerate(lines):
        try:
            r = json.loads(line)
        except ValueError:
            fails.append(f"line {i + 1} is not JSON")
            continue
        if "version" not in r:
            fails.append(f"line {i + 1}: a record without a version")
            continue
        if r["version"] != VERSION or isinstance(r["version"], bool):
            fails.append(f"line {i + 1}: a record of format version {r['version']}, not {VERSION}")
            continue
        m = name_of(r.get("module"))
        if m is None:
            fails.append(f"line {i + 1}: module is not a component array: {r.get('module')}")
            continue
        if r.get("kind") not in KINDS:
            fails.append(f"line {i + 1}: unknown kind {r.get('kind')}")
            continue
        recs.setdefault(m, []).append(r)
        raw.setdefault(m, []).append(line)
    for m in modules:
        terms = [r for r in recs.get(m, []) if r["kind"] == "terminal"]
        if len(terms) != 1:
            fails.append(f"{m}: {len(terms)} terminal records, expected exactly 1")
        elif terms[0].get("result") not in RESULTS:
            fails.append(f"{m}: terminal result {terms[0].get('result')} is not a known one")
    for e in expects:
        m, _, rest = e.partition(":")
        rs = recs.get(m, [])
        attempts = [r for r in rs if r["kind"] == "attempt"]
        terms = [r for r in rs if r["kind"] == "terminal"]
        term = terms[0] if len(terms) == 1 else None
        ok = True
        if rest.startswith("terminal!="):
            ok = term is not None and term.get("result") != rest.split("=", 1)[1]
        elif rest.startswith("terminal="):
            want = rest.split("=", 1)[1]
            res, _, cand = want.partition("@")
            ok = term is not None and term.get("result") in res.split("|")
            if ok and cand:
                c = term.get("candidate")
                ok = (c == "trace") if cand == "trace" else (c is not None and c != "trace")
        elif rest.startswith("attempt="):
            dec, _, cand = rest.split("=", 1)[1].partition("@")
            ok = any(r.get("decision") == dec and (r.get("candidate") or {}).get("kind") == cand for r in attempts)
        elif rest == "noattempt":
            ok = not attempts
        elif rest.startswith("site."):
            key, _, want = rest[5:].partition("=")
            site = (attempts[-1].get("site") or {}) if attempts else {}
            got = site.get(key)
            got = name_of(got) if key == "module" else got
            ok = got == want
        elif rest.startswith("facts."):
            key, _, want = rest[6:].partition("=")
            facts = attempts[-1].get("facts", {}) if attempts else {}
            ok = facts.get(key) == want
        elif rest.startswith("keepRejected="):
            by = rest.split("=", 1)[1]
            ok = any(r["kind"] == "keepRejected" and r.get("by") == by for r in rs)
        elif rest.startswith("envelope="):
            cand = rest.split("=", 1)[1]
            env = [l for l, r in zip(raw.get(m, []), rs)
                   if r["kind"] == "attempt" and r.get("decision") == "keep" and r.get("site") is None
                   and r.get("reason") is None and "site" in r and "reason" in r
                   and isinstance(r.get("module"), list) and (r.get("candidate") or {}).get("kind") == cand
                   and l.endswith('"version":1}')]
            ok = len(env) == 1
            if ok:
                print(f"envelope of {m}: {env[0][:600]}")
        elif rest == "noVerdict":
            ok = any(r["kind"] == "noVerdict" for r in rs)
        elif rest.startswith("order="):
            want = rest.split("=", 1)[1].split(",")
            got = [r["kind"] for r in rs if r["kind"] in want]
            ok = got == want
        else:
            fails.append(f"unknown expectation {e}")
            continue
        if not ok:
            fails.append(f"{e}: not met; {m}'s records: {json.dumps(rs)[:1500]}")
    for f in fails:
        print("FAIL:", f)
    if fails:
        sys.exit(1)
    print("records: ok")


if __name__ == "__main__":
    main()
