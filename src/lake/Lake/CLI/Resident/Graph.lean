/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Index
import Lake.Build.InitFacets
import Lake.Config.Monad
import Lake.Config.Workspace
import Lake.CLI.Resident.State
import Lake.CLI.Resident.Fingerprint
import Init.System.Promise
import Lean.Data.PersistentHashMap
import Std.Data.HashMap
import Std.Data.HashSet
import Std.Sync.Mutex

/-! # The build graph that the resident Lake process keeps

From one build to the next, the resident process keeps the job of each derived facet
(`Lake.Resident.facetClass`) with the keys that its function fetched and the fingerprint of each
result (`Lake.Resident.Fingerprint`). At a later fetch of the facet, the kept job fetches those keys
again, in their order, and returns its result where each gives a result with the same fingerprint;
else it runs the facet's function as `lake build` does. The facets that touch files run at each
build, so a kept job is checked against what they find then.
-/

open System Lean

namespace Lake.Resident

/-- A key that a facet's function fetched, with the fingerprint of the result. -/
structure Dep where
  info : BuildInfo
  fp : UInt64

/-- The job of a derived facet in a build, with what its function fetched. -/
structure KeptEntry where
  info : BuildInfo
  /-- Done: the result, caption and data kind that a later build returns. -/
  job : Job (BuildData info.key)
  deps : Array Dep
  /-- The fingerprint of its result, where its type has one. -/
  fp? : Option UInt64

/-- A fetch of a facet's function: the key, and the job the fetch gave. -/
abbrev Fetched := (info : BuildInfo) × Job (BuildData info.key)

/-- A run of a facet's function in a build. -/
structure Ran where
  info : BuildInfo
  job : Job (BuildData info.key)
  /-- What it fetched, the last first; `none` where its job is not kept: a fetch failed, or the
  function logged outside its job. -/
  fetched : IO.Ref (Option (List Fetched))

/-- What a build did at the fetch of a derived facet. -/
inductive BuildRecord where
  | kept (entry : KeptEntry)
  | ran (ran : Ran)

/-- The graph that the last builds left. -/
structure GraphState where
  entries : Std.HashMap BuildKey KeptEntry := {}
  /-- The settings that derived facets read in its builds (`derivedView`). -/
  view : String := ""

/-- A build's part of the graph. -/
structure BuildState where
  /-- The jobs of earlier builds, where derived facets read this build's settings in them. -/
  graph : Std.HashMap BuildKey KeptEntry
  view : String
  /-- The facets whose jobs this build keeps (`keptFacets`). -/
  kept : NameSet
  /-- The fingerprints of this build's results (`BuildState.fpOf`). -/
  fps : Shards 64 (PHashMap BuildKey UInt64)
  records : Shards 64 (List BuildRecord)
  /-- The job of each key's first creation in this build (`BuildState.claim`); `none` where it failed. -/
  claims : Shards 64 (DPHashMap BuildKey fun k => IO.Promise (Option (Job (BuildData k))))

/--
The settings that derived facets read: the fields of `BuildConfig` and `Lake.Env` that
`buildConfigFields` and `lakeEnvFields` class `derived`. A build whose settings differ keeps no job of
the graph.
-/
def derivedView (ctx : BuildContext) : String :=
  s!"{ctx.oldMode} {ctx.trustHash} {ctx.macosxDeploymentTarget?} {ctx.workspace.lakeEnv.usageCutoff}\n\
    {repr ctx.leanOptOverrides}"

private unsafe def sameObjImpl {α : Type} (a b : α) : Bool :=
  ptrAddrUnsafe a == ptrAddrUnsafe b

/-- Whether `a` and `b` are one object. -/
@[implemented_by sameObjImpl] opaque sameObj {α : Type} (a b : α) : Bool

/-- The derived facets whose jobs the graph does not keep, with the reason. -/
def notKept : Array (Name × String) := #[
  (`module.setup, "its function reads the build store (`getBuildStoreSnapshot`) and the build's usage \
    facts, which no fetch records")
]

/-- The derived facets whose jobs a build of `ws` keeps: memoized, with Lake's own function (a lakefile
can declare a facet of the same name). -/
def keptFacets (ws : Workspace) : NameSet :=
  facetClass.foldl (init := {}) fun s (name, cls) =>
    if (cls matches .derived) && !notKept.any (·.1 == name) then
      match ws.findFacetConfig? name, initFacetConfigs.get? name with
      | some cfg, some init => if cfg.memoize && sameObj cfg init then s.insert name else s
      | _, _ => s
    else s

@[inline] def facetOf? : BuildInfo → Option Name
  | .facet _ _ _ facet => some facet
  | .target .. => none

/-- The module of a module facet's key. -/
def moduleOf? : BuildKey → Option BuildKey
  | .facet t@(.packageModule ..) _ | .facet t@(.module _) _ => some t
  | _ => none

/--
Whether a kept job of `key` waits for the job of `dep`, and compares its result, before it fetches the
next key. Lake's derived facets wait, before a later fetch, only for facets of their own module and for
keys that are not a module's (a library's `extraDep`, which runs `needs` before a source is read); they
fetch other modules' facets side by side, so a kept job does too.
-/
def awaits (key dep : BuildKey) : Bool :=
  match moduleOf? dep with
  | some mod => moduleOf? key == some mod
  | none => true

def canceledResult : JobResult α :=
  .error 0 {log := Log.empty.push (.trace "canceled after earlier build failure"), canceled := true}

@[inline] def fetchDep (dep : BuildInfo) : FetchM (Job (BuildData dep.key)) :=
  .mk fun fetch => fetch dep

namespace BuildState

def addRecord (b : BuildState) (key : BuildKey) (r : BuildRecord) : BaseIO Unit :=
  (b.records.get (hash key)).atomically (modify (r :: ·))

def noteFp (b : BuildState) (key : BuildKey) (fp : UInt64) : BaseIO Unit :=
  (b.fps.get (hash key)).atomically (modify (·.insert key fp))

/-- The fingerprint of the result of `job`, which is done: computed once in a build, by key. -/
def fpOf (b : BuildState) (info : BuildInfo) (job : Job (BuildData info.key)) : BaseIO (Option UInt64) := do
  let key := info.key
  let shard := b.fps.get (hash key)
  if let some fp := (← shard.atomically get).find? key then
    return some fp
  let some fp := Fingerprint.ofJob info job | return none
  shard.atomically (modify (·.insert key fp))
  return some fp

/--
Runs the facet's function as `lake build` does, and records what it fetches (`Ran`) through the fetch
function it runs with, which the jobs it spawns keep. A function that logs outside its job (its fetcher
gets the entries) or whose fetch fails is not kept, nor is it where `keep` is false.
-/
def run (b : BuildState) (info : BuildInfo) (fn : FetchM (Job (BuildData info.key))) (keep := true) :
    FetchM (Job (BuildData info.key)) :=
  .ofFn fun fetch pkg? stack store ctx log => do
    let fetched : IO.Ref (Option (List Fetched)) ← IO.mkRef (if keep then some [] else none)
    let record : IndexBuildFn RecBuildM := fun dep => do
      try
        let job ← fetch dep
        fetched.modify (·.map (⟨dep, job⟩ :: ·))
        return job
      catch e =>
        fetched.set none
        throw e
    match ← fn.toFn record pkg? stack store ctx log with
    | .ok job log' =>
      if log'.size > log.size then fetched.set none
      b.addRecord info.key (.ran {info, job, fetched})
      return .ok job log'
    | .error e log' => return .error e log'

end BuildState

/-- A kept job of `info` in a build: its entry, and what its fetch had. -/
structure KeptRun (info : BuildInfo) where
  b : BuildState
  entry : KeptEntry
  /-- The entry's job: its result, caption and data kind. -/
  job : Job (BuildData info.key)
  /-- The facet's function. -/
  fn : FetchM (Job (BuildData info.key))
  fetch : IndexBuildFn RecBuildM
  pkg? : Option Package
  stack : CallStack BuildKey
  store : IO.Ref BuildStore
  ctx : BuildContext

/-- Where a kept job's running segment (`KeptRun.advance`) ends. -/
inductive KeptStep where
  /-- Waits for `task`, then goes on from the `i`th key: compares `check?`, fetches the rest, then
  compares `pending`. -/
  | wait (task : OpaqueJobTask) (i : Nat) (pending : Array (UInt64 × Fetched))
    (check? : Option (UInt64 × Fetched)) (log : Log)
  /-- A result differs or a fetch failed: runs the facet's function. -/
  | run (log : Log)
  /-- Each result is the recorded one. -/
  | keep

instance : Inhabited KeptStep := ⟨.keep⟩

namespace KeptRun

def canceled (r : KeptRun info) : BaseIO Bool :=
  match r.ctx.cancelTk? with
  | some tk => tk.isSet
  | none => pure false

/-- The fingerprint comparison of a fetched key whose job is done. -/
def compare (r : KeptRun info) (fp : UInt64) (f : Fetched) : BaseIO Bool :=
  return (← r.b.fpOf f.1 f.2) == some fp

/--
A kept job's running segment: compares each result it has, and fetches the recorded keys from the
`i`th on, until it must wait for a job (`KeptStep.wait`), a result differs or a fetch fails
(`KeptStep.run`), or each result is the recorded one (`KeptStep.keep`). `log` holds what its fetches
logged outside their jobs.
-/
partial def advance (r : KeptRun info) (i : Nat) (pending : Array (UInt64 × Fetched))
    (check? : Option (UInt64 × Fetched)) (log : Log) : BaseIO KeptStep := do
  if let some (fp, f) := check? then
    unless ← r.compare fp f do return .run log
  if h : i < r.entry.deps.size then
    let dep := r.entry.deps[i]
    match ← (fetchDep dep.info).toFn r.fetch r.pkg? r.stack r.store r.ctx log with
    | .error .. => return .run log
    | .ok job log' =>
      let f : Fetched := ⟨dep.info, job⟩
      if awaits info.key dep.info.key then
        if ← IO.hasFinished job.task then
          r.advance (i + 1) pending (some (dep.fp, f)) log'
        else
          return .wait job.task.toOpaque (i + 1) pending (some (dep.fp, f)) log'
      else
        r.advance (i + 1) (pending.push (dep.fp, f)) none log'
  else
    for h : j in [0:pending.size] do
      let (fp, f) := pending[j]
      unless ← IO.hasFinished f.2.task do
        return .wait f.2.task.toOpaque i (pending.extract j pending.size) none log
      unless ← r.compare fp f do return .run log
    return if log.isEmpty then .keep else .run log

/-- A kept job's last running segment: registers it in this build's graph and gives its result. -/
def register (r : KeptRun info) : BaseIO (JobTask (BuildData info.key)) := do
  if ← r.canceled then return .pure canceledResult
  r.b.addRecord info.key (.kept r.entry)
  if let some fp := r.entry.fp? then r.b.noteFp info.key fp
  return r.job.task

/-- Runs the facet's function in the kept job, as at its fetch. What the fetches logged outside their
jobs (`log`) goes first in the job's log. -/
def fallback (r : KeptRun info) (log : Log) : BaseIO (JobTask (BuildData info.key)) := do
  match ← (r.b.run info r.fn (keep := log.isEmpty)).toFn r.fetch r.pkg? r.stack r.store r.ctx log with
  | .ok job log =>
    return if log.isEmpty then job.task else job.task.map (sync := true) (·.prependLog log)
  | .error _ log =>
    return .pure (.error 0 {log, canceled := ← isCanceledFetch r.ctx.cancelTk? log})

/--
Runs `advance` from the `i`th key, and again after each wait. Each later segment is a task of the
thread pool at the priority of `Job.bindM`'s continuations, never a `sync` one: a segment fetches,
and a facet's function can wait in its fetch (`LeanLib.recCollectLocalModules`), which the pool
answers with another worker only for a task of its own.
-/
partial def resume (r : KeptRun info) (i : Nat) (pending : Array (UInt64 × Fetched))
    (check? : Option (UInt64 × Fetched)) (log : Log) : BaseIO (JobTask (BuildData info.key)) := do
  match ← r.advance i pending check? log with
  | .wait task i pending check? log =>
    BaseIO.bindTask task (prio := .max) fun _ => do
      if ← r.canceled then return .pure canceledResult
      r.resume i pending check? log
  | .run log => r.fallback log
  | .keep => r.register

end KeptRun

namespace BuildState

/-- The job of a kept facet whose entry is `entry`: the entry's job where what it fetched gives the
same results, else the facet's function's. -/
def keptJob (b : BuildState) (info : BuildInfo) (job : Job (BuildData info.key)) (entry : KeptEntry)
    (fn : FetchM (Job (BuildData info.key))) : FetchM (Job (BuildData info.key)) :=
  .ofFn fun fetch pkg? stack store ctx log => do
    let r : KeptRun info := {b, entry, job, fn, fetch, pkg?, stack, store, ctx}
    return .ok {job with task := ← r.resume 0 #[] none {}} log

/--
Creates the job of `info` once in this build. `fetchOrCreate` reads the store before it creates a job
and writes it after, so threads that fetch one key at once each create it, and a job that registers
itself runs and is reported once for each; kept jobs fetch from many threads at once. A later creator
waits for the first one's job and takes it, or creates its own where the first one's failed.
-/
def claim (b : BuildState) (info : BuildInfo) (mk : FetchM (Job (BuildData info.key))) :
    FetchM (Job (BuildData info.key)) :=
  .ofFn fun fetch pkg? stack store ctx log => do
    let promise ← IO.Promise.new
    let first? ← (b.claims.get (hash info.key)).atomically do
      if let some p := (← get).get? info.key then
        return some p
      modify (·.insert info.key promise)
      return none
    if let some p := first? then
      if let some (some job) ← IO.wait p.result? then
        return .ok job log
      return ← mk.toFn fetch pkg? stack store ctx log
    match ← mk.toFn fetch pkg? stack store ctx log with
    | .ok job log' => promise.resolve (some job); return .ok job log'
    | .error e log' => promise.resolve none; return .error e log'

/-- The job to store at the first fetch of a target or a facet in this build (`GraphHook.create`). -/
def create (b : BuildState) (info : BuildInfo) (fn : FetchM (Job (BuildData info.key))) :
    FetchM (Job (BuildData info.key)) :=
  b.claim info <| match facetOf? info with
  | some facet =>
    if b.kept.contains facet then
      match b.graph[info.key]? with
      | some e =>
        if h : e.info.key = info.key then b.keptJob info (cast (by rw [h]) e.job) e fn
        else b.run info fn
      | none => b.run info fn
    else fn
  | none => fn

/-- The entry of a run of a facet's function, where its job and each job it fetched are done, its job
succeeded, and each result has a fingerprint. -/
def entry? (b : BuildState) (ran : Ran) : BaseIO (Option KeptEntry) := do
  let some fetched ← ran.fetched.get | return none
  unless ← IO.hasFinished ran.job.task do return none
  unless ran.job.task.get matches .ok .. do return none
  let mut deps : Array Dep := #[]
  let mut seen : Std.HashSet BuildKey := {}
  for f in fetched.reverse do
    if seen.contains f.1.key then continue
    seen := seen.insert f.1.key
    unless ← IO.hasFinished f.2.task do return none
    let some fp ← b.fpOf f.1 f.2 | return none
    deps := deps.push {info := f.1, fp}
  return some {info := ran.info, job := ran.job, deps, fp? := ← b.fpOf ran.info ran.job}

end BuildState

def beginBuild (state : IO.Ref GraphState) (pending : IO.Ref (Array BuildState)) (ctx : BuildContext) :
    BaseIO GraphHook := do
  let view := derivedView ctx
  let s ← state.get
  let b : BuildState := {
    graph := if s.view == view then s.entries else {}
    view, kept := keptFacets ctx.workspace
    fps := ← Shards.new 64 {}, records := ← Shards.new 64 [], claims := ← Shards.new 64 {}
  }
  pending.modify (·.push b)
  return {create := b.create}

def countKept (pending : IO.Ref (Array BuildState)) : BaseIO Nat := do
  let mut mods : Std.HashSet BuildKey := {}
  for b in ← pending.get do
    for shard in b.records.shards do
      for r in ← shard.atomically get do
        if let .kept e := r then
          if let some mod := moduleOf? e.info.key then
            mods := mods.insert mod
  return mods.size

def commitBuilds (state : IO.Ref GraphState) (pending : IO.Ref (Array BuildState)) : BaseIO Unit := do
  for b in ← pending.modifyGet ((·, #[])) do
    let mut entries : Std.HashMap BuildKey KeptEntry := {}
    let mut fetched : Std.HashSet BuildKey := {}
    for shard in b.records.shards do
      for r in ← shard.atomically get do
        match r with
        | .kept e =>
          fetched := fetched.insert e.info.key
          entries := entries.insert e.info.key e
        | .ran ran =>
          fetched := fetched.insert ran.info.key
          if let some e ← b.entry? ran then
            entries := entries.insert ran.info.key e
    let s ← state.get
    if s.view == b.view then
      for (key, e) in s.entries do
        unless fetched.contains key do
          entries := entries.insert key e
    state.set {entries, view := b.view}

/-- The build graph that the resident process keeps (`Graph.new`). -/
public structure Graph where
  /-- Begins a build: what its fetches of memoized facets go through (`Lake.graphHook`). -/
  begin : BuildContext → BaseIO GraphHook
  /-- How many modules have a derived facet's job from the kept graph in the builds since the last
  `commit`. -/
  keptModules : BaseIO Nat
  /-- Makes the builds since the last `commit` the graph: the jobs they kept or ran, and the jobs of
  keys they did not fetch. -/
  commit : BaseIO Unit
  /-- Drops the graph, as for a workspace loaded again. -/
  drop : BaseIO Unit

public def Graph.new : BaseIO Graph := do
  let state ← IO.mkRef ({} : GraphState)
  let pending ← IO.mkRef (#[] : Array BuildState)
  return {
    begin := beginBuild state pending
    keptModules := countKept pending
    commit := commitBuilds state pending
    drop := state.set {}
  }

end Lake.Resident
