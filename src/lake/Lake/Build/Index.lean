/-
Copyright (c) 2022 Mac Malone. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mac Malone
-/
module

prelude
public import Lake.Build.Fetch
import Lake.Config.Monad
import Lake.Build.Topological
import Lake.Util.StoreInsts
import Std.Data.HashMap

/-!
# The Lake Build Index

The Lake build index is the complete map of Lake build keys to
Lake build functions, which is used by Lake to build any Lake build info.

This module leverages the index to perform topologically-based recursive builds.
-/

open Lean (Name)
open System (FilePath)

namespace Lake

/-! LOCAL INSTRUMENTATION for the store-race check (INFRA-9385 row 3d), never for release.
`LAKE_STORE_RACE_LOG=FILE` appends `create KEY` for each creation of a memoized key and `dup KEY` when a
creation finds the key stored by another creation between its lookup and its store.
`LAKE_STORE_RACE_DELAY_MS=N` sleeps N ms between the lookup's miss and the creation (forces the window).
`LAKE_STORE_RACE_SINGLE_FLIGHT=1` closes the window: one creation per key, overlapping requests wait for it
(and log `wait KEY`). -/

structure StoreRaceCfg where
  log? : Option IO.FS.Handle := none
  delayMs : UInt32 := 0
  singleFlight : Bool := false
deriving Inhabited

builtin_initialize storeRaceCfg : StoreRaceCfg ← do
  let log? ← match ← IO.getEnv "LAKE_STORE_RACE_LOG" with
    | some p => some <$> IO.FS.Handle.mk p .append
    | none => pure none
  let delayMs := ((← IO.getEnv "LAKE_STORE_RACE_DELAY_MS").bind String.toNat?).getD 0
  let singleFlight := (← IO.getEnv "LAKE_STORE_RACE_SINGLE_FLIGHT") == some "1"
  return {log?, delayMs := delayMs.toUInt32, singleFlight}

builtin_initialize storeRaceInflight : IO.Ref (Std.HashMap BuildKey (IO.Promise Unit)) ← IO.mkRef {}

def storeRaceNote (event : String) (key : BuildKey) : BaseIO Unit := do
  if let some h := storeRaceCfg.log? then
    let tid ← IO.getTID
    discard <| (do h.putStrLn s!"{event} {key} tid={tid}"; h.flush : IO Unit).toBaseIO

@[inline] def fetchOrCreateTraced
  (key : BuildKey) [MonadStore1Of key α FetchM] (create : FetchM α)
: FetchM α := do
  if let some val ← fetch? key then
    return val
  let cfg := storeRaceCfg
  let createAndStore : FetchM α := do
    if cfg.delayMs > 0 then
      IO.sleep cfg.delayMs
    storeRaceNote "create" key
    let val ← create
    if (← fetch? key).isSome then
      storeRaceNote "dup" key
    store key val
    return val
  if cfg.singleFlight then
    let p : IO.Promise Unit ← IO.Promise.new
    let other? ← storeRaceInflight.modifyGet fun m =>
      match m[key]? with
      | some q => (some q, m)
      | none => (none, m.insert key p)
    if let some q := other? then
      storeRaceNote "wait" key
      discard <| IO.wait q.result?
      if let some val ← fetch? key then
        return val
      -- the creation we waited for failed: create without the guard
      createAndStore
    else
      let release : BaseIO Unit := do
        storeRaceInflight.modify (·.erase key)
        p.resolve ()
      let val ← try createAndStore catch e => do release; throw e
      release
      return val
  else
    createAndStore

/-- Recursive build function for anything in the Lake build index. -/
def recBuildWithIndex (info : BuildInfo) : FetchM (Job (BuildData info.key)) :=
  match info with
  | .target pkg target => do
    if let some decl := pkg.findTargetDecl? target then
      if h : decl.kind.isAnonymous then
        let key := BuildKey.packageTarget pkg.keyName target
        fetchOrCreateTraced key do (decl.targetConfig h).fetchFn pkg
      else
        let kind := ⟨decl.kind, by simp [decl.target_eq_type h]⟩
        let job := Job.pure (kind := kind) <| decl.mkConfigTarget pkg
        return cast (by simp [decl.data_eq_target h]) job
    else
      error s!"invalid target '{info}': target not found in package"
  | .facet target kind data facet => do
    if let some config := (← getWorkspace).findFacetConfig? facet then
      if h : config.kind = kind then
        let recFetch := config.fetchFn <| cast (by simp [h]) data
        if config.memoize then
          let key := BuildKey.facet target facet
          fetchOrCreateTraced key recFetch
        else
          recFetch
      else
        error s!"invalid target '{info}': \
          input target is of kind '{kind}', but facet expects '{config.kind}'"
    else
      error s!"invalid target '{info}': unknown facet '{facet}'"

/-- Recursive build function with memoization. -/
def recFetchWithIndex : (info : BuildInfo) → RecBuildM (Job (BuildData info.key)) :=
 inline <| recFetchAcyclic (β := (Job <| BuildData ·.key)) BuildInfo.key recBuildWithIndex

/--
Run a recursive Lake build using the Lake build index
and a topological / suspending scheduler.
-/
@[inline] public nonrec def FetchT.run (x : FetchT m α) : RecBuildT m α :=
  x.run recFetchWithIndex
