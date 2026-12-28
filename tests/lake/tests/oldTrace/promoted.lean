import Lake
import Lake.Build.RemoteExec
open Lake DSL

/-! The lakefile of the case `kept-promoted`: the build service answers again only after Lake decided P.B. -/

package kept
lean_lib P

target promoted : Unit := do
  let some b ← findModule? `P.B | error "no P.B"
  let some c ← findModule? `P.C | error "no P.C"
  discard (← b.elabArts.fetch).await
  let some down ← IO.getEnv "FAKE_DOWN_FILE" | error "no FAKE_DOWN_FILE"
  IO.FS.removeFile down
  for _ in [0:1200] do
    if (← remoteDecision?) matches some .active then
      return (← c.elabArts.fetch).map fun _ => ()
    IO.sleep 100
  error "the service did not come back"
