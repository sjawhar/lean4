module
import all Lean.Meta.DiscrTree.Main  -- for `getKeyArgs`, `getStarResult`, `findKey`
import all Lean.Meta.DiscrTree.Basic  -- for `insertVal`
import Lean.Meta.Tactic.Simp.SimpTheorems
/-! Design spike of S5a (LINUX-2693): the `index` answer reruns a retrieval over a trie with the query's recorded
keys. (A) `rMatch`/`rUnify`, given every key the query has, return what `getMatch`/`getUnify` return; given a key tree
with positions left unknown, they return the same values or refuse. (B) Over a tree of every module's rows, filtered
by a closure and ordered and deduplicated as the import inserts them, they return what the closure's own trie
returns. (C) The simp set's name facts of a name, folded by `SimpTheorems.addSimpEntry` over only the entries that
mention a name of its `toUnfoldThms` cascade, equal the facts of the whole fold. -/
open Lean Meta DiscrTree

opaque F : Nat → Nat → Nat
opaque G : Nat → Nat
opaque H : Nat → Nat → Nat → Nat
opaque A : Nat
opaque B : Nat

/-- A query's recorded keys: per position its key and the positions of its arguments, in the order `getKeyArgs`
returns them (the retrieval pops the last first), or `none` where the key was never computed. Position 0 is the root. -/
abbrev RQuery := Array (Option (Key × Array Nat))

inductive KT where
  | unk
  | node (k : Key) (args : Array KT)
  deriving Inhabited

partial def KT.number (t : KT) (q : RQuery) : Nat × RQuery :=
  match t with
  | .unk => (q.size, q.push none)
  | .node k args => Id.run do
    let me := q.size
    let mut q := q.push none
    let mut ids := #[]
    for a in args do
      let (i, q') := a.number q
      q := q'
      ids := ids.push i
    return (me, q.set! me (some (k, ids)))

def KT.toQuery (t : KT) : RQuery := (t.number #[]).2

/-- Every key of `e`, as the retrieval computes each: `getKeyArgs` at the root with `root := true`, below it with
`false`. -/
partial def fullTree (isMatch : Bool) (e : Expr) (root : Bool) : MetaM KT := do
  let (k, args) ← getKeyArgs e isMatch root
  return .node k (← args.mapM (fullTree isMatch · false))

abbrev Rand := StateM UInt64
def rnd (n : Nat) : Rand Nat := do
  let s ← get
  let s := s * 6364136223846793005 + 1442695040888963407
  set s
  return ((s >>> 33).toNat % n)

/-- `t` with some positions made unknown (their subtrees dropped), each with chance 1 in `k`. -/
partial def mask (k : Nat) : KT → Rand KT
  | .unk => pure .unk
  | .node key args => do
    if (← rnd k) == 0 then return .unk
    return .node key (← args.mapM (mask k))

abbrev Walk := Except String

def keyAt (q : RQuery) (p : Nat) : Walk (Key × Array Nat) :=
  match q[p]? with
  | some (some r) => .ok r
  | _ => .error s!"position {p} was never keyed"

/-- How a walk sees a trie: which children exist (`visible`) and what a node's values give (`vals`). The compile walks
its trie as it is; Lake hides what no closure module holds and orders and deduplicates each node's rows. -/
structure TView (α β : Type) where
  visible : Trie α → Bool := fun _ => true
  vals : Array α → Array β

def TView.children (v : TView α β) (c : Trie α) : Array (Key × Trie α) :=
  c.nodeChildren.filter (v.visible ·.2)

/-- `getMatchLoop` over recorded keys. -/
partial def rMatchLoop (v : TView α β) (q : RQuery) (todo : Array Nat) (c : Trie α) (result : Array β) :
    Walk (Array β) := do
  if todo.isEmpty then return result ++ v.vals c.nodeValues
  let cs := v.children c
  if cs.isEmpty then return result
  let p := todo.back!
  let todo := todo.pop
  let (k, args) ← keyAt q p
  let first := cs[0]!
  let result ← if first.1 == .star then rMatchLoop v q todo first.2 result else pure result
  match k with
  | .star => return result
  | _ =>
    match cs.binSearch (k, default) (fun a b => a.1 < b.1) with
    | none => return result
    | some c => rMatchLoop v q (todo ++ args) c.2 result

def rootChild (v : TView α β) (d : DiscrTree α) (k : Key) : Option (Trie α) :=
  (d.root.find? k).filter v.visible

def rStar (v : TView α β) (d : DiscrTree α) : Array β :=
  (rootChild v d .star).elim #[] (v.vals ·.nodeValues)

/-- `getMatchCore` over recorded keys. -/
def rMatch (v : TView α β) (d : DiscrTree α) (q : RQuery) : Walk (Array β) := do
  let result := rStar v d
  let (k, args) ← keyAt q 0
  match k with
  | .star => return result
  | _ =>
    match rootChild v d k with
    | none => return result
    | some c => rMatchLoop v q args c result

/-- `getUnify`'s `process` over recorded keys. -/
partial def rProcess (v : TView α β) (q : RQuery) (skip : Nat) (todo : Array Nat) (c : Trie α) (result : Array β) :
    Walk (Array β) := do
  match skip with
  | skip + 1 =>
    let cs := v.children c
    if cs.isEmpty then return result
    cs.foldlM (init := result) fun result ⟨k, c⟩ => rProcess v q (skip + k.arity) todo c result
  | 0 =>
    if todo.isEmpty then return result ++ v.vals c.nodeValues
    let cs := v.children c
    if cs.isEmpty then return result
    let p := todo.back!
    let todo := todo.pop
    let (k, args) ← keyAt q p
    match k with
    | .star => cs.foldlM (init := result) fun result ⟨k, c⟩ => rProcess v q k.arity todo c result
    | _ =>
      let first := cs[0]!
      let result ← if first.1 == .star then rProcess v q 0 todo first.2 result else pure result
      match cs.binSearch (k, default) (fun a b => a.1 < b.1) with
      | none => return result
      | some c => rProcess v q 0 (todo ++ args) c.2 result

/-- `getUnify` over recorded keys. A query whose root key is `*` folds over the root map (`PersistentHashMap.foldlM`),
whose order depends on every key the map holds, not only on the closure's: such a query is refused (the writer asks
the extension's `whole` question instead). -/
def rUnify (v : TView α β) (d : DiscrTree α) (q : RQuery) : Walk (Array β) := do
  let (k, args) ← keyAt q 0
  match k with
  | .star => throw "root-star"
  | _ =>
    let result := rStar v d
    match rootChild v d k with
    | none => return result
    | some c => rProcess v q 0 args c result

/-! Random terms over `F`, `G`, `H`, `A`, `B` and the literals 0 to 2; with `mvars`, metavariables too. -/

partial def genExpr (depth : Nat) (mvars : Array Expr) : Rand Expr := do
  let leaf : Rand Expr := do
    let n ← rnd (5 + mvars.size)
    match n with
    | 0 => pure (mkConst ``A) | 1 => pure (mkConst ``B)
    | 2 | 3 | 4 => pure (mkRawNatLit (n - 2))
    | i => pure mvars[i - 5]!
  if depth == 0 then leaf else
  match ← rnd 5 with
  | 0 => leaf
  | 1 => return mkApp (mkConst ``G) (← genExpr (depth - 1) mvars)
  | 2 => return mkApp2 (mkConst ``F) (← genExpr (depth - 1) mvars) (← genExpr (depth - 1) mvars)
  | 3 => return mkApp3 (mkConst ``H) (← genExpr (depth - 1) mvars) (← genExpr (depth - 1) mvars) (← genExpr (depth - 1) mvars)
  | _ => return mkApp2 (mkConst ``F) (← genExpr (depth - 1) mvars) (← leaf)

def mkMVars (n : Nat) : MetaM (Array Expr) := (Array.range n).mapM fun _ => mkFreshExprMVar (some (mkConst ``Nat))

/-- A value of a trie: `id` decides `BEq`, as a simp theorem's proof does; `payload` shows which copy a node kept. -/
structure V where
  id : Nat
  payload : Nat
  deriving Repr, Inhabited

instance : BEq V := ⟨fun a b => a.id == b.id⟩
def V.same (a b : V) : Bool := a.id == b.id && a.payload == b.payload
def sameArr (a b : Array V) : Bool := a.size == b.size && (a.zip b).all fun (x, y) => x.same y

/-- One module's entries: key paths with values, in the module's order. -/
abbrev ModEntries := Array (Array Key × V)

def genMod (seed modIdx : Nat) (count : Nat) : MetaM ModEntries := do
  let mut out := #[]
  let mut s : UInt64 := seed.toUInt64 * 7919 + modIdx.toUInt64
  for j in [0:count] do
    let mvars ← mkMVars 2
    let ((e, id), s') := (show Rand (Expr × Nat) from do
      let depth ← rnd 4
      let e ← genExpr (depth + 1) mvars
      let id ← rnd 12
      return (e, id)).run s
    s := s'
    let path ← withReducible <| mkPath e
    out := out.push (path, { id, payload := 100 * modIdx + j })
  return out

/-- The closure's own trie: each module's entries inserted in import order, as the import does. -/
def importTrie (mods : Array ModEntries) : DiscrTree V :=
  mods.foldl (init := {}) fun d m => m.foldl (init := d) fun d (p, v) => d.insertKeyValue p v

/-- A row of the build's tree: its module's slot, its place in the module, its value. -/
structure Row where
  slot : Nat
  seq : Nat
  v : V
  deriving Inhabited
instance : BEq Row := ⟨fun a b => a.slot == b.slot && a.seq == b.seq⟩

def buildTree (mods : Array ModEntries) : DiscrTree Row := Id.run do
  let mut d : DiscrTree Row := {}
  for h : s in [0:mods.size] do
    for h' : j in [0:mods[s].size] do
      let (p, v) := mods[s][j]
      d := d.insertKeyValue p { slot := s, seq := j, v }
  return d

partial def anyRow (f : Row → Bool) : Trie Row → Bool
  | .chain _ c => anyRow f c
  | .node vs cs => vs.any f || cs.any (anyRow f ·.2)

/-- Lake's view of the build's tree for a closure (`pos` gives each closure slot its place in import order): a child
is there when a closure row is below it, and a node's rows are the closure's, in import order, deduplicated as
`insertVal` does. -/
def lakeView (pos : Array (Option Nat)) : TView Row V where
  visible := anyRow fun r => (pos[r.slot]?.join).isSome
  vals rs :=
    let rs := rs.filterMap fun r => (pos[r.slot]?.join).map (·, r)
    let rs := rs.qsort fun a b => a.1 < b.1 || (a.1 == b.1 && a.2.seq < b.2.seq)
    rs.foldl (init := #[]) fun acc (_, r) => insertVal acc r.v

def plain : TView α α := { vals := id }

structure Count where
  full : Nat := 0
  maskedOk : Nat := 0
  maskedRefused : Nat := 0
  lake : Nat := 0
  lakeRefused : Nat := 0
  values : Nat := 0
  /-- Queries whose stock result holds two or more values, which a walk that keeps only the first misses (the G4
  mutant's detection power). -/
  multi : Nat := 0
  /-- Queries whose root key is `*`, which the walk refuses (the writer asks `whole`). -/
  rootStar : Nat := 0

def checkOne (isMatch : Bool) (d : DiscrTree V) (e : Expr) (seed : Nat) (c : Count) : MetaM Count := do
  let real ← if isMatch then d.getMatch e else d.getUnify e
  let t ← withReducible <| fullTree isMatch e true
  if let .node .star _ := t then return { c with rootStar := c.rootStar + 1 }
  let walk (q : RQuery) : Walk (Array V) := if isMatch then rMatch plain d q else rUnify plain d q
  let mut c := c
  match walk t.toQuery with
  | .ok r =>
    unless sameArr r real do throwError "full keys: {repr r} ≠ {repr real} for {e}"
    c := { c with full := c.full + 1, values := c.values + r.size, multi := c.multi + (if real.size ≥ 2 then 1 else 0) }
  | .error err => throwError "full keys refused: {err} for {e}"
  for i in [0:4] do
    let (mt, _) := (mask 4 t).run (seed.toUInt64 * 31 + i.toUInt64)
    match walk mt.toQuery with
    | .ok r =>
      unless sameArr r real do throwError "masked keys: {repr r} ≠ {repr real} for {e}"
      c := { c with maskedOk := c.maskedOk + 1 }
    | .error _ => c := { c with maskedRefused := c.maskedRefused + 1 }
  return c

def runA (isMatch : Bool) (seeds : Nat := 60) : MetaM Count := do
  let mut c : Count := {}
  for seed in [0:seeds] do
    let mods ← (Array.range 3).mapM fun i => genMod seed i 15
    let d := importTrie mods
    for j in [0:10] do
      let mvars ← if isMatch then pure #[] else mkMVars 2
      let (e, _) := (genExpr 3 mvars).run (seed.toUInt64 * 1000 + j.toUInt64)
      c ← checkOne isMatch d e (seed * 100 + j) c
  return c

def runB (isMatch : Bool) : MetaM Count := do
  let mut c : Count := {}
  for seed in [0:60] do
    let mods ← (Array.range 6).mapM fun i => genMod (seed + 500) i 10
    let tree := buildTree mods
    -- a closure: some of the modules, in an order of their own
    let ((order, _), _) := (do
      let mut order := #[]
      for i in [0:mods.size] do
        if (← rnd 3) != 0 then order := order.push i
      let mut shuffled := order
      for i in [0:shuffled.size] do
        let j ← rnd shuffled.size
        shuffled := shuffled.swapIfInBounds i j
      return (shuffled, ())).run (seed.toUInt64 + 77)
    let pos : Array (Option Nat) := (Array.range mods.size).map fun s => order.idxOf? s
    let own := importTrie (order.map (mods[·]!))
    let lake := lakeView pos
    for j in [0:10] do
      let mvars ← if isMatch then pure #[] else mkMVars 2
      let (e, _) := (genExpr 3 mvars).run (seed.toUInt64 * 1000 + j.toUInt64 + 3)
      let t ← withReducible <| fullTree isMatch e true
      if let .node .star _ := t then
        c := { c with rootStar := c.rootStar + 1 }
        continue
      for i in [0:3] do
        let q := if i == 0 then t.toQuery else ((mask 3 t).run (seed.toUInt64 * 13 + i.toUInt64)).1.toQuery
        let mine := if isMatch then rMatch plain own q else rUnify plain own q
        let theirs := if isMatch then rMatch lake tree q else rUnify lake tree q
        match mine, theirs with
        | .ok a, .ok b =>
          unless sameArr a b do throwError "closure tree: {repr b} ≠ own trie {repr a} for {e}"
          c := { c with lake := c.lake + 1, values := c.values + a.size }
        | .error _, .error _ => c := { c with lakeRefused := c.lakeRefused + 1 }
        | _, _ => throwError "one walk refused and the other did not for {e}"
  return c

def report (isMatch : Bool) (a b : Count) : MetaM String := do
  if a.multi == 0 || a.maskedOk == 0 || a.maskedRefused == 0 || b.lake == 0 || b.lakeRefused == 0 then
    throwError "UNKNOWN: a case class never occurred, so a check could not fail: {a.multi} {a.maskedOk} {a.maskedRefused} {b.lake} {b.lakeRefused}"
  return s!"{if isMatch then "match" else "unify"}: full {a.full} ({a.multi} with two or more values), masked ok " ++
    s!"{a.maskedOk}, masked refused {a.maskedRefused}, values {a.values}; closure tree agrees {b.lake}, both refused " ++
    s!"{b.lakeRefused}, values {b.values}; root * refused {a.rootStar + b.rootStar}"

#eval show MetaM Unit from do logInfo (← report true (← runA true) (← runB true))
#eval show MetaM Unit from do logInfo (← report false (← runA false) (← runB false))

/-! (C) The simp set's name facts. -/

/-- Definitions (which get `toUnfold` and `toUnfoldThms` rows), their equation theorems, and other theorems. As in Lean,
only a definition maps to theorems in `toUnfoldThms`, and those are its equations, which map to nothing, so
`eraseCore`'s cascade has no cycle. -/
def defs : Array Name := #[`d0, `d1, `d2]
def eqns : Array Name := #[`d0.eq_1, `d0.eq_2, `d1.eq_1, `d2.eq_1]
def names : Array Name := defs ++ eqns ++ #[`t0, `t1]

def dummyThm (o : Origin) : SimpTheorem :=
  { keys := #[.other], proof := mkConst o.key, origin := o, rfl := false }

def genEntry : Rand SimpEntry := do
  match ← rnd 6 with
  | 0 | 1 | 2 =>
    let n := names[← rnd names.size]!
    let post := (← rnd 2) == 0
    let inv := (← rnd 2) == 0
    return .thm (dummyThm (.decl n post inv))
  | 3 => return .thm (dummyThm (.other names[← rnd names.size]!))
  | 4 => return .toUnfold defs[← rnd defs.size]!
  | _ =>
    let d := defs[← rnd defs.size]!
    let k ← rnd 3
    let mut thms := #[]
    for _ in [0:k] do thms := thms.push eqns[← rnd eqns.size]!
    return .toUnfoldThms d thms

def entryNames : SimpEntry → Array Name
  | .thm t => #[t.origin.key]
  | .toUnfold n => #[n]
  | .toUnfoldThms n thms => #[n] ++ thms

/-- The names whose entries can change `n`'s facts: `n`, and every `d` whose `toUnfoldThms` row lists one of them
(`eraseCore (.decl d)` erases those). -/
partial def relevant (es : Array SimpEntry) (r : Array Name) : Array Name :=
  let more := es.filterMap fun
    | .toUnfoldThms d thms => if !r.contains d && thms.any r.contains then some d else none
    | _ => none
  if more.isEmpty then r else relevant es (r ++ more.toList.eraseDups.toArray)

def facts (d : SimpTheorems) (n : Name) : String :=
  let os := [Origin.decl n true false, .decl n true true, .other n]
  s!"{os.map fun o => (d.lemmaNames.contains o, d.erased.contains o)} {d.toUnfold.contains n} {d.toUnfoldThms.find? n}"

/-- For each name of each random entry sequence: whether the facts of the fold over the relevant entries equal the
whole fold's, and, as the check's control, whether the fold over the entries that mention the name itself (no
cascade) does. -/
def runC : Nat × Nat × Nat := Id.run do
  let mut checked := 0
  let mut bad := 0
  let mut controlBad := 0
  for seed in [0:400] do
    let (es, _) := ((Array.range 12).mapM fun _ => genEntry).run (seed.toUInt64 + 9000)
    let whole := es.foldl SimpTheorems.addSimpEntry {}
    for n in names do
      let foldOver (r : Array Name) := (es.filter fun e => (entryNames e).any r.contains).foldl SimpTheorems.addSimpEntry {}
      checked := checked + 1
      if facts whole n != facts (foldOver (relevant es #[n])) n then bad := bad + 1
      if facts whole n != facts (foldOver #[n]) n then controlBad := controlBad + 1
  return (checked, bad, controlBad)

#eval show MetaM Unit from do
  let (checked, bad, controlBad) := runC
  if bad != 0 then throwError "simp name facts: {bad} of {checked} differ"
  if controlBad == 0 then throwError "UNKNOWN: the control (no cascade) differs nowhere, so the check cannot fail"
  logInfo m!"simp name facts: {checked} checked, all equal; control without the cascade differs in {controlBad}"
