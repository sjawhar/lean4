/-
A module whose compile fails when the build sets `LAKE_TEST_CLAIM_FAIL`: `build.sh` writes the
tree's settings in `/tmp/lake-test-claim-settings/<the tree's path, `/` as `%`>`, which the compile
finds from its working directory, the package's. The file is under /tmp, which no compile's read
record holds, so it is not part of Lake's input hash, and two machines compile the same input with
different outcomes.
-/
#eval show IO Unit from do
  let tree := (← IO.currentDir).toString.map fun c => if c == '/' then '%' else c
  let dir := System.FilePath.mk "/tmp/lake-test-claim-settings" / tree
  if ← (dir / "LAKE_TEST_CLAIM_FAIL").pathExists then
    throw (IO.userError "LAKE_TEST_CLAIM_FAIL is set")

namespace Claim

def flaky := 3
