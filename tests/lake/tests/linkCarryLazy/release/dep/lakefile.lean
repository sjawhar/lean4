import Lake
open Lake DSL

/-!
The dependency of `linkCarryLazy`'s `lazyBuildArchive`, with `noRelease`'s release settings: its release URL is
`https://example.com/releases/download/release/release.tgz`, whose hash the case writes into the archive's trace.
-/

package dep where
  preferReleaseBuild := true
  releaseRepo := "https://example.com"
  buildArchive := "release.tgz"

lean_lib Dep
