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
import Lean.Util.Path
import all Lean.Environment
import all Lean.Util.ModuleUsage
import Std.Data.HashSet

/-!
A measurement prototype of design B′1 of the seal hardening (LINUX-2693): it decides nothing and writes nothing but
one report on standard output per compile that writes a usage record. It asks whether any declaration the compile can
run may reinterpret memory, as /work/split/seal-hardening.md §4 states the rule:

- the runnable roots are the declarations of discarded environments (`#eval`'s `_eval`), every imported workspace
  `[init]` declaration and every recorded used name that bears code; a declaration the module only defines is not run;
- from them it walks the workspace declarations their code reaches (kernel values, the `implemented_by` target, the
  init function), never a theorem, and stops at toolchain declarations;
- a reached workspace declaration is a source when its code references a pun primitive, it has `@[export]`, its
  `implemented_by` target has another type, or a cast or unchecked access in its code takes a proof that depends on
  `sorryAx` or a non-standard axiom whose type is a proposition.

`exempt` sources are those of the prototype's stand-in exemption set (Iris's `deserialize`, `Qq.Commands`,
`MachCSL.BlockTac`); the second verdict ignores them.

The stored-value route (the architect's rule 4 (c)): a value read from an imported extension's entries was built by
code that ran in that module's compile, which this compile's walk never reaches. So each compile writes its own
verdict next to its `.olean` (`<olean>.sealb1`: `1` when a non-exempt source other than `addDeclWithoutChecking` was
reached, or when a module whose entries it read carries `1`), and reads the markers of the workspace modules whose
entries it read: by declaration, by module, and through whole-state, scoped and instance reads (each module whose
recorded entry digests (`ImportReadDigests`) name that extension, scope or class). A missing marker is `unknown`.
`addDeclWithoutChecking` is left out of the marker because the runtime form of rule 5 decides it by destination.
-/

public section

namespace Lean.Elab.SealProto

open Meta

def toolchainRoots : List Name := [`Init, `Std, `Lean, `Lake, `LeanIR]

/-- Pun primitives whose every use is a source. -/
def punPrimitives : NameSet := NameSet.ofList [`unsafeCast, `lcProof, `Lean.Environment.evalConst, `Lean.evalConst,
  `Lean.Meta.evalExprCore, `Lean.Elab.Term.evalTerm, `Lean.CompactedRegion.read,
  `Lean.Dynlib.Symbol.runAsInit, `Lean.Kernel.Environment.addDeclWithoutChecking, `Lean.withImportModules]

/-- Evaluation primitives that take the result type `α` and, separately, a runtime type witness: a use is a source
unless the witness at the call site is a literal that denotes `α` itself. Each entry: the index of `α` among the
application's arguments, the index of the witness, and whether the witness is a type name (`true`) or a type
expression (`false`). -/
def checkedEvals : List (Name × Nat × Nat × Bool) :=
  [(`Lean.evalConstCheck, 5, 6, true), (`Lean.Environment.evalConstCheck, 0, 3, true),
   (`Lean.Meta.evalExpr', 0, 1, true), (`Lean.Meta.evalExpr, 0, 1, false)]

/-- `Name.mkStr1` to `Name.mkStr8`, which an elaborated name literal uses. -/
def mkStrN : List Name := (List.range 8).map fun i => (`Lean.Name).str s!"mkStr{i+1}"

/-- The string an elaborated `String` literal term denotes. -/
def decodeStr (a : Expr) : Option String :=
  match a.consumeMData with
  | .lit (.strVal s) => some s
  | _ => none

/-- The name that an elaborated `Name` literal term denotes. -/
partial def decodeName (e : Expr) : Option Name := do
  let e := e.consumeMData
  if e.isConstOf ``Name.anonymous then return .anonymous
  let args := e.getAppArgs
  let .const c _ := e.getAppFn | none
  if (c == ``Name.str || c == ``Name.mkStr) && args.size == 2 then
    let p ← decodeName args[0]!
    let s ← decodeStr args[1]!
    return p.str s
  if mkStrN.contains c && args.size ≥ 1 then
    let mut n := Name.anonymous
    for a in args do
      n := n.str (← decodeStr a)
    return n
  none

/-- The natural number that an elaborated `Nat` literal term denotes. -/
def decodeNat (e : Expr) : Option Nat :=
  match e.consumeMData with
  | .lit (.natVal n) => some n
  | e => if e.isAppOfArity ``OfNat.ofNat 3 then
      match e.appFn!.appArg!.consumeMData with | .lit (.natVal n) => some n | _ => none
    else none

/-- The universe level that an elaborated `Level` term denotes (zero and successors only). -/
partial def decodeLevel (e : Expr) : Option Level := do
  let e := e.consumeMData
  if e.isConstOf ``Level.zero || e.isConstOf ``levelZero then return .zero
  if e.isConstOf ``levelOne then return .succ .zero
  if e.isAppOfArity ``Level.succ 1 || e.isAppOfArity ``mkLevelSucc 1 then
    return .succ (← decodeLevel e.appArg!)
  none

/-- The list of levels that an elaborated `List Level` literal term denotes. -/
partial def decodeLevels (e : Expr) : Option (List Level) := do
  let e := e.consumeMData
  if e.isAppOfArity ``List.nil 1 then return []
  if e.isAppOfArity ``List.cons 3 then
    let l ← decodeLevel e.appFn!.appArg!
    let ls ← decodeLevels e.appArg!
    return l :: ls
  none

/-- The expression that an elaborated term built from `Expr` constructors, `mkConst`, `mkApp`, `mkNatLit` and `mkSort`
denotes, if it is such a closed literal. -/
partial def decodeExpr (e : Expr) : Option Expr := do
  let e := e.consumeMData
  let args := e.getAppArgs
  let .const c _ := e.getAppFn | none
  if (c == ``Expr.const || c == ``mkConst) && args.size == 2 then
    let n ← decodeName args[0]!
    let ls ← decodeLevels args[1]!
    return .const n ls
  if (c == ``Expr.app || c == ``mkApp) && args.size == 2 then
    let f ← decodeExpr args[0]!
    let a ← decodeExpr args[1]!
    return .app f a
  if c == ``mkNatLit && args.size == 1 then
    return mkNatLit (← decodeNat args[0]!)
  if c == ``mkRawNatLit && args.size == 1 then
    return mkRawNatLit (← decodeNat args[0]!)
  if (c == ``Expr.sort || c == ``mkSort) && args.size == 1 then
    return .sort (← decodeLevel args[0]!)
  none

/-- Whether the application `args` of the checked evaluation primitive `p` ties its result type to its witness. -/
def evalCallChecked (p : Name) (args : Array Expr) : Bool := Id.run do
  let some (_, ia, iw, isName) := checkedEvals.find? (·.1 == p) | return false
  let some α := args[ia]? | return false
  let some w := args[iw]? | return false
  let α := α.consumeMData
  if isName then
    match decodeName w with
    | some n => return α.isConstOf n
    | none => return false
  else
    match decodeExpr w with
    | some t => return t == α
    | none => return false

def castFamily : NameSet := NameSet.ofList [`cast, `Eq.mp, `Eq.mpr, `Eq.rec, `Eq.ndrec, `Eq.recOn,
  `Eq.casesOn, `HEq.rec, `HEq.ndrec, `HEq.recOn, `HEq.casesOn]

def uncheckedAccess : NameSet := NameSet.ofList [`Array.getInternal, `Array.set, `Array.swap, `Array.uget,
  `Array.uset, `ByteArray.get, `ByteArray.set, `ByteArray.uget, `ByteArray.uset, `FloatArray.get,
  `FloatArray.set, `FloatArray.uget, `FloatArray.uset]

def standardAxioms : NameSet := NameSet.ofList [`propext, `Quot.sound, `Classical.choice]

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

/-- Whether `k` is `sorryAx` or a non-standard axiom whose type is a proposition. -/
def isBadAxiomConst (k : Name) : StateT St MetaM Bool := do
  if k == ``sorryAx then return true
  if standardAxioms.contains k then return false
  let some (.axiomInfo ax) := (← getEnv).find? k | return false
  match (← get).propAxiom.find? k with
  | some p => return p
  | none =>
    let p ← try isProp ax.type catch _ => pure true
    modify fun s => { s with propAxiom := s.propAxiom.insert k p }
    return p

/-- A reference path from `c` to a constant whose own type or value names a bad axiom (`isBadAxiomConst`), and that
axiom, following only constants whose closure has one (`badAxioms`), breadth first. -/
def axiomPath (c : Name) : StateT St MetaM (Option (Name × Array Name)) := do
  let env ← getEnv
  let mut parent : NameMap Name := {}
  let mut seen : NameSet := ({} : NameSet).insert c
  let mut queue : Array Name := #[c]
  let mut i := 0
  while h : i < queue.size do
    let x := queue[i]
    i := i + 1
    let some ci := env.find? x | continue
    let value? := match ci with
      | .opaqueInfo v => some v.value
      | _ => ci.value?
    let cs := ci.type.getUsedConstants ++ (value?.elim #[] (·.getUsedConstants))
    for k in cs do
      if ← isBadAxiomConst k then
        let mut path := #[x]
        let mut cur := x
        let mut n := 0
        while n < 64 do
          match parent.find? cur with
          | some p => path := path.push p; cur := p; n := n + 1
          | none => break
        return some (k, path.reverse)
    for k in cs do
      unless seen.contains k do
        if ← badAxioms k then
          seen := seen.insert k
          parent := parent.insert k x
          queue := queue.push k
  return none

/-- The whole-value rule's reason for `c`, with the bad axiom and the path to the constant that names it. -/
def axiomWhyOf (c : Name) : StateT St MetaM String := do
  match ← axiomPath c with
  | some (ax, path) => return s!"whole value depends on {ax} via {" > ".intercalate (path.toList.map toString)}"
  | none => return "whole value depends on sorry or a non-standard Prop axiom (path not found)"

/-- One pass over `v`: each application spine whose head is a constant (the head and the arguments), and the constants
that occur other than as a spine head. Shared subterms are visited once. -/
def spines (v : Expr) : Array (Name × Array Expr) × NameSet := Id.run do
  let mut out := #[]
  let mut bare : NameSet := {}
  let mut seen : Std.HashSet Expr := {}
  let mut todo : Array Expr := #[v]
  while !todo.isEmpty do
    let e := todo.back!
    todo := todo.pop
    if seen.contains e then continue
    seen := seen.insert e
    match e with
    | .app .. =>
      let f := e.getAppFn
      let args := e.getAppArgs
      match f with
      | .const n _ => out := out.push (n, args)
      | _ => todo := todo.push f
      todo := todo ++ args
    | .const n _ => bare := bare.insert n
    | .lam _ t b _ | .forallE _ t b _ => todo := todo.push t |>.push b
    | .letE _ t x b _ => todo := todo.push t |>.push x |>.push b
    | .mdata _ b | .proj _ _ b => todo := todo.push b
    | _ => pure ()
  return (out, bare)

/-- The reasons in `value`'s code itself: a cast or unchecked access whose arguments depend on a bad axiom, and a use
of a checked evaluation primitive whose witness does not tie its result type. Also the checked evaluation primitives
it uses at all (for the evaluation-site report). -/
def valueReasons (value : Expr) : StateT St MetaM (Array String × Array Name) := do
  let mut out := #[]
  let mut evals := #[]
  let (sp, bare) := spines value
  for (fn, args) in sp do
    if castFamily.contains fn || uncheckedAccess.contains fn then
      let mut hit := false
      for a in args do
        for c in a.getUsedConstants do
          if c == ``sorryAx || (← badAxioms c) then hit := true; break
        if hit then break
      if hit then out := out.push s!"proof into {fn} depends on sorry or a non-standard Prop axiom"
    if checkedEvals.any (·.1 == fn) then
      evals := evals.push fn
      unless evalCallChecked fn args do out := out.push s!"{fn} with a witness that does not denote its result type"
  for (p, _) in checkedEvals do
    if bare.contains p then
      evals := evals.push p
      out := out.push s!"{p} used other than as an applied call"
  return (out, evals)

/-- The direct reasons of workspace declaration `n`, the code references to walk, and the checked evaluation
primitives it uses. -/
def directOf (env : Environment) (n : Name) (value? : Option Expr) (type : Expr) :
    StateT St MetaM (Array String × Array Name × Array Name × Array Name) := do
  let mut reasons := #[]
  let mut refs := #[]
  let mut evals := #[]
  let mut unsafes := #[]
  if let some v := value? then
    for c in v.getUsedConstants do
      if punPrimitives.contains c then reasons := reasons.push s!"uses {c}"
      else refs := refs.push c
      if isToolchain env c && (env.find? c).any (·.isUnsafe) then unsafes := unsafes.push c
    let (rs, es) ← valueReasons v
    reasons := reasons ++ rs
    evals := es
  if let some s := getExportNameFor? env n then reasons := reasons.push s!"export {s}"
  if let some t := Compiler.getImplementedBy? env n then
    refs := refs.push t
    if let some tci := env.find? t then
      let ok := tci.levelParams.length == (env.find? n |>.map (·.levelParams.length) |>.getD 0) &&
        tci.type.instantiateLevelParams tci.levelParams
          ((env.find? n |>.map (·.levelParams) |>.getD []).map Level.param) == type
      unless ok do reasons := reasons.push s!"implemented_by {t} has another type"
  if let some f := getInitFnNameFor? env n then refs := refs.push f
  return (reasons, refs, evals, unsafes)

/-- The reason of the whole-value axiom rule. -/
def axiomWhy : String := "whole value depends on sorry or a non-standard Prop axiom"

structure Hit where
  src : Name
  why : String
  exempt : Bool

/-- The report lines of the current compile, and whether a non-exempt source other than an unchecked addition was
reached (the basis of the compile's marker). -/
def analyze (env : Environment) (roots : Array Name) (extra : Array (Name × Expr × Expr)) :
    StateT St MetaM (String × Bool) := do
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
  let mut evalSites : Array (Name × Name) := #[]
  let mut unsafeSites : Array (Name × Name) := #[]
  for (n, type, v) in extra do
    let (rs, refs, es, us) ← directOf env n (some v) type
    for w in rs do hits := hits.push { src := n, why := w, exempt := false }
    for p in es do evalSites := evalSites.push (n, p)
    for u in us do unsafeSites := unsafeSites.push (n, u)
    -- the whole-value axiom rule: a false proof anywhere in runnable code can reach a cast through a variable
    let mut bad? : Option Name := none
    for c in v.getUsedConstants do
      if ← badAxioms c then bad? := some c; break
    if let some c := bad? then
      hits := hits.push { src := n, why := s!"{← axiomWhyOf c} (from {n})", exempt := false }
    visited := visited.insert n
    for r in refs do
      (parent, visited, queue) := enqueue parent visited queue (some n) r
  let mut i := 0
  while h : i < queue.size do
    let w := queue[i]
    i := i + 1
    let some ci := env.find? w | continue
    let (rs, refs, es, us) ← directOf env w ci.value? ci.type
    for why in rs do hits := hits.push { src := w, why, exempt := isExempt env w }
    for p in es do evalSites := evalSites.push (w, p)
    for u in us do unsafeSites := unsafeSites.push (w, u)
    if ← badAxioms w then hits := hits.push { src := w, why := ← axiomWhyOf w, exempt := isExempt env w }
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
    srcs := srcs.insert h.src (((srcs.find? h.src).getD #[]).push (h.why ++ if h.exempt then " [exempt]" else ""))
  let mut out := s!"SEAL-B1 module={env.mainModule} roots={roots.size + extra.size} reached={queue.size} \
    flagged={if flagged then 1 else 0} exemptFlagged={if flaggedX then 1 else 0}"
  for (s, ws) in srcs do
    out := out ++ s!"\nSEAL-B1-SRC module={env.mainModule} src={s} srcModule={modOf env s} why={"; ".intercalate ws.toList}"
    out := out ++ s!"\nSEAL-B1-CHAIN module={env.mainModule} {chain s}"
  for (w, p) in evalSites do
    out := out ++ s!"\nSEAL-B1-EVAL module={env.mainModule} site={w} siteModule={modOf env w} primitive={p}"
  for (w, u) in unsafeSites do
    out := out ++ s!"\nSEAL-B1-UNSAFE module={env.mainModule} site={w} siteModule={modOf env w} const={u}"
  -- the marker's basis: a non-exempt source other than an unchecked addition, which rule 5 decides by destination
  let own := hits.any fun h => !h.exempt && !h.why.startsWith "uses Lean.Kernel.Environment.addDeclWithoutChecking"
  return (out, own)

/-- The workspace modules whose imported entries the compile read, from its recorded reads (`decls`, `modules`,
`states`, `scopes`, `instances`): by declaration and by module directly, and through whole-state, scoped and instance
reads each module whose recorded entry digests (`ImportReadDigests`) name that extension, scope or class. -/
def entryModules (env : Environment) (decls mods : Array (Name × Name)) (states : Array Name)
    (scopes : Array (Name × Name)) (insts : Array Name) : NameSet := Id.run do
  let mut out : NameSet := {}
  for (_, n) in decls do
    if let some i := env.getModuleIdxFor? n then out := out.insert env.header.moduleNames[i.toNat]!
  for (_, m) in mods do out := out.insert m
  unless states.isEmpty && scopes.isEmpty && insts.isEmpty do
    for i in [0:env.header.moduleNames.size] do
      let m := env.header.moduleNames[i]!
      if toolchainRoots.contains m.getRoot || out.contains m then continue
      let some d := (ModuleUsage.extDigestsExt.getModuleEntriesRaw env i)[0]? | continue
      if states.any (fun e => d.extMods.any (·.1 == e)) ||
          scopes.any (fun (e, ns) => d.extScopes.any fun (e', ns', _) => e' == e && ns' == ns) ||
          insts.any (fun c => d.extInsts.any (·.1 == c)) then
        out := out.insert m
  return out.filter fun m => !toolchainRoots.contains m.getRoot

/-- Prints the prototype's report for the compile that elaborated `env`, and writes its marker next to `olean?`. -/
def report (env : Environment) (olean? : Option System.FilePath := none) : IO Unit := do
  -- the compile's recorded reads of imported entries, taken before this report reads anything
  let rDecls ← usageReadDecls
  let rMods ← usageReadModules
  let rStates ← usageReadStates
  let rScopes ← usageReadScopes
  let rInsts ← usageReadInstances
  -- `usedNames` also holds the constants of every declaration the module added; the declarations it runs are the
  -- interpreter's resolutions
  let used ← interpResolvedNames
  let decls ← recordedDeclConsts
  -- the declarations the compile runs (the architect's rule 4 (b)): each declaration of a discarded environment
  -- (`#eval`'s `_eval`), each imported workspace initializer, and each declaration the interpreter resolved
  -- (evalConst targets, attribute-registered handlers, IR entry points). A declaration the module only defines or
  -- names in a proof is not run.
  let mut roots : Array Name := #[]
  let mut extra : Array (Name × Expr × Expr) := #[]
  for (n, d) in decls do
    if env.contains n then continue
    -- a declaration of a discarded environment counts only if it ran (`#eval`'s `_eval`); an `example` or an
    -- equation lemma made in such an environment is recorded too, and is not run
    unless used.contains n do continue
    if let some v := d.value? then extra := extra.push (n, d.type, v)
  for i in [0:env.header.moduleNames.size] do
    let m := env.header.moduleNames[i]!
    if toolchainRoots.contains m.getRoot then continue
    for (n, _) in regularInitAttr.ext.getModuleEntries env i ++ regularInitAttr.ext.getModuleIREntries env i do
      roots := roots.push n
  for n in used do
    if let some ci := env.find? n then
      if bearsCode ci && !isToolchain env n then roots := roots.push n
  let act : MetaM (String × Bool) := (analyze env roots extra).run' {}
  let (out, own) ← act.run' {} |>.toIO' { fileName := "<seal-b1>", fileMap := default, maxHeartbeats := 0 } { env }
  IO.println out
  let entries := entryModules env rDecls rMods rStates rScopes rInsts
  let mut stored : Array Name := #[]
  let mut unknown : Array Name := #[]
  for m in entries do
    let marker ← try pure (some ((← findOLean m).withExtension "sealb1")) catch _ => pure none
    match marker with
    | none => unknown := unknown.push m
    | some f =>
      match ← (IO.FS.readFile f).toBaseIO with
      | .ok s => if s.trimAscii.toString == "1" then stored := stored.push m
      | .error _ => unknown := unknown.push m
  let composed := own || !stored.isEmpty
  IO.println s!"SEAL-B1-STORED module={env.mainModule} own={if own then 1 else 0} \
    composed={if composed then 1 else 0} entries={entries.size} stored={",".intercalate (stored.toList.map toString)} \
    unknown={",".intercalate (unknown.toList.map toString)} \
    imports={",".intercalate (env.header.imports.toList.map (toString ·.module))}"
  if let some o := olean? then
    IO.FS.writeFile (o.withExtension "sealb1") (if composed then "1" else "0")

end Lean.Elab.SealProto
