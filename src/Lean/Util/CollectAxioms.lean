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

namespace CollectAxioms

structure State where
  /-- Cache mapping constants to their (sorted) axiom dependencies. -/
  seen   : NameMap (Array Name) := {}
  /--
  Cache mapping constants to the (sorted) declarations of split modules they depend on whose
  private file this environment did not load; see `pending`.
  -/
  seenPending : NameMap (Array Name) := {}
  /-- Axioms accumulated for the current constant being processed. -/
  axioms : NameSet := {}
  /--
  Declarations of split modules accumulated for the current constant whose value this environment
  does not hold: each is an axiom here and a `def` or `theorem` in the module that declares it, so
  it is neither an axiom the constant depends on nor a dependency that may be dropped. Loading the
  declaring module with `import all` reports what its value depends on.
  -/
  pending : NameSet := {}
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
Collect axioms reachable from constant `c`, using `extFind?` to look up pre-computed axioms
for imported declarations. Results are cached in `State.seen`.

When processing a constant not found in `extFind?` or the cache, the function temporarily
clears the axiom accumulator, recurses into the constant's dependencies, and merges the
collected axioms back. Constants can reach each other (an inductive and its constructors), so the
walk computes the strongly connected components of the reference graph (Tarjan's algorithm): a
constant is cached only when its whole component is walked, and then with the component's axioms.

A declaration of a split module's public file is an axiom in an environment that loaded only the
`.olean` (`Lean.SplitModule`), while its value lives in the private file. Such a name goes to
`State.pending` instead of `State.axioms`, so that it is reported neither as an axiom of `c` nor as
discharged; an entry of an imported module that names one is resolved in this environment, which
holds its value when the module was imported with `import all`.
-/
partial def collect
    (extFind? : Environment → Name → Option (Array Name))
    (c : Name) : M Unit := do
  let env ← read
  let placeholders := (← get).placeholders
  -- Check extension for pre-computed axioms (imported declarations)
  if let some axs := extFind? env c then
    unless !placeholders.isEmpty && axs.any placeholders.contains do
      modify fun s => { s with axioms := insertArray s.axioms axs, seen := s.seen.insert c axs }
      return
    -- The entry names declarations of split modules as the module that stored it saw them; each is
    -- resolved against this environment, which may hold the value the entry's module lacked.
    let savedAxioms := (← get).axioms
    let savedPending := (← get).pending
    modify fun s => { s with axioms := {}, pending := {} }
    for a in axs do
      if !placeholders.contains a then
        -- A real axiom, possibly a private one this environment cannot look up: kept as stored
        modify fun s => { s with axioms := s.axioms.insert a }
      else if a == c then
        -- `c` was a placeholder axiom where the entry was stored
        modify fun s => { s with pending := s.pending.insert a }
      else
        collect extFind? a
    let s ← get
    let axioms := s.axioms.toArray.qsort Name.lt
    let pending := s.pending.toArray.qsort Name.lt
    set { s with
      axioms := insertArray savedAxioms axioms
      pending := insertArray savedPending pending
      seen := s.seen.insert c axioms
      seenPending := s.seenPending.insert c pending }
    return
  -- Check local cache
  let s ← get
  if let some axs := s.seen.find? c then
    modify fun s => { s with
      axioms := insertArray s.axioms axs
      pending := insertArray s.pending (s.seenPending.find? c |>.getD #[]) }
    return
  -- `c` is being walked, so it is in the current constant's component. Its axioms reach the
  -- component's first constant through the walk.
  if let some pos := s.stackPos[c]? then
    modify fun s => { s with low := min s.low pos }
    return
  -- Recurse: temporarily clear axioms to isolate this constant's contribution.
  let savedAxioms := s.axioms
  let savedPending := s.pending
  let savedLow := s.low
  let pos := s.stack.size
  modify fun s => { s with
    axioms := {}, pending := {}, low := pos, stack := s.stack.push c,
    stackPos := s.stackPos.insert c pos }
  let collectExpr (e : Expr) : M Unit := e.getUsedConstants.forM (collect extFind?)
  -- Take constants from the kernel env, which may differ from the elab env for (async) errors.
  match env.checked.get.find? c with
  | some (.axiomInfo v)  =>
      if !placeholders.isEmpty && placeholders.contains c then
        modify fun s => { s with pending := s.pending.insert c }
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
    -- A private deferred declaration of an imported split module that only its `.olean` gives:
    -- that part holds no private constant, so the walk cannot see the value
    if !placeholders.isEmpty && placeholders.contains c then
      modify fun s => { s with pending := s.pending.insert c }
  let s ← get
  if s.low < pos then
    -- `c` reaches a constant below it on the stack: the component is not complete, and the caller
    -- is in it, so the caller takes over `c`'s axioms.
    set { s with
      axioms := savedAxioms ++ s.axioms
      pending := savedPending ++ s.pending
      low := min savedLow s.low }
  else
    -- `c` is the component's first constant, and the component is `c` and everything above it on
    -- the stack. Cache the result (sorted for canonical order) for all of them and merge it back
    -- into saved axioms.
    let result := s.axioms.toArray.qsort Name.lt
    let pendingResult := s.pending.toArray.qsort Name.lt
    let members := s.stack.extract pos
    set { s with
      seen     := members.foldl (·.insert · result) s.seen
      seenPending := members.foldl (·.insert · pendingResult) s.seenPending
      axioms   := insertArray savedAxioms result
      pending  := insertArray savedPending pendingResult
      stack    := s.stack.shrink pos
      stackPos := members.foldl (·.erase ·) s.stackPos
      low      := savedLow
    }

/--
Collect axioms for `c` and return its sorted axiom list and the sorted declarations of split
modules whose value this environment does not hold (`State.pending`).
-/
def collectAndGetSplit
    (extFind? : Environment → Name → Option (Array Name))
    (c : Name) : M (Array Name × Array Name) := do
  collect extFind? c
  let s ← get
  let some axs := s.seen.find? c | panic! s!"collectAndGet: '{c}' not in seen after collect"
  return (axs, s.seenPending.find? c |>.getD #[])

/--
Collect axioms for `c` and return the sorted names its module's `.olean` entry records: its axioms
and the declarations of split modules whose value was not loaded here, which an importer resolves
again against its own environment.
-/
def collectAndGet
    (extFind? : Environment → Name → Option (Array Name))
    (c : Name) : M (Array Name) := do
  let (axs, pending) ← collectAndGetSplit extFind? c
  if pending.isEmpty then
    return axs
  return (insertArray (insertArray {} axs) pending).toArray.qsort Name.lt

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
Environment extension that records axiom dependencies for all declarations in a module.
Entries are computed once by `beforeExportFn` when the olean is serialized, not during
elaboration. During elaboration, `collectAxioms` walks bodies directly. Downstream modules
look up pre-computed entries for imported declarations, so axiom collection never crosses
module boundaries.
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
        allNames.mapM fun name =>
          return (name, ← CollectAxioms.collectAndGet s.find? name)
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
Collect all axioms transitively used by a constant, and the declarations of split modules it
depends on whose value this environment does not hold (`Lean.SplitModule`): each of those is a
`def` or `theorem` whose private file was not imported, so what its value depends on is unknown
here. Importing its module with `import all` answers that.
-/
public def collectAxiomsAndPending [Monad m] [MonadEnv m] (constName : Name) :
    m (Array Name × Array Name) := do
  let env ← getEnv
  let privateEnv := env.setExporting false
  let s := exportedAxiomsExt.getState (asyncMode := .mainOnly) env
  return CollectAxioms.runM privateEnv do
    CollectAxioms.collectAndGetSplit s.find? constName

/--
Collect all axioms transitively used by a constant. The result also names each declaration of a
split module whose value this environment does not hold (see `Lean.collectAxiomsAndPending`), so
that a check rejecting unexpected axioms keeps rejecting a proof it cannot see.
-/
public def collectAxioms [Monad m] [MonadEnv m] (constName : Name) : m (Array Name) := do
  let env ← getEnv
  let privateEnv := env.setExporting false
  let s := exportedAxiomsExt.getState (asyncMode := .mainOnly) env
  return CollectAxioms.runM privateEnv do
    CollectAxioms.collectAndGet s.find? constName

end Lean
