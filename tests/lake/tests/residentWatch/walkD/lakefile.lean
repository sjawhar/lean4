import Lake
open System Lake DSL

/-!
`residentWatch`'s `walkCacheProbe` and `buildCacheDep`: the root's module `M` imports `PL` of the path
dependency `P`, whose build cache is a GitHub release that cannot be downloaded.
-/

package walkD

require P from "P"

@[default_target]
lean_lib M
