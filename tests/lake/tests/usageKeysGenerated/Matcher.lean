import Lean
/-! The generated test of the `index` questions' answers (S5a of LINUX-2693, carried from LINUX-4034's c-matcher): for
random tries and queries, the real retrieval (`getMatchIn` for `GEN_INDEX=simp`, `getUnifyIn` for `inst`) runs with
the recorder on, and the rule answers the recorded question as Lake does (the recorder's row, `decodeIndexKeys`, then
`retrieveMatch` or `retrieveUnify` over the trie), before and after a random change of the trie. A rule misses a
change where both answers stand, the answer before is not the retrieval's result, or the answers agree while the
retrieval's results differ: a keep of a module whose result changed. Each case also runs the planted wrong rules `P1`
(each key position the walk never computed taken as a mismatch, instead of a refusal) and `P2` (a query that found
nothing answered by nothing, as if it were never asked), each of which must miss. Cases `GEN_START` to
`GEN_START + GEN_COUNT - 1` of seed `GEN_SEED`; `GEN_RULE` names the rule under test. -/
open Lean Meta DiscrTree ModuleUsage

namespace MatcherGen

opaque F : Nat → Nat → Nat
opaque G : Nat → Nat
opaque H : Nat → Nat → Nat → Nat
opaque K : Type → Nat
opaque A : Nat
opaque B : Nat
opaque PP : Nat × Nat

abbrev Rand := StateM UInt64

def mix64 (z : UInt64) : UInt64 :=
  let z := (z ^^^ (z >>> 30)) * 0xbf58476d1ce4e5b9
  let z := (z ^^^ (z >>> 27)) * 0x94d049bb133111eb
  z ^^^ (z >>> 31)

/-- The seed of case `i` of a run seeded `seed`. -/
def caseSeed (seed : UInt64) (i : Nat) : UInt64 := mix64 (seed ^^^ mix64 (i.toUInt64 + 1))

def rnd (n : Nat) : Rand Nat := do
  let s := (← get) * 6364136223846793005 + 1442695040888963407
  set s
  return ((s >>> 33).toNat % n)

/-- A random term of type `Nat` below depth `d`: `F`, `G`, `H`, the projection `PP.1` (key `proj`), `K` of an arrow
(key `→`) or of `Prop` (key `other`), `A`, `B`, the literals 0 to 2, and the metavariables `mvars` (key `*` in an entry
and in a unification query, `other` in a strict query). -/
partial def genExpr (depth : Nat) (mvars : Array Expr) : Rand Expr := do
  let leaf : Rand Expr := do
    match ← rnd (8 + mvars.size) with
    | 0 => pure (mkConst ``A) | 1 => pure (mkConst ``B)
    | 2 | 3 | 4 => pure (mkRawNatLit ((← rnd 3)))
    | 5 => pure (.proj ``Prod 0 (mkConst ``PP))
    | 6 => pure (mkApp (mkConst ``K) (.forallE `x (mkConst ``Nat) (mkConst ``Nat) .default))
    | 7 => pure (mkApp (mkConst ``K) (mkSort levelZero))
    | i => pure mvars[i - 8]!
  if depth == 0 then leaf else
  match ← rnd 5 with
  | 0 => leaf
  | 1 => return mkApp (mkConst ``G) (← genExpr (depth - 1) mvars)
  | 2 => return mkApp2 (mkConst ``F) (← genExpr (depth - 1) mvars) (← genExpr (depth - 1) mvars)
  | 3 =>
    let a ← genExpr (depth - 1) mvars
    let b ← genExpr (depth - 1) mvars
    let c ← genExpr (depth - 1) mvars
    return mkApp3 (mkConst ``H) a b c
  | _ => return mkApp2 (mkConst ``F) (← genExpr (depth - 1) mvars) (← leaf)

/-- `e` with each subterm below the root replaced, with chance 1 in `k`, by one of `mvars`: a pattern the query `e`
likely retrieves. -/
partial def generalize (e : Expr) (mvars : Array Expr) (k : Nat) (root := true) : Rand Expr := do
  if !root && (← rnd k) == 0 then return mvars[← rnd mvars.size]!
  match e with
  | .app f a => return .app (← generalize f mvars k true) (← generalize a mvars k false)
  | e => return e

/-- A term of more than 512 positions, past which the recorder keeps no node of a query. A case that queries it also
holds its own path, so that the walk computes a key at every position. -/
def deepTerm : Expr := Id.run do
  let mut e := mkConst ``A
  for _ in [0:300] do e := mkApp2 (mkConst ``F) (mkApp (mkConst ``G) (mkConst ``B)) e
  return e

def mkMVars (n : Nat) : MetaM (Array Expr) := (Array.range n).mapM fun _ => mkFreshExprMVar (some (mkConst ``Nat))

/-- A value of a trie: `id` decides `BEq`, as a simp theorem's proof does; `payload` shows which copy a node kept. -/
structure V where
  id : Nat
  payload : Nat
  deriving Repr, Inhabited

instance : BEq V := ⟨fun a b => a.id == b.id⟩
def sameArr (a b : Array V) : Bool := a.size == b.size && (a.zip b).all fun (x, y) => x.id == y.id && x.payload == y.payload

structure Ent where
  path : Array Key
  v : V
  deriving Inhabited

def build (es : Array Ent) : DiscrTree V := es.foldl (fun d e => d.insertKeyValue e.path e.v) {}

/-- A rule: the answer of the recorded question `q` (of the query `r0` retrieved before the change) over trie `d`. -/
abbrev Rule := Bool → RecordedKeys → Array V → DiscrTree V → Except RecordedRefusal (Array V)

def plainView : TrieView V V := { vals := id }

def realRule : Rule := fun isMatch q _ d => if isMatch then retrieveMatch plainView d q else retrieveUnify plainView d q

/-- Planted rule P1: a position the walk never computed taken as a key no trie holds (a mismatch), not a refusal. -/
def p1Rule : Rule := fun isMatch q r0 d =>
  realRule isMatch (q.map fun | none => some (.const `MatcherGen.never 0, #[]) | k => k) r0 d

/-- Planted rule P2: a query that found nothing answered by nothing, as if it were never asked. -/
def p2Rule : Rule := fun isMatch q r0 d => if r0.isEmpty then .ok #[] else realRule isMatch q r0 d

def rules : Array (String × Rule) := #[("real", realRule), ("P1", p1Rule), ("P2", p2Rule)]

def keyClass : Key → String
  | .star => "key.star" | .other => "key.other" | .lit _ => "key.lit" | .proj .. => "key.proj"
  | .arrow => "key.arrow" | .const .. => "key.const" | .fvar .. => "key.fvar"

/-- One case before the recorder's rows are read: the change, the query and the retrieval's results. `starHit`: one of
the results holds an entry whose path has a `*`, which the walk reached through a `*` child of the trie. -/
structure Case where
  i : Nat
  tree : UInt64
  isMatch : Bool
  d0 : DiscrTree V
  d1 : DiscrTree V
  q : Expr
  op : String
  r0 : Array V
  r1 : Array V
  starHit : Bool

def genCase (seed : UInt64) (i : Nat) (isMatch : Bool) : MetaM Case := do
  let mvars ← mkMVars 3
  let ((ents, q, op, extra), _) ← (show Rand _ from do
    let n := 4 + (← rnd 14)
    let mut ents : Array (Expr × Nat) := #[]
    for j in [0:n] do ents := ents.push (← genExpr ((← rnd 4) + 1) mvars, j)
    let deep := (← rnd 50) == 0
    let q ← if deep then pure deepTerm else genExpr ((← rnd 4) + 1) mvars
    -- entries derived from the query, so that it retrieves some
    for j in [0:(← rnd 3)] do ents := ents.push (← generalize q mvars 3, n + j)
    if deep then ents := ents.push (q, n + 3)
    let op := #["add-derived", "add", "remove", "move", "payload"][← rnd 5]!
    let extra ← if op == "add-derived" then generalize q mvars 2 else genExpr ((← rnd 4) + 1) mvars
    return (ents, q, op, extra)).run (caseSeed seed i) |> pure
  let ents ← ents.mapM fun (e, j) => return ({ path := ← withReducible (mkPath e), v := { id := j, payload := 0 } } : Ent)
  let ((ents1, op), _) ← (show Rand _ from do
    match op with
    | "add-derived" | "add" =>
      let at_ ← rnd (ents.size + 1)
      let e : Ent := { path := ← pure #[], v := { id := 1000, payload := 0 } }
      return ((ents.insertIdx! at_ e), op)
    | "remove" => return (ents.eraseIdx! (← rnd ents.size), op)
    | "move" => let k ← rnd ents.size; return ((ents.eraseIdx! k).push ents[k]!, op)
    | _ => let k ← rnd ents.size; return (ents.set! k { ents[k]! with v := { ents[k]!.v with payload := 1 } }, op)
    ).run (caseSeed seed i + 1) |> pure
  -- the added entry's keys, computed in MetaM
  let extraPath ← withReducible (mkPath extra)
  let ents1 := ents1.map fun e => if e.v.id == 1000 then { e with path := extraPath } else e
  let d0 := build ents
  let d1 := build ents1
  let tree := usageTreeId (usageTreeTag `MatcherGen) i.toUInt64
  let r0 ← withUsageCommand 2 (if isMatch then d0.getMatchIn q tree else d0.getUnifyIn q tree)
  let r1 ← if isMatch then d1.getMatch q else d1.getUnify q
  let starIds := (ents ++ ents1).filterMap fun e => if e.path.contains .star then some e.v.id else none
  return { i, tree, isMatch, d0, d1, q, op, r0, r1, starHit := (r0 ++ r1).any (starIds.contains ·.id) }

def classify (r0 r1 : Array V) : Array String := Id.run do
  let ids0 := r0.map (·.id)
  let ids1 := r1.map (·.id)
  let mut cs := #[]
  if r0.isEmpty && !r1.isEmpty then cs := cs.push "nothing-then-returns"
  if ids1.any (!ids0.contains ·) then cs := cs.push "returns"
  if ids0.any (!ids1.contains ·) then cs := cs.push "drops"
  if ids0 != ids1 && ids0.all ids1.contains && ids1.all ids0.contains then cs := cs.push "reorders"
  return cs

/-- What a run's cases cover, each class a count of cases (`key.*`: of recorded query positions). `test.sh` requires
each class the index can reach. -/
def coverageClasses : Array String := #["returns", "drops", "reorders", "nothing-then-returns", "star-entry-returned",
  "query-mvars", "key.star", "key.other", "key.lit", "key.proj", "key.arrow", "stopped-queries", "truncated-queries"]

def main : MetaM Unit := do
  let env (n d : String) : IO String := return (← IO.getEnv n).getD d
  let seed := (← env "GEN_SEED" "1").toNat!.toUInt64
  let start := (← env "GEN_START" "0").toNat!
  let count := (← env "GEN_COUNT" "100").toNat!
  let index ← env "GEN_INDEX" "simp"
  let under ← env "GEN_RULE" "real"
  unless index == "simp" || index == "inst" do throwError "UNKNOWN: GEN_INDEX is {index}, not simp or inst"
  unless rules.any (·.1 == under) do throwError "UNKNOWN: GEN_RULE is {under}, not one of real, P1, P2"
  let isMatch := index == "simp"
  let t0 ← IO.monoMsNow
  enableUsageReads
  let mut cases := #[]
  for i in [start:start + count] do cases := cases.push (← genCase seed i isMatch)
  unless ← usageTreeComplete do throwError "UNKNOWN: the recorder did not keep every row, so a query may be missing"
  let rows ← usageTreeQueries
  let kind : UInt64 := if isMatch then 0 else 1
  let mut byTree : Std.HashMap UInt64 (Array UInt64 × Array Name) := {}
  for r in rows do
    if r.1.size ≥ 3 && r.1[2]! == kind then byTree := byTree.insert r.1[1]! (r.1.extract 3 r.1.size, r.2)
  let mut cov : Std.HashMap String Nat := {}
  for k in coverageClasses do cov := cov.insert k 0
  let mut cx : Std.HashMap String Nat := {}
  let mut shown : Std.HashMap String Nat := {}
  let mut refused := 0
  let mut roundtrip := 0
  for c in cases do
    let some (ws, ns) := byTree[c.tree]? | throwError "UNKNOWN: case {c.i}: the recorder kept no query of its retrieval"
    let q ← match decodeIndexKeys ws ns 0 0 with
      | .ok (q, wi, ni) =>
        unless wi == ws.size && ni == ns.size do throwError "UNKNOWN: case {c.i}: the row's words outlast its keys"
        pure q
      | .error e => throwError "UNKNOWN: case {c.i}: the row does not decode: {e}"
    if encodeIndexKeys q != some (ws, ns) then roundtrip := roundtrip + 1
    for k in classify c.r0 c.r1 do cov := cov.modify k (· + 1)
    if c.starHit then cov := cov.modify "star-entry-returned" (· + 1)
    if c.q.hasMVar then cov := cov.modify "query-mvars" (· + 1)
    for p in q do
      match p with
      | some (k, _) => cov := cov.modify (keyClass k) (· + 1)
      | none => pure ()
    if q.any (·.isNone) then cov := cov.modify "stopped-queries" (· + 1)
    if q.size > 512 then cov := cov.modify "truncated-queries" (· + 1)
    for (name, rule) in rules do
      match rule c.isMatch q c.r0 c.d0, rule c.isMatch q c.r0 c.d1 with
      | .ok a0, .ok a1 =>
        let why? : Option String :=
          if !sameArr a0 c.r0 then some "its answer before is not the retrieval's result"
          else if sameArr a0 a1 && !sameArr c.r0 c.r1 then some "its answers agree while the results differ"
          else none
        if let some why := why? then
          cx := cx.alter name fun n => some ((n.getD 0) + 1)
          let n := shown.getD name 0
          shown := shown.insert name (n + 1)
          if n < 3 then
            IO.println s!"cx {name} case={c.i} seed={seed} op={c.op} query={c.q} r0={(c.r0.map (·.id))} r1={(c.r1.map (·.id))} answers={(a0.map (·.id))} {(a1.map (·.id))}: {why}"
      | _, _ => if name == "real" then refused := refused + 1
  IO.println s!"cases {cases.size}"
  for (name, _) in rules do
    IO.println s!"rule {name}{if name == under then " (under test)" else ""} counterexamples {cx.getD name 0}"
  IO.println s!"refused {refused}"
  IO.println s!"roundtrip-mismatches {roundtrip}"
  IO.println ("coverage " ++ " ".intercalate (coverageClasses.toList.map fun k => s!"{k}={cov.getD k 0}"))
  IO.println s!"time-ms {(← IO.monoMsNow) - t0}"

end MatcherGen

#eval MatcherGen.main
