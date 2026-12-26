/-!
Serial route-backed frontier candidate, isolated from the original search entry points.
-/
namespace RouteFrontier

structure Open where
  paths : Nat
  parent : UInt64
  route : ByteArray

abbrev Layer := Std.HashMap MemoKey Open

def insert (layer : Layer) (key : MemoKey) (paths : Nat) (parent : UInt64) (route : ByteArray) : Layer × Bool :=
  if layer.contains key then
    (layer.modify key (fun known =>
      if routeBefore route known.route then {paths := known.paths + paths, parent, route}
      else {known with paths := known.paths + paths}), false)
  else (layer.insert key {paths, parent, route}, true)

def readRouteIndex (route : ByteArray) (pos : Nat) : Except String (Nat × Nat) := do
  if pos ≥ route.size then throw s!"missing route index at byte {pos}"
  let byte := route.get! pos
  if byte < 255 then return (byte.toNat, pos + 1)
  if pos + 9 > route.size then throw s!"truncated extended route index at byte {pos}"
  let index := (List.range 8).foldl (fun n k => n * 256 + (route.get! (pos + 1 + k)).toNat) 0
  if index < 255 then throw s!"noncanonical extended route index at byte {pos}"
  return (index, pos + 9)

def reconstruct (sys : System) (impl : Impl) (key : MemoKey) (rank : Nat) (entry : Open)
    (withTrace : Bool := true) : Except String (List Step × State) := do
  let mut state := initial sys
  let mut parent := state.fingerprint
  let mut pos := 0
  let mut steps : Array Step := #[]
  while pos < entry.route.size do
    let (index, after) ← readRouteIndex entry.route pos
    -- checkState discards both incoming observations before it generates the ordered moves.
    let source := {state with log := #[], secondNames := 0}
    let moves ← match movesOf sys impl source with
      | .ok moves => pure moves
      | .error v => throw s!"route movesOf failed at byte {pos}: property {v.property}: {v.message}"
    let some (step, next) := moves[index]? |
      throw s!"route index {index} is out of range {moves.size} at byte {pos}"
    unless next.rank > source.rank do throw s!"route move does not raise rank at byte {pos}"
    unless next.prune == sys.prune do throw s!"route move changed prune at byte {pos}"
    parent := source.fingerprint
    state := {next with log := #[]}
    if withTrace then steps := steps.push step
    pos := after
  unless state.memoKey == key do throw "route endpoint has another full memo key"
  unless state.rank == rank do throw s!"route endpoint rank {state.rank} differs from {rank}"
  unless parent == entry.parent do throw "route endpoint has another parent fingerprint"
  unless state.prune == sys.prune do throw "route endpoint changed prune"
  return (steps.toList, state)

def replayViolation (sys : System) (impl : Impl) (decodeCheck : Bool) (key : MemoKey)
    (rank : Nat) (entry : Open) (violation : Violation) (step? : Option Step) :
    IO (Except String Counterexample) := do
  let (steps, state) ← match reconstruct sys impl key rank entry with
    | .error message => return .error message
    | .ok result => pure result
  match ← checkState sys impl decodeCheck true state key {} none with
  | .error (found, found?) =>
    if found.property == violation.property && found.message == violation.message && found? == step? then
      return .ok {violation := found, trace := steps ++ found?.toList, state}
    return .error s!"route replay meets a different property/message/optional-Step: {reprStr found} {reprStr found?}"
  | .ok _ => return .error "route replay does not meet the violation again"

def exploreLayered (sys : System) (impl : Impl) (decodeCheck : Bool) (pulse? : Option (IO.Ref Stats)) :
    IO (Except Counterexample Stats) := do
  let first := initial sys
  let start := first.rank
  let mut layers : Array Layer := (Array.replicate (start + 1) ({} : Layer)).set! start
    (({} : Layer).insert first.memoKey {paths := 1, parent := first.fingerprint, route := .empty})
  let mut stats : Stats := {}
  let mut paths := 0
  let mut held := 1
  let mut peak := 1
  let mut sizes : Array (Nat × Nat) := #[]
  let mut rank := start
  while rank < layers.size do
    let layer := layers[rank]!
    layers := layers.set! rank {}
    unless layer.isEmpty do
      sizes := sizes.push (rank, layer.size)
      let mut largest := layers.foldl (fun n l => max n l.size) layer.size
      for (key, entry) in layer do
        let (_, state) ← IO.ofExcept (reconstruct sys impl key rank entry false)
        let figures : LayeredFigures :=
          {rank, ranksDone := sizes.size - 1, openStates := held, peakOpenStates := peak, largestOpenRank := largest}
        stats := {stats with layered? := some figures}
        match ← checkState sys impl decodeCheck true state key stats pulse? with
        | .error (violation, step?) =>
          printRanks sys impl stats.states peak sizes
          return .error (← IO.ofExcept (← replayViolation sys impl decodeCheck key rank entry violation step?))
        | .ok (moves, checked) =>
          stats := checked
          if moves.isEmpty then paths := paths + entry.paths
          for i in [0:moves.size] do
            let some (_, next) := moves[i]? | throw <| IO.userError "route frontier move index missing"
            unless i < 18446744073709551616 do throw <| IO.userError "move index exceeds route encoding"
            let r := next.rank
            if r ≥ layers.size then layers := layers ++ Array.replicate (r + 1 - layers.size) ({} : Layer)
            let before := layers[r]!.size
            layers := layers.modify r fun layer =>
              (insert layer next.memoKey entry.paths state.fingerprint (pushIndex entry.route i)).1
            if layers[r]!.size > before then
              held := held + 1
              peak := max peak held
              largest := max largest layers[r]!.size
      held := held - layer.size
    rank := rank + 1
  printRanks sys impl stats.states peak sizes
  return .ok {stats with paths}

end RouteFrontier
