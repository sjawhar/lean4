/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Usage.Decide
import Lake.Build.Usage.Delta

/-!
# The self-check (D8)

Every answer has two evaluations: the compile records the answer it saw, from its environment; Lake computes it from
the closure's contribution records. After each compile Lake compares the two over the fresh trace. A difference is a
fault in one of the two definitions or in a record, so the compile's entry is not written (it can never be kept) and
the difference is counted, as a `selfCheck` record (DECISION.json's `record`, no verdict) with rule `selfCheckMiss`.
A compile whose trace names a module its loader found through the search path (`Trace.searchLoads`) fails the
self-check the same way: Lake answers from the records `importArts` names, which that compile did not load.

Before comparing, the self-check runs the decision's closure check (C5 steps 3 and 4) over the closure the compile was
handed, before anything is published. A fault there writes no entry either, and is a `selfCheck` record with that
closure rule and the module it names (`SelfCheck.closureRecord?`). The decision looks its entries up before it reads
the closure, so on a first build, with no entry, this is the only closure check.

It checks only the answers the trace recorded, each computed on both sides by the one definition they share. A question
the compile never recorded, or one whose definition does not describe what the compile read, agrees on both sides; the
comparison of a keep's outputs with a fresh compile's (the fault suite's clean build, the sampled recompile, the clean
rebuild of merged commits) is what catches those.
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- The self-check of one compile: how many answers it compared, each question whose recorded answer differs from
the computed one, with both, and the modules its loader found through the search path. -/
public structure SelfCheck where
  module : Name
  checked : Nat
  misses : Array (Question × Answer × Answer)
  searchLoads : Array Name := #[]
  /-- The closure record the entry takes for the delta (`ClosureRecord`): only when the check passed, no answer the
  trace recorded is the unvouched marker (which the check accepts on both sides but reuse never holds) and no question
  names an ambiguous declarer (`ambiguousIn`), so that a later decision may take an unchanged question as holding. -/
  closure? : Option ClosureRecord := none

public def SelfCheck.ok (s : SelfCheck) : Bool := s.misses.isEmpty && s.searchLoads.isEmpty

/-- Compares each answer `trace` recorded with the answer the closure's records give (`answerer`), digest for digest:
the check is whether the two evaluations agree, not whether the answer holds. Both giving the unvouched marker agree
(the decision never keeps on that question, since `Answer.holds` refuses the marker); the marker on one side only is
a miss. -/
public def SelfCheck.compare (trace : Trace) (answerer : Answerer) : BaseIO SelfCheck := do
  let mut misses := #[]
  for (q, d) in trace.questions do
    let now ← answerer.answer q
    unless now.digest == d do misses := misses.push (q, Answer.ofDigest d, now)
  return {module := trace.module, checked := trace.questions.size, misses, searchLoads := trace.searchLoads}

/--
The self-check of a fresh compile of `spec` that wrote `trace`, over the closure `decide` would read for it, its parts'
digests from `files`, against the toolchain's admission as a decision is (`admission`). A toolchain that is not
admitted, or a closure whose records do not bind, is a reason not to write the entry either (`.error`).
-/
public def SelfCheck.run (admission : Except (FilePath × String) Admission) (spec : CompileSpec) (store : Store)
    (trace : Trace) (files : DecideFiles := .disk) : IO (Except Reason SelfCheck) := do
  let adm ← match admission with
    | .ok adm => pure adm
    | .error (file, why) =>
      return .error {rule := .toolchainUnverified, path? := some file.toString, detail := s!"{file}: {why}"}
  unless adm.root == spec.toolchainRoot do
    let detail := s!"the compile's toolchain {spec.toolchainRoot} is not the admitted toolchain {adm.root}"
    return .error {rule := .toolchainUnverified, path? := some spec.toolchainRoot.toString, detail}
  let failure ← IO.mkRef none
  let closure ← match ← (Closure.ofSetup spec.setup (contribSource spec store failure) spec.imports
      spec.isModule).toBaseIO with
    | .ok c => pure c
    | .error e => return .error ((← failure.get).getD {rule := .binding, detail := toString e})
  if let .error r ← (checkClosure spec store adm closure files (← mayBeStrict spec)).run then return .error r
  let answerer ← Answerer.ofClosure closure spec.toolchainGithash store.memo adm.exact?
  let check ← SelfCheck.compare trace answerer
  let certified := check.ok && trace.questions.all (fun (_, d) => d != unvouchedDigest) &&
    (← trace.questions.allM fun (q, _) => return (← answerer.answer q).ambiguous?.isNone)
  let closure? ← if certified then closureRecord? store closure spec.toolchainGithash answerer.outside? else pure none
  return .ok {check with closure?}

/-- The record of a self-check that found a difference, a diagnostic and no decision (`record: selfCheck`, no verdict):
rule `selfCheckMiss`, its first question with the recorded (`old`) and the computed (`new`) answer, or, for a compile
that loaded through the search path, the question `searchLoads` with the first such module as `new`; `none` if it found
neither. -/
public def SelfCheck.record? (s : SelfCheck) (spec : CompileSpec) : Option DecisionRecord :=
  let base : DecisionRecord := {
    record := .selfCheck, module := s.module, identity := some (compileIdentity spec), verdict := none
    rule := some .selfCheckMiss, questions := s.checked }
  match s.misses[0]?, s.searchLoads[0]? with
  | some (q, recorded, computed), _ => some {base with
      question := some q.render, old := some recorded.text, new := some computed.text, provider := computed.provider?}
  | none, some m => some {base with question := some "searchLoads", old := some "none", new := some m.toString}
  | none, none => none

/-- The record of a self-check whose own closure check (C5 steps 3 and 4) refused the compile's closure (`r`, a closure
rule): a `selfCheck` record with that rule and the closure module it names as `provider`, no question and no verdict;
`none` for a reason that is no closure rule (an unadmitted toolchain, which the decision already reported). With the
lookup first, a first build's closure fault shows only here. -/
public def SelfCheck.closureRecord? (spec : CompileSpec) (r : Reason) : Option DecisionRecord :=
  if r.rule.isClosure then
    some {
      record := .selfCheck
      module := spec.module
      identity := some (compileIdentity spec)
      verdict := none
      rule := some r.rule
      provider := r.provider? }
  else none

end Lake.Usage
