import Lake.Build.UsagePack
import Lake.Build.UsageCutoff
import Lake.Util.IO

/-!
LINUX-1736: usage-cutoff record parts (the key, its views record, the usage and the resolved record), pack paths, and
stamp sweeps agree with reference definitions.
The path cases include relative and absolute paths, record and non-record extensions, dotfiles, roots, repeated
and trailing separators, dotted directories, Unicode, combining characters, case variants, and backslashes.
The stamp cases keep each file's pack, computed once, across valid packs, loose records only, neither file,
invalid packs, and packs beside loose records. Both matching and mismatched stamps are compared, including
missing files. On Windows, both path fast paths fall back to `FilePath.extension` and `FilePath.withExtension`.
-/

open Lake Lake.UsagePack System Lean

namespace PackPaths

/-- An `e` followed by COMBINING ACUTE ACCENT, distinct from the precomposed `é` case. -/
def combiningE : String :=
  String.ofList ['e', Char.ofNat 0x0301]

def refOfSidecar? (sidecar : FilePath) : Option Part :=
  match sidecar.extension with
  | some "usekey" => some .usekey
  | some "usekeyviews" => some .views
  | some "usage" => some .usage
  | some "resolved" => some .resolved
  | _ => none

def refPackOf (sidecar : FilePath) : FilePath :=
  sidecar.withExtension ext

def refSidecarStamp (sidecar : FilePath) : IO (Option ModuleUsage.FileStamp) := do
  if (refOfSidecar? sidecar).isSome then
    if let some s ← ModuleUsage.fileStamp (refPackOf sidecar) then return some s
  ModuleUsage.fileStamp sidecar

def refStampIs (path : FilePath) (stamp : ModuleUsage.FileStamp) : BaseIO Bool := do
  match ← (refSidecarStamp path).toBaseIO with
  | .ok (some s) => return s == stamp
  | _ => return false

def refObservedSince (observed : ModuleUsage.ObservedAt) (files : Array (FilePath × ModuleUsage.FileStamp))
    (t0 t : UInt64) : BaseIO Bool := do
  if ← observed.after t0 then return true
  for (p, s) in files do
    unless ← refStampIs p s do return false
  observed.raise t
  return true

def check (ok : Bool) (what : String) : IO Unit :=
  unless ok do throw <| IO.userError s!"failed: {what}"

def checkPath (s : String) : IO Unit := do
  let p : FilePath := ⟨s⟩
  check (Part.ofSidecar? p == refOfSidecar? p) s!"Part.ofSidecar? {repr s}"
  check (packOf p == refPackOf p) s!"packOf {repr s}: {packOf p} != {refPackOf p}"
  check ((recordPack? p).map (·.toString) ==
    (if (refOfSidecar? p).isSome then some (refPackOf p).toString else none)) s!"recordPack? {repr s}"

def checkPaths : IO Unit := do
  let names := #["X.usekey", "X.usekeyviews", "X.usage", "X.resolved", "X.usepack", "X.olean", "X.ilean",
    "X.olean.hash", "X.trace", "X.c", ".usekey", ".usekeyviews", ".usage", ".resolved", ".hidden.usekey",
    ".hidden.usekeyviews", ".hidden.usage", ".hidden.resolved", "X.usekey.views", "X.USEKEYVIEWS",
    "x.tar.usage", "x..usage", "x.usage.", "..usage", "模块.usage", "é.usekey", combiningE ++ ".resolved", "X.USAGE",
    "X.Usage", "X.USEKEY", "X.RESOLVED", "a\\b.usage", "a\\.usage", "a.usage\\b.olean"]
  for pre in #["", "dir/", "/", "/dir/", "//", "a//", "a.usage/", "a.b/", "目录/"] do
    for name in names do checkPath (pre ++ name)
  for s in #["", "/", ".", "..", "dir/", "a//", "x.usage/", "a.usage/.", "a.usage/..", "a//b.usage",
      "a.usage/b.olean", "a.b/c.usekey", "\\", "\\\\", "C:/", "C:\\", "C:/X.usage", "C:X.usage",
      "C:\\dir\\X.usage", "\\\\server\\share\\X.usage"] do
    checkPath s

def checkSweep (file : ObservedFile) (state : String) : IO Unit := do
  let expected? ← refSidecarStamp file.path
  check ((← sidecarStamp file.path) == expected?) s!"sidecarStamp {state} {file.path}"
  check ((← stampVia file.path file.pack?) == expected?) s!"sweep stamp {state} {file.path}"
  let stamp := expected?.getD default
  let wrong := { stamp with size := stamp.size + 1 }
  for recorded in #[stamp, wrong] do
    let file := {file with stamp := recorded}
    let ref ← ModuleUsage.ObservedAt.new
    let fresh ← ModuleUsage.ObservedAt.new
    let t ← ModuleUsage.monoNow
    let want ← refObservedSince ref #[(file.path, recorded)] 0 t
    let got ← observedSince fresh #[file] 0 t
    check (got == want) s!"sweep {state} {file.path}"
    check ((← fresh.after 0) == (← ref.after 0)) s!"observation {state} {file.path}"
    check (!(← fresh.after t) && !(← ref.after t)) s!"observation bound {state} {file.path}"

def checkStamps : IO Unit := do
  let dir : FilePath := "files"
  IO.FS.createDirAll dir
  let stems := #["X", ".hidden", "x.tar", "x.", "模块", combiningE]
  let records := stems.flatMap fun stem =>
    #["usekey", "usekeyviews", "usage", "resolved"].map fun e => dir / s!"{stem}.{e}"
  let packs := stems.map fun stem => dir / s!"{stem}.usepack"
  let others := #[".usekey", ".usekeyviews", ".usage", ".resolved", "X.olean", "X.ilean", "X.olean.hash", "X.trace",
    "X.c", "X.USAGE", "X.Usage", "x.usage."].map fun (name : String) => dir / name
  for p in others do IO.FS.writeFile p "non-record"
  let paths := records ++ packs ++ others ++ #[dir / "missing.usage", dir / "missing.olean"]
  let absolute ← IO.FS.realPath dir
  let absolutePaths := paths.map fun p => absolute / p.fileName.getD ""
  let files := (paths ++ absolutePaths).map fun p => ObservedFile.ofPath p default
  for state in #["valid pack", "loose only", "neither", "invalid pack", "pack and loose"] do
    for p in records ++ packs do removeFileIfExists p
    if state == "valid pack" || state == "pack and loose" then
      for p in packs do
        write p (some "key".toUTF8) (some (.held "views".toUTF8)) (some (.held "usage".toUTF8))
          (some (.held "resolved".toUTF8))
    if state == "invalid pack" then
      for p in packs do IO.FS.writeFile p "not a pack"
    if state == "loose only" || state == "pack and loose" then
      for p in records do IO.FS.writeFile p "loose record"
    for file in files do checkSweep file state

#eval show IO Unit from do
  checkPaths
  checkStamps
  IO.println "ok"

end PackPaths
