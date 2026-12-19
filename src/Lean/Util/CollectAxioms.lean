/-
Copyright (c) 2020 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module

prelude
public import Lean.MonadEnv
import Lean.OriginalConstKind

namespace Lean

/-- Result of `collectAxiomsCore`. -/
public structure CollectedAxioms where
  /-- Axioms found in the loaded part of the constant's dependencies, sorted. -/
  axioms : Array Name := #[]
  /--
  Constants the constant depends on whose bodies are not loaded, sorted: under the module system,
  imported theorems and non-exposed definitions are represented as axioms, and a deferred
  declaration of a split module is a placeholder axiom until its private file supplies it
  (`Lean.SplitModule`). The axioms such constants depend on cannot be collected from the current
  environment unless an imported module stored them (`exportedAxiomsExt`).
  -/
  unresolved : Array Name := #[]
  deriving Inhabited

namespace CollectAxioms

structure State where
  /-- Cache mapping constants to their final dependencies. -/
  seen   : NameMap CollectedAxioms := {}
  /-- Axioms accumulated for the current constant being processed. -/
  axioms : NameSet := {}
  /-- Constants without loaded body accumulated for the current constant being processed. -/
  unresolved : NameSet := {}
  /-- The declarations of split modules that `collect` may meet as placeholder axioms. -/
  placeholders : NameSet := {}
  /-- Constants being walked whose strongly connected component is not complete, in walk order. -/
  stack  : Array Name := #[]
  /-- The position of each constant of `stack` in it. -/
  stackPos : Std.HashMap Name Nat := {}
  /-- The lowest `stack` position that the walk of the current constant has reached. -/
  low    : Nat := 0

abbrev M := ReaderT Environment $ StateM State

def runM (env : Environment) (x : M α) : α :=
  x.run env |>.run' { placeholders := SplitModule.placeholders env }

def insertArray (s : NameSet) (axs : Array Name) : NameSet :=
  axs.foldl (init := s) fun acc ax => acc.insert ax

/--
Whether the axiom `c` of `env` stands for a declaration whose body is not loaded: an imported
declaration of another original kind (a theorem, say, which the module system exports as an axiom),
or a deferred declaration of a split module (`placeholders`), which is an axiom until its private
file supplies it.
-/
def bodyNotLoaded (env : Environment) (placeholders : NameSet) (c : Name) : Bool :=
  placeholders.contains c ||
    (env.getModuleIdxFor? c).isSome && !(getOriginalConstKind? env c matches some .axiom)

/--
Collect axioms reachable from constant `c`, using `extFind?` to look up pre-computed axioms
for imported declarations. Results are cached in `State.seen`.

When processing a constant not found in `extFind?` or the cache, the function temporarily
clears the accumulators, recurses into the constant's dependencies, and merges the collected
names back. Constants can reach each other (an inductive and its constructors), so the walk
computes the strongly connected components of the reference graph (Tarjan's algorithm): a constant
is cached only when its whole component is walked, and then with the component's result.

An imported module stores an entry only for a declaration whose axioms it knew completely, so an
entry is taken as it is. A declaration without one is walked where its body is loaded; where it is
not (`bodyNotLoaded`), it goes to `State.unresolved`.
-/
partial def collect
    (extFind? : Environment → Name → Option (Array Name))
    (c : Name) : M Unit := do
  let env ← read
  -- Check extension for pre-computed axioms (imported declarations)
  if let some axs := extFind? env c then
    modify fun s => { s with axioms := insertArray s.axioms axs, seen := s.seen.insert c { axioms := axs } }
    return
  -- Check local cache
  let s ← get
  if let some r := s.seen.find? c then
    modify fun s => { s with
      axioms := insertArray s.axioms r.axioms
      unresolved := insertArray s.unresolved r.unresolved }
    return
  -- `c` is being walked, so it is in the current constant's component. Its axioms reach the
  -- component's first constant through the walk.
  if let some pos := s.stackPos[c]? then
    modify fun s => { s with low := min s.low pos }
    return
  -- Recurse: temporarily clear the accumulators to isolate this constant's contribution.
  let savedAxioms := s.axioms
  let savedUnresolved := s.unresolved
  let savedLow := s.low
  let pos := s.stack.size
  modify fun s => { s with
    axioms := {}, unresolved := {}, low := pos, stack := s.stack.push c,
    stackPos := s.stackPos.insert c pos }
  let collectExpr (e : Expr) : M Unit := e.getUsedConstants.forM (collect extFind?)
  -- Take constants from the kernel env, which may differ from the elab env for (async) errors.
  match env.checked.get.find? c with
  | some (.axiomInfo v)  =>
      if bodyNotLoaded env s.placeholders c then
        modify fun s => { s with unresolved := s.unresolved.insert c }
      else
        modify fun s => { s with axioms := s.axioms.insert c }
      collectExpr v.type
  | some (.defnInfo v)   => collectExpr v.type *> collectExpr v.value
  | some (.thmInfo v)    => collectExpr v.type *> collectExpr v.value
  | some (.opaqueInfo v) => collectExpr v.type *> collectExpr v.value
  | some (.quotInfo _)   => pure ()
  | some (.ctorInfo v)   => collectExpr v.type
  | some (.recInfo v)    => collectExpr v.type
  | some (.inductInfo v) => collectExpr v.type *> v.ctors.forM (collect extFind?)
  | none                 =>
    -- Neither the constant nor a stored result is loaded here: a private declaration of an imported
    -- module whose loaded parts lack it, such as a private deferred declaration of a split module
    -- that only its `.olean` gives, or a private theorem that the body of a private declaration an
    -- importer loads from the `.ir.sig` uses. What it depends on is unknown here.
    modify fun s => { s with unresolved := s.unresolved.insert c }
  let s ← get
  if s.low < pos then
    -- `c` reaches a constant below it on the stack: the component is not complete, and the caller
    -- is in it, so the caller takes over `c`'s names.
    set { s with
      axioms := savedAxioms ++ s.axioms
      unresolved := savedUnresolved ++ s.unresolved
      low := min savedLow s.low }
  else
    -- `c` is the component's first constant, and the component is `c` and everything above it on
    -- the stack. Cache the result (sorted for canonical order) for all of them and merge it back
    -- into the saved accumulators.
    let result : CollectedAxioms := {
      axioms := s.axioms.toArray.qsort Name.lt
      unresolved := s.unresolved.toArray.qsort Name.lt }
    let members := s.stack.extract pos
    set { s with
      seen       := members.foldl (·.insert · result) s.seen
      axioms     := insertArray savedAxioms result.axioms
      unresolved := insertArray savedUnresolved result.unresolved
      stack      := s.stack.shrink pos
      stackPos   := members.foldl (·.erase ·) s.stackPos
      low        := savedLow
    }

/-- Collect axioms for `c` and return its result from the cache. -/
def collectAndGet
    (extFind? : Environment → Name → Option (Array Name))
    (c : Name) : M CollectedAxioms := do
  collect extFind? c
  let some r := (← get).seen.find? c | panic! s!"collectAndGet: '{c}' not in seen after collect"
  return r

end CollectAxioms

/--
Extension state holding imported module entries for efficient lookup of
pre-computed axiom data.

We use `registerPersistentEnvExtension` with manual lookup instead of `MapDeclarationExtension`
because `exportEntriesFnEx` needs to call `collect`, which needs the extension's `find?`, but
`exportEntriesFnEx` is defined inside the `builtin_initialize` that creates the extension and
thus cannot reference it. This state replicates `MapDeclarationExtension.find?`'s per-module
binary search without requiring the extension object.
-/
structure ExportedAxiomsState where
  importedModuleEntries : Array (Array (Name × Array Name)) := #[]
  /-- The current module's entries, once `storeExportedAxioms` stored them; the export returns these. -/
  localEntries? : Option (Array (Name × Array Name)) := none

instance : Inhabited ExportedAxiomsState := ⟨{}⟩

/-- Look up pre-computed axioms for an imported declaration. -/
def ExportedAxiomsState.find? (s : ExportedAxiomsState) (env : Environment)
    (c : Name) : Option (Array Name) :=
  match env.getModuleIdxFor? c with
  | some modIdx =>
    if h : modIdx.toNat < s.importedModuleEntries.size then
      match s.importedModuleEntries[modIdx].binSearch (c, #[]) (fun a b => Name.quickLt a.1 b.1) with
      | some entry => some entry.2
      | none       => none
    else none
  | none => none

/--
Environment extension that records axiom dependencies for the declarations of a module.
Entries are computed once by `beforeExportFn` when the olean is serialized, not during
elaboration. During elaboration, `collectAxioms` walks bodies directly. Downstream modules
look up pre-computed entries for imported declarations, so axiom collection never crosses
module boundaries.

A declaration gets an entry only if its axioms are known completely here: not one that depends on a
declaration whose body is not loaded (`CollectedAxioms.unresolved`), such as a deferred declaration
of a split module, which its public file cannot know. Importers compute those from what they load.
-/
builtin_initialize exportedAxiomsExt :
    PersistentEnvExtension (Name × Array Name) (Name × Array Name) ExportedAxiomsState ←
  registerPersistentEnvExtension {
    mkInitial     := pure {}
    addImportedFn := fun importedEntries => pure { importedModuleEntries := importedEntries }
    addEntryFn    := fun s _ => s
    exportEntriesFnEx := fun env s =>
      if let some entries := s.localEntries? then .uniform entries else
      let exportedEnv := env.setExporting true
      let privateEnv := env.setExporting false
      -- Collect current-module declarations visible in the exported view.
      -- By pre-computing axiom data for every exported declaration, downstream modules can
      -- look up any imported declaration without walking its body, keeping collection
      -- module-local.
      let allNames := env.checked.get.constants.foldStage2
        (fun names name _ =>
          if (exportedEnv.find? name).isSome then names.push name
          else names) #[]
      -- Compute axioms within a shared state (for caching across declarations).
      -- Use `privateEnv` so that `collect` can see all constant bodies.
      let entries := CollectAxioms.runM privateEnv do
        allNames.filterMapM fun name => do
          let r ← CollectAxioms.collectAndGet s.find? name
          return if r.unresolved.isEmpty then some (name, r.axioms) else none
      -- Sort by name for binary search at import time.
      let entries := entries.qsort fun a b => Name.quickLt a.1 b.1
      .uniform entries
    asyncMode     := .mainOnly
  }

/-- Runs `exportedAxiomsExt`'s export for the current module and stores its entries (`storedExportedAxioms?`), which
the export then returns. Call it once the module's kernel constants are final: one added later gets no entry, and
importers walk its body instead. -/
public def storeExportedAxioms (env : Environment) : Environment :=
  let s := exportedAxiomsExt.getState (asyncMode := .mainOnly) env
  let entries := (exportedAxiomsExt.exportEntriesFn env { s with localEntries? := none }).private
  exportedAxiomsExt.modifyState (asyncMode := .mainOnly) env ({ · with localEntries? := some entries })

/-- The entries `storeExportedAxioms` stored, sorted by name, which the `.olean` carries: an importer computes its
axioms for a declaration that uses one of these names from them, so the usage digests cover them
(`Lean.ModuleUsage.ownNodes`). -/
public def storedExportedAxioms? (env : Environment) : Option (Array (Name × Array Name)) :=
  (exportedAxiomsExt.getState (asyncMode := .mainOnly) env).localEntries?

/--
Collects the axioms used by a constant as far as they can be determined from the current
environment and the entries imported modules stored (`exportedAxiomsExt`).
-/
public def collectAxiomsCore [Monad m] [MonadEnv m] (constName : Name) : m CollectedAxioms := do
  let env ← getEnv
  let privateEnv := env.setExporting false
  let s := exportedAxiomsExt.getState (asyncMode := .mainOnly) env
  return CollectAxioms.runM privateEnv do
    CollectAxioms.collectAndGet s.find? constName

/--
How `collectAxioms` handles declarations whose bodies are not loaded, such as the deferred
declarations of a split module whose private file was not imported.
-/
public inductive CollectAxioms.OnUnresolved where
  /-- Throw an error. -/
  | error
  /-- Leave out their axioms. -/
  | ignore
  deriving Inhabited, BEq

/--
Collects all axioms transitively used by a constant.

A declaration whose body is not loaded here, such as a deferred declaration of a split module whose
private file was not imported, has axioms that cannot be collected. `onUnresolved` determines what
happens if the constant depends on such declarations.
-/
public def collectAxioms [Monad m] [MonadEnv m] [MonadLiftT IO m] (constName : Name)
    (onUnresolved : CollectAxioms.OnUnresolved := .error) : m (Array Name) := do
  let { axioms, unresolved } ← collectAxiomsCore constName
  if unresolved.isEmpty then
    return axioms
  match onUnresolved with
  | .ignore => return axioms
  | .error =>
    let shown := unresolved[:5].toArray.toList
    let more := if unresolved.size > 5 then s!" and {unresolved.size - 5} more" else ""
    (throw <| .userError s!"cannot collect the axioms of '{constName}': it depends on \
      imported declarations whose bodies are not loaded, {shown}{more}. `import all` their \
      modules to load them, or pass `onUnresolved := .ignore` to leave them out." : IO Unit)
    return axioms

end Lean
