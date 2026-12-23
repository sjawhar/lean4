/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.CLI.Resident.Dir
public import Lake.Config.Workspace
public import Lake.Load.Config
public import Lake.Util.Log
import Lake.CLI.Resident.Protocol
import Lake.CLI.Resident.Keep
import Lake.CLI.Resident.Memory
import Lake.Load.Lean.Elab
import Lake.Load.Workspace
import Lake.Build.InputLock
import Lake.Build.RemoteExec
import Lake.Build.Module
import Lake.Build.Claim
import Lake.Build.CcIdentity
import Lake.Build.Common
import Lake.Build.Run
import Lake.Build.StampStore
import Lake.Build.UsageCutoff
import Lake.Util.BuildSlots
import Lake.Util.CacheToken
import Lake.Util.Proc
import Lake.Util.Git
import Lake.Util.IO
import Lake.Util.Sha256
import Lake.Config.InstallPath
import Lake.Config.Defaults
import Lake.Load.Manifest
import Lake.Load.Record
import Lake.Load.Toml
import Init.Data.String.Legacy
import Init.Data.String.Search
import Std.Internal.UV.Signal
import Std.Internal.UV.System
import Std.Sync.Mutex
import Std.Data.TreeMap.Raw.Basic
import Init.Data.String.TakeDrop
import Init.Data.Array.QSort
import Init.While
import Init.System.Platform

/-! # The resident Lake process

`lake resident serve --id <id>` holds the loaded workspace of one key (`Lake.CLI.Resident.Key`)
and runs the builds that its clients send, one at a time, as `lake build` runs them, with each
build's environment, directory and output the client's. After a build's `exit` frame, still in the
build's turn, it keeps of the build's store what the watch allows (`Lake.CLI.Resident.Keep`; none with
`LAKE_RESIDENT_WATCH=0`) and frees the rest. A status query (`lake resident status`) counts what it
holds, without a build's turn. From the end of its first build, while it is idle, it computes the
SHA-256 of each file of its Lake build for its record (`Server.startHash`).
-/

open System Lean Std.Internal.UV

namespace Lake.Resident

/-- What a build of the resident process gives `lake build` (`Lake.CLI.Main`). -/
public structure BuildHooks where
  /-- The build's workspace: the kept one where the load's inputs are those of its load, else a new load. -/
  workspace : LoadConfig → LoggerIO Workspace
  /-- The build's cancellation token, which a closed connection sets. -/
  cancelTk : IO.CancelToken

/-- What the resident process calls of `Lake.CLI.Main`. -/
public structure Driver where
  /-- Reads the options of a `lake build` command line, with the build's environment and directory
  applied; `none` for another command, an error where they do not parse. -/
  readOptions : List String → BaseIO (Option (Except String BuildOptions))
  /-- Runs `lake` with these arguments as `Lake.cli` runs them, the build with the hooks. -/
  run : List String → BuildHooks → BaseIO UInt32

/-- An observation of a load's record (`recordLoad`), which the next build takes again (`LoadObs.same`, `gitChecks`). -/
inductive LoadObs where
  /-- The identity of the file at `path`, `none` where it did not exist. -/
  | file (path : FilePath) (id? : Option FileId)
  /-- Whether `path` existed. -/
  | probe (path : FilePath) (found : Bool)
  /-- The real path of `path` (`resolvePath?`), `none` where it did not exist. -/
  | real (path : FilePath) (real? : Option FilePath)
  /-- The `.olean` of `module` that the root of its package in the load's search path gives. -/
  | oleanAt (module : Name) (olean : FilePath)
  /-- A file that could have changed after the load read it: never the same again. -/
  | changed (what : String)
  /-- The answer of `git <args>` in the repository `repo`, that of the package `name`. -/
  | gitOut (name : String) (repo : FilePath) (args : Array String) (answer : Option String)
  /-- The exit status of `git <args>` in the repository `repo`, that of the package `name`. -/
  | gitTest (name : String) (repo : FilePath) (args : Array String) (ok : Bool)
  deriving BEq

/-- The path of a file or path observation. -/
def LoadObs.path? : LoadObs → Option FilePath
  | .file path _ | .probe path _ | .real path _ => some path
  | _ => none

/-- The repository of a `git` observation. -/
def LoadObs.repo? : LoadObs → Option FilePath
  | .gitOut _ repo .. | .gitTest _ repo .. => some repo
  | _ => none

/-- The loaded workspace, with the record of its load. -/
structure LoadedWs where
  ws : Workspace
  opts : BuildOptions
  envView : String
  /-- What the load read, each observation taken at its read (`recordLoad`). -/
  record : Array LoadObs

/-- Why the process exits: the `reason` of its decision in the idle log (`Server.logExit`). -/
inductive ExitReason where
  /-- The idle deadline passed (`Server.idleLoop`). -/
  | idle
  /-- The keep of the build that reached the cap ended (`Server.endBuild`). -/
  | cap
  /-- `SIGTERM` came during a build whose client has gone (`Server.exitIfOrphaned`). -/
  | orphaned
  /-- The pod's memory reached the share, between builds or at a build's end. -/
  | memory
  /-- `SIGTERM` came between builds. -/
  | sigterm
  /-- A file of the Lake build or of the workspace, the workspace itself or the process's own files changed, or its pod
  entry no longer names it (`Server.changed?`). -/
  | changed
  /-- Stores of a build's jobs that a job filled again after their drop (`Server.endBuild`). -/
  | stores
  /-- A build's load could import Lake's configuration environment again: a fresh process runs it
  (`Server.importsAgain`). -/
  | configImport
  /-- A build's load made the process's imports of that environment more than one (`Server.serveBuild`). -/
  | configImports
  /-- `serve` threw once the process was admitted (`Server.acceptLoop` or the writes before it). -/
  | failed

/-- The idle log's `reason` for an exit of this reason. -/
def ExitReason.name : ExitReason → String
  | .idle => "idle"
  | .cap => "cap"
  | .orphaned => "orphaned"
  | .memory => "memory"
  | .sigterm => "sigterm"
  | .changed => "changed"
  | .stores => "stores"
  | .configImport => "configImport"
  | .configImports => "configImports"
  | .failed => "failed"

/-- Whether a decision for this reason ends the process only once its clients have their answers
(`Server.exitOnceAnswered`): a build that runs finishes, and a client that waits for the turn gets `mismatch exiting`.
The decision can come while a build runs or frees what it held, which keeps its backstops: `markFreeing` still moves
the phase, and `exitIfOrphaned` still reads the build's client. -/
def ExitReason.waitsForAnswers : ExitReason → Bool
  | .cap | .configImports | .failed => true
  | _ => false

/-- Where the process is in its exit. -/
inductive ExitState where
  | none
  /-- Asked for at a build's end (`Server.requestExit`): the process exits once no client is served, where `exitIfDue`
  decides it with this reason. `greet` refuses new builds; a client already welcomed still gets its build. -/
  | asked (reason : ExitReason) (detail : String)
  /-- Decided, with its line in the idle log (`Server.decideExit`): no build is admitted and no record is written. A
  decision that waits for answers (`ExitReason.waitsForAnswers`) ends the process once no client is served; the path
  that took any other ends it itself. -/
  | decided (reason : ExitReason)

/-- Where the process is in its builds. -/
inductive Phase where
  | idle
  /-- A build's driver runs. -/
  | building
  /-- From the end of a build, before its `exit` frame (`Server.markFreeing`), until the process has
  freed what the build held (`Server.endBuild`), in the build's turn. -/
  | freeing
  deriving BEq

/-- What the process does at the moment. -/
structure Status where
  phase : Phase := .idle
  /-- Build connections that `greet` welcomed with the cookie, each until its handler leaves. -/
  clients : Nat := 0
  /-- Of those clients, the ones whose terminal handling has ended; their cleanup may still hold the turn. -/
  completedClients : Nat := 0
  /-- The last driver's return, by the monotonic clock in milliseconds; admission before the first build. -/
  idleSince : Nat
  /-- The process's exit: none, asked for or decided (`ExitState`). Only `Server.decideExit` decides it, and only
  `Server.requestExit` asks for it. -/
  exit : ExitState := .none
  /-- Whether the client of the build that runs or frees what it held is connected, until that build's `endBuild` ends
  (`markIdle`, or the decision at the cap); it is cleared in that build's turn, before another build can set its own.
  `none` between builds, and from a decision that does not wait for answers on (`decideExit`). -/
  clientAlive? : Option (IO.Ref Bool) := none
  /-- The build clients that wait for the turn, each from its first failed try (`awaitTurn`) to the step that sets
  `building` for it (`handle`). Only the hash reads it (`holdsHash`): idle, exit and `clients` do not. -/
  waiting : Nat := 0
  /-- The builds that the process has admitted (`handle`), the one that runs included. -/
  builds : Nat := 0

/-- Whether the process's exit is decided: no later build is admitted and no record write follows, since `shutdown`
removes the record outside the status lock. -/
def Status.decided (s : Status) : Bool := s.exit matches .decided _

/-- Whether the hash waits before its next piece (`beforeHashPiece`): a build runs or frees what it held, or a build
client waits for the turn, so that the hash reads no piece between a build and the one queued behind it. -/
def Status.holdsHash (s : Status) : Bool := s.phase != .idle || s.waiting > 0

/-- Cleanup alone must not extend the idle period, but a driver, an unfinished send or another client must. A
connection that `greet` has not welcomed is no client: it could hold the exit for `greet`'s 10 s, again and again. -/
def Status.protectsIdle (s : Status) : Bool :=
  s.phase == .building || s.clients > s.completedClients

/-- The record's `state`: `building` while a build runs or frees what it held, and while a build client that `greet`
counted has not had its build end (`completedClients`); else `idle`. A client that gets no answer from a stopped process
sends it `SIGKILL` only where it does not say `building` (`buildsNothing`), which would end that client's build. -/
def Status.recordState (s : Status) : String :=
  if s.phase != .idle || s.clients > s.completedClients then "building" else "idle"

/-- Rounds the truncated origin up so that the full period elapses before exit. -/
public def idleDelayMs (originMs periodMs nowMs : Nat) : Nat :=
  originMs + periodMs + 1 - nowMs

/-- What the process holds of its builds, which `lake resident status` counts. -/
structure HeldState where
  /-- The store of each build that runs (`buildStoreObserver`). -/
  stores : Array (IO.Ref BuildStore) := #[]
  /-- Job results held outside those stores; the process's own builds hold none. -/
  retained : Array OpaqueJob := #[]
  /-- The kept store of the last build, between builds, where the watch is on (`Reuse.endBuild`). -/
  keptStore? : Option (IO.Ref BuildStore) := none

/-- The finished memory read that started last and the live status counters, published together after a read ends.
Before the first read ends, the reading is the one that the limit alone gives (`pendingReading`), with no read
counted. -/
structure MemoryState where
  reading : MemoryReading
  reads : Nat
  readAtMs : Nat
  readMs : Nat

def MemoryState.read (settings : MemorySettings) : BaseIO MemoryState := do
  let readAtMs ← IO.monoMsNow
  let reading ← Resident.readMemory settings
  return {reading, reads := 1, readAtMs, readMs := (← IO.monoMsNow) - readAtMs}

/-- Reads the pod's memory and publishes the finished reading in `memory`, its count, start and length in one step.
Reads overlap where one takes a second or more: one that ends after a read that started later is counted, but the later
one's reading stays. -/
def readMemoryInto (memory : Std.Mutex MemoryState) (settings : MemorySettings) : BaseIO MemoryReading := do
  let sample ← MemoryState.read settings
  memory.atomically <| modify fun prev =>
    let reads := prev.reads + 1
    if sample.readAtMs ≥ prev.readAtMs then {sample with reads := reads} else {prev with reads := reads}
  return sample.reading

/-- Where the hash of the Lake build's files is (`lake resident status --hash`). -/
inductive HashState where
  /-- No build has ended yet. -/
  | waiting
  /-- The hash reads, or its digests wait for their record write. -/
  | running
  /-- A build runs, or a build client waits for the turn (`Status.holdsHash`): the hash waits before its next piece
  until neither. -/
  | paused
  /-- The record write of the digests has finished: no later write changes them. -/
  | done
  /-- The hash has ended, but the record write of its digests failed; a later record write gives them. -/
  | stopped
  deriving BEq

/-- The name that `lake resident status --hash` prints. -/
def HashState.name : HashState → String
  | .waiting => "waiting"
  | .running => "running"
  | .paused => "paused"
  | .done => "done"
  | .stopped => "stopped"

/-- The hash of the Lake build's files, which starts at the first idle after a build (`Server.startHash`). -/
structure HashProgress where
  state : HashState := .waiting
  /-- The reads of at most 64 KiB that the hash has made (`sha256FileWith`). -/
  pieces : Nat := 0
  /-- Each file's digest where the guard (`LakeBuildFile.sha256?`) gave one, once the digest writer has published
  them. -/
  sha256s : Array (Option String) := #[]

structure Server where
  podRoot : FilePath
  secretPath : FilePath
  pfx : FilePath
  id : String
  pid : Nat
  startTime : Nat
  port : Nat
  workspace : String
  keyHash : String
  cookie : String
  idleMs : Nat
  /-- `LAKE_NO_BUILD_LOCK`, which is part of the key. -/
  buildLockOff : Bool
  startedAt : Nat
  lakeBuild : Array LakeBuildFile
  /-- `LAKE_RESIDENT_HASH_PIECE_DELAY_MS`. -/
  hashPieceDelayMs : Nat
  /-- `LAKE_RESIDENT_TURN_DELAY_MS`. -/
  turnDelayMs : Nat
  /-- `LAKE_RESIDENT_IDLE_LOG`. -/
  idleLog? : Option FilePath
  /-- `LAKE_RESIDENT_HOLD_EXIT` of the environment of the build that the process applied last (`applyRequest`): an exit
  that `exitIfDue` or the idle deadline (`idleLoop`) decides waits once it is logged until the file exists. -/
  holdExit : IO.Ref (Option FilePath)
  /-- `LAKE_RESIDENT_FAIL_ACCEPT` of the environment of the build that the process applied last (`applyRequest`):
  `acceptLoop` throws after an accepted connection where the file exists. -/
  failAccept : IO.Ref (Option FilePath)
  /-- `LAKE_RESIDENT_MAX_BUILDS`: the builds that the process serves before it exits at the end of the last one's
  keep. -/
  buildCap : Nat
  hash : Std.Mutex HashProgress
  sigterm : IO.Promise Int
  status : Std.Mutex Status
  idleChanged : Std.Condvar
  /-- Held by the build that runs. -/
  turn : Std.BaseMutex
  /-- What the process holds of its builds. -/
  held : Std.Mutex HeldState
  kept : IO.Ref (Option LoadedWs)
  /-- The identities of the workspace's files that the process watches, as the last build left them. -/
  watched : IO.Ref (Array (FilePath × Option FileId))
  /-- The digests of the parts of the process's key under its cookie (`Key.partDigests`), once a client of that key has
  said `hello` (`greet`); the record gives them. -/
  keyParts : IO.Ref (Option Json)
  /-- Set where this build's load imported Lake's configuration environment again, which
  `importsAgain` should have handed over (`beforeImportEnv`). -/
  missedHandover : IO.Ref Bool
  /-- The watch and the kept results. -/
  reuse : Reuse
  driver : Driver
  /-- The process's own standard error, which no client's build writes to. -/
  stderr : IO.FS.Stream
  memorySettings : MemorySettings
  /-- The memory read that started last of those that have ended, with counters that only the live status reply gives
  (`MemoryState`). -/
  memory : Std.Mutex MemoryState
  /-- Kept open for the process's life: their handles hold the lock and the signal handler. -/
  lockHandle : IO.FS.Handle
  signalHandler : Signal

def Server.me (st : Server) : ProcId := {pid := st.pid, startTime := st.startTime}

def Server.writeRecord (st : Server) (s : Status) : IO Unit := do
  let sha256s := (← st.hash.atomically get).sha256s
  let r : Record := {
    format, id := st.id, pid := st.pid, startTime := st.startTime, workspace := st.workspace
    keyHash := st.keyHash, lakeBuild := st.lakeBuild, port := st.port, state := s.recordState
    idleSince := s.idleSince, startedAt := st.startedAt, builds := s.builds, buildCap := st.buildCap
    watchSetupMs? := ← st.reuse.setupMs?, keyParts? := ← st.keyParts.get
  }
  Resident.writeRecord st.pfx (r.toJson sha256s (← st.memory.atomically get).reading.toJson)

/-- Sets the status to `s`, and writes the record where its `state` changes (`Status.recordState`), unless an exit is
decided. -/
def Server.setStatus [Monad m] [MonadLiftT (ST IO.RealWorld) m] [MonadLiftT BaseIO m] (st : Server) (s : Status) :
    Std.AtomicT Status m Unit := do
  let prev ← get
  set s
  unless s.decided || s.recordState == prev.recordState do
    discard <| (st.writeRecord s).toBaseIO

/-- The identities of `paths`. -/
def snapshot (paths : Array FilePath) : BaseIO (Array (FilePath × Option FileId)) :=
  paths.mapM fun path => return (path, ← fileId? path)

/-- The workspace's files whose change ends the process (`changed?`). -/
def Server.watchedFiles (st : Server) : Array FilePath :=
  let ws : FilePath := st.workspace
  #[ws / "lakefile.lean", ws / "lakefile.toml", ws / "lake-manifest.json", ws / "lean-toolchain"]

/-- Why the process must exit, if it must: a file of its Lake build, a watched file of the workspace,
the workspace itself or one of its own files changed, or its pod entry no longer names it. With
`idle`, between builds, also where a client retires it: the process then needs no signal to exit. -/
def Server.changed? (st : Server) (idle := false) : BaseIO (Option String) := do
  for f in st.lakeBuild do
    if (← fileId? f.path) != some f.id then return some s!"{f.path} changed"
  for (path, id?) in ← st.watched.get do
    if (← fileId? path) != id? then return some s!"{path} changed"
  unless ← FilePath.isDir (FilePath.mk st.workspace) do return some "the workspace is gone"
  for file in [recordFile st.pfx, st.secretPath, lockFile st.pfx] do
    unless ← file.pathExists do return some s!"{file} is gone"
  let some e ← readPodRecord? st.podRoot st.id | return some "its pod entry is gone"
  if e.server? != some st.me then return some "its pod entry names another process"
  if idle && e.phase == "retiring" then return some "a client retires it"
  return none

/-- Ends the resident process once no client is served (between builds, or after the answers of an exit decided at the
cap, after a second import or on a failure of `serve`), during a build whose client has gone on `SIGTERM`, or before
its admission: removes its files (the record first, so that its shell writes no exit status) and its secret, and
exits. Its pod entry stays for the client that proves its exit. -/
public def shutdown (pfx : FilePath) (id : String) : IO α := do
  removeFiles pfx
  removeSecret id
  IO.Process.forceExit 0

/-- Waits until `file` exists, for at most `maxMs?` milliseconds where given: the hold of a test setting. -/
def holdUntil (file : FilePath) (maxMs? : Option Nat := none) : BaseIO Unit := do
  let start ← IO.monoMsNow
  repeat
    if ← file.pathExists then break
    if let some maxMs := maxMs? then
      if (← IO.monoMsNow) - start ≥ maxMs then break
    IO.sleep 10

/-- The bound of the hold of an idle exit (`idleLoop`): the idle deadline must not leave a process waiting for a test
file for ever. -/
def idleHoldMs : Nat := 30000

/-- Appends an exit's decision to `LAKE_RESIDENT_IDLE_LOG`, where set: the origin and period of the idle deadline, the
decision's time by the monotonic clock, its `reason` (`ExitReason`) and, where the reason has one, its `detail`. -/
def Server.logExit (st : Server) (reason : ExitReason) (origin now : Nat) (detail := "") : BaseIO Unit := do
  if let some log := st.idleLog? then
    appendLogLine log <| Json.mkObj <| [("pid", toJson st.pid), ("startTime", toJson st.startTime),
      ("originMs", toJson origin), ("periodMs", toJson st.idleMs), ("decidedAtMs", toJson now),
      ("reason", Json.str reason.name)] ++ (if detail.isEmpty then [] else [("detail", Json.str detail)])

/-- Decides the process's exit, in the caller's hold of the status lock, where none is decided yet: sets `exit` to
`decided reason`, appends the decision to the idle log (`logExit`) and wakes `idleChanged`. Returns whether it decided;
where an exit is decided already it changes nothing, so the idle log holds one decision of each process. A caller sets
any field of its own before the call: a status that it read before would erase the decision. -/
def Server.decideExit [Monad m] [MonadLiftT (ST IO.RealWorld) m] [MonadLiftT BaseIO m] (st : Server)
    (reason : ExitReason) (detail := "") : Std.AtomicT Status m Bool := do
  let s ← get
  if s.decided then return false
  set {s with exit := .decided reason, clientAlive? := if reason.waitsForAnswers then s.clientAlive? else none}
  st.logExit reason s.idleSince (← IO.monoMsNow) detail
  st.idleChanged.notifyAll
  return true

/-- Exits once no client is served (`clients`), for the exit that a build's end asked for (`ExitState.asked`), else for
the pod's memory, `SIGTERM` or a change (`changed?`): decides it (`decideExit`) under the status, then, after releasing
that lock, waits for the hold of the build that the process applied last (`holdExit`) and joins the background task,
whose record notification takes the lock too. That join has no bound: where the task does not stop, the idle deadline
ends the process (`idleLoop`). -/
def Server.exitIfDue (st : Server) (checkFiles memoryOver : Bool) : IO Unit := do
  let due ← st.status.atomically do
    let s ← get
    if s.decided || s.phase != .idle || s.clients > 0 then return false
    let why? : Option (ExitReason × String) ← do
      if let .asked reason detail := s.exit then pure (some (reason, detail))
      else if memoryOver then pure (some (.memory, ""))
      else if ← st.sigterm.isResolved then pure (some (.sigterm, ""))
      else if checkFiles then pure ((← st.changed? (idle := true)).map ((ExitReason.changed, ·)))
      else pure none
    let some (reason, detail) := why? | return false
    st.decideExit reason detail
  if due then
    if let some hold ← st.holdExit.get then holdUntil hold
    discard st.reuse.requestStop
    st.reuse.stopBackground
    shutdown st.pfx st.id

/-- Has the process exit once no client is served (`exitIfDue`), for `reason` with `detail`, unless an exit is asked
for or decided already. -/
def Server.requestExit (st : Server) (reason : ExitReason) (detail := "") : BaseIO Unit :=
  discard <| (show IO Unit from st.status.atomically do
    modify fun s => if s.exit matches .none then {s with exit := .asked reason detail} else s).toBaseIO

/-- Exits where a decision that waits for its clients' answers (`ExitReason.waitsForAnswers`) is taken and no client is
served: each build client that waited for the turn has had its `mismatch` frame. -/
def Server.exitOnceAnswered (st : Server) : IO Unit := do
  let s ← st.status.atomically get
  if let .decided reason := s.exit then
    if reason.waitsForAnswers && s.clients == 0 then shutdown st.pfx st.id

/-- The deadline has its own worker: neither maintenance nor a completed build's cleanup may postpone it.
Origins only advance, so sleeping to an older deadline is safe; every wake rechecks the status. An idle exit that it
decides waits once logged for the hold of the build that the process applied last (`holdExit`), for at most
`idleHoldMs`. At the deadline it ends the process also where another exit is decided, whose hold, join of the background
task or clients' answers need not end: that exit's decision is logged, so it logs none of its own and waits for no
hold. -/
partial def Server.idleLoop (st : Server) : IO Unit := do
  let (delay, decided) ← st.status.atomicallyOnce st.idleChanged
    (do return !(← get).protectsIdle)
    (do
      let delay := idleDelayMs (← get).idleSince st.idleMs (← IO.monoMsNow)
      if delay > 0 then return (delay, false)
      return (0, ← st.decideExit .idle))
  if delay == 0 then
    if decided then
      if let some hold ← st.holdExit.get then holdUntil hold (some idleHoldMs)
    discard st.reuse.requestStop
    shutdown st.pfx st.id
  else
    IO.sleep (min delay 4294967295).toUInt32
    st.idleLoop

/-- Exits on `SIGTERM` during a build whose client has gone where no other client is connected: the
build's client is the only one counted (`clients` counts each build connection from its welcome to its
end, one that waits in `awaitTurn` too). The process defers `SIGTERM` for the build of a client, and a
build with no client ends as `lake` ends on the signal; `shutdown` removes the record first and exits. A decision that
does not wait for answers clears the build's client (`Status.clientAlive?`), and its path ends the process; under one
that waits for answers, whose line is written, this ends the process with no line of its own. -/
def Server.exitIfOrphaned (st : Server) : IO Unit :=
  st.status.atomically do
    let s ← get
    unless s.phase != .idle && s.clients == 1 && (← st.sigterm.isResolved) do return
    let some alive := s.clientAlive? | return
    unless ← alive.get do
      discard <| st.decideExit .orphaned
      shutdown st.pfx st.id

/-- Reads the pod's memory (`readMemoryInto`) unless a build runs or frees what it held (`Phase`), whose jobs the read
would compete with; whether the reading has reached the share, `false` where it does not read. No exit acts on a
reading during a build (`exitIfDue`), and a build's end reads after the build has released the turn, unless the next
build has been admitted (`handle`). -/
def Server.readMemory (st : Server) : BaseIO Bool := do
  if (← st.status.atomically get).phase != .idle then return false
  return (← readMemoryInto st.memory st.memorySettings).over

/-- Writes the record in the current phase, under the status lock, unless an exit is decided (`Status.decided`): the
end of the process's first memory read gives the record its reading so (`serve`). -/
def Server.rewriteRecord (st : Server) : BaseIO Unit :=
  discard <| (show IO Unit from st.status.atomically do
    let s ← get
    unless s.decided do st.writeRecord s).toBaseIO

/-- Fixed 500 ms deadlines for the watch's drain (`Reuse.drain`) and exit checks; every second deadline reads the pod's
memory where no build runs or frees what it held (`readMemory`). Late work never moves the following deadlines. -/
partial def Server.timerLoop (st : Server) (deadline : Nat) (readNext := false) : IO Unit := do
  let now ← IO.monoMsNow
  if now < deadline then IO.sleep (deadline - now).toUInt32
  if readNext then discard st.readMemory
  st.reuse.drain
  st.exitIfDue (checkFiles := true) (memoryOver := (← st.memory.atomically get).reading.over)
  st.timerLoop (deadline + 500) (!readNext)

/-- A build request of a client. -/
structure BuildRequest where
  args : List String
  cwd : FilePath
  env : Array (String × String)
  stdoutTty : Bool
  stderrTty : Bool

def BuildRequest.fromJson? (j : Json) : Except String BuildRequest := do
  let env ← (← (← j.getObjVal? "env").getObj?).toArray.mapM fun (name, value) => do
    return (name, ← value.getStr?)
  return {
    args := (← j.getObjValAs? (Array String) "args").toList
    cwd := ← j.getObjValAs? String "cwd"
    env
    stdoutTty := (j.getObjValAs? Bool "stdoutTty").toOption.getD false
    stderrTty := (j.getObjValAs? Bool "stderrTty").toOption.getD false
  }

/-- The `mismatch` frame that names `part`, the part of a `hello` that differs, with `fields`. -/
def Server.mismatch (st : Server) (part : String) (fields : List (String × Json) := []) : ByteArray :=
  jsonFrame Frame.mismatch (Json.mkObj ([("part", Json.str part), ("pid", toJson st.pid)] ++ fields))

/-- What a client asks for in its `hello`. -/
inductive Greeting where
  /-- A build. -/
  | build
  /-- The counts of `lake resident status` (`Server.answerStatus`). -/
  | status

inductive HandlerState where
  | serving
  | waiting
  | completed
  deriving BEq

/--
Reads the client's `hello` and answers it: `welcome` after the cookie, the format, the workspace and,
for a build, the key; `mismatch` where one but the cookie differs, or where a build comes while the
process is to exit. A status query compares no key and is answered in every state. A first frame
that does not carry the cookie closes the connection with no answer. The first build client of the process's key gives
it the digests of that key's parts (`keyParts`), from the key that its `hello` carries.
-/
def Server.greet (st : Server) (conn : Conn) : IO (Option Greeting) := do
  let some (type, payload) ← conn.readFrame? (some 10000) (maxLen := 1024 * 1024) | return none
  unless type == Frame.hello do return none
  let some hello := parsePayload? payload | return none
  let .ok cookie := hello.getObjValAs? String "cookie" | return none
  unless sameSecret cookie st.cookie do return none
  -- A `hello` without `requestKind` asks for a build
  let kind := (hello.getObjValAs? String "requestKind").toOption.getD "build"
  unless kind == "build" || kind == "status" do return none
  let isBuild := kind == "build"
  let part? :=
    if (hello.getObjValAs? Nat "format").toOption != some format then some "format"
    else if (hello.getObjValAs? String "workspace").toOption != some st.workspace then some "workspace"
    else if isBuild && (hello.getObjValAs? String "keyHash").toOption != some st.keyHash then some "key"
    else none
  if isBuild && part?.isNone && (← st.keyParts.get).isNone then
    if let .ok key := hello.getObjVal? "key" then
      if Key.jsonHash key == st.keyHash then st.keyParts.set (some (Key.partDigests key st.cookie))
  -- A build counts as a client from the step that checks the exit: the idle exit either refuses it here or waits for it
  let part? ← st.status.atomically do
    let s ← get
    let exiting := !(s.exit matches .none) || (← st.sigterm.isResolved)
    let part? := if isBuild && exiting then some "exiting" else part?
    if isBuild && part?.isNone then st.setStatus {s with clients := s.clients + 1}
    return part?
  if let some part := part? then
    conn.send (st.mismatch part)
    return none
  try
    conn.send (jsonFrame Frame.welcome (Json.mkObj [("pid", toJson st.pid)]))
  catch e =>
    if isBuild then
      st.status.atomically do
        let s ← get
        st.setStatus {s with clients := s.clients - 1}
        st.idleChanged.notifyAll
    throw e
  return some (if isBuild then .build else .status)

/--
Waits for the build's turn; gives the stop's generation and when it requested the stop, by the monotonic clock in
milliseconds. From its first failed try it counts the client in `Status.waiting` and sets its handler state,
before any line goes out, so that the hash waits with it (`Status.holdsHash`); `handle` stops counting it in the step
that sets `building`. A client that waits behind a build whose driver runs gets, once, the line
that `Workspace.withBuildLock` prints while it waits for the workspace's build lock
(`LAKE_NO_BUILD_LOCK` is part of the key, so it is the process's own). Behind a build that frees what
it held (`Phase.freeing`) it waits silently: that build has ended for its client.
-/
def Server.awaitTurn (st : Server) (conn : Conn) (handler : IO.Ref HandlerState) : IO (Nat × Nat) := do
  let requestMs ← IO.monoMsNow
  let generation ← st.reuse.requestStop
  repeat
    if ← st.turn.tryLock then return (generation, requestMs)
    let phase ← st.status.atomically do
      unless (← handler.get) == .waiting do
        handler.set .waiting
        modify fun s => {s with waiting := s.waiting + 1}
      return (← get).phase
    match phase with
    | .building =>
      unless st.buildLockOff do
        let lakeDir := match ← st.kept.get with
          | some k => k.ws.root.lakeDir
          | none => FilePath.mk st.workspace / defaultLakeDir
        let line := buildLockWaitMessage (buildLockFile lakeDir) ++ "\n"
        discard <| (conn.send (outFrame 2 line.toUTF8)).toBaseIO
      break
    | .freeing => break
    -- The holder of the turn has just taken it, or has freed what its build held and releases it
    | .idle => IO.sleep 10
  st.turn.lock
  return (generation, requestMs)

/-- The file that the test setting `name` of the build's environment `env` names, where set and not empty. -/
def envHold? (env : Array (String × String)) (name : String) : Option FilePath :=
  (env.find? (·.1 == name)).bind fun (_, path) => if path.isEmpty then none else some (FilePath.mk path)

/-- Makes the process's environment and directory the client's, with `LAKE_RESIDENT_SERVER`, and gives the watch the
client's drain hold (`Watch.drainHold`) and the process its exit hold and its accept failure (`Server.holdExit`,
`Server.failAccept`). From here on only the build reads the environment: no job of an earlier build runs, the
background walk and check have stopped (`Reuse.stopBackground`), and the drains of the timer and of a status query,
which run beside this, read their hold from the watch, as an exit and `acceptLoop` read theirs from the process. -/
def Server.applyRequest (st : Server) (req : BuildRequest) : IO Unit := do
  if let some w := st.reuse.watch? then
    w.drainHold.set (envHold? req.env "LAKE_RESIDENT_WATCH_DRAIN_HOLD")
  st.holdExit.set (envHold? req.env "LAKE_RESIDENT_HOLD_EXIT")
  st.failAccept.set (envHold? req.env "LAKE_RESIDENT_FAIL_ACCEPT")
  for (name, _) in ← Std.Internal.UV.System.osEnviron do
    unless req.env.any (·.1 == name) do Std.Internal.UV.System.osUnsetenv name
  for (name, value) in req.env do
    Std.Internal.UV.System.osSetenv name value
  Std.Internal.UV.System.osSetenv "LAKE_RESIDENT_SERVER" (toString st.pid)
  IO.Process.setCurrentDir req.cwd

/-- Gives each value that `Lake.Resident.processState` classes `reset` the value of a new process. -/
def resetProcessState (stderr : IO.FS.Stream) : BaseIO Unit := do
  resetCcIdentity
  resetClaimSightings
  resetHardLinkDirs
  resetInputLockState stderr
  resetModuleState
  resetRemoteExecState
  resetRemoteReadProbe
  resetStampCache
  resetParsedUsages
  resetBuildSlots
  CacheToken.reset
  lendingWorkers.set false
  buildStoreObserver.set none
  resetKeepHooks
  resetLinkRecord

/-- The `Lake.Env` fields that the load reads (`Lake.Resident.lakeEnvFields`, class `load`). -/
def envLoadView (e : Lake.Env) : String :=
  "\n".intercalate [
    s!"{repr e.lake}", s!"{repr e.lean}", s!"{repr e.elan?}", e.reservoirApiUrl, e.githashOverride,
    toString (e.pkgUrlMap.toList.map fun (name, url) => s!"{name}={url}"), toString e.noCache,
    toString e.noSystemCache, toString (e.lakeCache?.map (·.dir)), toString (e.lakeSystemCache?.map (·.dir)),
    toString e.lakeConfig?, toString e.initLeanPath, toString e.initLeanSrcPath,
    toString e.initSharedLibPath, toString e.initPath, e.toolchain
  ]

/-- The configuration files that `resolveConfigFile` tries, in its order, for the configuration name `rel` of the
package in `dir`: `rel` where it has an extension, else `rel` with `.lean`, then with `.toml`. A copy of the load's rule
for `importsAgain`'s prediction, which decides no reuse. -/
def configCandidates (dir rel : FilePath) : Array FilePath :=
  let file := dir / rel
  if file.extension.isSome then #[file] else #[file.addExtension "lean", file.addExtension "toml"]

/-- The files whose package entries a load applies over the root manifest's, in this order
(`Workspace.materializeDeps`): the package overrides `overrides`, then the `--packages` files. A copy of the load's rule
for `importsAgain`'s prediction, which decides no reuse. -/
def overrideSources (overrides : FilePath) (opts : BuildOptions) : Array FilePath :=
  #[overrides] ++ opts.packagesFiles

/-- What the recorder of a load holds (`recordLoad`). -/
structure LoadRecord where
  obs : Array LoadObs := #[]
  /-- The load applied no override that the next load applies (`LoadRead.updatePath`), or fetched a revision that is no
  commit id (`LoadRead.movingRev`): no workspace is kept. -/
  unkept : Bool := false
  /-- The wall clock (`wallMs`) when the last import of a lakefile's modules started (`LoadRead.importStart`). -/
  importStart : Nat := 0

/-- The step of a file's change time: a module of an import whose change time is less than this before the import's
start could have been written after the import read it. -/
def changeStepMs : Nat := 2000

/-- The recorder of the load of a build that loads (`Lake.loadObserver`): adds to `record` an observation of each read
that the load notes, taken at that moment. Identical observations are held once; `wrote` replaces those of its path. -/
def recordLoad (record : IO.Ref LoadRecord) (read : LoadRead) : BaseIO Unit := do
  let add (o : LoadObs) : BaseIO Unit :=
    record.modify fun r => if r.obs.contains o then r else {r with obs := r.obs.push o}
  match read with
  | .read path => add (.file path (← fileId? path))
  | .probe path found => add (.probe path found)
  | .realPath path real? => add (.real path real?)
  | .gitOut name repo args answer => add (.gitOut name repo args answer)
  | .gitTest name repo args ok => add (.gitTest name repo args ok)
  | .wrote path =>
    record.modify fun r => {r with obs := r.obs.filter (·.path? != some path)}
    -- A directory's own identity changes with each entry made in it: the load reads only whether it exists
    if ← path.isDir then add (.probe path true) else add (.file path (← fileId? path))
  | .importStart =>
    let now ← wallMs
    record.modify ({· with importStart := now})
  | .imported modules files =>
    -- Lean's import opens the files itself, so each identity is taken after it: a file whose change time is not before
    -- the import's start, less the step, or whose size is not the size read, may hold other bytes than the import read
    let since : Int := ((((← record.get).importStart - changeStepMs) * 1000000 : Nat) : Int)
    for mod in modules do
      match ← (findOLean mod).toBaseIO with
      | .error _ => add (.changed mod.toString)
      | .ok olean =>
        add (.oleanAt mod olean)
        let parts := #[olean, olean.addExtension "server", olean.addExtension "private",
          olean.withExtension "ir.sig", olean.withExtension "ir"]
        for (file, size) in files do
          unless parts.contains file do continue
          match ← fileId? file with
          | some id =>
            if id.ctime < since && id.size.toNat == size then add (.file file (some id))
            else add (.changed file.toString)
          | none => add (.changed file.toString)
  | .updatePath overridesFile packagesEntries =>
    let entries? ← (Manifest.tryLoadEntries overridesFile).toBaseIO
    let applied := match entries? with
      | .ok entries => entries.isEmpty && packagesEntries == 0
      | .error _ => false
    unless applied do record.modify ({· with unkept := true})
  | .movingRev .. => record.modify ({· with unkept := true})

/-- Whether the observation `o`, taken again now, is the same, with the load's search path `sp`; `git` observations are
`gitChecks`'. -/
def LoadObs.same (sp : System.SearchPath) (o : LoadObs) : BaseIO Bool := do
  match o with
  | .file path id? => return (← fileId? path) == id?
  | .probe path found => return (← path.pathExists) == found
  | .real path real? => return (← resolvePath? path) == real?
  | .oleanAt mod olean =>
    -- With no root cache (`findOLean`'s), as a fresh Lake's first lookup
    let .ok (some found) ← (Lean.SearchPath.findWithExt sp "olean" mod).toBaseIO | return false
    return found == olean
  | .changed _ => return false
  | .gitOut .. | .gitTest .. => return true

/-- `ws` with the `Lake.Env` of this build, whose fields that the load reads are those of its load. -/
def withEnv (ws : Workspace) (env : Lake.Env) : Workspace where
  raw := {ws.raw with lakeEnv := env}
  wf := ⟨ws.size_packages_pos, ws.packages_wsIdx, ws.depIdxs_packages⟩

/-- What the checks of the load's inputs give: the build's options, and the kept workspace where the
load's inputs are those of its load, with the warnings that its load would log. -/
structure LoadCheck where
  opts? : Option BuildOptions := none
  /-- The kept workspace, with its load's record, where the checks so far found the load's inputs unchanged. -/
  candidate? : Option LoadedWs := none
  /-- The kept workspace with this build's `Lake.Env`, and its load's warnings, where every check passed. -/
  kept? : Option (Workspace × Array String) := none

/--
Checks the load's inputs but the `git` repositories (`gitChecks`): the options of the command line that the load reads,
the `Lake.Env` fields that it reads, and each other observation of the kept load's record, taken again
(`LoadObs.same`). `-R` and `--update` always load again.
-/
def Server.loadInputs (st : Server) (args : List String) : IO LoadCheck := do
  let some (.ok opts) ← st.driver.readOptions args | return {}
  let some k ← st.kept.get | return {opts? := opts}
  unless opts.sameLoad k.opts && envLoadView opts.lakeEnv == k.envView do return {opts? := opts}
  let sp := opts.lakeEnv.leanSearchPath
  for o in k.record do
    unless ← o.same sp do return {opts? := opts}
  return {opts? := opts, candidate? := k}

/-- The arguments of `GitRepo.hasNoDiff`, whose answer `false` `materializeGitRepo` warns of. -/
def diffArgs : Array String := #["diff", "--exit-code", "HEAD"]

/-- Runs again, in each repository on a task of its own and in the recorded order, each `git` query that the kept load
recorded of it, and keeps the workspace only where every answer is the same, with the warning of `materializeGitRepo`
for each repository whose working tree had local changes. -/
def gitChecks (check : LoadCheck) : BaseIO LoadCheck := do
  let some k := check.candidate? | return check
  let some opts := check.opts? | return check
  let mut repos : Array (FilePath × Array LoadObs) := #[]
  for o in k.record do
    let some repo := o.repo? | continue
    match repos.findIdx? (·.1 == repo) with
    | some i => repos := repos.modify i fun (r, queries) => (r, queries.push o)
    | none => repos := repos.push (repo, #[o])
  let tasks ← repos.mapM fun (dir, queries) => BaseIO.asTask (prio := .dedicated) do
    let repo : GitRepo := ⟨dir⟩
    -- Without its `.git`, `git` would answer for a repository above it
    unless ← repo.gitExists do return false
    for q in queries do
      match q with
      | .gitOut _ _ args answer => if (← repo.captureGit? args) != answer then return false
      | .gitTest _ _ args ok => if (← repo.testGit args) != ok then return false
      | _ => pure ()
    return true
  for task in tasks do
    unless ← IO.wait task do return check
  let warnings := k.record.filterMap fun
    | .gitTest name repo args false =>
      if args == diffArgs then some s!"{name}: repository has local changes:\n  {repo}" else none
    | _ => none
  return {check with kept? := some (withEnv k.ws opts.lakeEnv, warnings)}

/-- The bytes of a build's output that wait at most before they are sent. -/
def outChunk : Nat := 65536

/-- How long a build's output that is no terminal's waits at most before it is sent, in milliseconds. -/
def outFlushMs : UInt32 := 20

/-- What waits: each run of one stream's bytes, and their size. -/
abbrev Pending := Array (UInt8 × Array ByteArray) × Nat

/--
A build's output to its client: both streams, in the order the build writes them, sent as `out` frames on
`fd` 1 or 2. A frame is a send that its writer awaits, and a no-change build writes a line for each
message of each module it replays, so the bytes of a stream that is no terminal's wait: they go out as one
frame for each run of one stream's bytes once `outChunk` bytes wait, every `outFlushMs`
(`OutBuffer.flusher`) and at the build's end (`Server.reply`). A terminal's stream sends each write and
each flush at once, after what waits. What the build writes after the client left, after it called an
exit (`exitBuild`) or after the buffer closed, is dropped.
-/
structure OutBuffer where
  conn : Conn
  alive : IO.Ref Bool
  /-- What waits, one stream's run at a time. -/
  pending : Std.Mutex Pending
  /-- Set, under `pending`'s lock, where the buffer closed: the flusher stops. -/
  closed : IO.Ref Bool

def OutBuffer.new (conn : Conn) (alive : IO.Ref Bool) : BaseIO OutBuffer :=
  return {conn, alive, pending := ← Std.Mutex.new (#[], 0), closed := ← IO.mkRef false}

/-- Sends what waits, in order, one frame for each run; `pending`'s lock is held. -/
def OutBuffer.sendPending (b : OutBuffer) : Std.AtomicT Pending IO Unit := do
  let (runs, _) ← modifyGet fun s => (s, ((#[], 0) : Pending))
  for (fd, parts) in runs do
    unless ← b.alive.get do return
    let bytes := parts.foldl (· ++ ·) (ByteArray.emptyWithCapacity (parts.foldl (· + ·.size) 0))
    try b.conn.send (outFrame fd bytes) catch _ => b.alive.set false

/-- Sends what waits; with `close`, the buffer then takes nothing more. -/
def OutBuffer.flush (b : OutBuffer) (close := false) : IO Unit :=
  b.pending.atomically do
    if close then b.closed.set true
    b.sendPending

/-- Adds what the build writes on `fd` to what waits, and sends all that waits where the stream is a
terminal's or `outChunk` bytes wait. -/
def OutBuffer.write (b : OutBuffer) (fd : UInt8) (tty : Bool) (bytes : ByteArray) : IO Unit := do
  if bytes.isEmpty || !(← b.alive.get) then return
  if (← buildExit.get) matches .exited _ then return
  b.pending.atomically do
    if ← b.closed.get then return
    let (runs, size) ← modifyGet fun s => (s, ((#[], 0) : Pending))
    let runs := if runs.back?.any (·.1 == fd) then
        runs.modify (runs.size - 1) fun (_, parts) => (fd, parts.push bytes)
      else runs.push (fd, #[bytes])
    set ((runs, size + bytes.size) : Pending)
    if tty || size + bytes.size ≥ outChunk then b.sendPending

/-- Sends what waits every `outFlushMs`, until the buffer closes. -/
partial def OutBuffer.flusher (b : OutBuffer) : IO Unit := do
  IO.sleep outFlushMs
  unless ← b.closed.get do
    b.flush
    b.flusher

/-- The stream of `fd` (1 or 2): a terminal's flush sends what waits; another's leaves it to the flusher. -/
def OutBuffer.stream (b : OutBuffer) (fd : UInt8) (tty : Bool) : IO.FS.Stream := {
  flush := if tty then b.flush else pure (), read := fun _ => pure .empty, write := b.write fd tty
  getLine := pure "", putStr := fun s => b.write fd tty s.toUTF8, isTty := pure tty
}

/-! ## The relay of descriptors 1 and 2

A build's thread writes to the client's streams (`IO.setStdout` and `IO.setStderr` are per thread), but native code, a
preload and a child that inherits the process's descriptors write to descriptors 1 and 2, which the client made null
(`spawnProcess`). During each build's driver they are pipes whose bytes go to the client's streams (`FdRelays`). The
request's checks before it (`serveBuild`) and the keep and the freeing after it are the process's own work, which a
fresh Lake does not do: a kept build skips its load and what the load writes, as a cached target skips its job. A
pipe's bytes keep their order and reach the client after each write to the build's Lean streams that comes before them,
but a reader adds them, so they can also come after writes that follow them; the two pipes keep no order between them.
No other thread of the process writes to descriptors 1 and 2 during a build, or the build's client would get it: the
timer, the accept loop, the status replies, the hash and the idle deadline write to files and connections alone, and
the watch's background walk and check (`Reuse.startBackground`), the keep and the freeing run outside builds
(`Reuse.stopBackground`, `endBuild`). Only the runtime's message of a panic on such a thread would reach the client. An
exit that the build calls first gives the client what the pipes hold then (`FdRelays.deliver`), as an ended process
keeps what it wrote. Where `pipeFd` makes no pipe (off Linux, and on Linux on an architecture other than x86-64, AArch64
and RISC-V), a build runs with descriptors 1 and 2 as they are.
-/

/-- `fflush` of C's `stdout` and `stderr`. Not `fflush(NULL)`: it takes the lock of every `FILE`, which a Lean handle's
read (`fread`) holds while it waits for bytes. -/
@[extern c inline "({
%:if defined(__linux__)
  extern int fflush(void *); extern void *stdout; extern void *stderr;
  fflush(stdout); fflush(stderr);
%:endif
  lean_box(0);
})"]
opaque flushCStdio : BaseIO Unit

/-- Points descriptor `fd` at a new pipe, whose write end it is alone, so that a spawned child inherits it: gives
`copy <<< 32 ||| readEnd`, where `copy` is a copy of the descriptor as it was and `readEnd` the pipe's read end,
non-blocking, both close-on-exec; else `1 <<< 63 ||| errno`, with the descriptor unchanged. `ENOSYS` (38) off Linux and
on an architecture other than x86-64, AArch64 and RISC-V, whose `O_CLOEXEC` and `O_NONBLOCK` values it uses.
-/
@[extern c inline "({
%:if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__) || defined(__riscv))
  extern int pipe2(int *, int); extern int fcntl(int, int, ...); extern int dup2(int, int); extern int close(int);
  extern int *__errno_location(void);
  int p_[2]; int c_ = -1; uint64_t r_;
  if (pipe2(p_, 0x80000) < 0) {
    r_ = ((uint64_t)1 << 63) | (uint32_t)*__errno_location();
  } else if ((c_ = fcntl((int)#1, 1030, 3)) < 0 || fcntl(p_[0], 4, 0x800) < 0 || dup2(p_[1], (int)#1) < 0) {
    r_ = ((uint64_t)1 << 63) | (uint32_t)*__errno_location();
    if (c_ >= 0) close(c_);
    close(p_[0]);
    close(p_[1]);
  } else {
    close(p_[1]);
    r_ = ((uint64_t)(uint32_t)c_ << 32) | (uint32_t)p_[0];
  }
  r_;
%:else
  ((uint64_t)1 << 63) | 38;
%:endif
})"]
opaque pipeFd (fd : UInt32) : BaseIO UInt64

/-- Points descriptor `fd` at the target of `copy` (`dup2`) and closes `copy`. -/
@[extern c inline "({
%:if defined(__linux__)
  extern int dup2(int, int); extern int close(int); extern int *__errno_location(void);
  while (dup2((int)#2, (int)#1) < 0 && (*__errno_location() == 4 || *__errno_location() == 16)) {}
  close((int)#2);
%:endif
  lean_box(0);
})"]
opaque restoreFd (fd copy : UInt32) : BaseIO Unit

/-- Waits until `fd` has bytes to read or no write end is left (`poll`). -/
@[extern c inline "({
%:if defined(__linux__)
  extern int poll(void *, unsigned long, int); extern int *__errno_location(void);
  struct { int fd; short events; short revents; } q_ = {(int)#1, 1, 0};
  while (poll(&q_, 1, -1) < 0 && *__errno_location() == 4) {}
%:endif
  lean_box(0);
})"]
opaque pollFd (fd : UInt32) : BaseIO Unit

/-- `read(fd, buf, min cap 65536)`, again where a signal interrupts it: `errno` (0 where the read succeeded) and the
bytes read, in an array of their size; none where no write end is left. -/
@[extern c inline "({
%:if defined(__linux__)
  extern long read(int, void *, unsigned long); extern int *__errno_location(void);
  unsigned char s_[65536];
  unsigned long n_ = #2 < sizeof s_ ? #2 : sizeof s_;
  long r_;
  while ((r_ = read((int)#1, s_, n_)) < 0 && *__errno_location() == 4) {}
  uint32_t e_ = 0;
  if (r_ < 0) { e_ = (uint32_t)*__errno_location(); r_ = 0; }
  lean_object * b_ = lean_alloc_sarray(1, (size_t)r_, (size_t)r_);
  for (long i_ = 0; i_ < r_; i_++) lean_sarray_cptr(b_)[i_] = s_[i_];
%:else
  lean_object * b_ = lean_alloc_sarray(1, 0, 0);
  uint32_t e_ = 38;
%:endif
  lean_object * p_ = lean_alloc_ctor(0, 2, 0);
  lean_ctor_set(p_, 0, lean_box_uint32(e_));
  lean_ctor_set(p_, 1, b_);
  p_;
})"]
opaque readFd (fd : UInt32) (cap : USize) : BaseIO (UInt32 × ByteArray)

/-- The bytes that `fd` holds to read (`ioctl` `FIONREAD`, 0x541B), 0 where that fails; 0 off Linux and on an
architecture other than x86-64, AArch64 and RISC-V. -/
@[extern c inline "({
%:if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__) || defined(__riscv))
  extern int ioctl(int, unsigned long, ...);
  int n_ = 0;
  if (ioctl((int)#1, 0x541B, &n_) < 0) n_ = 0;
  (uint32_t)n_;
%:else
  (uint32_t)0;
%:endif
})"]
opaque pendingFd (fd : UInt32) : BaseIO UInt32

/-- `close(fd)`. -/
@[extern c inline "({
%:if defined(__linux__)
  extern int close(int);
  close((int)#1);
%:endif
  lean_box(0);
})"]
opaque closeFd (fd : UInt32) : BaseIO Unit

/-- The relay of descriptor `fd` (1 or 2) through a pipe, for one build. -/
structure FdRelay where
  fd : UInt32
  /-- A copy of the descriptor as it was before the build. -/
  copy : UInt32
  readEnd : UInt32
  /-- Where the pipe's bytes go while the relay copies. -/
  out : ByteArray → BaseIO Unit
  /-- Held over each read and the copy of its bytes: whether the read end is open, and whether the relay copies. -/
  state : Std.Mutex (Bool × Bool)
  /-- The callers of `ahead` that wait for `state`'s lock. -/
  waiting : IO.Ref Nat

/-- Runs `k` under `state`'s lock before the reader's next read: the lock is not fair, and the reader takes it again at
once while a child writes. -/
def FdRelay.ahead (r : FdRelay) (k : Std.AtomicT (Bool × Bool) BaseIO α) : BaseIO α := do
  r.waiting.modify (· + 1)
  let a ← r.state.atomically k
  r.waiting.modify (· - 1)
  return a

/-- Gives `out`, while the relay copies, the bytes that the pipe holds now (`FIONREAD`) and none that a child writes
later, which could come without end; the caller holds `state`'s lock. -/
def FdRelay.deliver (r : FdRelay) : Std.AtomicT (Bool × Bool) BaseIO Unit := do
  let (isOpen, copying) ← get
  unless isOpen && copying do return
  let mut left := (← pendingFd r.readEnd).toNat
  while left > 0 do
    let (err, bytes) ← readFd r.readEnd (min left 65536).toUSize
    if err != 0 || bytes.isEmpty then break
    r.out bytes
    left := left - bytes.size

/-- The relay's reader, on a thread of its own, until no write end is left: once the build has restored the
descriptor, at once, or once each child that inherited it has exited. It takes `state`'s lock for one read and its copy
at a time, and not while an `ahead` waits, so that `finish` and an exit's `deliver` wait for one read at most, however
fast a child writes. What arrives once the relay no longer copies it drops, so that such a child neither blocks on a
full pipe nor gets `SIGPIPE`, and the next build does not wait for it. Only the reader closes the read end: a close by
another thread could free the number while the reader's `poll` waits on it, for a new descriptor to take. -/
partial def FdRelay.reader (r : FdRelay) : BaseIO Unit := do
  pollFd r.readEnd
  while (← r.waiting.get) > 0 do IO.sleep 1
  let isOpen ← r.state.atomically do
    let (err, bytes) ← readFd r.readEnd 65536
    -- `EAGAIN`: `deliver` took the bytes that `poll` saw
    if err != 0 then return true
    if bytes.isEmpty then
      closeFd r.readEnd
      modify fun (_, copying) => (false, copying)
      return false
    if (← get).2 then r.out bytes
    return true
  if isOpen then r.reader

/-- The relay of descriptor `fd`, which `pipeFd fd` pointed at a pipe with the answer `v`, to `buf` as the build's
writes to its stream `fd`, a terminal's where `tty` holds; fails where `v` is an error. -/
def FdRelay.start (buf : OutBuffer) (fd : UInt32) (tty : Bool) (v : UInt64) : IO FdRelay := do
  if v >>> 63 == 1 then
    throw <| IO.userError s!"could not point descriptor {fd} at a pipe (errno {v &&& 0xffffffff})"
  let r : FdRelay := {
    fd, copy := (v >>> 32).toUInt32, readEnd := v.toUInt32, state := ← Std.Mutex.new (true, true)
    waiting := ← IO.mkRef 0
    out := fun bytes => discard <| (buf.write fd.toUInt8 tty bytes).toBaseIO
  }
  discard <| BaseIO.asTask (prio := .dedicated) r.reader
  return r

/-- Gives the descriptor its target from before the build again. -/
def FdRelay.restore (r : FdRelay) : BaseIO Unit :=
  restoreFd r.fd r.copy

/-- After `restore`: gives `out` what the pipe holds, which holds each byte written before the restore, and has the
reader drop what arrives later. -/
def FdRelay.finish (r : FdRelay) : BaseIO Unit :=
  r.ahead do
    r.deliver
    modify fun (isOpen, _) => (isOpen, false)

/-- The relays of descriptors 1 and 2 of a build. -/
structure FdRelays where
  out : FdRelay
  err : FdRelay

/-- Points descriptors 1 and 2 at relays to `buf`, once what C's streams hold has gone to their targets from before:
`none`, with both unchanged, where `pipeFd` makes no pipe (`ENOSYS`); fails, with both unchanged, where it cannot make
one. -/
def FdRelays.start (buf : OutBuffer) (outTty errTty : Bool) : IO (Option FdRelays) := do
  flushCStdio
  let v ← pipeFd 1
  if v == (1 : UInt64) <<< 63 ||| 38 then return none
  let out ← FdRelay.start buf 1 outTty v
  let v ← pipeFd 2
  match ← (FdRelay.start buf 2 errTty v).toBaseIO with
  | .ok err => return some {out, err}
  | .error e =>
    out.restore
    out.finish
    throw e

/-- Ends both relays: what C's streams hold goes to the pipes before descriptors 1 and 2 are restored, and each byte
written before the restore goes to `buf` before this returns. -/
def FdRelays.stop (rs : FdRelays) : BaseIO Unit := do
  flushCStdio
  rs.out.restore
  rs.err.restore
  rs.out.finish
  rs.err.finish

/-- Runs at an exit that the build calls (`BuildExit.resident`), before the exit drops the build's writes: gives `buf`
what C's streams and the pipes hold then. -/
def FdRelays.deliver (rs : FdRelays) : BaseIO Unit := do
  flushCStdio
  rs.out.ahead rs.out.deliver
  rs.err.ahead rs.err.deliver

/-- A build that `handling` set up. -/
structure Handled where
  req : BuildRequest
  /-- Set when the client's connection ends. -/
  cancelTk : IO.CancelToken
  /-- Whether the client's connection is open. -/
  alive : IO.Ref Bool
  buf : OutBuffer
  out : IO.FS.Stream
  err : IO.FS.Stream

def readBuildRequest (conn : Conn) : IO (Option BuildRequest) := do
  let some (type, payload) ← conn.readFrame? (some 60000) | return none
  unless type == Frame.build do return none
  let some json := parsePayload? payload | return none
  return (BuildRequest.fromJson? json).toOption

/--
Applies a decoded request only after the previous background work and store have stopped and dropped.
The client's connection cancels the build, as `--fail-fast` does.
-/
def Server.handling (st : Server) (conn : Conn) (req : BuildRequest) (generation : Nat) : IO Handled := do
  let cancelTk ← IO.CancelToken.new
  let alive ← IO.mkRef true
  st.status.atomically (modify fun s => {s with clientAlive? := some alive})
  let watch ← conn.socket.recv? 1
  discard <| IO.mapTask (t := watch.result?) fun _ => do
    alive.set false
    cancelTk.set
    st.exitIfOrphaned
  st.applyRequest req
  let buf ← OutBuffer.new conn alive
  discard <| IO.asTask (prio := .dedicated) buf.flusher
  let out := buf.stream 1 req.stdoutTty
  let err := buf.stream 2 req.stderrTty
  resetProcessState err
  st.held.atomically (modify fun h => {h with keptStore? := none})
  buildStoreObserver.set <| some fun store =>
    st.held.atomically (modify fun h => {h with stores := h.stores.push store})
  st.reuse.handling generation
  return {req, cancelTk, alive, buf, out, err}

/-- The configuration file of the package in `dir` as `resolveConfigFile` finds `rel` (`configCandidates`); `none` where
there is none. For `importsAgain`'s prediction, which decides no reuse. -/
def resolveConfig? (dir rel : FilePath) : BaseIO (Option FilePath) :=
  (configCandidates dir rel).findM? (·.pathExists)

/-- The packages that the TOML configuration file `file` of the package in `dir` requires; `none` where
it cannot be read or parsed. For `importsAgain`'s prediction, which decides no reuse. -/
def tomlRequires? (lakeEnv : Lake.Env) (wsDir dir file : FilePath) : BaseIO (Option (Array Name)) := do
  let (config?, _) ← (loadTomlConfig {lakeEnv, wsDir, pkgDir := dir, relConfigFile := file, configFile := file}).run? {}
  return config?.map (·.depConfigs.map (·.name))

/-- The directory of the package of `entry`, as `PackageEntry.materialize` makes it. A copy of the load's rule for
`importsAgain`'s prediction, which decides no reuse. -/
def entryDir (wsDir relPkgsDir : FilePath) (entry : PackageEntry) : FilePath :=
  match entry.src with
  | .path dir copy => if copy then wsDir / relPkgsDir / entry.dirName else wsDir / dir
  | .git (subDir? := subDir?) .. =>
    let gitDir := wsDir / relPkgsDir / entry.dirName
    match subDir? with
    | some subDir => gitDir / subDir
    | none => gitDir

/-- The package entries of each of the override sources `sources` (`overrideSources`), in their order; `none` where one
cannot be read or parsed. A missing source has none (`Manifest.tryLoadEntries`). For `importsAgain`'s prediction, which
decides no reuse. -/
def readOverrides? (sources : Array FilePath) : BaseIO (Option (Array (Array PackageEntry))) := do
  let mut all := #[]
  for file in sources do
    let .ok entries ← (Manifest.tryLoadEntries file).toBaseIO | return none
    all := all.push entries
  return some all

/-- The root manifest in `wsDir`, with each package entry that a load reads before it materializes the packages
(`Workspace.materializeDeps`): the manifest's, then those of the override sources `overrides` (`readOverrides?`), an
entry in place of an earlier one of its name, with each name in the order of the files; `none` where the root has no
manifest that can be read. A copy of the load's rule for `importsAgain`'s prediction, which decides no reuse. -/
def readEntries? (wsDir : FilePath) (overrides : Array (Array PackageEntry)) :
    BaseIO (Option (Manifest × NameMap PackageEntry × Array Name)) := do
  let .ok (some manifest) ← (Manifest.load? (wsDir / defaultManifestFile)).toBaseIO | return none
  let add (acc : NameMap PackageEntry × Array Name) (entry : PackageEntry) :=
    (acc.1.insert entry.name entry, acc.2.push entry.name)
  let init := manifest.packages.foldl add (mkNameMap PackageEntry, #[])
  let (entries, names) := overrides.foldl (fun acc source => source.foldl add acc) init
  return some (manifest, entries, names)

/-- Keeps `ws`, which this build loaded, with the record of its load (`recordLoad`), unless the record marks it unkept
(`LoadRecord.unkept`): the next load could apply overrides that this one did not, or fetch another revision. Each
observation was taken at its read, so that a change made during the load shows at the next build
(`Server.loadInputs`). -/
def Server.keep (st : Server) (ws : Workspace) (opts : BuildOptions) (record : LoadRecord) : BaseIO Unit := do
  if record.unkept then return
  st.kept.set (some {ws, opts, envView := envLoadView opts.lakeEnv, record := record.obs})

/--
Predicts whether this build's load could import Lake's configuration environment again, in a process that has imported
it (`importEnvMisses`): the import would copy the imported files, so the build goes to a fresh process instead
(`serveBuild`). It decides no reuse, which the kept load's record decides (`Server.loadInputs`, `gitChecks`). The check
lists the configuration files that the load would read from the inputs that the load reads, with no import: the root
that it loads (`-f`), and each package that the root requires, which the root's `lake-manifest.json`,
`.lake/package-overrides.json` and the `--packages` files locate, in the order that `Workspace.materializeDeps` reads
them. A TOML configuration names its requirements; a Lean one is elaborated to give them, so it may require each package
that those files name. The load could import again where, under the build's search path, a `lakefile.lean`'s key is not
in `importEnvCache` (`configImportCached`), where a package's directory is missing (the load clones it), where one of
those inputs cannot be read or parsed, or with `--update`. A process that keeps no workspace could. A wrong prediction
costs a fresh process, or an import that `missedHandover` records, never a stale workspace.
-/
def Server.importsAgain (st : Server) (check : LoadCheck) : IO Bool := do
  if check.kept?.isSome || (← importEnvMissCount) == 0 then return false
  let some opts := check.opts? | return false
  let some k ← st.kept.get | return true
  if opts.updateDeps then return true
  -- The load's search path, which `loadWorkspaceRoot` sets again
  searchPathRef.set opts.lakeEnv.leanSearchPath
  let wsDir := opts.wsDir
  let some root ← resolveConfig? wsDir (opts.configFile?.getD defaultConfigFile) | return true
  let some overrides ← readOverrides? (overrideSources k.ws.packageOverridesFile opts) | return true
  let some (manifest, entries, names) ← readEntries? wsDir overrides | return true
  let relPkgsDir := manifest.packagesDir?.getD k.ws.relPkgsDir
  let mut configs : Array (FilePath × FilePath) := #[(wsDir, root)]
  let mut seen : NameSet := {}
  let mut i := 0
  while i < configs.size do
    let (dir, file) := configs[i]!
    i := i + 1
    let mut required := names
    if file.extension == some "lean" then
      unless ← configImportCached file do return true
    else
      let some toml ← tomlRequires? opts.lakeEnv wsDir dir file | return true
      required := toml
    for name in required do
      if seen.contains name then continue
      seen := seen.insert name
      let some entry := entries.find? name | return true
      let pkgDir := entryDir wsDir relPkgsDir entry
      unless ← pkgDir.isDir do return true
      let some config ← resolveConfig? pkgDir entry.configFile | return true
      configs := configs.push (pkgDir, config)
  return false

/--
The second point of the build's `LAKE_RESIDENT_HOLD_LOAD` hold `<file>`, which the load runs after each import of a
lakefile's modules (`afterImportEnv`), so that a test can replace a module's file once the import has read it: where
`<file>.import` exists, appends a line to `<file>.import.held`, then waits until `<file>.import.go` exists. The first
point still holds and writes its line at each load.
-/
def Server.importHold (st : Server) : BaseIO (BaseIO Unit) := do
  let some hold ← envPath? "LAKE_RESIDENT_HOLD_LOAD" | return pure ()
  let armed := hold.addExtension "import"
  return do
    unless ← armed.pathExists do return
    appendLogLine (armed.addExtension "held") (Json.mkObj [("pid", toJson st.pid)])
    holdUntil (armed.addExtension "go")

/-- Ends a load: disarms its recorder (`Lake.loadObserver`) and its import hold (`importHold`), drops the imported
environments that the next load must not reuse, and, once the process has imported, has a later import record that
`importsAgain` missed it (`missedHandover`). -/
def Server.endLoad (st : Server) : BaseIO Unit := do
  loadObserver.set none
  afterImportEnv.set (pure ())
  -- The next load imports again a lakefile's imports other than Lean's and Lake's
  forgetWorkspaceImportEnvs
  if (← importEnvMissCount) > 0 then beforeImportEnv.set (st.missedHandover.set true)

/-- Runs the build: Lake's own `lake build` of the request, on the kept workspace where `check` allows
it. Returns the exit code of `lake` and whether the build loaded the workspace. A build that loads records its load's
reads (`recordLoad`) from before the driver parses the command line, whose read of the `--packages` files the load
applies, to the end of the load, and keeps the workspace with that record (`keep`). A load drops the kept results, which
hold the old workspace's objects, and gives the watch the new workspace's directories (`Reuse.onLoad`) before the
build's first module check. The build's streams are the client's: this thread's Lean streams, and descriptors 1 and 2
where `FdRelays.start` relays them, which each way out of the driver restores before the `exit` frame, and whose bytes
an exit that the build calls gives the client first (`FdRelays.deliver`). -/
def Server.runBuild (st : Server) (h : Handled) (check : LoadCheck) : IO (UInt32 × Bool) := do
  let loaded ← IO.mkRef false
  let record? : Option (BuildOptions × IO.Ref LoadRecord) ← if check.kept?.isSome then pure none else
    check.opts?.mapM fun opts => do return (opts, ← IO.mkRef {})
  let hooks : BuildHooks := {
    cancelTk := h.cancelTk
    workspace := fun config => do
      if let some (ws, warnings) := check.kept? then
        for warning in warnings do logWarning warning
        return ws
      if let some hold ← envPath? "LAKE_RESIDENT_HOLD_LOAD" then
        appendLogLine (hold.addExtension "held") (Json.mkObj [("pid", toJson st.pid)])
        holdUntil hold
      st.kept.set none
      st.reuse.beforeLoad
      afterImportEnv.set (← st.importHold)
      let ws ← tryFinally (loadWorkspace config) st.endLoad
      loaded.set true
      st.reuse.onLoad ws
      if let some (opts, record) := record? then st.keep ws opts (← record.get)
      return ws
  }
  let relays? ← FdRelays.start h.buf h.req.stdoutTty h.req.stderrTty
  buildExit.set (.resident h.err (relays?.elim (pure ()) (·.deliver)))
  let prevOut ← IO.setStdout h.out
  let prevErr ← IO.setStderr h.err
  let rc ← try
    if let some (_, record) := record? then loadObserver.set (some (recordLoad record))
    let rc ← st.driver.run h.req.args hooks
    let endedAt ← IO.monoMsNow
    st.status.atomically do
      modify fun s => {s with idleSince := endedAt}
      st.idleChanged.notifyAll
    pure rc
  finally
    -- Where the driver ends before the load, which disarms it (`endLoad`)
    loadObserver.set none
    discard <| IO.setStdout prevOut
    discard <| IO.setStderr prevErr
    if let some relays := relays? then relays.stop
  return (rc, ← loaded.get)

/-- Moves the process to `freeing` at the end of a build, before its `exit` frame: takes the identities of the
watched files as the build left them, so that an edit during the freeing ends the process at its next build
(`changed?`), and has a build that comes from then on wait for the turn silently (`awaitTurn`). Under a decided exit
it moves the phase too, so that once the build's client has completed the idle deadline can end a process whose
`endBuild` does not end (`protectsIdle`), and writes no record. -/
def Server.markFreeing (st : Server) : BaseIO Unit := do
  st.watched.set (← snapshot st.watchedFiles)
  st.status.atomically do
    let s := {(← get) with phase := .freeing}
    set s
    -- The origin must be readable even if cleanup never finishes.
    unless s.decided do discard <| (st.writeRecord s).toBaseIO

/--
The SHA-256 of the Lake build's file `f`, given only where the file's identity just before the open and
just after the last piece is the one recorded for the process (`f.id`): a file replaced or changed
before or during the hash, or one that cannot be read, gives `none`, so that no digest of another file
stands beside the recorded identity. `beforePiece` runs before each read of a piece (`sha256FileWith`).
-/
public def LakeBuildFile.sha256? (f : LakeBuildFile) (beforePiece : IO Unit) : BaseIO (Option String) := do
  let path := FilePath.mk f.path
  if (← fileId? path) != some f.id then return none
  let .ok digest ← (sha256FileWith path beforePiece).toBaseIO | return none
  if (← fileId? path) != some f.id then return none
  return some digest.hex

/--
Runs before each piece of the hash: after a piece, sleeps `LAKE_RESIDENT_HASH_PIECE_DELAY_MS`; then,
while a build runs or a build client waits for the turn (`Status.holdsHash`), waits until neither, so
that a build competes with at most the piece being read. It reads the phase and the waiting clients
in one read of the status, in brief steps of its lock, and holds no lock while it waits.
-/
def Server.beforeHashPiece (st : Server) : IO Unit := do
  if st.hashPieceDelayMs > 0 then
    if (← st.hash.atomically get).pieces > 0 then IO.sleep st.hashPieceDelayMs.toUInt32
  if (← st.status.atomically get).holdsHash then
    st.hash.atomically (modify fun h => {h with state := .paused})
    repeat
      IO.sleep 20
      unless (← st.status.atomically get).holdsHash do break
  st.hash.atomically (modify fun h => {h with state := .running, pieces := h.pieces + 1})

/-- Publishes the hash's digests and writes them to the record where the process is idle and no exit is decided;
whether it wrote. Its caller holds the turn, so no build writes the record meanwhile; it holds the status, so that no
exit removes the record under the write, nor before it (`Status.decided`). -/
def Server.writeDigests (st : Server) (sha256s : Array (Option String)) : IO Bool := do
  st.hash.atomically (modify fun h => {h with sha256s})
  st.status.atomically do
    let s ← get
    if s.phase != .idle || s.decided then return false
    st.writeRecord s
    return true

/--
Starts the hash of the Lake build's files on a task of its own, at the first idle after a build
(`markIdle`): the process is idle before its first build too, but that build must not compete with the
hash. Once the hash has ended, the digest writer waits for the turn, which a build holds, and writes the
digests (`writeDigests`); the hash is `done` once that write has finished, `stopped` where it failed.
-/
def Server.startHash (st : Server) : BaseIO Unit := st.status.atomically do
  if (← get).decided then return
  let start ← st.hash.atomically do
    if (← get).state != .waiting then return false
    modify fun h => {h with state := .running}
    return true
  unless start do return
  let hashed ← BaseIO.asTask (prio := .dedicated) <| st.lakeBuild.mapM (·.sha256? st.beforeHashPiece)
  discard <| BaseIO.mapTask (t := hashed) (prio := .dedicated) fun sha256s => do
    st.turn.lock
    let written ← (st.writeDigests sha256s).toBaseIO
    st.turn.unlock
    st.hash.atomically (modify fun h => {h with state := if written matches .ok true then .done else .stopped})

/-- Moves the process to `idle` and publishes its record (`Status.recordState`) without moving the build-end origin past
reply or cleanup. Under a decided exit it only ends the build's client (`Status.clientAlive?`): the one client counted
next can be one that waits for its `mismatch` frame. -/
def Server.markIdle (st : Server) : BaseIO Unit := do
  st.status.atomically do
    let s ← get
    if s.decided then
      set {s with clientAlive? := none}
      return
    let s := {s with phase := .idle, clientAlive? := none}
    set s
    st.idleChanged.notifyAll
    discard <| (st.writeRecord s).toBaseIO
  st.startHash

/-- The number of entries of `store`. -/
def storeSize (store : BuildStore) : Nat :=
  DPHashMap.foldl (fun n _ _ => n + 1) 0 store

/--
Gives the pages of what a build freed back to the system. Under mimalloc an object freed on another
thread goes back to the page of the thread that allocated it, and only that thread gives an empty page
back (`Lean.ModuleUsage.releaseThreadMemory`), so the pages of the task pool's idle workers would stay
resident until the next build. One task on each worker of the pool as the runtime starts it
(`LEAN_NUM_THREADS` where it names a number above zero, else the machine's processors) waits until
all have started, at most 100 ms, so that no worker runs two of them, then releases its worker's
pages; then the calling thread releases its own.
-/
def releasePoolMemory : BaseIO Unit := do
  let n := (← envNat? "LEAN_NUM_THREADS").getD 0
  let workers := if n > 0 then n else max 1 (System.Platform.Internal.getHardwareConcurrency ()).toNat
  let started ← IO.mkRef 0
  let tasks ← (Array.range workers).mapM fun _ => BaseIO.asTask do
    started.modify (· + 1)
    let deadline := (← IO.monoMsNow) + 100
    repeat
      if (← started.get) ≥ workers || (← IO.monoMsNow) ≥ deadline then break
      IO.sleep 1
    ModuleUsage.releaseThreadMemory
  for task in tasks do IO.wait task
  ModuleUsage.releaseThreadMemory

/--
Frees what a build held, after its `exit` frame and in its turn, so that a build that comes meanwhile
waits for it: on a task of their own, which it awaits, keeps what the watch allows of the build's store
(`Reuse.endBuild`, which counts as held) and empties the stores of its jobs; gives each
value that `processState` classes `reset` the value of a new process, with the process's own standard
error in place of the client's, and gives the freed pages back to the system (`releasePoolMemory`,
on this thread too, which ran the build's driver), unless a build that comes stopped the keep. A store that a job of
the build filled again stays counted: the process then gives no pages back, runs no other build (`serveBuild`) and
exits once its clients have their answers. Then moves the process back to `idle`. After the keep of the build that
reached the cap (`Server.buildCap`) it does none of that: it decides the process's exit (`decideExit`, `cap`), which
then publishes nothing more.
-/
def Server.endBuild (st : Server) : BaseIO Unit := do
  let held ← st.held.atomically get
  let freeing ← BaseIO.asTask (prio := .dedicated) do
    -- The keep (`Reuse.endBuild`) reads the build's store before it is emptied
    let keptStore? ← st.reuse.endBuild
    let dropStart ← IO.monoMsNow
    for store in held.stores do store.set {}
    st.reuse.noteStoreDrop dropStart
    return (keptStore?, ← held.stores.filterM fun store => do return storeSize (← store.get) > 0)
  let (keptStore?, left) ← IO.wait freeing
  st.held.atomically (set ({stores := left, keptStore?} : HeldState))
  let cap ← st.status.atomically do
    unless (← get).builds ≥ st.buildCap do return false
    unless ← st.decideExit .cap do return false
    modify fun s => {s with clientAlive? := none}
    return true
  if cap then
    discard st.reuse.requestStop
    return
  -- The build that stopped the keep waits only for the stop and the drop: it resets the process's state
  -- itself (`handling`), and its own end gives the pages back
  let stopped ← st.reuse.keepStopped
  unless stopped do resetProcessState st.stderr
  -- A refilled store's jobs may still hold the workers, which the release's tasks would wait for
  if !left.isEmpty then st.requestExit .stores s!"{left.size} stores refilled after their drop"
  else if !stopped then releasePoolMemory
  st.markIdle
  unless (← st.status.atomically get).decided do
    st.reuse.startBackground (resetProcessState st.stderr) releasePoolMemory do
      discard <| (show IO Unit from st.status.atomically do
        let s : Status ← get
        if s.phase == .idle && !s.decided then st.writeRecord s).toBaseIO

/--
What `lake resident status` reports of `held`: how many jobs of its stores, of its kept store and of
its retained results have finished, and how many entries those stores have. It waits for no job.
-/
def HeldState.counts (held : HeldState) : BaseIO (Nat × Nat) := do
  let mut jobResults := 0
  let mut storeEntries := 0
  for store in held.stores ++ held.keptStore?.toArray do
    let tasks := DPHashMap.foldl (fun ts _ job => ts.push job.task.toOpaque) (#[] : Array OpaqueJobTask)
      (← store.get)
    storeEntries := storeEntries + tasks.size
    for task in tasks do
      if ← IO.hasFinished task then jobResults := jobResults + 1
  for job in held.retained do
    if ← IO.hasFinished job.task then jobResults := jobResults + 1
  return (jobResults, storeEntries)

/-- Answers a status query: reads its `status` frame, with the paths to place (`place`), and sends the
counts of what the process holds (`HeldState.counts`), the builds it has admitted and its cap (`Status.builds`,
`Server.buildCap`), the hash's state and reads (`HashProgress`) and the watch's fields (`Reuse.statusFields`), with no
build's turn and no change to the process but the watch's drain. -/
def Server.answerStatus (st : Server) (conn : Conn) : IO Unit := do
  let some (type, payload) ← conn.readFrame? (some 10000) | return
  unless type == Frame.status do return
  let place := ((parsePayload? payload).bind fun j => (j.getObjValAs? (Array String) "place").toOption).getD #[]
  let (jobResults, storeEntries) ← (← st.held.atomically get).counts
  let watch ← st.reuse.statusFields place
  let memory ← st.memory.atomically get
  let hash ← st.hash.atomically get
  let builds := (← st.status.atomically get).builds
  conn.send <| jsonFrame Frame.status <| Json.mkObj <| [
    ("jobResults", toJson jobResults), ("storeEntries", toJson storeEntries),
    ("builds", toJson builds), ("buildCap", toJson st.buildCap),
    ("memoryReads", toJson memory.reads), ("memoryReadAtMs", toJson memory.readAtMs),
    ("memoryReadMs", toJson memory.readMs), ("hash", Json.str hash.state.name),
    ("hashPieces", toJson hash.pieces)] ++ watch

/-- This process's peak resident size (`VmHWM` of `/proc/self/status`), in KiB. -/
def selfPeakKiB? : BaseIO (Option Nat) := do
  let .ok text ← (IO.FS.readFile "/proc/self/status").toBaseIO | return none
  for line in text.splitOn "\n" do
    if line.startsWith "VmHWM:" then
      return ((line.splitOn " ").filter (!·.isEmpty))[1]?.bind (·.toNat?)
  return none

/-- From the build's end through the write of the `exit` frame: the build's status is the exit code
that it called an exit with (`exitBuild`), else that of `lake`. The build's output goes out, then the
process moves to `freeing` (`markFreeing`), then the frame; `handle` frees what the build held after it.
Where the process ends after the build (`serveBuild`), the frame gives its peak resident size. -/
def Server.reply (st : Server) (conn : Conn) (h : Handled) (result : Except IO.Error (UInt32 × Bool)) : IO Unit := do
  let exited ← buildExit.get
  buildExit.set .process
  let (status, reloaded) ← match result with
    | .ok (rc, reloaded) =>
      match exited with
      | .exited code => pure (code.toUInt32, reloaded)
      | _ => pure (rc, reloaded)
    | .error e => do
      h.err.putStrLn s!"error: the resident Lake process could not run the build: {e}"
      pure (1, false)
  h.buf.flush (close := true)
  let watch ← st.reuse.summary
  st.markFreeing
  if let some build ← st.reuse.build.get then build.exitAt.set (← wallMs)
  if ← h.alive.get then
    let configImports ← importEnvMissCount
    let peak? ← if configImports > 1 then selfPeakKiB? else pure none
    conn.send <| jsonFrame Frame.exit <| Json.mkObj <| [
      ("exit", toJson status.toNat), ("reloaded", toJson reloaded),
      ("configImports", toJson configImports), ("missedHandover", toJson (← st.missedHandover.get))] ++
      (peak?.map fun peak => ("peakKiB", toJson peak)).toList ++ watch.toJsonFields

/-- Serves one build, whose turn this connection holds, up to its `exit` frame (`reply`), or up to a
`mismatch` frame where a change ends the process first, or where the build's load could import Lake's
configuration environment again (`importsAgain`, part `configImport`): the client then sends the build
to a fresh process. A load that left the process's imports at more than one decides its exit (`configImports`), which
waits for its clients' answers. -/
def Server.serveBuild (st : Server) (conn : Conn) (req : BuildRequest) (generation : Nat) : IO Unit := do
  -- No build runs on stores that an earlier build's `endBuild` could not empty
  unless (← st.held.atomically get).stores.isEmpty do
    conn.send (st.mismatch "exiting")
    return
  let h ← st.handling conn req generation
  if let some part ← st.changed? then
    h.buf.flush (close := true)
    conn.send (st.mismatch part)
    st.requestExit .changed part
    return
  st.missedHandover.set false
  let check ← (do gitChecks (← st.loadInputs h.req.args)).toBaseIO
  if let .ok check := check then
    if ← st.importsAgain check then
      h.buf.flush (close := true)
      conn.send (st.mismatch "configImport" [("configImports", toJson (← importEnvMissCount))])
      st.requestExit .configImport
      return
  let result ← (show IO (UInt32 × Bool) from do st.runBuild h (← IO.ofExcept check)).toBaseIO
  st.reply conn h result
  -- A load that imported twice, a first load's two imports arrays or a missed handover: the process
  -- holds no copy of the imported files past this build, and builds for no client that waits for the turn
  if (← importEnvMissCount) > 1 then
    discard <| st.status.atomically (st.decideExit .configImports s!"{← importEnvMissCount} imports")

/-- Ends a build client's service, including its queued or completed count, with the record's state that follows
(`Status.recordState`). -/
def Server.leave (st : Server) (handler : HandlerState) : BaseIO Unit :=
  st.status.atomically do
    let s ← get
    st.setStatus {s with
      clients := s.clients - 1
      waiting := if handler == .waiting then s.waiting - 1 else s.waiting
      completedClients := if handler == .completed then s.completedClients - 1 else s.completedClients}
    st.idleChanged.notifyAll

/-- Serves one connection: the `hello`, then a status query at once, or a build in its turn, which it
keeps until it has freed what the build held (`endBuild`). -/
def Server.handle (st : Server) (socket : TCP.Socket) : IO Unit := do
  let conn ← Conn.new socket
  match ← (st.greet conn).toBaseIO with
  | .ok (some .status) =>
    -- A status query is no client of the process: its lifetime does not wait for the query
    discard <| (st.answerStatus conn).toBaseIO
    return
  | .ok (some .build) =>
    let handler ← IO.mkRef HandlerState.serving
    try
      let some req ← readBuildRequest conn | throw <| IO.userError "invalid resident build frame"
      let (generation, requestMs) ← st.awaitTurn conn handler
      st.reuse.stopBackground requestMs
      try
        -- A test setting: a wider handoff from the turn to `building`, for the tests of what happens in it
        if st.turnDelayMs > 0 then IO.sleep st.turnDelayMs.toUInt32
        let admitted ← st.status.atomically do
          let s ← get
          if s.decided then return false
          let prev ← handler.swap HandlerState.serving
          set {s with
            phase := .building, builds := s.builds + 1
            waiting := if prev == HandlerState.waiting then s.waiting - 1 else s.waiting}
          st.idleChanged.notifyAll
          return true
        if admitted then
          try
            st.status.atomically do st.writeRecord (← get)
            st.serveBuild conn req generation
          finally
            if (← st.status.atomically get).phase == .building then st.markFreeing
            -- `freeing` precedes the terminal send; only its return or failure permits an idle exit.
            st.status.atomically do
              handler.set .completed
              modify fun s => {s with completedClients := s.completedClients + 1}
              st.idleChanged.notifyAll
            st.endBuild
        else
          -- A decision that waits for its clients' answers (`ExitReason.waitsForAnswers`): this client starts a new
          -- process
          conn.send (st.mismatch "exiting")
      finally
        st.turn.unlock
    catch _ => pure ()
    finally
      st.leave (← handler.get)
  | _ => pure ()
  st.exitOnceAnswered
  -- A build that ends with `AnonPages` at the share: the process exits once its clients have their answers
  if ← st.readMemory then st.requestExit .memory
  st.exitIfDue (checkFiles := false) (memoryOver := false)

/-- Accepts each connection, served on a thread of its own. Where the file that `LAKE_RESIDENT_FAIL_ACCEPT` of the
build applied last names exists (`failAccept`), it throws after an accepted connection instead, as a failure of the
listener would (`serve`'s catch). -/
partial def Server.acceptLoop (st : Server) (listener : TCP.Socket) : IO Unit := do
  let accepted ← listener.accept
  if let some (.ok socket) ← IO.wait accepted.result? then
    if let some file ← st.failAccept.get then
      if ← file.pathExists then throw <| IO.userError s!"LAKE_RESIDENT_FAIL_ACCEPT: {file} exists"
    discard <| IO.asTask (prio := .dedicated) (st.handle socket)
  st.acceptLoop listener

/-- How long past its reservation's deadline a ready process still waits for its admission, for a
client that admitted it just before the deadline. -/
def admissionGraceMs : Nat := 1000

/-- What `startServe` gives `serve` once a client has admitted the process: the server, its listener, its first memory
read and the admission's time by the monotonic clock. -/
structure Admitted where
  st : Server
  listener : TCP.Socket
  firstRead : Task MemoryReading
  now : Nat

/--
Starts the resident process of id `id`, which a client reserved in the pod registry. It publishes its
identity in its private record, takes `<id>.lock` and checks the reservation: where it is missing,
expired or retiring, the process exits without loading. It then listens on a port of `127.0.0.1`,
writes the cookie and its endpoint, and waits until a client admits it. It
reads the registry and never writes it or takes `pod.lock`. Its record carries from its first write the
reading that the memory limit alone gives (`pendingReading`); its first read of `/proc/meminfo` starts once the
endpoint is written, and its end gives the record that read (`Server.rewriteRecord`). Gives the exit code where it ends
before its first record.
-/
def startServe (id : String) (driver : Driver) : IO (Except UInt32 Admitted) := do
  let settings ← Settings.read
  let some dir ← resolveDir settings.dir | return .error 1
  let some pdir ← resolvePodRoot | return .error 1
  let pfx := filesOf dir id
  if settings.startDelayMs > 0 then IO.sleep settings.startDelayMs.toUInt32
  let some entry ← readPodRecord? pdir id | return .error 1
  unless entry.dir == dir.toString && entry.record == (recordFile pfx).toString do return .error 1
  let pid ← selfPid
  let some info ← procInfo? pid | return .error 1
  let me : ProcId := {pid, startTime := info.startTime}
  let memorySettings ← MemorySettings.read
  let memory ← Std.Mutex.new ({reading := ← pendingReading memorySettings, reads := 0, readAtMs := 0, readMs := 0} :
    MemoryState)
  let lakeBuild ← lakeBuildFiles
  let startedAt ← wallMs
  let record (port : Nat) : Record := {
    format, id, pid, startTime := me.startTime, workspace := entry.workspace, keyHash := entry.keyHash
    lakeBuild, port, state := "starting", idleSince := 0, startedAt, buildCap := settings.maxBuilds
  }
  writeRecord pfx ((record 0).toJson #[] (← memory.atomically get).reading.toJson)
  let lockHandle ← IO.FS.Handle.mk (lockFile pfx) .append
  lockHandle.lock
  let holds (e : PodRecord) (grace : Nat) : BaseIO Bool := do
    return e.phase == "reserved" && (← IO.monoMsNow) < e.deadline + grace
  let some e ← readPodRecord? pdir id | shutdown pfx id
  unless ← holds e 0 do shutdown pfx id
  -- Repeating: a one-shot handler gives `SIGTERM` back its default action once it fires, so a second stop of the
  -- process, which clients send to a victim whose record still reads `idle`, would end a build that the first deferred
  let signalHandler ← Signal.mk 15 true
  let sigterm ← signalHandler.next
  let listener ← TCP.Socket.new
  listener.bind (.v4 {addr := .ofParts 127 0 0 1, port := 0})
  listener.listen 64
  let port := (← listener.getSockName).port.toNat
  let cookie := hexBytes (← IO.getRandomBytes 32)
  let secretPath := secretFile (← secretRoot) id
  let cookieTmp : FilePath := secretPath.toString ++ ".tmp"
  -- `writeNew` opens with `O_CREAT | O_EXCL`, which fails where any file or link has the name and follows no link: a
  -- file there that the process did not make stays
  let h ← IO.FS.Handle.mk cookieTmp .writeNew
  try
    IO.setAccessRights cookieTmp {user := {read := true, write := true}}
    h.putStr cookie
    h.flush
    IO.FS.rename cookieTmp secretPath
  catch e =>
    discard <| (IO.FS.removeFile cookieTmp).toBaseIO
    throw e
  writeRecord pfx ((record port).toJson #[] (← memory.atomically get).reading.toJson)
  let firstRead ← BaseIO.asTask (prio := .dedicated) (readMemoryInto memory memorySettings)
  -- From 2 ms, doubled up to 20 ms: a prompt admission is seen at once, and a long wait looks 50 times a second
  let mut pollMs := 2
  repeat
    if ← sigterm.isResolved then shutdown pfx id
    let some e ← readPodRecord? pdir id | shutdown pfx id
    if e.phase == "admitted" && e.server? == some me then break
    unless ← holds e admissionGraceMs do shutdown pfx id
    IO.sleep pollMs.toUInt32
    pollMs := min (pollMs * 2) 20
  let now ← IO.monoMsNow
  let st : Server := {
    podRoot := pdir, secretPath, pfx, id, pid, startTime := me.startTime, port, workspace := entry.workspace
    keyHash := entry.keyHash, cookie, idleMs := settings.idleSecs * 1000, startedAt
    buildLockOff := ← isBuildLockDisabled
    lakeBuild, hashPieceDelayMs := settings.hashPieceDelayMs, hash := ← Std.Mutex.new {}, sigterm
    turnDelayMs := settings.turnDelayMs, idleLog? := settings.idleLog?, holdExit := ← IO.mkRef none
    failAccept := ← IO.mkRef none
    buildCap := settings.maxBuilds
    status := ← Std.Mutex.new {idleSince := now}, idleChanged := ← Std.Condvar.new
    turn := ← Std.BaseMutex.new, held := ← Std.Mutex.new {}, kept := ← IO.mkRef none
    watched := ← IO.mkRef #[], missedHandover := ← IO.mkRef false, reuse := ← Reuse.new settings, driver
    stderr := ← IO.getStderr, keyParts := ← IO.mkRef none
    memorySettings, memory, lockHandle, signalHandler
  }
  return .ok {st, listener, firstRead, now}

/--
Runs the resident process of id `id` (`startServe`), then serves builds until an exit ends it. A throw before the
process has a `Server` removes the cookie and leaves the record, so that the start shell
writes the exit status that the starting client reads. A throw after it decides the process's exit (`failed`), which
waits for its clients' answers: a build that runs finishes, and the process then ends (`exitOnceAnswered`).
-/
public def serve (id : String) (driver : Driver) : IO UInt32 := do
  let started ← tryCatch (startServe id driver) fun e => do
    removeSecret id
    throw e
  match started with
  | .error rc => return rc
  | .ok ⟨st, listener, firstRead, now⟩ =>
    try
      st.watched.set (← snapshot st.watchedFiles)
      st.writeRecord {idleSince := now}
      discard <| BaseIO.mapTask (t := firstRead) (prio := .dedicated) fun _ => st.rewriteRecord
      discard <| IO.mapTask (t := st.sigterm.result?) fun _ => st.exitIfOrphaned
      discard <| IO.asTask (prio := .dedicated) (st.timerLoop (now + 500))
      discard <| IO.asTask (prio := .dedicated) st.idleLoop
      st.acceptLoop listener
    catch e =>
      if ← st.status.atomically (st.decideExit .failed (toString e)) then
        discard st.reuse.requestStop
        st.status.atomicallyOnce st.idleChanged (do return (← get).clients == 0) (pure ())
        st.exitOnceAnswered
      throw e
    return 0

end Lake.Resident
