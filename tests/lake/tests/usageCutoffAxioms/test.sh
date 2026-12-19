#!/usr/bin/env bash
source ../common.sh

./clean.sh

# ---
# The usage cutoff and axiom summaries, in the chain M -> N -> P, where P imports N publicly and N
# imports M publicly (`public`: files outside the module system, all of whose imports are public) or
# privately (`private`: `module` files), under edits that change the axioms of M's `m`: its proof
# becomes `sorry`, `rfl`, `native_decide`, `rfl`, and the value of `k`, which `m`'s statement names,
# becomes `sorry` and `0` again. Chain.Audit runs `#print axioms p` and never changes; Chain.Guard runs
# it under `#guard_msgs`, its expectation rewritten before each build to what `#print axioms m` prints.
#
# A declaration's meaning digest leaves its axiom summary out, and a compile records each summary whose
# content it reads (`Lean.readSummary?`, the `extDecls` rows of the usage data); a walk that stops at a
# declaration records only that the summary exists. In the public shape, N's summaries name `m` and
# P's name `n`, so both stay as they are, and N records no read of `m`'s summary. Chain.Audit reads the
# summaries of `p`, `n` and `m`: it compiles again on each edit and prints what a fresh compile prints.
# P compiles again too, since a theorem's meaning digest covers its proof, Merkle-closed over what it
# refers to: each edit changes the digest of `n`, which P uses.
#
# In the private shape N's summary takes `m`'s (N's importers may not load M), so N compiles again with
# its new axioms, while P's summary, which names `n`, stays. Lake applies the usage cutoff to no `module`
# file, so P compiles again there as well. N imports M at a level whose `.olean` carries no usage
# digests, so N's usage record holds none of its reads of M. Chain.Q, outside the module system, imports
# N and uses `m` directly: M is not among the modules its public imports reach, so Q's summary takes
# `m`'s too, and Q's usage record holds the read of `m`'s summary.
#
# Each state is also built from scratch, with the cutoff: every axiom summary of M, N, P and Q, and the
# `.olean` of N and P, must be those of the fresh build.
# ---

export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
export LAKE_USAGE_CUTOFF=1
copy_to_work DumpAx.lean

OLEANS=.lake/build/lib/lean/Chain

# setm VALUE PROOF: Chain/M.lean with `k := VALUE` and `m := PROOF`
setm() {
  if [ "$shape" = public ]; then
    printf 'def k : Nat := %s\ntheorem m : k = k := %s\n' "$1" "$2" > Chain/M.lean
  else
    printf 'module\npublic def k : Nat := %s\npublic theorem m : k = k := %s\n' "$1" "$2" > Chain/M.lean
  fi
}

# guard MSG: Chain/Guard.lean, which expects `#print axioms p` to print `'p' MSG`
guard() {
  printf "import Chain.P\n/-- info: 'p' %s -/\n#guard_msgs in\n#print axioms p\n" "$1" > Chain/Guard.lean
}

# files: the package of the shape `$shape`, in its first state
files() {
  rm -rf .lake Chain
  mkdir Chain
  printf 'name = "chain"\ndefaultTargets = ["Chain"]\n[[lean_lib]]\nname = "Chain"\n' > lakefile.toml
  setm 0 rfl
  if [ "$shape" = public ]; then
    printf 'import Chain.M\ntheorem n : k = k := m\n' > Chain/N.lean
    printf 'import Chain.N\ntheorem p : k = k := n\n' > Chain/P.lean
  else
    printf 'module\nimport Chain.M\npublic theorem n : True := have := m; trivial\n' > Chain/N.lean
    printf 'module\npublic import Chain.N\npublic theorem p : True := n\n' > Chain/P.lean
  fi
  printf 'import Chain.P\n#print axioms p\n' > Chain/Audit.lean
  guard 'does not depend on any axioms'
  if [ "$shape" = public ]; then
    printf 'import Chain.Audit\nimport Chain.Guard\n' > Chain.lean
  else
    printf 'import Chain.N\ntheorem q : k = k := m\n' > Chain/Q.lean
    printf 'import Chain.Audit\nimport Chain.Guard\nimport Chain.Q\n' > Chain.lean
  fi
  printf 'import Chain.M\n#print axioms m\n' > CheckM.lean
}

# snap DIR: the `.olean` of M, N, P (and Q, if built) and their axiom entries (`DumpAx.lean`) into DIR
snap() {
  mkdir -p "$1"
  for x in M N P Q; do
    [ -f "$OLEANS/$x.olean" ] || continue
    cp "$OLEANS/$x.olean" "$1/$x.olean"
    "$LAKE" env lean --run DumpAx.lean "$OLEANS/$x.olean" "$1/$x.ax"
  done
}

# fresh NAME: the current sources built from scratch, with the cutoff, in NAME.tree; their snapshot in NAME.fresh
fresh() {
  rm -rf "$1.tree"
  mkdir "$1.tree"
  cp -r lakefile.toml Chain.lean Chain DumpAx.lean "$1.tree/"
  if ! (cd "$1.tree" && "$LAKE" build > build.log 2>&1); then
    cat "$1.tree/build.log"
    echo "FAILURE: the fresh build of $1 fails"
    return 1
  fi
  (cd "$1.tree" && snap "../$1.fresh")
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

# summary_reads MOD: the reads of axiom summaries that MOD's usage record holds (`readDecls` rows of the two axiom
# extensions, whose names are private to their module), one per line
summary_reads() {
  usepack_part "$OLEANS/$1.usepack" u |
    grep -oE '\[\[[^]]*"exportedAxiom(s|Frontiers)Ext"\],\[[^]]*\],\[[^]]*\],"[0-9a-f]+"\]' || true
}

# read_matches MOD IMP DECL: MOD's usage record holds a read of the frontier summary of DECL of module Chain.IMP,
# with the digest that Chain.IMP's own record holds for that summary (`extDecls`), which Lake compares it with
read_matches() {
  local recorded provided
  recorded=$(summary_reads "$1" | grep -F "\"exportedAxiomFrontiersExt\"],[\"Chain\",\"$2\"],[\"$3\"]," |
    grep -oE '"[0-9a-f]+"\]$' | tr -dc '0-9a-f' || true)
  provided=$(usepack_part "$OLEANS/$2.usepack" u |
    grep -oE "\"exportedAxiomFrontiersExt\"\],\[\"$3\"\],\"[0-9a-f]+\"\]" | grep -oE '[0-9a-f]{32}' || true)
  echo "$1 read the summary of $3 in Chain.$2 with digest '$recorded'; Chain.$2 provides '$provided'"
  test_exp -n "$recorded"
  test_exp "$recorded" = "$provided"
}

# step I VALUE PROOF PATTERN: edits M to `k := VALUE` and `m := PROOF`, after which `#print axioms m` must print an
# answer matching PATTERN, builds M, then the package, and compares state I with state I-1 and with a fresh build
step() {
  local prev=$shape.$(($1 - 1)) cur=$shape.$1 am rc=0
  echo "# $shape, edit $1: k := $2, m := $3"
  setm "$2" "$3"
  lake_out build -v Chain.M
  match_text "Built Chain.M" produced.out
  am=$(axioms_of CheckM.lean)
  echo "m: $am"
  echo "$am" | grep -E -- "$4"
  guard "$am"
  lake_out build -v || rc=$?
  cp produced.out "$cur.log"
  snap "$cur"
  fresh "$cur"
  # The edit changes m's axioms, and M's summaries are what a fresh compile writes
  differs M.ax "$prev" "$cur"
  same M.ax "$cur" "$cur.fresh"
  # P's summaries name n: as they were, and what a fresh compile writes, as is P's `.olean`
  same P.ax "$prev" "$cur"
  same P.ax "$cur" "$cur.fresh"
  same P.olean "$cur" "$cur.fresh"
  if [ "$shape" = public ]; then
    # P compiles again: the meaning digest of n, which P uses, covers m's proof
    match_text "Built Chain.P" "$cur.log"
    # N's summaries name m: as they were, and what a fresh compile writes, as is N's `.olean`
    same N.ax "$prev" "$cur"
    same N.ax "$cur" "$cur.fresh"
    same N.olean "$cur" "$cur.fresh"
    if cmp -s "$prev/N.olean" "$cur/N.olean"; then
      echo "# N's .olean unchanged"
    else
      echo "# N's .olean changed: it carries the digests of N's declarations, which cover m's"
    fi
  else
    # N takes m's summary in: it compiles again, with its new axioms
    match_text "Built Chain.N" "$cur.log"
    differs N.ax "$prev" "$cur"
    same N.ax "$cur" "$cur.fresh"
    same N.olean "$cur" "$cur.fresh"
    # so does Q, which records its read of m's summary
    differs Q.ax "$prev" "$cur"
    same Q.ax "$cur" "$cur.fresh"
    read_matches Q M m
  fi
  if grep -qF "Built Chain.P" "$cur.log"; then echo "# P compiled again"; else echo "# P not compiled"; fi
  # Audit, which reads the summaries that hold m's axioms, compiles again and prints what a fresh compile prints
  match_text "Built Chain.Audit" "$cur.log"
  match_text "'p' $am" "$cur.log"
  # Guard's expectation, `#print axioms m`'s answer, holds: the build succeeds
  test_exp "$rc" = 0
}

AX_NONE='^does not depend on any axioms$'
AX_SORRY='^depends on axioms: \[sorryAx\]$'
# a `module` file's native axiom is private: printed outside its module with the inaccessible mark `✝`
AX_NATIVE='^depends on axioms: \[m\._native\.native_decide\.ax_[0-9_]+(✝)?\]$'

for shape in public private; do
  echo "# N imports M: $shape"
  files
  test_run build -v
  snap $shape.0
  i=1
  for edit in '0|sorry|AX_SORRY' '0|rfl|AX_NONE' '0|by native_decide|AX_NATIVE' '0|rfl|AX_NONE' \
      'sorry|rfl|AX_SORRY' '0|rfl|AX_NONE'; do
    IFS='|' read -r value proof pattern <<< "$edit"
    step $i "$value" "$proof" "${!pattern}"
    i=$((i + 1))
  done
  # The usage records of the last state, whose sources are those of the first
  summary_reads N > N.reads
  summary_reads Audit > Audit.reads
  cat N.reads Audit.reads
  if [ $shape = public ]; then
    # N stops at m (its summaries name m): it records no read of m's summary
    no_match_text '["Chain","M"],["m"],' N.reads
    # `#print axioms p` reads the summaries of p, n and m
    read_matches Audit P p
    read_matches Audit N n
    read_matches Audit M m
  else
    # Q takes m's summary in: it records the read. N, a `module` file, records none of its reads of M
    summary_reads Q > Q.reads
    cat Q.reads
    match_text '["Chain","M"],["m"],' Q.reads
    read_matches Q M m
    test_exp ! -s N.reads
    # `#print axioms p` reads the summaries of p and of n, which holds m's axioms
    read_matches Audit P p
    read_matches Audit N n
    no_match_text '["Chain","M"],["m"],' Audit.reads
  fi
done

# Cleanup
rm -f produced.out
