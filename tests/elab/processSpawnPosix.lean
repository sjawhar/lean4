/-!
`IO.Process.spawn` goes through `posix_spawn` on Unix (previously `fork` + `exec`). These checks pin down the
semantics the two implementations must agree on: inherited and private environments with `set`/`unset`
entries applied in order, `cwd`, the three stdio modes, `setsid`, the search of the child's `PATH` (or of the C
library's default path where the child has none), including an entry too long to search, the error where no entry
runs and an entry relative to the child's `cwd` (also under a `cwd` too long to join with it), a script without a
`#!` line, and the failure of a command that cannot be executed.
-/

def run (args : IO.Process.SpawnArgs) : IO String := do
  let out ← IO.Process.output args
  unless out.exitCode == 0 do
    throw <| .userError s!"exit code {out.exitCode}: {out.stderr}"
  return out.stdout.trimAsciiEnd.copy

/-- An inherited variable, an overridden one, a new one and an unset one, in one spawn. -/
def envTest : IO String := do
  let out ← run {
    cmd := "sh"
    args := #["-c", "echo \"${LEAN_SPAWN_A-unsetA}|${LEAN_SPAWN_B-unsetB}|${LEAN_SPAWN_C-unsetC}|${PATH:+path}\""]
    env := #[("LEAN_SPAWN_A", some "a"), ("LEAN_SPAWN_B", some "b"), ("LEAN_SPAWN_B", none), ("LEAN_SPAWN_C", some "")]
  }
  return out

/-- info: "a|unsetB||path" -/
#guard_msgs in #eval envTest

/-- A later entry for the same variable wins. -/
def envOrderTest : IO String := run {
  cmd := "sh", args := #["-c", "echo \"$LEAN_SPAWN_A\""]
  env := #[("LEAN_SPAWN_A", some "first"), ("LEAN_SPAWN_A", some "second")]
}

/-- info: "second" -/
#guard_msgs in #eval envOrderTest

/-- Without `inheritEnv`, only the given entries exist (`PATH` is needed to find `sh`; a shell may add a
few variables of its own, so a variable that is always inherited otherwise is checked instead of the whole
environment). -/
def privateEnvTest : IO String := run {
  cmd := "/bin/sh", args := #["-c", "echo \"${LEAN_SPAWN_ONLY-unset}|${HOME-unset}|${LEAN_SPAWN_A-unset}\""]
  env := #[("LEAN_SPAWN_ONLY", some "1")]
  inheritEnv := false
}

/-- info: "1|unset|unset" -/
#guard_msgs in #eval privateEnvTest

def cwdTest : IO Bool := do
  let out ← run { cmd := "pwd", cwd := some "/" }
  return out == "/"

/-- info: true -/
#guard_msgs in #eval cwdTest

/-- `null` stdio: no input to read, no output seen by the parent. -/
def nullStdioTest : IO (UInt32 × String) := do
  let child ← IO.Process.spawn {
    cmd := "sh", args := #["-c", "cat; echo out; echo err >&2"]
    stdin := .null, stdout := .null, stderr := .null
  }
  let rc ← child.wait
  let out ← run { cmd := "sh", args := #["-c", "cat; echo only"], stdin := .null }
  return (rc, out)

/-- info: (0, "only") -/
#guard_msgs in #eval nullStdioTest

/-- A command that cannot be executed fails either at `spawn` (an `IO.Error`) or in the child (exit code 255). -/
def execFailureTest : IO String := do
  try
    let child ← IO.Process.spawn { cmd := "/nonexistent/lean-spawn-test", stderr := .null }
    let rc ← child.wait
    return if rc == 255 then "failed" else s!"unexpected exit code {rc}"
  catch _ =>
    return "failed"

/-- info: "failed" -/
#guard_msgs in #eval execFailureTest

/-- With `setsid`, the child is the leader of a new session (checked with `ps` on Linux, whose `sid` column
is portable there; elsewhere the check is skipped). -/
def setsidTest : IO String := do
  let uname ← run { cmd := "uname" }
  unless uname == "Linux" do return "ok"
  let out ← run { cmd := "/bin/sh", args := #["-c", "ps -o sid= -p $$ | tr -d ' '; ps -o pid= -p $$ | tr -d ' '"], setsid := true }
  match out.splitOn "\n" with
  | [sid, pid] => return if sid == pid then "ok" else s!"sid {sid} ≠ pid {pid}"
  | _ => return s!"unexpected output {repr out}"

/-- info: "ok" -/
#guard_msgs in #eval setsidTest

def writeExecutable (path : System.FilePath) (content : String) : IO Unit := do
  IO.FS.writeFile path content
  IO.setAccessRights path { user := { read := true, write := true, execution := true } }

/-- A command without a `/` is looked up in the `PATH` that the spawn's `env` sets, as `execvp` in the child
does, not in the parent's. The command's name is new to this run, so no directory of the parent's `PATH` holds it
(Unix only). -/
def childPathTest : IO String := do
  if System.Platform.isWindows then return "ran"
  IO.FS.withTempDir fun dir => do
    let name := s!"lean-spawn-child-path-{← IO.Process.getPID}-{← IO.rand 0 1000000000}"
    writeExecutable (dir / name) "#!/bin/sh\necho ran\n"
    run { cmd := name, env := #[("PATH", some dir.toString)] }

/-- info: "ran" -/
#guard_msgs in #eval childPathTest

/-- An entry of the child's `PATH` too long to search (4096 bytes: Linux's `PATH_MAX`, and above macOS's
`MAXPATHLEN`) is skipped, as `execvp` skips it, and the command is found in the next entry (Unix only). -/
def overlongEntryTest : IO String := do
  if System.Platform.isWindows then return "ran"
  IO.FS.withTempDir fun dir => do
    let name := s!"lean-spawn-overlong-entry-{← IO.Process.getPID}-{← IO.rand 0 1000000000}"
    writeExecutable (dir / name) "#!/bin/sh\necho ran\n"
    run { cmd := name, env := #[("PATH", some s!"{"".pushn 'x' 4096}:{dir}")] }

/-- info: "ran" -/
#guard_msgs in #eval overlongEntryTest

/-- The first line of the error of a spawn that cannot start, or `started`. -/
def spawnError (args : IO.Process.SpawnArgs) : IO String := do
  try
    discard <| IO.Process.output args
    return "started"
  catch e =>
    return ((toString e).splitOn "\n").head!

/-- Where no entry of the child's `PATH` runs the command and none denies access, glibc's `execvp` reports the last
entry's error, here `ENOTDIR` for an entry that is a regular file, and Apple's reports `ENOENT` (Unix only). -/
def notDirEntryTest : IO String := do
  if System.Platform.isWindows then return "ok"
  IO.FS.withTempDir fun dir => do
    IO.FS.writeFile (dir / "file") ""
    let name := s!"lean-spawn-absent-{← IO.Process.getPID}-{← IO.rand 0 1000000000}"
    let err ← spawnError { cmd := name, env := #[("PATH", some (dir / "file").toString)] }
    let want := if System.Platform.isOSX then "no such file or directory (error code: 2)"
      else "inappropriate type (error code: 20, not a directory)"
    return if err == want then "ok" else err

/-- info: "ok" -/
#guard_msgs in #eval notDirEntryTest

/-- `.`, spelled so that it differs from the parent's `PATH`: a child `PATH` equal to the parent's would take
`posix_spawnp` instead of the search in the parent. -/
def dotPath : IO String := return if (← IO.getEnv "PATH") == some "." then "./" else "."

/-- A relative entry of the child's `PATH` is searched from the child's `cwd`: a file there that may not be run gives
`EACCES`, also where the parent's directory has no such file (Unix only). -/
def cwdAccessTest : IO String := do
  if System.Platform.isWindows then return "ok"
  IO.FS.withTempDir fun dir => do
    let name := s!"lean-spawn-not-executable-{← IO.Process.getPID}-{← IO.rand 0 1000000000}"
    IO.FS.writeFile (dir / name) "#!/bin/sh\necho ran\n"
    let err ← spawnError { cmd := name, cwd := some dir, env := #[("PATH", some (← dotPath))] }
    return if err == "permission denied (error code: 13)" then "ok" else err

/-- info: "ok" -/
#guard_msgs in #eval cwdAccessTest

/-- The same where `cwd` and the candidate `./name` each fit in a path but not joined: `cwd` is 100 bytes short of
the limit (`MAXPATHLEN` on macOS, `PATH_MAX` on Linux), built from components of at most 200 bytes, and `name` has
200 bytes. The file is written in a short directory that is then moved to `cwd`, and moved back before the temporary
directory is removed by full paths (Unix only). -/
def deepCwdAccessTest : IO String := do
  if System.Platform.isWindows then return "ok"
  IO.FS.withTempDir fun dir => do
    let target := (if System.Platform.isOSX then 1024 else 4096) - 100
    let mut parent := dir
    while parent.toString.utf8ByteSize + 203 ≤ target do
      parent := parent / "".pushn 'd' 200
    IO.FS.createDirAll parent
    let cwd := parent / "".pushn 'e' (target - parent.toString.utf8ByteSize - 1)
    let pre := s!"lean-spawn-deep-{← IO.Process.getPID}-{← IO.rand 0 1000000000}-"
    let name := pre.pushn 'n' (200 - pre.utf8ByteSize)
    let stage := dir / "stage"
    IO.FS.createDirAll stage
    IO.FS.writeFile (stage / name) "#!/bin/sh\necho ran\n"
    IO.FS.rename stage cwd
    try
      let err ← spawnError { cmd := name, cwd := some cwd, env := #[("PATH", some (← dotPath))] }
      return if err == "permission denied (error code: 13)" then "ok" else err
    finally
      IO.FS.rename cwd stage

/-- info: "ok" -/
#guard_msgs in #eval deepCwdAccessTest

/-- An executable file without a `#!` line runs through `/bin/sh`, as with `execvp` (Unix only). -/
def noShebangTest : IO String := do
  if System.Platform.isWindows then return "ran"
  IO.FS.withTempDir fun dir => do
    let path := dir / "lean-spawn-no-shebang"
    writeExecutable path "echo ran\n"
    run { cmd := path.toString }

/-- info: "ran" -/
#guard_msgs in #eval noShebangTest

/-- Where the child's environment has no `PATH`, a command without a `/` is looked up in the C library's default
path, as `execvp` in the child does, not in the parent's `PATH`. The spawn runs in a second `lean` whose own
`PATH` is a new directory alone, and its command is `true`, which the default path holds (Unix only). -/
def defaultPathTest : IO String := do
  if System.Platform.isWindows then return "0"
  IO.FS.withTempDir fun dir => do
    let main := dir / "main.lean"
    IO.FS.writeFile main
      "def main : IO Unit := do\n  let out ← IO.Process.output { cmd := \"true\", env := #[(\"PATH\", none)] }\n  IO.print out.exitCode\n"
    run { cmd := (← IO.appPath).toString, args := #["--run", main.toString], env := #[("PATH", some dir.toString)] }

/-- info: "0" -/
#guard_msgs in #eval defaultPathTest
