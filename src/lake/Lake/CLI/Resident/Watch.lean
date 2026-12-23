/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Config.Workspace
public import Lean.Data.PersistentHashMap
public import Lean.Data.PersistentHashSet
import Lake.Build.Infos
import Lake.Build.Facets
import Lake.Config.Module
import Lake.Config.LeanLib
import Lake.Config.LeanExe
import Lake.Config.InstallPath
import Lake.Config.Env
import Lake.Load.Workspace
import Lake.Util.IO
import Lake.CLI.Resident.Dir
import Lean.Compiler.NameMangling
import Std.Sync.Mutex
import Std.Data.HashSet
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Init.Data.String.Search
import Init.Data.Array.QSort
import Init.While

/-! # The resident process's watch of its workspace

The watch is Linux's inotify, through bindings whose C text the compiler writes into this module's own C file (Lake
links no C file of its own): `inotify_init1`, `inotify_add_watch`, `inotify_rm_watch`, `read` and `close`, and the
walk's listing `readDirTyped` (`getdents64`), which gives each entry's type, so that the walk calls `lstat` only on an
entry whose type it does not give. Each text declares its libc function with a block-scope `extern` prototype inside a
GNU statement expression, between the preprocessor lines `%:if defined(__linux__)` and `%:else` (`%:` is the C digraph
of `#`, which an extern text reads as an argument reference); elsewhere it gives `-1`, and the watch is `unavailable`.

After a build's exit frame and keep, the walk fills its own table of the covered roots (`coveredRoots`): each library's
source roots (less hidden subdirectories outside recursive globs), each package's build and output directories, and
the Lake cache's `outputs/<scope>/` and `artifacts/` directories. It reads its descriptor between directories, parks
for a build, and publishes its table and named paths together. Until then the timer and status read its phase without
waiting for the walk. After publication the drain (`Watch.drain`) places events by Lake's path functions over the kept
workspace (`placePath`), naming units or making the next build a fallback. It keeps no index of files.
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

/-- The mask of each watch: changes, creations, removals and renames of its directory's entries and of the directory
itself, following no symbolic link (`IN_DONT_FOLLOW`) and reporting no entry already unlinked (`IN_EXCL_UNLINK`). -/
def watchMask : UInt32 :=
  IN_MODIFY ||| IN_ATTRIB ||| IN_CLOSE_WRITE ||| IN_CREATE ||| IN_DELETE ||| IN_DELETE_SELF ||| IN_MOVED_FROM |||
    IN_MOVED_TO ||| IN_MOVE_SELF ||| IN_ONLYDIR ||| IN_DONT_FOLLOW ||| IN_EXCL_UNLINK

/-- `errno` values of Linux that the watch tells apart. -/
def ENOENT : UInt32 := 2
def EAGAIN : UInt32 := 11
def ENOSYS : UInt32 := 38

/-- The `d_type` values (`<dirent.h>`) that the walk tells apart; it takes every other type as a regular file's. -/
def DT_UNKNOWN : UInt8 := 0
def DT_DIR : UInt8 := 4
def DT_REG : UInt8 := 8
def DT_LNK : UInt8 := 10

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

/-- The entries of `dir` with the `d_type` of each (`DT_UNKNOWN` 0, `DT_FIFO` 1, `DT_CHR` 2, `DT_DIR` 4, `DT_BLK` 6,
`DT_REG` 8, `DT_LNK` 10, `DT_SOCK` 12), less `.` and `..`, and `errno` (0 where the listing succeeded; no entries where
it failed). It reads `getdents64` records (`u64 d_ino; s64 d_off; u16 d_reclen; u8 d_type; char d_name[]` on every
architecture) from a descriptor that `open` gives with `opendir`'s flags (`O_RDONLY | O_NONBLOCK | O_DIRECTORY |
O_CLOEXEC`). `ENOSYS` (38) off Linux and on an architecture other than x86-64, AArch64 and RISC-V. -/
@[extern c inline "({
%:if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__) || defined(__riscv))
%:if defined(__x86_64__)
  long nr_ = 217; int odir_ = 0x10000;
%:elif defined(__aarch64__)
  long nr_ = 61; int odir_ = 0x4000;
%:else
  long nr_ = 61; int odir_ = 0x10000;
%:endif
  extern int open(const char *, int, ...); extern int close(int); extern long syscall(long, ...);
  extern void *malloc(unsigned long); extern void free(void *); extern int *__errno_location(void);
  lean_object * a_ = lean_mk_empty_array();
  uint32_t e_ = 0;
  int fd_ = open(lean_string_cstr(#1), odir_ | 0x800 | 0x80000);
  if (fd_ < 0) {
    e_ = (uint32_t)*__errno_location();
  } else {
    unsigned long cap_ = 32768;
    char * b_ = malloc(cap_);
    if (!b_) e_ = 12;
    while (b_) {
      long n_ = syscall(nr_, (long)fd_, (long)b_, (long)cap_);
      if (n_ <= 0) {
        if (n_ < 0) e_ = (uint32_t)*__errno_location();
        break;
      }
      for (long i_ = 0; i_ < n_; ) {
        const char * d_ = b_ + i_;
        const char * nm_ = d_ + 19;
        i_ += *(const unsigned short *)(d_ + 16);
        if (nm_[0] == '.' && (nm_[1] == 0 || (nm_[1] == '.' && nm_[2] == 0))) continue;
        lean_object * p_ = lean_alloc_ctor(0, 2, 0);
        lean_ctor_set(p_, 0, lean_mk_string(nm_));
        lean_ctor_set(p_, 1, lean_box(*(const unsigned char *)(d_ + 18)));
        a_ = lean_array_push(a_, p_);
      }
    }
    free(b_);
    close(fd_);
  }
  if (e_ != 0) { lean_dec_ref(a_); a_ = lean_mk_empty_array(); }
%:else
  lean_object * a_ = lean_mk_empty_array();
  uint32_t e_ = 38;
%:endif
  lean_object * r_ = lean_alloc_ctor(0, 2, 0);
  lean_ctor_set(r_, 0, lean_box_uint32(e_));
  lean_ctor_set(r_, 1, a_);
  r_;
})"]
public opaque readDirTyped (dir : @& String) : BaseIO (UInt32 × Array (String × UInt8))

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

/-- The little-endian 32-bit number at `i` in `bs`. -/
public def u32At (bs : ByteArray) (i : Nat) : UInt32 :=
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

/-! ## Placing an event -/

/-- What the placement makes of one event. -/
public inductive Placed where
  /-- The units that it names (a module's unit by the module's key, another unit by its key), and the paths of the
  Lake cache and the directories whose owners the kept results give. -/
  | names (keys : Array BuildKey) (cache : Array FilePath) (dirs : Array FilePath)
  /-- It names nothing: the class of its path, with why. -/
  | nothing (cls why : String)
  /-- The next build checks every module (`overflow`, `unplaced` or `gap`). -/
  | fallback (reason : String)
  deriving Inhabited

/-- The paths of a package that the placement compares, as `lexNorm` gives them. -/
public structure PkgPaths where
  pkg : Package
  buildDir : String
  /-- `leanLibDir` and `irDir`, under which a module's files lie. -/
  modDirs : Array String
  /-- The output directories: `leanLibDir`, `irDir`, `binDir`, `staticLibDir` and `sharedLibDir`. -/
  outDirs : Array String
  includeDir : String
  /-- Each library's static, static export and shared library file, then each executable's file, with its key. -/
  files : Array (String × BuildKey)
  /-- The package's stamp files, `source.stamps` and `outputs.stamps`. -/
  stampFiles : Array String

/-- The directories that the globs of `lib` walk (`Glob.forEachModuleIn`), as `lexNorm` gives them, each with whether
its glob's base is anonymous or has a component that starts with `.` (the glob fallback): such a walk lists the hidden
entries of a source root, or lies under a hidden directory, and the watch covers neither. -/
public def globWalks (lib : LeanLib) : Array (String × Bool) :=
  lib.config.globs.filterMap fun
    | .one _ => none
    | .submodules n | .andSubmodules n =>
      some ((lexNorm (Lean.modToFilePath lib.srcDir n "")).toString, n.isAnonymous || n.anyS (·.startsWith "."))

/-- The directories that the globs of the libraries of `ws` walk (`globWalks`), each with its library, by package then
library: with `fallback`, those of the glob fallback, else the others. -/
public def globDirsOf (ws : Workspace) (fallback : Bool) : Array (LeanLib × String) :=
  ws.packages.foldl (init := #[]) fun out pkg => pkg.leanLibs.foldl (init := out) fun out lib =>
    (globWalks lib).foldl (init := out) fun out (d, fb) => if fb == fallback then out.push (lib, d) else out

/-- The paths of a workspace that the placement compares, as `lexNorm` gives them, computed once for each load. -/
public structure PlaceIndex where
  /-- The files that the load reads: each package's configuration file and manifest, its `lean-toolchain` and its two
  lakefile paths, and the workspace's package overrides. -/
  loadFiles : Std.HashSet String := {}
  /-- The workspace's Lake directory, where its build lock and records lie. -/
  lakeDir : String := ""
  /-- The compiled configurations' directory, `.lake/config`. -/
  configDir : String := ""
  pkgs : Array PkgPaths := #[]
  cacheOutputs : String := ""
  cacheArtifacts : String := ""
  cacheDir : String := ""
  /-- Each library's source root. -/
  srcDirs : Array (LeanLib × String) := #[]
  /-- Each directory that a library's glob walks, with the library, but those of the glob fallback (`globWalks`): the
  watch covers the subdirectories under it whose names start with `.`. -/
  globDirs : Array (LeanLib × String) := #[]

public instance : Inhabited PlaceIndex := ⟨{}⟩

/-- The placement's paths of `ws`. -/
public def PlaceIndex.of (ws : Workspace) : PlaceIndex := Id.run do
  let norm (p : FilePath) : String := (lexNorm p).toString
  let mut loadFiles : Std.HashSet String := {}
  for pkg in ws.packages do
    for f in [pkg.configFile, pkg.manifestFile, pkg.dir / "lean-toolchain", pkg.dir / "lakefile.lean",
        pkg.dir / "lakefile.toml"] do
      loadFiles := loadFiles.insert (norm f)
  loadFiles := loadFiles.insert (norm ws.packageOverridesFile)
  let pkgs := ws.packages.map fun pkg =>
    let libFiles := pkg.leanLibs.foldl (init := (#[] : Array (String × BuildKey))) fun out lib =>
      out.push (norm lib.staticLibFile, .facet lib.key LeanLib.staticFacet)
        |>.push (norm lib.staticExportLibFile, .facet lib.key LeanLib.staticExportFacet)
        |>.push (norm lib.sharedLibFile, .facet lib.key LeanLib.sharedFacet)
    let files := pkg.leanExes.foldl (init := libFiles) fun out exe =>
      out.push (norm exe.file, .facet exe.key LeanExe.exeFacet)
    ({pkg, buildDir := norm pkg.buildDir, modDirs := #[norm pkg.leanLibDir, norm pkg.irDir]
      outDirs := #[pkg.leanLibDir, pkg.irDir, pkg.binDir, pkg.staticLibDir, pkg.sharedLibDir].map norm
      includeDir := norm pkg.bootstrapIncludeDir, files
      stampFiles := pkg.stampFiles.map norm} : PkgPaths)
  let srcDirs := ws.packages.foldl (init := (#[] : Array (LeanLib × String))) fun out pkg =>
    pkg.leanLibs.foldl (init := out) fun out lib => out.push (lib, norm lib.srcDir)
  let cache := ws.lakeCache
  return {loadFiles, lakeDir := norm ws.root.lakeDir, configDir := norm (ws.root.lakeDir / "config"), pkgs,
          cacheOutputs := norm cache.outputsDir, cacheArtifacts := norm cache.artifactDir, cacheDir := norm cache.dir,
          srcDirs, globDirs := globDirsOf ws false}

/-- What the placement reads: the workspace's paths (`PlaceIndex`), and whether a module's source is one that a module
of the kept results has. -/
public structure PlaceCtx where
  idx : PlaceIndex
  known : Module → BaseIO Bool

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

/-- The module `n` of `pkg`: a library's module, else an executable's root. -/
public def pkgModule? (pkg : Package) (n : Name) : Option Module :=
  pkg.findModule? n <|> pkg.findTargetModule? n

/-- The module of `pkg` whose shared library (`dynlibFile`) has the file name `file`: the stem of a module's shared
library is its name as `mkModuleInitializationStem` mangles it, which `Name.demangle?` gives back. -/
def dynlibModule? (pkg : Package) (file : String) : Option Module := do
  let stem ← (FilePath.mk file).fileStem
  let pre := mkModuleInitializationStem .anonymous pkg.id?
  guard (stem.startsWith pre)
  pkgModule? pkg (← Name.demangle? (stem.drop pre.length).toString)

/-- The module of the package of `pp` (`pkgModule?`) whose file `base` (a path under its `leanLibDir` or `irDir`,
without `.hash` or a native `.trace`) is, by the module's own file functions: by its path alone, so that a placement
with no kept results names the module of each such file as one over them does. -/
def outputModule? (pp : PkgPaths) (base : String) : Option Module := Id.run do
  for dir in pp.modDirs do
    let some rel := relUnder? dir base | continue
    let relPath := "/".intercalate rel
    for ext in moduleExts do
      unless relPath.endsWith ext do continue
      let stem := (relPath.dropEnd ext.length).toString
      let name := nameOfComponents (stem.splitOn "/")
      let some mod := pkgModule? pp.pkg name | continue
      if (moduleFiles mod).any fun f => (lexNorm f).toString == base then return some mod
    if let [file] := rel then
      if let some mod := dynlibModule? pp.pkg file then
        if (lexNorm mod.dynlibFile).toString == base then return some mod
  return none

/-- Whether the library `lib` covers the modules under the name prefix `pre` (a directory under its source root): one
of its roots or glob bases lies under it, or it lies under a glob base. -/
def libCovers (lib : LeanLib) (pre : Name) : Bool :=
  lib.config.roots.any (pre.isPrefixOf ·) ||
    lib.config.globs.any fun
      | .one n => pre.isPrefixOf n
      | .submodules n | .andSubmodules n => pre.isPrefixOf n || n.isPrefixOf pre

/-- Whether the load reads the file `p`: one of `loadFiles`, or a compiled configuration under `.lake/config`. -/
def PlaceIndex.isLoadFile (idx : PlaceIndex) (p : String) : Bool :=
  idx.loadFiles.contains p || (relUnder? idx.configDir p).isSome

/-- `base` where `p` is `base` with `.<pid>.tmp` added, as Lake names a temporary file (`addExtension`). -/
def pidTmpBase? (p : String) : Option String := do
  guard (p.endsWith ".tmp")
  let parts := (p.dropEnd 4).toString.splitOn "."
  let pid ← parts.getLast?
  guard (parts.length > 1 && !pid.isEmpty && pid.all Char.isDigit)
  return ".".intercalate parts.dropLast

/-- The class of a path `p` (as `lexNorm` gives it) that names nothing, by where Lake writes it, if it has one: the
workspace's build lock and records in its Lake directory (`Run.lean`, `Context.lean`, `ModuleTimes.lean`), and each
package's stamp files with their locks and temporary files (`StampStore.lean`). -/
def PlaceIndex.nameClass? (idx : PlaceIndex) (p : String) : Option (String × String) := Id.run do
  if p == idx.lakeDir ++ "/build.lock" then return some ("lock", "Lake's build lock, which no key's function reads")
  let digests := idx.lakeDir ++ "/usage-digests"
  let times := idx.lakeDir ++ "/module-times.tsv"
  let tmpBase? := pidTmpBase? p
  -- The digest log's compaction writes `usage-digests.tmp.<pid>` (`loadDigestLog`)
  let digestsTmp := (p.dropPrefix? (digests ++ ".tmp.")).any fun pid => !pid.isEmpty && pid.all Char.isDigit
  if p == digests || digestsTmp || p == times || tmpBase? == some times then
    return some ("record", "a record of Lake's builds, which changes only the speed or the order of a build")
  let base? := if p.endsWith ".lock" then some (p.dropEnd 5).toString else tmpBase?
  for pp in idx.pkgs do
    if pp.stampFiles.contains p then
      return some ("stamps", "a stamp file, read by a module's check, which trusts a record that matches the current \
        identity of what it describes; a write by anything but this process names every kept module of the package \
        at the next build's start")
    if base?.any pp.stampFiles.contains then
      return some ("stamps", "a stamp file's lock or temporary file, which no key's function reads")
  return none

def otherPath : Placed :=
  .nothing "other" "no kept key's function reads it: a note, or an input of a function of the lakefile, never kept"

/-- What an event with mask `mask` on the path `p` (as `lexNorm` gives it) names, over the workspace of `ctx`. A
directory event (`IN_ISDIR`) names the `modules` key of each library that covers it and the directory, whose modules
the kept results give; the watch adds its watches itself. -/
public def placePath (ctx : PlaceCtx) (p : FilePath) (mask : UInt32) : BaseIO Placed := do
  let idx := ctx.idx
  let ps := p.toString
  let name := p.fileName.getD ""
  let isDir := has mask IN_ISDIR
  let removal := has mask IN_DELETE || has mask IN_MOVED_FROM
  if idx.isLoadFile ps then
    return .nothing "load" "a file that the load reads: the check of the load's inputs at the next build decides"
  if let some (cls, why) := idx.nameClass? ps then return .nothing cls why
  let mut keys : Array BuildKey := #[]
  let mut dirs : Array FilePath := #[]
  let mut claimed := false
  -- The build and output directories, before the source roots, which leave out `.lake`
  for pp in idx.pkgs do
    unless (relUnder? pp.buildDir ps).isSome || pp.outDirs.any (relUnder? · ps |>.isSome) do continue
    claimed := true
    if (relUnder? pp.includeDir ps).isSome || ps == pp.includeDir then
      return .nothing "bootstrap" "a bootstrap package's header, whose trace the reuse decision compares at each build"
    if isDir then
      -- Each module whose outputs lie under it (`dirs`), and the `modules` key of each library of the package
      dirs := dirs.push p
      for lib in pp.pkg.leanLibs do keys := keys.push (.facet lib.key LeanLib.modulesFacet)
      continue
    let base := if ps.endsWith ".hash" then (ps.dropEnd 5).toString else ps
    -- A `.trace` that is no module's own file is a native file's: it names that file
    let (base, outMod?) :=
      if base.endsWith ".trace" && !base.endsWith ".ir.trace" then
        match outputModule? pp base with
        | some mod => (base, some mod)
        | none =>
          let file := (base.dropEnd 6).toString
          (file, outputModule? pp file)
      else (base, outputModule? pp base)
    for (f, key) in pp.files do
      if base == f then keys := keys.push key
    if let some mod := outMod? then
      keys := keys.push mod.key ++ linkKeys mod
  -- A path under a build or output directory that they do not name may lie under a source root too
  if claimed && (!keys.isEmpty || !dirs.isEmpty) then return .names keys #[] dirs
  unless claimed do
    -- The Lake cache: its mappings and entries name the units whose kept results hold them
    if (relUnder? idx.cacheOutputs ps).isSome || (relUnder? idx.cacheArtifacts ps).isSome then
      if isDir then return .nothing "other" "a directory of the Lake cache"
      return .names #[] #[p] #[]
    if (relUnder? idx.cacheDir ps).isSome then
      return .nothing "other" "a file of the Lake cache that no kept key's function reads"
  -- The source roots, less the paths with a component that starts with `.` under no directory that one of the
  -- library's globs walks (`globDirs`): Lake's walk lists hidden entries
  let mut hidden := false
  for (lib, srcDir) in idx.srcDirs do
    let some rel := relUnder? srcDir ps | continue
    let underHidden := rel.any (·.startsWith ".")
    if underHidden then
      hidden := true
      let walked := idx.globDirs.any fun (l, d) => l.key == lib.key && (relUnder? d ps).isSome
      unless walked do continue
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
    -- A source under a hidden component names its library's `modules` key on any event
    if removal || underHidden || !(← ctx.known mod) then
      keys := keys.push (.facet lib.key LeanLib.modulesFacet)
  if !keys.isEmpty || !dirs.isEmpty then return .names keys #[] dirs
  if hidden && !claimed then
    return .nothing "hidden" "a path with a component that starts with `.` that is no Lean source a glob walks below \
      its base, or whose library's `modules` key the glob fallback names at each build's start"
  return otherPath

/-! ## What the watch covers -/

/-- A covered root: a directory whose watch's end is a `gap`. -/
public structure Root where
  path : FilePath
  /-- A library's source root: its subdirectories whose names start with `.` are left out, but those that
  `PlaceIndex.watchesHidden` gives. -/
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
  keys : PersistentHashSet BuildKey := {}
  /-- The paths of the Lake cache and the directories that the placements named, each once, in the order they came. -/
  cache : Array FilePath := #[]
  dirs : Array FilePath := #[]
  cacheSet : PersistentHashSet String := {}
  dirSet : PersistentHashSet String := {}
  fallback? : Option String := none
  deriving Inhabited

/-- The fields of a walk's `published` record. -/
public structure SetupWalk where
  lstats : Nat
  wds : PersistentHashMap UInt32 (FilePath × Bool)
  links : PersistentHashSet String

/-- The stop shared by the keep, walk and check; each records the generation at which it started. -/
public structure BackgroundStop where
  generation : IO.Ref Nat
  requestAt : IO.Ref Nat

public def BackgroundStop.new : BaseIO BackgroundStop :=
  return {generation := ← IO.mkRef 0, requestAt := ← IO.mkRef 0}

public def BackgroundStop.request (s : BackgroundStop) : BaseIO Nat := do
  s.requestAt.set (← wallMs)
  s.generation.modifyGet fun generation => (generation + 1, generation + 1)

public def BackgroundStop.stopped (s : BackgroundStop) (generation : Nat) : BaseIO Bool :=
  return (← s.generation.get) != generation

/-- Appends `bytes` with one `write`, so a reader that measures the file never sees a partial watch-log line. -/
@[extern c inline "({
%:if defined(__linux__)
  extern int open(const char *, int, ...); extern long write(int, const void *, unsigned long);
  extern int close(int); extern int *__errno_location(void);
  int fd_ = open(lean_string_cstr(#1), 01 | 02000 | 0100 | 02000000, 0666);
  uint32_t e_ = 0;
  if (fd_ < 0) e_ = (uint32_t)*__errno_location();
  else {
    long n_ = write(fd_, lean_sarray_cptr(#2), lean_sarray_size(#2));
    if (n_ < 0) e_ = (uint32_t)*__errno_location();
    else if ((unsigned long)n_ != lean_sarray_size(#2)) e_ = 5;
    close(fd_);
  }
  e_;
%:else
  (uint32_t)38;
%:endif
})"]
opaque appendOnce (path : @& String) (bytes : @& ByteArray) : BaseIO UInt32

/-- Appends `bytes` to `file` with one `write` where the system has one (`appendOnce`), else through a handle. -/
def appendBytes (file : FilePath) (bytes : ByteArray) : BaseIO Unit := do
  if (← appendOnce file.toString bytes) == ENOSYS then
    discard <| (show IO Unit from do (← IO.FS.Handle.mk file .append).write bytes).toBaseIO

/-- The log's text of `lines`: each one's compressed JSON and a newline. -/
def watchLines (lines : Array Json) : ByteArray :=
  (lines.foldl (fun s line => s ++ line.compress ++ "\n") "").toUTF8

public def appendWatchLog (file? : Option FilePath) (lines : Array Json) : BaseIO Unit := do
  let some file := file? | return
  if lines.isEmpty then return
  appendBytes file (watchLines lines)

/-- The size of the pending file's writes and of its copy's reads. -/
def pendingChunk : Nat := 65536

/--
A keep's candidate lines (`readLinkRecords`) on their way to the watch log `log`: the read appends each line to `file`,
beside the log and named for this process and build, and the keep's publish copies the file into the log, so that the
keep never holds the lines.
-/
public structure PendingLog where
  log : FilePath
  file : FilePath
  /-- The lines not yet appended to `file`, fewer than `pendingChunk` bytes. -/
  buf : IO.Ref String

/-- The pending log of the build of this process that started at `startAt`, in ms; it makes no file. -/
public def PendingLog.new (log : FilePath) (startAt : Nat) : BaseIO PendingLog := do
  return {log, file := ⟨s!"{log}.pending-{← selfPid}-{startAt}"⟩, buf := ← IO.mkRef ""}

/-- Adds `line` to the file, in writes of at least `pendingChunk` bytes. -/
public def PendingLog.push (p : PendingLog) (line : Json) : BaseIO Unit := do
  let full ← p.buf.modifyGet fun buf =>
    let buf := buf ++ line.compress ++ "\n"
    if buf.utf8ByteSize < pendingChunk then ("", buf) else (buf, "")
  unless full.isEmpty do appendBytes p.file full.toUTF8

/-- Appends the lines that `push` holds to the file. -/
public def PendingLog.flush (p : PendingLog) : BaseIO Unit := do
  let rest ← p.buf.swap ""
  unless rest.isEmpty do appendBytes p.file rest.toUTF8

/-- Removes the file. -/
public def PendingLog.remove (p : PendingLog) : BaseIO Unit :=
  discard <| (IO.FS.removeFile p.file).toBaseIO

/-- The size of `bytes` up to the end of its last line, 0 where it holds no line's end. -/
def linesEnd (bytes : ByteArray) : Nat := Id.run do
  let mut i := bytes.size
  while i > 0 do
    if bytes[i - 1]! == 10 then return i
    i := i - 1
  return 0

/--
Appends the file, then `lines`, to the log, and removes the file. The copy reads the file in chunks of `pendingChunk`
bytes and appends each one up to its last line's end with one write, so that it holds at most a chunk and a line of the
file, and a reader of the log never sees part of a line.
-/
public def PendingLog.publish (p : PendingLog) (lines : Array Json) : BaseIO Unit := do
  let mut rest := ByteArray.empty
  if let .ok h ← (IO.FS.Handle.mk p.file .read).toBaseIO then
    repeat
      let .ok chunk ← (h.read pendingChunk.toUSize).toBaseIO | break
      if chunk.isEmpty then break
      let bytes := rest ++ chunk
      let n := linesEnd bytes
      if n > 0 then appendBytes p.log (bytes.extract 0 n)
      rest := bytes.extract n bytes.size
  let bytes := rest ++ watchLines lines
  unless bytes.isEmpty do appendBytes p.log bytes
  p.remove

public def setupFields (sw : SetupWalk) : List (String × Json) :=
  let watches := sw.wds.foldl (init := (#[] : Array (String × Bool))) fun out _ (d, source) =>
    out.push (d.toString, source)
  let watches := watches.qsort (·.1 < ·.1)
  [("walkLstats", toJson sw.lstats),
    ("watches", Json.arr (watches.map fun (p, source) => Json.mkObj [("path", toJson p), ("source", toJson source)])),
    ("watchCount", toJson watches.size), ("links", toJson (sw.links.toList.toArray.qsort (· < ·)))]

public def watchMoment (file? : Option FilePath) (kind step : String)
    (fields : List (String × Json) := []) : BaseIO Unit := do
  appendWatchLog file? #[Json.mkObj ([("kind", toJson kind), ("step", toJson step),
    ("at", toJson (← wallMs))] ++ fields)]

/-- The watch of the kept workspace. -/
public structure WatchState where
  fd : UInt32
  ws? : Option Workspace := none
  /-- The placement's paths of `ws?` (`PlaceIndex.of`), computed at each setup. -/
  idx : PlaceIndex := {}
  roots : Array Root := #[]
  /-- Each live watch's directory, and whether it lies under a source root. -/
  wds : PersistentHashMap UInt32 (FilePath × Bool) := {}
  dirWds : PersistentHashMap String UInt32 := {}
  /-- Each directory whose watch could not be added in a way that loses events, with whether it lies under a source
  root: each build's start adds it again and is a `gap`. -/
  failed : PersistentHashMap String Bool := {}
  /-- The symbolic links that the walk met under the covered roots. -/
  links : PersistentHashSet String := {}
  named : Named := {}
  maxNamed : Nat
  /-- The last setup's time, in milliseconds (`watchSetupMs`); none before the first setup. -/
  setupMs? : Option Nat := none
  /-- The listing reports `DT_UNKNOWN` for every entry (`noDtype`, read at each setup). -/
  noDtype : Bool := false
  /-- The walk's `lstat` calls since the last setup. -/
  walkLstats : Nat := 0
  /-- The kernel's queue overflowed since the last setup: the events that it lost may have made directories that no
  watch covers, so the next build's start sets the watch up again (`startBuild`). -/
  overflowed : Bool := false
  deriving Inhabited

public structure WalkProgress where
  state : WatchState
  pending : List (FilePath × Bool) := []
  root : Nat := 0
  started : Nat := 0
  hold? : Option (FilePath × Option FilePath) := none
  held : Bool := false
  parked : Bool := false
  /-- The events that this walk read and placed on `state`. -/
  placed : Nat := 0
  /-- The events that this walk read and placed on no table. -/
  dropped : Nat := 0

/-- The watch: its descriptor and state, under a lock, since the timer, a build's start, its hook and its end each
drain it. -/
public structure Watch where
  state : Std.Mutex WatchState
  phase : IO.Ref String
  walk : IO.Ref (Option WalkProgress)
  retired : IO.Ref (List (PersistentHashMap UInt32 (FilePath × Bool)))
  /-- The events that the walks replaced since the last publish had read (`Watch.setup`). -/
  dropped : IO.Ref Nat
  /-- Whether the descriptor may still hold events of retired watches that a walk removed: a stop can park the walk
  before it has read them all, and the next walk, also one after a setup, reads the rest before it adds a watch. -/
  drainRetired : IO.Ref Bool
  /-- The drain's hold file (`LAKE_RESIDENT_WATCH_DRAIN_HOLD`) of the environment of the build that runs or ran last.
  The drains of the timer and of a status query read it here, not in the environment: they run beside
  `Server.applyRequest`, whose `setenv` makes a concurrent `getenv` unsafe. -/
  drainHold : IO.Ref (Option FilePath)

/-- A new watch, where Linux's inotify is available. -/
public def Watch.new (maxNamed : Nat) : BaseIO (Option Watch) := do
  let .ok fd := callResult (← inotifyInit1 IN_NONBLOCK_CLOEXEC) | return none
  return some {
    state := ← Std.Mutex.new {fd, maxNamed}, phase := ← IO.mkRef "setup"
    walk := ← IO.mkRef none, retired := ← IO.mkRef [], dropped := ← IO.mkRef 0, drainRetired := ← IO.mkRef false
    drainHold := ← IO.mkRef none}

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
  n := {n with keys := keys.foldl (fun (m : PersistentHashSet BuildKey) k => m.insert k) n.keys}
  for c in cache do
    unless n.cacheSet.contains c.toString do
      n := {n with cache := n.cache.push c, cacheSet := n.cacheSet.insert c.toString}
  for d in dirs do
    unless n.dirSet.contains d.toString do
      n := {n with dirs := n.dirs.push d, dirSet := n.dirSet.insert d.toString}
  return n

/-- What one drain placed: the units and paths of its events, and whether it found a fallback. -/
public structure Drained where
  keys : Array BuildKey := #[]
  cache : Array FilePath := #[]
  dirs : Array FilePath := #[]
  fallback : Bool := false
  deriving Inhabited

/-- The entries of `dir` with their types (`readDirTyped`), each `DT_UNKNOWN` with `noDtype`; where the binding gives
`ENOSYS`, `readDir`'s entries, each `DT_UNKNOWN`. None where the listing failed. -/
def listTyped (dir : FilePath) (noDtype : Bool) : BaseIO (Option (Array (String × UInt8))) := do
  let (e, entries) ← readDirTyped dir.toString
  if e == ENOSYS then
    let .ok entries ← dir.readDir.toBaseIO | return none
    return some (entries.map fun d => (d.fileName, DT_UNKNOWN))
  if e != 0 then return none
  return some (if noDtype then entries.map fun (name, _) => (name, DT_UNKNOWN) else entries)

/-- Whether the watch covers the directory `p` (as `lexNorm` gives it), whose name starts with `.`, under a source root:
where it lies under a directory that a library's glob walks (`globDirs`), and not directly in a source root. -/
def PlaceIndex.watchesHidden (idx : PlaceIndex) (p : String) : Bool :=
  idx.globDirs.any (fun (_, d) => (relUnder? d p).isSome) &&
    !idx.srcDirs.any fun (_, s) => (relUnder? s p).any (·.length == 1)

/-- Adds the watches of `dir` and of each directory under it (none whose name starts with `.` under a source root, but
those that `PlaceIndex.watchesHidden` gives), recording each symbolic link it meets and each directory whose addition
failed in a way that loses events (`failed`); with `collect`, gives the files and directories it listed, which a caller
that adds a new directory takes as created; `false` where an addition failed in a way that loses events (`gap`). A
directory that is gone (`ENOENT`) adds nothing. Each entry's type is the listing's (`listTyped`); only an entry whose
type it does not give is read with `lstat` (`walkLstats`). Once `stopped` gives true, it adds no more directories under
`dir` and gives them last, each with its source flag, for the walk to add after its stop (`WalkProgress.readEvents`).
-/
partial def addTree (s : WatchState) (dir : FilePath) (source collect : Bool) (stopped : BaseIO Bool := pure false) :
    BaseIO (WatchState × Array (FilePath × Bool) × Bool × Array (FilePath × Bool)) := do
  match callResult (← inotifyAddWatch s.fd dir.toString watchMask) with
  | .error e =>
    if e == ENOENT then return ({s with failed := s.failed.erase dir.toString}, #[], true, #[])
    return ({s with failed := s.failed.insert dir.toString source}, #[], false, #[])
  | .ok wd =>
    let mut s := {s with wds := s.wds.insert wd (dir, source), dirWds := s.dirWds.insert dir.toString wd,
                         failed := s.failed.erase dir.toString}
    let some entries ← listTyped dir s.noDtype | return (s, #[], true, #[])
    let mut listed : Array (FilePath × Bool) := #[]
    let mut ok := true
    let mut lstats := 0
    let mut rest : Array (FilePath × Bool) := #[]
    -- Without `collect`, an entry of another type does nothing
    let entries := if collect then entries else
      entries.filter fun (_, t) => t == DT_UNKNOWN || t == DT_DIR || t == DT_LNK
    -- In name order: where an addition fails (`ENOSPC`), the order decides which directories have a watch
    for (name, t) in entries.qsort (·.1 < ·.1) do
      let mut t := t
      if t == DT_UNKNOWN then
        lstats := lstats + 1
        let .ok md ← (dir / name).symlinkMetadata.toBaseIO | continue
        t := match md.type with
          | .symlink => DT_LNK
          | .dir => DT_DIR
          | _ => DT_REG
      if t == DT_LNK then
        let p := lexNorm (dir / name)
        s := {s with links := s.links.insert p.toString}
        if collect then listed := listed.push (p, false)
      else if t == DT_DIR then
        let p := lexNorm (dir / name)
        if collect then listed := listed.push (p, true)
        if source && name.startsWith "." && !s.idx.watchesHidden p.toString then continue
        if ← stopped then
          rest := rest.push (p, source)
          continue
        let (s', more, ok', rest') ← addTree s p source collect stopped
        s := s'
        if collect then listed := listed ++ more
        ok := ok && ok'
        rest := rest ++ rest'
      else if collect then listed := listed.push (lexNorm (dir / name), false)
    return ({s with walkLstats := s.walkLstats + lstats}, listed, ok, rest)

/-- Whether the walk's listing is to report `DT_UNKNOWN` for every entry, as on a filesystem whose listing gives no
types: the test setting `LAKE_RESIDENT_WATCH_NO_DTYPE` is `1`. -/
def noDtype : BaseIO Bool :=
  return (← IO.getEnv "LAKE_RESIDENT_WATCH_NO_DTYPE") == some "1"

/-- Replaces the workspace without walking it; the background task owns the next setup's table. -/
public def Watch.setup (w : Watch) (ws : Workspace) : BaseIO Unit := do
  w.phase.set "setup"
  let previous ← w.walk.swap none
  if let some p := previous then w.dropped.modify (· + p.placed + p.dropped)
  let old ← w.state.atomically get
  let old := previous.map (·.state) |>.getD old
  unless old.wds.isEmpty do w.retired.modify (old.wds :: ·)
  let s : WatchState := {
    fd := old.fd, ws? := some ws, idx := PlaceIndex.of ws, roots := coveredRoots ws, maxNamed := old.maxNamed}
  w.state.atomically (set s)

/-- Whether the drain is held: the build's hold file (`Watch.drainHold`) exists. -/
def Watch.drainHeld (w : Watch) : BaseIO Bool := do
  let some f ← w.drainHold.get | return false
  f.pathExists

/-- The root of the watch `wd`, if it is one. -/
def WatchState.rootOf? (s : WatchState) (wd : UInt32) : Option Nat :=
  s.roots.findIdx? (·.wd? == some wd)

/--
Places one event of the watch state `s`: updates the watches (an ended watch, a new directory's watches with the
entries it lists as created) and gives what it names, or its fallback, and the directories of a new directory that it
did not add once `stopped` gave true (`addTree`).
-/
def WatchState.onEvent (s : WatchState) (ctx : PlaceCtx) (e : WatchEvent) (stopped : BaseIO Bool := pure false) :
    BaseIO (WatchState × Array (String × Placed) × Array (FilePath × Bool)) := do
  if has e.mask IN_Q_OVERFLOW then return ({s with overflowed := true}, #[("", .fallback "overflow")], #[])
  if has e.mask IN_IGNORED || has e.mask IN_DELETE_SELF || has e.mask IN_MOVE_SELF then
    let mut s := s
    let mut out : Array (String × Placed) := #[]
    if let some i := s.rootOf? e.wd then
      s := {s with roots := s.roots.modify i fun r => {r with wd? := none, lost := true}}
      out := out.push ("", .fallback "gap")
    if has e.mask IN_IGNORED then
      if let some (dir, _) := s.wds.find? e.wd then
        s := {s with wds := s.wds.erase e.wd, dirWds := s.dirWds.erase dir.toString}
    return (s, out, #[])
  let some (dir, source) := s.wds.find? e.wd | return (s, #[("", .fallback "unplaced")], #[])
  if e.name.isEmpty then return (s, #[("", .fallback "unplaced")], #[])
  let p := lexNorm (dir / e.name)
  let ps := p.toString
  -- An event on a symbolic link under a covered root
  if s.links.contains ps then
    let s := if has e.mask IN_DELETE || has e.mask IN_MOVED_FROM then {s with links := s.links.erase ps} else s
    return (s, #[(ps, .fallback "unplaced")], #[])
  if has e.mask IN_CREATE || has e.mask IN_MOVED_TO then
    if let .ok md ← p.symlinkMetadata.toBaseIO then
      if md.type == .symlink then
        return ({s with links := s.links.insert ps}, #[(ps, .fallback "unplaced")], #[])
  let placed ← placePath ctx p e.mask
  if has e.mask IN_ISDIR && (has e.mask IN_CREATE || has e.mask IN_MOVED_TO) then
    -- A new directory: its watches first, then each entry it lists, taken as created
    if source && e.name.startsWith "." && !s.idx.watchesHidden ps then return (s, #[(ps, placed)], #[])
    let (s, listed, ok, rest) ← addTree s p source true stopped
    let mut out : Array (String × Placed) := #[(ps, placed)]
    unless ok do out := out.push (ps, .fallback "gap")
    for (q, isDir) in listed do
      let mask := IN_CREATE ||| (if isDir then IN_ISDIR else 0)
      out := out.push (q.toString, ← placePath ctx q mask)
    return (s, out, rest)
  return (s, #[(ps, placed)], #[])

def walkHold? (ws : Workspace) : BaseIO (Option (FilePath × Option FilePath)) := do
  let some text ← IO.getEnv "LAKE_RESIDENT_WATCH_HOLD_WALK" | return none
  match text.splitOn ":" with
  | [file] => return some (FilePath.mk file, none)
  | file :: dirs => return some (FilePath.mk file, some (lexNorm (ws.dir / ":".intercalate dirs)))
  | _ => return none

/-- The test setting `LAKE_RESIDENT_WATCH_HOLD_RETIRED`: after a walk's first read of retired watches' events, which
gave `dropped`, holds the walk while the file that it names does not exist, until `stopped` gives true. -/
def holdRetired (log? : Option FilePath) (dropped : Nat) (stopped : BaseIO Bool) : BaseIO Unit := do
  let some file ← envPath? "LAKE_RESIDENT_WATCH_HOLD_RETIRED" | return
  watchMoment log? "setup" "retiredHeld" [("droppedEvents", toJson dropped)]
  repeat
    if (← stopped) || (← file.pathExists) then break
    IO.sleep 10

/-- Reads the walk's events until the descriptor is empty or `stopped` gives true, each read's events placed on the
walk's table; a new directory's directories that its addition left at the stop go first in `pending`. -/
def WalkProgress.readEvents (p : WalkProgress) (mkCtx : PlaceIndex → PlaceCtx) (log? : Option FilePath)
    (stopped : BaseIO Bool) : BaseIO (WalkProgress × Bool) := do
  let mut s := p.state
  let mut restart := false
  let mut placedEvents := p.placed
  let mut rest : Array (FilePath × Bool) := #[]
  repeat
    if ← stopped then break
    let (err, bytes) ← inotifyRead s.fd 65536
    if err != 0 then
      unless err == EAGAIN do s := {s with named := s.named.fall "gap"}
      break
    if bytes.isEmpty then break
    for e in decodeEvents bytes do
      if has e.mask IN_Q_OVERFLOW then restart := true
      let old := s.wds
      let (next, placed, left) ← s.onEvent (mkCtx s.idx) e stopped
      s := next
      placedEvents := placedEvents + 1
      rest := rest ++ left
      if s.roots.any (·.lost) then restart := true
      -- Only a new directory adds watches (`onEvent`)
      if has e.mask IN_ISDIR && (has e.mask IN_CREATE || has e.mask IN_MOVED_TO) then
        for (wd, (path, _)) in s.wds.toList do
          unless old.contains wd do watchMoment log? "setup" "added" [("path", toJson path.toString)]
      for (path, event) in placed do
        match event with
        | .names keys cache dirs => s := {s with named := s.named.add s.maxNamed path false keys cache dirs}
        | .fallback reason => s := {s with named := s.named.fall reason}
        | .nothing .. => pure ()
  return ({p with state := s, placed := placedEvents, pending := rest.toList ++ p.pending}, restart)

/-- The private table survives a park, but no dedicated thread survives it. -/
public partial def Watch.runWalk (w : Watch) (stop : BackgroundStop) (generation : Nat)
    (mkCtx : PlaceIndex → PlaceCtx) (log? : Option FilePath) : BaseIO Bool := do
  if (← w.phase.get) != "setup" then return true
  let saved ← w.walk.swap none
  let initial ← w.state.atomically get
  let some workspace := initial.ws? | return false
  let mut p ← match saved with
    | some p => do
      watchMoment log? "setup" "walkResumed"
      pure {p with parked := false}
    | none => do
      watchMoment log? "setup" "walkStart"
      let roots ← initial.roots.mapM fun root => do
        return {root with real? := (← (IO.FS.realPath root.path).toBaseIO).toOption}
      w.state.atomically (modify fun state => {state with roots})
      pure {
        state := {initial with roots, noDtype := ← noDtype}, started := ← IO.monoMsNow
        hold? := ← walkHold? workspace}
  let park (p : WalkProgress) : BaseIO Bool := do
    w.walk.set (some {p with parked := true})
    watchMoment log? "setup" "walkParked" [("droppedEvents", toJson p.dropped)]
    return false
  let mut retired ← w.retired.swap []
  unless retired.isEmpty do w.drainRetired.set true
  while !retired.isEmpty do
    let mut left := retired.head!
    for (wd, _) in left.toList do
      if ← stop.stopped generation then
        w.retired.set (left :: retired.tail!)
        return ← park p
      inotifyRmWatch initial.fd wd
      left := left.erase wd
    retired := retired.tail!
  let mut reads := 0
  while ← w.drainRetired.get do
    if ← stop.stopped generation then return ← park p
    let (err, bytes) ← inotifyRead initial.fd 65536
    if err != 0 || bytes.isEmpty then
      w.drainRetired.set false
      break
    -- Each event here is a retired watch's, read before this walk adds any; all but their `IN_IGNORED` are dropped
    for e in decodeEvents bytes do
      unless has e.mask IN_IGNORED do p := {p with dropped := p.dropped + 1}
    reads := reads + 1
    if reads == 1 then holdRetired log? p.dropped (stop.stopped generation)
  repeat
    if ← stop.stopped generation then return ← park p
    if !p.held then
      if let some (file, dir?) := p.hold? then
        if dir?.isNone || dir?.any (fun dir => p.state.dirWds.contains dir.toString) then
          unless ← file.pathExists do
            IO.sleep 10
            continue
          p := {p with held := true}
    let (next, restart) ← p.readEvents mkCtx log? (stop.stopped generation)
    p := next
    if restart then
      w.walk.set (some p)
      w.setup workspace
      return ← w.runWalk stop generation mkCtx log?
    let mut s := p.state
    let mut next? := p.pending.head?
    if let some _ := next? then p := {p with pending := p.pending.tail!}
    else if p.root < s.roots.size then
      let root := s.roots[p.root]!
      p := {p with root := p.root + 1}
      if s.dirWds.contains root.path.toString then continue
      next? := some (root.path, root.source)
    let some (dir, source) := next? | do
      let mut roots := s.roots
      let mut changed := false
      for i in [0:roots.size] do
        let root := roots[i]!
        let real? := (← (IO.FS.realPath root.path).toBaseIO).toOption
        let wd? := s.dirWds.find? root.path.toString
        if root.real?.isSome && root.real? != real? then changed := true
        if root.real?.isNone && real?.isSome && wd?.isNone then changed := true
        roots := roots.set! i {root with wd?, real?, lost := false}
      if changed then
        w.walk.set (some p)
        w.setup workspace
        return ← w.runWalk stop generation mkCtx log?
      if ← stop.stopped generation then return ← park p
      s := {s with roots, setupMs? := some ((← IO.monoMsNow) - p.started)}
      w.state.atomically (set s)
      w.phase.set "checking"
      watchMoment log? "setup" "published"
        (setupFields {lstats := s.walkLstats, wds := s.wds, links := s.links} ++
          [("droppedEvents", toJson ((← w.dropped.swap 0) + p.dropped))])
      return true
    match callResult (← inotifyAddWatch s.fd dir.toString watchMask) with
    | .error e =>
      unless e == ENOENT do
        s := {s with failed := s.failed.insert dir.toString source, named := s.named.fall "gap"}
    | .ok wd =>
      s := {s with wds := s.wds.insert wd (dir, source), dirWds := s.dirWds.insert dir.toString wd}
      s := {s with roots := s.roots.map fun root =>
        if root.path == dir then {root with wd? := some wd} else root}
      if let some entries ← listTyped dir s.noDtype then
        let mut children : Array (FilePath × Bool) := #[]
        for (name, dtype) in entries.qsort (·.1 < ·.1) do
          let path := lexNorm (dir / name)
          let mut dtype := dtype
          if dtype == DT_UNKNOWN then
            s := {s with walkLstats := s.walkLstats + 1}
            let .ok md ← path.symlinkMetadata.toBaseIO | continue
            dtype := if md.type == .dir then DT_DIR else if md.type == .symlink then DT_LNK else DT_REG
          if dtype == DT_LNK then s := {s with links := s.links.insert path.toString}
          else if dtype == DT_DIR then
            unless source && name.startsWith "." && !s.idx.watchesHidden path.toString do
              children := children.push (path, source)
        p := {p with pending := children.toList ++ p.pending}
    p := {p with state := s}

/-- Reads the watch's descriptor until it is empty (unless the drain is held) and places each event over the kept
workspace (`placePath`); gives what this drain placed, each cache path and directory once, which `Named` also collects
for the next build. -/
public def Watch.drain (w : Watch) (mkCtx : PlaceIndex → PlaceCtx) : BaseIO Drained := do
  if (← w.phase.get) == "setup" then return {}
  if ← w.drainHeld then return {}
  w.state.atomically do
    let s ← get
    if s.ws?.isNone then return {}
    let ctx := mkCtx s.idx
    let mut s := s
    let mut out : Drained := {}
    let mut cacheSeen : Std.HashSet String := {}
    let mut dirSeen : Std.HashSet String := {}
    repeat
      let (err, bytes) ← inotifyRead s.fd 65536
      if err != 0 then
        unless err == EAGAIN do
          s := {s with named := s.named.fall "gap"}
          out := {out with fallback := true}
        break
      if bytes.isEmpty then break
      for e in decodeEvents bytes do
        let (s', placed, _) ← s.onEvent ctx e
        s := s'
        for (p, pl) in placed do
          match pl with
          | .names keys cache dirs =>
            s := {s with named := s.named.add s.maxNamed p false keys cache dirs}
            out := {out with keys := out.keys ++ keys}
            for c in cache do
              unless cacheSeen.contains c.toString do
                cacheSeen := cacheSeen.insert c.toString
                out := {out with cache := out.cache.push c}
            for d in dirs do
              unless dirSeen.contains d.toString do
                dirSeen := dirSeen.insert d.toString
                out := {out with dirs := out.dirs.push d}
          | .nothing .. => pure ()
          | .fallback r =>
            s := {s with named := s.named.fall r}
            out := {out with fallback := true}
    if s.named.fallback?.isSome then out := {out with fallback := true}
    set s
    return out

/-- Takes what the watch named since the last build's start, which starts again. -/
public def Watch.takeNamed (w : Watch) : BaseIO Named := do
  let named ← w.state.atomically (modifyGet fun s => (s.named, {s with named := {}}))
  if let some p ← w.walk.get then
    w.walk.set (some {p with state := {p.state with named := {}}})
    return p.state.named
  return named

/-- Names the path `p` that the start of a build read (`by: stat`): a kept module's source, a stamp file, or the
directory of the glob fallback, with the units `keys` that it names. -/
public def Watch.nameByStat (w : Watch) (named : Named) (p : String) (keys : Array BuildKey := #[]) : BaseIO Named := do
  let maxNamed ← w.state.atomically (return (← get).maxNamed)
  return named.add maxNamed p true keys #[] #[]

/-- Checks roots without adding watches on a build's path. A root whose watch ended gives `gap` even where it does not
exist now, so that the walk after this build's keep watches it again where the build makes it; a kernel queue overflow
since the last setup gives `overflow`, so that the walk after this build's keep sets up every watch again. -/
public def Watch.startBuild (w : Watch) : BaseIO (Option String) := do
  let setup := (← w.phase.get) == "setup"
  w.state.atomically do
    let mut s ← get
    let mut reason? : Option String := none
    for i in [0:s.roots.size] do
      let r := s.roots[i]!
      let real? := (← (IO.FS.realPath r.path).toBaseIO).toOption
      let exists_ ← r.path.isDir
      if !setup && (r.lost || (r.wd?.isNone && exists_)) then reason? := reason?.orElse fun _ => some "gap"
      if let (some a, some b) := (r.real?, real?) then
        if a != b then reason? := some "reload"
      s := {s with roots := s.roots.set! i {r with real?}}
    unless s.failed.isEmpty do reason? := reason?.orElse fun _ => some "gap"
    if s.overflowed then reason? := reason?.orElse fun _ => some "overflow"
    set s
    return reason?


/-- Whether a covered root lies above `p`, or is `p`. -/
public def Watch.covers (w : Watch) (p : FilePath) : BaseIO Bool := do
  let roots ← w.state.atomically (return (← get).roots)
  let ps := (lexNorm p).toString
  return roots.any fun r => r.path.toString == ps || (relUnder? r.path.toString ps).isSome

/-- The symbolic links that the walk met under the covered roots. -/
public def Watch.links (w : Watch) : BaseIO (Array String) :=
  w.state.atomically do return (← get).links.toList.toArray

/-- The last setup's time, in milliseconds (`watchSetupMs`); none before the first setup. -/
public def Watch.setupMs? (w : Watch) : BaseIO (Option Nat) :=
  w.state.atomically do return (← get).setupMs?


/-- The workspace of the watch, with its placement's paths, once a load set it up. -/
public def Watch.workspace? (w : Watch) : BaseIO (Option (Workspace × PlaceIndex)) :=
  w.state.atomically do
    let s ← get
    return s.ws?.map (·, s.idx)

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
failed watch additions `failed` (directory and `errno`). One decision for each event, then one for each failed addition:
`gap`, or `nothing other` for a directory that is gone (`ENOENT`), which loses no event, as the watch's own additions
decide (`addTree`). A source is a module's where its file exists (the process asks its kept results instead).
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
  let idx := PlaceIndex.of ws
  let ctx : PlaceCtx := {idx, known := fun m => m.leanFile.pathExists}
  let toWd (i : Int) : UInt32 := if i < 0 then (0 - (-i).toNat.toUInt32) else i.toNat.toUInt32
  let mut s : WatchState := {fd := 0, ws? := some ws, idx, maxNamed := 100000}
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
  for (_, errno) in failed do
    out := out.push <| decisionText <|
      if errno == ENOENT.toNat then .nothing "other" "a directory that is gone, which loses no event" else .fallback "gap"
  return out

end Lake.Resident
