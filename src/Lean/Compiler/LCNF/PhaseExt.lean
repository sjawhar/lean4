/-
Copyright (c) 2022 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module

prelude
public import Lean.Compiler.LCNF.PassManager
public import Lean.Compiler.LCNF.PublicDeclsExt

public section

namespace Lean.Compiler.LCNF

-- The following extensions are per-phase as e.g. a declaration may be inlineable in the mono phase
-- because it directly unfolds to a `_redArg` call, but making its body in the base phase available
-- as well may lead to opportunistic inlining there, exposing references to declarations that we did
-- not export, leading to compilation errors. Ensuring those declarations are exported as well would
-- be possible, but would mean more information than intended is exported, potentially leading to
-- surprising rebuilds.

/--
Set of public declarations whose base bodies should be exported to other modules
-/
private builtin_initialize baseTransparentDeclsExt : EnvExtension (List Name × NameSet) ← mkOrderedDeclSetExt
/--
Set of public declarations whose mono bodies should be exported to other modules
-/
private builtin_initialize monoTransparentDeclsExt : EnvExtension (List Name × NameSet) ← mkOrderedDeclSetExt
/--
Set of public declarations whose impure bodies should be exported to other modules
-/
private builtin_initialize impureTransparentDeclsExt : EnvExtension (List Name × NameSet) ← mkOrderedDeclSetExt

private def getTransparencyExt : Phase → EnvExtension (List Name × NameSet)
  | .base => baseTransparentDeclsExt
  | .mono => monoTransparentDeclsExt
  | .impure => impureTransparentDeclsExt


def isDeclTransparent (env : Environment) (phase : Phase) (declName : Name) : Bool := Id.run do
  if !env.header.isModule then
    return true
  let (_, map) := getTransparencyExt phase |>.getState env
  map.contains declName

def setDeclTransparent (env : Environment) (phase : Phase) (declName : Name) : Environment :=
  if isDeclTransparent env phase declName then
    env
  else
    getTransparencyExt phase |>.modifyState env fun s =>
      (declName :: s.1, s.2.insert declName)

abbrev AbstractDeclExtState (pu : Purity) (β : Purity → Type) := PHashMap Name (β pu)

private def sortedEntries (s : AbstractDeclExtState pu β) (lt : β pu → β pu → Bool) : Array (β pu) :=
  let decls := s.foldl (init := #[]) fun ps _ v => ps.push v
  decls.qsort lt

private def replayFn (phase : Phase) : ReplayFn (AbstractDeclExtState phase.toPurity β) :=
  fun oldState newState _ otherState =>
    PersistentHashMap.foldlNewEntries (·.insert · ·) newState oldState otherState

private def statsFn (state : AbstractDeclExtState pu β) : Format :=
  let numEntries := state.foldl (init := 0) (fun count _ _ => count + 1)
  format "number of local entries: " ++ format numEntries

abbrev DeclExtState (pu : Purity) := AbstractDeclExtState pu Decl

private abbrev declLt (a b : Decl pu) :=
  Name.quickLt a.name b.name

private abbrev findDeclAtSorted? (decls : Array (Decl pu)) (declName : Name) : Option (Decl pu) :=
  let tmpDecl : Decl pu := default
  let tmpDecl := { tmpDecl with name := declName }
  decls.binSearch tmpDecl declLt

@[expose] def DeclExt (pu : Purity) :=
   PersistentEnvExtension (Decl pu) (Decl pu) (DeclExtState pu)

instance : Inhabited (DeclExt pu) :=
  inferInstanceAs (Inhabited (PersistentEnvExtension (Decl pu) (Decl pu) (DeclExtState pu)))

def mkDeclExt (phase : Phase) (name : Name := by exact decl_name%) :
    IO (DeclExt phase.toPurity) :=
  registerPersistentEnvExtension {
    name,
    mkInitial := pure {},
    addImportedFn := fun _ => pure {},
    addEntryFn := fun s decl => s.insert decl.name decl
    exportEntriesFnEx env s := Id.run do
      let all := sortedEntries s declLt
      let exported := all.filterMap fun decl => do
        guard <| isDeclPublic env decl.name
        if isDeclTransparent env phase decl.name then
          some decl
        else
          some { decl with value := .extern { entries := [.opaque] } }
      return { exported, server := exported, «private» := all }
    statsFn := statsFn,
    asyncMode := .sync,
    replay? := some (replayFn phase)
  }


builtin_initialize baseExt : DeclExt .pure ← mkDeclExt .base
builtin_initialize monoExt : DeclExt .pure ← mkDeclExt .mono
builtin_initialize impureExt : EnvExtension (DeclExtState .impure) ←
  registerEnvExtension (mkInitial := pure {}) (asyncMode := .sync) (replay? := some (replayFn .impure))


abbrev SigExtState (pu : Purity) := AbstractDeclExtState pu Signature

@[expose] def SigExt (pu : Purity) :=
   PersistentEnvExtension (Signature pu) (Signature pu) (SigExtState pu)

instance : Inhabited (SigExt pu) :=
  inferInstanceAs (Inhabited (PersistentEnvExtension (Signature pu) (Signature pu) (SigExtState pu)))

private abbrev sigLt (a b : Signature pu) :=
  Name.quickLt a.name b.name

private abbrev findSigAtSorted? (sigs : Array (Signature pu)) (declName : Name) : Option (Signature pu) :=
  let tmpSig : Signature pu := default
  let tmpSig := { tmpSig with name := declName }
  sigs.binSearch tmpSig sigLt

def mkSigDeclExt (phase : Phase) (name : Name := by exact decl_name%) :
    IO (SigExt phase.toPurity) :=
  registerPersistentEnvExtension {
    name,
    mkInitial := pure {},
    addImportedFn := fun _ => pure {},
    addEntryFn := fun s sig => s.insert sig.name sig
    exportEntriesFnEx env s := Id.run do
      let all := sortedEntries s sigLt
      let exported := all.filterMap fun sig => do
        guard <| isDeclPublic env sig.name
        some sig
      return { exported, server := exported, «private» := all }
    statsFn := statsFn,
    asyncMode := .sync,
    replay? := some (replayFn phase)
  }

builtin_initialize impureSigExt : SigExt .impure ← mkSigDeclExt .impure

def getDeclCore? (env : Environment) (ext : DeclExt pu) (declName : Name) : Option (Decl pu) :=
  findExtEntry? env ext declName findDeclAtSorted? (·.find?)

def getSigCore? (env : Environment) (ext : SigExt pu) (declName : Name) : Option (Signature pu) :=
  findExtEntry? env ext declName findSigAtSorted? (·.find?)

def getBaseDecl? (declName : Name) : CoreM (Option (Decl .pure)) := do
  return getDeclCore? (← getEnv) baseExt declName

def getMonoDecl? (declName : Name) : CoreM (Option (Decl .pure)) := do
  return getDeclCore? (← getEnv) monoExt declName

def getLocalImpureDecl? (declName : Name) : CoreM (Option (Decl .impure)) := do
  return impureExt.getState (← getEnv) |>.find? declName

def getLocalImpureDecls : CoreM (Array Name) := do
  return impureExt.getState (← getEnv) |>.toArray |>.map (·.fst)

/--
Impure signatures of other modules' declarations that `leanir` emits calls to without finding them in its
imports' `.ir.sig`: code generated during elaboration against the `.ir` of a module whose code
`leanir` generated, which a `meta import` loads with the module's private compiler data, may call that
module's non-public declarations. `leanir` fills it from `elabCodegenExt`.
-/
builtin_initialize extraImpureSigsExt : EnvExtension (NameMap (Signature .impure)) ←
  registerEnvExtension (pure {}) (asyncMode := .sync)

def getImpureSignature? (declName : Name) : CoreM (Option (Signature .impure)) := do
  let env ← getEnv
  return getSigCore? env impureSigExt declName <|> (extraImpureSigsExt.getState env).find? declName

def saveBaseDeclCore (env : Environment) (decl : Decl .pure) : Environment :=
  baseExt.addEntry env decl

def saveMonoDeclCore (env : Environment) (decl : Decl .pure) : Environment :=
  monoExt.addEntry env decl

def saveImpureDeclCore (env : Environment) (decl : Decl .impure) : Environment :=
  let env := impureExt.modifyState env (fun s => s.insert decl.name decl)
  impureSigExt.addEntry env decl.toSignature

def Decl.saveBase (decl : Decl .pure) : CoreM Unit :=
  modifyEnv (saveBaseDeclCore · decl)

def Decl.saveMono (decl : Decl .pure) : CoreM Unit :=
  modifyEnv (saveMonoDeclCore · decl)

def Decl.saveImpure (decl : Decl .impure) : CoreM Unit :=
  modifyEnv (saveImpureDeclCore · decl)

def Decl.save (decl : Decl pu) : CompilerM Unit := do
  match (← getPhase) with
  | .base => Phase.withPurityCheck .base pu fun h =>
      (h.symm ▸ decl).saveBase
  | .mono => Phase.withPurityCheck .mono pu fun h =>
      (h.symm ▸ decl).saveMono
  | .impure => Phase.withPurityCheck .impure pu fun h =>
      (h.symm ▸ decl).saveImpure

def getDeclAt? (declName : Name) (phase : Phase) : CoreM (Option (Decl phase.toPurity)) :=
  match phase with
  | .base => getBaseDecl? declName
  | .mono => getMonoDecl? declName
  | .impure => throwError "Internal compiler error: getDecl? on impure is unsupported for now"

@[inline]
def getDecl? (declName : Name) : CompilerM (Option ((pu : Purity) × Decl pu)) := do
  let some decl ← getDeclAt? declName (← getPhase) | return none
  return some ⟨_, decl⟩

def getLocalDeclAt? (declName : Name) (phase : Phase) : CompilerM (Option (Decl phase.toPurity)) :=
  match phase with
  | .base => return baseExt.getState (← getEnv) |>.find? declName
  | .mono => return monoExt.getState (← getEnv) |>.find? declName
  | .impure => return impureExt.getState (← getEnv) |>.find? declName

@[inline]
def getLocalDecl? (declName : Name) : CompilerM (Option ((pu : Purity) × Decl pu)) := do
  let some decl ← getLocalDeclAt? declName (← getPhase) | return none
  return some ⟨_, decl⟩

builtin_initialize declOrderExt : EnvExtension (List Name × NameSet) ← mkOrderedDeclSetExt

def recordFinalImpureDecl (env : Environment) (name : Name) : Environment :=
  declOrderExt.modifyState env fun s =>
    (name :: s.1, s.2.insert name)

/--
The positions of the compiles of a module that postpones its code generation, in declaration order:
`leanir` emits the module's code in this order, as a module that does not postpone it compiles each
declaration at its declaration. A deferred declaration of a split module reserves its position at its
declaration, for the compile of what the private file supplies.
-/
structure DeclSlots where
  /-- The position the next compile takes. -/
  next : Nat := 0
  /-- The positions that deferred declarations reserved. -/
  reserved : NameMap Nat := {}
  /-- The position of the compile that produced each impure declaration, newest first. -/
  log : List (Name × Nat) := []
  /-- `log` as a map. -/
  slotOf : NameMap Nat := {}
  deriving Inhabited

builtin_initialize declSlotsExt : EnvExtension DeclSlots ←
  registerEnvExtension (pure {}) (asyncMode := .sync)
    (replay? := some fun oldState newState _ s =>
      let s := { s with next := max s.next newState.next }
      let s := newState.reserved.foldl (init := s) fun s n k =>
        if s.reserved.contains n then s else { s with reserved := s.reserved.insert n k }
      (takeNewEntriesRev newState.log oldState.log).foldl (init := s) fun s (n, k) =>
        if s.slotOf.contains n then s else { s with log := (n, k) :: s.log, slotOf := s.slotOf.insert n k })

/-- Reserves the next position for the compile of the deferred declaration `declName`. -/
def reserveDeclSlot (env : Environment) (declName : Name) : Environment :=
  declSlotsExt.modifyState env fun s =>
    { s with next := s.next + 1, reserved := s.reserved.insert declName s.next }

/-- Takes the position of a compile of `declNames`: the one a deferred declaration among them reserved,
else the next one. -/
def takeDeclSlot (env : Environment) (declNames : Array Name) : Nat × Environment :=
  let s := declSlotsExt.getState env
  match declNames.findSome? s.reserved.find? with
  | some k => (k, env)
  | none => (s.next, declSlotsExt.modifyState env fun s => { s with next := s.next + 1 })

/-- Gives `slot` to the impure declarations recorded since `declOrderExt` held `before` that have no
position yet: those that the compile at `slot` produced, after the compiles it ran inside it took
theirs. -/
def assignDeclSlot (env : Environment) (before : List Name) (slot : Nat) : Environment :=
  let names := takeNewEntriesRev (declOrderExt.getState env).1 before
  declSlotsExt.modifyState env fun s => names.foldl (init := s) fun s n =>
    if s.slotOf.contains n then s else { s with log := (n, slot) :: s.log, slotOf := s.slotOf.insert n slot }

/-- The impure declarations recorded so far, newest first (for `assignDeclSlot`). -/
def getDeclOrder (env : Environment) : List Name :=
  (declOrderExt.getState env).1

def getDeclSlot? (env : Environment) (declName : Name) : Option Nat :=
  (declSlotsExt.getState env).slotOf.find? declName

def getImpureDeclIndices (env : Environment) (targets : Array Name) : Std.HashMap Name Nat := Id.run do
  let (names, set) := declOrderExt.getState env
  let mut map := Std.HashMap.emptyWithCapacity set.size
  let targetSet := Std.HashSet.ofArray targets
  let mut i := set.size
  for name in names do
    if targetSet.contains name then
      map := map.insert name i
    assert! i != 0
    i := i - 1
  assert! map.size == targets.size
  return map

end Lean.Compiler.LCNF
