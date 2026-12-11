import Lake
open System Lake DSL

/-!
`residentWatch`'s `walkFirstRun`: a package with no extern library. `L1` precompiles its modules; its
module `V` imports `M` of the plain library `L`, which also holds `M2`; `M2` imports `W` of the plain
library `L2`, whose `moreLinkLibs` holds the target `l2lib`, a shared library built from `l2c.c`, which no build
of `walkFirstRun` fetches (`sharedReach` makes `L2` precompile its modules, so that `M2` fetches it).
-/

package walkB

lean_lib L1 where
  roots := #[`V]
  precompileModules := true

lean_lib L where
  roots := #[`M, `M2]

target l2c.o pkg : FilePath := do
  let oFile := pkg.buildDir / "c" / "l2c.o"
  let srcJob ← inputTextFile <| pkg.dir / "l2c.c"
  buildO oFile srcJob #[] #["-fPIC"] "cc"

target l2lib pkg : Dynlib := do
  let o ← l2c.o.fetch
  let weakArgs := #["-L", (← getLeanLibDir).toString]
  buildSharedLib "l2c" (pkg.sharedLibDir / nameToSharedLib "l2c") #[o] #[] weakArgs (← getLeanLinkSharedFlags) "cc"
    getLeanTrace

lean_lib L2 where
  roots := #[`W]
  moreLinkLibs := #[l2lib]
