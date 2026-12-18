import Lake
open Lake DSL

/-!
`linkCarryLazy`'s `lazyBuildArchive`: a package that requires `dep`, whose build archive the case packs and unpacks
again with `lake build dep:release`.
-/

package test

require dep from git "dep" @ "release"
