/-
A module whose compile, when the build sets `LAKE_TEST_REBUILD_GATE` to a directory, makes the file
`started` there and then waits until the file `go` is there too (and fails after 300 s, which only
ends a hang). `build.sh` writes the setting in `/tmp/lake-test-claim-settings/<the tree's path, `/`
as `%`>`, which the compile finds from its working directory, the package's, and the gate directory
is under /tmp too. No compile's read record holds a file under /tmp, so neither is part of Lake's
input hash, and a build can hold this compile while the outputs of an earlier compile, which did not
wait, describe the same input.
-/
#eval show IO Unit from do
  let tree := (← IO.currentDir).toString.map fun c => if c == '/' then '%' else c
  let setting := System.FilePath.mk "/tmp/lake-test-claim-settings" / tree / "LAKE_TEST_REBUILD_GATE"
  if ← setting.pathExists then
    let dir ← IO.FS.readFile setting
    IO.FS.writeFile (System.FilePath.mk dir / "started") ""
    let deadline := (← IO.monoMsNow) + 300000
    repeat
      if ← (System.FilePath.mk dir / "go").pathExists then break
      if (← IO.monoMsNow) ≥ deadline then
        throw <| IO.userError s!"{dir}/go did not appear within 300 s"
      IO.sleep 100

namespace Rebuild

def held := 5
