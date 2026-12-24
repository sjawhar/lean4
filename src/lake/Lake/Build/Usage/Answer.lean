/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage.Question
public import Lean.Util.ModuleUsage.Contrib
public import Lean.Util.ModuleUsage.Trace
public import Lake.Build.Usage.Closure
public import Lake.Build.Usage.Store
import Init.Data.Array.QSort.Basic

/-!
# Answers from contribution records

Lake answers each recorded question from the closure's `.qcontrib` records, never from an `.olean` (D8). One
definition per answer kind is shared with the compile's writer: what a module holds under a question
(`Contrib.items`) and how the holders fold into an answer (`Question.combine`, `Question.closureAnswer`), so that the
self-check compares like with like.

A module with no item under a question contributes nothing (R2); the holders fold in the closure's import order
(R3: only their relative order counts). The build keeps one index from question to holders over every record it has
read (`Memo.index`); a decision filters it by its closure (the module, the record it reads, the level it loads it at)
and memoizes its answers.
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- An answer: its digest, which alone is compared, and what people read. -/
public structure Answer where
  digest : Digest
  /-- The answer as a reason prints it. -/
  text : String
  /-- The module that gives this answer, if one does. -/
  provider? : Option Name := none

/-- `d` as people read it when nothing else is known of it: `absent`, or its hex. -/
public def Answer.ofDigest (d : Digest) : Answer :=
  {digest := d, text := if d == Digest.absent then "absent" else d.hex}

/-- Whether a current answer holds a recorded one. The unvouched marker never holds, on either side. -/
public def Answer.holds (now : Answer) (recorded : Digest) : Bool := now.digest.vouchedEq recorded

/-- An answer this Lake cannot compute: it holds no recorded answer. -/
public def Answer.unanswered (why : String) : Answer :=
  {digest := unvouchedDigest, text := s!"unanswered ({why})"}

/-- Whether a module that the loader read only for its IR (no `.olean` data) holds items of this kind. -/
def irOnlyKind : QKind → Bool
  | .inits | .code => true
  | _ => false

/-- The items a record holds at a level, as (question, item digest). -/
def itemsOf (_c : Contrib) (_lvl : LoadLevel) : Array (Question × Digest) := #[]

/-- Adds the items of each closure module's record to the build's index, once per record and level. -/
def Memo.indexClosure (m : Memo) (c : Closure) : BaseIO Unit := do
  for cm in c.modules do
    let key := s!"{cm.loaded.sha256.hex}:{cm.level.tag}"
    if (← m.indexed.get).contains key then continue
    let items := itemsOf cm.loaded.contrib cm.level
    m.index.modify fun idx => items.foldl (init := idx) fun idx (q, d) =>
      let c : Contributor := {module := cm.name, contrib := cm.loaded.sha256.hex, level := cm.level, digest := d}
      idx.insert q ((idx.getD q #[]).push c)
    m.indexed.modify (·.insert key)

/-- What answers one decision's questions over one closure. -/
public structure Answerer where
  closure : Closure
  /-- The build githash the compile would read (COMPILE.json's `toolchain_githash`), for `toolchainInfo`. -/
  githash : String
  memo : Memo
  answers : IO.Ref (Std.HashMap Question Answer)

public def Answerer.ofClosure (c : Closure) (githash : String) (memo : Memo) : BaseIO Answerer := do
  memo.indexClosure c
  return {closure := c, githash, memo, answers := ← IO.mkRef {}}

/-- The holders of an item under `q` in this closure, in import order. -/
def Answerer.holders (a : Answerer) (q : Question) : BaseIO (Array (Name × Digest)) := do
  let some cs := (← a.memo.index.get)[q]? | return #[]
  let held := cs.filterMap fun c => do
    let i ← a.closure.position[c.module]?
    let cm ← a.closure.modules[i]?
    guard (cm.loaded.sha256.hex == c.contrib && cm.level == c.level)
    guard (cm.hasData || irOnlyKind q.kind)
    return (i, c.module, c.digest)
  let held := if held.size ≥ 2 then held.qsort (fun x y => x.1 < y.1) else held
  return held.map fun (_, m, d) => (m, d)

def Answerer.compute (_a : Answerer) (q : Question) : BaseIO Answer := do
  return Answer.unanswered s!"no answer definition for {q.kind.label} yet"

/-- The answer to `q` in this decision's closure, computed once per decision. -/
public def Answerer.answer (a : Answerer) (q : Question) : BaseIO Answer := do
  if let some ans := (← a.answers.get)[q]? then return ans
  let ans ← a.compute q
  a.answers.modify (·.insert q ans)
  return ans

/-- The first question of `t`'s table (canonical order) whose answer does not hold the one `t` recorded, with the
recorded and the current answer. -/
public def firstChanged (t : Trace) (answer : Question → Answer) : Option (Question × Answer × Answer) :=
  t.questions.findSome? fun (q, d) =>
    let new := answer q
    if new.holds d then none else some (q, Answer.ofDigest d, new)

end Lake.Usage
