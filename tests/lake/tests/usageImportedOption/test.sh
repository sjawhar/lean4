#!/usr/bin/env bash
# An option an imported module registers (`register_option`, an initializer) is known to its importers' `set_option`
# (J5's machcsl build on S1: `Unknown option 'linter.unreachableTactic'`, which Batteries registers; LINUX-2693). Each
# case builds its own importer and reports PASS or FAIL with the build's error: a plain file importing a plain file
# directly and through another module; a `module` file importing a `module` file privately, publicly, and through
# another module; and a `module` library whose code generation is postponed (`compiler.postponeCompile`), directly and
# transitively.
source ../common.sh
here=$(pwd)
rm -rf work
mkdir -p work/pkg
pkg=$here/work/pkg
fails=0
w() {
  local f=$pkg/$1
  shift
  mkdir -p "$(dirname "$f")"
  printf '%s\n' "$@" > "$f"
}

w lakefile.toml 'name = "regopt"' \
  '[[lean_lib]]' 'name = "Plain"' 'globs = ["Plain.+"]' \
  '[[lean_lib]]' 'name = "Mod"' 'globs = ["Mod.+"]' \
  '[[lean_lib]]' 'name = "Mixed"' 'globs = ["Mixed.+"]' \
  '[[lean_lib]]' 'name = "Post"' 'globs = ["Post.+"]' '[lean_lib.leanOptions]' 'compiler.postponeCompile = true'

w Plain/A.lean 'import Lean' 'register_option regopt.plain : Bool := { defValue := true, descr := "test" }'
w Plain/M.lean 'import Plain.A' 'def Plain.m : Nat := 2'
w Plain/B.lean 'import Plain.A' 'set_option regopt.plain false in' 'def Plain.b : Nat := 1'
w Plain/T.lean 'import Plain.M' 'set_option regopt.plain false in' 'def Plain.t : Nat := 3'

# The `module` registrar has Batteries' shape (Batteries/Linter/UnreachableTactic.lean at 4453b52d): a `public meta
# section` whose `register_option` is a `meta` initializer.
for lib in Mod Post; do
  opt=regopt.$(echo "$lib" | tr 'A-Z' 'a-z')
  w $lib/A.lean 'module' 'public meta import Lean.Data.Options' 'public meta section' \
    "register_option $opt : Bool := { defValue := true, descr := \"test\" }"
  w $lib/M.lean 'module' "public import $lib.A" "public def $lib.m : Nat := 2"
  w $lib/B.lean 'module' "import $lib.A" "set_option $opt false in" "public def $lib.b : Nat := 1"
  w $lib/C.lean 'module' "public import $lib.A" "set_option $opt false in" "public def $lib.c : Nat := 1"
  w $lib/T.lean 'module' "import $lib.M" "set_option $opt false in" "public def $lib.t : Nat := 3"
done
# Plain files that import the `module` registrar, directly and through a `module` file
w Mixed/B.lean 'import Mod.A' 'set_option regopt.mod false in' 'def Mixed.b : Nat := 1'
w Mixed/T.lean 'import Mod.M' 'set_option regopt.mod false in' 'def Mixed.t : Nat := 3'

# case NAME MODULE: `lake build MODULE` in a fresh build directory
case_() {
  local name=$1 mod=$2 rc=0
  rm -rf "$pkg/.lake"
  (cd "$pkg" && "$LAKE" build "$mod") > "work/$name.log" 2>&1 || rc=$?
  if [ $rc = 0 ]; then echo "CASE $name ($mod): PASS"
  else
    echo "CASE $name ($mod): FAIL (exit $rc)"
    grep -E 'error|Unknown option' "work/$name.log" | head -n 5
    fails=$((fails + 1))
  fi
}
cd "$here"
case_ plain_direct Plain.B
case_ plain_transitive Plain.T
case_ module_private Mod.B
case_ module_public Mod.C
case_ module_transitive Mod.T
case_ postponed_private Post.B
case_ postponed_public Post.C
case_ postponed_transitive Post.T
case_ plain_of_module_direct Mixed.B
case_ plain_of_module_transitive Mixed.T

if [ $fails -gt 0 ]; then
  echo "FAILURE: $fails of 10 cases fail"
  exit 1
fi
echo "every importer knows the option its import registers"
