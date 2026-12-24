module

import Std.Data.TreeMap
import Std.Data.TreeSet
import all Lake.Build.ReservationTable

/-!
LINUX-3839: checks the keys that `cycleKeys` names for a cycle error, on small join tables built by
hand: stack chains of up to three keys, hold chains of up to two holds, the root and fallback forms,
returned jobs and snapshot hits whose job another key's work made, and found walks that close at
each stack and holder key or that repeat one or two keys. The model test never holds a task, so it
cannot reach the held tables.

Each table states its facts: the records' key edges, the caller's stack, the finished keys, the hold
links, the jobs and snapshots with their makers, and the fallback's kept owner key. The valid steps,
the closed walk that a table feeds and the expected name come from these facts and the naming rules,
never from the store's readers or `joinStack`'s list. A table whose walk, erasure or expected name
disagrees with its own facts is a table defect, not a naming fault.

Each control applies a wrong naming rule to one table, and the test's verdict must reject its name
there for exactly the rules that the control lists.
-/

open Lake.ReservationTable

/-- Token `holder`, in the record of key `holderKey`, holds the task token `held`. -/
structure Hold where
  holder : Nat
  holderKey : Nat
  held : Nat

/-- A job token that the work of key `maker` made, with the job tokens that it awaits. -/
structure JobToken where
  token : Nat
  maker : Nat
  inputs : List Nat := []
  inner : List Nat := []

/--
Each key `k` has one record, `recOf k`. `callers` is the caller's stack below the reserved key,
innermost first, so its head is the joining work's key; a root join has none. `jobs` gives a key's
returned job tokens, `snapshotEdges` the snapshots that a key's fetches got, and `snapshots` each
snapshot's job tokens. `path` lists the keys of the found path's records, and `checked?` counts
those before the checked edge's target (`none` for a join's own check). `walk` is the closed walk
that the path and its closing chain make, and `cuts` are the keys at which the erasure cuts it, in
order.
-/
structure Case where
  name : String
  reserved : Nat
  callers : List Nat := []
  keys : List Nat
  finished : List Nat := []
  edges : List (Nat × Nat)
  scope? : Option Nat := none
  holds : List Hold := []
  fallback : Bool := false
  jobs : List (Nat × List Nat) := []
  snapshotEdges : List (Nat × Nat) := []
  snapshots : List (Nat × List Nat) := []
  jobTokens : List JobToken := []
  path : List Nat
  checked? : Option Nat
  closing : Nat
  walk : List Nat
  cuts : List Nat := []
  expected : List Nat

def recOf (k : Nat) : RecId := 100 + k

def steps (l : List Nat) : List (Nat × Nat) := l.zip l.tail

def dropRepeats (l : List Nat) : List Nat :=
  l.foldr (fun k acc => if acc.head? == some k then acc else k :: acc) []

/--
Chronological loop erasure from the walk's first key: a repeated key cuts back to its first
occurrence, and the first return to the first key closes the cycle. Returns the cycle and the cuts.
-/
def loopErased (walk : List Nat) : Option (List Nat × List Nat) := do
  let src :: rest := walk | none
  let mut kept := [src]
  let mut cuts : List Nat := []
  for k in rest do
    if k == src then return (kept ++ [src], cuts)
    match kept.findIdx? (· == k) with
    | some i =>
      kept := kept.take (i + 1)
      cuts := cuts ++ [k]
    | none => kept := kept ++ [k]
  none

def rotateTo (k : Nat) (cycle : List Nat) : List Nat :=
  let body := cycle.dropLast
  match body.findIdx? (· == k) with
  | some i => let r := body.drop i ++ body.take i; r ++ r.take 1
  | none => cycle

namespace Case

def own? (c : Case) : Option Nat := c.callers.head?

def root (c : Case) : Bool := c.callers.isEmpty

/-- A root join has no joining work, so its scope task belongs to the reserved key's record. -/
def scopeKey (c : Case) : Nat := c.own?.getD c.reserved

def keyOf? (c : Case) (r : RecId) : Option Nat := c.keys.find? (recOf · == r)

def ended (c : Case) (r : RecId) : Bool := (c.keyOf? r).any c.finished.contains

def views (c : Case) : List (Nat × TokenView) :=
  c.scope?.toList.map (fun t => (t, ({record := recOf c.scopeKey, live := true} : TokenView))) ++
    c.holds.map (fun h => (h.holder, ({record := recOf h.holderKey, live := true} : TokenView))) ++
    c.jobTokens.map fun j =>
      (j.token, ({record := recOf j.maker, live := true, inputs := j.inputs, inner := j.inner} : TokenView))

def recordEdges (c : Case) (r : RecId) : List (Target Nat Nat × Option Nat) :=
  (c.edges.filter (recOf ·.1 == r)).map (fun (_, k) => (Target.key k, none)) ++
    (c.snapshotEdges.filter (recOf ·.1 == r)).map fun (_, s) => (Target.snapshot s, none)

def token? (c : Case) (t : Nat) : Option TokenView := (c.views.find? (·.1 == t)).map (·.2)

def jobOf (c : Case) (k : Nat) : List Nat := ((c.jobs.find? (·.1 == k)).map (·.2)).getD []

def snapTokensOf (c : Case) (s : Nat) : List Nat := ((c.snapshots.find? (·.1 == s)).map (·.2)).getD []

def makerOf? (c : Case) (t : Nat) : Option Nat := (c.jobTokens.find? (·.token == t)).map (·.maker)

/-- `tokens` and the job tokens that they await as inputs or inner jobs, transitively. -/
def awaitedFrom (c : Case) : Nat → List Nat → List Nat
  | 0, _ => []
  | fuel + 1, tokens =>
    tokens ++ awaitedFrom c fuel (tokens.flatMap fun t =>
      (c.jobTokens.find? (·.token == t)).elim [] fun j => j.inputs ++ j.inner)

def awaited (c : Case) (tokens : List Nat) : List Nat := c.awaitedFrom (c.jobTokens.length + 1) tokens

def makers (c : Case) (tokens : List Nat) : List Nat := (c.awaited tokens).filterMap c.makerOf?

/--
A step from a key to the key whose work made a job that it waits on: its returned job, a job its
fetch got from a snapshot, or a job that one of these awaits.
-/
def makerSteps (c : Case) : List (Nat × Nat) :=
  c.keys.flatMap fun k =>
    let made := c.jobOf k ++ (c.snapshotEdges.filter (·.1 == k)).flatMap (c.snapTokensOf ·.2)
    (c.makers made).map (k, ·)

/-- The search's witness for a step of the found path; a table defect rejects any other step. -/
def witness (c : Case) (a b : Nat) : Witness Nat Nat :=
  if c.edges.contains (a, b) then .edge (recOf a) none (.key b)
  else match (c.awaited (c.jobOf a)).find? (c.makerOf? · == some b) with
    | some t => .job (recOf a) t
    | none =>
      match c.snapshotEdges.find? fun (k, s) => k == a && (c.makers (c.snapTokensOf s)).contains b with
      | some (_, s) => .edge (recOf a) none (.snapshot s)
      | none => .edge (recOf a) none (.key b)

def join (c : Case) : Join Nat where
  stack := c.reserved :: c.callers
  target := recOf c.reserved
  owner? := c.own?.map recOf
  scope? := c.scope?
  outlivesOwner := c.fallback || (!c.root && c.scope?.isSome)
  ownerEnded := c.own?.any c.finished.contains

def index (c : Case) : JoinIndex Nat :=
  let one : Std.TreeSet JoinId := (∅ : Std.TreeSet JoinId).insert 0
  { through := 1
    byKey := (c.reserved :: c.callers).foldl (fun m k => m.insert k one)
      (∅ : PersistentMap Nat (Std.TreeSet JoinId))
    byTarget := (∅ : Std.TreeMap RecId (Std.TreeSet JoinId)).insert (recOf c.reserved) one
    byScope := c.scope?.elim ∅ fun t => (∅ : Std.TreeMap Nat (Std.TreeSet JoinId)).insert t one
    byOwner := c.own?.elim ∅ fun k => (∅ : Std.TreeMap RecId (Std.TreeSet JoinId)).insert (recOf k) one
    untasked := if c.scope?.isNone then one else ∅ }

def readers (c : Case) : Readers Id Nat Nat where
  edges r := pure (c.recordEdges r)
  ended r := pure (c.ended r)
  jobEnded r := pure (c.ended r)
  snapEnded s := pure (!c.snapshots.any (·.1 == s))
  snapId := id
  snapTokens s := c.snapTokensOf s
  joinLife _ := pure (if c.fallback then .fallback else .live)
  token t := pure (c.token? t)
  edgesNow r := pure (c.recordEdges r)
  tokenNow t := pure (c.token? t)
  forget := pure ()
  active r := pure ((c.keyOf? r).isSome && !c.ended r)
  key? r := pure (c.keyOf? r)
  job r := pure ((c.keyOf? r).elim [] c.jobOf)
  links r := pure ((c.holds.filter (recOf ·.holderKey == r)).map fun h => (h.holder, h.held))
  live k := pure (if c.keys.contains k && !c.finished.contains k then [recOf k] else [])
  keyHolders k := pure ((c.holds.filter (·.holderKey == k)).foldl (·.insert ·.holder) (∅ : Std.TreeSet Nat))
  holders t :=
    let links := (c.holds.filter (·.held == t)).map fun h => (h.holder, recOf h.holderKey)
    pure ({links, members := links.foldl (·.insert ·) (∅ : Std.TreeSet (Nat × RecId) linkCmp)} : Holders)
  kept _ := pure []
  keptLinks _ := pure []
  life _ := pure 0
  joins := pure ((∅ : Std.TreeMap JoinId (Join Nat)).insert 0 c.join)
  index := pure c.index
  finishRecord _ := pure ({value := ()} : Outcome Unit)
  endJoin _ := pure ({value := ()} : Outcome Unit)
  indexed := pure ()
  holdersByLife := true

def found (c : Case) : Found Nat Nat where
  path := c.path.map recOf
  edges := (steps (c.path ++ [c.closing])).map fun (a, b) => c.witness a b
  closing? := some c.closing
  checked? := c.checked?

/-- The name, through the same `stack` and fallback arguments that the store's checks pass. -/
def named (c : Case) : List Nat := Id.run do
  let (stack, _) ← joinStack c.readers c.join c.fallback
  cycleKeys c.readers c.join stack c.found c.closing c.fallback

def liveKey (c : Case) (k : Nat) : Bool :=
  k == c.reserved || (c.keys.contains k && !c.finished.contains k) || (c.fallback && c.own? == some k)

/-- The reserved key, then the caller's stack outward, without keys that have no live work. -/
def stackChain (c : Case) : List Nat := c.reserved :: c.callers.filter c.liveKey

/-- The keys from holder token `t` down its hold links to the joining task's key. -/
def holdKeys (c : Case) : Nat → Nat → Option (List Nat)
  | 0, _ => none
  | fuel + 1, t =>
    if c.scope? == some t then some [c.scopeKey]
    else do
      let h ← c.holds.find? (·.holder == t)
      return h.holderKey :: (← holdKeys c fuel h.held)

/--
The hold chain from holder token `t` to the reserved key: keys with no live work drop out, and a
hold within one key makes no step.
-/
def holdChain (c : Case) (t : Nat) : Option (List Nat) :=
  (c.holdKeys (c.holds.length + 1) t).map fun ks => dropRepeats ((ks ++ [c.reserved]).filter c.liveKey)

/-- Stack steps go inward, toward the reserved key; hold steps go down the holds. -/
def linkSteps (c : Case) : List (Nat × Nat) :=
  steps c.stackChain.reverse ++ c.holds.flatMap fun h => (c.holdChain h.holder).elim [] steps

def valid (c : Case) : List (Nat × Nat) := c.edges ++ c.makerSteps ++ c.linkSteps

/-- A cycle that closes at a stack key goes on along the stack chain; at a holder key, along its hold chain. -/
def closingChain (c : Case) : Option (List Nat) :=
  if c.closing == c.reserved then some [c.reserved]
  else match c.stackChain.findIdx? (· == c.closing) with
    | some i => some (c.stackChain.take (i + 1)).reverse
    | none => (c.holds.find? (·.holderKey == c.closing)).bind fun h => c.holdChain h.holder

def checkedStep (c : Case) : Option (Nat × Nat) :=
  c.checked?.bind fun n => if n == 0 then none else (steps (c.path ++ [c.closing]))[n - 1]?

/--
The rules' name for the walk: erased from the checked element's source, where a join's own check
checks the walk's last step, into the reserved key; then started at the reserved key if the cycle
keeps it.
-/
def reference (c : Case) : Option (List Nat × List Nat) := do
  let i ← match c.checked? with
    | some n => if n == 0 then none else some (n - 1)
    | none => some (c.walk.length - 2)
  let (cycle, cuts) ← loopErased (c.walk.drop i ++ (c.walk.take (i + 1)).drop 1)
  return (if cycle.contains c.reserved then rotateTo c.reserved cycle else cycle, cuts)

/-- The naming rules that `name` breaks, judged from the table's facts. -/
def breaks (c : Case) (name : List Nat) : List String :=
  let pairs := steps name
  let body := name.dropLast
  let k := c.reserved
  let intoK := (pairs.find? (·.2 == k)).map (·.1)
  let rules := [
    ("closed", name.length ≥ 2 && name.head? == name.getLast?),
    ("simple", body.eraseDups.length == body.length),
    ("valid steps", pairs.all c.valid.contains),
    ("a link", pairs.any c.linkSteps.contains || (c.root && name.contains k)),
    ("through the checked element", match c.checkedStep with
      | some step => pairs.contains step
      | none => if c.root then name.contains k else intoK.any fun p => c.linkSteps.contains (p, k)),
    ("rotation", name.head? == (if name.contains k then some k else c.checkedStep.map (·.1))),
    ("pinned key next to the reserved key", !c.fallback || !name.contains k || intoK == c.own?)]
  rules.filterMap fun (rule, ok) => if ok then none else some rule

def defects (c : Case) : List String := Id.run do
  let mut out : List String := []
  let forward := steps (c.path ++ [c.closing])
  unless forward.all (fun s => c.edges.contains s || c.makerSteps.contains s) &&
      forward.getLast?.any c.edges.contains do
    out := out ++ ["the found path is not a walk of key edges and maker steps that a key edge closes"]
  match c.closingChain with
  | some chain =>
    unless c.path ++ chain == c.walk do
      out := out ++ [s!"the walk is not the found path closed by its chain: {c.path ++ chain}"]
  | none => out := out ++ ["the closing key is on no chain"]
  unless c.walk.head? == some c.reserved && c.walk.getLast? == some c.reserved do
    out := out ++ ["the walk does not start and end at the reserved key"]
  unless (steps c.walk).all c.valid.contains do
    out := out ++ ["the walk leaves the relation"]
  if c.checked?.isSome && !c.checkedStep.any c.edges.contains then
    out := out ++ ["checked? names no key edge of the found path"]
  match c.reference with
  | some (name, cuts) =>
    unless name == c.expected && cuts == c.cuts do
      out := out ++ [s!"the expected name or cuts differ from the rules' erasure: {name}, cuts {cuts}"]
  | none => out := out ++ ["the walk never returns to the checked element's source"]
  let broken := c.breaks c.expected
  unless broken.isEmpty do out := out ++ [s!"the expected name breaks {broken}"]
  return out

/-- `none` when `name` is the table's expected name, else why the test fails it. -/
def verdict (c : Case) (name : List Nat) : Option (List String) :=
  if name == c.expected then none
  else
    let broken := c.breaks name
    some (if broken.isEmpty then ["another cycle than the erasure of the walk"] else broken)

def run (c : Case) : IO Bool := do
  let defects := c.defects
  unless defects.isEmpty do
    IO.println s!"table defect {c.name}: {defects}"
    return false
  let name := c.named
  match c.verdict name with
  | none =>
    IO.println s!"ok {c.name}: {name}"
    return true
  | some why =>
    IO.println s!"FAIL {c.name}: named {name}, expected {c.expected}; breaks {why}"
    return false

end Case

/-- Key 4's token 304 holds the joining task 201 of key 1, and key 5's token 305 holds 304. -/
def twoHolds : List Hold := [⟨304, 4, 201⟩, ⟨305, 5, 304⟩]

def tables : List Case := [
  { name := "stack-joining-key", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4],
    edges := [(0, 4), (4, 1)], path := [0, 4], checked? := some 2, closing := 1,
    walk := [0, 4, 1, 0], expected := [0, 4, 1, 0] },
  { name := "stack-outer-1", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4],
    edges := [(0, 4), (4, 2)], path := [0, 4], checked? := some 2, closing := 2,
    walk := [0, 4, 2, 1, 0], expected := [0, 4, 2, 1, 0] },
  { name := "stack-outer-2", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4],
    edges := [(0, 4), (4, 3)], path := [0, 4], checked? := some 2, closing := 3,
    walk := [0, 4, 3, 2, 1, 0], expected := [0, 4, 3, 2, 1, 0] },
  { name := "join-outer-2", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4],
    edges := [(0, 4), (4, 3)], path := [0, 4], checked? := none, closing := 3,
    walk := [0, 4, 3, 2, 1, 0], expected := [0, 4, 3, 2, 1, 0] },
  { name := "stack-finished-middle", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4],
    finished := [2], edges := [(0, 4), (4, 3)], path := [0, 4], checked? := some 2, closing := 3,
    walk := [0, 4, 3, 1, 0], expected := [0, 4, 3, 1, 0] },
  { name := "root-join", reserved := 0, keys := [0, 1, 2], edges := [(0, 1), (1, 2), (2, 0)],
    path := [0, 1, 2], checked? := none, closing := 0, walk := [0, 1, 2, 0], expected := [0, 1, 2, 0] },
  { name := "root-fetch", reserved := 0, keys := [0, 1, 2], edges := [(0, 1), (1, 2), (2, 0)],
    path := [0, 1, 2], checked? := some 2, closing := 0, walk := [0, 1, 2, 0], expected := [0, 1, 2, 0] },
  { name := "repeat-one", reserved := 3, callers := [2, 0], keys := [0, 1, 2, 3],
    edges := [(3, 2), (2, 1), (1, 0)], path := [3, 2, 1], checked? := some 3, closing := 0,
    walk := [3, 2, 1, 0, 2, 3], cuts := [2], expected := [1, 0, 2, 1] },
  { name := "repeat-two", reserved := 4, callers := [3, 2, 0], keys := [0, 1, 2, 3, 4],
    edges := [(4, 3), (3, 2), (2, 1), (1, 0)], path := [4, 3, 2, 1], checked? := some 4, closing := 0,
    walk := [4, 3, 2, 1, 0, 2, 3, 4], cuts := [3, 2], expected := [1, 0, 2, 1] },
  { name := "repeat-source", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4],
    edges := [(0, 2), (2, 4), (4, 3)], path := [0, 2, 4], checked? := some 2, closing := 3,
    walk := [0, 2, 4, 3, 2, 1, 0], expected := [2, 4, 3, 2] },
  { name := "held-joining-key", reserved := 0, callers := [2], keys := [0, 1, 2], scope? := some 202,
    holds := [⟨301, 1, 202⟩], edges := [(0, 2)], path := [0], checked? := some 1, closing := 2,
    walk := [0, 2, 0], expected := [0, 2, 0] },
  { name := "held-joining-key-2", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4, 5, 6],
    scope? := some 201, holds := twoHolds, edges := [(0, 6), (6, 1)], path := [0, 6], checked? := some 2,
    closing := 1, walk := [0, 6, 1, 0], expected := [0, 6, 1, 0] },
  { name := "held-outer-1", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4, 5, 6],
    scope? := some 201, holds := twoHolds, edges := [(0, 6), (6, 2)], path := [0, 6], checked? := some 2,
    closing := 2, walk := [0, 6, 2, 1, 0], expected := [0, 6, 2, 1, 0] },
  { name := "held-outer-2", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4, 5, 6],
    scope? := some 201, holds := twoHolds, edges := [(0, 6), (6, 3)], path := [0, 6], checked? := some 2,
    closing := 3, walk := [0, 6, 3, 2, 1, 0], expected := [0, 6, 3, 2, 1, 0] },
  { name := "held-holder-1", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4, 5, 6],
    scope? := some 201, holds := twoHolds, edges := [(0, 6), (6, 4)], path := [0, 6], checked? := some 2,
    closing := 4, walk := [0, 6, 4, 1, 0], expected := [0, 6, 4, 1, 0] },
  { name := "held-holder-2", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4, 5, 6],
    scope? := some 201, holds := twoHolds, edges := [(0, 6), (6, 5)], path := [0, 6], checked? := some 2,
    closing := 5, walk := [0, 6, 5, 4, 1, 0], expected := [0, 6, 5, 4, 1, 0] },
  { name := "held-join-holder-2", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4, 5, 6],
    scope? := some 201, holds := twoHolds, edges := [(0, 6), (6, 5)], path := [0, 6], checked? := none,
    closing := 5, walk := [0, 6, 5, 4, 1, 0], expected := [0, 6, 5, 4, 1, 0] },
  { name := "held-branch", reserved := 0, callers := [1, 2], keys := [0, 1, 2, 4, 5, 6, 7],
    scope? := some 201, holds := [⟨304, 4, 201⟩, ⟨305, 5, 201⟩, ⟨307, 7, 304⟩],
    edges := [(0, 6), (6, 7)], path := [0, 6], checked? := some 2, closing := 7,
    walk := [0, 6, 7, 4, 1, 0], expected := [0, 6, 7, 4, 1, 0] },
  { name := "held-finished-joining-key", reserved := 0, callers := [1], keys := [0, 1, 2], finished := [1],
    scope? := some 201, holds := [⟨302, 2, 201⟩], edges := [(0, 2)], path := [0], checked? := some 1,
    closing := 2, walk := [0, 2, 0], expected := [0, 2, 0] },
  { name := "held-within-key", reserved := 0, callers := [1], keys := [0, 1, 2], scope? := some 201,
    holds := [⟨311, 1, 201⟩, ⟨302, 2, 311⟩], edges := [(0, 2)], path := [0], checked? := some 1,
    closing := 2, walk := [0, 2, 1, 0], expected := [0, 2, 1, 0] },
  { name := "held-within-finished-key", reserved := 0, callers := [1], keys := [0, 1, 2], finished := [1],
    scope? := some 201, holds := [⟨311, 1, 201⟩, ⟨302, 2, 311⟩], edges := [(0, 2)], path := [0],
    checked? := some 1, closing := 2, walk := [0, 2, 0], expected := [0, 2, 0] },
  { name := "held-root", reserved := 0, keys := [0, 1], scope? := some 200, holds := [⟨301, 1, 200⟩],
    edges := [(0, 1)], path := [0], checked? := none, closing := 1, walk := [0, 1, 0], expected := [0, 1, 0] },
  { name := "held-repeat-holder", reserved := 0, callers := [1, 2], keys := [0, 1, 2, 3, 4, 5],
    scope? := some 201, holds := twoHolds, edges := [(0, 4), (4, 3), (3, 5)], path := [0, 4, 3],
    checked? := some 3, closing := 5, walk := [0, 4, 3, 5, 4, 1, 0], cuts := [4], expected := [3, 5, 4, 3] },
  { name := "held-repeat-two", reserved := 0, callers := [1, 2], keys := [0, 1, 2, 4, 5, 6],
    scope? := some 201, holds := twoHolds, edges := [(0, 1), (1, 4), (4, 6), (6, 5)], path := [0, 1, 4, 6],
    checked? := some 4, closing := 5, walk := [0, 1, 4, 6, 5, 4, 1, 0], cuts := [1, 4],
    expected := [6, 5, 4, 6] },
  { name := "held-repeat-stack", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4, 6],
    scope? := some 201, holds := [⟨304, 4, 201⟩], edges := [(0, 2), (2, 6), (6, 3)], path := [0, 2, 6],
    checked? := some 3, closing := 3, walk := [0, 2, 6, 3, 2, 1, 0], cuts := [2], expected := [6, 3, 2, 6] },
  { name := "returned-job", reserved := 0, callers := [2], keys := [0, 1, 2, 3], edges := [(0, 1), (3, 2)],
    jobs := [(1, [7])], jobTokens := [{token := 7, maker := 3}], path := [0, 1, 3], checked? := none,
    closing := 2, walk := [0, 1, 3, 2, 0], expected := [0, 1, 3, 2, 0] },
  { name := "returned-job-input", reserved := 0, callers := [2], keys := [0, 1, 2, 3, 4],
    edges := [(0, 1), (4, 2)], jobs := [(1, [7])],
    jobTokens := [{token := 7, maker := 3, inputs := [8]}, {token := 8, maker := 4}], path := [0, 1, 4],
    checked? := some 1, closing := 2, walk := [0, 1, 4, 2, 0], expected := [0, 1, 4, 2, 0] },
  { name := "snapshot-hit", reserved := 0, callers := [2], keys := [0, 1, 2, 3], edges := [(0, 1), (3, 2)],
    snapshotEdges := [(1, 9)], snapshots := [(9, [7])], jobTokens := [{token := 7, maker := 3}],
    path := [0, 1, 3], checked? := none, closing := 2, walk := [0, 1, 3, 2, 0], expected := [0, 1, 3, 2, 0] },
  { name := "snapshot-inner", reserved := 0, callers := [2], keys := [0, 1, 2, 3, 4],
    edges := [(0, 1), (4, 2)], snapshotEdges := [(1, 9)], snapshots := [(9, [7])],
    jobTokens := [{token := 7, maker := 3, inner := [8]}, {token := 8, maker := 4}], path := [0, 1, 4],
    checked? := some 1, closing := 2, walk := [0, 1, 4, 2, 0], expected := [0, 1, 4, 2, 0] },
  { name := "fallback-joining-key", reserved := 1, callers := [0], keys := [0, 1], finished := [0],
    fallback := true, edges := [(1, 0)], path := [1], checked? := some 1, closing := 0,
    walk := [1, 0, 1], expected := [1, 0, 1] },
  { name := "fallback-outer-1", reserved := 0, callers := [1, 2], keys := [0, 1, 2, 3], finished := [1],
    fallback := true, edges := [(0, 3), (3, 2)], path := [0, 3], checked? := some 2, closing := 2,
    walk := [0, 3, 2, 1, 0], expected := [0, 3, 2, 1, 0] },
  { name := "fallback-finished-middle", reserved := 0, callers := [1, 2, 3], keys := [0, 1, 2, 3, 4],
    finished := [1, 2], fallback := true, edges := [(0, 4), (4, 3)], path := [0, 4], checked? := some 2,
    closing := 3, walk := [0, 4, 3, 1, 0], expected := [0, 4, 3, 1, 0] }]

/-- A wrong naming rule: on table `table` it names `named`, which breaks exactly the rules `breaks`. -/
structure Control where
  name : String
  table : String
  naming : Case → List Nat
  named : List Nat
  breaks : List String

/-- The join's stack list: the reserved key, then the live holder keys, then the caller's stack. -/
def stackList (c : Case) : List Nat :=
  (c.reserved :: (c.holds.map (·.holderKey) ++ c.callers).filter c.liveKey).eraseDups

/-- Closes the found path inward along the join's stack list, as if its holder keys were stack keys. -/
def stackListOrder (c : Case) : List Nat :=
  let list := stackList c
  match list.findIdx? (· == c.closing) with
  | some i => c.path ++ (list.take (i + 1)).reverse
  | none => []

/-- Keeps each key of the walk at its first visit and closes the rest at its first key. -/
def firstVisits (c : Case) : List Nat := let keys := c.walk.eraseDups; keys ++ keys.take 1

/-- Erases the walk from its first key, the reserved key, not from the checked element's source. -/
def cutFromReserved (c : Case) : List Nat := ((loopErased c.walk).map (·.1)).getD []

def controls : List Control := [
  { name := "holder-order", table := "held-joining-key", naming := stackListOrder, named := [0, 2, 1, 0],
    breaks := ["valid steps", "a link"] },
  { name := "drop-repeats", table := "repeat-one", naming := firstVisits, named := [3, 2, 1, 0, 3],
    breaks := ["valid steps", "a link"] },
  { name := "loop-cut", table := "repeat-one", naming := cutFromReserved, named := [3, 2, 3],
    breaks := ["through the checked element"] }]

def Control.run (ctl : Control) : IO Bool := do
  match tables.find? (·.name == ctl.table) with
  | none =>
    IO.println s!"control {ctl.name}: no table {ctl.table}"
    return false
  | some c =>
    let name := ctl.naming c
    let why := c.verdict name
    if name == ctl.named && why == some ctl.breaks then
      IO.println s!"control {ctl.name} on {c.name}: EXPECTED FAILURE: named {name}, expected {c.expected}; breaks {ctl.breaks}"
      return true
    IO.println s!"control {ctl.name} on {c.name} did not fail as required: named {name}, verdict {why}; required {ctl.named}, breaking {ctl.breaks}"
    return false

-- A module's private `main` is not the program's entry point.
public def main : IO UInt32 := do
  let mut failed := 0
  for c in tables do
    unless (← c.run) do failed := failed + 1
  IO.println s!"{tables.length} tables, {failed} failed"
  let mut missed := 0
  for ctl in controls do
    unless (← ctl.run) do missed := missed + 1
  IO.println s!"{controls.length} controls, {missed} did not fail"
  return if failed == 0 && missed == 0 then 0 else 1
