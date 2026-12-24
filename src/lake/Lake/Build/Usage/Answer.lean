/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage.Question
public import Lean.Util.ModuleUsage.Contrib
public import Lake.Build.Usage.Closure
public import Lake.Build.Usage.Store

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

public instance : BEq Answer := ⟨fun a b => a.digest == b.digest⟩

/-- `d` as people read it when nothing else is known of it: `absent`, or its hex. -/
public def Answer.ofDigest (d : Digest) : Answer :=
  {digest := d, text := if d == Digest.absent then "absent" else d.hex}

public def renderKind : QKind → String
  | .const => "const" | .resolve => "resolve" | .ns => "ns" | .entry => "entry" | .scope => "scope"
  | .modEntries => "modEntries" | .header => "header" | .index => "index" | .inst => "inst" | .code => "code"
  | .spec => "spec" | .whole => "whole" | .allConsts => "allConsts" | .allResolved => "allResolved"
  | .tables => "tables" | .inits => "inits" | .extra => "extra" | .closureLoads => "closureLoads"
  | .module => "module" | .modules => "modules" | .moduleIdx => "moduleIdx" | .moduleOrder => "moduleOrder"
  | .toolchainInfo => "toolchainInfo"

public def renderField? : Field → Option String
  | .none => none | .semantic => some "semantic" | .exact => some "exact" | .value => some "value"
  | .sig => some "sig"

/-- `v` as 16 lowercase hex digits. -/
def hex64 (v : UInt64) : String := Id.run do
  let mut s := ""
  for i in [0:16] do
    let d := ((v >>> (4 * (15 - i)).toUInt64) &&& 0xf).toUInt8
    s := s.push (Char.ofUInt8 (if d < 10 then '0'.toUInt8 + d else 'a'.toUInt8 - 10 + d))
  return s

/-- A question as DECISION.json's `question` and a reason print it: the kind, then each name, each word as 16 hex
digits, and the field, separated by spaces (`resolve Demo.helper`, `const Foo.bar exact`, `tables`). -/
public def renderQuestion (q : Question) : String :=
  let parts := #[renderKind q.kind] ++ q.names.map toString ++ q.words.map hex64 ++ (renderField? q.field).toArray
  " ".intercalate parts.toList

public def levelTag : LoadLevel → Nat
  | .plain => 0 | .exported => 1 | .private => 2 | .server => 3

public def renderLevel : LoadLevel → String
  | .plain => "plain" | .exported => "exported" | .private => "private" | .server => "server"

/-- Whether a module that the loader read only for its IR (no `.olean` data) holds items of this kind. -/
def irOnlyKind : QKind → Bool
  | .inits | .code => true
  | _ => false

/-- Adds the items of each closure module's record to the build's index, once per record and level. -/
def Memo.indexClosure (m : Memo) (c : Closure) : BaseIO Unit := do
  for cm in c.modules do
    let key := s!"{cm.loaded.sha256.hex}:{levelTag cm.level}"
    if (← m.indexed.get).contains key then continue
    let items := cm.loaded.contrib.items cm.level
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
  answers : IO.Ref (Std.TreeMap Question Answer compare)

public def Answerer.ofClosure (c : Closure) (githash : String) (memo : Memo) : BaseIO Answerer := do
  memo.indexClosure c
  return {closure := c, githash, memo, answers := ← IO.mkRef {}}

/-- The holders of an item under `q` in this closure, in import order. -/
def Answerer.holders (a : Answerer) (q : Question) : BaseIO (Array (Name × Digest)) := do
  let some cs := (← a.memo.index.get)[q]? | return #[]
  let held := cs.filterMap fun c => do
    let i ← a.closure.position[c.module]?
    let cm ← a.closure.modules[i]?
    guard (cm.loaded.sha256.hex == c.contrib && levelTag cm.level == levelTag c.level)
    guard (cm.hasData || irOnlyKind q.kind)
    return (i, c.module, c.digest)
  let held := if held.size ≥ 2 then held.qsort (fun x y => x.1 < y.1) else held
  return held.map fun (_, m, d) => (m, d)

def Answerer.compute (a : Answerer) (q : Question) : BaseIO Answer := do
  match q.kind with
  | .module | .modules | .moduleIdx | .moduleOrder =>
    return Answer.ofDigest ((Question.closureAnswer q a.closure.order).getD Digest.absent)
  | .toolchainInfo =>
    return {digest := toolchainInfoDigest a.githash, text := a.githash}
  | _ =>
    let held ← a.holders q
    let ans := Answer.ofDigest (Question.combine q held)
    return {ans with provider? := held[0]?.map (·.1)}

/-- The answer to `q` in this decision's closure, computed once per decision. -/
public def Answerer.answer (a : Answerer) (q : Question) : BaseIO Answer := do
  if let some ans := (← a.answers.get)[q]? then return ans
  let ans ← a.compute q
  a.answers.modify (·.insert q ans)
  return ans

/-- The first question of `t`'s table (canonical order) whose answer is not the one `t` recorded, with the recorded
and the current answer. -/
public def firstChanged (t : Trace) (answer : Question → Answer) : Option (Question × Answer × Answer) :=
  t.questions.findSome? fun (q, d) =>
    let new := answer q
    if new.digest == d then none else some (q, Answer.ofDigest d, new)

end Lake.Usage
