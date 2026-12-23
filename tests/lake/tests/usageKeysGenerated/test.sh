#!/usr/bin/env bash
source ../common.sh

# LINUX-4034's c-matcher: the generated test of each keyed index (`Matcher.lean`), cases `gen_simp`, `gen_inst` and
# `gen_grind`. Each runs GEN_CASES cases (default 10000) from GEN_SEED (default: a random seed, printed first), in
# chunks of GEN_CHUNK cases (default 1000; the recorder keeps at most 100,000 queries a process), one process each,
# GEN_JOBS at once (default 8). GEN_RULE names the rule under test: `real` (the default), or a planted wrong rule, `P1`
# or `P2`, with which the case must fail. CASES lists the cases to run (default: all).
./clean.sh
mkdir work

GEN_CASES=${GEN_CASES:-10000}
GEN_CHUNK=${GEN_CHUNK:-1000}
GEN_JOBS=${GEN_JOBS:-8}
GEN_RULE=${GEN_RULE:-real}
if [ -z "${GEN_SEED:-}" ]; then
  GEN_SEED=$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')
fi
echo "seed: $GEN_SEED"
echo "cases per index: $GEN_CASES, in chunks of $GEN_CHUNK, $GEN_JOBS at once; rule under test: $GEN_RULE"
export GEN_SEED GEN_RULE LAKE

case_on() { [ -z "${CASES:-}" ] || [[ " $CASES " == *" $1 "* ]]; }

failed=()
ran=0
# run_index CASE INDEX: the chunks of INDEX's cases, then their sum and the verdict
run_index() {
  local c=$1 idx=$2 start count t0 t1 out
  echo "=== $c"
  ran=$((ran + 1))
  t0=$(date +%s)
  for ((start = 0; start < GEN_CASES; start += GEN_CHUNK)); do
    count=$((GEN_CASES - start < GEN_CHUNK ? GEN_CASES - start : GEN_CHUNK))
    echo "$start $count"
  done > "work/$idx.chunks"
  GEN_INDEX=$idx xargs -P "$GEN_JOBS" -L 1 bash -c \
    'GEN_START=$0 GEN_COUNT=$1 "$LAKE" env lean Matcher.lean > "work/$GEN_INDEX.$0.out" 2>&1; echo $? > "work/$GEN_INDEX.$0.rc"' \
    < "work/$idx.chunks"
  t1=$(date +%s)
  out=$(awk -v idx="$idx" -v cases="$GEN_CASES" -v under="$GEN_RULE" -v secs=$((t1 - t0)) -v testcase="$c" '
    FNR == 1 { file = FILENAME; sub(/\.out$/, ".rc", file); rc = ""; getline rc < file; close(file)
               if (rc != "0") { bad = bad " " FILENAME "(exit " rc ")" } }
    $1 == "cases" { n += $2 }
    $1 == "time-ms" { done++ }
    $1 == "json-roundtrip-mismatches" { json += $2 }
    $1 == "rule" { cx[$2] += $NF; seen[$2] = 1 }
    $1 == "cx" { if (shown[$2]++ < 3) first[$2] = first[$2] $0 "\n" }
    $1 == "coverage" { for (i = 2; i <= NF; i++) { split($i, kv, "="); cov[kv[1]] += kv[2]; order[i] = kv[1] } ncov = NF }
    $1 == "writer-check" { wc = wc $0 "\n"; if ($2 == "fixed") { fixed = $3 } }
    END {
      chunks = 0; while ((getline l < ("work/" idx ".chunks")) > 0) chunks++
      printf "cases: %d, %d chunks, %d s\n", n, chunks, secs
      for (r in seen) printf "rule %s%s: %d counterexamples\n", r, (r == under ? " (under test)" : ""), cx[r]
      for (r in first) printf "%s", first[r]
      s = "coverage:"; for (i = 2; i <= ncov; i++) s = s " " order[i] "=" cov[order[i]]; print s
      printf "%s", wc
      if (bad != "") print "FAILURE: " testcase ": chunks failed:" bad
      if (done != chunks) print "FAILURE: " testcase ": " done " of " chunks " chunks finished"
      if (n != cases) print "FAILURE: " testcase ": " n " cases ran, not " cases
      if (json != 0) print "FAILURE: " testcase ": " json " recorded query sets do not read back from their JSON"
      if (!(under in seen)) print "FAILURE: " testcase ": the rule under test did not run"
      for (r in seen) {
        if (r == under && cx[r] != 0) print "FAILURE: " testcase ": the rule under test (" r ") misses an entry (counterexamples above)"
        if (r != under && r != "real" && cx[r] == 0) print "FAILURE: " testcase ": the planted rule " r " found no counterexample"
      }
      need = "returns drops reorders nothing-then-returns"
      if (idx != "grind") need = need " key.star key.other key.lit key.proj key.arrow stopped-queries truncated-queries"
      split(need, ks, " ")
      for (i in ks) if (cov[ks[i]] + 0 == 0) print "FAILURE: " testcase ": UNKNOWN: no case covered " ks[i]
      if (idx != "grind" && fixed != "ok") print "FAILURE: " testcase ": the writer'"'"'s check with P1 did not write the read whole and name the miss"
    }' work/"$idx".*.out)
  echo "$out"
  if grep -q "^FAILURE: $c: " <<< "$out"; then
    failed+=("$c")
    # the output of the first chunk that did not finish
    for f in work/"$idx".*.out; do
      if ! grep -q '^time-ms ' "$f"; then echo "-- $f:"; tail -n 30 "$f"; break; fi
    done
  fi
}

# The class fallback after a miss of the writer's own check (gen_inst), in a real compile: a module whose instance
# lookups the check finds uncovered falls back to the classes it looked up (`IndexedExtension.classReads`), so its
# record holds each such class's `readInstances` row and no keyed read of the instance table, and a change to the
# missed instance compiles it again. B looks up `C Bool` (which does not return `instCNat`), and in variant `miss` also
# reports (`Lean.noteTreeReturned`) that the instance table returned `T.A`'s `instCNat`, an instance of `C` that none of
# its queries selects: what a retrieval leaves when the rule misses an entry it returned. A then raises `instCNat`'s
# priority. Variant `keyed`, the control, makes no report: B reads the table by key, and the same change keeps it.
fallback_a() { # PRIORITY
  printf 'class C (α : Type) where\n  v : Nat\ninstance instCBool : C Bool := ⟨1⟩\n' > T/A.lean
  printf 'instance (priority := %s) instCNat : C Nat := ⟨2⟩\n' "$1" >> T/A.lean
}
# fallback_record VARIANT: B's usage record's `uncovered`, its `readInstances` classes and whether it reads the instance
# table by key, as `NAME=VALUE` words
fallback_record() {
  usepack_part "work/fallback/$1/.lake/build/lib/lean/T/B.usepack" u | python3 -c '
import json, sys
u = json.load(sys.stdin)
ext = ["Lean", "Meta", "instanceExtension"]
print("uncovered=" + json.dumps(u["uncovered"], separators=(",", ":")))
print("readInstances=" + json.dumps(sorted(".".join(map(str, r[0])) for r in u["readInstances"]), separators=(",", ":")))
print("keyedRead=" + str(any(r[0] == ext for r in u["readTrees"])).lower())'
}
inst_fallback() {
  local v line rec ok=1
  # the Lake cache in the test directory, never the system cache (as the usage-cutoff harness sets it)
  export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
  for v in miss keyed; do
    mkdir -p "work/fallback/$v/T"
    line='#eval (0 : Nat)'
    [ $v = miss ] && line='#eval Lean.noteTreeReturned (Lean.usageTreeId (Lean.usageTreeTag `Lean.Meta.instanceExtension) 0) `instCNat (0 : Nat)'
    ( cd "work/fallback/$v" &&
      printf 'name = "test"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nroots = ["T.A", "T.B"]\n' > lakefile.toml &&
      fallback_a low &&
      printf 'import Lean\nimport T.A\ndef b : Nat := (inferInstance : C Bool).v\n%s\n' "$line" > T/B.lean &&
      LAKE_USAGE_CUTOFF=1 "$LAKE" build -v > ../$v.0.log 2>&1 ) || { echo "FAILURE: gen_inst: fallback $v: state 0 does not build"; cat "work/fallback/$v.0.log"; ok=0; continue; }
    rec=$(fallback_record $v) || {
      echo "FAILURE: gen_inst: fallback $v: no usage record for T.B"; tail -n 20 "work/fallback/$v.0.log"; ok=0; continue; }
    echo "fallback $v: B's record: $(tr '\n' ' ' <<< "$rec")"
    ( cd "work/fallback/$v" && fallback_a high &&
      LAKE_USAGE_CUTOFF=1 LAKE_USAGE_CUTOFF_TRACE=1 "$LAKE" build -v > ../$v.1.log 2>&1 ) || { echo "FAILURE: gen_inst: fallback $v: state 1 does not build"; ok=0; continue; }
    echo "fallback $v: $(grep -E 'usage cutoff: decision T\.B: |(Built|Replayed) T\.B( |$)' "work/fallback/$v.1.log" | tr '\n' ' ')"
    if [ $v = miss ]; then
      grep -qxF 'uncovered=[["inst",["T","A"],["Lean","Meta","instanceExtension"],0]]' <<< "$rec" &&
        grep -qE '^readInstances=.*"C"' <<< "$rec" && grep -qxF 'keyedRead=false' <<< "$rec" ||
        { echo "FAILURE: gen_inst: fallback miss: B's record does not name the miss and hold C's class read alone"; ok=0; }
      grep -qF 'usage cutoff: decision T.B: compile: the instances of C in its closure changed' "work/fallback/$v.1.log" &&
        grep -qE 'Built T\.B( |$)' "work/fallback/$v.1.log" ||
        { echo "FAILURE: gen_inst: fallback miss: the change to the missed instance did not compile B by its class read"; ok=0; }
    else
      grep -qxF 'uncovered=[]' <<< "$rec" && grep -qxF 'keyedRead=true' <<< "$rec" ||
        { echo "FAILURE: gen_inst: fallback keyed: B's record is not a keyed read"; ok=0; }
      grep -qE 'Replayed T\.B( |$)' "work/fallback/$v.1.log" ||
        { echo "FAILURE: gen_inst: fallback keyed: the change to an instance B's queries do not select compiled B"; ok=0; }
    fi
  done
  if [ $ok = 0 ] && [[ " ${failed[*]} " != *" gen_inst "* ]]; then failed+=(gen_inst); fi
}

case_on gen_simp && run_index gen_simp simp
case_on gen_inst && { run_index gen_inst inst; inst_fallback; }
case_on gen_grind && run_index gen_grind grind

# a CASES list that names none of the cases has checked nothing
if [ $ran = 0 ]; then
  echo "FAILURE: cases: none ran (CASES='${CASES:-}' names none of gen_simp, gen_inst, gen_grind)"
  exit 1
fi
if [ ${#failed[@]} -gt 0 ]; then
  echo "FAILURE: cases failed: ${failed[*]}"
  exit 1
fi
