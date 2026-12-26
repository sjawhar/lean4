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

/-!
Representation qualification on fixed schedules of the original systems; no system search is run.
-/
namespace RouteQualification

private def require (label : String) (condition : Bool) : IO Unit := do
  IO.println s!"routequal-comparison {label} matched={condition}"
  unless condition do throw <| IO.userError s!"routequal assertion failed: {label}"

private def rejected (label : String) (result : Except String α) : IO Unit := do
  match result with
  | .error message => IO.println s!"routequal-comparison {label} rejected=true reason={message}"
  | .ok _ => throw <| IO.userError s!"routequal accepted invalid input: {label}"

private def liftResult (result : Except String α) : IO α :=
  IO.ofExcept result

structure TableObservation where
  logical : Array Nat
  rest : Array Nat
  reservations : Array (Nat × Nat)
  records : List (Nat × WorkRecord Nat)
  live : Array (Nat × List Nat)
  joins : List (Nat × Join Nat)
  kept : List (Nat × List (Target Nat Nat))
  keptLinks : List (Nat × List Nat)
  holders : List (Nat × List (Nat × Nat) × List (Nat × Nat))
  keyHolders : Array (Nat × List Nat)
  jobRecords : List (Nat × List Nat)
  index : Array Nat
  deriving BEq, Repr

private def indexObservation (index : JoinIndex Nat) : Array Nat :=
  let out := pushSets #[index.through] index.byKey.toArray
  let out := pushSets out index.byTarget.toArray
  let out := pushSets out index.byScope.toArray
  let out := pushSets out index.byOwner.toArray
  index.untasked.toList.foldl (·.push ·) (out.push index.untasked.size)

private def tableObservation (t : ModelTable) : TableObservation := {
  logical := encodeTable t
  rest := encodeRest t
  reservations := t.reservations.toArray
  records := t.records.toList
  live := t.live.toArray
  joins := t.joins.toList
  kept := t.kept.toList
  keptLinks := t.keptLinks.toList
  holders := t.holders.toList.map fun (id, hs) => (id, hs.links, hs.members.toList)
  keyHolders := t.keyHolders.toArray.map fun (key, ids) => (key, ids.toList)
  jobRecords := t.jobRecords.toList
  index := indexObservation t.index
}

structure RuntimeObservation where
  outcome : List Nat
  table : TableObservation
  writes : Array Nat
  keyBuckets : Array (List Nat)
  tokenBuckets : Array (List Nat)
  deriving BEq, Repr

private def bucketNames (buckets : Array (IO.Ref (List (Nat × α)))) : BaseIO (Array (List Nat)) :=
  buckets.mapM fun bucket => do return (← bucket.get).map (·.1)

private def observeRuntime (outcome : List Nat) (writes : Array Nat)
    (cells : CellTable Nat Nat Unit) : BaseIO RuntimeObservation := do
  return {outcome, writes, table := tableObservation (← cells.toTable),
          keyBuckets := ← bucketNames cells.keys.buckets, tokenBuckets := ← bucketNames cells.tokens.buckets}

structure AppliedObservation where
  name : String
  before : TableObservation
  after : TableObservation
  outcome : List Nat
  runtime : RuntimeObservation
  deriving BEq, Repr

private def observeApplied (impl : Impl) (a : Applied) : IO AppliedObservation := do
  let ((outcome, writes), cells) ←
    ((a.runtime.run (Array.replicate setters.size 0)).run impl.rehashLosesKey).run (← runtimeCells a.before)
  let table ← cells.toTable
  require s!"applied-{a.name}-pure-runtime-differential" (divergence a.outcome a.after outcome table).isNone
  return {name := a.name, before := tableObservation a.before, after := tableObservation a.after,
          outcome := a.outcome, runtime := ← observeRuntime outcome writes cells}

private def compareTables (label : String) (a b : State) : IO Unit := do
  require s!"{label}-full-key-bytes" (a.memoKey.bytes == b.memoKey.bytes)
  require s!"{label}-prune-false" (!a.prune && !b.prune)
  require s!"{label}-logical-table" (encodeTable a.table == encodeTable b.table)
  require s!"{label}-table-rest" (encodeRest a.table == encodeRest b.table)
  require s!"{label}-concrete-table-iteration" (tableObservation a.table == tableObservation b.table)
  require s!"{label}-incoming-log-cleared" (a.log.isEmpty && b.log.isEmpty)
  require s!"{label}-incoming-secondNames" (a.secondNames == b.secondNames)
  let ac ← runtimeCells a.table
  let bc ← runtimeCells b.table
  require s!"{label}-ofTable-bucket-order-and-roundtrip"
    ((← observeRuntime [] #[] ac) == (← observeRuntime [] #[] bc))

private def violationIs (a : Violation) (stepA : Option Step) (b : Violation) (stepB : Option Step) : Bool :=
  a.property == b.property && a.message == b.message && stepA == stepB

private def compareExpansion (label : String) (sys : System) (impl : Impl) (a b : State) : IO Unit := do
  compareTables label a b
  let reference ← checkState sys impl false true a a.memoKey {} none
  let candidate ← checkState sys impl false true b b.memoKey {} none
  match reference, candidate with
  | .error (v, step?), .error (w, other?) =>
    require s!"{label}-exact-violation" (violationIs v step? w other?)
    IO.println s!"routequal-violation {label} property={v.property} message={v.message} step={reprStr step?}"
  | .ok (am, ast), .ok (bm, bst) =>
    require s!"{label}-ordered-successor-Steps" (am.map (·.1) == bm.map (·.1))
    require s!"{label}-ordered-successor-keys" (am.map (·.2.memoKey.bytes) == bm.map (·.2.memoKey.bytes))
    require s!"{label}-ordered-successor-secondNames" (am.map (·.2.secondNames) == bm.map (·.2.secondNames))
    require s!"{label}-checkState-counts-writes-secondNames"
      ((ast.states, ast.transitions, ast.completeEnds, ast.stuckEnds, ast.compared, ast.writes, ast.secondNames) ==
       (bst.states, bst.transitions, bst.completeEnds, bst.stuckEnds, bst.compared, bst.writes, bst.secondNames))
    for i in [0:am.size] do
      let some (_, an) := am[i]? | throw <| IO.userError "reference successor absent"
      let some (_, bn) := bm[i]? | throw <| IO.userError "candidate successor absent"
      require s!"{label}-successor-{i}-concrete-table" (tableObservation an.table == tableObservation bn.table)
      require s!"{label}-successor-{i}-applied-count" (an.log.size == bn.log.size)
      for j in [0:an.log.size] do
        let some aa := an.log[j]? | throw <| IO.userError "reference Applied absent"
        let some ba := bn.log[j]? | throw <| IO.userError "candidate Applied absent"
        let ao ← observeApplied impl aa
        let bo ← observeApplied impl ba
        require s!"{label}-successor-{i}-applied-{j}-ordered-runtime-observation" (ao == bo)
        IO.println s!"routequal-runtime {label} move={i} applied={j} observation={reprStr ao}"
    IO.println s!"routequal-expansion {label} moves={am.size} compared={ast.compared} writes={reprStr ast.writes} secondNames={ast.secondNames}"
  | _, _ => throw <| IO.userError s!"routequal expansion outcome differs: {label}"

structure ReferencePath where
  points : Array Opened
  steps : List Step
  stats : Stats

private def follow (sys : System) (impl : Impl) (schedule : List Step) : IO ReferencePath := do
  let first := initial sys
  let mut s := first
  let mut route := ByteArray.empty
  let mut points : Array Opened := #[{state := first, paths := 1, parent := first.fingerprint, route}]
  let mut stats : Stats := {}
  for step in schedule do
    let (moves, checked) ← match ← checkState sys impl false true s s.memoKey stats none with
      | .error (v, step?) => throw <| IO.userError s!"fixed schedule stopped before {reprStr step}: {reprStr v} {reprStr step?}"
      | .ok result => pure result
    let enabled := moves.filter (·.1 == step)
    unless enabled.size == 1 do throw <| IO.userError s!"fixed Step is not uniquely enabled: {reprStr step}"
    let some i := moves.findIdx? (·.1 == step) | throw <| IO.userError "fixed Step index missing"
    unless i < 18446744073709551616 do throw <| IO.userError "fixed move index exceeds route encoding"
    route := pushIndex route i
    let some (_, next) := moves[i]? | throw <| IO.userError "fixed Step successor missing"
    points := points.push {state := {next with log := #[]}, paths := 1, parent := s.fingerprint, route}
    s := next
    stats := checked
  return {points, steps := schedule, stats}

private def referenceInsert (layer : Layer) (key : MemoKey) (made : Opened) : Layer :=
  if layer.contains key then
    layer.modify key fun known =>
      if routeBefore made.route known.route then {made with paths := known.paths + made.paths}
      else {known with paths := known.paths + made.paths}
  else layer.insert key made

private def reconstructed (label : String) (sys : System) (impl : Impl) (key : MemoKey)
    (rank : Nat) (entry : RouteFrontier.Open) : IO (List Step × State) := do
  let began ← IO.monoNanosNow
  let result := RouteFrontier.reconstruct sys impl key rank entry
  let answer ← liftResult result
  IO.println s!"routequal-reconstruction {label} nanos={(← IO.monoNanosNow) - began} routeBytes={entry.route.size}"
  return answer

private def compareStored (label : String) (sys : System) (impl : Impl) (reference : Opened) : IO Unit := do
  let key := reference.state.memoKey
  let (layer, fresh) := RouteFrontier.insert ({} : RouteFrontier.Layer) key
    reference.paths reference.parent reference.route
  require s!"{label}-new-key" fresh
  let some entry := layer[key]? | throw <| IO.userError "candidate insertion lost key"
  let (_, state) ← reconstructed label sys impl key reference.state.rank entry
  compareExpansion label sys impl reference.state state

private def mergeFixture (sys : System) : IO Unit := do
  let read0 : Step := ⟨0, 0, .read⟩
  let read1 : Step := ⟨1, 0, .read⟩
  let a ← follow sys repaired [read0, read1]
  let b ← follow sys repaired [read1, read0]
  let some early := a.points[2]? | throw <| IO.userError "early fixed endpoint absent"
  let some late := b.points[2]? | throw <| IO.userError "late fixed endpoint absent"
  require "merge-real-distinct-routes" (early.route != late.route)
  require "merge-earlier-route-order" (routeBefore early.route late.route)
  require "merge-genuine-equal-key" (early.state.memoKey.bytes == late.state.memoKey.bytes)
  require "merge-real-distinct-parent-fingerprints" (early.parent != late.parent)
  let key := early.state.memoKey
  let later := {late with paths := 18446744073709551633}
  let earlier := {early with paths := 23}
  let mut full := referenceInsert {} key later
  let (candidate, fresh) := RouteFrontier.insert {} key later.paths later.parent later.route
  require "merge-later-first-is-new" fresh
  let some first := candidate[key]? | throw <| IO.userError "later candidate absent"
  require "merge-later-first-metadata" (first.route == later.route && first.parent == later.parent && first.paths == later.paths)
  let (firstTrace, firstState) ← reconstructed "merge-later-first" sys repaired key late.state.rank first
  require "merge-later-first-trace" (firstTrace == b.steps)
  compareExpansion "merge-later-first" sys repaired later.state firstState
  full := referenceInsert full key earlier
  let (candidate, fresh) := RouteFrontier.insert candidate key earlier.paths earlier.parent earlier.route
  require "merge-earlier-arrival-is-duplicate" (!fresh && candidate.size == 1)
  let some replaced := candidate[key]? | throw <| IO.userError "replaced candidate absent"
  require "merge-earlier-route-replaced" (replaced.route == earlier.route && replaced.route != first.route)
  require "merge-earlier-parent-replaced" (replaced.parent == earlier.parent && replaced.parent != first.parent)
  require "merge-Nat-over-UInt64-sum" (replaced.paths == 18446744073709551656)
  full := referenceInsert full key {late with paths := 5}
  let (candidate, fresh) := RouteFrontier.insert candidate key 5 late.parent late.route
  require "merge-repeat-duplicate-counted" (!fresh && candidate.size == 1)
  let some entry := candidate[key]? | throw <| IO.userError "final candidate absent"
  let some expected := full[key]? | throw <| IO.userError "full-State reference absent"
  require "merge-reference-selects-earlier-independently"
    (expected.route == early.route && expected.parent == early.parent && expected.paths == 18446744073709551661)
  require "merge-final-parent-route-count"
    (entry.route == expected.route && entry.parent == expected.parent && entry.paths == expected.paths)
  let (steps, state) ← reconstructed "merge-final" sys repaired key expected.state.rank entry
  require "merge-final-exact-trace" (steps == a.steps)
  compareExpansion "merge-final" sys repaired expected.state state
  IO.println s!"routequal-merge earlyParent={early.parent} lateParent={late.parent} paths={entry.paths} earlyRoute={reprStr early.route.data} lateRoute={reprStr late.route.data}"
  rejected "reconstruction-truncated-index" <| RouteFrontier.reconstruct sys repaired key early.state.rank
    {entry with route := ByteArray.empty.push 255}
  rejected "reconstruction-out-of-range-index" <| RouteFrontier.reconstruct sys repaired key early.state.rank
    {entry with route := ByteArray.empty.push 254}
  rejected "reconstruction-noncanonical-index" <| RouteFrontier.reconstruct sys repaired key early.state.rank
    {entry with route := ⟨#[255, 0, 0, 0, 0, 0, 0, 0, 0]⟩}
  rejected "reconstruction-wrong-key" <| RouteFrontier.reconstruct sys repaired (initial sys).memoKey early.state.rank entry
  rejected "reconstruction-wrong-rank" <| RouteFrontier.reconstruct sys repaired key (early.state.rank + 1) entry
  rejected "reconstruction-wrong-parent" <| RouteFrontier.reconstruct sys repaired key early.state.rank
    {entry with parent := entry.parent ^^^ 1}

private def historyFixture (sys : System) (pulse : IO.Ref Stats) : IO Unit := do
  let rows := replayCases.filter (·.system == sys.name)
  require "history-single-saved-schedule" (rows.length == 1)
  let some row := rows.head? | throw <| IO.userError "KeptOwn saved schedule absent"
  let schedule := row.schedule.map fun (actor, kind, pc) => ({actor, kind, pc} : Step)
  let reference ← follow sys repaired schedule
  require "history-all-reference-states-prune-false" (reference.points.all fun p => !p.state.prune)
  require "history-kept-edge-actually-observed" (reference.points.any fun p =>
    p.state.table.kept.toList.any fun (_, targets) => targets.contains (.key 1))
  require "history-revival-actually-observed" (reference.points.any fun p => p.state.records.any (·.lives > 0))
  require "history-earlier-life-trail-retained-after-revival" (reference.points.any fun p =>
    p.state.trail.any fun e => p.state.records[e.source]?.any fun r => e.life < r.lives)
  require "history-holder-row-actually-observed" (reference.points.any fun p => p.state.holdRows.contains (1, 0))
  let some final := reference.points.back? | throw <| IO.userError "KeptOwn endpoint absent"
  require "history-final-record0-revived" (final.state.records[0]?.any fun r => r.key == 0 && r.lives > 0)
  require "history-final-H-hold-rejected" (final.state.cells[3]?.any (·.phase == 7))
  require "history-final-old-C-edge-kept" (final.state.table.kept.toList.any fun (_, targets) => targets.contains (.key 1))
  for (point, i) in reference.points.toList.zipIdx do
    compareStored s!"KeptOwn-prefix-{i}" sys repaired point
  pulse.set reference.stats
  IO.println s!"routequal-history fixedSteps={schedule.length} retainedReferenceStates={reference.points.size} candidateSideCache=false"

private def controlSchedule : List Step :=
  ([(0, 0, .read), (1, 0, .read), (1, 0, .miss), (0, 0, .miss),
   (0, 1, .creating), (3, 0, .read), (1, 1, .creating), (1, 1, .creating),
   (3, 0, .miss), (1, 1, .creating), (6, 0, .read), (6, 0, .miss),
   (1, 11, .read), (1, 12, .counter), (6, 0, .drain), (6, 0, .joinCons),
   (6, 0, .joinScan), (3, 0, .edge), (0, 1, .creating), (6, 0, .promise),
   (1, 2, .read), (1, 2, .done), (1, 4, .read), (1, 5, .read),
   (1, 6, .read), (1, 8, .read), (1, 12, .read), (1, 21, .read),
   (1, 13, .read), (1, 15, .read), (1, 16, .read)] : List (Nat × Nat × PC)).map
     fun (actor, kind, pc) => {actor, kind, pc}

private def violationFixture (pulse : IO.Ref Stats) : IO Unit := do
  let systems := fixed.filter (·.name == "holdReadMark")
  require "violation-single-original-system" (systems.size == 1)
  let some sys := systems[0]? | throw <| IO.userError "holdReadMark absent"
  let choices := controls.filter fun (impl, system, properties) =>
    impl.name == "markReadBeforeAdmit" && system == sys.name && properties.contains 3
  require "violation-single-original-control" (choices.size == 1)
  let some (impl, _) := choices[0]? | throw <| IO.userError "designated control absent"
  let impl := {impl with propertyOnly := some 3}
  require "violation-original-prune-false" (!sys.prune)
  let reference ← follow sys impl controlSchedule
  require "violation-recorded-trace-length" (reference.steps.length == 31)
  for (point, i) in reference.points.toList.zipIdx do compareStored s!"control-prefix-{i}" sys impl point
  let some endpoint := reference.points.back? | throw <| IO.userError "control endpoint absent"
  let key := endpoint.state.memoKey
  let found ← checkState sys impl false true endpoint.state key {} none
  let (violation, step?) ← match found with
    | .error pair => pure pair
    | .ok _ => throw <| IO.userError "recorded genuine property-3 witness did not fail"
  require "violation-exact-recorded-property-message-Step"
    (violation.property == 3 && violation.message == "a closing join or fetch missed its live join cycle" && step?.isNone)
  let (layer, _) := RouteFrontier.insert {} key 1 endpoint.parent endpoint.route
  let some entry := layer[key]? | throw <| IO.userError "control frontier entry absent"
  let replayed ← liftResult (← RouteFrontier.replayViolation sys impl false key endpoint.state.rank entry violation step?)
  require "violation-exact-replayed-trace" (replayed.trace == reference.steps ++ step?.toList)
  compareTables "violation-replayed-state" endpoint.state replayed.state
  require "violation-exact-replayed-property-message"
    (replayed.violation.property == violation.property && replayed.violation.message == violation.message)
  rejected "violation-reject-wrong-property" (← RouteFrontier.replayViolation sys impl false key endpoint.state.rank entry
    {violation with property := 5} step?)
  rejected "violation-reject-wrong-message" (← RouteFrontier.replayViolation sys impl false key endpoint.state.rank entry
    {violation with message := violation.message ++ " not the recorded message"} step?)
  rejected "violation-reject-wrong-optional-Step" (← RouteFrontier.replayViolation sys impl false key endpoint.state.rank entry
    violation (some ⟨0, 0, .read⟩))
  rejected "violation-reject-broken-route" (← RouteFrontier.replayViolation sys impl false key endpoint.state.rank
    {entry with route := ByteArray.empty.push 255} violation step?)
  IO.println s!"routequal-exact-violation property={violation.property} message={violation.message} optionalStep={reprStr step?} trace={reprStr replayed.trace}"
  pulse.set reference.stats

def run (pulse : IO.Ref Stats) : IO Unit := do
  let systems := fixed.filter (·.name == "holdCloseKeptOwn")
  require "fixture-single-original-KeptOwn" (systems.size == 1)
  let some sys := systems[0]? | throw <| IO.userError "original KeptOwn absent"
  require "fixture-unmodified-family-config" (!sys.prune && !sys.splitCheck && repaired.propertyOnly.isNone)
  mergeFixture sys
  historyFixture sys pulse
  violationFixture pulse

end RouteQualification

def main : IO Unit := do
  let start ← IO.monoMsNow
  IO.println s!"routequal-entry mode=fixed-routes scope=representation-qualification original-system-coverage=false executableStartMonoMs={start}"
  IO.println "required-input-pins source-cut=962f2b9574e95ec25ad0ef4ccc6fc2abb4454598 stack-sha256=09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2 runtime-v8-patch-sha256=f3fc4d8258cc5fdc896a4f26523a631ccc02e112b39b3b171e3ca2e5ddf58817 model-v8-patch-sha256=55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb baseline-gitblob=1c6bdec31a955a42cc7b2fa7e079f1b4369521e3"
  IO.println "required-toolchain name=v4.36-machcsl-r24 commit=2a14131aee4428ebb5fa4265d3249ddd21b29f72 archive-sha256=10eae74a681e6349d2ac039cbee698002a3c8582449f9b6c405b7770f6e038b3 external-runner=0c48ff1c7e60b08a572eb72925b09e78d2f3e044"
  unless (← IO.getEnv "STORE_ONCE_MODEL_ROUTEQUAL") == some "fixed-routes" do
    IO.println "routequal-terminal reason=rejected-configuration complete=false whole-issue-pass=false"
    (← IO.getStdout).flush
    throw <| IO.userError "STORE_ONCE_MODEL_ROUTEQUAL must be exactly fixed-routes"
  for name in ["STORE_ONCE_MODEL_QUALIFY", "STORE_ONCE_MODEL_FULL", "STORE_ONCE_MODEL_TWO_BOUND",
      "STORE_ONCE_MODEL_BOUND", "STORE_ONCE_MODEL_SHARD", "STORE_ONCE_MODEL_SET_ASIDE",
      "STORE_ONCE_MODEL_RUN", "STORE_ONCE_MODEL_REPLAY", "STORE_ONCE_MODEL_COUNT_LIMBS",
      "STORE_ONCE_MODEL_TRACE_SYSTEMS", "STORE_ONCE_MODEL_DECODE_CHECK", "STORE_ONCE_MODEL_RANK_CHECK",
      "STORE_ONCE_MODEL_SEARCH", "STORE_ONCE_MODEL_TASKS", "STORE_ONCE_MODEL_SYSTEMS"] ++ loweringSettings do
    if (← IO.getEnv name).isSome then
      IO.println s!"routequal-terminal reason=rejected-configuration setting={name} complete=false whole-issue-pass=false"
      (← IO.getStdout).flush
      throw <| IO.userError s!"{name} must be unset for fixed-route representation qualification"
  IO.println "routequal-options search=none search-threads=1 rankCheck=true decodeCheck=false bound=none global-checks=not-run replay-battery=not-run fixed-systems=holdCloseKeptOwn,holdReadMark"
  IO.println "routequal-counts merge-weights=storage-fixture-only not-enumerated-paths=true timings=observations-only"
  let progress ← IO.mkRef ({} : Totals)
  let pulse ← IO.mkRef ({} : Stats)
  let charge ← IO.mkRef ((0, 0) : Nat × Nat)
  let done ← IO.mkRef false
  let reporter ← IO.asTask (prio := .dedicated) <|
    monitor start 1 1 "routequal-fixed-representation" #[progress] #[pulse] charge done start
  try
    RouteQualification.run pulse
  finally
    done.set true
    IO.ofExcept (← IO.wait reporter)
  let (observedChargeHigh, observedLimit) ← charge.get
  IO.println s!"routequal-terminal reason=fixed-route-comparisons-returned complete=true scope=representation-qualification original-system-coverage=false whole-issue-pass=false executableElapsedMs={(← IO.monoMsNow) - start} observedChargeHighBytes={observedChargeHigh} observedLimitBytes={observedLimit}"
  (← IO.getStdout).flush
