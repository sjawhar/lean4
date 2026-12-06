/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.CLI.Resident.Dir
import Lake.CLI.Resident.Protocol
import Lake.Build.Claim
import Lake.Util.Proc
import Lake.Util.IO
import Std.Internal.UV.System
import Init.Data.String.Legacy
import Init.Data.String.TakeDrop
import Init.Data.String.Iterate
import Init.Data.Array.QSort
import Init.While

/-! # The `lake build` client of the resident Lake process

The client finds or starts the resident process of its workspace and key, sends it the build, writes
what it sends to its own standard output and error, and exits with the build's status. Where a rule
sends a build to "build as today", it runs today's Lake code in its own process. Each `lake build`
appends one line to the client log, whichever way it builds.
-/

open System Lean

namespace Lake.Resident

/-- One `lake build` of a client, for its log line. -/
structure Run where
  settings : Settings
  /-- The directory, once resolved: its `clients.log` is the default log. -/
  dir? : Option FilePath := none
  atMs : Nat
  started : Nat
  pid : Nat
  workspace : String
  args : List String

/-- Appends the build's line to the client log. -/
def Run.write (r : Run) (handled : String) (builderPid : Nat) (reason? : Option String) (exit : Nat)
    (newProcess reloaded : Bool := false) (keptModules := 0) : BaseIO Unit := do
  let ms := (← IO.monoMsNow) - r.started
  appendLogLine (r.settings.logFile r.dir?) <| LogLine.toJson {
    atMs := r.atMs, clientPid := r.pid, workspace := r.workspace, args := r.args, handled, builderPid
    reason?, newProcess, reloaded, keptModules, exit, ms
  }

/-- Appends the start line of a build that a resident process will run, before sending `build`. -/
def Run.writeStart (r : Run) (builderPid : Nat) (newProcess : Bool) : BaseIO Unit := do
  let clientStartTime := ((← procInfo? r.pid).map (·.startTime)).getD 0
  appendLogLine (r.settings.logFile r.dir?) <| Json.mkObj [
    ("phase", Json.str "start"), ("at", Lean.toJson (← wallMs)), ("clientPid", Lean.toJson r.pid),
    ("clientStartTime", Lean.toJson clientStartTime),
    ("workspace", Json.str r.workspace), ("args", Json.arr (r.args.toArray.map Json.str)),
    ("handled", Json.str "resident"), ("builderPid", Lean.toJson builderPid),
    ("newProcess", Lean.toJson newProcess)
  ]

/-- Builds as today, in this process, for `reason`: its line is written when the build ends, also
where it ends the process (`BuildExit.client`). -/
def Run.buildHere (r : Run) (reason : String) (build : BaseIO UInt32) : BaseIO UInt32 := do
  let written ← IO.mkRef false
  let writeOnce (rc : Nat) : BaseIO Unit := do
    unless ← written.swap true do r.write "local" r.pid (some reason) rc
  buildExit.set (.client fun rc => writeOnce rc.toNat)
  let rc ← build
  writeOnce rc.toNat
  return rc

/-- What the client knows of itself for its resident process. -/
structure Ctx where
  settings : Settings
  dir : FilePath
  podRoot : FilePath
  secretRoot : FilePath
  workspace : String
  key : Key
  keyHash : String
  lakeBuild : Array LakeBuildFile
  pid : Nat
  startTime : Nat
  exe : String
  pushShell : FilePath

/-- The answer of a process to a `hello`. -/
inductive Hello
  | welcome (conn : Conn) (pid : Nat)
  | mismatch
  | noAnswer

/-- Sends the `hello` with the cookie of `rec` from `secretRoot` and waits 5 s for its answer. -/
def hello (ctx : Ctx) (rec : Record) : IO Hello := do
  let .ok cookie ← (IO.FS.readFile (secretFile ctx.secretRoot rec.id)).toBaseIO | return .noAnswer
  let .ok conn ← (Conn.connect rec.port 5000).toBaseIO | return .noAnswer
  let msg := Json.mkObj [
    ("format", toJson format), ("cookie", Json.str cookie.trimAscii.toString),
    ("workspace", Json.str ctx.workspace), ("keyHash", Json.str ctx.keyHash), ("key", ctx.key.toJson)
  ]
  let .ok () ← (conn.send (jsonFrame Frame.hello msg)).toBaseIO | return .noAnswer
  match ← (conn.readFrame? (some 5000)).toBaseIO with
  | .ok (some (type, payload)) =>
    if type == Frame.welcome then
      let pid := ((parsePayload? payload).bind fun j => (j.getObjValAs? Nat "pid").toOption).getD rec.pid
      return .welcome conn pid
    if type == Frame.mismatch then return .mismatch
    return .noAnswer
  | _ => return .noAnswer

/-- Whether a record names a process that is gone or that the record names wrongly. -/
def isStale (pfx : FilePath) (rec : Record) : BaseIO Bool := do
  if rec.format != format then return (← procInfo? rec.pid).isNone
  -- A record that a client left while it started a process, as `pod.lock` is free
  if rec.state == "starting" then return true
  unless ← runsAs rec.pid rec.startTime do return true
  return !(← lockHeld pfx)

/-- Removes the files of a stale record: stops a pid that still runs with the record's start time, and
waits for the exit status that its shell writes. -/
def clearStale (pdir : FilePath) (pfx : FilePath) (rec : Record) : BaseIO Unit := do
  if rec.format == format && rec.state != "starting" then
    if ← runsAs rec.pid rec.startTime then
      signal rec.pid "9"
      discard <| waitGone rec.pid rec.startTime 2000
    discard <| waitExitStatus pfx 2000
  let id := pfx.fileName.getD rec.id
  if rec.format == format && !id.isEmpty then removePodRecord pdir id
  removeSecret id
  removeFiles pfx

/-- Whether a pod-wide record names a process that is gone or that it names wrongly. -/
def isPodStale (prec : PodRecord) : BaseIO Bool := do
  if prec.format != format then return (← procInfo? prec.pid).isNone
  if prec.state == "starting" then return true
  unless ← runsAs prec.pid prec.startTime do return true
  if prec.dir.isEmpty then return true
  return !(← lockHeld prec.pfx)

/-- Removes a stale pod-wide record and its process's files. -/
def clearPodStale (pdir : FilePath) (id : String) (prec : PodRecord) : BaseIO Unit := do
  if prec.format == format && prec.state != "starting" then
    if ← runsAs prec.pid prec.startTime then
      signal prec.pid "9"
      discard <| waitGone prec.pid prec.startTime 2000
    unless prec.dir.isEmpty do discard <| waitExitStatus prec.pfx 2000
  removePodRecord pdir id
  removeSecret id
  unless prec.dir.isEmpty do removeFiles prec.pfx

/-- The descriptors above 2 that a child of this process inherits: each entry of `/proc/self/fd`
whose `flags` lack `O_CLOEXEC`; `none` where `/proc/self/fdinfo` cannot be read. -/
def inheritedFds : BaseIO (Option (Array Nat)) := do
  let .ok entries ← (FilePath.readDir (FilePath.mk "/proc/self/fd")).toBaseIO | return none
  let mut fds := #[]
  for entry in entries do
    let some fd := entry.fileName.toNat? | continue
    if fd ≤ 2 then continue
    -- The entry of the directory's own descriptor has no `fdinfo` once the listing is done
    let .ok info ← (IO.FS.readFile s!"/proc/self/fdinfo/{fd}").toBaseIO | continue
    let some line := (info.splitOn "\n").find? (·.startsWith "flags:") | return none
    let digits := (line.drop 6).trimAscii.toString
    let flags? := digits.foldl (init := (some 0 : Option Nat)) fun n? c =>
      n?.bind fun n => if '0' ≤ c && c ≤ '7' then some (n * 8 + (c.toNat - 48)) else none
    let some flags := flags? | return none
    if flags &&& 0o2000000 == 0 then fds := fds.push fd
  return some fds

/-- What the start's shell runs after it closed the descriptors: the process, then its exit status
into `<id>.exit` where its record is still there (a process that ends by itself removes it). -/
def startTail : String :=
  "p=$1; shift; \"$@\"; s=$?; if [ -e \"$p.json\" ]; then echo \"$s\" > \"$p.exit\"; fi"

/--
The shell that starts the process, with its commands that close the descriptors Lake inherited:
`/bin/sh` closing 3 to 9 where none above 9 is inherited, else `LAKE_PUSH_SHELL`, which closes each by
number (`closeInheritedFdsScript`); `none` where that shell is missing.
-/
def startShell (pushShell : FilePath) : BaseIO (Option (String × String)) := do
  if let some fds ← inheritedFds then
    if fds.all (· ≤ 9) then
      return some ("/bin/sh", "exec 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-; ")
  if ← pushShell.pathExists then
    return some (pushShell.toString, closeInheritedFdsScript)
  return none

/--
Starts the resident process `id` in a session of its own, with null standard streams:
`<shell> -c <script> sh <pfx> <exe> resident serve --id <id>`. Returns what stops the shell and the
process.
-/
public def spawnProcess (shell closeFds : String) (pfx : FilePath) (exe id : String) : IO (BaseIO Unit) := do
  let child ← spawnProc (inheritBuildLock := false) {
    cmd := shell
    args := #["-c", closeFds ++ startTail, "sh", pfx.toString, exe, "resident", "serve", "--id", id]
    stdin := .null, stdout := .null, stderr := .null
    setsid := true
  }
  return do
    discard <| child.kill.toBaseIO
    discard <| child.wait.toBaseIO

/-- The outcome of a client's search for its process. -/
inductive Route
  | resident (conn : Conn) (pid startTime : Nat) (pfx : FilePath) (newProcess : Bool)
  | here (reason : String)

/-- A step of the search under `pod.lock`. -/
inductive Step
  | done (route : Route)
  /-- Wait, without `pod.lock`, until these processes end, then search again. -/
  | waitGone (procs : Array (Nat × Nat × FilePath))

/-- Starts a process for the client, under `pod.lock`, and says `hello` to it. -/
def start (ctx : Ctx) : IO Step := do
  let some (shell, closeFds) ← startShell ctx.pushShell | return .done (.here "start-failed")
  let id ← newId
  let pfx := filesOf ctx.dir id
  let starting : Record := {
    format, id, pid := ctx.pid, startTime := ctx.startTime, workspace := ctx.workspace
    keyHash := ctx.keyHash, lakeBuild := ctx.lakeBuild, port := 0, state := "starting", idleSince := 0
    startedAt := ← wallMs
  }
  writeRecord pfx starting.toJson
  writePodRecord ctx.podRoot id (starting.toPodRecord ctx.dir).toJson
  let .ok stop ← (spawnProcess shell closeFds pfx ctx.exe id).toBaseIO
    | removePodRecord ctx.podRoot id
      removeSecret id
      removeFiles pfx
      return .done (.here "start-failed")
  let deadline := (← IO.monoMsNow) + ctx.settings.startTimeoutSecs * 1000
  repeat
    if let some rec ← readRecord? pfx then
      if rec.state != "starting" && rec.port != 0 then
        if let .welcome conn pid ← hello ctx rec then
          return .done (.resident conn pid rec.startTime pfx true)
        break
    if (← (exitFile pfx).pathExists) || (← IO.monoMsNow) ≥ deadline then break
    IO.sleep 20
  stop
  removePodRecord ctx.podRoot id
  removeSecret id
  removeFiles pfx
  return .done (.here "start-failed")

/-- The search for the client's process, under `pod.lock`. -/
def search (ctx : Ctx) : IO Step := do
  let lock ← IO.FS.Handle.mk (podLockFile ctx.podRoot) .append
  lock.lock
  try
    let mut dirLive := #[]
    for (pfx, rec?) in ← listRecords ctx.dir do
      let some rec := rec? | continue
      if ← isStale pfx rec then clearStale ctx.podRoot pfx rec else dirLive := dirLive.push (pfx, rec)
    let mut podLive := #[]
    for (id, prec?) in ← listPodRecords ctx.podRoot do
      match prec? with
      | none => removePodRecord ctx.podRoot id
      | some prec =>
        if ← isPodStale prec then clearPodStale ctx.podRoot id prec else podLive := podLive.push prec
    if let some (pfx, rec) := dirLive.find? (·.2.workspace == ctx.workspace) then
      if rec.format != format then return .done (.here "unreachable")
      if rec.lakeBuild.map (·.path) != ctx.lakeBuild.map (·.path) then
        return .done (.here "other-lake-build")
      if rec.lakeBuild != ctx.lakeBuild || rec.keyHash != ctx.keyHash then
        -- Another key, or a Lake build changed in place: the process exits when idle
        signal rec.pid "15"
        return .waitGone #[(rec.pid, rec.startTime, pfx)]
      match ← hello ctx rec with
      | .welcome conn pid => return .done (.resident conn pid rec.startTime pfx false)
      | .mismatch =>
        signal rec.pid "15"
        return .waitGone #[(rec.pid, rec.startTime, pfx)]
      | .noAnswer =>
        -- Alive by its pid and its lock, but it does not answer (stopped): not alive
        signal rec.pid "9"
        discard <| waitGone rec.pid rec.startTime 5000
        discard <| waitExitStatus pfx 2000
        removePodRecord ctx.podRoot rec.id
        removeSecret rec.id
        removeFiles pfx
        podLive := podLive.filter (·.id != rec.id)
    if podLive.size ≥ ctx.settings.podMax then
      let need := podLive.size - ctx.settings.podMax + 1
      let idle := (podLive.filter fun r => r.format == format && r.state == "idle").qsort
        (·.idleSince < ·.idleSince)
      if idle.size < need then return .done (.here "pod-busy")
      let victims := idle.extract 0 need
      for v in victims do signal v.pid "15"
      return .waitGone (victims.map fun v => (v.pid, v.startTime, v.pfx))
    start ctx
  finally
    lock.unlock

/--
Finds or starts the resident process of the client's workspace and key: the directory and its
records, `pod.lock`, the checks that a process is alive, the key, the connection and the handshake
through `welcome`. `.here reason` where the client builds as today.
-/
def connect (settings : Settings) (opts : BuildOptions) (run : Run) : IO Route := do
  let some dir ← resolveDir settings.dir | return .here "dir-not-covered"
  let some pdir ← resolvePodRoot | return .here "dir-not-covered"
  let env ← Std.Internal.UV.System.osEnviron
  let key ← readKey env opts.wsDir opts.lakeEnv.lean.sysroot
  let some me ← procInfo? run.pid | return .here "unreachable"
  let ctx : Ctx := {
    settings, dir, podRoot := pdir, secretRoot := ← secretRoot, workspace := run.workspace, key, keyHash := key.hash
    lakeBuild := ← lakeBuildFiles, pid := run.pid, startTime := me.startTime
    exe := (← IO.FS.realPath (← IO.appPath)).toString, pushShell := opts.lakeEnv.pushShell
  }
  for _ in [0:8] do
    match ← search ctx with
    | .done route => return route
    | .waitGone procs =>
      -- An idle process ends at once; a busy one after its build
      for (pid, startTime, pfx) in procs do
        repeat
          if ← waitGone pid startTime 5000 then break
          if let some rec ← readRecord? pfx then
            if rec.state == "idle" then signal pid "9"
  return .here "unreachable"

/-- Encodes and sends the `build` frame. -/
def request (conn : Conn) (args : List String) (clientPid : Nat) : IO Unit := do
  let env ← Std.Internal.UV.System.osEnviron
  let msg := Json.mkObj [
    ("args", Json.arr (args.toArray.map Json.str)),
    ("cwd", Json.str (← IO.currentDir).toString),
    ("env", Json.mkObj (env.toList.map fun (name, value) => (name, Json.str value))),
    ("stdoutTty", toJson (← (← IO.getStdout).isTty)),
    ("stderrTty", toJson (← (← IO.getStderr).isTty)),
    ("clientPid", toJson clientPid)
  ]
  conn.send (jsonFrame Frame.build msg)

/-- Waits for the process's next frame; `none` at the end of the connection. -/
def nextFrame (conn : Conn) : IO (Option (UInt8 × ByteArray)) :=
  conn.readFrame?

/-- How the build ended for the client. -/
inductive Ended
  /-- The `exit` frame. -/
  | exit (status : Nat) (reloaded : Bool) (keptModules : Nat)
  /-- The process refused the build after its `hello`: it is to exit. -/
  | mismatch
  /-- The connection ended with no `exit`: the process died, with the status its shell recorded. -/
  | died (status : Nat)

/--
Writes the process's output to this process's standard output and error, and handles the build's
end: its log line. The waits for the frames are `nextFrame`'s.
-/
def reply (conn : Conn) (run : Run) (pid : Nat) (pfx : FilePath) (newProcess : Bool) : IO Ended := do
  let out ← IO.getStdout
  let err ← IO.getStderr
  repeat
    let some (type, payload) ← nextFrame conn | break
    if type == Frame.out then
      if payload.size > 0 then
        let stream := if payload[0]! == 1 then out else err
        try
          stream.write (payload.extract 1 payload.size)
          stream.flush
        catch _ => pure ()
    else if type == Frame.exit then
      let json := (parsePayload? payload).getD Json.null
      let status := (json.getObjValAs? Nat "exit").toOption.getD 1
      let reloaded := (json.getObjValAs? Bool "reloaded").toOption.getD false
      let keptModules := (json.getObjValAs? Nat "keptModules").toOption.getD 0
      run.write "resident" pid none status newProcess reloaded keptModules
      return .exit status reloaded keptModules
    else if type == Frame.mismatch then
      return .mismatch
    else
      break
  let status := (← waitExitStatus pfx 2000).getD 1
  run.write "resident" pid none status newProcess
  return .died status

/-- Ends this process as a signal `status - 128` would where `status` says so, as the shell sees a
process that the signal ended (the process's status was its shell's). -/
def reraise (status : Nat) : BaseIO Unit := do
  if 128 < status && status < 128 + 65 then
    signal (← IO.Process.getPID).toNat (toString (status - 128))
    IO.sleep 2000

/--
The `lake build` client: sends the build to the resident process of its workspace and key, or
builds as today with `buildHere` where a rule says so. `opts?` are the options of its command line,
or why they do not parse. Appends its line to the client log.
-/
public def client (args : List String) (opts? : Except String BuildOptions) (buildHere : BaseIO UInt32) :
    BaseIO UInt32 := do
  let settings ← Settings.read
  if settings.sandbox then return ← buildHere
  let cwd? := (← IO.currentDir.toBaseIO).toOption
  let workspace := match opts? with
    | .ok opts => opts.wsDir.toString
    | .error _ => (cwd?.map (·.toString)).getD ""
  let run : Run := {
    settings, args, atMs := ← wallMs, started := ← IO.monoMsNow, pid := (← IO.Process.getPID).toNat
    workspace
  }
  unless settings.on do return ← run.buildHere "off" buildHere
  if (← IO.getEnv "LAKE_RESIDENT_SERVER").isSome then return ← run.buildHere "inside-resident" buildHere
  let .ok opts := opts? | run.buildHere "unreachable" buildHere
  let run := {run with dir? := ← resolveDir settings.dir}
  for _ in [0:3] do
    match ← (connect settings opts run).toBaseIO with
    | .error _ => return ← run.buildHere "unreachable" buildHere
    | .ok (.here reason) => return ← run.buildHere reason buildHere
    | .ok (.resident conn pid startTime pfx newProcess) =>
      run.writeStart pid newProcess
      if let .error _ ← (request conn args run.pid).toBaseIO then
        discard <| waitGone pid startTime 2000
        continue
      match ← (reply conn run pid pfx newProcess).toBaseIO with
      | .ok (.exit status ..) => return status.toUInt32
      | .ok (.died status) =>
        reraise status
        return status.toUInt32
      | .ok .mismatch | .error _ =>
        -- The process exits once it has no client: search again
        discard <| waitGone pid startTime 60000
  run.buildHere "unreachable" buildHere

end Lake.Resident
