import Lake

/-!
LINUX-2856 reading (not a check): `residentInventory`'s `traces/` fixture's fetches, as at tree `0d918d5a`, unserialized,
without its `keepRows` filter, which a Lake without the resident process lacks; the facets that `keepRows` never keeps
are left out by name instead.
-/

open System Lake DSL

package traces

lean_lib T

target facetFetches pkg : Unit := do
  let pkg : Package := pkg
  let mut mods : Array Module := #[]
  for lib in pkg.leanLibs do
    mods := mods ++ (← (← lib.modules.fetch).await)
  let never : Array Lean.Name := #[Module.setupFacet, Module.ltarFacet, Package.optBuildCacheFacet,
    Package.buildCacheFacet, Package.optReservoirBarrelFacet, Package.reservoirBarrelFacet,
    Package.optGitHubReleaseFacet, Package.gitHubReleaseFacet]
  let mut jobs : Array OpaqueJob := #[]
  for ⟨facet, config⟩ in Lake.initFacetConfigs.toArray do
    unless config.memoize do continue
    if never.contains facet then continue
    if (facet == Module.bcFacet || facet == Module.bcoFacet) && !Lean.Internal.hasLLVMBackend () then continue
    let kind := facet.getRoot
    let targets : Array BuildKey :=
      if kind == Module.facetKind then mods.map (·.key)
      else if kind == LeanLib.facetKind then pkg.leanLibs.map (·.key)
      else if kind == Package.facetKind then #[pkg.key]
      else if kind == LeanExe.facetKind then pkg.leanExes.map (·.key)
      else #[]
    for tgt in targets do
      let key := PartialBuildKey.mk (.facet tgt (facet.replacePrefix kind .anonymous))
      jobs := jobs.push (← key.fetchIn pkg)
  for job in jobs do
    discard <| job.wait
  return .nil
