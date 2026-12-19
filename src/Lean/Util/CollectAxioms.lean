/-
Copyright (c) 2020 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module

prelude
public import Lean.MonadEnv
import all Lean.Environment  -- for the raw state readers of `exportedAxiomsState` and `exportedAxiomFrontiersState` below
import Init.While  -- for `while` in `axiomsOf` and `reexportedModules`

namespace Lean

namespace CollectAxioms

/--
What the axiom walk of a constant finds: the axioms on its paths (`axioms`), and the imported
constants at which it stops (`frontier`), because the summary their own module stored for them
stands in for the walk below them. The constant depends on `axioms` and on the axioms of each
constant of `frontier`.
-/
public structure Summary where
  /-- Sorted by `Name.lt`. -/
  axioms   : Array Name := #[]
  /-- Sorted by `Name.lt`. -/
  frontier : Array Name := #[]
  deriving Inhabited

structure State where
  /-- Cache mapping constants to their summaries. -/
  seen     : Std.HashMap Name Summary := {}
  /-- Axioms accumulated for the current constant being processed. -/
  axioms   : NameSet := {}
  /-- Frontier constants accumulated for the current constant being processed. -/
  frontier : NameSet := {}
  /-- Constants being walked whose strongly connected component is not complete, in walk order. -/
  stack  : Array Name := #[]
  /-- The position of each constant of `stack` in it. -/
  stackPos : Std.HashMap Name Nat := {}
  /-- The lowest `stack` position that the walk of the current constant has reached. -/
  low    : Nat := 0

abbrev M := ReaderT Environment $ StateM State

def runM (env : Environment) (x : M α) : α :=
  x.run env |>.run' {}

def insertArray (s : NameSet) (axs : Array Name) : NameSet :=
  axs.foldl (init := s) fun acc ax => acc.insert ax

/--
Walk constant `c` and add what it reaches to `State.axioms` and `State.frontier`, using `extFind?`
to look up the summaries that imported modules stored for their declarations. The walk does not
enter a constant that has a summary: if `keep` holds for it, the constant joins the frontier;
otherwise the summary's axioms count and the walk goes on at the summary's frontier. It walks any
other constant through its type and value. Results are cached in `State.seen`.

Constants can reach each other (an inductive and its constructors), so the walk computes the
strongly connected components of the reference graph (Tarjan's algorithm): a constant is cached
only when its whole component is walked, and then with the component's summary.
-/
partial def collect
    (extFind? : Environment → Name → Option Summary) (keep : Name → Bool)
    (c : Name) : M Unit := do
  let env ← read
  let s ← get
  -- Check local cache
  if let some r := s.seen[c]? then
    modify fun s => { s with
      axioms := insertArray s.axioms r.axioms, frontier := insertArray s.frontier r.frontier }
    return
  -- `c` is being walked, so it is in the current constant's component. What it reaches reaches the
  -- component's first constant through the walk.
  if let some pos := s.stackPos[c]? then
    modify fun s => { s with low := min s.low pos }
    return
  let summary? := extFind? env c
  if summary?.isSome && keep c then
    modify fun s => { s with frontier := s.frontier.insert c, seen := s.seen.insert c { frontier := #[c] } }
    return
  -- Recurse: temporarily clear the accumulators to isolate this constant's contribution.
  let savedAxioms := s.axioms
  let savedFrontier := s.frontier
  let savedLow := s.low
  let pos := s.stack.size
  modify fun s => { s with
    axioms := {}, frontier := {}, low := pos, stack := s.stack.push c, stackPos := s.stackPos.insert c pos }
  let collectExpr (e : Expr) : M Unit := e.getUsedConstants.forM (collect extFind? keep)
  match summary? with
  | some r =>
    modify fun s => { s with axioms := insertArray s.axioms r.axioms }
    r.frontier.forM (collect extFind? keep)
  | none =>
    -- Take constants from the kernel env, which may differ from the elab env for (async) errors.
    match env.checked.get.find? c with
    | some (.axiomInfo v)  =>
        modify fun s => { s with axioms := s.axioms.insert c }
        collectExpr v.type
    | some (.defnInfo v)   => collectExpr v.type *> collectExpr v.value
    | some (.thmInfo v)    => collectExpr v.type *> collectExpr v.value
    | some (.opaqueInfo v) => collectExpr v.type *> collectExpr v.value
    | some (.quotInfo _)   => pure ()
    | some (.ctorInfo v)   => collectExpr v.type
    | some (.recInfo v)    => collectExpr v.type
    | some (.inductInfo v) => collectExpr v.type *> v.ctors.forM (collect extFind? keep)
    | none                 => pure ()
  let s ← get
  if s.low < pos then
    -- `c` reaches a constant below it on the stack: the component is not complete, and the caller
    -- is in it, so the caller takes over what `c` reached.
    set { s with
      axioms := savedAxioms ++ s.axioms, frontier := savedFrontier ++ s.frontier, low := min savedLow s.low }
  else
    -- `c` is the component's first constant, and the component is `c` and everything above it on
    -- the stack. Cache the result (sorted for canonical order) for all of them and merge it back
    -- into the saved accumulators.
    let result : Summary :=
      { axioms := s.axioms.toArray.qsort Name.lt, frontier := s.frontier.toArray.qsort Name.lt }
    let members := s.stack.extract pos
    set { s with
      seen     := members.foldl (·.insert · result) s.seen
      axioms   := insertArray savedAxioms result.axioms
      frontier := insertArray savedFrontier result.frontier
      stack    := s.stack.shrink pos
      stackPos := members.foldl (·.erase ·) s.stackPos
      low      := savedLow
    }

/-- Walk `c` (`collect`) and return its summary from the cache. -/
def collectAndGet
    (extFind? : Environment → Name → Option Summary) (keep : Name → Bool)
    (c : Name) : M Summary := do
  collect extFind? keep c
  let some r := (← get).seen[c]? | panic! s!"collectAndGet: '{c}' not in seen after collect"
  return r

/--
The sorted axioms of `c`: those its walk finds, and those of each summarized constant it reaches,
found by following the summaries' frontiers to the end, each summary once.
-/
def axiomsOf (extFind? : Environment → Name → Option Summary) (c : Name) : M (Array Name) := do
  let r ← collectAndGet extFind? (fun _ => true) c
  let mut axioms := insertArray {} r.axioms
  let mut visited : NameHashSet := {}
  let mut todo := r.frontier
  while h : 0 < todo.size do
    let f := todo.back
    todo := todo.pop
    if visited.contains f then continue
    visited := visited.insert f
    let r ← match extFind? (← read) f with
      | some r => pure r
      -- A summary's frontier names only constants of modules that every importer of the summary's
      -- module loads, each with its summary; a constant without one is walked here.
      | none => collectAndGet extFind? (fun _ => true) f
    axioms := insertArray axioms r.axioms
    for g in r.frontier do
      unless visited.contains g do todo := todo.push g
  return axioms.toArray.qsort Name.lt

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

instance : Inhabited ExportedAxiomsState := ⟨{}⟩

/-- State of `exportedAxiomFrontiersExt`, as `ExportedAxiomsState`. -/
structure ExportedAxiomFrontiersState where
  importedModuleEntries : Array (Array (Name × CollectAxioms.Summary)) := #[]
  /-- The current module's entries, once `storeExportedAxioms` stored them; the export returns these. -/
  localEntries? : Option (Array (Name × CollectAxioms.Summary)) := none

instance : Inhabited ExportedAxiomFrontiersState := ⟨{}⟩

/--
Look up the summary an imported module stored for one of its declarations: its axioms from
`closures`, the entries of `exportedAxiomsExt`, or its frontier summary from `frontiers`, those of
`exportedAxiomFrontiersExt`. A module stores entries in one of the two. Records `c` as found
(`noteFound`).
-/
def findSummary? (closures : ExportedAxiomsState) (frontiers : ExportedAxiomFrontiersState)
    (env : Environment) (c : Name) : Option CollectAxioms.Summary := do
  let i := (← noteFound c (env.getModuleIdxFor? c)).toNat
  if let some es := closures.importedModuleEntries[i]? then
    if let some e := es.binSearch (c, #[]) (fun a b => Name.quickLt a.1 b.1) then
      return { axioms := e.2 }
  let e ← (← frontiers.importedModuleEntries[i]?).binSearch (c, {}) (fun a b => Name.quickLt a.1 b.1)
  return e.2

/--
For each imported module (by index), whether every module that imports the current one loads it
too: whether the current module reaches it through public imports alone. Importers load what a
module's public imports reach, and all imports of a non-`module` file are public.
-/
def reexportedModules (env : Environment) : Array Bool := Id.run do
  let mut out := Array.replicate env.header.moduleNames.size false
  let mut todo := env.header.imports
  while h : 0 < todo.size do
    let i := todo.back
    todo := todo.pop
    unless i.isExported do continue
    let some idx := env.getModuleIdx? i.module | continue
    if out[idx.toNat]?.getD true then continue
    out := out.set! idx.toNat true
    if let some md := env.header.moduleData[idx.toNat]? then
      todo := todo ++ md.imports
  return out

/--
The summaries of the current module's declarations that its exported view holds, sorted for binary
search, computed with `keep` (`CollectAxioms.collect`) and the imported summaries `extFind?` finds.
-/
def exportedSummaries (env : Environment) (extFind? : Environment → Name → Option CollectAxioms.Summary)
    (keep : Name → Bool) : Array (Name × CollectAxioms.Summary) :=
  let exportedEnv := env.setExporting true
  let privateEnv := env.setExporting false
  -- Collect current-module declarations visible in the exported view.
  -- By pre-computing a summary for every exported declaration, downstream modules can
  -- look up any imported declaration without walking its body, keeping collection
  -- module-local.
  let allNames := env.checked.get.constants.foldStage2
    (fun names name _ =>
      if (exportedEnv.find? name).isSome then names.push name
      else names) #[]
  -- Compute summaries within a shared state (for caching across declarations).
  -- Use `privateEnv` so that `collect` can see all constant bodies.
  let entries := CollectAxioms.runM privateEnv do
    allNames.mapM fun name =>
      return (name, ← CollectAxioms.collectAndGet extFind? keep name)
  -- Sort by name for binary search at import time.
  entries.qsort fun a b => Name.quickLt a.1 b.1

/--
Environment extension that records frontier summaries (`CollectAxioms.Summary`) for the
declarations of a module compiled with usage data, which `storeExportedAxioms` computes. Such a
module stores no entries in `exportedAxiomsExt`.
-/
builtin_initialize exportedAxiomFrontiersExt :
    PersistentEnvExtension (Name × CollectAxioms.Summary) (Name × CollectAxioms.Summary)
      ExportedAxiomFrontiersState ←
  -- the export returns the local entries alone
  registerPersistentEnvExtensionWithPolicy (exportStateImports := false) {
    mkInitial     := pure {}
    addImportedFn := fun importedEntries => pure { importedModuleEntries := importedEntries }
    addEntryFn    := fun s _ => s
    exportEntriesFnEx := fun _ s => .uniform (s.localEntries?.getD #[])
    asyncMode     := .mainOnly
  }

/-- The state of `exportedAxiomFrontiersExt`, read unrecorded, as `exportedAxiomsState`. -/
@[noinline] def exportedAxiomFrontiersState (env : Environment) : ExportedAxiomFrontiersState :=
  exportedAxiomFrontiersExt.getStateRaw (asyncMode := .mainOnly) env

/--
Environment extension that records axiom dependencies for all declarations in a module.
Entries are computed once by `beforeExportFn` when the olean is serialized, not during
elaboration. During elaboration, `collectAxioms` walks bodies directly. Downstream modules
look up pre-computed entries for imported declarations, so axiom collection never crosses
module boundaries.

A module compiled with usage data stores frontier summaries in `exportedAxiomFrontiersExt` instead
(`storeExportedAxioms`), and its entries here are empty.
-/
builtin_initialize exportedAxiomsExt :
    PersistentEnvExtension (Name × Array Name) (Name × Array Name) ExportedAxiomsState ←
  -- storeExportedAxioms fills localEntries before ordinary module output.
  registerPersistentEnvExtensionWithPolicy (exportStateImports := false) {
    mkInitial     := pure {}
    addImportedFn := fun importedEntries => pure { importedModuleEntries := importedEntries }
    addEntryFn    := fun s _ => s
    exportEntriesFnEx := fun env s =>
      let frontiers := exportedAxiomFrontiersState env
      if frontiers.localEntries?.isSome then .uniform #[] else
      let entries := exportedSummaries env (findSummary? s frontiers) (keep := fun _ => false)
      -- With nothing kept, each summary has an empty frontier and holds all the axioms.
      .uniform (entries.map fun (n, r) => (n, r.axioms))
    asyncMode     := .mainOnly
  }

/-- The state of `exportedAxiomsExt`, read unrecorded: its lookups of imported declarations record each name
(`findSummary?`). Not inlined, so that `collectAxioms`, which its callers specialize, reaches no private
declaration of another module. -/
@[noinline] def exportedAxiomsState (env : Environment) : ExportedAxiomsState :=
  exportedAxiomsExt.getStateRaw (asyncMode := .mainOnly) env

/-- `findSummary?` over the imported entries of `exportedAxiomsExt` and `exportedAxiomFrontiersExt`. -/
def importedSummary? (env : Environment) : Environment → Name → Option CollectAxioms.Summary :=
  findSummary? (exportedAxiomsState env) (exportedAxiomFrontiersState env)

/--
Computes the frontier summaries of the current module's declarations and stores them
(`storedExportedAxioms?`), which the export of `exportedAxiomFrontiersExt` then returns, while
that of `exportedAxiomsExt` returns none. A declaration's frontier summary holds the axioms its walk
finds and the imported declarations it stops at: those with a summary of their own whose module the
current module reaches through public imports alone (`reexportedModules`), so that every importer
loads their summaries. Of other imported declarations it takes their summaries' axioms and
frontiers. Such a summary thus names the imported declarations the declaration uses rather than
their axioms, and does not change when only their axioms change, which lets the usage cutoff keep
an importer that uses them without reading their axioms.

Call it once the module's kernel constants are final: one added later gets no entry, and importers
walk its body instead.
-/
public def storeExportedAxioms (env : Environment) : Environment :=
  let reexported := reexportedModules env
  let keep (c : Name) : Bool :=
    match env.getModuleIdxFor? c with
    | some idx => reexported[idx.toNat]?.getD false
    | none     => false
  let entries := exportedSummaries env (importedSummary? env) keep
  -- `setState`, not `modifyState`: the write hands no callback the imported entries, so it records no read of them
  exportedAxiomFrontiersExt.setState env { exportedAxiomFrontiersState env with localEntries? := some entries }

/-- The entries `storeExportedAxioms` stored, sorted by name, which the `.olean` carries: an importer computes the
axioms of a declaration that uses one of these names from them, so the usage digests cover them
(`Lean.ModuleUsage.ownNodes`). -/
public def storedExportedAxioms? (env : Environment) : Option (Array (Name × CollectAxioms.Summary)) :=
  (exportedAxiomFrontiersState env).localEntries?

/-- Collect all axioms transitively used by a constant. -/
public def collectAxioms [Monad m] [MonadEnv m] (constName : Name) : m (Array Name) := do
  let env ← getEnv
  let privateEnv := env.setExporting false
  return CollectAxioms.runM privateEnv do
    CollectAxioms.axiomsOf (importedSummary? env) constName

end Lean
