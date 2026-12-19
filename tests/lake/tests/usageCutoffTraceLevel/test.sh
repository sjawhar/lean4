#!/usr/bin/env bash
source ../common.sh

# With `LAKE_USAGE_CUTOFF_TRACE` and `-v`, the usage cutoff logs its decisions and the closure records each one took
# at the trace level (`Lake.logsUsageCutoffRecords`). Under an output level above trace (`--log-level=info`) a build
# that succeeds shows none of them, so Lake logs none: its output is the one it prints without the variable, and no
# job's log, which the module's trace saves and later builds replay, holds them.
#
# The package `p`: `P.A` defines `a` and `u`; `P.B` and `P.C` import `P.A` and use `a`. A meaning edit gives `a`
# another value, so that all three compile, and the second of `P.B` and `P.C` to write its usage key takes `P.A`'s
# record from the first's read (`fact import taken`), a line its compile's log holds and its trace saves; an unrelated
# edit gives `u` another value, so that `P.B` and `P.C` are decided and kept. No build at the trace output level with
# the variable runs before the control at the end: a saved line is replayed into the next trace of a module, so one such
# build would leave lines that no later build made.
./clean.sh
mkdir -p work && cd work
unset LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS LAKE_USAGE_CUTOFF_TRACE
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR=

# seta A U -- replace `P/A.lean` (a new file, as a checkout writes it)
seta() {
  rm -f P/A.lean
  printf 'def a : Nat := %s\ndef u : Nat := %s\n' "$1" "$2" > P/A.lean
}
# saved_records -- the trace files of the package's modules that hold a usage-cutoff record line (a trace also names
# its "usage cutoff" input, which this does not match)
saved_records() {
  find .lake/build -name '*.trace' -exec grep -lE 'usage cutoff: (decision|fact|key) ' {} + || true
}
# normalized OUT -- OUT's lines without job indices and times, sorted: jobs finish in no fixed order
normalized() {
  sed -E 's/\[[0-9]+\/[0-9]+\] //; s/ \([0-9.]+m?s\)$//' "$1" | sort
}
mkdir -p P
printf 'name = "p"\n[[lean_lib]]\nname = "P"\n' > lakefile.toml
printf 'import P.B\nimport P.C\n' > P.lean
printf 'import P.A\ndef b : Nat := a + 1\n' > P/B.lean
printf 'import P.A\ndef c : Nat := a + 2\n' > P/C.lean
seta 1 0
test_run build P

echo "# TEST: under --log-level=info a meaning edit prints what it prints without the variable, and saves no record line"
seta 2 0
lake_out build -v --log-level=info P
normalized produced.out > untraced.out
seta 1 0
test_run build P
export LAKE_USAGE_CUTOFF_TRACE=1
seta 2 0
lake_out build -v --log-level=info P
normalized produced.out > traced.out
test_cmd diff -u untraced.out traced.out
no_match_text 'usage cutoff:' produced.out
saved_records > saved.txt
test_cmd diff /dev/null saved.txt

echo "# TEST: under --log-level=info an unrelated edit keeps P.B and saves no record line"
seta 2 1
lake_out build -v --log-level=info P
match_text 'Replayed P.B' produced.out
no_match_text 'usage cutoff:' produced.out
saved_records > saved.txt
test_cmd diff /dev/null saved.txt
unset LAKE_USAGE_CUTOFF_TRACE

echo "# TEST: a later build at the trace output level replays no record line from those builds"
test_not_out 'usage cutoff:' build -v P

echo "# TEST (control): at the trace output level a meaning edit shows the record lines"
export LAKE_USAGE_CUTOFF_TRACE=1
seta 3 1
test_out 'usage cutoff: decision P.B: compile' build -v P
unset LAKE_USAGE_CUTOFF_TRACE

echo "# TEST (control): the search for saved record lines finds one planted in a trace"
printf 'usage cutoff: fact import taken P.A\n' >> .lake/build/lib/lean/P/C.trace
saved_records > saved.txt
match_text 'P/C.trace' saved.txt

cd ..
rm -rf work produced.out
