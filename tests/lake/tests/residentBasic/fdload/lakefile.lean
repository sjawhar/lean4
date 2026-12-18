import Lake
open Lake DSL

/-! # The workspace of `residentBasic`'s case `fdLoad`

Elaborating this lakefile runs a child that inherits Lake's descriptors and writes the line `LOAD-LINE` to descriptor
2, past Lean's streams (which `run_io` captures), as native code that a workspace load runs can.
-/

package fdload

def loadWriter : Unit := run_io do
  let child ← IO.Process.spawn {cmd := "/bin/sh", args := #["-c", "echo LOAD-LINE >&2"]}
  let rc ← child.wait
  unless rc == 0 do
    throw <| IO.userError s!"the writer exited with {rc}"

target noop : Unit := return .nil
