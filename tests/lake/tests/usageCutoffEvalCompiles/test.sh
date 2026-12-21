#!/usr/bin/env bash
source ../common.sh

# A module whose usage record shows that something it used changed meaning compiles (`Module.usageVerdict` gives
# `compile`, with a reason that names what changed), and one that used nothing that changed is replayed. Among what a module uses are the
# imported constants that code it ran while elaborating read: an `#eval` of an imported constant, and an `include_str`
# whose path is a term over one. Their outputs are the values the code computed, so a module that kept them after such
# a change would hold stale values: `P.E` prints `n=<A.n>`, and `P.I` reads the file `A.file` names and prints it.
#
# The package `p`: `P.A` defines `A.n`, `A.file` and `A.v`; `P.E` and `P.I` import `P.A`. The meaning edit gives `A.n`
# and `A.file` other values; the unused edit gives `A.v`, which neither uses, another value (control). The library
# `needs` the directory `data`, so `P.I`'s read of a file of it is keyed (LINUX-2693: an undeclared read gives no key).
./clean.sh
mkdir -p work && cd work
unset LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR=
# The `usage cutoff: decision ...` lines that the test matches (with `-v`)
export LAKE_USAGE_CUTOFF_TRACE=1

# seta N FILE V -- replace `P/A.lean` (a new file, as a checkout writes it)
seta() {
  rm -f P/A.lean
  printf 'def A.n : Nat := %s\ndef A.file : String := "%s"\ndef A.v : Nat := %s\n' "$1" "$2" "$3" > P/A.lean
}
mkdir -p P data
printf 'name = "p"\n[[input_dir]]\nname = "data"\npath = "data"\n[[lean_lib]]\nname = "P"\nneeds = ["data"]\n' > lakefile.toml
printf 'import P.E\nimport P.I\n' > P.lean
printf 'import P.A\n#eval IO.println s!"n={A.n}"\n' > P/E.lean
printf 'import P.A\ndef I.s : String := include_str ("../data/" ++ A.file)\n#eval IO.println s!"file={I.s}"\n' > P/I.lean
printf one > data/one.txt
printf two > data/two.txt
seta 1 one.txt 7
test_out 'n=1' build P
match_text 'file=one' produced.out

echo "# TEST: an edit of what neither module used replays both (control)"
seta 1 one.txt 8
test_out 'Replayed P.E' build -v P
match_text 'Replayed P.I' produced.out
match_text 'usage cutoff: decision P.E: upToDate' produced.out
match_text 'usage cutoff: decision P.I: upToDate' produced.out
no_match_text 'Built P.E' produced.out
no_match_text 'Built P.I' produced.out

echo "# TEST: an imported constant that an #eval ran changed meaning: the module compiles and prints the new value"
seta 2 one.txt 8
test_out 'Built P.E' build -v P
match_text 'n=2' produced.out
no_match_text 'n=1' produced.out
match_pat 'usage cutoff: decision P\.E: compile: .*A\.n' produced.out

echo "# TEST: the term an include_str evaluated changed: the module compiles and reads the other file"
seta 2 two.txt 8
test_out 'Built P.I' build -v P
match_text 'file=two' produced.out
no_match_text 'file=one' produced.out
match_pat 'usage cutoff: decision P\.I: compile: .*A\.file' produced.out

echo "# TEST: the outputs are the ones a fresh build writes"
mkdir -p ../fresh && cp -r lakefile.toml P.lean P data ../fresh/
(cd ../fresh && test_run build P)
for m in E I; do test_cmd cmp .lake/build/lib/lean/P/$m.olean ../fresh/.lake/build/lib/lean/P/$m.olean; done

cd ..
rm -rf work fresh produced.out
