#!/usr/bin/env bash
source ../common.sh

./clean.sh

# ---
# The axiom summaries a module's `.olean` exports for its declarations, in the chain M -> N -> P,
# where N imports M publicly or privately and P imports N publicly, under edits of M's proof.
#
# Without the usage cutoff, a summary holds all of a declaration's axioms (`exportedAxiomsExt`), so a
# proof edit that keeps the axioms leaves M's `.olean` as it is. With it, a module stores frontier
# summaries (`exportedAxiomFrontiersExt`): a summary names the imported declarations of publicly
# imported modules that the declaration uses instead of their axioms. An edit that changes only the
# axioms of M's `m` (adding or removing `sorry` or `native_decide`) then leaves N's and P's summaries
# as they were in the public shape, and P's in the private one, where N, which P's importers do not
# see M through, takes M's axioms in. `#print axioms` reports in each case what it reports for `m`.
# Plain Lake still compiles P again in the public shape, since P's trace covers M's `.olean`
# through its public imports; the cutoff decides whether P is kept.
#
# Then `#print axioms` over modules of both summary shapes, compiled by `lean` directly: a module
# with all axioms in its summaries importing one with frontier summaries, and the other way round,
# all over the standard library's summaries, with `sorryAx`, a native axiom and the axioms of
# `Classical.em` reached through two imports.
# ---

export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
mkdir work
cp DumpAx.lean work/
cd work

OLEANS=.lake/build/lib/lean/Chain

files() {
  rm -rf .lake Chain Chain.lean
  mkdir Chain
  printf 'name = "chain"\ndefaultTargets = ["Chain"]\n[[lean_lib]]\nname = "Chain"\n' > lakefile.toml
  printf 'module\npublic theorem l₁ : 2 + 2 = 4 := rfl\npublic theorem l₂ : 2 + 2 = 4 := rfl\n' > Chain/L.lean
  printf 'module\npublic import Chain.L\npublic theorem m : 2 + 2 = 4 := l₁\n' > Chain/M.lean
  printf 'module\n%s Chain.M\npublic theorem n : 2 + 2 = 4 := m\n' "$1" > Chain/N.lean
  printf 'module\npublic import Chain.N\npublic theorem p : 2 + 2 = 4 := n\n' > Chain/P.lean
  printf 'module\npublic import Chain.P\n' > Chain.lean
  printf 'module\nimport Chain.M\n#print axioms m\n' > CheckM.lean
  printf 'module\nimport Chain.P\n#print axioms p\n' > CheckP.lean
}

proof() {
  echo "# proof of m: $1"
  sed_i "s/^public theorem m : 2 + 2 = 4 := .*/public theorem m : 2 + 2 = 4 := $1/" Chain/M.lean
}

# snap DIR: each module's `.olean` and its axiom entries (`DumpAx.lean`) into DIR
snap() {
  mkdir -p "$1"
  for x in L M N P; do
    cp "$OLEANS/$x.olean" "$1/$x.olean"
    "$LAKE" env lean --run DumpAx.lean "$OLEANS/$x.olean" "$1/$x.ax"
  done
}

same() {
  if cmp -s "$2/$1" "$3/$1"; then echo "$1: unchanged"; else echo "FAILURE: $1 changed"; return 1; fi
}
differs() {
  if cmp -s "$2/$1" "$3/$1"; then echo "FAILURE: $1 unchanged"; return 1; else echo "$1: changed"; fi
}

# axioms_of FILE: the axiom list that `#print axioms` prints in FILE, without the declaration's name
axioms_of() {
  "$LAKE" env lean "$1" 2>&1 | sed -E "s/^.*'[a-z]' //"
}

# check_axioms EXPECTED: `#print axioms p` reports what `#print axioms m` reports, which matches EXPECTED
check_axioms() {
  local am ap
  am=$(axioms_of CheckM.lean)
  ap=$(axioms_of CheckP.lean)
  echo "m: $am"
  echo "p: $ap"
  test_exp "$am" = "$ap"
  echo "$am" | grep -E -- "$1"
}

build() {
  lake_out build -v
  match_text "Built Chain.M" produced.out
  if grep -qF "Built Chain.P" produced.out; then echo "# P compiled again"; else echo "# P not compiled"; fi
}

AX_NONE='^does not depend on any axioms$'
AX_SORRY='^depends on axioms: \[sorryAx\]$'
AX_NATIVE='^depends on axioms: \[_private\.Chain\.M\.0\.m\._native\.native_decide\.ax_[0-9_]+\]$'

# --- Without the usage cutoff, a proof edit that keeps the axioms keeps M's `.olean`
export LAKE_USAGE_CUTOFF=0
files 'public import'
test_run build
snap s0
proof 'l₂'
build
snap s1
same M.olean s0 s1
check_axioms "$AX_NONE"
proof 'sorry'
build
check_axioms "$AX_SORRY"
proof 'by native_decide'
build
check_axioms "$AX_NATIVE"

# --- With the usage cutoff
export LAKE_USAGE_CUTOFF=1
for shape in public private; do
  echo "# N imports M: $shape"
  if [ $shape = public ]; then files 'public import'; else files 'import'; fi
  test_run build
  snap $shape.0
  i=0
  for edit in 'sorry:AX_SORRY' 'l₁:AX_NONE' 'by native_decide:AX_NATIVE' 'l₁:AX_NONE'; do
    proof "${edit%%:*}"
    build
    snap $shape.$((i + 1))
    differs M.ax $shape.$i $shape.$((i + 1))
    if [ $shape = public ]; then
      same N.ax $shape.$i $shape.$((i + 1))
    else
      differs N.ax $shape.$i $shape.$((i + 1))
    fi
    same P.ax $shape.$i $shape.$((i + 1))
    expected=${edit##*:}
    check_axioms "${!expected}"
    i=$((i + 1))
  done
  # Control: the frontier summary of `m` names the lemma its proof uses, so this edit, which keeps M's
  # `.olean` without the cutoff, changes M's summaries here, and leaves N's.
  proof 'l₂'
  build
  snap $shape.c
  differs M.ax $shape.$i $shape.c
  same N.ax $shape.$i $shape.c
done

# --- Both summary shapes over each other, compiled by `lean` directly
mkdir -p mixed/Mix
cd mixed
cat > Mix/A.lean <<'EOF'
module
public theorem a₁ : True := sorry
public theorem a₂ : 2 + 2 = 4 := by native_decide
public theorem a₃ (p : Prop) : p ∨ ¬p := Classical.em p
EOF
cat > Mix/B.lean <<'EOF'
module
public import Mix.A
public theorem b : True ∧ 2 + 2 = 4 ∧ ∀ p : Prop, p ∨ ¬p := ⟨a₁, a₂, a₃⟩
EOF
cat > Mix/C.lean <<'EOF'
module
public import Mix.B
public theorem c : True ∧ 2 + 2 = 4 ∧ ∀ p : Prop, p ∨ ¬p := b
EOF
cat > Check.lean <<'EOF'
module
import Mix.C
#print axioms c
#print axioms b
#print axioms a₂
EOF
# compile MODES: compiles A, B and C, each with the usage data (u) or without (p), as MODES lists them
compile() {
  local x mode i=0
  rm -rf out
  mkdir -p out/Mix
  for x in A B C; do
    mode=${1:$i:1}
    i=$((i + 1))
    if [ "$mode" = u ]; then
      test_cmd lean --root=. -o out/Mix/$x.olean --usage=out/Mix/$x.usage Mix/$x.lean
    else
      test_cmd lean --root=. -o out/Mix/$x.olean Mix/$x.lean
    fi
  done
}
export LEAN_PATH="$PWD/out"
EXPECTED_MIXED="'c' depends on axioms: [propext, sorryAx, Classical.choice, Quot.sound, \
_private.Mix.A.0.a₂._native.native_decide.ax_#] \
'b' depends on axioms: [propext, sorryAx, Classical.choice, Quot.sound, \
_private.Mix.A.0.a₂._native.native_decide.ax_#] \
'a₂' depends on axioms: [_private.Mix.A.0.a₂._native.native_decide.ax_#] "
for modes in ppp upu pup uuu; do
  echo "# A, B, C compiled: $modes"
  compile $modes
  # one line, without positions, the native axiom's name up to its suffix
  out=$(lean Check.lean 2>&1 | tr '\n' ' ' | sed -E 's/ +/ /g; s/Check\.lean:[0-9:]+ info: //g; s/ax_[0-9_]+/ax_#/g')
  echo "$out"
  test_exp "$out" = "$EXPECTED_MIXED"
done
cd ..

# Cleanup
rm -f produced.out
