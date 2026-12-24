import Lake.Build.Usage.SelfCheck

/-!
Lake's `index` answers (C1 row 8, S5a), over synthetic records of a root that imports a few modules, each with `index`
rows (C2): a retrieval reruns over the closure's rows. A row the query retrieves changes the answer; one it does not
(another head, past a stop point, under a `*` the query's key does not meet) keeps it, as does a module with no row
(R2); two retrieved rows of one leaf that swap their providers change it, other reorders keep it (R3); the import's
merge of equal rows (first place, last row); a position the walk needs that was never keyed leaves the question
unanswered, the STAR-bypass case among them; the probe sees the toolchain's builtin roots; name facts come from the
families' own folds; an opaque row and an unvouched eq digest never hold; the tagged `.qcontrib` codec.
-/

open Lean Lean.ModuleUsage Lake Lake.Usage Lean.Meta Lean.Meta.DiscrTree

def dig (n : Nat) : Digest := ⟨0x1dec, n.toUInt64 + 1⟩

/-- The record of `m`, outside the module system, importing nothing, holding `rows`. -/
def record (m : Name) (rows : Array IndexRow := #[]) : Contrib :=
  {module := m, isModule := false, isPrelude := true, imports := #[], outputs := #[], index := rows}

/-- The answer to `q` for a root that imports `roots`, over the records `recs`, with the builtin roots `bRoots`, in
the build whose shared data is `memo`. -/
def answerWith (memo : Memo) (recs : Array Contrib) (roots : Array Name) (q : Question)
    (bRoots : Except String BuiltinRoots := .ok {}) : IO Answer := do
  let src : ContribSource := fun m => do
    let some c := recs.find? (·.module == m) | throw <| IO.userError s!"no record of {m}"
    let c := c.withViews #[.plain]
    return {contrib := c, sha256 := sha256Bytes c.encode, path := s!"{m}.qcontrib"}
  let closure ← Closure.ofSetup {name := `Root} src (roots.map ({module := ·})) false
  let a ← Answerer.ofClosure closure "g" memo (fun _ => none) bRoots
  a.answer q

def answerIn (recs : Array Contrib) (roots : Array Name) (q : Question)
    (bRoots : Except String BuiltinRoots := .ok {}) : IO Answer := do
  answerWith (← Memo.new) recs roots q bRoots

def check (failures : IO.Ref (Array String)) (ok : Bool) (what : String) : IO Unit := do
  if ok then IO.println s!"ok: {what}" else
    IO.println s!"FAIL: {what}"
    failures.modify (·.push what)

def isUnanswered (a : Answer) : Bool := a.digest == unvouchedDigest && a.text.startsWith "unanswered"

/-- A trie row of extension `ext`: its table, its key path, then the family's names and words. -/
def trieRow (kind : UInt8) (ext : Name) (seq : Nat) (table : UInt64) (path : Array Key) (extraNames : Array Name)
    (extraWords : Array UInt64) (d e : Digest) : IndexRow :=
  let (ws, ns) := (indexPathWords? path).getD (#[], #[])
  {view := .plain, ext, seq, kind, names := ns ++ extraNames, words := #[table] ++ ws ++ extraWords, digest := d, eq := e}

/-- A simp theorem row of extension `S`, table post, origin `origin`, entry digest `dig d`, eq digest `dig (1000 + e)`. -/
def thm (seq : Nat) (path : Array Key) (origin : Name) (d : Nat) (e : Nat := d) (inv := false) (table : UInt64 := 1) :
    IndexRow :=
  trieRow IndexRowKind.simpThm `S seq table path #[origin] #[0, if inv then 1 else 0] (dig d) (dig (1000 + e))

/-- A simproc row of extension `P`, table pre. -/
def sp (seq : Nat) (path : Array Key) (decl : Name) (d : Nat) : IndexRow :=
  trieRow IndexRowKind.simproc `P seq 0 path #[decl] #[] (dig d) (dig (2000 + d))

def toUnfoldThms (seq : Nat) (d : Name) (thms : Array Name) : IndexRow :=
  {view := .plain, ext := `S, seq, kind := IndexRowKind.simpToUnfoldThms, names := #[d] ++ thms, digest := dig 77}

/-- A query's keys as a tree, each key's children in `getKeyArgs`'s order. -/
inductive KT where
  | unk
  | node (k : Key) (args : Array KT)
  deriving Inhabited

partial def KT.number (t : KT) (q : RecordedKeys) : Nat × RecordedKeys :=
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

def u (n : Name) : Key := .const n 1
def c0 (n : Name) : Key := .const n 0
def leaf (k : Key) : KT := .node k #[]

def ask! (a : IndexAsk) : Question := (a.toQuestion?).getD default

def qm (t : KT) (mode := IndexMode.match) (ext := `S) (table : UInt64 := 1) : Question :=
  ask! {ext, table, mode, keys := (t.number #[]).2}

def qp (k : Key) (mode := IndexMode.probe) (ext := `P) (table : UInt64 := 0) : Question :=
  ask! {ext, table, mode, key := k}

def qn (n : Name) (ext := `S) : Question := ask! {ext, table := 0, mode := .name, name := n}

/-- `F (H A)`: keys `F/1`, `H/1`, `A`. -/
def fha : KT := .node (u `F) #[.node (u `H) #[leaf (c0 `A)]]

def matching (failures : IO.Ref (Array String)) : IO Unit := do
  let q := qm fha
  let base := record `M1 #[thm 0 #[u `F, u `H, c0 `A] `t1 1]
  let held ← answerIn #[base, record `M2] #[`M1, `M2] q
  check failures (held.digest == Answer.indexValues #[dig 1]) "match: the retrieved row's digest is the answer"
  check failures ((← answerIn #[record `M1] #[`M1] q).digest == Digest.absent) "match: no row retrieved answers absent"
  let joined (r : IndexRow) : IO Answer := answerIn #[base, record `M2 #[r]] #[`M1, `M2] q
  check failures ((← joined (thm 0 #[u `F, u `H, .star] `t2 2)).digest != held.digest)
    "match: a joined row the query retrieves (under a `*`) changes the answer"
  check failures ((← joined (thm 0 #[u `F, u `G, c0 `A] `t2 2)).digest == held.digest)
    "match: a joined row of another head at a position keeps the answer"
  check failures ((← joined (thm 0 #[u `Z, c0 `A] `t2 2)).digest == held.digest)
    "match: a joined row of another root keeps the answer"
  check failures ((← joined (thm 0 #[u `F, u `H, c0 `A] `t2 2 (table := 0))).digest == held.digest)
    "match: a joined row of the other table keeps the answer"
  check failures ((← answerIn #[base, record `M2, record `M3] #[`M1, `M3, `M2] q).digest == held.digest)
    "match: a module with no row joining keeps the answer (R2)"
  -- R3: two rows of one leaf swap their providers; rows of other leaves or unretrieved rows move
  let a1 := record `M1 #[thm 0 #[u `F, u `H, c0 `A] `t1 1]
  let a2 := record `M2 #[thm 0 #[u `F, u `H, c0 `A] `t2 2]
  let ab ← answerIn #[a1, a2] #[`M1, `M2] q
  let ba ← answerIn #[a1, a2] #[`M2, `M1] q
  check failures (ab.digest != ba.digest) "match: two retrieved rows of one leaf swapping providers change the answer"
  let s2 := record `M2 #[thm 0 #[u `F, u `H, .star] `t2 2]
  check failures ((← answerIn #[a1, s2] #[`M1, `M2] q).digest == (← answerIn #[a1, s2] #[`M2, `M1] q).digest)
    "match: retrieved rows of different leaves swapping providers keep the answer"
  let z3 := record `M3 #[thm 0 #[u `Z, c0 `A] `t3 3]
  check failures ((← answerIn #[a1, z3] #[`M1, `M3] q).digest == (← answerIn #[a1, z3] #[`M3, `M1] q).digest)
    "match: an unretrieved row moving keeps the answer"
  check failures ((← answerIn #[record `M1 #[thm 0 #[u `F, u `H, c0 `A] `t1 4 1]] #[`M1] q).digest != held.digest)
    "match: a retrieved row's entry digest (its priority) changing changes the answer"
  -- the import's merge of equal rows: the first one's place, the last one's row
  let e1 := record `M1 #[thm 0 #[u `F, u `H, c0 `A] `t1 1 7]
  let e3 := record `M3 #[thm 0 #[u `F, u `H, c0 `A] `t3 3 8]
  let e2 := record `M2 #[thm 0 #[u `F, u `H, c0 `A] `t2 2 7]
  check failures ((← answerIn #[e1, e3, e2] #[`M1, `M3, `M2] q).digest == Answer.indexValues #[dig 2, dig 3])
    "match: rows with one eq digest merge at the first one's place, with the last one's row (insertVal)"
  -- a position the walk needs that was never keyed
  let qu := qm (.node (u `F) #[.node (u `H) #[.unk]])
  check failures (isUnanswered (← answerIn #[record `M1 #[thm 0 #[u `F, u `H, .star] `t1 1]] #[`M1] qu))
    "match: a position the walk needs that was never keyed is unanswered"
  check failures ((← answerIn #[record `M1 #[thm 0 #[u `F, u `G, c0 `A] `t1 1]] #[`M1] qu).digest == Digest.absent)
    "match: an unknown position the walk never reaches leaves the answer"
  -- STAR bypass (cover4.py): the compile's trie had `F *`, so the walk never keyed `H`'s argument
  let qs := qm (.node (u `F) #[.node (u `H) #[.unk]])
  let star1 := record `M1 #[thm 0 #[u `F, .star] `t1 1]
  let sHeld ← answerIn #[star1, record `M2] #[`M1, `M2] qs
  check failures (sHeld.digest == Answer.indexValues #[dig 1]) "star bypass: the `*` row is retrieved"
  check failures (isUnanswered (← answerIn #[star1, record `M2 #[thm 0 #[u `F, u `H, .star] `t2 2]] #[`M1, `M2] qs))
    "star bypass: a joined row under `H` with a `*` at the unkeyed position is unanswered, never kept"
  check failures ((← answerIn #[star1, record `M2 #[thm 0 #[u `F, u `G, .star] `t2 2]] #[`M1, `M2] qs).digest ==
      sHeld.digest)
    "star bypass: a joined row under another head keeps the answer"
  -- a row outside the closure is invisible to it, though the build's tree holds it
  let memo ← Memo.new
  let outside := record `M9 #[thm 0 #[u `F, u `H, .star] `t9 9]
  let _ ← answerWith memo #[star1, outside] #[`M1, `M9] qs
  check failures ((← answerWith memo #[star1, outside] #[`M1] qs).digest == sHeld.digest)
    "match: a row of the build outside the closure needs no key of the closure's query"

def unifying (failures : IO.Ref (Array String)) : IO Unit := do
  let q := qm (.node (u `F) #[leaf .star]) (mode := .unify)
  let r := record `M1 #[thm 0 #[u `F, c0 `A] `t1 1, thm 1 #[u `F, .star] `t2 2, thm 2 #[u `G, c0 `A] `t3 3]
  check failures ((← answerIn #[r] #[`M1] q).digest == Answer.indexValues #[dig 2, dig 1])
    "unify: a `*` query position meets every row, the `*` row first"
  check failures (isUnanswered (← answerIn #[r] #[`M1] (qm (leaf .star) (mode := .unify))))
    "unify: a query whose root is `*` is unanswered"

def probing (failures : IO.Ref (Array String)) : IO Unit := do
  let q := qp (u `Q)
  let qb := qp (u `Q) (mode := .bucket)
  let m1 := record `M1 #[sp 0 #[u `Q, c0 `A] `p1 1]
  let hasQ ← answerIn #[m1, record `M2] #[`M1, `M2] q
  check failures (hasQ.digest == Answer.ofBool true) "probe: a row under the root makes the probe true"
  check failures ((← answerIn #[record `M1] #[`M1] q).digest == Digest.absent) "probe: no bucket answers false"
  let sameBucket := #[m1, record `M2 #[sp 0 #[u `Q, c0 `B] `p2 2]]
  check failures ((← answerIn sameBucket #[`M1, `M2] q).digest == hasQ.digest)
    "probe: a row joining a bucket that exists leaves the probe"
  check failures ((← answerIn sameBucket #[`M1, `M2] qb).digest != (← answerIn #[m1, record `M2] #[`M1, `M2] qb).digest)
    "bucket: a row joining a bucket changes the bucket's answer"
  check failures ((← answerIn #[record `M1, record `M2 #[sp 0 #[u `Q, c0 `B] `p2 2]] #[`M1, `M2] qb).digest !=
      (← answerIn #[record `M1, record `M2] #[`M1, `M2] qb).digest)
    "bucket: the first row of a bucket changes it too"
  -- the toolchain's builtin roots
  let roots : BuiltinRoots := {extensions := #[(`P, #[#[u `Q]])]}
  check failures ((← answerIn #[record `M1] #[`M1] q (.ok roots)).digest == Answer.ofBool true)
    "probe: a root only the builtin roots hold answers true"
  check failures ((← answerIn #[record `M1, record `M2 #[sp 0 #[u `Q, c0 `B] `p2 2]] #[`M1, `M2] q (.ok roots)).digest
      == Answer.ofBool true)
    "probe: a row joining under a builtin root leaves the probe true"
  check failures ((← answerIn #[record `M1] #[`M1] q (.ok {extensions := #[(`P, #[#[u `R]])]})).digest ==
      Digest.absent)
    "probe: builtin roots without the root (the control) answer false"
  check failures ((← answerIn #[record `M1] #[`M1] q (.ok {extensions := #[(`S, #[#[u `Q]])]})).digest ==
      Digest.absent)
    "probe: an extension the builtin roots do not list has none"
  check failures (isUnanswered (← answerIn #[m1] #[`M1] q (.error "no file")))
    "probe: unreadable builtin roots leave the probe unanswered"
  let rt := BuiltinRoots.ofJson? (Json.parse roots.render |>.toOption.getD Json.null)
  check failures (match rt with | .ok r => r.has `P 0 (u `Q) && !r.has `P 0 (u `R) | .error _ => false)
    "builtin roots: the file's JSON reads back"

def names (failures : IO.Ref (Array String)) : IO Unit := do
  check failures ((← answerIn #[record `M1] #[`M1] (qn `t)).digest == Digest.absent) "name: no row naming it answers absent"
  let fwd := record `M1 #[thm 0 #[u `F, c0 `A] `t 1]
  let bwd := record `M2 #[thm 0 #[u `G, c0 `A] `t 2 (inv := true)]
  let f ← answerIn #[fwd] #[`M1] (qn `t)
  let fb ← answerIn #[fwd, bwd] #[`M1, `M2] (qn `t)
  check failures (f.digest != Digest.absent && fb.digest != Digest.absent && f.digest != fb.digest)
    "name: a backward theorem joining after its forward one changes the facts (the forward one is erased)"
  -- the equation cascade: `← d` erases `d`, and `d`'s equation `e1` with it
  let cascade := #[record `M1 #[toUnfoldThms 0 `d #[`e1]], record `M2 #[thm 0 #[u `F, c0 `A] `e1 1],
    record `M3 #[thm 0 #[u `G, c0 `A] `d 2], record `M4 #[thm 0 #[u `H, c0 `A] `d 3 (inv := true)]]
  let before ← answerIn cascade #[`M1, `M2, `M3] (qn `e1)
  let after ← answerIn cascade #[`M1, `M2, `M3, `M4] (qn `e1)
  check failures (before.digest != after.digest) "name: the facts of an equation change when its definition is erased"
  let cyc := #[record `M1 #[toUnfoldThms 0 `a #[`b]], record `M2 #[toUnfoldThms 0 `b #[`a]]]
  check failures (isUnanswered (← answerIn cyc #[`M1, `M2] (qn `a)))
    "name: equation lists that form a cycle leave the facts unanswered"
  let qsp := qn `p1 (ext := `P)
  check failures ((← answerIn #[record `M1 #[sp 0 #[u `Q, c0 `A] `p1 1]] #[`M1] qsp).digest != Digest.absent)
    "name: a simproc row names its declaration"
  check failures ((← answerIn #[record `M1 #[sp 0 #[u `Q, c0 `A] `p2 1]] #[`M1] qsp).digest == Digest.absent)
    "name: a simproc row of another declaration leaves the facts absent"

def grindThm (seq : Nat) (origin sym : Name) (d : Nat) (kind := IndexRowKind.grindEMatch) : IndexRow :=
  {view := .plain, ext := `Gr, seq, kind, names := #[origin, sym], digest := dig d}

def grindCase (n : Name) : IndexRow :=
  {view := .plain, ext := `Gr, seq := 0, kind := IndexRowKind.grindCases, names := #[n], words := #[1], digest := dig 9}

def grinding (failures : IO.Ref (Array String)) : IO Unit := do
  let qs : Question := ask! {ext := `Gr, table := 0, mode := .symbol, name := `s}
  let g1 := record `M1 #[grindThm 0 `t1 `s 1]
  let g2 := record `M2 #[grindThm 0 `t2 `s 2]
  check failures ((← answerIn #[g1, g2] #[`M1, `M2] qs).digest == Answer.indexValues #[dig 2, dig 1])
    "symbol: the theorems under a symbol, the later provider first (Theorems.insert conses)"
  check failures ((← answerIn #[g1, g2] #[`M2, `M1] qs).digest != (← answerIn #[g1, g2] #[`M1, `M2] qs).digest)
    "symbol: two theorems under the symbol swapping providers change the answer"
  check failures ((← answerIn #[g1, record `M2 #[grindThm 0 `t2 `r 2]] #[`M1, `M2] qs).digest ==
      (← answerIn #[g1, record `M2] #[`M1, `M2] qs).digest)
    "symbol: a theorem under another symbol joining keeps the answer"
  check failures ((← answerIn #[g1, record `M2 #[grindThm 0 `t2 `s 2 (kind := IndexRowKind.grindInj)]] #[`M1, `M2]
      qs).digest == (← answerIn #[g1, record `M2] #[`M1, `M2] qs).digest)
    "symbol: an injectivity theorem under the symbol keeps the E-matching table's answer"
  check failures ((← answerIn #[record `M1] #[`M1] qs).digest == Digest.absent) "symbol: no theorem answers absent"
  let qt := qn `t1 (ext := `Gr)
  let f ← answerIn #[g1] #[`M1] qt
  check failures (f.digest != Digest.absent) "name: a grind theorem row names its origin"
  let cases := grindCase `t1
  check failures ((← answerIn #[g1, record `M2 #[cases]] #[`M1, `M2] qt).digest != f.digest)
    "name: a cases entry of the name joining changes its facts"

def guards (failures : IO.Ref (Array String)) : IO Unit := do
  let q := qm fha
  let opaqueRow : IndexRow := {view := .plain, ext := `S, seq := 1, kind := IndexRowKind.opaqueEntry, digest := dig 5}
  let m := record `M1 #[thm 0 #[u `F, u `H, c0 `A] `t1 1, opaqueRow]
  check failures (isUnanswered (← answerIn #[m] #[`M1] q)) "an opaque row leaves its extension unanswered"
  check failures (!(isUnanswered (← answerIn #[m, record `M2 #[sp 0 #[u `Q, c0 `A] `p1 1]] #[`M1, `M2] (qp (u `Q)))))
    "an opaque row leaves another extension's questions"
  let unv := {thm 0 #[u `F, u `H, c0 `A] `t1 1 with eq := unvouchedDigest}
  check failures ((← answerIn #[record `M1 #[unv]] #[`M1] q).digest == unvouchedDigest)
    "an unvouched eq digest at a retrieved leaf makes the answer unvouched (R7)"

def codec (failures : IO.Ref (Array String)) : IO Unit := do
  let c := (record `M1 #[thm 0 #[u `F, u `H, c0 `A] `t1 1, sp 0 #[u `Q, c0 `A] `p1 2]).withViews #[.plain]
  let c := {c with index := c.index.qsort fun a b => Name.quickLt a.ext b.ext || (a.ext == b.ext && a.seq < b.seq)}
  let c := c.withViews #[.plain]
  let readsBack (c : Contrib) : Bool := match Contrib.decode? c.encode with | .ok d => d == c | .error _ => false
  check failures (readsBack c) "codec: a record with index rows reads back"
  let bad := c.encode.push 40 |>.push 0
  check failures (match Contrib.decode? bad with
      | .error e => unknownItem? e == some "unknown .qcontrib section 40"
      | .ok _ => false)
    "codec: a section of an unknown tag is refused, naming it"
  let empty := (record `M2).withViews #[.plain]
  check failures (readsBack empty) "codec: a record with no rows reads back"
  let q := qm fha
  check failures ((IndexAsk.ofQuestion? q).toOption.bind (·.toQuestion?) == some q)
    "codec: an index question reads back to itself"
  check failures ((({q with words := q.words.push 9} : Question)).malformed?.isSome)
    "codec: an index question holding more than its key tree is malformed"

def main : IO UInt32 := do
  let failures ← IO.mkRef #[]
  matching failures
  unifying failures
  probing failures
  names failures
  grinding failures
  guards failures
  codec failures
  let fs ← failures.get
  if fs.isEmpty then
    IO.println "usageAnswer index: all checks passed"
    return 0
  IO.println s!"usageAnswer index: {fs.size} checks failed"
  return 1
