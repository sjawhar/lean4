/-
A module whose compile waits for three times `LAKE_TEST_CLAIM_SLEEP` milliseconds (see
`Claim.Slow`: the setting is a file of the tree).
-/
#eval show IO Unit from do
  let setting : System.FilePath := ".claim-test/LAKE_TEST_CLAIM_SLEEP"
  if ← setting.pathExists then
    IO.sleep (3 * (← IO.FS.readFile setting).toNat?.getD 0).toUInt32

namespace Wide

def three := 3
