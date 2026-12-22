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
import Lake.Build.Infos
import Lake.Build.Facets
import Lake.Util.StoreInsts
import Lean.Data.Json.Printer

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
`lake usage-imports verify --scope` sets `LAKE_FETCH_TRACE` to a file when it traces what a target outside the scope
reads: each module one of whose facets a fetch asks for, but for the facets of its source (`input`, `lean`,
`header`, `imports`, `transImports`, `precompileImports`), is appended to it, one per line, as a JSON array of the
components of its name (a number component as a JSON number), which names it exactly whatever its components hold. A
fetch of a module's outputs fetches its imports' in turn, so the file holds every module the build reads the outputs
of.
-/
def traceModuleFetch (target : BuildKey) (facet : Lean.Name) : FetchM Unit := do
  let m? : Option Lean.Name := match target with
    | .module m => some m
    | .packageModule _ m => some m
    | _ => none
  let some m := m? | return
  if facet == Module.inputFacet || facet == Module.leanFacet || facet == Module.headerFacet ||
      facet == Module.importsFacet || facet == Module.transImportsFacet || facet == Module.precompileImportsFacet then
    return
  if let some path ← IO.getEnv "LAKE_FETCH_TRACE" then
    let comps := m.components.map fun
      | .str _ s => Lean.Json.str s
      | .num _ k => Lean.Json.num (Lean.JsonNumber.fromNat k)
      | .anonymous => Lean.Json.null
    let h ← IO.FS.Handle.mk path .append
    h.putStrLn (Lean.Json.arr comps.toArray).compress

/-- Recursive build function for anything in the Lake build index. -/
def recBuildWithIndex (info : BuildInfo) : FetchM (Job (BuildData info.key)) :=
  match info with
  | .target pkg target => do
    if let some decl := pkg.findTargetDecl? target then
      if h : decl.kind.isAnonymous then
        let key := BuildKey.packageTarget pkg.keyName target
        fetchOrCreate key do (decl.targetConfig h).fetchFn pkg
      else
        let kind := ⟨decl.kind, by simp [decl.target_eq_type h]⟩
        let job := Job.pure (kind := kind) <| decl.mkConfigTarget pkg
        return cast (by simp [decl.data_eq_target h]) job
    else
      error s!"invalid target '{info}': target not found in package"
  | .facet target kind data facet => do
    traceModuleFetch target facet
    if let some config := (← getWorkspace).findFacetConfig? facet then
      if h : config.kind = kind then
        let recFetch := config.fetchFn <| cast (by simp [h]) data
        if config.memoize then
          let key := BuildKey.facet target facet
          fetchOrCreate key recFetch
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
