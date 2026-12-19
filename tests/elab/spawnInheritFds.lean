/-!
`IO.Process.SpawnArgs.inheritFds` passes descriptors of this process to one child under the same numbers: a handle,
close-on-exec as every handle, is open in a shell spawned with its descriptor in `inheritFds` and not in one spawned
without it, and a descriptor that is not open fails the spawn. The shell lists the files its own descriptors refer to,
after its `exec` has closed every descriptor marked close-on-exec.
-/

def testFile : System.FilePath := "spawnInheritFds.lean.tmp"

/-- Whether a shell spawned with (`pass`) or without the descriptor of a handle of `testFile` has a descriptor of it. -/
def inChild (pass : Bool) : IO Bool := do
  let h ← IO.FS.Handle.mk testFile .write
  let fd ← h.fd
  let out ← IO.Process.output {
    cmd := "sh", args := #["-c", "for f in /proc/$$/fd/*; do readlink \"$f\"; done"]
    inheritFds := if pass then #[fd] else #[] }
  -- a use after the spawn, so that the handle is still open while the shell runs
  h.flush
  let path := (← IO.FS.realPath testFile).toString
  return (out.stdout.splitOn "\n").contains path

/-- info: (true, false, true) -/
#guard_msgs in
#eval show IO (Bool × Bool × Bool) from do
  -- the child lists its descriptors through Linux's `/proc`
  unless System.Platform.isLinux do return (true, false, true)
  unless ← System.FilePath.pathExists "/proc/self/fd" do
    throw <| IO.userError "/proc/self/fd is not available"
  let passed ← inChild true
  let notPassed ← inChild false
  IO.FS.removeFile testFile
  let closed := (← (IO.Process.output { cmd := "true", inheritFds := #[987] }).toBaseIO) matches .error _
  return (passed, notPassed, closed)
