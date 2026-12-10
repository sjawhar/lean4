import Lake
open System Lake DSL

/-!
The natives package of `residentWatch`: the library `L` (modules `L`, `L.M` and `L.R`, the root of the
executable `app`), the library `N`, whose default facets are its static and shared libraries, the
precompiled library `P`, and the package's extern library `natc`, built from `natc.c` with `cc`,
whose function warns at each build that fetches it.
-/

package natives

@[default_target]
lean_lib L

@[default_target]
lean_lib N where
  defaultFacets := #[LeanLib.staticFacet, LeanLib.sharedFacet]

@[default_target]
lean_lib P where
  precompileModules := true

@[default_target]
lean_exe app where
  root := `L.R

target natc.o pkg : FilePath := do
  let oFile := pkg.buildDir / "c" / "natc.o"
  let srcJob ← inputTextFile <| pkg.dir / "natc.c"
  let weakArgs := #["-I", (← getLeanIncludeDir).toString]
  buildO oFile srcJob weakArgs #["-fPIC"] "cc" getLeanTrace

extern_lib natc pkg := do
  logWarning "natives: the extern library natc"
  let o ← natc.o.fetch
  buildStaticLib (pkg.staticLibDir / nameToStaticLib "natc") #[o]
