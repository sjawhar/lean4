module

import Lean
import all Lean.Util.CollectAxioms

/-!
Per-constant `collectAxiomsCore` reuses the final results of imported constants that earlier walks
over the same imports computed, and never reuses results of local constants, which commands can
roll back and then redefine.
-/

open Lean

axiom cacheAxA : True
axiom cacheAxB : True

/-- info: collectAxioms cache: imported, planted, import-set and rollback controls passed -/
#guard_msgs in
#eval show CoreM Unit from do
  let uncached (c : Name) (localOnly : Bool) : CoreM CollectedAxioms := do
    return CollectAxioms.runM ((← getEnv).setExporting false) (localOnly := localOnly)
      (CollectAxioms.collectAndGet c)
  let same (a b : CollectedAxioms) : Bool := a.axioms == b.axioms && a.unresolved == b.unresolved
  let shared? (c : Name) : CoreM (Option CollectedAxioms) := do
    return (← CollectAxioms.sharedResultsRef.get).findSome? (·.results.find? c)
  let imported := #[``Classical.em, ``Nat.add_comm, ``propext, ``Classical.choice, ``Quot.sound,
    ``Lean.Syntax.node, ``List.map, ``Classical.em]
  -- Imported constants: the first call fills the cache, the second reads it; both equal a walk that
  -- uses no cache.
  for localOnly in #[false, true] do
    for _ in [0:2] do
      for c in imported do
        unless same (← collectAxiomsCore c (localOnly := localOnly)) (← uncached c localOnly) do
          throwError "cached result differs from the uncached walk for {c} (localOnly {localOnly})"
  unless (← shared? ``Classical.em).isSome do
    throwError "no final result of an imported constant was cached"
  -- A planted wrong entry is what a stale cache would return: the walk reads the entry of its own
  -- import set, and no other.
  let saved ← CollectAxioms.sharedResultsRef.get
  let planted : CollectedAxioms := { axioms := #[``cacheAxA] }
  CollectAxioms.sharedResultsRef.set <| saved.map fun e =>
    { e with results := e.results.insert ``Classical.em planted }
  unless same (← collectAxiomsCore ``Classical.em) planted do
    throwError "the walk did not consult the cache of its import set"
  let other ← unsafe withImportModules #[{ module := `Init }] {} fun env => do
    let ctx : Core.Context := { fileName := "<collectAxiomsCache>", fileMap := default }
    let (r, _) ← (collectAxiomsCore ``Classical.em : CoreM _).toIO ctx { env }
    let (u, _) ← (uncached ``Classical.em false).toIO ctx { env }
    return same r u && !same r planted
  CollectAxioms.sharedResultsRef.set saved
  unless other do
    throwError "a walk over other imports read this import set's cache"
  -- A local constant added, collected and rolled back, then added again with another proof.
  let add (value : Name) : CoreM Unit :=
    addDecl (.thmDecl { name := `cacheRollback, levelParams := [], type := mkConst ``True,
      value := mkConst value })
  let first ← withoutModifyingEnv do
    add ``cacheAxA
    let r ← collectAxiomsCore `cacheRollback
    unless same r (← uncached `cacheRollback false) do throwError "first local result differs"
    return r
  unless first.axioms == #[``cacheAxA] do throwError "first local proof has the wrong axioms"
  let second ← withoutModifyingEnv do
    add ``cacheAxB
    let r ← collectAxiomsCore `cacheRollback
    unless same r (← uncached `cacheRollback false) do throwError "second local result differs"
    let many ← collectAxiomsManyCore #[`cacheRollback]
    unless many.size == 1 && same many[0]!.2 r do throwError "batch local result differs"
    return r
  unless second.axioms == #[``cacheAxB] do throwError "a rolled-back local result was reused"
  unless (← shared? `cacheRollback).isNone do throwError "a local result was cached"
  IO.println "collectAxioms cache: imported, planted, import-set and rollback controls passed"
