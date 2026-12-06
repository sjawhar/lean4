module
import Lake

/-! # The workspace of `residentSandbox`'s cases `noCookie` and `wrongCookie`

`marker` writes `marker.txt` in the package's directory each time it builds, so that the test sees whether a build ran.
-/
open Lake DSL

package probe

lean_lib Probe

target marker pkg : Unit := Job.async do
  IO.FS.writeFile (pkg.dir / "marker.txt") "built\n"
