import Lake.Build.Usage.SelfCheck
import Lean.Util.ModuleUsage.Trace
import Lake.Build.Usage.ToolchainIndex

/-!
Lake's answers from contribution records (C1, R1-R6), over synthetic records of a root that imports a few modules.

For every keyed kind: no holder answers `absent` (R1); a closure module that adds, removes or changes an item under the
key changes the answer; a module that joins or leaves with no item under the key, or a move of modules that hold none,
leaves it as it is (R2); two holders that swap their order change an ordered answer (R3). Then the kinds with rules of
their own: `entry` with field `none` reads the key's declaring module alone, with `providers` every holder (C1 row 4);
`resolve` of a missing name becomes the joined declarer's answer; `ns` is `public` when a holder's import is
exported, and stays so when a second module registers the namespace; a compatible duplicate that becomes conflicting
changes `closureLoads`; `extra` and its field `decl`, `header`, `modEntries`, `allConsts`; the closure kinds
(`module`, `modules`, `moduleIdx`, `moduleOrder`, `modulesUnder`); `toolchainInfo`. Then the views (R6): each
question's selector chooses each contributor's view from its effective import, and only that view's rows answer.
Every answer is computed twice: from the records, and from the memo saved as a stored toolchain index and mapped
back (`roundtrip`), digest for digest.
-/

open Lean Lean.ModuleUsage Lake Lake.Usage

/-- A distinct nonzero digest per `n`. -/
def dig (n : Nat) : Digest := ⟨0x5eed, n.toUInt64 + 1⟩

/-- `q` with the selector its kind's reads go through by default. -/
def ask (q : Question) : Question := {q with selector := q.kind.defaultSelector}

/-- The record of `m`, outside the module system, importing `imports` (no implicit `Init`), holding nothing. -/
def record (m : Name) (imports : Array Name := #[]) : Contrib :=
  {module := m, isModule := false, isPrelude := true, imports := imports.map ({module := ·}), outputs := #[]}

/-- The record of the `module` file `m`, importing `imports`. -/
def modRecord (m : Name) (imports : Array Import := #[]) : Contrib :=
  {module := m, isModule := true, isPrelude := true, imports, outputs := #[]}

/-- The views a synthetic record holds: a non-module file's one view; a `module` file's two `.olean` views and its IR
part. -/
def viewsOf (c : Contrib) : Array View := if c.isModule then #[.exported, .private, .ir] else #[.plain]

/-- `memo` saved as a stored toolchain index of the records `records` (path and SHA-256, under `recordDir`) and mapped
back into a new memo (`ToolchainIndex.ofMemo`, `CompactedRegion`, `ToolchainIndex.seed`), as a later build seeds its
memo from the store. Each record's file gets a stamp that no file has, so the later build reads every record again. -/
def roundtrip (memo : Memo) (records : Array (String × Sha256)) (recordDir : String) : IO Memo := do
  for (path, sha256) in records do
    memo.files.modify (·.insert path {stamp := default, sha256})
  let t ← ToolchainIndex.ofMemo memo "roundtrip" recordDir
  let (_, file) ← IO.FS.createTempFile
  discard <| unsafe (CompactedRegion.save file `usageAnswerRoundtrip t #[] none : IO Compactor)
  let (t', _) ← unsafe (CompactedRegion.read (α := ToolchainIndex) file #[] : IO (ToolchainIndex × CompactedRegion))
  IO.FS.removeFile file
  let seeded ← Memo.new
  ToolchainIndex.seed seeded t' recordDir
  return seeded

/-- The answer to `q` for a root that imports `imports`, over the records `recs`; each module's `importArts` entry has
origin `toolchain` (its parts as a toolchain module has them: a `module` file's three `.olean` parts and its IR, any
other file's `.olean`), whose manifest lists the exact SHA-256 `exact?` of each file. The memo saved as a stored
toolchain index and mapped back (`roundtrip`) must give the same answer, digest for digest. -/
def answerIn (recs : Array Contrib) (imports : Array Import) (q : Question) (githash := "g")
    (rootIsModule := false) (exact? : String → Option String := fun _ => none) : IO Answer := do
  let memo ← Memo.new
  let src : ContribSource := fun m => do
    let some c := recs.find? (·.module == m) | throw <| IO.userError s!"no record of {m}"
    let c := c.withViews (viewsOf c)
    return {contrib := c, sha256 := sha256Bytes c.encode, path := s!"{m}.qcontrib"}
  let importArts : NameMap ImportArtifacts := recs.foldl (init := {}) fun arts c =>
    let f (ext : String) : System.FilePath := s!"{c.module}.{ext}"
    arts.insert c.module {
      toArrays := if c.isModule then #[#[f "olean", f "olean.server", f "olean.private"], #[f "ir.sig", f "ir"]]
        else #[#[f "olean"]]
      origin? := some .toolchain }
  let closure ← Closure.ofSetup {name := `Root, importArts} src imports rootIsModule
  let a ← Answerer.ofClosure closure githash memo exact?
  let ans ← a.answer q
  let records := recs.map fun c => (s!"{c.module}.qcontrib", sha256Bytes (c.withViews (viewsOf c)).encode)
  let stored ← Answerer.ofClosure closure githash (← roundtrip memo records "") exact?
  let ans' ← stored.answer q
  unless ans'.digest == ans.digest do
    throw <| IO.userError
      s!"{q.render}: the stored toolchain index answers {ans'.digest.hex}, the records {ans.digest.hex}"
  return ans

/-- The answer to `q` for a root that imports `roots` (with `importAll` where `all`), over the records `recs`. -/
def answerOf (recs : Array Contrib) (roots : Array Name) (q : Question) (githash := "g") (rootIsModule := false)
    (all : Array Name := #[]) : IO Answer :=
  answerIn recs (roots.map fun m => ({module := m, importAll := all.contains m} : Import)) q githash rootIsModule

def check (failures : IO.Ref (Array String)) (ok : Bool) (what : String) : IO Unit := do
  if ok then IO.println s!"ok: {what}" else
    IO.println s!"FAIL: {what}"
    failures.modify (·.push what)

/-- A keyed kind: its question, and how a record comes to hold variant `n` of an item under its key. Ordered kinds
also change when two holders swap. -/
structure KeyedCase where
  q : Question
  add : Nat → Contrib → Contrib
  ordered : Bool := true

def constRow (n : Nat) (field : Field) (kinds : UInt8 := 1) (view : View := .plain) (name : Name := `X) : ConstRow :=
  let d := dig n
  match field with
  | .semantic => {view, name, kinds, semantic := d}
  | .exact => {view, name, kinds, exact := d}
  | .value => {view, name, kinds, value := d}
  | .sig => {view, name, kinds, sig := d}
  | _ => {view, name, kinds}

def keyedCases : Array KeyedCase := #[
  {q := {kind := .const, names := #[`X], field := .semantic}, add := fun n c => {c with consts := #[constRow n .semantic]}},
  {q := {kind := .const, names := #[`X], field := .exact}, add := fun n c => {c with consts := #[constRow n .exact]}},
  {q := {kind := .const, names := #[`X], field := .value}, add := fun n c => {c with consts := #[constRow n .value]}},
  {q := {kind := .const, names := #[`X], field := .sig}, add := fun n c => {c with consts := #[constRow n .sig]}},
  {q := {kind := .resolve, names := #[`X]},
   add := fun n c => {c with consts := #[constRow 0 .semantic (kinds := (n + 1).toUInt8)]}},
  {q := {kind := .entry, names := #[`ext, `X], field := .providers},
   add := fun n c => {c with entries := #[(.plain, `ext, `X, dig n)]}},
  {q := {kind := .scope, names := #[`ext, `N]},
   add := fun n c => {c with scopedEntries := #[(.plain, `ext, `N, dig n)]}},
  {q := {kind := .index, names := #[`ext], words := #[1, 2]},
   add := fun n c => {c with index := #[(.plain, `ext, #[1, 2], dig n)]}},
  {q := {kind := .inst, names := #[`C]}, add := fun n c => {c with instances := #[(.plain, `C, dig n)]}},
  {q := {kind := .code, names := #[`X]}, add := fun n c => {c with code := #[(.plain, `X, dig n)]}},
  {q := {kind := .spec, words := #[5, 6]}, add := fun n c => {c with spec := #[(.plain, #[5, 6], dig n)]}},
  {q := {kind := .whole, names := #[`ext]}, add := fun n c => {c with whole := #[(.plain, `ext, dig n)]}},
  {q := {kind := .tables}, add := fun n c => {c with tables := #[(.plain, dig n)]}},
  {q := {kind := .inits}, add := fun n c => {c with inits := #[(.plain, `I, .anonymous, dig n, .absent, false)]}}]

def keyed (failures : IO.Ref (Array String)) (k : KeyedCase) : IO Unit := do
  let q := ask k.q
  let l := q.render
  let a := record `A
  let b := record `B
  let j := record `J
  let none ← answerOf #[a, b] #[`A, `B] q
  check failures (none.digest == Digest.absent) s!"{l}: no holder answers absent"
  let held ← answerOf #[a, k.add 0 b] #[`A, `B] q
  check failures (held.digest != none.digest) s!"{l}: a module that adds an item changes the answer (and removing it)"
  let changed ← answerOf #[a, k.add 1 b] #[`A, `B] q
  check failures (changed.digest != held.digest) s!"{l}: a module that changes its item changes the answer"
  let joined ← answerOf #[a, k.add 0 b, j] #[`A, `J, `B] q
  check failures (joined.digest == held.digest) s!"{l}: a module that joins with no item leaves the answer"
  let left ← answerOf #[k.add 0 b] #[`B] q
  check failures (left.digest == held.digest) s!"{l}: a module that leaves with no item leaves the answer"
  let moved ← answerOf #[a, k.add 0 b] #[`B, `A] q
  check failures (moved.digest == held.digest) s!"{l}: a move of a module with no item leaves the answer"
  if k.ordered then
    let ab ← answerOf #[k.add 0 a, k.add 1 b] #[`A, `B] q
    let ba ← answerOf #[k.add 0 a, k.add 1 b] #[`B, `A] q
    check failures (ab.digest != ba.digest) s!"{l}: two holders that swap change the answer"
    let jab ← answerOf #[k.add 0 a, k.add 1 b, j] #[`J, `A, `B] q
    check failures (jab.digest == ab.digest) s!"{l}: only the holders' relative order counts (R3)"

/-- C1 row 4's two fields over the same records: `A` declares `X` and holds an entry under it, `J` holds one under `X`
without declaring it. Field `none` (a declaring-module reader: a map, tag or attribute lookup) answers from `A` alone,
so `J`'s entry never counts and a key no module declares is absent; field `providers` (an all-contributors reader: the
indirect lookup, a keyed-entries lookup) answers from both. -/
def entryFields (failures : IO.Ref (Array String)) : IO Unit := do
  let declarer (n : Nat) := {record `A with consts := #[constRow 0 .semantic], entries := #[(.plain, `ext, `X, dig n)]}
  let other := {record `J with entries := #[(.plain, `ext, `X, dig 7)]}
  let ask' (f : Field) : Question := ask {kind := .entry, names := #[`ext, `X], field := f}
  let alone ← answerOf #[declarer 1] #[`A] (ask' .none)
  check failures (alone.digest == Lean.ModuleUsage.Answer.ordered #[(`A, dig 1)])
    "entry none: the declaring module's entries"
  let withOther ← answerOf #[declarer 1, other] #[`A, `J] (ask' .none)
  check failures (withOther.digest == alone.digest) "entry none: another module's entry under the key never counts"
  let changed ← answerOf #[declarer 2, other] #[`A, `J] (ask' .none)
  check failures (changed.digest != alone.digest) "entry none: the declaring module's change changes it"
  let undeclared ← answerOf #[record `A, other] #[`A, `J] (ask' .none)
  check failures (undeclared.digest == Digest.absent) "entry none: absent when no module declares the key"
  let pAlone ← answerOf #[declarer 1] #[`A] (ask' .providers)
  let pWithOther ← answerOf #[declarer 1, other] #[`A, `J] (ask' .providers)
  check failures (pWithOther.digest != pAlone.digest) "entry providers: another module's entry under the key counts"
  let pUndeclared ← answerOf #[record `A, other] #[`A, `J] (ask' .providers)
  check failures (pUndeclared.digest == Lean.ModuleUsage.Answer.ordered #[(`J, dig 7)])
    "entry providers: a key no module declares is answered by its holders"

/-- The views (R6), each over a root `module` file whose imports are `module` files. -/
def views (failures : IO.Ref (Array String)) : IO Unit := do
  let viewOf (recs : Array Contrib) (imports : Array Import) (q : Question) : IO Digest :=
    return (← answerIn recs imports q (rootIsModule := true)).digest
  let constX (s : Selector) : Question := {kind := .const, names := #[`X], selector := s, field := .semantic}
  let entryX : Question := {kind := .entry, names := #[`ext, `X], selector := .loaded, field := .providers}
  -- one module reached by plain, `public`, `import all` and `meta` paths: Lean's fixed point, in any order
  let l := {modRecord `L with consts := #[constRow 3 .semantic (view := .private)]}
  let a := modRecord `A #[{module := `L, importAll := true, isExported := false}]
  let b := modRecord `B #[{module := `L}]
  let c := modRecord `C #[{module := `L}]
  let recs := #[l, a, b, c]
  let paths : Array Import := #[{module := `B}, {module := `A, importAll := true, isExported := false},
    {module := `C, isMeta := true}]
  let fixedPoint := Lean.ModuleUsage.Answer.closureEntry {
    module := `L, importAll := true, isExported := true, isMeta := false, irPhases := .all, hasData := true,
    hasIR := true }
  let qmL : Question := {kind := .module, names := #[`L]}
  check failures ((← viewOf recs paths qmL) == fixedPoint)
    "views: a module reached by plain, public, import all and meta paths has Lean's effective import"
  check failures ((← viewOf recs paths.reverse qmL) == fixedPoint)
    "views: the paths in another order give the same effective import"
  check failures ((← viewOf recs paths (constX .privateConst)) == dig 3 &&
      (← viewOf recs paths.reverse (constX .privateConst)) == dig 3)
    "views: a reorder that leaves the effective import leaves the answer (L's private row through import all)"
  -- a key only one view holds: each selector reads its own view, with no fallback
  let lp := {modRecord `L with
    consts := #[constRow 1 .semantic (view := .private), constRow 4 .semantic (view := .exported) (name := `Y)]
    entries := #[(.private, `ext, `X, dig 2)] }
  let pubAll : Array Import := #[{module := `L, importAll := true}]
  check failures ((← viewOf #[lp] pubAll (constX .publicConst)) == Digest.absent)
    "views: a private-only constant is absent through publicConst"
  check failures ((← viewOf #[lp] pubAll (constX .privateConst)) == dig 1)
    "views: a private-only constant is present through privateConst for an import all importer"
  check failures ((← viewOf #[lp] pubAll entryX) == Lean.ModuleUsage.Answer.ordered #[(`L, dig 2)])
    "views: a private-only entry is present through loaded for an import all importer"
  check failures ((← viewOf #[lp] #[{module := `L}] entryX) == Digest.absent)
    "views: a private-only entry is absent through loaded for a plain importer"
  let constY (s : Selector) : Question := {kind := .const, names := #[`Y], selector := s, field := .semantic}
  check failures ((← viewOf #[lp] pubAll (constY .privateConst)) == Digest.absent)
    "views: an exported-only constant is absent through privateConst for an import all importer (no fallback)"
  check failures ((← viewOf #[lp] pubAll (constY .publicConst)) == dig 4)
    "views: an exported-only constant is present through publicConst"
  -- the effective `isExported` is part of a publicConst answer
  let le := {modRecord `L with consts := #[constRow 5 .semantic (view := .exported)]}
  check failures ((← viewOf #[le] #[{module := `L, isExported := false}] (constX .publicConst)) == Digest.absent &&
      (← viewOf #[le] #[{module := `L}] (constX .publicConst)) == dig 5)
    "views: an import turned exported with unchanged rows changes a publicConst answer"
  check failures ((← viewOf #[le] #[{module := `L, isExported := false}] (constX .privateConst)) == dig 5)
    "views: a private import's constants answer through privateConst"
  -- IR rows follow `hasIR`, and initializers `irPhases`
  let lc := {modRecord `L with
    code := #[(.exported, `f, dig 6), (.ir, `f, dig 7)]
    inits := #[(.exported, `i1, .anonymous, dig 8, .absent, true), (.exported, `i2, .anonymous, dig 9, .absent, false)] }
  let codeF : Question := {kind := .code, names := #[`f], selector := .ir}
  check failures ((← viewOf #[lc] #[{module := `L}] codeF) == dig 6)
    "views: code through ir comes from the exported view when no IR part is loaded"
  check failures ((← viewOf #[lc] #[{module := `L, isMeta := true}] codeF) == dig 7)
    "views: code through ir comes from the IR part when a meta import loads it"
  check failures ((← viewOf #[lc] #[{module := `L, importAll := true}] codeF) == dig 7)
    "views: code through ir comes from the IR part when import all loads it"
  let initsQ : Question := {kind := .inits, selector := .ir}
  let runtime ← viewOf #[lc] #[{module := `L}] initsQ
  let comptime ← viewOf #[lc] #[{module := `L, isMeta := true}] initsQ
  let metaOnly ← viewOf #[{lc with inits := #[(.exported, `i1, .anonymous, dig 8, .absent, true)]}] #[{module := `L}]
    initsQ
  check failures (runtime != comptime) "views: a module's initializers change with its irPhases"
  check failures (runtime == metaOnly && runtime != Digest.absent)
    "views: at runtime phases only the meta initializers run"
  -- a contributor imported without its data answers loaded questions from its IR part, never its exported rows
  let lo := {modRecord `L with entries := #[(.exported, `ext, `X, dig 10), (.ir, `ext, `X, dig 11)]}
  let co := modRecord `C #[{module := `L, isMeta := true, isExported := false}]
  let irOnly : Array Import := #[{module := `C, isMeta := true}]
  check failures ((← viewOf #[lo, co] irOnly entryX) == Lean.ModuleUsage.Answer.ordered #[(`L, dig 11)])
    "views: an IR-only import answers loaded questions from its IR part"
  check failures ((← viewOf #[lo, co] irOnly qmL) == Lean.ModuleUsage.Answer.closureEntry {
      module := `L, importAll := false, isExported := false, isMeta := true, irPhases := .comptime, hasData := false,
      hasIR := true })
    "views: the IR-only import has no data"

/-- Keyed entries (PC-S3-entries, R2.6.1): `entry ext k` with field `providers` (as `findEntries` asks it) over the
stored keys of several contributors' `entries`. -/
def keyedEntries (failures : IO.Ref (Array String)) : IO Unit := do
  let qk := ask {kind := .entry, names := #[`ext, `k], field := .providers}
  let qj := ask {kind := .entry, names := #[`ext, `j], field := .providers}
  let under (key : Name) (d : Digest) (c : Contrib) : Contrib := {c with entries := c.entries.push (.plain, `ext, key, d)}
  let ans (recs : Array Contrib) (roots : Array Name) (q : Question) : IO Digest :=
    return (← answerOf recs roots q).digest
  let a := record `A
  let b := record `B
  let m := record `M
  check failures ((← ans #[a, b] #[`A, `B] qk) == Digest.absent) "keyed entries: no holder of k answers absent"
  let k1 ← ans #[a, under `k (dig 1) b] #[`A, `B] qk
  check failures (k1 != Digest.absent) "keyed entries: an entry under k in a contributor changes entry(ext, k)"
  check failures ((← ans #[a, under `k (dig 1) b] #[`A, `B] (ask {kind := .entry, names := #[`ext, `k]})) ==
      Digest.absent)
    "keyed entries: with field none (the key's declaring module only) a key no module declares answers absent"
  check failures ((← ans #[a, under `k (dig 1) b] #[`A, `B] qj) == Digest.absent)
    "keyed entries: an entry under k leaves entry(ext, j)"
  let both ← ans #[under `k (dig 1) a, under `k (dig 2) b] #[`A, `B] qk
  check failures (both == Answer.ordered #[(`A, dig 1), (`B, dig 2)])
    "keyed entries: a key two contributors hold answers both items, with their modules, in import order"
  check failures ((← ans #[under `k (dig 1) a, under `k (dig 1) b] #[`A, `B] qk) !=
      (← ans #[under `k (dig 1) a, b] #[`A, `B] qk))
    "keyed entries: two modules holding equal entries differ from one"
  check failures ((← ans #[under `k (dig 1) a, under `k (dig 2) b] #[`B, `A] qk) != both)
    "keyed entries: two holders of k that swap change the answer"
  check failures ((← ans #[under `k (dig 1) a, under `k (dig 2) b, m] #[`M, `A, `B] qk) == both &&
      (← ans #[under `k (dig 1) a, under `k (dig 2) b, m] #[`A, `M, `B] qk) == both)
    "keyed entries: a module with no entry under k joining or moving leaves the answer"
  let unv ← answerOf #[a, under `k unvouchedDigest b] #[`A, `B] qk
  check failures (!unv.holds unv.digest && !unv.holds k1)
    "keyed entries: an unvouched entry under k makes the answer never hold"

def main : IO UInt32 := do
  let failures ← IO.mkRef #[]
  for k in keyedCases do keyed failures k
  let a := record `A
  let b := record `B
  -- `resolve` of a name nobody declared becomes the joined declarer's answer
  let qr := ask {kind := .resolve, names := #[`X]}
  let missing ← answerOf #[a, b] #[`A, `B] qr
  let declJ := {record `J with consts := #[constRow 0 .semantic]}
  let joinedDecl ← answerOf #[a, b, declJ] #[`A, `J, `B] qr
  let alone ← answerOf #[declJ] #[`J] qr
  check failures (missing.digest == Digest.absent) "resolve X: absent while no module declares X"
  check failures (joinedDecl.digest == alone.digest && joinedDecl.digest != Digest.absent)
    "resolve X: a joined declarer's answer"
  check failures (joinedDecl.provider? == some `J) "resolve X: the joined declarer gives the answer"
  -- R1: "absent" is an answer, so a recorded absent that a joined declarer now answers is a change
  let absentTrace : Trace := {
    module := `Root, identity := .empty, githash := "g", runtimeDigest := none, questions := #[(qr, missing.digest)] }
  check failures ((firstChanged absentTrace fun _ => joinedDecl).isSome)
    "resolve X: a recorded absent answer that a joined declarer now answers is a change (R1)"
  check failures ((firstChanged absentTrace fun _ => missing).isNone)
    "resolve X: a recorded absent answer that is still absent holds"
  -- `ns`: absent until a module registers the namespace, `public` when a registering module's import is exported,
  -- and it stays `public` when a second module registers it
  let qn := ask {kind := .ns, names := #[`N]}
  let nsRec (m : Name) : Contrib := {modRecord m with namespaces := #[(.exported, `N, .public)]}
  let nsIn (recs : Array Contrib) (imports : Array Import) : IO Digest :=
    return (← answerIn recs imports qn (rootIsModule := true)).digest
  let pub ← nsIn #[nsRec `A, modRecord `B] #[{module := `A}, {module := `B}]
  check failures ((← nsIn #[modRecord `A, modRecord `B] #[{module := `A}, {module := `B}]) == Digest.absent)
    "ns N: absent while no module registers it"
  check failures (pub == Lean.ModuleUsage.Answer.visibility .public) "ns N: public through an exported import"
  check failures ((← nsIn #[nsRec `A] #[{module := `A, isExported := false}]) ==
      Lean.ModuleUsage.Answer.visibility .private)
    "ns N: private through a private import"
  check failures ((← nsIn #[nsRec `A, nsRec `B] #[{module := `A}, {module := `B}]) == pub)
    "ns N: stays public when a second module registers it"
  check failures ((← nsIn #[nsRec `A, nsRec `B] #[{module := `A}, {module := `B, isExported := false}]) == pub)
    "ns N: stays public when a second module registers it through a private import"
  -- a compatible duplicate that becomes conflicting changes `closureLoads`
  let ql : Question := {kind := .closureLoads}
  let dupA := {a with consts := #[constRow 0 .exact]}
  let compatible ← answerOf #[dupA, {b with consts := #[constRow 0 .exact]}] #[`A, `B] ql
  let conflicting ← answerOf #[dupA, {b with consts := #[constRow 1 .exact]}] #[`A, `B] ql
  let single ← answerOf #[dupA, b] #[`A, `B] ql
  check failures (compatible.digest != conflicting.digest) "closureLoads: a compatible duplicate that conflicts"
  check failures (single.digest != compatible.digest) "closureLoads: a new duplicate"
  -- `extra B`: B's module digest, which any section of B moves and A does not
  let qe := ask {kind := .extra, names := #[`B]}
  let e0 ← answerOf #[a, b] #[`A, `B] qe
  let e1 ← answerOf #[a, {b with whole := #[(.plain, `ext, dig 0)]}] #[`A, `B] qe
  let e2 ← answerOf #[{a with whole := #[(.plain, `ext, dig 0)]}, b] #[`A, `B] qe
  check failures (e0.digest != e1.digest) "extra B: changes with B's records"
  check failures (e0.digest == e2.digest) "extra B: does not change with A's records"
  -- `extra B X decl` (S5k): the node digest of B's declaration X; B's other declarations and A's leave it
  let qd := ask {kind := .extra, names := #[`B, `X], field := .decl}
  let xy (x y : Nat) (c : Contrib) : Contrib :=
    {c with consts := #[constRow x .semantic, constRow y .semantic (name := `Y)]}
  let d0 ← answerOf #[a, xy 0 5 b] #[`A, `B] qd
  check failures (d0.digest == dig 0 && d0.provider? == some `B) "extra B X decl: X's node digest in B"
  check failures ((← answerOf #[a, xy 1 5 b] #[`A, `B] qd).digest != d0.digest)
    "extra B X decl: changes with X's node digest"
  check failures ((← answerOf #[a, xy 0 6 b] #[`A, `B] qd).digest == d0.digest)
    "extra B X decl: another declaration of B leaves it (the whole `extra B` changes)"
  check failures ((← answerOf #[xy 2 7 a, xy 0 5 b] #[`A, `B] qd).digest == d0.digest)
    "extra B X decl: another module's X leaves it"
  check failures ((← answerOf #[a, xy 0 5 b, record `J0] #[`J0, `A, `B] qd).digest == d0.digest)
    "extra B X decl: an unrelated join and move leave it"
  check failures ((← answerOf #[a, {b with consts := #[constRow 5 .semantic (name := `Y)]}] #[`A, `B] qd).digest ==
      Digest.absent)
    "extra B X decl: absent when B declares no X (R1)"
  check failures ((← answerOf #[a, xy 0 5 b] #[`A, `B] qe).digest != d0.digest)
    "extra B X decl: another question than `extra B`"
  -- field `decl` decodes only on `extra` and only with two names (fail-closed)
  let qtraceOf (q : Question) : Trace := {
    module := `Root, identity := ByteArray.mk (Array.replicate 32 0), githash := "g", runtimeDigest := none,
    questions := #[(q, dig 0)], classes := #[#[.exact]] }
  let qdl : Question := {qd with selector := .loaded}
  check failures ((Trace.decode? (qtraceOf qdl).encode).toOption.map (·.questions) == some #[(qdl, dig 0)])
    "extra B X decl: a trace round-trips it"
  let refused (q : Question) (msg : String) : Bool :=
    match Trace.decode? (qtraceOf q).encode with
    | .error e => (e.splitOn msg).length > 1
    | .ok _ => false
  check failures (refused {qdl with names := #[`B]} "a extra question has 1 names, not 2")
    "extra decl with one name: refused"
  check failures (refused {qdl with field := .sig} "a extra question has 2 names, not 1")
    "extra with two names and field sig: refused"
  check failures (refused {qdl with names := #[`B], field := .sig} "a extra question has field sig")
    "extra with field sig: refused"
  check failures (refused {kind := .const, names := #[`X], selector := .privateConst, field := .decl}
      "a const question has field decl")
    "const with field decl: refused"
  -- an unknown field tag decodes to no field, never to the default one (`Field` has a `none` constructor)
  let fieldOf := Lean.ModuleUsage.Field.ofTag?
  check failures (fieldOf 8 == some .decl && fieldOf 10 == Option.none && fieldOf 255 == Option.none)
    "field tags: 8 is decl, 10 and 255 are unknown"
  -- `header B`
  let qh := ask {kind := .header, names := #[`B]}
  let hdr (n : Nat) (c : Contrib) : Contrib := {c with header := #[(.plain, dig n)]}
  let h0 ← answerOf #[a, hdr 0 b] #[`A, `B] qh
  let h1 ← answerOf #[a, hdr 1 b] #[`A, `B] qh
  let h2 ← answerOf #[hdr 1 a, hdr 0 b] #[`A, `B] qh
  check failures (h0.digest != h1.digest && h0.digest == h2.digest) "header B: B's header, not A's"
  -- `modEntries ext B`
  let qm := ask {kind := .modEntries, names := #[`ext, `B]}
  let me (n : Nat) (c : Contrib) : Contrib := {c with modEntries := #[(.plain, `ext, dig n)]}
  let m0 ← answerOf #[a, me 0 b] #[`A, `B] qm
  let m1 ← answerOf #[a, me 1 b] #[`A, `B] qm
  let m2 ← answerOf #[me 1 a, me 0 b] #[`A, `B] qm
  check failures (m0.digest != m1.digest && m0.digest == m2.digest) "modEntries ext B: B's entries, not A's"
  -- `allConsts`
  let qa := ask {kind := .allConsts}
  let a0 ← answerOf #[{a with consts := #[constRow 0 .semantic]}, b] #[`A, `B] qa
  let a1 ← answerOf #[{a with consts := #[constRow 1 .semantic]}, b] #[`A, `B] qa
  check failures (a0.digest != a1.digest) "allConsts: changes with a constant of any closure module"
  -- a constant's statement apart from its value: an edit of the value alone holds the `sig` answer and changes the
  -- `value` one, from the same row
  let qs := ask {kind := .const, names := #[`X], field := .sig}
  let qv := ask {kind := .const, names := #[`X], field := .value}
  let row (v : Nat) : ConstRow :=
    {view := .plain, name := `X, kinds := 1, semantic := dig (10 + v), exact := dig (20 + v), value := dig (30 + v),
     sig := dig 40}
  let s0 ← answerOf #[{a with consts := #[row 0]}, b] #[`A, `B] qs
  let s1 ← answerOf #[{a with consts := #[row 1]}, b] #[`A, `B] qs
  let v0 ← answerOf #[{a with consts := #[row 0]}, b] #[`A, `B] qv
  let v1 ← answerOf #[{a with consts := #[row 1]}, b] #[`A, `B] qv
  check failures (s1.holds s0.digest && s0.digest == dig 40 && !v1.holds v0.digest)
    "const sig and value: a value edit holds the sig answer and changes the value answer"
  -- fail-closed (Global constraints): a `const` question whose field tag no field has (9) makes a `.qtrace`
  -- unreadable, and the decoder's error names the tag; a known field tag (3, `value`) in the same place decodes. The
  -- trace holds one question and no command, so its question table is its last 24 bytes before the two empty tables
  -- (kind, name count, name id, word count, selector, field, 16-byte answer, then its class list: one class, `exact`),
  -- and the table's SHA-256 follows the magic, the version and the question count; the patch rewrites the field byte
  -- and that SHA-256 alone.
  let tq0 : Question := {kind := .const, names := #[`X], selector := .publicConst, field := .sig}
  let tq : Trace := {
    module := `B, identity := ⟨(List.replicate 32 (0 : UInt8)).toArray⟩, githash := "g", runtimeDigest := none,
    questions := #[(tq0, dig 1)], classes := #[#[.exact]]}
  let bytes := tq.encode
  let tableLen := 24
  let tableAt := bytes.size - 2 - tableLen
  let table := bytes.extract tableAt (tableAt + tableLen)
  let framed := (Trace.decode? bytes).isOk && bytes.extract 6 38 == Lean.ModuleUsage.sha256 table &&
    table.get! 0 == QKind.const.tag && table.get! 5 == Field.sig.tag
  check failures framed
    "const field tag: the one-question trace decodes, and its question table and field byte are where the patch writes"
  let patch (f : UInt8) : ByteArray :=
    let t := table.set! 5 f
    bytes.extract 0 6 ++ Lean.ModuleUsage.sha256 t ++ bytes.extract 38 tableAt ++ t ++
      bytes.extract (tableAt + tableLen) bytes.size
  -- Tag 10 is chosen as one no field has (`Field.ofTag?`: 9 is `providers`, 11 `isModule`); a tag given to a field
  -- later needs another unused one here
  let refused := match Trace.decode? (patch 10) with
    | .error e => (e.splitOn "unknown field 10").length > 1
    | .ok _ => false
  let known := match Trace.decode? (patch Field.value.tag) with
    | .ok t => t.questions.map (·.1.field) == #[.value]
    | .error _ => false
  check failures (framed && refused && known)
    "const field tag 10: the trace is refused, naming `unknown field 10`; field tag 3 in its place decodes as `value`"
  -- an item question with no selector cannot be answered, so it holds nothing
  let bare ← answerOf #[a, b] #[`A, `B] {kind := .tables}
  check failures (!bare.holds Digest.absent) "an item question with the closure selector holds no recorded answer"
  -- the closure kinds
  let j := record `J
  let qmod : Question := {kind := .module, names := #[`B]}
  let out ← answerOf #[a] #[`A] qmod
  let inB ← answerOf #[a, b] #[`A, `B] qmod
  let inBJ ← answerOf #[a, b, j] #[`A, `B, `J] qmod
  check failures (out.digest == Digest.absent && inB.digest != out.digest) "module B: absent until B joins"
  check failures (inBJ.digest == inB.digest) "module B: an unrelated join leaves it"
  let qidx : Question := {kind := .moduleIdx, names := #[`B]}
  let i0 ← answerOf #[a, b] #[`A, `B] qidx
  let iBefore ← answerOf #[a, b, j] #[`J, `A, `B] qidx
  let iAfter ← answerOf #[a, b, j] #[`A, `B, `J] qidx
  check failures (i0.digest != iBefore.digest) "moduleIdx B: a module that joins before B moves it"
  check failures (i0.digest == iAfter.digest) "moduleIdx B: a module that joins after B leaves it"
  let qord : Question := {kind := .moduleOrder, names := #[`A, `B]}
  let o0 ← answerOf #[a, b] #[`A, `B] qord
  let o1 ← answerOf #[a, b] #[`B, `A] qord
  let o2 ← answerOf #[a, b, j] #[`A, `J, `B] qord
  check failures (o0.digest != o1.digest && o0.digest == o2.digest) "moduleOrder A B: their order, and only theirs"
  let qmods : Question := {kind := .modules}
  let s0 ← answerOf #[a, b] #[`A, `B] qmods
  let s1 ← answerOf #[a, b, j] #[`A, `B, `J] qmods
  check failures (s0.digest != s1.digest) "modules: a module that joins changes it"
  let qt : Question := {kind := .toolchainInfo}
  let t0 ← answerOf #[a] #[`A] qt (githash := "0123")
  let t1 ← answerOf #[a] #[`A] qt (githash := "4567")
  -- C1 R2: a toolchain module outside the compiler's identity mixes the exact SHA-256 of its parts into every answer
  let manifest (m : Name) (h : String) : String → Option String := fun p =>
    if p == toolchainPartPath m "olean" then some h else none
  let qtab := ask {kind := .tables}
  let withLake (h : String) : IO Digest := return (← answerIn #[a, record `Lake.M] #[{module := `A},
    {module := `Lake.M}] qtab (exact? := manifest `Lake.M h)).digest
  check failures ((← withLake "00") != (← withLake "11"))
    "outside: another exact SHA-256 of a Lake module's part changes the answer, absent included"
  let lakeRecord (h : String) : IO Digest := return (← answerIn #[a, record `Lake.M] #[{module := `A},
    {module := `Lake.M}] qtab (exact? := fun p =>
      if p == toolchainPartPath `Lake.M "olean" then some "00"
      else if p == toolchainPartPath `Lake.M "qcontrib" then some h else none)).digest
  check failures ((← lakeRecord "aa") != (← lakeRecord "bb"))
    "outside: another exact SHA-256 of a Lake module's contribution record changes the answer, its parts the same"
  let initOnly (h : String) : IO Digest := return (← answerIn #[a, record `Init.M] #[{module := `A},
    {module := `Init.M}] qtab (exact? := manifest `Init.M h)).digest
  check failures ((← initOnly "00") == (← initOnly "11") && (← initOnly "00") == Digest.absent)
    "outside: another exact SHA-256 of an Init module's part leaves the answer (compilerDigest binds it)"
  check failures (t0.digest != t1.digest) "toolchainInfo: the githash"
  -- `module` answers the whole `EffectiveImport` (C1 row 19): a modifier change of the module changes it
  let qmL : Question := {kind := .module, names := #[`L]}
  let plainImport ← answerIn #[modRecord `L] #[{module := `L}] qmL (rootIsModule := true)
  let allImport ← answerIn #[modRecord `L] #[{module := `L, importAll := true}] qmL (rootIsModule := true)
  let privImport ← answerIn #[modRecord `L] #[{module := `L, isExported := false}] qmL (rootIsModule := true)
  check failures (plainImport.digest != allImport.digest) "module L: `import all` changes its answer"
  check failures (plainImport.digest != privImport.digest) "module L: a private import changes its answer"
  -- What people read of a changed `module` answer names the modifier that changed: the current answer gives the loaded
  -- view and the modifiers, a recorded one the modifiers it answers (`Answer.ofRecorded`, found among the 96
  -- combinations), so a private import reads as losing `exported`; any other kind's recorded answer stays its hex
  let hasSub (s t : String) : Bool := (s.splitOn t).length > 1
  let recPlain := (Answer.ofRecorded qmL plainImport.digest).text
  let recPriv := (Answer.ofRecorded qmL privImport.digest).text
  check failures (plainImport.text.endsWith recPlain && privImport.text.endsWith recPriv && recPlain != recPriv &&
      hasSub recPlain "exported" && !hasSub recPriv "exported")
    s!"module L: the private import's render names `exported`: recorded {recPlain} → current {privImport.text}"
  check failures ((Answer.ofRecorded {kind := .tables} (dig 3)).text == (dig 3).hex &&
      (Answer.ofRecorded qmL Digest.absent).text == "absent")
    "a recorded answer of another kind reads as its hex, an absent one as absent"
  -- `modulesUnder Lean` (C1 row 24), a root `module` file whose imports are `module` files
  let recs := #[modRecord `Lean, modRecord `Lean.X, modRecord `LeanX, modRecord `Other, modRecord `Lean.Y]
  let anyIR : Question := {kind := .modulesUnder, names := #[`Lean], field := .anyRuntimeIR}
  let list : Question := {kind := .modulesUnder, names := #[`Lean], field := .list}
  let rt (m : Name) : Import := {module := m}
  let ct (m : Name) : Import := {module := m, isMeta := true}
  let under (q : Question) (imports : Array Import) : IO Digest :=
    return (← answerIn recs imports q (rootIsModule := true)).digest
  let none0 ← under anyIR #[rt `Other]
  check failures ((← under anyIR #[rt `Other, rt `LeanX]) == none0)
    "modulesUnder Lean anyRuntimeIR: a module of another prefix (LeanX) joining keeps it"
  check failures ((← under anyIR #[rt `Other, ct `Lean.X]) == none0)
    "modulesUnder Lean anyRuntimeIR: a comptime-only module under Lean joining keeps it"
  let first ← under anyIR #[rt `Other, rt `Lean.X]
  check failures (first != none0) "modulesUnder Lean anyRuntimeIR: the first module with runtime IR joining changes it"
  check failures ((← under anyIR #[rt `Other, rt `Lean]) == first)
    "modulesUnder Lean anyRuntimeIR: `Lean` itself is under `Lean`"
  check failures ((← under anyIR #[rt `Other, rt `Lean.X, rt `Lean.Y]) == first)
    "modulesUnder Lean anyRuntimeIR: removing one of two qualifying modules keeps it"
  check failures ((← under anyIR #[rt `Other, ct `Lean.X]) != first)
    "modulesUnder Lean anyRuntimeIR: the last qualifying module becoming comptime-only changes it"
  let l0 ← under list #[rt `Other, rt `LeanX]
  check failures (l0 == Digest.absent) "modulesUnder Lean list: absent when no module is under Lean"
  let l1 ← under list #[rt `Other, rt `Lean.X, rt `Lean.Y]
  check failures (l1 != l0) "modulesUnder Lean list: a module under Lean joining changes it"
  check failures ((← under list #[rt `Lean.X, rt `Other, rt `LeanX, rt `Lean.Y]) == l1)
    "modulesUnder Lean list: unrelated joins and reorders keep it"
  check failures ((← under list #[rt `Other, rt `Lean.Y, rt `Lean.X]) != l1)
    "modulesUnder Lean list: two matching modules that swap change it"
  check failures ((← under list #[rt `Other, ct `Lean.X, rt `Lean.Y]) != l1)
    "modulesUnder Lean list: a matching module's modifier change changes it"
  -- prefixes compare by `Name.isPrefixOf`, quoted components included
  let dotted := Name.mkSimple "a.b"
  let qq : Question := {kind := .modulesUnder, names := #[dotted], field := .list}
  let qrecs := #[modRecord `a.b, modRecord (dotted.str "c")]
  let unquoted ← answerIn qrecs #[{module := `a.b}] qq (rootIsModule := true)
  let quoted ← answerIn qrecs #[{module := dotted.str "c"}] qq (rootIsModule := true)
  check failures (unquoted.digest == Digest.absent) "modulesUnder «a.b»: `a.b` (two components) is not under it"
  check failures (quoted.digest != Digest.absent) "modulesUnder «a.b»: «a.b».c is under it"
  -- `modules importAll` (C1 row 20): the closure modules whose effective import has `importAll`, as
  -- `importAllModules` gives them to a `module` file's private-name resolution
  let qall : Question := {kind := .modules, field := .importAll}
  let allOf (imports : Array Import) : IO Digest :=
    return (← answerIn recs imports qall (rootIsModule := true)).digest
  let ia ← allOf #[rt `Other, {module := `Lean.X, importAll := true}]
  check failures ((← allOf #[rt `Other, {module := `Lean.X, importAll := true}, rt `Lean.Y]) == ia)
    "modules importAll: a module joining without `import all` keeps it"
  check failures ((← allOf #[rt `Other, {module := `Lean.X, importAll := true},
      {module := `Lean.Y, importAll := true}]) != ia)
    "modules importAll: a module joining with `import all` changes it"
  check failures ((← allOf #[rt `Other, rt `Lean.X]) != ia)
    "modules importAll: a module losing `import all` changes it"
  check failures ((← allOf #[rt `Other, rt `Lean.Y]) == Digest.absent)
    "modules importAll: absent when no module is imported with `import all`"
  let whole ← answerIn recs #[rt `Other, {module := `Lean.X, importAll := true}] {kind := .modules}
    (rootIsModule := true)
  check failures (whole.digest != ia) "modules: the whole list is another question than its `importAll` part"
  entryFields failures
  views failures
  keyedEntries failures
  -- `reads`, which the full answerer and the delta share, classes every kind with every field it may ask:
  -- `closureLoads` reads every record; `toolchainInfo` and the kinds answered from the closure's entries nothing more;
  -- an item kind its own key, an `entry` of field `none` also its name's `resolve` key through `provider`, a `const` or
  -- `resolve` also its name's `resolve` key through its own selector (the ambiguous-declarer rule)
  for k in QKind.all do
    for f in k.fields do
      let q : Question := {kind := k, names := #[`X, `Y], selector := .loaded, field := f}
      let ok := match k, reads q with
        | .closureLoads, .everything => true
        | _, .closure => k.ofClosure
        | _, .items r =>
          !k.ofClosure && r.item == q &&
          r.declarer?.isSome == (k == .entry && f != .providers) &&
          (r.declarer?.all fun d => d == {kind := .resolve, names := #[`Y], selector := .provider}) &&
          r.declarers?.isSome == (k == .const || k == .resolve) &&
          (r.declarers?.all fun d => d == {kind := .resolve, names := #[`X], selector := .loaded})
        | _, _ => false
      check failures ok s!"reads: {k.label} {f.label} reads what its answer folds"
  check failures (match reads {kind := .const, names := #[`X], selector := .closure} with | .closure => true | _ => false)
    "reads: an item question with no selector reads nothing (it is never answered)"
  let fs ← failures.get
  if fs.isEmpty then
    IO.println "usageAnswer: all checks passed"
    return 0
  IO.println s!"usageAnswer: {fs.size} checks failed"
  return 1
