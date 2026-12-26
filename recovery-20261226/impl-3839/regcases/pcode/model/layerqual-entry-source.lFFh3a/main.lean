def main : IO Unit := do
  let executableStart ← IO.monoMsNow
  let systemName := "holdReadMark"
  IO.println s!"layerqual-entry system={systemName} executableStartMonoMs={executableStart} scope=single-case-qualification"
  IO.println "required-input-pins source-cut=962f2b9574e95ec25ad0ef4ccc6fc2abb4454598 stack-sha256=09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2 runtime-v8-patch-sha256=f3fc4d8258cc5fdc896a4f26523a631ccc02e112b39b3b171e3ca2e5ddf58817 model-v8-patch-sha256=55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb model-gitblob=1c6bdec31a955a42cc7b2fa7e079f1b4369521e3"
  let some qualification := (← IO.getEnv "STORE_ONCE_MODEL_QUALIFY") | do
    IO.println "layerqual-terminal reason=rejected-configuration setting=STORE_ONCE_MODEL_QUALIFY complete=false"
    (← IO.getStdout).flush
    throw <| IO.userError "STORE_ONCE_MODEL_QUALIFY must be exactly repaired or markReadBeforeAdmit"
  unless qualification == "repaired" || qualification == "markReadBeforeAdmit" do
    IO.println "layerqual-terminal reason=rejected-configuration setting=STORE_ONCE_MODEL_QUALIFY complete=false"
    (← IO.getStdout).flush
    throw <| IO.userError "STORE_ONCE_MODEL_QUALIFY must be exactly repaired or markReadBeforeAdmit"
  unless (← IO.getEnv "STORE_ONCE_MODEL_SEARCH") == some "layered" do
    IO.println "layerqual-terminal reason=rejected-configuration setting=STORE_ONCE_MODEL_SEARCH complete=false"
    (← IO.getStdout).flush
    throw <| IO.userError "STORE_ONCE_MODEL_SEARCH must be exactly layered"
  for name in ["STORE_ONCE_MODEL_FULL", "STORE_ONCE_MODEL_TWO_BOUND", "STORE_ONCE_MODEL_BOUND",
      "STORE_ONCE_MODEL_SHARD", "STORE_ONCE_MODEL_SET_ASIDE", "STORE_ONCE_MODEL_RUN",
      "STORE_ONCE_MODEL_REPLAY", "STORE_ONCE_MODEL_COUNT_LIMBS", "STORE_ONCE_MODEL_TRACE_SYSTEMS",
      "STORE_ONCE_MODEL_DECODE_CHECK", "STORE_ONCE_MODEL_RANK_CHECK"] ++ loweringSettings do
    if (← IO.getEnv name).isSome then
      IO.println s!"layerqual-terminal reason=rejected-configuration setting={name} complete=false"
      (← IO.getStdout).flush
      throw <| IO.userError s!"{name} must be unset for the isolated serial layered qualification entry point"
  if let some tasks ← IO.getEnv "STORE_ONCE_MODEL_TASKS" then
    unless tasks == "1" do
      IO.println "layerqual-terminal reason=rejected-configuration setting=STORE_ONCE_MODEL_TASKS complete=false"
      (← IO.getStdout).flush
      throw <| IO.userError "STORE_ONCE_MODEL_TASKS must be unset or exactly 1"
  if let some selected ← IO.getEnv "STORE_ONCE_MODEL_SYSTEMS" then
    unless selected == systemName do
      IO.println "layerqual-terminal reason=rejected-configuration setting=STORE_ONCE_MODEL_SYSTEMS complete=false"
      (← IO.getStdout).flush
      throw <| IO.userError s!"STORE_ONCE_MODEL_SYSTEMS must be unset or exactly {systemName}"
  unless (fixed.filter (·.name == systemName)).size == 1 do
    throw <| IO.userError s!"{systemName} names no single fixed system"
  let designated := controls.filter fun (impl, name, _) =>
    impl.name == "markReadBeforeAdmit" && name == systemName
  unless designated.size == 1 do
    throw <| IO.userError s!"markReadBeforeAdmit names no single control designated for {systemName}"
  let some (_, _, properties) := designated[0]? |
    throw <| IO.userError "the designated markReadBeforeAdmit control is absent"
  unless properties == [3] do
    throw <| IO.userError "the designated markReadBeforeAdmit control must list exactly property 3"
  let candidates := (fixedItems (·.name == systemName)).filter (·.impl.name == qualification)
  unless candidates.size == 1 do
    throw <| IO.userError s!"{qualification} names no single fixed item for {systemName}"
  let some item := candidates[0]? | throw <| IO.userError s!"{qualification} is absent"
  unless !item.context && !item.sys.prune do
    throw <| IO.userError "layered qualification requires the existing non-context prune=false item"
  if qualification == "repaired" then
    unless item.property.isNone && item.impl.propertyOnly.isNone do
      throw <| IO.userError "the repaired item must check every property"
  if qualification == "markReadBeforeAdmit" then
    unless item.property == some 3 && item.impl.propertyOnly == some 3 do
      throw <| IO.userError "the control item must retain fixedItems' propertyOnly=some 3"
  IO.println s!"layerqual-selection qualification={qualification} designated-control-count={designated.size} selected-item-count={candidates.size} property={reprStr item.property}"
  IO.println s!"layerqual-system {reprStr item.sys}"
  IO.println s!"layerqual-impl {reprStr item.impl}"
  IO.println "layerqual-options search=layered search-threads=1 decodeCheck=false rankCheck=true decode-setting=unset rank-setting=unset bound=none"
  let progress ← IO.mkRef ({} : Totals)
  let pulse ← IO.mkRef ({} : Stats)
  let refs := #[progress]
  let pulses := #[pulse]
  let charge ← IO.mkRef ((0, 0) : Nat × Nat)
  let done ← IO.mkRef false
  let searchStart ← IO.monoMsNow
  IO.println s!"layerqual-search-start system={systemName} qualification={qualification} setupElapsedMs={searchStart - executableStart} searchStartMonoMs={searchStart}"
  (← IO.getStdout).flush
  let reporter ← IO.asTask (prio := .dedicated) <|
    monitor searchStart 1 1 "layerqual-serial-entry" refs pulses charge done searchStart
  let (result, searchElapsedMs) ← do
    try
      let result ← runSystem item.sys item.impl (some pulse)
      pure (result, (← IO.monoMsNow) - searchStart)
    finally
      done.set true
      IO.ofExcept (← IO.wait reporter)
  IO.println s!"layerqual-result system={systemName} qualification={qualification} search={result.search} searchElapsedMs={searchElapsedMs}"
  match result.counterexample? with
  | some e =>
    printCounterexample s!"layerqual {item.impl.name} search={result.search}" item.sys e
    IO.println "layerqual-counterexample-stats availability=not-returned runSystem-returns-empty-stats=true"
    let some property := item.property | do
      IO.println s!"layerqual-terminal system={systemName} qualification={qualification} search={result.search} reason=unexpected-counterexample complete=false searchElapsedMs={searchElapsedMs} whole-issue-pass=false"
      (← IO.getStdout).flush
      throw <| IO.userError s!"the repaired reservation model violates its contract on {systemName}"
    unless e.violation.property == property do
      IO.println s!"layerqual-terminal system={systemName} qualification={qualification} search={result.search} reason=wrong-control-property property={e.violation.property} designatedProperty={property} complete=false whole-issue-pass=false"
      (← IO.getStdout).flush
      throw <| IO.userError s!"control {item.impl.name} failed property {e.violation.property}, not {property}, on {systemName}"
    if e.trace.isEmpty then
      IO.println s!"layerqual-terminal system={systemName} qualification={qualification} search={result.search} reason=missing-control-replay-trace property={property} complete=false whole-issue-pass=false"
      (← IO.getStdout).flush
      throw <| IO.userError "the designated control returned no replay trace"
    IO.println s!"layerqual-terminal system={systemName} qualification={qualification} search={result.search} reason=designated-control-counterexample property={e.violation.property} traceSteps={e.trace.length} controlMatched=true complete=false exhaustive-system-pass=false external-qualification=requires-replay-review searchElapsedMs={searchElapsedMs} executableElapsedMs={(← IO.monoMsNow) - executableStart} whole-issue-pass=false"
    (← IO.getStdout).flush
  | none =>
    if let some property := item.property then
      IO.println s!"layerqual-terminal system={systemName} qualification={qualification} search={result.search} reason=missing-control-counterexample designatedProperty={property} complete=false whole-issue-pass=false"
      (← IO.getStdout).flush
      throw <| IO.userError s!"control {item.impl.name} did not fail property {property} on {systemName}"
    let stats := result.stats
    progress.modify (·.add stats)
    reportProgress searchStart 1 1 "layerqual-serial-entry" refs pulses
    IO.println s!"layerqual-final-stats search={result.search} stats={reprStr stats}"
    let counts := (List.range setters.size).map fun i => s!"{setters[i]!}={stats.writes.getD i 0}"
    IO.println s!"layerqual-differential writes-per-setter={String.intercalate " " counts}"
    let (observedChargeHigh, observedLimit) ← charge.get
    IO.println s!"layerqual-terminal system={systemName} qualification={qualification} search={result.search} reason=exhaustive-no-counterexample complete=true scope=single-case-qualification systems=1 states={stats.states} transitions={stats.transitions} paths={stats.paths} interleavings={stats.paths} completeEnds={stats.completeEnds} stuckEnds={stats.stuckEnds} differential={stats.compared} differentialNs={stats.comparedNs} differentialMs={stats.comparedNs / 1000000} secondNames={stats.secondNames} writes={reprStr stats.writes} searchElapsedMs={searchElapsedMs} executableElapsedMs={(← IO.monoMsNow) - executableStart} observedChargeHighBytes={observedChargeHigh} observedLimitBytes={observedLimit} omitted-global-checks=not-run whole-issue-pass=false"
    (← IO.getStdout).flush
