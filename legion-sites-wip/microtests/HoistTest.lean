/-! Where the compiler builds the log entry of `settleFast` (Reservations.lean 719-725 at 2d381de6)
relative to the log's take and put: inside the `modify` function, and bound before it. -/

inductive Pending where
  | finish (id : Nat) (kept : List (Nat × Nat))

def keptEdges (edges : List (Nat × Nat × Bool)) : List (Nat × Nat) :=
  edges.filterMap fun (t, k, task) => if task then some (t, k) else none

@[noinline] def admitted (gate : IO.Ref Nat) (act : BaseIO α) : BaseIO (Option α) := do
  let admit ← gate.modifyGet fun g => if g &&& 1 == 0 then (true, g + 2) else (false, g)
  unless admit do return none
  let a ← act
  gate.modify (· - 2)
  return some a

def settleInside (gate : IO.Ref Nat) (log : IO.Ref (List Pending)) (edgesRef : IO.Ref (List (Nat × Nat × Bool)))
    (life : IO.Ref Nat) (id : Nat) : BaseIO Unit := do
  discard <| admitted gate do
    let edges ← edgesRef.swap []
    life.modify (· + 1)
    log.modify (.finish id (keptEdges edges) :: ·)

def settleHoisted (gate : IO.Ref Nat) (log : IO.Ref (List Pending)) (edgesRef : IO.Ref (List (Nat × Nat × Bool)))
    (life : IO.Ref Nat) (id : Nat) : BaseIO Unit := do
  discard <| admitted gate do
    let edges ← edgesRef.swap []
    life.modify (· + 1)
    let entry := Pending.finish id (keptEdges edges)
    log.modify (entry :: ·)
