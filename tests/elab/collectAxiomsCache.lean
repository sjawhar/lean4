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

/-- warning: declaration uses `sorry` -/
#guard_msgs in
theorem cacheSorry : True := sorry

theorem cacheNative : 1 + 1 = 2 := by native_decide
theorem cacheClassical (p : Prop) : p ∨ ¬p := Classical.em p
theorem cacheSharedLeft : True ∧ True := ⟨cacheSorry, trivial⟩
theorem cacheSharedRight : True ∧ True := ⟨trivial, cacheSorry⟩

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
  let cases := imported ++ #[``cacheSorry, ``cacheNative, ``cacheClassical,
    ``cacheSharedLeft, ``cacheSharedRight]
  -- Imported constants: the first call fills the cache, the second reads it; both equal a walk that
  -- uses no cache.
  for localOnly in #[false, true] do
    for _ in [0:2] do
      for c in cases do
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
    try
      let ctx : Core.Context := { fileName := "<collectAxiomsCache>", fileMap := default }
      let (r, _) ← (collectAxiomsCore ``Classical.em : CoreM _).toIO ctx { env }
      let (u, _) ← (uncached ``Classical.em false).toIO ctx { env }
      let (localResult, _) ← (collectAxiomsCore ``Classical.em (localOnly := true) : CoreM _).toIO ctx { env }
      let (localExpected, _) ← (uncached ``Classical.em true).toIO ctx { env }
      return same r u && !same r planted && same localResult localExpected && !same r localResult
    finally
      -- Drop borrowed imported names before `withImportModules` explicitly frees their regions.
      clearCollectAxiomsCache
  CollectAxioms.sharedResultsRef.set saved
  unless other do
    throwError "a walk over other imports read this import set's cache"
  -- A local constant added, collected and rolled back, then added again with another proof.
  let add (value : Name) : CoreM Unit := addDecl <| .thmDecl
    { name := `cacheRollback, levelParams := [], type := mkConst ``True, value := mkConst value }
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
  let missing ← collectAxiomsCore `cacheNeverDeclared
  unless missing.axioms.isEmpty && missing.unresolved.isEmpty &&
      (← shared? `cacheNeverDeclared).isNone do
    throwError "a missing declaration was cached as final"
  let action : CoreM Unit := discard <| collectAxiomsCore ``Classical.em
  let heartbeats (x : CoreM Unit) : CoreM Nat := do
    let before ← IO.getNumHeartbeats
    x
    return (← IO.getNumHeartbeats) - before
  discard <| heartbeats action
  clearCollectAxiomsCache
  let cold ← heartbeats action
  let warm ← heartbeats action
  unless cold == warm do
    throwError "axiom collection charged {cold} heartbeats cold but {warm} warm"
  if !(← usageRecordingEnabled) then
    enableUsageRecording
    discard <| collectAxiomsCore ``Classical.em
    unless (← CollectAxioms.sharedResultsRef.get).any (·.recordResolved) do
      throwError "a cache filled before recording was reused after recording started"
  IO.println "collectAxioms cache: imported, planted, import-set and rollback controls passed"
