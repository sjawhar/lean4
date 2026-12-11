module
import Lake

/-! # The workspace of `residentLog`

`LogLib` builds and `Broken` fails. `nested` runs `lake build` from inside a build, in the package `inner`, and writes
the pid of that `lake` to the file `RESIDENT_LOG_NESTED_PID` names. `slow` writes the file `RESIDENT_LOG_STARTED`
names, then waits (at most 60 s) until the file `RESIDENT_LOG_GO` names exists.
-/
open Lake DSL

package log

lean_lib LogLib

lean_lib Broken

target nested : Unit := do
  let lake := (← IO.getEnv "RESIDENT_LOG_LAKE").getD "lake"
  let inner := (← IO.getEnv "RESIDENT_LOG_INNER").getD "inner"
  let pidFile := (← IO.getEnv "RESIDENT_LOG_NESTED_PID").getD "nested.pid"
  let out ← IO.Process.output {
    cmd := "/bin/sh"
    args := #["-c", "echo $$ > \"$1\" && exec \"$2\" build -d \"$3\"", "sh", pidFile, lake, inner]
  }
  unless out.exitCode == 0 do
    error s!"the nested `lake build` exited with {out.exitCode}:\n{out.stdout}{out.stderr}"
  return .nil

target slow : Unit := Job.async (prio := .dedicated) do
  let started : System.FilePath := ⟨(← IO.getEnv "RESIDENT_LOG_STARTED").getD "started"⟩
  let go : System.FilePath := ⟨(← IO.getEnv "RESIDENT_LOG_GO").getD "go"⟩
  IO.FS.writeFile started ""
  for _ in [0:600] do
    if ← go.pathExists then break
    IO.sleep 100
