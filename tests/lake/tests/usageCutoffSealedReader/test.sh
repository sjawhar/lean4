#!/usr/bin/env bash
# LINUX-2693: does the usage cutoff keep a module N that reads an import M's data past the seal, through a workspace
# `module` K whose `import all` reaches the unrecorded readers (`EnvironmentHeader.moduleDataSealed`, `SealedData.get`,
# `ModuleData.entriesRaw`) and wraps them in a public function? N prints the count of M's extension entries at
# elaboration; the edit gives M a `@[simp]` theorem, which adds entries.
#
# Cases (CASES, default all), each with the outcome it requires:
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
#   openprivate    NO GAP  a plain N with no `import all` and no K, that reads M's entries through Batteries'
#                          `open private ... from <module>` (copied in OpenPrivate.lean.in)
#   openprivatein  NO GAP  the same through `open private ... in <declaration>`, which finds the private names in a
#                          declaration's value and reads no module's whole name table
#   externsym      NO GAP  K binds `@[extern "lean_imported_consts_find_entry_cached_raw"]`, the toolchain's raw C
#                          lookup of an imported constant, to an opaque of its own; N prints whether M declares T.m2
#                          (K is precompiled, in library TK, so that the interpreter can call it)
#   recordingkept  KEPT    control: N reads an unrelated constant through the recording `Environment.find?`, which
#                          the edit does not change, so the cutoff keeps it
#   mangled        RESOLVES  the real private name of `ModuleData.entriesRaw` (`mkPrivateNameCore`) elaborates in a
#                          `module` file that `import all`s Lean.Environment (the control), and in a plain file too
#                          (shown with the inaccessible mark): name privacy is no seal, which is why the usage record
#                          names the private readers a compile reaches
#   mutstate       NO GAP  N passes M's class table to the private `PersistentEnvExtension.modifyStateRaw`, whose callback
#                          copies whether M declares T.C2 under a name of N's own, then reads that name with the public
#                          `getOutParamPositions?`, which records only N's name
#   policyctl      NO GAP  control: N reads M's class table with the public `getState`, which records the state read
#   policyclear    NO GAP  the same after N sets the class table's recording policy to 0 with the private
#                          `registerUsageExtensionNative` (`lean_usage_register_extension`)
#   digestctl      NO GAP  control: N reads T.m1's docstring (`findDocString?`), which records the declaration's entry
#   digestreg      NO GAP  the same after N registers the docstring table as digested with the private
#                          `registerDigestedTables` (`lean_usage_register_digested`), so a read records T.m1 alone
#   recoff         NAMED   N switches usage recording off (`usageRecordingRef`) around an `#eval` whose interpreter run
#                          resolves T.f, and on again: its record, against a control build without the switch, loses
#                          T.f from `used`; `sealedReads` must name the switch
#   usedclear      NAMED   N clears the interpreter's recorded names (`usedByChecksRef`) after the same `#eval`
#   customext      NO GAP  K registers a compiler signature table of its own (`mkSigDeclExt`); M writes T.m1's entry in
#                          it; N reads it with the public `getSigCore?`, which records T.m1 alone for a fixed table
#   customdecl     NO GAP  the same with a declaration table (`mkDeclExt`) read with the public `getDeclCore?`
#   findname       NO GAP  N builds the name of the private reader `Environment.findImportedUnrecorded?` from strings at
#                          run time, finds it (`Environment.find?`) and runs it with `evalConst`; N prints whether M
#                          declares T.m2
#   redargsym      NO GAP  K binds `@[extern]` (over `NonScalar`, so that no sealed type is named) to the exported
#                          reduced-arity helper of the private reader
#                          `ImportedConsts.findRaw?` (`..._findRaw_x3f___redArg`); N prints whether M declares T.m2
#   redargname     NO GAP  N runs that helper by its IR name with `evalConst` (`checkMeta := false`)
# A case prints `SEAL-RESULT[CASE]: <outcome>: ...`. Outcomes: GAP (state 1 with the cutoff on keeps N, which prints
# another count than the reference, a fresh cutoff-on build of state 1), NO GAP (state 1 recompiles N and prints the
# reference), KEPT (N kept, and the reference prints the same), INVALID (a fresh cutoff-off build fails, prints
# nothing, or prints the same count for states 0 and 1 where it should differ; or a cutoff-on build fails), UNKNOWN
# (anything else); NAMED (N's `sealedReads` names the entry point the case calls) or UNNAMED. The test fails unless
# every case gives the outcome it requires, and when it ran no case.
: "${CASES=direct attributes wrapped inlined inlinedmodule chain dependency recording unrelated reflect evalconst macro elabcode toolchainrecord openprivate openprivatein externsym recordingkept mangled mutstate policyctl policyclear digestctl digestreg recoff usedclear customext customdecl findname redargsym redargname genericreader genericraw}"
unset LAKE_USAGE_CUTOFF LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
rm -rf work && mkdir work && cd work

required() {
  case "$1" in
    unrelated|recordingkept) echo KEPT ;;
    mangled) echo RESOLVES ;;
    toolchainrecord) echo RECORDED ;;
    genericreader) echo UNMARKED ;;
    genericraw) echo MARKED ;;
    recoff|usedclear) echo NAMED ;;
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

# edit DIR CASE -- state 1 of M: the extra `@[simp]` theorem T.m2, or the case's own change
edit() {
  case "$2" in
    inlinedmodule) printf '@[simp] public theorem T.m2 : True := trivial\n' >> "$1/T/M.lean" ;;
    mutstate|policyctl|policyclear) printf 'class T.C2 (α : Type) where x : α\n' >> "$1/T/M.lean" ;;
    digestctl|digestreg) printf '/-- The docstring that state 1 adds. -/\ntheorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    recoff|usedclear|recoffctl|usedclearctl) printf 'def T.f : Nat := 6\n@[noinline] def T.g : Nat := T.f + 1\n' > "$1/T/M.lean" ;;
    customext)
      printf 'run_cmd Lean.modifyEnv fun env => Lean.PersistentEnvExtension.addEntry (T.myExt : Lean.PersistentEnvExtension _ _ _) env { (default : Lean.Compiler.LCNF.Signature .impure) with name := `T.m1, levelParams := [`u] }\n' \
        >> "$1/T/M.lean" ;;
    customdecl)
      printf 'run_cmd Lean.modifyEnv fun env => Lean.PersistentEnvExtension.addEntry (T.myExt : Lean.PersistentEnvExtension _ _ _) env { (default : Lean.Compiler.LCNF.Decl .pure) with name := `T.m1, levelParams := [`u] }\n' \
        >> "$1/T/M.lean" ;;
    *) printf '@[simp] theorem T.m2 : True := trivial\n' >> "$1/T/M.lean" ;;
  esac
}

# mk DIR CASE STATE -- the package of CASE at STATE (1: M has the extra `@[simp]` theorem)
mk() {
  rm -rf "$1"; mkdir -p "$1/T"
  printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
  case "$2" in
    inlinedmodule) printf 'module\npublic theorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    recoff|usedclear|recoffctl|usedclearctl) printf 'def T.f : Nat := 5\n@[noinline] def T.g : Nat := T.f + 1\n' > "$1/T/M.lean" ;;
    customext)
      printf 'import Lean\ninitialize T.myExt : Lean.Compiler.LCNF.SigExt .impure ← Lean.Compiler.LCNF.mkSigDeclExt .impure `T.myExt\n' \
        > "$1/T/K.lean"
      printf 'import T.K\ntheorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
    customdecl)
      printf 'import Lean\ninitialize T.myExt : Lean.Compiler.LCNF.DeclExt .pure ← Lean.Compiler.LCNF.mkDeclExt .base `T.myExt\n' \
        > "$1/T/K.lean"
      printf 'import T.K\ntheorem T.m1 : True := trivial\n' > "$1/T/M.lean" ;;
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
      cp ../OpenPrivate.lean.in "$1/T/OpenPrivate.lean"
      imports='import T.OpenPrivate'
      pre='open Lean
open private ModuleData.entriesRaw EnvironmentHeader.moduleDataSealed from Lean.Environment
open private SealedData.get from Lean.ConstTrie'
      count='(ModuleData.entriesRaw ((SealedData.get (EnvironmentHeader.moduleDataSealed env.header))[i.toNat]!)).foldl (fun n e => n + e.2.size) 0' ;;
    openprivatein)
      cp ../OpenPrivate.lean.in "$1/T/OpenPrivate.lean"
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
    mutstate)
      imports=''
      pre="$PRIV
open Lean in
/-- Copies whether the class table holds T.C2 under N's own name T.N.marker. -/
def T.mark (s : ClassState) : ClassState :=
  { s with outParamMap := s.outParamMap.insert \`T.N.marker (if s.outParamMap.contains \`T.C2 then #[1] else #[0]) }
open Lean Elab Term in
/-- The private \`PersistentEnvExtension.modifyStateRaw\` applied to the class table, \`env\` and the callback \`f\`. -/
elab \"rawmod% \" env:term:max f:term:max : term => do
  let n := mkIdent (mkPrivateNameCore \`Lean.Environment \`Lean.PersistentEnvExtension.modifyStateRaw)
  elabTerm (← \`(\$n classExtension \$env \$f (log := .unlogged))) none
open Lean in
/-- Whether M declares T.C2, copied by the raw mutator's callback under N's own name T.N.marker. -/
def T.cnt (env : Environment) : Nat :=
  let env' : Environment := rawmod% env (fun p => (p.1, T.mark p.2))
  ((getOutParamPositions? env' \`T.N.marker).getD #[]).getD 0 0"
      count='T.cnt env' ;;
    policyctl)
      imports=''; count='if (classExtension.getState env).outParamMap.contains `T.C2 then 1 else 0' ;;
    policyclear)
      imports=''
      pre="$PRIV
open Lean in
/-- Sets the class table's recording policy to 0. -/
def T.clear : BaseIO Unit :=
  (priv% Lean.Environment Lean.registerUsageExtensionNative) classExtension.toEnvExtension.idx classExtension.name 0
open Lean in
/-- Whether M declares T.C2, read with the class table's policy cleared. -/
def T.cnt (env : Environment) : IO Nat := do
  T.clear
  return if (classExtension.getState env).outParamMap.contains \`T.C2 then 1 else 0"
      count='(← T.cnt env)' ;;
    digestctl)
      imports=''; count='if (← findDocString? env `T.m1).isSome then 1 else 0' ;;
    digestreg)
      imports=''
      pre="$PRIV
open Lean in
/-- Registers the docstring table as one whose entries the declaration's digest covers. -/
def T.reg : BaseIO Unit :=
  (priv% Lean.Util.ModuleUsage Lean.ModuleUsage.registerDigestedTables) #[\`Lean.docStringExt]
open Lean in
/-- Whether T.m1 has a docstring, read with the docstring table registered as digested. -/
def T.cnt (env : Environment) : IO Nat := do
  T.reg
  return if (← findDocString? env \`T.m1).isSome then 1 else 0"
      count='(← T.cnt env)' ;;
    recoff)
      imports=''
      pre="$PRIV
open Lean in
/-- Switches usage recording off, reads T.g (whose run resolves T.f), and switches it on again. -/
def T.cnt : IO Nat := do
  let r := priv% Lean.Util.UsedByChecks Lean.usageRecordingRef
  r.set false
  let v := T.g
  r.set true
  return v"
      count='(← T.cnt)' ;;
    usedclear)
      imports=''; count='T.g'
      post="open Lean in
#eval ((priv% Lean.Util.UsedByChecks Lean.usedByChecksRef).set {} : BaseIO Unit)"
      pre=$PRIV ;;
    recoffctl|usedclearctl)
      imports=''; count='T.g' ;;
    customext)
      imports=''; count='((Lean.Compiler.LCNF.getSigCore? env T.myExt `T.m1).map (·.levelParams.length)).getD 0' ;;
    customdecl)
      imports=''; count='((Lean.Compiler.LCNF.getDeclCore? env T.myExt `T.m1).map (·.levelParams.length)).getD 0' ;;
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
    redargsym)
      # the interpreter runs an `@[extern]` declaration only from native code: K is precompiled, as for externsym
      printf '\n[[lean_lib]]\nname = "TK"\nroots = ["TK.K"]\nprecompileModules = true\n' >> "$1/lakefile.toml"
      mkdir -p "$1/TK"
      printf 'import Lean\n/-- The reduced-arity helper of the private reader `ImportedConsts.findRaw?`, bound to an opaque of this module. -/\n@[extern "l___private_Lean_ConstTrie_0__Lean_ImportedConsts_findRaw_x3f___redArg"]\nopaque T.rawFind2 : NonScalar → Lean.Name → Option Lean.ConstantInfo\n' \
        > "$1/TK/K.lean"
      imports='import TK.K'
      count='if (T.rawFind2 (unsafe unsafeCast env.constants : NonScalar × NonScalar).1 `T.m2).isSome then 1 else 0' ;;
    redargname)
      imports=''
      pre="open Lean in
/-- Whether M declares T.m2, read by the IR helper \`ImportedConsts.findRaw?._redArg\`, run by its name. -/
def T.cnt (env : Environment) (opts : Options) : Except String Nat := do
  let f ← unsafe env.evalConst (NonScalar → Name → Option ConstantInfo) opts
    (mkPrivateNameCore \`Lean.ConstTrie \`Lean.ImportedConsts.findRaw?._redArg) (checkMeta := false)
  -- the imported-constants view, taken out of the constant map without naming its type: a value of a structure type
  -- whose constructor is a member of S would put that constructor in N's record
  let m : NonScalar := (unsafe unsafeCast env.constants : NonScalar × NonScalar).1
  return if (f m \`T.m2).isSome then 1 else 0"
      count='(← IO.ofExcept (T.cnt env (← getOptions)))' ;;
    unrelated)
      printf 'module\npublic import Init.Data.String.Basic\nimport all Init.Data.String.Defs\npublic def T.shout (s : String) : String := s ++ "!"\n' \
        > "$1/T/K.lean"
      imports='import T.K'; count='T.shout "same"' ;;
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
  if [ "$c" = genericreader ] || [ "$c" = genericraw ]; then
    mk "$c" "$c" 0
    local rc=0 u sealed reader='["_private","Lean","ExtraModUses",0,"Lean","indirectModUseIdxs"]'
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
  if [ "$c" = recoff ] || [ "$c" = usedclear ]; then
    # state 0 with the cutoff on, with the entry point and without it (the control), and the names N's `used` loses
    local rc=0 rcc=0 u uc point
    case "$c" in
      recoff) point='["_private","Lean","Util","UsedByChecks",0,"Lean","usageRecordingRef"]' ;;
      usedclear) point='["_private","Lean","Util","UsedByChecks",0,"Lean","usedByChecksRef"]' ;;
    esac
    mk "$c" "$c" 0; mk "$c-ctl" "${c}ctl" 0
    (cd "$c" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c.out" 2>&1 || rc=$?
    (cd "$c-ctl" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c-ctl.out" 2>&1 || rcc=$?
    if [ "$rc" -ne 0 ] || [ "$rcc" -ne 0 ] || ! u=$(usepack_part "$c/.lake/build/lib/lean/T/N.usepack" u) ||
        ! uc=$(usepack_part "$c-ctl/.lake/build/lib/lean/T/N.usepack" u); then
      cat "$c.out" "$c-ctl.out"
      echo "SEAL-RESULT[$c]: INVALID: a build failed (exit $rc, control $rcc) or N has no usage record"; return
    fi
    local sealed lost
    sealed=$(printf '%s' "$u" | sed -nE 's/.*"sealedReads":(.*),"sealedReadsComplete":.*/\1/p')
    lost=$(diff <(printf '%s' "$uc" | sed -nE 's/.*"used":(.*),"version":.*/\1/p' | grep -oE '\["T","[A-Za-z0-9]+"\]' | sort -u) \
      <(printf '%s' "$u" | sed -nE 's/.*"used":(.*),"version":.*/\1/p' | grep -oE '\["T","[A-Za-z0-9]+"\]' | sort -u) |
      sed -nE 's/^< //p' | tr '\n' ' ')
    if printf '%s' "$sealed" | grep -qF "$point"; then
      echo "SEAL-RESULT[$c]: NAMED: sealedReads names $point; names its record loses against the control: [$lost]"
    else
      echo "SEAL-RESULT[$c]: UNNAMED: sealedReads '$sealed' lacks $point; names its record loses against the control: [$lost]"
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
