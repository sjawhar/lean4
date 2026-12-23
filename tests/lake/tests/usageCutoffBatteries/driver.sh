#!/usr/bin/env bash
# The running simp set's seal (LINUX-4034) with Batteries, outside ctest's glob of `test.sh`, because it needs an input
# a CI run does not have: BATTERIES_TARBALL, an archive of Batteries 4453b52d that `tar -xf` unpacks (`.tar.gz` or
# `.tar.zst`, one top directory, the package root), and BATTERIES_SHA256, its SHA-256. Batteries' Lean/Meta/Simp
# `import all`s Lean.Elab.Tactic.Simp, so a module whose closure holds it must take no seal breach. `lean` and `lake` on
# PATH are the toolchain under test, as for a test (ctest's `export ${TEST_VARS}`, or the toolchain's `bin` first on
# PATH). In each form, plain and `module` files (`../usageCutoffCompiled/modulize.py`), B imports
# Batteries.Lean.Meta.Simp and Z and runs `simp` on `myQ 3 = 3`:
#   keep  Z gains a simp lemma under `myH`, which B's simp queries do not reach: B is kept (no seal breach), and prints
#         what a fresh build of the new state prints;
#   hit   Z gains the lemma `myQ n = n`, which B's query of `myQ 3` returns: B compiles again and now closes its goal;
#   root  as keep, but B imports Batteries' root module `Batteries` instead of Batteries.Lean.Meta.Simp: B is kept.
# Without either input, or with a tarball of another hash, it is UNKNOWN and the driver fails: a check that built nothing
# is no pass. Each case prints `CASE NAME: PASS|FAIL`; the last line is `usageCutoffBatteries: PASS N of N cases` (exit
# 0), `usageCutoffBatteries: FAIL K of N cases` (exit 1) or `usageCutoffBatteries: UNKNOWN: WHY` (exit 1).
set -u
cd "$(dirname "$0")"
here=$PWD
unknown() { echo "usageCutoffBatteries: UNKNOWN: $1"; exit 1; }
[ -n "${BATTERIES_TARBALL:-}" ] || unknown "no BATTERIES_TARBALL"
[ -n "${BATTERIES_SHA256:-}" ] || unknown "no BATTERIES_SHA256"
[ -f "$BATTERIES_TARBALL" ] || unknown "BATTERIES_TARBALL=$BATTERIES_TARBALL is not a file"
got=$(sha256sum "$BATTERIES_TARBALL" | cut -d' ' -f1)
[ "$got" = "$BATTERIES_SHA256" ] || unknown "BATTERIES_TARBALL has SHA-256 $got, not BATTERIES_SHA256=$BATTERIES_SHA256"
command -v lake > /dev/null || unknown "no lake on PATH"
echo "lean $(lean --githash)"
unset LAKE_USAGE_CUTOFF LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/batteries.src"
tar -xf "$BATTERIES_TARBALL" -C "$work/batteries.src" || unknown "BATTERIES_TARBALL does not unpack"
tops=("$work"/batteries.src/*)
[ "${#tops[@]}" = 1 ] && [ -f "${tops[0]}/Batteries/Lean/Meta/Simp.lean" ] && [ -f "${tops[0]}/Batteries.lean" ] ||
  unknown "BATTERIES_TARBALL does not hold one directory with Batteries.lean and Batteries/Lean/Meta/Simp.lean"
batteries=${tops[0]}

# pkg DIR FORM IMPORT -- the package: library T (A, Z, B) requiring its own copy of Batteries by path, so that no other
# package's build touches its outputs, with B importing the Batteries module IMPORT; `module` form runs modulize.py.
# The copy has no `lean-toolchain`: with one, Lake's first resolution would move the package to Batteries' toolchain
# and restart through elan, so the build would not be the toolchain's under test.
pkg() {
  mkdir -p "$1/T" && cp -R "$batteries" "$1/batteries" && rm -f "$1/batteries/lean-toolchain" || return 1
  printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[require]]\nname = "batteries"\npath = "batteries"\n\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' \
    > "$1/lakefile.toml"
  printf 'def myQ (n : Nat) : Nat := n\ndef myH (n : Nat) : Nat := n\n' > "$1/T/A.lean"
  printf 'import T.A\ndef z0 : Nat := 0\n' > "$1/T/Z.lean"
  printf 'import %s\nimport T.Z\ndef v : Nat := by\n  first | (suffices _h : myQ 3 = 3 from 1; (simp); done) | exact 2\n#eval v\n' \
    "$3" > "$1/T/B.lean"
  if [ "$2" = module ]; then (cd "$1" && python3 "$here/../usageCutoffCompiled/modulize.py") || return 1; fi
}
# edit DIR FORM LEMMA -- state 1: Z gains LEMMA
edit() {
  printf 'import T.A\ndef z0 : Nat := 0\n%s\n' "$3" > "$1/T/Z.lean"
  if [ "$2" = module ]; then (cd "$1" && python3 "$here/../usageCutoffCompiled/modulize.py") || return 1; fi
}
build() { (cd "$1" && env "${@:2}" lake build -v T > build.log 2>&1); }
message() { grep -oE "^info: (\./)?T/B\.lean:[0-9]+:[0-9]+: [0-9]+$" "$1/build.log" | sed 's/.*: //' | tail -n 1; }

n=0 failed=0
for form in plain module; do
  for c in keep hit root; do
    name=${c}_$form; n=$((n + 1)); d=$work/$name; f=$work/$name.fresh
    if [ "$c" = hit ]; then lemma='@[simp] theorem myQ_eq (n : Nat) : myQ n = n := rfl'; else
      lemma='@[simp] theorem myH_eq (n : Nat) : myH n = n := rfl'; fi
    if [ "$c" = root ]; then import=Batteries; else import=Batteries.Lean.Meta.Simp; fi
    why=
    if ! pkg "$d" "$form" "$import" || ! build "$d" LAKE_USAGE_CUTOFF=true; then why="state 0 does not build"
    elif ! edit "$d" "$form" "$lemma" || ! build "$d" LAKE_USAGE_CUTOFF=true LAKE_USAGE_CUTOFF_TRACE=1; then
      why="state 1 does not build"
    elif ! pkg "$f" "$form" "$import" || ! edit "$f" "$form" "$lemma" || ! build "$f" LAKE_USAGE_CUTOFF=false; then
      why="the fresh build does not build"
    else
      decision=$(grep -E 'usage cutoff: decision T\.B: ' "$d/build.log" | tail -n 1)
      if grep -qE 'updating toolchain|restarting Lake' "$d/build.log" "$f/build.log"; then
        echo "usageCutoffBatteries: UNKNOWN: a build moved to another toolchain ($name)"; exit 1
      fi
      echo "REASON $name: ${decision:-none for T.B}"
      got=$(message "$d") want=$(message "$f")
      if [ -z "$want" ] || [ "$got" != "$want" ]; then why="B printed '$got', a fresh build '$want'"
      elif grep -qi 'seal' <<< "$decision"; then why="B's decision names the seal"
      elif [ "$c" != hit ] && ! grep -qE 'decision T\.B: upToDate' <<< "$decision"; then why="B was not kept"
      elif [ "$c" != hit ] && grep -qE 'Built T\.B( |$)' "$d/build.log"; then why="B was kept by its decision but built"
      elif [ "$c" = hit ] && { ! grep -qE 'Built T\.B( |$)' "$d/build.log" || [ "$got" != 1 ]; }; then
        why="B did not compile again and close its goal"
      fi
    fi
    if [ -z "$why" ]; then echo "CASE $name: PASS"; else
      echo "CASE $name: FAIL ($why)"; failed=$((failed + 1))
      tail -n 30 "$d/build.log" 2>/dev/null | sed "s/^/  $name: /"
      grep -E '^info: |error|toolchain' "$f/build.log" 2>/dev/null | sed "s/^/  $name fresh: /"
    fi
  done
done
if [ "$failed" = 0 ]; then echo "usageCutoffBatteries: PASS $n of $n cases"; else
  echo "usageCutoffBatteries: FAIL $failed of $n cases"; exit 1; fi
