module
import Lake.CLI.Main

/-! Run Lake's CLI with the shared library so the timer test can inject a runtime error (INFRA-9385). -/

public def main (args : List String) : IO UInt32 := do
  let rc ← Lake.cli args (oneShot := true)
  if rc == 0 then
    let some work ← IO.getEnv "RECLIENT_TEST_DIR"
      | throw (IO.userError "expected RECLIENT_TEST_DIR")
    let pid := (← IO.FS.readFile (System.FilePath.mk work / "child-ready")).trimAscii.copy
    -- Check while Lake is still the parent, before an orphaned zombie can be reaped elsewhere.
    if ← (System.FilePath.mk "/proc" / pid).pathExists then
      throw (IO.userError s!"Lake did not reap rewrapper PID {pid}")
    IO.println s!"Lake reaped rewrapper PID {pid}"
  return rc
