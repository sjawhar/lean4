import Lake.Build.ModuleReads
import Lean.Util.ReadRecord
/-!
A removal, rename or hard link frees or moves its object, whose inode a later allocation of the same compile can get
back (LINUX-2693). Each record here holds that reuse outright: the removal of `data/flag`, which the compile did not
create, has the device and inode of a file the compile allocated at a random name. The removal must give no key; the
compile's removal of its own file at the name it allocated it at, and a failed removal in the stage, stay scratch.
So must a create at a fixed name outside the stage whose inode, once the file is gone, a scratch output got back (a
service compile's create of `data/made.txt` was keyed that way in CacheHitPerf's main-94e9b81d0235.ZUsJg4).
-/
open Lake System Lean

def check (ok : Bool) (what : String) : IO Unit :=
  unless ok do throw <| IO.userError s!"failed: {what}"

/-- The verdict on a record of the entries `reads` (`#[spelling, op, phases, state, dev, ino, created, read]`) of a
compile of the toolchain this `lean` runs from (by its real paths, as Lake passes them). -/
def verdict (dir : FilePath) (reads : Array (Array String)) : IO ModuleReads := do
  let some sysroot := (← IO.appPath).parent.bind (·.parent) | throw <| IO.userError "no sysroot"
  let real := (← IO.FS.realPath sysroot).toString
  let ranFrom := #[real, (← IO.FS.realPath (sysroot / "lib" / "lean")).toString]
  let file := dir / "reads.json"
  IO.FS.writeFile file <| Json.compress <| Json.mkObj [("version", toJson Lean.ReadRecord.version),
    ("cwd", toJson dir.toString), ("sysroot", toJson real), ("libDir", toJson s!"{real}/lib/lean"),
    ("reads", toJson reads)]
  let v ← ModuleReads.ofLeanRecord file
    {stage := some (dir / "stage").toString, stageId := some ("", ""), cutoff := false, ranFrom}
  return v.reads

#eval show IO Unit from do
  let dir := (← IO.currentDir) / "reuse"
  IO.FS.createDirAll dir
  let tmp := (dir / "tmp" / "lean-1a2b3c").toString
  let flag := (dir / "data" / "flag").toString
  -- The file the compile allocated at a random name, with the device and inode 7 and 42
  let made := #[tmp, "mktemp", "c", "file", "7", "42", "1", ""]
  for op in ["remove", "rename", "link"] do
    let r ← verdict dir #[made, #[flag, op, "c", "file", "7", "42", "", ""]]
    check (!r.known) s!"a {op} of a file the compile did not create, whose inode came back as its own: no key"
    check (r.first? == some (flag, op)) s!"the verdict names the {op}"
    let r ← verdict dir #[made, #[tmp, op, "c", "file", "7", "42", "", ""]]
    check r.known s!"a {op} of the file the compile allocated, at the name it allocated it at: scratch"
  let r ← verdict dir #[#[(dir / "stage" / "x").toString, "remove", "c", "absent", "", "", "", ""]]
  check r.known "a failed removal in the stage: scratch"
  let made := (dir / "data" / "made.txt").toString
  let output := #[(dir / "stage" / "N.ilean").toString, "create", "c", "file", "7", "43", "1", ""]
  let r ← verdict dir #[#[made, "create", "c", "file", "7", "43", "1", ""], output]
  check (!r.known) "a create at a fixed name outside the stage, whose inode came back as a scratch output: no key"
  check (r.first? == some (made, "create")) "the verdict names the create"
  let r ← verdict dir #[output]
  check r.known "the scratch output alone: scratch"
  IO.println "ok"
