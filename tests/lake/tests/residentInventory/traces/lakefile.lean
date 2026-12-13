import Lake
import Lake.CLI.Resident.Keep

/-!
LINUX-2856, `residentInventory`'s case `keepRows` (4): the fixture build that gives the trace of each job of its build
store, so that the case finds each row of `Lake.Resident.keepRows` whose job's trace is `.nil`.
-/

open System Lake DSL

package traces

lean_lib T

lean_exe app where
  root := `Main

/--
Fetches each facet that rule 10's check runs (each row of `Lake.Resident.keepRows` that is memoized and not never
kept) of each module of the library, of the library, the package and the executable, then writes `facet-traces.txt`:
for each facet job of the build store that ended `.ok`, `nil` or `traced` (whether its trace's hash is `Hash.nil`), its
facet and its key; for each facet that it does not fetch, `skipped`, the facet and why.
-/
target facetTraces pkg : Unit := do
  let pkg : Package := pkg
  let mut mods : Array Module := #[]
  for lib in pkg.leanLibs do
    mods := mods ++ (← (← lib.modules.fetch).await)
  let mut out := ""
  let mut jobs : Array OpaqueJob := #[]
  for row in Lake.Resident.keepRows do
    unless row.memoize && row.never?.isNone do continue
    if (row.facet == Module.bcFacet || row.facet == Module.bcoFacet) && !Lean.Internal.hasLLVMBackend () then
      out := out ++ s!"skipped {row.facet} the toolchain has no LLVM backend\n"
      continue
    let kind := row.facet.getRoot
    let targets : Array BuildKey :=
      if kind == Module.facetKind then mods.map (·.key)
      else if kind == LeanLib.facetKind then pkg.leanLibs.map (·.key)
      else if kind == Package.facetKind then #[pkg.key]
      else if kind == LeanExe.facetKind then pkg.leanExes.map (·.key)
      else #[]
    for tgt in targets do
      let key := PartialBuildKey.mk (.facet tgt (row.facet.replacePrefix kind .anonymous))
      jobs := jobs.push (← key.fetchIn pkg)
  for job in jobs do
    discard <| job.wait
  for ⟨key, job⟩ in ← getBuildStoreSnapshot do
    let .facet _ facet := key | continue
    match ← job.wait with
    | .ok _ s =>
      let word := if s.trace.hash == Hash.nil then "nil" else "traced"
      out := out ++ s!"{word} {facet} {key}\n"
    | .error .. => pure ()
  IO.FS.writeFile (pkg.dir / "facet-traces.txt") out
  return .nil
