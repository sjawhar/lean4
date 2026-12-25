import Lean.Util.ModuleUsage.Contrib
import Lean.Util.UsedByChecks
/-! The `.qtrace` and `.qcontrib` records, version 1 (C2 of `doc/dev/usage-trace.md`): a trace with three commands
and one question of each kind (all four `const` fields, each through its kind's default selector, and one `const`
question through another, R6) and a `module` file's contribution record with three views and every section
round-trip byte for byte, and their bytes are the golden hex of `usageTraceCodec.lean.out.expected`. A key one view
lacks gives no item through it (no view stands in for another), and the `inits` item combines the loaded view's rows
with the IR view's as the initializer runner reads them. `decode?` refuses wrong magic, version 2, a table out of
order, a row twice, sealed readers out of order or twice, trailing bytes, a wrong question count, a wrong
question-table digest (for a contribution record, a view's `moduleDigest` that is not its rows' digest, and a row of a
view it does not list), and a record over 256 MiB; a record of exactly 256 MiB is refused for its bytes, not its size.
`version?` reads the version alone. The recorders of C1 rows 19 to 24 record nothing before imported-read recording is
on, and what they are given after, attributed to the command that read. An independent reader of the layout checks the
golden hex against the values below: `python3 tests/elab/usageTraceCodec.qrecords.py`. Field `providers` (tag 9) is an
`entry` question's alone: a record with any other kind's question asking it is refused, and `noteUsageDeclProviders`
records read kind 24. -/
open Lean ModuleUsage

def hex (b : ByteArray) : String :=
  let d (v : UInt8) : Char := if v < 10 then Char.ofNat (48 + v.toNat) else Char.ofNat (87 + v.toNat)
  b.foldl (init := "") fun s x => (s.push (d (x >>> 4))).push (d (x &&& 15))

def printHex (b : ByteArray) : IO Unit := do
  let mut i := 0
  while i < b.size do
    IO.println (hex (b.extract i (i + 32)))
    i := i + 32

def dg (n : Nat) : Digest := ⟨(n * 0x9E3779B97F4A7C15).toUInt64, (n + 1).toUInt64⟩

def b32 (k : UInt8) : ByteArray := ⟨Array.replicate 32 k⟩

def ordered (a b : Name) : Array Name := if Name.quickLt a b then #[a, b] else #[b, a]

/-- `q` through its kind's default selector (R6). -/
def dflt (q : Question) : Question := { q with selector := q.kind.defaultSelector }

/-- One question of each kind through its default selector, all four fields of `const`, and one `const` question
through another selector, in canonical order. -/
def questions : Array (Question × Digest) :=
  let qs : Array (Question × Digest) := #[
    ({ kind := .const, names := #[`Nat.add], selector := .publicConst, field := .exact }, dg 29),
    ({ kind := .const, names := #[`Nat.add], field := .semantic }, dg 1),
    ({ kind := .const, names := #[`Nat.add], field := .exact }, dg 2),
    ({ kind := .const, names := #[`Nat.add], field := .value }, dg 3),
    ({ kind := .const, names := #[`Nat.succ], field := .sig }, dg 4),
    ({ kind := .resolve, names := #[`Demo.helper] }, Digest.absent),
    ({ kind := .ns, names := #[`Demo] }, dg 6),
    ({ kind := .entry, names := #[`Lean.docStringExt, `Demo.f] }, dg 7),
    ({ kind := .scope, names := #[`Lean.Meta.simpExtension, `Demo] }, dg 8),
    ({ kind := .modEntries, names := #[`Lean.Meta.instanceExtension, `Demo.A] }, dg 9),
    ({ kind := .header, names := #[`Demo.A] }, dg 10),
    ({ kind := .index, names := #[`Lean.Meta.simpExtension], words := #[1, 0, 42, 0xffffffffffffffff] }, dg 11),
    ({ kind := .inst, names := #[`Inhabited] }, dg 12),
    ({ kind := .code, names := #[`Demo.f] }, dg 13),
    ({ kind := .spec, words := #[0x0123456789abcdef, 0xfedcba9876543210] }, dg 14),
    ({ kind := .whole, names := #[`Lean.Meta.simpExtension] }, dg 15),
    ({ kind := .allConsts }, dg 16),
    ({ kind := .allResolved }, dg 17),
    ({ kind := .tables }, dg 18),
    ({ kind := .inits }, Digest.absent),
    ({ kind := .extra, names := #[`Demo.B] }, dg 20),
    ({ kind := .closureLoads }, dg 21),
    ({ kind := .module, names := #[`Demo.Bad] }, Digest.absent),
    ({ kind := .modules }, dg 23),
    ({ kind := .moduleIdx, names := #[`Demo.Foo] }, dg 24),
    ({ kind := .moduleOrder, names := ordered `Demo.A `Demo.B }, dg 25),
    ({ kind := .toolchainInfo }, dg 26),
    ({ kind := .modulesUnder, names := #[`Lean], field := .anyRuntimeIR }, Answer.ofBool true),
    ({ kind := .modulesUnder, names := #[`Lean], field := .list }, dg 28)]
  (qs.map fun (q, d) => (if q.selector == .closure then dflt q else q, d)).qsort (compare ·.1 ·.1 == .lt)

def idOf (q : Question) : Nat := (questions.findIdx? (·.1 == dflt q)).getD 999

def cmd (i : Nat) (asked : Array Question) (locals : Array (Question × Digest)) : CommandInfo :=
  { idx := i, syntaxDigest := dg (100 + i), startState := dg (200 + i), endState := dg (300 + i),
    startPos := 10 * i, stopPos := 10 * i + 9, positionRead := i == 1, nonPersistentWrite := i == 2,
    questions := (asked.map idOf).qsort (· < ·),
    localAnswers := (locals.map fun (q, d) => (idOf q, d)).qsort (·.1 < ·.1) }

def docF : Question := { kind := .entry, names := #[`Lean.docStringExt, `Demo.f] }

def trace : Trace := {
  module := `Demo.C, identity := b32 0x11, githash := "0123456789abcdef0123456789abcdef01234567",
  runtimeDigest := some (b32 0x22),
  flags := #[(.sealed, "refusedDescriptor.Lean.docStringExt"), (.io, "noskip:compilerCode")],
  sealedReaders := #[`refusedDescriptor.Lean.docStringExt, `Lean.Environment.foo].qsort Name.quickLt,
  questions := questions,
  commands := #[
    cmd 0 #[{ kind := .resolve, names := #[`Demo.helper] }, { kind := .ns, names := #[`Demo] }] #[],
    cmd 1 #[docF, { kind := .const, names := #[`Nat.add], field := .semantic }] #[(docF, dg 401)],
    cmd 2 #[docF, { kind := .inst, names := #[`Inhabited] }] #[(docF, dg 402)]],
  unattributed := #[idOf { kind := .allConsts }] }

def refusal {α : Type} : Except String α → String
  | .ok _ => "accepted"
  | .error e => e

#eval show IO Unit from do
  let b := trace.encode
  IO.println s!"trace: {b.size} bytes, version? {Trace.version? b}"
  printHex b
  match Trace.decode? b with
  | .error e => IO.println s!"decode failed: {e}"
  | .ok t => IO.println s!"decodes to the trace: {t == trace}, encodes back byte for byte: {t.encode == b}"

#eval show IO Unit from do
  let b := trace.encode
  let q := trace.questions
  IO.println s!"wrong magic: {refusal (Trace.decode? (b.set! 0 0x58))}, version? {Trace.version? (b.set! 0 0x58)}"
  IO.println s!"version 2: {refusal (Trace.decode? (b.set! 4 2))}, version? {Trace.version? (b.set! 4 2)}"
  let unsorted : Trace := { trace with questions := q.swapIfInBounds 0 1 }
  let twice : Trace := { trace with questions := #[q[0]!] ++ q }
  IO.println s!"table out of order: {refusal (Trace.decode? unsorted.encode)}"
  IO.println s!"question twice: {refusal (Trace.decode? twice.encode)}"
  IO.println s!"trailing bytes: {refusal (Trace.decode? (b.push 0))}"
  IO.println s!"question count + 1: {refusal (Trace.decode? (b.set! 5 (b[5]! + 1)))}"
  IO.println s!"question count - 1: {refusal (Trace.decode? (b.set! 5 (b[5]! - 1)))}"
  IO.println s!"table digest: {refusal (Trace.decode? (b.set! 6 (b[6]! ^^^ 1)))}"
  let readersTwice : Trace := { trace with sealedReaders := trace.sealedReaders ++ trace.sealedReaders }
  IO.println s!"sealed readers twice: {refusal (Trace.decode? readersTwice.encode)}"

def sortedBy {α : Type} (key : α → Name) (xs : Array α) : Array α := xs.qsort fun a b => Name.quickLt (key a) (key b)

/-- A `module` file's record with its three views, one row of every section, an `ir` view with its IR rows, and a
key one view lacks (`Demo.N.secret` is in the private view only). -/
def contrib : Contrib := Contrib.withViews (vs := #[.exported, .private, .ir]) {
  module := `Demo.N, isModule := true, isPrelude := false,
  imports := #[{ module := `Init }, { module := `Demo.A, importAll := true, isExported := false, isMeta := true }],
  outputs := #[("ir", b32 1), ("ir.sig", b32 2), ("olean", b32 3), ("olean.private", b32 4), ("olean.server", b32 5)],
  sealedRead := true, sealedInternals := true,
  sealedReaders := #[`takeApart.Lean.Foo, `extern.lean_foo].qsort Name.quickLt,
  consts := sortedBy (·.name) #[
      { view := .exported, name := `Demo.helper, kinds := 1, semantic := dg 1, exact := dg 2, value := dg 3 },
      { view := .exported, name := `Demo.N.x, kinds := 3, semantic := dg 4, exact := dg 5, sig := dg 6 }] ++
    sortedBy (·.name) #[
      { view := .private, name := `Demo.helper, kinds := 1, semantic := dg 31, exact := dg 32, value := dg 33 },
      { view := .private, name := `Demo.N.secret, kinds := 1, semantic := dg 7, exact := dg 8, value := dg 9 }],
  namespaces := #[(.exported, `Demo, .public), (.private, `Demo, .public)],
  entries := #[(.exported, `Lean.docStringExt, `Demo.helper, dg 10), (.private, `Lean.docStringExt, `Demo.helper, dg 22)],
  scopedEntries := #[(.private, `Lean.Meta.simpExtension, `Demo, dg 11)],
  modEntries := #[(.private, `Lean.Meta.instanceExtension, dg 12), (.ir, `Lean.IR.declMapExt, dg 23)],
  index := #[(.private, `Lean.Meta.simpExtension, #[0, 1, 42], dg 13)],
  instances := #[(.exported, `Inhabited, dg 14)],
  code := #[(.ir, `Demo.helper, dg 15)],
  spec := #[(.private, #[1, 2], dg 16)],
  whole := #[(.private, `Lean.Meta.simpExtension, dg 17)],
  tables := #[(.private, dg 18)],
  inits := #[(.private, `Demo.init, `Demo.initFn, dg 24, dg 25, false), (.ir, `Demo.init, `Demo.initFn, dg 26, dg 27, true)],
  header := #[(.exported, dg 19), (.private, dg 30)],
  byCommand := #[
    { idx := 0, rows := #[
      { sec := .consts, view := .private, names := #[`Demo.helper], words := #[1, 1], value := some (dg 20) }] },
    { idx := 2, rows := #[
      { sec := .entries, view := .exported, names := #[`Lean.docStringExt, `Demo.helper], value := some (dg 21) },
      { sec := .tables, view := .private, value := none }] }] }

#eval show IO Unit from do
  let b := contrib.encode
  IO.println s!"contribution: {b.size} bytes, version? {Contrib.version? b}"
  printHex b
  match Contrib.decode? b with
  | .error e => IO.println s!"decode failed: {e}"
  | .ok c => IO.println s!"decodes to the record: {c == contrib}, encodes back byte for byte: {c.encode == b}"
  let rebound := contrib.rebind #[("olean", b32 9), ("ir", b32 8)]
  IO.println s!"rebind keeps moduleDigest: {rebound.moduleDigest == contrib.moduleDigest}, decodes: {refusal (Contrib.decode? rebound.encode)}"
  -- R6: no view stands in for another
  let secret : Question := { kind := .const, names := #[`Demo.N.secret], field := .semantic }
  IO.println s!"secret through exported: {(contrib.item? .exported false secret).isSome}, through private: {(contrib.item? .private false secret).isSome}"
  IO.println s!"inits, loaded private and ir, runtime: {(contrib.initsItem? .private .ir true).isSome}, meta only: {contrib.initsItem? .private .ir false == contrib.initsItem? .ir .ir false}"

#eval show IO Unit from do
  let b := contrib.encode
  let cs := contrib.consts
  IO.println s!"wrong magic: {refusal (Contrib.decode? (b.set! 0 0x58))}"
  IO.println s!"version 2: {refusal (Contrib.decode? (b.set! 4 2))}"
  let unsorted := Contrib.withViews { contrib with consts := cs.swapIfInBounds 0 1 } #[.exported, .private, .ir]
  let twice := Contrib.withViews { contrib with consts := #[cs[0]!] ++ cs } #[.exported, .private, .ir]
  let wrongDigest : Contrib := { contrib with moduleDigest := contrib.moduleDigest.modify 0 fun (v, _) => (v, dg 99) }
  let unlisted := Contrib.withViews contrib #[.exported, .private]
  IO.println s!"section out of order: {refusal (Contrib.decode? unsorted.encode)}"
  IO.println s!"row twice: {refusal (Contrib.decode? twice.encode)}"
  IO.println s!"trailing bytes: {refusal (Contrib.decode? (b.push 0))}"
  IO.println s!"moduleDigest not the view's rows': {refusal (Contrib.decode? wrongDigest.encode)}"
  IO.println s!"a row of an unlisted view: {refusal (Contrib.decode? unlisted.encode)}"
  let readersTwice : Contrib := { contrib with sealedReaders := contrib.sealedReaders ++ contrib.sealedReaders }
  IO.println s!"sealed readers twice: {refusal (Contrib.decode? readersTwice.encode)}"

/-- `n` zero bytes, made by doubling, so that the interpreter runs no loop per byte. -/
def zeros (n : Nat) : ByteArray := Id.run do
  let mut half : ByteArray := ⟨#[0]⟩
  while 2 * half.size ≤ n / 2 do half := half ++ half
  let mut b := ByteArray.emptyWithCapacity n
  while b.size + half.size ≤ n do b := b ++ half
  return b ++ ⟨Array.replicate (n - b.size) 0⟩

#eval show IO Unit from do
  let b := zeros maxRecordSize
  IO.println s!"exactly 256 MiB ({b.size} bytes): trace {refusal (Trace.decode? b)}, contribution {refusal (Contrib.decode? b)}"
  let b := zeros (maxRecordSize + 1)
  IO.println s!"over 256 MiB ({b.size} bytes): trace {refusal (Trace.decode? b)}, contribution {refusal (Contrib.decode? b)}"

/-- Calls each recorder of C1 rows 19 to 24 once; their results are printed, so no call is dead code. -/
def noteAll : IO Unit :=
  IO.println s!"{noteModuleMember `Demo.X (1 : Nat)} {noteModuleList (2 : Nat)} {noteModuleIdx `Demo.Y (3 : Nat)} \
    {noteModuleOrder `Demo.B `Demo.A (4 : Nat)} {noteToolchainInfo (5 : Nat)} {noteModulesUnderAnyRuntimeIR `Lean (6 : Nat)}"

/-- The reads of those recorders (kinds 12 to 17) attributed to commands 5 and 6, as recorded. -/
def recorded : IO String := do
  let rows := (← attributedReads).filter fun r => r.kind ≥ 12 && (r.cmd == 5 || r.cmd == 6)
  return ", ".intercalate (rows.map fun r => s!"{r.cmd}/{r.kind} {r.a} {r.b}").toList

#eval show IO Unit from do
  let before ← usageCommand
  withUsageCommand 5 noteAll
  IO.println s!"reads off: [{← recorded}]"
  enableUsageReads
  withUsageCommand 5 (noteAll *> noteAll)
  withUsageCommand 6 noteAll
  IO.println s!"reads on, twice in command 5 and once in 6: [{← recorded}]"
  IO.println s!"command restored: {(← usageCommand) == before}"

-- An unknown field tag decodes to nothing, never to field `none` (fail-closed; a bare `none` inside `Field`'s
-- namespace once named `Field.none`, LINUX-2693).
#guard (Field.ofTag? 200).isNone && (Field.ofTag? 255).isNone
#guard (Field.ofTag? 0) == some .none && (Field.ofTag? 7) == some .importAll
/-- A trace whose one question is of kind `k` with field `providers` (tag 9), its key of the shape `k` takes. -/
def providersTrace (k : QKind) : Trace :=
  let names : Array Name := match k.keyNames with
    | 0 => #[] | 1 => #[`Demo.f] | _ => ordered `Demo.A `Demo.B
  let words : Array UInt64 := match k with | .spec => #[1, 2] | .index => #[3] | _ => #[]
  { trace with
    questions := #[({ kind := k, names, words, selector := k.defaultSelector, field := .providers }, dg 7)]
    commands := #[], unattributed := #[] }

/-- Calls `noteUsageDeclProviders` once; its result is printed, so the call is no dead code. -/
def noteProviders : IO Unit :=
  IO.println s!"{noteUsageDeclProviders `Lean.indirectModUseExt `Demo.f (7 : Nat)}"

-- Field `providers` (C1 row 4): an `entry` question asks it and its record round-trips; a question of any other kind
-- that asks it makes the record unusable; tag 10 names no field. `noteUsageDeclProviders` records read kind 24.
#eval show IO Unit from do
  IO.println s!"field tags: 9 is {(Field.ofTag? 9).map (·.label)}, 10 is {(Field.ofTag? 10).map (·.label)}"
  let q : Question :=
    { kind := .entry, names := #[`Lean.indirectModUseExt, `T.aUsed], selector := .loaded, field := .providers }
  IO.println s!"render: {q.render}"
  for k in QKind.all do
    let t := providersTrace k
    match Trace.decode? t.encode with
    | .ok d => IO.println s!"{k.label} providers: accepted, round-trips: {d == t && d.encode == t.encode}"
    | .error e => IO.println s!"{k.label} providers: {e}"
  withUsageCommand 7 noteProviders
  let rows := (← attributedReads).filter fun r => r.cmd == 7 && r.kind == 24
  IO.println s!"kind-24 reads of command 7: {rows.map fun r => s!"{r.kind} {r.a} {r.b}"}"
