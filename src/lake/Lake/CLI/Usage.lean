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
import Lake.Util.Proc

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
first, named by its bytes) or, with none, the entries the store's index holds for the compile's identity. It admits the
compile's toolchain first, once (`Lean.Toolchain.admitPinned`, with `DIR/../toolchain-verified` as the fallback for a
read-only toolchain, as `lake build` uses its cache's; `Admission.ofStart`), and the decision refuses without that
admission (`toolchain-unverified`). Writes the DECISION.json line to `--out`, whatever the verdict.
-/
public def decideCli (args : CliArgs) (defaultStore : Option FilePath) : IO Unit := do
  let compile ← required "lake decide" "--compile" args.compile?
  let out ← required "lake decide" "--out" args.out?
  let root ← required "lake decide" "--store (no workspace here)" (args.store?.map FilePath.mk <|> defaultStore)
  let spec ← CompileSpec.load compile
  let store ← Store.ofDir root (← IO.currentDir)
  let mut names : Array EntryName := #[]
  for f in args.entries do
    let entry ← IO.ofExcept (Json.parse (← IO.FS.readFile f) >>= Entry.fromJson?)
    names := names.push (← store.putBytes entry.bytes)
  let entries? := if args.entries.isEmpty then none else some names
  let verified := root / ".." / "toolchain-verified"
  let start ← match ← (Lean.Toolchain.admitPinned spec.toolchainRoot verified outputProc).toBaseIO with
    | .ok r => pure r
    | .error e => pure (.error (spec.toolchainRoot, toString e))
  let admission := Admission.ofStart start
  let (_, record) ← decide admission spec store entries?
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
`lake usage audit sample --n N [--seed S] [--json]`: compiles `N` kept modules of the workspace again, each in a scratch
directory under the workspace's build directory (`Module.recompileInto`), and compares every output part with the one
the audit found before any of its builds ran (`keptParts`, `differingParts`). It writes nothing of the workspace: it
holds the build lock, and each module's setup is built under `--no-build` (`Workspace.tryNoBuild`), so a module whose
setup would need a module built again is not compared. Prints `audit: <M>: same`, `audit: <M>: differs: <parts>` or
`audit: <M>: UNKNOWN: <why>` per module and `audit: sampled <K> of <M> kept modules; <D> differ` (followed by `; <U> not
compared` when one was not), or with `json` one object `{"seed","kept","sampled","differ","unknown"}`. Exits 1 when one
differs, else 2 when one was not compared or, printing `audit: UNKNOWN: no kept module to sample`, when the workspace has
no kept module (a sample of nothing passes nothing), else 0.
-/
public def auditSampleCli (ws : Workspace) (cfg : BuildConfig) (args : CliArgs) (json : Bool) : IO UInt32 := do
  let n ← required "lake usage audit sample" "--n" args.n?
  let seed ← match args.seed? with
    | some s => pure s
    | none => pure <| (← IO.getRandomBytes 4).foldl (fun acc b => acc * 256 + b.toNat) (0 : Nat)
  let result ← ws.withBuildLock do
    let some (kept, sample) ← ws.tryNoBuild (auditSelection n seed) cfg
      | throw <| IO.userError "lake usage audit sample: could not list the workspace's modules"
    -- What the audit compares, read before any of its builds runs
    let found ← sample.mapM keptParts
    let dir ← uniqueTmpPath ((← IO.currentDir) / ws.root.buildDir / "audit")
    try
      let mut sampled : Array AuditOutcome := #[]
      for (mod, parts) in sample.zip found do
        match ← ws.tryNoBuild (mod.recompileInto (dir / mod.name.toString)) cfg with
        | some fresh => sampled := sampled.push {module := mod.name, differs := ← differingParts fresh parts}
        | none => sampled := sampled.push {module := mod.name, unknown? := some "its setup needs a build, which the \
            audit does not run (an import whose outputs are not the ones its trace records, or that is not built; the \
            log above names it)"}
      return ({seed, kept, sampled} : AuditResult)
    finally
      removeDirAllIfExists dir
  let differ := (result.sampled.filter (!·.differs.isEmpty)).size
  let unknown := (result.sampled.filter (·.unknown?.isSome)).size
  if json then
    IO.println (Json.mkObj [("seed", toJson result.seed), ("kept", toJson result.kept),
      ("sampled", toJson result.sampled.size), ("differ", toJson differ), ("unknown", toJson unknown)]).compress
  else if result.kept == 0 then
    IO.println "audit: UNKNOWN: no kept module to sample"
  else
    for o in result.sampled do
      IO.println <| match o.unknown? with
        | some why => s!"audit: {o.module}: UNKNOWN: {why}"
        | none =>
          if o.differs.isEmpty then s!"audit: {o.module}: same"
          else s!"audit: {o.module}: differs: {", ".intercalate o.differs.toList}"
    let notCompared := if unknown > 0 then s!"; {unknown} not compared" else ""
    IO.println s!"audit: sampled {result.sampled.size} of {result.kept} kept modules; {differ} differ{notCompared}"
  return if differ > 0 then 1 else if result.kept == 0 || unknown > 0 then 2 else 0

end Lake.Usage
