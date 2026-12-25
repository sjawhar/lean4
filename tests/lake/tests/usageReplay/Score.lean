import Lake.Build.Usage.Replay

/-!
`lake usage replay score` (`Lake.Usage.scoreReplay`) on synthetic decisions, truth and module times: a keep of a
known-changed module is a wrong keep and fails the score, a keep of a nondeterministic module is listed and never a
pass, `keep-all` flags every known-changed module, a plant flags a module or says it has no detection power, and a
decisions file that was cut short, names no toolchain, or meets an empty population reads `UNKNOWN`.
-/

open Lean Lake Lake.Usage

/-- One line of `decisions.jsonl` for module `m`: the decision as DECISION.json (with the question, the recorded and the
current answer `q?`), its question's kind, and its plants. -/
def dec (m : String) (verdict : String) (rule? : Option Rule := none) (kind? : Option String := none)
    (plants : List (String × Json) := []) (q? : Option (String × String × String) := none) : Json :=
  let r : DecisionRecord := {
    module := m.toName, identity := none, verdict := some verdict, rule := rule?, question := q?.map (·.1)
    old := q?.map (·.2.1), new := q?.map (·.2.2) }
  Json.mkObj [("module", .str m), ("decision", r.toJson), ("kind", kind?.elim .null .str),
    ("plants", Json.mkObj plants), ("self_check", Json.mkObj [("checked", toJson 3), ("misses", toJson 0)])]

/-- A planted arm's decision for `plants`. -/
def planted (m : String) (verdict : String) (rule? : Option Rule := none) (kind? : Option String := none) : Json :=
  let r : DecisionRecord := {module := m.toName, identity := none, verdict := some verdict, rule := rule?}
  Json.mkObj [("decision", r.toJson), ("kind", kind?.elim .null .str)]

def header (plants : Array String := #["resolve", "ns"]) (githash : Json := .str "g") : Json :=
  Json.mkObj [("format", .str replayDecisionsFormat), ("toolchain_githash", githash), ("compilerDigest", .str "c"),
    ("plants", toJson plants), ("commands", toJson false), ("causes", toJson false)]

def footer (n : Nat) : Json :=
  Json.mkObj [("end", .str replayDecisionsFormat), ("modules", toJson n), ("largest_trace", .null)]

/-- The truth of the corpus: `A` kept its outputs, `B`'s changed, `C`'s two head builds differ, `N`'s source changed. -/
def truth : Array (Name × String) :=
  #[(`A, "outputs-equal"), (`B, "known-changed"), (`C, "nondeterministic"), (`N, "source-changed")]

/-- `A` kept, `B` compiled on a `resolve` question that the `resolve` plant would have kept, `C` kept, `N` compiled. -/
def sound : Array Json :=
  #[header, dec "A" "keep",
    dec "B" "compile" (some .question) (some "resolve") [("resolve", planted "B" "keep")]
      (some ("resolve B.x", "absent", "N (def)")),
    dec "C" "keep", dec "N" "compile" (some .noEntry), footer 4]

def args (rule := "decide") (plants : Array Lean.ModuleUsage.QKind := #[]) : ReplayArgs := {cmd := "score", rule, plants}

def check (failures : IO.Ref (Array String)) (ok : Bool) (what : String) : IO Unit := do
  if ok then IO.println s!"ok: {what}" else
    IO.println s!"FAIL: {what}"
    failures.modify (·.push what)

def nat? (j : Json) (path : List String) : Option Nat := Id.run do
  let mut cur := j
  for k in path do
    let .ok v := cur.getObjVal? k | return none
    cur := v
  return cur.getNat?.toOption

def str? (j : Json) (path : List String) : Option String := Id.run do
  let mut cur := j
  for k in path do
    let .ok v := cur.getObjVal? k | return none
    cur := v
  return cur.getStr?.toOption

def names? (j : Json) (k : String) : Array String :=
  ((j.getObjVal? k).toOption.bind fun v => (fromJson? v : Except String (Array String)).toOption).getD #[]

def main : IO UInt32 := do
  let failures ← IO.mkRef #[]
  -- a sound decision: no wrong keep, C listed as a nondeterministic keep, keep-all flags B, the resolve plant flags B
  let s := scoreReplay (args) sound truth none
  check failures (s.exitCode == 0) s!"a sound decision exits 0, got {s.exitCode}"
  check failures (nat? s.summary ["decide", "kept"] == some 2 && nat? s.summary ["decide", "compiled"] == some 1)
    "kept 2 (A, C) and compiled 1 (B): N's source changed, so it is not replayed"
  check failures (str? s.summary ["wrong_keeps"] == some "0") s!"wrong keeps 0, got {str? s.summary ["wrong_keeps"]}"
  check failures (names? (s.summary.getObjValD "decide") "nondeterministic_keeps" == #["C"])
    "C's keep is listed as nondeterministic, never a pass"
  check failures (nat? s.summary ["decide", "compiled_by_kind", "resolve"] == some 1) "B compiled on a resolve question"
  check failures (nat? s.summary ["controls", "keep_all", "flags"] == some 1 &&
      (s.summary.getObjValD "controls" |>.getObjValD "keep_all" |>.getObjValD "every_known_changed_flagged") ==
        toJson true)
    "keep-all flags every known-changed module (B)"
  check failures (str? s.summary ["controls", "plants", "resolve", "detected"] == some "yes" &&
      nat? s.summary ["controls", "plants", "resolve", "flags"] == some 1 &&
      str? s.summary ["controls", "plants", "resolve", "first_module"] == some "B" &&
      str? s.summary ["controls", "plants", "resolve", "first_question"] == some "resolve B.x: absent → N (def)")
    s!"the resolve plant detects B, named by the question it first failed on, got {(s.summary.getObjValD "controls" |>.getObjValD "plants" |>.getObjValD "resolve").compress}"
  check failures (str? s.summary ["controls", "plants", "ns", "detected"] == some "UNKNOWN" &&
      str? s.summary ["controls", "plants", "ns", "status"] == some "UNKNOWN: no detection power for ns in this corpus")
    "the ns plant, which no known-changed module first fails on, has no detection power: UNKNOWN"
  check failures (nat? s.summary ["controls", "plant_detection", "yes"] == some 1 &&
      nat? s.summary ["controls", "plant_detection", "UNKNOWN"] == some 1)
    "the summary counts the plants by detection: yes 1, UNKNOWN 1"
  -- a plant whose kind a known-changed module first fails on, but that keeps it nothing: B still compiles on a const
  -- question with tables dropped
  let noDetect := #[header (plants := #["tables"]), dec "A" "keep",
    dec "B" "compile" (some .question) (some "tables") [("tables", planted "B" "compile" (some .question) (some "const"))],
    dec "C" "keep", footer 3]
  let nd := scoreReplay (args) noDetect truth none
  check failures (str? nd.summary ["controls", "plants", "tables", "detected"] == some "no" &&
      nat? nd.summary ["controls", "plant_detection", "no"] == some 1)
    "a plant whose kind a known-changed module first fails on, and that keeps nothing with it dropped, is detected no"
  -- a wrong keep: B kept while its outputs changed
  let wrong := sound.set! 2 (dec "B" "keep")
  let w := scoreReplay (args) wrong truth none
  check failures (w.exitCode == 1) s!"a wrong keep exits 1, got {w.exitCode}"
  check failures (str? w.summary ["wrong_keeps"] == some "1" && names? w.summary "wrong_keep_modules" == #["B"])
    s!"B's keep is the one wrong keep, got {str? w.summary ["wrong_keeps"]} {names? w.summary "wrong_keep_modules"}"
  check failures ((w.verdicts.find? (·.startsWith "B\t")).any (·.endsWith "\tyes"))
    "verdicts.tsv marks B's keep as wrong"
  -- keep-all as the judged rule: every known-changed module flagged, which is its control passing
  let k := scoreReplay (args "keep-all") sound truth none
  check failures (k.exitCode == 0 && names? k.summary "wrong_keep_modules" == #["B"])
    s!"--rule keep-all keeps B wrongly and so exits 0 (its control holds), got {k.exitCode}"
  -- a plant the decisions were not made with
  let p := scoreReplay (args (plants := #[.tables])) sound truth none
  check failures (str? p.summary ["controls", "plants", "tables", "status"] ==
      some "UNKNOWN: the decisions were not made with --plant tables" &&
      str? p.summary ["controls", "plants", "tables", "detected"] == some "UNKNOWN")
    "a plant that was not decided reads UNKNOWN"
  -- files the score cannot read as a whole
  let cut := scoreReplay (args) (sound.pop) truth none
  check failures (cut.exitCode == 3 && (str? cut.summary ["status"]).any (·.startsWith "UNKNOWN"))
    "decisions with no end line are UNKNOWN"
  let anon := scoreReplay (args) (sound.set! 0 (header (githash := .null))) truth none
  check failures (anon.exitCode == 3) "decisions that name no toolchain are UNKNOWN"
  let empty := scoreReplay (args) sound #[(`N, "source-changed")] none
  check failures (empty.exitCode == 3) "a population of nothing is UNKNOWN"
  let noKnown := scoreReplay (args) sound #[(`A, "outputs-equal")] none
  check failures (str? noKnown.summary ["wrong_keeps"] == some "UNKNOWN: no known-changed module in this corpus")
    "with no known-changed module, wrong keeps read UNKNOWN, not 0"
  -- a module of the population that no line decided
  let und := scoreReplay (args) (sound.eraseIdx! 3) truth none
  check failures (nat? und.summary ["decide", "undecided"] == some 1) "C with no decision line is undecided"
  -- the critical path: A (100 ms) ← B (200 ms) ← C (50 ms); keeping A and C leaves B's 200 ms
  let times : Array ModuleTimeEntry :=
    #[{name := `A, ms := 100, imports := #[]}, {name := `B, ms := 200, imports := #[`A]},
      {name := `C, ms := 50, imports := #[`B]}]
  let c := scoreReplay (args) sound truth (some times)
  let chain := c.summary.getObjValD "chain"
  check failures (nat? chain ["before_ms"] == some 350 && nat? chain ["after_ms"] == some 200 &&
      nat? chain ["ceiling_ms"] == some 250)
    s!"chain: before 350 ms, after 200 ms (A and C kept), ceiling 250 ms (A kept), got {chain.compress}"
  let fs ← failures.get
  if fs.isEmpty then
    IO.println "usageReplay score: all checks passed"
    return 0
  IO.println s!"usageReplay score: {fs.size} checks failed"
  return 1
