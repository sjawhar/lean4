#!/usr/bin/env python3
"""check.py FILE MODULES EXPECT...: checks a build's usage-cutoff decision records (LAKE_USAGE_DECISIONS, LINUX-2693).

FILE is the JSON-lines file the build wrote; MODULES is a comma-separated list of the modules the build has jobs for:
each must have exactly one terminal record, with a known result (a module with none, or two, fails). Every record must
carry the format version 6 (Lake.DecisionRecord.formatVersion; a record of another version, or with none, fails),
have exactly its kind's version-6 keys (KEYS; for an attempt also its candidate's, site's and facts' keys, and facts'
`views`, `viewsE` and `extraOlean` sub-keys; an attempt's `verdictNs` a natural number; a terminal's `uncovered` an
object from rule to a positive count), name its module as a component array and have a known kind; a site's `cause`
must be one of CAUSES (tests/lake/tests/usageKeys.causes). Each EXPECT is one of:

  M:terminal=RESULT[@CANDIDATE]   M's terminal result (and its candidate: `trace` or `index`, which matches any entry);
                                  RESULT may list alternatives, as `traceReuse|inputHashRestore`
  M:terminal!=RESULT              M's terminal result is not RESULT
  M:attempt=DECISION@CANDIDATE    M has an attempt with that decision (`keep`/`compile`) on that candidate kind
  M:noattempt                     M has no attempt record
  M:site.rule=RULE                M's last attempt refused with that rule
  M:site.module=NAME              ... at that module
  M:site.FIELD=VALUE              ... with that value of the site's field (`extension` and `declaration` given as
                                  names, `/`-separated; `construct` as compact JSON, an array of name component
                                  arrays; `cause`, `useKind`, `recorders`, `tables`, `tree`, `query`, `stop`, `key` as
                                  written)
  M:facts.FACT=STATUS             M's last attempt read FACT with that status (`ok`, `error`, `absent`, `notRead`)
  M:uncovered=JSON                M's terminal `uncovered` is the object JSON (rule to count; `{}` for none)
  M:keepRejected=BY               M has a keepRejected record by BY (`keepOutputs`, `sourceChanged`)
  M:noVerdict                     M has a noVerdict record
  M:order=KIND,KIND,...           M's records of these kinds appear in this order (other kinds are skipped)
  M:envelope=CANDIDATE            M has exactly one line in the merge-queue gate's envelope shape: kind `attempt`,
                                  `version` 6 as its last key, the module as a component array, a candidate of kind
                                  CANDIDATE, decision `keep`, and `site` and `reason` null (the gate compiles on zero
                                  such lines or two)

Prints the failures and exits 1 if any, else prints `records: ok`.
"""
import json, os, sys

KINDS = {"attempt", "noVerdict", "keepRejected", "mode", "terminal"}
# Lake.DecisionRecord.formatVersion: a record of another version, or with none, is refused
VERSION = 6
# The exact keys of each kind of record at version 6 (the merge-queue gate's reader refuses any other key): a change to
# a record's fields must bump the version. Version 2 added the facts recordedFlat and viewsE; 3 (LINUX-4034) the site's
# structured fields, an attempt's verdictNs and a terminal's uncovered; 4 the site's recorders and tables; 5 the site's
# query and key; 6 an attempt's keepCause and join (the closure join, LINUX-4034)
KEYS = {
    "attempt": {"version", "module", "kind", "candidate", "decision", "site", "reason", "facts", "verdictNs",
                "keepCause", "join"},
    "noVerdict": {"version", "module", "kind", "reason"},
    "keepRejected": {"version", "module", "kind", "candidate", "by"},
    "mode": {"version", "module", "kind", "mode"},
    "terminal": {"version", "module", "kind", "result", "candidate", "uncovered"},
}
FACT_KEYS = {"binding", "modsys", "closureChangedFast", "recordedClosure", "recordedFlat", "usage", "resolved",
             "importOrder", "kernelDisjoint", "views", "viewsE", "extraOlean"}
VIEW_KEYS = {"ok", "absent"}
EXTRA_KEYS = {"ok", "error"}
SITE_KEYS = {"rule", "check", "module", "artifact", "extension", "tree", "query", "stop", "cause", "key", "useKind",
             "declaration", "construct", "recorders", "tables"}
CANDIDATE_KEYS = {"trace": {"kind"}, "index": {"kind", "entry"}}
# The whole-read causes (Lean.ModuleUsage.WholeCause.name), one per line of tests/lake/tests/usageKeys.causes
_CAUSES_FILE = os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "usageKeys.causes")
CAUSES = {l.split("#")[0].strip() for l in open(_CAUSES_FILE)} - {""}


def schema_errors(r):
    """The ways record `r` departs from its kind's exact version-6 key set (KEYS and the nested sets)."""
    errs = []
    want = KEYS[r["kind"]]
    if set(r) != want:
        errs.append(f"keys {sorted(set(r) ^ want)} differ from the {r['kind']} schema")
    c = r.get("candidate", None)
    if "candidate" in want and r["kind"] != "terminal" or isinstance(c, dict):
        if not isinstance(c, dict) or c.get("kind") not in CANDIDATE_KEYS or set(c) != CANDIDATE_KEYS[c["kind"]]:
            errs.append(f"candidate {c} is not a trace or index candidate")
    if r["kind"] == "terminal":
        u = r.get("uncovered")
        if not isinstance(u, dict) or not all(isinstance(n, int) and not isinstance(n, bool) and n > 0
                                              for n in u.values()):
            errs.append(f"uncovered {u} is not an object from rule to a positive count")
    if r["kind"] == "attempt":
        ns = r.get("verdictNs")
        if not isinstance(ns, int) or isinstance(ns, bool) or ns < 0:
            errs.append(f"verdictNs {ns} is not a natural number")
        kc = r.get("keepCause")
        if kc is not None and (kc != "closure-join" or r.get("decision") != "keep" or r.get("join") is None):
            errs.append(f"keepCause {kc} is not null, nor closure-join on a keep with its join")
        j = r.get("join")
        if j is not None and (not isinstance(j, dict) or set(j) != {"joined", "departed"} or not all(
                isinstance(j[k], list) and all(name_of(n) is not None for n in j[k]) for k in j)):
            errs.append(f"join {j} is not null nor an object of joined and departed module names")
        site = r.get("site")
        if site is not None and (not isinstance(site, dict) or set(site) != SITE_KEYS):
            errs.append(f"site {site} has not the keys {sorted(SITE_KEYS)}")
        elif site is not None and site["cause"] is not None and site["cause"] not in CAUSES:
            errs.append(f"site cause {site['cause']} is not one of {sorted(CAUSES)}")
        f = r.get("facts")
        if not isinstance(f, dict) or set(f) != FACT_KEYS:
            errs.append(f"facts keys {sorted(set(f or {}) ^ FACT_KEYS)} differ from the schema")
        else:
            for v in ("views", "viewsE"):
                if not isinstance(f[v], dict) or set(f[v]) != VIEW_KEYS:
                    errs.append(f"facts.{v} {f[v]} has not the keys {sorted(VIEW_KEYS)}")
            if not isinstance(f["extraOlean"], dict) or set(f["extraOlean"]) != EXTRA_KEYS:
                errs.append(f"facts.extraOlean {f['extraOlean']} has not the keys {sorted(EXTRA_KEYS)}")
            for k in FACT_KEYS - {"views", "viewsE", "extraOlean"}:
                if f[k] not in ("ok", "error", "absent", "notRead"):
                    errs.append(f"facts.{k} is {f[k]}")
    return errs
RESULTS = {"traceReuse", "inputHashRestore", "archiveUnpack", "serviceHit", "indexRestore", "kept", "compiled",
           "compileFailed", "otherFailure", "blocked"}


def name_of(j):
    """A module name as the tuple of its components (`Lean.ModuleUsage.nameToJson`'s array: non-empty strings, and
    non-negative integers for numeric components), or None. Names are compared as tuples, as the merge-queue gate's
    reader compares them (usage_records.py `_components`), so `["T.B"]` is not `["T","B"]`."""
    if not isinstance(j, list) or not j or not all(
            (isinstance(c, str) and c) or (isinstance(c, int) and not isinstance(c, bool) and c >= 0) for c in j):
        return None
    return tuple(j)


def name_arg(s):
    """A module name given on the command line: components separated by `/` (so `T/B` is `("T","B")`), each numeric
    component written `#N`."""
    return tuple(int(c[1:]) if c.startswith("#") else c for c in s.split("/"))


def main():
    path, modules, expects = sys.argv[1], [name_arg(m) for m in sys.argv[2].split(",")], sys.argv[3:]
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
        for err in schema_errors(r):
            fails.append(f"line {i + 1}: {err}")
        recs.setdefault(m, []).append(r)
        raw.setdefault(m, []).append(line)
    for m in modules:
        terms = [r for r in recs.get(m, []) if r["kind"] == "terminal"]
        if len(terms) != 1:
            fails.append(f"{m}: {len(terms)} terminal records, expected exactly 1")
        elif terms[0].get("result") not in RESULTS:
            fails.append(f"{m}: terminal result {terms[0].get('result')} is not a known one")
    for e in expects:
        mstr, _, rest = e.partition(":")
        m = name_arg(mstr)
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
            if key in ("module", "extension", "declaration"):
                got = "/".join(str(c) for c in name_of(got) or ())
            elif key in ("tree", "query", "stop") and got is not None:
                got = str(got)
            elif key == "construct":
                # the kinds, each a name component array, as compact JSON (a kind can hold a comma)
                got = json.dumps(got, separators=(",", ":"), ensure_ascii=False)
            ok = got == want
        elif rest.startswith("uncovered="):
            ok = term is not None and term.get("uncovered") == json.loads(rest.split("=", 1)[1])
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
                   and l.endswith(f'"version":{VERSION}}}')]
            ok = len(env) == 1
            if ok:
                print(f"envelope of {mstr}: {env[0][:600]}")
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
