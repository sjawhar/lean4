import Std.Data.HashMap
import Std.Sync.Mutex

/-! Per-insert cost of the token registry's shard map (Reservations.lean 66-74, 409-416 at 2d381de6),
with the shards single-threaded (never captured by a task) or marked multi-threaded (captured by a
task closure, as the build context is in a build). -/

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

abbrev Registry := Array (Std.Mutex (Std.HashMap Nat Cell))

def mkRegistry (shards : Nat) : BaseIO Registry :=
  (Array.range shards).mapM fun _ => Std.Mutex.new {}

@[noinline] def register (reg : Registry) (shards id : Nat) (c : Cell) : BaseIO Unit := do
  let some shard := reg[id % shards]? | return
  shard.atomically (modify (·.insert id c))

@[noinline] def registerTraced (reg : Registry) (shards id : Nat) (c : Cell) : BaseIO Unit := do
  let some shard := reg[id % shards]? | return
  shard.atomically (modify fun m => (dbgTraceIfShared "map" m).insert id c)

@[noinline] def lookup (reg : Registry) (shards id : Nat) : BaseIO (Option Cell) := do
  let some shard := reg[id % shards]? | return none
  shard.atomically (return (← get)[id]?)

def timeNs (act : IO Unit) : IO Nat := do
  let t0 ← IO.monoNanosNow
  act
  return (← IO.monoNanosNow) - t0

/-- args: `st|mt` shards n [traced] -/
def main (args : List String) : IO Unit := do
  let mode := args[0]!
  let shards := args[1]!.toNat!
  let n := args[2]!.toNat!
  let traced := args.length > 3
  let reg ← mkRegistry shards
  if mode == "mt" then
    -- A task's closure is marked multi-threaded with everything it reaches (object.cpp 1345-1346,
    -- mark_mt 739-803), as the build context is when Lake's first job starts.
    let t ← IO.asTask (do
      let c ← (Cell.new 0 : IO Cell)
      register reg shards (n + 1) c
      return (← lookup reg shards (n + 1)).isSome)
    IO.println s!"task saw its cell: {(← IO.wait t)}"
  let cells ← (Array.range n).mapM fun i => (Cell.new i : IO Cell)
  let regNs ← timeNs do
    for c in cells do
      if traced && c.id < 200 then registerTraced reg shards c.id c
      else register reg shards c.id c
  let mut hits := 0
  let t0 ← IO.monoNanosNow
  for i in [0:n] do
    if (← lookup reg shards i).isSome then hits := hits + 1
  let lookNs := (← IO.monoNanosNow) - t0
  IO.println s!"{mode} shards={shards} n={n} register_us={(regNs.toFloat / n.toFloat / 1000.0)} \
    lookup_us={(lookNs.toFloat / n.toFloat / 1000.0)} hits={hits} register_total_ms={regNs / 1000000}"
