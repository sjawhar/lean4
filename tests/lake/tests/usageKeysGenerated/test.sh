#!/usr/bin/env bash
source ../common.sh

# The generated test of the `index` questions' answers (S5a of LINUX-2693, carried from LINUX-4034's c-matcher,
# `Matcher.lean`), cases `gen_simp` (strict queries, as simp's) and `gen_inst` (unification queries, as the instance
# table's). Each runs GEN_CASES cases (default 10000) from GEN_SEED (default: a random seed, printed first), in chunks
# of GEN_CHUNK cases (default 1000), one process each, GEN_JOBS at once (default 8). GEN_RULE names the rule under test:
# `real` (the default), or a planted wrong rule, `P1` or `P2`, with which the case must fail. Every case also runs the
# two planted rules, each of which must miss somewhere. CASES lists the cases to run (default: all).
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
# run_index CASE INDEX COVERAGE: the chunks of INDEX's cases, then their sum and the verdict; each class in COVERAGE
# must count some case, else the run checked nothing of it
run_index() {
  local c=$1 idx=$2 need=$3 start count t0 t1 out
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
  out=$(awk -v idx="$idx" -v cases="$GEN_CASES" -v under="$GEN_RULE" -v secs=$((t1 - t0)) -v testcase="$c" -v need="$need" '
    FNR == 1 { file = FILENAME; sub(/\.out$/, ".rc", file); rc = ""; getline rc < file; close(file)
               if (rc != "0") { bad = bad " " FILENAME "(exit " rc ")" } }
    $1 == "cases" { n += $2 }
    $1 == "time-ms" { done++ }
    $1 == "refused" { refused += $2 }
    $1 == "roundtrip-mismatches" { rt += $2 }
    $1 == "rule" { cx[$2] += $NF; seen[$2] = 1 }
    $1 == "cx" { if (shown[$2]++ < 3) first[$2] = first[$2] $0 "\n" }
    $1 == "coverage" { for (i = 2; i <= NF; i++) { split($i, kv, "="); cov[kv[1]] += kv[2]; order[i] = kv[1] } ncov = NF }
    /UNKNOWN/ { unknown = unknown $0 "\n" }
    END {
      chunks = 0; while ((getline l < ("work/" idx ".chunks")) > 0) chunks++
      printf "cases: %d, %d chunks, %d s; refused by the rule (the writer asks whole): %d\n", n, chunks, secs, refused
      for (r in seen) printf "rule %s%s: %d counterexamples\n", r, (r == under ? " (under test)" : ""), cx[r]
      for (r in first) printf "%s", first[r]
      s = "coverage:"; for (i = 2; i <= ncov; i++) s = s " " order[i] "=" cov[order[i]]; print s
      if (unknown != "") printf "%s", unknown
      if (bad != "") print "FAILURE: " testcase ": chunks failed:" bad
      if (done != chunks) print "FAILURE: " testcase ": " done " of " chunks " chunks finished"
      if (n != cases) print "FAILURE: " testcase ": " n " cases ran, not " cases
      if (rt != 0) print "FAILURE: " testcase ": " rt " recorded queries do not encode back to their words"
      if (!(under in seen)) print "FAILURE: " testcase ": the rule under test did not run"
      for (r in seen) {
        if (r == under && cx[r] != 0) print "FAILURE: " testcase ": the rule under test (" r ") misses a change (counterexamples above)"
        if (r != under && r != "real" && cx[r] == 0) print "FAILURE: " testcase ": the planted rule " r " found no counterexample"
      }
      split(need, ks, " ")
      for (i in ks) if (cov[ks[i]] + 0 == 0) print "FAILURE: " testcase ": UNKNOWN: no case covered " ks[i]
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

all="returns drops reorders nothing-then-returns star-entry-returned query-mvars key.other key.lit key.proj key.arrow stopped-queries truncated-queries"
# a strict query keys a metavariable `other` (`getKeyArgs` with `isMatch`), so only unification queries hold a `*`;
# gen_simp's queries with metavariables (`query-mvars`) check the strict walk at those positions
case_on gen_simp && run_index gen_simp simp "$all"
case_on gen_inst && run_index gen_inst inst "$all key.star"

# a CASES list that names none of the cases has checked nothing
if [ $ran = 0 ]; then
  echo "FAILURE: cases: none ran (CASES='${CASES:-}' names none of gen_simp, gen_inst)"
  exit 1
fi
if [ ${#failed[@]} -gt 0 ]; then
  echo "FAILURE: cases failed: ${failed[*]}"
  exit 1
fi
