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

/-!
# The decision's commands

`lake explain`, `lake decide`, `lake usage dump`, `lake usage identity`, `lake usage audit sample` and `lake usage
control`. Each decision here is the one `lake build` makes (`Lake.Usage.decide`), and each prints DECISION.json
(`Lake.Usage.DecisionRecord`) where a program reads it.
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
`lake decide --compile COMPILE.json [--entry ENTRY.json]… [--graph-record RECORD] [--store URL|DIR] --out
DECISION.json`: the decision for the compile COMPILE.json describes, against the store `--store` names
(`StoreSelection.withStore`: a `usage/v1` directory alone, or a shared store read through the local one; by default the
local store of the workspace in the current directory, read through to the shared store Lake's configuration names),
with the given entries as the candidates (each put into the store's `cas/` first, named by its bytes) or, with none,
the entries the store's index holds for the compile's identity. Given the module's OneGraph record, a record that does
not bind COMPILE.json (`graphRecordRefusal?`) compiles with its rule, after the rules that come before the binding
check (`cutoff-disabled`, `ineligible`). Writes the DECISION.json line to `--out`, whatever the verdict.
-/
public def decideCli (args : CliArgs) (sel : StoreSelection) : IO Unit := do
  let compile ← required "lake decide" "--compile" args.compile?
  let out ← required "lake decide" "--out" args.out?
  let spec ← CompileSpec.load compile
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
    let refusal? ← match graphRefusal?, ← store.control with
      | some r, .ok c => pure <| if c.enabled && !spec.precompile then some (r, c.generation) else none
      | _, _ => pure none
    let record ← match refusal? with
      | some (r, generation) => pure (recordOf spec (some (compileIdentity spec)) (.compile r) 0 0 0 generation)
      | none => (·.2) <$> decide spec store entries?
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
    | .ok (.unchanged c _) => reportUpdate json (.ok (.unchanged c c.line))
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

end Lake.Usage
