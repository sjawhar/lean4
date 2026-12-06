module
import Lake

/-! Tests the resident process's environment, CLI options, and load inputs for LINUX-2856. -/

open Lake DSL

public section

package residentKey

require leanDep from "leanDep"
require tomlDep from "tomlDep"

def configuredValue := (get_config? marker).getD "default"

target observe pkg : Unit := Job.async do
  let value := (← IO.getEnv "RESIDENT_KEY_VALUE").getD "unset"
  let call := (← IO.getEnv "PI_TOOL_CALL_ID").getD "unset"
  let ignored := (← IO.getEnv "RESIDENT_IGNORED").getD "unset"
  IO.FS.writeFile (pkg.dir / "observed") s!"{value}\n{call}\n{ignored}\n"

target configured pkg : Unit := Job.async do
  IO.FS.writeFile (pkg.dir / "configured") configuredValue

target warn : Unit := Job.async do
  logWarning "resident-key-warning"

target hold pkg : Unit := Job.async (prio := .dedicated) do
  IO.FS.writeFile (pkg.dir / "started") ""
  for _ in [0:1200] do
    if ← (pkg.dir / "go").pathExists then return
    IO.sleep 50
  error "residentKey hold timed out"

lean_lib P
