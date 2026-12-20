/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Meta.Basic
import Lean.Compiler.InitAttr
import Lean.Compiler.ImplementedByAttr
import Lean.Compiler.ExportAttr
import Lean.Util.CollectAxioms
import Lean.Util.UsedByChecks
import Lean.Util.ForEachExpr

/-!
A measurement prototype of design B′1 of the seal hardening (LINUX-2693): it decides nothing and writes nothing but
one report on standard output per compile that writes a usage record. It asks whether any declaration the compile can
run may reinterpret memory, as /work/split/seal-hardening.md §4 states the rule:

- the runnable roots are the module's own code-bearing declarations, the declarations of discarded environments
  (`#eval`'s `_eval`), every imported workspace `[init]` declaration and every recorded used name that bears code;
- from them it walks the workspace declarations their code reaches (kernel values, the `implemented_by` target, the
  init function), never a theorem, and stops at toolchain declarations;
- a reached workspace declaration is a source when its code references a pun primitive, it has `@[export]`, its
  `implemented_by` target has another type, or a cast or unchecked access in its code takes a proof that depends on
  `sorryAx` or a non-standard axiom whose type is a proposition.

`exempt` sources are those of the prototype's stand-in exemption set (Iris's `deserialize`, `Qq.Commands`,
`MachCSL.BlockTac`); the second verdict ignores them.
-/

public section

namespace Lean.Elab.SealProto

open Meta

def toolchainRoots : List Name := [`Init, `Std, `Lean, `Lake, `LeanIR]

def punPrimitives : NameSet := NameSet.ofList [``unsafeCast, ``lcProof, ``Lean.Environment.evalConst, ``Lean.evalConst,
  ``Lean.Meta.evalExpr, ``Lean.Meta.evalExprCore, ``Lean.Elab.Term.evalTerm, ``Lean.CompactedRegion.read,
  ``Lean.Dynlib.Symbol.runAsInit, ``Lean.Kernel.Environment.addDeclWithoutChecking, ``Lean.withImportModules]

def castFamily : NameSet := NameSet.ofList [``cast, ``Eq.mp, ``Eq.mpr, ``Eq.rec, ``Eq.ndrec, ``Eq.recOn,
  ``Eq.casesOn, ``HEq.rec, ``HEq.ndrec, ``HEq.recOn, ``HEq.casesOn]

def uncheckedAccess : NameSet := NameSet.ofList [``Array.getInternal, ``Array.set, ``Array.swap, ``Array.uget,
  ``Array.uset, ``ByteArray.get, ``ByteArray.set, ``ByteArray.uget, ``ByteArray.uset, ``FloatArray.get,
  ``FloatArray.set, ``FloatArray.uget, ``FloatArray.uset]

def standardAxioms : NameSet := NameSet.ofList [``propext, ``Quot.sound, ``Classical.choice]

def exemptNames : NameSet := NameSet.ofList [`Iris.ProofMode.SynthTacticEntrySerialized.deserialize]

def exemptModules : NameSet := NameSet.ofList [`Qq.Commands, `MachCSL.BlockTac]

/-- The module that declares `n`, the main module for a name of the current module. -/
def modOf (env : Environment) (n : Name) : Name :=
  match env.getModuleIdxFor? n with
  | some i => env.header.moduleNames[i.toNat]!
  | none => env.mainModule

def isToolchain (env : Environment) (n : Name) : Bool :=
  toolchainRoots.contains (modOf env n).getRoot

def bearsCode : ConstantInfo → Bool
  | .defnInfo _ | .opaqueInfo _ => true
  | _ => false

def isExempt (env : Environment) (n : Name) : Bool :=
  exemptNames.contains n || exemptModules.contains (modOf env n)

structure St where
  axioms : NameMap Bool := {}
  propAxiom : NameMap Bool := {}

/-- Whether the axioms that constant `c` depends on include `sorryAx`, or a non-standard axiom whose type is a
proposition. -/
def badAxioms (c : Name) : StateT St MetaM Bool := do
  if let some b := (← get).axioms.find? c then return b
  let axs ← try collectAxioms c catch _ => pure #[]
  let mut bad := false
  for a in axs do
    if a == ``sorryAx then bad := true; break
    if standardAxioms.contains a then continue
    let p ← match (← get).propAxiom.find? a with
      | some p => pure p
      | none => do
        let p ← match (← getEnv).find? a with
          | some ci => try isProp ci.type catch _ => pure true
          | none => pure true
        modify fun s => { s with propAxiom := s.propAxiom.insert a p }
        pure p
    if p then bad := true; break
  modify fun s => { s with axioms := s.axioms.insert c bad }
  return bad

/-- The applications in `value` of a cast-family constant or an unchecked-access primitive, with their arguments. -/
def castApps (value : Expr) : MetaM (Array (Name × Array Expr)) := do
  let ref ← IO.mkRef #[]
  value.forEach fun e => do
    if e.isApp then
      if let .const fn _ := e.getAppFn then
        if castFamily.contains fn || uncheckedAccess.contains fn then
          ref.modify (·.push (fn, e.getAppArgs))
  ref.get

/-- The reasons in `value`'s code itself: a cast or unchecked access whose arguments depend on a bad axiom. -/
def proofReasons (value : Expr) : StateT St MetaM (Array String) := do
  let mut out := #[]
  for (fn, args) in ← castApps value do
    let mut hit := false
    for a in args do
      for c in a.getUsedConstants do
        if c == ``sorryAx || (← badAxioms c) then hit := true; break
      if hit then break
    if hit then out := out.push s!"proof into {fn} depends on sorry or a non-standard Prop axiom"
  return out

/-- The direct reasons of workspace declaration `n` with constant info `ci`, and the code references to walk. -/
def directOf (env : Environment) (n : Name) (value? : Option Expr) (type : Expr) :
    StateT St MetaM (Array String × Array Name) := do
  let mut reasons := #[]
  let mut refs := #[]
  if let some v := value? then
    for c in v.getUsedConstants do
      if punPrimitives.contains c then reasons := reasons.push s!"uses {c}"
      else refs := refs.push c
    reasons := reasons ++ (← proofReasons v)
  if let some s := getExportNameFor? env n then reasons := reasons.push s!"export {s}"
  if let some t := Compiler.getImplementedBy? env n then
    refs := refs.push t
    if let some tci := env.find? t then
      let ok := tci.levelParams.length == (env.find? n |>.map (·.levelParams.length) |>.getD 0) &&
        tci.type.instantiateLevelParams tci.levelParams
          ((env.find? n |>.map (·.levelParams) |>.getD []).map Level.param) == type
      unless ok do reasons := reasons.push s!"implemented_by {t} has another type"
  if let some f := getInitFnNameFor? env n then refs := refs.push f
  return (reasons, refs)

structure Hit where
  src : Name
  why : String
  exempt : Bool

/-- The report line of the current compile. -/
def analyze (env : Environment) (roots : Array Name) (extra : Array (Name × Expr × Expr)) :
    StateT St MetaM String := do
  let mut parent : NameMap Name := {}
  let mut visited : NameSet := {}
  let mut queue : Array Name := #[]
  let mut hits : Array Hit := #[]
  let enqueue (parent : NameMap Name) (visited : NameSet) (queue : Array Name) (p? : Option Name) (r : Name) :
      NameMap Name × NameSet × Array Name :=
    if visited.contains r then (parent, visited, queue)
    else match env.find? r with
      | some ci =>
        if bearsCode ci && !isToolchain env r then
          (match p? with | some p => parent.insert r p | none => parent, visited.insert r, queue.push r)
        else (parent, visited, queue)
      | none => (parent, visited, queue)
  for r in roots do
    (parent, visited, queue) := enqueue parent visited queue none r
  -- discarded environments' declarations: not in `env`, walked from their recorded value
  for (n, type, v) in extra do
    let (rs, refs) ← directOf env n (some v) type
    for w in rs do hits := hits.push { src := n, why := w, exempt := false }
    visited := visited.insert n
    for r in refs do
      (parent, visited, queue) := enqueue parent visited queue (some n) r
  let mut i := 0
  while h : i < queue.size do
    let w := queue[i]
    i := i + 1
    let some ci := env.find? w | continue
    let (rs, refs) ← directOf env w ci.value? ci.type
    for why in rs do hits := hits.push { src := w, why, exempt := isExempt env w }
    for r in refs do
      (parent, visited, queue) := enqueue parent visited queue (some w) r
  let chain (w : Name) : String := Id.run do
    let mut out := [w]
    let mut cur := w
    let mut n := 0
    while n < 64 do
      match parent.find? cur with
      | some p => out := p :: out; cur := p; n := n + 1
      | none => break
    return " > ".intercalate (out.map toString)
  let flagged := !hits.isEmpty
  let flaggedX := hits.any (!·.exempt)
  let mut srcs : NameMap (Array String) := {}
  for h in hits do
    srcs := srcs.insert h.src ((srcs.findD h.src #[]).push (h.why ++ if h.exempt then " [exempt]" else ""))
  let mut out := s!"SEAL-B1 module={env.mainModule} roots={roots.size + extra.size} reached={queue.size} \
    flagged={if flagged then 1 else 0} exemptFlagged={if flaggedX then 1 else 0}"
  for (s, ws) in srcs do
    out := out ++ s!"\nSEAL-B1-SRC module={env.mainModule} src={s} srcModule={modOf env s} why={"; ".intercalate ws.toList}"
    out := out ++ s!"\nSEAL-B1-CHAIN module={env.mainModule} {chain s}"
  return out

/-- Prints the prototype's report for the compile that elaborated `env`. -/
def report (env : Environment) : IO Unit := do
  let used ← usedNames
  let decls ← recordedDeclConsts
  let mut roots : Array Name := #[]
  roots := env.checked.get.constants.foldStage2 (fun acc n ci => if bearsCode ci then acc.push n else acc) roots
  let mut extra : Array (Name × Expr × Expr) := #[]
  for (n, d) in decls do
    if env.contains n then continue
    if let some v := d.value? then extra := extra.push (n, d.type, v)
  for i in [0:env.header.moduleNames.size] do
    let m := env.header.moduleNames[i]!
    if toolchainRoots.contains m.getRoot then continue
    for (n, _) in regularInitAttr.ext.getModuleEntries env i ++ regularInitAttr.ext.getModuleIREntries env i do
      roots := roots.push n
  for n in used do
    if let some ci := env.find? n then
      if bearsCode ci && !isToolchain env n then roots := roots.push n
  let act : MetaM String := (analyze env roots extra).run' {}
  let out ← act.run' {} |>.toIO' { fileName := "<seal-b1>", fileMap := default, maxHeartbeats := 0 } { env }
  IO.println out

end Lean.Elab.SealProto
