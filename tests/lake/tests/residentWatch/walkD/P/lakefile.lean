import Lake
open Lake DSL

/-! The dependency of `residentWatch`'s `walkD` package, with a release that cannot be downloaded (as `noRelease`'s). -/

package P where
  preferReleaseBuild := true
  releaseRepo := "https://example.com"
  buildArchive := "release.tgz"

lean_lib PL

lean_lib Duplicate where
  roots := #[`M]
