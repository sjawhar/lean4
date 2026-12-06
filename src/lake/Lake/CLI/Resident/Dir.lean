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
import Std.Internal.UV.System
import Std.Time.DateTime.Timestamp
import Init.Data.String.Legacy
import Init.Data.String.TakeDrop
import Init.Data.String.Search
import Init.While

/-! # The directory of the resident Lake processes, their settings and their records

The private directory holds only non-secret files of a process of id `<id>`: `<id>.json`, its
endpoint and state record; `<id>.lock`, held for its life; `<id>.exit`, written by its parent
shell; and `clients.log`, the default client log. The pod directory (`podRoot`) holds `pod.lock`
and `pod/<id>.json` for pod-wide admission. Each process's secret cookie lives at the fixed root
`secretRoot` (`/tmp/lake-resident-<uid>/secrets/<id>`, mode 0600), covered by the check sandbox's
final `--tmpfs` mount.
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

def envNat? (name : String) : BaseIO (Option Nat) := do
  return (← IO.getEnv name).bind (·.trimAscii.toNat?)

/-- The default pod-wide root when `LAKE_RESIDENT_POD_DIR` is unset: `/tmp/lake-resident-<uid>`. -/
public def defaultPodRoot : BaseIO FilePath := do
  match ← Std.Internal.UV.System.osGetPasswd.toBaseIO with
  | .ok {uid := some uid, ..} => return s!"/tmp/lake-resident-{uid}"
  | _ => return "/tmp/lake-resident"

/--
The one pod-wide root for `pod.lock` and `pod/<id>.json`: `LAKE_RESIDENT_POD_DIR`, else
`defaultPodRoot` (`/tmp/lake-resident-<uid>`). Every reader and writer of the pod lock and pod
records uses this.
-/
public def podRoot : BaseIO FilePath := do
  if let some dir ← IO.getEnv "LAKE_RESIDENT_POD_DIR" then
    unless dir.isEmpty do return FilePath.mk dir
  defaultPodRoot

public def podLockFile (root : FilePath) : FilePath := root / "pod.lock"
public def podRecordFile (root : FilePath) (id : String) : FilePath := root / "pod" / (id ++ ".json")

/-- The directory when `LAKE_RESIDENT_DIR` is unset: `$XDG_RUNTIME_DIR/lake-resident`, else `defaultPodRoot`. -/
public def defaultDir : BaseIO FilePath := do
  if let some run ← IO.getEnv "XDG_RUNTIME_DIR" then
    unless run.isEmpty do return FilePath.mk run / "lake-resident"
  defaultPodRoot

/-- The settings of the resident process (each a `LAKE_RESIDENT*` variable; unset means the default). -/
public structure Settings where
  /-- `LAKE_RESIDENT`: `0` turns the process off. -/
  on : Bool
  /-- `LAKE_RESIDENT_SANDBOX`: set by Lake's check sandbox alone. -/
  sandbox : Bool
  /-- `LAKE_RESIDENT_DIR`, else `defaultDir`. -/
  dir : FilePath
  /-- `LAKE_RESIDENT_IDLE`: seconds with no build before the process exits. -/
  idleSecs : Nat
  /-- `LAKE_RESIDENT_POD_MAX`: the processes the directory may hold. -/
  podMax : Nat
  /-- `LAKE_RESIDENT_LOG`: the client log. -/
  log? : Option FilePath
  /-- `LAKE_RESIDENT_START_TIMEOUT`: seconds a client waits for a new process's record. -/
  startTimeoutSecs : Nat
  /-- `LAKE_RESIDENT_START_DELAY_MS`: milliseconds a new process waits before its first record. -/
  startDelayMs : Nat

public def defaultIdleSecs : Nat := 1800
public def defaultPodMax : Nat := 1
public def defaultStartTimeoutSecs : Nat := 10

public def Settings.read : BaseIO Settings := do
  let dir ← match ← IO.getEnv "LAKE_RESIDENT_DIR" with
    | some dir => if dir.isEmpty then defaultDir else pure (FilePath.mk dir)
    | none => defaultDir
  return {
    on := (← IO.getEnv "LAKE_RESIDENT") != some "0"
    sandbox := (← IO.getEnv "LAKE_RESIDENT_SANDBOX") == some "1"
    dir
    idleSecs := (← envNat? "LAKE_RESIDENT_IDLE").getD defaultIdleSecs
    podMax := max 1 ((← envNat? "LAKE_RESIDENT_POD_MAX").getD defaultPodMax)
    log? := (← IO.getEnv "LAKE_RESIDENT_LOG").filter (!·.isEmpty) |>.map FilePath.mk
    startTimeoutSecs := (← envNat? "LAKE_RESIDENT_START_TIMEOUT").getD defaultStartTimeoutSecs
    startDelayMs := (← envNat? "LAKE_RESIDENT_START_DELAY_MS").getD 0
  }

/-- The file of the memory limit when `LAKE_RESIDENT_MEMLIMIT` is unset: cgroup v1's, else cgroup v2's. -/
def defaultMemLimit : BaseIO String := do
  let v1 := "/sys/fs/cgroup/memory/memory.limit_in_bytes"
  if ← FilePath.pathExists v1 then return v1 else return "/sys/fs/cgroup/memory.max"

/-- The lines of `lake resident config`: each setting, its value and where it comes from. -/
public def configLines : BaseIO (Array String) := do
  let dir ← match ← IO.getEnv "LAKE_RESIDENT_DIR" with
    | some dir => pure (FilePath.mk dir)
    | none => defaultDir
  let defaults : Array (String × String) := #[
    ("LAKE_RESIDENT", "1"),
    ("LAKE_RESIDENT_DIR", (← defaultDir).toString),
    ("LAKE_RESIDENT_IDLE", toString defaultIdleSecs),
    ("LAKE_RESIDENT_POD_MAX", toString defaultPodMax),
    ("LAKE_RESIDENT_POD_DIR", (← defaultPodRoot).toString),
    ("LAKE_RESIDENT_MEMORY_SHARE", ""),
    ("LAKE_RESIDENT_GUARD_PERCENT", "75"),
    ("LAKE_RESIDENT_MEMORY_MARGIN", "1073741824"),
    ("LAKE_RESIDENT_MEMINFO", "/proc/meminfo"),
    ("LAKE_RESIDENT_MEMLIMIT", ← defaultMemLimit),
    ("LAKE_RESIDENT_LOG", (dir / "clients.log").toString),
    ("LAKE_RESIDENT_START_TIMEOUT", toString defaultStartTimeoutSecs),
    ("LAKE_RESIDENT_START_DELAY_MS", "0"),
    ("LAKE_RESIDENT_ENV_IGNORE", ""),
    ("LAKE_RESIDENT_SANDBOX", "")
  ]
  defaults.mapM fun (name, dflt) => do
    match ← IO.getEnv name with
    | some value => return s!"{name}={value} (environment)"
    | none => return s!"{name}={dflt} (default)"

/--
The real path of the directory `dir`, created with mode `0700` where it does not exist, where it lies
under `sandboxTmpfsRoots`; `none` where it does not (the process is then off for the client).
-/
public def resolveDir (dir : FilePath) : BaseIO (Option FilePath) := do
  let abs? : Option FilePath ← if dir.isAbsolute then pure (some dir) else
    return (← IO.currentDir.toBaseIO).toOption.map (· / dir)
  let some abs := abs? | return none
  -- The real path of the nearest directory that exists, with the missing components after it
  let rec real (d : FilePath) (rest : List String) (fuel : Nat) : BaseIO (Option FilePath) := do
    match ← (IO.FS.realPath d).toBaseIO with
    | .ok r => return some (rest.foldl (fun acc (seg : String) => acc / FilePath.mk seg) r)
    | .error _ =>
      match fuel, d.parent, d.fileName with
      | fuel + 1, some p, some name => real p (name :: rest) fuel
      | _, _, _ => return none
  let some path ← real abs [] 64 | return none
  unless isCovered path do return none
  unless ← path.isDir do
    if (← (IO.FS.createDirAll path).toBaseIO) matches .error _ then return none
    discard <| (IO.setAccessRights path {user := {read := true, write := true, execution := true}}).toBaseIO
  return some path

/--
The real path of `podRoot`, created with its `pod` subdirectory (mode `0700`) where missing, where
it lies under `sandboxTmpfsRoots`; `none` where it does not.
-/
public def resolvePodRoot : BaseIO (Option FilePath) := do
  let some root ← resolveDir (← podRoot) | return none
  let reg := root / "pod"
  unless ← reg.isDir do
    if (← (IO.FS.createDirAll reg).toBaseIO) matches .error _ then return none
    discard <| (IO.setAccessRights reg {user := {read := true, write := true, execution := true}}).toBaseIO
  return some root

/-- The prefix of the files of the process `id` in `dir`. -/
public def filesOf (dir : FilePath) (id : String) : FilePath :=
  dir / id

public def recordFile (pfx : FilePath) : FilePath := pfx.toString ++ ".json"
public def lockFile (pfx : FilePath) : FilePath := pfx.toString ++ ".lock"
public def exitFile (pfx : FilePath) : FilePath := pfx.toString ++ ".exit"

/-- The fixed root of the resident processes' secrets: `/tmp/lake-resident-<uid>/secrets`. No setting moves it. -/
public def secretRoot : BaseIO FilePath :=
  return (← defaultPodRoot) / "secrets"

/-- Creates `/tmp/lake-resident-<uid>` and `/tmp/lake-resident-<uid>/secrets` (mode `0700`) where missing. -/
public def ensureSecretRoot : IO FilePath := do
  let base ← defaultPodRoot
  let root := base / "secrets"
  for d in [base, root] do
    unless ← d.isDir do IO.FS.createDirAll d
    discard <| (IO.setAccessRights d {user := {read := true, write := true, execution := true}}).toBaseIO
  return root

public def secretFile (root : FilePath) (id : String) : FilePath := root / id

/-- Removes the secret file of `id` in `secretRoot`, if it exists. -/
public def removeSecret (id : String) : BaseIO Unit := do
  unless id.isEmpty do
    discard <| (removeFileIfExists (secretFile (← secretRoot) id)).toBaseIO

/-- Removes the non-secret files of a process in its directory. -/
public def removeFiles (pfx : FilePath) : BaseIO Unit := do
  for f in [recordFile pfx, lockFile pfx, exitFile pfx] do
    discard <| (removeFileIfExists f).toBaseIO

/-- The format of the record and of the protocol. -/
public def format : Nat := 1

/-- A process's record (`<id>.json`). -/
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
  port : Nat
  /-- `starting`, `idle`, `building` or `exiting`. -/
  state : String
  /-- The end of the last build, by the monotonic clock (milliseconds). -/
  idleSince : Nat
  /-- The start, by the wall clock (milliseconds). -/
  startedAt : Nat
  deriving Inhabited

def lakeBuildJson (files : Array LakeBuildFile) (sha256s : Array (Option String)) : Json :=
  Json.arr <| files.mapIdx fun i f =>
    match sha256s[i]?.join with
    | some sha => Json.mkObj (f.toJsonFields ++ [("sha256", Json.str sha)])
    | none => Json.mkObj f.toJsonFields

/-- The record's JSON, with the SHA-256 of each file of its Lake build where `sha256s` holds it, and its memory reading. -/
public def Record.toJson (r : Record) (sha256s : Array (Option String) := #[]) (memory : Json := Json.null) : Json :=
  Json.mkObj [
    ("format", Lean.toJson r.format), ("id", Json.str r.id), ("pid", Lean.toJson r.pid),
    ("startTime", Lean.toJson r.startTime), ("workspace", Json.str r.workspace),
    ("keyHash", Json.str r.keyHash), ("lakeBuild", lakeBuildJson r.lakeBuild sha256s),
    ("port", Lean.toJson r.port), ("state", Json.str r.state), ("idleSince", Lean.toJson r.idleSince),
    ("startedAt", Lean.toJson r.startedAt), ("memory", memory)
  ]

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
  }

/-- Writes a record by a new file that replaces it. -/
public def writeRecord (pfx : FilePath) (json : Json) : IO Unit :=
  writeFileAtomic (recordFile pfx) json.compress

/-- Reads the record of `pfx`; `none` where it is missing or does not parse. -/
public def readRecord? (pfx : FilePath) : BaseIO (Option Record) := do
  let .ok text ← (IO.FS.readFile (recordFile pfx)).toBaseIO | return none
  let .ok json := Json.parse text | return none
  return (Record.fromJson? json).toOption

/-- Whether `s` is an id: 32 lower-case hexadecimal digits. -/
def isId (s : String) : Bool :=
  s.length == 32 && s.all fun c => c.isDigit || ('a' ≤ c && c ≤ 'f')

/-- The prefix of each process's files in `dir` that has a record, with the record (`none` where it does not parse). -/
public def listRecords (dir : FilePath) : BaseIO (Array (FilePath × Option Record)) := do
  let .ok entries ← dir.readDir.toBaseIO | return #[]
  let mut records := #[]
  for entry in entries do
    let name := entry.fileName
    unless name.endsWith ".json" do continue
    let id := (name.dropEnd 5).toString
    unless isId id do continue
    let pfx := dir / id
    records := records.push (pfx, ← readRecord? pfx)
  return records

/-- A process's pod-wide record (`<podRoot>/pod/<id>.json`), holding no secret. -/
public structure PodRecord where
  format : Nat
  id : String
  pid : Nat
  startTime : Nat
  /-- The process's own directory (`<dir>`), which holds `<id>.lock` and `<id>.json`. -/
  dir : String
  port : Nat
  state : String
  idleSince : Nat
  workspace : String
  lakeBuild : Array LakeBuildFile
  deriving Inhabited

public def Record.toPodRecord (r : Record) (dir : FilePath) : PodRecord := {
  format := r.format, id := r.id, pid := r.pid, startTime := r.startTime, dir := dir.toString
  port := r.port, state := r.state, idleSince := r.idleSince, workspace := r.workspace
  lakeBuild := r.lakeBuild
}

public def PodRecord.toJson (r : PodRecord) (sha256s : Array (Option String) := #[]) : Json :=
  Json.mkObj [
    ("format", Lean.toJson r.format), ("id", Json.str r.id), ("pid", Lean.toJson r.pid),
    ("startTime", Lean.toJson r.startTime), ("dir", Json.str r.dir), ("port", Lean.toJson r.port),
    ("state", Json.str r.state), ("idleSince", Lean.toJson r.idleSince),
    ("workspace", Json.str r.workspace), ("lakeBuild", lakeBuildJson r.lakeBuild sha256s)
  ]

public def PodRecord.fromJson? (j : Json) : Except String PodRecord := do
  let format ← j.getObjValAs? Nat "format"
  let id := (j.getObjValAs? String "id").toOption.getD ""
  let pid := (j.getObjValAs? Nat "pid").toOption.getD 0
  let dir := (j.getObjValAs? String "dir").toOption.getD ""
  if format != Resident.format then
    return {(default : PodRecord) with format, id, pid, dir}
  let files ← (← j.getObjValAs? (Array Json) "lakeBuild").mapM LakeBuildFile.fromJson?
  return {
    format, id, pid, dir
    startTime := ← j.getObjValAs? Nat "startTime"
    port := ← j.getObjValAs? Nat "port"
    state := ← j.getObjValAs? String "state"
    idleSince := (j.getObjValAs? Nat "idleSince").toOption.getD 0
    workspace := ← j.getObjValAs? String "workspace"
    lakeBuild := files
  }

public def PodRecord.pfx (r : PodRecord) : FilePath :=
  FilePath.mk r.dir / r.id

/-- Writes the pod-wide record of `id` in `root`. -/
public def writePodRecord (root : FilePath) (id : String) (json : Json) : IO Unit :=
  writeFileAtomic (podRecordFile root id) json.compress

/-- Removes the pod-wide record of `id` in `root`, if it exists. -/
public def removePodRecord (root : FilePath) (id : String) : BaseIO Unit :=
  discard <| (removeFileIfExists (podRecordFile root id)).toBaseIO

/-- Reads the pod-wide record of `id` in `root`; `none` where it is missing or does not parse. -/
public def readPodRecord? (root : FilePath) (id : String) : BaseIO (Option PodRecord) := do
  let .ok text ← (IO.FS.readFile (podRecordFile root id)).toBaseIO | return none
  let .ok json := Json.parse text | return none
  return (PodRecord.fromJson? json).toOption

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

/-- Whether the process `pid` runs with start time `startTime`, and is not a zombie. -/
public def runsAs (pid startTime : Nat) : BaseIO Bool := do
  if pid == 0 then return false
  let some info ← procInfo? pid | return false
  return info.startTime == startTime && info.state != "Z" && info.state != "X"

/-- Whether the process `pid` exists, with start time `startTime`, as a zombie or not. -/
def existsAs (pid startTime : Nat) : BaseIO Bool := do
  let some info ← procInfo? pid | return false
  return info.startTime == startTime

/-- Sends the signal number `sig` to the process `pid`. -/
public def signal (pid : Nat) (sig : String) : BaseIO Unit := do
  let child? ← (spawnProc (inheritBuildLock := false) {
    cmd := "/bin/sh", args := #["-c", "kill -\"$1\" \"$2\"", "sh", sig, toString pid]
    stdin := .null, stdout := .null, stderr := .null
  }).toBaseIO
  if let .ok child := child? then discard <| child.wait.toBaseIO

/-- Waits up to `ms` milliseconds until the process `pid` with start time `startTime` is gone (reaped). -/
public def waitGone (pid startTime ms : Nat) : BaseIO Bool := do
  let deadline := (← IO.monoMsNow) + ms
  repeat
    unless ← existsAs pid startTime do return true
    if (← IO.monoMsNow) ≥ deadline then return false
    IO.sleep 20
  return false

/-- Waits up to `ms` milliseconds for the exit status that the shell of the process `pfx` writes. -/
public def waitExitStatus (pfx : FilePath) (ms : Nat) : BaseIO (Option Nat) := do
  let deadline := (← IO.monoMsNow) + ms
  repeat
    if let .ok text ← (IO.FS.readFile (exitFile pfx)).toBaseIO then
      if let some status := text.trimAscii.toNat? then return some status
    if (← IO.monoMsNow) ≥ deadline then return none
    IO.sleep 20
  return none

/-- Whether a process holds the lock `<id>.lock` of `pfx`. -/
public def lockHeld (pfx : FilePath) : BaseIO Bool := do
  let .ok h ← (IO.FS.Handle.mk (lockFile pfx) .read).toBaseIO | return false
  match ← h.tryLock.toBaseIO with
  | .ok true => discard <| h.unlock.toBaseIO; return false
  | .ok false => return true
  | .error _ => return false

/-- Appends `line` to the client log `log`; a failure changes nothing else. -/
public def appendLogLine (log : FilePath) (line : Json) : BaseIO Unit :=
  discard <| (show IO Unit from do
    let h ← IO.FS.Handle.mk log .append
    h.putStr (line.compress ++ "\n")
    h.flush).toBaseIO

/-- The client log: `LAKE_RESIDENT_LOG`, else `clients.log` of the directory. -/
public def Settings.logFile (s : Settings) (dir? : Option FilePath := none) : FilePath :=
  s.log?.getD ((dir?.getD s.dir) / "clients.log")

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
  keptModules : Nat := 0
  exit : Nat
  ms : Nat

public def LogLine.toJson (l : LogLine) : Json :=
  Json.mkObj [
    ("at", Lean.toJson l.atMs), ("clientPid", Lean.toJson l.clientPid), ("workspace", Json.str l.workspace),
    ("args", Json.arr (l.args.toArray.map Json.str)), ("handled", Json.str l.handled),
    ("builderPid", Lean.toJson l.builderPid),
    ("reason", match l.reason? with | some r => Json.str r | none => Json.null),
    ("newProcess", Lean.toJson l.newProcess), ("reloaded", Lean.toJson l.reloaded),
    ("keptModules", Lean.toJson l.keptModules), ("exit", Lean.toJson l.exit), ("ms", Lean.toJson l.ms)
  ]

end Lake.Resident
