import Lake

/-!
LINUX-3839: a request whose section of the table's lock follows a creation's publication finds the
creation's job in the build store, since `publishJob` inserts the job in the same section that releases
the reservation. `run` is one trial: creation C of `held` returns while a section U of the lakefile
holds the table's lock, so C's publication waits for the lock; a second request O of `held` reads the
store, which lacks the job, and waits for the lock behind C; a task T then empties the store's slot for
a while (`IO.Ref.modify` with `dbgSleep`), and U leaves the lock. C's section runs, then O's, and both
reach the store's slot while T holds it. `run` fails if `held` was created twice.
-/

open Lake DSL

package storeOnceWindow

def gatePath (name : String) : IO System.FilePath := do
  let some dir ← IO.getEnv "STORE_ONCE_GATE_DIR"
    | throw <| IO.userError "STORE_ONCE_GATE_DIR is not set"
  return System.FilePath.mk dir / name

def signal (name : String) : IO Unit := do
  IO.FS.writeFile (← gatePath name) ""

def nextCreation : IO Nat := do
  let mut n := 1
  while true do
    try
      discard <| IO.FS.Handle.mk (← gatePath s!"creation-{n}") .writeNew
      return n
    catch e =>
      match e with
      | .alreadyExists .. => n := n + 1
      | _ => throw e
  return n

def creations : IO Nat := do
  let mut n := 0
  while ← (← gatePath s!"creation-{n + 1}").pathExists do n := n + 1
  return n

-- `IO.sleep` keeps its pool worker, while a pool task blocked in `IO.wait` lets the task manager
-- start another; so each latch polls on a dedicated thread and its caller waits for it.
def onDedicated (loop : IO α) : IO α := do
  match ← IO.wait (← IO.asTask (prio := .dedicated) loop) with
  | .ok a => return a
  | .error e => throw e

def waitGate (name : String) : IO Unit := onDedicated do
  let path ← gatePath name
  let start ← IO.monoMsNow
  while !(← path.pathExists) do
    if (← IO.monoMsNow) - start ≥ 60000 then
      throw <| IO.userError s!"storeOnceWindow: gate timed out: {name}"
    IO.sleep 10

def storeRef : FetchM (IO.Ref BuildStore) :=
  .ofFn fun _ _ _ store _ log => return .ok store log

/-- Holds the table's lock, as a section of the store's own would, until the gate `u-go` exists. -/
def holdTableLock (res : StoreReservations) : IO Unit := do
  let holds ← gatePath "u-holds"
  let go ← gatePath "u-go"
  let ok ← res.locked do
    match ← (IO.FS.writeFile holds "").toBaseIO with
    | .error _ => return false
    | .ok _ =>
      let start ← IO.monoMsNow
      while !(← go.pathExists) do
        if (← IO.monoMsNow) - start ≥ 60000 then return false
        IO.sleep 10
      return true
  unless ok do throw <| IO.userError "storeOnceWindow: the table's lock was held past its gate"

/-- Empties the store's slot for `ms` milliseconds: `modify` takes the value and puts it back after its function. -/
def holdStoreSlot (store : IO.Ref BuildStore) (ms : UInt32) : BaseIO Unit :=
  store.modify fun s => dbgSleep ms fun _ => s

package_data held : String

@[«package_facet»] def heldFacet : PackageFacetDecl :=
  ⟨`package.held, mkFacetJobConfig fun _ => do
    let n ← nextCreation
    if n == 1 then waitGate "c-go"
    return .pure s!"creator-{n}"⟩

target run pkg : Unit := do
  let res := (← getBuildContext).storeReservations
  let store ← storeRef
  let held := pkg.facet `held
  let creator ← Job.async (prio := .dedicated) do (← held.fetch).await
  waitGate "creation-1"
  let lock ← Job.async (prio := .dedicated) do holdTableLock res
  waitGate "u-holds"
  signal "c-go"
  -- C's creation sees `c-go` within 10 ms and returns; its publication then waits for the lock.
  IO.sleep 200
  let other ← Job.async (prio := .dedicated) do (← held.fetch).await
  -- O reads the store, which does not hold the job yet, and waits for the lock behind C.
  IO.sleep 200
  let slot ← Job.async (prio := .dedicated) do holdStoreSlot store 400
  IO.sleep 20
  signal "u-go"
  let tokens := #[← creator.await, ← other.await]
  lock.await
  slot.await
  let n ← creations
  unless n == 1 do
    error s!"storeOnceWindow: a request found neither the reservation nor the stored job: creations={n} tokens={tokens}"
  IO.println s!"window creations={n} tokens={tokens}"
  return .nil
