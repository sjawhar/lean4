import Lake
import Lake.CLI.Resident.Keep

/-!
LINUX-2856, `residentInventory`'s case `keepRows` (4): actual built-in facet configurations select the memoized jobs
whose traces require a result comparison. Incorrect `keepRows.memoize` metadata cannot narrow this fixture.
-/

open System Lake DSL

package traces

lean_lib T

lean_exe app where
  root := `Main

/--
Fetches each eligible memoized built-in facet of each module, library, package and executable, then writes the
finished store jobs' traces to `facet-traces.txt`. The two LLVM-only facets are skipped without an LLVM backend.
-/
target facetTraces pkg : Unit := do
  let pkg : Package := pkg
  let mut mods : Array Module := #[]
  for lib in pkg.leanLibs do
    mods := mods ++ (← (← lib.modules.fetch).await)
  let mut out := ""
  let mut jobs : Array OpaqueJob := #[]
  let configs := Lake.initFacetConfigs.toArray
  if configs.isEmpty then error "facetTraces: no built-in facet configurations"
  let mut requested : Array Lean.Name := #[]
  let mut eligible := 0
  for ⟨facet, config⟩ in configs do
    unless config.memoize do continue
    let some row := Lake.Resident.keepRows.find? (·.facet == facet)
      | error s!"facetTraces: built-in facet {facet} has no keepRows row"
    unless row.never?.isNone do continue
    eligible := eligible + 1
    if (facet == Module.bcFacet || facet == Module.bcoFacet) && !Lean.Internal.hasLLVMBackend () then
      out := out ++ s!"skipped {facet} the toolchain has no LLVM backend\n"
      continue
    requested := requested.push facet
    let kind := facet.getRoot
    let targets : Array BuildKey :=
      if kind == Module.facetKind then mods.map (·.key)
      else if kind == LeanLib.facetKind then pkg.leanLibs.map (·.key)
      else if kind == Package.facetKind then #[pkg.key]
      else if kind == LeanExe.facetKind then pkg.leanExes.map (·.key)
      else #[]
    if targets.isEmpty then error s!"facetTraces: no fixture target for eligible facet {facet}"
    for tgt in targets do
      let key := PartialBuildKey.mk (.facet tgt (facet.replacePrefix kind .anonymous))
      -- These fetches run some jobs twice (the log builds `T.A:dynlib` twice), and two such jobs at once race on one
      -- output file, so each is awaited before the next starts
      let job ← key.fetchIn pkg
      discard <| job.wait
      jobs := jobs.push job
  if eligible == 0 then error "facetTraces: no eligible memoized built-in facet"
  for job in jobs do
    discard <| job.wait
  let mut seen : Lean.NameSet := {}
  for ⟨key, job⟩ in ← getBuildStoreSnapshot do
    let .facet _ facet := key | continue
    match ← job.wait with
    | .ok _ s =>
      seen := seen.insert facet
      let word := if s.trace.hash == Hash.nil then "nil" else "traced"
      out := out ++ s!"{word} {facet} {key}\n"
    | .error .. => pure ()
  for facet in requested do
    unless seen.contains facet do error s!"facetTraces: no finished .ok fixture job for {facet}"
  IO.FS.writeFile (pkg.dir / "facet-traces.txt") out
  return .nil
