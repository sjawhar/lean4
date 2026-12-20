#!/usr/bin/env bash
source ../common.sh
# The usage index's pre-filter (`usagePrefilter`) logs, under LAKE_USAGE_CUTOFF_TRACE with verbose output, the check
# that rejected a candidate, in the form of the decision's compile reasons:
#   `usage cutoff: prefilter <module>: candidate <entry> rejected: <reason>`
# Each case builds `Test.M` in a fresh package directory whose cache holds the seed's compile of it in its usage index.
#   pass     nothing changed: the cache restores M by its input hash (`Reused Test.M`), so no candidate is checked
#   used     `r`, which `M` uses, changed: the seed's compile, M's only candidate, fails the pre-filter, which names the
#            used constant (control: not the closure); M compiles
#   closure  `X` imports one more module: the line names the closure (control: not a used constant)
# The line is trace output only: the `used` case, run with the trace and without it from copies of one cache, writes
# the same usage records and makes the same decisions.
./clean.sh
LAKEFILE="$PWD/lakefile.toml"
mkdir -p work && cd work
unset LAKE_USAGE_CUTOFF_TRACE
export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_CACHE_DIR="$PWD/cache"
OUT=.lake/build/lib/lean/Test

# mkpkg DIR R -- `X` defines `r := R`; `M` imports `X` and uses `r`; `Y` is a module that nothing imports
mkpkg() {
  mkdir -p "$1/Test"
  # writable: `cp` keeps the mode of the checked-in file, which CI makes read-only
  cp "$LAKEFILE" "$1/lakefile.toml"
  chmod u+w "$1/lakefile.toml"
  printf 'def r := %s\n' "$2" > "$1/Test/X.lean"
  printf 'def y := 0\n' > "$1/Test/Y.lean"
  printf 'import Test.X\ntheorem m : r = r := rfl\n' > "$1/Test/M.lean"
}
# decisions FILE -- the modules' outcomes in a build log, one per line, sorted
decisions() { grep -oE '(Built|Replayed|Reused|Unpacked|Fetched) Test\.[A-Za-z]+' "$1" | sort; }
# count PATTERN FILE N -- FILE has exactly N lines with PATTERN
count() {
  local n
  n=$(grep -c -F -e "$1" "$2" || true)
  [ "$n" = "$3" ] || { echo "FAILURE: $2 has $n lines with '$1', not $3"; exit 1; }
}

mkpkg seed 1
(cd seed && test_run build Test.M)
cp -r "$LAKE_CACHE_DIR" seed-cache

echo "# pass: nothing changed"
mkpkg pass 1
(cd pass && LAKE_USAGE_CUTOFF_TRACE=1 test_out "Reused Test.M" build -v Test.M)
no_match_text "usage cutoff: prefilter" pass/produced.out
no_match_text "Built Test.M" pass/produced.out

echo "# used: the used constant r changed, with the trace and without it, from copies of the seed's cache"
for t in on off; do
  rm -rf "cache-$t"
  cp -r seed-cache "cache-$t"
  mkpkg "used-$t" 2
done
(cd used-on && LAKE_CACHE_DIR="$PWD/../cache-on" LAKE_USAGE_CUTOFF_TRACE=1 lake_out build -v Test.M)
(cd used-off && LAKE_CACHE_DIR="$PWD/../cache-off" lake_out build -v Test.M)
match_text "Built Test.M" used-on/produced.out
match_text "Built Test.M" used-off/produced.out
count "usage cutoff: prefilter Test.M: candidate" used-on/produced.out 1
match_text "rejected: a constant it used, r, changed meaning" used-on/produced.out
no_match_text "rejected: its key records another closure" used-on/produced.out
no_match_text "usage index: restored" used-on/produced.out
no_match_text "usage cutoff: prefilter" used-off/produced.out
test_cmd cmp "used-on/$OUT/M.usepack" "used-off/$OUT/M.usepack"
test_cmd diff <(decisions used-on/produced.out) <(decisions used-off/produced.out)

echo "# closure: X imports one more module"
mkpkg closure 1
printf 'import Test.Y\ndef r := 1\n' > closure/Test/X.lean
(cd closure && LAKE_USAGE_CUTOFF_TRACE=1 test_out "usage cutoff: prefilter Test.M: candidate" build -v Test.M)
match_text "rejected: its key records another closure" closure/produced.out
no_match_text "rejected: a constant it used" closure/produced.out
match_text "Built Test.M" closure/produced.out
