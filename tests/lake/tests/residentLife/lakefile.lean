module
import Lake

/-! Tests resident startup, death, cancellation, nesting, idle exit, and the hash of the Lake build. -/

open Lake DSL

public section

package residentLife

lean_lib P

target hold pkg : Unit := Job.async (prio := .dedicated) do
  IO.FS.writeFile (pkg.dir / "started") ""
  for _ in [0:1200] do
    if ← (pkg.dir / "go").pathExists then return
    IO.sleep 50
  error "residentLife hold timed out"

target turnstile pkg : Unit := Job.async (prio := .dedicated) do
  let waiting := pkg.dir / "turnstile.waiting"
  let gate := pkg.dir / "turnstile.open"
  IO.FS.writeFile waiting ""
  for _ in [0:1200] do
    if ← gate.pathExists then
      IO.FS.removeFile gate
      IO.FS.removeFile waiting
      return
    IO.sleep 50
  error "residentLife turnstile timed out"

target nested pkg : Unit := Job.async (prio := .dedicated) do
  let some lake ← IO.getEnv "LAKE_FOR_NESTED" | error "LAKE_FOR_NESTED is unset"
  let child ← spawnProc {
    cmd := lake
    args := #["build", "-d", (pkg.dir / "nested").toString, "P"]
  }
  IO.FS.writeFile (pkg.dir / "nested-client") (toString child.pid)
  let status ← child.wait
  unless status == 0 do error s!"nested build exited {status}"
