/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Util.RemoteRecord
public import Lake.Util.Log
public import Lake.Util.Reclient
import Lake.Util.Exit
import Lake.Util.Proc
import Init.Data.String.Search
import Init.Data.String.TakeDrop
import Init.Data.String.Legacy
import Std.Sync.Mutex

open System Lean

namespace Lake.RemoteExec

public inductive ErrorCode
  | unavailable | notFound | timeout | invalid | unauthenticated | permissionDenied | internal
  deriving DecidableEq, Repr, Inhabited

public def ErrorCode.toString : ErrorCode → String
  | .unavailable => "UNAVAILABLE" | .notFound => "NOT_FOUND" | .timeout => "TIMEOUT"
  | .invalid => "INVALID" | .unauthenticated => "UNAUTHENTICATED"
  | .permissionDenied => "PERMISSION_DENIED" | .internal => "INTERNAL"

public structure Error where
  code : ErrorCode
  codeText : String := code.toString
  message : String
  missing : Array Digest := #[]
  /-- Verified files already published from the beginning of a failed materialization request. -/
  materialized : Nat := 0
  action? : Option String := none
  stdoutDigest? : Option Digest := none
  stderrDigest? : Option Digest := none
  deriving Inhabited

public instance : ToString Error := ⟨(·.message)⟩

public structure ClientConfig where
  reclient : ReclientConfig
  lean : FilePath
  platform : String
  leanGithash : String
  invocationId : String
  clientLabel : String
  skipCache : Bool

public structure OutputFile where
  rel : String
  digest : Digest
  executable : Bool := false
  deriving Inhabited, Repr

public structure RunResult where
  action : String := ""
  cached : Bool := false
  exitCode : Int := 0
  stdout : String := ""
  stderr : String := ""
  stdoutDigest? : Option Digest := none
  stderrDigest? : Option Digest := none
  outputs : Array OutputFile := #[]
  deriving Inhabited

public structure MaterializeResult where
  written : Nat := 0
  present : Nat := 0
  bytes : Nat := 0
  deriving Inhabited

public def MaterializeResult.ofJson? (j : Json) : Except String MaterializeResult := do
  let o ← JsonObject.fromJson? j
  return {
    written := ← o.getD "written" 0
    present := ← o.getD "present" 0
    bytes := ← o.getD "bytes" 0
  }

builtin_initialize proxyRef : Std.Mutex (Option Reclient) ← Std.Mutex.new none
builtin_initialize proxyInterrupted : IO.Ref Bool ← IO.mkRef false

def start (cfg : ClientConfig) : IO Reclient :=
  proxyRef.atomically do
    if ← proxyInterrupted.get then throw (IO.userError "the Lake command was interrupted")
    if let some proxy ← get then return proxy
    let proxy ← Reclient.start cfg.reclient
    set (some proxy)
    return proxy

public def shutdown : BaseIO Unit := proxyRef.atomically do
  let some proxy ← get | return
  set (none : Option Reclient)
  if let .error err ← proxy.stop.toBaseIO then
    (IO.eprintln s!"lake: {err}").catchExceptions fun _ => pure ()

/-- Stop the proxy at process termination and prevent pending jobs from opening another one. -/
public def interrupt (code : UInt8) : IO Unit := interruptProcess code do
  proxyInterrupted.set true
  shutdown

def errorCode (message : String) : ErrorCode :=
  if message.contains "Unauthenticated" then .unauthenticated
  else if message.contains "PermissionDenied" then .permissionDenied
  else if message.contains "DeadlineExceeded" then .timeout
  else if message.contains "NotFound" then .notFound
  else if message.contains "Unavailable" then .unavailable
  else if message.contains "InvalidArgument" || message.contains "FailedPrecondition" then .invalid
  else .internal

def ofReclient (r : ReclientResult) : IO (Except Error RunResult) := do
  let log ← match r.actionLog with
    | .ok j => pure j
    | .error msg =>
      -- During startup reproxy can wrap a failed dial as Unauthenticated before rewrapper logs an action.
      let stderr := r.output.stderr.trimAscii.copy
      let noConnection := msg.startsWith "rewrapper did not write an action log:" &&
        stderr.contains "rpc error: code = Unavailable desc =" &&
        stderr.contains "transport: Error while dialing"
      let message := if stderr.isEmpty then msg else s!"{stderr}; {msg}"
      return .error {code := if noConnection then .unavailable else .invalid, message}
  let failure? := if log.status == "TIMEOUT" then
      some (ErrorCode.timeout, if log.message.isEmpty then "the remote action timed out" else log.message)
    else if log.status == "SUCCESS" || log.status == "CACHE_HIT" || log.status == "NON_ZERO_EXIT" then none
    else
      let message := if log.message.isEmpty then r.output.stderr.trimAscii.copy else log.message
      some (if r.missing.isEmpty then errorCode message else .unavailable, message)
  if let some (code, message) := failure? then
    return .error {
      code, message, missing := r.missing
      action? := if log.action.isEmpty then none else some log.action
      stdoutDigest? := log.stdoutDigest?
      stderrDigest? := log.stderrDigest?
    }
  -- A cached compiler failure keeps its nonzero exit code with status CACHE_HIT.
  let failed := log.exitCode != 0
  unless failed == (r.output.exitCode != 0) &&
      (log.status == "CACHE_HIT" || (log.status == "NON_ZERO_EXIT") == failed) do
    return .error {code := .internal, message := "rewrapper exit code and action log disagree"}
  return .ok {
    action := log.action
    cached := log.cached
    exitCode := log.exitCode
    stdout := r.output.stdout
    stderr := r.output.stderr
    stdoutDigest? := log.stdoutDigest?
    stderrDigest? := log.stderrDigest?
    outputs := log.outputs.map fun o => {rel := o.rel, digest := o.digest, executable := o.executable}
  }

def run (proxy : Reclient) (action : ReclientAction) : IO (Except Error RunResult) := do
  ofReclient (← proxy.run action)

/-- `run`, holding no thread while `rewrapper` runs (`Reclient.runAsync`). -/
def runAsync (proxy : Reclient) (action : ReclientAction) :
    IO (Task (Except IO.Error (Except Error RunResult))) := do
  let t ← proxy.runAsync action
  IO.mapTask (t := t) (prio := exitPrio) fun r => do ofReclient (← IO.ofExcept r)

def clientIO (action : IO (Except Error α)) (failure : String → Error := ({code := .invalid, message := ·})) :
    BaseIO (Except Error α) := do
  match ← action.toBaseIO with
  | .ok x => return x
  | .error e => return .error (failure (toString e))

/-- `clientIO` of an action whose result is a task: an exception as it starts or ends is `failure`'s error. -/
def clientTask (action : IO (Task (Except IO.Error (Except Error α))))
    (failure : String → Error := ({code := .invalid, message := ·})) : BaseIO (Task (Except Error α)) := do
  match ← action.toBaseIO with
  | .ok t => return t.map (sync := true) fun | .ok x => x | .error e => .error (failure (toString e))
  | .error e => return .pure (.error (failure (toString e)))

/-- Verify the compiler on the selected worker before trusting its module outputs. -/
public def probe (cfg : ClientConfig) : BaseIO (Except Error Json) :=
  clientIO do
    let proxy ← start cfg
    let result ← run proxy {
      argv := #[cfg.lean.toString, "--githash"]
      env := #[]
      platform := cfg.platform
      timeoutSecs := 15
      inputs := #[], inputDirs := #[], outputs := #[]
      invocationId := cfg.invocationId
      clientLabel := cfg.clientLabel
      target := "verify Lean toolchain"
      skipCache := true
    }
    match result with
    | .error e => return .error e
    | .ok r =>
      let hash := r.stdout.trimAscii.copy
      let verified := r.exitCode == 0 && !cfg.leanGithash.isEmpty && hash == cfg.leanGithash
      return .ok <| Json.mkObj [
        ("reachable", toJson true), ("toolchainGithash", toJson hash), ("toolchainVerified", toJson verified)]

def readPairs (o : JsonObject) (name : String) : Except String (Array (String × String)) := do
  let pairs ← o.getAs JsonObject name
  pairs.toArray.mapM fun (k, v) => do return (k, ← v.getStr?)

def makeAction (cfg : ClientConfig) (data : Json) : Except String ReclientAction := do
  let o ← JsonObject.fromJson? data
  let inputs ← (← o.getAs (Array JsonObject) "inputs").mapM fun i => do
    let rel ← i.get "rel"
    let body ← if let some d ← i.get? "digest" then
      pure (.digest d)
    else
      pure (.file (FilePath.mk (← i.get "path")) (← i.get? "executable") (← i.get? "expectedDigest"))
    return {rel, body}
  let files ← (← o.getAs (Array JsonObject) "files").mapM fun i => do
    let content ← i.getAs String "contents"
    return {rel := ← i.get "rel", body := .text content.toUTF8 (← i.getD "executable" false)}
  let platform ← readPairs o "platform"
  let inputDirs ← o.getAs (Array String) "inputDirs"
  return {
    argv := ← o.get "argv"
    env := ← readPairs o "env"
    platform := String.intercalate "," (platform.toList.map fun (k, v) => s!"{k}={v}")
    timeoutSecs := ← o.get "timeoutSecs"
    inputs := inputs ++ files
    inputAliases := ← o.getD "inputAliases" #[]
    inputDirs
    outputs := ← o.get "outputs"
    skipCache := cfg.skipCache || (← o.getD "skipCacheLookup" false)
    invocationId := cfg.invocationId
    clientLabel := cfg.clientLabel
    target := ← o.get "target"
  }

/-- An exception while Lake stages or sends the request, such as staged bytes that do not match their digest, is
`INTERNAL` with the log code `request`: it is not the service's refusal (`INVALID`), which a caller can answer by
sending the source by path. The task holds no thread while `rewrapper` runs. -/
public def executeAsync (cfg : ClientConfig) (params : Json) : BaseIO (Task (Except Error RunResult)) :=
  clientTask (failure := ({code := .internal, codeText := "request", message := ·})) do
    let request : Except String (ReclientAction × Array String) := do
      let fields ← JsonObject.fromJson? params
      return (← makeAction cfg params, ← fields.getD "discardOutputs" #[])
    match request with
    | .error e => return .pure (.ok (.error {code := .invalid, message := s!"invalid reclient action: {e}"}))
    | .ok (action, discardOutputs) =>
      let proxy ← start cfg
      let t ← runAsync proxy action
      return t.map (sync := true) fun result => do
        let result ← result
        return result.bind fun r => do
          for metadata in r.outputs do
            if discardOutputs.contains metadata.rel then
              if let some ordinary := r.outputs.find? (fun o =>
                  o.digest == metadata.digest && !discardOutputs.contains o.rel) then
                let message := s!"metadata output {metadata.rel} aliases {ordinary.rel} at {metadata.digest}"
                throw {code := .invalid, action? := some r.action, message}
          return {r with outputs := r.outputs.filter (!discardOutputs.contains ·.rel)}

/-- Downloads `files` one after another from the `written`-th on, holding no thread while `remotetool` runs. -/
partial def downloadFrom (proxy : Reclient) (files : Array (Digest × FilePath × Bool)) (written bytes : Nat) :
    IO (Task (Except IO.Error (Except Error MaterializeResult))) := do
  let some (digest, file, executable) := files[written]? | return .pure (.ok (.ok {written, bytes}))
  let t ← proxy.downloadAsync digest file executable
  IO.bindTask t (prio := exitPrio) fun
    | .error e => throw e
    | .ok (.ok _) => downloadFrom proxy files (written + 1) (bytes + digest.size)
    | .ok (.error message) =>
      let code := errorCode message
      let missing := if code == .notFound then #[digest] else #[]
      return .pure (.ok (.error {code, message, missing, materialized := written}))

/-- Downloads `files` from the service in order. The task holds no thread while `remotetool` runs. -/
public def materializeAsync (cfg : ClientConfig) (files : Array (Digest × FilePath × Bool)) :
    BaseIO (Task (Except Error MaterializeResult)) :=
  clientTask do downloadFrom (← start cfg) files 0 0

/-- Downloads `files` from the service at the same time, and ends only when every started download has ended. A
failure is that of the first file in order that failed, with `materialized` the number of files before it. The task
holds no thread while `remotetool` runs. -/
public def materializeEachAsync (cfg : ClientConfig) (files : Array (Digest × FilePath × Bool)) :
    BaseIO (Task (Except Error MaterializeResult)) :=
  clientTask do
    let proxy ← start cfg
    let mut started : Array (Task (Except IO.Error (Except String Unit))) := #[]
    for (digest, file, executable) in files do
      match ← (proxy.downloadAsync digest file executable).toBaseIO with
      | .ok t => started := started.push t
      | .error e => started := started.push (.pure (.error e)); break
    IO.mapTasks (tasks := started.toList) (prio := exitPrio) fun results => do
      let mut bytes := 0
      let mut i := 0
      for (digest, _, _) in files, result in results do
        match result with
        | .error e => throw e
        | .ok (.ok _) => bytes := bytes + digest.size
        | .ok (.error message) =>
          let code := errorCode message
          let missing := if code == .notFound then #[digest] else #[]
          return .error {code, message, missing, materialized := i}
        i := i + 1
      return .ok {written := files.size, bytes}

end Lake.RemoteExec
