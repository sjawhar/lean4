/-
Copyright (c) 2019 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura, Sebastian Ullrich
-/
module

prelude
import Init.System.Platform
public import Lean.Language.Lean
public import Lean.Server.References
public import Lean.Util.Profiler
import Lean.Compiler.Options
import Lean.Compiler.InitAttr  -- for `runInitAttrsForModules` on snapshot load
import Lean.Linter.PersistentLintLog
import Lean.Util.ProfilerServer
import Lean.Util.CollectAxioms
import Lean.Util.ModuleUsage
import Lean.Util.UsedByChecks

public section

namespace Lean.Elab.Frontend

structure State where
  commandState : Command.State
  parserState  : Parser.ModuleParserState
  cmdPos       : String.Pos.Raw
  commands     : Array Syntax := #[]
deriving Nonempty

structure Context where
  inputCtx : Parser.InputContext

abbrev FrontendM := ReaderT Context $ StateRefT State IO

def setCommandState (commandState : Command.State) : FrontendM Unit :=
  modify fun s => { s with commandState := commandState }

@[inline] def runCommandElabM (x : Command.CommandElabM α) : FrontendM α := do
  let ctx ← read
  let s ← get
  let cmdCtx : Command.Context := {
    cmdPos       := s.cmdPos
    fileName     := ctx.inputCtx.fileName
    fileMap      := ctx.inputCtx.fileMap
    snap?        := none
    cancelTk?    := none
  }
  match (← liftM <| EIO.toIO' <| (x cmdCtx).run s.commandState) with
  | Except.error e      => throw <| IO.Error.userError s!"unexpected internal error: {← e.toMessageData.toString}"
  | Except.ok (a, sNew) => setCommandState sNew; return a

def elabCommandAtFrontend (stx : Syntax) : FrontendM Unit := do
  runCommandElabM do
    Command.elabCommandTopLevel stx

def updateCmdPos : FrontendM Unit := do
  modify fun s => { s with cmdPos := s.parserState.pos }

def getParserState : FrontendM Parser.ModuleParserState := do pure (← get).parserState
def getCommandState : FrontendM Command.State := do pure (← get).commandState
def setParserState (ps : Parser.ModuleParserState) : FrontendM Unit := modify fun s => { s with parserState := ps }
def setMessages (msgs : MessageLog) : FrontendM Unit := modify fun s => { s with commandState := { s.commandState with messages := msgs } }
def getInputContext : FrontendM Parser.InputContext := do pure (← read).inputCtx

def processCommand : FrontendM Bool := do
  updateCmdPos
  let cmdState ← getCommandState
  let ictx ← getInputContext
  let pstate ← getParserState
  let scope := cmdState.scopes.head!
  let pmctx := { env := cmdState.env, options := scope.opts, currNamespace := scope.currNamespace, openDecls := scope.openDecls }
  match profileit "parsing" scope.opts fun _ => Parser.parseCommand ictx pmctx pstate cmdState.messages with
  | (cmd, ps, messages) =>
    modify fun s => { s with commands := s.commands.push cmd }
    setParserState ps
    setMessages messages
    elabCommandAtFrontend cmd
    pure (Parser.isTerminalCommand cmd)

partial def processCommands : FrontendM Unit := do
  let done ← processCommand
  unless done do
    processCommands

end Frontend

open Lean Frontend

structure IncrementalState extends State where
  inputCtx    : Parser.InputContext
  initialSnap : Language.Lean.CommandParsedSnapshot
deriving Nonempty

open Language in
/--
Variant of `IO.processCommands` that allows for potential incremental reuse. Pass in the result of a
previous invocation done with the same state (but usually different input context) to allow for
reuse.
-/
partial def IO.processCommandsIncrementally (inputCtx : Parser.InputContext)
    (parserState : Parser.ModuleParserState) (commandState : Command.State)
    (old? : Option IncrementalState) :
    BaseIO IncrementalState := do
  let task ← Language.Lean.processCommands inputCtx parserState commandState
    (old?.map fun old => (old.inputCtx, old.initialSnap))
  go task.get task #[]
where
  go initialSnap t commands :=
    let snap := t.get
    let commands := commands.push snap
    if let some next := snap.nextCmdSnap? then
      go initialSnap next.task commands
    else
      -- Opting into reuse also enables incremental reporting, so make sure to collect messages from
      -- all snapshots
      let messages := toSnapshotTree initialSnap
        |>.getAll.map (·.diagnostics.msgLog)
        |>.foldl (· ++ ·) {}
      -- In contrast to messages, we should collect info trees only from the top-level command
      -- snapshots as they subsume any info trees reported incrementally by their children.
      let trees := commands.map (·.elabSnap.infoTreeSnap.get.infoTree?) |>.filterMap id |>.toPArray'
      return {
        commandState := { snap.elabSnap.resultSnap.get.cmdState with messages, infoState.trees := trees }
        parserState := snap.parserState
        cmdPos := snap.parserState.pos
        commands := commands.map (·.stx)
        inputCtx, initialSnap
      }

def IO.processCommands (inputCtx : Parser.InputContext) (parserState : Parser.ModuleParserState)
    (commandState : Command.State) : IO State := do
  let st ← IO.processCommandsIncrementally inputCtx parserState commandState none
  return st.toState

def process (input : String) (env : Environment) (opts : Options) (fileName : Option String := none) : IO (Environment × MessageLog) := do
  let fileName   := fileName.getD "<input>"
  let inputCtx   := Parser.mkInputContext input fileName
  let s ← IO.processCommands inputCtx { : Parser.ModuleParserState } (Command.mkState env {} opts)
  pure (s.commandState.env, s.commandState.messages)

/--
Walks the snapshot tree, pairing each node's diagnostics with the syntax of the command that
produced them.
-/
private partial def collectCommandLints (t : Language.SnapshotTree) (cmdStx? : Option Syntax)
    (acc : Array (Option Syntax × MessageLog)) : Array (Option Syntax × MessageLog) :=
  let acc := acc.push (cmdStx?, t.element.diagnostics.msgLog)
  t.children.foldl (init := acc) fun acc child =>
    collectCommandLints child.get (child.stx? <|> cmdStx?) acc

/--
On-disk wrapper for `--incr-(header-)save`: bundles the snapshot with the indices
`runInitAttrsForModules` walks on load so we skip page-faulting dep-region `Name`s for modules
without `[init]` work.
-/
private structure IncrSnapshot where
  snap        : Language.Lean.InitialSnapshot
  initModIdxs : Array Nat

/--
Assembles `ModuleArtifacts`, the `--incr-save` helper file's format, from flat regions so that
loading can be optimized. This is a subset of `.setup.json` but we don't want to demand `--setup`
being used with save, so we reconstruct the needed information here.
-/
private def regionsToModuleArtifacts (regions : Array CompactedRegion) : Array ModuleArtifacts :=
  Id.run do
    -- base `.olean` path (as string) → its `ModuleArtifacts`, plus first-seen order for stability
    let mut order : Array String := #[]
    let mut byBase : Std.HashMap String ModuleArtifacts := {}
    for region in regions do
      let p := region.filePath
      let (base, upd) : String × (ModuleArtifacts → ModuleArtifacts) :=
        match p.extension with
        | some "server"  => (p.withExtension "" |>.toString, fun a => { a with oleanServer? := p })
        | some "private" => (p.withExtension "" |>.toString, fun a => { a with oleanPrivate? := p })
        | some "ir"      => (p.withExtension "olean" |>.toString, fun a => { a with ir? := p })
        | some "sig"     => (p.withExtension "" |>.withExtension "olean" |>.toString, fun a => { a with irSig? := p })
        | _              => (p.toString, fun a => { a with olean? := p })
      unless byBase.contains base do
        order := order.push base
      byBase := byBase.insert base (upd (byBase.getD base {}))
    return order.map (byBase[·]!)

private unsafe def readModuleArtifactRegions (arts : ModuleArtifacts) :
    IO (Array CompactedRegion) := do
  let mut oleanRegions : Array CompactedRegion := #[]
  for partPath in arts.oleanParts do
    let (_, region) ← CompactedRegion.read (α := ModuleData) partPath oleanRegions
    oleanRegions := oleanRegions.push region
  let mut irRegions : Array CompactedRegion := #[]
  for partPath in arts.irParts do
    let (_, region) ← CompactedRegion.read (α := ModuleData) partPath irRegions
    -- accumulate so `.ir` is read with `.ir.sig` as a dep (its cross-part pointers); cf. olean chain
    irRegions := irRegions.push region
  return oleanRegions ++ irRegions

/-- Loads a snapshot saved by `--incr-(header-)save`. -/
private unsafe def loadIncrSnapshot (fname : System.FilePath) :
    IO IncrSnapshot := do
  let depsFile := fname.addExtension "deps"
  let moduleArts : Array ModuleArtifacts ←
    match Json.parse (← IO.FS.readFile depsFile) >>= fromJson? with
    | .ok arts => pure arts
    | .error e => throw <| IO.userError s!"failed to parse snapshot deps file {depsFile}: {e}"
  -- Modules are mutually independent (cross-module references go through the constant map, not
  -- region pointers), so read them in parallel. Spawn exactly `numWorkers` striped tasks.
  -- Parallelism overlaps each region's cold root-page fault I/O: for an `import Mathlib` snapshot,
  -- sequential cold load is ~16 s, dropping to ~6 s at 4 workers. More workers help cold further
  -- (~3 s at 32) but begin shifting the warm-cache case into a slower mode (`mmap` address-space
  -- lock contention), so the default caps low to keep warm load time unchanged. Raise
  -- `LEAN_IMPORT_WORKERS` to trade warm parity for faster cold loads.
  let defaultNumWorkers := min (System.Platform.Internal.getHardwareConcurrency ()).toNat 4
  let numWorkers := max 1 <|
    ((← IO.getEnv "LEAN_IMPORT_WORKERS").bind (·.toNat?)).getD defaultNumWorkers
  let mut chunkTasks := Array.emptyWithCapacity numWorkers
  for w in 0...numWorkers do
    -- worker `w` handles modules w, w+numWorkers, w+2·numWorkers, … (stripe for load balance)
    chunkTasks := chunkTasks.push (← IO.asTask (do
      let mut regions : Array CompactedRegion := #[]
      let mut i := w
      while i < moduleArts.size do
        regions := regions ++ (← readModuleArtifactRegions moduleArts[i]!)
        i := i + numWorkers
      return regions))
  let mut depRegions : Array CompactedRegion := Array.emptyWithCapacity (moduleArts.size * 4)
  for t in chunkTasks do
    depRegions := depRegions ++ (← IO.ofExcept t.get)
  -- The snapshot region itself references every loaded dep region.
  let (data, _region) ← CompactedRegion.read (α := IncrSnapshot) fname depRegions
  return data

/--
Resolves every `SnapshotTask.cancelTk?` reachable from the given snapshot tree so that the
unresolved `CancelToken.promise` tasks they would otherwise leave behind don't block the
compactor's traversal during the subsequent save.
-/
private partial def resolveCancelTokensForSave (s : Language.SnapshotTree) : BaseIO Unit := do
  for child in s.children do
    if let some tk := child.cancelTk? then
      tk.set
    resolveCancelTokensForSave child.get

/--
Updates the post-import `cmdState`'s `Environment.mainModule` so that subsequent commands
elaborated on top of `snap` produce names under the correct module. Needed when the loader's
main module name differs from the one baked into the saved snapshot (e.g. the snapshot was
saved from `--stdin` but is loaded for a real file). For non-truncated snapshots whose
`mainModule` already matches, this is effectively a no-op.
-/
private def setMainModule (snap : Language.Lean.InitialSnapshot) (m : Name) :
    Language.Lean.InitialSnapshot := Id.run do
  let some parsed := snap.result? | return snap
  let processed := parsed.processedSnap.get
  let some hps := processed.result? | return snap
  if hps.cmdState.env.header.mainModule == m then
    return snap
  let newEnv := hps.cmdState.env.setMainModule m
  -- `Command.mkState` derives `auxDeclNGen.namePrefix` from `mkPrivateName env .anonymous`, which
  -- bakes in `env.mainModule`. Re-derive so aux decls land in the new module's private namespace
  -- (otherwise `delabConst` flags them as inaccessible and pretty-prints them with `✝`).
  let newCmdState := { hps.cmdState with
    env := newEnv
    auxDeclNGen := { hps.cmdState.auxDeclNGen with namePrefix := mkPrivateName newEnv .anonymous } }
  let newProcessed : Language.Lean.HeaderProcessedSnapshot := { processed with
    result? := some { hps with cmdState := newCmdState } }
  { snap with
    result? := some { parsed with
      processedSnap := .finished none newProcessed } }

@[extern "lean_source_watch_start_frontend"]
private def startFrontendSourceWatch (_source _path : @& String) : IO Unit :=
  throw <| IO.userError "the frontend source watch requires the current runtime"

@[extern "lean_source_watch_stop_frontend"]
private def stopFrontendSourceWatch (_comments : @& Array (Nat × Nat)) : IO (ByteArray × UInt32) :=
  throw <| IO.userError "the frontend source watch requires the current runtime"

@[extern "lean_source_watch_get_byte_unnoted"]
private def sourceRecordByte (source : @& String) (pos : @& String.Pos.Raw)
    (h : pos < source.rawEndPos) : UInt8 :=
  source.getUTF8Byte pos h

private structure SourceTrace where
  pos : Nat := 0
  comments : List ModuleUsage.SourceComment := []
  headerSeen : Bool := false
  tail? : Option Nat := none

private def SourceTrace.addTrivia (trace : SourceTrace) (source : String) (start stop : Nat) :
    SourceTrace := Id.run do
  let byte (i : Nat) : UInt8 :=
    if i < stop then
      if h : (⟨i⟩ : String.Pos.Raw) < source.rawEndPos then sourceRecordByte source ⟨i⟩ h else 0
    else 0
  let mut i := start
  while i < stop do
    let c := byte i
    if c != ' '.toUInt8 && c != '\n'.toUInt8 then break
    i := i + 1
  if i + 1 >= stop then return trace
  let first := byte i
  let second := byte (i + 1)
  let line := first == '-'.toUInt8 && second == '-'.toUInt8
  if !line then
    if first != '/'.toUInt8 || second != '-'.toUInt8 then return trace
    let third := byte (i + 2)
    if third == '-'.toUInt8 || third == '!'.toUInt8 then return trace
  let opener : ModuleUsage.SourceCommentOpener :=
    if i != start then .whitespace else if line then .line else .block
  return { trace with comments := { start, stop, opener } :: trace.comments }

private unsafe def collectSourceSyntax (source : String) (trace : SourceTrace) :
    Syntax → Option SourceTrace
  | .node _ kind args => do
    if kind == choiceKind then
      let first ← args[0]?
      let localTrace := { trace with comments := [] }
      let agreed ← collectSourceSyntax source localTrace first
      for i in [1:args.size] do
        let other ← collectSourceSyntax source localTrace args[i]!
        guard (other.pos == agreed.pos && other.comments == agreed.comments)
      return { agreed with comments := agreed.comments ++ trace.comments }
    else
      args.foldlM (collectSourceSyntax source) trace
  | .atom info _ | .ident info .. => do
    let .original leading pos trailing endPos := info | return trace
    guard (ptrEq leading.str source && ptrEq trailing.str source)
    let start := leading.startPos.byteIdx
    let tok := pos.byteIdx
    let tokEnd := endPos.byteIdx
    let stop := trailing.stopPos.byteIdx
    guard (trace.pos == start && start ≤ tok && leading.stopPos == pos &&
      (start == tok || start == 0) && tok ≤ tokEnd && trailing.startPos == endPos &&
      tokEnd ≤ stop && stop ≤ source.utf8ByteSize)
    let trace := trace.addTrivia source start tok
    let trace := trace.addTrivia source tokEnd stop
    return { trace with pos := stop }
  | .missing => none

private unsafe def collectParsedSource (source : String) (stx : Syntax) (ps : Parser.ModuleParserState)
    (hasErrors : Bool) (trace : Option SourceTrace) : Option SourceTrace := do
  let trace ← trace
  guard (!hasErrors && !ps.recovering && trace.tail?.isNone)
  let next ← collectSourceSyntax source trace stx
  if !trace.headerSeen then
    guard (stx.isOfKind ``Parser.Module.header)
    -- When the header has no tokens, its leading trivia belongs to the first
    -- command (or to the EOF token in a file consisting only of trivia).
    guard (next.pos == ps.pos.byteIdx || (ps.hasLeading && next.pos == 0))
    return { next with headerSeen := true }
  guard (next.pos == ps.pos.byteIdx)
  if stx.isOfKind ``Parser.Command.eoi then
    guard (next.pos == source.utf8ByteSize)
    return { next with tail? := some next.pos }
  if stx.isOfKind ``Parser.Command.exit then
    return { next with tail? := some next.pos }
  guard (!Parser.isTerminalCommand stx)
  return next

private def sourceReadRuns (bitmap : ByteArray) (ranges : Array (Nat × Nat)) :
    Array (Nat × Nat) := Id.run do
  let mut out := #[]
  for (start, stop) in ranges do
    let mut run? := none
    for i in [start:stop] do
      if bitmap[i / 8]! &&& ((1 : UInt8) <<< UInt8.ofNat (i % 8)) != 0 then
        if run?.isNone then run? := some i
      else if let some begin := run? then
        out := pushRun out begin i
        run? := none
    if let some begin := run? then
      out := pushRun out begin stop
  return out
where
  pushRun (out : Array (Nat × Nat)) (start stop : Nat) := Id.run do
    if let some (a, b) := out.back? then
      if b == start then return out.set! (out.size - 1) (a, stop)
    return out.push (start, stop)

private def finishSourceRecord (stop : Array (Nat × Nat) → IO (ByteArray × UInt32))
    (bytes : Nat) (incrLoaded : Bool) (trace : Option SourceTrace) : IO ModuleUsage.SourceRecord := do
  let evidence := trace.bind fun t => t.tail?.map fun tail => (t.comments.reverse.toArray, tail)
  let (comments, tail) := evidence.getD (#[], bytes)
  let ranges := comments.map fun c => (c.start, c.stop)
  let (bitmap, flags) ← stop ranges
  let mut whole := #[]
  if flags &&& 1 != 0 then whole := whole.push "compacted"
  if flags &&& 2 != 0 then whole := whole.push "own file"
  if flags &&& 4 != 0 then whole := whole.push "process"
  if flags &&& 8 != 0 then whole := whole.push "native library"
  if incrLoaded then
    whole := whole.push "incremental"
  else if evidence.isNone then
    whole := whole.push "incomplete syntax coverage"
  let reads :=
    if bitmap.size == (bytes + 7) / 8 then sourceReadRuns bitmap (ranges.push (tail, bytes))
    else #[]
  if bitmap.size != (bytes + 7) / 8 then whole := whole.push "incomplete read bitmap"
  return { bytes, comments, reads, tail, whole }

private def withFrontendSourceWatch (ctx : Parser.InputContext) (enabled : Bool)
    (act : (Array (Nat × Nat) → IO (ByteArray × UInt32)) → IO α) : IO α := do
  if !enabled then return ← act stopFrontendSourceWatch
  let active ← IO.mkRef true
  startFrontendSourceWatch ctx.inputString ctx.fileName
  try
    act fun comments => do
      let result ← stopFrontendSourceWatch comments
      active.set false
      return result
  finally
    if (← active.get) then
      discard <| stopFrontendSourceWatch #[]

def runFrontend
    (input : String)
    (opts : Options)
    (fileName : String)
    (mainModuleName : Name)
    (trustLevel : UInt32 := 0)
    (oleanFileName? : Option System.FilePath := none)
    (ileanFileName? : Option System.FilePath := none)
    (jsonOutput : Bool := false)
    (errorOnKinds : Array Name := #[])
    (plugins : Array Plugin := #[])
    (printStats : Bool := false)
    (setup? : Option ModuleSetup := none)
    (incrSaveFileName? : Option System.FilePath := none)
    (incrLoadFileName? : Option System.FilePath := none)
    (incrHeaderSaveFileName? : Option System.FilePath := none)
    (usageFileName? : Option System.FilePath := none)
    (codegen : Environment → IO Unit := fun _ => pure ())
    : IO (Option Environment) := do
  let startTime := (← IO.monoNanosNow).toFloat / 1000000000
  if oleanFileName?.isSome && usageFileName?.isSome then enableUsageRecording
  let inputCtx := Parser.mkInputContext input fileName
  let watchSource := usageFileName?.isSome
  withFrontendSourceWatch inputCtx watchSource fun stopWatch => do
  let trace? ←
    if watchSource && incrLoadFileName?.isNone && inputCtx.endPos == inputCtx.inputString.rawEndPos then
      some <$> IO.mkRef (some ({} : SourceTrace))
    else
      pure none
  let onParsed? := trace?.map fun trace stx ps hasErrors =>
    trace.modify (unsafe collectParsedSource inputCtx.inputString stx ps hasErrors)
  -- default `cmdlineSnapshots` to true (not done as default value for API back-compat reasons)
  -- except when full-snapshotting so that enough information for resumption is available
  let opts := Lean.internal.cmdlineSnapshots.setIfNotSet opts incrSaveFileName?.isNone
  -- default to async elaboration; see also `Elab.async` docs
  let opts := Elab.async.setIfNotSet opts true
  let ctx := { inputCtx with }
  let setup stx := do
    if let some setup := setup? then
      let recorded := setup.sourceWatchLibraries?.getD #[]
      liftM <| setup.dynlibs.forM fun path =>
        if watchSource && recorded.contains path then unsafe Lean.loadRecordedDynlib path
        else Lean.loadDynlib path
      let loadPlugins? : Option (IO Unit) := do
        guard (watchSource && setup.plugins.any (fun p => recorded.contains p.path))
        return do
          plugins.forM fun p => Lean.loadPlugin p.path p.initFn?
          setup.plugins.forM fun (p : Plugin) =>
            if recorded.contains p.path then unsafe Lean.loadRecordedPlugin p.path p.initFn?
            else Lean.loadPlugin p.path p.initFn?
      return .ok {
        trustLevel
        package? := setup.package?
        mainModuleName := setup.name
        isModule := strictOr setup.isModule stx.isModule
        imports := setup.imports?.getD stx.imports
        plugins := if loadPlugins?.isSome then #[] else plugins ++ setup.plugins
        loadPlugins?
        importArts := setup.importArts
        -- override cmdline options with setup options
        opts := opts.mergeBy (fun _ _ hOpt => hOpt) setup.options.toOptions
      }
    else
      return .ok {
        imports := stx.imports
        isModule := stx.isModule
        mainModuleName, opts, trustLevel, plugins
      }
  let old? ← incrLoadFileName?.mapM fun incrFile => do
    let incr ← unsafe loadIncrSnapshot incrFile
    -- A loaded snapshot may have been saved from a different file (e.g. via `--incr-header-save`
    -- on stdin) and so bake in a different `mainModule`. Patch it to match this invocation
    -- so generated names like `_private.<mainModule>.<hash>...` stay consistent.
    let snap := setMainModule incr.snap mainModuleName
    if let some res := snap.processedResult.get then
      withImporting do
        -- The central incr HACK:
        -- Initializers roughly perform one of two functions: initializing their own variable, or
        -- contributing to some IO.Ref whose value will likely end up in the environment. Any
        -- environment changes should already be available in the loaded env, but we still need to
        -- initialize global vars used even after the environment is assembled, so we run all
        -- initializers. This works in practice but at least in theory, it could lead to some
        -- divergence in behavior when strange initializers are involved.
        unsafe Lean.runInitAttrsForModules res.cmdState.env incr.initModIdxs opts
      -- `withImporting` resets the initializer-execution flag in `finally`, but the slow path in
      -- `Language.Lean.process` (taken when the loaded header doesn't match the new file's
      -- imports) calls `importModules`, which in turn requires the flag to be set. Restore it.
      unsafe enableInitializersExecution
    return snap
  let snap ← Language.Lean.processWithParsed setup old? onParsed? ctx
  let snaps := Language.toSnapshotTree snap
  let severityOverrides := errorOnKinds.foldl (·.insert · .error) {}

  -- reporting should be done before any early exit from the function
  let hasErrors ← snaps.runAndReport opts jsonOutput severityOverrides

  let some cmdState := Language.Lean.waitForFinalCmdState? snap
    | return none

  let mut env := cmdState.env
  let finalOpts := cmdState.scopes[0]!.opts

  -- the fold cannot fail as `waitForFinalCmdState?` succeeded, so the header was processed
  let codeQualityEntryTasks := Language.Lean.foldCmdSnaps? snap #[]
    (· ++ ·.elabSnap.resultSnap.get.codeQualityEntryTasks) |>.getD #[]
  for task in codeQualityEntryTasks do
    env := Lean.Linter.codeQualityLogExt.modifyState env fun entries => entries ++ task.get

  -- Saves `snapToSave` wrapped with the init-mod indices used by `runInitAttrsForModules` on load.
  -- Writes a `<incrFile>.deps` JSON helper alongside: the dep regions grouped per module (see
  -- `regionsToModuleArtifacts`), needed to map the snapshot back in before we can access `env`.
  let saveSnap (incrFile : System.FilePath) (snapToSave : Language.Lean.InitialSnapshot) :
      IO Unit := do
    let toSave : IncrSnapshot :=
      { snap := snapToSave, initModIdxs := getRegularInitAttrModIdxs env }
    -- lookup caches cannot be compacted; all environments in the snapshot share `env`'s views
    env.dropImportedLookupCaches
    let compactor ← (unsafe CompactedRegion.save incrFile `_snap toSave
      env.header.regions none (allowClosures := true))
    let moduleArts := regionsToModuleArtifacts env.header.regions
    IO.FS.writeFile (incrFile.addExtension "deps") (toJson moduleArts).compress
    Runtime.forget compactor
    -- The run ends after persisting, so cached lookups will not be useful anymore.
    ImportedConsts.resetCache

  -- save full incremental snapshot for next invocation
  if let some incrFile := incrSaveFileName? then
    -- Per-command `CancelToken`s are left unresolved on success; their internal `Promise`
    -- tasks would block the compactor's `lean_task_get`. Fire them all before save.
    -- `truncateToHeader` discards everything below the header so this isn't needed for the
    -- header-only save below.
    resolveCancelTokensForSave (Language.toSnapshotTree snap)
    saveSnap incrFile snap

  -- save header-only snapshot (skips elaborated command bodies)
  if let some incrFile := incrHeaderSaveFileName? then
    saveSnap incrFile (Language.Lean.truncateToHeader snap)

  -- stats should be displayed even if there are (non-import) errors
  if printStats then
    env.displayStats

  if hasErrors then
    return none

  let trees := snaps.getAll.flatMap (match ·.infoTree? with | some t => #[t] | _ => #[])
  let usage? ← oleanFileName?.bindM fun oleanFileName => do
    let recorded ← recordedDeclConsts
    -- the digests cover the exported axioms, so both take the stored ones
    let env := if usageFileName?.isSome then storeExportedAxioms env else env
    let usage? := usageFileName?.map fun usageFileName =>
      let nodes := ModuleUsage.ownNodes env (ModuleUsage.ownConsts env recorded)
      let own := ModuleUsage.localDigests env nodes
      let provides := ModuleUsage.ownProvides env
      let indirect := ModuleUsage.ownIndirect env
      (usageFileName, nodes, own, ModuleUsage.closureDigest env own provides, provides, indirect)
    profileitIO ".olean serialization" finalOpts do
      let commandLints := collectCommandLints snaps none #[]
      let env ← Linter.recordLints inputCtx.fileMap env commandLints
      let env := usage?.elim env fun (_, _, own, closure, provides, indirect) =>
        ModuleUsage.setLocalDigests env own closure provides indirect
      writeModule (writeIR := !Compiler.compiler.postponeCompile.get finalOpts) env oleanFileName
    return usage?

  if let some ileanFileName := ileanFileName? then
    let references := Lean.Server.findModuleRefs inputCtx.fileMap trees (localVars := false)
    let (moduleRefs, decls) ← references.toLspModuleRefs
    let ilean := {
      module        := mainModuleName
      directImports := Server.collectImports ⟨snap.stx⟩
      references    := moduleRefs
      decls
      : Lean.Server.Ilean
    }
    IO.FS.writeFile ileanFileName $ Json.compress $ toJson ilean

  codegen env

  if let some out := trace.profiler.output.get? opts then
    let traceStates := snaps.getAll.map (·.traces)
    let profile ← Firefox.Profile.export mainModuleName.toString startTime traceStates opts
    IO.FS.writeFile ⟨out⟩ <| Json.compress <| toJson profile
  else if trace.profiler.serve.get finalOpts then
    let traceStates := snaps.getAll.map (·.traces)
    let profile ← Firefox.Profile.export mainModuleName.toString startTime traceStates opts
    Firefox.Profile.serve <| Json.compress <| toJson profile

  -- Last of the outputs: the usage data records every name resolved in writing the others.
  if let some (usageFileName, nodes, own, closure, provides, indirect) := usage? then
    let used ← ModuleUsage.usedFromInfoTrees trees (← usedNames)
    let lookups ← lookedUpSpecKeys
    let trace ← trace?.elim (pure none) (·.get)
    let source ← finishSourceRecord stopWatch inputCtx.inputString.utf8ByteSize
      incrLoadFileName?.isSome trace
    ModuleUsage.writeUsage env nodes own closure provides indirect used lookups
      (incrLoaded := incrLoadFileName?.isSome) usageFileName (source := some source)

  -- no point in freeing the snapshot graph and all referenced data this close to process exit
  Runtime.forget snaps
  return some env

end Lean.Elab
