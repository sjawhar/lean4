/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Util.IO
public import Lean.Data.Json.Basic
import Lake.Util.Sha256
import Lake.Version
import Lean.Data.Json
public import Std.Data.HashMap
public import Std.Data.HashSet
import Std.Sync.Mutex
import Init.Data.String.Search
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Init.Data.String.Pattern.String
import Init.Data.Array.QSort
import Init.Data.ToString.Macro
import Init.While

/-! # keepreuse2856: each tree's record of the links that Lake made (plan v117, rule 9)

The probe arm `keepreuse2856` of LINUX-2856 (it never lands on the branch). Every hard link that Lake makes goes through
`hardLinkRecorded` (`Util/IO.lean`), which keeps the new name in this process's list. At the end of each build, and of
each `lake cache` command that links, `flushLinkRecord` appends the list to the tree's record under `flock` on
`<key>.lock` in the cache's `links/` (`<key>`: the first 32 hexadecimal digits of the SHA-256 of the real path of the
workspace's root), which is never replaced: the names to `<key>.jsonl`, one stamp line for each directory in which the
build recorded a name to `<key>.dirs.jsonl`. Each file starts with the header `{"v":1,"root":…,"lake":…,"size":…}`
(`size`: the file's size after that write). A name's line is `{"p":…,"d":…,"i":…,"pd":…,"pi":…,"c":…,"f":…}`, a stamp
line `{"dir":…,"d":…,"i":…,"c":…,"f":…,"k":…}`, where `k` is the flush at which the directory's chain starts: the carry
(`linkCarryCheck`, before the first function that a build runs) keeps the `k` of a directory that nobody changed since
its latest stamp. Past twice a header's `size` and 1 MiB, a flush rewrites both files, the stamps first.

`readLinkRecords` is the keep's reader, the one place that decides whether a checked file's extra links are Lake's own.
-/

open System Lean

namespace Lake

/-- The records' directory of the Lake cache at `cacheDir`. -/
public def linkRecordDir (cacheDir : FilePath) : FilePath :=
  cacheDir / "links"

/-- The key of the tree whose root is `root` (the first 32 hexadecimal digits of the SHA-256 of its real path), with
that real path. -/
public def linkRecordKey (root : FilePath) : IO (String × FilePath) := do
  let real ← IO.FS.realPath root
  return (((sha256Bytes real.toString.toUTF8).hex.take 32).toString, real)

/-- `N2856_LINK_CARRY=off`, read at the process's start: each stamp line's `k` is its own flush (`nocarry2856`). -/
builtin_initialize linkCarryOff : Bool ← (· == some "off") <$> IO.getEnv "N2856_LINK_CARRY"

def natOf (j : Json) (k : String) : Option Nat :=
  (j.getObjValAs? Nat k).toOption

def strOf (j : Json) (k : String) : Option String :=
  (j.getObjValAs? String k).toOption

def headerLine (root : FilePath) (size : Nat) : String :=
  (Json.mkObj [("v", toJson (1 : Nat)), ("root", toJson root.toString), ("lake", toJson versionString),
    ("size", toJson size)]).compress

/-- The header of a file whose lines after it take `body` bytes, with the file's size after the write. -/
def withHeader (root : FilePath) (body : Nat) : String := Id.run do
  let mut size := body
  for _ in [0:8] do
    let next := (headerLine root size).utf8ByteSize + 1 + body
    if next == size then break
    size := next
  return headerLine root size

def nameLine (n : LinkName) (f : Nat) : String :=
  (Json.mkObj [("p", toJson n.path.toString), ("d", toJson n.dev.toNat), ("i", toJson n.ino.toNat),
    ("pd", toJson n.pdev.toNat), ("pi", toJson n.pino.toNat), ("c", toJson n.ctime), ("f", toJson f)]).compress

def stampLine (dir : String) (d i c f k : Nat) : String :=
  (Json.mkObj [("dir", toJson dir), ("d", toJson d), ("i", toJson i), ("c", toJson c), ("f", toJson f),
    ("k", toJson k)]).compress

/-- The lines of `text` that are not empty. -/
def textLines (text : String) : Array String :=
  (text.splitOn "\n").foldl (fun (ls : Array String) l => if l.isEmpty then ls else ls.push l) #[]

def joinLines (ls : Array String) : String :=
  ls.foldl (fun (s : String) l => s ++ l ++ "\n") ""

/-- The header of a file's lines, where it is rule 9's (`v` 1). -/
def headerOf (ls : Array String) : Option Json :=
  ls[0]?.bind (Json.parse · |>.toOption) |>.filter (natOf · "v" == some 1)

/-- The directory of a recorded name. -/
def dirOf (p : String) : String :=
  ((FilePath.mk p).parent.getD "/").toString

/-! The record's lines as `Json.compress` writes them (`nameLine`, `stampLine`: keys in order, numbers with no sign,
fraction or leading `0`, strings with no escape) are read here without `Json.parse`, and give the values that it
gives; any other line goes to `Json.parse`. -/

/-- The index after the bytes `lit` where `bs` holds them from `i`. -/
def litAt (bs : ByteArray) (i : Nat) (lit : ByteArray) : Option Nat := Id.run do
  if i + lit.size > bs.size then return none
  for k in [0:lit.size] do
    if bs.get! (i + k) != lit.get! k then return none
  return some (i + lit.size)

/-- The natural number that the decimal digits of `bs` from `i` write, and the index after them; none where there is
no digit or a leading `0`. -/
def natAt (bs : ByteArray) (i : Nat) : Option (Nat × Nat) := Id.run do
  let mut j := i
  let mut n := 0
  while j < bs.size do
    let b := bs.get! j
    unless 48 ≤ b && b ≤ 57 do break
    n := n * 10 + (b - 48).toNat
    j := j + 1
  if j == i || (j > i + 1 && bs.get! i == 48) then return none
  return some (n, j)

/-- The string whose content starts at `i` in `bs`, with no escape or control character, and the index after its
closing quote. -/
def strAt (bs : ByteArray) (i : Nat) : Option (String × Nat) := Id.run do
  let mut j := i
  while j < bs.size do
    let b := bs.get! j
    if b == 34 then break
    if b == 92 || b < 32 then return none
    j := j + 1
  if j ≥ bs.size then return none
  return (String.fromUTF8? (bs.extract i j)).map (·, j + 1)

def nameLits : Array ByteArray :=
  #["{\"c\":", ",\"d\":", ",\"f\":", ",\"i\":", ",\"p\":\"", ",\"pd\":", ",\"pi\":", "}"].map String.toUTF8

def stampLits : Array ByteArray :=
  #["{\"c\":", ",\"d\":", ",\"dir\":\"", ",\"f\":", ",\"i\":", ",\"k\":", "}"].map String.toUTF8

/-- A name line's `p`, `d`, `i`, `pd`, `pi`, `c` and `f`, where the bytes of `bs` from `lo` to `hi` are such a line
as `nameLine` writes it. -/
def nameFields? (bs : ByteArray) (lo hi : Nat) : Option (String × Nat × Nat × Nat × Nat × Nat × Nat) := do
  let i ← litAt bs lo nameLits[0]!
  let (c, i) ← natAt bs i
  let i ← litAt bs i nameLits[1]!
  let (d, i) ← natAt bs i
  let i ← litAt bs i nameLits[2]!
  let (f, i) ← natAt bs i
  let i ← litAt bs i nameLits[3]!
  let (ino, i) ← natAt bs i
  let i ← litAt bs i nameLits[4]!
  let (p, i) ← strAt bs i
  let i ← litAt bs i nameLits[5]!
  let (pd, i) ← natAt bs i
  let i ← litAt bs i nameLits[6]!
  let (pi, i) ← natAt bs i
  let i ← litAt bs i nameLits[7]!
  if i != hi then none
  return (p, d, ino, pd, pi, c, f)

/-- A stamp line's `dir`, `d`, `i`, `c`, `f` and `k`, where the bytes of `bs` from `lo` to `hi` are such a line as
`stampLine` writes it. -/
def stampFields? (bs : ByteArray) (lo hi : Nat) : Option (String × Nat × Nat × Nat × Nat × Nat) := do
  let i ← litAt bs lo stampLits[0]!
  let (c, i) ← natAt bs i
  let i ← litAt bs i stampLits[1]!
  let (d, i) ← natAt bs i
  let i ← litAt bs i stampLits[2]!
  let (dir, i) ← strAt bs i
  let i ← litAt bs i stampLits[3]!
  let (f, i) ← natAt bs i
  let i ← litAt bs i stampLits[4]!
  let (ino, i) ← natAt bs i
  let i ← litAt bs i stampLits[5]!
  let (k, i) ← natAt bs i
  let i ← litAt bs i stampLits[6]!
  if i != hi then none
  return (dir, d, ino, c, f, k)

/-- The bounds of the lines of `bs` that are not empty, as `textLines` splits the text. -/
def lineBounds (bs : ByteArray) : Array (Nat × Nat) := Id.run do
  let mut out : Array (Nat × Nat) := #[]
  let mut lo := 0
  for i in [0:bs.size] do
    if bs.get! i == 10 then
      if i > lo then out := out.push (lo, i)
      lo := i + 1
  if bs.size > lo then out := out.push (lo, bs.size)
  return out

/-- A name line's `p`, where it has one as a string, with its `d`, `i`, `pd`, `pi`, `c` and `f`, where it has each as a
natural number: from the bytes of `bs` from `lo` to `hi`, read as `nameFields?` reads them, else by `Json.parse`. -/
def nameOf? (bs : ByteArray) (lo hi : Nat) :
    Option (String × Option (Nat × Nat × Nat × Nat × Nat × Nat)) := Id.run do
  if let some (p, d, i, pd, pi, c, f) := nameFields? bs lo hi then return some (p, some (d, i, pd, pi, c, f))
  let some l := String.fromUTF8? (bs.extract lo hi) | return none
  let some j := (Json.parse l).toOption | return none
  let some p := strOf j "p" | return none
  let (some d, some i, some pd, some pi, some c, some f) :=
    (natOf j "d", natOf j "i", natOf j "pd", natOf j "pi", natOf j "c", natOf j "f") | return some (p, none)
  return some (p, some (d, i, pd, pi, c, f))

/-- A stamp line as read. -/
structure Stamp2856 where
  d : Nat
  i : Nat
  c : Nat
  f : Nat
  k : Nat
  deriving Inhabited

/-- A stamp line's fields, read as `stampFields?` reads them, else by `Json.parse`. -/
def stampOf? (l : String) : Option (String × Nat × Nat × Nat × Nat × Nat) := Id.run do
  let bs := l.toUTF8
  if let some x := stampFields? bs 0 bs.size then return some x
  let some j := (Json.parse l).toOption | return none
  let some dir := strOf j "dir" | return none
  let (some d, some i, some c, some f, some k) :=
    (natOf j "d", natOf j "i", natOf j "c", natOf j "f", natOf j "k") | return none
  return some (dir, d, i, c, f, k)

/-- The stamp lines of the lines of a `.dirs.jsonl` after its header: each directory's latest line (the largest `f`),
and each line by its directory and `f`. -/
def readStamps (ls : Array String) : Std.HashMap String Stamp2856 × Std.HashMap (String × Nat) Stamp2856 := Id.run do
  let mut latest : Std.HashMap String Stamp2856 := {}
  let mut byFlush : Std.HashMap (String × Nat) Stamp2856 := {}
  for l in ls.extract 1 ls.size do
    let some (dir, d, i, c, f, k) := stampOf? l | continue
    let s : Stamp2856 := {d, i, c, f, k}
    byFlush := byFlush.insert (dir, f) s
    if (latest[dir]?).all (·.f ≤ f) then latest := latest.insert dir s
  return (latest, byFlush)

/-- The largest flush number of the lines `ls`. -/
def maxFlush (ls : Array String) : Nat :=
  ls.foldl (fun (m : Nat) l => max m (((Json.parse l).toOption.bind (natOf · "f")).getD 0)) 0

/-- The carry's check (plan v117, rule 9): each directory of the tree's own `.dirs.jsonl` whose latest stamp line the
check found as the directory is (device, inode, status-change time), with that line's `f` and `k`, and the
directories whose latest line the check found changed. -/
public structure LinkCarry where
  held : Std.HashMap String (Nat × Nat) := {}
  changed : Std.HashSet String := {}
  /-- The stamped directories that the check `lstat`ed. -/
  checked : Nat := 0
  /-- The check's time (the line's `carryNs`). -/
  ns : Nat := 0
  deriving Inhabited

-- The tree of the build that runs (its Lake cache directory and root), which `beginLinkBuild` sets
builtin_initialize linkBuild2856 : IO.Ref (Option (FilePath × FilePath)) ← IO.mkRef none
-- Whether this build's check ran
builtin_initialize carryDone2856 : IO.Ref Bool ← IO.mkRef false
-- This build's check, once it ran
builtin_initialize carryState2856 : Std.Mutex (Option LinkCarry) ← Std.Mutex.new none
-- `N2856_KEEPREUSE_LOG`, read at the process's start: where each flush writes its `stamp` lines (contract Amendment 6)
builtin_initialize linkLog2856 : Option FilePath ← do
  return (← IO.getEnv "N2856_KEEPREUSE_LOG").map FilePath.mk
-- `N2856_CANDIDATE_PATHS` (`:`-separated absolute paths), read at the process's start: the candidates whose lines a
-- keep writes (contract Amendment 6)
builtin_initialize candidatePaths2856 : Std.HashSet String ← do
  let some v ← IO.getEnv "N2856_CANDIDATE_PATHS" | return {}
  let mut s : Std.HashSet String := {}
  for p in v.splitOn ":" do
    unless p.isEmpty do s := s.insert (← absolutePath2856 p).toString
  return s

/-- Whether the keep writes any candidate line (`N2856_CANDIDATE_PATHS` names a path): only then does a candidate's
`key` reach a line. -/
public def candidateLinesOn2856 : BaseIO Bool := return !candidatePaths2856.isEmpty

/-- This process's pid as `/proc` names it, as the arm's lines give it (`Lake.selfPid`). -/
def pid2856 : BaseIO Nat := do
  if let .ok path ← (IO.FS.realPath "/proc/self").toBaseIO then
    if let some pid := path.fileName.bind (·.toNat?) then return pid
  return (← IO.Process.getPID).toNat

/-- Appends the JSON lines `ls` to `N2856_KEEPREUSE_LOG`, where it is set. -/
public def logLines2856 (ls : Array Json) : BaseIO Unit := do
  let some file := linkLog2856 | return
  if ls.isEmpty then return
  discard <| (show IO Unit from do
    let h ← IO.FS.Handle.mk file .append
    h.putStr (ls.foldl (fun (s : String) j => s ++ j.compress ++ "\n") "")
    h.flush).toBaseIO

/-- Sets the tree of the build that starts, whose check has not run. -/
public def beginLinkBuild (cacheDir root : FilePath) : BaseIO Unit := do
  carryState2856.atomically (set (none : Option LinkCarry))
  carryDone2856.set false
  linkBuild2856.set (some (cacheDir, root))

def carryCheck (cacheDir root : FilePath) : BaseIO LinkCarry := do
  if linkCarryOff then return {}
  let t0 ← IO.monoNanosNow
  let done (c : LinkCarry) : BaseIO LinkCarry := do return {c with ns := (← IO.monoNanosNow) - t0}
  let .ok (key, _) ← (linkRecordKey root).toBaseIO | done {}
  let .ok text ← (IO.FS.readFile (linkRecordDir cacheDir / s!"{key}.dirs.jsonl")).toBaseIO | done {}
  let ls := textLines text
  if (headerOf ls).isNone then
    return (← done {})
  let (latest, _) := readStamps ls
  let mut held : Std.HashMap String (Nat × Nat) := {}
  let mut changed : Std.HashSet String := {}
  let mut checked := 0
  for (dir, s) in latest do
    checked := checked + 1
    match ← (FilePath.mk dir).symlinkMetadata.toBaseIO with
    | .ok md =>
      if md.device.toNat == s.d && md.inode.toNat == s.i && timeNs2856 md.statusChanged == s.c then
        held := held.insert dir (s.f, s.k)
      else changed := changed.insert dir
    | .error _ => changed := changed.insert dir
  done {held, changed, checked}

/--
Rule 9's check before the first function that a build runs (plan v117, "The carry"): reads the tree's own stamp lines
once and `lstat`s each stamped directory. Later calls in the same build return at once.
-/
public def linkCarryCheck : BaseIO Unit := do
  if ← carryDone2856.get then return
  let tree? ← linkBuild2856.get
  carryState2856.atomically do
    if (← get).isSome then return
    let mut c : LinkCarry := {}
    if let some (cacheDir, root) := tree? then
      c ← carryCheck cacheDir root
    set (some c)
  carryDone2856.set true

/-- What a build's flush did with the carry. -/
public structure LinkFlush where
  /-- The check's time (`carryNs`) and the directories it `lstat`ed. -/
  carryNs : Nat := 0
  checked : Nat := 0
  /-- The directories that the flush stamped, by the carry's outcome (contract Amendment 6, `stamp` lines). -/
  outcomes : Std.HashMap String Nat := {}
  /-- The flush's `stamp` lines, without `pid` (`flushLinkRecord` writes them). -/
  stamps : Array (List (String × Json)) := #[]
  error? : Option String := none
  deriving Inhabited

-- The last flush of this process, for the arm's line
builtin_initialize lastLinkFlush2856 : IO.Ref LinkFlush ← IO.mkRef {}

/-- The last flush of this process, which it leaves empty. -/
public def takeLinkFlush : BaseIO LinkFlush :=
  lastLinkFlush2856.modifyGet fun f => (f, {})

/-- Writes `lines` to the file `file` of the tree at `root`: appended where the file has rule 9's header, else in a
new file with the header (`tmp` names the replacement of a file that has another one). -/
def appendLines (root file tmp : FilePath) (text : String) (lines : Array String) : IO Unit := do
  if lines.isEmpty then return
  let body := joinLines lines
  if (headerOf (textLines text)).isSome then
    let h ← IO.FS.Handle.mk file .append
    h.putStr body
    h.flush
  else if text.isEmpty then
    let h ← IO.FS.Handle.mk file .append
    h.putStr (withHeader root body.utf8ByteSize ++ "\n" ++ body)
    h.flush
  else
    -- A file that this Lake does not read (another `v`, or no header) is replaced
    IO.FS.writeFile tmp (withHeader root body.utf8ByteSize ++ "\n" ++ body)
    IO.FS.rename tmp file

/-- Whether a flush rewrites a file: larger than twice its header's `size`, and than 1 MiB. -/
def tooBig (text : String) : Bool :=
  let size := text.utf8ByteSize
  match headerOf (textLines text) with
  | some h => size > 2 * (natOf h "size").getD 0 && size > 1048576
  | none => false

def flushCore (cacheDir root : FilePath) (names : Array LinkName) (carry : LinkCarry) : IO LinkFlush := do
  let (key, real) ← linkRecordKey root
  let dir := linkRecordDir cacheDir
  IO.FS.createDirAll dir
  let lock ← IO.FS.Handle.mk (dir / s!"{key}.lock") .append
  lock.lock
  try
    let namesFile := dir / s!"{key}.jsonl"
    let dirsFile := dir / s!"{key}.dirs.jsonl"
    let namesText ← if ← namesFile.pathExists then IO.FS.readFile namesFile else pure ""
    let dirsText ← if ← dirsFile.pathExists then IO.FS.readFile dirsFile else pure ""
    let oldNames := textLines namesText
    let oldDirs := if (headerOf (textLines dirsText)).isSome then textLines dirsText else #[]
    let (latest, _) := readStamps oldDirs
    let f := max (maxFlush oldNames) (maxFlush oldDirs) + 1
    let nameLines := names.map (nameLine · f)
    let mut out : LinkFlush := {}
    let mut seen : Std.HashSet FilePath := {}
    let mut stampLines : Array String := #[]
    for n in names do
      if seen.contains n.dir then continue
      seen := seen.insert n.dir
      let .ok d ← n.dir.symlinkMetadata.toBaseIO | continue
      let ds := n.dir.toString
      let mut k := f
      let mut outcome := "notChecked"
      if linkCarryOff then
        outcome := "off"
      else
        match latest[ds]? with
        | none => outcome := "new"
        | some l =>
          if let some (cf, ck) := carry.held[ds]? then
            -- The check found this line, and under the lock it is still the directory's latest
            if l.f == cf then
              k := ck
              outcome := "carried"
            else
              outcome := "movedBeforeFlush"
          else if carry.changed.contains ds then
            outcome := "changedAtCheck"
      stampLines := stampLines.push (stampLine ds d.device.toNat d.inode.toNat (timeNs2856 d.statusChanged) f k)
      out := {out with outcomes := out.outcomes.insert outcome (out.outcomes.getD outcome 0 + 1)}
      let line : List (String × Json) := [("kind", toJson "stamp"), ("tree", toJson real.toString),
        ("dir", toJson ds), ("f", toJson f), ("k", toJson k), ("carry", toJson outcome)]
      out := {out with stamps := out.stamps.push line}
    let nonce ← IO.monoNanosNow
    if tooBig namesText || tooBig dirsText then
      -- The rewrite: the latest stamp line of each directory and the stamp lines of the kept names' flushes; the last
      -- line of each path whose `f` is at least the `k` of its directory's latest stamp line
      let allDirs := (oldDirs.extract 1 oldDirs.size) ++ stampLines
      let (latest', _) := readStamps (#[""] ++ allDirs)
      let allNames := (if (headerOf oldNames).isSome then oldNames.extract 1 oldNames.size else #[]) ++ nameLines
      let mut last : Std.HashMap String (Nat × Nat) := {}
      let mut idx := 0
      for l in allNames do
        if let some j := (Json.parse l).toOption then
          if let (some p, some lf) := (strOf j "p", natOf j "f") then last := last.insert p (idx, lf)
        idx := idx + 1
      let mut keep : Std.HashSet Nat := {}
      let mut named : Std.HashSet (String × Nat) := {}
      for (p, (i, lf)) in last do
        if (latest'[dirOf p]?).any (·.k ≤ lf) then
          keep := keep.insert i
          named := named.insert (dirOf p, lf)
      let mut keptNames : Array String := #[]
      idx := 0
      for l in allNames do
        if keep.contains idx then keptNames := keptNames.push l
        idx := idx + 1
      let mut keptDirs : Array String := #[]
      for l in allDirs do
        let some j := (Json.parse l).toOption | continue
        let (some ds, some lf) := (strOf j "dir", natOf j "f") | continue
        if (latest'[ds]?).any (·.f == lf) || named.contains (ds, lf) then keptDirs := keptDirs.push l
      for (file, ls) in [(dirsFile, keptDirs), (namesFile, keptNames)] do
        let body := joinLines ls
        let tmp := dir / s!"{file.fileName.getD key}.{nonce}.tmp"
        IO.FS.writeFile tmp (withHeader real body.utf8ByteSize ++ "\n" ++ body)
        IO.FS.rename tmp file
    else
      appendLines real dirsFile (dir / s!"{key}.dirs.{nonce}.tmp") dirsText stampLines
      appendLines real namesFile (dir / s!"{key}.names.{nonce}.tmp") namesText nameLines
    return out
  finally
    lock.unlock

/--
Appends the names that this process's hard links made since the last flush to the record of the tree at `root` on the
Lake cache at `cacheDir`, with the stamp of each directory in which it made one, and ends this build's carry; writes a
`stamp` line for each stamp to `N2856_KEEPREUSE_LOG` where it is set. An empty list writes nothing. A flush that fails
leaves the names out (its error is in the result): a link that no record names only marks keys.
-/
public def flushLinkRecord (cacheDir root : FilePath) : BaseIO LinkFlush := do
  let names ← takeLinkNames
  let taken : Option LinkCarry ← carryState2856.atomically (modifyGet fun (s : Option LinkCarry) => (s, none))
  let carry := taken.getD {}
  carryDone2856.set false
  linkBuild2856.set none
  let mut out : LinkFlush := {}
  unless names.isEmpty do
    match ← (flushCore cacheDir root names carry).toBaseIO with
    | .ok o => out := o
    | .error e =>
      out := {out with error? := some s!"could not write the link record of {root} in {linkRecordDir cacheDir}: {e}"}
  out := {out with carryNs := carry.ns, checked := carry.checked}
  unless out.stamps.isEmpty do
    let pid ← pid2856
    logLines2856 (out.stamps.map fun s => Json.mkObj (s.take 1 ++ [("pid", toJson pid)] ++ s.drop 1))
  lastLinkFlush2856.set out
  return out

/-- A checked file whose link count is above Lake's own (`lake`) without the records: a candidate of the keep's read. -/
public structure LinkCandidate where
  /-- The pair (`<facet>\t<module>`) of the unit's key whose checked file it is, for its candidate line. -/
  key : String := ""
  path : FilePath
  dev : UInt64
  ino : UInt64
  links : UInt64
  lake : UInt64
  /-- Its status-change time, in nanoseconds. -/
  ctime : Nat
  deriving Inhabited

/-- What the keep's read of the records found. -/
public structure LinkReading where
  /-- For each candidate, whether its extra links are not all Lake's own, or the file changed after the last link
  that a record gives: it marks its key. -/
  linked : Array Bool := #[]
  /-- The records of other trees read (the line's `recordedTrees`). -/
  trees : Nat := 0
  /-- The name lines that they hold (`recordedLinks`). -/
  lines : Nat := 0
  /-- The names (paths) that still give the candidate's file in a directory of the line's device and inode, but that
  the directory's stamp lines do not count (`staleStampNames`). -/
  stale : Nat := 0
  /-- The `lstat` calls of the read. -/
  lstats : Nat := 0
  /-- The fields of the `candidate` lines (contract Amendment 6) of the candidates in `N2856_CANDIDATE_PATHS`, and of
  the `dir` lines, each without `kind`, `pid` and `build`. -/
  candidateLines : Array (List (String × Json)) := #[]
  dirLines : Array (List (String × Json)) := #[]
  /-- Where the read's time goes, in nanoseconds (the line's `keepDetail.linkRead`): reading and splitting the files,
  parsing the name lines, the stamp lines, and the candidates' names with their `lstat`. -/
  filesNs : Nat := 0
  parseNs : Nat := 0
  stampsNs : Nat := 0
  matchNs : Nat := 0

/-- A name's line of a candidate's file, as the read keeps it. -/
structure NameLine2856 where
  path : String
  pdev : Nat
  pino : Nat
  f : Nat
  /-- The record that holds it. -/
  record : Nat
  deriving Inhabited

/-- The conditions of a name's directory, in the order the reader checks them (contract Amendment 6). -/
def dirConditions : List String :=
  ["dirIdentity", "noOwnStamp", "ownStampIdentity", "noLatestStamp", "latestNotPresent", "chainAfterName",
    "latestBeforeName"]

/--
Rule 9's conditions on one name's line of a candidate (plan v117, "How the keep reads it"), in order: the first that
fails, or none where the name counts. `id` is the candidate's device and inode, `pathMd` the name's `lstat` (device,
inode), `dirMd` its directory's (device, inode, status-change time), `own` the stamp line of the name's own flush for
that directory and `latest` the directory's latest stamp line.
-/
def nameFailed (id : Nat × Nat) (pathMd : Option (Nat × Nat)) (dirMd : Option (Nat × Nat × Nat)) (nl : NameLine2856)
    (own latest : Option Stamp2856) : Option String := do
  let some (pd, pi) := pathMd | some "pathGone"
  if pd != id.1 || pi != id.2 then return "pathIdentity"
  let some (dd, di, dc) := dirMd | some "dirIdentity"
  if nl.pdev != dd || nl.pino != di then return "dirIdentity"
  let some s := own | some "noOwnStamp"
  if s.d != dd || s.i != di then return "ownStampIdentity"
  let some l := latest | some "noLatestStamp"
  if l.d != dd || l.i != di || l.c != dc then return "latestNotPresent"
  if l.k > nl.f then return "chainAfterName"
  if nl.f > l.f then return "latestBeforeName"
  none

def ownJson : Option Stamp2856 → Json
  | some s => Json.mkObj [("f", toJson s.f), ("d", toJson s.d), ("i", toJson s.i), ("c", toJson s.c)]
  | none => Json.null

def latestJson : Option Stamp2856 → Json
  | some l => Json.mkObj [("f", toJson l.f), ("k", toJson l.k), ("d", toJson l.d), ("i", toJson l.i), ("c", toJson l.c)]
  | none => Json.null

/-- Runs `f` on `xs` in `chunks` chunks, each a task of Lake's thread pool, and gives the results in order. -/
def parallelChunks2856 (xs : Array α) (chunks : Nat) (f : Array α → BaseIO β) : BaseIO (Array β) := do
  let n := max 1 ((xs.size + chunks - 1) / max 1 chunks)
  let mut tasks : Array (Task β) := #[]
  let mut i := 0
  while i < xs.size do
    tasks := tasks.push (← BaseIO.asTask (f (xs.extract i (i + n))))
    i := i + n
  tasks.mapM IO.wait

/--
The keep's reader (plan v117, rule 9, "How the keep reads it"), the one place that reads the records: where `cands` is
not empty, reads every record in the cache's `links/`, its own tree's included. For each candidate, each path that a
line with the candidate's device and inode names, other than the file's own and other than a cache entry (a name in
`artifactDir`), is taken once. It counts where its `lstat` gives that device and inode, its directory's gives the
line's device and inode, the stamp line that the name's own flush wrote for that directory gives that device and
inode, and the directory's latest stamp line gives its present device, inode and status-change time, with that line's
`k` at most the name's `f` and its own `f` at least it. A candidate is `linked` where its links are more than Lake's
own plus that count, or where its status-change time is later than the latest `c` that any record gives for its
device and inode. A line that does not parse, and a record of another `v` or that cannot be read, count nothing. The
`lstat` calls run in `workers` tasks.
-/
public def readLinkRecords (cacheDir ownRoot artifactDir : FilePath) (cands : Array LinkCandidate)
    (workers : Nat := 1) : BaseIO LinkReading := do
  if cands.isEmpty then return {}
  let ownKey ← match ← (linkRecordKey ownRoot).toBaseIO with
    | .ok (k, _) => pure (some k)
    | .error _ => pure none
  let artifactPrefix ← match ← (absolutePath2856 artifactDir).toBaseIO with
    | .ok p => pure (p.toString ++ "/")
    | .error _ => pure (artifactDir.toString ++ "/")
  let mut ids : Std.HashSet (Nat × Nat) := {}
  for c in cands do ids := ids.insert (c.dev.toNat, c.ino.toNat)
  let dir := linkRecordDir cacheDir
  let entries ← match ← dir.readDir.toBaseIO with
    | .ok es => pure (es.qsort (·.fileName < ·.fileName))
    | .error _ => pure #[]
  let mut out : LinkReading := {}
  let mut byId : Std.HashMap (Nat × Nat) (Array NameLine2856) := {}
  let mut latestC : Std.HashMap (Nat × Nat) Nat := {}
  -- The stamps of the wanted names' directories: of each name's own flush, and each directory's latest
  let mut ownStamps : Std.HashMap (Nat × String × Nat) Stamp2856 := {}
  let mut latestStamps : Std.HashMap (Nat × String) Stamp2856 := {}
  -- Each record's tree (its header's `root`), by its number
  let mut trees : Array String := #[""]
  let mut filesNs := 0
  let mut parseNs := 0
  let mut stampsNs := 0
  for e in entries do
    unless e.fileName.endsWith ".jsonl" && !e.fileName.endsWith ".dirs.jsonl" do continue
    let t0 ← IO.monoNanosNow
    let .ok text ← (IO.FS.readFile e.path).toBaseIO | continue
    let bs := text.toUTF8
    let bounds := lineBounds bs
    let t1 ← IO.monoNanosNow
    filesNs := filesNs + (t1 - t0)
    let first := match bounds[0]? with
      | some (lo, hi) => (String.fromUTF8? (bs.extract lo hi)).map (#[·]) |>.getD #[]
      | none => #[]
    let some hd := headerOf first | continue
    let record := trees.size
    trees := trees.push ((strOf hd "root").getD "")
    let base := (e.fileName.dropEnd 6).toString
    let other := ownKey != some base
    if other then out := {out with trees := out.trees + 1}
    let mut wanted : Std.HashSet (String × Nat) := {}
    -- The name lines, by chunk: their count, and those of a candidate's device and inode in the file's order, each with
    -- its directory
    let parts ← parallelChunks2856 (bounds.extract 1 bounds.size) workers fun part => do
      let mut n := 0
      let mut found : Array (Nat × Nat × Nat × NameLine2856 × String) := #[]
      for (lo, hi) in part do
        let some (p, nums?) := nameOf? bs lo hi | continue
        n := n + 1
        let some (d, i, pd, pi, c, f) := nums? | continue
        unless ids.contains (d, i) do continue
        found := found.push (d, i, c, {path := p, pdev := pd, pino := pi, f, record}, dirOf p)
      return (n, found)
    for (n, found) in parts do
      if other then out := {out with lines := out.lines + n}
      for (d, i, c, nl, ds) in found do
        latestC := latestC.insert (d, i) (max c (latestC.getD (d, i) 0))
        byId := byId.insert (d, i) ((byId.getD (d, i) #[]).push nl)
        wanted := wanted.insert (ds, nl.f)
    let t2 ← IO.monoNanosNow
    parseNs := parseNs + (t2 - t1)
    if wanted.isEmpty then continue
    let dls ← match ← (IO.FS.readFile (dir / s!"{base}.dirs.jsonl")).toBaseIO with
      | .ok t => pure (textLines t)
      | .error _ => pure #[]
    let t3 ← IO.monoNanosNow
    filesNs := filesNs + (t3 - t2)
    if (headerOf dls).isNone then continue
    let (latest, byFlush) := readStamps dls
    for (ds, f) in wanted do
      if let some s := byFlush[(ds, f)]? then ownStamps := ownStamps.insert (record, ds, f) s
      if let some s := latest[ds]? then latestStamps := latestStamps.insert (record, ds) s
    stampsNs := stampsNs + ((← IO.monoNanosNow) - t3)
  let tMatch ← IO.monoNanosNow
  -- By chunk of candidates: each one's own path, and its names by path (other than its own and a cache entry's), each
  -- path with its directory, in the order of the map of its names; with the chunk's directories
  let byIdNow := byId
  let firsts ← parallelChunks2856 cands workers fun cs => do
    let mut out : Array (String × Array (String × Array NameLine2856 × String)) := #[]
    let mut dirs : Std.HashSet String := {}
    for c in cs do
      let own ← match ← (absolutePath2856 c.path).toBaseIO with
        | .ok p => pure p.toString
        | .error _ => pure c.path.toString
      let mut byPath : Std.HashMap String (Array NameLine2856) := {}
      for nl in byIdNow.getD (c.dev.toNat, c.ino.toNat) #[] do
        if nl.path == own || nl.path.startsWith artifactPrefix then continue
        byPath := byPath.insert nl.path ((byPath.getD nl.path #[]).push nl)
      let mut paths : Array (String × Array NameLine2856 × String) := #[]
      for (p, nls) in byPath do
        let ds := dirOf p
        dirs := dirs.insert ds
        paths := paths.push (p, nls, ds)
      out := out.push (own, paths)
    return (out, dirs)
  -- Each directory of those names, once, with its `lstat`, by chunk
  let mut dirSet : Std.HashSet String := {}
  for (_, dirs) in firsts do
    dirSet := if dirSet.isEmpty then dirs else dirs.fold (·.insert ·) dirSet
  let dirList := dirSet.toArray
  let dirStats ← parallelChunks2856 dirList workers fun ds => ds.mapM fun d => do
    return (d, (← (FilePath.mk d).symlinkMetadata.toBaseIO).toOption.map fun dm =>
      (dm.device.toNat, dm.inode.toNat, timeNs2856 dm.statusChanged))
  let mut dirMds : Std.HashMap String (Option (Nat × Nat × Nat)) := {}
  for ds in dirStats do
    for (d, m) in ds do dirMds := dirMds.insert d m
  let firsts := (firsts.map (·.1)).flatten
  -- The `lstat` calls: one for each candidate's path, one for each directory
  let lstats := firsts.foldl (fun (n : Nat) (_, paths) => n + paths.size) dirList.size
  -- By chunk of candidates: each path's `lstat`, and each record line's conditions (`nameFailed`): the candidate's
  -- counted names and `linked` mark, its names that a directory's stamps did not count, with their record, directory
  -- and reason in the order above, and its candidate line where it is shown
  let dirMdsNow := dirMds
  let evals ← parallelChunks2856 (cands.zip firsts) workers fun cs => cs.mapM fun (c, own, paths) => do
    let id := (c.dev.toNat, c.ino.toNat)
    let shown := candidatePaths2856.contains own
    let mut counted := 0
    let mut fails : Array (Nat × String × String) := #[]
    let mut nameJsons : Array Json := #[]
    for (p, nls, ds) in paths do
      let pathMd := (← (FilePath.mk p).symlinkMetadata.toBaseIO).toOption.map fun md =>
        (md.device.toNat, md.inode.toNat)
      let dirMd := (dirMdsNow[ds]?).getD none
      -- Each record line of the path, with the first condition that fails
      let mut pathCounted := false
      let mut lastFail : Option (Nat × Nat × String) := none
      for nl in nls do
        let ownS := ownStamps[(nl.record, ds, nl.f)]?
        let latestS := latestStamps[(nl.record, ds)]?
        let failed := nameFailed id pathMd dirMd nl ownS latestS
        match failed with
        | none => pathCounted := true
        | some r =>
          if lastFail.all (·.1 ≤ nl.f) then lastFail := some (nl.f, nl.record, r)
        if shown then
          nameJsons := nameJsons.push (Json.mkObj [("p", toJson p), ("tree", toJson trees[nl.record]!),
            ("f", toJson nl.f), ("own", ownJson ownS), ("latest", latestJson latestS),
            ("counted", toJson failed.isNone), ("failed", (failed.map toJson).getD Json.null)])
      if pathCounted then counted := counted + 1
      else if let some (_, recNo, r) := lastFail then
        if dirConditions.contains r then fails := fails.push (recNo, ds, r)
    let line? := if shown then
        some [("path", toJson own), ("key", toJson c.key), ("names", Json.arr nameJsons)]
      else none
    let changed := match latestC[id]? with
      | some lc => c.ctime > lc
      | none => true
    return (c.links.toNat > c.lake.toNat + counted || changed, fails, line?)
  let mut linked : Array Bool := #[]
  let mut stale := 0
  -- The directories whose names did not count, by (record, directory): their count and first reason
  let mut failedDirs : Std.HashMap (Nat × String) (Nat × String) := {}
  let mut candidateLines : Array (List (String × Json)) := #[]
  for (l, fails, line?) in evals.flatten do
    linked := linked.push l
    for (recNo, ds, r) in fails do
      if r != "dirIdentity" then stale := stale + 1
      let (n, r0) := failedDirs.getD (recNo, ds) (0, r)
      failedDirs := failedDirs.insert (recNo, ds) (n + 1, r0)
    if let some line := line? then candidateLines := candidateLines.push line
  let dirLines := failedDirs.fold (init := #[]) fun (a : Array (List (String × Json))) (recNo, ds) (n, r) =>
    a.push [("tree", toJson trees[recNo]!), ("dir", toJson ds), ("names", toJson n), ("reason", toJson r)]
  return {out with linked, stale, lstats, candidateLines, dirLines, filesNs, parseNs, stampsNs,
                   matchNs := (← IO.monoNanosNow) - tMatch}

end Lake
