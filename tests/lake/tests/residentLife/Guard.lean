module

import Lean
import Lake.CLI.Resident.Dir

/-!
The guard of the resident process's SHA-256 of its Lake
build's files. `Lake.Resident.LakeBuildFile.sha256? : LakeBuildFile → IO Unit → BaseIO (Option String)`
gives a file's digest only where the file's identity just before the open and just after the last
piece is the one recorded for the process, so that no digest of a replaced file is published beside
the original identity; its action runs before each read of a piece of 64 KiB.

`lean --run Guard.lean <file> <digest>`, in `lake env`, with `<digest>` the `sha256sum` of `<file>`,
calls it with the file's recorded identity, after the file is replaced by a copy of its bytes before
the call, and with the file replaced between two pieces. It runs in no resident process, so no exit
of one decides its result. The guard and `fileId?` are looked up by name in an environment that imports
Lake's modules again with their code: this file's own imports carry no code of Lake's functions that
`lean --run` can call, and the lookup lets this script elaborate against a Lake without the guard. It prints one
`FAIL:` line for each failed check and exits 1 where there is one.

The `--clock` and `--alive` modes use `IO.monoMsNow`, the clock of the record's `idleSince`.
`--observe` brackets reads with `IO.monoNanosNow`, which shares that clock's epoch; its millisecond
intervals round outwards. Process reads check `/proc/<pid>/stat`'s start time and count zombies as gone.
`--observe` starts before a held build is released, then saves the first new recorded origin,
including during held cleanup. Its saved record survives removal of the process's record.
The JSON line retains bracketed origin and process reads and the original client's return bracket;
the latter is diagnostic only. A late or straddling gone interval does not pass.
The full period rests on the process's own decision, which it appends to `LAKE_RESIDENT_IDLE_LOG`:
the observer requires that decision's origin to be the recorded one, its period the configured one,
and its time at or after origin + period + 1 ms and before the gone read. A live sample at the rounded
expiration is only a reading: a correct process may exit exactly then. A case may name the reasons other than
`idle` that it allows (`--observe`'s last argument, comma-separated): a decision for one of them passes at any
time before the gone read. `--decision` gives the observer's verdict on a decision log alone, with no process.
`--idle-decision` checks `idleDelayMs` itself at the full-period boundary for the short, legacy
explicit and default periods.

`--feed-memory` supplies one FIFO read, recording a time before its contents can reach the reader.
Together with the configured read delay, this gives an earliest completion for that actual read.
It writes `<marker>.ready` just before its open of the FIFO, which waits for the reader.

`--default-idle` reads `Settings.read` from the imported executable environment, so the config
assertion compares the displayed default with the setting a resident process actually uses.
-/

public section

open Lean System Lake.Resident

namespace ResidentGuard

private abbrev Guard := LakeBuildFile → IO Unit → BaseIO (Option String)
private abbrev Identity := FilePath → BaseIO (Option FileId)

private def guardName : Name := `Lake.Resident.LakeBuildFile.sha256?
private def identityName : Name := `Lake.Resident.fileId?

private unsafe def evalUnsafe (env : Environment) : IO Guard :=
  IO.ofExcept <| env.evalConst Guard {} guardName (checkMeta := false)

@[implemented_by evalUnsafe]
private opaque evalGuard (env : Environment) : IO Guard

private unsafe def evalIdentityUnsafe (env : Environment) : IO Identity :=
  IO.ofExcept <| env.evalConst Identity {} identityName (checkMeta := false)

@[implemented_by evalIdentityUnsafe]
private opaque evalIdentity (env : Environment) : IO Identity

private def check (fails : IO.Ref Nat) (ok : Bool) (message : String) : IO Unit := do
  unless ok do
    IO.println s!"FAIL: guard: {message}"
    fails.modify (· + 1)

/-- Replaces `path` by a new file of the same bytes: the content is the same, the identity another. -/
private def replaceFile (path : FilePath) : IO Unit := do
  let tmp : FilePath := path.toString ++ ".new"
  IO.FS.writeBinFile tmp (← IO.FS.readBinFile path)
  IO.FS.rename tmp path

/-- The file at `path` with its identity now, as a process records each file of its Lake build. -/
private def recorded (identity : Identity) (path : FilePath) : IO LakeBuildFile := do
  let some id ← identity path | throw <| IO.userError s!"no file {path}"
  return {path := path.toString, id}

private abbrev ReadSettings := BaseIO Settings

private unsafe def evalSettingsUnsafe (env : Environment) : IO ReadSettings :=
  IO.ofExcept <| env.evalConst ReadSettings {} `Lake.Resident.Settings.read (checkMeta := false)

@[implemented_by evalSettingsUnsafe]
private opaque evalSettings (env : Environment) : IO ReadSettings

private def defaultIdle : IO Nat := do
  let env ← importModules #[{ module := `Lake.CLI.Resident.Server }] {}
  let read ← evalSettings env
  return (← read).idleSecs

private abbrev IdleDelay := Nat → Nat → Nat → Nat

private unsafe def evalIdleDelayUnsafe (env : Environment) : IO IdleDelay :=
  IO.ofExcept <| env.evalConst IdleDelay {} `Lake.Resident.idleDelayMs (checkMeta := false)

@[implemented_by evalIdleDelayUnsafe]
private opaque evalIdleDelay (env : Environment) : IO IdleDelay

private def idleDecision : IO UInt32 := do
  let env ← importModules #[{ module := `Lake.CLI.Resident.Server }] {}
  let delay ← evalIdleDelay env
  let fails ← IO.mkRef 0
  -- A return just above 1000 ms has not had its whole period at 1000 + period.
  let cases : Array (Nat × Nat × Nat × Nat) := #[
    (1000, 3000, 1000, 3001), (1000, 3000, 3999, 2), (1000, 3000, 4000, 1),
    (1000, 3000, 4001, 0), (1000, 3000, 4002, 0),
    (1000, 2000, 2999, 2), (1000, 2000, 3000, 1), (1000, 2000, 3001, 0),
    (1000, 1799000, 1800000, 1), (1000, 1799000, 1800001, 0)]
  for (origin, period, now, expected) in cases do
    let got := delay origin period now
    check fails (got == expected)
      s!"idleDelayMs {origin} {period} {now}: expected {expected}, got {got}"
  let n ← fails.get
  IO.println s!"resident idle decision: {n} failures"
  return if n == 0 then 0 else 1

private def natArg (text : String) : IO Nat := do
  let some n := text.toNat? | throw <| IO.userError s!"not a natural number: {text}"
  return n

private def processAlive (pid startTime : Nat) : IO Bool := do
  let path : FilePath := s!"/proc/{pid}/stat"
  let text? ← try some <$> IO.FS.readFile path catch e =>
    if ← path.pathExists then throw e else pure none
  let some text := text? | return false
  let fields := ((text.splitOn ") ").getLast!).splitOn " " |>.filter (!·.isEmpty)
  let some state := fields[0]? | throw <| IO.userError s!"no process state in {path}: {text}"
  let some actualStart := fields[19]?.bind String.toNat?
    | throw <| IO.userError s!"no process start time in {path}: {text}"
  return state != "Z" && actualStart == startTime

private def observation (pid startTime origin notBefore deadline : Nat)
    (lastLive firstGone : Option (Nat × Nat)) (extra : List (String × Json) := []) : IO Unit :=
  IO.println <| Json.compress <| Json.mkObj ([
    ("pid", toJson pid), ("startTime", toJson startTime), ("originMs", toJson origin),
    ("notBeforeMs", toJson notBefore), ("deadlineMs", toJson deadline),
    ("lastLiveBeforeMs", toJson (lastLive.map Prod.fst)),
    ("lastLiveAfterMs", toJson (lastLive.map Prod.snd)),
    ("firstGoneBeforeMs", toJson (firstGone.map Prod.fst)),
    ("firstGoneAfterMs", toJson (firstGone.map Prod.snd))] ++ extra)

private def aliveUntil (pid startTime origin ms : Nat) : IO UInt32 := do
  let deadline := origin + ms
  let mut lastLive := none
  repeat
    let before ← IO.monoMsNow
    let alive ← processAlive pid startTime
    let after ← IO.monoMsNow
    unless alive do
      observation pid startTime origin deadline deadline lastLive (some (before, after))
      IO.println s!"FAIL: process {pid}/{startTime} disappeared before the live interval ended"
      return 1
    lastLive := some (before, after)
    if before ≥ deadline then
      observation pid startTime origin deadline deadline lastLive none
      return 0
    IO.sleep 10

private def aliveFor (pid startTime ms : Nat) : IO UInt32 := do
  aliveUntil pid startTime (← IO.monoMsNow) ms

private def waitUntil (origin ms : Nat) : IO Nat := do
  let deadline := origin + ms
  repeat
    let now ← IO.monoMsNow
    if now ≥ deadline then return now
    IO.sleep (min (deadline - now) 100).toUInt32

private def recordedOrigin (pid startTime : Nat) (record : FilePath) :
    IO (Option (Json × Nat)) := do
  let text? ← try some <$> IO.FS.readFile record catch e =>
    if ← record.pathExists then throw e else pure none
  let some text := text? | return none
  let json ← IO.ofExcept <| Json.parse text
  let actualPid ← IO.ofExcept <| json.getObjValAs? Nat "pid"
  let actualStart ← IO.ofExcept <| json.getObjValAs? Nat "startTime"
  unless actualPid == pid && actualStart == startTime do
    throw <| IO.userError s!"record {record} no longer identifies {pid}/{startTime}"
  return some (json, ← IO.ofExcept <| json.getObjValAs? Nat "idleSince")

private def millisInterval (p : Nat × Nat) : Nat × Nat :=
  (p.1 / 1000000, (p.2 + 999999) / 1000000)

/-- The one exit decision of `pid`/`startTime` in `log`; `none` where the log has none. -/
private def exitDecisionOf (log : FilePath) (pid startTime : Nat) : IO (Option Json) := do
  let text? ← try some <$> IO.FS.readFile log catch e =>
    if ← log.pathExists then throw e else pure none
  let some text := text? | return none
  let mut found := none
  for line in text.splitOn "\n" do
    if line.isEmpty then continue
    let json ← IO.ofExcept <| Json.parse line
    if (json.getObjValAs? Nat "pid").toOption == some pid &&
        (json.getObjValAs? Nat "startTime").toOption == some startTime then
      if found.isSome then throw <| IO.userError s!"two exit decisions of {pid}/{startTime} in {log}"
      found := some json
  return found

/-- The reasons of a comma-separated list. -/
private def reasonsArg (text : String) : Array String :=
  (text.splitOn ",").toArray.filter (!·.isEmpty)

/--
Why the observer refuses an exit whose gone read ended at `goneAfterNs`, with `decision?` the process's exit decision;
`none` where it passes. A decision for a reason of `allowed`, the reasons other than `idle` that the case allows,
passes at any time before the gone read. Else the gone read ends no earlier than origin + `minimum`, and the decision
is `idle`, counted `minimum` ms from `origin`, at or after origin + `minimum` + 1 ms and before the gone read.
-/
private def exitRefusal? (decision? : Option Json) (allowed : Array String) (origin minimum goneAfterNs : Nat) :
    Except String (Option String) := do
  let reason := (decision?.bind fun d => (d.getObjValAs? String "reason").toOption).getD ""
  let other := reason != "idle" && allowed.contains reason
  if !other && goneAfterNs < (origin + minimum) * 1000000 then
    return some "is gone before the earliest full-period boundary"
  let some decision := decision? | return some "recorded no exit decision"
  let decided ← decision.getObjValAs? Nat "decidedAtMs"
  unless other do
    unless reason == "idle" do
      return some s!"exited for {reason}, which the case does not allow: {decision.compress}"
    let decidedOrigin ← decision.getObjValAs? Nat "originMs"
    let period ← decision.getObjValAs? Nat "periodMs"
    if decidedOrigin != origin || period != minimum then
      return some s!"counted {period} ms from {decidedOrigin} in its idle decision, not {minimum} ms from {origin}"
    if decided < origin + 1 + minimum then
      return some s!"decided to exit at {decided} ms, before origin + {minimum} + 1 ms"
  if decided * 1000000 > goneAfterNs then
    return some s!"decided to exit at {decided} ms, after the gone read"
  return none

/-- `--decision`: the observer's verdict, with no process, on the exit decision of `pid`/`startTime` in `log` for an
idle period of `minimum` ms from `origin`, a gone read that ended at `goneMs`, and the reasons `allowed`. -/
private def decisionVerdict (log : FilePath) (pid startTime origin minimum goneMs : Nat) (allowed : Array String) :
    IO UInt32 := do
  let decision ← exitDecisionOf log pid startTime
  if let some why ← IO.ofExcept (exitRefusal? decision allowed origin minimum (goneMs * 1000000)) then
    IO.println s!"FAIL: process {pid}/{startTime} {why}"
    return 1
  IO.println s!"process {pid}/{startTime}: its exit decision passes"
  return 0

private def observeExit (pid startTime : Nat) (record gate decisionLog : FilePath)
    (client clientStart minimum maximum : Nat) (allowed : Array String) : IO UInt32 := do
  unless minimum < maximum do throw <| IO.userError "observation requires minimum < maximum"
  unless ← processAlive pid startTime do
    throw <| IO.userError s!"process {pid}/{startTime} is not alive before observation"
  let initialClientBefore ← IO.monoNanosNow
  unless ← processAlive client clientStart do
    throw <| IO.userError s!"client {client}/{clientStart} is not alive before observation"
  let initialClientAfter ← IO.monoNanosNow
  let some (_, previousOrigin) ← recordedOrigin pid startTime record
    | throw <| IO.userError s!"no initial record {record}"
  IO.FS.writeFile (gate.toString ++ ".ready") (toString previousOrigin)
  let gateDeadline := (← IO.monoMsNow) + 60000
  repeat
    if ← gate.pathExists then break
    unless ← processAlive pid startTime do
      throw <| IO.userError s!"process {pid}/{startTime} disappeared before the observation gate"
    if (← IO.monoMsNow) ≥ gateDeadline then
      throw <| IO.userError s!"observation gate {gate} did not open"
    IO.sleep 10
  let started ← IO.monoMsNow
  IO.FS.writeFile (gate.toString ++ ".started") (toString started)
  let mut captured : Option (Nat × Nat × Nat) := none
  let mut lastLive := none
  let mut clientLastLive := some (initialClientBefore, initialClientAfter)
  let mut clientFirstGone := none
  repeat
    if captured.isNone then
      let recordBefore ← IO.monoNanosNow
      let current ← recordedOrigin pid startTime record
      let recordAfter ← IO.monoNanosNow
      if let some (json, origin) := current then
        if origin > previousOrigin then
          unless origin ≥ started do
            throw <| IO.userError s!"new origin {origin} precedes observer start {started}"
          captured := some (origin, recordBefore, recordAfter)
          IO.FS.writeFile (gate.toString ++ ".record") (Json.compress json)
          IO.FS.writeFile (gate.toString ++ ".origin") (toString origin)
    if clientFirstGone.isNone then
      let before ← IO.monoNanosNow
      let alive ← processAlive client clientStart
      let after ← IO.monoNanosNow
      if alive then clientLastLive := some (before, after)
      else clientFirstGone := some (before, after)
    let before ← IO.monoNanosNow
    let alive ← processAlive pid startTime
    let after ← IO.monoNanosNow
    if alive then lastLive := some (before, after)
    if let some (origin, originBefore, originAfter) := captured then
      -- A floor-millisecond origin represents a time strictly below origin + 1 ms.
      let notBefore := origin + 1 + minimum
      let deadline := origin + maximum
      let report (gone : Option (Nat × Nat)) (decision : Json := .null) :=
        observation pid startTime origin notBefore deadline
        (lastLive.map millisInterval) (gone.map millisInterval) [
          ("observerStartedMs", toJson started), ("previousOriginMs", toJson previousOrigin),
          ("originQuantumMs", toJson (1 : Nat)),
          ("expirationMs", toJson (origin + minimum)),
          ("roundedExpirationMs", toJson notBefore),
          ("lowerWitnessConfirmed", toJson (lastLive.any (·.1 ≥ notBefore * 1000000))),
          ("lowerWitnessConclusion", Json.str <|
            if lastLive.any (·.1 ≥ notBefore * 1000000) then "confirmed"
            else "inconclusive: premature exit cannot be excluded by sampling"),
          ("notBeforeNs", toJson (notBefore * 1000000)),
          ("deadlineNs", toJson (deadline * 1000000)),
          ("originObservedBeforeMs", toJson (originBefore / 1000000)),
          ("originObservedAfterMs", toJson ((originAfter + 999999) / 1000000)),
          ("originObservedBeforeNs", toJson originBefore),
          ("originObservedAfterNs", toJson originAfter),
          ("lastLiveBeforeNs", toJson (lastLive.map Prod.fst)),
          ("lastLiveAfterNs", toJson (lastLive.map Prod.snd)),
          ("firstGoneBeforeNs", toJson (gone.map Prod.fst)),
          ("firstGoneAfterNs", toJson (gone.map Prod.snd)),
          ("clientPid", toJson client), ("clientStartTime", toJson clientStart),
          ("clientLastLiveBeforeMs", toJson (clientLastLive.map fun p => (millisInterval p).1)),
          ("clientLastLiveAfterMs", toJson (clientLastLive.map fun p => (millisInterval p).2)),
          ("clientFirstGoneBeforeMs", toJson (clientFirstGone.map fun p => (millisInterval p).1)),
          ("clientFirstGoneAfterMs", toJson (clientFirstGone.map fun p => (millisInterval p).2)),
          ("clientLastLiveBeforeNs", toJson (clientLastLive.map Prod.fst)),
          ("clientLastLiveAfterNs", toJson (clientLastLive.map Prod.snd)),
          ("clientFirstGoneBeforeNs", toJson (clientFirstGone.map Prod.fst)),
          ("clientFirstGoneAfterNs", toJson (clientFirstGone.map Prod.snd)),
          ("decision", decision)]
      if alive then
        if before ≥ deadline * 1000000 then
          report none
          IO.println s!"FAIL: process {pid}/{startTime} is alive at its recorded origin + {maximum} ms"
          return 1
      else
        let decision ← exitDecisionOf decisionLog pid startTime
        report (some (before, after)) (decision.getD .null)
        if after > deadline * 1000000 then
          IO.println s!"INCONCLUSIVE: gone read is not wholly before origin + {maximum} ms"
          return 1
        if let some why ← IO.ofExcept (exitRefusal? decision allowed origin minimum after) then
          IO.println s!"FAIL: process {pid}/{startTime} {why}"
          return 1
        unless clientFirstGone.isSome do
          IO.println s!"FAIL: original client {client}/{clientStart} has not returned"
          return 1
        return 0
    else if !alive || after ≥ (started + 60000) * 1000000 then
      throw <| IO.userError
        s!"no new driver-return origin published for {pid}/{startTime}; previous={previousOrigin}"
    IO.sleep 10

private def feedMemory (fifo marker : FilePath) : IO UInt32 := do
  IO.FS.writeFile (marker.addExtension "ready") ""
  let before ← IO.FS.withFile fifo .write fun handle => do
    let before ← IO.monoMsNow
    handle.putStr "MemTotal:        8388608 kB\nAnonPages:            0 kB\n"
    handle.flush
    return before
  IO.FS.writeFile marker (toString before)
  return 0

end ResidentGuard

open ResidentGuard in
private def hashMain (file digest : String) : IO UInt32 := do
  let path : FilePath := file
  let env ← importModules #[{ module := `Lake.CLI.Resident.Server }] {}
  unless env.contains guardName do
    IO.println s!"FAIL: guard: {guardName} is missing"
    return 1
  let guard ← evalGuard env
  let recorded := recorded (← evalIdentity env)
  let fails ← IO.mkRef 0
  let reads ← IO.mkRef 0
  let count : IO Unit := reads.modify (· + 1)
  -- The recorded identity: the digest, with one action before each piece and one before the last read
  let f ← recorded path
  let pieces := (f.id.size.toNat + 65535) / 65536 + 1
  let got ← guard f count
  check fails (got == some digest) s!"{path} with its recorded identity gives {got}, not {digest}"
  let n ← reads.get
  check fails (n == pieces) s!"{n} actions for {path} of {f.id.size} bytes, not {pieces}"
  -- Replaced before the open: no digest, and no read
  replaceFile path
  reads.set 0
  let got ← guard f count
  check fails (got == none) s!"{path}, replaced before the hash, gives {got} beside its recorded identity"
  let n ← reads.get
  check fails (n == 0) s!"{path}, replaced before the hash, was read: {n} actions"
  -- Replaced between two pieces: the bytes read are those of the recorded file, but the path names another
  let f ← recorded path
  reads.set 0
  let replaceAtSecond : IO Unit := do
    reads.modify (· + 1)
    if (← reads.get) == 2 then replaceFile path
  let got ← guard f replaceAtSecond
  check fails (got == none) s!"{path}, replaced during the hash, gives {got} beside its recorded identity"
  -- The replacing file with its own identity: the same bytes, the same digest
  let got ← guard (← recorded path) (pure ())
  check fails (got == some digest) s!"{path}, replaced, with its own identity gives {got}, not {digest}"
  let n ← fails.get
  IO.println s!"residentLife guard: {n} failures"
  return if n == 0 then 0 else 1

open ResidentGuard in
def main (args : List String) : IO UInt32 := do
  match args with
  | ["--default-idle"] =>
    IO.println (← defaultIdle)
    return 0
  | ["--idle-decision"] => idleDecision
  | ["--clock"] =>
    IO.println (← IO.monoMsNow)
    return 0
  | ["--alive", pid, startTime, ms] =>
    aliveFor (← natArg pid) (← natArg startTime) (← natArg ms)
  | ["--alive-until", pid, startTime, origin, ms] =>
    aliveUntil (← natArg pid) (← natArg startTime) (← natArg origin) (← natArg ms)
  | ["--until", origin, ms] =>
    IO.println (← waitUntil (← natArg origin) (← natArg ms))
    return 0
  | ["--observe", pid, startTime, record, gate, decisionLog, client, clientStart, minimum, maximum] =>
    observeExit (← natArg pid) (← natArg startTime) record gate decisionLog
      (← natArg client) (← natArg clientStart) (← natArg minimum) (← natArg maximum) #[]
  | ["--observe", pid, startTime, record, gate, decisionLog, client, clientStart, minimum, maximum, reasons] =>
    observeExit (← natArg pid) (← natArg startTime) record gate decisionLog
      (← natArg client) (← natArg clientStart) (← natArg minimum) (← natArg maximum) (reasonsArg reasons)
  | ["--decision", log, pid, startTime, origin, minimum, goneMs] =>
    decisionVerdict log (← natArg pid) (← natArg startTime) (← natArg origin) (← natArg minimum) (← natArg goneMs) #[]
  | ["--decision", log, pid, startTime, origin, minimum, goneMs, reasons] =>
    decisionVerdict log (← natArg pid) (← natArg startTime) (← natArg origin) (← natArg minimum) (← natArg goneMs)
      (reasonsArg reasons)
  | ["--feed-memory", fifo, marker] => feedMemory fifo marker
  | [file, digest] => hashMain file digest
  | _ => throw (IO.userError "usage: Guard.lean <file> <digest> | --default-idle | --idle-decision | --clock | \
      --until <origin> <ms> | \
      --alive <pid> <start> <ms> | --alive-until <pid> <start> <origin> <ms> | \
      --observe <pid> <start> <record> <gate> <decision-log> <client> <client-start> <minimum-ms> <maximum-ms> \
        [<reason>,...] | \
      --decision <decision-log> <pid> <start> <origin-ms> <minimum-ms> <gone-ms> [<reason>,...] | \
      --feed-memory <fifo> <marker>")

end
