/-
A module whose compile waits for twice `LAKE_TEST_CLAIM_SLEEP` milliseconds (see `Claim.Slow`: `build.sh` releases the
hold `lake-test-hold-wide-two` then).
-/
#eval show IO Unit from do discard <| System.FilePath.pathExists ((← IO.appPath).withFileName "lake-test-hold-wide-two")

namespace Wide

def two := 2
