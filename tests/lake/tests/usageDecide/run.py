#!/usr/bin/env python3
"""The Lake side of the usage cutoff's shared case table (LINUX-2693): runs the rows of `cases.json` through Lake's
build, the caller (a) of the design (dispatch://LINUX-2693/artifact/usage-decide-api-md, section 6), and through
`decidePure`, the caller (c): with LAKE_USAGE_DECIDE_REPLAY, Lake replays each decision through `decidePure` on
`Facts Id` that hold, at once, the answers its facts gave, and logs `usage decide replay: M: same` or an error with both
decisions; with LAKE_USAGE_DECIDE_EAGER, Lake also decides through `decidePure` on facts read eagerly from the same
files, as the gate reads them, twice: with the build's memoization (the toolchain index and the seal reach map, `usage
decide eager: M: same`) and without it (`usage decide eagerbare: M: same`), which catches a lazy reader that drifts
from the files and a memoization that changes a decision. Lake's own decision uses the memoization, so a row checks
three ways: Lake's build with it, `decidePure` with it and `decidePure` without it. Each expected module's decisions
must replay the same, and decide the same eagerly both ways. Nine controls run a row with one
side damaged, and its expected module must log a disagreement, which shows that one is seen: on `keep_unused_change`,
`control_drop_views` drops every view of the replay (LAKE_USAGE_DECIDE_REPLAY=drop-views), `control_eager_perturb`
feeds the eager reader the `.olean`'s bytes with one byte changed (LAKE_USAGE_DECIDE_EAGER=perturb), and
`control_eager_poison` replaces the build's cached parse of the module's own `.usekey` with a key that records another
`.olean`, leaving the file as it is (LAKE_USAGE_DECIDE_EAGER=poison-cache): the lazy decision reads the poisoned parse,
so an eager reader that reads the bytes must disagree; on `compile_direct_key`, `control_replay_unrecorded` drops the
recorded answer of the closure shortcut from the replay (LAKE_USAGE_DECIDE_REPLAY=drop-closure-fast), where the real
answer (true: the direct import has no key) equals the replay's stand-in, so only a report of the unrecorded question
can show it; on `compile_seal_breach`, `control_drop_import_all` drops every `import all` flag of the eager reader's
edges (LAKE_USAGE_DECIDE_EAGER=drop-import-all, the shape of `parity.py --drop-import-all`), and the eager decision must
then not refuse at the seal (`seal-breach`); `control_records_drop_import_all` does the same to the flags of the header
records the eager reader takes its edges from (LAKE_USAGE_DECIDE_EAGER=records-drop-import-all). Four controls damage
one fact of the module-file cutoff each, and the damaged side must refuse at the rule that reads it: on
`modfile_flat_keep`, `control_flip_flat` negates the replay's `recordedFlat` (LAKE_USAGE_DECIDE_REPLAY=flip-flat,
refusal `flat-changed`) and `control_swap_levels` swaps the replay's exported and private levels
(`ClosureModule.level`; swap-levels, refusal `closure-changed` from the rows); on `modfile_composed_deep_keep`,
`control_flip_module` negates the replay's `isModule` (flip-module, refusal `flat-changed`); on
`modfile_exported_view_keep`, `control_drop_views_e` drops every exported view of the eager reader (`viewE`;
LAKE_USAGE_DECIDE_EAGER=drop-views-e, refusal `no-exported-view`). With USAGE_DECIDE_EAGER=records, every row runs
with the eager reader's edges from each module's header record (`lake usage-header`'s, read back strictly), as the gate
takes them from the usage tools, and must decide the same; the controls and the `buck_*` cases then do not run again.
The `buck_*` cases run rows with the eager reader on the gate's input as it is today (LAKE_USAGE_DECIDE_EAGER=buck):
edges that carry module names only, every `import all` flag unknown. A row whose closure has an edge to a sealed
module, `import all` or not, must then refuse at the seal with a reason that names the unknown flag; a row without one
must decide as Lake does. The merge-queue gate's `parity.py` runs the same rows through `usage_verdict`.

A row is an object with exactly these fields:
  name         the row's name;
  base         {path: text}, the files of the package's base state;
  edits        [{path: text}], one edit (a scenario) or two (a sequence, decided after each);
  expect       [{module, class: keep|compile, reason: prefix|null, site}], the decisions after the last edit; `site` is
               null (not checked; always null for a keep) or the refusal site, an object with exactly `rule`, `check`,
               `module` (a dotted name) and `artifact`, and for a `closure-changed` site optionally also `cause` and
               `tables` (LINUX-4034), each a string or null, which must equal the site of the module's last attempt
               on its own outputs in the build's decision records (LAKE_USAGE_DECISIONS);
  mustCompile  [module], the modules Lake must compile beside the edited ones, so a row cannot pass vacuously;
  damage       null or an id: binding, modsys_pin, extra_olean (each applied to the first expected module's records
               after the last edit's files are written, before its build), direct_key (the key of the module the first
               expected module's source imports first is removed, its other records and outputs left as they are), or
               one of the gate's input damages, which this runner marks n/a;
  modules      [path], the files that are written as `module` files after the last edit (the text says so too; the
               gate uses the list);
  dependency   null or {name, lib}: a dependency package in the directory `name`, required by path, with the library
               `lib`, globs `lib.+`; the rows' paths of its files start with `name/`.

The root package is fixed: library `Fix`, globs `Fix.+`. An unknown field, a missing field or an unknown damage id fails
the row. Each row prints `CASE <name>: PASS|FAIL|N/A`; the runner exits 1 if any row fails, and with no row run. CASES
selects rows by name (and the controls by theirs). FORMAT.md gives the format's changes for the gate's runner.
"""
import hashlib, json, os, re, shutil, subprocess, sys

FIELDS = {"name", "base", "edits", "expect", "mustCompile", "damage", "modules", "dependency"}
SITE_FIELDS = {"rule", "check", "module", "artifact"}
# a closure cause and its table parts (LINUX-4034), compared where a site has them
CAUSE_FIELDS = {"cause", "tables"}
LAKE_DAMAGES = {"binding", "modsys_pin", "extra_olean", "direct_key"}
GATE_DAMAGES = {"pins_identity", "pins_module", "digests_entry", "closure_line", "ifc_digest", "toolchain_index"}
LAKEFILE = 'name = "fix"\ndefaultTargets = ["Fix"]\n\n[[lean_lib]]\nname = "Fix"\nglobs = ["Fix.+"]\n'
DECISION = re.compile(r"usage cutoff: decision (\S+): (upToDate|compile: (.*))$")
BUILT = re.compile(r"Built (\S+)")
CHECKS = re.compile(r"usage decide (replay|eager|eagerbare): (\S+): (same|differs)")
# Each control: its setting, the check that must disagree, its row, a site the damaged side must not refuse at, and the
# site it must refuse at
CONTROLS = {
    "control_drop_views": ("LAKE_USAGE_DECIDE_REPLAY", "drop-views", "replay", "keep_unused_change", None, None),
    "control_eager_perturb": ("LAKE_USAGE_DECIDE_EAGER", "perturb", "eager", "keep_unused_change", None, None),
    "control_drop_import_all": ("LAKE_USAGE_DECIDE_EAGER", "drop-import-all", "eager", "compile_seal_breach",
                                "seal-breach", None),
    "control_eager_poison": ("LAKE_USAGE_DECIDE_EAGER", "poison-cache", "eager", "keep_unused_change", None, None),
    "control_replay_unrecorded": ("LAKE_USAGE_DECIDE_REPLAY", "drop-closure-fast", "replay", "compile_direct_key",
                                  None, None),
    "control_flip_flat": ("LAKE_USAGE_DECIDE_REPLAY", "flip-flat", "replay", "modfile_flat_keep", None, "flat-changed"),
    "control_swap_levels": ("LAKE_USAGE_DECIDE_REPLAY", "swap-levels", "replay", "modfile_flat_keep", None,
                            "closure-changed"),
    "control_flip_module": ("LAKE_USAGE_DECIDE_REPLAY", "flip-module", "replay", "modfile_composed_deep_keep", None,
                            "flat-changed"),
    "control_drop_views_e": ("LAKE_USAGE_DECIDE_EAGER", "drop-views-e", "eager", "modfile_exported_view_keep", None,
                             "no-exported-view"),
    "control_records_drop_import_all": ("LAKE_USAGE_DECIDE_EAGER", "records-drop-import-all", "eager",
                                        "compile_seal_breach", "seal-breach", None),
}
# How the rows' eager reader takes its edges (LAKE_USAGE_DECIDE_EAGER): from the headers, or from the header records
EAGER = os.environ.get("USAGE_DECIDE_EAGER", "1")
# The gate's input today (LAKE_USAGE_DECIDE_EAGER=buck): each case's row, and whether the eager decision must equal
# Lake's (`same`) or refuse at the seal because a flag is unknown (`unknown-flag`)
BUCK_CASES = {
    "buck_seal_breach": ("compile_seal_breach", "unknown-flag"),
    "buck_plain_import_sealed": ("keep_plain_import_sealed", "unknown-flag"),
    "buck_import_all_unsealed": ("keep_import_all_unsealed", "same"),
    "buck_unused_change": ("keep_unused_change", "same"),
}
# The disagreement line of a check: `usage decide CHECK: M: differs: Lake ...; DAMAGED-SIDE ...`
DIFFERS = re.compile(r"usage decide (replay|eager|eagerbare): (\S+): differs: .*; (?:decidePure|eager) (.*)$")


def fail_row(why):
    raise ValueError(why)


def check_row(row):
    if not isinstance(row, dict):
        fail_row("a row is not an object")
    keys = set(row)
    if keys != FIELDS:
        fail_row(f"fields {sorted(keys)} are not {sorted(FIELDS)}")
    if not isinstance(row["edits"], list) or len(row["edits"]) not in (1, 2):
        fail_row("edits must hold one or two edits")
    for e in row["expect"]:
        if set(e) != {"module", "class", "reason", "site"} or e["class"] not in ("keep", "compile"):
            fail_row(f"ill-formed expectation {e}")
        s = e["site"]
        if s is not None and (e["class"] == "keep" or not isinstance(s, dict) or
                              set(s) not in (SITE_FIELDS, SITE_FIELDS | CAUSE_FIELDS) or
                              not isinstance(s["rule"], str) or
                              any(v is not None and not isinstance(v, str) for v in s.values())):
            fail_row(f"ill-formed site {s} of {e['module']}")
    d = row["damage"]
    if d is not None and d not in LAKE_DAMAGES and d not in GATE_DAMAGES:
        fail_row(f"unknown damage id {d}")
    dep = row["dependency"]
    if dep is not None and (not isinstance(dep, dict) or set(dep) != {"name", "lib"} or
                            not all(isinstance(v, str) and re.fullmatch(r"[A-Za-z][A-Za-z0-9_]*", v)
                                    for v in dep.values())):
        fail_row(f"ill-formed dependency {dep}")


def write_files(files):
    for path, text in files.items():
        os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
        with open(path, "w") as f:
            f.write(text)


def build(lake, env, log):
    """Builds, logging to `log` and writing the decision records to `log`.decisions."""
    records = os.path.abspath(log + ".decisions")
    with open(log, "w") as out:
        rc = subprocess.run([lake, "build", "-v"], env=dict(env, LAKE_USAGE_DECISIONS=records), stdout=out,
                            stderr=subprocess.STDOUT).returncode
    return rc, open(log, errors="replace").read()


def dotted(components):
    return ".".join(str(c) for c in components)


def attempt_sites(log):
    """The site of each module's last attempt on its own outputs (candidate `trace`) in the decision records of the
    build that logged to `log`, as an expectation's `site` spells it (null for a keep)."""
    sites, path = {}, log + ".decisions"
    if not os.path.exists(path):
        return sites
    for line in open(path):
        if not line.strip():
            continue
        r = json.loads(line)
        if r.get("kind") != "attempt" or (r.get("candidate") or {}).get("kind") != "trace":
            continue
        s = r.get("site")
        sites[dotted(r["module"])] = None if s is None else {
            "rule": s.get("rule"), "check": s.get("check"),
            "module": None if s.get("module") is None else dotted(s["module"]), "artifact": s.get("artifact"),
            "cause": s.get("cause"), "tables": s.get("tables")}
    return sites


def pack_path(module):
    return os.path.join(".lake", "build", "lib", "lean", *module.split(".")) + ".usepack"


def read_pack(path):
    """The parts of the pack at path (format 3, `doc/dev/usepack.md`): each tag's bytes, None for a part the module does
    not have, or `("@", "<size>@<sha256>")` for a part the pack names by the build service's digest."""
    data = open(path, "rb").read()
    nl = data.index(b"\n")
    header = data[:nl].decode().split()
    if header[:2] != ["lake-usepack", "3"]:
        raise ValueError(f"{path}: not a pack")
    parts, off = {}, nl + 1
    for item in header[2:]:
        tag, spec = item.split("=", 1)
        if spec == "-":
            parts[tag] = None
            continue
        if "@" in spec:
            parts[tag] = ("@", spec)
            continue
        size = int(spec.split(":")[0])
        parts[tag] = data[off:off + size]
        off += size
    return parts


def write_pack(path, parts):
    header = "lake-usepack 3"
    body = b""
    for tag in ("k", "w", "u", "v"):
        b = parts.get(tag)
        if b is None:
            header += f" {tag}=-"
        elif isinstance(b, tuple):
            header += f" {tag}={b[1]}"
        else:
            header += f" {tag}={len(b)}:{hashlib.sha256(b).hexdigest()[:32]}"
            body += b
    tmp = path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(header.encode() + b"\n" + body)
    os.replace(tmp, path)


def flip_digest(d):
    """Another digest of the same form (the last hex digit changed)."""
    return d[:-1] + ("0" if d[-1] != "0" else "1")


def first_import(module):
    """The module that `module`'s source imports first."""
    src = os.path.join(*module.split(".")) + ".lean"
    for line in open(src):
        m = re.match(r"\s*import\s+(\S+)", line)
        if m:
            return m.group(1)
    raise ValueError(f"{module} imports nothing")


def damage(kind, module):
    if kind == "direct_key":
        kind, module = "binding", first_import(module)
    path = pack_path(module)
    parts = read_pack(path)
    if kind == "binding":
        parts["k"] = None
    else:
        key = json.loads(parts["k"])
        if kind == "modsys_pin":
            key["modsys"] = flip_digest(key["modsys"])
        elif kind == "extra_olean":
            extra = key["extra"]
            if not extra:
                raise ValueError(f"{module}: its key records no extra module to damage")
            # entries as Lake writes them: [name, [olean digest, module digest]] or [name, olean, module]
            e = extra[0]
            if isinstance(e[1], list):
                e[1][0] = flip_digest(e[1][0])
            else:
                e[1] = flip_digest(e[1])
        parts["k"] = json.dumps(key, separators=(",", ":")).encode()
    write_pack(path, parts)


def buck_outcome(last, mod, expect):
    """Whether the eager decision of `mod` in the log `last`, on the gate's input today, is `expect` (BUCK_CASES)."""
    if expect == "same":
        got = {m.group(3) for m in CHECKS.finditer(last) if m.group(1) == "eager" and m.group(2) == mod}
        return (got == {"same"}), f"the eager check of {mod} logged {sorted(got)}, not only `same`"
    damaged = [m.group(3) for line in last.splitlines() if (m := DIFFERS.search(line))
               and m.group(1) == "eager" and m.group(2) == mod]
    ok = bool(damaged) and all(d.startswith("compile at seal-breach:") and "unknown" in d for d in damaged)
    return ok, f"the eager decisions of {mod} were {damaged}, not a seal-breach refusal that names the unknown flag"


def run_row(row, lake, root, control=None, buck=None):
    """Runs `row`; with `control` (a name of CONTROLS), passes if the last build logs a disagreement of the control's
    check for the row's first expected module; with `buck` (a name of BUCK_CASES), if the eager decision on the gate's
    input today is the case's."""
    work = os.path.join(root, "work", control or buck or row["name"])
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)
    os.chdir(work)
    env = dict(os.environ, LAKE_USAGE_CUTOFF="1", LAKE_USAGE_CUTOFF_TRACE="1", LAKE_CACHE_DIR="",
               LAKE_ARTIFACT_CACHE="false", LAKE_USAGE_DECIDE_REPLAY="1", LAKE_USAGE_DECIDE_EAGER=EAGER)
    if control:
        var, value = CONTROLS[control][:2]
        env[var] = value
    if buck:
        env["LAKE_USAGE_DECIDE_EAGER"] = "buck"
    lakefile = LAKEFILE
    if dep := row["dependency"]:
        lakefile += f'\n[[require]]\nname = "{dep["name"]}"\npath = "{dep["name"]}"\n'
        write_files({os.path.join(dep["name"], "lakefile.toml"):
                     f'name = "{dep["name"]}"\n\n[[lean_lib]]\nname = "{dep["lib"]}"\nglobs = ["{dep["lib"]}.+"]\n'})
    write_files({"lakefile.toml": lakefile})
    write_files(row["base"])
    rc, out = build(lake, env, "base.log")
    if rc != 0:
        return False, f"the base state does not build (rc {rc}):\n{out[-3000:]}"
    if row["damage"] in GATE_DAMAGES:
        return None, f"damage {row['damage']} is the gate's own input"
    last = ""
    for i, edit in enumerate(row["edits"]):
        write_files(edit)
        if i == len(row["edits"]) - 1 and row["damage"]:
            damage(row["damage"], row["expect"][0]["module"])
        rc, last = build(lake, env, f"edit{i}.log")
        if buck and i == len(row["edits"]) - 1:
            ok, why = buck_outcome(last, row["expect"][0]["module"], BUCK_CASES[buck][1])
            return ok, ("" if ok else f"{why} (rc {rc}):\n{last[-3000:]}")
        if control and i == len(row["edits"]) - 1:
            mod, (_, _, check, _, forbidden, required) = row["expect"][0]["module"], CONTROLS[control]
            damaged = [m.group(3) for line in last.splitlines() if (m := DIFFERS.search(line))
                       and m.group(1) == check and m.group(2) == mod]
            if not damaged:
                return False, f"no disagreement of the {check} check logged for {mod} (rc {rc}):\n{last[-3000:]}"
            if forbidden and any(d.startswith(f"compile at {forbidden}:") for d in damaged):
                return False, f"the damaged {check} side of {mod} still refused at {forbidden}: {damaged}"
            if required and not all(d.startswith(f"compile at {required}:") for d in damaged):
                return False, f"the damaged {check} side of {mod} did not refuse at {required}: {damaged}"
            return True, ""
        if rc != 0:
            return False, f"edit {i} does not build (rc {rc}):\n{last[-3000:]}"
    decisions = {}
    for line in last.splitlines():
        m = DECISION.search(line)
        if m and not line.rstrip().endswith("decision " + m.group(1)):
            decisions[m.group(1)] = ("keep", None) if m.group(2) == "upToDate" else ("compile", m.group(3))
    built = {m.group(1) for m in BUILT.finditer(last)}
    checks = {}
    for m in CHECKS.finditer(last):
        checks.setdefault((m.group(1), m.group(2)), set()).add(m.group(3))
    sites = attempt_sites(f"edit{len(row['edits']) - 1}.log")
    problems = []
    if not row["expect"]:
        problems.append("the row expects no decision")
    for e in row["expect"]:
        got = decisions.get(e["module"])
        if got is None:
            problems.append(f"no decision for {e['module']}")
            continue
        site = sites.get(e["module"], "no decision record")
        if got[0] != e["class"]:
            problems.append(f"{e['module']}: {got[0]} ({got[1]}, site {site}), expected {e['class']}")
        elif e["reason"] is not None and not (got[1] or "").startswith(e["reason"]):
            problems.append(f"{e['module']}: reason '{got[1]}' (site {site}) does not start with '{e['reason']}'")
        elif e["site"] is not None and (not isinstance(site, dict) or {k: site[k] for k in e["site"]} != e["site"]):
            problems.append(f"{e['module']}: site {site}, expected {e['site']} (reason '{got[1]}')")
        if e["class"] == "keep" and e["module"] in built:
            problems.append(f"{e['module']} was kept by its decision but built")
        for check in ("replay", "eager", "eagerbare"):
            got = checks.get((check, e["module"]))
            if got != {"same"}:
                problems.append(f"{e['module']}: its {check} check through decidePure logged {sorted(got or ())},"
                                " not only `same`")
    for mod in row["mustCompile"]:
        if mod not in built:
            problems.append(f"{mod} was not compiled")
    return (not problems), "\n".join(problems)


def main():
    root = os.path.dirname(os.path.abspath(__file__))
    lake = os.environ.get("LAKE", "lake")
    rows = json.load(open(os.path.join(root, "cases.json")))
    only = set(os.environ.get("CASES", "").split())
    failed, ran = [], 0
    for row in rows:
        try:
            check_row(row)
        except ValueError as e:
            print(f"CASE {row.get('name', '?') if isinstance(row, dict) else '?'}: FAIL (ill-formed row: {e})")
            failed.append(row)
            continue
        if only and row["name"] not in only:
            continue
        ran += 1
        try:
            ok, why = run_row(row, lake, root)
        except Exception as e:  # a damage that cannot apply, an unreadable pack
            ok, why = False, f"{type(e).__name__}: {e}"
        finally:
            os.chdir(root)
        verdict = "N/A" if ok is None else ("PASS" if ok else "FAIL")
        label = row["name"] if EAGER == "1" else f"{EAGER}/{row['name']}"
        print(f"CASE {label}: {verdict}" + (f"\n  {why.replace(chr(10), chr(10) + '  ')}" if why else ""))
        if ok is False:
            failed.append(row)
    extra = [(c, v[3], {"control": c}) for c, v in CONTROLS.items()] + \
        [(b, v[0], {"buck": b}) for b, v in BUCK_CASES.items()] if EAGER == "1" else []
    for control, row_name, how in extra:
        if only and control not in only:
            continue
        ran += 1
        row = next((r for r in rows if isinstance(r, dict) and r.get("name") == row_name), None)
        try:
            ok, why = run_row(row, lake, root, **how) if row else (False, f"no row {row_name}")
        except Exception as e:
            ok, why = False, f"{type(e).__name__}: {e}"
        finally:
            os.chdir(root)
        print(f"CASE {control}: " + ("PASS" if ok else "FAIL") + (f"\n  {why}" if why else ""))
        if not ok:
            failed.append(control)
    if ran == 0:
        print("FAILURE: no row ran")
        sys.exit(1)
    if failed:
        print(f"FAILURE: {len(failed)} rows failed")
        sys.exit(1)


if __name__ == "__main__":
    main()
