/-!
`IO.Process.SpawnArgs.inheritFds` passes descriptors of this process to one child under the same numbers: the
descriptor of a handle, close-on-exec as every handle, is open in a shell spawned with it in `inheritFds` and closed in
one spawned without it, and a descriptor that is not open fails the spawn. The shell tests whether the descriptor is
open by redirecting a command's output to it, after its `exec` has closed every descriptor marked close-on-exec. On
Windows, where no descriptor can be passed, a spawn that passes one fails.
-/

def testFile : System.FilePath := "spawnInheritFds.lean.tmp"

/-- Whether descriptor `fd` is open in a shell spawned with (`pass`) or without `fd` in `inheritFds`. -/
def openInChild (fd : UInt32) (pass : Bool) : IO Bool := do
  let out ← IO.Process.output {
    cmd := "sh", args := #["-c", s!"if ( : >&{fd} ) 2>/dev/null; then echo open; else echo closed; fi"]
    inheritFds := if pass then #[fd] else #[] }
  return out.stdout.trimAscii == "open"

/-- The number of the descriptor of a handle of `testFile` that is closed again when this returns. -/
def closedFd : IO UInt32 := do
  let h ← IO.FS.Handle.mk testFile .write
  h.fd

#guard_msgs in
#eval show IO Unit from do
  if System.Platform.isWindows then
    let r ← (IO.Process.output { cmd := "cmd", args := #["/c", "exit 0"], inheritFds := #[0] }).toBaseIO
    unless r matches .error _ do
      throw <| IO.userError "a spawn that passes a descriptor succeeded on Windows"
    return
  let h ← IO.FS.Handle.mk testFile .write
  let fd ← h.fd
  let passed ← openInChild fd true
  let notPassed ← openInChild fd false
  -- a use after the spawns, so that the handle is still open while the shells run
  h.flush
  unless passed do throw <| IO.userError s!"descriptor {fd} is closed in a shell it was passed to"
  if notPassed then throw <| IO.userError s!"descriptor {fd} is open in a shell it was not passed to"
  let closed ← closedFd
  -- the descriptor is closed in this process: setting its flag fails
  unless (← (IO.FS.Handle.setFdInheritable closed false).toBaseIO) matches .error _ do
    throw <| IO.userError s!"descriptor {closed} is still open"
  let r ← (IO.Process.output { cmd := "true", inheritFds := #[closed] }).toBaseIO
  unless r matches .error _ do
    throw <| IO.userError s!"a spawn that passes the closed descriptor {closed} succeeded"
  IO.FS.removeFile testFile
