import Std.Data.HashMap
import Std.Sync.Mutex
import Lean.Data.PersistentHashMap

/-! The registry's shards with `Lean.PersistentHashMap` instead of `Std.HashMap`, marked
multi-threaded as in a build; and the time to make the shards. -/

structure Cell where
  id : Nat
  record : Nat
  inputs : List Cell := []
  inner : IO.Ref (Task (Option Nat))
  done : IO.Ref Bool
  joins : IO.Ref (List Nat)
  holders : IO.Ref (List Nat)
  reachesJoin : IO.Ref Bool
  deadIn : IO.Ref Nat

def Cell.new (id : Nat) : BaseIO Cell := do
  return { id, record := 0, inner := ← IO.mkRef (.pure none), done := ← IO.mkRef false,
           joins := ← IO.mkRef [], holders := ← IO.mkRef [], reachesJoin := ← IO.mkRef false,
           deadIn := ← IO.mkRef 0 }

abbrev Registry := Array (Std.Mutex (Lean.PersistentHashMap Nat Cell))

def mkRegistry (shards : Nat) : BaseIO Registry :=
  (Array.range shards).mapM fun _ => Std.Mutex.new {}

@[noinline] def register (reg : Registry) (shards id : Nat) (c : Cell) : BaseIO Unit := do
  let some shard := reg[id % shards]? | return
  shard.atomically (modify (·.insert id c))

@[noinline] def lookup (reg : Registry) (shards id : Nat) : BaseIO (Option Cell) := do
  let some shard := reg[id % shards]? | return none
  shard.atomically (return (← get).find? id)

def mkHashShards (shards : Nat) : BaseIO (Array (Std.Mutex (Std.HashMap Nat Cell))) :=
  (Array.range shards).mapM fun _ => Std.Mutex.new {}

/-- args: shards n -/
def main (args : List String) : IO Unit := do
  let shards := args[0]!.toNat!
  let n := args[1]!.toNat!
  let reg ← mkRegistry shards
  let t ← IO.asTask (do
    let c ← (Cell.new 0 : IO Cell)
    register reg shards (n + 1) c
    return (← lookup reg shards (n + 1)).isSome)
  discard <| IO.wait t
  let cells ← (Array.range n).mapM fun i => (Cell.new i : IO Cell)
  let t0 ← IO.monoNanosNow
  for c in cells do register reg shards c.id c
  let regNs := (← IO.monoNanosNow) - t0
  let mut hits := 0
  let t1 ← IO.monoNanosNow
  for i in [0:n] do
    if (← lookup reg shards i).isSome then hits := hits + 1
  let lookNs := (← IO.monoNanosNow) - t1
  let t2 ← IO.monoNanosNow
  let hs ← mkHashShards shards
  let mkNs := (← IO.monoNanosNow) - t2
  IO.println s!"phm mt shards={shards} n={n} register_us={(regNs.toFloat / n.toFloat / 1000.0)} \
    lookup_us={(lookNs.toFloat / n.toFloat / 1000.0)} hits={hits} \
    make_{hs.size}_hash_shards_ms={(mkNs.toFloat / 1000000.0)}"
