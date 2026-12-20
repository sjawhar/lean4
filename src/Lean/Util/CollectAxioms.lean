/-
Copyright (c) 2020 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module

prelude
public import Lean.MonadEnv
import Lean.OriginalConstKind
public import Lean.CoreM
import Lean.Util.LakePath
import Lean.Util.Path
import Lean.Data.Json
import Init.Data.String.Search

namespace Lean

/-- Result of `collectAxiomsCore` and `collectAxiomsManyCore`. -/
public structure CollectedAxioms where
  /-- Axioms found in the loaded part of the constant's dependencies, sorted. -/
  axioms : Array Name := #[]
  /--
  Imported constants the constant depends on whose bodies are not loaded, sorted: under the module
  system, imported theorems and non-exposed definitions are represented as axioms. The axioms such
  constants depend on cannot be collected from the current environment.
  -/
  unresolved : Array Name := #[]
  deriving Inhabited

namespace CollectAxioms

structure Context where
  env : Environment
  /-- Do not inspect imported declarations other than axioms. -/
  localOnly : Bool := false
  /--
  Final results of imported constants from earlier walks over the same imports (`runShared`). They
  are used only for names that are not local constants.
  -/
  shared : NameMap CollectedAxioms := {}

structure State where
  /-- Cache mapping constants to their final dependencies. -/
  seen       : NameMap CollectedAxioms := {}
  /-- Axioms accumulated for the current constant being processed. -/
  axioms     : NameSet := {}
  /-- Constants without loaded body accumulated for the current constant being processed. -/
  unresolved : NameSet := {}
  /-- Visit index of each constant on `stack`. -/
  index      : NameMap Nat := {}
  /--
  Visited constants whose dependency cycle has not been completed yet, in visit order. Their
  results are not final until the walk returns to the first constant of the cycle.
  -/
  stack      : Array Name := #[]
  /-- Lowest index of a constant on `stack` reached from the current constant. -/
  lowlink    : Nat := 0

abbrev M := ReaderT Context $ StateM State

def runM (env : Environment) (x : M α) (localOnly := false) : α :=
  x.run { env, localOnly } |>.run' {}

/--
Final results of imported constants, for one import set (identified by its imported-constants view)
and one `localOnly` value. `recorded` says whether usage reads were recorded while these results
were walked; usage recording is never switched off.
-/
structure SharedResults where
  consts : ImportedConsts ConstantInfo
  localOnly : Bool
  recorded : Bool
  results : NameMap CollectedAxioms

/-- Results shared by the walks of this process, newest import set first. -/
builtin_initialize sharedResultsRef : IO.Ref (List SharedResults) ← IO.mkRef []

def insertArray (s : NameSet) (axs : Array Name) : NameSet :=
  axs.foldl (init := s) fun acc ax => acc.insert ax

/--
Collect axioms reachable from constant `c`. Results are cached in `State.seen`.

When processing a constant not found in the cache, the function temporarily clears the
accumulators, recurses into the constant's dependencies, and merges the collected names back.
Dependency cycles (e.g., inductives ↔ constructors) are handled as in Tarjan's strongly connected
components algorithm: all constants of a cycle depend on the same axioms, which are known and
cached once the walk returns to the first constant of the cycle.
-/
partial def collect (c : Name) : M Unit := do
  let { env, localOnly, shared } ← read
  let s ← get
  if let some r := s.seen.find? c then
    modify fun s => { s with
      axioms     := insertArray s.axioms r.axioms
      unresolved := insertArray s.unresolved r.unresolved
    }
    return
  if let some i := s.index.find? c then
    -- `c` is part of a cycle still being walked; its dependencies reach the accumulators of the
    -- cycle's first constant through the walk in progress.
    modify fun s => { s with lowlink := min s.lowlink i }
    return
  if !env.checked.get.constants.map₂.contains c then
    if let some r := shared.find? c then
      modify fun s => { s with
        seen       := s.seen.insert c r
        axioms     := insertArray s.axioms r.axioms
        unresolved := insertArray s.unresolved r.unresolved
      }
      return
  -- Recurse: temporarily clear the accumulators to isolate this constant's contribution.
  let savedAxioms := s.axioms
  let savedUnresolved := s.unresolved
  let savedLowlink := s.lowlink
  let idx := s.stack.size
  modify fun s => { s with
    axioms := {}, unresolved := {}, lowlink := idx
    index := s.index.insert c idx, stack := s.stack.push c
  }
  let collectExpr (e : Expr) : M Unit := e.getUsedConstants.forM collect
  -- Take constants from the kernel env, which may differ from the elab env for (async) errors.
  let info? := env.checked.get.find? c
  let info? :=
    if localOnly && (env.getModuleIdxFor? c).isSome && !(info? matches some (.axiomInfo _)) then
      none
    else info?
  match info? with
  | some (.axiomInfo v)  =>
      -- An imported axiom of another original kind is a declaration whose body is not loaded.
      -- Declarations of the current module rejected by the kernel are such axioms as well, but
      -- there is nothing further to resolve for them.
      if (env.getModuleIdxFor? c).isSome && !(getOriginalConstKind? env c matches some .axiom) then
        modify fun s => { s with unresolved := s.unresolved.insert c }
      else
        modify fun s => { s with axioms := s.axioms.insert c }
      collectExpr v.type
  | some (.defnInfo v)   => collectExpr v.type *> collectExpr v.value
  | some (.thmInfo v)    => collectExpr v.type *> collectExpr v.value
  | some (.opaqueInfo v) => collectExpr v.type *> collectExpr v.value
  | some (.quotInfo _)   => pure ()
  | some (.ctorInfo v)   => collectExpr v.type
  | some (.recInfo v)    => collectExpr v.type
  | some (.inductInfo v) => collectExpr v.type *> v.ctors.forM collect
  | none                 => pure ()
  let s ← get
  let result : CollectedAxioms := {
    axioms     := s.axioms.toArray.qsort Name.lt
    unresolved := s.unresolved.toArray.qsort Name.lt
  }
  if s.lowlink == idx then
    -- `c` is the first constant of its cycle (if any): the result is final for all its members.
    let members := s.stack.extract idx
    modify fun s => { s with
      seen  := members.foldl (init := s.seen) (·.insert · result)
      index := members.foldl (init := s.index) (·.erase ·)
      stack := s.stack.shrink idx
    }
  modify fun s => { s with
    axioms     := insertArray savedAxioms result.axioms
    unresolved := insertArray savedUnresolved result.unresolved
    lowlink    := min savedLowlink s.lowlink
  }

/-- Collect axioms for `c` and return its result from the cache. -/
def collectAndGet (c : Name) : M CollectedAxioms := do
  collect c
  let some r := (← get).seen.find? c | panic! s!"collectAndGet: '{c}' not in seen after collect"
  return r

@[noinline] unsafe def runSharedUnsafe (env : Environment) (x : M α) (localOnly := false) : α :=
  unsafeBaseIO do
    -- Which earlier call walked an imported constant must not change this thread's heartbeats.
    let heartbeats ← IO.getNumHeartbeats
    let kenv := env.checked.get
    let consts := kenv.constants.map₁
    let recorded := usageReadsEnabled () || (← usageRecordingEnabled)
    let usable := !env.header.moduleNames.isEmpty
    let sameKey (e : SharedResults) :=
      ptrEq e.consts consts && e.localOnly == localOnly && e.recorded == recorded
    let shared := if usable then
        ((← sharedResultsRef.get).find? sameKey).map (·.results) |>.getD {}
      else {}
    let (a, s) := (x.run { env, localOnly, shared }).run {}
    if usable then
      -- A name that is a local constant now can be rolled back and declared again differently.
      let fresh := s.seen.foldl (init := shared) fun m n r =>
        if kenv.constants.map₂.contains n then m else m.insert n r
      sharedResultsRef.modify fun es =>
        let old := (es.find? sameKey).map (·.results) |>.getD {}
        let results := fresh.foldl (init := old) fun m n r => m.insert n r
        { consts, localOnly, recorded, results } :: (es.filter (!sameKey ·)).take 3
    IO.setNumHeartbeats heartbeats
    return a

/--
`runM`, reusing and extending the final results of imported constants that earlier walks over the
same imported-constants view, `localOnly` value and usage-recording state computed. Local constants
are always walked again, as commands can roll them back and declare them anew.
-/
@[implemented_by runSharedUnsafe]
def runShared (env : Environment) (x : M α) (localOnly := false) : α :=
  runM env x localOnly

end CollectAxioms

/--
Collects the axioms used by a constant as far as they can be determined from the current
environment, without consulting data of imported modules that is not loaded.

With `localOnly`, imported declarations other than axioms are not inspected at all, which avoids
walking the potentially large dependency closure in imported modules.
-/
public def collectAxiomsCore [Monad m] [MonadEnv m] (constName : Name) (localOnly := false) :
    m CollectedAxioms := do
  let env := (← getEnv).setExporting false
  return CollectAxioms.runShared env (localOnly := localOnly) do
    CollectAxioms.collectAndGet constName

/--
Collects the axioms and unresolved dependencies of each constant in `constNames`, in input order.

Shares one dependency-walk state, including its cache of completed dependencies, across all input
constants, and reuses imported results as `collectAxiomsCore` does. Each result equals
`collectAxiomsCore` on that constant with the same `localOnly` value;
in particular, unresolved dependencies are retained separately for each constant.
-/
public def collectAxiomsManyCore [Monad m] [MonadEnv m] (constNames : Array Name)
    (localOnly := false) : m (Array (Name × CollectedAxioms)) := do
  let env := (← getEnv).setExporting false
  return CollectAxioms.runShared env (localOnly := localOnly) do
    constNames.mapM fun c => return (c, ← CollectAxioms.collectAndGet c)

namespace CollectAxioms

/-- Request to `lake collect-axioms`. -/
public structure Request where
  /-- The direct imports of the requesting module. -/
  imports : Array Import
  searchPath : Array System.FilePath
  /-- The imported constants to collect the axioms of. -/
  consts : Array Name
  deriving ToJson, FromJson

/--
Implementation of `lake collect-axioms`: imports the modules of the request with all private data,
locating them via `importArts` and otherwise the search path, and returns the axioms of each
requested constant.
-/
public def handleRequest (req : Request) (importArts : NameMap ImportArtifacts) :
    IO (Array (Array Name)) := do
  searchPathRef.set req.searchPath.toList
  let env ← importModules req.imports {} (level := .private) (arts := importArts)
    (loadExts := false)
  let results := runM env do
    req.consts.mapM collectAndGet
  return results.map (·.axioms)

/-- Axioms of imported constants computed by `lake collect-axioms`, for the given imports. -/
builtin_initialize resolvedRef : IO.Ref (Array Import × NameMap (Array Name)) ←
  IO.mkRef (#[], {})

/--
Collects the axioms of imported constants whose bodies are not loaded by running
`lake collect-axioms` on the private data of the imported modules.
-/
def resolveImported (env : Environment) (fileName : String) (inServer : Bool)
    (consts : Array Name) : IO (Array Name) := do
  let imports := env.header.imports
  let (cachedImports, cached) ← resolvedRef.get
  -- `imports` should not change within a single worker process but let's just be safe in case of
  -- any other callers.
  let mut cached := if cachedImports == imports then cached else {}
  let missing := consts.filter (!cached.contains ·)
  unless missing.isEmpty do
    let req : Request := {
      imports
      searchPath := (← searchPathRef.get).toArray
      consts := missing
    }
    -- The descriptor of the build lock that a Lake build passed this compile (`LAKE_BUILD_LOCK_FD`, close-on-exec since
    -- this process started), passed to `lake collect-axioms` alone, which reads the import artifacts under the lock.
    let lockFd? := (← IO.getEnv "LAKE_BUILD_LOCK_FD").bind (·.toNat?) |>.filter (· < UInt32.size)
    let out ← IO.Process.output (input? := (toJson req).compress ++ "\n") {
      cmd := (← determineLakePath).toString
      -- This query should neither build nor download anything.
      args := #["collect-axioms", fileName, "--no-build", "--no-cache"]
      inheritFds := lockFd?.elim #[] (#[·.toUInt32])
    }
    match out.exitCode with
    | 0 => pure ()
    | 3 => throw <| .userError <| "imports are out of date and must be rebuilt" ++
        if inServer then "; use the \"Restart File\" command in your editor." else ""
    | _ => throw <| .userError s!"`lake collect-axioms` failed:\n{out.stderr}\n\
        Use `lake check` to check the axioms used by the project instead."
    let results : Array (Array Name) ← IO.ofExcept <| Json.parse out.stdout >>= fromJson?
    unless results.size == missing.size do
      throw <| .userError "`lake collect-axioms` returned an unexpected number of results"
    for c in missing, axs in results do
      cached := cached.insert c axs
    resolvedRef.set (imports, cached)
  return consts.flatMap (cached.getD · #[])

end CollectAxioms

/--
How `collectAxioms` handles imported declarations whose bodies are not loaded, such as imported
theorems under the module system.
-/
public inductive CollectAxioms.OnUnresolved where
  /-- Throw an error. -/
  | error
  /--
  Collect their axioms by running `lake collect-axioms`, which loads the private data of the
  imported modules in a separate process. This requires that data to be available and, in a Lake
  project, the imports to be up to date.

  The result may only be reported to the user, as `#print axioms` does, and must not influence
  elaboration: Lake does not rebuild a module when the proofs of its imports change, so anything
  derived from the result would not be invalidated.
  -/
  | interactive
  /-- Leave out their axioms. -/
  | ignore
  deriving Inhabited, BEq

def CollectAxioms.finish [Monad m] [MonadEnv m] [MonadLog m] [MonadOptions m]
    [MonadLiftT IO m] (constName : Name) (result : CollectedAxioms)
    (onUnresolved : CollectAxioms.OnUnresolved) : m (Array Name) := do
  let { axioms, unresolved } := result
  if unresolved.isEmpty then
    return axioms
  match onUnresolved with
  | .ignore => return axioms
  | .error =>
    let shown := unresolved[:5].toArray.toList
    let more := if unresolved.size > 5 then s!" and {unresolved.size - 5} more" else ""
    (throw <| .userError s!"cannot collect the axioms of '{constName}': it depends on \
      imported declarations whose bodies are not loaded, {shown}{more}. Pass \
      `onUnresolved := .interactive` to collect their axioms via `lake collect-axioms` for \
      display, or `onUnresolved := .ignore` to leave them out." : IO Unit)
  | .interactive => pure ()
  let env ← getEnv
  let fileName ← getFileName
  let inServer := Elab.inServer.get (← getOptions)
  let resolved ← (show IO _ from
    try
      CollectAxioms.resolveImported env fileName inServer unresolved
    catch e =>
      throw <| .userError s!"failed to collect the axioms of imported declarations: {e}")
  let all := resolved.foldl (init := axioms.foldl (·.insert ·) ({} : NameSet)) (·.insert ·)
  return all.toArray.qsort Name.lt

/--
Collects all axioms transitively used by a constant.

Under the module system, the proofs and non-exposed bodies of imported declarations are not
loaded. `onUnresolved` determines what happens if the constant depends on such declarations.
-/
public def collectAxioms [Monad m] [MonadEnv m] [MonadLog m] [MonadOptions m] [MonadLiftT IO m]
    (constName : Name) (onUnresolved : CollectAxioms.OnUnresolved := .error) : m (Array Name) := do
  CollectAxioms.finish constName (← collectAxiomsCore constName) onUnresolved

/--
Collects all axioms transitively used by each constant in `constNames`, in input order.

Shares one dependency-walk state, including its cache of completed dependencies, across all input
constants, and reuses imported results as `collectAxiomsCore` does. Each result equals
`collectAxioms` on that constant with the same `onUnresolved` value.
An unresolved dependency raises the same error by default, for the first affected input constant.
The `.ignore` and `.interactive` policies behave as in `collectAxioms`.
-/
public def collectAxiomsMany [Monad m] [MonadEnv m] [MonadLog m] [MonadOptions m] [MonadLiftT IO m]
    (constNames : Array Name) (onUnresolved : CollectAxioms.OnUnresolved := .error) :
    m (Array (Name × Array Name)) := do
  let env := (← getEnv).setExporting false
  let results := CollectAxioms.runShared env do
    constNames.mapM CollectAxioms.collectAndGet
  let mut out := Array.mkEmpty constNames.size
  for c in constNames, result in results do
    out := out.push (c, ← CollectAxioms.finish c result onUnresolved)
  return out

end Lean
