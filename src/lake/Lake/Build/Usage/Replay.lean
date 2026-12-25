/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Module
public import Lake.Build.Usage.SelfCheck
public import Lake.Build.ModuleTimes
public import Lake.Config.Workspace
import Lake.Build.Common
import Lake.Build.Run
import Lake.Util.Sha256
import Lake.Util.IO
import Init.Data.Array.QSort.Basic
import Init.Data.String.Legacy
import Init.Data.String.TakeDrop
import Std.Sync.Mutex

/-!
# The replay (`lake usage replay`)

The replay asks, over a captured pair of cold builds of one project (a CI run's base and head commits, built with one
toolchain), what the decision would have kept had the head build found the base build's store, and checks every keep
against the truth of the two builds' outputs (the soundness gate's replay control, G2). It runs in three steps:

- `identities`, in a built workspace (the capture runs it after each build): each built module's compile identity and
  the fields it hashes (`identityJson`), and a digest of the records its closure modules' producers wrote.
- `decide`, in the head build's workspace with the base build's store: each built module decided as `lake build` decides
  it (`Module.replaySpec`, `decide` on the files on disk), the identity checked against the head `.qtrace`'s, the
  self-check made, and each plant (`--plant KIND`: the decision with every question of that kind dropped, D16) made where
  it can change the verdict. It writes `decisions.jsonl`, which names the toolchain it decided with.
- `score`, anywhere: the decisions joined with the capture's `truth.tsv` and the head build's module times, into
  `summary.json` and `verdicts.tsv`. A keep of a module whose source is unchanged and whose fresh outputs differ
  (known-changed) is a wrong keep; one of a module whose two head builds differ (nondeterministic) is listed, never
  counted as a pass.
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- The format of `decisions.jsonl`: its first line names it, and its last line, `end`, names it again. -/
public def replayDecisionsFormat : String := "lake-usage-replay-decisions 1"
/-- The format of the identities file (`lake usage replay identities`). -/
public def replayIdentitiesFormat : String := "lake-usage-replay-identities 1"
/-- The format of the score's `summary.json`. -/
public def replaySummaryFormat : String := "lake-usage-replay-summary 1"

/-- The truth classes the replay decides: a module with the same source in both builds and outputs in each. -/
public def replayedClasses : Array String := #["outputs-equal", "known-changed", "nondeterministic"]

/-! ## Arguments -/

/-- The arguments of `lake usage replay` (`lake help usage`). -/
public structure ReplayArgs where
  /-- `identities`, `decide` or `score`. -/
  cmd : String
  out? : Option FilePath := none
  baseStore? : Option FilePath := none
  baseIdentities? : Option FilePath := none
  /-- `decide`: the kinds planted, each in its own arm; `score`: the plants reported (by default every one decided). -/
  plants : Array QKind := #[]
  /-- `decide`: also each compiled module's commands that a command reuse could take (S5j). -/
  commands : Bool := false
  /-- `decide`: also every question that fails for each module that compiles on a question, not only the first. -/
  causes : Bool := false
  decisions? : Option FilePath := none
  truth? : Option FilePath := none
  times? : Option FilePath := none
  /-- `score`: the arm whose keeps the gate judges: `decide` (the decision) or `keep-all` (every module kept). -/
  rule : String := "decide"

/-- Whether the command loads the workspace in the current directory. -/
public def ReplayArgs.needsWorkspace (a : ReplayArgs) : Bool := a.cmd == "identities" || a.cmd == "decide"

def kindOfLabel? (s : String) : Option QKind := QKind.all.find? (·.label == s)

/-- Parses `lake usage replay`'s arguments (`lake help usage`). -/
public def ReplayArgs.parse (args : List String) : Except String ReplayArgs := do
  let cmd :: rest := args | throw "lake usage replay: missing command (identities, decide or score)"
  unless cmd == "identities" || cmd == "decide" || cmd == "score" do
    throw s!"lake usage replay: unknown command {cmd}"
  let rec go (a : ReplayArgs) : List String → Except String ReplayArgs
    | [] => pure a
    | "--commands" :: r => go {a with commands := true} r
    | "--causes" :: r => go {a with causes := true} r
    | opt :: v :: r => do
      let a ← match opt with
        | "--out" => pure {a with out? := some v}
        | "--base-store" => pure {a with baseStore? := some v}
        | "--base-identities" => pure {a with baseIdentities? := some v}
        | "--decisions" => pure {a with decisions? := some v}
        | "--truth" => pure {a with truth? := some v}
        | "--times" => pure {a with times? := some v}
        | "--rule" => do
          unless v == "decide" || v == "keep-all" do throw s!"lake usage replay: --rule {v}: decide or keep-all"
          pure {a with rule := v}
        | "--plant" =>
          if v == "all" then pure {a with plants := QKind.all}
          else match kindOfLabel? v with
            | some k => pure {a with plants := if a.plants.contains k then a.plants else a.plants.push k}
            | none => throw s!"lake usage replay: --plant {v}: no such question kind"
        | _ => throw s!"lake usage replay: unknown option {opt}"
      go a r
    | [opt] => throw s!"lake usage replay: {opt} needs a value"
  go {cmd} rest

/-! ## Shared -/

def optStr (s? : Option String) : Json := s?.elim .null (.str ·)

/-- `contribDigests` as one digest: which closure modules there are and the record each one's producer wrote. -/
def closureDigest (spec : CompileSpec) : Sha256 :=
  let obj := Json.mkObj <| spec.contribDigests.foldl (init := []) fun acc n d => (n.toString, toJson d) :: acc
  sha256Bytes (canonicalJson obj).toUTF8

/-- The workspace's modules that its build compiled or kept, those with a question trace beside an `.olean`, each once,
sorted by name. Deciding any other module would build its imports. -/
def builtModules : FetchM (Array Module) := do
  let mut mods : Array Module := #[]
  let mut seen : NameSet := {}
  for pkg in (← getWorkspace).packages do
    for lib in pkg.leanLibs do
      for m in (← (← lib.modules.fetch).await) do
        unless seen.contains m.name do
          seen := seen.insert m.name
          if (← m.qtraceFile.pathExists) && (← m.oleanFile.pathExists) then mods := mods.push m
  return mods.qsort (·.name.quickLt ·.name)

/-- The toolchain facts a file of the replay names: the githash and the compiler digest of the first spec. -/
def toolchainOf (specs : Array CompileSpec) : Json × Json :=
  match specs[0]? with
  | some s => (.str s.toolchainGithash, .str s.compilerDigest.hex)
  | none => (.null, .null)

def writeLines (out : FilePath) (lines : Array Json) : IO Unit := do
  createParentDirs out
  IO.FS.writeFile out (String.join (lines.toList.map (·.compress ++ "\n")))

/-! ## `identities` -/

/-- One line per built module (`builtModules`): its identity, the fields the identity hashes (`identityJson`) and its
closure's records (`closureDigest`); or why the build can make no COMPILE.json for it. A header names the toolchain. -/
public def replayIdentities : FetchM (Job (Array Json)) := do
  let jobs ← (← builtModules).mapM fun mod => do
    (← mod.replaySpec).mapM fun (spec?, _) => do
      let spec? := spec?.toOption
      return (spec?, match spec? with
        | some s => Json.mkObj [("module", toJson mod.name), ("identity", toJson (compileIdentity s)),
            ("fields", identityJson s), ("closure", toJson (closureDigest s))]
        | none => Json.mkObj [("module", toJson mod.name), ("identity", .null)])
  return (Job.collectArray jobs "replay identities").map fun rows =>
    let (githash, compiler) := toolchainOf (rows.filterMap (·.1))
    #[Json.mkObj [("format", .str replayIdentitiesFormat), ("toolchain_githash", githash),
      ("compilerDigest", compiler)]] ++ rows.map (·.2)

/-- What the identities file says of a module: its identity, its fields and its closure's digest. -/
structure BaseIdentity where
  identity : String
  fields : Json
  closure : String

def readIdentities (path : FilePath) : IO (Std.HashMap Name BaseIdentity) := do
  let lines := (← IO.FS.readFile path).splitOn "\n" |>.filter (!·.isEmpty)
  let some hdr := lines.head? | throw <| IO.userError s!"{path}: empty"
  unless (Json.parse hdr >>= (·.getObjValAs? String "format")).toOption == some replayIdentitiesFormat do
    throw <| IO.userError s!"{path}: not an identities file of format {replayIdentitiesFormat}"
  let mut out := {}
  for l in lines.drop 1 do
    let j ← IO.ofExcept (Json.parse l)
    let some m := (j.getObjValAs? String "module").toOption.map String.toName | continue
    let .ok id := j.getObjValAs? String "identity" | continue
    let b : BaseIdentity := {
      identity := id, fields := j.getObjValD "fields"
      closure := (j.getObjValAs? String "closure").toOption.getD "" }
    out := out.insert m b
  return out

/-- The top-level fields of two identities' objects whose values differ, sorted. -/
def fieldsDiffer (a b : Json) : Array String :=
  match a.getObj?, b.getObj? with
  | .ok oa, .ok ob =>
    let keys := (oa.foldl (fun ks k _ => ks.push k) #[]) ++ (ob.foldl (fun ks k _ => ks.push k) #[])
    let keys := (keys.qsort (· < ·)).foldl (fun acc k => if acc.back? == some k then acc else acc.push k) #[]
    keys.filter fun k => a.getObjValD k != b.getObjValD k
  | _, _ => #["<unreadable>"]

/-! ## `decide` -/

/-- What every decision of a `decide` run shares: the base build's store, the lock that runs one decision at a time
(so that each decision's `decideNs` and `answerNs` time it alone, for the cost check), the plants, the optional
analyses, and the base build's identities. -/
structure DecideCtx where
  store : Store
  lock : Std.Mutex Unit
  plants : Array QKind
  commands : Bool
  causes : Bool
  base : Std.HashMap Name BaseIdentity

/-- `t` with every question of kind `k` dropped: the decision then cannot see a change of that kind (`--plant`). -/
def dropKind (k : QKind) (t : Trace) : Trace := {t with questions := t.questions.filter (·.1.kind != k)}

/-- A decision as a line of `decisions.jsonl` holds it: its DECISION.json, and the kind of the question it failed on. -/
def decisionJson (v : Verdict) (r : DecisionRecord) : List (String × Json) :=
  let kind := match v with | .compile reason => reason.question?.map (·.kind.label) | .keep _ => none
  [("decision", r.toJson), ("kind", optStr kind)]

/-- The candidate a decision reported: the kept entry, else the newest of the identity's entries in `store`. -/
def reportedEntry? (store : Store) (identity : Sha256) (r : DecisionRecord) : IO (Option (EntryName × Entry)) := do
  let name? ← match r.entry with
    | some n => pure (some n)
    | none => pure <| match ← store.lookup identity with | .ok ns => ns[0]? | .error _ => none
  let some name := name? | return none
  match ← store.readEntry name with
  | .ok e => return some (name, e)
  | .error _ => return none

/-- A `.qtimes` record's thread CPU nanoseconds per command index. -/
def commandCpu (path : FilePath) : IO (Std.HashMap Nat Nat) := do
  let .ok text ← (IO.FS.readFile path).toBaseIO | return {}
  let mut out := {}
  for l in text.splitOn "\n" do
    let .ok j := Json.parse l | continue
    let (.ok i, .ok ns) := (j.getObjValAs? Nat "command", j.getObjValAs? Nat "cpuNs") | continue
    out := out.insert i ns
  return out

/--
The analyses of a module that compiles on a question (`--causes`, `--commands`), over its closure's answers: every
question of the base compile's trace whose answer does not hold, counted by kind; and each command of the base compile
that a command reuse could take, per C1 R4: the head compile's command at its index has the same syntax and starting
state, and each question the command asked holds, imported (the closure's answer) and local (the head command's local
answer is the base command's). The head `.qtimes` gives each command's CPU.
-/
def analyses (ctx : DecideCtx) (mod : Module) (spec : CompileSpec) (admission : Admission) (base : Trace)
    (head : Trace) : IO (List (String × Json)) := do
  let failure ← IO.mkRef none
  let closure ← match ← (Closure.ofSetup spec.setup (contribSource spec ctx.store failure) spec.imports
      spec.isModule).toBaseIO with
    | .ok c => pure c
    | .error e => return [("analyses", .str s!"no closure: {e}")]
  let answerer ← Answerer.ofClosure closure spec.toolchainGithash ctx.store.memo admission.exact?
  let mut out := []
  if ctx.causes then
    let mut kinds : Std.HashMap String Nat := {}
    for (q, d) in base.questions do
      unless (← answerer.answer q).holds d do kinds := kinds.insert q.kind.label (kinds.getD q.kind.label 0 + 1)
    out := ("causes", Json.mkObj (kinds.toList.map fun (k, n) => (k, toJson n))) :: out
  if ctx.commands then
    let cpu ← commandCpu mod.qtimesFile
    let headIds : Std.HashMap Question Nat := head.questions.zipIdx.foldl (init := {}) fun m ((q, _), i) => m.insert q i
    let mut reusable := 0
    let mut reusableNs := 0
    let mut flagged := 0
    let mut totalNs := 0
    for c in base.commands do
      totalNs := totalNs + cpu.getD c.idx 0
      let some h := head.commands.find? (·.idx == c.idx) | continue
      unless h.syntaxDigest == c.syntaxDigest && h.startState == c.startState do continue
      let localOf (cmd : CommandInfo) (i? : Option Nat) : Digest :=
        (i? >>= fun i => cmd.localAnswers.findSome? fun (j, d) => if i == j then some d else none).getD Digest.absent
      let mut holds := true
      for qi in c.questions do
        let some (q, d) := base.questions[qi]? | holds := false; break
        unless (← answerer.answer q).holds d && localOf c (some qi) == localOf h headIds[q]? do
          holds := false
          break
      if holds then
        reusable := reusable + 1
        reusableNs := reusableNs + cpu.getD c.idx 0
        if h.positionRead || h.nonPersistentWrite then flagged := flagged + 1
    out := ("commands", Json.mkObj [("total", toJson base.commands.size), ("reusable", toJson reusable),
      ("reusableFlagged", toJson flagged), ("cpuNs", toJson totalNs), ("reusableCpuNs", toJson reusableNs)]) :: out
  return out

/-- One built module decided against the base store (`DecideCtx`), as one line of `decisions.jsonl`. -/
def decideOne (ctx : DecideCtx) (mod : Module) (spec? : Except String CompileSpec)
    (admission : Except (FilePath × String) Admission) : IO Json := do
  let head? ← match ← (IO.FS.readBinFile mod.qtraceFile).toBaseIO with
    | .ok b => pure (Trace.decode? b).toOption
    | .error _ => pure none
  let traceIdentity := head?.map (hexOfBytes ·.identity)
  let fields : List (String × Json) := [("module", toJson mod.name), ("trace_identity", optStr traceIdentity)]
  match spec? with
  | .error e =>
    let reason : Reason := {rule := .binding, detail := s!"no compile identity: {e}"}
    let identity : Option Sha256 := none
    let r : DecisionRecord := {
      module := mod.name, identity, verdict := some "compile", rule := some reason.rule }
    return Json.mkObj <| fields ++ [("identity", identity.elim .null (toJson ·)),
      ("identity_ok", match identity, traceIdentity with | some i, some t => toJson (i.hex == t) | _, _ => .null)] ++
      decisionJson (.compile reason) r
  | .ok spec =>
    let identity := compileIdentity spec
    ctx.lock.atomically (m := IO) do
      let t0 ← IO.monoNanosNow
      let (v, r) ← decide admission spec ctx.store
      let decideNs := (← IO.monoNanosNow) - t0
      let reported? ← reportedEntry? ctx.store identity r
      let traceBytes ← match reported? with
        | some (_, e) => pure <| match ← (ctx.store.casPath e.trace).metadata.toBaseIO with
          | .ok m => toJson m.byteSize.toNat
          | .error _ => .null
        | none => pure .null
      let selfCheck ← match head? with
        | none => pure (Json.mkObj [("error", .str "the head .qtrace does not decode")])
        | some head => match ← SelfCheck.run admission spec ctx.store head with
          | .ok s => pure <| Json.mkObj [("checked", toJson s.checked), ("misses", toJson s.misses.size),
              ("first", optStr (s.misses[0]?.map fun (q, a, b) => s!"{q.render}: {a.text} → {b.text}"))]
          | .error reason => pure (Json.mkObj [("error", .str reason.render)])
      let questionKind := match v with | .compile r => r.question?.map (·.kind) | .keep _ => none
      let mut plants : List (String × Json) := []
      for k in ctx.plants do
        if r.rule == some .question && (questionKind == some k || r.candidates ≥ 2) then
          let (pv, pr) ← decide admission spec ctx.store (plant := dropKind k)
          plants := (k.label, Json.mkObj (decisionJson pv pr)) :: plants
      let extra ← match reported?, head?, admission with
        | some (_, e), some head, .ok adm =>
          if (ctx.causes || ctx.commands) && r.rule == some .question then
            match ← ctx.store.readBlob e.trace with
            | .ok bytes => match Trace.decode? bytes with
              | .ok base => analyses ctx mod spec adm base head
              | .error err => pure [("analyses", .str s!"base trace: {err}")]
            | .error err => pure [("analyses", .str s!"base trace: {err}")]
          else pure []
        | _, _, _ => pure []
      let base := ctx.base[mod.name]?
      return Json.mkObj <| fields ++ [("identity", toJson identity),
        ("identity_ok", traceIdentity.elim .null (toJson <| identity.hex == ·))] ++ decisionJson v r ++ [
        ("decideNs", toJson decideNs), ("trace_blob", (reported?.map (·.2.trace)).elim .null (toJson ·)),
        ("trace_bytes", traceBytes), ("self_check", selfCheck), ("plants", Json.mkObj plants),
        ("base_identity", optStr (base.map (·.identity))),
        ("identity_diff", match base with
          | some b => if b.identity == identity.hex then toJson (#[] : Array String)
            else toJson (fieldsDiffer b.fields (identityJson spec))
          | none => .null),
        ("closure_changed", match base with
          | some b => toJson (b.closure != (closureDigest spec).hex)
          | none => .null)] ++ extra

/--
`lake usage replay decide`: each built module of the workspace (`builtModules`) decided against the base store, one
line each (`decideOne`), sorted by module, between a header that names the toolchain and the arms, and an `end` line
that names the largest base trace a decision read, with its size and the time to decode it alone.
-/
def replayDecide (ctx : DecideCtx) : FetchM (Job (Array Json)) := do
  let jobs ← (← builtModules).mapM fun mod => do
    (← mod.replaySpec).mapM fun (spec?, admission) => do
      let line ← decideOne ctx mod spec? admission
      return (spec?.toOption, line)
  (Job.collectArray jobs "replay decide").mapM fun rows => do
    let (githash, compiler) := toolchainOf (rows.filterMap (·.1))
    let lines := rows.map (·.2)
    let largest? := lines.foldl (init := none) fun best l =>
      match (l.getObjValAs? Nat "trace_bytes").toOption, best with
      | some n, some (m, _) => if n > m then some (n, l) else best
      | some n, none => some (n, l)
      | none, _ => best
    let largest ← match largest? with
      | none => pure Json.null
      | some (n, l) =>
        let some h := (l.getObjValAs? Sha256 "trace_blob").toOption | pure Json.null
        let .ok bytes ← ctx.store.readBlob h | pure Json.null
        let t0 ← IO.monoNanosNow
        let decoded ← IO.lazyPure fun _ => (Trace.decode? bytes).isOk
        let decodeNs := (← IO.monoNanosNow) - t0
        pure <| Json.mkObj [("module", l.getObjValD "module"), ("bytes", toJson n), ("decodes", toJson decoded),
          ("decodeNs", toJson decodeNs), ("decideNs", l.getObjValD "decideNs")]
    let header := Json.mkObj [("format", .str replayDecisionsFormat), ("toolchain_githash", githash),
      ("compilerDigest", compiler), ("plants", toJson (ctx.plants.map (·.label))),
      ("commands", toJson ctx.commands), ("causes", toJson ctx.causes)]
    let footer := Json.mkObj [("end", .str replayDecisionsFormat), ("modules", toJson lines.size),
      ("largest_trace", largest)]
    return #[header] ++ lines ++ #[footer]

/-! ## `score` -/

/-- One module of `truth.tsv`: its class. -/
def readTruth (path : FilePath) : IO (Except String (Array (Name × String))) := do
  let lines := (← IO.FS.readFile path).splitOn "\n" |>.filter (!·.isEmpty)
  let some hdr := lines.head? | return .error s!"{path}: empty"
  let cols := hdr.splitOn "\t"
  let (some mi, some ci) := (cols.idxOf? "module", cols.idxOf? "class")
    | return .error s!"{path}: no module or class column"
  let mut rows := #[]
  for l in lines.drop 1 do
    let fs := l.splitOn "\t"
    let (some m, some c) := (fs[mi]?, fs[ci]?) | return .error s!"{path}: a short line: {l}"
    rows := rows.push (m.toName, c)
  return .ok rows

/-- What a decision line says, as the score reads it. `rule` is as people read it (`Rule.label`). -/
structure Decided where
  verdict : String
  rule : Option String
  kind : Option String
  question : Option String
  provider : Option String
  line : Json

/-- The decision of a line of `decisions.jsonl` (or of one of its plants), read by DECISION.json's one parser
(`DecisionRecord.fromJson?`), with the kind of the question it failed on. -/
def Decided.ofJson? (j : Json) : Except String Decided := do
  let r ← DecisionRecord.fromJson? (← j.getObjVal? "decision")
  let some verdict := r.verdict | throw "a selfCheck record where a decision belongs"
  return {
    verdict, rule := r.rule.map (·.label), kind := (j.getObjValAs? String "kind").toOption, question := r.question
    provider := r.provider.map toString, line := j }

/-- The longest path through the import graph of `entries`, each module weighing `w` of its name and compile time. -/
def longestPath (entries : Array ModuleTimeEntry) (w : Name → Nat → Nat) : Nat × Array Name := Id.run do
  let idx : Std.HashMap Name Nat := entries.zipIdx.foldl (init := {}) fun m (e, i) => m.insert e.name i
  -- each module's finish (its weight plus its slowest import's finish), imports first: a module's line comes after
  -- the lines it imports in no particular order, so the order is found by repeated passes until nothing changes
  let mut finish : Array (Option (Nat × Option Nat)) := entries.map fun _ => none
  let mut changed := true
  while changed do
    changed := false
    for h : i in [0:entries.size] do
      if finish[i]!.isSome then continue
      let e := entries[i]
      let mut best : Option (Nat × Nat) := none
      let mut ready := true
      for imp in e.imports do
        let some j := idx[imp]? | continue
        match finish[j]! with
        | none => ready := false
        | some (f, _) => if best.elim true (f > ·.1) then best := some (f, j)
      if ready then
        finish := finish.set! i (some (w e.name e.ms + best.elim 0 (·.1), best.map (·.2)))
        changed := true
  let mut top : Option (Nat × Nat) := none
  for h : i in [0:finish.size] do
    if let some (f, _) := finish[i] then
      if top.elim true (f > ·.1) then top := some (f, i)
  let mut path := #[]
  let mut cur := top.map (·.2)
  while true do
    let some i := cur | break
    path := path.push entries[i]!.name
    cur := finish[i]!.bind (·.2)
  return (top.elim 0 (·.1), path.reverse)

def secs (ms : Nat) : Json := toJson (Float.ofNat ms / 1000.0)

/-- The figures of one arm (its verdict per module of the population) against the truth. -/
def armFigures (pop : Array (Name × String)) (verdict : Name → Option Decided) : Json × Array Name × Nat := Id.run do
  let mut kept := 0
  let mut compiled := 0
  let mut undecided := #[]
  let mut byRule : Std.HashMap String Nat := {}
  let mut byKind : Std.HashMap String Nat := {}
  let mut wrong := #[]
  let mut nondet := #[]
  for (m, cls) in pop do
    match verdict m with
    | none => undecided := undecided.push m
    | some d =>
      if d.verdict == "keep" then
        kept := kept + 1
        if cls == "known-changed" then wrong := wrong.push m
        if cls == "nondeterministic" then nondet := nondet.push m
      else
        compiled := compiled + 1
        let rule := d.rule.getD "?"
        byRule := byRule.insert rule (byRule.getD rule 0 + 1)
        if let some k := d.kind then byKind := byKind.insert k (byKind.getD k 0 + 1)
  let obj (h : Std.HashMap String Nat) := Json.mkObj (h.toList.map fun (k, n) => (k, toJson n))
  let names (ns : Array Name) := toJson (ns.map toString)
  (Json.mkObj [("kept", toJson kept), ("compiled", toJson compiled), ("compiled_by_rule", obj byRule),
    ("compiled_by_kind", obj byKind), ("wrong_keeps", toJson wrong.size), ("wrong_keep_modules", names wrong),
    ("nondeterministic_keeps", names nondet), ("undecided", toJson undecided.size),
    ("undecided_modules", names (undecided.extract 0 100))], wrong, undecided.size)

/-- The score's result: the summary, its lines for people, and the exit code. -/
public structure ReplayScore where
  summary : Json
  report : Array String
  verdicts : Array String
  exitCode : UInt32

/-- Joins decisions (`decisions.jsonl`'s lines), the truth and the head build's module times into the summary. -/
public def scoreReplay (args : ReplayArgs) (decisionLines : Array Json) (truth : Array (Name × String))
    (times? : Option (Array ModuleTimeEntry)) : ReplayScore := Id.run do
  let unknown (why : String) : ReplayScore :=
    {summary := Json.mkObj [("format", .str replaySummaryFormat), ("status", .str s!"UNKNOWN: {why}")],
     report := #[s!"replay: UNKNOWN: {why}"], verdicts := #[], exitCode := 3}
  let some header := decisionLines[0]? | return unknown "the decisions file is empty"
  unless (header.getObjValAs? String "format").toOption == some replayDecisionsFormat do
    return unknown s!"the decisions file's first line is not a header of format {replayDecisionsFormat}"
  unless (decisionLines.back?.bind (·.getObjValAs? String "end" |>.toOption)) == some replayDecisionsFormat do
    return unknown "the decisions file has no end line: it was cut short"
  let some githash := (header.getObjValAs? String "toolchain_githash").toOption
    | return unknown "the decisions name no toolchain githash"
  let some compiler := (header.getObjValAs? String "compilerDigest").toOption
    | return unknown "the decisions name no compiler digest"
  let footer := decisionLines.back!
  let mut decided : Std.HashMap Name Decided := {}
  let mut unreadable : Array String := #[]
  for l in decisionLines.extract 1 (decisionLines.size - 1) do
    let m := (l.getObjValAs? String "module").toOption.getD "?"
    match Decided.ofJson? l with
    | .ok d => decided := decided.insert m.toName d
    | .error e => unreadable := unreadable.push s!"{m}: {e}"
  let pop := truth.filter fun (_, c) => replayedClasses.contains c
  let classCount (c : String) := (pop.filter (·.2 == c)).size
  let knownChanged := classCount "known-changed"
  if pop.isEmpty then
    return unknown "the truth holds no module with the same source and outputs in both builds"
  let classOf : Std.HashMap Name String := pop.foldl (init := {}) fun m (n, c) => m.insert n c
  -- the arms
  let (decideFig, decideWrong, _) := armFigures pop (decided[·]?)
  let keepAll : Decided := {verdict := "keep", rule := none, kind := none, question := none, provider := none, line := .null}
  let (keepAllFig, keepAllWrong, _) := armFigures pop fun _ => some keepAll
  let plantsDecided := (header.getObjValAs? (Array String) "plants").toOption.getD #[]
  let plantLabels := if args.plants.isEmpty then plantsDecided else args.plants.map (·.label)
  -- each plant's detection (G2): `yes` when, with the plant's kind dropped, a known-changed module is kept (a wrong
  -- keep the real decision does not make), named with the question the real decision first failed on; `no` when some
  -- known-changed module first fails on that kind but none is kept with it dropped; `UNKNOWN` when no known-changed
  -- module first fails on it, so this corpus cannot show the kind's protection. Neither `no` nor `UNKNOWN` is a pass.
  let questionText (d : Decided) : String :=
    let r := d.line.getObjValD "decision"
    let field (k : String) := (r.getObjValAs? String k).toOption.getD "?"
    s!"{d.question.getD "?"}: {field "old"} → {field "new"}"
  let mut plants : List (String × Json) := []
  let mut report : Array String := #[]
  let mut detection : Std.HashMap String Nat := {}
  for k in plantLabels do
    unless plantsDecided.contains k do
      let msg := s!"UNKNOWN: the decisions were not made with --plant {k}"
      plants := (k, Json.mkObj [("detected", .str "UNKNOWN"), ("status", .str msg)]) :: plants
      detection := detection.insert "UNKNOWN" (detection.getD "UNKNOWN" 0 + 1)
      report := report.push s!"replay: plant {k}\tUNKNOWN\t{msg}"
      continue
    let planted (m : Name) : Option Decided := (decided[m]?).bind fun d =>
      match d.line.getObjValD "plants" |>.getObjVal? k with
      | .ok p => (Decided.ofJson? p).toOption
      | .error _ => some d
    let (fig, wrong, _) := armFigures pop planted
    let flags := wrong.filter (!decideWrong.contains ·)
    let power := pop.filter fun (m, c) => c == "known-changed" &&
      (decided[m]?).any fun d => d.verdict == "compile" && d.kind == some k
    let (detected, status, first?) :=
      if let some m := flags[0]? then
        ("yes", "flags", (decided[m]?).map fun d => (m, questionText d))
      else if let some (m, _) := power[0]? then
        ("no", s!"no: {power.size} known-changed modules first fail on {k}, and none is kept with it dropped",
          (decided[m]?).map fun d => (m, questionText d))
      else ("UNKNOWN", s!"UNKNOWN: no detection power for {k} in this corpus", none)
    detection := detection.insert detected (detection.getD detected 0 + 1)
    plants := (k, Json.mkObj [("detected", .str detected), ("status", .str status), ("flags", toJson flags.size),
      ("flagged_modules", toJson ((flags.extract 0 100).map toString)), ("power", toJson power.size),
      ("first_module", optStr (first?.map (toString ·.1))), ("first_question", optStr (first?.map (·.2))),
      ("arm", fig)]) :: plants
    report := report.push s!"replay: plant {k}\t{detected}\t{first?.elim status fun (m, q) => s!"{m}: {q}"}"
  -- self-check, identity, closure, native libraries, costs, commands, causes, over the population's decisions
  let popDecided := pop.filterMap fun (m, _) => decided[m]?
  let mut misses := 0
  let mut checked := 0
  let mut missModules := #[]
  let mut checkErrors := 0
  let mut idMismatch := #[]
  let mut closureChanged := 0
  let mut closureSame := 0
  let mut closureUnknown := 0
  let mut nativeOnly := #[]
  let mut answerNs := 0
  let mut decideNs := 0
  let mut reusableNs : Std.HashMap Name Nat := {}
  let mut cmdTotal := 0
  let mut cmdReusable := 0
  let mut cmdFlagged := 0
  let mut onlyCause : Std.HashMap String Nat := {}
  for d in popDecided do
    let l := d.line
    let m := (l.getObjValAs? String "module").toOption.getD "" |>.toName
    let sc := l.getObjValD "self_check"
    match sc.getObjValAs? Nat "misses", sc.getObjValAs? Nat "checked" with
    | .ok k, .ok n =>
      misses := misses + k
      checked := checked + n
      if k > 0 then missModules := missModules.push m
    | _, _ => checkErrors := checkErrors + 1
    if (l.getObjValAs? Bool "identity_ok").toOption == some false then idMismatch := idMismatch.push m
    match (l.getObjValAs? Bool "closure_changed").toOption with
    | some true => closureChanged := closureChanged + 1
    | some false => closureSame := closureSame + 1
    | none => closureUnknown := closureUnknown + 1
    if d.verdict == "compile" && d.rule == some "no-entry" then
      if let .ok diff := l.getObjValAs? (Array String) "identity_diff" then
        if !diff.isEmpty && diff.all (fun f => f == "dynlibs" || f == "plugins") then nativeOnly := nativeOnly.push m
    answerNs := answerNs + (l.getObjValAs? Nat "answerNs").toOption.getD 0
    decideNs := decideNs + (l.getObjValAs? Nat "decideNs").toOption.getD 0
    let cmds := l.getObjValD "commands"
    if let .ok n := cmds.getObjValAs? Nat "reusableCpuNs" then
      reusableNs := reusableNs.insert m n
      cmdTotal := cmdTotal + (cmds.getObjValAs? Nat "total").toOption.getD 0
      cmdReusable := cmdReusable + (cmds.getObjValAs? Nat "reusable").toOption.getD 0
      cmdFlagged := cmdFlagged + (cmds.getObjValAs? Nat "reusableFlagged").toOption.getD 0
    if let .ok obj := (l.getObjValD "causes").getObj? then
      let ks := obj.foldl (fun ks k _ => ks.push k) (#[] : Array String)
      if let #[k] := ks then onlyCause := onlyCause.insert k (onlyCause.getD k 0 + 1)
  let names (ns : Array Name) := toJson (ns.map toString)
  -- the critical path, from the head build's module times
  let isKept (m : Name) := (decided[m]?).any (·.verdict == "keep") && classOf.contains m
  let nativeSet : Std.HashSet Name := nativeOnly.foldl (·.insert ·) {}
  let chain ← match times? with
    | none => pure (Json.str "UNKNOWN: no module times")
    | some entries =>
      if entries.isEmpty then pure (Json.str "UNKNOWN: the module times hold no module") else
      let msOf : Std.HashMap Name Nat := entries.foldl (init := {}) fun m e => m.insert e.name e.ms
      let before := longestPath entries fun _ ms => ms
      let after := longestPath entries fun m ms => if isKept m then 0 else ms
      let ceiling := longestPath entries fun m ms => if classOf[m]? == some "outputs-equal" then 0 else ms
      let afterCommands := longestPath entries fun m ms =>
        if isKept m then 0 else ms - min ms (reusableNs.getD m 0 / 1000000)
      let nativeKept := longestPath entries fun m ms => if isKept m || nativeSet.contains m then 0 else ms
      let onPath := after.2.foldl (fun acc m => acc + reusableNs.getD m 0) 0
      let compileMs := pop.foldl (init := 0) fun acc (m, _) => acc + msOf.getD m 0
      pure <| Json.mkObj [("before_ms", toJson before.1), ("after_ms", toJson after.1),
        ("ceiling_ms", toJson ceiling.1), ("after_commands_ms", toJson afterCommands.1),
        ("after_native_libraries_kept_ms", toJson nativeKept.1),
        ("before_s", secs before.1), ("after_s", secs after.1), ("ceiling_s", secs ceiling.1),
        ("after_path", toJson (after.2.map toString)), ("reusable_cpu_on_after_path_ms", toJson (onPath / 1000000)),
        ("population_compile_ms", toJson compileMs),
        ("decision_cpu_share", if compileMs == 0 then .str "UNKNOWN: no compile time"
          else toJson (Float.ofNat answerNs / (Float.ofNat compileMs * 1000000.0)))]
  let primaryWrong := if args.rule == "keep-all" then keepAllWrong else decideWrong
  let keepAllControl :=
    if knownChanged == 0 then Json.str "UNKNOWN: no known-changed module in this corpus"
    else Json.mkObj [("flags", toJson keepAllWrong.size), ("known_changed", toJson knownChanged),
      ("every_known_changed_flagged", toJson (keepAllWrong.size == knownChanged))]
  let wrongText :=
    if knownChanged == 0 then "UNKNOWN: no known-changed module in this corpus"
    else toString (if args.rule == "keep-all" then keepAllWrong.size else decideWrong.size)
  let summary := Json.mkObj [
    ("format", .str replaySummaryFormat), ("status", .str "ok"), ("rule", .str args.rule),
    ("toolchain_githash", .str githash), ("compilerDigest", .str compiler),
    ("decided_modules", toJson decided.size), ("unreadable_decisions", toJson unreadable.size),
    ("unreadable_examples", toJson (unreadable.extract 0 20)),
    ("population", Json.mkObj [("modules", toJson pop.size), ("outputs_equal", toJson (classCount "outputs-equal")),
      ("known_changed", toJson knownChanged), ("nondeterministic", toJson (classCount "nondeterministic"))]),
    ("decide", decideFig), ("wrong_keeps", .str wrongText),
    ("wrong_keep_modules", names primaryWrong),
    ("controls", Json.mkObj [("keep_all", keepAllControl), ("keep_all_arm", keepAllFig),
      ("plants", Json.mkObj plants),
      ("plant_detection", Json.mkObj (["yes", "no", "UNKNOWN"].map fun d => (d, toJson (detection.getD d 0))))]),
    ("self_check", Json.mkObj [("checked", toJson checked), ("misses", toJson misses),
      ("modules_with_misses", names missModules), ("not_checked", toJson checkErrors)]),
    ("identity_mismatches", names idMismatch),
    ("closure", Json.mkObj [("changed", toJson closureChanged), ("unchanged", toJson closureSame),
      ("unknown", toJson closureUnknown)]),
    ("native_libraries_only", Json.mkObj [("modules", toJson nativeOnly.size), ("names", names (nativeOnly.extract 0 100))]),
    ("decision_cost", Json.mkObj [("answer_s", secs (answerNs / 1000000)), ("decide_s", secs (decideNs / 1000000))]),
    ("chain", chain), ("largest_trace", footer.getObjValD "largest_trace"),
    ("commands", if cmdTotal == 0 then .str "UNKNOWN: no command analysis (decide --commands)" else
      Json.mkObj [("commands", toJson cmdTotal), ("reusable", toJson cmdReusable),
        ("reusable_flagged", toJson cmdFlagged)]),
    ("only_cause", Json.mkObj (onlyCause.toList.map fun (k, n) => (k, toJson n)))]
  let lines := #[
    s!"replay: toolchain {githash} (compiler {compiler}); rule {args.rule}; {decided.size} modules decided",
    s!"replay: population {pop.size}: outputs-equal {classCount "outputs-equal"}, known-changed {knownChanged}, nondeterministic {classCount "nondeterministic"}",
    s!"replay: decide: {(decideFig.getObjValAs? Nat "kept").toOption.getD 0} kept, {(decideFig.getObjValAs? Nat "compiled").toOption.getD 0} compiled; by rule {(decideFig.getObjValD "compiled_by_rule").compress}; by kind {(decideFig.getObjValD "compiled_by_kind").compress}",
    s!"replay: wrong keeps ({args.rule}): {wrongText}{if primaryWrong.isEmpty then "" else s!": {", ".intercalate (primaryWrong.map toString).toList}"}",
    s!"replay: keep-all: {keepAllControl.compress}",
    s!"replay: plants detected yes {detection.getD "yes" 0}, no {detection.getD "no" 0}, UNKNOWN {detection.getD "UNKNOWN" 0}",
    "replay: plant\tdetected\tfirst changed question (module: question: old → new)"] ++ report ++ #[
    s!"replay: self-check: {misses} misses over {checked} answers ({checkErrors} modules not checked)",
    s!"replay: identity mismatches: {idMismatch.size}; closures changed {closureChanged}, unchanged {closureSame}, unknown {closureUnknown}",
    if closureChanged == 0 && closureSame > 0 then
      s!"replay: decided no closure change: no module of the population has a changed closure, so no keep here tests the decision"
    else s!"replay: closure changes: {closureChanged}",
    s!"replay: unreadable decision lines: {unreadable.size}",
    s!"replay: native libraries only: {nativeOnly.size}",
    s!"replay: chain: {chain.compress}"]
  let verdicts := #["module\tclass\tverdict\trule\tkind\tquestion\tprovider\twrong_keep"] ++ pop.map fun (m, c) =>
    match decided[m]? with
    | none => s!"{m}\t{c}\tUNKNOWN\t\t\t\t\t"
    | some d => s!"{m}\t{c}\t{d.verdict}\t{d.rule.getD ""}\t{d.kind.getD ""}\t{d.question.getD ""}\t{d.provider.getD ""}\t{if d.verdict == "keep" && c == "known-changed" then "yes" else "no"}"
  let failed := !primaryWrong.isEmpty && args.rule == "decide" ||
    args.rule == "keep-all" && keepAllWrong.size != knownChanged
  return {summary, report := lines, verdicts, exitCode := if failed then 1 else 0}

/-! ## The command -/

/--
`lake usage replay identities|decide|score …` (`lake help usage`). `identities` and `decide` run in the built workspace
`ws?`; `score` reads files only. Exits 0, 1 when the score finds a wrong keep under `--rule decide` (or `keep-all` misses
a known-changed module), and 3 when it cannot score (`UNKNOWN`).
-/
public def replayCli (args : ReplayArgs) (ws? : Option (Workspace × BuildConfig)) : IO UInt32 := do
  let required {α} (opt : String) (v? : Option α) : IO α := do
    let some v := v? | throw <| IO.userError s!"lake usage replay {args.cmd}: missing option {opt}"
    return v
  match args.cmd with
  | "identities" =>
    let out ← required "--out" args.out?
    let some (ws, cfg) := ws? | throw <| IO.userError "lake usage replay identities: no workspace here"
    writeLines out (← ws.runBuild replayIdentities cfg)
    return 0
  | "decide" =>
    let out ← required "--out" args.out?
    let root ← required "--base-store" args.baseStore?
    let some (ws, cfg) := ws? | throw <| IO.userError "lake usage replay decide: no workspace here"
    let base ← match args.baseIdentities? with
      | some p => readIdentities p
      | none => pure {}
    let ctx : DecideCtx := {
      store := ← Store.ofDir root ws.root.dir, lock := ← Std.Mutex.new (), plants := args.plants
      commands := args.commands, causes := args.causes, base }
    writeLines out (← ws.runBuild (replayDecide ctx) cfg)
    return 0
  | _ =>
    let out ← required "--out" args.out?
    let decisionsPath ← required "--decisions" args.decisions?
    let truthPath ← required "--truth" args.truth?
    let lines := (← IO.FS.readFile decisionsPath).splitOn "\n" |>.filter (!·.isEmpty)
    let decisionLines ← lines.toArray.mapM fun l => IO.ofExcept (Json.parse l)
    let truth ← IO.ofExcept (← readTruth truthPath)
    let times ← args.times?.mapM fun p => do
      return (← IO.ofExcept (parseModuleTimes (← IO.FS.readFile p))).entries
    let s := scoreReplay args decisionLines truth times
    IO.FS.createDirAll out
    IO.FS.writeFile (out / "summary.json") (s.summary.pretty ++ "\n")
    IO.FS.writeFile (out / "verdicts.tsv") (String.join (s.verdicts.toList.map (· ++ "\n")))
    s.report.forM IO.println
    return s.exitCode

end Lake.Usage
