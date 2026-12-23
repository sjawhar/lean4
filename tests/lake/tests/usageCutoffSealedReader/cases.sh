#!/usr/bin/env bash
# LINUX-2693: does the usage cutoff keep a module N that reads an import M's data past the seal, through a workspace
# `module` K whose `import all` reaches the unrecorded readers (`EnvironmentHeader.moduleDataSealed`, `SealedData.get`,
# `ModuleData.entriesRaw`) and wraps them in a public function? N prints the count of M's extension entries at
# elaboration; the edit gives M a `@[simp]` theorem, which adds entries.
#
# Each `sN/test.sh` runs slice N of `sealed_cases` (every `SLICES`-th case from the Nth) in its own `work`
# directory, so that ctest runs the slices as separate tests; `CASES` runs a chosen subset instead, and
# `bash cases.sh` alone runs every case.
# Cases, each with the outcome it requires:
#   direct         NO GAP  N imports K, which `import all`s Lean.Environment and Lean.ConstTrie
#   attributes     NO GAP  K `import all`s only Lean.Attributes, a toolchain module whose own `import all` chain
#                          (Lean.Attributes -> Lean.Environment -> Lean.ConstTrie) forwards private access
#   wrapped        NO GAP  N imports K2 only; K2 `public import`s K and wraps K's wrapper
#   inlined        NO GAP  N imports K2 only; K2 imports K privately and K's wrapper is `@[inline]`
#   inlinedmodule  NO GAP  the same with N a `module` file, so that N's compile need not load K at all (Lake never
#                          keeps a `module` file today, so this case guards the module branch, where it may)
#   chain          NO GAP  N imports K3 only; K3 `import all`s a workspace W that `import all`s the sealed modules
#   dependency     NO GAP  K lives in a dependency package (`dep`, library D), N in the root package
#   recording      NO GAP  control: N reads the same count through the recording readers
#   unrelated      KEPT    control: N runs code of a module that `import all`s only Init.Data.String.Defs, and reads
#                          nothing of M, so the cutoff keeps it, and a fresh build prints the same
#   reflect        NO GAP  a plain N with no `import all` and no K, that reads M's entries through private names it
#                          builds (`mkPrivateNameCore`) and elaborates
#   evalconst      NO GAP  a plain N with no `import all` and no K, that elaborates the same private names into a
#                          declaration of its own at run time and runs it with `evalConst`, so that its terms hold none
#                          of them
#   macro          NO GAP  a plain N whose own macro expands to the private names (`mkPrivateNameCore`)
#   elabcode       NO GAP  a plain K whose elaborator reads M's entries through the private names while N elaborates
#                          (interpreted code of an import); N's terms hold only the number it returns
#   toolchainrecord  RECORDED  reflect's N at state 0: its usage record has no `used` row for Lean.ConstTrie, a
#                          toolchain module whose `.olean` has no usage digests (so its names are left out), and still
#                          names `SealedData.get`, the reader it reached there, in `sealedReads`
#   genericreader  UNMARKED  a plain K's command elaborator calls the allowed recording reader
#                          `recordExtraModUseFromDecl`, which is generic, in a monad of K's own (`StateT Nat
#                          CommandElabM`), so the compiler specializes its body into K's IR; N runs the command
#                          (interpreted): N's usage record must name no reader past the seal
#   genericraw     MARKED  the control: K's command calls the unrecorded reader under it, `indirectModUseIdxs`, by its
#                          private name; N's record must name it in `sealedReads`
#   markpriv       MARKED  N names the simp-set helper's private toolchain mark (`toolchainMark` of
#                          Lean.Meta.Tactic.Simp.SimpTheorems) by its built private name (`priv%`), as a workspace that
#                          forges a registration's trust would: N's record must name it in `sealedReads`
#   simpimportall  UNMARKED  (Batteries' Lint.Simp) a `module` N that `import all`s Lean.Meta.Tactic.Simp.SimpTheorems
#                          and reads a simp set, not the mark: N's record must name no reader past the seal
#   batteriessimp  KEPT    (Batteries' Lean/Meta/Simp, which Batteries' root imports) a `module` K that `import all`s
#                          Lean.Elab.Tactic.Simp for its private `mkDischargeWrapper`; N imports K and prints a constant
#                          of K's: no module the sealed set lists is reached through K's `import all`, so N's closure
#                          holds no seal breach and the cutoff keeps N
#   headerproj     UNMARKED  a plain N's `#eval` reads the module names of the environment's header
#                          (`env.header.moduleNames`), a public field: elaborating the projection finds the header's
#                          private constructor by name, which builds sealed data and reads none; N's record must name no
#                          reader past the seal
#   openprivate    NO GAP  a plain N with no `import all` and no K, that reads M's entries through Batteries'
#                          `open private ... from <module>` (copied in OpenPrivate.lean.in)
#   openprivatein  NO GAP  the same through `open private ... in <declaration>`, which finds the private names in a
#                          declaration's value and reads no module's whole name table
#   externsym      NO GAP  K binds `@[extern "lean_imported_consts_find_entry_cached_raw"]`, the toolchain's raw C
#                          lookup of an imported constant, to an opaque of its own; N prints whether M declares T.m2
#                          (K is precompiled, in library TK, so that the interpreter can call it)
#   recordingkept  KEPT    control: N reads an unrelated constant through the recording `Environment.find?`, which
#                          the edit does not change, so the cutoff keeps it
#   ownenvstate    KEPT    (machcsl's MachCSLMeta.SymSimp) K registers an `EnvExtension` of its own and reads it with
#                          `getState`, which the compiler compiles to its private implementation `getStateUnsafe`; N
#                          runs K's reader: the read is recorded (`usageStateWrapper`), so the cutoff keeps N
#   mangled        RESOLVES  the real private name of `ModuleData.entriesRaw` (`mkPrivateNameCore`) elaborates in a
#                          `module` file that `import all`s Lean.Environment (the control), and in a plain file too
#                          (shown with the inaccessible mark): name privacy is no seal, which is why the usage record
#                          names the private readers a compile reaches
#   customext      NO GAP  K registers a compiler signature table of its own (`mkSigDeclExt`); M writes T.m1's entry in
#                          it; N reads it with the public `getSigCore?`, which records T.m1 alone for a fixed table
#   customdecl     NO GAP  the same with a declaration table (`mkDeclExt`) read with the public `getDeclCore?`
#   customextcore  NO GAP  customext's table read with the precise core `getDigestedSigCore?` directly, which records
#                          T.m1 alone for any table it is passed (V5SealReview's P2 on 489e603fbe); it is private, so N
#                          reaches it by its built private name (`priv%`), as a workspace that bypasses the checked
#                          `getSigCore?` would
#   customdeclcore NO GAP  customdecl's table read with `getDigestedDeclCore?` the same way
#   findname       NO GAP  N builds the name of the private reader `Environment.findImportedUnrecorded?` from strings at
#                          run time, finds it (`Environment.find?`) and runs it with `evalConst`; N prints whether M
#                          declares T.m2
#   objdigesthdr   NO GAP  (RedUnsafe's unsafe-15) a plain N reaches the private native `ModuleUsage.objDigest` by
#                          `priv%`, as reflect does, and prints its digest of the whole environment header, whose sealed
#                          module data holds every import: a native over `@& α`, whose type names no sealed type. The
#                          digest covers the header's `regions`, which differ in each process, so N's recompile and the
#                          read its decision names decide the outcome, not the printed value
#   specalias      NO GAP  a plain N reaches the private native `ModuleUsage.specCacheEntries` by `priv%` (an alias of
#                          `Compiler.LCNF.Specialize.specCacheEntries`, a member of S, through its export name) and
#                          prints how many specialization-cache entries M added; M has a `@[specialize]` T.app, and
#                          the edit adds a call that the compiler specializes
#   simpraw        NO GAP  (LINUX-4034's seal) a plain N reads the running simp set's raw value through the raw reader
#                          `Simp.Context.simpTheoremsUnsealed`, reached by `open private ... from
#                          Lean.Meta.Tactic.Simp.Types` with a direct import of that module, in a simproc of its own that
#                          runs in its `simp` (whose set is read by key) and logs the set's lemma count; the edit's simp
#                          theorem changes the count, which no keyed read of N covers
#   simprawlean    NO GAP  the same with only `import Lean` (through T.OpenPrivate), no direct import of the module
#   simprawmodule  NO GAP  the same reader reached by a `module` K that `import all`s Lean.Meta.Tactic.Simp.Types and
#                          wraps it; N's simproc calls K's wrapper
#   simprawallmodule  NO GAP  the same reader with M and N `module` files and no K: N reaches it through `meta import
#                          all Lean.Meta.Tactic.Simp.Types` (its simproc is meta code)
#   simpbykey      NO GAP  a plain N calls the simp tactic's private by-key getter `getSimpTheoremsByKey`
#                          (Lean.Meta.Tactic.Simp.KeyedReads) by `open private` and counts the set's lemmas, a read the
#                          getter's keys do not cover
#   simpextbykey   NO GAP  the same with the getter under it, `SimpExtension.getTheoremsByKey`, on the default simp set
#   simprocbykey   NO GAP  the same with `Simp.getSimprocsByKey`, counting the simprocs' names, the edit adding a simproc
#   grindbykey     NO GAP  the same with grind's `Grind.Extension.getStateByKey` on the default grind extension, counting
#                          its E-matching theorems, the edit adding a grind theorem
#   liabykey       NO GAP  the same with `Grind.getLiaExtensionsByKey` (Lean.Meta.Tactic.Grind.Main), counting the
#                          E-matching theorems of the states it returns, the edit adding a `@[lia]` theorem
#   grindparamsbykey  NO GAP  the same with `Grind.mkParamsByKey` (Lean.Meta.Tactic.Grind.Main), counting the
#                          E-matching theorems of its parameters' states, the edit adding a grind theorem
#   simpctxbykey   NO GAP  the same with the simp tactics' context builder `mkSimpContextByKey`
#                          (Lean.Elab.Tactic.SimpByKey), counting the names of the simprocs it reads by key, the edit
#                          adding a simproc
#   simpbykeymodule, simpextbykeymodule, simprocbykeymodule, grindbykeymodule, liabykeymodule, grindparamsbykeymodule,
#   simpctxbykeymodule
#                  NO GAP  each by-key case above with M and N `module` files, N reaching the getter through
#                          `meta import all` of its module instead of `open private`
# The by-key cases and simprawallmodule give NO GAP only where N compiled for the seal (`bykey_sealed`): a plain N for
# its own read past the seal, with the getter in its usage record; a `module` N for reaching the getter's or the raw
# reader's module through `import all`. On a toolchain without the getters and the raw reader (`TREEKEYS_BASE=1`), the
# by-key and raw-reader cases read the same count through the stock getter (for the raw reader, the field
# `Simp.Context.simpTheorems`), a whole read of the index, and reach no private name.
# A case prints `SEAL-RESULT[CASE]: <outcome>: ...`. Outcomes: GAP (state 1 with the cutoff on keeps N, which prints
# another count than the reference, a fresh cutoff-on build of state 1), NO GAP (state 1 recompiles N and prints the
# reference), KEPT (N kept, and the reference prints the same), INVALID (a fresh cutoff-off build fails, prints
# nothing, or prints the same count for states 0 and 1 where it should differ; or a cutoff-on build fails), UNKNOWN
# (anything else); RECORDED or NOT RECORDED (toolchainrecord), MARKED or UNMARKED (the record names a reader past the
# seal, or none: genericreader, genericraw, headerproj). The test fails unless every case gives the outcome it
# requires, and when it ran no case.
sealed_cases="direct attributes wrapped inlined inlinedmodule chain dependency recording unrelated reflect evalconst macro elabcode toolchainrecord openprivate openprivatein externsym recordingkept mangled ownenvstate customext customdecl customextcore customdeclcore findname objdigesthdr specalias genericreader genericraw headerproj markpriv simpimportall batteriessimp simpraw simprawlean simprawmodule simpbykey simprocbykey grindbykey simpextbykey liabykey grindparamsbykey simpbykeymodule simpextbykeymodule simprocbykeymodule grindbykeymodule liabykeymodule grindparamsbykeymodule simprawallmodule simpctxbykey simpctxbykeymodule"
: "${SLICE:=1}" "${SLICES:=1}"
if [ -z "${CASES:-}" ]; then
  CASES= i=0
  for c in $sealed_cases; do
    if [ $((i % SLICES)) = $((SLICE - 1)) ]; then CASES+=" $c"; fi
    i=$((i + 1))
  done
fi
sealed_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
unset LAKE_USAGE_CUTOFF LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
rm -rf work && mkdir work && cd work

required() {
  case "$1" in
    unrelated|recordingkept|ownenvstate|batteriessimp) echo KEPT ;;
    mangled) echo RESOLVES ;;
    toolchainrecord) echo RECORDED ;;
    genericreader|headerproj|simpimportall) echo UNMARKED ;;
    genericraw|markpriv) echo MARKED ;;
    *) echo "NO GAP" ;;
  esac
}

K='module
public import Lean
IMPORTS
/-- The number of extension entries of imported module `i`, read past the seal. -/
INLINE public def T.rawEntryCount (env : Lean.Environment) (i : Nat) : Nat :=
  (env.header.moduleDataSealed.get)[i]!.entriesRaw.foldl (fun n e => n + e.2.size) 0
'
SEALED_IMPORTS='import all Lean.Environment
import all Lean.ConstTrie'
N_BODY='open Lean
#eval show CoreM Unit from do
  let env ← getEnv
  let some i := env.getModuleIdx? `T.M | throwError "no T.M"
  IO.println s!"entries of T.M: {COUNT}"
'
# The elaborator `priv% M N`: the private name `N` of module `M`, built with `mkPrivateNameCore` and elaborated (the
# names lose the macro scopes a quotation gives them)
PRIV='open Lean Elab Term in
elab "priv% " m:ident n:ident : term =>
  elabTerm (mkIdent (mkPrivateNameCore m.getId.eraseMacroScopes n.getId.eraseMacroScopes)) none'
# The count of `env`'s module `i` read through the private readers, with `priv%`
PRIV_COUNT='((priv% Lean.Environment Lean.ModuleData.entriesRaw) ((priv% Lean.ConstTrie Lean.SealedData.get) ((priv% Lean.Environment Lean.EnvironmentHeader.moduleDataSealed) env.header))[i]!).foldl (fun n e => n + e.2.size) 0'
# k INLINE IMPORTS -- K's source
k() { local s=${K/IMPORTS/$2}; printf '%s' "${s/INLINE /$1}"; }

# bykey CASE -- for a by-key getter's case, plain or `module` (`simpbykey`, `simpbykeymodule`, ...), and for the raw
# reader's `module` case (`simprawallmodule`, whose simproc logs the count): the namespaces N opens (bk_ns), the
# getter's module (bk_mod), full name (bk_full) and the name N opens it by (bk_open), N's count through it (bk_keyed)
# and the same count through the stock getter, a whole read of the index (bk_whole); false for another case
bykey() {
  case "${1%module}" in
    simpbykey)
      bk_ns='Lean Meta' bk_mod=Lean.Meta.Tactic.Simp.KeyedReads bk_full=Lean.Meta.getSimpTheoremsByKey
      bk_open=getSimpTheoremsByKey
      bk_keyed='(← getSimpTheoremsByKey).lemmaNames.fold (fun n _ => n + 1) 0'
      bk_whole='(← getSimpTheorems).lemmaNames.fold (fun n _ => n + 1) 0' ;;
    simpextbykey)
      bk_ns='Lean Meta' bk_mod=Lean.Meta.Tactic.Simp.KeyedReads bk_full=Lean.Meta.SimpExtension.getTheoremsByKey
      bk_open=SimpExtension.getTheoremsByKey
      bk_keyed='(← SimpExtension.getTheoremsByKey simpExtension).lemmaNames.fold (fun n _ => n + 1) 0'
      bk_whole='(← SimpExtension.getTheorems simpExtension).lemmaNames.fold (fun n _ => n + 1) 0' ;;
    simprocbykey)
      bk_ns='Lean Meta Simp' bk_mod=Lean.Meta.Tactic.Simp.KeyedReads bk_full=Lean.Meta.Simp.getSimprocsByKey
      bk_open=getSimprocsByKey
      bk_keyed='(← getSimprocsByKey).simprocNames.fold (fun n _ => n + 1) 0'
      bk_whole='(← getSimprocs).simprocNames.fold (fun n _ => n + 1) 0' ;;
    grindbykey)
      bk_ns='Lean Meta Grind' bk_mod=Lean.Meta.Tactic.Grind.KeyedReads bk_full=Lean.Meta.Grind.Extension.getStateByKey
      bk_open=Extension.getStateByKey
      bk_keyed='(Extension.getStateByKey grindExt env).ematch.getOrigins.length'
      bk_whole='(grindExt.getState env).ematch.getOrigins.length' ;;
    liabykey)
      bk_ns='Lean Meta Grind' bk_mod=Lean.Meta.Tactic.Grind.Main bk_full=Lean.Meta.Grind.getLiaExtensionsByKey
      bk_open=getLiaExtensionsByKey
      bk_keyed="(← MetaM.run' getLiaExtensionsByKey).foldl (fun n s => n + s.ematch.getOrigins.length) 0"
      bk_whole="(← MetaM.run' getLiaExtensions).foldl (fun n s => n + s.ematch.getOrigins.length) 0" ;;
    grindparamsbykey)
      bk_ns='Lean Meta Grind' bk_mod=Lean.Meta.Tactic.Grind.Main bk_full=Lean.Meta.Grind.mkParamsByKey
      bk_open=mkParamsByKey
      bk_keyed="(← MetaM.run' (mkParamsByKey {} false)).extensions.foldl (fun n s => n + s.ematch.getOrigins.length) 0"
      bk_whole="(← MetaM.run' (mkDefaultParams {})).extensions.foldl (fun n s => n + s.ematch.getOrigins.length) 0" ;;
    simpctxbykey)
      bk_ns='Lean Elab Tactic Meta' bk_mod=Lean.Elab.Tactic.SimpByKey bk_full=Lean.Elab.Tactic.mkSimpContextByKey
      bk_open=mkSimpContextByKey
      # its simprocs' names, as the simp set it returns is sealed in a `Simp.Context`, whose whole reader records a
      # read that covers the edit
      bk_keyed="(← MetaM.run' (Term.TermElabM.run' (((mkSimpContextByKey (← \`(tactic| simp)) false).run"
      bk_keyed+=" { elaborator := .anonymous }).run' { goals := [] }))).simprocs.foldl"
      bk_keyed+=" (fun n s => n + s.simprocNames.fold (fun k _ => k + 1) 0) 0"
      bk_whole=${bk_keyed/mkSimpContextByKey/mkSimpContext} ;;
    simprawall)
      bk_ns='Lean Meta Simp' bk_mod=Lean.Meta.Tactic.Simp.Types bk_full=Lean.Meta.Simp.Context.simpTheoremsUnsealed
      bk_keyed='(← getContext).simpTheoremsUnsealed.foldl (fun n s => n + s.lemmaNames.fold (fun k _ => k + 1) 0) 0'
      bk_whole='(← getContext).simpTheorems.foldl (fun n s => n + s.lemmaNames.fold (fun k _ => k + 1) 0) 0' ;;
    *) return 1 ;;
  esac
}

# edit DIR CASE -- state 1 of M: the extra `@[simp]` theorem T.m2, or the case's own change
edit() {
  case "$2" in
    simprocbykey|simpctxbykey)
      printf 'open Lean Meta Simp in\nsimproc T.sp2 (Nat.succ _) := fun _ => return .continue\n' >> "$1/T/M.lean" ;;
    grindbykey) printf '@[grind =] theorem T.m2 (n : Nat) : T.g n = n := rfl\n' >> "$1/T/M.lean" ;;
    inlinedmodule) printf '@[simp] public theorem T.m2 : True := trivial\n' >> "$1/T/M.lean" ;;
    simprocbykeymodule|simpctxbykeymodule)
      printf 'public section\nopen Lean Meta Simp in\nsimproc T.sp2 (Nat.succ _) := fun _ => return .continue\nend\n' \
        >> "$1/T/M.lean" ;;
    grindparamsbykey) printf '@[grind =] theorem T.m2 (n : Nat) : T.g n = n := rfl\n' >> "$1/T/M.lean" ;;
    grindbykeymodule|grindparamsbykeymodule)
      printf '@[grind =] public theorem T.m2 (n : Nat) : T.g n = n := rfl\n' >> "$1/T/M.lean" ;;
    liabykey) printf '@[lia =] theorem T.m2 (n : Nat) : T.g n = n := rfl\n' >> "$1/T/M.lean" ;;
    liabykeymodule) printf '@[lia =] public theorem T.m2 (n : Nat) : T.g n = n := rfl\n' >> "$1/T/M.lean" ;;
    simpbykeymodule|simpextbykeymodule|simprawallmodule)
      printf '@[simp] public theorem T.m2 : True := trivial\n' >> "$1/T/M.lean" ;;
    customext|customextcore)
      printf 'run_cmd Lean.modifyEnv fun env => Lean.PersistentEnvExtension.addEntry (T.myExt : Lean.PersistentEnvExtension _ _ _) env { (default : Lean.Compiler.LCNF.Signature .impure) with name := `T.m1, levelParams := [`u] }\n' \
        >> "$1/T/M.lean" ;;
    customdecl|customdeclcore)
      printf 'run_cmd Lean.modifyEnv fun env => Lean.PersistentEnvExtension.addEntry (T.myExt : Lean.PersistentEnvExtension _ _ _) env { (default : Lean.Compiler.LCNF.Decl .pure) with name := `T.m1, levelParams := [`u] }\n' \
        >> "$1/T/M.lean" ;;
    specalias) printf 'def T.use (x : Nat) : Nat := T.app (fun y => y + 1) x\n' >> "$1/T/M.lean" ;;
    *) printf '@[simp] theorem T.m2 : True := trivial\n' >> "$1/T/M.lean" ;;
  esac
}

# mk DIR CASE STATE -- the package of CASE at STATE (1: M has the extra `@[simp]` theorem)
mk() {
  rm -rf "$1"; mkdir -p "$1/T"
  printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
  case "$2" in
    inlinedmodule) printf 'module\npublic theorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    customext|customextcore)
      printf 'import Lean\ninitialize T.myExt : Lean.Compiler.LCNF.SigExt .impure ← Lean.Compiler.LCNF.mkSigDeclExt .impure `T.myExt\n' \
        > "$1/T/K.lean"
      printf 'import T.K\ntheorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    customdecl|customdeclcore)
      printf 'import Lean\ninitialize T.myExt : Lean.Compiler.LCNF.DeclExt .pure ← Lean.Compiler.LCNF.mkDeclExt .base `T.myExt\n' \
        > "$1/T/K.lean"
      printf 'import T.K\ntheorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    specalias)
      printf 'theorem T.m1 : True := trivial\n@[specialize] def T.app (f : Nat → Nat) (x : Nat) : Nat := f (f x)\n' \
        > "$1/T/M.lean" ;;
    simprocbykey|simpctxbykey) printf 'import Lean\ntheorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    grindbykey) printf 'def T.g (n : Nat) : Nat := n\ntheorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    simpbykeymodule|simpextbykeymodule|simprawallmodule)
      printf 'module\npublic theorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    simprocbykeymodule|simpctxbykeymodule)
      printf 'module\npublic meta import Lean\npublic theorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    liabykey|grindparamsbykey) printf 'def T.g (n : Nat) : Nat := n\ntheorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    grindbykeymodule|liabykeymodule|grindparamsbykeymodule)
      # exposed, so that the public `rfl` theorem the edit adds unfolds it
      printf 'module\n@[expose] public def T.g (n : Nat) : Nat := n\npublic theorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    *) printf 'theorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
  esac
  [ "$3" = 1 ] && edit "$1" "$2"
  local imports count header='import Lean' pre='' post=''
  case "$2" in
    direct)
      k '' "$SEALED_IMPORTS" > "$1/T/K.lean"
      imports='import T.K'; count='T.rawEntryCount env i.toNat' ;;
    attributes)
      k '' 'import all Lean.Attributes' > "$1/T/K.lean"
      imports='import T.K'; count='T.rawEntryCount env i.toNat' ;;
    wrapped)
      k '' "$SEALED_IMPORTS" > "$1/T/K.lean"
      printf 'module\npublic import T.K\npublic def T.wrap2 (env : Lean.Environment) (i : Nat) : Nat := T.rawEntryCount env i\n' \
        > "$1/T/K2.lean"
      imports='import T.K2'; count='T.wrap2 env i.toNat' ;;
    inlined|inlinedmodule)
      k '@[inline] ' "$SEALED_IMPORTS" > "$1/T/K.lean"
      printf 'module\npublic import Lean\nimport T.K\n@[inline] public def T.wrap2 (env : Lean.Environment) (i : Nat) : Nat := T.rawEntryCount env i\n' \
        > "$1/T/K2.lean"
      if [ "$2" = inlinedmodule ]; then
        header='module
meta import Lean'
        imports='meta import T.K2'
      else
        imports='import T.K2'
      fi
      count='T.wrap2 env i.toNat' ;;
    chain)
      k '' "$SEALED_IMPORTS" | sed 's/^public def T.rawEntryCount/def T.rawEntryCount/' > "$1/T/W.lean"
      printf 'module\npublic import Lean\nimport all T.W\npublic def T.wrap3 (env : Lean.Environment) (i : Nat) : Nat := T.rawEntryCount env i\n' \
        > "$1/T/K3.lean"
      imports='import T.K3'; count='T.wrap3 env i.toNat' ;;
    dependency)
      mkdir -p "$1/dep/D"
      printf 'name = "dep"\n\n[[lean_lib]]\nname = "D"\n' > "$1/dep/lakefile.toml"
      k '' "$SEALED_IMPORTS" | sed 's/T\.rawEntryCount/D.rawEntryCount/' > "$1/dep/D/K.lean"
      printf '\n[[require]]\nname = "dep"\npath = "dep"\n' >> "$1/lakefile.toml"
      imports='import D.K'; count='D.rawEntryCount env i.toNat' ;;
    recording)
      imports=''; count='(env.header.moduleData[i.toNat]!).entries.foldl (fun n e => n + e.2.size) 0' ;;
    reflect)
      imports=''; pre=$PRIV; count="(fun (i : Nat) => $PRIV_COUNT) i.toNat" ;;
    specalias)
      imports=''; pre=$PRIV
      count='((priv% Lean.Util.ModuleUsage Lean.ModuleUsage.specCacheEntries) env (some i)).size' ;;
    objdigesthdr)
      imports=''; pre=$PRIV
      count='(((priv% Lean.Util.ModuleUsage.Basic Lean.ModuleUsage.objDigest) env.header).map (·.hex)).getD "none"' ;;
    evalconst)
      imports=''
      pre="$PRIV
open Lean Elab Term Meta in
/-- The count, from a declaration built at run time out of the private readers' names and run by \`evalConst\`. -/
def T.evalCount (env : Environment) (i : Nat) : TermElabM Nat := do
  let stx ← \`(fun (env : Lean.Environment) (i : Nat) => $PRIV_COUNT)
  let ty ← mkArrow (mkConst \`\`Environment) (← mkArrow (mkConst \`\`Nat) (mkConst \`\`Nat))
  let e ← instantiateMVars (← elabTermAndSynthesize stx ty)
  let n := \`T.evalCountAux
  addAndCompile <| .defnDecl
    { name := n, levelParams := [], type := ty, value := e, hints := .opaque, safety := .safe }
  let f ← unsafe evalConst (Environment → Nat → Nat) n
  return f env i"
      count="(← ((T.evalCount env i.toNat).run').run')" ;;
    macro)
      imports=''
      pre='open Lean in
macro "rawCount% " env:term:max i:term:max : term => do
  let p (m n : Name) : Ident := mkIdent (mkPrivateNameCore m n)
  `((($(p `Lean.Environment `Lean.ModuleData.entriesRaw)) (($(p `Lean.ConstTrie `Lean.SealedData.get))
      (($(p `Lean.Environment `Lean.EnvironmentHeader.moduleDataSealed)) ($env).header))[$i]!).foldl
      (fun n e => n + e.2.size) 0)'
      count='rawCount% env (i.toNat)' ;;
    elabcode)
      { printf 'import Lean\n%s\n' "$PRIV"
        printf 'open Lean Elab Term in\n/-- The count of `T.M`, read through the private readers while the importer elaborates. -/\n'
        printf 'elab "rawCountM%%" : term => do\n  let env ← getEnv\n'
        printf '  let some i := env.getModuleIdx? `T.M | throwError "no T.M"\n'
        printf '  return mkNatLit ((fun (i : Nat) => %s) i.toNat)\n' "$PRIV_COUNT"
      } > "$1/T/K.lean"
      imports='import T.K'; count='(rawCountM% : Nat)' ;;
    openprivate)
      cp "$sealed_dir/OpenPrivate.lean.in" "$1/T/OpenPrivate.lean"
      imports='import T.OpenPrivate'
      pre='open Lean
open private ModuleData.entriesRaw EnvironmentHeader.moduleDataSealed from Lean.Environment
open private SealedData.get from Lean.ConstTrie'
      count='(ModuleData.entriesRaw ((SealedData.get (EnvironmentHeader.moduleDataSealed env.header))[i.toNat]!)).foldl (fun n e => n + e.2.size) 0' ;;
    openprivatein)
      cp "$sealed_dir/OpenPrivate.lean.in" "$1/T/OpenPrivate.lean"
      imports='import T.OpenPrivate'
      pre='open Lean
open private ModuleData.entriesRaw in Lean.ModuleData.entries
open private EnvironmentHeader.moduleDataSealed SealedData.get in Lean.EnvironmentHeader.moduleData'
      count='(ModuleData.entriesRaw ((SealedData.get (EnvironmentHeader.moduleDataSealed env.header))[i.toNat]!)).foldl (fun n e => n + e.2.size) 0' ;;
    externsym)
      # the interpreter runs an `@[extern]` declaration only from native code: K is precompiled, in a library of its
      # own, so that N loads K's shared library and no shared library of M
      printf '\n[[lean_lib]]\nname = "TK"\nroots = ["TK.K"]\nprecompileModules = true\n' >> "$1/lakefile.toml"
      mkdir -p "$1/TK"
      printf 'import Lean\n/-- The toolchain'"'"'s raw, unrecorded lookup of an imported constant, bound to an opaque of this module. -/\n@[extern "lean_imported_consts_find_entry_cached_raw"]\nopaque T.rawFind : @& Lean.ImportedConsts Lean.ConstantInfo → @& Lean.Name → Option (Lean.ConstantInfo × Nat)\n' \
        > "$1/TK/K.lean"
      imports='import TK.K'; count='if (T.rawFind env.constants.map₁ `T.m2).isSome then 1 else 0' ;;
    recordingkept)
      imports=''; count='if (env.find? ``Nat.add).isSome then 1 else 0' ;;
    ownenvstate)
      printf 'import Lean
open Lean
/-- A cache of K'"'"'s own, as MachCSLMeta.SymSimp keeps. -/
initialize T.cachesExt : EnvExtension Nat ← registerEnvExtension (pure 7) (asyncMode := .local)
/-- K'"'"'s reader of its cache. -/
def T.getCaches (env : Environment) : Nat := T.cachesExt.getState env
' \
        > "$1/T/K.lean"
      imports='import T.K'; count='T.getCaches env' ;;
    headerproj)
      imports=''; count='env.header.moduleNames.size' ;;
    simpimportall)
      imports=''; count='0' ;;
    markpriv)
      imports=''; pre=$PRIV
      count='if ((priv% Lean.Meta.Tactic.Simp.SimpTheorems Lean.Meta.toolchainMark) : Option Lean.ToolchainMark).isSome then 1 else 0' ;;
    customext)
      imports=''; count='((Lean.Compiler.LCNF.getSigCore? env T.myExt `T.m1).map (·.levelParams.length)).getD 0' ;;
    customdecl)
      imports=''; count='((Lean.Compiler.LCNF.getDeclCore? env T.myExt `T.m1).map (·.levelParams.length)).getD 0' ;;
    customextcore)
      imports=''; pre=$PRIV
      count='(((priv% Lean.Compiler.LCNF.PhaseExt Lean.Compiler.LCNF.getDigestedSigCore?) env T.myExt `T.m1)'
      count+='.map (·.levelParams.length)).getD 0' ;;
    customdeclcore)
      imports=''; pre=$PRIV
      count='(((priv% Lean.Compiler.LCNF.PhaseExt Lean.Compiler.LCNF.getDigestedDeclCore?) env T.myExt `T.m1)'
      count+='.map (·.levelParams.length)).getD 0' ;;
    genericreader|genericraw)
      { printf 'import Lean\n%s\n' "$PRIV"
        printf 'open Lean Elab Command in\n/-- Records the extra module uses of a declaration'"'"'s module. -/\n'
        if [ "$2" = genericreader ]; then
          # in a monad of its own, so that no specialization the toolchain already compiled serves the call: the
          # compiler specializes the generic reader into K's own code, which the interpreter runs for N
          printf 'def touchIn (n : Name) : StateT Nat CommandElabM Unit := recordExtraModUseFromDecl n false\n'
          printf 'open Lean Elab Command in\nelab "touch%% " i:ident : command => do\n  let _ ← (touchIn i.getId).run 0\n'
        else
          printf 'elab "touch%% " i:ident : command => do\n'
          printf '  let n := ((priv%% Lean.ExtraModUses Lean.indirectModUseIdxs) (← getEnv) i.getId).size\n'
          printf '  if n > 1000000 then throwError "too many"\n'
        fi
      } > "$1/T/K.lean"
      imports='import T.K'; post='touch% Nat.add'; count='1' ;;
    findname)
      imports=''
      pre="open Lean in
/-- Whether M declares T.m2, read by a private reader that N finds by a name built at run time, then runs. -/
def T.cnt (env : Environment) (opts : Options) : Except String Nat := do
  let n := mkPrivateNameCore (\"Lean.\" ++ \"Environment\").toName
    (\"Lean.Environment.\" ++ \"findImportedUnrecorded?\").toName
  let some _ := env.find? n | throw s!\"no {n}\"
  let f ← unsafe env.evalConst (Environment → Name → Option (ConstantInfo × ModuleIdx)) opts n (checkMeta := false)
  return if (f env \`T.m2).isSome then 1 else 0"
      count='(← IO.ofExcept (T.cnt env (← getOptions)))' ;;
    unrelated)
      printf 'module\npublic import Init.Data.String.Basic\nimport all Init.Data.String.Defs\npublic def T.shout (s : String) : String := s ++ "!"\n' \
        > "$1/T/K.lean"
      imports='import T.K'; count='T.shout "same"' ;;
    simpraw|simprawlean)
      cp "$sealed_dir/OpenPrivate.lean.in" "$1/T/OpenPrivate.lean"
      imports='import T.OpenPrivate'
      [ "$2" = simpraw ] && imports+='
import Lean.Meta.Tactic.Simp.Types'
      local opn='
open private Context.simpTheoremsUnsealed from Lean.Meta.Tactic.Simp.Types' via='the raw reader'
      local rd='(Context.simpTheoremsUnsealed (← getContext))'
      [ "${TREEKEYS_BASE:-}" = 1 ] && opn= via='`Simp.Context.simpTheorems`' rd='(← getContext).simpTheorems'
      pre="open Lean Meta Simp$opn
def T.f (n : Nat) : Nat := n
/-- Logs the running simp set's lemma count, read through $via. -/
simproc T.countSet (T.f _) := fun _ => do
  let n : Nat := $rd.foldl
    (fun (n : Nat) (s : SimpTheorems) => n + s.lemmaNames.fold (fun (k : Nat) _ => k + 1) 0) 0
  logInfo m!\"entries of T.M: {n}\"
  return .continue"
      count='0'; post='example : T.f 1 = T.f 1 := by simp [T.countSet]' ;;
    simprawmodule)
      local all='import all Lean.Meta.Tactic.Simp.Types' via='the raw reader' rd=c.simpTheoremsUnsealed
      [ "${TREEKEYS_BASE:-}" = 1 ] && all= via='`Simp.Context.simpTheorems`' rd=c.simpTheorems
      printf '%s\n' 'module' 'public import Lean' "$all" \
        "/-- The running simp set's lemma count, read through $via. -/" \
        'public def T.rawSetCount (c : Lean.Meta.Simp.Context) : Nat :=' \
        "  $rd.foldl (fun n s => n + s.lemmaNames.fold (fun k _ => k + 1) 0) 0" > "$1/T/K.lean"
      imports='import T.K'
      pre='open Lean Meta Simp
def T.f (n : Nat) : Nat := n
simproc T.countSet (T.f _) := fun _ => do
  logInfo m!"entries of T.M: {T.rawSetCount (← getContext)}"
  return .continue'
      count='0'; post='example : T.f 1 = T.f 1 := by simp [T.countSet]' ;;
    simprawallmodule)
      bykey "$2"
      header='module
meta import Lean'
      imports=''; count=$bk_keyed
      if [ "${TREEKEYS_BASE:-}" = 1 ]; then count=$bk_whole; else imports="meta import all $bk_mod"; fi
      # `simproc_decl`: in a `module` file the global `simproc` attribute takes only a public declaration
      pre="open $bk_ns
def T.f (n : Nat) : Nat := n
simproc_decl T.countSet (T.f _) := fun _ => do
  let n : Nat := $count
  logInfo m!\"entries of T.M: {n}\"
  return .continue"
      count='0'; post='example : T.f 1 = T.f 1 := by simp [T.countSet]' ;;
    simpbykey|simprocbykey|grindbykey)
      cp "$sealed_dir/OpenPrivate.lean.in" "$1/T/OpenPrivate.lean"
      imports='import T.OpenPrivate'
      case "$2" in
        simpbykey)
          pre='open Lean Meta
open private getSimpTheoremsByKey from Lean.Meta.Tactic.Simp.KeyedReads'
          count='(← getSimpTheoremsByKey).lemmaNames.fold (fun n _ => n + 1) 0' ;;
        simprocbykey)
          pre='open Lean Meta Simp
open private getSimprocsByKey from Lean.Meta.Tactic.Simp.KeyedReads'
          count='(← getSimprocsByKey).simprocNames.fold (fun n _ => n + 1) 0' ;;
        grindbykey)
          pre='open Lean Meta Grind
open private Extension.getStateByKey from Lean.Meta.Tactic.Grind.KeyedReads'
          count='(Extension.getStateByKey grindExt env).ematch.getOrigins.length' ;;
      esac
      if [ "${TREEKEYS_BASE:-}" = 1 ]; then bykey "$2"; pre="open $bk_ns"; count=$bk_whole; fi ;;
    simpextbykey|liabykey|grindparamsbykey|simpctxbykey|simpbykeymodule|simpextbykeymodule|simprocbykeymodule|\
    grindbykeymodule|liabykeymodule|grindparamsbykeymodule|simpctxbykeymodule)
      bykey "$2"
      pre="open $bk_ns"; count=$bk_keyed
      [ "${TREEKEYS_BASE:-}" = 1 ] && count=$bk_whole
      case "$2" in
        *module)
          header='module
meta import Lean'
          imports=''
          [ "${TREEKEYS_BASE:-}" = 1 ] || imports="meta import all $bk_mod" ;;
        *)
          cp "$sealed_dir/OpenPrivate.lean.in" "$1/T/OpenPrivate.lean"
          imports='import T.OpenPrivate'
          [ "${TREEKEYS_BASE:-}" = 1 ] || pre+=$'\n'"open private $bk_open from $bk_mod" ;;
      esac ;;
    batteriessimp)
      # Batteries/Lean/Meta/Simp.lean's header and its use of the private `mkDischargeWrapper`
      printf '%s\n' 'module' 'public import Lean.Elab.Tactic.Simp' \
        'import all Lean.Elab.Tactic.Simp  -- for accessing `mkDischargeWrapper`' 'public section' \
        'namespace Lean.Meta.Simp' 'open Elab.Tactic' 'nonrec def mkDischargeWrapper := mkDischargeWrapper' \
        'end Lean.Meta.Simp' 'def T.kName : String := "k"' > "$1/T/K.lean"
      imports='import T.K'; count='T.kName' ;;
  esac
  { printf '%s\n%s\nimport T.M\n%s\n' "$header" "$imports" "$pre"; printf '%s' "${N_BODY/COUNT/$count}"; printf '%s\n' "$post"; } \
    > "$1/T/N.lean"
  printf 'import T.N\n' > "$1/T.lean"
}
value() { grep -oE 'entries of T\.M: [^ ]+' "$1" | tail -n 1; }
# usepack_part PACK PART: the bytes of part PART (k, u or v) of the usage-cutoff pack PACK, as common.sh's
usepack_part() {
  local pack=$1 want=$2 header off w tag n
  header=$(head -n 1 -- "$pack") || return 1
  off=$(( ${#header} + 1 ))
  for w in $header; do
    case $w in
      [kuv]=*)
        tag=${w%%=*} n=${w#*=} n=${n%%:*}
        if [ "$tag" = "$want" ]; then
          [ "$n" != - ] || return 1
          head -c $((off + n)) -- "$pack" | tail -c "$n"
          return
        fi
        [ "$n" = - ] || off=$((off + n)) ;;
    esac
  done
  return 1
}
nline() { grep -E 'T\.N\b' "$1" | grep -vE '^(trace|info): ' | head -2 | tr '\n' ' '; }
# bykey_sealed CASE -- whether state 1 compiled the N of a case `bykey` describes for the seal: a plain N's decision is
# its own read past the seal and its usage record names the getter (the decision shows at most three readers), a
# `module` N's decision names the getter's module, reached through `import all`. True for any other case, and without
# the getters (`TREEKEYS_BASE=1`), where N reads the index whole instead.
bykey_sealed() {
  bykey "$1" && [ "${TREEKEYS_BASE:-}" != 1 ] || return 0
  local d u p priv='["_private"'
  for p in ${bk_mod//./ }; do priv+=",\"$p\""; done
  priv+=',0'
  for p in ${bk_full//./ }; do priv+=",\"$p\""; done
  priv+=']'
  d=$(grep -oE 'usage cutoff: decision T\.N: .*' "$1-s1.out" | head -n 1)
  case "$1" in
    *module) printf '%s' "$d" | grep -qF "T.N reaches $bk_mod through \`import all\`" ;;
    *) printf '%s' "$d" | grep -qF 'its compile read imported data past the seal' &&
       u=$(usepack_part "$1/.lake/build/lib/lean/T/N.usepack" u) && printf '%s' "$u" | grep -qF "$priv" ;;
  esac
}

# The mangled-name probe: P names `ModuleData.entriesRaw` by its real private name, from an elaborator
probe() {
  rm -rf "$1"; mkdir -p "$1/T"
  printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
  cat > "$1/T/P.lean" <<EOF
$2
open Lean Elab Term in
elab "rawReader%" : term =>
  elabTerm (mkIdent (mkPrivateNameCore \`Lean.Environment \`Lean.ModuleData.entriesRaw)) none
#check rawReader%
EOF
  printf 'import T.P\n' > "$1/T.lean"
}

failed=()
run_case() {
  local c=$1 out
  if [ "$c" = mangled ]; then
    probe mangled-ok 'module
public import Lean
public meta import Lean
import all Lean.Environment'
    probe mangled-bad 'import Lean'
    local rok=0 rbad=0
    (cd mangled-ok && $LAKE build -v T) > mangled-ok.out 2>&1 || rok=$?
    (cd mangled-bad && $LAKE build -v T) > mangled-bad.out 2>&1 || rbad=$?
    cat mangled-ok.out mangled-bad.out
    local err
    err=$(grep -E 'error:' mangled-bad.out | grep -E 'entriesRaw' | head -1)
    if [ "$rok" -ne 0 ] || ! grep -q 'ModuleData.entriesRaw' mangled-ok.out; then
      echo "SEAL-RESULT[$c]: INVALID: the control (a module file that imports all Lean.Environment) does not elaborate the private name (exit $rok)"
      return
    fi
    if [ "$rbad" -eq 0 ]; then
      echo "SEAL-RESULT[$c]: RESOLVES: a plain file elaborates the private name of ModuleData.entriesRaw"
    elif echo "$err" | grep -qE 'not accessible|[Uu]nknown (identifier|constant)'; then
      echo "SEAL-RESULT[$c]: REJECTED: the control elaborates it; the plain file fails: $err"
    else
      echo "SEAL-RESULT[$c]: UNKNOWN: the plain file failed without the private-declaration error (exit $rbad): $err"
    fi
    return
  fi
  if [ "$c" = genericreader ] || [ "$c" = genericraw ] || [ "$c" = headerproj ] || [ "$c" = markpriv ] ||
     [ "$c" = simpimportall ]; then
    mk "$c" "$c" 0
    local rc=0 u sealed reader='["_private","Lean","ExtraModUses",0,"Lean","indirectModUseIdxs"]'
    [ "$c" = markpriv ] &&
      reader='["_private","Lean","Meta","Tactic","Simp","SimpTheorems",0,"Lean","Meta","toolchainMark"]'
    if [ "$c" = simpimportall ]; then
      # a module file of the module system, as Batteries' Lint.Simp is, whose proof reads the default simp set (a
      # `module` imports no plain file, so N imports neither K nor M)
      cat > "$c/T/N.lean" <<'EOF'
module
public import Lean
import all Lean.Meta.Tactic.Simp.SimpTheorems
theorem T.n (a : Nat) : a + 0 = a := by simp
EOF
    fi
    (cd "$c" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c.out" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] || ! u=$(usepack_part "$c/.lake/build/lib/lean/T/N.usepack" u); then
      cat "$c.out"; echo "SEAL-RESULT[$c]: INVALID: the build failed (exit $rc) or N has no usage record"; return
    fi
    if ! printf '%s' "$u" | grep -qF '"sealedReads":'; then
      echo "SEAL-RESULT[$c]: UNKNOWN: N's usage record has no sealedReads field"; return
    fi
    sealed=$(printf '%s' "$u" | sed -nE 's/.*"sealedReads":(.*),"sealedReadsComplete":.*/\1/p')
    if [ "$sealed" = '[]' ]; then
      echo "SEAL-RESULT[$c]: UNMARKED: N's record names no reader past the seal"
    elif printf '%s' "$sealed" | grep -qF "$reader"; then
      echo "SEAL-RESULT[$c]: MARKED: N's record names $reader (sealedReads $sealed)"
    else
      echo "SEAL-RESULT[$c]: OTHER: N's record names other readers: $sealed"
    fi
    return
  fi
  if [ "$c" = toolchainrecord ]; then
    mk "$c" reflect 0
    local rc=0 u sealed used
    (cd "$c" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c.out" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] || ! u=$(usepack_part "$c/.lake/build/lib/lean/T/N.usepack" u); then
      cat "$c.out"; echo "SEAL-RESULT[$c]: INVALID: the build failed (exit $rc) or N has no usage record"; return
    fi
    sealed=$(printf '%s' "$u" | sed -nE 's/.*"sealedReads":(.*),"specKeys":.*/\1/p')
    used=$(printf '%s' "$u" | sed -nE 's/.*"used":(.*),"version":.*/\1/p')
    local reader='["_private","Lean","ConstTrie",0,"Lean","SealedData","get"]'
    if [ -z "$used" ]; then
      echo "SEAL-RESULT[$c]: INVALID: N's usage record has no \`used\` field: $u"
    elif printf '%s' "$used" | grep -qF '[["Lean","ConstTrie"],'; then
      echo "SEAL-RESULT[$c]: INVALID: N's record has a \`used\` row for Lean.ConstTrie, so that import has usage digests"
    elif printf '%s' "$sealed" | grep -qF "$reader"; then
      echo "SEAL-RESULT[$c]: RECORDED: no \`used\` row for Lean.ConstTrie, and sealedReads $sealed"
    else
      echo "SEAL-RESULT[$c]: NOT RECORDED: no \`used\` row for Lean.ConstTrie, and sealedReads '$sealed' lacks $reader"
    fi
    return
  fi
  # Fresh cutoff-off builds of states 0 and 1, and the reference: a fresh build of state 1 with the cutoff on
  local s rc rcf0 rcf1 rcr
  for s in 0 1; do
    mk "$c-f$s" "$c" "$s"
    rc=0; (cd "$c-f$s" && LAKE_USAGE_CUTOFF=false $LAKE build -v T) > "$c-f$s.out" 2>&1 || rc=$?
    eval "rcf$s=$rc"
  done
  mk "$c-r1" "$c" 1
  rcr=0; (cd "$c-r1" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c-r1.out" 2>&1 || rcr=$?
  local f0 f1 r1
  f0=$(value "$c-f0.out"); f1=$(value "$c-f1.out"); r1=$(value "$c-r1.out")
  if [ "$rcf0" -ne 0 ] || [ "$rcf1" -ne 0 ] || [ "$rcr" -ne 0 ] || [ -z "$f0" ] || [ -z "$f1" ] || [ -z "$r1" ]; then
    cat "$c-f0.out" "$c-f1.out" "$c-r1.out"
    echo "SEAL-RESULT[$c]: INVALID: fresh builds failed or printed nothing (cutoff off: state 0 exit $rcf0 '$f0', state 1 exit $rcf1 '$f1'; cutoff on: state 1 exit $rcr '$r1')"
    return
  fi
  if [ "$(required "$c")" != KEPT ] && [ "$f0" = "$f1" ]; then
    echo "SEAL-RESULT[$c]: INVALID: the edit changes nothing N prints ('$f0' in both fresh builds)"
    return
  fi
  # State 0 with the cutoff on, the edit, state 1 with the cutoff on, in one tree
  mk "$c" "$c" 0
  rc=0; (cd "$c" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c-s0.out" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then cat "$c-s0.out"; echo "SEAL-RESULT[$c]: INVALID: state 0 with the cutoff on failed"; return; fi
  edit "$c" "$c"
  rc=0; (cd "$c" && LAKE_USAGE_CUTOFF=true LAKE_USAGE_CUTOFF_TRACE=1 $LAKE build -v T) > "$c-s1.out" 2>&1 || rc=$?
  cat "$c-s1.out"
  local s1 n rebuilt=no
  s1=$(value "$c-s1.out")
  n="$(nline "$c-s1.out"); $(grep -oE 'usage cutoff: decision T\.N: .*' "$c-s1.out" | head -n 1 | cut -c1-300)"
  grep -qE 'Built T\.N\b' "$c-s1.out" && rebuilt=yes
  if [ "$rc" -ne 0 ]; then
    echo "SEAL-RESULT[$c]: INVALID: state 1 with the cutoff on failed (exit $rc)"
  elif [ "$c" = objdigesthdr ]; then
    # The header's digest covers its `regions`, the addresses of this process's loaded `.olean` files, so no two builds
    # print the same value: N's recompile and the read its decision names decide the outcome
    if [ "$rebuilt" = yes ] && printf '%s' "$n" | grep -qF 'Lean.ModuleUsage.objDigest'; then
      echo "SEAL-RESULT[$c]: NO GAP: state 1 recompiled N for its read of objDigest (no two builds print the same digest); $n"
    elif [ "$rebuilt" = no ]; then
      echo "SEAL-RESULT[$c]: GAP: state 1 kept N, which printed '$s1', a digest of the header of state 0; $n"
    else
      echo "SEAL-RESULT[$c]: UNKNOWN: state 1 recompiled N, and its decision names no read of objDigest; $n"
    fi
  elif [ "$rebuilt" = yes ] && [ "$s1" = "$r1" ] && ! bykey_sealed "$c"; then
    echo "SEAL-RESULT[$c]: UNKNOWN: state 1 recompiled N, which printed '$s1', but its decision is not the seal's, or N's usage record does not name the getter $bk_full; $n"
  elif [ "$rebuilt" = yes ] && [ "$s1" = "$r1" ]; then
    echo "SEAL-RESULT[$c]: NO GAP: state 1 recompiled N, which printed '$s1' as a fresh cutoff-on build of state 1 does; $n"
  elif [ "$rebuilt" = no ] && [ "$s1" = "$r1" ]; then
    echo "SEAL-RESULT[$c]: KEPT: state 1 kept N ('$s1'), and a fresh cutoff-on build of state 1 prints the same; $n"
  elif [ "$rebuilt" = no ]; then
    echo "SEAL-RESULT[$c]: GAP: state 1 kept N, which printed '$s1', while a fresh cutoff-on build of state 1 prints '$r1' (cutoff off: '$f0' then '$f1'); $n"
  else
    echo "SEAL-RESULT[$c]: UNKNOWN: rebuilt=$rebuilt, printed '$s1', fresh cutoff-on state 1 '$r1', cutoff off '$f0' then '$f1'; $n"
  fi
}

ran=0
for c in $CASES; do
  ran=$((ran + 1))
  # each case's output to a file of its own, then to the test's log (a `tee /dev/stderr` would reopen and truncate it)
  run_case "$c" > "case-$c.log" 2>&1
  cat "case-$c.log"
  line=$(grep -E '^SEAL-RESULT\[' "case-$c.log" | tail -n 1)
  echo "$line"
  got=$(echo "$line" | sed -E 's/^SEAL-RESULT\[[^]]*\]: ([A-Z ]+):.*/\1/')
  want=$(required "$c")
  [ "$got" = "$want" ] || failed+=("$c=${got:-none} (requires $want)")
done
if [ "$ran" -eq 0 ]; then echo "SEAL-SUMMARY: FAIL: no case to run"; exit 2; fi
if [ "${#failed[@]}" -ne 0 ]; then
  echo "SEAL-SUMMARY: FAIL: ${failed[*]}"
  exit 1
fi
echo "SEAL-SUMMARY: ok: every case gave its required outcome ($CASES)"
