/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Config.Workspace
public import Lean.Data.PersistentHashMap
import Lake.Build.Infos
import Lake.Build.Facets
import Lake.Config.Module
import Lake.Config.LeanLib
import Lake.Config.LeanExe
import Lake.Config.InstallPath
import Lake.Config.Env
import Lake.Load.Workspace
import Lake.Util.IO
import Std.Sync.Mutex
import Std.Data.HashSet
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Init.Data.String.Search
import Init.Data.Array.QSort
import Init.While

/-! # The resident process's watch of its workspace (S12)

The watch is Linux's inotify, through bindings whose C text the compiler writes into this module's own C file (Lake
links no C file of its own): `inotify_init1`, `inotify_add_watch`, `inotify_rm_watch`, `read` and `close`. Each text
declares its libc function with a block-scope `extern` prototype inside a GNU statement expression, between the
preprocessor lines `%:if defined(__linux__)` and `%:else` (`%:` is the C digraph of `#`, which an extern text reads as
an argument reference); elsewhere it gives `-1`, and the watch is `unavailable`.

After each load the process adds one watch for each directory under the covered roots (`coveredRoots`): each library's
source roots (less subdirectories whose names start with `.`), each package's build and output directories, and the
Lake cache's `outputs/<scope>/` and `artifacts/` directories. The drain (`Watch.drain`) reads the descriptor until it is
empty and places each event by Lake's own path functions over the kept workspace (`placePath`): it names a module's
unit, another unit's key, a path of the Lake cache or a directory whose owners the kept results give, names nothing
with a class, or makes the next build a fallback (`overflow`, `unplaced`, `gap`). It keeps no index of files.
-/

open System Lean

namespace Lake.Resident

/-! ## The bindings -/

/-- `IN_NONBLOCK | IN_CLOEXEC` (`<sys/inotify.h>`). -/
def IN_NONBLOCK_CLOEXEC : UInt32 := 0x800 ||| 0x80000
def IN_MODIFY : UInt32 := 0x2
def IN_ATTRIB : UInt32 := 0x4
def IN_CLOSE_WRITE : UInt32 := 0x8
def IN_MOVED_FROM : UInt32 := 0x40
def IN_MOVED_TO : UInt32 := 0x80
def IN_CREATE : UInt32 := 0x100
def IN_DELETE : UInt32 := 0x200
def IN_DELETE_SELF : UInt32 := 0x400
def IN_MOVE_SELF : UInt32 := 0x800
def IN_Q_OVERFLOW : UInt32 := 0x4000
def IN_IGNORED : UInt32 := 0x8000
def IN_ONLYDIR : UInt32 := 0x1000000
def IN_DONT_FOLLOW : UInt32 := 0x2000000
def IN_EXCL_UNLINK : UInt32 := 0x4000000
def IN_ISDIR : UInt32 := 0x40000000

/-- The mask of each watch (rule 2). -/
def watchMask : UInt32 :=
  IN_MODIFY ||| IN_ATTRIB ||| IN_CLOSE_WRITE ||| IN_CREATE ||| IN_DELETE ||| IN_DELETE_SELF ||| IN_MOVED_FROM |||
    IN_MOVED_TO ||| IN_MOVE_SELF ||| IN_ONLYDIR ||| IN_DONT_FOLLOW ||| IN_EXCL_UNLINK

/-- `errno` values of Linux that the watch tells apart. -/
def ENOENT : UInt32 := 2
def EAGAIN : UInt32 := 11

/-- `inotify_init1(flags)`: the descriptor, or the negated `errno` (two's complement); `-1` off Linux. A `BaseIO`
extern takes no world and gives its value itself. -/
@[extern c inline "({
%:if defined(__linux__)
  extern int inotify_init1(int); extern int *__errno_location(void);
  int r_ = inotify_init1((int)#1);
  (uint32_t)(r_ < 0 ? -*__errno_location() : r_);
%:else
  (uint32_t)-1;
%:endif
})"]
opaque inotifyInit1 (flags : UInt32) : BaseIO UInt32

/-- `inotify_add_watch(fd, path, mask)`: the watch descriptor, or the negated `errno`; `-1` off Linux. -/
@[extern c inline "({
%:if defined(__linux__)
  extern int inotify_add_watch(int, const char *, uint32_t); extern int *__errno_location(void);
  int r_ = inotify_add_watch((int)#1, lean_string_cstr(#2), #3);
  (uint32_t)(r_ < 0 ? -*__errno_location() : r_);
%:else
  (uint32_t)-1;
%:endif
})"]
opaque inotifyAddWatch (fd : UInt32) (path : @& String) (mask : UInt32) : BaseIO UInt32

/-- `inotify_rm_watch(fd, wd)`. -/
@[extern c inline "({
%:if defined(__linux__)
  extern int inotify_rm_watch(int, int);
  inotify_rm_watch((int)#1, (int)#2);
%:endif
  lean_box(0);
})"]
opaque inotifyRmWatch (fd wd : UInt32) : BaseIO Unit

/-- `read(fd, buf, cap)`: `errno` (0 where the read succeeded) and the bytes read. -/
@[extern c inline "({
%:if defined(__linux__)
  extern long read(int, void *, unsigned long); extern int *__errno_location(void);
  lean_object * b_ = lean_alloc_sarray(1, 0, #2);
  long r_ = read((int)#1, lean_sarray_cptr(b_), #2);
  uint32_t e_ = 0;
  if (r_ < 0) { e_ = (uint32_t)*__errno_location(); r_ = 0; }
  lean_to_sarray(b_)->m_size = (size_t)r_;
%:else
  lean_object * b_ = lean_alloc_sarray(1, 0, 0);
  uint32_t e_ = 38;
%:endif
  lean_object * p_ = lean_alloc_ctor(0, 2, 0);
  lean_ctor_set(p_, 0, lean_box_uint32(e_));
  lean_ctor_set(p_, 1, b_);
  p_;
})"]
opaque inotifyRead (fd : UInt32) (cap : USize) : BaseIO (UInt32 × ByteArray)

/-- `close(fd)`. -/
@[extern c inline "({
%:if defined(__linux__)
  extern int close(int);
  close((int)#1);
%:endif
  lean_box(0);
})"]
opaque inotifyClose (fd : UInt32) : BaseIO Unit

/-- A call's result: its value, or the `errno` of its failure. -/
def callResult (r : UInt32) : Except UInt32 UInt32 :=
  if r ≥ 0x80000000 then .error (0 - r) else .ok r

/-! ## Events -/

/-- One inotify event: its watch descriptor, its mask and its name (empty for an event on the watched directory). -/
public structure WatchEvent where
  wd : UInt32
  mask : UInt32
  name : String
  deriving Inhabited

def u32At (bs : ByteArray) (i : Nat) : UInt32 :=
  bs[i]!.toUInt32 ||| (bs[i + 1]!.toUInt32 <<< 8) ||| (bs[i + 2]!.toUInt32 <<< 16) ||| (bs[i + 3]!.toUInt32 <<< 24)

/-- The events of the bytes of the descriptor's reads: each a 16-byte header (`wd`, `mask`, `cookie`, `len`), then
its name padded with zero bytes to `len`. -/
public partial def decodeEvents (bs : ByteArray) (i : Nat := 0) (acc : Array WatchEvent := #[]) :
    Array WatchEvent :=
  if i + 16 > bs.size then acc else
  let len := (u32At bs (i + 12)).toNat
  let raw := bs.extract (i + 16) (i + 16 + len)
  let upTo := Id.run do
    let mut j := 0
    while j < raw.size && raw[j]! != 0 do j := j + 1
    return j
  let name := (String.fromUTF8? (raw.extract 0 upTo)).getD ""
  decodeEvents bs (i + 16 + len) (acc.push {wd := u32At bs i, mask := u32At bs (i + 4), name})

@[inline] def has (mask bit : UInt32) : Bool := mask &&& bit != 0

/-! ## Paths -/

/-- `p`, absolute, with each `.` and empty component left out and each `..` taken against the component before it. -/
public def lexNorm (p : FilePath) : FilePath := Id.run do
  let mut out : Array String := #[]
  for c in p.components do
    if c == "" || c == "." then continue
    if c == ".." then out := out.pop else out := out.push c
  return FilePath.mk ("/" ++ "/".intercalate out.toList)

/-- The components of `p` below the directory `dir` (both as `lexNorm` gives them), where `p` lies strictly under it. -/
def relUnder? (dir p : String) : Option (List String) :=
  let pre := if dir.endsWith "/" then dir else dir ++ "/"
  if p.startsWith pre then
    some ((p.drop pre.length).toString.splitOn "/" |>.filter (!·.isEmpty))
  else none

@[inline] def nameOfComponents (cs : List String) : Name :=
  cs.foldl (fun n c => Name.str n c) .anonymous

/-! ## Placing an event (rule 4) -/

/-- What rule 4 makes of one event. -/
public inductive Placed where
  /-- The units that it names (a module's unit by the module's key, another unit by its key), and the paths of the
  Lake cache and the directories whose owners the kept results give. -/
  | names (keys : Array BuildKey) (cache : Array FilePath) (dirs : Array FilePath)
  /-- It names nothing: a class of rule 4, with why. -/
  | nothing (cls why : String)
  /-- The next build checks every module (`overflow`, `unplaced` or `gap`). -/
  | fallback (reason : String)
  deriving Inhabited

/-- What the placement reads beside the workspace: whether a module's source is one that a module of the kept results
has, and the module whose shared library (`dynlibFile`) a path is. -/
public structure PlaceCtx where
  ws : Workspace
  known : Module → BaseIO Bool
  dynlibOwner : FilePath → Option Module

/-- The files that a module's file functions give (`Config/Module.lean:99-218`), but its source. -/
public def moduleFiles (mod : Module) : Array FilePath :=
  #[mod.oleanFile, mod.oleanServerFile, mod.oleanPrivateFile, mod.ileanFile, mod.irSigFile, mod.irFile,
    mod.traceFile, mod.irTraceFile, mod.usageFile, mod.resolvedFile, mod.usekeyFile, mod.usepackFile, mod.cFile,
    mod.coExportFile, mod.coNoExportFile, mod.bcFile, mod.bcoFile, mod.ltarFile, mod.setupFile, mod.irSetupFile,
    mod.dynlibFile]

/-- The extensions of a module's files under `leanLibDir` and `irDir`, the longest first. -/
def moduleExts : Array String :=
  #[".c.o.noexport", ".c.o.export", ".olean.private", ".olean.server", ".irsetup.json", ".setup.json", ".ir.trace",
    ".ir.sig", ".bc.o", ".usepack", ".resolved", ".usekey", ".olean", ".ilean", ".usage", ".trace", ".ltar", ".ir",
    ".bc", ".c"]

/-- A module's link keys (`linkInfoExport`, `linkInfoNoExport`, `dynlib`). -/
public def linkKeys (mod : Module) : Array BuildKey :=
  #[.facet mod.key Module.linkInfoExportFacet, .facet mod.key Module.linkInfoNoExportFacet,
    .facet mod.key Module.dynlibFacet]

/-- The module of the package `pkg` whose file `base` (a path under its `leanLibDir` or `irDir`, without `.hash` or a
native `.trace`) is, by the module's own file functions. -/
def outputModule? (pkg : Package) (base : String) : Option Module := Id.run do
  for dir in [pkg.leanLibDir, pkg.irDir] do
    let some rel := relUnder? (lexNorm dir).toString base | continue
    let relPath := "/".intercalate rel
    for ext in moduleExts do
      unless relPath.endsWith ext do continue
      let stem := (relPath.dropEnd ext.length).toString
      let some mod := pkg.findModule? (nameOfComponents (stem.splitOn "/")) | continue
      if (moduleFiles mod).any fun f => (lexNorm f).toString == base then return some mod
  return none

/-- Whether the library `lib` covers the modules under the name prefix `pre` (a directory under its source root): one
of its roots or glob bases lies under it, or it lies under a glob base. -/
def libCovers (lib : LeanLib) (pre : Name) : Bool :=
  lib.config.roots.any (pre.isPrefixOf ·) ||
    lib.config.globs.any fun
      | .one n => pre.isPrefixOf n
      | .submodules n | .andSubmodules n => pre.isPrefixOf n || n.isPrefixOf pre

/-- The files that the load reads, by path: each package's configuration file and manifest and its `lean-toolchain`,
and the workspace's package overrides (the compiled configurations are under `.lake/config`). -/
def isLoadFile (ws : Workspace) (p : String) : Bool :=
  ws.packages.any (fun pkg =>
    (lexNorm pkg.configFile).toString == p || (lexNorm pkg.manifestFile).toString == p ||
      (lexNorm (pkg.dir / "lean-toolchain")).toString == p ||
      (lexNorm (pkg.dir / "lakefile.lean")).toString == p || (lexNorm (pkg.dir / "lakefile.toml")).toString == p) ||
    (lexNorm ws.packageOverridesFile).toString == p ||
    (relUnder? (lexNorm (ws.root.lakeDir / "config")).toString p).isSome

/-- The class of rule 4 of a path that names nothing, by its name alone, if it has one. -/
def nameClass? (name : String) : Option (String × String) :=
  if name == "build.lock" then some ("lock", "Lake's build lock, which no key's function reads")
  else if name.endsWith ".stamps" || name.endsWith ".stamps.lock" || name.endsWith ".stamps.tmp" then
    some ("stamps", "a stamp file of Lake's checks (StampStore.lean), which no kept key's function reads")
  else if name.startsWith "usage-digests" || name == "module-times.tsv" then
    some ("record", "a record of Lake's builds, which no kept key's function reads")
  else none

def otherPath : Placed :=
  .nothing "other" "no kept key's function reads it: a note, or an input of a function of the lakefile, never kept"

/-- Rule 4: what an event with mask `mask` on the path `p` (as `lexNorm` gives it) names, over the workspace of `ctx`.
A directory event (`IN_ISDIR`) names the `modules` key of each library that covers it and the directory, whose
modules the kept results give; the watch adds its watches itself. -/
public def placePath (ctx : PlaceCtx) (p : FilePath) (mask : UInt32) : BaseIO Placed := do
  let ws := ctx.ws
  let ps := p.toString
  let name := p.fileName.getD ""
  let isDir := has mask IN_ISDIR
  let removal := has mask IN_DELETE || has mask IN_MOVED_FROM
  if isLoadFile ws ps then
    return .nothing "load" "a file that the load reads: the check of the load's inputs at the next build decides"
  if let some (cls, why) := nameClass? name then return .nothing cls why
  let mut keys : Array BuildKey := #[]
  let mut dirs : Array FilePath := #[]
  let mut claimed := false
  -- The build and output directories (rule 2), before the source roots, which leave out `.lake`
  for pkg in ws.packages do
    let buildDir := (lexNorm pkg.buildDir).toString
    let outDirs := #[pkg.leanLibDir, pkg.irDir, pkg.binDir, pkg.staticLibDir, pkg.sharedLibDir].map
      (lexNorm · |>.toString)
    unless (relUnder? buildDir ps).isSome || outDirs.any (relUnder? · ps |>.isSome) do continue
    claimed := true
    if (relUnder? (lexNorm pkg.bootstrapIncludeDir).toString ps).isSome || ps == (lexNorm pkg.bootstrapIncludeDir).toString then
      return .nothing "bootstrap" "a bootstrap package's header, whose trace the reuse decision compares at each build"
    if isDir then
      -- Each module whose outputs lie under it (`dirs`), and the `modules` key of each library of the package
      dirs := dirs.push p
      for lib in pkg.leanLibs do keys := keys.push (.facet lib.key LeanLib.modulesFacet)
      continue
    let base := if ps.endsWith ".hash" then (ps.dropEnd 5).toString else ps
    let base := if base.endsWith ".trace" && !base.endsWith ".ir.trace" &&
        !((outputModule? pkg base).isSome) then (base.dropEnd 6).toString else base
    for lib in pkg.leanLibs do
      if base == (lexNorm lib.staticLibFile).toString then keys := keys.push (.facet lib.key LeanLib.staticFacet)
      if base == (lexNorm lib.staticExportLibFile).toString then
        keys := keys.push (.facet lib.key LeanLib.staticExportFacet)
      if base == (lexNorm lib.sharedLibFile).toString then keys := keys.push (.facet lib.key LeanLib.sharedFacet)
    for exe in pkg.leanExes do
      if base == (lexNorm exe.file).toString then keys := keys.push (.facet exe.key LeanExe.exeFacet)
    let mod? := (outputModule? pkg base).orElse fun _ =>
      (ctx.dynlibOwner (FilePath.mk base)).filter (·.pkg.keyName == pkg.keyName)
    if let some mod := mod? then
      keys := keys.push mod.key ++ linkKeys mod
  if claimed then
    if keys.isEmpty && dirs.isEmpty then return otherPath
    return .names keys #[] dirs
  -- The Lake cache: its mappings and entries name the units whose kept results hold them
  let cache := ws.lakeCache
  if (relUnder? (lexNorm cache.outputsDir).toString ps).isSome || (relUnder? (lexNorm cache.artifactDir).toString ps).isSome then
    if isDir then return .nothing "other" "a directory of the Lake cache"
    return .names #[] #[p] #[]
  if (relUnder? (lexNorm cache.dir).toString ps).isSome then
    return .nothing "other" "a file of the Lake cache that no kept key's function reads"
  -- The source roots, less the paths with a component that starts with `.`
  let mut hidden := false
  for pkg in ws.packages do
    for lib in pkg.leanLibs do
      let some rel := relUnder? (lexNorm lib.srcDir).toString ps | continue
      if rel.any (·.startsWith ".") then
        hidden := true
        continue
      if isDir then
        if libCovers lib (nameOfComponents rel) then
          keys := keys.push (.facet lib.key LeanLib.modulesFacet)
          dirs := dirs.push p
        continue
      unless name.endsWith ".lean" do continue
      let some last := rel.getLast? | continue
      let modName := nameOfComponents (rel.dropLast ++ [(last.dropEnd 5).toString])
      unless lib.isBuildableModule modName do continue
      let mod : Module := {lib, name := modName}
      unless (lexNorm mod.leanFile).toString == ps do continue
      keys := keys.push mod.key
      if removal || !(← ctx.known mod) then
        keys := keys.push (.facet lib.key LeanLib.modulesFacet)
  if !keys.isEmpty || !dirs.isEmpty then return .names keys #[] dirs
  if hidden then
    return .nothing "hidden" "a path with a component that starts with `.`, which holds no module (an editor's file)"
  return otherPath

/-! ## What the watch covers (rule 2) -/

/-- A covered root of rule 2: a directory whose watch's end is a `gap`. -/
public structure Root where
  path : FilePath
  /-- A library's source root: its subdirectories whose names start with `.` are left out. -/
  source : Bool
  /-- The descriptor of its live watch. -/
  wd? : Option UInt32 := none
  /-- It existed with no live watch at a keep, or its watch ended: the next build's start is a `gap`. -/
  lost : Bool := false
  /-- Its real path at the last build's start (`none`: it did not exist). -/
  real? : Option FilePath := none
  deriving Inhabited

/-- The covered roots of `ws`, each once: each library's source root, each package's build directory and output
directories (`leanLibDir`, `irDir`, `binDir`, and `staticLibDir` and `sharedLibDir` from `nativeLibDir`), and the Lake
cache's `outputs/<scope>/` of each package's scope and its `artifacts/`. -/
public def coveredRoots (ws : Workspace) : Array Root := Id.run do
  let mut cands : Array (FilePath × Bool) := #[]
  for pkg in ws.packages do
    for lib in pkg.leanLibs do
      cands := cands.push (lib.srcDir, true)
  for pkg in ws.packages do
    for d in #[pkg.buildDir, pkg.leanLibDir, pkg.irDir, pkg.binDir, pkg.staticLibDir, pkg.sharedLibDir] do
      cands := cands.push (d, false)
  let cache := ws.lakeCache
  for pkg in ws.packages do
    cands := cands.push (cache.outputsDir / pkg.cacheScope, false)
  cands := cands.push (cache.artifactDir, false)
  let mut out : Array Root := #[]
  let mut seen : Std.HashSet String := {}
  for (p, source) in cands do
    let p := lexNorm p
    unless seen.contains p.toString do
      seen := seen.insert p.toString
      out := out.push {path := p, source}
  return out

/-! ## The watch's state -/

/-- What the watch has named since the last build's start, and its fallback. -/
public structure Named where
  /-- Each named path, with whether the source read of the reuse decision named it (`by: stat`). -/
  paths : PersistentHashMap String Bool := {}
  count : Nat := 0
  /-- The paths in the order they were named, at most 1,000. -/
  order : Array String := #[]
  keys : PersistentHashMap BuildKey Unit := {}
  cache : Array FilePath := #[]
  dirs : Array FilePath := #[]
  fallback? : Option String := none
  deriving Inhabited

/-- The watch of the kept workspace. -/
public structure WatchState where
  fd : UInt32
  ws? : Option Workspace := none
  roots : Array Root := #[]
  /-- Each live watch's directory, and whether it lies under a source root. -/
  wds : PersistentHashMap UInt32 (FilePath × Bool) := {}
  dirWds : PersistentHashMap String UInt32 := {}
  /-- The symbolic links that the walk met under the covered roots. -/
  links : PersistentHashMap String Unit := {}
  named : Named := {}
  maxNamed : Nat
  /-- The setup's time, in milliseconds (`watchSetupMs`). -/
  setupMs : Nat := 0
  deriving Inhabited

/-- The watch: its descriptor and state, under a lock, since the timer, a build's start, its hook and its end each
drain it. -/
public structure Watch where
  state : Std.Mutex WatchState

/-- A new watch, where Linux's inotify is available. -/
public def Watch.new (maxNamed : Nat) : BaseIO (Option Watch) := do
  let .ok fd := callResult (← inotifyInit1 IN_NONBLOCK_CLOEXEC) | return none
  return some {state := ← Std.Mutex.new {fd, maxNamed}}

/-- The fallback reason `r`, unless the state already holds one. -/
def Named.fall (n : Named) (r : String) : Named :=
  if n.fallback?.isSome then n else {n with fallback? := some r}

/-- Names the path `p` (`byStat`: by the source read), with the units and paths that its placement gives. -/
def Named.add (n : Named) (maxNamed : Nat) (p : String) (byStat : Bool) (keys : Array BuildKey)
    (cache dirs : Array FilePath) : Named := Id.run do
  let mut n := n
  unless n.paths.contains p do
    if n.count ≥ maxNamed then return n.fall "overflow"
    n := {n with paths := n.paths.insert p byStat, count := n.count + 1,
                 order := if n.order.size < 1000 then n.order.push p else n.order}
  return {n with keys := keys.foldl (fun m k => m.insert k ()) n.keys, cache := n.cache ++ cache,
                 dirs := n.dirs ++ dirs}

/-- What one drain placed: the units and paths of its events, and whether it found a fallback. -/
public structure Drained where
  keys : Array BuildKey := #[]
  cache : Array FilePath := #[]
  dirs : Array FilePath := #[]
  fallback : Bool := false
  deriving Inhabited

/-- Adds the watches of `dir` and of each directory under it (none whose name starts with `.` under a source root),
recording each symbolic link it meets, and gives the files and directories it listed, which a caller that adds a new
directory takes as created; `false` where an addition failed in a way that loses events (`gap`). A directory that is
gone (`ENOENT`) adds nothing. -/
partial def addTree (s : WatchState) (dir : FilePath) (source : Bool) :
    BaseIO (WatchState × Array (FilePath × Bool) × Bool) := do
  match callResult (← inotifyAddWatch s.fd dir.toString watchMask) with
  | .error e => return (s, #[], e == ENOENT)
  | .ok wd =>
    let mut s := {s with wds := s.wds.insert wd (dir, source), dirWds := s.dirWds.insert dir.toString wd}
    let .ok entries ← dir.readDir.toBaseIO | return (s, #[], true)
    let mut listed : Array (FilePath × Bool) := #[]
    let mut ok := true
    for e in entries.qsort (·.fileName < ·.fileName) do
      let p := lexNorm e.path
      let .ok md ← p.symlinkMetadata.toBaseIO | continue
      match md.type with
      | .symlink =>
        s := {s with links := s.links.insert p.toString ()}
        listed := listed.push (p, false)
      | .dir =>
        listed := listed.push (p, true)
        if source && e.fileName.startsWith "." then continue
        let (s', more, ok') ← addTree s p source
        s := s'
        listed := listed ++ more
        ok := ok && ok'
      | _ => listed := listed.push (p, false)
    return (s, listed, ok)

/-- Removes every watch and adds those of the covered roots of `ws` (rule 2), after the first load and after every new
load; the named paths and the fallback start again. -/
public def Watch.setup (w : Watch) (ws : Workspace) : BaseIO Unit := do
  let t0 ← IO.monoMsNow
  w.state.atomically do
    let s ← get
    for (wd, _) in s.wds.toList do inotifyRmWatch s.fd wd
    let mut s : WatchState := {fd := s.fd, ws? := some ws, maxNamed := s.maxNamed}
    let mut roots := coveredRoots ws
    let mut gap := false
    for i in [0:roots.size] do
      let r := roots[i]!
      if let some wd := s.dirWds.find? r.path.toString then
        roots := roots.set! i {r with wd? := some wd}
        continue
      let (s', _, ok) ← addTree s r.path r.source
      s := s'
      unless ok do gap := true
      roots := roots.set! i {r with wd? := s.dirWds.find? r.path.toString}
    let named : Named := if gap then ({} : Named).fall "gap" else {}
    set {s with roots, named, setupMs := (← IO.monoMsNow) - t0}

/-- Whether the drain is held (`LAKE_RESIDENT_WATCH_DRAIN_HOLD` names a file that exists). -/
def drainHeld : BaseIO Bool := do
  let some f ← IO.getEnv "LAKE_RESIDENT_WATCH_DRAIN_HOLD" | return false
  if f.isEmpty then return false
  (FilePath.mk f).pathExists

/-- The root of the watch `wd`, if it is one. -/
def WatchState.rootOf? (s : WatchState) (wd : UInt32) : Option Nat :=
  s.roots.findIdx? (·.wd? == some wd)

/--
Places one event of the watch state `s` (rule 4): updates the watches (an ended watch, a new directory's watches with
the entries it lists as created) and gives what it names, or its fallback.
-/
def WatchState.onEvent (s : WatchState) (ctx : PlaceCtx) (e : WatchEvent) :
    BaseIO (WatchState × Array (String × Placed)) := do
  if has e.mask IN_Q_OVERFLOW then return (s, #[("", .fallback "overflow")])
  if has e.mask IN_IGNORED || has e.mask IN_DELETE_SELF || has e.mask IN_MOVE_SELF then
    let mut s := s
    let mut out : Array (String × Placed) := #[]
    if let some i := s.rootOf? e.wd then
      s := {s with roots := s.roots.modify i fun r => {r with wd? := none, lost := true}}
      out := out.push ("", .fallback "gap")
    if has e.mask IN_IGNORED then
      if let some (dir, _) := s.wds.find? e.wd then
        s := {s with wds := s.wds.erase e.wd, dirWds := s.dirWds.erase dir.toString}
    return (s, out)
  let some (dir, source) := s.wds.find? e.wd | return (s, #[("", .fallback "unplaced")])
  if e.name.isEmpty then return (s, #[("", .fallback "unplaced")])
  let p := lexNorm (dir / e.name)
  let ps := p.toString
  -- An event on a symbolic link under a covered root
  if s.links.contains ps then
    let s := if has e.mask IN_DELETE || has e.mask IN_MOVED_FROM then {s with links := s.links.erase ps} else s
    return (s, #[(ps, .fallback "unplaced")])
  if has e.mask IN_CREATE || has e.mask IN_MOVED_TO then
    if let .ok md ← p.symlinkMetadata.toBaseIO then
      if md.type == .symlink then
        return ({s with links := s.links.insert ps ()}, #[(ps, .fallback "unplaced")])
  let placed ← placePath ctx p e.mask
  if has e.mask IN_ISDIR && (has e.mask IN_CREATE || has e.mask IN_MOVED_TO) then
    -- A new directory: its watches first, then each entry it lists, taken as created
    if source && e.name.startsWith "." then return (s, #[(ps, placed)])
    let (s, listed, ok) ← addTree s p source
    let mut out : Array (String × Placed) := #[(ps, placed)]
    unless ok do out := out.push (ps, .fallback "gap")
    for (q, isDir) in listed do
      let mask := IN_CREATE ||| (if isDir then IN_ISDIR else 0)
      out := out.push (q.toString, ← placePath ctx q mask)
    return (s, out)
  return (s, #[(ps, placed)])

/-- Reads the watch's descriptor until it is empty (unless the drain is held) and places each event over the kept
workspace (`placePath`); gives what this drain placed, which `Named` also collects for the next build. -/
public def Watch.drain (w : Watch) (mkCtx : Workspace → PlaceCtx) : BaseIO Drained := do
  if ← drainHeld then return {}
  w.state.atomically do
    let s ← get
    let some ws := s.ws? | return {}
    let ctx := mkCtx ws
    let mut s := s
    let mut out : Drained := {}
    repeat
      let (err, bytes) ← inotifyRead s.fd 65536
      if err != 0 then
        unless err == EAGAIN do
          s := {s with named := s.named.fall "gap"}
          out := {out with fallback := true}
        break
      if bytes.isEmpty then break
      for e in decodeEvents bytes do
        let (s', placed) ← s.onEvent ctx e
        s := s'
        for (p, pl) in placed do
          match pl with
          | .names keys cache dirs =>
            s := {s with named := s.named.add s.maxNamed p false keys cache dirs}
            out := {out with keys := out.keys ++ keys, cache := out.cache ++ cache, dirs := out.dirs ++ dirs}
          | .nothing .. => pure ()
          | .fallback r =>
            s := {s with named := s.named.fall r}
            out := {out with fallback := true}
    if s.named.fallback?.isSome then out := {out with fallback := true}
    set s
    return out

/-- Takes what the watch named since the last build's start, which starts again. -/
public def Watch.takeNamed (w : Watch) : BaseIO Named :=
  w.state.atomically (modifyGet fun s => (s.named, {s with named := {}}))

/-- Names the source `p` read by the reuse decision (`by: stat`). -/
public def Watch.nameByStat (w : Watch) (named : Named) (p : String) : BaseIO Named := do
  let maxNamed ← w.state.atomically (return (← get).maxNamed)
  return named.add maxNamed p true #[] #[] #[]

/--
The watch's start of a build (rule 6, first bullet): adds the watches of each covered root that has no live watch
where it exists now, each with its walk, and reads the real path of each root. A root that exists now and had no live
watch since the last build's start, or whose watch ended, is a `gap`; a root whose real path differs from the last
build's (both existing) is a `reload`, after which the watches are those of the new paths.
-/
public def Watch.startBuild (w : Watch) : BaseIO (Option String) := do
  let ws? ← w.state.atomically (return (← get).ws?)
  let reload ← w.state.atomically do
    let mut s ← get
    let mut reason? : Option String := none
    for i in [0:s.roots.size] do
      let r := s.roots[i]!
      let real? := (← (IO.FS.realPath r.path).toBaseIO).toOption
      let exists_ ← r.path.isDir
      let mut r := r
      if r.lost && exists_ then reason? := reason?.orElse fun _ => some "gap"
      if r.wd?.isNone && exists_ then
        reason? := reason?.orElse fun _ => some "gap"
        let (s', _, _) ← addTree s r.path r.source
        s := s'
        r := {r with wd? := s.dirWds.find? r.path.toString}
      if let (some a, some b) := (r.real?, real?) then
        if a != b then reason? := some "reload"
      r := {r with real? := real?, lost := false}
      s := {s with roots := s.roots.set! i r}
    set s
    return reason?
  if reload == some "reload" then
    if let some ws := ws? then
      -- The watches move to the roots' new real paths
      let named ← w.state.atomically (return (← get).named)
      w.setup ws
      let roots ← w.state.atomically (return (← get).roots)
      let mut reals : Array (Option FilePath) := #[]
      for r in roots do reals := reals.push (← (IO.FS.realPath r.path).toBaseIO).toOption
      w.state.atomically (modify fun s => {s with named, roots := (s.roots.zip reals).map fun (r, real?) =>
        {r with real?}})
  return reload

/-- The watch's end of a build's keep: a root that exists with no live watch is a `gap` at the next build's start. -/
public def Watch.endBuild (w : Watch) : BaseIO Unit := do
  w.state.atomically do
    let mut s ← get
    for i in [0:s.roots.size] do
      let r := s.roots[i]!
      if r.wd?.isNone && (← r.path.isDir) then s := {s with roots := s.roots.set! i {r with lost := true}}
    set s

/-- Whether a covered root lies above `p`, or is `p`. -/
public def Watch.covers (w : Watch) (p : FilePath) : BaseIO Bool := do
  let roots ← w.state.atomically (return (← get).roots)
  let ps := (lexNorm p).toString
  return roots.any fun r => r.path.toString == ps || (relUnder? r.path.toString ps).isSome

/-- The symbolic links that the walk met under the covered roots. -/
public def Watch.links (w : Watch) : BaseIO (Array String) :=
  w.state.atomically do return (← get).links.toList.map (·.1) |>.toArray

/-- Whether each root has a live watch (the setup gave each one that exists a watch). -/
public def Watch.setupMs (w : Watch) : BaseIO Nat :=
  w.state.atomically do return (← get).setupMs

/-! ## The placement's library entry point and texts -/

/-- The text of a placement for `lake resident status --place`: `<path>\t<kind>\t<value>[\t<reason>]`. -/
public def placeLine (p : String) (pl : Placed) (cacheOwner : FilePath → Option BuildKey := fun _ => none) : String :=
  match pl with
  | .names keys cache _ =>
    let mods := keys.filterMap fun | .packageModule _ m => some m | _ => none
    if let some m := mods[0]? then s!"{p}\tmodule\t{m}"
    else
      let keys := keys ++ cache.filterMap cacheOwner
      if keys.isEmpty then s!"{p}\tnone\tother\tits owner is in no kept result"
      else s!"{p}\tkey\t{" ".intercalate (keys.map (·.toString)).toList}"
  | .nothing cls why => s!"{p}\tnone\t{cls}\t{why}"
  | .fallback r => s!"{p}\tunplaced\t{r}"

/-- The text of a placement for `placeEvents`: `names <unit> ...`, `nothing <class>` or `fallback <reason>`. -/
def decisionText (pl : Placed) : String :=
  match pl with
  | .names keys cache dirs =>
    let units := keys.map fun
      | .packageModule _ m => s!"module:{m}"
      | k => s!"key:{k}"
    " ".intercalate ("names" :: units.toList ++ cache.toList.map (s!"cache:{·}") ++ dirs.toList.map (s!"dir:{·}"))
  | .nothing cls _ => s!"nothing {cls}"
  | .fallback r => s!"fallback {r}"

/--
The library entry point to the watch's event decoder and placement function: the workspace at `root`, loaded as
`lake` loads it, the watch descriptors' directories `watches`, the bytes `bytes` of the descriptor's reads, and the
failed watch additions `failed` (directory and `errno`). One decision for each event, then for each failed addition. A
source is a module's where its file exists (the process asks its kept results instead).
-/
public def placeEvents (root : String) (watches : Array (Int × String)) (bytes : ByteArray)
    (failed : Array (String × Nat)) : IO (Array String) := do
  let (elan?, lean?, lake?) ← findInstall?
  let some lean := lean? | throw <| IO.userError "placeEvents: no Lean installation"
  let some lake := lake? | throw <| IO.userError "placeEvents: no Lake installation"
  let env ← match ← (Env.compute lake lean elan?).toBaseIO with
    | .ok env => pure env
    | .error e => throw <| IO.userError s!"placeEvents: {e}"
  let some wsDir ← resolvePath? root | throw <| IO.userError s!"placeEvents: no directory {root}"
  let some ws ← (loadWorkspace {lakeEnv := env, wsDir}).run?' | throw <| IO.userError s!"placeEvents: no workspace"
  let ctx : PlaceCtx := {ws, known := fun m => m.leanFile.pathExists, dynlibOwner := fun _ => none}
  let toWd (i : Int) : UInt32 := if i < 0 then (0 - (-i).toNat.toUInt32) else i.toNat.toUInt32
  let mut s : WatchState := {fd := 0, ws? := some ws, maxNamed := 100000}
  for (wd, dir) in watches do
    s := {s with wds := s.wds.insert (toWd wd) (lexNorm dir, false), dirWds := s.dirWds.insert (lexNorm dir).toString (toWd wd)}
  let mut out : Array String := #[]
  for e in decodeEvents bytes do
    let mut pl? : Option Placed := none
    if has e.mask IN_Q_OVERFLOW then pl? := some (.fallback "overflow")
    else if has e.mask IN_IGNORED || has e.mask IN_DELETE_SELF || has e.mask IN_MOVE_SELF then
      pl? := some (.nothing "other" "the end of a watch of a directory that is no covered root")
    else
      match s.wds.find? e.wd with
      | none => pl? := some (.fallback "unplaced")
      | some (dir, _) =>
        if e.name.isEmpty then pl? := some (.fallback "unplaced")
        else pl? := some (← placePath ctx (lexNorm (dir / e.name)) e.mask)
    out := out.push (decisionText (pl?.getD otherPath))
  for _ in failed do
    out := out.push (decisionText (.fallback "gap"))
  return out

end Lake.Resident
