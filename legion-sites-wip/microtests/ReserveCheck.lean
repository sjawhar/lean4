module

prelude
public import Lake.Build.ReservationTable
public import Std.Sync.Mutex
public import Init.System.Promise

/-! Elaborates `sites`' new reserve section (Fetch.lean 164-183), `keepTable`/`onTable` and `publishJob`'s
branches (Reservations.lean 571-594, 841-866) against `ReservationTable`, with stand-ins for the build key,
the snapshot, the record and the store. -/

public section

namespace Lake

abbrev Key := String
abbrev Snap := Nat

structure Work where
  id : ReservationTable.RecId
  creating : IO.Ref Bool

structure State where
  table : ReservationTable.CellTable Key Snap := {}
  works : Std.TreeMap ReservationTable.RecId Work := {}

unsafe def sameTableUnsafe (a b : ReservationTable.CellTable Key Snap) : Bool := ptrEq a b

@[implemented_by sameTableUnsafe]
opaque sameTable (a b : ReservationTable.CellTable Key Snap) : Bool

public def keepTable (s : State) (table : ReservationTable.CellTable Key Snap) :
    Std.AtomicT State BaseIO Unit := do
  unless sameTable table s.table do set {s with table}

public def onTable (x : StateT (ReservationTable.CellTable Key Snap) BaseIO α) :
    Std.AtomicT State BaseIO α := do
  let s ← get
  let (a, table) ← x.run s.table
  keepTable s table
  return a

inductive Decision where
  | stored | reserved (w : Work) | join (r : ReservationTable.RecId)

public def reserve (m : Std.Mutex State) (store : IO.Ref (Std.HashMap Key Nat)) (key : Key) (fresh : Work) :
    BaseIO Decision :=
  m.atomically do
    let stored? := (← store.get).get? key
    let s ← get
    let (u, table) ← StateT.run (m := BaseIO) (σ := ReservationTable.CellTable Key Snap)
      (ReservationTable.reserveM key stored?.isSome none) s.table
    match stored?, u.value with
    | some _, _ =>
      keepTable s table
      return .stored
    | none, .reserved id =>
      let work := {fresh with id}
      let (cells, table) ← (ReservationTable.CellTable.keyCells key).run table
      cells.counts.modify fun (made, accepted) => (made + 1, accepted)
      set {s with table, works := s.works.insert id work}
      return .reserved work
    | none, .mustJoin target =>
      keepTable s table
      return .join target
    | none, .stored => return .stored

public def publish (m : Std.Mutex State) (joins : IO.Ref Nat) (store : IO.Ref (Std.HashMap Key Nat))
    (key : Key) (work : Work) : BaseIO (Option (List Key)) :=
  m.atomically do
    let mut checked : ReservationTable.Outcome (Option (List Key)) := {value := none}
    if (← joins.get) != 0 then
      let some original ← onTable (ReservationTable.TableStore.record? work.id)
        | return panic! "a reserved key has no record"
      onTable (ReservationTable.completeM key work.id [])
      checked ← pure {value := some [key]}
      if checked.value.isSome then
        onTable do
          ReservationTable.TableStore.setFinished work.id original.finished
          ReservationTable.TableStore.setReservation key (some work.id)
        return checked.value
    else
      onTable (ReservationTable.completeM key work.id [])
    store.modify (·.insert key 1)
    work.creating.set false
    return checked.value

def Decision.name : Decision → String
  | .join _ => "join" | .reserved _ => "reserved" | .stored => "stored"

def check : IO Unit := do
  let m ← Std.Mutex.new ({} : State)
  let store ← IO.mkRef ({} : Std.HashMap Key Nat)
  let joins ← IO.mkRef 0
  let fresh : Work := {id := 0, creating := ← IO.mkRef true}
  let .reserved w ← reserve m store "a" fresh | IO.println "not reserved"
  let again ← reserve m store "a" fresh
  let r ← publish m joins store "a" w
  let after ← reserve m store "a" fresh
  let (made, joined) ← m.atomically do
    let some cells := (← get).table.keys["a"]? | return (0, 0)
    cells.counts.get
  let works := (← m.atomically get).works.size
  let res ← m.atomically do return (← (ReservationTable.TableStore.reservation? "a" :
    StateT (ReservationTable.CellTable Key Snap) BaseIO _).run (← get).table).1
  IO.println ("second request: " ++ again.name ++ "; publish: " ++ toString r ++ "; after publish: " ++
    after.name ++ "; made " ++ toString made ++ " joined " ++ toString joined ++ "; works " ++ toString works ++
    "; reservation after publish " ++ toString res)
  let t0 := (← m.atomically get).table
  (m.atomically (onTable (ReservationTable.completeM "a" w.id [])) : BaseIO Unit)
  let t1 := (← m.atomically get).table
  (m.atomically (onTable (do discard <| ReservationTable.reserveM "b" false none)) : BaseIO Unit)
  let t2 := (← m.atomically get).table
  IO.println ("table kept after a cell-only completeM: " ++ toString (sameTable t0 t1) ++
    "; table replaced after reserving a new key: " ++ toString (!sameTable t1 t2))

end Lake

def main : IO Unit := Lake.check
