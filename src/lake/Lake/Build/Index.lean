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

/-!
# The Lake Build Index

The Lake build index is the complete map of Lake build keys to
Lake build functions, which is used by Lake to build any Lake build info.

This module leverages the index to perform topologically-based recursive builds.
-/

open Lean (Name)
open System (FilePath)

namespace Lake

/--
The resident process's hook at the build store, set for each of its builds that holds kept results and unset outside
the resident process: `hit` runs at a store hit of a memoized key, before the store is read again for it (it may take
keys out of the store, which then run as misses), and `miss` runs before the function of a memoized key that the store
does not hold.
-/
public structure StoreHook where
  hit : BuildKey → BuildContext → BaseIO Unit
  miss : BuildKey → BaseIO Unit

/-- The resident process's hook at the build store (`StoreHook`), where it is set. -/
public builtin_initialize storeHook : IO.Ref (Option StoreHook) ← IO.mkRef none

/-- Calls the `miss` of `storeHook`, where it is set. -/
@[noinline] def noteMiss (key : BuildKey) : BaseIO Unit := do
  if let some hook ← storeHook.get then hook.miss key

/--
The build-store fetch with the resident hook: a hit may evict the key before it is served, and a miss
belongs only to the request that creates. Joiners run neither hook.
-/
@[inline] def fetchOrCreateHooked (key : BuildKey) (create : FetchM (Job (BuildData key))) :
    FetchM (Job (BuildData key)) :=
  .ofFn fun fetch pkg? stack store ctx log => do
    let hook? ← storeHook.get
    let served? ← do
      let some job := (← store.get).get? key | pure none
      let some hook := hook? | pure (some job)
      hook.hit key ctx
      pure <| (← store.get).get? key
    let fetchIt : FetchM (Job (BuildData key)) := match served? with
      | some job => do recordFetch key; return job
      | none => fetchOrCreate key do
        if let some hook := hook? then hook.miss key
        create
    fetchIt.toFnInline fetch pkg? stack store ctx log

/-- Recursive build function for anything in the Lake build index. -/
def recBuildWithIndex (info : BuildInfo) : FetchM (Job (BuildData info.key)) :=
  match info with
  | .target pkg target => do
    if let some decl := pkg.findTargetDecl? target then
      if h : decl.kind.isAnonymous then
        let key := BuildKey.packageTarget pkg.keyName target
        fetchOrCreate key do
          noteMiss key
          (decl.targetConfig h).fetchFn pkg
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
          fetchOrCreateHooked key recFetch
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
