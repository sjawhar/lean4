module

import Init
import Lake.Build.ReservationTable

/-!
LINUX-3839: a fetch verdict must retain the counting intermediate holder above a finished
holder's kept link. The expected name and chain steps come from the fixture's hold facts.
-/

open Lake.ReservationTable

namespace FetchKeptIntermediate

def never (_ : Nat) : Id Bool := pure false

def allLive (_ : Nat) : Id JoinLife := pure .live

def noSnapTokens (_ : Nat) : List Nat := []

def noToken (_ : Nat) : Id (Option TokenView) := pure none

def emptyEdges (_ : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure []

def fixture : Except String (Table Nat Nat) := do
  let t : Table Nat Nat := {nextRecord := 0}
  let t := [0, 2, 1, 3, 4].foldl (fun t key => (reserve t key false none).table) t
  unless t.records.toList.map (fun (r, w) => (r, w.key)) == [(0, 0), (1, 2), (2, 1), (3, 3), (4, 4)] do
    throw "fixture: reservation ids differ"
  let joined := Id.run <| join emptyEdges never never never id noSnapTokens allLive noToken
    t 0 [0, 1] (some 2) (scope? := some 6) (outlivesOwner := true)
  let .ok joinId := joined.value | throw "fixture: join was refused"
  unless joinId == 0 do throw "fixture: join id is not zero"
  let kept := (finishRecord (hold joined.table 1001 1 [(6, 2)] []).table 1).table
  let middle := (hold kept 1002 4 [(1001, 1)] []).table
  let held := (hold middle 1003 3 [(1002, 4)] []).table
  let expectedJoin : Join Nat := {
    stack := [0, 1], target := 0, owner? := some 2, scope? := some 6,
    outlivesOwner := true, stackLives := [(1, 2, 0)]}
  unless held.joins[0]? == some expectedJoin &&
      held.keptLinks[1001]? == some [6] &&
      held.records[1]?.map (fun w => (w.finished, w.links)) == some (true, []) &&
      held.records[4]?.map (fun w => (w.finished, w.links)) == some (false, [(1002, 1001)]) &&
      held.records[3]?.map (fun w => (w.finished, w.links)) == some (false, [(1003, 1002)]) &&
      held.holders[6]?.map (·.links) == some [(1001, 1)] &&
      held.holders[1001]?.map (·.links) == some [(1002, 4)] &&
      held.holders[1002]?.map (·.links) == some [(1003, 3)] do
    throw "fixture: join or hold facts differ"
  return held

def tokenView (token : Nat) : Id (Option TokenView) := pure <|
  match token with
  | 6 => some {record := 2, live := true}
  | 1001 => some {record := 1, live := true}
  | 1002 => some {record := 4, live := true}
  | 1003 => some {record := 3, live := true}
  | _ => none

def edges (record : Nat) : Id (List (Target Nat Nat × Option Nat)) := pure <|
  if record == 0 then [(.key 3, none)]
  else if record == 2 then [(.key 0, some 6)]
  else []

/-- This fixture starts at joined key 0, so a final chain position returns to 0. -/
def chainStepsValid : List (WalkPos Nat Nat) → Bool
  | [] => true
  | pos :: rest =>
    let next := (rest.findSome? (·.key?)).getD 0
    let valid := match pos.step, pos.key? with
      | none, some key => [(3, 4), (4, 1), (1, 0)].contains (key, next)
      | _, _ => true
    valid && chainStepsValid rest

def check : IO Unit := do
  let table ← IO.ofExcept fixture
  let checked := Id.run <| checkFetch edges never never never id noSnapTokens allLive tokenView table 0 (.key 3)
  let some verdict := checked.value | throw <| IO.userError "fetchKeptIntermediate: fetch was accepted"
  let valid := chainStepsValid verdict.walk
  IO.println s!"fetchKeptIntermediate verdict: {repr verdict}"
  IO.println s!"fetchKeptIntermediate chainStepsValid: {valid}"
  unless verdict.check == .fetch && verdict.joinId? == some 0 &&
      verdict.checkedFrom == 0 && verdict.start == 0 && verdict.kind == .first &&
      verdict.walk.head?.map (·.node) == some ({record := 0} : Node) do
    throw <| IO.userError "fetchKeptIntermediate: verdict does not start at the checked fetch from joined key 0"
  unless valid do
    throw <| IO.userError "fetchKeptIntermediate: a chain step skips a required counting holder"
  unless verdict.name == [0, 3, 4, 1, 0] do
    throw <| IO.userError s!"fetchKeptIntermediate: expected [0, 3, 4, 1, 0], got {verdict.name}"
  unless checked.endedJoins == 0 && checked.finished.isEmpty do
    throw <| IO.userError "fetchKeptIntermediate: stable readers retired work"
  IO.println "fetchKeptIntermediate: passed"

end FetchKeptIntermediate

public def main : IO Unit := FetchKeptIntermediate.check
