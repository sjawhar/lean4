#!/usr/bin/env bash
source ../common.sh

./clean.sh

# ---
# No `.olean` records the axioms of its declarations (#15556): an edit of a proof that changes its axioms changes no
# importer's inputs. In the chain M -> N -> P, M's theorem `m : True` has a proof that becomes `sorry`, `trivial`,
# `by native_decide` and `trivial` again; N's `n` uses `m` in its proof, and P's `p` uses `n`. The statements are not
# equations: a theorem proved by `rfl` is tagged `@[defeq]` (`Lean.defeqAttr`, which the public `.olean` holds), so a
# proof edit to or from `rfl` changes the public `.olean` for that reason alone. Three shapes:
#
# - `public`: `module` files; N `public import`s M, and P `public import`s N.
# - `plain`: `module` files; N `import`s M, and P `public import`s N.
# - `nonmodule`: files outside the module system, all of whose imports are public; the only files Lake applies the
#   usage cutoff to.
#
# In the two module shapes, M's public `.olean` holds neither the proof nor its axioms, so it stays byte for byte and
# Lake keeps P. Chain.AuditMod, a `module` that runs `#print axioms p` in the build (which collects the axioms of the
# unloaded imported bodies through `lake collect-axioms`, `onUnresolved := .interactive`), is kept as well, and its
# replayed message is that of its first compile: such an answer must not decide anything in the build (#17137).
#
# In the non-module shape P compiles again: a theorem's meaning digest covers its proof, Merkle-closed over what it
# refers to, so each edit changes the digest of `n`, which P uses. Chain.Audit runs `#print axioms p` in the build and
# never changes: `collectAxioms` walks the bodies of `p`, `n` and `m`, its usage record holds those reads, so it
# compiles again on each edit and prints what a fresh compile prints.
#
# In every shape `#print axioms p`, run on the built package outside the build (`lake env lean`), prints what
# `#print axioms m` prints: in a file outside the module system (`CheckP.lean`, which loads every body) and, for the
# module shapes, in a `module` file (`CheckPMod.lean`, through `lake collect-axioms`).
# ---

export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
export LAKE_USAGE_CUTOFF=1
mkdir -p work
cd work

OLEANS=.lake/build/lib/lean/Chain

ismodule() { [ "$shape" != nonmodule ]; }

# setm PROOF: Chain/M.lean with `m := PROOF`
setm() {
  if ismodule; then
    printf 'module\npublic theorem m : True := %s\n' "$1" > Chain/M.lean
  else
    printf 'theorem m : True := %s\n' "$1" > Chain/M.lean
  fi
}

# files: the package of the shape `$shape`, in its first state
files() {
  rm -rf .lake Chain Chain.lean ./*.lean lakefile.toml
  mkdir Chain
  printf 'name = "chain"\ndefaultTargets = ["Chain"]\n[[lean_lib]]\nname = "Chain"\n' > lakefile.toml
  setm trivial
  case $shape in
    public)
      printf 'module\npublic import Chain.M\npublic theorem n : True := have := m; trivial\n' > Chain/N.lean ;;
    plain)
      printf 'module\nimport Chain.M\npublic theorem n : True := have := m; trivial\n' > Chain/N.lean ;;
    nonmodule)
      printf 'import Chain.M\ntheorem n : True := m\n' > Chain/N.lean ;;
  esac
  if ismodule; then
    printf 'module\npublic import Chain.N\npublic theorem p : True := n\n' > Chain/P.lean
    printf 'module\nimport Chain.P\n#print axioms p\n' > Chain/AuditMod.lean
    printf 'module\nimport Chain.AuditMod\n' > Chain.lean
    printf 'module\nimport Chain.P\n#print axioms p\n' > CheckPMod.lean
  else
    printf 'import Chain.N\ntheorem p : True := n\n' > Chain/P.lean
    printf 'import Chain.P\n#print axioms p\n' > Chain/Audit.lean
    printf 'import Chain.Audit\n' > Chain.lean
  fi
  printf 'import Chain.P\n#print axioms p\n' > CheckP.lean
  printf 'import Chain.M\n#print axioms m\n' > CheckM.lean
}

snap() {
  mkdir -p "$1"
  local f
  for f in "$OLEANS"/*.olean "$OLEANS"/*.olean.private; do
    [ -f "$f" ] && cp "$f" "$1/"
  done
  return 0
}

same() {
  if cmp -s "$2/$1" "$3/$1"; then echo "$1: $2 = $3"; else echo "FAILURE: $1: $2 != $3"; return 1; fi
}
differs() {
  if cmp -s "$2/$1" "$3/$1"; then echo "FAILURE: $1: $2 = $3"; return 1; else echo "$1: $2 != $3"; fi
}

# axioms_of FILE: what `#print axioms` prints in FILE, without the declaration's name
axioms_of() {
  "$LAKE" env lean "$1" 2>&1 | sed -E "s/^.*'[a-z]' //"
}

# found_reads MOD: the `found` rows of MOD's usage record (the imported declarations it read by name)
found_reads() {
  usepack_part "$OLEANS/$1.usepack" u | grep -oE '"found":\[[^"]*("[^"]*"[^"]*)*\],"foundAll"' || true
}

# step I PROOF PATTERN: edits M to `m := PROOF`, builds the package, after which `#print axioms m` must print an answer
# matching PATTERN, and compares state I with state I-1
step() {
  local prev=$shape.$(($1 - 1)) cur=$shape.$1 am ap mo=M.olean
  ismodule && mo=M.olean.private
  echo "# $shape, edit $1: m := $2"
  setm "$2"
  lake_out build -v
  cp produced.out "$cur.log"
  snap "$cur"
  am=$(axioms_of CheckM.lean)
  echo "m: $am"
  echo "$am" | grep -E -- "$3"
  match_text "Built Chain.M" "$cur.log"
  differs "$mo" "$prev" "$cur"
  ap=$(axioms_of CheckP.lean)
  echo "p (CheckP.lean): $ap"
  test_exp "$ap" = "$am"
  if ismodule; then
    # M's public `.olean` holds no proof and no axioms: Lake keeps P, and AuditMod, whose message stays its first
    same M.olean "$prev" "$cur"
    no_match_text "Built Chain.P" "$cur.log"
    no_match_text "Built Chain.AuditMod" "$cur.log"
    match_text "'p' $first" "$cur.log"
    if grep -qF "Built Chain.N" "$cur.log"; then echo "# N compiled again"; else echo "# N not compiled"; fi
    # `lake collect-axioms` returns a private axiom by its full name, which the module's view, where it is not
    # declared, prints as is: written as `#print axioms` prints it where it is (`<name>✝`)
    ap=$(axioms_of CheckPMod.lean | sed -E 's/_private\.([A-Za-z0-9_]+\.)+0\.([^],[:space:]]+)/\2✝/g')
    echo "p (CheckPMod.lean): $ap"
    test_exp "$ap" = "$am"
  else
    # P compiles again: the meaning digest of n, which P uses, covers m's proof
    match_text "Built Chain.P" "$cur.log"
    # Audit read the bodies of p, n and m: it compiles again and prints what a fresh compile prints
    match_text "Built Chain.Audit" "$cur.log"
    match_text "'p' $am" "$cur.log"
    found_reads Audit > "$cur.audit-found"
    cat "$cur.audit-found"
    match_text '[["Chain","M"],["m"],' "$cur.audit-found"
    match_text '[["Chain","N"],["n"],' "$cur.audit-found"
  fi
}

AX_NONE='^does not depend on any axioms$'
AX_SORRY='^depends on axioms: \[sorryAx\]$'
# a `module` file's native axiom is private: printed outside its module with the inaccessible mark `✝`
AX_NATIVE='^depends on axioms: \[m\._native\.native_decide\.ax_[0-9_]+(✝)?\]$'

for shape in public plain nonmodule; do
  echo "# shape: $shape"
  files
  test_run build -v
  snap $shape.0
  first=$(axioms_of CheckM.lean)
  echo "m: $first"
  echo "$first" | grep -E -- "$AX_NONE"
  i=1
  for edit in 'sorry|AX_SORRY' 'trivial|AX_NONE' 'by native_decide|AX_NATIVE' 'trivial|AX_NONE'; do
    IFS='|' read -r proof pattern <<< "$edit"
    step $i "$proof" "${!pattern}"
    i=$((i + 1))
  done
done

# Cleanup
rm -f produced.out
