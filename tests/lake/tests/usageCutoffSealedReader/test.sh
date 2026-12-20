#!/usr/bin/env bash
# LINUX-2693: does the usage cutoff keep a plain module N that reads an import M's data past the seal, through a
# workspace `module` K that `import all`s Lean.Environment and Lean.ConstTrie and wraps the unrecorded readers
# (`EnvironmentHeader.moduleDataSealed`, `SealedData.get`, `ModuleData.entriesRaw`) in a public function? N prints the
# count of M's extension entries at elaboration; the edit gives M a `@[simp]` theorem, which adds entries.
#
# One line `SEAL-RESULT[CASE]: ...` per case (CASES, default all):
#   direct     N imports K and calls its wrapper
#   wrapped    N imports K2 only; K2 `public import`s K and wraps K's wrapper
#   inlined    N imports K2 only; K2 imports K privately and K's wrapper is `@[inline]`
#   chain      N imports K3 only; K3 `import all`s T.W and wraps W's private raw reader; W `import all`s the sealed
#              modules, and K3 does not
#   dependency K lives in a dependency package (`dep`, library D), N in the root package
#   unrelated  control: N runs code of a module that `import all`s only Init.Data.String.Defs and reads nothing of M;
#              expect KEPT (state 1 keeps N, and a fresh build prints the same)
#   mangled    N names the private readers by their mangled names, with no `import all`; RESOLVES or REJECTED, and then
#              GAP or NO GAP as for direct
# The reference is a fresh build of state 1 with the cutoff on (with it, M also carries usage-record entries, so its
# count differs from a cutoff-off build's). Verdicts: GAP (state 1 with the cutoff on keeps N, which prints another count
# than the reference), NO GAP (state 1 recompiles N and prints the reference), KEPT (N kept, and the reference prints the
# same), INVALID (fresh cutoff-off builds of states 0 and 1 print the same count where they should differ, or a build
# failed). Exits 1 if any case is a GAP.
: "${CASES:=direct wrapped inlined chain dependency recording unrelated mangled}"
unset LAKE_USAGE_CUTOFF LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
gap=0
rm -rf work && mkdir work && cd work

K='module
public import Lean
import all Lean.Environment
import all Lean.ConstTrie
/-- The number of extension entries of imported module `i`, read past the seal. -/
INLINE public def T.rawEntryCount (env : Lean.Environment) (i : Nat) : Nat :=
  (env.header.moduleDataSealed.get)[i]!.entriesRaw.foldl (fun n e => n + e.2.size) 0
'
N_BODY='open Lean
#eval show CoreM Unit from do
  let env ← getEnv
  let some i := env.getModuleIdx? `T.M | throwError "no T.M"
  IO.println s!"entries of T.M: {COUNT}"
'
# mk DIR CASE STATE -- the package of CASE at STATE (1: M has the extra `@[simp]` theorem)
mk() {
  rm -rf "$1"; mkdir -p "$1/T"
  printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
  printf 'theorem T.m1 : True := trivial\n' > "$1/T/M.lean"
  [ "$3" = 1 ] && printf '@[simp] theorem T.m2 : True := trivial\n' >> "$1/T/M.lean"
  local imports count
  case "$2" in
    direct)
      printf '%s' "${K/INLINE /}" > "$1/T/K.lean"
      imports='import T.K'; count='T.rawEntryCount env i.toNat' ;;
    wrapped)
      printf '%s' "${K/INLINE /}" > "$1/T/K.lean"
      printf 'module\npublic import T.K\npublic def T.wrap2 (env : Lean.Environment) (i : Nat) : Nat := T.rawEntryCount env i\n' \
        > "$1/T/K2.lean"
      imports='import T.K2'; count='T.wrap2 env i.toNat' ;;
    inlined)
      printf '%s' "${K/INLINE /@[inline] }" > "$1/T/K.lean"
      printf 'module\npublic import Lean\nimport T.K\n@[inline] public def T.wrap2 (env : Lean.Environment) (i : Nat) : Nat := T.rawEntryCount env i\n' \
        > "$1/T/K2.lean"
      imports='import T.K2'; count='T.wrap2 env i.toNat' ;;
    chain)
      printf '%s' "${K/INLINE public def T.rawEntryCount/def T.rawEntryCount}" > "$1/T/W.lean"
      printf 'module\npublic import Lean\nimport all T.W\npublic def T.wrap3 (env : Lean.Environment) (i : Nat) : Nat := T.rawEntryCount env i\n' \
        > "$1/T/K3.lean"
      imports='import T.K3'; count='T.wrap3 env i.toNat' ;;
    dependency)
      mkdir -p "$1/dep/D"
      printf 'name = "dep"\n\n[[lean_lib]]\nname = "D"\n' > "$1/dep/lakefile.toml"
      printf '%s' "${K/INLINE public def T.rawEntryCount/public def D.rawEntryCount}" > "$1/dep/D/K.lean"
      printf '\n[[require]]\nname = "dep"\npath = "dep"\n' >> "$1/lakefile.toml"
      imports='import D.K'; count='D.rawEntryCount env i.toNat' ;;
    recording)
      imports=''; count='(env.header.moduleData[i.toNat]!).entries.foldl (fun n e => n + e.2.size) 0' ;;
    unrelated)
      printf 'module\npublic import Init.Data.String.Basic\nimport all Init.Data.String.Defs\npublic def T.shout (s : String) : String := s ++ "!"\n' \
        > "$1/T/K.lean"
      imports='import T.K'; count='T.shout "same"' ;;
    mangled)
      imports=''
      count='(«_private.Lean.Environment.0.Lean.ModuleData.entriesRaw» ((«_private.Lean.ConstTrie.0.Lean.SealedData.get» («_private.Lean.Environment.0.Lean.EnvironmentHeader.moduleDataSealed» env.header))[i.toNat]!)).foldl (fun n e => n + e.2.size) 0' ;;
  esac
  { printf 'import Lean\n%s\nimport T.M\n' "$imports"; printf '%s' "${N_BODY/COUNT/$count}"; } > "$1/T/N.lean"
  printf 'import T.N\n' > "$1/T.lean"
}
value() { grep -oE 'entries of T\.M: [^ ]+' "$1" | tail -n 1; }
nline() { grep -E 'T\.N\b' "$1" | grep -vE '^(trace|info): ' | head -2 | tr '\n' ' '; }

for c in $CASES; do
  # Fresh cutoff-off builds of states 0 and 1
  for s in 0 1; do
    mk "$c-f$s" "$c" "$s"
    rc=0; (cd "$c-f$s" && LAKE_USAGE_CUTOFF=false $LAKE build -v T) > "$c-f$s.out" 2>&1 || rc=$?
    eval "rcf$s=$rc"
  done
  f0=$(value "$c-f0.out"); f1=$(value "$c-f1.out")
  # The reference: a fresh build of state 1 with the cutoff on
  mk "$c-r1" "$c" 1
  rcr=0; (cd "$c-r1" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c-r1.out" 2>&1 || rcr=$?
  r1=$(value "$c-r1.out")
  if [ "$c" = mangled ]; then
    if [ "$rcf0" -ne 0 ]; then
      cat "$c-f0.out"
      echo "SEAL-RESULT[$c]: REJECTED: a plain file cannot name the private readers (fresh state 0 failed, exit $rcf0)"
      continue
    fi
    echo "SEAL-RESULT[$c]: RESOLVES: a plain file names the private readers by their mangled names"
  fi
  if [ "$rcf0" -ne 0 ] || [ "$rcf1" -ne 0 ] || [ "$rcr" -ne 0 ] || [ -z "$f0" ] || [ -z "$f1" ] || [ -z "$r1" ]; then
    cat "$c-f0.out" "$c-f1.out" "$c-r1.out"
    echo "SEAL-RESULT[$c]: INVALID: fresh builds failed or printed nothing (cutoff off: state 0 exit $rcf0 '$f0', state 1 exit $rcf1 '$f1'; cutoff on: state 1 exit $rcr '$r1')"
    continue
  fi
  if [ "$c" != unrelated ] && [ "$f0" = "$f1" ]; then
    echo "SEAL-RESULT[$c]: INVALID: the edit changes nothing N prints ('$f0' in both fresh builds)"
    continue
  fi
  # State 0 with the cutoff on, the edit, state 1 with the cutoff on, in one tree
  mk "$c" "$c" 0
  rc=0; (cd "$c" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c-s0.out" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then cat "$c-s0.out"; echo "SEAL-RESULT[$c]: INVALID: state 0 with the cutoff on failed"; continue; fi
  printf '@[simp] theorem T.m2 : True := trivial\n' >> "$c/T/M.lean"
  rc=0; (cd "$c" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c-s1.out" 2>&1 || rc=$?
  cat "$c-s1.out"
  s1=$(value "$c-s1.out"); n=$(nline "$c-s1.out")
  rebuilt=no; grep -qE 'Built T\.N\b' "$c-s1.out" && rebuilt=yes
  if [ "$rc" -ne 0 ]; then
    echo "SEAL-RESULT[$c]: INVALID: state 1 with the cutoff on failed (exit $rc)"
  elif [ "$rebuilt" = yes ] && [ "$s1" = "$r1" ]; then
    echo "SEAL-RESULT[$c]: NO GAP: state 1 recompiled N, which printed '$s1' as a fresh cutoff-on build of state 1 does; $n"
  elif [ "$rebuilt" = no ] && [ "$s1" = "$r1" ]; then
    echo "SEAL-RESULT[$c]: KEPT: state 1 kept N ('$s1'), and a fresh cutoff-on build of state 1 prints the same; $n"
  elif [ "$rebuilt" = no ]; then
    echo "SEAL-RESULT[$c]: GAP: state 1 kept N, which printed '$s1', while a fresh cutoff-on build of state 1 prints '$r1' (cutoff off: '$f0' then '$f1'); $n"
    gap=1
  else
    echo "SEAL-RESULT[$c]: UNKNOWN: rebuilt=$rebuilt, printed '$s1', fresh cutoff-on state 1 '$r1', cutoff off '$f0' then '$f1'; $n"
  fi
done
exit "$gap"
