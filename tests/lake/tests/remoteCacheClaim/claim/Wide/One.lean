/-
A module whose compile waits for `LAKE_TEST_CLAIM_SLEEP` milliseconds (see `Claim.Slow`: `build.sh` releases the
hold `lake-test-hold-wide-one` then).
-/
#eval show IO Unit from do discard <| System.FilePath.pathExists ((← IO.appPath).withFileName "lake-test-hold-wide-one")

namespace Wide

def one := 1
