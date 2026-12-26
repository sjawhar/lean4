def main : IO Unit := do
  let executableStart ← IO.monoMsNow
  let systemName := "holdCloseKeptOwn"
  IO.println s!"keptown-entry system={systemName} executableStartMonoMs={executableStart} scope=original-system-only"
  IO.println "required-input-pins source-cut=962f2b9574e95ec25ad0ef4ccc6fc2abb4454598 stack-sha256=09c60f5df6ae60209202383c36c31029669d119f6840e62614c7a5fb952014d2 runtime-v8-patch-sha256=f3fc4d8258cc5fdc896a4f26523a631ccc02e112b39b3b171e3ca2e5ddf58817 model-v8-patch-sha256=55b189bfd6abdf1f2044bf6c5bb259b9bb327633a962f6f1b62503336ab792bb model-gitblob=1c6bdec31a955a42cc7b2fa7e079f1b4369521e3"
  IO.println "required-toolchain name=v4.36-machcsl-r24 commit=2a14131aee4428ebb5fa4265d3249ddd21b29f72 release-sha256=10eae74a681e6349d2ac039cbee698002a3c8582449f9b6c405b7770f6e038b3"
  unless (← IO.getEnv "STORE_ONCE_MODEL_SEARCH") == some "layered" do
    IO.println "keptown-terminal reason=rejected-configuration setting=STORE_ONCE_MODEL_SEARCH complete=false"
    (← IO.getStdout).flush
    throw <| IO.userError "STORE_ONCE_MODEL_SEARCH must be exactly layered"
  for name in ["STORE_ONCE_MODEL_QUALIFY", "STORE_ONCE_MODEL_FULL", "STORE_ONCE_MODEL_TWO_BOUND",
      "STORE_ONCE_MODEL_BOUND", "STORE_ONCE_MODEL_SHARD", "STORE_ONCE_MODEL_SET_ASIDE",
      "STORE_ONCE_MODEL_RUN", "STORE_ONCE_MODEL_REPLAY", "STORE_ONCE_MODEL_COUNT_LIMBS",
      "STORE_ONCE_MODEL_TRACE_SYSTEMS", "STORE_ONCE_MODEL_DECODE_CHECK", "STORE_ONCE_MODEL_RANK_CHECK"] ++ loweringSettings do
    if (← IO.getEnv name).isSome then
      IO.println s!"keptown-terminal reason=rejected-configuration setting={name} complete=false"
      (← IO.getStdout).flush
      throw <| IO.userError s!"{name} must be unset for the isolated original KeptOwn layered entry point"
  if let some tasks ← IO.getEnv "STORE_ONCE_MODEL_TASKS" then
    unless tasks == "1" do
      IO.println "keptown-terminal reason=rejected-configuration setting=STORE_ONCE_MODEL_TASKS complete=false"
      (← IO.getStdout).flush
      throw <| IO.userError "STORE_ONCE_MODEL_TASKS must be unset or exactly 1"
  if let some selected ← IO.getEnv "STORE_ONCE_MODEL_SYSTEMS" then
    unless selected == systemName do
      IO.println "keptown-terminal reason=rejected-configuration setting=STORE_ONCE_MODEL_SYSTEMS complete=false"
      (← IO.getStdout).flush
      throw <| IO.userError s!"STORE_ONCE_MODEL_SYSTEMS must be unset or exactly {systemName}"
  unless (fixed.filter (·.name == systemName)).size == 1 do
    throw <| IO.userError s!"{systemName} names no single fixed system"
  let candidates := (fixedItems (·.name == systemName)).filter (·.impl.name == repaired.name)
  unless candidates.size == 1 do
    throw <| IO.userError s!"{systemName} has no single repaired fixed item"
  let some item := candidates[0]? | throw <| IO.userError s!"the repaired {systemName} item is absent"
  unless !item.context && !item.sys.prune && item.property.isNone && item.impl.propertyOnly.isNone do
    throw <| IO.userError "the original repaired KeptOwn item must retain prune=false and check every property"
  IO.println s!"keptown-selection selected-item-count={candidates.size} property={reprStr item.property}"
  IO.println s!"keptown-system {reprStr item.sys}"
  IO.println s!"keptown-impl {reprStr item.impl}"
  IO.println "keptown-options search=layered search-threads=1 decodeCheck=false rankCheck=true decode-setting=unset rank-setting=unset bound=none controls=0"
  let progress ← IO.mkRef ({} : Totals)
  let pulse ← IO.mkRef ({} : Stats)
  let refs := #[progress]
  let pulses := #[pulse]
  let charge ← IO.mkRef ((0, 0) : Nat × Nat)
  let done ← IO.mkRef false
  let searchStart ← IO.monoMsNow
  IO.println s!"keptown-search-start system={systemName} setupElapsedMs={searchStart - executableStart} searchStartMonoMs={searchStart}"
  (← IO.getStdout).flush
  let reporter ← IO.asTask (prio := .dedicated) <|
    monitor searchStart 1 1 "keptown-serial-entry" refs pulses charge done searchStart
  let (result, searchElapsedMs) ← do
    try
      let result ← runSystem item.sys item.impl (some pulse)
      pure (result, (← IO.monoMsNow) - searchStart)
    finally
      done.set true
      IO.ofExcept (← IO.wait reporter)
  IO.println s!"keptown-result system={systemName} search={result.search} searchElapsedMs={searchElapsedMs}"
  match result.counterexample? with
  | some e =>
    printCounterexample s!"keptown {item.impl.name} search={result.search}" item.sys e
    IO.println "keptown-counterexample-stats availability=not-returned runSystem-returns-empty-stats=true"
    IO.println s!"keptown-terminal system={systemName} search={result.search} reason=counterexample complete=false scope=original-system-only searchElapsedMs={searchElapsedMs} executableElapsedMs={(← IO.monoMsNow) - executableStart} whole-issue-pass=false"
    (← IO.getStdout).flush
    throw <| IO.userError s!"the repaired reservation model violates its contract on {systemName}"
  | none =>
    let stats := result.stats
    progress.modify (·.add stats)
    reportProgress searchStart 1 1 "keptown-serial-entry" refs pulses
    IO.println s!"keptown-final-stats search={result.search} stats={reprStr stats}"
    let counts := (List.range setters.size).map fun i => s!"{setters[i]!}={stats.writes.getD i 0}"
    IO.println s!"keptown-differential writes-per-setter={String.intercalate " " counts}"
    let (observedChargeHigh, observedLimit) ← charge.get
    IO.println s!"keptown-terminal system={systemName} search={result.search} reason=exhaustive-no-counterexample complete=true scope=original-system-only systems=1 states={stats.states} transitions={stats.transitions} paths={stats.paths} interleavings={stats.paths} completeEnds={stats.completeEnds} stuckEnds={stats.stuckEnds} differential={stats.compared} differentialNs={stats.comparedNs} differentialMs={stats.comparedNs / 1000000} secondNames={stats.secondNames} writes={reprStr stats.writes} searchElapsedMs={searchElapsedMs} executableElapsedMs={(← IO.monoMsNow) - executableStart} observedChargeHighBytes={observedChargeHigh} observedLimitBytes={observedLimit} omitted-global-checks=not-run whole-issue-pass=false"
    (← IO.getStdout).flush
