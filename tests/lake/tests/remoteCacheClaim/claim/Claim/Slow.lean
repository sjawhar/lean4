/-
A module whose compile waits for `LAKE_TEST_CLAIM_SLEEP` milliseconds, and then until the file that
`LAKE_TEST_CLAIM_GATE` names exists: `build.sh` writes these settings of the tree's build in
`.claim-test/`, in the package's directory, where the compile runs. Those files are not part of
Lake's input hash, so one machine can hold the claim of this input while another waits for it.
-/
#eval show IO Unit from do
  let setting (name : String) : IO (Option String) := do
    let file : System.FilePath := System.FilePath.mk ".claim-test" / name
    if ← file.pathExists then return some (← IO.FS.readFile file) else return none
  if let some ms ← setting "LAKE_TEST_CLAIM_SLEEP" then
    IO.sleep (ms.toNat?.getD 0).toUInt32
  if let some gate ← setting "LAKE_TEST_CLAIM_GATE" then
    repeat
      if ← System.FilePath.pathExists gate then break
      IO.sleep 100

namespace Claim

def slow := 4
