/-
Copyright (c) 2025 Amazon.com, Inc. or its affiliates. All Rights Reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module
prelude
public import Lean.Meta.Tactic.Grind.Theorems
public import Lean.Util.ModuleUsage.TreeRegistry
public import Lean.Util.ModuleUsage.Index
import Lean.Util.UsedByChecks
import all Lean.Meta.Tactic.Grind.Theorems  -- for the fields the usage writer's facts read unrecorded
public section
namespace Lean.Meta.Grind

/-- Types that `grind` will case-split on. -/
structure CasesTypes where
  casesMap : PHashMap Name Bool := {}
  deriving Inhabited

def CasesTypes.insert (s : CasesTypes) (declName : Name) (eager : Bool) : CasesTypes :=
  { s with casesMap := s.casesMap.insert declName eager }

abbrev ExtTheorems := PHashSet Name

structure SymbolPriorities where
  map : PHashMap Name Nat := {}
  deriving Inhabited

/-- Inserts `declName ↦ prio` into `s`. -/
def SymbolPriorities.insert (s : SymbolPriorities) (declName : Name) (prio : Nat) : SymbolPriorities :=
  { s with map := s.map.insert declName prio }

inductive EMatchTheoremKind where
  | eqLhs (gen : Bool)
  | eqRhs (gen : Bool)
  | eqBoth (gen : Bool)
  | eqBwd
  | fwd
  | bwd (gen : Bool)
  | leftRight
  | rightLeft
  | default (gen : Bool)
  | user /- pattern specified using `grind_pattern` command -/
  deriving Inhabited, BEq, Repr, Hashable

structure CnstrRHS where
  /-- Abstracted universe level param names in the `rhs` -/
  levelNames : Array Name
  /-- Number of abstracted metavariable in the `rhs` -/
  numMVars   : Nat
  /-- The actual `rhs`. -/
  expr       : Expr
  deriving Inhabited, BEq, Repr

/--
Grind patterns may have constraints associated with them.
-/
inductive EMatchTheoremConstraint where
  | /--
    A constraint of the form `lhs =/= rhs`.
    The `lhs` is one of the bound variables, and the `rhs` an abstract term that must not be definitionally
    equal to a term `t` assigned to `lhs`. -/
    notDefEq  (lhs : Nat) (rhs : CnstrRHS)
  | /--
    A constraint of the form `lhs =?= rhs`.
    The `lhs` is one of the bound variables, and the `rhs` an abstract term that must be definitionally
    equal to a term `t` assigned to `lhs`. -/
    defEq  (lhs : Nat) (rhs : CnstrRHS)
  | /--
    A constraint of the form `size lhs < n`. The `lhs` is one of the bound variables.
    The size is computed ignoring implicit terms, but sharing is not taken into account.
    -/
    sizeLt (lhs : Nat) (n : Nat)
  | /--
    A constraint of the form `depth lhs < n`. The `lhs` is one of the bound variables.
    The depth is computed in constant time using the `approxDepth` field attached to expressions.
    -/
    depthLt (lhs : Nat) (n : Nat)
  | /--
    Instantiates the theorem only if its generation is less than `n`
    -/
    genLt (n : Nat)
  | /--
    Constraints of the form `is_ground x`. Instantiates the theorem only if
    `x` is ground term.
    -/
    isGround (bvarIdx : Nat)
  | /--
    Constraints of the form `is_value x` and `is_strict_value x`.
    A value is defined as
    - A constructor fully applied to value arguments.
    - A literal: numerals, strings, etc.
    - A lambda. In the strict case, lambdas are not considered.
    -/
    isValue (bvarIdx : Nat) (strict : Bool)
  | /--
    Instantiates the theorem only if less than `n` instances have been generated for this theorem.
    -/
    maxInsts (n : Nat)
  | /--
    It instructs `grind` to postpone the instantiation of the theorem until `e` is known to be `true`.
    -/
    guard (e : Expr)
  | /--
    Similar to `guard`, but checks whether `e` is implied by asserting `¬e`.
    -/
    check (e : Expr)
  | /--
    Constraints of the form `not_value x` and `not_strict_value x`.
    They are the negations of `is_value x` and `is_strict_value x`.
    -/
    notValue (bvarIdx : Nat) (strict : Bool)
  deriving Inhabited, Repr, BEq

/-- A theorem for heuristic instantiation based on E-matching. -/
structure EMatchTheorem where
  /--
  It stores universe parameter names for universe polymorphic proofs.
  Recall that it is non-empty only when we elaborate an expression provided by the user.
  When `proof` is just a constant, we can use the universe parameter names stored in the declaration.
  -/
  levelParams  : Array Name
  proof        : Expr
  numParams    : Nat
  patterns     : List Expr
  /-- Contains all symbols used in `patterns`. -/
  symbols      : List HeadIndex
  origin       : Origin
  /-- The `kind` is used for generating the `patterns`. We save it here to implement `grind?`. -/
  kind         : EMatchTheoremKind
  /-- Stores whether patterns were inferred using the minimal indexable subexpression condition. -/
  minIndexable : Bool
  cnstrs       : List EMatchTheoremConstraint := []
  deriving Inhabited

instance : TheoremLike EMatchTheorem where
  getSymbols thm := thm.symbols
  setSymbols thm symbols := { thm with symbols }
  getOrigin thm := thm.origin
  getProof thm := thm.proof
  getLevelParams thm := thm.levelParams

/-- A theorem marked with `@[grind inj]` -/
structure InjectiveTheorem where
  levelParams  : Array Name
  proof        : Expr
  /-- Contains all symbols used in the term `f` at the theorem's conclusion: `Function.Injective f`. -/
  symbols      : List HeadIndex
  origin       : Origin
  deriving Inhabited

instance : TheoremLike InjectiveTheorem where
  getSymbols thm := thm.symbols
  setSymbols thm symbols := { thm with symbols }
  getOrigin thm := thm.origin
  getProof thm := thm.proof
  getLevelParams thm := thm.levelParams

inductive Entry where
  | ext (declName : Name)
  | funCC (declName : Name)
  | cases (declName : Name) (eager : Bool)
  | ematch (thm : EMatchTheorem)
  | inj (thm : InjectiveTheorem)
  deriving Inhabited

/-
**Note**: We currently have a single normalization and symbol priority sets for all `grind` attributes.
Reason: the E-match patterns must be normalized with respect to them. If we are using multiple
`grind` attributes, they patterns would have to be re-normalized using the union of all normalizers.

Alternative design: allow a single `grind` attribute per `grind` call. Cons: when creating a new
`grind` attribute users would have to carefully setup the normalizer to ensure all `grind` assumptions
are met. Cons: users would not be able to write `grind only [attr_1, attr_2]`.
-/

structure ExtensionState where
  casesTypes : CasesTypes := {}
  extThms    : ExtTheorems := {}
  funCC      : NameSet := {}
  ematch     : Theorems EMatchTheorem := {}
  inj        : Theorems InjectiveTheorem := {}
  deriving Inhabited

abbrev Extension := SimpleScopedEnvExtension Entry ExtensionState

def ExtensionState.addEntry (s : ExtensionState) (e : Entry) : ExtensionState :=
  match e with
  | .cases declName eager => { s with casesTypes := s.casesTypes.insert declName eager }
  | .ext declName => { s with extThms := s.extThms.insert declName }
  | .funCC declName => { s with funCC := s.funCC.insert declName }
  | .ematch thm => { s with ematch := s.ematch.insert thm }
  | .inj thm => { s with inj := s.inj.insert thm }

/-- Mints this module's toolchain mark (`toolchainMark`), once, while the toolchain initializes. Named, so that the
sealed-data census and `Lean.sealedDataReaders` list it by a stable name (LINUX-2693). -/
private def mintMark : IO (Option ToolchainMark) := mintToolchainMark

/-- This module's toolchain mark (`ToolchainMark`), minted while the toolchain initializes: the helper below builds
every function its relaxed read-policy flags vouch for, so it passes it, and a workspace's grind set registered through
it keeps its precision (LINUX-2693). -/
@[builtin_init mintMark] private opaque toolchainMark : Option ToolchainMark

/-- The extension of a grind set, registered as indexed (LINUX-4034). Not inlined and not specialized: its body names
this module's toolchain mark (`toolchainMark`), which a copy in other code would name too (LINUX-2693). -/
@[noinline, nospecialize]
def mkExtension (name : Name := by exact decl_name%) : IO Extension := do
  ModuleUsage.registerIndexedExtension { name, family := 4 }
  -- every function the import runs is this helper's own, so it passes the mark and a workspace set keeps its
  -- precision (LINUX-2693)
  registerSimpleScopedEnvExtensionWithPolicy (usagePolicy := { «scoped» := true }) (mark? := toolchainMark) {
    name     := name
    initial  := {}
    addEntry := ExtensionState.addEntry
    exportEntry? := fun _ e =>
      -- export only annotations on public decls
      let declName := match e with
        | .inj thm | .ematch thm =>
          match thm.origin with
          | .decl declName => declName
          | _ => unreachable!
        | .ext declName | .cases declName _ | .funCC declName => declName
      if isPrivateName declName then ⟨none, none, some e⟩
      else .uniform (some e)
  }

/--
`grind` is parametrized by a collection of `ExtensionState`. The motivation is to allow
users to use multiple extensions simultaneously without merging them into a single structure.
The collection is scanned linearly. In practice, we expect the array to be very small.
-/
abbrev ExtensionStateArray := Array ExtensionState

def throwNotMarkedWithGrindAttribute (declName : Name) : CoreM α :=
  throwError "`{.ofConstName declName}` is not marked with the `[grind]` attribute"

/-! Grind's part of the usage data's `index` questions (C1 row 8, C2 `index`; S5a): an exported entry's rows, the
facts of a name (mode `name`) and the theorems under a symbol (mode `symbol`) a grind set holds, and the fold that
rebuilds them from rows. The compile reads its imported state; Lake folds the closure's rows (`IndexState`) and reads
the result with the same functions. A theorem's digest is that of the theorem as `Theorems.insert` stores it (its
symbols but the first), which the compile digests from the state and the row writer from the entry. -/

open ModuleUsage

/-- The theorem as `Theorems.insert` stores it: its first symbol, the key it is filed under, dropped. -/
def storedTheorem [TheoremLike α] (thm : α) : α :=
  TheoremLike.setSymbols thm (TheoremLike.getSymbols thm).tail

/-- The `index` rows of a global grind entry: a theorem's origin and first symbol (`48` E-matching, `49` injectivity,
the object its digest covers being the stored theorem); a cases type with its eager bit; an extensionality theorem; a
`funCC` function. A theorem with no constant first symbol, which `Theorems.insert` refuses, is opaque. -/
def Entry.indexRows (e : Entry) : Array (UInt8 × Array Name × Array UInt64) :=
  let thmRow (kind : UInt8) (origin : Origin) (syms : List HeadIndex) :=
    match syms with
    | .const s :: _ => #[(kind, #[origin.key, s], #[])]
    | _ => #[(IndexRowKind.opaqueEntry, #[], #[])]
  match e with
  | .ematch thm => thmRow IndexRowKind.grindEMatch thm.origin thm.symbols
  | .inj thm => thmRow IndexRowKind.grindInj thm.origin thm.symbols
  | .cases n eager => #[(IndexRowKind.grindCases, #[n], #[if eager then 1 else 0])]
  | .ext n => #[(IndexRowKind.grindExt, #[n], #[])]
  | .funCC n => #[(IndexRowKind.grindFunCC, #[n], #[])]

/-- A theorem row as a theorem of `IndexState`: filed under its first symbol, known by its origin; its digest is the
row's. -/
instance : TheoremLike IndexRow where
  getSymbols r := match r.names[1]? with | some s => [.const s] | none => []
  setSymbols r _ := r
  getOrigin r := .decl (r.names[0]?.getD .anonymous)
  getProof _ := default
  getLevelParams _ := #[]

/-- The facts of a theorem set for the origin `.decl n`: whether it holds one, whether it is erased, and the digests
of the theorems it holds for it, in its order. Reads the fields, not the accessors, which record a name. -/
def theoremFacts [TheoremLike α] (s : Theorems α) (n : Name) (dig : α → Digest) : Bool × Bool × Array Digest :=
  let o := Origin.decl n
  (s.origins.contains o, s.erased.contains o, ((s.omap.find? o).getD []).toArray.map dig)

/-- The answer of an `index` name question from a grind set's facts of `n`: its cases entry, whether it is an
extensionality theorem and a `funCC` function, and the E-matching and injectivity theorems' facts
(`theoremFacts`); `Digest.absent` when every fact is false, none or empty (R1); the unvouched marker when a theorem
digest is (R7). -/
def indexNameFactsOf (cases : Option Bool) (ext funCC : Bool) (em inj : Bool × Bool × Array Digest) : Digest :=
  let thms (f : Bool × Bool × Array Digest) := !f.1 && !f.2.1 && f.2.2.isEmpty
  if cases.isNone && !ext && !funCC && thms em && thms inj then .absent
  else if (em.2.2 ++ inj.2.2).any (· == unvouchedDigest) then unvouchedDigest
  else Answer.tagged "grindFacts" fun e =>
    let f (e : Enc) (x : Bool × Bool × Array Digest) := e.bool x.1 |>.bool x.2.1 |>.varray x.2.2 Enc.digest
    f (f ((e.opt cases Enc.bool).bool ext |>.bool funCC) em) inj

/-- The facts of `n` in a grind set (`indexNameFactsOf`), each theorem digested by `dig`. -/
def ExtensionState.indexNameFacts (s : ExtensionState) (n : Name) (dig : EnvExtensionEntry → Digest) : Digest :=
  indexNameFactsOf (s.casesTypes.casesMap.find? n) (s.extThms.contains n) (s.funCC.contains n)
    (theoremFacts s.ematch n fun (t : EMatchTheorem) => dig (unsafe unsafeCast t))
    (theoremFacts s.inj n fun (t : InjectiveTheorem) => dig (unsafe unsafeCast t))

/-- The theorems a grind set files under symbol `sym` in table `table` (`0` E-matching, `1` injectivity), each
digested by `dig`, in its order: the answer of an `index` symbol question (`Answer.indexValues`), with their origins'
names. Reads the field, not `Theorems.retrieve?`, which records the symbol. -/
def ExtensionState.indexSymbolFacts (s : ExtensionState) (table : UInt64) (sym : Name)
    (dig : EnvExtensionEntry → Digest) : Digest × Array Name :=
  let (ds, os) : Array Digest × Array Name :=
    if table == 0 then
      let ts := ((s.ematch.smap.find? sym).getD []).toArray
      (ts.map fun (t : EMatchTheorem) => dig (unsafe unsafeCast t), ts.map (·.origin.key))
    else
      let ts := ((s.inj.smap.find? sym).getD []).toArray
      (ts.map fun (t : InjectiveTheorem) => dig (unsafe unsafeCast t), ts.map (·.origin.key))
  (Answer.indexValues ds, os)

/-- Whether a grind set holds a theorem of origin `.decl n` in either table (the own check's). -/
def ExtensionState.indexHolds (s : ExtensionState) (n : Name) : Bool :=
  s.ematch.origins.contains (.decl n) || s.inj.origins.contains (.decl n)

/-- A grind set rebuilt from rows (Lake): the import's fold, theorems as their rows. -/
structure IndexState where
  casesTypes : CasesTypes := {}
  extThms : ExtTheorems := {}
  funCC : NameSet := {}
  ematch : Theorems IndexRow := {}
  inj : Theorems IndexRow := {}
  deriving Inhabited

/-- The grind set the import builds from `rows`, in order (`ExtensionState.addEntry`'s steps, `Theorems.insert`). -/
def IndexState.ofRows (rows : Array IndexRow) : Except String IndexState :=
  rows.foldlM (init := {}) fun s r => do
    let one : Except String Name := match r.names[0]? with
      | some n => pure n
      | none => throw s!"a grind row of kind {r.kind} holds no name"
    if r.kind == IndexRowKind.grindCases then
      let eager : Bool := r.words.getD 0 (0 : UInt64) == (1 : UInt64)
      return { s with casesTypes := s.casesTypes.insert (← one) eager }
    if r.kind == IndexRowKind.grindExt then return { s with extThms := s.extThms.insert (← one) }
    if r.kind == IndexRowKind.grindFunCC then return { s with funCC := s.funCC.insert (← one) }
    unless r.names.size == 2 do throw "a grind theorem row holds not its origin and first symbol"
    if r.kind == IndexRowKind.grindEMatch then return { s with ematch := s.ematch.insert r }
    if r.kind == IndexRowKind.grindInj then return { s with inj := s.inj.insert r }
    throw s!"row kind {r.kind} is no grind row"

def IndexState.nameFacts (s : IndexState) (n : Name) : Digest :=
  indexNameFactsOf (s.casesTypes.casesMap.find? n) (s.extThms.contains n) (s.funCC.contains n)
    (theoremFacts s.ematch n (·.digest)) (theoremFacts s.inj n (·.digest))

def IndexState.symbolFacts (s : IndexState) (table : UInt64) (sym : Name) : Digest :=
  let ts := if table == 0 then s.ematch else s.inj
  Answer.indexValues (((ts.smap.find? sym).getD []).toArray.map (·.digest))

end Lean.Meta.Grind
