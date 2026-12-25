/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Usage.Audit
public import Lake.Config.Workspace
import Lake.Build.Run
import Lake.Build.Usage.Decide
import Lake.Util.Sha256
import Lean.Util.ModuleUsage.Trace
import Lean.Util.ModuleUsage.Contrib
import Lake.Util.IO
import Std.Data.HashMap
import Init.Data.String.Legacy

/-!
# The decision's commands

`lake explain`, `lake decide`, `lake usage dump`, `lake usage identity`, `lake usage audit sample|clean|ingest` and
`lake usage control show|init|disable|enable`. Each decision here is the one `lake build` makes (`Lake.Usage.decide`),
and each prints DECISION.json (`Lake.Usage.DecisionRecord`) where a program reads it.
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- A verdict as `lake build -v` prints it: `Kept <M> (<N> questions hold)` or `Compiling <M>: <reason>`. -/
public def verdictLine (module : Name) (verdict : Verdict) (record : DecisionRecord) : String :=
  match verdict with
  | .keep _ => s!"Kept {module} ({record.questions} questions hold)"
  | .compile reason => s!"Compiling {module}: {reason.render}"

/--
`lake explain MODULE [--json]`: the decision `lake build` would make for `mod` now (`Module.explain`), its imports built
first. Prints the verdict line (`verdictLine`), or with `json` the decision's DECISION.json line.
-/
public def explain (ws : Workspace) (cfg : BuildConfig) (mod : Module) (json : Bool) : IO Unit := do
  let (verdict, record) ← ws.runBuild mod.explain cfg
  IO.println (if json then record.line else verdictLine mod.name verdict record)

/-- The options of `lake decide` and `lake usage` (`Lake.LakeOptions.usage`). -/
public structure CliArgs where
  /-- `--compile`: a COMPILE.json. -/
  compile? : Option String := none
  /-- `--entry`, each time it is given: an ENTRY.json. -/
  entries : Array String := #[]
  /-- `--store`: a store's `usage/v1` directory, or a shared store's URL. -/
  store? : Option String := none
  /-- `--out`: where DECISION.json goes. -/
  out? : Option String := none
  /-- `--n`: how many modules the audit samples. -/
  n? : Option Nat := none
  /-- `--seed`: the seed of the audit's sample. -/
  seed? : Option Nat := none
  /-- `--store-id`: the store identity a control command's caller read; a control naming another is not written. -/
  storeId? : Option String := none
  /-- `--reason`: why `lake usage control disable` turns the cutoff off. -/
  reason? : Option String := none
  /-- `--generation`: the control generation the caller of `lake usage control disable` read. -/
  generation? : Option Nat := none
  /-- `--toolchain`, as given: the githash of the toolchain of the keep a disable answers. -/
  toolchain? : Option String := none
  /-- `--graph-record`: the module's OneGraph record (C6), its line of `lean-graph.jsonl`, that `lake decide` checks. -/
  graphRecord? : Option String := none
  /-- `--part-digests`: the SHA-256 of the parts COMPILE.json's `importArts` names, as the caller has them bound. -/
  partDigests? : Option String := none
  /-- `--manifest`, each time it is given: a cutoff build's manifest (`lake usage audit clean`). -/
  manifests : Array String := #[]
  /-- `--clean-manifest`: the manifest of an external builder's clean build (`lake usage audit clean`). -/
  cleanManifest? : Option String := none
  /-- `--confirm-manifest`, each time it is given: a manifest of two more fresh compiles (`lake usage audit clean`). -/
  confirmManifests : Array String := #[]
  /-- `--audit-run`: the audit run that `lake usage audit clean` records, or whose record `enable` reads. -/
  auditRun? : Option String := none
  /-- `--attempt`: the attempt of a workflow run. -/
  attempt? : Option Nat := none
  /-- `--run`: the workflow run whose evidence `lake usage audit ingest` reads. -/
  run? : Option String := none
  /-- `--target`: the store whose `ctl/cutoff` an audit's record may re-enable. -/
  target? : Option String := none
  /-- `--staging`: the staging store of the run an audit audits. -/
  staging? : Option String := none
  /-- `--evidence`: the merge-queue sample's evidence (`lake usage audit ingest`). -/
  evidence? : Option String := none
  deriving Inhabited

/-- The value `v?` of the option `opt`; an error naming the command `cmd` if it is missing. -/
def required (cmd opt : String) (v? : Option α) : IO α := do
  let some v := v? | throw <| IO.userError s!"{cmd}: missing option {opt}"
  return v

/--
Why the compile `spec` may not be decided under the module's OneGraph record `record` (C6, `lake decide
--graph-record`), or `none`: rule `version` for a record of another `version`; rule `binding` when its `name`,
`components`, `is_module`, `prelude`, `precompile` or `imports` (`module`, `all`, `exported`, `meta`, in order) differ
from COMPILE.json's, or when its `source`, COMPILE.json's `source` and the digest of `sourceBytes`, the bytes at
COMPILE.json's `source_path` (`none`: they cannot be read), are not one digest.
-/
public def graphRecordRefusal? (spec : CompileSpec) (record : Json) (sourceBytes : Option ByteArray) : Option Reason :=
  let binding (why : String) : Option Reason := some {rule := .binding, detail := s!"the OneGraph record: {why}"}
  match record.getObjValAs? Nat "version" with
  | .error _ => binding "no version"
  | .ok v =>
    if v != 1 then some {rule := .version, detail := s!"the OneGraph record has version {v}, not 1"} else
    let field (k : String) := record.getObjValD k
    let components := spec.module.components.map fun c => Json.str c.toString
    let importJson (i : Import) : Json := Json.mkObj [("module", .str i.module.toString), ("all", .bool i.importAll),
      ("exported", .bool i.isExported), ("meta", .bool i.isMeta)]
    let fileDigest := sourceBytes.map fun b => ({sha256 := sha256Bytes b, size := b.size} : SourceDigest)
    if field "name" != .str spec.module.toString || field "components" != .arr components.toArray then
      binding s!"it is the record of {field "name"}, not of {spec.module}"
    else if field "is_module" != .bool spec.isModule then binding "is_module differs"
    else if field "prelude" != .bool spec.isPrelude then binding "prelude differs"
    else if field "precompile" != .bool spec.precompile then binding "precompile differs"
    else if field "imports" != .arr (spec.imports.map importJson) then binding "its imports differ"
    else match (field "source").getStr?.toOption.bind SourceDigest.ofString?, fileDigest with
      | some d, some f =>
        if d == spec.source && f == spec.source then none
        else binding s!"its source {d.text}, COMPILE.json's {spec.source.text} and the bytes at {spec.sourcePath} \
          ({f.text}) are not one digest"
      | none, _ => binding "no source digest"
      | _, none => binding s!"the source {spec.sourcePath} cannot be read"

/--
The SHA-256 of the parts COMPILE.json's `importArts` names, from `--part-digests FILE` (R15): a JSON object from each
part's path, exactly as `importArts` names it, to its digest, `<sha256 hex>` or `<sha256 hex>:<size>` (the REAPI digest a
Buck digests record holds). The decision takes a listed part's digest from here instead of hashing its bytes; a part
not listed is hashed as without the file (`DecideFiles.disk`).
-/
def readPartDigests (file : String) : IO DecideFiles := do
  let j ← match Json.parse (← IO.FS.readFile file) with
    | .ok j => pure j
    | .error e => throw <| IO.userError s!"{file}: {e}"
  let obj ← match j.getObj? with
    | .ok o => pure o
    | .error _ => throw <| IO.userError s!"{file}: not a JSON object of part paths to digests"
  let digests ← obj.foldlM (init := ({} : Std.HashMap String Sha256)) fun m k v => do
    let some s := v.getStr?.toOption | throw <| IO.userError s!"{file}: {k}: not a string"
    let some h := (s.splitOn ":").head?.bind Sha256.ofHex?
      | throw <| IO.userError s!"{file}: {k}: {s.quote} is not <sha256 hex>[:<size>]"
    return m.insert k h
  let partSha256 (memo : Memo) (path : FilePath) : IO Sha256 :=
    match digests.get? path.toString with
    | some h => pure h
    | none => memo.sha256File path
  return {DecideFiles.disk with partSha256}

/--
`lake decide --compile COMPILE.json [--entry ENTRY.json]… [--graph-record RECORD] [--part-digests FILE] [--store URL|DIR]
--out DECISION.json`: the decision for the compile COMPILE.json describes, against the store `--store` names
(`StoreSelection.withStore`: a `usage/v1` directory alone, or a shared store read through the local one; by default the
local store of the workspace in the current directory, read through to the shared store Lake's configuration names),
with the given entries as the candidates (each put into the store's `cas/` first, named by its bytes) or, with none,
the entries the store's index holds for the compile's identity. It admits the compile's toolchain first, once
(`Lean.Toolchain.admitPinned`, with `<store>/../toolchain-verified` as the fallback for a read-only toolchain, as `lake
build` uses its cache's; `Admission.ofStart`), and the decision refuses without that admission (`toolchain-unverified`).
Given the module's OneGraph record, a record that does not bind COMPILE.json (`graphRecordRefusal?`) compiles with its
rule, after the rules that come before the binding check (admission, `cutoff-disabled`, a control without a store
identity, `ineligible`). Given part digests (`readPartDigests`), the binding check takes each listed part's SHA-256
from them. Writes the DECISION.json line to `--out`, whatever the verdict.
-/
public def decideCli (args : CliArgs) (sel : StoreSelection) : IO Unit := do
  let compile ← required "lake decide" "--compile" args.compile?
  let out ← required "lake decide" "--out" args.out?
  let spec ← CompileSpec.load compile
  let files ← match args.partDigests? with
    | some file => readPartDigests file
    | none => pure DecideFiles.disk
  let graphRefusal? ← match args.graphRecord? with
    | none => pure none
    | some file =>
      let record ← match Json.parse (← IO.FS.readFile file) with
        | .ok j => pure j
        | .error e => throw <| IO.userError s!"{file}: {e}"
      let bytes? ← match ← (IO.FS.readBinFile spec.sourcePath).toBaseIO with
        | .ok b => pure (some b)
        | .error _ => pure none
      pure (graphRecordRefusal? spec record bytes?)
  sel.withStore args.store? fun store => do
    let mut names : Array EntryName := #[]
    for f in args.entries do
      let entry ← IO.ofExcept (Json.parse (← IO.FS.readFile f) >>= Entry.fromJson?)
      names := names.push (← store.putBytes entry.bytes)
    let entries? := if args.entries.isEmpty then none else some names
    let verified := store.root / ".." / "toolchain-verified"
    let start ← match ← (Lean.Toolchain.admitPinned spec.toolchainRoot verified).toBaseIO with
      | .ok r => pure r
      | .error e => pure (.error (spec.toolchainRoot, toString e))
    let admitted := start matches .ok _
    -- a record that does not bind COMPILE.json refuses after the rules before the binding check, admission included
    let refusal? ← match graphRefusal?, ← store.control with
      | some r, .ok c =>
        pure <| if admitted && c.enabled && c.store.isSome && !spec.precompile then some (r, c.generation) else none
      | _, _ => pure none
    let record ← match refusal? with
      | some (r, generation) => pure (recordOf spec (some (compileIdentity spec)) (.compile r) 0 0 0 generation)
      | none => (·.2) <$> decide (Admission.ofStart start) spec store entries? files
    IO.FS.writeFile out (record.line ++ "\n")

/-- `lake usage identity --compile COMPILE.json`: the compile identity (`compileIdentity`) as 64 hex digits. -/
public def identityCli (args : CliArgs) : IO Unit := do
  let compile ← required "lake usage identity" "--compile" args.compile?
  IO.println (compileIdentity (← CompileSpec.load compile)).hex

/-- `lake usage dump FILE`: a `.qtrace`, a `.qcontrib` or an ENTRY.json for people. -/
public def dumpCli (file : String) : IO Unit := do
  let bytes ← IO.FS.readBinFile file
  let starts (magic : ByteArray) := bytes.size ≥ magic.size && bytes.extract 0 magic.size == magic
  let lines ← if starts Trace.magic then
      pure (Trace.dumpLines (← IO.ofExcept (Trace.decode? bytes)))
    else if starts Contrib.magic then
      pure (Contrib.dumpLines (← IO.ofExcept (Contrib.decode? bytes)))
    else
      let some text := String.fromUTF8? bytes | throw <| IO.userError s!"{file}: no record this Lake reads"
      let entry ← IO.ofExcept (Json.parse text >>= Entry.fromJson?)
      pure #[s!"entry {entry.name}", entry.toJson.pretty]
  lines.forM IO.println

/--
`lake usage audit sample --n N [--seed S] [--json]`: compiles `N` kept modules of the workspace again in a scratch
directory under the workspace's build directory and compares every output part (`auditSample`). Prints
`audit: <M>: same` or `audit: <M>: differs: <parts>` per module and `audit: sampled <K> of <M> kept modules; <D>
differ`, or with `json` one object `{"seed","kept","sampled","differ"}`. Exits 0 when none differs, 1 when one does, and
2, printing `audit: UNKNOWN: no kept module to sample`, when the workspace has no kept module: a sample of nothing
passes nothing.
-/
public def auditSampleCli (ws : Workspace) (cfg : BuildConfig) (args : CliArgs) (json : Bool) : IO UInt32 := do
  let n ← required "lake usage audit sample" "--n" args.n?
  let seed ← match args.seed? with
    | some s => pure s
    | none => pure <| (← IO.getRandomBytes 4).foldl (fun acc b => acc * 256 + b.toNat) (0 : Nat)
  let dir ← uniqueTmpPath ((← IO.currentDir) / ws.root.buildDir / "audit")
  let result ← try ws.runBuild (auditSample n seed dir) cfg finally removeDirAllIfExists dir
  let differ := (result.sampled.filter (!·.differs.isEmpty)).size
  if json then
    IO.println (Json.mkObj [("seed", toJson result.seed), ("kept", toJson result.kept),
      ("sampled", toJson result.sampled.size), ("differ", toJson differ)]).compress
  else if result.kept == 0 then
    IO.println "audit: UNKNOWN: no kept module to sample"
  else
    for o in result.sampled do
      IO.println <| if o.differs.isEmpty then s!"audit: {o.module}: same"
        else s!"audit: {o.module}: differs: {", ".intercalate o.differs.toList}"
    IO.println s!"audit: sampled {result.sampled.size} of {result.kept} kept modules; {differ} differ"
  return if result.kept == 0 then 2 else if differ > 0 then 1 else 0

/--
`lake usage control show [--json] [--store URL|DIR]`: the store's `ctl/cutoff` (`readControlAt`; a store without one is
enabled at generation 0 with no identity, and reading creates nothing): with `json`, its C4 object as canonical JSON,
else `Control.line`. Prints `usage control: UNKNOWN: <why>` and exits 2 when it cannot be read.
-/
public def controlShowCli (sel : StoreSelection) (args : CliArgs) (json : Bool) : IO UInt32 :=
  sel.withStore args.store? fun store => do
    match ← readControlAt store with
    | .ok (c, _) =>
      IO.println (if json then canonicalJson c.toJson else c.line)
      return 0
    | .error e =>
      IO.println s!"usage control: UNKNOWN: {e}"
      return 2

/-- Prints what an update of the control did (`ControlUpdate.report`), or with `json` the control after it, and gives
the exit code; a write the store refuses is an error. -/
def reportUpdate (json : Bool) (r : Except String ControlUpdate) : IO UInt32 := do
  let u ← IO.ofExcept r
  let (line, code) := u.report
  match json, u with
  | true, .written c | true, .unchanged c _ => IO.println (canonicalJson c.toJson)
  | _, _ => IO.println line
  return code

/--
`lake usage control init [--store-id ID] [--json] [--store URL|DIR]`: creates the store's control if it has none,
enabled at generation 0 with a fresh store identity (`initControl`); one that is there stays as it is. Prints the
control; exits as `ControlUpdate.report` says (4 when `--store-id` names another identity).
-/
public def controlInitCli (sel : StoreSelection) (args : CliArgs) (json : Bool) : IO UInt32 :=
  sel.withStore args.store? fun store => do
    match ← initControl store args.storeId? with
    | .ok (.unchanged c _) =>
      IO.println (if json then canonicalJson c.toJson else c.line)
      return 0
    | r => reportUpdate json r

/--
`lake usage control disable --reason R [--commit SHA] [--toolchain HASH] [--generation G] [--store-id ID] [--store
URL|DIR]`: turns the cutoff off (`disableControl`) for the toolchain `HASH`, by default this Lake's (`toolchain`), only
while the control's generation is `G` and its store identity `ID` when given. Prints and exits as
`ControlUpdate.report` says; a write the store refuses is an error.
-/
public def controlDisableCli (sel : StoreSelection) (args : CliArgs) (commit? : Option String) (toolchain : String)
    (json : Bool) : IO UInt32 := do
  let reason ← required "lake usage control disable" "--reason" args.reason?
  sel.withStore args.store? fun store => do
    let toolchain := args.toolchain?.getD toolchain
    reportUpdate json (← disableControl store reason commit? (some toolchain) args.generation? args.storeId?)

/--
`lake usage control enable --audit-run ID [--json] [--store URL|DIR]`: re-enables the cutoff of the store on the clean
audit its record `ctl/audits/ID` holds (`enableControl`, PC-C4-audits r2's checks); a missing or unreadable record
refuses. Prints and exits as `ControlUpdate.report` says (4: refused, naming the record and the field).
-/
public def controlEnableCli (sel : StoreSelection) (args : CliArgs) (json : Bool) : IO UInt32 := do
  let run ← required "lake usage control enable" "--audit-run" args.auditRun?
  unless isPathComponent run do
    throw <| IO.userError s!"lake usage control enable: --audit-run {run.quote} is not one path component"
  let shared? := sel.cfg?.bind fun cfg => ((sharedStore? sel.env cfg none sel.offline).toOption.join).map (·.root)
  sel.withStore args.store? fun store => do
    match ← store.readObject? s!"ctl/audits/{run}" with
    | .error e =>
      IO.println s!"usage control: UNKNOWN: ctl/audits/{run}: {e}"
      return 2
    | .ok none =>
      IO.println s!"usage control: refused: ctl/audits/{run}: there is no such record; nothing written"
      return 4
    | .ok (some bytes) =>
      match (String.fromUTF8? bytes).elim (.error "not UTF-8") Json.parse >>= AuditRecord.fromJson? with
      | .error e =>
        IO.println s!"usage control: refused: ctl/audits/{run}: {e}; nothing written"
        return 4
      | .ok r => reportUpdate json (← enableControl store r run store.rootName shared?)

/-- Prints an audit (`CleanCounts.lines`, or with `json` `CleanCounts.json`). -/
def printAudit (json : Bool) (ms : Array CleanModule) : IO CleanCounts := do
  let counts := CleanCounts.of ms
  if json then IO.println (counts.json ms).compress
  else (counts.lines ms).forM IO.println
  return counts

/-- Disables the cutoff of `store` for the confirmed mismatches of `ms`, conditionally on the control `c` read before
the audit (its generation and identity), and prints what the disable did. -/
def disableOnConfirmed (store : Store) (c : Control) (what : String) (ms : Array CleanModule) (commit : String)
    (toolchain? : Option String) : IO Unit := do
  let u ← IO.ofExcept (← disableControl store (confirmedReason what ms) (some commit) toolchain? (some c.generation)
    c.store)
  IO.println u.report.1

/-- The parts of `files` (each with its part name), each with the SHA-256 of its bytes, `none` for a file that is not
there. -/
def partsOfFiles (files : Array (String × FilePath)) : IO (Array (String × Option Sha256)) :=
  files.mapM fun (p, f) => do
    if ← f.pathExists then return (p, some (← sha256File f)) else return (p, none)

/-- What `lake usage audit clean` needs of the workspace in Lake mode: it, the build configuration, and the `lake`
that runs the clean build. -/
public structure CleanLakeMode where
  ws : Workspace
  cfg : BuildConfig
  lake : FilePath

/--
The clean build of Lake mode (task 4.6): `lake build` in a child process in the workspace at `root`, with a store of its
own whose control is off (every module compiles, `cutoff-disabled`), no artifact cache and no remote cache, its
decisions in `dir`. Gives each module's compile identity from those decisions. A tree that has a build directory
(`buildDir`) is refused: a clean build starts from nothing.
-/
def cleanBuild (lake root buildDir dir : FilePath) : IO (NameMap Sha256) := do
  if ← buildDir.pathExists then
    throw <| IO.userError s!"a clean build needs a tree without a build directory, and {buildDir} exists"
  let cache := dir / "cache"
  let store ← Store.ofDir (cache / "usage" / "v1") root
  let off : Control :=
    {enabled := false, generation := 1, store := some (← freshStoreId), reason := some "the clean audit's build"}
  discard <| store.createLocalControl off
  let decisions := dir / "decisions.jsonl"
  let env : Array (String × Option String) := #[("LAKE_CACHE_DIR", some cache.toString),
    ("LAKE_ARTIFACT_CACHE", some "false"), ("LAKE_REMOTE_CACHE", none), ("LAKE_CACHE_TOKEN_CMD", none),
    ("LAKE_USAGE_DECISIONS", some decisions.toString)]
  let out ← IO.Process.output {cmd := lake.toString, args := #["build"], cwd := some root, env}
  unless out.exitCode == 0 do
    throw <| IO.userError s!"the clean build failed (exit code {out.exitCode}):\n{out.stdout}{out.stderr}"
  let text ← match ← (IO.FS.readFile decisions).toBaseIO with
    | .ok t => pure t
    | .error _ => pure ""
  return (text.splitOn "\n").foldl (init := {}) fun m line =>
    match Json.parse line >>= DecisionRecord.fromJson? with
    | .ok r => match r.identity with
      | some i => m.insert r.module i
      | none => m
    | .error _ => m

/-- The commit the workspace at `root` is checked out at (`git rev-parse HEAD`). -/
def gitHead (root : FilePath) : IO String := do
  let out ← IO.Process.output {cmd := "git", args := #["rev-parse", "HEAD"], cwd := root}
  unless out.exitCode == 0 do
    throw <| IO.userError s!"{root}: git rev-parse HEAD failed: {out.stderr.trimAscii.copy}"
  return out.stdout.trimAscii.copy

/--
`lake usage audit clean --commit SHA --manifest M… [--json] [--store URL|DIR]` (task 4.6): the modules some cutoff
build of `SHA` kept, each compared with a clean compile of the same identity (`auditKept`); a mismatch is compiled twice
more, and only one whose two fresh compiles agree with each other and differ from the kept outputs is confirmed, which
disables the store's cutoff (`disableControl`, conditional on the control read before the audit) and exits 1.
- Lake mode (`lake`): a clean build of the workspace, which must be at `SHA` (`cleanBuild`); the fresh compiles are
  `Module.recompileInto`.
- Manifest mode (`--clean-manifest FILE`, an external builder's clean build, same format): the fresh compiles are
  `--confirm-manifest A --confirm-manifest B`; without them, each mismatch prints `usage audit: needs confirmation:` and
  the command exits 3.
Both compare every part but the log (`auditedParts`).
Each `M` is a manifest file or a shared store's manifest URL; with `--audit-run ID --target URL|DIR --staging URL|DIR`,
`M` is the builder whose manifest of `SHA` the staging store holds, and the audit writes its record `ctl/audits/ID` in
the target store (`AuditRecord`, created once; exit 4 when one is there). Exits 2, `UNKNOWN`, when it compared nothing.
-/
public def auditCleanCli (sel : StoreSelection) (args : CliArgs) (commit? : Option String) (json : Bool)
    (lakeMode? : Option CleanLakeMode) : IO UInt32 := do
  let cmd := "lake usage audit clean"
  let commit ← required cmd "--commit" commit?
  if args.manifests.isEmpty then throw <| IO.userError s!"{cmd}: missing option --manifest"
  if !args.confirmManifests.isEmpty && args.confirmManifests.size != 2 then
    throw <| IO.userError s!"{cmd}: --confirm-manifest is given twice, once for each fresh compile"
  let record? ← match args.auditRun? with
    | none => pure none
    | some run =>
      unless isPathComponent run do throw <| IO.userError s!"{cmd}: --audit-run {run.quote} is not one path component"
      pure (some (run, ← required cmd "--target" args.target?, ← required cmd "--staging" args.staging?))
  sel.withStore (record?.map (·.2.1) <|> args.store?) fun store => do
  -- the control the audit answers to, read before it, which a disable and the record are conditional on
  let (c0, _) ← match ← readControlAt store with
    | .ok r => pure r
    | .error e =>
      IO.println s!"usage audit: UNKNOWN: {store.rootName}/ctl/cutoff: {e}"
      return 2
  -- the cutoff manifests, each with its name
  let manifests ← match record? with
    | none => args.manifests.mapM fun a => do return (a, (← loadManifestArg a))
    | some (_, _, staging) =>
      sel.withStore (some staging) fun st => args.manifests.mapM fun builder => do
        unless isPathComponent builder do
          throw <| IO.userError s!"{cmd}: with --staging, --manifest names a builder, not {builder.quote}"
        let path := manifestPath commit builder
        match ← st.readObject? path with
        | .ok (some bytes) =>
          let m ← IO.ofExcept (Manifest.ofBytes? bytes |>.mapError (s!"{staging}/{path}: {·}"))
          return (builder, m, bytes)
        | .ok none => throw <| IO.userError s!"{staging}/{path}: there is no such manifest"
        | .error e => throw <| IO.userError s!"{staging}/{path}: {e}"
  for (name, m, _) in manifests do
    unless m.commit == commit do throw <| IO.userError s!"{cmd}: {name} is a manifest of {m.commit}, not of {commit}"
  let kept := manifests.foldl (init := #[]) fun acc (name, m, _) =>
    m.rows.foldl (init := acc) fun acc (n, row) => if row.kept then acc.push (name, n, CompileParts.ofManifest row) else acc
  let ms ← match args.cleanManifest?, lakeMode? with
    | some cleanArg, _ =>
      let (clean, _) ← loadManifestArg cleanArg
      let confirms ← args.confirmManifests.mapM fun a => do return (← loadManifestArg a).1
      let pick (a b : Manifest) (n : Name) : IO (Except String (CompileParts × CompileParts)) :=
        pure <| match a.modules.find? n, b.modules.find? n with
          | some x, some y => .ok (CompileParts.ofManifest x, CompileParts.ofManifest y)
          | _, _ => .error "a confirmation manifest has no row of it"
      let confirm? := match confirms[0]?, confirms[1]? with
        | some a, some b => some (pick a b)
        | _, _ => none
      auditKept kept (fun n => return (clean.modules.find? n).map CompileParts.ofManifest) confirm? auditedParts
    | none, some lm =>
      let head ← gitHead lm.ws.root.dir
      unless head == commit do
        throw <| IO.userError s!"{cmd}: the workspace is at {head}, not {commit}; a clean build is of the audited commit"
      let among := auditedParts
      IO.FS.withTempDir fun dir => do
        let identities ← cleanBuild lm.lake lm.ws.root.dir (lm.ws.root.dir / lm.ws.root.buildDir) dir
        let filesOf (mod : Module) := among.filterMap fun p => (p, ·) <$> mod.outputPartFile? p
        let clean (n : Name) : IO (Option CompileParts) := do
          let some mod := lm.ws.findModule? n | return none
          return some {identity := identities.find? n, parts := ← partsOfFiles (filesOf mod)}
        let confirm (n : Name) : IO (Except String (CompileParts × CompileParts)) := do
          let some mod := lm.ws.findModule? n | return .error "it is not a module of this workspace"
          let both ← lm.ws.runBuild (show FetchM (Job (Array (Array (String × FilePath × FilePath)))) from do
            let j1 ← mod.recompileInto (dir / "fresh" / n.toString / "1")
            let j2 ← mod.recompileInto (dir / "fresh" / n.toString / "2")
            return Job.collectArray #[j1, j2] "audit") lm.cfg
          let fresh (pairs : Array (String × FilePath × FilePath)) : IO CompileParts := do
            return {identity := identities.find? n,
                    parts := ← partsOfFiles (pairs.filterMap fun (p, f, _) => if among.contains p then some (p, f) else none)}
          return .ok (← fresh both[0]!, ← fresh both[1]!)
        auditKept kept clean (some confirm) among
    | none, none => throw <| IO.userError s!"{cmd}: no workspace here for a clean build, and no --clean-manifest"
  let counts ← printAudit json ms
  if counts.differ > 0 then
    let toolchain? := kept.findSome? fun (_, n, _) =>
      manifests.findSome? fun (_, m, _) => (m.modules.find? n).bind fun row => (row.check n).toOption.join.map (·.toolchain)
    disableOnConfirmed store c0 s!"clean audit of {commit}" ms commit toolchain?
  let mut code := counts.exitCode
  if let some (run, _, staging) := record? then
    code ← writeAuditRecord store c0 run (args.attempt?.getD 1) commit staging sel manifests counts code
  return code
where
  /-- Writes the audit's record `ctl/audits/<run>` in the target store `target`, whose control was `c0` when the audit
  started; prints why it writes none when one of its conditions fails. An audit whose mismatches wait for confirmation
  is not finished, so it writes none: the same run, called again with `--confirm-manifest`, writes the one record. Gives
  the exit code (4 when a record of the run is there already). -/
  writeAuditRecord (target : Store) (c0 : Control) (run : String) (attempt : Nat) (commit staging : String)
      (sel : StoreSelection) (manifests : Array (String × Manifest × ByteArray)) (counts : CleanCounts) (code : UInt32) :
      IO UInt32 := do
    let noRecord (why : String) : IO UInt32 := do
      IO.println s!"usage audit: no record: {why}"
      return code
    unless counts.confirm.isEmpty do
      return ← noRecord s!"{counts.confirm.size} mismatch(es) wait for confirmation; run again with --confirm-manifest"
    if c0.enabled then return ← noRecord s!"the target's cutoff is enabled; a record answers a disable"
    let some (builder, m, bytes) := manifests[0]? | return ← noRecord "no manifest"
    if manifests.size != 1 then return ← noRecord "a record names one audited manifest; give one --manifest"
    let stagingInfo ← sel.withStore (some staging) fun st => do
      let nonce? ← match ← st.readObject? "ctl/staging" with
        | .ok (some b) =>
          pure <| ((String.fromUTF8? b).elim (.error "not UTF-8") Json.parse >>= (·.getObjValAs? String "nonce")).toOption
        | _ => pure none
      let ctl? ← match ← readControlAt st with
        | .ok (c, _) => pure (some c)
        | .error _ => pure none
      return (nonce?, ctl?, st.rootName)
    let (some nonce, some sc, stagingRoot) := stagingInfo
      | return ← noRecord s!"{staging} has no ctl/staging or no readable ctl/cutoff: not a staging store"
    unless sc.enabled do return ← noRecord s!"{staging}'s cutoff is not enabled"
    -- every kept row binds its entry (`ManifestModule.check`, which refuses an entry of another version); the record
    -- names the one toolchain and compiler those entries were made with
    let mut pairs : Array (String × String) := #[]
    for (n, row) in m.rows do
      unless row.kept do continue
      match row.check n with
      | .ok (some e) => unless pairs.contains (e.toolchain, e.compiler.hex) do pairs := pairs.push (e.toolchain, e.compiler.hex)
      | .ok none => return ← noRecord s!"the audited manifest's kept row {n} names no entry"
      | .error why => return ← noRecord s!"the audited manifest does not bind its entries: {why}"
    let distinct := pairs
    let some (toolchain, compiler) := (if distinct.size == 1 then distinct[0]? else none)
      | return ← noRecord s!"the audited run's kept entries name {distinct.size} toolchains, not one"
    let (c1, _) ← match ← readControlAt target with
      | .ok r => pure r
      | .error e => return ← noRecord s!"the target's ctl/cutoff cannot be read again: {e}"
    let unchanged := c1.generation == c0.generation && c1.changedAt == c0.changedAt
    let r : AuditRecord := {
      run, attempt, target := target.rootName, disableGeneration := c0.generation, disableAt := c0.changedAt, commit,
      toolchain, compiler, staging := stagingRoot, stagingCreated := nonce, stagingGeneration := sc.generation,
      manifestSha256 := (sha256Bytes bytes).hex, manifestBuilder := builder, kept := counts.kept,
      compared := counts.compared, notComparable := counts.notComparable, differ := counts.differ,
      nondeterministic := counts.nondeterministic,
      verdict := auditVerdict counts.kept counts.compared counts.notComparable counts.differ counts.nondeterministic
        unchanged
      recordedAt := rfc3339OfSecs (← wallClockSecs).toNat }
    match ← target.createObject s!"ctl/audits/{run}" (canonicalJson r.toJson).toUTF8 with
    | .ok true =>
      IO.println s!"usage audit: recorded ctl/audits/{run}: verdict {r.verdict}"
      return code
    | .ok false =>
      IO.println s!"usage audit: refused: ctl/audits/{run} is there already; a record is written once"
      return 4
    | .error e => throw <| IO.userError e

/-- The merge-queue sample's evidence (`lake usage audit ingest`): the run, attempt and commit it claims, the toolchain
and control generation it ran under, and per module the compile identity, the entry it kept and two fresh compiles'
parts. -/
structure Evidence where
  run : String
  attempt : Nat
  commit : String
  toolchain : String
  generation : Nat
  modules : Array (Name × Sha256 × EntryName × Array (String × Option Sha256) × Array (String × Option Sha256))

def Evidence.fromJson? (j : Json) : Except String Evidence := do
  checkVersion "evidence" j 1
  exactKeys "evidence" j #["attempt", "commit", "generation", "modules", "run", "toolchain", "v"]
  let parts (j : Json) : Except String (Array (String × Option Sha256)) := do
    let o ← j.getObj?
    o.foldlM (init := #[]) fun acc k v => do return acc.push (k, ← match v with
      | .null => pure none
      | v => some <$> Sha256.fromJson? v)
  let mods ← (← j.getObjVal? "modules").getObj?
  let modules ← mods.foldlM (init := #[]) fun acc k v => do
    let n := k.toName
    if n.isAnonymous then throw s!"evidence: bad module name {k.quote}"
    exactKeys s!"evidence module {k}" v #["entry", "fresh", "identity"]
    let fresh ← v.getObjValAs? (Array Json) "fresh"
    unless fresh.size == 2 do throw s!"evidence module {k}: two fresh compiles, not {fresh.size}"
    return acc.push (n, ← v.getObjValAs? Sha256 "identity", ← v.getObjValAs? Sha256 "entry", ← parts fresh[0]!,
      ← parts fresh[1]!)
  let run ← j.getObjValAs? String "run"
  let attempt ← j.getObjValAs? Nat "attempt"
  let commit ← j.getObjValAs? String "commit"
  let toolchain ← j.getObjValAs? String "toolchain"
  let generation ← j.getObjValAs? Nat "generation"
  return {run, attempt, commit, toolchain, generation, modules}

/--
`lake usage audit ingest --evidence FILE --commit SHA --run RUN --attempt N [--json] [--store URL|DIR]` (task 4.6, the
controller job): the merge-queue sample's evidence, which the job's reconstruction made and which proves nothing by
itself. `SHA`, `RUN` and `N` come from the workflow's authenticated metadata; evidence that names another run, attempt
or commit, or another generation than the store's control now (a replay), is refused whole (exit 4, nothing written).
Each module's kept entry is read from the store itself: it must be in the index of the evidence's identity, of that
module, and of the evidence's toolchain, else the module is not comparable. Only a mismatch both fresh compiles agree on
disables the cutoff (conditionally on the control read), and exits 1; lines and other exits as `lake usage audit clean`.
-/
public def auditIngestCli (sel : StoreSelection) (args : CliArgs) (commit? : Option String) (json : Bool) :
    IO UInt32 := do
  let cmd := "lake usage audit ingest"
  let file ← required cmd "--evidence" args.evidence?
  let commit ← required cmd "--commit" commit?
  let run ← required cmd "--run" args.run?
  let attempt ← required cmd "--attempt" args.attempt?
  let ev ← match Json.parse (← IO.FS.readFile file) >>= Evidence.fromJson? with
    | .ok e => pure e
    | .error e => throw <| IO.userError s!"{file}: {e}"
  sel.withStore args.store? fun store => do
  let (c, _) ← match ← readControlAt store with
    | .ok r => pure r
    | .error e =>
      IO.println s!"usage audit: UNKNOWN: {store.rootName}/ctl/cutoff: {e}"
      return 2
  let refuse (why : String) : IO UInt32 := do
    IO.println s!"usage audit: refused: {file}: {why}; nothing written"
    return 4
  if ev.run != run then return ← refuse s!"it is the evidence of run {ev.run}, not {run}"
  if ev.attempt != attempt then return ← refuse s!"it is the evidence of attempt {ev.attempt}, not {attempt}"
  if ev.commit != commit then return ← refuse s!"it is the evidence of commit {ev.commit}, not {commit}"
  if ev.generation != c.generation then
    return ← refuse s!"it was made under control generation {ev.generation}; the store's is {c.generation}"
  let ms ← ev.modules.mapM fun (n, identity, name, f1, f2) => do
    let source := s!"run {run}"
    let notComparable (why : String) : IO CleanModule := return {module := n, source, outcome := .notComparable why}
    let entry ← match ← store.readEntry name with
      | .ok e => pure e
      | .error (.version v) =>
        return ← notComparable s!"its entry {name} has version {v}, not {entryVersion}: a Lake of another entry format \
          wrote it"
      | .error (.unreadable why) => return ← notComparable s!"its entry {name} cannot be read: {why}"
    unless entry.module == n && entry.identity == identity do
      return ← notComparable s!"its entry {name} is not of {n} with identity {identity}"
    unless entry.toolchain == ev.toolchain do
      return ← notComparable s!"its entry {name} is of toolchain {entry.toolchain}, not {ev.toolchain}"
    match ← store.lookup identity with
    | .ok names => unless names.contains name do
        return ← notComparable s!"the store's index of {identity} does not name entry {name}"
    | .error e => return ← notComparable s!"the store's index of {identity}: {e}"
    -- only the parts a fresh compile lists (`null`: it did not make it) are compared; a part neither lists, such as the
    -- IR record of a module that postpones code generation, can be neither confirmed nor cleared
    let made := auditedParts.filter fun p => f1.any (·.1 == p) || f2.any (·.1 == p)
    let d12 := partsDiffering made f1 f2
    let dk := partsDiffering made entry.outputs f1
    let outcome : CleanOutcome :=
      if made.isEmpty then .notComparable "its fresh compiles list no part"
      else if !d12.isEmpty then .nondeterministic d12 else if !dk.isEmpty then .confirmed dk else .same
    return {module := n, source, outcome}
  let counts ← printAudit json ms
  if counts.differ > 0 then
    disableOnConfirmed store c s!"merge-queue sample of {commit} (run {run}, attempt {attempt}, ingested)" ms commit
      (some ev.toolchain)
  return counts.exitCode

end Lake.Usage
