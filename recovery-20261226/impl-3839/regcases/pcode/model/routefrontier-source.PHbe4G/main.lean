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
