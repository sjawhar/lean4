import Lean
/-! A `.usage` written by a run that loaded an `--incr-load` snapshot has `noskip` set: reused commands never
call `addDecl`, so its used set may be incomplete. The same file built without the snapshot has `noskip` unset.
A run that loaded a snapshot but changed every command, so that it reuses none, has `noskip` set too, while the
changed file built without the snapshot has it unset. -/
open Lean

def noskipOf (dir : System.FilePath) (args : Array String) : IO Bool := do
  let out ← IO.Process.output { cmd := "lean", args := #[s!"--root={dir}"] ++ args, cwd := dir }
  unless out.exitCode = 0 do
    throw <| IO.userError s!"lean {args} failed ({out.exitCode}):\n{out.stdout}\n{out.stderr}"
  let j ← IO.ofExcept <| Json.parse (← IO.FS.readFile (dir / "A.usage"))
  IO.ofExcept <| j.getObjValAs? Bool "noskip"

#eval IO.FS.withTempDir fun dir => do
  IO.FS.writeFile (dir / "A.lean") "def a := 1\nexample : a = 1 := rfl\n"
  let plain ← noskipOf dir #["--incr-save=A.snap", "-o", "A.olean", "--usage=A.usage", "A.lean"]
  let loaded ← noskipOf dir #["--incr-load=A.snap", "-o", "A.olean", "--usage=A.usage", "A.lean"]
  IO.FS.writeFile (dir / "A.lean") "def b := 2\nexample : b = 2 := rfl\n"
  let changedPlain ← noskipOf dir #["-o", "A.olean", "--usage=A.usage", "A.lean"]
  let changedLoaded ← noskipOf dir #["--incr-load=A.snap", "-o", "A.olean", "--usage=A.usage", "A.lean"]
  unless !changedPlain && changedLoaded do
    throw <| IO.userError s!"every command changed: noskip {changedPlain} without the snapshot, {changedLoaded} with it"
  IO.println s!"{plain} {loaded}"
