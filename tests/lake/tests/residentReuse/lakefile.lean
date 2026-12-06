module
import Lake

/-! LINUX-2856: ordinary, precompiled, input-dependent, isolated-facet and overridden-facet test targets. -/

open System Lake DSL

package resident_reuse

@[default_target]
lean_lib P

lean_lib Pre where
  precompileModules := true

lean_lib UsesPre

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
