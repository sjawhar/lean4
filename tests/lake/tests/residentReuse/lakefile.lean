module
import Lake

/-! LINUX-2856: ordinary, precompiled, input-dependent, isolated-facet, overridden-facet, every-run and held test targets. -/

open System Lake DSL

package resident_reuse

@[default_target]
lean_lib P

lean_lib Pre where
  precompileModules := true

input_file data where
  path := "data.txt"
  text := true

lean_lib Input where
  needs := #[data]

lean_lib Count

-- Only these three derived keys and module.input are fetched. In particular this
-- does not fetch Count's elabArts, setup, or any library/package module collection.
target countProbe : Unit := do
  let some mod ← findModule? `Count | error "missing Count"
  let source ← mod.lean.fetch
  let header ← mod.header.fetch
  let imports ← mod.imports.fetch
  return (source.mix header).mix imports

-- Build a declaration directly because module_facet would redeclare the built-in output type.
@[«module_facet»]
abbrev markerDepHash : ModuleFacetDecl :=
  Lake.DSL.mkModuleFacetDecl Hash `depHash fun mod => Job.async do
    return Hash.ofString (← IO.FS.readFile (mod.pkg.dir / "marker.txt"))

target observeDepHash pkg : Unit := do
  let some mod ← findModule? `Count | error "missing Count"
  let observed := pkg.dir / "observed-depHash.txt"
  (← mod.depHash.fetch).mapM fun hash => do
    IO.FS.writeFile observed hash.toString

-- `everyBuildRuns`: each run appends one line to `runs.txt`, so a build that took an earlier build's
-- result instead of running them appends none.
target runTarget pkg : Unit := Job.async do
  IO.FS.withFile (pkg.dir / "runs.txt") .append (·.putStrLn "target runTarget")

library_facet runFacet lib : Unit := Job.async do
  IO.FS.withFile (lib.pkg.dir / "runs.txt") .append (·.putStrLn s!"facet {lib.name}:runFacet")

-- `statusZero`, `statusReadOnly`: once `P.A` is built, writes `held.started` and waits (at most 120 s)
-- until `barrier.open` exists, so that the build holds a finished module while it runs.
target held pkg : Unit := do
  let some mod ← findModule? `P.A | error "missing P.A"
  (← mod.olean.fetch).mapM (prio := .dedicated) fun _ => do
    IO.FS.writeFile (pkg.dir / "held.started") ""
    for _ in [0:1200] do
      if ← (pkg.dir / "barrier.open").pathExists then return
      IO.sleep 100
    error "barrier.open did not appear within 120 s"
