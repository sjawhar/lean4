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

private def routeLoopRefuse {α : Type} (reason message : String) : IO α := do
  IO.println s!"routeloop-terminal reason={reason} complete=false scope=single-case-candidate-loop-qualification whole-issue-pass=false"
  (← IO.getStdout).flush
  throw <| IO.userError message

private def routeLoopPrintTable (label : String) (table : ModelTable) : IO Unit := do
  IO.println s!"{label} nextRecord={table.nextRecord} nextJoin={table.nextJoin}"
  IO.println s!"{label} encoded={reprStr (encodeTable table)} rest={reprStr (encodeRest table)}"
  IO.println s!"{label} reservations={reprStr table.reservations.toArray}"
  IO.println s!"{label} records={reprStr table.records.toList}"
  IO.println s!"{label} live={reprStr table.live.toArray}"
  IO.println s!"{label} joins={reprStr table.joins.toList}"
  IO.println s!"{label} kept={reprStr table.kept.toList} keptLinks={reprStr table.keptLinks.toList}"
  IO.println s!"{label} holders={reprStr (table.holders.toList.map fun (id, hs) => (id, hs.links, hs.members.toList))}"
  IO.println s!"{label} keyHolders={reprStr (table.keyHolders.toArray.map fun (key, ids) => (key, ids.toList))}"
  IO.println s!"{label} jobRecords={reprStr table.jobRecords.toList}"
  IO.println s!"{label} index.through={table.index.through}"
  IO.println s!"{label} index.byKey={reprStr (table.index.byKey.toArray.map fun (key, ids) => (key, ids.toList))}"
  IO.println s!"{label} index.byTarget={reprStr (table.index.byTarget.toArray.map fun (id, ids) => (id, ids.toList))}"
  IO.println s!"{label} index.byScope={reprStr (table.index.byScope.toArray.map fun (id, ids) => (id, ids.toList))}"
  IO.println s!"{label} index.byOwner={reprStr (table.index.byOwner.toArray.map fun (id, ids) => (id, ids.toList))}"
  IO.println s!"{label} index.untasked={reprStr table.index.untasked.toList}"

def main : IO Unit := do
  let executableStart ← IO.monoMsNow
  let systemName := "holdReadMark"
  IO.println s!"routeloop-entry system={systemName} executableStartMonoMs={executableStart} scope=single-case-candidate-loop-qualification whole-issue-pass=false"
  IO.println "required-input-pins source-cut=962f2b9574e95ec25ad0ef4ccc6fc2abb4454598 stack-sha256=09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2 runtime-v8-patch-sha256=f3fc4d8258cc5fdc896a4f26523a631ccc02e112b39b3b171e3ca2e5ddf58817 model-v8-patch-sha256=55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb baseline-gitblob=1c6bdec31a955a42cc7b2fa7e079f1b4369521e3 candidate-sha256=eab59d7cfaf6041d34c77a142894a4d62bd4db9ab97db96c30683d1b0b571195"
  IO.println "required-toolchain name=v4.36-machcsl-r24 commit=2a14131aee4428ebb5fa4265d3249ddd21b29f72 archive-sha256=10eae74a681e6349d2ac039cbee698002a3c8582449f9b6c405b7770f6e038b3 external-runner=0c48ff1c7e60b08a572eb72925b09e78d2f3e044"
  let some qualification := (← IO.getEnv "STORE_ONCE_MODEL_ROUTELOOP") |
    routeLoopRefuse "rejected-configuration setting=STORE_ONCE_MODEL_ROUTELOOP"
      "STORE_ONCE_MODEL_ROUTELOOP must be exactly repaired or markReadBeforeAdmit"
  unless qualification == "repaired" || qualification == "markReadBeforeAdmit" do
    routeLoopRefuse "rejected-configuration setting=STORE_ONCE_MODEL_ROUTELOOP"
      "STORE_ONCE_MODEL_ROUTELOOP must be exactly repaired or markReadBeforeAdmit"
  unless (← IO.getEnv "STORE_ONCE_MODEL_SEARCH") == some "route-layered" do
    routeLoopRefuse "rejected-configuration setting=STORE_ONCE_MODEL_SEARCH"
      "STORE_ONCE_MODEL_SEARCH must be exactly route-layered"
  for name in ["STORE_ONCE_MODEL_QUALIFY", "STORE_ONCE_MODEL_ROUTEQUAL", "STORE_ONCE_MODEL_FULL",
      "STORE_ONCE_MODEL_TWO_BOUND", "STORE_ONCE_MODEL_BOUND", "STORE_ONCE_MODEL_SHARD",
      "STORE_ONCE_MODEL_SET_ASIDE", "STORE_ONCE_MODEL_RUN", "STORE_ONCE_MODEL_REPLAY",
      "STORE_ONCE_MODEL_COUNT_LIMBS", "STORE_ONCE_MODEL_TRACE_SYSTEMS", "STORE_ONCE_MODEL_DECODE_CHECK",
      "STORE_ONCE_MODEL_RANK_CHECK", "STORE_ONCE_MODEL_TEST_START_MS"] ++ loweringSettings do
    if (← IO.getEnv name).isSome then
      routeLoopRefuse s!"rejected-configuration setting={name}"
        s!"{name} must be unset for the isolated serial candidate-loop qualification entry point"
  if let some tasks ← IO.getEnv "STORE_ONCE_MODEL_TASKS" then
    unless tasks == "1" do
      routeLoopRefuse "rejected-configuration setting=STORE_ONCE_MODEL_TASKS"
        "STORE_ONCE_MODEL_TASKS must be unset or exactly 1"
  if let some selected ← IO.getEnv "STORE_ONCE_MODEL_SYSTEMS" then
    unless selected == systemName do
      routeLoopRefuse "rejected-configuration setting=STORE_ONCE_MODEL_SYSTEMS"
        s!"STORE_ONCE_MODEL_SYSTEMS must be unset or exactly {systemName}"
  unless (fixed.filter (·.name == systemName)).size == 1 do
    routeLoopRefuse "invalid-fixed-system-selection" s!"{systemName} names no single fixed system"
  let designated := controls.filter fun (impl, name, _) =>
    impl.name == "markReadBeforeAdmit" && name == systemName
  unless designated.size == 1 do
    routeLoopRefuse "invalid-control-selection"
      s!"markReadBeforeAdmit names no single control designated for {systemName}"
  let some (_, _, properties) := designated[0]? |
    routeLoopRefuse "missing-control" "the designated markReadBeforeAdmit control is absent"
  unless properties == [3] do
    routeLoopRefuse "wrong-designated-properties"
      "the designated markReadBeforeAdmit control must list exactly property 3"
  let candidates := (fixedItems (·.name == systemName)).filter (·.impl.name == qualification)
  unless candidates.size == 1 do
    routeLoopRefuse "invalid-fixed-item-selection" s!"{qualification} names no single fixed item for {systemName}"
  let some item := candidates[0]? | routeLoopRefuse "missing-fixed-item" s!"{qualification} is absent"
  unless !item.context && !item.sys.prune && !item.sys.splitCheck do
    routeLoopRefuse "changed-system-shape"
      "candidate-loop qualification requires the existing non-context prune=false splitCheck=false item"
  if qualification == "repaired" then
    unless item.property.isNone && item.impl.propertyOnly.isNone do
      routeLoopRefuse "restricted-repaired-properties" "the repaired item must check every property"
  if qualification == "markReadBeforeAdmit" then
    unless item.property == some 3 && item.impl.propertyOnly == some 3 do
      routeLoopRefuse "wrong-control-property-selection"
        "the control item must retain fixedItems' propertyOnly=some 3"
  IO.println s!"routeloop-selection qualification={qualification} designated-control-count={designated.size} selected-item-count={candidates.size} property={reprStr item.property}"
  IO.println s!"routeloop-system {reprStr item.sys}"
  IO.println s!"routeloop-impl {reprStr item.impl}"
  IO.println "routeloop-options search=route-layered entry=RouteFrontier.exploreLayered search-threads=1 decodeCheck=false rankCheck=true decode-setting=unset rank-setting=unset bound=none"
  let progress ← IO.mkRef ({} : Totals)
  let pulse ← IO.mkRef ({} : Stats)
  let refs := #[progress]
  let pulses := #[pulse]
  let charge ← IO.mkRef ((0, 0) : Nat × Nat)
  let done ← IO.mkRef false
  let searchStart ← IO.monoMsNow
  IO.println s!"routeloop-search-start system={systemName} qualification={qualification} setupElapsedMs={searchStart - executableStart} searchStartMonoMs={searchStart}"
  (← IO.getStdout).flush
  let reporter ← IO.asTask (prio := .dedicated) <|
    monitor searchStart 1 1 "routeloop-serial-entry" refs pulses charge done searchStart
  let (result, searchElapsedMs) ← do
    try
      let result ← RouteFrontier.exploreLayered item.sys item.impl false (some pulse)
      pure (result, (← IO.monoMsNow) - searchStart)
    finally
      done.set true
      IO.ofExcept (← IO.wait reporter)
  IO.println s!"routeloop-result system={systemName} qualification={qualification} search=route-layered"
  IO.println s!"routeloop-timing searchElapsedMs={searchElapsedMs} executableElapsedMs={(← IO.monoMsNow) - executableStart}"
  let (observedChargeHigh, observedLimit) ← charge.get
  if observedLimit == 0 then
    IO.println "routeloop-monitor availability=unavailable"
  else
    IO.println s!"routeloop-monitor availability=observed observedChargeHighBytes={observedChargeHigh} observedLimitBytes={observedLimit}"
  match result with
  | .error e =>
    printCounterexample s!"routeloop {item.impl.name} search=route-layered" item.sys e
    IO.println s!"routeloop-counterexample-impl {reprStr item.impl}"
    IO.println s!"routeloop-counterexample-state fingerprint={e.state.fingerprint} prune={e.state.prune} secondNames={e.state.secondNames}"
    IO.println s!"routeloop-counterexample-state tableData={reprStr e.state.tableData}"
    routeLoopPrintTable "routeloop-counterexample-state.table" e.state.table
    IO.println s!"routeloop-counterexample-state logEntries={e.state.log.size}"
    for (applied, i) in e.state.log.toList.zipIdx do
      IO.println s!"routeloop-counterexample-state.log entry={i} name={reprStr applied.name} outcome={reprStr applied.outcome} runtime=opaque-not-invoked"
      routeLoopPrintTable s!"routeloop-counterexample-state.log[{i}].before" applied.before
      routeLoopPrintTable s!"routeloop-counterexample-state.log[{i}].after" applied.after
    IO.println s!"routeloop-counterexample-stats availability=not-returned pulse=detection-prefix-only prefix={reprStr (← pulse.get)}"
    let .error (detected, optionalStep) ← checkState item.sys item.impl false true e.state e.state.memoKey {} none |
      routeLoopRefuse "counterexample-endpoint-passed" "the returned counterexample state no longer violates a property"
    IO.println s!"routeloop-detected property={detected.property} message={detected.message} optionalStep={reprStr optionalStep}"
    unless detected.property == e.violation.property && detected.message == e.violation.message do
      routeLoopRefuse "counterexample-endpoint-mismatch"
        "the returned counterexample state has a different property or message"
    let some property := item.property |
      routeLoopRefuse "unexpected-repaired-counterexample"
        s!"the repaired reservation model violates its contract on {systemName}"
    unless detected.property == property do
      routeLoopRefuse "wrong-control-property"
        s!"control {item.impl.name} failed property {detected.property}, not {property}, on {systemName}"
    if e.trace.isEmpty then
      routeLoopRefuse "missing-control-replay-trace" "the designated control returned no replay trace"
    IO.println s!"routeloop-exact-replay success=true validator=RouteFrontier.replayViolation property={detected.property} message={detected.message} optionalStep={reprStr optionalStep} traceSteps={e.trace.length}"
    IO.println s!"routeloop-terminal system={systemName} qualification={qualification} search=route-layered reason=designated-control-counterexample property={detected.property} traceSteps={e.trace.length} controlMatched=true exactReplay=true complete=false exhaustive-system-pass=false scope=single-case-candidate-loop-qualification executableElapsedMs={(← IO.monoMsNow) - executableStart} whole-issue-pass=false"
    (← IO.getStdout).flush
  | .ok stats =>
    if let some property := item.property then
      routeLoopRefuse "missing-control-counterexample"
        s!"control {item.impl.name} did not fail property {property} on {systemName}"
    -- The direct candidate leaves its detection pulse populated, so completed totals must replace it.
    pulse.set {}
    progress.modify (·.add stats)
    reportProgress searchStart 1 1 "routeloop-serial-entry" refs pulses
    IO.println s!"routeloop-final-stats search=route-layered stats={reprStr stats}"
    let counts := (List.range setters.size).map fun i => s!"{setters[i]!}={stats.writes.getD i 0}"
    IO.println s!"routeloop-differential writes-per-setter={String.intercalate " " counts}"
    IO.println s!"routeloop-frontier observations-only=true figures={reprStr stats.layered?}"
    for (name, actual, expected) in [("states", stats.states, 77553),
        ("transitions", stats.transitions, 243872), ("paths", stats.paths, 328172267912461338),
        ("completeEnds", stats.completeEnds, 344), ("stuckEnds", stats.stuckEnds, 0),
        ("compared", stats.compared, 71984), ("secondNames", stats.secondNames, 0)] do
      unless actual == expected do
        routeLoopRefuse s!"reference-mismatch figure={name} actual={actual} expected={expected}"
          s!"candidate-loop {name} differs from the saved full-State reference"
    let expectedWrites : Array Nat := #[90, 534, 28853, 13464, 13466, 15436, 7293, 90, 15346, 0, 18776, 5722, 9329, 7661, 4938]
    unless stats.writes == expectedWrites do
      routeLoopRefuse s!"reference-mismatch figure=writes actual={reprStr stats.writes} expected={reprStr expectedWrites}"
        "candidate-loop writes differ from the saved full-State reference"
    IO.println "routeloop-reference-match exact=true figures=states,transitions,paths,completeEnds,stuckEnds,compared,secondNames,writes reference=lbp-l22-laketests-full-20261225t232014z-0ef5e9 timing-and-resource-equality=not-asserted"
    IO.println s!"routeloop-terminal system={systemName} qualification={qualification} search=route-layered reason=exhaustive-reference-match complete=true scope=single-case-candidate-loop-qualification systems=1 states={stats.states} transitions={stats.transitions} paths={stats.paths} completeEnds={stats.completeEnds} stuckEnds={stats.stuckEnds} compared={stats.compared} secondNames={stats.secondNames} writes={reprStr stats.writes} executableElapsedMs={(← IO.monoMsNow) - executableStart} omitted-global-checks=not-run whole-issue-pass=false"
    (← IO.getStdout).flush
