import Lake
open System Lake DSL

/-!
`residentWatch`'s `walkRemovedUnit` and `walkFailedUnit`: the module `WB` of a library that
precompiles its imports, so that its `presetup` fetches the package's extern library `wext`, and the
module `WA` of another library, which imports `WB`.
-/

package walkA

lean_lib WB where
  precompileImports := true

lean_lib WA

target wext.o pkg : FilePath := do
  let oFile := pkg.buildDir / "c" / "wext.o"
  let srcJob ← inputTextFile <| pkg.dir / "wext.c"
  let weakArgs := #["-I", (← getLeanIncludeDir).toString]
  buildO oFile srcJob weakArgs #["-fPIC"] "cc" getLeanTrace

extern_lib wext pkg := do
  let o ← wext.o.fetch
  buildStaticLib (pkg.staticLibDir / nameToStaticLib "wext") #[o]
