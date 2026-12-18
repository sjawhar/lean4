module
import Lake

/-! # The workspace of `residentBasic`'s cases `fdWrites` and `fdExit`

Each target runs a child that inherits Lake's descriptors and writes the line `OUT-LINE` to descriptor 1 and the line
`ERR-LINE` to descriptor 2, past Lean's streams, as native code that a build runs can. `fdExit` then ends the build with
code 5 (`exitBuild`).
-/
open Lake DSL

package fdout

target fdWrites : Unit := do
  let child ← IO.Process.spawn {cmd := "/bin/sh", args := #["-c", "echo OUT-LINE; echo ERR-LINE >&2"]}
  let rc ← child.wait
  unless rc == 0 do
    error s!"the writer exited with {rc}"
  return .nil

target fdExit : Unit := do
  let child ← IO.Process.spawn {cmd := "/bin/sh", args := #["-c", "echo OUT-LINE; echo ERR-LINE >&2"]}
  let rc ← child.wait
  unless rc == 0 do
    error s!"the writer exited with {rc}"
  exitBuild 5
