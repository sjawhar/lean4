import Std.Data.HashMap
import Std.Sync.Mutex
import Lean.Data.PersistentHashMap

/-! The token registry's shards (Reservations.lean 66-74, 409-419 at 2d381de6) with `Std.HashMap` or
`Lean.PersistentHashMap`, shared between threads as in a build: a task captures them before the timed
registers. `full` times every register from empty shards. `tail K` fills the shards to `n - K` before
they are shared, so in place, and times the last `K` registers. -/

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

class Shard (σ : Type) where
  empty : σ
  insert : σ → Nat → Cell → σ
  find? : σ → Nat → Option Cell

instance : Shard (Std.HashMap Nat Cell) := ⟨{}, fun m k v => m.insert k v, fun m k => m[k]?⟩
instance : Shard (Lean.PersistentHashMap Nat Cell) := ⟨{}, fun m k v => m.insert k v, fun m k => m.find? k⟩

/-- A copy of `Lake.ReservationTable.PersistentMap` (ReservationTable.lean 105-134 at 2d381de6). -/
structure PersistentMap (κ : Type) (β : Type) [BEq κ] [Hashable κ] where
  trie : Lean.PersistentHashMap κ β

instance : Shard (PersistentMap Nat Cell) :=
  ⟨⟨.empty⟩, fun m k v => ⟨m.trie.insert k v⟩, fun m k => m.trie.find? k⟩

@[specialize] def mkShards [Shard σ] (shards : Nat) : BaseIO (Array (Std.Mutex σ)) :=
  (Array.range shards).mapM fun _ => Std.Mutex.new Shard.empty

@[specialize, noinline] def register [Shard σ] (reg : Array (Std.Mutex σ)) (shards id : Nat) (c : Cell) :
    BaseIO Unit := do
  let some shard := reg[id % shards]? | return
  shard.atomically (modify (Shard.insert · id c))

@[specialize, noinline] def lookup [Shard σ] (reg : Array (Std.Mutex σ)) (shards id : Nat) :
    BaseIO (Option Cell) := do
  let some shard := reg[id % shards]? | return none
  shard.atomically (return Shard.find? (← get) id)

def ms (ns : Nat) : Float := ns.toFloat / 1000000.0

@[specialize] def run [Shard σ] (kind : String) (shards n : Nat) (tail? : Option Nat) : IO Unit := do
  let t0 ← IO.monoNanosNow
  let reg : Array (Std.Mutex σ) ← mkShards shards
  let makeNs := (← IO.monoNanosNow) - t0
  let cells ← (Array.range n).mapM fun i => (Cell.new i : IO Cell)
  let first := match tail? with | some k => n - k | none => 0
  for c in cells.extract 0 first do register reg shards c.id c
  let rest := cells.extract first n
  -- A task's closure is marked shared with everything it reaches (object.cpp 1345-1346, 739-803).
  let t ← IO.asTask (do
    let c ← (Cell.new 0 : IO Cell)
    register reg shards (n + 1) c
    return (← lookup reg shards (n + 1)).isSome)
  discard <| IO.wait t
  let t1 ← IO.monoNanosNow
  for c in rest do register reg shards c.id c
  let regNs := (← IO.monoNanosNow) - t1
  let timed := n - first
  let mut hits := 0
  let t2 ← IO.monoNanosNow
  for i in [0:n] do
    if (← lookup reg shards i).isSome then hits := hits + 1
  let lookNs := (← IO.monoNanosNow) - t2
  let mode := match tail? with | some k => s!"tail{k}" | none => "full"
  IO.println s!"{kind} shards={shards} n={n} {mode} register_us={(regNs.toFloat / timed.toFloat / 1000.0)} \
    register_total_ms={ms regNs} lookup_us={(lookNs.toFloat / n.toFloat / 1000.0)} hits={hits} \
    make_shards_ms={ms makeNs}"

/-- args: `pmap|phm|hash` shards n [tail K] -/
def main (args : List String) : IO Unit := do
  let kind := args[0]!
  let shards := args[1]!.toNat!
  let n := args[2]!.toNat!
  let tail? := if args.length > 4 then some args[4]!.toNat! else none
  if kind == "pmap" then run (σ := PersistentMap Nat Cell) kind shards n tail?
  else if kind == "phm" then run (σ := Lean.PersistentHashMap Nat Cell) kind shards n tail?
  else run (σ := Std.HashMap Nat Cell) kind shards n tail?
