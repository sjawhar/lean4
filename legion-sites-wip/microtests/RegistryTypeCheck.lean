import Std.Sync.Mutex
import Lake.Build.ReservationTable

/-! Elaborates the registry's operations of `sites` (Reservations.lean 66-80, 413-430) against
`ReservationTable.PersistentMap`, with a stand-in `TaskCell`. -/

namespace Lake

structure TaskCell where
  id : Nat
  record : Nat
  done : IO.Ref Bool

def registryShards : Nat := 64

public abbrev TaskRegistry := Array (Std.Mutex (ReservationTable.PersistentMap Nat TaskCell))

def TaskRegistry.lookup (registry : TaskRegistry) (id : Nat) : BaseIO (Option TaskCell) := do
  let some shard := registry[id % registryShards]? | return none
  shard.atomically (return (← get)[id]?)

structure StoreReservations where
  registry : TaskRegistry

def StoreReservations.new : BaseIO StoreReservations := do
  let registry : TaskRegistry ← (Array.range registryShards).mapM fun _ => Std.Mutex.new {}
  return {registry}

def StoreReservations.register (self : StoreReservations) (id : Nat) (cell : TaskCell) : BaseIO Unit := do
  let some shard := self.registry[id % registryShards]? | return
  shard.atomically (modify (·.insert id cell))

def main : IO Unit := do
  let res ← StoreReservations.new
  for i in [0:1000] do res.register i {id := i, record := 0, done := ← IO.mkRef false}
  let mut hits := 0
  for i in [0:1001] do
    if let some c ← TaskRegistry.lookup res.registry i then
      if c.id == i then hits := hits + 1
  IO.println s!"hits {hits} of 1000 registered, lookup of an unregistered id: {(← TaskRegistry.lookup res.registry 1000).isSome}"

end Lake

def main : IO Unit := Lake.main
