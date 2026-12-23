/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.CLI.Resident.Dir
import Lake.CLI.Resident.Protocol
import Lake.Build.Claim
import Lake.Build.InputLock
import Lake.Build.Run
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
what it sends to its own standard output and error, and exits with the build's status. Where it uses
no resident process, it builds in its own process, as Lake does with the process off. Each
`lake build` outside Lake's check sandbox appends one line to the client log, whichever way it builds,
where `LAKE_RESIDENT_LOG` or a private directory that `resolveDir` accepts names one (`Settings.logFile?`).

The pod's processes occupy at most `LAKE_RESIDENT_POD_MAX` slots of the pod directory's registry,
whatever private directory each client names. Under `pod.lock` a client reads every entry,
frees the slots of processes it proves gone, and reserves a slot before it starts a process; it
releases `pod.lock` while the process starts and while a process it stops exits, and admits the
process under `pod.lock` again. A slot is free only once every process of its entry has exited.

`lake resident status` (`status`) reads only the registry and secrets that `resolvePodRoot` accepts: it asks
the process of its workspace and Lake build what it holds, with no `pod.lock` and no line in the client log.
-/

open System Lean

namespace Lake.Resident

/-- What the client reads of its `lake build` command line to find its resident process. -/
public structure ClientOptions where
  /-- The workspace root: the real path that `mkLoadConfig` gives. -/
  wsDir : FilePath
  /-- The Lean sysroot that `findInstall?` gives (`Key.sysroot`). -/
  sysroot : FilePath
  /-- The shell that starts a process where `/bin/sh` cannot (`Lake.Env.pushShell`). -/
  pushShell : FilePath

/-- The client's options of a command line whose `Lake.Env` Lake computes. -/
public def BuildOptions.toClient (opts : BuildOptions) : ClientOptions :=
  {wsDir := opts.wsDir, sysroot := opts.lakeEnv.lean.sysroot,
   pushShell := opts.lakeEnv.pushShell}

/-- One `lake build` of a client, for its log line. -/
structure Run where
  settings : Settings
  /-- The directory where `resolveDir` accepted it. -/
  dir? : Option FilePath := none
  /-- This process's start time (field 22 of `/proc/<pid>/stat`), once read. -/
  startTime? : Option Nat := none
  atMs : Nat
  started : Nat
  pid : Nat
  workspace : String
  args : List String
  /-- Where an old process handed the build over before its load (`configImport`): its imports then. -/
  handoverImports? : Option Nat := none
  /-- Each process that this client retired before its build, with why (`retire`), for its log lines. -/
  retired : IO.Ref (Array Json)

/-- The fields of a resident build's `exit` frame that its line gives. -/
structure ExitFields where
  reloaded : Bool := false
  configImports : Nat := 0
  missedHandover : Bool := false
  peakKiB? : Option Nat := none
  watch : WatchLine := {}

/-- The line's fields of the `exit` frame `json`. -/
def ExitFields.ofJson (json : Json) : ExitFields where
  reloaded := (json.getObjValAs? Bool "reloaded").toOption.getD false
  configImports := (json.getObjValAs? Nat "configImports").toOption.getD 0
  missedHandover := (json.getObjValAs? Bool "missedHandover").toOption.getD false
  peakKiB? := (json.getObjValAs? Nat "peakKiB").toOption
  watch := WatchLine.ofJson json

/-- Appends the build's line to the client log. -/
def Run.write (r : Run) (handled : String) (builderPid : Nat) (reason? : Option String) (exit : Nat)
    (newProcess : Bool := false) (fields : ExitFields := {}) : BaseIO Unit := do
  let some log := r.settings.logFile? r.dir? | return
  let ms := (← IO.monoMsNow) - r.started
  appendLogLine log <| LogLine.toJson {
    atMs := r.atMs, clientPid := r.pid, workspace := r.workspace, args := r.args, handled, builderPid
    reason?, newProcess, reloaded := fields.reloaded, configImports := fields.configImports
    handoverImports? := r.handoverImports?, missedHandover := fields.missedHandover, peakKiB? := fields.peakKiB?
    watch := fields.watch, exit, ms, retired := ← r.retired.get
  }

/-- Appends the start line of a build that a resident process will run, before sending `build`. -/
def Run.writeStart (r : Run) (builderPid : Nat) (newProcess : Bool) : BaseIO Unit := do
  let some log := r.settings.logFile? r.dir? | return
  appendLogLine log <| Json.mkObj <| [
    ("phase", Json.str "start"), ("at", Lean.toJson (← wallMs)), ("clientPid", Lean.toJson r.pid),
    ("clientStartTime", Lean.toJson (r.startTime?.getD 0)),
    ("workspace", Json.str r.workspace), ("args", Json.arr (r.args.toArray.map Json.str)),
    ("handled", Json.str "resident"), ("builderPid", Lean.toJson builderPid),
    ("newProcess", Lean.toJson newProcess)
  ] ++ retiredFields (← r.retired.get)

/-- Builds in this process, as Lake does with the resident process off, for `reason`: its line is
written when the build ends, also where it ends the process (`BuildExit.client`). -/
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
  me : ProcId
  exe : String
  pushShell : FilePath
  retired : IO.Ref (Array Json)

/-- The answer of a process to a `hello`. -/
inductive Hello
  | welcome (conn : Conn) (pid : Nat)
  | mismatch
  | noAnswer

/-- The secret of the process of `rec` (its cookie) in `secretRoot`; `none` where it cannot be read. -/
def readSecret? (secretRoot : FilePath) (rec : Record) : BaseIO (Option String) := do
  return (← (IO.FS.readFile (secretFile secretRoot rec.id)).toBaseIO).toOption.map (·.trimAscii.toString)

/-- Sends a `hello` with `fields` and the cookie of `rec` from `secretRoot`, and waits 5 s for its answer. -/
def sayHello (secretRoot : FilePath) (rec : Record) (fields : List (String × Json)) : IO Hello := do
  let some cookie ← readSecret? secretRoot rec | return .noAnswer
  let .ok conn ← (Conn.connect rec.port 5000).toBaseIO | return .noAnswer
  let msg := Json.mkObj <| ("format", toJson format) :: ("cookie", Json.str cookie) :: fields
  let .ok () ← (conn.send (jsonFrame Frame.hello msg)).toBaseIO | return .noAnswer
  match ← (conn.readFrame? (some 5000)).toBaseIO with
  | .ok (some (type, payload)) =>
    if type == Frame.welcome then
      let pid := ((parsePayload? payload).bind fun j => (j.getObjValAs? Nat "pid").toOption).getD rec.pid
      return .welcome conn pid
    if type == Frame.mismatch then return .mismatch
    return .noAnswer
  | _ => return .noAnswer

/-- Sends the `hello` of the client's build to the process of `rec`, and waits 5 s for its answer. -/
def hello (ctx : Ctx) (rec : Record) : IO Hello :=
  sayHello ctx.secretRoot rec [
    ("requestKind", Json.str "build"), ("workspace", Json.str ctx.workspace),
    ("keyHash", Json.str ctx.keyHash), ("key", ctx.key.toJson)]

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

/-- The start's shell: a child of the client, the leader of a session and process group of its own. -/
public structure StartShell where
  pid : Nat
  /-- Whether the shell has exited. -/
  exited : BaseIO Bool
  /-- Sends `SIGKILL` to the shell's process group (`Child.kill`) and waits for the shell. -/
  kill : BaseIO Unit

/--
Starts the resident process `id` in a session of its own, with null standard streams:
`<shell> -c <script> sh <pfx> <exe> resident serve --id <id>`.
-/
public def spawnProcess (shell closeFds : String) (pfx : FilePath) (exe id : String) : IO StartShell := do
  let child ← spawnProc (inheritBuildLock := false) {
    cmd := shell
    args := #["-c", closeFds ++ startTail, "sh", pfx.toString, exe, "resident", "serve", "--id", id]
    stdin := .null, stdout := .null, stderr := .null
    setsid := true
  }
  return {
    pid := child.pid.toNat
    exited := do return !((← child.tryWait.toBaseIO) matches .ok none)
    kill := do
      discard <| child.kill.toBaseIO
      discard <| child.wait.toBaseIO
  }

/-- The outcome of a client's search for its process. -/
inductive Route
  | resident (conn : Conn) (pid startTime : Nat) (pfx : FilePath) (newProcess : Bool)
  | here (reason : String)

/-- What the client does after a look at the pod registry under `pod.lock`. -/
inductive Step
  | done (route : Route)
  /-- Wait, without `pod.lock`, until every process of these `retiring` entries has exited (`awaitExit`), then look
  again. -/
  | awaitExit (entries : Array PodRecord)
  /-- Wait, without `pod.lock`, while another client's reservation of this workspace starts, then look
  again; `sameKey` where it is of this client's key, which may admit it. -/
  | awaitReady (entry : PodRecord) (sameKey : Bool)
  /-- Wait, without `pod.lock`, for these `retiring` idle victims to exit (`evict`). -/
  | evict (victims : Array PodRecord)
  /-- Wait, without `pod.lock`, for the start of this client's own reservation (`finishStart`). -/
  | started (shell : StartShell) (entry : PodRecord)

/-- The private record of entry `e` where its process has published its endpoint: this format's record
of `e`'s id, with a port, whose process runs and holds `<id>.lock`. -/
def readyRecord? (e : PodRecord) : BaseIO (Option Record) := do
  let some rec ← readRecord? e.pfx | return none
  unless rec.format == format && rec.id == e.id && rec.port != 0 do return none
  unless ← runsAs rec.pid rec.startTime do return none
  unless ← lockHeld e.pfx do return none
  return some rec

/-- Marks the entry of `e` `retiring` under `pod.lock`, sends its processes `sig?` (`PodRecord.stop`), and notes for
the client's log line the entry, its process and `why`, with `detail`. -/
def retire (ctx : Ctx) (e : PodRecord) (sig? : Option String) (why : String) (detail : List (String × Json) := []) :
    IO PodRecord := do
  let root := ctx.podRoot
  let cur := (← readPodRecord? root e.id).getD e
  let e := {cur with phase := "retiring"}
  writePodRecord root e.id e.toJson
  ctx.retired.modify (·.push <| Json.mkObj <| [("id", Json.str e.id), ("why", Json.str why),
    ("server", e.server?.elim Json.null (·.toJson)), ("signal", Lean.toJson sig?)] ++ detail)
  if let some sig := sig? then e.stop sig
  return e

/-- The files of the Lake build whose identity the process's record and the client read differently, each with both
identities (`null` where the client found none), for the log line of a retire for a changed Lake build. -/
def lakeBuildChanges (recorded current : Array LakeBuildFile) : Json :=
  Json.arr <| recorded.filterMap fun f =>
    let now? := (current.find? (·.path == f.path)).map (·.id)
    if now? == some f.id then none
    else some <| Json.mkObj [("path", Json.str f.path), ("process", Json.mkObj f.id.toJsonFields),
      ("client", fileIdJson now?)]

/-- What differs between the key of the process of `rec` and the client's (`keyPartsDiff`), by the digests of the key's
parts under the process's secret; `null` where the record holds no digests or the secret cannot be read. -/
def keyPartsNote (ctx : Ctx) (rec : Record) : BaseIO Json := do
  let some process := rec.keyParts? | return Json.null
  let some secret ← readSecret? ctx.secretRoot rec | return Json.null
  return keyPartsDiff process (Key.partDigests ctx.key.toJson secret)

/-- One thread of a process that gave no answer, as `/proc/<pid>/task/<tid>` gives it: its `tid`; from its `stat`, its
`state` (field 3) and `ticks`, its user and system time in clock ticks (fields 14 and 15), which tell a busy thread from
a blocked one where the kernel gives no `wchan` or `syscall` (as gVisor may); and its `wchan` and `syscall`, each file's
text. A field is `unreadable` where its file cannot be read. -/
def threadNote (task : FilePath) (tid : Nat) : BaseIO Json := do
  let text? (name : String) : BaseIO (Option String) := do
    return (← (IO.FS.readFile (task / name)).toBaseIO).toOption.map (·.trimAscii.toString)
  let stat? ← text? "stat"
  -- The command (field 2) may hold spaces and parentheses: the fields after its last `)`
  let rest? : Option String := stat?.bind fun stat => (stat.splitOn ")").getLast?
  let fields : Array String := match rest? with
    | some rest => ((rest.trimAscii.toString.splitOn " ").filter fun (s : String) => !s.isEmpty).toArray
    | none => #[]
  let ticks? : Option Nat := do
    return (← fields[11]?.bind String.toNat?) + (← fields[12]?.bind String.toNat?)
  let unreadable := Json.str "unreadable"
  return Json.mkObj [("tid", toJson tid), ("state", (fields[0]?.map Json.str).getD unreadable),
    ("ticks", (ticks?.map toJson).getD unreadable), ("wchan", ((← text? "wchan").map Json.str).getD unreadable),
    ("syscall", ((← text? "syscall").map Json.str).getD unreadable)]

/-- The threads whose files a no-answer note reads (`threadNotes?`): the bound of those reads, which run under
`pod.lock`. -/
def maxNotedThreads : Nat := 64

/-- The count of the threads of the process `pid` with start time `startTime`, and the `maxNotedThreads` of them with
the lowest `tid`s (`threadNote`), the main thread first; `none` where its task directory cannot be read, or where `pid`
names no process of that start time before or after the reads. -/
def threadNotes? (pid startTime : Nat) : BaseIO (Option (Nat × Array Json)) := do
  let same : BaseIO Bool := do return (← procInfo? pid).any (·.startTime == startTime)
  unless ← same do return none
  let task := FilePath.mk s!"/proc/{pid}/task"
  let .ok entries ← task.readDir.toBaseIO | return none
  let tids := (entries.filterMap fun (e : IO.FS.DirEntry) => e.fileName.toNat?).qsort (· < ·)
  let notes ← (tids.extract 0 maxNotedThreads).mapM fun tid => threadNote (task / toString tid) tid
  unless ← same do return none
  return some (tids.size, notes)

/-- The end of the file `path`, at most `cap` bytes, by one `lseek` to its end and one `pread`, so that the read's time
does not grow with the file: the offset where the bytes start, and the bytes; no bytes where it cannot be read. The
open is `O_NONBLOCK`, so that a FIFO's does not wait for a writer (its `lseek` then fails). No bytes off Linux and on an
architecture other than x86-64, AArch64 and RISC-V, whose `O_NONBLOCK` and `O_CLOEXEC` values it uses. -/
@[extern c inline "({
%:if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__) || defined(__riscv))
  extern int open(const char *, int, ...); extern long lseek(int, long, int);
  extern long pread(int, void *, unsigned long, long); extern int close(int);
  lean_object * b_ = lean_alloc_sarray(1, 0, #2);
  long o_ = 0;
  int fd_ = open(lean_string_cstr(#1), 04000 | 02000000);
  if (fd_ >= 0) {
    long end_ = lseek(fd_, 0, 2);
    if (end_ > 0) {
      o_ = (unsigned long)end_ > #2 ? end_ - (long)#2 : 0;
      long r_ = pread(fd_, lean_sarray_cptr(b_), (unsigned long)(end_ - o_), o_);
      if (r_ > 0) lean_to_sarray(b_)->m_size = (size_t)r_;
    }
    close(fd_);
  }
%:else
  lean_object * b_ = lean_alloc_sarray(1, 0, 0);
  long o_ = 0;
%:endif
  lean_object * p_ = lean_alloc_ctor(0, 2, 0);
  lean_ctor_set(p_, 0, lean_box_uint64((uint64_t)o_));
  lean_ctor_set(p_, 1, b_);
  p_;
})"]
opaque readFileTail (path : @& String) (cap : USize) : BaseIO (UInt64 × ByteArray)

/-- The bytes of the client log's end that a client reads for the process that gave no answer (`lastLogAgeMs?`): the
bound of that read and of its parse, whatever the log's length. -/
def logTailBytes : Nat := 65536

/-- The lines of `bytes`, a file's bytes from offset `offset`, that end in a newline, each without it; less the first
where `offset` is not 0, since it may begin within a line. -/
def windowLines (offset : UInt64) (bytes : ByteArray) : Array ByteArray := Id.run do
  let mut lines : Array ByteArray := #[]
  let mut start := 0
  let mut cut := offset != 0
  for i in [0:bytes.size] do
    if bytes[i]! == 10 then
      if cut then
        cut := false
      else
        lines := lines.push (bytes.extract start i)
      start := i + 1
  return lines

/--
The age at `now`, by the wall clock in milliseconds, of the newest line of the client log `log` that names the process of
`rec` as its builder (`handled: resident` and its `builderPid`) and is no older than the process (`startedAt`), so that no
line of an earlier process with the same pid counts. A start line's time is its `at`; an end line's is its `at`, its
client's start, plus its `ms`. Only the complete lines of the log's last `logTailBytes` bytes are read; `none` where none
of them names the process.
-/
def lastLogAgeMs? (log : FilePath) (rec : Record) (now : Nat) : BaseIO (Option Nat) := do
  let (offset, bytes) ← readFileTail log.toString logTailBytes.toUSize
  for line in (windowLines offset bytes).reverse do
    let some j := parsePayload? line | continue
    let builder := (j.getObjValAs? String "handled").toOption == some "resident" &&
      (j.getObjValAs? Nat "builderPid").toOption == some rec.pid
    unless builder do continue
    let some atMs := (j.getObjValAs? Nat "at").toOption | continue
    let t := atMs + (j.getObjValAs? Nat "ms").toOption.getD 0
    if rec.startedAt ≤ t then return some (now - t)
  return none

/-- The fields of a retire's note for the process of `rec`, which gave its `hello` no answer, read before any signal
can end it: `threadCount` and `threads` (`threadNotes?`, both `null` where it gives none) and `lastLogAgeMs`
(`lastLogAgeMs?`, `null` where the client has no log). They tell a process that waits, for a lock or the kernel, from
one that runs or has stopped. -/
def noAnswerNote (ctx : Ctx) (rec : Record) : BaseIO (List (String × Json)) := do
  let now ← wallMs
  let age? ← match ctx.settings.logFile? (some ctx.dir) with
    | some log => lastLogAgeMs? log rec now
    | none => pure none
  let threads? ← threadNotes? rec.pid rec.startTime
  return [("threadCount", toJson (threads?.map Prod.fst)), ("threads", toJson (threads?.map Prod.snd)),
    ("lastLogAgeMs", toJson age?)]

/-- Waits up to `ms` milliseconds until every process of entry `e` has exited (`PodRecord.gone`). -/
def awaitGone (e : PodRecord) (ms : Nat) : BaseIO Bool := do
  let gone ← pollFor ms 50 do
    return if (← e.gone) then some () else none
  return gone.isSome

/--
Whether another process holds the workspace build lock `lockFile` (`Workspace.withBuildLock`). A
missing file is a free lock: the probe opens it for reading, so it creates none.
-/
def buildLockHeld (lockFile : FilePath) : BaseIO Bool := do
  let .ok h ← (IO.FS.Handle.mk lockFile .read).toBaseIO | return false
  match ← h.tryLock.toBaseIO with
  | .ok true => discard <| h.unlock.toBaseIO; return false
  | .ok false => return true
  | .error _ => return false

/--
Whether the process of entry `e` builds nothing at this look: its private record says `idle`, or with
`idleOnly` false any state but `building`, and its workspace's build lock is free. A missing record
proves nothing: a process builds on after its private files are gone.
-/
def buildsNothing (e : PodRecord) (idleOnly := false) : BaseIO Bool := do
  let some rec ← readRecord? e.pfx | return false
  unless (if idleOnly then rec.state == "idle" else rec.state != "building") do return false
  return !(← buildLockHeld (buildLockFile (FilePath.mk e.workspace / defaultLakeDir)))

/--
Whether entry `e`, whose processes have not exited, builds nothing (`buildsNothing`) at two looks
500 ms apart: a process that ends a build says `idle` for a moment, once it has answered its client
and freed what the build held, before it exits.
-/
def stuck (e : PodRecord) (idleOnly := false) : BaseIO Bool := do
  unless ← buildsNothing e idleOnly do return false
  if ← awaitGone e 500 then return false
  buildsNothing e idleOnly

/--
Waits, without `pod.lock`, until every process of `entries` has exited: a process that ends a build
first. A process that has not exited within 5 s and builds nothing (`stuck`) gets a checked `SIGKILL`
of its group. `false` where one still runs 5 s after that, or where one that is not `stuck` still runs
30 s after the wait began, which gets no signal: it may build for a client, or be stopped in that build.
-/
def awaitExit (entries : Array PodRecord) : BaseIO Bool := do
  let deadline := (← IO.monoMsNow) + 30000
  for e in entries do
    let mut killed := false
    repeat
      if ← awaitGone e 5000 then break
      if killed then return false
      if ← stuck e then
        e.stop "9" (group := true)
        killed := true
      else if (← IO.monoMsNow) ≥ deadline then
        return false
  return true

/--
Admits the ready process of reservation `e` under `pod.lock` where the reservation still holds: its
entry becomes `admitted` with the process's identity, and the client says `hello` to it before it
releases `pod.lock`, so that no other client stops the process before its `welcome`.
-/
def admit (ctx : Ctx) (e : PodRecord) (rec : Record) (newProcess : Bool) : IO (Option Route) := do
  let some cur ← readPodRecord? ctx.podRoot e.id | return none
  unless cur.phase == "reserved" && (← IO.monoMsNow) < cur.deadline do return none
  let server : ProcId := {pid := rec.pid, startTime := rec.startTime}
  unless (← server.runs) && (← lockHeld e.pfx) do return none
  writePodRecord ctx.podRoot e.id (PodRecord.toJson {cur with phase := "admitted", server? := some server})
  match ← hello ctx rec with
  | .welcome conn pid => return some (.resident conn pid rec.startTime e.pfx newProcess)
  | _ => return none

/--
Waits, without `pod.lock`, while another client's reservation `e` of this workspace starts: until it is
admitted or gone, or its deadline passes, or, where it is of this client's key (`sameKey`), its process
is ready while the client that reserved it is gone, so that this client admits it.
-/
def awaitReady (root : FilePath) (e : PodRecord) (sameKey : Bool) : BaseIO Unit := do
  repeat
    let some cur ← readPodRecord? root e.id | return
    if cur.phase != "reserved" || (← IO.monoMsNow) ≥ cur.deadline then return
    if sameKey then
      unless ← cur.client.runs do
        if (← readyRecord? cur).isSome then return
    IO.sleep 20

/--
Waits, without `pod.lock`, up to 5 s for each idle victim that `SIGTERM` stopped to exit. A victim that
runs on is read again: where its private record no longer says `idle` (it accepted a client before
the stop), it keeps its slot, its entry is `admitted` again, and the client builds in its own process
(`pod-busy`); where it says `idle` on (`stuck`), it gets a checked `SIGKILL` of its group. `none` where
every victim has exited.
-/
def evict (root : FilePath) (victims : Array PodRecord) : IO (Option Route) := do
  let mut busy : Array PodRecord := #[]
  let mut failed := false
  for v in victims do
    if ← awaitGone v 5000 then continue
    if ← stuck v (idleOnly := true) then
      v.stop "9" (group := true)
      unless ← awaitGone v 5000 do failed := true
    else if !(← v.gone) then
      busy := busy.push v
  unless busy.isEmpty do
    withPodLock root do
      for v in busy do
        if let some cur ← readPodRecord? root v.id then
          if cur.phase == "retiring" && cur.server? == v.server? then
            writePodRecord root v.id (PodRecord.toJson {cur with phase := "admitted"})
  if failed || !busy.isEmpty then return some (.here "pod-busy")
  return none

/--
Reserves a slot for a new process under `pod.lock`, with this client's start timeout as the stored
deadline, and starts the process; the shell's identity joins the entry before `pod.lock` is released.
-/
def reserve (ctx : Ctx) : IO Step := do
  let some (shell, closeFds) ← startShell ctx.pushShell | return .done (.here "start-failed")
  let id ← newId
  let pfx := filesOf ctx.dir id
  let e : PodRecord := {
    format, id, phase := "reserved", dir := ctx.dir.toString, record := (recordFile pfx).toString
    workspace := ctx.workspace, keyHash := ctx.keyHash, lakeBuild := ctx.lakeBuild, client := ctx.me
    deadline := (← IO.monoMsNow) + ctx.settings.startTimeoutSecs * 1000
  }
  writePodRecord ctx.podRoot id e.toJson
  let .ok started ← (spawnProcess shell closeFds pfx ctx.exe id).toBaseIO
    | removePodRecord ctx.podRoot id
      return .done (.here "start-failed")
  let shell? := (← procInfo? started.pid).map fun info => ProcId.mk started.pid info.startTime
  let e := {e with shell?}
  writePodRecord ctx.podRoot id e.toJson
  return .started started e

/--
Waits, without `pod.lock`, for this client's new process to publish its endpoint, then admits it. Where
it does not by the reservation's deadline, or its shell ends first, or it does not answer the
admission's `hello`, the client retires the reservation in the same hold of `pod.lock` as the
admission, so that no other client starts a build in the process it then stops; it stops the start's
group, frees the slot where every process of it exits within `awaitExit`'s wait, and builds in its own
process (`start-failed`).
-/
def finishStart (ctx : Ctx) (shell : StartShell) (e : PodRecord) : IO Route := do
  let root := ctx.podRoot
  let mut ready? : Option Record := none
  -- From 2 ms, doubled up to 20 ms: a prompt start is seen at once, and a long wait looks 50 times a second
  let mut pollMs := 2
  repeat
    ready? ← readyRecord? e
    if ready?.isSome || (← shell.exited) || (← IO.monoMsNow) ≥ e.deadline then break
    IO.sleep pollMs.toUInt32
    pollMs := min (pollMs * 2) 20
  let (route?, e) ← withPodLock root do
    if let some rec := ready? then
      if let some route ← admit ctx e rec true then return (some route, e)
    return (none, ← retire ctx e none "start-failed")
  if let some route := route? then return route
  -- The shell is this client's child until `exited` says so: its pid names nothing else
  unless ← shell.exited do shell.kill
  e.stop "9" (group := true)
  if ← awaitExit #[e] then
    withPodLock root do
      if ← e.gone then e.reap root
  return .here "start-failed"

/--
The look at the client's own workspace's entry `e`, under `pod.lock`: a process of another Lake build
is left alone; another client's start is awaited; a process of another key, or one that does not
answer, is retired; else the client says `hello`.
-/
def sameWorkspace (ctx : Ctx) (e : PodRecord) : IO Step := do
  if e.phase == "retiring" then return .awaitExit #[e]
  if e.lakeBuild.map (·.path) != ctx.lakeBuild.map (·.path) then return .done (.here "other-lake-build")
  if e.phase == "reserved" then
    let sameKey := e.keyHash == ctx.keyHash && e.lakeBuild == ctx.lakeBuild
    if sameKey && !(← e.client.runs) then
      if let some rec ← readyRecord? e then
        if let some route ← admit ctx e rec false then return .done route
        return .awaitExit #[← retire ctx e (some "9") "start-unadmitted"]
    return .awaitReady e sameKey
  -- A process that ends removes its record first; one whose private files are gone ends by itself
  let some rec ← readRecord? e.pfx | return .awaitExit #[← retire ctx e none "record-gone"]
  unless ← lockHeld e.pfx do return .awaitExit #[← retire ctx e none "lock-free"]
  if rec.format != format then return .done (.here "unreachable")
  if rec.lakeBuild.map (·.path) != ctx.lakeBuild.map (·.path) then return .done (.here "other-lake-build")
  if rec.lakeBuild != ctx.lakeBuild then
    -- A Lake build changed in place: the process exits once its build ends
    return .awaitExit #[← retire ctx e (some "15") "lake-build-changed"
      [("changed", lakeBuildChanges rec.lakeBuild ctx.lakeBuild)]]
  if rec.keyHash != ctx.keyHash then
    return .awaitExit #[← retire ctx e (some "15") "other-key"
      [("processKeyHash", Json.str rec.keyHash), ("clientKeyHash", Json.str ctx.keyHash),
        ("keyParts", ← keyPartsNote ctx rec)]]
  match ← hello ctx rec with
  | .welcome conn pid => return .done (.resident conn pid rec.startTime e.pfx false)
  | .mismatch => return .awaitExit #[← retire ctx e (some "15") "mismatch"]
  -- It runs and holds its lock but does not answer: a `SIGKILL` would end the build of another
  -- client that it may run
  | .noAnswer =>
    let note ← noAnswerNote ctx rec
    let sig? := if (← buildsNothing e) then some "9" else none
    return .awaitExit #[← retire ctx e sig? "no-answer" note]

/--
The look at the pod registry under `pod.lock`. A reservation before its deadline, an admitted
process that runs and a `retiring` entry whose processes run each occupy a slot. The slot of an entry
whose processes have all exited is freed; an expired reservation, or an admitted process that has
exited while its shell runs on, is retired first. Then the client uses its workspace's process, or
reserves a free slot, or stops the processes idle longest, or builds in its own process (`pod-busy`).
-/
def survey (ctx : Ctx) : IO Step := do
  let root := ctx.podRoot
  let now ← IO.monoMsNow
  let mut live : Array PodRecord := #[]
  let mut taken := 0
  let mut waits : Array PodRecord := #[]
  for (id, e?) in ← listPodRecords root do
    match e? with
    | none =>
      -- An entry of another shape keeps its slot while the process that it names runs
      if ← foreignEntryRuns root id then taken := taken + 1 else removePodRecord root id
    | some e =>
      let serverRuns ← e.serverRuns
      if (e.phase == "reserved" && now < e.deadline) || (e.phase == "admitted" && serverRuns) then
        live := live.push e
      else if ← e.gone then
        e.reap root
      else if e.phase == "retiring" then
        live := live.push e
      else
        let (sig?, why) := if e.phase == "reserved" then (some "9", "start-expired") else (none, "server-gone")
        waits := waits.push (← retire ctx e sig? why)
  unless waits.isEmpty do return .awaitExit waits
  if let some e := live.find? (·.workspace == ctx.workspace) then
    return ← sameWorkspace ctx e
  taken := taken + live.size
  if taken < ctx.settings.podMax then return ← reserve ctx
  -- A `retiring` entry whose process says `idle` lost the client that retired it: it is stopped again
  let mut idle : Array (PodRecord × Nat) := #[]
  for e in live do
    if e.phase == "reserved" then continue
    let some rec ← readRecord? e.pfx | continue
    if rec.format == format && rec.state == "idle" && e.server? == some (ProcId.mk rec.pid rec.startTime) then
      idle := idle.push (e, rec.idleSince)
  let need := taken + 1 - ctx.settings.podMax
  if idle.size < need then return .done (.here "pod-busy")
  let victims := (idle.qsort (fun a b => a.2 < b.2)).extract 0 need
  return .evict (← victims.mapM fun (v, _) => retire ctx v (some "15") "evicted")

/-- Whether `e` is an entry of the client's workspace whose process runs and says it builds. -/
def buildsHere (ctx : Ctx) (e : PodRecord) : BaseIO Bool := do
  unless e.workspace == ctx.workspace && (← e.serverRuns) do return false
  return (← readRecord? e.pfx).any (·.state == "building")

/--
Finds or starts the resident process of the client's workspace and key: the directory, the pod
registry under `pod.lock`, the checks that a process is alive, the key, the connection and the
handshake through `welcome`. `.here reason` where the client builds in its own process: `exit-timeout`
where a process that it waits for has not exited (`awaitExit`).
-/
def connect (settings : Settings) (opts : ClientOptions) (run : Run) : IO Route := do
  let some dir := run.dir? | return .here "dir-not-covered"
  let some pdir ← resolvePodRoot | return .here "dir-not-covered"
  let env ← Std.Internal.UV.System.osEnviron
  let key ← readKey env opts.wsDir opts.sysroot
  let some startTime := run.startTime? | return .here "unreachable"
  let ctx : Ctx := {
    settings, dir, podRoot := pdir, secretRoot := ← secretRoot, workspace := run.workspace, key, keyHash := key.hash
    lakeBuild := ← lakeBuildFiles, me := {pid := run.pid, startTime}
    exe := (← IO.FS.realPath (← IO.appPath)).toString, pushShell := opts.pushShell, retired := run.retired
  }
  -- A client that waits for its workspace's process to end a build prints, once, the line of a fresh
  -- Lake that waits for that build's lock. The process holds the lock only while the build runs: its
  -- record still says `building` while it frees what the build held, when a fresh Lake prints nothing.
  -- Where it then builds in its own process (`exit-timeout`), that build's wait for the lock goes on from this one
  let waitLine := !(← isBuildLockDisabled)
  let mut shown := false
  let lockFile := buildLockFile (FilePath.mk ctx.workspace / defaultLakeDir)
  for _ in [0:16] do
    match ← withPodLock pdir (survey ctx) with
    | .done route => return route
    | .awaitExit entries =>
      if waitLine && !shown then
        if ← (entries.anyM (buildsHere ctx) : BaseIO Bool) then
          if ← buildLockHeld lockFile then
            IO.eprintln (buildLockWaitMessage lockFile)
            shown := true
      unless ← awaitExit entries do
        buildLockWaitShown.set shown
        return .here "exit-timeout"
    | .awaitReady e sameKey => awaitReady pdir e sameKey
    | .evict victims => if let some route ← evict pdir victims then return route
    | .started shell e => return ← finishStart ctx shell e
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
  | exit (status : Nat)
  /-- The process refused the build after its `hello`: it is to exit. Where its load could import
  Lake's configuration environment again (part `configImport`), its imports then. -/
  | mismatch (configImports? : Option Nat)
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
      run.write "resident" pid none status newProcess (ExitFields.ofJson json)
      return .exit status
    else if type == Frame.mismatch then
      let json := (parsePayload? payload).getD Json.null
      if (json.getObjValAs? String "part").toOption == some "configImport" then
        return .mismatch (some ((json.getObjValAs? Nat "configImports").toOption.getD 0))
      return .mismatch none
    else
      break
  let status := (← waitExitStatus pfx 2000).getD 1
  run.write "resident" pid none status newProcess
  return .died status

/-- Ends this process, whose pid is `pid`, as a signal `status - 128` would where `status` says so,
as the shell sees a process that the signal ended (the process's status was its shell's). -/
def reraise (pid status : Nat) : BaseIO Unit := do
  if 128 < status && status < 128 + 65 then
    signal pid (toString (status - 128))
    IO.sleep 2000

/--
The `lake build` client: sends the build to the resident process of its workspace and key, or builds
in its own process with `buildHere`: in Lake's check sandbox, with the process off, inside a resident
build, or where it reaches no process (`Route.here`). `opts?` is what it reads of its command line, or
why that does not parse. Appends its line to the client log (`Settings.logFile?`) where it has one, except in
the sandbox.
-/
public def client (args : List String) (opts? : Except String ClientOptions) (buildHere : BaseIO UInt32) :
    BaseIO UInt32 := do
  let settings ← Settings.read
  if settings.sandbox then return ← buildHere
  let cwd? := (← IO.currentDir.toBaseIO).toOption
  let workspace := match opts? with
    | .ok opts => opts.wsDir.toString
    | .error _ => (cwd?.map (·.toString)).getD ""
  let run : Run := {
    settings, args, atMs := ← wallMs, started := ← IO.monoMsNow, pid := ← selfPid
    workspace, dir? := ← resolveDir settings.dir, retired := ← IO.mkRef #[]
  }
  unless settings.on do return ← run.buildHere "off" buildHere
  if (← IO.getEnv "LAKE_RESIDENT_SERVER").isSome then return ← run.buildHere "inside-resident" buildHere
  let .ok opts := opts? | run.buildHere "unreachable" buildHere
  let mut run := {run with startTime? := (← procInfo? run.pid).map (·.startTime)}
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
      | .ok (.exit status) => return status.toUInt32
      | .ok (.died status) =>
        reraise run.pid status
        return status.toUInt32
      | .ok (.mismatch configImports?) =>
        -- A process whose load could import again hands the build over: a fresh process runs it
        if let some n := configImports? then run := {run with handoverImports? := some n}
        discard <| waitGone pid startTime 60000
      | .error _ =>
        -- The process exits once it has no client: search again
        discard <| waitGone pid startTime 60000
  run.buildHere "unreachable" buildHere

/-- What `lake resident status` gets of a process: the counts of its jobs and stores, the builds it has served (the one
it runs included) and its build cap, the memory reads' count and the timing of the read that started last of those that
have ended, the state and reads of its hash of its Lake build's files; where its watch is not off, the watch's value,
the count of paths named since the last build and at most 100 of them; and, for a `--place` query, one line for each
path asked about. -/
public structure StatusReply where
  jobResults : Nat
  storeEntries : Nat
  builds : Nat
  /-- `LAKE_RESIDENT_MAX_BUILDS` of the process. -/
  buildCap : Nat
  memoryReads : Nat
  memoryReadAtMs : Nat
  memoryReadMs : Nat
  /-- `waiting`, `running`, `paused`, `done` or `stopped` (`lake resident status --hash`). -/
  hash : String
  /-- The hash's reads of at most 64 KiB. -/
  hashPieces : Nat
  watch? : Option String := none
  named : Nat := 0
  namedPaths : Array String := #[]
  place : Array String := #[]

/-- Asks the process of `rec` for its counts (`status` frames), with the paths `place` to place; `none` where it does
not answer. -/
def queryStatus (secretRoot : FilePath) (rec : Record) (workspace : String) (place : Array String) :
    IO (Option StatusReply) := do
  let .welcome conn _ ← sayHello secretRoot rec [
      ("requestKind", Json.str "status"), ("workspace", Json.str workspace)]
    | return none
  let query := if place.isEmpty then Json.mkObj [] else Json.mkObj [("place", toJson place)]
  conn.send (jsonFrame Frame.status query)
  let some (type, payload) ← conn.readFrame? (some 30000) | return none
  unless type == Frame.status do return none
  let some json := parsePayload? payload | return none
  let .ok jobResults := json.getObjValAs? Nat "jobResults" | return none
  let .ok storeEntries := json.getObjValAs? Nat "storeEntries" | return none
  let .ok builds := json.getObjValAs? Nat "builds" | return none
  let .ok buildCap := json.getObjValAs? Nat "buildCap" | return none
  let .ok memoryReads := json.getObjValAs? Nat "memoryReads" | return none
  let .ok memoryReadAtMs := json.getObjValAs? Nat "memoryReadAtMs" | return none
  let .ok memoryReadMs := json.getObjValAs? Nat "memoryReadMs" | return none
  let .ok hash := json.getObjValAs? String "hash" | return none
  let .ok hashPieces := json.getObjValAs? Nat "hashPieces" | return none
  return some {
    jobResults, storeEntries, builds, buildCap, memoryReads, memoryReadAtMs, memoryReadMs, hash, hashPieces
    watch? := (json.getObjValAs? String "watch").toOption
    named := (json.getObjValAs? Nat "named").toOption.getD 0
    namedPaths := (json.getObjValAs? (Array String) "namedPaths").toOption.getD #[]
    place := (json.getObjValAs? (Array String) "place").toOption.getD #[]
  }

/--
`lake resident status`: what the resident process of the workspace in the current directory and of
this Lake build holds of its builds: how many of their jobs have finished, and how many entries their
stores have, with its watch's state; with `place`, where the watch places each of those paths. `none` where no such
process answers, or where `resolvePodRoot` refuses the pod directory. It reads the pod registry and the process's
record without `pod.lock`, never starts, stops, retires or reserves a process, loads no workspace and writes no line to
the client log.
-/
public def status (place : Array String := #[]) : BaseIO (Option StatusReply) := do
  let settings ← Settings.read
  unless settings.on && !settings.sandbox do return none
  let some root ← resolvePodRoot | return none
  let .ok cwd ← IO.currentDir.toBaseIO | return none
  let .ok workspace ← (IO.FS.realPath cwd).toBaseIO | return none
  let .ok lakeBuild ← lakeBuildFiles.toBaseIO | return none
  let secrets ← secretRoot
  for (_, e?) in ← listPodRecords root do
    let some e := e? | continue
    unless e.workspace == workspace.toString && e.lakeBuild == lakeBuild do continue
    let some server := e.server? | continue
    let some rec ← readyRecord? e | continue
    unless rec.lakeBuild == lakeBuild && server == ProcId.mk rec.pid rec.startTime do continue
    if let .ok (some reply) ← (queryStatus secrets rec workspace.toString place).toBaseIO then
      return some reply
  return none

end Lake.Resident
