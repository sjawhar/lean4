import Lean

/-!
The watch's placement of an event, on the inotify events of `fixtures/`, captured from the kernel
as the process reads them, under gVisor and under runc (`test.sh` says how): the placement function
places each event against the plain package in the directory given, and this script checks each
decision against `want`. It also feeds it an event of a descriptor
that is not in the map and an event with no name where one is needed (`unplaced`), and an `EACCES`
and an `ENOSPC` result of `inotify_add_watch` (`gap`).
The inventory of the placement's classes is `test.sh`'s `place_inventory`, through `lake resident status --place`.
Scoped-glob fixtures use `--glob-log <log> <offset> <library> <dir>` to check the build-start rescan and naming before
the fresh comparison.

`lean --run Place.lean <fixtures> <tree>`, in `lake env`, calls `Lake.Resident.placeEvents`, whose
arguments are the workspace root, the watch descriptor-to-directory map, the bytes of the events,
and failed watch additions (directory and errno). It returns one decision per event, then per
failed addition. This is the library entry point to the watch's event decoder and placement
function; it is looked up by name so that this test still elaborates against a Lake without the watch.
A decision is `names <unit> ...` (`module:<module>` for a module's own unit, `key:<key>` for
another unit, by `Lake.BuildKey.toString`), `nothing <class>` (a class of paths that names
nothing), or `fallback <reason>` (`overflow`, `unplaced`, `gap`).
-/

open System Lean

namespace Place

def IN_MODIFY : UInt32 := 0x2
def IN_ATTRIB : UInt32 := 0x4
def IN_CLOSE_WRITE : UInt32 := 0x8
def IN_MOVED_TO : UInt32 := 0x80
def IN_CREATE : UInt32 := 0x100
def IN_DELETE : UInt32 := 0x200
def IN_Q_OVERFLOW : UInt32 := 0x4000
def IN_ISDIR : UInt32 := 0x40000000

def has (mask bit : UInt32) : Bool := mask &&& bit != 0

structure Event where
  wd : Int
  mask : UInt32
  name : String

def u32At (bs : ByteArray) (i : Nat) : UInt32 :=
  bs[i]!.toUInt32 ||| (bs[i + 1]!.toUInt32 <<< 8) ||| (bs[i + 2]!.toUInt32 <<< 16) ||| (bs[i + 3]!.toUInt32 <<< 24)

def wdOf (w : UInt32) : Int :=
  if w ≥ 0x80000000 then (w.toNat : Int) - 0x100000000 else w.toNat

/-- The events of the bytes of the descriptor's reads: each a 16-byte header, then its padded name. -/
partial def events (bs : ByteArray) (i : Nat := 0) (acc : Array Event := #[]) : Array Event :=
  if i + 16 > bs.size then acc else
  let len := (u32At bs (i + 12)).toNat
  let raw := bs.extract (i + 16) (i + 16 + len)
  let upTo := (List.range raw.size).find? (raw[·]! == 0) |>.getD raw.size
  let name := (String.fromUTF8? (raw.extract 0 upTo)).getD "?"
  events bs (i + 16 + len) (acc.push { wd := wdOf (u32At bs i), mask := u32At bs (i + 4), name })

def le32 (n : UInt32) : ByteArray :=
  ⟨#[n.toUInt8, (n >>> 8).toUInt8, (n >>> 16).toUInt8, (n >>> 24).toUInt8]⟩

def eventBytes (wd : Int) (mask : UInt32) (name : String) : ByteArray :=
  let raw := if name.isEmpty then ByteArray.empty else name.toUTF8 ++ ⟨#[0]⟩
  let raw := raw ++ ⟨Array.replicate ((16 - raw.size % 16) % 16) 0⟩
  let w : UInt32 := if wd < 0 then (wd + 0x100000000).toNat.toUInt32 else wd.toNat.toUInt32
  le32 w ++ le32 mask ++ le32 0 ++ le32 raw.size.toUInt32 ++ raw

/-- What the placement must give for an event: the units it must name (`module:<m>`, or `*<suffix>` for a key that
ends with it), that it names nothing, a fallback, or no constraint. -/
inductive Want where
  | names (units : List String)
  | nothing (cls : String)
  | fallback (reason : String)
  | any

def Want.ok (want : Want) (decision : String) : Bool :=
  let words := decision.splitOn " "
  match want with
  | .names units =>
    words.head? == some "names" && units.all fun u =>
      if u.startsWith "*" then words.any (·.endsWith (String.mk (u.toList.drop 1))) else words.contains u
  | .nothing cls => words == ["nothing", cls]
  | .fallback reason => words == ["fallback", reason]
  | .any => true

def Want.describe : Want → String
  | .names units => s!"names {" ".intercalate units}"
  | .nothing cls => s!"nothing {cls}"
  | .fallback reason => s!"fallback {reason}"
  | .any => "any"

/-- What the placement must give on the plain package (library `W` with the globs `W.*`, `Warn`) for an event in the
directory `rel` (relative to the tree) on `name`. -/
def want (rel : String) (e : Event) : Want :=
  let change := has e.mask IN_MODIFY || has e.mask IN_ATTRIB || has e.mask IN_CLOSE_WRITE || has e.mask IN_MOVED_TO
  if e.wd == -1 && has e.mask IN_Q_OVERFLOW then .fallback "overflow" else
  match rel, e.name with
  | "W", "A.lean" | "W", "B.lean" | "W", "C.lean" =>
    if change then .names [s!"module:W.{String.mk (e.name.toList.take (e.name.length - 5))}"] else .any
  | "W", "New.lean" => .names ["*W:modules"]
  | "W", "Old.lean" => if has e.mask IN_DELETE then .names ["*W:modules", "module:W.Old"] else .any
  | "W", "Sub" | "W", "Fresh" => if has e.mask IN_ISDIR then .names ["*W:modules"] else .any
  | "W", ".C.tmp" => .nothing "hidden"
  | "W/Sub", "D.lean" => .names ["*W:modules", "module:W.Sub.D"]
  | "W/Fresh", "E.lean" => .names ["*W:modules"]
  | ".lake/build/lib/lean/W", "A.olean" => if change then .names ["module:W.A"] else .any
  | "", "notes.txt" => .nothing "other"
  | _, _ => .any

def check (fails : IO.Ref (Array String)) (ok : Bool) (message : String) : IO Unit := do
  unless ok do
    IO.println s!"FAIL: placeFixtures: {message}"
    fails.modify (·.push message)

/-- The watches of a fixture's decoded `.jsonl`: each `watch` row's descriptor and directory. -/
def watches (text : String) : Array (Int × String) := Id.run do
  let mut out := #[]
  for line in text.splitOn "\n" do
    let .ok j := Json.parse line | continue
    match j.getObjValAs? String "kind" with
    | .ok "watch" => pure ()
    | _ => continue
    let (.ok wd, .ok path) := (j.getObjValAs? Int "wd", j.getObjValAs? String "path") | continue
    out := out.push (wd, path)
  return out

/-- The library entry point to the event decoder and placement function, including failed watch additions. -/
abbrev Placer := String → Array (Int × String) → ByteArray → Array (String × Nat) → IO (Array String)

private unsafe def evalUnsafe (env : Environment) : IO Placer :=
  IO.ofExcept <| env.evalConst Placer {} `Lake.Resident.placeEvents (checkMeta := false)

@[implemented_by evalUnsafe]
opaque evalPlacer (env : Environment) : IO Placer

def place (placer : Option Placer) (tree : FilePath) (bytes : ByteArray)
    (ws : Array (Int × String)) (errors : Array (String × Nat)) : IO (Option (Array String)) := do
  let some f := placer | return none
  return some (← f tree.toString ws bytes errors)

/-- The scoped-rescan log, the modules-key class and the by-stat directory naming of one build. -/
def checkGlobLog (file start library dir : String) : IO UInt32 := do
  let some start := start.toNat? | throw <| IO.userError "placeFixtures: invalid log offset"
  let bytes ← IO.FS.readBinFile file
  let some text := String.fromUTF8? (bytes.extract start bytes.size) |
    throw <| IO.userError "placeFixtures: invalid watch log"
  let rows := text.splitOn "\n" |>.filterMap fun line => (Json.parse line).toOption
  let fails ← IO.mkRef #[]
  let hasString (j : Json) (key value : String) := (j.getObjValAs? String key).toOption == some value
  check fails (rows.any fun j => hasString j "kind" "globFallback" &&
    hasString j "library" library && hasString j "dir" dir)
    s!"globFallback: no rescan for {library} at {dir}"
  check fails (rows.any fun j => hasString j "kind" "classes" &&
    ((j.getObjValAs? (Array Json) "units").toOption.getD #[]).any fun u =>
      ((u.getObjValAs? String "key").toOption.getD "").endsWith s!"{library}:modules" &&
      ((u.getObjValAs? (Array String) "classes").toOption.getD #[]).contains "named")
    s!"globFallback: {library}:modules was not named"
  check fails (rows.any fun j => hasString j "kind" "build" &&
    ((j.getObjValAs? (Array Json) "named").toOption.getD #[]).any fun p =>
      hasString p "path" dir && hasString p "by" "stat")
    s!"globFallback: {dir} was not named by stat"
  let n := (← fails.get).size
  IO.println s!"placeFixtures globFallback {library}: {n} failures"
  return if n == 0 then 0 else 1

end Place

open Place in
def main (args : List String) : IO UInt32 := do
  if let ["--glob-log", file, start, library, dir] := args then
    return ← checkGlobLog file start library dir
  let [fixtures, tree] := args | throw <| IO.userError "usage: lean --run Place.lean <fixtures> <tree>"
  let fixtures : FilePath := fixtures
  let tree : FilePath ← IO.FS.realPath tree
  let fails : IO.Ref (Array String) ← IO.mkRef #[]
  -- The load that `placeEvents` runs reads Lake's `initialize` refs (`Lake.loadObserver`), which the interpreter has
  -- only where the import runs the initializers
  unsafe enableInitializersExecution
  let env ← importModules (loadExts := true) #[{ module := `Lake }, { module := `Lake.CLI.Main }] {}
  let placer ← if env.contains `Lake.Resident.placeEvents then some <$> evalPlacer env else pure none
  check fails placer.isSome "Lake.Resident.placeEvents is missing"
  -- The oracle must reject an owned path classified as `other`, and a wrong class of a path that names nothing
  check fails (!(Want.names ["module:W.A"]).ok "nothing other") "owner oracle accepted nothing other"
  check fails (!(Want.nothing "hidden").ok "nothing other") "class oracle accepted the wrong class"
  for label in ["gvisor", "runc"] do
    let bin := fixtures / s!"events-{label}.bin"
    let jsonl := fixtures / s!"events-{label}.jsonl"
    check fails ((← bin.pathExists) && (← jsonl.pathExists)) s!"{label}: no fixture {bin} with its .jsonl"
    unless (← bin.pathExists) && (← jsonl.pathExists) do continue
    let ws := watches (← IO.FS.readFile jsonl)
    if ws.isEmpty then
      check fails false s!"{label}: the fixture has no watch"
      continue
    let root := ws[0]!.2
    -- Each watch's directory, relative to the capture's root, put under the tree
    let rel (path : String) : String := String.mk ((path.toList.drop root.length).dropWhile (· == '/'))
    let mapped := ws.map fun (wd, path) =>
      let r := rel path
      (wd, if r.isEmpty then tree.toString else (tree / r).toString)
    let bytes ← IO.FS.readBinFile bin
    let evs := events bytes
    check fails (!evs.isEmpty) s!"{label}: the fixture holds no event"
    match ← place placer tree bytes mapped #[] with
    | none => check fails false s!"{label}: no placement function"
    | some lines =>
      check fails (lines.size == evs.size) s!"{label}: {lines.size} decisions for {evs.size} events"
      for e in evs, line in lines do
        let dir := (ws.find? (·.1 == e.wd)).map (rel ·.2) |>.getD "?"
        let w := want dir e
        check fails (w.ok line) s!"{label}: {dir}/{e.name} (mask {e.mask}): want {w.describe}, got {line}"
  -- An event of a descriptor not in the map, and an event with no name where the placement needs one
  let bytes := eventBytes 999 IN_MODIFY "A.lean" ++ eventBytes 2 IN_CREATE ""
  let ws := #[(1, tree.toString), (2, (tree / "W").toString)]
  let errors := #[((tree / "W").toString, 13), ((tree / ".lake" / "build").toString, 28)]
  match ← place placer tree bytes ws errors with
  | none => check fails false "synthetic: no placement function"
  | some decisions =>
    check fails (decisions.size == 4) s!"synthetic: {decisions.size} decisions for 2 events and 2 failed watches"
    check fails (decisions[0]? == some "fallback unplaced") s!"an event of a descriptor not in the map: {decisions[0]?}"
    check fails (decisions[1]? == some "fallback unplaced") s!"an event with no name: {decisions[1]?}"
    check fails (decisions[2]? == some "fallback gap") s!"inotify_add_watch EACCES: {decisions[2]?}"
    check fails (decisions[3]? == some "fallback gap") s!"inotify_add_watch ENOSPC: {decisions[3]?}"
  let n := (← fails.get).size
  IO.println s!"placeFixtures: {n} failures"
  return if n == 0 then 0 else 1
