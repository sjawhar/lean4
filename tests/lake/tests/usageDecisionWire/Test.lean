import Lean
import Lake.Build.Usage.SelfCheck

/-!
DECISION.json's one wire form (task 1.18, C5). Each record a producer writes goes through the one parser,
`DecisionRecord.fromJson?`, and back:

- every rule (`Rule.all`: each constructor of `Rule`, `uncacheable` once with each trace flag of C1) as the decision's
  producer (`recordOf`) writes it, and a keep: the parser gives the same rule and record kind, and the line prints back
  byte for byte. `rule` never holds a flag; `uncacheable`'s is in `flag`;
- the self-check's record (`SelfCheck.record?`): a `selfCheck` record with no verdict and rule `selfCheckMiss`, a
  diagnostic that never meets the production bar (`DecisionRecord.meetsProductionBar`), while each decision does.

The parser refuses `uncacheable:<flag>` in `rule`, `uncacheable` without a flag, a flag beside another rule, a rule
outside C5's set, `selfCheckMiss` in a decision, a `selfCheck` record with a verdict or another rule, a keep with a
rule, a compile without one, and an unknown record kind. `Rule.all` covers every constructor of `Rule` (the count
comes from the environment, so a new rule fails here until the parser knows it).
-/

open Lean Lake Lake.Usage Lean.ModuleUsage

/-- The number of constructors of `Rule`, read from the environment when this file is elaborated. -/
elab "ruleCtorCount%" : term => do
  let .inductInfo i ← getConstInfo ``Lake.Usage.Rule | throwError "Rule is not an inductive type"
  return mkNatLit i.numCtors

def ruleCtorCount : Nat := ruleCtorCount%

def check (failures : IO.Ref (Array String)) (ok : Bool) (what : String) : IO Unit := do
  if ok then IO.println s!"ok: {what}" else
    IO.println s!"FAIL: {what}"
    failures.modify (·.push what)

def parse (line : String) : Except String DecisionRecord := Json.parse line >>= DecisionRecord.fromJson?

/-- `line` with `old` replaced by `new`, which must occur in it. -/
def edit (line old new : String) : String :=
  if (line.splitOn old).length < 2 then panic! s!"no {old} in {line}" else line.replace old new

def refused (failures : IO.Ref (Array String)) (what line : String) : IO Unit :=
  match parse line with
  | .ok _ => check failures false s!"{what} is refused"
  | .error e => check failures true s!"{what} is refused ({e})"

/-- The line of `d` through the parser and back: the parsed record's rule and kind are `d`'s, and its line is the same
bytes. -/
def roundTrip (failures : IO.Ref (Array String)) (what : String) (d : DecisionRecord) : IO Unit := do
  let line := d.line
  match parse line with
  | .error e => check failures false s!"{what}: the producer's line parses ({e}): {line}"
  | .ok d' =>
    check failures (d'.rule == d.rule && d'.record == d.record && d'.verdict == d.verdict)
      s!"{what}: the parser gives the producer's rule, kind and verdict"
    check failures (d'.line == line) s!"{what}: prints back byte for byte{if d'.line == line then "" else s!": {d'.line}"}"

def main : IO UInt32 := do
  let failures ← IO.mkRef #[]
  let .ok spec := Json.parse ((← IO.FS.lines "../usageContracts/compile.json")[0]!) >>= CompileSpec.fromJson?
    | check failures false "COMPILE.json parses"; return 1
  let identity := compileIdentity spec
  let entry := sha256Bytes "entry".toUTF8
  -- every constructor is in `Rule.all`, and each rule there once
  let idxs := Rule.all.map (·.ctorIdx)
  check failures ((List.range ruleCtorCount).all idxs.contains)
    s!"Rule.all has each of Rule's {ruleCtorCount} constructors"
  check failures (Rule.all.size == (Rule.all.map (·.label)).toList.eraseDups.length) "each rule is in Rule.all once"
  check failures ((Rule.all.filterMap (·.flag?)).size ≥ 8) "uncacheable is in Rule.all with each trace flag"
  -- a keep, and a compile with each rule a decision gives, as the decision's producer writes them
  let keep := recordOf spec (some identity) (.keep entry) 2 17 1234 3
  roundTrip failures "a keep" keep
  check failures keep.meetsProductionBar "a keep meets the production bar"
  for r in Rule.all.filter (·.isDecision) do
    let d := recordOf spec (some identity) (.compile {rule := r, detail := "why"}) 2 17 1234 3
    roundTrip failures s!"a compile with rule {r.label}" d
    check failures d.meetsProductionBar s!"a compile with rule {r.label} meets the production bar"
    let j := Json.parse d.line |>.toOption
    let ruleField := j.bind (·.getObjValAs? String "rule" |>.toOption)
    let flagField := j.bind (·.getObjValAs? String "flag" |>.toOption)
    check failures (ruleField == some r.toString && flagField == r.flag?.map (·.label))
      s!"{r.label}: `rule` is {r.toString} and `flag` {(r.flag?.map (·.label)).getD "null"}"
  -- the self-check's record
  let q : Question := {kind := .resolve, names := #[`Demo.helper]}
  let miss : SelfCheck := {
    module := `Demo.C, checked := 17
    misses := #[(q, Answer.ofDigest Digest.absent, {digest := ⟨1, 2⟩, textThunk := Thunk.pure "N (def)", provider? := some `N})] }
  match miss.record? spec with
  | none => check failures false "a self-check miss gives a record"
  | some s =>
    roundTrip failures "the self-check's record" s
    match parse s.line with
    | .error _ => pure ()
    | .ok s' =>
      check failures (s'.record == .selfCheck && s'.verdict.isNone && s'.rule == some .selfCheckMiss)
        "the self-check's record parses as a selfCheck record with no verdict and rule selfCheckMiss"
      check failures (!s'.meetsProductionBar) "a selfCheckMiss record fails the production bar"
  -- the self-check's closure check: a selfCheck record with each closure rule, an ordinary refusal; none with another
  for r in Rule.all do
    let reason : Reason := {rule := r, provider? := some `Demo.K, detail := "why"}
    match SelfCheck.closureRecord? spec reason, r.isClosure with
    | some s, true =>
      roundTrip failures s!"the self-check's closure record with rule {r.label}" s
      match parse s.line with
      | .error _ => pure ()
      | .ok s' =>
        check failures (s'.record == .selfCheck && s'.verdict.isNone && s'.rule == some r &&
          s'.provider == some `Demo.K && s'.question.isNone)
          s!"the closure record with rule {r.label} parses as a selfCheck record naming Demo.K, with no verdict"
        check failures s'.meetsProductionBar s!"a closure selfCheck record with rule {r.label} meets the production bar"
    | none, false => pure ()
    | _, _ => check failures false s!"SelfCheck.closureRecord? gives a record exactly for a closure rule ({r.label})"
  -- what the parser refuses
  let sealedLine := (recordOf spec (some identity) (.compile {rule := .uncacheable .sealed}) 0 0 0 0).line
  refused failures "a rule `uncacheable:sealed` (the flag in `rule`)"
    (edit sealedLine "\"rule\":\"uncacheable\"" "\"rule\":\"uncacheable:sealed\"")
  refused failures "`uncacheable` without a flag" (edit sealedLine "\"flag\":\"sealed\"" "\"flag\":null")
  refused failures "`uncacheable` with a flag C1 does not have" (edit sealedLine "\"flag\":\"sealed\"" "\"flag\":\"other\"")
  let questionLine := (recordOf spec (some identity) (.compile {rule := .question}) 0 0 0 0).line
  refused failures "a flag beside the rule question" (edit questionLine "\"flag\":null" "\"flag\":\"sealed\"")
  refused failures "a rule outside C5's set" (edit questionLine "\"rule\":\"question\"" "\"rule\":\"held\"")
  refused failures "selfCheckMiss in a decision" (edit questionLine "\"rule\":\"question\"" "\"rule\":\"selfCheckMiss\"")
  refused failures "a compile without a rule" (edit questionLine "\"rule\":\"question\"" "\"rule\":null")
  refused failures "a keep with a rule" (edit questionLine "\"verdict\":\"compile\"" "\"verdict\":\"keep\"")
  refused failures "an unknown record kind" (edit questionLine "\"record\":\"decision\"" "\"record\":\"note\"")
  refused failures "a decision without a verdict" (edit questionLine "\"verdict\":\"compile\"" "\"verdict\":null")
  if let some s := miss.record? spec then
    refused failures "a selfCheck record with a verdict" (edit s.line "\"verdict\":null" "\"verdict\":\"compile\"")
    refused failures "a selfCheck record with another rule"
      (edit s.line "\"rule\":\"selfCheckMiss\"" "\"rule\":\"question\"")
    refused failures "a selfCheck record with rule no-entry"
      (edit s.line "\"rule\":\"selfCheckMiss\"" "\"rule\":\"no-entry\"")
    refused failures "a selfCheck record with rule toolchain-unverified"
      (edit s.line "\"rule\":\"selfCheckMiss\"" "\"rule\":\"toolchain-unverified\"")
  let fs ← failures.get
  if fs.isEmpty then
    IO.println "usageDecisionWire: all checks passed"
    return 0
  IO.println s!"usageDecisionWire: {fs.size} checks failed"
  return 1
