import Lean
open Lean Meta ModuleUsage

/-!
LINUX-4034's c-matcher: one generated test per keyed index of the finer usage keys (simp retrieval, with its two
tries, its prefixes and its stop points; instance unification; grind's symbol buckets).

Each case builds random trees of two extensions, runs random queries on them with the usage recorder on
(`Lean.enableUsageReads`), then adds, erases, reprioritizes and reorders random entries, in the queried tree and in the
others, past each query's stop point and where a query found nothing, and runs the index's own retrieval on the changed
trees. The rule under test must select, for the queries the recorder holds, each entry that the changed retrieval
returns, drops or reorders. The rule is a parameter: `GEN_RULE` names the rule under test (`real`, the default:
`Lean.ModuleUsage.treeSelected`, which Lake's decision and the usage writer call), and every case also runs the planted
wrong rules `P1` (each key position past a query's stop point a mismatch) and `P2` (nothing selected for a query that
found nothing), each of which must report a counterexample. The writer's own check (`treeSelfCheck`), called with `P1`
on a recorded query whose retrieval returned an entry `P1` misses, must write the read whole and name the miss.

`test.sh` runs the cases in chunks, one process each (the recorder keeps at most 100,000 queries a process), with
`GEN_INDEX` (`simp`, `inst` or `grind`), `GEN_SEED`, `GEN_START` and `GEN_COUNT`; each case's numbers come from the seed
and the case's number alone.
-/

axiom T : Type
structure Pr where
  fst : T
  snd : T
  fn : T → T
axiom pr : T → Pr
axiom c0 : T
axiom c1 : T
axiom c2 : T
axiom f : T → T → T
axiom g : T → T
axiom h : T → T → T → T
axiom k : Nat → T
axiom s : String → T
axiom F : Type → T
axiom G : (T → T) → T
axiom C : T → T → Prop
axiom D : T → Prop

namespace MatcherGen

/-! ## Random numbers -/

def mix64 (z : UInt64) : UInt64 :=
  let z := (z ^^^ (z >>> 30)) * 0xbf58476d1ce4e5b9
  let z := (z ^^^ (z >>> 27)) * 0x94d049bb133111eb
  z ^^^ (z >>> 31)

/-- The seed of case `i` of a run seeded `seed`. -/
def caseSeed (seed : UInt64) (i : Nat) : UInt64 := mix64 (seed ^^^ mix64 (i.toUInt64 + 1))

abbrev GenM := StateRefT UInt64 MetaM

def next : GenM UInt64 := do
  let s := (← get) + 0x9e3779b97f4a7c15
  set s
  return mix64 s

def rnd (n : Nat) : GenM Nat := do
  if n == 0 then return 0 else return (← next).toNat % n

def chance (num den : Nat) : GenM Bool := do return (← rnd den) < num

def pick {α : Type} [Inhabited α] (xs : Array α) : GenM α := do
  return xs[← rnd xs.size]!

/-! ## Terms: constants, literals, projections, arrows, `.other` keys and, in patterns, stars -/

def tT : Expr := mkConst ``T

def arrow (d b : Expr) : Expr := .forallE `x d b .default

/-- The arguments of `F`: arrows (key `→` with the domain's key), `Prop` (key `.other`) and a constant type. -/
def typeArgs : Array Expr :=
  #[arrow tT tT, arrow (mkConst ``Pr) tT, arrow (mkConst ``Nat) tT, mkSort .zero, tT, arrow (arrow tT tT) tT]

/-- A random term of type `T` below depth `d`; each position is a metavariable with chance `holes/16`. -/
partial def genT (d : Nat) (holes : Nat) : GenM Expr := do
  if holes > 0 && (← rnd 16) < holes then return ← mkFreshExprMVar tT
  match ← rnd (if d == 0 then 5 else 12) with
  | 0 => return mkConst ``c0
  | 1 => return mkConst ``c1
  | 2 => return mkConst ``c2
  | 3 => return mkApp (mkConst ``k) (mkNatLit (← rnd 3))
  | 4 => return mkApp (mkConst ``s) (mkStrLit (← pick #["a", "b"]))
  | 5 => return mkApp (mkConst ``g) (← genT (d - 1) holes)
  | 6 => return mkApp2 (mkConst ``f) (← genT (d - 1) holes) (← genT (d - 1) holes)
  | 7 => return mkApp3 (mkConst ``h) (← genT (d - 1) holes) (← genT (d - 1) holes) (← genT (d - 1) holes)
  | 8 => return .proj ``Pr (← rnd 2) (mkApp (mkConst ``pr) (← genT (d - 1) holes))
  | 9 => return mkApp (.proj ``Pr 2 (mkApp (mkConst ``pr) (← genT (d - 1) holes))) (← genT (d - 1) holes)
  | 10 => return mkApp (mkConst ``F) (← pick typeArgs)
  | _ => return mkApp (mkConst ``G) (.lam `x tT (mkApp2 (mkConst ``f) (.bvar 0) (.bvar 0)) .default)

/-- A term of 15 keys, more than the recorder's 12 known keys of a query: its query is truncated. -/
def deepTerm : Expr := Id.run do
  let mut e := mkApp2 (mkConst ``f) (mkConst ``c0) (mkConst ``c1)
  for _ in [0:6] do
    e := mkApp2 (mkConst ``f) e (mkConst ``c1)
  return e

/-- `e` with each subterm below the root replaced, with chance `star/16`, by a fresh metavariable of its type, and of
the rest of type `T`, with chance `chg/16`, by a random term. Literals, binders and types are kept whole. -/
partial def generalize (e : Expr) (star chg : Nat) (root : Bool := true) : GenM Expr := do
  unless root do
    let r ← rnd 16
    if r < star then return ← mkFreshExprMVar (← inferType e)
    if r < star + chg && (← inferType e) == tT then return ← genT 1 0
  if e.isAppOf ``OfNat.ofNat then return e
  match e with
  | .app .. =>
    let args ← e.getAppArgs.mapM (generalize · star chg false)
    let fn ← match e.getAppFn with
      | .proj sn i b => pure (Expr.proj sn i (← generalize b star chg false))
      | fn => pure fn
    return mkAppN fn args
  | .proj sn i b => return .proj sn i (← generalize b star chg false)
  | _ => return e

/-- A pattern from the query `q`: itself, a generalization (stars and changed subterms past its root), or a prefix of
its application (what `getMatchWithExtra` also looks up). -/
def derive (q : Expr) : GenM Expr := do
  match ← rnd 10 with
  | 0 => return q
  | 1 | 2 =>
    let n := q.getAppNumArgs
    if n == 0 || q.getAppFn.isProj then generalize q 3 2 else
    let keep := n - 1 - (← rnd n)
    generalize (mkAppN q.getAppFn (q.getAppArgs.extract 0 keep)) 3 1
  | _ => generalize q 4 3

/-! ## Keys -/

/-- The name of entry `id` of case `case`. -/
def entName (case id : Nat) : Name := .num (.num `MatcherGen.e case) id

def idOfName : Name → Nat
  | .num _ i => i
  | _ => 0

def keyStr : DiscrTree.Key → String
  | .const n a => s!"{n}/{a}"
  | .fvar _ a => s!"fvar/{a}"
  | .lit (.natVal n) => s!"{n}"
  | .lit (.strVal v) => s!"{repr v}"
  | .star => "*"
  | .other => "◾"
  | .arrow => "→"
  | .proj sn i a => s!"{sn}.{i}/{a}"

def keysStr (ks : Array DiscrTree.Key) : String := " ".intercalate (ks.map keyStr).toList

def wordsStr (ws : Array UInt64) : String :=
  " ".intercalate (ws.map fun w =>
    if w == treeUnknown then "?" else if w == treeTruncated then "…" else if w == treeStar then "*"
    else String.ofList (Nat.toDigits 16 w.toNat)).toList

/-- A recorder row `[tree, kind, words...]` as `kind: words`. -/
def rowStr (row : Array UInt64) : String :=
  let k := row[1]?.getD 0xff
  let kind := if k == 0 then "strict" else if k == 1 then "unify" else if k == 2 then "bucket"
    else if k == 3 then "returned" else "?"
  s!"{kind}: {wordsStr (row.extract 2)}"

/-- The keys an indexed extension's registration gives an exported entry (`IndexedExtension.keys`, the usage writer's
export). -/
unsafe def keysOfUnsafe {α : Type} (ix : IndexedExtension) (a : ScopedEnvExtension.Entry α) : Option TreeEntryKeys :=
  ix.keys (unsafeCast a)

@[implemented_by keysOfUnsafe]
opaque keysOf {α : Type} (ix : IndexedExtension) (a : ScopedEnvExtension.Entry α) : Option TreeEntryKeys

def treeEntryOf (k : TreeEntryKeys) : TreeEntry :=
  { bucket := k.bucket, path := k.path, names := k.names, tree := k.tree, digest := default }

/-- The registration of the indexed extension `n`. -/
def registered (n : Name) : MetaM IndexedExtension := do
  match (← indexedExtensions)[n]? with
  | some (some ix) => return ix
  | _ => throwError "{n} is no indexed extension registered once"

/-! ## Cases -/

/-- One retrieval of a case: of trie `trie` of the case's extension `ext`, recorded on tree `tree` (simp, instances),
or of the grind symbol `sym`; the entry ids it returned on the trees as built (`r0`) and as changed (`r1`), in order. -/
structure Call where
  ext : Nat
  trie : UInt64
  tree : UInt64 := 0
  sym : Name := .anonymous
  query : Expr := default
  liberal : Bool := false
  r0 : Array Nat := #[]
  r1 : Array Nat := #[]
  deriving Inhabited

def Call.found (c : Call) : Bool := !c.r0.isEmpty

structure CaseData where
  index : Nat
  exts : Array Name
  kind : TreeKind
  calls : Array Call
  /-- Each entry of the trees as built and as changed, as the usage writer exports it, by id. -/
  te0 : Std.HashMap Nat TreeEntry
  te1 : Std.HashMap Nat TreeEntry
  /-- The entries as built, in order, each with its extension: the closure the writer's check reads. -/
  ents0 : Array (Nat × Nat)
  /-- Each entry's keys (simp, instances) or symbols (grind), to print. -/
  desc : Std.HashMap Nat String
  keys : Std.HashMap Nat (Array DiscrTree.Key) := {}
  /-- The recorder's rows of each call's tree (`Lean.usageTreeQueries`), set once the chunk's cases ran. -/
  rows : Array (Array (Array UInt64)) := #[]
  /-- Grind: the hashes of the case's symbols that the recorder holds (`Lean.usageTreeNames 1`). -/
  syms : Array UInt64 := #[]
  deriving Inhabited

/-- The queries of the calls `keep` selects, as the usage writer records them (`TreeQuerySet.ofRecorded` over the rows
of each trie, and the grind symbols found). -/
def CaseData.queries (cd : CaseData) (keep : Call → Bool) : TreeQueries := Id.run do
  let mut groups : Std.HashMap (Nat × UInt64) (Array (Array UInt64)) := {}
  let mut syms : Array UInt64 := #[]
  for h : j in [0:cd.calls.size] do
    let c := cd.calls[j]
    unless keep c do continue
    if cd.kind == .symbols then
      if cd.syms.contains (hash c.sym) then syms := syms.push (hash c.sym)
    else
      groups := groups.insert (c.ext, c.trie) ((groups.getD (c.ext, c.trie) #[]) ++ cd.rows[j]!)
  let trees := groups.toArray.map fun ((e, t), rows) => (TreeQuerySet.ofRecorded cd.exts[e]! t rows).1
  return { trees := trees.qsort fun a b => Name.quickLt a.ext b.ext || (a.ext == b.ext && a.trie < b.trie)
           symbols := syms.qsort (· < ·) |>.eraseReps }

/-- Whether `q` reads back from the JSON the `.usage` records it as. -/
def roundTrips (q : TreeQueries) : Bool :=
  match Json.parse (treeQueriesJsonInto "" q) with
  | .ok j => match TreeQueries.ofJson? j with
    | .ok q' => q' == q
    | .error _ => false
  | .error _ => false

/-! ## The rules -/

/-- A rule: for a case and one of its extensions, which entries the case's recorded queries select. -/
abbrev Rule := CaseData → Nat → TreeEntry → Bool

/-- The rule: `treeSelected`, as Lake's decision calls it. -/
def realRule : Rule := fun cd ei =>
  let idx := (cd.queries fun _ => true).indexFor cd.exts[ei]!
  fun e => treeSelected idx cd.kind e

/-- `treeVisited` with each key position past the query's stop point (unknown, truncated, past its end, a subtree it
does not show) a mismatch. -/
def p1Visited (unify : Bool) (p q : Array UInt64) : Nat :=
  go 1 1 (p.size + q.size + 1)
where
  go (i j : Nat) : Nat → Nat
    | 0 => i
    | fuel + 1 =>
      match p[i]? with
      | none => p.size
      | some key =>
        if key == treeStar then
          match treeSkip q j with
          | some j' => go (i + 1) j' fuel
          | none => i
        else match q[j]? with
          | none => i
          | some c =>
            if c == treeUnknown || c == treeTruncated then i
            else if unify && c == treeStar then
              match treeSkip p i with
              | some i' => go i' (j + 1) fuel
              | none => i
            else if key == c then go (i + 1) (j + 1) fuel
            else i

/-- Planted rule P1, as `treeSelectedByQueries` but every key position past a query's stop point a mismatch: a
root-bucket read selects only the entries of its bucket with no key past the root, and a grind theorem only once each
of its symbols was found. -/
def p1ByQueries (idx : TreeQueryIndex) (kind : TreeKind) (e : TreeEntry) : Bool :=
  if e.bucket == treeNoBucket then false else
  match kind with
  | .strict | .unify =>
    match idx.tries[e.tree]? with
    | none => false
    | some t =>
      (e.bucket == treeStar && t.any) || t.unifyAll || (t.buckets.contains e.bucket && e.path.size ≤ 1) ||
        (t.strictByRoot.getD e.bucket #[]).any (p1Visited false e.path · == e.path.size) ||
        (t.unifyByRoot.getD e.bucket #[]).any (p1Visited true e.path · == e.path.size)
  | .symbols => idx.symbols.contains e.bucket && e.path.all idx.symbols.contains

def p1Rule : Rule := fun cd ei =>
  let idx := (cd.queries fun _ => true).indexFor cd.exts[ei]!
  fun e => e.names.any idx.names.contains || p1ByQueries idx cd.kind e

/-- Planted rule P2: the rule, with the queries of each call that found nothing left out. -/
def p2Rule : Rule := fun cd ei =>
  let idx := (cd.queries (·.found)).indexFor cd.exts[ei]!
  fun e => treeSelected idx cd.kind e

def rules : Array (String × Rule) := #[("real", realRule), ("P1", p1Rule), ("P2", p2Rule)]

/-! ## The check -/

structure Cx where
  rule : String
  case : Nat
  call : Nat
  id : Nat
  change : String

def dedup (xs : Array Nat) : Array Nat :=
  xs.foldl (init := #[]) fun acc x => if acc.contains x then acc else acc.push x

/-- How the changed retrieval of `c` differs at entry `id`: it returns it new, drops it, moves it among the entries
both retrievals return, or keeps it. -/
def classify (c : Call) (id : Nat) : String :=
  let in0 := c.r0.contains id
  let in1 := c.r1.contains id
  if in1 && !in0 then "returns" else if in0 && !in1 then "drops" else
  let a := dedup (c.r0.filter c.r1.contains)
  let b := dedup (c.r1.filter c.r0.contains)
  if a.idxOf? id == b.idxOf? id then "keeps" else "reorders"

/-- Each entry a retrieval of `cd` returned before or after the change that `rule` does not select. -/
def checkCase (name : String) (rule : Rule) (cd : CaseData) : Array Cx := Id.run do
  let sels := (Array.range cd.exts.size).map (rule cd)
  let mut out := #[]
  for h : j in [0:cd.calls.size] do
    let c := cd.calls[j]
    let sel := sels[c.ext]!
    for id in dedup (c.r0 ++ c.r1) do
      let e? := if c.r1.contains id then cd.te1[id]? else cd.te0[id]?
      let ok := match e? with
        | some e => sel e
        | none => false
      unless ok do
        out := out.push { rule := name, case := cd.index, call := j, id, change := classify c id }
  return out

def Cx.show (x : Cx) (seed : UInt64) (cd : CaseData) : MetaM String := do
  let c := cd.calls[x.call]!
  let q ← if cd.kind == .symbols then pure s!"{c.sym}" else do pure (toString (← ppExpr c.query))
  let recorded := if cd.kind == .symbols then "" else
    " recorded=[" ++ "; ".intercalate ((cd.rows[x.call]!).toList.map rowStr) ++ "]"
  return s!"cx {x.rule} seed={seed} case={x.case} call={x.call} tree={cd.exts[c.ext]!}/{c.trie}" ++
    s!"{if c.liberal then " liberal" else ""} change={x.change} entry=e{x.id} keys=[{cd.desc.getD x.id "?"}]" ++
    s!" query={q}{recorded} r0={c.r0} r1={c.r1}"

/-! ## The changes -/

inductive Op where
  | add | erase | reprio | move | dupkey

def pickOp : GenM Op := do
  match ← rnd 7 with
  | 0 | 1 => return .add
  | 2 => return .erase
  | 3 => return .reprio
  | 4 => return .move
  | _ => return .dupkey

def prios : Array Nat := #[500, 1000, 1500]

/-! ## simp: `getMatchWithExtra` and `getMatchLiberal` on a simp set's `pre` and `post` tries, as `rewrite?` calls them -/

def simpExts : Array Name := #[`Lean.Meta.simpExtension, `Lean.Meta.sevalSimpExtension]

structure SEnt where
  id : Nat
  ext : Nat
  type : Expr
  thm : SimpTheorem
  deriving Inhabited

/-- A global simp lemma of type `type` named for entry `id` of case `case`: the axiom is added, and its simp theorem
made as `@[simp]` makes it (`mkSimpTheoremFromConst`, which computes its keys). -/
def mkSimpEntOf (case id ext : Nat) (type : Expr) (post : Bool) (prio : Nat) : MetaM SEnt := do
  let name := entName case id
  addDecl (.axiomDecl { name, levelParams := [], type, isUnsafe := false })
  let some thm := (← mkSimpTheoremFromConst name (post := post) (prio := prio))[0]?
    | throwError "no simp theorem for {type}"
  return { id, ext, type, thm }

/-- The simp lemma `∀ xs, pat = pat`, its variables the metavariables of `pat` (`∀ x, x = c0` for a pattern `?x`, a
star at the root, as simp refuses `x = x`). -/
def mkSimpEnt (case id ext : Nat) (pat : Expr) (post : Bool) (prio : Nat) : MetaM SEnt := do
  let r ← abstractMVars pat
  let type ← lambdaTelescope r.expr fun xs b => do mkForallFVars xs (← mkEq b (if b.isFVar then mkConst ``c0 else b))
  mkSimpEntOf case id ext type post prio

def simpBuild (ents : Array SEnt) (ext : Nat) : SimpTheorems :=
  ents.foldl (init := {}) fun d e => if e.ext == ext then d.addSimpTheorem e.thm else d

/-- The candidates `rewrite?` tries for `c` on its trie, in its order, recorded on `tree` (`0`: nothing recorded). -/
def simpRetrieve (d : SimpTheorems) (c : Call) (tree : UInt64) : Simp.SimpM (Array Nat) := do
  let s := if c.trie == 1 then d.post else d.pre
  if c.liberal then
    let (cands, _) ← Simp.withSimpIndexConfig <| s.getMatchLiberalIn c.query tree
    let cands := if tree == 0 then cands else cands.foldl (fun cs t => noteTreeReturned tree t.origin.key cs) cands
    let cands := cands.insertionSort fun e₁ e₂ => e₁.priority > e₂.priority
    return cands.map (idOfName ·.origin.key)
  else
    let cands ← Simp.withSimpIndexConfig <| s.getMatchWithExtraIn c.query tree
    let cands := if tree == 0 then cands else cands.foldl (fun cs t => noteTreeReturned tree t.1.origin.key cs) cands
    let cands := cands.insertionSort fun e₁ e₂ => e₁.1.priority > e₂.1.priority
    return cands.map (idOfName ·.1.origin.key)

def simpTarget (calls : Array Call) (bias : Nat) : GenM (Nat × Bool × Expr) := do
  if (← rnd 10) < bias then
    let c ← pick calls
    return (c.ext, c.trie == 1, ← derive c.query)
  return (← rnd 2, ← chance 1 2, ← genT (1 + (← rnd 2)) 4)

def simpCase (seed : UInt64) (i : Nat) (ixs : Array IndexedExtension) (fixed : Bool := false) : MetaM CaseData := do
  let ctx ← Simp.mkContext
  let go : GenM (Array Call × Array SEnt × Array SEnt) := do
    let mut calls : Array Call := #[]
    let mut ents : Array SEnt := #[]
    let mut nextId := 1
    if fixed then
      calls := #[{ ext := 0, trie := 1, tree := usageTreeId ((← next) ||| 1) 1, query := deepTerm }]
      ents := #[← mkSimpEnt i 1 0 deepTerm true 1000]
      return (calls, ents, ents)
    for _ in [0:1 + (← rnd 3)] do
      let q ← if (← chance 1 24) then pure deepTerm else genT (2 + (← rnd 2)) 1
      let trie := (← rnd 2).toUInt64
      calls := calls.push { ext := ← rnd 2, trie, tree := usageTreeId ((← next) ||| 1) trie, query := q,
                            liberal := ← chance 1 12 }
    -- a query of more keys than the recorder keeps finds its entry now and then, so the walk computes them all
    for c in calls do
      if c.query == deepTerm && (← chance 1 2) then
        ents := ents.push (← mkSimpEnt i nextId c.ext c.query (c.trie == 1) (← pick prios))
        nextId := nextId + 1
    for _ in [0:← rnd 9] do
      let (ext, post, pat) ← simpTarget calls 5
      ents := ents.push (← mkSimpEnt i nextId ext pat post (← pick prios))
      nextId := nextId + 1
    let ents0 := ents
    for _ in [0:1 + (← rnd 5)] do
      match ← pickOp with
      | .add =>
        let (ext, post, pat) ← simpTarget calls 7
        ents := ents.push (← mkSimpEnt i nextId ext pat post (← pick prios))
        nextId := nextId + 1
      | .erase => if !ents.isEmpty then ents := ents.eraseIdx! (← rnd ents.size)
      | .reprio =>
        if !ents.isEmpty then
          let j ← rnd ents.size
          let e := ents[j]!
          let p ← pick (prios.filter (· != e.thm.priority))
          ents := ents.set! j { e with thm := { e.thm with priority := p } }
      | .move =>
        if !ents.isEmpty then
          let j ← rnd ents.size
          ents := (ents.eraseIdx! j).push ents[j]!
      | .dupkey =>
        if !ents.isEmpty then
          let e ← pick ents
          ents := ents.push (← mkSimpEntOf i nextId e.ext e.type e.thm.post (← pick prios))
          nextId := nextId + 1
    return (calls, ents0, ents)
  let ((calls, ents0, ents1), _) ← (go.run (caseSeed seed i))
  let built0 := (Array.range simpExts.size).map (simpBuild ents0)
  let built1 := (Array.range simpExts.size).map (simpBuild ents1)
  let (calls, _) ← Simp.SimpM.run ctx {} {} do
    let mut out := #[]
    for c in calls do
      let r0 ← simpRetrieve built0[c.ext]! c c.tree
      let r1 ← simpRetrieve built1[c.ext]! c 0
      out := out.push { c with r0, r1 }
    return out
  let te (es : Array SEnt) : Std.HashMap Nat TreeEntry := es.foldl (init := {}) fun m e =>
    match keysOf ixs[e.ext]! (.global (SimpEntry.thm e.thm)) with
    | some k => m.insert e.id (treeEntryOf k)
    | none => m
  let all := ents0 ++ ents1
  return { index := i, exts := simpExts, kind := ixs[0]!.kind, calls, te0 := te ents0, te1 := te ents1
           ents0 := ents0.map fun e => (e.id, e.ext)
           desc := all.foldl (init := {}) fun m e =>
             m.insert e.id s!"{keysStr e.thm.keys}{if e.thm.post then "" else " (pre)"} prio {e.thm.priority}"
           keys := all.foldl (init := {}) fun m e => m.insert e.id e.thm.keys }

/-! ## inst: `getUnify` on the instance table, as `getInstances` calls it -/

def instExts : Array Name := #[`Lean.Meta.instanceExtension, `MatcherGen.otherInstances]

structure IEnt where
  id : Nat
  ext : Nat
  entry : InstanceEntry
  deriving Inhabited

/-- The keys of an instance of type `∀ xs, pat` (`mkInstanceKey`). -/
def instKeys (pat : Expr) : MetaM (Array InstanceKey) := do
  let r ← abstractMVars pat
  let ty ← lambdaTelescope r.expr fun xs b => mkForallFVars xs b
  withNewMCtxDepth do
    let (_, _, type) ← forallMetaTelescopeReducing ty
    DiscrTree.mkPath type

def mkIEnt (case id ext : Nat) (pat : Expr) (prio : Nat) : MetaM IEnt := do
  return { id, ext, entry := { keys := ← instKeys pat, val := mkConst (entName case id), priority := prio
                               globalName? := some (entName case id), synthOrder := #[], attrKind := .global } }

def instBuild (ents : Array IEnt) (ext : Nat) : Instances :=
  ents.foldl (init := {}) fun d e => if e.ext == ext then addInstanceEntry d e.entry else d

/-- Synthesis's configuration (`synthInstanceConfig`), under which `getInstances` runs. -/
def withSynthConfig {α : Type} (x : MetaM α) : MetaM α :=
  withConfig (fun c => { c with isDefEqStuckEx := true, transparency := .instances, foApprox := true,
                                ctxApprox := true, constApprox := false, univApprox := false }) x

/-- The instances `getInstances` tries for `c`, in its order, recorded on `tree` (`0`: nothing recorded). -/
def instRetrieve (d : Instances) (c : Call) (tree : UInt64) : MetaM (Array Nat) := do
  let result ← withSynthConfig <| d.discrTree.getUnifyIn c.query tree
  let result := if tree == 0 then result else result.foldl (fun cs e =>
    match e.globalName? with
    | some n => noteTreeReturned tree n cs
    | none => cs) result
  let result := result.insertionSort fun e₁ e₂ => e₁.priority < e₂.priority
  return result.map (idOfName ·.val.constName!)

/-- A class application `C a b` or `D a`, its arguments with metavariables (chance `holes/16`). -/
def genClass (d holes : Nat) : GenM Expr := do
  if ← chance 1 5 then return mkApp (mkConst ``D) (← genT d holes)
  return mkApp2 (mkConst ``C) (← genT d holes) (← genT d holes)

def instTarget (calls : Array Call) (bias : Nat) : GenM (Nat × Expr) := do
  if (← rnd 10) < bias then
    let c ← pick calls
    return (c.ext, ← generalize c.query (← pick #[0, 2, 4]) 3)
  return (← rnd 2, ← genClass (1 + (← rnd 2)) 4)

def instCase (seed : UInt64) (i : Nat) (ixs : Array IndexedExtension) (fixed : Bool := false) : MetaM CaseData := do
  let go : GenM (Array Call × Array IEnt × Array IEnt) := do
    let mut calls : Array Call := #[]
    let mut ents : Array IEnt := #[]
    let mut nextId := 1
    if fixed then
      let q := mkApp2 (mkConst ``C) deepTerm (mkConst ``c0)
      calls := #[{ ext := 0, trie := 0, tree := usageTreeId ((← next) ||| 1) 0, query := q }]
      ents := #[← mkIEnt i 1 0 q 1000]
      return (calls, ents, ents)
    for _ in [0:1 + (← rnd 3)] do
      let q ← if (← chance 1 24) then pure (mkApp2 (mkConst ``C) deepTerm (← genT 1 4))
        else genClass (1 + (← rnd 2)) 4
      calls := calls.push { ext := ← rnd 2, trie := 0, tree := usageTreeId ((← next) ||| 1) 0, query := q }
    -- a query of more keys than the recorder keeps finds its entry now and then, so the walk computes them all
    for c in calls do
      if c.query.getAppArgs[0]? == some deepTerm && (← chance 1 2) then
        ents := ents.push (← mkIEnt i nextId c.ext c.query (← pick prios))
        nextId := nextId + 1
    for _ in [0:← rnd 9] do
      let (ext, pat) ← instTarget calls 5
      ents := ents.push (← mkIEnt i nextId ext pat (← pick prios))
      nextId := nextId + 1
    let ents0 := ents
    for _ in [0:1 + (← rnd 5)] do
      match ← pickOp with
      | .add =>
        let (ext, pat) ← instTarget calls 7
        ents := ents.push (← mkIEnt i nextId ext pat (← pick prios))
        nextId := nextId + 1
      | .erase => if !ents.isEmpty then ents := ents.eraseIdx! (← rnd ents.size)
      | .reprio =>
        if !ents.isEmpty then
          let j ← rnd ents.size
          let e := ents[j]!
          let p ← pick (prios.filter (· != e.entry.priority))
          ents := ents.set! j { e with entry := { e.entry with priority := p } }
      | .move =>
        if !ents.isEmpty then
          let j ← rnd ents.size
          ents := (ents.eraseIdx! j).push ents[j]!
      | .dupkey =>
        if !ents.isEmpty then
          let e ← pick ents
          let entry := { e.entry with val := mkConst (entName i nextId), globalName? := some (entName i nextId) }
          ents := ents.push { e with id := nextId, entry }
          nextId := nextId + 1
    return (calls, ents0, ents)
  let ((calls, ents0, ents1), _) ← (go.run (caseSeed seed i))
  let built0 := (Array.range instExts.size).map (instBuild ents0)
  let built1 := (Array.range instExts.size).map (instBuild ents1)
  let mut out := #[]
  for c in calls do
    let r0 ← instRetrieve built0[c.ext]! c c.tree
    let r1 ← instRetrieve built1[c.ext]! c 0
    out := out.push { c with r0, r1 }
  let te (es : Array IEnt) : Std.HashMap Nat TreeEntry := es.foldl (init := {}) fun m e =>
    match keysOf ixs[e.ext]! (.global e.entry) with
    | some k => m.insert e.id (treeEntryOf k)
    | none => m
  let all := ents0 ++ ents1
  return { index := i, exts := instExts, kind := ixs[0]!.kind, calls := out, te0 := te ents0, te1 := te ents1
           ents0 := ents0.map fun e => (e.id, e.ext)
           desc := all.foldl (init := {}) fun m e => m.insert e.id s!"{keysStr e.entry.keys} prio {e.entry.priority}"
           keys := all.foldl (init := {}) fun m e => m.insert e.id e.entry.keys }

/-! ## grind: `TheoremsArray.retrieve?` on each extension's E-matching and injectivity theorems, as
`activateTheoremsCore` calls it -/

def grindExts : Array Name := #[`Lean.Meta.Grind.grindExt, `Lean.Meta.Grind.liaExt]

structure GEnt where
  id : Nat
  ext : Nat
  inj : Bool
  syms : List Name
  deriving Inhabited

def GEnt.ematch (e : GEnt) : Grind.EMatchTheorem :=
  { (default : Grind.EMatchTheorem) with
    proof := mkConst (entName 0 e.id), symbols := e.syms.map .const, origin := .decl (entName 0 e.id) }

def GEnt.injThm (e : GEnt) : Grind.InjectiveTheorem :=
  { levelParams := #[], proof := mkConst (entName 0 e.id), symbols := e.syms.map .const,
    origin := .decl (entName 0 e.id) }

def grindBuild (ents : Array GEnt) : Grind.TheoremsArray Grind.EMatchTheorem × Grind.TheoremsArray Grind.InjectiveTheorem :=
  let one (ext : Nat) :=
    ents.foldl (init := (({} : Grind.Theorems Grind.EMatchTheorem), ({} : Grind.Theorems Grind.InjectiveTheorem)))
      fun (em, ij) e =>
        if e.ext != ext then (em, ij) else if e.inj then (em, ij.insert e.injThm) else (em.insert e.ematch, ij)
  let ts := (Array.range grindExts.size).map one
  (ts.map (·.1), ts.map (·.2))

/-- Grind's activation of the symbols `seq` in order (`activateTheoremsCore`): each found symbol's theorems are retrieved
(`TheoremsArray.retrieve?`, which records the symbol), and those with symbols not yet found are filed again under the
next one. The entry ids each retrieval returned. -/
def grindActivate (ents : Array GEnt) (seq : Array Name) : Array (Array Nat) := Id.run do
  let (em₀, ij₀) := grindBuild ents
  let mut em := em₀
  let mut ij := ij₀
  let mut found : Std.HashSet HeadIndex := {}
  let mut out := #[]
  for sym in seq do
    found := found.insert (.const sym)
    let mut got := #[]
    if let some (thms, s) := em.retrieve? sym then
      em := s
      for thm in thms do
        got := got.push (idOfName thm.origin.key)
        let rest := thm.symbols.filter fun x => !found.contains x
        unless rest.isEmpty do em := em.insert { thm with symbols := rest }
    if let some (thms, s) := ij.retrieve? sym then
      ij := s
      for thm in thms do
        got := got.push (idOfName thm.origin.key)
        let rest := thm.symbols.filter fun x => !found.contains x
        unless rest.isEmpty do ij := ij.insert { thm with symbols := rest }
    out := out.push got
  return out

def grindCase (seed : UInt64) (i : Nat) (ixs : Array IndexedExtension) : MetaM CaseData := do
  let pool : Array Name := (Array.range 8).map fun j => .num `MatcherGen.sym (i * 8 + j)
  let go : GenM (Array Name × Array GEnt × Array GEnt) := do
    let seq ← (Array.range (1 + (← rnd 4))).mapM fun _ => pick pool
    let mut nextId := 1
    let genSyms (first : Name) : GenM (List Name) := do
      let mut out := [first]
      for _ in [0:← rnd 3] do
        let x ← pick pool
        unless out.contains x do out := out ++ [x]
      return out
    let target (bias : Nat) : GenM (List Name) := do
      genSyms (← if (← rnd 10) < bias then pick seq else pick pool)
    let mut ents : Array GEnt := #[]
    for _ in [0:← rnd 9] do
      ents := ents.push { id := nextId, ext := ← rnd 2, inj := ← chance 1 4, syms := ← target 5 }
      nextId := nextId + 1
    let ents0 := ents
    for _ in [0:1 + (← rnd 5)] do
      match ← pickOp with
      | .add =>
        ents := ents.push { id := nextId, ext := ← rnd 2, inj := ← chance 1 4, syms := ← target 7 }
        nextId := nextId + 1
      | .erase => if !ents.isEmpty then ents := ents.eraseIdx! (← rnd ents.size)
      | .reprio =>
        -- grind theorems have no priority: the same theorem, filed under the same symbol, with other symbols after it
        if !ents.isEmpty then
          let j ← rnd ents.size
          let e := ents[j]!
          ents := ents.set! j { e with syms := ← genSyms e.syms.head! }
      | .move =>
        if !ents.isEmpty then
          let j ← rnd ents.size
          ents := (ents.eraseIdx! j).push ents[j]!
      | .dupkey =>
        if !ents.isEmpty then
          let e ← pick ents
          ents := ents.push { e with id := nextId }
          nextId := nextId + 1
    return (seq, ents0, ents)
  let ((seq, ents0, ents1), _) ← (go.run (caseSeed seed i))
  let r0 := grindActivate ents0 seq
  let r1 := grindActivate ents1 seq
  let calls := (Array.range seq.size).map fun j => { ext := 0, trie := 0, sym := seq[j]!, r0 := r0[j]!, r1 := r1[j]! }
  let te (es : Array GEnt) : Std.HashMap Nat TreeEntry := es.foldl (init := {}) fun m e =>
    let entry : Grind.Entry := if e.inj then .inj e.injThm else .ematch e.ematch
    match keysOf ixs[e.ext]! (.global entry) with
    | some k => m.insert e.id (treeEntryOf k)
    | none => m
  let all := ents0 ++ ents1
  return { index := i, exts := grindExts, kind := ixs[0]!.kind, calls, te0 := te ents0, te1 := te ents1
           ents0 := ents0.map fun e => (e.id, e.ext)
           desc := all.foldl (init := {}) fun m e =>
             m.insert e.id s!"{" ".intercalate (e.syms.map toString)}{if e.inj then " (inj)" else ""}" }

/-! ## The writer's own check -/

/-- The usage writer's self-check (`treeSelfCheck`) of `rule` over case `cd`: its entries as built, as two modules'
exports, with the queries and returned entries the recorder holds for each trie. -/
def writerCheck (cd : CaseData) (ixs : Array IndexedExtension) (rule : TreeQueryIndex → TreeKind → TreeEntry → Bool) :
    TreeSelfCheck := Id.run do
  let queries := cd.queries fun _ => true
  let mut sets := #[]
  for h : ei in [0:cd.exts.size] do
    let ix : IndexedExtension := { ixs[ei]! with name := cd.exts[ei] }
    for trie in ix.tries do
      let rows := (Array.range cd.calls.size).foldl (init := #[]) fun acc j =>
        let c := cd.calls[j]!
        if c.ext == ei && c.trie == trie then acc ++ cd.rows[j]! else acc
      let (set, returned) := TreeQuerySet.ofRecorded ix.name trie rows
      sets := sets.push (ix, trie, set, returned)
  let modules : Array Name := #[`MatcherGen.M0, `MatcherGen.M1]
  let imported := (Array.range modules.size).map fun mi =>
    (modules[mi]!, ({ extTrees := (Array.range cd.exts.size).map fun ei =>
        { ext := cd.exts[ei]!, kind := cd.kind
          entries := cd.ents0.filterMap fun (id, e) =>
            if e == ei && id % modules.size == mi then cd.te0[id]? else none } } : ImportReadDigests))
  let keyed₀ := (Array.range cd.exts.size).map fun ei => { ixs[ei]! with name := cd.exts[ei]! }
  return treeSelfCheck rule sets queries imported keyed₀ #[]

def selfCheckStr (r : TreeSelfCheck) : String :=
  s!"uncovered={arrayJsonInto "" r.uncovered treeUncoveredJsonInto} whole={arrayJsonInto "" r.whole treeWholeJsonInto}" ++
    s!" keyed=[{", ".intercalate (r.keyed.map (toString ·.name)).toList}] states=[{", ".intercalate (r.states.map toString).toList}]"

/-- Whether the self-check of `P1` on `cd`, whose retrieval returned the entries `missed` that `P1` does not select,
wrote each such read whole and named the miss, and the real rule's wrote nothing: each extension with a missed entry is
listed in `uncovered` with the module of each missed entry, its trie and the rule of its key, is no longer read by key,
and is read whole with `self-check-miss` unless its readers' class reads stand for it (`classReads`, instances). -/
def writerCheckOk (cd : CaseData) (ixs : Array IndexedExtension) (missed : Array (Nat × Call)) :
    Bool × TreeSelfCheck × TreeSelfCheck :=
  let p1 := writerCheck cd ixs p1ByQueries
  let real := writerCheck cd ixs treeSelectedByQueries
  let named := missed.all fun (id, c) =>
    let ext := cd.exts[c.ext]!
    let module : Name := if id % 2 == 0 then `MatcherGen.M0 else `MatcherGen.M1
    p1.uncovered.any (fun u => u.rule == cd.kind.key.name && u.module == module && u.ext == ext && u.trie == c.trie) &&
      !p1.keyed.any (·.name == ext) &&
      (if ixs[c.ext]!.classReads then !p1.states.contains ext
       else p1.states.contains ext &&
         p1.whole.any fun (n, cause) => n == ext && cause.name == WholeCause.selfCheckMiss.name)
  (!missed.isEmpty && named && real.uncovered.isEmpty && real.keyed.size == cd.exts.size, p1, real)

/-- The entries a call's retrieval returned on the trees as built that `P1` does not select. -/
def p1Missed (cd : CaseData) : Array (Nat × Call) := Id.run do
  let sels := (Array.range cd.exts.size).map (p1Rule cd)
  let mut out := #[]
  for c in cd.calls do
    for id in dedup c.r0 do
      if let some e := cd.te0[id]? then
        unless sels[c.ext]! e do out := out.push (id, c)
  return out

/-! ## A chunk of cases -/

/-- Coverage: the keys of the entries the check reads and of the recorded queries, and how the changes moved them. -/
def coverage (cases : Array CaseData) : String := Id.run do
  let mut n : Std.HashMap String Nat := {}
  let bump (m : Std.HashMap String Nat) (key : String) : Std.HashMap String Nat := m.insert key (m.getD key 0 + 1)
  for cd in cases do
    for h : j in [0:cd.calls.size] do
      let c := cd.calls[j]
      if !c.found && !c.r1.isEmpty then n := bump n "nothing-then-returns"
      for id in dedup (c.r0 ++ c.r1) do
        n := bump n (classify c id)
        for key in cd.keys.getD id #[] do
          match key with
          | .star => n := bump n "key.star"
          | .other => n := bump n "key.other"
          | .lit _ => n := bump n "key.lit"
          | .proj .. => n := bump n "key.proj"
          | .arrow => n := bump n "key.arrow"
          | _ => pure ()
      for row in cd.rows[j]?.getD #[] do
        let kind := row[1]?.getD 0xff
        if kind == 2 then n := bump n "bucket-reads"
        else if kind == 3 then pure ()
        else
          if row.contains treeTruncated then n := bump n "truncated-queries"
          if row.contains treeUnknown then n := bump n "stopped-queries"
  let order := #["returns", "drops", "reorders", "keeps", "nothing-then-returns", "key.star", "key.other", "key.lit",
    "key.proj", "key.arrow", "stopped-queries", "truncated-queries", "bucket-reads"]
  return "coverage " ++ " ".intercalate (order.map fun key => s!"{key}={n.getD key 0}").toList

def envNat (name : String) (dflt : Nat) : IO Nat := do
  return ((← IO.getEnv name).bind String.toNat?).getD dflt

def runChunk : MetaM Unit := do
  let index := (← IO.getEnv "GEN_INDEX").getD "simp"
  let seed := (← envNat "GEN_SEED" 1).toUInt64
  let start ← envNat "GEN_START" 0
  let count ← envNat "GEN_COUNT" 100
  let under := (← IO.getEnv "GEN_RULE").getD "real"
  unless rules.any (·.1 == under) do throwError "GEN_RULE is real, P1 or P2, not {under}"
  let exts := match index with
    | "simp" => simpExts
    | "inst" => instExts
    | _ => grindExts
  -- the second instance tree is no registered extension: it is keyed as the instance table's entries are
  let ixs ← exts.mapM fun n => do
    if n == `MatcherGen.otherInstances then return { (← registered instExts[0]!) with name := n }
    registered n
  enableUsageReads
  let t0 ← IO.monoMsNow
  let mkCase (i : Nat) (fixed : Bool) : MetaM CaseData := withNewMCtxDepth do
    match index with
    | "simp" => simpCase seed i ixs fixed
    | "inst" => instCase seed i ixs fixed
    | _ => grindCase seed i ixs
  let mut cases ← (Array.range count).mapM fun j => mkCase (start + j) false
  -- the writer's check on a fixed case (numbered past every random case): a query of more keys than the recorder keeps,
  -- whose retrieval returns its one entry, which `P1` misses (simp and instances: grind's retrievals record no returned
  -- entries)
  let fixed? ← if start == 0 && index != "grind" then some <$> mkCase 1000000000 true else pure none
  unless ← usageTreeComplete do
    throwError "the recorder passed its bound: its queries are not all kept (fewer cases per chunk)"
  let byTree : Std.HashMap UInt64 (Array (Array UInt64)) := (← usageTreeQueries).foldl (init := {}) fun m q =>
    if h : 0 < q.size then m.alter q[0] fun o => some ((o.getD #[]).push q) else m
  let recordedSyms : Std.HashSet UInt64 := (← usageTreeNames 1).foldl (·.insert ·) {}
  let fill (cd : CaseData) : CaseData :=
    { cd with rows := cd.calls.map fun c => byTree.getD c.tree #[]
              syms := cd.calls.filterMap fun c => if recordedSyms.contains (hash c.sym) then some (hash c.sym) else none }
  cases := cases.map fill
  IO.println s!"chunk {start} {count}"
  IO.println s!"cases {cases.size}"
  let mut bad := 0
  for cd in cases do
    unless roundTrips (cd.queries fun _ => true) do bad := bad + 1
  IO.println s!"json-roundtrip-mismatches {bad}"
  for (name, rule) in rules do
    let cxs := cases.flatMap (checkCase name rule)
    IO.println s!"rule {name}{if name == under then " (under test)" else ""} counterexamples {cxs.size}"
    -- shown first: entries the changed retrieval returns new, of a query that is no root-bucket read
    let rank (x : Cx) : Nat :=
      (if cases[x.case - start]!.calls[x.call]!.liberal then 2 else 0) + (if x.change == "returns" then 0 else 1)
    for x in (cxs.qsort fun a b => rank a < rank b).extract 0 3 do
      IO.println (← x.show seed cases[x.case - start]!)
  IO.println (coverage cases)
  if let some cd := fixed? then
    let cd := fill cd
    let (ok, p1, real) := writerCheckOk cd ixs (p1Missed cd)
    IO.println s!"writer-check fixed {if ok then "ok" else "FAILED"} -- P1 {selfCheckStr p1}; real {selfCheckStr real}"
  if index != "grind" then
    match cases.find? (fun cd => !(p1Missed cd).isEmpty) with
    | some cd =>
      let (ok, p1, real) := writerCheckOk cd ixs (p1Missed cd)
      IO.println s!"writer-check random case={cd.index} {if ok then "ok" else "FAILED"} -- P1 {selfCheckStr p1}; real {selfCheckStr real}"
    | none => IO.println "writer-check random none"
  IO.println s!"time-ms {(← IO.monoMsNow) - t0}"

end MatcherGen

set_option maxHeartbeats 0 in
#eval MatcherGen.runChunk
