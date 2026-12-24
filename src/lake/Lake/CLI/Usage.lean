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

`lake explain`, `lake decide`, `lake usage dump`, `lake usage identity` and `lake usage audit sample`. Each decision
here is the one `lake build` makes (`Lake.Usage.decide`), and each prints DECISION.json (`Lake.Usage.DecisionRecord`)
where a program reads it.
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

/-- The options of `lake decide`, `lake usage identity` and `lake usage audit sample` (`Lake.LakeOptions.usage`). -/
public structure CliArgs where
  /-- `--compile`: a COMPILE.json. -/
  compile? : Option String := none
  /-- `--entry`, each time it is given: an ENTRY.json. -/
  entries : Array String := #[]
  /-- `--store`: a store's `usage/v1` directory. -/
  store? : Option String := none
  /-- `--out`: where DECISION.json goes. -/
  out? : Option String := none
  /-- `--n`: how many modules the audit samples. -/
  n? : Option Nat := none
  /-- `--seed`: the seed of the audit's sample. -/
  seed? : Option Nat := none
  deriving Inhabited

/-- The value `v?` of the option `opt`; an error naming the command `cmd` if it is missing. -/
def required (cmd opt : String) (v? : Option α) : IO α := do
  let some v := v? | throw <| IO.userError s!"{cmd}: missing option {opt}"
  return v

/--
`lake decide --compile COMPILE.json [--entry ENTRY.json]… [--store DIR] --out DECISION.json`: the decision for the compile
COMPILE.json describes, against the store at `DIR` (the `usage/v1` directory; by default the local store of the workspace
in the current directory, `defaultStore`), with the given entries as the candidates (each put into the store's `cas/`
first, named by its bytes) or, with none, the entries the store's index holds for the compile's identity. Writes the
DECISION.json line to `--out`, whatever the verdict.
-/
public def decideCli (args : CliArgs) (defaultStore : Option FilePath) : IO Unit := do
  let compile ← required "lake decide" "--compile" args.compile?
  let out ← required "lake decide" "--out" args.out?
  let root ← required "lake decide" "--store (no workspace here)" (args.store?.map FilePath.mk <|> defaultStore)
  let spec ← CompileSpec.load compile
  let store ← Store.ofDir root (← IO.currentDir)
  let entries? ← if args.entries.isEmpty then pure none else some <$> args.entries.mapM fun f => do
    let entry ← IO.ofExcept (Json.parse (← IO.FS.readFile f) >>= Entry.fromJson?)
    store.putBytes entry.bytes
  let (_, record) ← decide spec store entries?
  IO.FS.writeFile out (record.line ++ "\n")

/-- `lake usage identity --compile COMPILE.json`: the compile identity (`compileIdentity`) as 64 hex digits. -/
public def identityCli (args : CliArgs) : IO Unit := do
  let compile ← required "lake usage identity" "--compile" args.compile?
  IO.println (compileIdentity (← CompileSpec.load compile)).hex

/-- A question trace (`.qtrace`) for people, a line per field and per row. -/
public def Trace.dumpLines (t : Trace) : Array String := Id.run do
  let mut out := #[s!"trace of {t.module}", s!"identity {hexOfBytes t.identity}", s!"githash {t.githash}",
    s!"runtimeDigest {(t.runtimeDigest.map hexOfBytes).getD "none"}"]
  for (flag, detail) in t.flags do
    out := out.push s!"flag {flag.label}: {detail}"
  for h : i in [0:t.questions.size] do
    let (q, d) := t.questions[i]
    out := out.push s!"question {i}: {q.render} = {(q.answerLabel? d).getD d.hex}"
  for c in t.commands do
    out := out.push s!"command {c.idx} [{c.startPos}, {c.stopPos}) syntax {c.syntaxDigest.hex} start \
      {c.startState.hex} end {c.endState.hex}{if c.positionRead then " positionRead" else ""}\
      {if c.nonPersistentWrite then " nonPersistentWrite" else ""} questions {c.questions} local \
      {c.localAnswers.map fun (i, d) => s!"{i}={d.hex}"}"
  out := out.push s!"unattributed {t.unattributed}"
  return out

/-- A contribution record (`.qcontrib`) for people, a line per field and per row. -/
public def Contrib.dumpLines (c : Contrib) : Array String := Id.run do
  let lv (l : LoadLevel) : String := match l with
    | .plain => "plain" | .exported => "exported" | .private => "private" | .server => "server"
  let mut out := #[s!"contribution of {c.module}", s!"isModule {c.isModule}", s!"prelude {c.isPrelude}",
    s!"imports {c.imports.map toString}", s!"sealedRead {c.sealedRead}", s!"sealedInternals {c.sealedInternals}",
    s!"complete {c.complete}", s!"moduleDigest {c.moduleDigest.hex}"]
  for (part, d) in c.outputs do
    out := out.push s!"output {part} {hexOfBytes d}"
  for r in c.consts do
    out := out.push s!"const {lv r.level} {r.name} kinds {r.kinds} semantic {r.semantic.hex} exact {r.exact.hex} \
      value {r.value.hex} sig {r.sig.hex}"
  for (l, n, vis) in c.namespaces do
    out := out.push s!"namespace {lv l} {n} {match vis with | .private => "private" | .public => "public"}"
  for (l, ext, n, d) in c.entries do
    out := out.push s!"entries {lv l} {ext} {n} {d.hex}"
  for (l, ext, n, d) in c.scopedEntries do
    out := out.push s!"scoped {lv l} {ext} {n} {d.hex}"
  for (l, ext, d) in c.modEntries do
    out := out.push s!"modEntries {lv l} {ext} {d.hex}"
  for (ext, ws, d) in c.index do
    out := out.push s!"index {ext} {ws} {d.hex}"
  for (l, cls, d) in c.instances do
    out := out.push s!"instances {lv l} {cls} {d.hex}"
  for (n, d) in c.code do
    out := out.push s!"code {n} {d.hex}"
  for (ws, d) in c.spec do
    out := out.push s!"spec {ws} {d.hex}"
  for (l, ext, d) in c.whole do
    out := out.push s!"whole {lv l} {ext} {d.hex}"
  if let some d := c.tables then out := out.push s!"tables {d.hex}"
  if let some d := c.inits then out := out.push s!"inits {d.hex}"
  for (l, d) in c.header do
    out := out.push s!"header {lv l} {d.hex}"
  for delta in c.byCommand do
    for r in delta.rows do
      out := out.push s!"byCommand {delta.idx} {repr r.sec} {r.names} {r.words} \
        {(r.value.map (·.hex)).getD "removed"}"
  return out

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
    | none => IO.rand 0 (2 ^ 31)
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

end Lake.Usage
