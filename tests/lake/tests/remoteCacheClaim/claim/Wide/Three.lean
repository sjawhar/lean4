/-
A module whose compile waits for three times `LAKE_TEST_CLAIM_SLEEP` milliseconds (see
`Claim.Slow`: the setting is a file under /tmp).
-/
#eval show IO Unit from do
  let tree := (← IO.currentDir).toString.map fun c => if c == '/' then '%' else c
  let setting := System.FilePath.mk "/tmp/lake-test-claim-settings" / tree / "LAKE_TEST_CLAIM_SLEEP"
  if ← setting.pathExists then
    IO.sleep (3 * (← IO.FS.readFile setting).toNat?.getD 0).toUInt32

namespace Wide

def three := 3
