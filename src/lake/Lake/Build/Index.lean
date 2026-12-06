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
How a build of the resident Lake process memoizes a target or a facet: from its info and function,
the job to store. `Lake.Resident.Graph` creates each key's job once in a build, and returns a job of
an earlier build where what its function fetched gives the same results.
-/
public structure GraphHook where
  create : (info : BuildInfo) → FetchM (Job (BuildData info.key)) → FetchM (Job (BuildData info.key))

/--
Set by the resident Lake process alone: gives each build (`Workspace.startBuild`) its `GraphHook`.
Unset, a build memoizes each target and facet with its function.
-/
public builtin_initialize graphHook : IO.Ref (Option (BuildContext → BaseIO GraphHook)) ← IO.mkRef none

/-- Recursive build function for anything in the Lake build index. -/
def recBuildWithIndex (hook? : Option GraphHook) (info : BuildInfo) : FetchM (Job (BuildData info.key)) :=
  match info with
  | .target pkg target => do
    if let some decl := pkg.findTargetDecl? target then
      if h : decl.kind.isAnonymous then
        let key := BuildKey.packageTarget pkg.keyName target
        let fetchFn := (decl.targetConfig h).fetchFn pkg
        match hook? with
        | none => fetchOrCreate key fetchFn
        | some hook => fetchOrCreate key (hook.create (.target pkg target) fetchFn)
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
          match hook? with
          | none => fetchOrCreate key recFetch
          | some hook => fetchOrCreate key (hook.create (.facet target kind data facet) recFetch)
        else
          recFetch
      else
        error s!"invalid target '{info}': \
          input target is of kind '{kind}', but facet expects '{config.kind}'"
    else
      error s!"invalid target '{info}': unknown facet '{facet}'"

/-- Recursive build function with memoization. -/
def recFetchWithIndex (hook? : Option GraphHook) : (info : BuildInfo) → RecBuildM (Job (BuildData info.key)) :=
 inline <| recFetchAcyclic (β := (Job <| BuildData ·.key)) BuildInfo.key (recBuildWithIndex hook?)

/--
Run a recursive Lake build using the Lake build index
and a topological / suspending scheduler.
-/
@[inline] public nonrec def FetchT.run (x : FetchT m α) : RecBuildT m α :=
  x.run (recFetchWithIndex none)

/-- `FetchT.run`, with the resident Lake process's hook of the build, if any (`graphHook`). -/
@[inline] public def FetchT.runWith (hook? : Option GraphHook) (x : FetchT m α) : RecBuildT m α :=
  EquipT.run x (recFetchWithIndex hook?)
