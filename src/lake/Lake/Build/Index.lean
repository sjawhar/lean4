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
-- keepreuse2856: rule 9's check before the first function that a build runs (plan v117)
import Lake.Build.LinkRecord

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
keepreuse2856: set by the probe arm's resident process (`Lake.Resident.keepBegin2856`) for each of its builds in
`check` mode that holds kept results: `fetchOrCreate2856` calls it at each store hit of a memoized facet, with the
build's context, before it returns the stored job.
-/
public builtin_initialize keepHitHook2856 : IO.Ref (Option (BuildKey → BuildContext → BaseIO Unit)) ← IO.mkRef none

/-- keepreuse2856: calls `keepHitHook2856` where it is set; out of line, so that a hit gains one call. -/
@[noinline] def noteHit2856 (key : BuildKey) (ctx : BuildContext) : BaseIO Unit := do
  if let some hit ← keepHitHook2856.get then hit key ctx

/-- keepreuse2856: `fetchOrCreate key create` on the build store, with `noteHit2856` at a store hit and rule 9's check
(`linkCarryCheck`) before the function of a key that the store does not serve. -/
@[inline] def fetchOrCreate2856 (key : BuildKey) (create : FetchM (Job (BuildData key))) :
    FetchM (Job (BuildData key)) :=
  .ofFn fun fetch pkg? stack store ctx log => do
    if let some job := (← store.get).get? key then
      noteHit2856 key ctx
      return .ok job log
    linkCarryCheck
    match ← create.toFn fetch pkg? stack store ctx log with
    | .ok job log =>
      store.modify (·.insert key job)
      return .ok job log
    | .error e log => return .error e log

/-- Recursive build function for anything in the Lake build index. -/
def recBuildWithIndex (info : BuildInfo) : FetchM (Job (BuildData info.key)) :=
  match info with
  | .target pkg target => do
    if let some decl := pkg.findTargetDecl? target then
      if h : decl.kind.isAnonymous then
        let key := BuildKey.packageTarget pkg.keyName target
        fetchOrCreate key do
          -- keepreuse2856: rule 9's check before the target's function (plan v117)
          linkCarryCheck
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
          -- keepreuse2856: the store hit of a memoized facet goes through the arm's hook (`fetchOrCreate2856`)
          fetchOrCreate2856 key recFetch
        else
          -- keepreuse2856: rule 9's check before the function of a facet that Lake does not memoize (plan v126)
          linkCarryCheck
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
