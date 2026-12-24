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

/-- The question whose holders are a name's declarers: their exact digests are what `closureLoads` compares. -/
def declarerQuestion (n : Name) : Question := {kind := .const, names := #[n], field := .exact}

/--
Adds the items of each closure module's record to the build's index, once per record, level and whether the module
loads with its data (a module loaded for its IR only holds its `code` and `inits` items alone), and counts each
name's declarers, so that `closureLoads` looks only at names that two records declare.
-/
def Memo.indexClosure (m : Memo) (c : Closure) : BaseIO Unit := do
  for cm in c.modules do
    let key := s!"{cm.loaded.sha256.hex}:{cm.level.tag}:{cm.hasData}"
    if (← m.indexed.get).contains key then continue
    let items := if cm.hasData then cm.loaded.contrib.items cm.level else cm.loaded.contrib.irItems
    m.index.modify fun idx => items.foldl (init := idx) fun idx (q, d) =>
      let c : Contributor := {
        module := cm.name, contrib := cm.loaded.sha256.hex, level := cm.level, hasData := cm.hasData, digest := d }
      idx.insert q ((idx.getD q #[]).push c)
    for (q, _) in items do
      if q.kind == .const && q.field == .exact then
        let n := q.names[0]!
        let count := ((← m.declarers.get).getD n 0) + 1
        m.declarers.modify (·.insert n count)
        if count ≥ 2 then m.duplicated.modify (·.insert n)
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
    guard (cm.loaded.sha256.hex == c.contrib && cm.level == c.level && cm.hasData == c.hasData)
    return (i, c.module, c.digest)
  let held := if held.size ≥ 2 then held.qsort (fun x y => x.1 < y.1) else held
  return held.map fun (_, m, d) => (m, d)

/-- The closure as `Question.closureAnswer` reads it: each module's `EffectiveImport`, in import order. -/
public def Closure.entries (c : Closure) : Array ClosureEntry :=
  c.modules.map fun m => {
    module := m.name, importAll := m.importAll, isExported := m.isExported, isMeta := m.isMeta
    irPhases := m.irPhases, hasData := m.hasData, hasIR := m.hasIR }

/-- A closure module's constant rows that its load level sees (`LoadLevel.sees`). -/
def ClosureModule.visibleConsts (cm : ClosureModule) : Array ConstRow :=
  visibleRows cm.level cm.loaded.contrib.consts (·.level) (·.name)

/-- C1 row 18 (`Answer.closureLoadsOf`): each declaration of a kernel constant by a closure module with data, with
its exact digest, declarers in import order. Only names that two indexed records declare can have two declarers. -/
def Answerer.closureLoads (a : Answerer) : BaseIO Digest := do
  let mut rows := #[]
  for n in (← a.memo.duplicated.get) do
    for (m, d) in ← a.holders (declarerQuestion n) do
      let some cm := a.closure.find? m | continue
      let kernel := cm.visibleConsts.any fun r => r.name == n && r.kinds &&& 1 != 0
      if kernel then rows := rows.push (n, m, d)
  return Lean.ModuleUsage.Answer.closureLoadsOf rows

/-- A closure module's load as people read it. -/
def loadText (level : LoadLevel) (hasData : Bool) : String :=
  if !hasData then "IR only" else match level with
    | .plain => "plain" | .exported => "exported" | .private => "private" | .server => "server"

/-- What people read for an answer `d` to `q` that module `provider?` gives. -/
def Answerer.text (a : Answerer) (q : Question) (d : Digest) (provider? : Option Name) : String := Id.run do
  if let some label := q.answerLabel? d then return label
  match q.kind, provider? with
  | .resolve, some m =>
    let some cm := a.closure.find? m | return m.toString
    let row? := cm.visibleConsts.find? (·.name == q.names[0]!)
    return row?.elim m.toString fun r => s!"{m} ({kindsLabel r.kinds})"
  | .module, _ => return (a.closure.find? q.names[0]!).elim d.hex fun cm => loadText cm.level cm.hasData
  | .moduleIdx, _ => return (a.closure.position[q.names[0]!]?).elim d.hex toString
  | .toolchainInfo, _ => return a.githash
  | _, some m => return s!"{d.hex} ({m})"
  | _, none => return d.hex

def Answerer.compute (a : Answerer) (q : Question) : BaseIO Answer := do
  let (digest, provider?) ← match q.kind with
    | .closureLoads => pure (← a.closureLoads, none)
    | .toolchainInfo => pure (Lean.ModuleUsage.Answer.toolchainInfo a.githash, none)
    | kind =>
      if kind.fromItems then
        let held ← a.holders q
        pure (Question.combine q held, held[0]?.map (·.1))
      else
        pure ((Question.closureAnswer q a.closure.entries).getD Digest.absent, none)
  return {digest, provider?, text := a.text q digest provider?}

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
