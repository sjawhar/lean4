/-
Copyright (c) 2025 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sebastian Ullrich
-/
module

prelude
public import Lean.CoreM
public import Lean.Compiler.MetaAttr  -- TODO: public because of specializations
import Init.Data.Range.Polymorphic.Stream
public import Lean.Util.UsedByChecks  -- public: `recordExtraModUse*` are specialized at their callers
import all Lean.Environment  -- for the raw state reader of `indirectModUseIdxs` below

/-!
Infrastructure for recording extra import dependencies not implied by the environment constants for
the benefit of `shake`.
-/

namespace Lean

public structure IndirectModUse where
  kind : String
  declName : Name
deriving BEq

public builtin_initialize indirectModUseExt : SimplePersistentEnvExtension IndirectModUse (Std.HashMap Name (Array ModuleIdx)) ←
  registerSimplePersistentEnvExtension {
    addEntryFn s _ := s
    addImportedFn es := Id.run do
      let mut s := {}
      for es in es, modIdx in 0...* do
        for e in es do
          s := s.alter e.declName (·.getD #[] |>.push modIdx)
      return s
    asyncMode := .sync
  }

public def getIndirectModUses (env : Environment) (modIdx : ModuleIdx) : Array IndirectModUse :=
  indirectModUseExt.getModuleEntries env modIdx

/-- The imported modules that gave `declName` a non-local attribute (`recordIndirectModUse`), read unrecorded: the
extra module use `recordExtraModUseFromDecl` records for each is the read's only effect. Not inlined, so that
`recordExtraModUseFromDecl`, which its callers specialize, reaches no private declaration of another module. -/
@[noinline] def indirectModUseIdxs (env : Environment) (declName : Name) : Array ModuleIdx :=
  (PersistentEnvExtension.getStateRaw (asyncMode := .local) indirectModUseExt env).2[declName]?.getD #[]

variable [Monad m] [MonadEnv m] [MonadTrace m] [MonadOptions m] [MonadRef m] [AddMessageContext m]

/--
Lets `shake` know that references to `declName` may also require importing the current module due to
some additional metaprogramming dependency expressed by `kind`. Currently this is always the name of
an attribute applied to `declName`, which is not from the current module, in the current module.
`kind` is not currently used to further filter what references to `declName` require importing the
current module but may in the future.
-/
public def recordIndirectModUse (kind : String) (declName : Name) : m Unit := do
  -- We can assume this is called from the main thread only and that the list of entries is short
  if !(indirectModUseExt.getEntries (asyncMode := .mainOnly) (← getEnv) |>.contains { kind, declName }) then
    trace[extraModUses] "recording indirect mod use of `{declName}` ({kind})"
    modifyEnv (indirectModUseExt.addEntry · { kind, declName })

/-- Additional import dependency for elaboration. -/
public structure ExtraModUse where
  /-- Dependency's module name. -/
  module : Name
  /-- Whether dependency must be imported as `public`. -/
  isExported : Bool
  /-- Whether dependency must be imported as `meta`. -/
  isMeta : Bool
deriving BEq, Hashable, Repr

builtin_initialize extraModUses : SimplePersistentEnvExtension ExtraModUse (PHashSet ExtraModUse) ←
  registerSimplePersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false }) {
    addEntryFn m k := m.insert k
    addImportedFn _ := {}
    exportEntriesFnEx? := some fun _ _ entries =>
      { exported := #[], server := #[], «private» := entries.toArray }
    asyncMode := .sync
    replay? := some <| SimplePersistentEnvExtension.replayOfFilter (!·.contains ·) (·.insert ·)
  }

/-- Returns additional recorded import dependencies of the given module. -/
public def getExtraModUses (env : Environment) (modIdx : ModuleIdx) : Array ExtraModUse :=
  extraModUses.getModuleEntries env modIdx

/-- Returns the additional import dependencies recorded so far for the current module. -/
public def getLocalExtraModUses (env : Environment) : Array ExtraModUse :=
  (extraModUses.getEntries env).toArray

/-- Copies additional recorded import dependencies from one environment to another. -/
public def copyExtraModUses (src dest : Environment) : Environment := Id.run do
  let mut env := dest
  for entry in extraModUses.getEntries (asyncMode := .local) src do
    if !(extraModUses.getState (asyncMode := .local) env).contains entry then
      env := extraModUses.addEntry env entry
  env

/-- Every extra module use recorded in this process while usage recording is on, including those of commands
whose environment is then discarded (`example`, `#check`, `#eval`, `#synth`, `#reduce`), which
`getLocalExtraModUses` loses. Private: it only grows, through `recordExtraModUseCore`. -/
builtin_initialize extraModUsesByChecksRef : IO.Ref (Std.HashSet ExtraModUse) ← IO.mkRef {}

/-- The extra module uses `extraModUsesByChecksRef` holds. -/
public def extraModUsesByChecks : BaseIO (Std.HashSet ExtraModUse) :=
  extraModUsesByChecksRef.get

/-- The extra module uses of a declaration's data alone (`recordExtraModUseOfDeclData`) recorded in this process while
usage recording is on, as `(module, declaration)`: the usage data keys such a module on those declarations' digests
(`ModuleUsage.writeUsage`, `extraDecls`) unless it was also used otherwise (`extraWholeModUsesRef`). Private: it only
grows, through `recordExtraModUseCore`. -/
builtin_initialize extraDeclUsesRef : IO.Ref (Std.HashSet (Name × Name)) ← IO.mkRef {}

/-- The modules recorded in this process, while usage recording is on, as extra uses other than of a declaration's
data: by name (`recordExtraModUse`), for a declaration whose code may run (`recordExtraModUseFromDecl`), or as a module
that gave a used declaration a non-local attribute. Private: it only grows, through `recordExtraModUseCore`. -/
builtin_initialize extraWholeModUsesRef : IO.Ref (Std.HashSet Name) ← IO.mkRef {}

/-- Whether this process recorded an extra module use while usage recording was off. Such a use is in no
classification above, so the usage data then keys every extra module whole (`ModuleUsage.writeUsage`). A flag rather
than a set: setting it allocates nothing, so a process that never records usage elaborates with the allocations, and
the heartbeats, of one without this classification. Private: it is only ever set to `true`, by
`recordExtraModUseCore`. -/
builtin_initialize extraUseWhileOffRef : IO.Ref Bool ← IO.mkRef false

/-- The uses `extraDeclUsesRef` holds. -/
public def extraDeclUses : BaseIO (Std.HashSet (Name × Name)) :=
  extraDeclUsesRef.get

/-- The modules `extraWholeModUsesRef` holds. -/
public def extraWholeModUses : BaseIO (Std.HashSet Name) :=
  extraWholeModUsesRef.get

/-- Whether `extraUseWhileOffRef` is set. -/
public def extraUseWhileOff : BaseIO Bool :=
  extraUseWhileOffRef.get

/-- Records an extra use of module `mod`; `decl?` is the declaration whose data alone the use reads, if it is one. -/
def recordExtraModUseCore [MonadLiftT IO m] (mod : Name) (isMeta : Bool) (hint : Name := .anonymous)
    (decl? : Option Name := none) : m Unit := do
  let entry := { module := mod, isExported := (← getEnv).isExporting, isMeta }
  if (← (usageRecordingEnabled : IO Bool)) then
    match decl? with
    | some declName => (extraDeclUsesRef.modify (·.insert (mod, declName)) : IO Unit)
    | none => (extraWholeModUsesRef.modify (·.insert mod) : IO Unit)
  else
    (extraUseWhileOffRef.set true : IO Unit)
  if !(extraModUses.getState (asyncMode := .local) (← getEnv)).contains entry then
    trace[extraModUses] "recording {if entry.isExported then "public" else "private"} \
      {if isMeta then "meta" else "regular"} extra mod use {mod}\
      {if hint.isAnonymous then m!"" else m!" of {hint}"}"
    if (← (usageRecordingEnabled : IO Bool)) then
      (extraModUsesByChecksRef.modify (·.insert entry) : IO Unit)
    modifyEnv (extraModUses.addEntry · entry)

/--
Records an additional import dependency for the current module, using `Environment.isExporting` as
the visibility level.

NOTE: Directly recording a module name does not trigger including indirect dependencies recorded via
`recordIndirectModUse`, prefer `recordExtraModUseFromDecl` instead.
-/
public def recordExtraModUse [MonadLiftT IO m] (modName : Name) (isMeta : Bool) : m Unit := do
  if modName != (← getEnv).mainModule then
    recordExtraModUseCore modName isMeta

/--
Records the module of the given declaration as an additional import dependency for the current
module, using `Environment.isExporting` as the visibility level. If the declaration itself is
already `meta`, the module dependency is recorded as a non-`meta` dependency.
-/
public def recordExtraModUseFromDecl [MonadLiftT IO m] (declName : Name) (isMeta : Bool) : m Unit := do
  let env ← getEnv
  if let some mod := env.getModuleIdxFor? declName |>.bind (env.header.modules[·]?) then
    -- If the declaration itself is already `meta`, no need to mark the import.
    let isMeta := isMeta && !isMarkedMeta (← getEnv) declName
    recordExtraModUseCore mod.module isMeta (hint := declName)
    for modIdx in indirectModUseIdxs env declName do
      recordExtraModUseCore env.header.modules[modIdx]!.module (isMeta := false) (hint := declName)

/--
`recordExtraModUseFromDecl` for a use of the declaration's statement and value alone, by built-in code that reads
nothing else of it: a simp lemma a simp call used, a coercion unfolded, a `@[csimp]` theorem, a `grind` lemma, a
deprecated alias's replacement. The usage data then keys the declaration's module on the declaration's digest, which
covers its statement and value and those of what it refers to, rather than on the module's whole digest, unless the
module was used otherwise too. The digest leaves out a theorem's proof binders and `mdata` (`ModuleUsage.localHash`),
so a use by code that may read those stays a whole use: the target of an `attribute` command, whose handlers may be
user code, records `recordExtraModUseFromDecl`. A module that gave the declaration a non-local attribute stays a
whole use: what it added is not in the declaration's digest.
-/
public def recordExtraModUseOfDeclData [MonadLiftT IO m] (declName : Name) (isMeta : Bool) : m Unit := do
  let env ← getEnv
  if let some mod := env.getModuleIdxFor? declName |>.bind (env.header.modules[·]?) then
    let isMeta := isMeta && !isMarkedMeta (← getEnv) declName
    recordExtraModUseCore mod.module isMeta (hint := declName) (decl? := some declName)
    for modIdx in indirectModUseIdxs env declName do
      recordExtraModUseCore env.header.modules[modIdx]!.module (isMeta := false) (hint := declName)

builtin_initialize isExtraRevModUseExt : SimplePersistentEnvExtension Unit Unit ←
  registerSimplePersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false }) {
    addEntryFn s e := ()
    addImportedFn _ := ()
    asyncMode := .sync
  }

/-- Checks whether this module should be preserved as an import by `shake`. -/
public def isExtraRevModUse (env : Environment) (modIdx : ModuleIdx) : Bool :=
  !(isExtraRevModUseExt.getModuleEntries env modIdx |>.isEmpty)

/-- Records this module to be preserved as an import by `shake`. -/
public def recordExtraRevUseOfCurrentModule : m Unit := do
  if isExtraRevModUseExt.getEntries (asyncMode := .local) (← getEnv) |>.isEmpty then
    trace[extraModUses] "recording extra reverse use of current module"
    modifyEnv (isExtraRevModUseExt.addEntry · ())

builtin_initialize
  registerTraceClass `extraModUses
