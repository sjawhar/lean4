/-
Copyright (c) 2024 Mac Malone. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mac Malone
-/
module

prelude
public import Lake.Build.Info
public import Lake.Build.Store
public import Lake.Build.Context
public import Lake.Config.Module
public import Lake.Util.EquipT
public import Lake.Util.Cycle
import Lake.Build.Infos

/-! # Recursive Building

This module defines Lake's top-level build monad, `FetchM`, used
for performing recursive builds. A recursive build is a build function
which can fetch the results of other (recursive) builds. This is done
using the `fetch` function defined in this module.
-/

namespace Lake

/-- A type alias for `Option Package` that assists monad type class synthesis. -/
public abbrev CurrPackage := Option Package

/-- Run the action `x` with `pkg?` as the current package or no package if `none`. -/
@[inline] public def withCurrPackage? [MonadWithReader CurrPackage m] (pkg? : Option Package) (x : m α): m α :=
  withReader (fun _ => pkg?) x

/-- Run the action `x` with `pkg` as the current package. -/
@[inline] public def withCurrPackage [MonadWithReader CurrPackage m] (pkg : Package) (x : m α): m α :=
  withCurrPackage? pkg x

/-- Get the package of the context (if any). -/
@[inline] public def getCurrPackage? [MonadReaderOf CurrPackage m] : m (Option Package) := read

/--
A recursive build of a Lake build store that may encounter a cycle.

An internal monad. **Not intended for user use.**
-/
public abbrev RecBuildT (m : Type → Type) :=
  ReaderT CurrPackage <| CallStackT BuildKey <| StateRefT' IO.RealWorld BuildStore <| BuildT m

/-- Build cycle error message. -/
public def buildCycleError (cycle : Cycle BuildKey) : String :=
  s!"build cycle detected:\n{formatCycle cycle}"

public instance [Monad m] [MonadError m] : MonadCycleOf BuildKey (RecBuildT m) where
  throwCycle cycle := error (buildCycleError cycle)

/--
A recursive build of a Lake build store that may encounter a cycle.

An internal monad. **Not intended for user use.**
-/
public abbrev RecBuildM := RecBuildT LogIO

/-- Run a recursive build. -/
@[inline] public def RecBuildT.run
  [Monad m] [MonadLiftT (ST IO.RealWorld) m]
  (stack : CallStack BuildKey) (store : BuildStore) (build : RecBuildT m α)
: BuildT m (α × BuildStore) := build none stack |>.run store

/-- Run a recursive build in a fresh build store. -/
@[inline] public def RecBuildT.run'
  [Monad m] [MonadLiftT (ST IO.RealWorld) m] (build : RecBuildT m α)
: BuildT m α := (·.1) <$> build.run {} {}

/-- A build function for any element of the Lake build index. -/
public abbrev IndexBuildFn (m : Type → Type v) :=
  -- `DFetchFn BuildInfo (Job <| BuildData ·.key) m` with less imports
  (info : BuildInfo) → m (Job (BuildData info.key))

/-- A transformer to equip a monad with a build function for the Lake index. -/
public abbrev IndexT (m : Type → Type v) := EquipT (IndexBuildFn RecBuildM) m

/-- The top-level monad transformer for Lake build functions. -/
public abbrev FetchT (m : Type → Type) := IndexT <| RecBuildT m

/-- The top-level monad for Lake build functions. -/
public abbrev FetchM := FetchT LogIO

/-- Construct a `FetchM` monad from its full functional representation. -/
@[inline] public def FetchM.ofFn
  (f : IndexBuildFn RecBuildM → Option Package → CallStack BuildKey →
    IO.Ref BuildStore → BuildContext → Log → BaseIO (EResult Log.Pos Log α))
: FetchM α := .mk fun fetch => fun pkg? stack store ctx => .mk fun log =>
  f fetch pkg? stack store ctx log

/--
Convert a `FetchM` monad to its full functional representation, for Lake's own sites that run it
inline, where live work already holds the context's record.
-/
@[inline] public def FetchM.toFnInline (self : FetchM α) :
  IndexBuildFn RecBuildM → Option Package → CallStack BuildKey →
    IO.Ref BuildStore → BuildContext → Log → BaseIO (EResult Log.Pos Log α)
:= fun fetch pkg? stack store ctx log => self.run fetch pkg? stack store ctx |>.run log

/--
Convert a `FetchM` monad to its full functional representation. The returned action holds a lease on
the context's record while it runs, so a raw task that runs it keeps its fetches connected to the
work that waits on it. A join can outlive the run through the joined record's current life.
-/
@[inline] public def FetchM.toFn (self : FetchM α) :
  IndexBuildFn RecBuildM → Option Package → CallStack BuildKey →
    IO.Ref BuildStore → BuildContext → Log → BaseIO (EResult Log.Pos Log α)
:= fun fetch pkg? stack store ctx log =>
  ctx.storeReservations.lease fun res =>
    self.toFnInline fetch pkg? stack store {ctx with storeReservations := res} log

/-- A cycle that passes through a join, which `guardCycle` cannot see on one call stack. -/
def throwJoinCycle (cycle : List BuildKey) : FetchM α :=
  error (buildCycleError cycle)

def recordEdge (edge : StoreScope → IO.Ref UInt8 → StoreEdge) : FetchM Unit :=
  .ofFn fun fetch pkg? stack store ctx log => do
    let res := ctx.storeReservations
    let some work := res.work? | return .ok () log
    match ← res.recordEdge work (edge res.scope) with
    | none => return .ok () log
    | some cycle => (throwJoinCycle cycle).toFnInline fetch pkg? stack store ctx log

/--
Records that the current work fetched `key`, which a read of the build store served. Every path that
passed `guardCycle` and returns a memoized job without `fetchOrReserve` calls it once.
-/
public def recordFetch (key : BuildKey) : FetchM Unit :=
  recordEdge (.key key)

/--
Records a snapshot hit: it passed no `guardCycle`, so it reaches only the work of the job that it
returned, and only while that job runs.
-/
public def recordSnapshotHit (job : Job α) : FetchM Unit := do
  let snap ← (← getBuildContext).storeReservations.newSnap job.toOpaque
  recordEdge (.snapshot snap)

inductive Reserve (key : BuildKey)
  | stored (job : Job (BuildData key))
  | reserved (work : StoreWork) (promise : IO.Promise (StoreCreationOutcome key))
  | joined (join : ReservationTable.JoinId) (promise : IO.Promise (StoreCreationOutcome key))
  | cycle (keys : List BuildKey)
  deriving Inhabited

/--
Fetches `key`'s job from the build store, or shares one creation of it among the requests that
overlap in time: one request runs `create`, and every other request ends as that creation ended.
-/
public def fetchOrReserve (key : BuildKey) (create : FetchM (Job (BuildData key))) :
    FetchM (Job (BuildData key)) := .ofFn fun fetch pkg? stack store ctx log => do
  let run (x : FetchM (Job (BuildData key))) := x.toFnInline fetch pkg? stack store ctx log
  let res := ctx.storeReservations
  if let some job := (← store.get).get? key then
    return ← run do recordFetch key; return job
  let owner? := res.work?
  -- Made before the lock; a request that joins or finds the job stored drops them.
  let promise : IO.Promise (StoreCreationOutcome key) ← IO.Promise.new
  let fresh ← StoreWork.new 0 key promise
  let decision : Reserve key ← res.locked do
    let stored? := (← store.get).get? key
    let s ← get
    let (u, table) ← StateT.run (m := BaseIO) (σ := ReservationTable.CellTable BuildKey StoreSnap)
      (ReservationTable.reserveM key stored?.isSome (owner?.map (·.id))) s.table
    match stored?, u.value with
    | some job, _ =>
      StoreReservations.keepTable s table
      return .stored job
    | none, .reserved id =>
      let work := {fresh with id}
      let (cells, table) ← (ReservationTable.CellTable.keyCells key).run table
      cells.counts.modify fun (made, accepted) => (made + 1, accepted)
      -- Each write copies the shared state, so the reservation, its record and its key's cells go in one.
      set {s with table, works := s.works.insert id work}
      return .reserved work promise
    | none, .mustJoin target =>
      StoreReservations.keepTable s table
      -- A join's marks, counter rise and search must see what admitted operations queued.
      res.close
      let s ← get
      let some joined ← s.inLife? target
        | return panic! "a reserved key has no record"
      let some promise := joined.promiseOf? key
        | return panic! "a reserved key has no promise"
      let scope ← res.joinScope joined
      let scopeTask? := match scope with
        | .task t => some t
        | _ => none
      res.liveJoins.modify (· + 1)
      if let some owner := owner? then owner.addEdge (res.keyEdge key)
      let j ← StoreReservations.onTable (ReservationTable.joinM (fun r => res.readEdges s r)
        (fun r => StoreReservations.claimEnded s r) (fun r => StoreReservations.jobEnded s r)
        (fun snap => StoreReservations.snapEnded snap) StoreReservations.snapId
        StoreReservations.snapTokens (fun j => StoreReservations.joinLife s j) (fun id => res.token id)
        target stack (owner?.map (·.id)) (scopeTask?.map (·.id)) scope.outlivesOwner)
      match ← res.install j with
      | .error cycle =>
        -- The request gets the error and no longer waits, so its edge stops counting in this step.
        if let some owner := owner? then owner.dropEdge (res.keyEdge key)
        return .cycle cycle
      | .ok id =>
        if let some t := scopeTask? then t.joins.modify (id :: ·)
        modify fun s => {s with joinScopes := s.joinScopes.insert id scope}
        (← StoreReservations.onTable (ReservationTable.CellTable.keyCells key)).counts.modify
          fun (made, accepted) => (made, accepted + 1)
        return .joined id promise
    | none, .stored =>
      return panic! "the reservation table holds a key that the build store lacks"
  match decision with
  | .stored job => run do recordFetch key; return job
  | .cycle keys => run (throwJoinCycle keys)
  | .joined id promise =>
    -- The promise is resolved after the creator releases the lock, so this wait holds no lock.
    let outcome ← IO.wait promise.result!
    if owner?.isNone then
      res.locked do
        res.install (← StoreReservations.onTable (ReservationTable.endJoinM id))
    match outcome with
    | .ok job => return .ok job log
    | .error (pos, clog) => return .error ⟨log.size + pos.val⟩ (log ++ clog)
  | .reserved work promise =>
    let start := log.endPos
    let result ← match ← (owner?.mapM (res.recordEdge · (.key key res.scope))) with
      | some (some cycle) => run (throwJoinCycle cycle)
      | _ =>
        let ctx := {ctx with storeReservations := {res with work? := some work, scope := .creation}}
        create.toFnInline fetch pkg? stack store ctx log
    let result ← match result with
      | .error .. => pure result
      | .ok job log =>
        match ← res.publishJob key work job store with
        | none => pure result
        | some cycle => (throwJoinCycle cycle).toFnInline fetch pkg? stack store ctx log
    match result with
    | .ok job log =>
      -- Resolving runs the promise's sync continuations on this thread, and one may take the lock.
      promise.resolve (.ok job)
      res.leavePublished work job.task
      return .ok job log
    | .error e log =>
      res.locked do
        work.creating.set false
        res.install (← StoreReservations.onTable (ReservationTable.failM key work.id))
      promise.resolve (.error (⟨e.val - start.val⟩, log.takeFrom start))
      res.leave work
      return .error e log

public instance instMonadFetchOrCreate1OfFetchM
  [t : FamilyOut BuildData key α] : MonadFetchOrCreate1Of key (Job α) FetchM where
  fetchOrCreate create := cast (by rw [t.fam_eq]) <|
    fetchOrReserve key (cast (by rw [t.fam_eq]) create)

/-- The reservations made and the joins accepted for `key` in this build, and its live records now. -/
public def reservationCounts (key : BuildKey) : FetchM (Nat × Nat × Nat) :=
  .ofFn fun _ _ _ _ ctx log => do
    let res := ctx.storeReservations
    let counts ← res.locked do
      -- The live records then include no record whose end an admitted settle queued.
      res.close
      let some cells := (← get).table.keys[key]? | return (0, 0, 0)
      let (made, joined) ← cells.counts.get
      return (made, joined, ((← cells.live.get).getD []).length)
    return .ok counts log

/-- The entries in this build's store log now (`StoreReservations.logLength`). -/
public def storeLogLength : FetchM Nat :=
  .ofFn fun _ _ _ _ ctx log => return .ok (← ctx.storeReservations.logLength) log

/-- Fetch the result associated with the info using the Lake build index. -/
@[inline] public def BuildInfo.fetch (self : BuildInfo) [FamilyOut BuildData self.key α] : FetchM (Job α) :=
  .mk fun build => cast (by simp) <| build self

export BuildInfo (fetch)

/--
One snapshot of the build store (a single `ST.Ref.get`). A lookup-only pass over many memoized
facets reads it instead of the shared cell, since each `get` of a multi-threaded ref is two atomic
exchanges on that cell.
-/
@[inline] public def getBuildStoreSnapshot : FetchM BuildStore :=
  .ofFn fun _ _ _ store _ log => return .ok (← store.get) log

/-- The job memoized for `info` in the snapshot `s`, if any. -/
@[inline] public def BuildStore.getInfo?
  (s : BuildStore) (info : BuildInfo) [t : FamilyOut BuildData info.key α]
: Option (Job α) :=
  cast (by rw [t.fam_eq]) (s.get? info.key)

/-- `info.fetch`, served from the snapshot `s` if already memoized there. -/
@[inline] public def fetchFrom
  (s : BuildStore) (info : BuildInfo) [FamilyOut BuildData info.key α]
: FetchM (Job α) := do
  if let some job := s.getInfo? info then
    recordSnapshotHit job
    return job
  else info.fetch

/-- Fetch the result of this facet of a module. -/
public protected def ModuleFacet.fetch (self : ModuleFacet α) (mod : Module) : FetchM (Job α) :=
  fetch <| mod.facetCore self.name
