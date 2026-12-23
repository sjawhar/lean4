/-! The log push of `settleFast` (Reservations.lean 724 at 2d381de6, `log.modify (entry :: ·)`, a take and
a put) against a push that only swaps: the log's head swaps to the new node, then the node's own ref gets
the previous head. A node's ref holds the older node through an opaque pointer, since `IO.Ref` cannot hold
the structure that contains it. Several tasks push at once; the pushes are then read back in one order. -/

inductive Entry where
  | finish (id : Nat) (kept : List (Nat × Nat))

def Entry.id : Entry → Nat
  | .finish id _ => id

structure Node where
  entry : Entry
  /-- `some` the older node, as an opaque pointer, or `none` at the oldest. -/
  older : IO.Ref (Option NonScalar)

unsafe def Node.toNS (n : Node) : NonScalar := unsafeCast n
unsafe def Node.ofNS (n : NonScalar) : Node := unsafeCast n

def kept (id : Nat) : List (Nat × Nat) :=
  (List.range 6).map fun i => (id + i, i)

@[noinline] def pushModify (log : IO.Ref (List Entry)) (id : Nat) : BaseIO Unit :=
  log.modify (.finish id (kept id) :: ·)

unsafe def pushSwapImpl (log : IO.Ref (Option NonScalar)) (id : Nat) : BaseIO Unit := do
  let node : Node := {entry := .finish id (kept id), older := ← IO.mkRef none}
  let prev ← log.swap (some node.toNS)
  node.older.set prev

@[noinline, implemented_by pushSwapImpl]
opaque pushSwap (log : IO.Ref (Option NonScalar)) (id : Nat) : BaseIO Unit

unsafe def drainImpl (acc : Array Nat) : Option NonScalar → BaseIO (Array Nat)
  | none => return acc
  | some p => do
    let n := Node.ofNS p
    drainImpl (acc.push n.entry.id) (← n.older.get)

@[implemented_by drainImpl]
opaque drain (acc : Array Nat) : Option NonScalar → BaseIO (Array Nat)

/-- args: modify|swap tasks perTask -/
def main (args : List String) : IO Unit := do
  let mode := args[0]!
  let tasks := args[1]!.toNat!
  let per := args[2]!.toNat!
  let listLog ← IO.mkRef ([] : List Entry)
  let nodeLog ← IO.mkRef (none : Option NonScalar)
  let start ← IO.Promise.new (α := Unit)
  let workers ← (List.range tasks).mapM fun t => IO.asTask (prio := .dedicated) do
    IO.wait start.result!
    for i in [0:per] do
      let id := t * per + i
      if mode == "modify" then pushModify listLog id else pushSwap nodeLog id
  let t0 ← IO.monoNanosNow
  start.resolve ()
  for w in workers do discard <| IO.wait w
  let ns := (← IO.monoNanosNow) - t0
  let ids ← if mode == "modify" then
      pure ((← listLog.get).map Entry.id).toArray
    else drain #[] (← nodeLog.get)
  -- Each task's own pushes keep their order (newest first) in the one log.
  let ordered := (List.range tasks).all fun t =>
    let mine := ids.filter (· / per == t)
    (List.range (mine.size - 1)).all fun i => mine[i]! > mine[i + 1]!
  IO.println s!"{mode} tasks={tasks} per={per} entries={ids.size} per_task_order_kept={ordered} \
    wall_ms={ns / 1000000} ns_per_push={ns / (tasks * per)}"
