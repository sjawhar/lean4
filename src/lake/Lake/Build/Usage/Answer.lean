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
definition per answer kind is shared with the compile's writer: what a module holds under a question in one of its
views (`Contrib.items`, `Contrib.initsItem?`) and how the holders fold into an answer (`Question.combine`,
`Question.closureAnswer`), so that the self-check compares like with like.

A question's selector, the accessor class its read went through, chooses each closure module's view first (C1 R6):
`publicConst` the public constants, which only modules with an exported import give; `privateConst`, `provider` and
`loaded` the view the loader builds the module's constants and extension arrays from; `ir` the view its IR comes from.
Then the module's item under the question's key in that view alone counts: a view without the key gives nothing (R2),
and no other view's item stands in for it. The holders fold in the closure's import order (R3: only their relative
order counts). The build keeps one index from item key to holders over every record view it has read (`Memo.index`);
a decision filters it by its closure (the module, the record it reads, the view the selector chooses) and memoizes its
answers.
-/

open Lean Lean.ModuleUsage System

namespace Lake.Usage

/-- An answer: its digest, which alone is compared, and what people read. -/
public structure Answer where
  digest : Digest
  /-- The answer as a reason prints it, made only when a reason or a record prints it (`Answer.text`): a decision and
  a self-check compute thousands of answers and print at most one. -/
  textThunk : Thunk String
  /-- The module that gives this answer, if one does. -/
  provider? : Option Name := none
  /-- For a `const` or `resolve` question, why its name's declarers are ambiguous (`ambiguousIn`):
  a decision whose trace asks such a question compiles, whatever the digests say. -/
  ambiguous? : Option String := none

/-- The answer as a reason prints it. -/
public def Answer.text (a : Answer) : String := a.textThunk.get

/-- `d` as people read it when nothing else is known of it: `absent`, or its hex. -/
public def Answer.ofDigest (d : Digest) : Answer :=
  {digest := d, textThunk := Thunk.mk fun _ => if d == Digest.absent then "absent" else d.hex}

/-- Whether a current answer holds a recorded one. The unvouched marker never holds, on either side. -/
public def Answer.holds (now : Answer) (recorded : Digest) : Bool := now.digest.vouchedEq recorded

/-- An answer this Lake cannot compute: it holds no recorded answer. -/
public def Answer.unanswered (why : String) : Answer :=
  {digest := unvouchedDigest, textThunk := Thunk.mk fun _ => s!"unanswered ({why})"}

/-- A closure module's whole `EffectiveImport` as people read it (C1 row 19): each modifier that holds, then its IR
phases, such as `exported, data, IR, runtime`. -/
public def entryText (e : ClosureEntry) : String :=
  let flags := (if e.importAll then ["all"] else []) ++ (if e.isExported then ["exported"] else []) ++
    (if e.isMeta then ["meta"] else []) ++ (if e.hasData then ["data"] else []) ++ (if e.hasIR then ["IR"] else [])
  let phases := match e.irPhases with | .runtime => "runtime" | .comptime => "comptime" | .all => "all phases"
  ", ".intercalate (flags ++ [phases])

/-- The `EffectiveImport` of module `m` whose `module` answer (`Answer.closureEntry`) is `d`, found among every
combination of its fields (96); `none` when none gives `d`, such as an answer with another digest mixed in
(`Answer.mixOutside`). -/
public def entryOfAnswer? (m : Name) (d : Digest) : Option ClosureEntry := Id.run do
  for importAll in [false, true] do
    for isExported in [false, true] do
      for isMeta in [false, true] do
        for hasData in [false, true] do
          for hasIR in [false, true] do
            for irPhases in [IRPhases.runtime, .comptime, .all] do
              let e : ClosureEntry := {module := m, importAll, isExported, isMeta, irPhases, hasData, hasIR}
              if Lean.ModuleUsage.Answer.closureEntry e == d then return some e
  return none

/-- A recorded answer `d` to `q` as people read it: for a `module` question, the `EffectiveImport` it answers
(`entryOfAnswer?`), so that a reason names the modifier that changed; else `Answer.ofDigest`. -/
public def Answer.ofRecorded (q : Question) (d : Digest) : Answer :=
  if q.kind != .module || d == Digest.absent then Answer.ofDigest d else
    {digest := d, textThunk := Thunk.mk fun _ =>
      match entryOfAnswer? q.names[0]! d with
      | some e => s!"({entryText e})"
      | none => (Answer.ofDigest d).text}

/-- Whether `cm` runs the initializers of its non-`meta` declarations (`runInitAttrForMod`'s `initRuntime`). -/
public def ClosureModule.initRuntime (cm : ClosureModule) (inServer : Bool) : Bool :=
  inServer || cm.irPhases != .runtime

/-- How the index names the items of a record at view `v` for an importer whose import of it is exported or not. -/
def itemsKey (v : View) (isExported : Bool) : String := s!"{v.tag}:{isExported}"

/-- How the index names a record's `inits` item for its loaded view, its IR view and whether its non-`meta`
initializers run. -/
def initsKey (loaded irView : View) (initRuntime : Bool) : String :=
  s!"inits:{loaded.tag}:{irView.tag}:{initRuntime}"

/-- One closure module's names in the index, made once per closure (`ModuleKeys.of`), where an answer's holders and
the closure's indexing made them for every question and every contributor: its record's SHA-256 as hex, the items key
of each view for its import (`itemsKey`), and its `inits` item's key (`initsKey`). -/
public structure ModuleKeys where
  hex : String
  plain : String
  exported : String
  priv : String
  ir : String
  inits : String
  deriving Inhabited

public def ModuleKeys.of (cm : ClosureModule) (inServer : Bool) : ModuleKeys where
  hex := cm.loaded.sha256.hex
  plain := itemsKey .plain cm.isExported
  exported := itemsKey .exported cm.isExported
  priv := itemsKey .private cm.isExported
  ir := itemsKey .ir cm.isExported
  inits := initsKey cm.loadedView cm.irView (cm.initRuntime inServer)

/-- The items key of view `v` (`itemsKey v` for the module's import). -/
public def ModuleKeys.view (k : ModuleKeys) : View → String
  | .plain => k.plain | .exported => k.exported | .private => k.priv | .ir => k.ir

/-- The index's name for the item the module of `k`, `cm`, gives to `q`, or `none` when it gives `q` nothing. -/
public def ModuleKeys.keyFor (k : ModuleKeys) (cm : ClosureModule) (q : Question) : Option String :=
  if q.kind == .inits && q.selector == .ir then some k.inits else (cm.viewFor q.selector).map k.view

/-- The question whose holders are a name's declarers, through each one's loaded view: their exact digests are what
`closureLoads` compares. -/
def declarerQuestion (n : Name) : Question :=
  {kind := .const, names := #[n], selector := .loaded, field := .exact}

/--
Adds one record view's items to the index, once per record and view, in one update of each shared map. The view's
items (`items ()`) are made only when the view is not indexed yet, and under the memo's index lock, so one job of the
build makes them: every decision and self-check of a build indexes its closure again, and making the items of every
record of `Lean`'s closure (about 3.2 million) took about 20 s per module job, made again by each job that started
before the index existed. The check that the view is not indexed yet and its insertion hold the lock too: without it,
two jobs that index one view at once both added it (each contributor twice, so an ordered answer and a declarer count
changed with the jobs' timing), and a job that skipped a view another job was adding answered from a part of it.

The shared maps are read without the lock (`Answerer.holders`, the check above), so each update reads its map, folds
into it and stores the result (`get`, then `set`), the lock keeping out every other writer. `IO.Ref.modify` takes the
map out of its reference for the whole fold, and every read meanwhile spins in `lean_st_ref_get` until it is back: in a
cold build of MachCSL.WpMmodeBranch, 48 self-checks answered at once, each for 40-50 s, while views were indexed.
-/
def Memo.indexItems (m : Memo) (cm : ClosureModule) (contrib key : String) (items : Unit → Array (Question × Digest))
    (countDeclarers : Bool) (view? : Option View := none) : BaseIO Unit := do
  let slot := s!"{contrib}:{key}"
  -- A view that is indexed stays indexed, so a hit without the lock is final
  if (← m.indexed.get).contains slot then return
  m.indexLock.atomically (m := BaseIO) do
    if (← m.indexed.get).contains slot then return
    let items := items ()
    -- the kinds byte of each name view `view?` lists, read once per view, for its `const` and `resolve` items
    let kinds : Std.HashMap Name UInt8 := match view? with
      | some v => cm.loaded.contrib.consts.foldl (init := {}) fun s r =>
        if r.view == v then s.insert r.name r.kinds else s
      | none => {}
    let idx ← m.index.get
    m.index.set <| items.foldl (init := idx) fun idx (q, d) =>
      let k := if q.kind == .const || q.kind == .resolve then (q.names[0]? >>= kinds.get?).getD 0 else 0
      let c : Contributor := {module := cm.name, contrib, view := key, digest := d, kinds := k}
      idx.insert q (((idx.find? q).getD #[]).push c)
    if countDeclarers then
      let names := items.filterMap fun (q, _) =>
        if q.kind == .const && q.field == .exact then q.names[0]? else none
      let (dups, ds) := names.foldl (init := (#[], ← m.declarers.get)) fun (dups, ds) n =>
        let count := (ds.find? n).getD 0 + 1
        (if count ≥ 2 then dups.push n else dups, ds.insert n count)
      m.declarers.set ds
      unless dups.isEmpty do
        let s ← m.duplicated.get
        m.duplicated.set (dups.foldl (·.insert ·) s)
    let s ← m.indexed.get
    m.indexed.set (s.insert slot)

/--
Adds each closure module's record to the build's index, at every view a selector can choose for it here (its loaded
view, its public view when its import is exported, its IR view, and its `inits` item), and counts each name's
declarers in loaded views, so that `closureLoads` looks only at names that two record views declare.
-/
def Memo.indexClosure (m : Memo) (c : Closure) (keys : Array ModuleKeys) : BaseIO Unit := do
  for cm in c.modules, k in keys do
    let contrib := cm.loaded.contrib
    m.indexItems cm k.hex (k.view cm.loadedView) (fun _ => contrib.items cm.loadedView cm.isExported) true
      cm.loadedView
    if let some v := cm.viewFor .publicConst then
      m.indexItems cm k.hex (k.view v) (fun _ => contrib.items v cm.isExported) false v
    m.indexItems cm k.hex (k.view cm.irView) (fun _ => contrib.items cm.irView cm.isExported) false cm.irView
    let initRuntime := cm.initRuntime c.inServer
    m.indexItems cm k.hex k.inits (fun _ =>
      (contrib.initsItem? cm.loadedView cm.irView initRuntime).toArray.map fun d =>
        (({kind := .inits} : Question).itemKey, d)) false

/-- The closure's `Answer.outside` digest (C1 R2): its toolchain modules (origin `toolchain`) outside the compiler's
identity (`isCompilerModule`) that the toolchain's manifest (`exact?`) lists, in import order, each with its row
(`outsideRow?`: the exact SHA-256 the manifest lists for each of its parts and for its contribution record).
`checkClosure` refuses a closure with a toolchain module the manifest does not list, so no decided closure leaves one
out. -/
public def Closure.outside? (c : Closure) (exact? : String → Option String) : Option Digest :=
  Lean.ModuleUsage.Answer.outside <| c.modules.filterMap fun cm => do
    guard (cm.origin == .toolchain && !isCompilerModule cm.name)
    outsideRow? exact? cm.name

/-- What answers one decision's questions over one closure. -/
public structure Answerer where
  closure : Closure
  /-- The build githash the compile would read (COMPILE.json's `toolchain_githash`), for `toolchainInfo`. -/
  githash : String
  memo : Memo
  answers : IO.Ref (Std.HashMap Question Answer)
  /-- The closure's `Closure.outside?`, which every answer mixes. -/
  outside? : Option Digest
  /-- Each closure module's names in the index, in the closure's order. -/
  keys : Array ModuleKeys

/-- The answerer of closure `c`, whose toolchain's manifest lists the exact SHA-256 `exact?` of each file. -/
public def Answerer.ofClosure (c : Closure) (githash : String) (memo : Memo) (exact? : String → Option String) :
    BaseIO Answerer := do
  let keys := c.modules.map (ModuleKeys.of · c.inServer)
  memo.indexClosure c keys
  return {closure := c, githash, memo, answers := ← IO.mkRef {}, outside? := c.outside? exact?, keys}

/-- The holders of an item under `q` in this closure, each through the view `q`'s selector chooses, in import order,
each with the kinds byte the index keeps for it (`Contributor.kinds`). -/
def Answerer.holdersKinds (a : Answerer) (q : Question) : BaseIO (Array (Name × UInt8 × Digest)) := do
  let some cs := (← a.memo.index.get).find? q.itemKey | return #[]
  let held := cs.filterMap fun c => do
    let i ← a.closure.position[c.module]?
    let cm ← a.closure.modules[i]?
    let k ← a.keys[i]?
    guard (k.hex == c.contrib && k.keyFor cm q == some c.view)
    return (i, c.module, c.kinds, c.digest)
  let held := if held.size ≥ 2 then held.qsort (fun x y => x.1 < y.1) else held
  return held.map fun (_, m, k, d) => (m, k, d)

/-- The holders of an item under `q` in this closure (`holdersKinds`), without their kinds. -/
def Answerer.holders (a : Answerer) (q : Question) : BaseIO (Array (Name × Digest)) := do
  return (← a.holdersKinds q).map fun (m, _, d) => (m, d)

/--
The ambiguous-declarer rule (r27.2, until the compiler's own answer names both declarers) over the holders `held` of
name `n`'s `resolve` key through a question's selector, each with its kinds byte (`ItemReads.declarers?`): why the
name's declarers in this closure are ambiguous, one module listing it with the kernel bit and another only as compiled
code (an IR-only declaration, or a name the compiler made, such as `foo._redArg`). Such a question's answer is
`Answer.first`'s, the first declarer of either kind, while the kernel reads the first declarer with the kernel bit, so a
change to the kernel declaration can leave the answer as it was (`usageCutoffCompiled` `kern_body` and
`collide_after`). `none` for a name that only compiled-only rows, or only kernel rows, declare.
-/
def ambiguousIn (n : Name) (held : Array (Name × UInt8 × Digest)) : Option String := do
  let (kernel, _, _) ← held.find? fun (_, k, _) => k &&& 1 != 0
  let (compiled, _, _) ← held.find? fun (_, k, _) => k &&& 1 == 0 && k &&& 2 != 0
  return s!"{n}: {kernel} declares it for the kernel, {compiled} only as compiled code"

/-- The keys an item question's answer reads (`reads`): its own, and for some kinds a `resolve` key that another part
of the answer reads. -/
public structure ItemReads where
  /-- The question's own key: the holders `Question.combine` folds. -/
  item : Question
  /-- An `entry` question of field `none` (C1 row 4): the `resolve` key of its key's name through `provider`, whose first
  holder is the declaring module, the one `getModuleHandleFor?` gives the compile, whose entries alone count. -/
  declarer? : Option Question := none
  /-- A `const` or `resolve` question: its name's `resolve` key through its own selector, whose holders' kinds the
  ambiguous-declarer rule reads (`ambiguousIn`). -/
  declarers? : Option Question := none

/--
What the answer to a question reads of a closure besides its entries (`Closure.entries`), its `outside` digest and the
build's githash, which any answer may read: nothing more (`closure`), the holders of a few keys (`items`), or every
record (`everything`). The full answerer reads holders only through it (`Answerer.compute`), and the delta takes a
question as unchanged when no key it reads changed, so one table serves both and a kind cannot be forgotten in one of
them.
-/
public inductive Reads where
  | closure
  | items (r : ItemReads)
  | everything

/-- The keys that `r` reads, each a question whose holders it reads (`Answerer.holders`); none for `closure` and
`everything`. -/
public def Reads.keys : Reads → Array Question
  | .items r => #[r.item] ++ r.declarer?.toArray ++ r.declarers?.toArray
  | _ => #[]

/-- What the answer to `q` reads (`Reads`): `closureLoads` every record (it compares every duplicated kernel name's
declarers); `toolchainInfo` and the kinds `Question.closureAnswer` answers from the closure's entries nothing more, nor
does an item question with no selector, which is never answered; every other kind its items (`ItemReads`). -/
public def reads (q : Question) : Reads :=
  match q.kind with
  | .closureLoads => .everything
  | .toolchainInfo => .closure
  | k =>
    if k.ofClosure || q.selector == .closure then .closure
    else .items {
      item := q
      declarer? := if k == .entry && q.field != .providers then
        some {kind := .resolve, names := #[q.names[1]!], selector := .provider} else none
      declarers? := if k == .const || k == .resolve then
        q.names[0]?.map fun n => {kind := .resolve, names := #[n], selector := q.selector} else none }

/-- The closure as `Question.closureAnswer` reads it: each module's `EffectiveImport`, in import order. -/
public def Closure.entries (c : Closure) : Array ClosureEntry := c.modules.map (·.entry)

/-- `cm`'s constant row of `n` in view `v`, if that view has one. -/
def ClosureModule.constRow? (cm : ClosureModule) (v : View) (n : Name) : Option ConstRow :=
  cm.loaded.contrib.consts.find? fun r => r.view == v && r.name == n

/-- C1 row 18 (`Answer.closureLoadsOf`): each declaration of a kernel constant in a closure module's loaded view,
with its exact digest, declarers in import order. Only names that two indexed record views declare can have two
declarers. -/
def Answerer.closureLoads (a : Answerer) : BaseIO Digest := do
  let mut rows := #[]
  for n in (← a.memo.duplicated.get).fold (·.push ·) #[] do
    for (m, d) in ← a.holders (declarerQuestion n) do
      let some cm := a.closure.find? m | continue
      if (cm.constRow? cm.loadedView n).any (·.kinds &&& 1 != 0) then rows := rows.push (n, m, d)
  return Lean.ModuleUsage.Answer.closureLoadsOf rows

/-- A view as people read it. -/
def viewText : View → String
  | .plain => "plain" | .exported => "exported" | .private => "private" | .ir => "IR only"

/-- What people read for an answer `d` to `q` that module `provider?` gives, in closure `c` of a compile whose build
githash is `githash`. It takes these two and not the answerer, which an answer's lazy text would then keep alive
through the answerer's own map of answers. -/
def answerText (c : Closure) (githash : String) (q : Question) (d : Digest) (provider? : Option Name) :
    String := Id.run do
  if let some label := q.answerLabel? d then return label
  match q.kind, provider? with
  | .resolve, some m =>
    let some cm := c.find? m | return m.toString
    let row? := (cm.viewFor q.selector).bind (cm.constRow? · q.names[0]!)
    return row?.elim m.toString fun r => s!"{m} ({kindsLabel r.kinds})"
  | .module, _ =>
    return (c.find? q.names[0]!).elim d.hex fun cm => s!"{viewText cm.loadedView} ({entryText cm.entry})"
  | .moduleIdx, _ => return (c.position[q.names[0]!]?).elim d.hex toString
  | .toolchainInfo, _ => return githash
  | _, some m => return s!"{d.hex} ({m})"
  | _, none => return d.hex

/-- The answer to `q` in this closure: every holder it folds comes through `reads q` and nowhere else. -/
def Answerer.compute (a : Answerer) (q : Question) : BaseIO Answer := do
  let (digest, provider?, ambiguous?) ← match q.kind, reads q with
    | .closureLoads, _ => pure (← a.closureLoads, none, none)
    | .toolchainInfo, _ => pure (Lean.ModuleUsage.Answer.toolchainInfo a.githash, none, none)
    | _, .items r =>
      let held ← a.holders r.item
      -- an `entry` question of field `none`: only the declaring module's entries count
      let held ← match r.declarer? with
        | some d => pure <| match (← a.holders d)[0]? with
          | some (declarer, _) => held.filter (·.1 == declarer)
          | none => #[]
        | none => pure held
      let ambiguous? ← match r.declarers? with
        | some d => pure (ambiguousIn q.names[0]! (← a.holdersKinds d))
        | none => pure none
      pure (Question.combine q held, held[0]?.map (·.1), ambiguous?)
    | kind, _ =>
      if kind.ofClosure then pure ((Question.closureAnswer q a.closure.entries).getD Digest.absent, none, none)
      else return Answer.unanswered "an item question with no selector"
  -- what people read is the answer itself, made only when printed; what is compared is the answer with the closure's
  -- `outside` digest mixed in
  let closure := a.closure
  let githash := a.githash
  return {
    digest := Lean.ModuleUsage.Answer.mixOutside digest a.outside?
    provider? := provider?
    textThunk := Thunk.mk fun _ => answerText closure githash q digest provider?
    ambiguous? := ambiguous? }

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
    if new.holds d then none else some (q, Answer.ofRecorded q d, new)

/-- The first question of `t`'s table whose name's declarers are ambiguous (`ambiguousIn`), with why. -/
public def firstAmbiguous (t : Trace) (answer : Question → Answer) : Option (Question × String) :=
  t.questions.findSome? fun (q, _) => (answer q).ambiguous?.map (q, ·)

end Lake.Usage
