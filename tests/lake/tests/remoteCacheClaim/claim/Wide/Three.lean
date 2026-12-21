/-
A module whose compile waits for three times `LAKE_TEST_CLAIM_SLEEP` milliseconds (see `Claim.Slow`: `build.sh` releases the
hold `lake-test-hold-wide-three` then).
-/
#eval show IO Unit from do discard <| System.FilePath.pathExists ((← IO.appPath).withFileName "lake-test-hold-wide-three")

namespace Wide

def three := 3
