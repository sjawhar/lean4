/-
A module whose compile fails when the build sets `LAKE_TEST_CLAIM_FAIL`: `build.sh` writes the
tree's settings in `.claim-test/`, in the package's directory, where the compile runs. The file is
not part of Lake's input hash, so two machines compile the same input with different outcomes.
-/
#eval show IO Unit from do
  if ← System.FilePath.pathExists ".claim-test/LAKE_TEST_CLAIM_FAIL" then
    throw (IO.userError "LAKE_TEST_CLAIM_FAIL is set")

namespace Claim

def flaky := 3
