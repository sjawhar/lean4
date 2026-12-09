import Lake
import Lake.CLI.Main

/-!
Runs `Lake.cli` with `oneShot := false` so `lake build` executes with
`BuildConfig.forgetContext := false` inside the tested `lake` executable.
-/

open Lake DSL

package driver

script runRetained (args : List String) do
  return ← Lake.cli args (oneShot := false)

script runRetainedTwice (args : List String) do
  let rc1 ← Lake.cli args (oneShot := false)
  if rc1 != 0 then return rc1
  return ← Lake.cli args (oneShot := false)
