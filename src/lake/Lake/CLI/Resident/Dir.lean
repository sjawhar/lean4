/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.CLI.Resident.Key
import Lake.Config.InstallPath
import Lake.Util.IO
import Lake.Util.Proc
import Std.Time.DateTime.Timestamp
import Init.Data.String.Legacy
import Init.Data.String.TakeDrop
import Init.Data.String.Search
import Init.While

/-! # The directory of the resident Lake processes, their settings and their records

The private directory holds only non-secret files of a process of id `<id>`: `<id>.json`, its
endpoint and state record, which the process alone writes; `<id>.lock`, held for its life;
`<id>.exit`, written by its parent shell; and `clients.log`, the default client log. The pod
directory (`podRoot`) holds `pod.lock` and the registry `pod/<id>.json`, one entry for each
occupied slot of the pod, which clients alone write under `pod.lock`. Each process's secret cookie
lives at the fixed root `secretRoot` (`/tmp/lake-resident-<uid>/secrets/<id>`, mode 0600), covered
by the check sandbox's final `--tmpfs` mount.

Lake uses each of these directories only where it is the user's own, of mode 0700, and not a link
(`ensurePrivateDir`): another user who made one of them first could read or plant its records,
entries and cookies.
-/

open System Lean

namespace Lake.Resident

/--
The paths that Lake's check sandbox covers with a `tmpfs` (`Lake.Check.buildSandboxArgs`). As a
second guard (cookie isolation rests on `secretRoot`'s final sandbox `--tmpfs`), `LAKE_RESIDENT_DIR`
and `LAKE_RESIDENT_POD_DIR` are used only where their real paths lie under one of these prefixes.
-/
public def sandboxTmpfsRoots : Array String := #["/home", "/root", "/run/user", "/tmp"]

/-- Whether the real path `dir` lies under one of `sandboxTmpfsRoots`. -/
public def isCovered (dir : FilePath) : Bool :=
  sandboxTmpfsRoots.any fun root => dir.toString == root || dir.toString.startsWith (root ++ "/")

/-- The wall-clock time in milliseconds. -/
public def wallMs : BaseIO Nat := do
  match ← Std.Time.Timestamp.now.toBaseIO with
  | .ok t => return (Std.Time.Internal.UnitVal.toInt t.toMillisecondsSinceUnixEpoch).toNat
  | .error _ => return 0

public def envNat? (name : String) : BaseIO (Option Nat) := do
  return (← IO.getEnv name).bind (·.trimAscii.toNat?)

/-- The variable `name` as a path; `none` where it is unset or empty. -/
public def envPath? (name : String) : BaseIO (Option FilePath) := do
  return ((← IO.getEnv name).filter (!·.isEmpty)).map FilePath.mk

/-- This process's effective user id (`geteuid`); `0xFFFFFFFF` on Windows. -/
@[extern c inline "({
%:if !defined(_WIN32)
  extern unsigned int geteuid(void);
  (uint32_t)geteuid();
%:else
  (uint32_t)-1;
%:endif
})"]
opaque effectiveUid : BaseIO UInt32

/--
The `statx` of `path` with `AT_SYMLINK_NOFOLLOW`, which reads a link at the path's last component rather than its
target: `errno` (0 where the call succeeded), the mode and the owner's user id. `statx` rather than `lstat`, since its
record has one layout on every architecture and this text has no header to give `struct stat`'s; through `syscall`,
since glibc has a `statx` function only from 2.28. `ENOSYS` (38) off Linux and on an architecture other than x86-64,
AArch64 and RISC-V.
-/
@[extern c inline "({
%:if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__) || defined(__riscv))
%:if defined(__x86_64__)
  long nr_ = 332;
%:else
  long nr_ = 291;
%:endif
  extern long syscall(long, ...); extern int *__errno_location(void);
  long at_fdcwd_ = -100, nofollow_ = 0x100, type_mode_uid_ = 0x1 | 0x2 | 0x8;
  struct { uint32_t mask, blksize; uint64_t attributes; uint32_t nlink, uid, gid; uint16_t mode, spare;
    uint64_t rest[28]; } s_;
  uint32_t e_ = 0, m_ = 0, u_ = 0;
  if (syscall(nr_, at_fdcwd_, (long)lean_string_cstr(#1), nofollow_, type_mode_uid_, (long)&s_) < 0) {
    e_ = (uint32_t)*__errno_location();
  } else {
    m_ = s_.mode;
    u_ = s_.uid;
  }
%:else
  uint32_t e_ = 38, m_ = 0, u_ = 0;
%:endif
  lean_object * o_ = lean_alloc_ctor(0, 2, 0);
  lean_ctor_set(o_, 0, lean_box_uint32(m_));
  lean_ctor_set(o_, 1, lean_box_uint32(u_));
  lean_object * r_ = lean_alloc_ctor(0, 2, 0);
  lean_ctor_set(r_, 0, lean_box_uint32(e_));
  lean_ctor_set(r_, 1, o_);
  r_;
})"]
opaque statNoFollow (path : @& String) : BaseIO (UInt32 × UInt32 × UInt32)

/-- `mkdir(path, 0700)`: 0, or the `errno` of its failure; `ENOSYS` (38) off Linux. -/
@[extern c inline "({
%:if defined(__linux__)
  extern int mkdir(const char *, unsigned int); extern int *__errno_location(void);
  (uint32_t)(mkdir(lean_string_cstr(#1), 0700) < 0 ? *__errno_location() : 0);
%:else
  (uint32_t)38;
%:endif
})"]
opaque mkdirPrivate (path : @& String) : BaseIO UInt32

/-- The default pod-wide root when `LAKE_RESIDENT_POD_DIR` is unset: `/tmp/lake-resident-<uid>`, by the effective user
id, which a user without a passwd entry has too. -/
public def defaultPodRoot : BaseIO FilePath := do
  let uid ← effectiveUid
  return s!"/tmp/lake-resident-{uid}"

/--
The one pod-wide root for `pod.lock` and `pod/<id>.json`: `LAKE_RESIDENT_POD_DIR`, else
`defaultPodRoot` (`/tmp/lake-resident-<uid>`), whatever `LAKE_RESIDENT_DIR`, `XDG_RUNTIME_DIR` and
`TMPDIR` say. Every reader and writer of the pod lock and pod records uses this.
-/
public def podRoot : BaseIO FilePath := do
  if let some dir ← envPath? "LAKE_RESIDENT_POD_DIR" then return dir
  defaultPodRoot

public def podLockFile (root : FilePath) : FilePath := root / "pod.lock"
public def podRecordFile (root : FilePath) (id : String) : FilePath := root / "pod" / (id ++ ".json")

/-- The directory when `LAKE_RESIDENT_DIR` is unset: `$XDG_RUNTIME_DIR/lake-resident`, else `defaultPodRoot`. -/
public def defaultDir : BaseIO FilePath := do
  if let some run ← envPath? "XDG_RUNTIME_DIR" then return run / "lake-resident"
  defaultPodRoot

/-- The settings of the resident process (each a `LAKE_RESIDENT*` variable; unset means the default). -/
public structure Settings where
  /-- `LAKE_RESIDENT`: `0` turns the process off. -/
  on : Bool
  /-- `LAKE_RESIDENT_SANDBOX`: set by Lake's check sandbox alone. -/
  sandbox : Bool
  /-- `LAKE_RESIDENT_DIR`, else `defaultDir`. -/
  dir : FilePath
  /-- `LAKE_RESIDENT_IDLE`: seconds from the last driver's return, protecting builds and unfinished clients. -/
  idleSecs : Nat
  /-- `LAKE_RESIDENT_POD_MAX`: the slots of the pod directory's registry. -/
  podMax : Nat
  /-- `LAKE_RESIDENT_LOG`: the client log. -/
  log? : Option FilePath
  /-- `LAKE_RESIDENT_START_TIMEOUT`: seconds a client waits for a new process's record. -/
  startTimeoutSecs : Nat
  /-- `LAKE_RESIDENT_START_DELAY_MS`: milliseconds a new process waits before its first record. -/
  startDelayMs : Nat
  /-- `LAKE_RESIDENT_HASH_PIECE_DELAY_MS`: test setting, milliseconds the hash of the Lake build's files
  sleeps after each piece; unset adds no wait. -/
  hashPieceDelayMs : Nat
  /-- `LAKE_RESIDENT_TURN_DELAY_MS`: test setting, milliseconds a build waits once it holds the process's turn,
  before it sets the `building` phase; unset adds no wait. -/
  turnDelayMs : Nat
  /-- `LAKE_RESIDENT_IDLE_LOG`: test setting, the file to which the process appends each exit's decision, with its
  reason. -/
  idleLog? : Option FilePath
  /-- `LAKE_RESIDENT_MAX_BUILDS`: the builds that a process serves, its first included, before it exits at the end of
  the last one's keep; at least 1. -/
  maxBuilds : Nat
  /-- `LAKE_RESIDENT_WATCH`: `0` turns the watch and the kept results off. -/
  watch : Bool
  /-- `LAKE_RESIDENT_WATCH_MAX_NAMED`: the paths named since the last build above which the watch falls back. -/
  watchMaxNamed : Nat

/-- Reserves time for shutdown and observation below the 30-minute lifetime ceiling. -/
public def defaultIdleSecs : Nat := 1799
public def defaultPodMax : Nat := 1
public def defaultStartTimeoutSecs : Nat := 10
public def defaultStartDelayMs : Nat := 0
public def defaultGuardPercent : Nat := 75
public def defaultMemoryMargin : Nat := 1073741824
public def defaultMeminfo : FilePath := "/proc/meminfo"
public def defaultWatchMaxNamed : Nat := 100000
public def defaultMaxBuilds : Nat := 81

public def Settings.read : BaseIO Settings := do
  let dir ← match ← envPath? "LAKE_RESIDENT_DIR" with
    | some dir => pure dir
    | none => defaultDir
  return {
    on := (← IO.getEnv "LAKE_RESIDENT") != some "0"
    sandbox := (← IO.getEnv "LAKE_RESIDENT_SANDBOX") == some "1"
    dir
    idleSecs := (← envNat? "LAKE_RESIDENT_IDLE").getD defaultIdleSecs
    podMax := max 1 ((← envNat? "LAKE_RESIDENT_POD_MAX").getD defaultPodMax)
    log? := ← envPath? "LAKE_RESIDENT_LOG"
    startTimeoutSecs := (← envNat? "LAKE_RESIDENT_START_TIMEOUT").getD defaultStartTimeoutSecs
    startDelayMs := (← envNat? "LAKE_RESIDENT_START_DELAY_MS").getD defaultStartDelayMs
    hashPieceDelayMs := (← envNat? "LAKE_RESIDENT_HASH_PIECE_DELAY_MS").getD 0
    turnDelayMs := (← envNat? "LAKE_RESIDENT_TURN_DELAY_MS").getD 0
    idleLog? := ← envPath? "LAKE_RESIDENT_IDLE_LOG"
    maxBuilds := max 1 ((← envNat? "LAKE_RESIDENT_MAX_BUILDS").getD defaultMaxBuilds)
    watch := (← IO.getEnv "LAKE_RESIDENT_WATCH") != some "0"
    watchMaxNamed := (← envNat? "LAKE_RESIDENT_WATCH_MAX_NAMED").getD defaultWatchMaxNamed
  }

/-- The cgroup v1 file of the memory limit, which Legion's memory guard reads. -/
public def cgroupV1Limit : FilePath := "/sys/fs/cgroup/memory/memory.limit_in_bytes"
/-- The cgroup v2 file of the memory limit. -/
public def cgroupV2Limit : FilePath := "/sys/fs/cgroup/memory.max"

/--
The real path of `dir` without creating anything: the real path of its nearest existing ancestor,
with the missing components after it; `none` where no ancestor resolves.
-/
public def realPathOf? (dir : FilePath) : BaseIO (Option FilePath) := do
  let abs? : Option FilePath ← if dir.isAbsolute then pure (some dir) else
    return (← IO.currentDir.toBaseIO).toOption.map (· / dir)
  let some abs := abs? | return none
  let rec real (d : FilePath) (rest : List String) (fuel : Nat) : BaseIO (Option FilePath) := do
    match ← (IO.FS.realPath d).toBaseIO with
    | .ok r => return some (rest.foldl (fun acc (seg : String) => acc / FilePath.mk seg) r)
    | .error _ =>
      match fuel, d.parent, d.fileName with
      | fuel + 1, some p, some name => real p (name :: rest) fuel
      | _, _, _ => return none
  real abs [] 64

/--
The lines of `lake resident config`: each setting, its value and where it comes from. Set, the pod's
limit and directory show the values that a client uses: the limit as it reads it, and the real path
of the directory. Reading them creates nothing and starts no process.
-/
public def configLines : BaseIO (Array String) := do
  let settings ← Settings.read
  let memLimit := if (← cgroupV1Limit.pathExists) then cgroupV1Limit else cgroupV2Limit
  let defaults : Array (String × String) := #[
    ("LAKE_RESIDENT", "1"),
    ("LAKE_RESIDENT_DIR", (← defaultDir).toString),
    ("LAKE_RESIDENT_IDLE", toString defaultIdleSecs),
    ("LAKE_RESIDENT_POD_MAX", toString defaultPodMax),
    ("LAKE_RESIDENT_MAX_BUILDS", toString defaultMaxBuilds),
    ("LAKE_RESIDENT_POD_DIR", (← defaultPodRoot).toString),
    ("LAKE_RESIDENT_MEMORY_SHARE", ""),
    ("LAKE_RESIDENT_GUARD_PERCENT", toString defaultGuardPercent),
    ("LAKE_RESIDENT_MEMORY_MARGIN", toString defaultMemoryMargin),
    ("LAKE_RESIDENT_MEMINFO", defaultMeminfo.toString),
    ("LAKE_RESIDENT_MEMINFO_DELAY_MS", "0"),
    ("LAKE_RESIDENT_MEMLIMIT", memLimit.toString),
    ("LAKE_RESIDENT_LOG", (settings.dir / "clients.log").toString),
    ("LAKE_RESIDENT_START_TIMEOUT", toString defaultStartTimeoutSecs),
    ("LAKE_RESIDENT_START_DELAY_MS", toString defaultStartDelayMs),
    ("LAKE_RESIDENT_HASH_PIECE_DELAY_MS", "0"),
    ("LAKE_RESIDENT_TURN_DELAY_MS", "0"),
    ("LAKE_RESIDENT_IDLE_LOG", ""),
    ("LAKE_RESIDENT_HOLD_LOAD", ""),
    ("LAKE_RESIDENT_HOLD_EXIT", ""),
    ("LAKE_RESIDENT_FAIL_ACCEPT", ""),
    ("LAKE_RESIDENT_ENV_IGNORE", ""),
    ("LAKE_RESIDENT_SANDBOX", ""),
    ("LAKE_RESIDENT_WATCH", "1"),
    ("LAKE_RESIDENT_WATCH_LOG", ""),
    ("LAKE_RESIDENT_WATCH_MAX_NAMED", toString defaultWatchMaxNamed),
    ("LAKE_RESIDENT_WATCH_DRAIN_HOLD", ""),
    ("LAKE_RESIDENT_WATCH_NO_DTYPE", ""),
    ("LAKE_RESIDENT_WATCH_HOLD_WALK", ""),
    ("LAKE_RESIDENT_WATCH_HOLD_CHECK", ""),
    ("LAKE_RESIDENT_WATCH_HOLD_NOTIFY", ""),
    ("LAKE_RESIDENT_WATCH_HOLD_RETIRED", ""),
    ("LAKE_RESIDENT_WATCH_HOLD_KEEP", ""),
    ("LAKE_LINK_CARRY_LOG", "")
  ]
  let pod ← podRoot
  let podDir := ((← realPathOf? pod).getD pod).toString
  defaults.mapM fun (name, dflt) => do
    let some value ← IO.getEnv name | return s!"{name}={dflt} (default)"
    let value :=
      if name == "LAKE_RESIDENT_POD_MAX" then toString settings.podMax
      else if name == "LAKE_RESIDENT_MAX_BUILDS" then toString settings.maxBuilds
      else if name == "LAKE_RESIDENT_POD_DIR" then podDir
      else value
    return s!"{name}={value} (environment)"

/-- The rights of a private directory: mode `0700`. -/
def privateDirRights : IO.FileRight := {user := {read := true, write := true, execution := true}}

/-- Whether `dir` is a directory, not a link, that this process's effective user owns, with mode `0700`. -/
def isPrivateDir (dir : FilePath) : BaseIO Bool := do
  let (err, mode, uid) ← statNoFollow dir.toString
  return err == 0 && mode &&& 0o170777 == 0o040700 && uid == (← effectiveUid)

/--
Whether `dir` is a private directory (`isPrivateDir`), which it creates, with its missing ancestors, where nothing has
its name. A directory of another owner or mode, or a link, is never used: another user may have made it.
-/
def ensurePrivateDir (dir : FilePath) : BaseIO Bool := do
  if ← isPrivateDir dir then return true
  if let some parent := dir.parent then discard <| (IO.FS.createDirAll parent).toBaseIO
  -- `mkdir` makes nothing where any file or link has the name; `chmod` sets the bits that the umask cleared
  if (← mkdirPrivate dir.toString) == 0 then
    if (← (IO.setAccessRights dir privateDirRights).toBaseIO) matches .error _ then return false
  isPrivateDir dir

/--
The real path of the directory `dir` where it lies under `sandboxTmpfsRoots` and `dir` is a private directory
(`ensurePrivateDir`), created where missing: the real path read once `dir` has passed that check, itself a private
directory under those roots; `none` where not (the client then builds in its own process).
-/
public def resolveDir (dir : FilePath) : BaseIO (Option FilePath) := do
  let some path ← realPathOf? dir | return none
  unless isCovered path do return none
  unless ← ensurePrivateDir dir do return none
  -- A link at `dir` when `path` was read can have been replaced since: `path` may name another user's directory
  let .ok real ← (IO.FS.realPath dir).toBaseIO | return none
  unless isCovered real && (← isPrivateDir real) do return none
  return some real

/-- The fixed root of the resident processes' secrets: `/tmp/lake-resident-<uid>/secrets`. No setting moves it. -/
public def secretRoot : BaseIO FilePath :=
  return (← defaultPodRoot) / "secrets"

/--
The real path of `podRoot` where it lies under `sandboxTmpfsRoots`, and it, its `pod` subdirectory, `defaultPodRoot`
and `secretRoot` are private directories (`ensurePrivateDir`), each created where missing; `none` where not.
-/
public def resolvePodRoot : BaseIO (Option FilePath) := do
  let some root ← resolveDir (← podRoot) | return none
  for dir in [root / "pod", ← defaultPodRoot, ← secretRoot] do
    unless ← ensurePrivateDir dir do return none
  return some root

/--
Runs `act` holding the pod directory's `pod.lock`: an exclusive `flock` on a handle opened in append
mode, close-on-exec as Lean opens every file. The file is never removed or replaced, so every client
locks the same inode.
-/
public def withPodLock (root : FilePath) (act : IO α) : IO α := do
  let h ← IO.FS.Handle.mk (podLockFile root) .append
  h.lock
  try act finally h.unlock

/-- The prefix of the files of the process `id` in `dir`. -/
public def filesOf (dir : FilePath) (id : String) : FilePath :=
  dir / id

public def recordFile (pfx : FilePath) : FilePath := pfx.toString ++ ".json"
public def lockFile (pfx : FilePath) : FilePath := pfx.toString ++ ".lock"
public def exitFile (pfx : FilePath) : FilePath := pfx.toString ++ ".exit"

public def secretFile (root : FilePath) (id : String) : FilePath := root / id

/-- Lifecycle cleanup cannot wait on a background check or artifact carry. -/
@[inline] def removeLifecycleFile (path : FilePath) : BaseIO Unit :=
  discard <| (IO.FS.removeFile path).toBaseIO

/-- Removes the secret file of `id` in `secretRoot`, if it exists. -/
public def removeSecret (id : String) : BaseIO Unit := do
  unless id.isEmpty do
    removeLifecycleFile (secretFile (← secretRoot) id)

/-- Removes the non-secret files of a process in its directory, its record first. -/
public def removeFiles (pfx : FilePath) : BaseIO Unit := do
  for f in [recordFile pfx, lockFile pfx, exitFile pfx] do
    removeLifecycleFile f

/-- The format of the record, of the pod registry's entries and of the protocol. -/
public def format : Nat := 1

/-- A process's private record (`<id>.json`), which the process alone writes. -/
public structure Record where
  format : Nat
  id : String
  pid : Nat
  /-- Field 22 of `/proc/<pid>/stat`. -/
  startTime : Nat
  /-- The workspace root's real path. -/
  workspace : String
  keyHash : String
  lakeBuild : Array LakeBuildFile
  /-- `0` until the process listens. -/
  port : Nat
  /-- `starting` (until its admission), `idle` or `building`. -/
  state : String
  /-- The last driver's return, by the monotonic clock in milliseconds; admission before any build, 0 while starting. -/
  idleSince : Nat
  /-- The start, by the wall clock (milliseconds). -/
  startedAt : Nat
  /-- The builds that the process has served, the one it runs included. -/
  builds : Nat := 0
  /-- `LAKE_RESIDENT_MAX_BUILDS`: the process exits at the end of the keep of the build at which `builds` reaches
  it. -/
  buildCap : Nat := 0
  /-- The watch's last setup time in milliseconds (`watchSetupMs`), once the watch has been set up. -/
  watchSetupMs? : Option Nat := none
  /-- The digests of the parts of the process's key under its secret (`Key.partDigests`), from the `hello` of its first
  client of that key; a client of another key names from them what differs (`keyPartsDiff`). -/
  keyParts? : Option Json := none
  deriving Inhabited

def lakeBuildJson (files : Array LakeBuildFile) (sha256s : Array (Option String)) : Json :=
  Json.arr <| files.mapIdx fun i f =>
    match sha256s[i]?.join with
    | some sha => Json.mkObj (f.toJsonFields ++ [("sha256", Json.str sha)])
    | none => Json.mkObj f.toJsonFields

/-- The record's JSON, with the SHA-256 of each file of its Lake build where `sha256s` holds it, and its memory reading. -/
public def Record.toJson (r : Record) (sha256s : Array (Option String) := #[]) (memory : Json := Json.null) : Json :=
  Json.mkObj <| [
    ("format", Lean.toJson r.format), ("id", Json.str r.id), ("pid", Lean.toJson r.pid),
    ("startTime", Lean.toJson r.startTime), ("workspace", Json.str r.workspace),
    ("keyHash", Json.str r.keyHash), ("lakeBuild", lakeBuildJson r.lakeBuild sha256s),
    ("port", Lean.toJson r.port), ("state", Json.str r.state), ("idleSince", Lean.toJson r.idleSince),
    ("startedAt", Lean.toJson r.startedAt), ("builds", Lean.toJson r.builds), ("buildCap", Lean.toJson r.buildCap),
    ("memory", memory)
  ] ++ Json.opt "watchSetupMs" r.watchSetupMs? ++ Json.opt "keyParts" r.keyParts?

/-- Reads a record. A record of another format gives its `format`, `workspace` and `pid` alone. -/
public def Record.fromJson? (j : Json) : Except String Record := do
  let format ← j.getObjValAs? Nat "format"
  let workspace := (j.getObjValAs? String "workspace").toOption.getD ""
  let pid := (j.getObjValAs? Nat "pid").toOption.getD 0
  if format != Resident.format then
    return {(default : Record) with format, workspace, pid}
  let files ← (← j.getObjValAs? (Array Json) "lakeBuild").mapM LakeBuildFile.fromJson?
  return {
    format, workspace, pid
    id := ← j.getObjValAs? String "id"
    startTime := ← j.getObjValAs? Nat "startTime"
    keyHash := ← j.getObjValAs? String "keyHash"
    lakeBuild := files
    port := ← j.getObjValAs? Nat "port"
    state := ← j.getObjValAs? String "state"
    idleSince := (j.getObjValAs? Nat "idleSince").toOption.getD 0
    startedAt := (j.getObjValAs? Nat "startedAt").toOption.getD 0
    builds := (j.getObjValAs? Nat "builds").toOption.getD 0
    buildCap := (j.getObjValAs? Nat "buildCap").toOption.getD 0
    watchSetupMs? := (j.getObjValAs? Nat "watchSetupMs").toOption
    keyParts? := (j.getObjVal? "keyParts").toOption
  }

/-- Writes a record by a new file that replaces it. -/
public def writeRecord (pfx : FilePath) (json : Json) : IO Unit :=
  writeFileAtomic (recordFile pfx) json.compress

/-- The JSON of `file`; `none` where it is missing or does not parse. -/
def readJson? (file : FilePath) : BaseIO (Option Json) := do
  let .ok text ← (IO.FS.readFile file).toBaseIO | return none
  return (Json.parse text).toOption

/-- Reads the record of `pfx`; `none` where it is missing or does not parse. -/
public def readRecord? (pfx : FilePath) : BaseIO (Option Record) := do
  let some json ← readJson? (recordFile pfx) | return none
  return (Record.fromJson? json).toOption

/-- Whether `s` is an id: 32 lower-case hexadecimal digits. -/
def isId (s : String) : Bool :=
  s.length == 32 && s.all fun c => c.isDigit || ('a' ≤ c && c ≤ 'f')

/-- What `/proc/<pid>/stat` gives of a process. -/
public structure ProcInfo where
  /-- Field 3: `R`, `S`, `Z`, …. -/
  state : String
  /-- Field 4. -/
  ppid : Nat
  /-- Field 22. -/
  startTime : Nat

/-- The process `pid`'s `/proc/<pid>/stat`, or `none` where it does not exist. -/
public def procInfo? (pid : Nat) : BaseIO (Option ProcInfo) := do
  let .ok text ← (IO.FS.readFile s!"/proc/{pid}/stat").toBaseIO | return none
  -- The command (field 2) may hold spaces and parentheses: the fields after its last `)`
  let some rest := (text.splitOn ")").getLast? | return none
  let fields := (rest.trimAscii.toString.splitOn " ").filter (!·.isEmpty) |>.toArray
  let some state := fields[0]? | return none
  let some ppid := fields[1]?.bind (·.toNat?) | return none
  let some startTime := fields[19]?.bind (·.toNat?) | return none
  return some {state, ppid, startTime}

/--
This process's pid as `/proc` names it: the target of `/proc/self`, which names the process in its
own pid namespace also where `getpid` gives another value (as under a preload that replaces it);
`IO.Process.getPID` where `/proc/self` cannot be read.
-/
public def selfPid : BaseIO Nat := do
  if let .ok path ← (IO.FS.realPath "/proc/self").toBaseIO then
    if let some pid := path.fileName.bind (·.toNat?) then return pid
  return (← IO.Process.getPID).toNat

/-- Whether the process `pid` runs with start time `startTime`, and is not a zombie. -/
public def runsAs (pid startTime : Nat) : BaseIO Bool := do
  if pid == 0 then return false
  let some info ← procInfo? pid | return false
  return info.startTime == startTime && info.state != "Z" && info.state != "X"

/-- Whether the process `pid` exists, with start time `startTime`, as a zombie or not. -/
def existsAs (pid startTime : Nat) : BaseIO Bool := do
  let some info ← procInfo? pid | return false
  return info.startTime == startTime

/-- A process by its identity: its pid and its start time (field 22 of `/proc/<pid>/stat`). -/
public structure ProcId where
  pid : Nat
  startTime : Nat
  deriving BEq, Inhabited

public def ProcId.toJson (p : ProcId) : Json :=
  Json.mkObj [("pid", Lean.toJson p.pid), ("startTime", Lean.toJson p.startTime)]

public def ProcId.fromJson? (j : Json) : Except String ProcId := do
  return {pid := ← j.getObjValAs? Nat "pid", startTime := ← j.getObjValAs? Nat "startTime"}

/-- Whether the process runs, with its start time, and is not a zombie. -/
public def ProcId.runs (p : ProcId) : BaseIO Bool :=
  runsAs p.pid p.startTime

/--
Sends the signal number `sig` to the process `pid`, or with `group` to the process group `pid`. The
caller checks the identity of what it signals.
-/
public def signal (pid : Nat) (sig : String) (group := false) : BaseIO Unit := do
  let target := if group then s!"-{pid}" else toString pid
  let child? ← (spawnProc (inheritBuildLock := false) {
    cmd := "/bin/sh", args := #["-c", "kill -\"$1\" \"$2\"", "sh", sig, target]
    stdin := .null, stdout := .null, stderr := .null
  }).toBaseIO
  if let .ok child := child? then discard <| child.wait.toBaseIO

/-- Whether the arguments `args` of a process hold `resident serve --id <id>`: the resident process
`id`, or its start shell. -/
def runsServe (id : String) (args : List String) : Bool :=
  (List.range args.length).any fun i => (args.drop i).take 4 == ["resident", "serve", "--id", id]

/--
The pids of the processes whose arguments (the NUL-separated `/proc/<pid>/cmdline`) run the
resident process `id`: the process and its start shell, whatever identities an entry recorded. A
zombie has no arguments.
-/
public def serveProcs (id : String) : BaseIO (Array Nat) := do
  let .ok entries ← (FilePath.mk "/proc").readDir.toBaseIO | return #[]
  let nul := String.singleton (Char.ofNat 0)
  let mut pids : Array Nat := #[]
  for entry in entries do
    let some pid := entry.fileName.toNat? | continue
    let .ok bytes ← (IO.FS.readBinFile s!"/proc/{pid}/cmdline").toBaseIO | continue
    let some text := String.fromUTF8? bytes | continue
    if runsServe id (text.splitOn nul) then pids := pids.push pid
  return pids

/-- Runs `check` every `step` milliseconds until it gives a value, for up to `ms` milliseconds. -/
public def pollFor (ms step : Nat) (check : BaseIO (Option α)) : BaseIO (Option α) := do
  let deadline := (← IO.monoMsNow) + ms
  repeat
    if let some a ← check then return some a
    if (← IO.monoMsNow) ≥ deadline then return none
    IO.sleep step.toUInt32
  return none

/-- Waits up to `ms` milliseconds until the process `pid` with start time `startTime` is gone (reaped). -/
public def waitGone (pid startTime ms : Nat) : BaseIO Bool := do
  let gone ← pollFor ms 20 do
    return if (← existsAs pid startTime) then none else some ()
  return gone.isSome

/-- Waits up to `ms` milliseconds for the exit status that the shell of the process `pfx` writes. -/
public def waitExitStatus (pfx : FilePath) (ms : Nat) : BaseIO (Option Nat) :=
  pollFor ms 20 do
    let .ok text ← (IO.FS.readFile (exitFile pfx)).toBaseIO | return none
    return text.trimAscii.toNat?

/-- Whether a process holds the lock `<id>.lock` of `pfx`. -/
public def lockHeld (pfx : FilePath) : BaseIO Bool := do
  let .ok h ← (IO.FS.Handle.mk (lockFile pfx) .read).toBaseIO | return false
  match ← h.tryLock.toBaseIO with
  | .ok true => discard <| h.unlock.toBaseIO; return false
  | .ok false => return true
  | .error _ => return false

/--
An entry of the pod registry (`<podRoot>/pod/<id>.json`): one occupied slot. Clients write it under
`pod.lock`; the process only reads it. Its identities never change once written, so that a client
can prove the exit of the process where its private directory is gone. It holds no secret.
-/
public structure PodRecord where
  format : Nat
  id : String
  /-- `reserved` (a client starts the process), `admitted` (the process serves builds) or `retiring`
  (a client stops it, or waits for its exit). -/
  phase : String
  /-- The real path of the process's private directory. -/
  dir : String
  /-- The path of its private record, `<dir>/<id>.json`. -/
  record : String
  /-- The workspace and key that the process serves. -/
  workspace : String
  keyHash : String
  lakeBuild : Array LakeBuildFile
  /-- The client that reserved the slot. -/
  client : ProcId
  /-- The end of the start, by the monotonic clock (milliseconds): the reserving client's start
  timeout, which every client reads instead of its own. -/
  deadline : Nat
  /-- The start's shell, the leader of the session and process group of the process. -/
  shell? : Option ProcId := none
  /-- The resident process, from its admission. -/
  server? : Option ProcId := none
  deriving Inhabited

/-- An optional identity of an entry: its object, or `null`. -/
def procJson : Option ProcId → Json
  | some p => p.toJson
  | none => Json.null

/-- The optional identity `name` of an entry's JSON `j`: `none` where it is `null` or missing. -/
def procOfJson? (j : Json) (name : String) : Except String (Option ProcId) :=
  match j.getObjVal? name with
  | .ok .null | .error _ => pure none
  | .ok v => some <$> ProcId.fromJson? v

public def PodRecord.toJson (r : PodRecord) : Json :=
  Json.mkObj [
    ("format", Lean.toJson r.format), ("id", Json.str r.id), ("phase", Json.str r.phase),
    ("dir", Json.str r.dir), ("record", Json.str r.record), ("workspace", Json.str r.workspace),
    ("keyHash", Json.str r.keyHash), ("lakeBuild", lakeBuildJson r.lakeBuild #[]),
    ("client", r.client.toJson), ("deadline", Lean.toJson r.deadline),
    ("shell", procJson r.shell?), ("server", procJson r.server?)
  ]

public def PodRecord.fromJson? (j : Json) : Except String PodRecord := do
  let format ← j.getObjValAs? Nat "format"
  unless format == Resident.format do throw s!"an entry of format {format}"
  return {
    format
    id := ← j.getObjValAs? String "id"
    phase := ← j.getObjValAs? String "phase"
    dir := ← j.getObjValAs? String "dir"
    record := ← j.getObjValAs? String "record"
    workspace := ← j.getObjValAs? String "workspace"
    keyHash := ← j.getObjValAs? String "keyHash"
    lakeBuild := ← (← j.getObjValAs? (Array Json) "lakeBuild").mapM LakeBuildFile.fromJson?
    client := ← ProcId.fromJson? (← j.getObjVal? "client")
    deadline := ← j.getObjValAs? Nat "deadline"
    shell? := ← procOfJson? j "shell"
    server? := ← procOfJson? j "server"
  }

public def PodRecord.pfx (r : PodRecord) : FilePath :=
  FilePath.mk r.dir / r.id

/-- Writes the pod-wide record of `id` in `root`. -/
public def writePodRecord (root : FilePath) (id : String) (json : Json) : IO Unit :=
  writeFileAtomic (podRecordFile root id) json.compress

/-- Removes the pod-wide record of `id` in `root`, if it exists. -/
public def removePodRecord (root : FilePath) (id : String) : BaseIO Unit :=
  removeLifecycleFile (podRecordFile root id)

/-- Reads the pod-wide record of `id` in `root`; `none` where it is missing or does not parse. -/
public def readPodRecord? (root : FilePath) (id : String) : BaseIO (Option PodRecord) := do
  let some json ← readJson? (podRecordFile root id) | return none
  return (PodRecord.fromJson? json).toOption

/--
Whether the entry `id`, which is not of this shape (`readPodRecord?` gives `none`), names by a `pid`
and a `startTime` of its own a process that runs: the entry of a Lake build that wrote the process's
record into the registry.
-/
public def foreignEntryRuns (root : FilePath) (id : String) : BaseIO Bool := do
  let some json ← readJson? (podRecordFile root id) | return false
  let .ok proc := ProcId.fromJson? json | return false
  proc.runs

/-- Every pod-wide record in `root`'s `pod` directory, by id (`none` where it does not parse). -/
public def listPodRecords (root : FilePath) : BaseIO (Array (String × Option PodRecord)) := do
  let .ok entries ← (root / "pod").readDir.toBaseIO | return #[]
  let mut records := #[]
  for entry in entries do
    let name := entry.fileName
    unless name.endsWith ".json" do continue
    let id := (name.dropEnd 5).toString
    unless isId id do continue
    records := records.push (id, ← readPodRecord? root id)
  return records

/-- Whether the resident process of entry `e` runs. -/
public def PodRecord.serverRuns (e : PodRecord) : BaseIO Bool := do
  match e.server? with
  | some s => s.runs
  | none => return false

/--
Whether every process of entry `e` has exited and released `<id>.lock`: its resident process and
its start shell by their recorded identities, and each process whose arguments run `<id>`
(`serveProcs`: the process before a client recorded its identity). A missing lock file proves
nothing alone: the identities do.
-/
public def PodRecord.gone (e : PodRecord) : BaseIO Bool := do
  if ← e.serverRuns then return false
  if let some sh := e.shell? then
    if ← sh.runs then return false
  unless (← serveProcs e.id).isEmpty do return false
  return !(← lockHeld e.pfx)

/--
Sends the signal number `sig` to the resident process of entry `e` while it runs with its recorded
identity, so that its start shell records its exit status. With `group`, or for a `SIGKILL` where no
such process runs, the signal goes to the start's process group while its shell runs with its
identity, else to each process whose arguments run `<id>`.
-/
public def PodRecord.stop (e : PodRecord) (sig : String) (group := false) : BaseIO Unit := do
  unless group do
    if let some s := e.server? then
      if ← s.runs then
        signal s.pid sig
        return
    unless sig == "9" do return
  if let some sh := e.shell? then
    if ← sh.runs then
      signal sh.pid sig (group := true)
      return
  for pid in ← serveProcs e.id do signal pid sig

/-- Frees the slot of entry `e`, whose processes have exited: removes its private files, its secret,
and last its pod entry. -/
public def PodRecord.reap (e : PodRecord) (root : FilePath) : BaseIO Unit := do
  removeFiles e.pfx
  removeSecret e.id
  removePodRecord root e.id

/-- Lower-case hexadecimal encoding of `bytes`. -/
public def hexBytes (bytes : ByteArray) : String :=
  bytes.foldl (init := "") fun s b => s ++ hexByte b
where
  hexByte (b : UInt8) : String :=
    let digit (n : Nat) : Char := if n < 10 then Char.ofNat (48 + n) else Char.ofNat (87 + n)
    String.ofList [digit (b.toNat / 16), digit (b.toNat % 16)]

/-- A new id: 16 random bytes in hexadecimal. -/
public def newId : IO String := do
  return hexBytes (← IO.getRandomBytes 16)

/-- Appends `line` to the client log `log`; a failure changes nothing else. -/
public def appendLogLine (log : FilePath) (line : Json) : BaseIO Unit :=
  discard <| (show IO Unit from do
    let h ← IO.FS.Handle.mk log .append
    h.putStr (line.compress ++ "\n")
    h.flush).toBaseIO

/--
The client log: `LAKE_RESIDENT_LOG`, else `clients.log` of `dir?`, the directory where `resolveDir` accepted it. A
directory that it refuses gets no line: another user may have made it and planted a link there.
-/
public def Settings.logFile? (s : Settings) (dir? : Option FilePath) : Option FilePath :=
  s.log? <|> dir?.map (· / "clients.log")

/-- The watch's fields of a build's line: its `watch` value (`off`, `unavailable`, `on`, or the reason of the build's
fallback) and its counts of modules and keys. The `exit` frame carries them to the client. -/
public structure WatchLine where
  watch : String := "off"
  keepStopped : Bool := false
  reusedModules : Nat := 0
  checkedModules : Nat := 0
  targetModules : Nat := 0
  refetchedKeys : Nat := 0
  deriving Inhabited

public def WatchLine.toJsonFields (w : WatchLine) : List (String × Json) :=
  [("watch", Json.str w.watch), ("reusedModules", Lean.toJson w.reusedModules),
    ("checkedModules", Lean.toJson w.checkedModules), ("targetModules", Lean.toJson w.targetModules),
    ("refetchedKeys", Lean.toJson w.refetchedKeys), ("keepStopped", Lean.toJson w.keepStopped)]

/-- The watch's fields of a JSON object (an `exit` frame), each missing one as its default. -/
public def WatchLine.ofJson (j : Json) : WatchLine :=
  let n (k : String) := (j.getObjValAs? Nat k).toOption.getD 0
  {watch := (j.getObjValAs? String "watch").toOption.getD "off", reusedModules := n "reusedModules",
   checkedModules := n "checkedModules", targetModules := n "targetModules", refetchedKeys := n "refetchedKeys",
   keepStopped := (j.getObjValAs? Bool "keepStopped").toOption.getD false}

/-- One line of the client log. -/
public structure LogLine where
  atMs : Nat
  clientPid : Nat
  workspace : String
  args : List String
  handled : String
  builderPid : Nat
  reason? : Option String
  newProcess : Bool := false
  reloaded : Bool := false
  /-- The process's imports of Lake's configuration environment in its life, after this build. -/
  configImports : Nat := 0
  /-- Where an old process handed this build over before its load (`configImport`): its imports. -/
  handoverImports? : Option Nat := none
  /-- Whether this build's load imported again, which the process's check should have handed over. -/
  missedHandover : Bool := false
  /-- The process's `VmHWM` at the build's `exit` frame, in KiB, where the process ends after the build. -/
  peakKiB? : Option Nat := none
  /-- The watch's fields: `watch: off` and no count where the build ran here. -/
  watch : WatchLine := {}
  exit : Nat
  ms : Nat
  /-- Each process that the client retired before this build: its entry, its process, the signal sent and why
  (`retire`). -/
  retired : Array Json := #[]

/-- The `retired` field of a client log line: each process that the client retired before its build, with why
(`retire`); none where it retired none. -/
public def retiredFields (retired : Array Json) : List (String × Json) :=
  if retired.isEmpty then [] else [("retired", Json.arr retired)]

public def LogLine.toJson (l : LogLine) : Json :=
  Json.mkObj <| [
    ("at", Lean.toJson l.atMs), ("clientPid", Lean.toJson l.clientPid), ("workspace", Json.str l.workspace),
    ("args", Json.arr (l.args.toArray.map Json.str)), ("handled", Json.str l.handled),
    ("builderPid", Lean.toJson l.builderPid),
    ("reason", Lean.toJson l.reason?),
    ("newProcess", Lean.toJson l.newProcess), ("reloaded", Lean.toJson l.reloaded),
    ("configImports", Lean.toJson l.configImports),
    ("handover", Lean.toJson (l.handoverImports?.map fun _ => "configImport")),
    ("handoverImports", Lean.toJson l.handoverImports?), ("missedHandover", Lean.toJson l.missedHandover),
    ("peakKiB", Lean.toJson l.peakKiB?)] ++ l.watch.toJsonFields ++
    [("exit", Lean.toJson l.exit), ("ms", Lean.toJson l.ms)] ++ retiredFields l.retired

end Lake.Resident
