/-
Copyright (c) 2020 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module

prelude
public import Lean.MonadEnv
import all Lean.Environment  -- for the raw state readers below, and the imported module headers `reexportedModules` reads
import all Lean.ConstTrie  -- for `SealedData.get`, through which `reexportedModules` reads those headers unrecorded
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
Walk constant `c` and add what it reaches to `State.axioms` and `State.frontier`. The walk stops at
a constant that `keep` accepts, which joins the frontier: `keep` holds only for an imported
constant with a summary, and the walk depends on that summary's existence alone, not on what it
holds. Of any other imported constant it reads the summary its module stored (`extFind?`, which
records the read for the usage data): the summary's axioms count and the walk goes on at its
frontier. It walks a constant without a summary through its type and value. Results are cached in
`State.seen`.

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
  if keep c then
    modify fun s => { s with frontier := s.frontier.insert c, seen := s.seen.insert c { frontier := #[c] } }
    return
  let summary? := extFind? env c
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
found by following the summaries' frontiers to the end, each summary once. `has` tells whether an
imported constant has a summary, without reading it; `extFind?` reads each summary that the result
depends on.
-/
def axiomsOf (extFind? : Environment → Name → Option Summary) (has : Name → Bool) (c : Name) :
    M (Array Name) := do
  let r ← collectAndGet extFind? has c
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
      | none => collectAndGet extFind? has f
    axioms := insertArray axioms r.axioms
    for g in r.frontier do
      unless visited.contains g do todo := todo.push g
  return axioms.toArray.qsort Name.lt

end CollectAxioms

/--
Extension state holding imported module entries for efficient lookup of
pre-computed axiom data.

We use `registerPersistentEnvExtension` with manual lookup instead of `MapDeclarationExtension`
because `exportEntriesFnEx` needs to call `collect`, which needs the extension's lookup, but
`exportEntriesFnEx` is defined inside the `builtin_initialize` that creates the extension and
thus cannot reference it. This state replicates `MapDeclarationExtension.find?`'s per-module
binary search (`entry?`) without requiring the extension object.
-/
structure ExportedAxiomsState where
  importedModuleEntries : Array (Array (Name × Array Name)) := #[]

instance : Inhabited ExportedAxiomsState := ⟨{}⟩

/-- The entry of `c` among module `i`'s entries, unrecorded. -/
def ExportedAxiomsState.entry? (s : ExportedAxiomsState) (i : ModuleIdx) (c : Name) :
    Option (Name × Array Name) :=
  s.importedModuleEntries[i.toNat]?.bind (·.binSearch (c, #[]) (fun a b => Name.quickLt a.1 b.1))

/-- State of `exportedAxiomFrontiersExt`, as `ExportedAxiomsState`. -/
structure ExportedAxiomFrontiersState where
  importedModuleEntries : Array (Array (Name × CollectAxioms.Summary)) := #[]
  /-- The current module's entries, once `storeExportedAxioms` stored them; the export returns these. -/
  localEntries? : Option (Array (Name × CollectAxioms.Summary)) := none

instance : Inhabited ExportedAxiomFrontiersState := ⟨{}⟩

/-- The entry of `c` among module `i`'s entries, unrecorded. -/
def ExportedAxiomFrontiersState.entry? (s : ExportedAxiomFrontiersState) (i : ModuleIdx) (c : Name) :
    Option (Name × CollectAxioms.Summary) :=
  s.importedModuleEntries[i.toNat]?.bind (·.binSearch (c, {}) (fun a b => Name.quickLt a.1 b.1))

/--
Look up the summary an imported module stored for one of its declarations: its axioms from
`closures`, the entries of `exportedAxiomsExt`, or its frontier summary from `frontiers`, those of
`exportedAxiomFrontiersExt`. A module stores entries in one of the two. Records no read of either
entry (`readSummary?` does), only the resolution of `c` (`getModuleIdxFor?`).
-/
def findSummary? (closures : ExportedAxiomsState) (frontiers : ExportedAxiomFrontiersState)
    (env : Environment) (c : Name) : Option CollectAxioms.Summary := do
  let i ← env.getModuleIdxFor? c
  match closures.entry? i c with
  | some e => return { axioms := e.2 }
  | none => (·.2) <$> frontiers.entry? i c

/--
For each imported module (by index), whether every module that imports the current one loads it
too: whether the current module reaches it through public imports alone. Importers load what a
module's public imports reach, and all imports of a non-`module` file are public.

It reads the imported modules' import lists unrecorded (`moduleDataSealed`). The closure digests
cover them: a change of the import list of a non-`module` file of the closure changes that file's
closure digest, which each of its importers records (`importedClosures` in the usage data) and Lake
compares along every edge of the closure (`closureEdgesCurrent`); Lake pins a `module` file's
header with its bytes (`modsysHash`). Recording them as the module-data reader does (`noteFoundAll`) would make
every module compiled with usage data depend on every imported declaration. Not inlined, as
`exportedAxiomsState`.
-/
@[noinline] def reexportedModules (env : Environment) : Array Bool := Id.run do
  let moduleData := env.header.moduleDataSealed.get
  let mut out := Array.replicate env.header.moduleNames.size false
  let mut todo := env.header.imports
  while h : 0 < todo.size do
    let i := todo.back
    todo := todo.pop
    unless i.isExported do continue
    let some idx := env.getModuleIdx? i.module | continue
    if out[idx.toNat]?.getD true then continue
    out := out.set! idx.toNat true
    if let some md := moduleData[idx.toNat]? then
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
  -- The export returns the local entries alone. A read of one declaration's summary records its entries
  -- (`readSummary?`), which the usage data digests by declaration (`extDecls`).
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { declKeyed := true }) (entryKey? := some Prod.fst)
      (exportStateImports := false) {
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
The entries `exportedAxiomsExt` exports, given its state `closures`: none once `storeExportedAxioms` stored the
frontier summaries, which a module compiled with usage data exports instead; otherwise all the axioms of each
declaration of the exported view, from the summaries of the imported modules of either shape. Only a compile with
usage data records reads, so nothing records these lookups.
-/
def closureExports (env : Environment) (closures : ExportedAxiomsState) : Array (Name × Array Name) :=
  let frontiers := exportedAxiomFrontiersState env
  if frontiers.localEntries?.isSome then #[] else
  let entries := exportedSummaries env (findSummary? closures frontiers) (keep := fun _ => false)
  -- With nothing kept, each summary has an empty frontier and holds all the axioms.
  entries.map fun (n, r) => (n, r.axioms)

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
  -- storeExportedAxioms fills the frontier summaries before ordinary module output, and then the export returns none.
  -- A read of one declaration's entry records it (`readSummary?`), as for `exportedAxiomFrontiersExt`.
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { declKeyed := true }) (entryKey? := some Prod.fst)
      (exportStateImports := false) {
    mkInitial     := pure {}
    addImportedFn := fun importedEntries => pure { importedModuleEntries := importedEntries }
    addEntryFn    := fun s _ => s
    exportEntriesFnEx := fun env s => .uniform (closureExports env s)
    asyncMode     := .mainOnly
  }

/-- The state of `exportedAxiomsExt`, read unrecorded: a read of an imported declaration's summary records the entries
it looks at (`readSummary?`). Not inlined, so that `collectAxioms`, which its callers specialize, reaches no private
declaration of another module. -/
@[noinline] def exportedAxiomsState (env : Environment) : ExportedAxiomsState :=
  exportedAxiomsExt.getStateRaw (asyncMode := .mainOnly) env

/--
The summary of the imported declaration `c` (`findSummary?`), recording a read of each entry it looks at
(`noteUsageDecl`): `c`'s entry in `exportedAxiomsExt` and, if there is none there, its entry in
`exportedAxiomFrontiersExt`. The usage data digests the entries a module read by declaration (`extDecls`), so that a
module whose outputs depend on what a summary holds compiles again when it changes, and the meaning digests of the
declarations leave the summaries out (`Lean.ModuleUsage.ownNodes`).
-/
def readSummary? (env : Environment) (c : Name) : Option CollectAxioms.Summary := do
  let i ← env.getModuleIdxFor? c
  match noteUsageDecl exportedAxiomsExt.name c ((exportedAxiomsState env).entry? i c) with
  | some e => return { axioms := e.2 }
  | none => (·.2) <$> noteUsageDecl exportedAxiomFrontiersExt.name c ((exportedAxiomFrontiersState env).entry? i c)

/--
Whether the imported declaration `c` has a summary (`findSummary?`), recording no read of its entries: a walk that
stops at `c` depends on the summary's existence, not on what it holds. A module stores a summary for each kernel
constant of its exported view: for a non-`module` file, each of its kernel constants, which the resolution of `c`
records with its kind (`getModuleIdxFor?`, the `.resolved` sidecar); Lake pins a `module` file's view with its bytes
(`modsysHash`), and a toolchain module's with the Lean githash.
-/
def hasSummary (env : Environment) (c : Name) : Bool :=
  (findSummary? (exportedAxiomsState env) (exportedAxiomFrontiersState env) env c).isSome

/--
Computes the frontier summaries of the current module's declarations and stores them as the local
entries of `exportedAxiomFrontiersExt`, whose export then returns them, while that of
`exportedAxiomsExt` returns none. A declaration's frontier summary holds the axioms its walk
finds and the imported declarations it stops at: those with a summary of their own whose module the
current module reaches through public imports alone (`reexportedModules`), so that every importer
loads their summaries. Of other imported declarations it takes their summaries' axioms and
frontiers. Such a summary thus names the imported declarations the declaration uses rather than
their axioms, and does not change when only their axioms change, which lets the usage cutoff keep
an importer that uses them without reading their axioms. The walk records a read of each summary it takes
(`readSummary?`), and of a summary it stops at only its existence (`hasSummary`).

Call it once the module's kernel constants are final: one added later gets no entry, and importers
walk its body instead.
-/
public def storeExportedAxioms (env : Environment) : Environment :=
  let reexported := reexportedModules env
  let keep (c : Name) : Bool :=
    match env.getModuleIdxFor? c with
    | some idx => (reexported[idx.toNat]?.getD false) && hasSummary env c
    | none     => false
  let entries := exportedSummaries env readSummary? keep
  -- `setState`, not `modifyState`: the write hands no callback the imported entries, so it records no read of them
  exportedAxiomFrontiersExt.setState env { exportedAxiomFrontiersState env with localEntries? := some entries }

/-- Collect all axioms transitively used by a constant. -/
public def collectAxioms [Monad m] [MonadEnv m] (constName : Name) : m (Array Name) := do
  let env ← getEnv
  let privateEnv := env.setExporting false
  return CollectAxioms.runM privateEnv do
    CollectAxioms.axiomsOf readSummary? (hasSummary env) constName

end Lean
