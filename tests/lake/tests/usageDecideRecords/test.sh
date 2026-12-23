#!/usr/bin/env bash
# Lake's usage-cutoff decision records (LAKE_USAGE_DECISIONS, LINUX-2693): each module job writes exactly one terminal
# record with the result of the outer build path, and each decision writes an attempt record with its candidate, its
# decision, the site of a refusal and the facts it read. check.py reads the records; every step below names the result
# it expects for each module. Prints one `CASE <step>: PASS|FAIL` line per step and exits 1 if any fails.
set -u
cd "$(dirname "$0")"
./clean.sh
mkdir -p work && cd work
export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_CACHE_DIR="$PWD/cache"
unset LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
LAKE=${LAKE:-lake}
# module names for check.py: components separated by `/`, compared as component tuples
MODS=T/A,T/B,T/C
OUT=.lake/build/lib/lean/T
mkdir -p T
printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
seta() { printf 'def a := %s\ndef unused := %s\n' "$1" "$2" > T/A.lean; }
seta 1 0
printf 'import T.A\ndef b := a + 1\n' > T/B.lean
printf 'import T.B\ndef c := b\n' > T/C.lean

failed=()
# step NAME EXPECT... -- builds with records into NAME.jsonl and checks them (and that the build wrote them); STEP_ENV
# holds extra `VAR=value` settings of the build, and STEP_ARGS its extra arguments
STEP_ENV= STEP_ARGS=
step() {
  local name=$1; shift
  rm -f "$name.jsonl"
  # shellcheck disable=SC2086 # the settings and arguments are words
  env $STEP_ENV LAKE_USAGE_DECISIONS="$PWD/$name.jsonl" "$LAKE" build -v $STEP_ARGS > "$name.out" 2>&1
  echo "--- $name: build exit $?"
  if python3 ../check.py "$name.jsonl" "$MODS" "$@"; then echo "CASE $name: PASS"; else echo "CASE $name: FAIL"; failed+=("$name"); fi
}

# 1. A cold build compiles every module, and each module's decision has no trace to decide from
step cold T/A:terminal=compiled T/B:terminal=compiled T/C:terminal=compiled T/B:noVerdict T/B:noattempt

# The checker's controls: it fails on a module with two terminal records, and on one with none
cp cold.jsonl twice.jsonl; grep '"kind":"terminal"' cold.jsonl | grep -F '["T","B"]' >> twice.jsonl
grep -v '"kind":"terminal"' cold.jsonl > none.jsonl; grep '"kind":"terminal"' cold.jsonl | grep -vF '["T","B"]' >> none.jsonl
# ... and on a record of the previous format version, 5 (without the closure join's keepCause and join), and on one
# without a version (each record's last key is `version`, as Lean writes a JSON object's keys sorted)
sed 's/"version":6}$/"version":5}/' cold.jsonl > v5.jsonl
sed 's/,"version":6}$/}/' cold.jsonl > noversion.jsonl
for c in twice none v5 noversion; do
  if python3 ../check.py "$c.jsonl" "$MODS" > "$c.check" 2>&1; then
    echo "CASE control_$c: FAIL (the checker accepted it)"; failed+=("control_$c")
  else
    echo "CASE control_$c: PASS"
  fi
done

# 2. Nothing changed: every module reuses its trace
step noop T/A:terminal=traceReuse T/B:terminal=traceReuse T/C:terminal=traceReuse

# 3. An unused edit of A: A compiles, and B is kept on its own outputs after a decision that read its facts
seta 1 1
step unused T/A:terminal=compiled T/B:terminal=kept@trace T/B:attempt=keep@trace T/B:envelope=trace T/B:facts.binding=ok \
  T/B:facts.usage=ok T/B:facts.modsys=ok T/B:facts.recordedFlat=ok T/C:terminal!=compiled

# 4. A used edit of A: B's decision refuses at the constant it used, `a`, whose body alone changed (LINUX-4034: the
# statement `Nat` and the unfolding status stayed), and B compiles
seta 2 1
step used T/A:terminal=compiled T/B:attempt=compile@trace T/B:site.rule=used-constant T/B:site.module=T/A \
  T/B:site.declaration=a T/B:site.cause=used-body T/B:terminal=compiled

# The envelope check's controls: it fails on B's refused attempt of step 4, on step 3's keep with its module written
# as a dotted string, and on step 3's records with B's name as the one component "T.B", another module than ("T","B")
# for the gate's reader, which compares component tuples (a collision of names joined with ".")
sed 's/"module":\["T","B"\]/"module":"T.B"/' unused.jsonl > dotted.jsonl
sed 's/"module":\["T","B"\]/"module":["T.B"]/' unused.jsonl > onecomp.jsonl
for c in used:used dotted:dotted onecomp:onecomp; do
  f=${c%%:*}
  if python3 ../check.py "$f.jsonl" "$MODS" T/B:envelope=trace > "env-$f.check" 2>&1; then
    echo "CASE control_envelope_$f: FAIL (the checker accepted it)"; failed+=("control_envelope_$f")
  else
    echo "CASE control_envelope_$f: PASS"
  fi
done

# The schema controls: the checker fails on a planted extra key and on a missing key, at the top of a terminal record
# and of an attempt, and inside an attempt's facts and their views
doctor() { # IN OUT KIND MODULE PYEXPR: applies PYEXPR to `r` in each record of KIND and MODULE
  python3 - "$@" <<'PY'
import json, sys
src, dst, kind, mod, expr = sys.argv[1:6]
with open(src) as f, open(dst, "w") as o:
    for line in f:
        r = json.loads(line)
        if r["kind"] == kind and "/".join(str(c) for c in r["module"]) == mod:
            exec(expr)
        o.write(json.dumps(r, separators=(",", ":"), sort_keys=True) + "\n")
PY
}
doctor cold.jsonl term-extra.jsonl terminal T/B 'r["extra"] = 1'
doctor cold.jsonl term-missing.jsonl terminal T/B 'del r["candidate"]'
doctor unused.jsonl att-extra.jsonl attempt T/B 'r["extra"] = None'
doctor unused.jsonl att-missing.jsonl attempt T/B 'del r["reason"]'
doctor unused.jsonl facts-extra.jsonl attempt T/B 'r["facts"]["extra"] = "ok"'
doctor unused.jsonl facts-missing.jsonl attempt T/B 'del r["facts"]["resolved"]'
doctor unused.jsonl views-missing.jsonl attempt T/B 'del r["facts"]["views"]["absent"]'
doctor unused.jsonl viewsE-missing.jsonl attempt T/B 'del r["facts"]["viewsE"]["absent"]'
doctor unused.jsonl flat-missing.jsonl attempt T/B 'del r["facts"]["recordedFlat"]'
doctor unused.jsonl ns-missing.jsonl attempt T/B 'del r["verdictNs"]'
doctor cold.jsonl uncov-bad.jsonl terminal T/B 'r["uncovered"] = {"simp": 0}'
doctor used.jsonl cause-bad.jsonl attempt T/B 'r["site"]["cause"] = "no-such-cause"'
doctor used.jsonl site-missing.jsonl attempt T/B 'del r["site"]["construct"]'
doctor used.jsonl query-missing.jsonl attempt T/B 'del r["site"]["query"]'
doctor unused.jsonl same.jsonl attempt T/B 'pass'
for c in term-extra term-missing att-extra att-missing facts-extra facts-missing views-missing viewsE-missing \
    flat-missing ns-missing uncov-bad cause-bad site-missing query-missing; do
  if python3 ../check.py "$c.jsonl" "$MODS" > "schema-$c.check" 2>&1; then
    echo "CASE control_schema_$c: FAIL (the checker accepted it)"; failed+=("control_schema_$c")
  else
    echo "CASE control_schema_$c: PASS"
  fi
done
# and the same rewrite with no change passes (the controls fail for the planted change alone)
if python3 ../check.py same.jsonl "$MODS" > schema-same.check 2>&1; then echo "CASE control_schema_same: PASS"
else echo "CASE control_schema_same: FAIL"; cat schema-same.check; failed+=(control_schema_same); fi

# 5. A fails to compile: A's compile failed, and B and C, whose import failed, are blocked
printf 'def a : Nat := "x"\ndef unused := 1\n' > T/A.lean
step broken T/A:terminal=compileFailed T/B:terminal=blocked T/C:terminal=blocked

# 6. A back as in step 4. Its failed compile in step 5 removed its outputs with its read record (`Lake.ModuleReads`), and
# a module built in this tree whose record is lost has an unknown record, which keys it with a value no other build has:
# A restores nothing from the cache (`fetchFromCache?`, `ModulePreSetup.readsKnown`) and compiles. B and C still have
# the traces step 4 left, for the same inputs: with a writable cache that restores artifacts, Lake takes the cache's
# entry for that input (`fetchFromCache?`, which replays the current trace) unless the outputs' stamp shows them
# unchanged (`unchangedOutputs?`), so their outputs come from the trace or the cache's entry, never a compile or a keep
seta 2 1
step restored T/A:terminal=compiled T/B:terminal='traceReuse|inputHashRestore' \
  T/C:terminal='traceReuse|inputHashRestore' 

# 7. An unrelated edit of A no tree has seen, and B.ilean replaced behind Lake's back: B's decision keeps it, the keep
# is rejected (its outputs are not what its trace describes), and the usage index's candidate (step 4's compile of B)
# passes and is restored: one terminal indexRestore, and no compile of B
seta 2 7
cat $OUT/B.ilean > good.tmp
{ cat good.tmp; printf '\n'; } > B.tmp
mv -f B.tmp $OUT/B.ilean
step rejected T/A:terminal=compiled T/B:attempt=keep@trace T/B:keepRejected=keepOutputs T/B:attempt=keep@index \
  T/B:terminal=indexRestore@index T/B:order=attempt,keepRejected,attempt,terminal
if grep -q "Built T.B" rejected.out; then echo "CASE rejected_no_compile: FAIL"; failed+=(rejected_no_compile)
else echo "CASE rejected_no_compile: PASS"; fi

# 8. An unused edit of A, and B's records cannot be read (the file the binding reads B's key from is a directory, an IO
# error even for root): B's decision fails at the read of its first fact. Its attempt is still written, a compile at a
# `read-error` site with the fact that failed, and the job fails as before, outside a compile
seta 2 8
keyfile=$OUT/B.usepack; [ -e "$keyfile" ] || keyfile=$OUT/B.usekey
mv "$keyfile" key.saved && mkdir "$keyfile"
step readerror T/A:terminal=compiled T/B:attempt=compile@trace T/B:site.rule=read-error T/B:site.check=binding \
  T/B:site.module=T/B T/B:facts.binding=error T/B:facts.usage=notRead T/B:terminal=otherFailure T/C:terminal=blocked
rmdir "$keyfile" && mv key.saved "$keyfile"

# 9. The module's own archive: B's `.ltar` is packed, then B's `.olean` is removed while its trace stays current. With
# the artifact cache off, there is no other restore, so the build unpacks B's archive: one terminal archiveUnpack, and
# `--no-build` shows that nothing compiles
"$LAKE" build > settle.out 2>&1 || { echo "--- settle: build failed"; cat settle.out; }
"$LAKE" build +T.B:ltar > ltar.out 2>&1 || { echo "--- ltar: build failed"; cat ltar.out; }
rm -f $OUT/B.olean
STEP_ENV=LAKE_ARTIFACT_CACHE=false STEP_ARGS=--no-build step unpack T/A:terminal=traceReuse T/B:terminal=archiveUnpack \
  T/C:terminal=traceReuse
if grep -q leantar unpack.out; then echo "CASE unpack_ran: PASS"; else echo "CASE unpack_ran: FAIL"; failed+=(unpack_ran); fi

# 10. A's header cannot be read: A's own presetup fails, which is no dependency's failure (otherFailure), and B and C,
# whose import failed, are blocked
printf 'import 1\n' > T/A.lean
step badheader T/A:terminal=otherFailure T/B:terminal=blocked T/C:terminal=blocked
seta 2 9

# 10b. A whole read names its extension and why it is whole (LINUX-4034): B reads the simp set through the public
# getter `getSimpTheorems`, a whole read (its `simp` reads the set by key, which A's new lemma does not reach); a new
# simp lemma in A compiles B at `read-states`, cause `public-getter`
printf 'import Lean\nimport T.A\ndef b := a + 1\nexample : (1 : Nat) + 0 = 1 := by simp\nopen Lean Meta in\n#eval show MetaM Unit from do let _ ← getSimpTheorems\n' \
  > T/B.lean
"$LAKE" build > settle2.out 2>&1 || { echo "--- settle2: build failed"; cat settle2.out; }
printf 'def a := 2\ndef unused := 9\n@[simp] theorem unused_eq : unused = 9 := rfl\n' > T/A.lean
step wholeread T/A:terminal=compiled T/B:attempt=compile@trace T/B:site.rule=read-states \
  T/B:site.cause=public-getter T/B:site.extension=Lean/Meta/simpExtension T/B:terminal=compiled

# 10c. Which part of the closure changed (LINUX-4034): a unification hint in A changes one table of A's cross-module
# compiler tables (`Lean.Meta.unificationHintExtension`) and no module's order. With the closure join (on by default),
# B's decision refuses at `closure-join`, cause `tables`, before it reads B's `.usage`; with the join off
# (LAKE_USAGE_KEYS_OFF=closure-join), another hint refuses at `closure-changed`, cause `closure-tables`, naming that
# table alone. Every later A keeps the second hint.
atail0='def unused := 9\n@[simp] theorem unused_eq : unused = 9 := rfl\ndef myT0 := Nat\nunif_hint where |- myT0 =?= Nat\n'
printf "def a := 2\n$atail0" > T/A.lean
step closurejoin T/A:terminal=compiled T/B:attempt=compile@trace T/B:site.rule=closure-join T/B:site.cause=tables \
  T/B:facts.usage=notRead
atail='def unused := 9\n@[simp] theorem unused_eq : unused = 9 := rfl\ndef myT := Nat\nunif_hint where |- myT =?= Nat\n'
printf "def a := 2\n$atail" > T/A.lean
STEP_ENV=LAKE_USAGE_KEYS_OFF=closure-join step closuretables T/A:terminal=compiled T/B:attempt=compile@trace \
  T/B:site.rule=closure-changed T/B:site.cause=closure-tables T/B:site.tables=Lean.Meta.unificationHintExtension
# 10d. A module joins the closure: B imports a new module D, so C, which imports B, sees its import's order and tables
# change; with the join off, cause `closure-both`
printf 'def d := 1\n' > T/D.lean
printf 'import T.A\nimport T.D\ndef b := a + 1\nexample : (1 : Nat) + 0 = 1 := by simp\n' > T/B.lean
STEP_ENV=LAKE_USAGE_KEYS_OFF=closure-join step closureboth T/B:terminal=compiled T/C:attempt=compile@trace \
  T/C:site.rule=closure-changed T/C:site.cause=closure-both
# 10d2. The closure's order alone changes: B imports D before A, which changes no table, so with the join off C sees its
# import's order change and no table part: cause `closure-order`, naming no table (the table parts are over the
# closure's modules by name, so they do not see the order; the ordered closure digest still compiles C)
printf 'import T.D\nimport T.A\ndef b := a + 1\nexample : (1 : Nat) + 0 = 1 := by simp\n' > T/B.lean
STEP_ENV=LAKE_USAGE_KEYS_OFF=closure-join step closureorder T/B:terminal=compiled T/C:attempt=compile@trace \
  T/C:site.rule=closure-changed T/C:site.cause=closure-order
# 10e. A used constant's statement changed: `a` becomes an `Int`, so B's decision refuses at `used-constant` on `a`,
# cause `used-statement`
printf "def a : Int := 2\n$atail" > T/A.lean
step usedstatement T/A:terminal=compiled T/B:attempt=compile@trace T/B:site.rule=used-constant T/B:site.declaration=a \
  T/B:site.cause=used-statement
# 10f/10g. A used constant whose body alone changed (`a := 3`, then `4`: the statement `Nat` and the unfolding status
# stay). In 10f B checks `a ≤ 10` by `decide`, so the kernel unfolds `a`: cause `used-body-read`. In 10g B only uses `a`
# in a definition, which the kernel checks without unfolding it: cause `used-body`, with the body-read recorders that
# were on (`kernel`), as no record can yet show that B did not read the body in `Meta` or the compiler
seta3() { printf "def a := $1\n$atail" > T/A.lean; }
seta3 2
printf 'import T.A\nimport T.D\ndef b := a + 1\ntheorem bt : a ≤ 10 := by decide\n' > T/B.lean
"$LAKE" build > settle3.out 2>&1 || { echo "--- settle3: build failed"; cat settle3.out; }
seta3 3
step usedbodyread T/A:terminal=compiled T/B:attempt=compile@trace T/B:site.rule=used-constant T/B:site.declaration=a \
  T/B:site.cause=used-body-read
printf 'import T.A\nimport T.D\ndef b := a + 1\n' > T/B.lean
"$LAKE" build > settle4.out 2>&1 || { echo "--- settle4: build failed"; cat settle4.out; }
seta3 4
step usedbody T/A:terminal=compiled T/B:attempt=compile@trace T/B:site.rule=used-constant T/B:site.declaration=a \
  T/B:site.cause=used-body T/B:site.recorders=kernel
# 10h. A construct whose syntax kind holds a comma (machcsl's `path_inventory%` is
# `Firmware.Draft.PathInventory.«termPath_inventory%_[_,,]»`) round-trips: E reads A's header through the term
# `hdr% a`, of kind `«hdr,kind»`, and through `#eval`; A gains a declaration, so E's decision refuses at `read-header`
# on A and names both constructs, each a kind name (a component array), not one string joined with commas
cat > T/E.lean <<'EOF'
import Lean
import T.A
open Lean Elab Term
syntax (name := «hdr,kind») "hdr% " ident : term
@[term_elab «hdr,kind»] def elabHdr : TermElab := fun stx _ => do
  let env ← getEnv
  let some i := env.getModuleIdx? stx[1].getId | throwError "missing {stx[1].getId}"
  return mkNatLit env.header.moduleData[i]!.constNames.size
def e : Nat := hdr% T.A
#eval show CoreM Unit from do
  let env ← getEnv
  let some i := env.getModuleIdx? `T.A | throwError "missing T.A"
  logInfo m!"names: {env.header.moduleData[i]!.constNames.size}"
EOF
"$LAKE" build > settle5.out 2>&1 || { echo "--- settle5: build failed"; cat settle5.out; }
printf "def a := 4\ndef a2 := 5\n$atail" > T/A.lean
step commakind T/A:terminal=compiled T/E:attempt=compile@trace T/E:site.rule=read-header T/E:site.module=T/A \
  'T/E:site.construct=[["Lean","Parser","Command","eval"],["hdr,kind"]]'

# 11. `--fail-fast` (the fixture of failFastImport): Fail's compile fails, and the cancellation token stops Importer,
# whose import Slow waits on a target that finishes only once the build is canceled: Importer is blocked, "stopped
# because another job failed", as a job whose import failed is
cp -r ../failfast ff
(
  cd ff
  rm -f ../failfast.jsonl
  LAKE_USAGE_DECISIONS="$PWD/../failfast.jsonl" "$LAKE" build -v --fail-fast > ../failfast.out 2>&1
  echo "--- failfast: build exit $?"
)
if python3 ../check.py failfast.jsonl Fail,Importer Fail:terminal=compileFailed Importer:terminal=blocked; then
  echo "CASE failfast: PASS"
else echo "CASE failfast: FAIL"; failed+=(failfast); fi

# 12. The writer's own check misses (LINUX-4034): U reports (`Lean.noteTreeReturned`) that the instance table returned
# A's `instCNat`, which none of its queries selects, so its `.usage` holds one uncovered row, of rule `inst`; K, the
# control, makes no report (the fallback cases of usageKeysGenerated). Each terminal record's `uncovered` counts per
# rule the misses of the record its job ends with, which the pack holds: U's `{"inst": 1}`, K's `{}` (`uncov`). The old
# read, of `U.usage` after the pack removed it, sees no row; the pack holds U's row and no row of K's (`uncovpack`), so a
# `{}` for U above is the field's fault, not the fixture's.
mkdir -p uncov/T
(
  cd uncov
  printf 'name = "u"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf 'class C (α : Type) where\n  v : Nat\ninstance instCBool : C Bool := ⟨1⟩\ninstance instCNat : C Nat := ⟨2⟩\n' \
    > T/A.lean
  cat > T/U.lean <<'EOF'
import Lean
import T.A
def u : Nat := (inferInstance : C Bool).v
#eval Lean.noteTreeReturned (Lean.usageTreeId (Lean.usageTreeTag `Lean.Meta.instanceExtension) 0) `instCNat (0 : Nat)
EOF
  printf 'import Lean\nimport T.A\ndef k : Nat := (inferInstance : C Bool).v\n#eval (0 : Nat)\n' > T/K.lean
  rm -f ../uncov.jsonl
  LAKE_USAGE_DECISIONS="$PWD/../uncov.jsonl" "$LAKE" build -v > ../uncov.out 2>&1
  echo "--- uncov: build exit $?"
)
if python3 ../check.py uncov.jsonl T/A,T/U,T/K T/U:terminal=compiled 'T/U:uncovered={"inst":1}' 'T/K:uncovered={}'
then echo "CASE uncov: PASS"; else echo "CASE uncov: FAIL"; failed+=(uncov); fi
if python3 - uncov/.lake/build/lib/lean/T <<'EOF'
import collections, json, os, sys
d = sys.argv[1]
def counts(u):
    return dict(collections.Counter(r[0] for r in (u or {}).get("uncovered", [])))
def pack_usage(pack):
    if not os.path.exists(pack):
        return None
    header, _, rest = open(pack, "rb").read().partition(b"\n")
    off = 0
    for w in header.split()[2:]:
        tag, _, v = w.decode().partition("=")
        n = v.split(":")[0]
        if n == "-":
            continue
        if tag == "u":
            return json.loads(rest[off:off + int(n)])
        off += int(n)
    return None
old = counts(json.load(open(f"{d}/U.usage"))) if os.path.exists(f"{d}/U.usage") else {}
pu, pk = pack_usage(f"{d}/U.usepack"), pack_usage(f"{d}/K.usepack")
print(f"uncovpack: U's old read (U.usage after packing) {old}, U's pack {counts(pu)}, K's pack {counts(pk)}")
sys.exit(0 if old == {} and pu is not None and counts(pu) == {"inst": 1} and pk is not None and counts(pk) == {}
         else 1)
EOF
then echo "CASE uncovpack: PASS"; else echo "CASE uncovpack: FAIL"; failed+=(uncovpack); fi

if [ ${#failed[@]} -gt 0 ]; then
  echo "FAILURE: cases failed: ${failed[*]}"
  exit 1
fi
