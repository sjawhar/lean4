#!/usr/bin/env bash
# For every import form, does Lake hand a compile what its loader reads, and key everything it hands? A part that is
# handed but not keyed can change while the importer is kept, so a kept importer that read it holds a stale result; a
# part the loader reads that is not handed is read past the setup.
#
# Each case is a root importing a chain `A` -> `B` -> `C` of `module` files: the root imports `A` with one root form,
# `A` imports `B` with each form that Lean accepts in a `module` (`import`, `public import`, `import all`, `meta import`,
# `public meta import`, `meta import all`; it rejects `public` with `all`), and `B` imports `C` plainly, so that `C`
# shows what reaching `B` passes on. Root forms: `plain`, `all`, `meta`, `metaall` (`meta import all`), `metapriv`
# (the root `meta import`s `P`, which imports `A` plainly) and `nonmodule` (a plain file, whose every import the loader
# and Lake take at the private level whatever its modifiers), at the build's level (route `n`) and, but `nonmodule`, at
# the `.server` level (route `s`, `Elab.inServer = true`). `forms.py` writes the package and judges each case.
#
# The tree is built (state 0), and built again with no change (settled: a root's first compile in a tree read its
# setup file, which did not exist before that compile, so it has no key until it compiles once more). Then each level
# of the chains is edited alone, the deepest first (`C`, `B`, `A`, `P`): its docstring and unexposed definition (its
# public `.olean` stays, its `.olean.server`, `.olean.private` and `.ir` change, and the modules above it keep their
# outputs); the tree is built again (incremental), then from nothing (fresh), then settled again, which the next edit
# starts from. Each root logs the hash of each file its setup hands of its chain modules. The control: the root
# `n.plain_plain`, handed no part an edit changes, must not compile after any edit.
# A line `FORMS-RESULT[CASE]: ...` per case:
#   OK           after each edit the incremental value is the fresh one, and the setup hands each part the loader reads
#   GAP          after an edit, the incremental value differs from the fresh one: a handed part the root's trace does
#                not key
#   UNDERHANDED  the loader (`forms.py`'s port of `Lean.importModulesCore`'s rules) reads a part the setup does not hand
#   INVALID      a build gave no value, an edit changed a public `.olean` or left an `.ir`, or the reader saw no
#                change although it is handed a part the edit changes
# The test fails unless every case is OK.
source ../common.sh

./clean.sh
unset LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
# Lake's own keys only: the usage cutoff off
export LAKE_USAGE_CUTOFF=false LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
PYTHON=${PYTHON:-python3}
mkdir work
d=work/forms
"$PYTHON" forms.py make "$d"
failed=0
# build OUT: the tree built, its output in work/OUT
build() {
  local rc=0
  (cd "$d" && "$LAKE" build -v) > "work/$1" 2>&1 || rc=$?
  echo "build $1: exit $rc"
  if [ "$rc" -ne 0 ]; then grep -E 'error|✖' "work/$1" | head -n 40; failed=1; fi
}
build 0.out
build settle-0.out
"$PYTHON" forms.py parts "$d" work/parts-0.json
for tag in C B A P; do
  "$PYTHON" forms.py edit "$d" "$tag"
  build "$tag-inc.out"
  "$PYTHON" forms.py parts "$d" "work/parts-$tag.json"
  rm -rf "$d/.lake"
  build "$tag-fresh.out"
  build "settle-$tag.out"
done
"$PYTHON" forms.py judge "$d" work || failed=1
exit "$failed"
