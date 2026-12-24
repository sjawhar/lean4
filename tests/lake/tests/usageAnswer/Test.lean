import Lake.Build.Usage.SelfCheck

/-!
Lake's answers from contribution records (C1, R1-R5), over synthetic records of a root that imports a few modules.

For every keyed kind: no holder answers `absent` (R1); a closure module that adds, removes or changes an item under the
key changes the answer; a module that joins or leaves with no item under the key, or a move of modules that hold none,
leaves it as it is (R2); two holders that swap their order change an ordered answer (R3). Then the kinds with rules of
their own: `resolve` of a missing name becomes the joined declarer's answer; `ns` stays `public` when a second module
registers the namespace; a compatible duplicate that becomes conflicting changes `closureLoads`; `extra`, `header`,
`modEntries`, `allConsts`; the closure kinds (`module`, `modules`, `moduleIdx`, `moduleOrder`); `toolchainInfo`; and
the level a `module` file is loaded at selects its rows.
-/

open Lean Lean.ModuleUsage Lake Lake.Usage

/-- A distinct nonzero digest per `n`. -/
def dig (n : Nat) : Digest := ⟨0x5eed, n.toUInt64 + 1⟩

/-- The record of `m`, outside the module system, importing `imports` (no implicit `Init`), holding nothing. -/
def record (m : Name) (imports : Array Name := #[]) : Contrib :=
  {module := m, isModule := false, isPrelude := true, imports := imports.map ({module := ·}), outputs := #[]}

/-- The answer to `q` for a root that imports `imports`, over the records `recs`. -/
def answerIn (recs : Array Contrib) (imports : Array Import) (q : Question) (githash := "g")
    (rootIsModule := false) : IO Answer := do
  let memo ← Memo.new
  let src : ContribSource := fun m => do
    let some c := recs.find? (·.module == m) | throw <| IO.userError s!"no record of {m}"
    let c := c.withModuleDigest
    return {contrib := c, sha256 := sha256Bytes c.encode, path := s!"{m}.qcontrib"}
  let closure ← Closure.ofSetup {name := `Root} src imports rootIsModule
  let a ← Answerer.ofClosure closure githash memo
  a.answer q

/-- The answer to `q` for a root that imports `roots` (with `importAll` where `all`), over the records `recs`. -/
def answerOf (recs : Array Contrib) (roots : Array Name) (q : Question) (githash := "g") (rootIsModule := false)
    (all : Array Name := #[]) : IO Answer :=
  answerIn recs (roots.map fun m => ({module := m, importAll := all.contains m} : Import)) q githash rootIsModule

/-- The record of the `module` file `m`, importing nothing. -/
def modRecord (m : Name) : Contrib := {record m with isModule := true}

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

def constRow (n : Nat) (field : Field) (kinds : UInt8 := 1) : ConstRow :=
  let d := dig n
  match field with
  | .semantic => {level := .plain, name := `X, kinds, semantic := d}
  | .exact => {level := .plain, name := `X, kinds, exact := d}
  | .value => {level := .plain, name := `X, kinds, value := d}
  | .sig => {level := .plain, name := `X, kinds, sig := d}
  | .none => {level := .plain, name := `X, kinds}

def keyedCases : Array KeyedCase := #[
  {q := {kind := .const, names := #[`X], field := .semantic}, add := fun n c => {c with consts := #[constRow n .semantic]}},
  {q := {kind := .const, names := #[`X], field := .exact}, add := fun n c => {c with consts := #[constRow n .exact]}},
  {q := {kind := .const, names := #[`X], field := .value}, add := fun n c => {c with consts := #[constRow n .value]}},
  {q := {kind := .const, names := #[`X], field := .sig}, add := fun n c => {c with consts := #[constRow n .sig]}},
  {q := {kind := .resolve, names := #[`X]},
   add := fun n c => {c with consts := #[constRow 0 .semantic (kinds := (n + 1).toUInt8)]}},
  {q := {kind := .ns, names := #[`N]}, ordered := false,
   add := fun n c => {c with namespaces := #[(.plain, `N, if n == 0 then .public else .private)]}},
  {q := {kind := .entry, names := #[`ext, `X]}, add := fun n c => {c with entries := #[(.plain, `ext, `X, dig n)]}},
  {q := {kind := .scope, names := #[`ext, `N]},
   add := fun n c => {c with scopedEntries := #[(.plain, `ext, `N, dig n)]}},
  {q := {kind := .index, names := #[`ext], words := #[1, 2]},
   add := fun n c => {c with index := #[(`ext, #[1, 2], dig n)]}},
  {q := {kind := .inst, names := #[`C]}, add := fun n c => {c with instances := #[(.plain, `C, dig n)]}},
  {q := {kind := .code, names := #[`X]}, add := fun n c => {c with code := #[(`X, dig n)]}},
  {q := {kind := .spec, words := #[5, 6]}, add := fun n c => {c with spec := #[(#[5, 6], dig n)]}},
  {q := {kind := .whole, names := #[`ext]}, add := fun n c => {c with whole := #[(.plain, `ext, dig n)]}},
  {q := {kind := .tables}, add := fun n c => {c with tables := some (dig n)}},
  {q := {kind := .inits}, add := fun n c => {c with inits := some (dig n)}}]

def keyed (failures : IO.Ref (Array String)) (k : KeyedCase) : IO Unit := do
  let l := k.q.render
  let a := record `A
  let b := record `B
  let j := record `J
  let none ← answerOf #[a, b] #[`A, `B] k.q
  check failures (none.digest == Digest.absent) s!"{l}: no holder answers absent"
  let held ← answerOf #[a, k.add 0 b] #[`A, `B] k.q
  check failures (held.digest != none.digest) s!"{l}: a module that adds an item changes the answer (and removing it)"
  let changed ← answerOf #[a, k.add 1 b] #[`A, `B] k.q
  check failures (changed.digest != held.digest) s!"{l}: a module that changes its item changes the answer"
  let joined ← answerOf #[a, k.add 0 b, j] #[`A, `J, `B] k.q
  check failures (joined.digest == held.digest) s!"{l}: a module that joins with no item leaves the answer"
  let left ← answerOf #[k.add 0 b] #[`B] k.q
  check failures (left.digest == held.digest) s!"{l}: a module that leaves with no item leaves the answer"
  let moved ← answerOf #[a, k.add 0 b] #[`B, `A] k.q
  check failures (moved.digest == held.digest) s!"{l}: a move of a module with no item leaves the answer"
  if k.ordered then
    let ab ← answerOf #[k.add 0 a, k.add 1 b] #[`A, `B] k.q
    let ba ← answerOf #[k.add 0 a, k.add 1 b] #[`B, `A] k.q
    check failures (ab.digest != ba.digest) s!"{l}: two holders that swap change the answer"
    let jab ← answerOf #[k.add 0 a, k.add 1 b, j] #[`J, `A, `B] k.q
    check failures (jab.digest == ab.digest) s!"{l}: only the holders' relative order counts (R3)"

def main : IO UInt32 := do
  let failures ← IO.mkRef #[]
  for k in keyedCases do keyed failures k
  let a := record `A
  let b := record `B
  -- `resolve` of a name nobody declared becomes the joined declarer's answer
  let qr : Question := {kind := .resolve, names := #[`X]}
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
  -- `ns` stays public when a second module registers the namespace
  let qn : Question := {kind := .ns, names := #[`N]}
  let pubA := {a with namespaces := #[(.plain, `N, .public)]}
  let once ← answerOf #[pubA, b] #[`A, `B] qn
  let twice ← answerOf #[pubA, {b with namespaces := #[(.plain, `N, .public)]}] #[`A, `B] qn
  let privB ← answerOf #[pubA, {b with namespaces := #[(.plain, `N, .private)]}] #[`A, `B] qn
  check failures (once.digest == twice.digest) "ns N: stays public when a second module registers it"
  check failures (once.digest == privB.digest) "ns N: stays public when a second module registers it privately"
  -- a compatible duplicate that becomes conflicting changes `closureLoads`
  let ql : Question := {kind := .closureLoads}
  let dupA := {a with consts := #[constRow 0 .exact]}
  let compatible ← answerOf #[dupA, {b with consts := #[constRow 0 .exact]}] #[`A, `B] ql
  let conflicting ← answerOf #[dupA, {b with consts := #[constRow 1 .exact]}] #[`A, `B] ql
  let single ← answerOf #[dupA, b] #[`A, `B] ql
  check failures (compatible.digest != conflicting.digest) "closureLoads: a compatible duplicate that conflicts"
  check failures (single.digest != compatible.digest) "closureLoads: a new duplicate"
  -- `extra B`: B's module digest, which any section of B moves and A does not
  let qe : Question := {kind := .extra, names := #[`B]}
  let e0 ← answerOf #[a, b] #[`A, `B] qe
  let e1 ← answerOf #[a, {b with whole := #[(.plain, `ext, dig 0)]}] #[`A, `B] qe
  let e2 ← answerOf #[{a with whole := #[(.plain, `ext, dig 0)]}, b] #[`A, `B] qe
  check failures (e0.digest != e1.digest) "extra B: changes with B's records"
  check failures (e0.digest == e2.digest) "extra B: does not change with A's records"
  -- `header B`
  let qh : Question := {kind := .header, names := #[`B]}
  let hdr (n : Nat) (c : Contrib) : Contrib := {c with header := #[(.plain, dig n)]}
  let h0 ← answerOf #[a, hdr 0 b] #[`A, `B] qh
  let h1 ← answerOf #[a, hdr 1 b] #[`A, `B] qh
  let h2 ← answerOf #[hdr 1 a, hdr 0 b] #[`A, `B] qh
  check failures (h0.digest != h1.digest && h0.digest == h2.digest) "header B: B's header, not A's"
  -- `modEntries ext B`
  let qm : Question := {kind := .modEntries, names := #[`ext, `B]}
  let me (n : Nat) (c : Contrib) : Contrib := {c with modEntries := #[(.plain, `ext, dig n)]}
  let m0 ← answerOf #[a, me 0 b] #[`A, `B] qm
  let m1 ← answerOf #[a, me 1 b] #[`A, `B] qm
  let m2 ← answerOf #[me 1 a, me 0 b] #[`A, `B] qm
  check failures (m0.digest != m1.digest && m0.digest == m2.digest) "modEntries ext B: B's entries, not A's"
  -- `allConsts`
  let qa : Question := {kind := .allConsts}
  let a0 ← answerOf #[{a with consts := #[constRow 0 .semantic]}, b] #[`A, `B] qa
  let a1 ← answerOf #[{a with consts := #[constRow 1 .semantic]}, b] #[`A, `B] qa
  check failures (a0.digest != a1.digest) "allConsts: changes with a constant of any closure module"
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
  check failures (t0.digest != t1.digest) "toolchainInfo: the githash"
  -- a `module` file's rows at the level the root loads it
  let rows : Array ConstRow := #[{level := .exported, name := `X, kinds := 1, semantic := dig 0},
    {level := .private, name := `X, kinds := 1, semantic := dig 1}]
  let lvl := {record `L with isModule := true, consts := rows}
  let qx : Question := {kind := .const, names := #[`X], field := .semantic}
  let exported ← answerOf #[lvl] #[`L] qx (rootIsModule := true)
  let priv ← answerOf #[lvl] #[`L] qx (rootIsModule := true) (all := #[`L])
  check failures (exported.digest != priv.digest) "a module file: `import all` reads its private rows"
  let lvlEntries := {modRecord `L with entries := #[(.exported, `ext, `X, dig 0), (.private, `ext, `X, dig 1)]}
  let qent : Question := {kind := .entry, names := #[`ext, `X]}
  let entExported ← answerOf #[lvlEntries] #[`L] qent (rootIsModule := true)
  let entPriv ← answerOf #[lvlEntries] #[`L] qent (rootIsModule := true) (all := #[`L])
  check failures (entExported.digest != entPriv.digest) "a module file: `import all` reads its private entries"
  -- `module` answers the whole `EffectiveImport` (C1 row 19): a modifier change of the module changes it
  let qmL : Question := {kind := .module, names := #[`L]}
  let plainImport ← answerIn #[modRecord `L] #[{module := `L}] qmL (rootIsModule := true)
  let allImport ← answerIn #[modRecord `L] #[{module := `L, importAll := true}] qmL (rootIsModule := true)
  let privImport ← answerIn #[modRecord `L] #[{module := `L, isExported := false}] qmL (rootIsModule := true)
  check failures (plainImport.digest != allImport.digest) "module L: `import all` changes its answer"
  check failures (plainImport.digest != privImport.digest) "module L: a private import changes its answer"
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
  let fs ← failures.get
  if fs.isEmpty then
    IO.println "usageAnswer: all checks passed"
    return 0
  IO.println s!"usageAnswer: {fs.size} checks failed"
  return 1
