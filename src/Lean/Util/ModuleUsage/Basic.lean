/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Expr
public import Lean.Data.Json.FromToJson
public import Lean.Compiler.ExternAttr
public import Std.Data.HashMap.Basic
public import Std.Data.HashSet.Basic
import Lean.Compiler.BorrowedAnnotation
public section

/-!
The digests and the injective byte encoding that usage data is built from, shared by Lean and Lake.
-/

namespace Lean.ModuleUsage

/-- A 128-bit digest, read big-endian into `hi` then `lo`: a meaning digest is the first 128 bits of a
SHA-256 (`src/library/usage_digest.cpp`), a file's digest the XXH3-128 of its bytes (`fileDigest`). -/
structure Digest where
  hi : UInt64
  lo : UInt64
  deriving BEq, Hashable, Inhabited

/-- An observation that cannot be vouched for, such as a value containing a reference. Only
selecting this marker disables the cutoff; an unread provider entry does not. -/
def unvouchedDigest : Digest := ⟨0xffffffffffffffff, 0xffffffffffffffff⟩

/-- Equal, available observations. Two unvouched markers never justify keeping a module. -/
def Digest.vouchedEq (a b : Digest) : Bool :=
  a != unvouchedDigest && b != unvouchedDigest && a == b

set_option genSizeOf false in
/-- How a reader's queries select the entries of an indexed extension (LINUX-2693 Key 2): simp sets, simprocs,
grind theorems and instances are indexes that a reader asks for the entries a term may use.

The new types of the index keys (`TreeKind`, `TreeEntry`, `TreeExport`, `TreeQueries`, `TreeQueryIndex`,
`TreeEntryKeys`, `IndexedExtension`) add nothing to the global instance table or the simp set: no generated `SizeOf`
instance or injectivity theorem, and their `Inhabited` and `BEq` instances are scoped to `Lean.ModuleUsage`. An
instance lookup with an unknown class argument (`Inhabited ?α`, as in `default`) therefore sees the base toolchain's
candidates and counts its heartbeats. -/
inductive TreeKind where
  /-- A discrimination tree read by strict matching (`DiscrTree.getMatch`, `getMatchWithExtra`, `getMatchLiberal`):
  simp sets and simprocs. -/
  | strict
  /-- A discrimination tree read by unification (`DiscrTree.getUnify`): instances. -/
  | unify
  /-- Grind's symbol buckets: a theorem is activated only once each of its symbols was found. -/
  | symbols

def TreeKind.toNat : TreeKind → Nat
  | .strict => 0 | .unify => 1 | .symbols => 2

def TreeKind.ofNat? : Nat → Option TreeKind
  | 0 => some .strict | 1 => some .unify | 2 => some .symbols | _ => none

scoped instance : Inhabited TreeKind := ⟨.strict⟩
scoped instance : BEq TreeKind := ⟨fun a b => a.toNat == b.toNat⟩

/-- The code of the discrimination-tree key `*` (`Lean.Meta.DiscrTree.Key.usageCode`). Codes carry the key's arity in
their low byte (`treeArity`). -/
def treeStar : UInt64 := 0
/-- A query position whose key the retrieval did not compute: it may hold any key, and has no recorded children. -/
def treeUnknown : UInt64 := 0xffffffffffffffff
/-- The end of a truncated query: every position from it on may hold anything. -/
def treeTruncated : UInt64 := 0xfffffffffffffffe
/-- The bucket of an entry outside every bucket (a simp `toUnfold` entry): only its names select it. -/
def treeNoBucket : UInt64 := 0xfffffffffffffffd

/-- The arity a key code carries in its low byte: `0xff` means 255 or more, which the matching treats as unknown. -/
@[inline] def treeArity (c : UInt64) : UInt64 := c &&& 0xff

set_option genSizeOf false in
set_option genInjectivity false in
/-- One exported entry of an indexed extension, as the usage data records it: its bucket (the code of its root key, or
grind's first symbol, or `treeNoBucket`), its key path in preorder (key codes; grind: the hashes of its constant
symbols), the hashes (`Name.hash`) of the names a reader can ask about it by (its origin declaration, the declaration
it unfolds, ...), the digest of the exported entry (`objDigest`), and which of the extension's tries holds it (`tree`:
a simp set's or simproc set's `post` trie is `1`, its `pre` trie `0`), since a retrieval walks one trie. -/
structure TreeEntry where
  bucket : UInt64
  path : Array UInt64
  names : Array UInt64
  digest : Digest
  tree : UInt64 := 0

scoped instance : Inhabited TreeEntry := ⟨{ bucket := 0, path := #[], names := #[], digest := default }⟩
scoped instance : BEq TreeEntry := ⟨fun a b =>
  a.bucket == b.bucket && a.path == b.path && a.names == b.names && a.digest == b.digest && a.tree == b.tree⟩

set_option genSizeOf false in
set_option genInjectivity false in
/-- One module's exported global entries of one indexed extension, in export order. -/
structure TreeExport where
  ext : Name
  kind : TreeKind
  entries : Array TreeEntry

scoped instance : Inhabited TreeExport := ⟨{ ext := .anonymous, kind := .strict, entries := #[] }⟩
scoped instance : BEq TreeExport := ⟨fun a b => a.ext == b.ext && a.kind == b.kind && a.entries == b.entries⟩

/-- Per-module observations persisted in the private olean, separate from semantic declaration,
provides and cross-table closure digests. -/
structure ImportReadDigests where
  extMods : Array (Name × Digest) := #[]
  extScopes : Array (Name × Name × Digest) := #[]
  extInsts : Array (Name × Digest) := #[]
  /-- The module's exported global entries of each indexed extension (`TreeExport`), sorted by extension name. -/
  extTrees : Array TreeExport := #[]
  ownTheorems : Array (Name × Digest) := #[]
  headerDigest : Digest := unvouchedDigest
  deriving Inhabited, BEq

/-- Own imported-read metadata in a usage sidecar. Declaration entries can be looked up in the
olean itself by Lean, so only Lake needs their digests serialized separately. -/
structure OwnReadDigests extends ImportReadDigests where
  extDecls : Array (Name × Name × Digest) := #[]
  deriving Inhabited, BEq

/-- The order of the usage data's rows keyed by one name, such as `ownTheorems`: by name, each name once. -/
def nameDigestLt (a b : Name × Digest) : Bool := Name.quickLt a.1 b.1

/-- The order of the rows keyed by two names, such as `extDecls`: by the first, then the second, each pair once. -/
def twoNameDigestLt (a b : Name × Name × Digest) : Bool :=
  Name.quickLt a.1 b.1 || (a.1 == b.1 && Name.quickLt a.2.1 b.2.1)

/-- The deterministic digest of an ordinary serializable Lean value, including all constructor
scalar bytes. Deferred values are forced as in module compaction. A reference returns `none`:
its observable identity, including aliases across separately stored entries, is not hashed.

A read through this records nothing: it digests any value, imported data that no public function hands out included,
such as `SealedData`. Only the usage writer, the recording functions of this file, and these precise readers, which
`import all` this file, may call it: the usage writer (`ModuleUsage.lean`). -/
@[never_extract, extern "lean_usage_obj_digest"]
private opaque objDigest {α : Type} (value : @& α) : Option Digest

/-- The digest `objDigest` gives each element of `values`, taken with one memo for the whole array, so an object
several elements share is hashed once. The memo is keyed by address, which is sound because the array holds every
element alive for the call. A value of another boxed type reaches it through `unsafeCast` to `NonScalar`.

A read through this records nothing, as for `objDigest`. Only the usage writer, the recording functions of this file,
and these precise readers, which `import all` this file, may call it: the usage writer (`ModuleUsage.lean`). -/
@[never_extract, extern "lean_usage_obj_digests"]
private opaque objDigests (values : @& Array NonScalar) : Array (Option Digest)

/-- The fixed marker for an absent extension entry or an absent module entry array. -/
def absentEntryDigest : Digest := ⟨0, 0⟩

/-- The SHA-256 of `bytes`, truncated to a `Digest`. -/
@[extern "lean_usage_digest_bytes"]
opaque Digest.ofBytes (bytes : @& ByteArray) : Digest

/-- The XXH3-128 hash of the file's bytes, read in fixed-size chunks: what Lake compares to tell whether
a file it checks for usage cutoff is the one it recorded. -/
@[extern "lean_usage_file_digest"]
opaque fileDigest (path : @& System.FilePath) : IO Digest

/-- `fileDigest` of a file whose bytes are `bytes`. -/
@[extern "lean_usage_file_bytes_digest"]
opaque fileDigestOfBytes (bytes : @& ByteArray) : Digest

/-- What a file system records of a file, besides its bytes, that every write to it, truncation of it or replacement
of its path changes: its device and inode, its size, and its modification and status-change times in seconds and
nanoseconds. -/
structure FileStamp where
  dev : UInt64
  ino : UInt64
  size : UInt64
  mtimeSec : UInt64
  mtimeNsec : UInt64
  ctimeSec : UInt64
  ctimeNsec : UInt64
  deriving BEq, Inhabited

/-- The stamp of the file at `path` now, or `none` if it cannot be read (or on Windows). -/
@[extern "lean_usage_file_stamp"]
opaque fileStamp (path : @& System.FilePath) : IO (Option FileStamp)

/-- The permission bits (`st_mode & 0o7777`) of the file at `path`, following symbolic links, or `none` if it cannot
be read (or on Windows). -/
@[extern "lean_usage_file_mode"]
opaque fileMode (path : @& System.FilePath) : IO (Option UInt32)

/-- CLOCK_MONOTONIC, in nanoseconds: never decreasing, on any CPU, and never ahead of real time. -/
@[extern "lean_usage_mono_now"]
opaque monoNow : BaseIO UInt64

/--
Gives the calling thread's empty heap pages back to the process, and the process's free pages back to the system
(`mi_collect(true)`; nothing without mimalloc). mimalloc keeps a thread's last empty page of each size class for that
thread's next allocation, so a thread that made many short-lived maps and arrays and then waits keeps their pages.
-/
@[extern "lean_usage_release_thread_memory"]
opaque releaseThreadMemory : BaseIO Unit

/-- A `monoNow` reading that only ever rises (`ObservedAt.raise`), stored with release order and read with acquire
order (`ObservedAt.after`): Lake's record that every file of a usage-cutoff record had the recorded stamp in a stat that
began after the reading. -/
opaque ObservedAtImpl : NonemptyType := ⟨Unit, inferInstance⟩

abbrev ObservedAt : Type := ObservedAtImpl.type

instance : Nonempty ObservedAt := ObservedAtImpl.property

/-- A new `ObservedAt` whose reading is 0, which no `ObservedAt.after` accepts. -/
@[extern "lean_usage_observed_new"]
opaque ObservedAt.new : BaseIO ObservedAt

/-- Raises `o`'s reading to `t` if it is below `t` (a `compare_exchange` with release order). -/
@[extern "lean_usage_observed_raise"]
opaque ObservedAt.raise (o : @& ObservedAt) (t : UInt64) : BaseIO Unit

/-- Whether `o`'s reading, loaded with acquire order, is strictly greater than `t0`. -/
@[extern "lean_usage_observed_after"]
opaque ObservedAt.after (o : @& ObservedAt) (t0 : UInt64) : BaseIO Bool

/-- `fileDigest`, with the stamp of the file the bytes were read from if it stands for them: the open file's stamp
was the same before and after the read, and its status-change time lay far enough before the read began
(`stampSettled`, against the realtime clock read before the first `fstat`) that any later change to the file shows in
its stamp. `none` if not (or on Windows). -/
@[extern "lean_usage_file_digest_stamped"]
opaque fileDigestStamped (path : @& System.FilePath) : IO (Digest × Option FileStamp)

/-- Whether a stamp whose status-change time has nanosecond field `ctimeNsec` and lay `ageNs` nanoseconds before its
read began stands for the file's bytes, on a file system whose `statfs` type is `fsType` (`statfsOk`: `statfs`
succeeded) and whose timestamp clock advances every `tickNs` nanoseconds (not positive: unknown): more than
`max 50 ms (4 * tickNs)` on ext4, XFS, Btrfs and tmpfs with a nonzero `ctimeNsec` and a known tick, more than 2 s
otherwise (`src/library/usage_digest.cpp`, `stamp_settled`). -/
@[extern "lean_usage_stamp_settled"]
opaque stampSettled (statfsOk : Bool) (fsType ctimeNsec : UInt64) (tickNs ageNs : Int64) : Bool

/-- Whether the file system holding `path` is one whose stamps `stampSettled` judges by its fine rule (ext4, XFS,
Btrfs and tmpfs on Linux, with a known timestamp tick): its kernel sets a file's status-change time at every change,
so a settled stamp there with a nonzero `ctimeNsec` stands for the same bytes in a later process too. `false` if
`statfs` fails, and off Linux. -/
@[extern "lean_usage_stamps_fine"]
opaque stampsFine (path : @& System.FilePath) : IO Bool

/-- Writes `bytes` to `path` as a new file renamed over it, never changing the file at `path` in place: a stamp
(`fileDigestStamped`) cannot tell a file being rewritten in place, whose write stalls mid-copy, from one at rest. -/
def writeFileReplacing (path : System.FilePath) (bytes : ByteArray) : IO Unit := do
  let tmp := path.addExtension s!"tmp.{← IO.Process.getPID}"
  IO.FS.writeBinFile tmp bytes
  IO.FS.rename tmp path

/-- The file's bytes, with the stamp of the file they were read from if it stands for them, as for
`fileDigestStamped`. -/
@[extern "lean_usage_read_file_stamped"]
opaque readFileStamped (path : @& System.FilePath) : IO (ByteArray × Option FileStamp)

/-- `acc` followed by `v` as 16 lowercase hex digits, most significant first. Shifts a `UInt64` rather than converting
it to a `Nat`, which goes through big-number division at 2^63 and above. -/
private def hex16 (acc : String) (v : UInt64) : String := Id.run do
  let mut s := acc
  for i in [0:16] do
    let d := ((v >>> (4 * (15 - i)).toUInt64) &&& 0xf).toUInt8
    s := s.push (Char.ofUInt8 (if d < 10 then '0'.toUInt8 + d else 'a'.toUInt8 - 10 + d))
  return s

/-- `acc` followed by `d.hex`. -/
def Digest.hexInto (acc : String) (d : Digest) : String := hex16 (hex16 acc d.hi) d.lo

/-- 32 lowercase hex digits. -/
def Digest.hex (d : Digest) : String := d.hexInto ""

/-- The order of `hex`, without building the strings. -/
def Digest.lt (a b : Digest) : Bool := a.hi < b.hi || (a.hi == b.hi && a.lo < b.lo)

/-- Parses exactly 32 lowercase hex digits. -/
def Digest.ofHex? (s : String) : Option Digest := do
  let bs := s.toUTF8
  guard (bs.size == 32)
  let digit (b : UInt8) : Option UInt64 :=
    if '0'.toUInt8 ≤ b && b ≤ '9'.toUInt8 then some (b - '0'.toUInt8).toUInt64
    else if 'a'.toUInt8 ≤ b && b ≤ 'f'.toUInt8 then some (b - 'a'.toUInt8 + 10).toUInt64
    else none
  -- Each half in a `UInt64`: a `Nat` fold would pass 2^64 and allocate a big number per digit.
  let half (start : Nat) : Option UInt64 :=
    bs.foldlM (start := start) (stop := start + 16) (init := 0) fun v b => (v <<< 4 ||| ·) <$> digit b
  return ⟨← half 0, ← half 16⟩

instance : ToJson Digest := ⟨fun d => .str d.hex⟩
instance : FromJson Digest := ⟨fun j => do
  let s ← j.getStr?
  (Digest.ofHex? s).elim (throw s!"expected a digest of 32 hex digits, got {s}") pure⟩

/-- An injective byte encoding, hashed by `finish`: every variable-length field is length-prefixed and
every alternative tagged, so different values never encode to the same bytes. -/
structure Enc where
  buf : ByteArray := .emptyWithCapacity 256

namespace Enc
@[inline] def u8 (e : Enc) (v : UInt8) : Enc := ⟨e.buf.push v⟩
def u64 (e : Enc) (v : UInt64) : Enc :=
  ⟨e.buf.push v.toUInt8 |>.push (v >>> 8).toUInt8 |>.push (v >>> 16).toUInt8 |>.push (v >>> 24).toUInt8
    |>.push (v >>> 32).toUInt8 |>.push (v >>> 40).toUInt8 |>.push (v >>> 48).toUInt8 |>.push (v >>> 56).toUInt8⟩
def bool (e : Enc) (v : Bool) : Enc := e.u8 (if v then 1 else 0)
def str (e : Enc) (s : String) : Enc := let b := s.toUTF8; ⟨(e.u64 b.size.toUInt64).buf ++ b⟩
def nat (e : Enc) (n : Nat) : Enc := e.str (toString n)
def digest (e : Enc) (d : Digest) : Enc := e.u64 d.hi |>.u64 d.lo
/-- The component count, then each component root first, tagged string or number. A fold rather than a recursion on
the prefix, whose base case would return the buffer it borrows and make the next push copy the whole buffer. -/
def name (e : Enc) (n : Name) : Enc :=
  n.components.foldl (init := e.nat n.getNumParts) fun e c => match c with
    | .str _ s => e.u8 1 |>.str s
    | .num _ k => e.u8 2 |>.nat k
    | .anonymous => e
def names (e : Enc) (ns : List Name) : Enc := ns.foldl name (e.nat ns.length)
/-- `xs`'s size, then each element encoded by `f`. -/
@[inline] def array {α : Type} (e : Enc) (xs : Array α) (f : Enc → α → Enc) : Enc := xs.foldl f (e.nat xs.size)
def nats (e : Enc) (ns : Array Nat) : Enc := e.array ns nat
def opt {α : Type} (e : Enc) (o : Option α) (f : Enc → α → Enc) : Enc :=
  match o with
  | none => e.u8 0
  | some a => f (e.u8 1) a
def finish (e : Enc) : Digest := Digest.ofBytes e.buf
end Enc

/-- By-name theorem observations retain both the semantic interface and exact kernel data.
Other declarations retain their existing semantic digest. -/
def kernelReadDigest (semantic : Digest) (theorem? : Option Digest) : Digest :=
  theorem?.elim semantic fun exact =>
    if exact == unvouchedDigest then unvouchedDigest else
      (({} : Enc).digest semantic |>.digest exact).finish

/-- All-constant observations include exact own theorems without changing moduleDigest. -/
def kernelModuleReadDigest (semantic : Digest) (theorems : Array (Name × Digest)) : Digest :=
  if theorems.any (·.2 == unvouchedDigest) then unvouchedDigest else
  if theorems.isEmpty then semantic else
    (({} : Enc).digest semantic |>.array theorems fun e (n, d) => e.name n |>.digest d).finish

/-- Closure observations propagate unvouched providers without changing the shape of their rows. -/
def readClosureDigest (pairs : Array (Name × Digest)) : Digest :=
  if pairs.any (·.2 == unvouchedDigest) then unvouchedDigest else
    (({} : Enc).array pairs fun e (n, d) => e.name n |>.digest d).finish

/-- What of a binder, besides its domain, an expression digest counts. -/
inductive BinderMode where
  /-- Nothing: exactly what `Expr.eqv` compares. -/
  | none
  /-- Binder infos (the compiler reads `instImplicit`), not names. -/
  | infos
  /-- Names and infos: types whose binders steer elaboration downstream. -/
  | namesInfos

/-- What of an `mdata` node an expression digest counts, besides its expression. -/
inductive MDataMode where
  /-- Nothing: the node is invisible. For theorem proofs, which the compiler never reads. -/
  | none
  /-- What the compiler reads: whether the node is a `[borrowed]` annotation (`isMarkedBorrowed`). Other payloads
  are left out; some carry fresh-name counters (proof-mode annotations), which differ between two runs. -/
  | compilerRead
  /-- The whole payload, exactly as `Expr.eqv` compares it (`mdataBytes`). For specialization-cache keys. -/
  | eqv

/-- `s` encoded so that two syntax trees encode alike exactly when `Syntax.structEq` holds: source information
is left out, and an identifier's raw text is the bytes `Substring.Raw.beq` compares. -/
private partial def syntaxEnc (e : Enc) : Syntax → Enc
  | .missing => e.u8 0
  | .node _ k args => args.foldl syntaxEnc (e.u8 1 |>.name k |>.nat args.size)
  | .atom _ v => e.u8 2 |>.str v
  | .ident _ raw v pre =>
    pre.foldl (init := e.u8 3 |>.str raw.repair.toString |>.name v |>.nat pre.length) fun e p => match p with
      | .namespace ns => e.u8 0 |>.name ns
      | .decl n fs => fs.foldl Enc.str (e.u8 1 |>.name n |>.nat fs.length)

/-- An `mdata` payload encoded so that two payloads encode alike exactly when they are `==` (`DataValue`'s derived
`BEq`, which compares syntax with `Syntax.structEq`), as `Expr.eqv` compares them: what `MDataMode.eqv` hashes. -/
@[export lean_usage_mdata_bytes]
private def mdataBytes (m : KVMap) : ByteArray :=
  (m.entries.foldl (init := ({} : Enc).nat m.entries.length) fun e (k, v) => valueEnc (e.name k) v).buf
where
  valueEnc (e : Enc) : DataValue → Enc
    | .ofString s => e.u8 0 |>.str s
    | .ofBool b => e.u8 1 |>.bool b
    | .ofName n => e.u8 2 |>.name n
    | .ofNat n => e.u8 3 |>.nat n
    | .ofInt (.ofNat n) => e.u8 4 |>.nat n
    | .ofInt (.negSucc n) => e.u8 5 |>.nat n
    | .ofSyntax s => syntaxEnc (e.u8 6) s

/-- Whether an `mdata` node with payload `m` is a `[borrowed]` annotation, as the compiler decides it
(`isMarkedBorrowed`): what `MDataMode.compilerRead` hashes. -/
@[export lean_usage_mdata_borrowed]
private def mdataBorrowed (m : KVMap) : Bool :=
  isMarkedBorrowed (.mdata m (.bvar 0))

/-- A Merkle SHA-256 digest of `e`'s structure (`src/library/usage_digest.cpp`), linear in its distinct
subterms, counting of binders what `mode` says and of `mdata` nodes what `mdata` says. -/
@[extern "lean_usage_expr_digest"]
opaque exprDigest (mode : BinderMode) (mdata : MDataMode) (e : @& Expr) : Digest

/-- One digest of `es` in order, by one digester, so subterms they share are digested once. -/
@[extern "lean_usage_exprs_digest"]
opaque exprsDigest (mode : BinderMode) (mdata : MDataMode) (es : @& Array Expr) : Digest

def externEnc (e : Enc) (d : ExternAttrData) : Enc :=
  let ⟨entries⟩ := d
  entries.foldl (init := e.nat entries.length) fun e x => match x with
    | .adhoc b => e.u8 1 |>.name b
    | .inline b p => e.u8 2 |>.name b |>.str p
    | .standard b f => e.u8 3 |>.name b |>.str f
    | .opaque => e.u8 4

def hintsEnc (e : Enc) : ReducibilityHints → Enc
  | .opaque => e.u8 0 | .abbrev => e.u8 1 | .regular h => e.u8 2 |>.u64 h.toUInt64
def safetyEnc (e : Enc) : DefinitionSafety → Enc
  | .safe => e.u8 0 | .unsafe => e.u8 1 | .partial => e.u8 2

/-- A name as the JSON array of its components, root first: each a string or a number. Unlike `toJson Name`
(`Name.toString`), this round-trips macro-scoped names and components containing `»`. -/
def nameToJson (n : Name) : Json :=
  .arr (go n #[])
where
  go : Name → Array Json → Array Json
    | .anonymous, acc => acc
    | .str p s, acc => (go p acc).push (.str s)
    | .num p k, acc => (go p acc).push (.num k)

/-- `acc` followed by `nameToJson n` as `Json.compress` prints it, without building the JSON value. -/
def nameJsonInto (acc : String) (n : Name) : String :=
  (go acc n).push ']'
where
  go (acc : String) : Name → String
    | .anonymous => acc.push '['
    | .str p s => Json.renderString s (sep (go acc p) p)
    | .num p k => sep (go acc p) p ++ toString k
  sep (acc : String) (p : Name) : String := if p.isAnonymous then acc else acc.push ','

/-- `acc` followed by `toJson d` as `Json.compress` prints it. -/
def digestJsonInto (acc : String) (d : Digest) : String := (d.hexInto (acc.push '"')).push '"'

/-- `acc` followed by `xs` as `Json.compress` prints a JSON array, each element printed by `f`. -/
@[inline] def arrayJsonInto {α : Type} (acc : String) (xs : Array α) (f : String → α → String) : String :=
  let acc := acc.push '['
  let acc := if h : 0 < xs.size then f acc xs[0] else acc
  (xs.foldl (start := 1) (init := acc) fun acc x => f (acc.push ',') x).push ']'

/-! ## Index keys (LINUX-2693 Key 2)

A reader of an indexed extension records the queries it made instead of a read of the whole index (`TreeQueries`): the
key codes the retrieval itself computed, in preorder (`src/library/usage_digest.cpp`, `lean_usage_tree_key`). Each
exported entry carries the codes of its key path (`TreeEntry`). `treeSelected` decides with the index's own matching
whether a recorded query could have returned an entry, and the usage writer and Lake both digest the entries it
selects (`treeSelectionDigest`): an entry change outside that set cannot change any answer the reader got. -/

set_option genSizeOf false in
set_option genInjectivity false in
/-- The queries a reader made of the indexed extensions, as its `.usage` records them, each array sorted. -/
structure TreeQueries where
  /-- Strict queries (`DiscrTree.getMatch` and every prefix `getMatchWithExtra` tries): the key codes in preorder,
  root first; `treeUnknown` for a position the retrieval did not reach, `treeTruncated` for the rest. -/
  strict : Array (Array UInt64) := #[]
  /-- Strict queries tagged with the trie they ran on (`DiscrTree.getMatchWithExtraIn`): element `t` holds those on
  trie `t` (`TreeEntry.tree`), coded as `strict`. They are tested against that trie's entries only. -/
  strictIn : Array (Array (Array UInt64)) := #[]
  /-- Root buckets read whole: `getMatchLiberal` (simp with `index := false`) and `getMatchWithExtra`'s look-ups of
  the roots of shorter applications. -/
  liberal : Array UInt64 := #[]
  /-- Unification queries (`DiscrTree.getUnify`), coded as `strict`; a query `*` matches any entry subtree. -/
  unify : Array (Array UInt64) := #[]
  /-- The hashes of the names a reader asked an index about, closed over the entries that share them. -/
  names : Array UInt64 := #[]
  /-- The hashes of the grind symbols a reader found. -/
  symbols : Array UInt64 := #[]

scoped instance : Inhabited TreeQueries := ⟨{}⟩
scoped instance : BEq TreeQueries := ⟨fun a b =>
  a.strict == b.strict && a.strictIn == b.strictIn && a.liberal == b.liberal && a.unify == b.unify &&
    a.names == b.names && a.symbols == b.symbols⟩

set_option genSizeOf false in
set_option genInjectivity false in
/-- `TreeQueries` indexed by root. -/
structure TreeQueryIndex where
  strictByRoot : Std.HashMap UInt64 (Array (Array UInt64)) := {}
  /-- `strictIn`, per trie. -/
  strictInByRoot : Array (Std.HashMap UInt64 (Array (Array UInt64))) := #[]
  /-- Whether any strict (not tagged) or liberal query was made: each returns the entries whose path is `*`. -/
  anyStrict : Bool := false
  /-- Per trie, whether a query tagged with it was made: it returns that trie's entries whose path is `*`. -/
  anyIn : Array Bool := #[]
  liberal : Std.HashSet UInt64 := {}
  unifyByRoot : Std.HashMap UInt64 (Array (Array UInt64)) := {}
  /-- Whether a unification query had root `*`, which returns every entry. -/
  unifyAll : Bool := false
  anyUnify : Bool := false
  names : Std.HashSet UInt64 := {}
  symbols : Std.HashSet UInt64 := {}

/-- Queries indexed by their root code. -/
def treeByRoot (qs : Array (Array UInt64)) : Std.HashMap UInt64 (Array (Array UInt64)) :=
  qs.foldl (init := {}) fun m p =>
    if h : 0 < p.size then m.alter p[0] fun o => some ((o.getD #[]).push p) else m

def TreeQueryIndex.ofQueries (q : TreeQueries) : TreeQueryIndex := Id.run do
  let mut unifyByRoot : Std.HashMap UInt64 (Array (Array UInt64)) := {}
  let mut unifyAll := false
  for p in q.unify do
    if h : 0 < p.size then
      if p[0] == treeStar then unifyAll := true
      else unifyByRoot := unifyByRoot.alter p[0] fun o => some ((o.getD #[]).push p)
  return {
    strictByRoot := treeByRoot q.strict, unifyByRoot, unifyAll
    strictInByRoot := q.strictIn.map treeByRoot
    anyStrict := !q.strict.isEmpty || !q.liberal.isEmpty
    anyIn := q.strictIn.map (!·.isEmpty)
    anyUnify := !q.unify.isEmpty
    liberal := q.liberal.foldl (·.insert ·) {}
    names := q.names.foldl (·.insert ·) {}
    symbols := q.symbols.foldl (·.insert ·) {} }

/-- The strict queries with root `bucket` that an entry of trie `tree` is tested against: those not tagged, and those
tagged with `tree`. -/
def TreeQueryIndex.strictFor (idx : TreeQueryIndex) (tree : UInt64) (bucket : UInt64) : Array (Array UInt64) :=
  idx.strictByRoot.getD bucket #[] ++ ((idx.strictInByRoot[tree.toNat]?).map (·.getD bucket #[])).getD #[]

/-- The position after the subtree that starts at `j` of the preorder codes `p`, or `none` if `p` does not show where
it ends: an arity of 255 or more, a truncation, or the end of `p`. An unknown position is one node. -/
def treeSkip (p : Array UInt64) (j : Nat) : Option Nat :=
  go j 1 (p.size + 1)
where
  go (j need : Nat) : Nat → Option Nat
    | 0 => none
    | fuel + 1 =>
      if need == 0 then some j else
      match p[j]? with
      | none => none
      | some c =>
        if c == treeTruncated then none
        else if c == treeUnknown then go (j + 1) (need - 1) fuel
        else
          let a := treeArity c
          if a == 0xff then none else go (j + 1) (need - 1 + a.toNat) fuel

/-- How far retrieval of the query `q` walks into an entry whose key path is `p`, both in preorder with equal roots: the
number of positions of `p` whose trie nodes it visits, `p.size` when it would return the entry. As `getMatchLoop`
walks (`unify := false`): an entry `*` skips one query subtree; any other entry key must equal the query's key there (a
query `.other` is not a wildcard, and a query `*` only meets entry `*`). As `getUnify` walks (`unify := true`): also, a
query `*` (a metavariable) skips one entry subtree, visiting all of it. A position the query does not show (unknown,
truncated, or a shape the codes cannot place) counts as visited to the end, which only selects more. -/
def treeVisited (unify : Bool) (p q : Array UInt64) : Nat :=
  go 1 1 (p.size + q.size + 1)
where
  go (i j : Nat) : Nat → Nat
    | 0 => p.size
    | fuel + 1 =>
      match p[i]? with
      | none => p.size
      | some k =>
        if k == treeStar then
          match treeSkip q j with
          | some j' => go (i + 1) j' fuel
          | none => p.size
        else match q[j]? with
          | none => p.size
          | some c =>
            if c == treeUnknown || c == treeTruncated then p.size
            else if unify && c == treeStar then
              match treeSkip p i with
              | some i' => go i' (j + 1) fuel
              | none => p.size
            else if k == c then go (i + 1) (j + 1) fuel
            else i

/-- Whether strict retrieval (`DiscrTree.getMatch`) of the query `q` can return an entry whose key path is `p`
(`treeVisited`). -/
def treeMatchStrict (p q : Array UInt64) : Bool := treeVisited false p q == p.size

/-- Whether unification retrieval (`DiscrTree.getUnify`) of the query `q` can return an entry whose key path is `p`
(`treeVisited`). -/
def treeMatchUnify (p q : Array UInt64) : Bool := treeVisited true p q == p.size

/-- Whether a recorded query of the reader could have returned entry `e` of an extension of kind `kind`. A tree entry is
tested against every query not tagged with a trie, and against the strict queries tagged with its own trie, each under
its retrieval's matching: any code can run any retrieval on any tree, but a tagged query ran on that trie. -/
def treeSelectedByQueries (idx : TreeQueryIndex) (kind : TreeKind) (e : TreeEntry) : Bool :=
  if e.bucket == treeNoBucket then false else
  match kind with
  | .strict | .unify =>
    (e.bucket == treeStar && (idx.anyStrict || idx.anyUnify || idx.anyIn[e.tree.toNat]?.getD false)) ||
      idx.liberal.contains e.bucket || idx.unifyAll ||
      (idx.strictFor e.tree e.bucket).any (treeMatchStrict e.path ·) ||
      (idx.unifyByRoot.getD e.bucket #[]).any (treeMatchUnify e.path ·)
  -- Grind processes every theorem filed under a symbol it found (`activateTheoremsCore`: it checks, copies and
  -- reinserts the ones with symbols left), so a theorem is selected once its first symbol, its bucket, was found.
  | .symbols => idx.symbols.contains e.bucket

/-- Whether entry `e` is in the reader's selection: a recorded query could have returned it, or the reader asked about
one of its names. -/
def treeSelected (idx : TreeQueryIndex) (kind : TreeKind) (e : TreeEntry) : Bool :=
  e.names.any idx.names.contains || treeSelectedByQueries idx kind e

/-- The digest of the selected entries of one module's `entries`, in their order, or `none` if none is selected:
`unvouchedDigest` if one of them is unvouched. -/
def treeModuleSelection (idx : TreeQueryIndex) (kind : TreeKind) (entries : Array TreeEntry) : Option Digest :=
  let ds := entries.filterMap fun e => if treeSelected idx kind e then some e.digest else none
  if ds.isEmpty then none
  else if ds.contains unvouchedDigest then some unvouchedDigest
  else some (({} : Enc).array ds Enc.digest).finish

/-- The lexicographic order of key-code arrays, which sorts `TreeQueries.strict` and `unify`. -/
def treeQueryLt (a b : Array UInt64) : Bool := Id.run do
  for i in [0:min a.size b.size] do
    if a[i]! != b[i]! then return a[i]! < b[i]!
  return a.size < b.size

/-- One step of the hash `treeVisitedNodes` names a key path's prefix by. -/
@[inline] private def treePrefixMix (h k : UInt64) : UInt64 :=
  let h := (h ^^^ k) * 0x100000001b3
  h ^^^ (h >>> 29)

/-- The recorded queries entry `e` is walked against, with their row kind: `0` strict, not tagged; `1` unification;
`2 + t` strict, tagged with trie `t` (only for an entry of trie `t`). -/
def TreeQueryIndex.queriesFor (idx : TreeQueryIndex) (e : TreeEntry) : Array (UInt8 × Array (Array UInt64)) :=
  #[(0, idx.strictByRoot.getD e.bucket #[]), (1, idx.unifyByRoot.getD e.bucket #[]),
    (2 + e.tree.toUInt8, ((idx.strictInByRoot[e.tree.toNat]?).map (·.getD e.bucket #[])).getD #[])]

/-- The trie nodes the reader's queries visit, which decide the work each retrieval does and so the heartbeats it
counts. Per query, each visited node: a prefix of a closure entry's path under the query's root that the walk reaches
(`treeVisited`), in the entry's trie (`TreeEntry.tree`: an extension's `pre` and `post` tries are walked apart), named
by a hash of the trie and the prefix, with its children: `(0, 0)` for a leaf, `(1, k)` for a node whose only child key
in the closure is `k`, `(2, 0)` for one with more. Retrieval does the same work at each node it visits whatever the
keys of children it does not visit, as long as the node keeps its shape (a `.chain` with one child, a `.node` with
none or more), and a module's own entries can only add children: so a node with one imported child keeps its shape
exactly when that child's key stays, and one with more keeps it as long as it has more. A node in `fixed`, whose shape
the toolchain's own entries fix (`treeCoreFixed`), is left out. Two closures with equal selections and equal visited
nodes give every recorded query the same walk and the same allocations, in whichever trie it ran. Sorted by query, then
by node. -/
def treeVisitedNodes (idx : TreeQueryIndex) (ext : Name) (modules : Array (Name × ImportReadDigests))
    (fixed : Std.HashSet UInt64) : Array (UInt8 × Array UInt64 × Array (UInt64 × UInt8 × UInt64)) := Id.run do
  -- per query and visited node: the first child key seen, and whether another one was seen
  let mut seen : Std.HashMap (UInt8 × Array UInt64) (Std.HashMap UInt64 (Option UInt64 × Bool)) := {}
  for (_, d) in modules do
    let some x := d.extTrees.find? (·.ext == ext) | continue
    for e in x.entries do
      if e.bucket == treeNoBucket || e.bucket == treeStar then continue
      for (kind, qs) in idx.queriesFor e do
        for q in qs do
          let n := treeVisited (kind == 1) e.path q
          let mut nodes := seen.getD (kind, q) {}
          let mut h : UInt64 := treePrefixMix 0xcbf29ce484222325 e.tree
          for len in [1:n + 1] do
            h := treePrefixMix h e.path[len - 1]!
            if fixed.contains h then continue
            let child := e.path[len]?
            nodes := nodes.alter h fun
              | none => some (child, false)
              | some (c, more) => some (c, more || c != child)
          seen := seen.insert (kind, q) nodes
  -- A query whose visited nodes are all fixed has no row: the first project entry under a root the toolchain fills
  -- changes nothing.
  let rows := seen.toArray.filterMap fun ((kind, q), nodes) =>
    if nodes.isEmpty then none else
    let ns := nodes.toArray.map fun (h, (c, more)) =>
      match c, more with
      | none, _ => (h, (0 : UInt8), (0 : UInt64))
      | some _, true => (h, 2, 0)
      | some k, false => (h, 1, k)
    some (kind, q, ns.qsort fun a b => a.1 < b.1 || (a.1 == b.1 && (a.2.1 < b.2.1 || (a.2.1 == b.2.1 && a.2.2 < b.2.2))))
  return rows.qsort fun (k₁, q₁, _) (k₂, q₂, _) => k₁ < k₂ || (k₁ == k₂ && treeQueryLt q₁ q₂)

/-- The nodes the reader's queries visit whose shape the toolchain's own entries `entries` fix: nodes with two child
keys or more, or with a child and an entry that ends there, among the toolchain's entries alone. The toolchain is the
same for as long as a module can be kept, and an import can only add children and entries to such a node, so it stays a
`.node` with children, and a retrieval does the same work there whatever an import adds or removes (a child it then
visits is a node of its own, which counts unless fixed too). Named as `treeVisitedNodes` names them; sorted. -/
def treeCoreFixed (idx : TreeQueryIndex) (entries : Array TreeEntry) : Array UInt64 := Id.run do
  -- per visited node: up to two distinct child keys seen, and whether an entry ends there
  let mut nodes : Std.HashMap UInt64 (Array UInt64 × Bool) := {}
  for e in entries do
    if e.bucket == treeNoBucket || e.bucket == treeStar then continue
    for (kind, qs) in idx.queriesFor e do
      for q in qs do
        let n := treeVisited (kind == 1) e.path q
        let mut h : UInt64 := treePrefixMix 0xcbf29ce484222325 e.tree
        for len in [1:n + 1] do
          h := treePrefixMix h e.path[len - 1]!
          let (cs, ends) := nodes.getD h (#[], false)
          nodes := nodes.insert h <| match e.path[len]? with
            | none => (cs, true)
            | some k => (if cs.contains k || cs.size ≥ 2 then cs else cs.push k, ends)
  return (nodes.toArray.filterMap fun (h, (cs, ends)) =>
    if cs.size ≥ 2 || (cs.size ≥ 1 && ends) then some h else none).qsort (· < ·)

/-- What a reader records of indexed extension `ext`, of kind `kind`, which it read by key (`readTrees`), and Lake
computes again: over the closure's modules in import order (`modules`, each with its usage digests), each module with a
selected entry and the digest of its selected entries (`readClosureDigest`), followed, for tree kinds, by the nodes its
queries visit outside `fixed` (`treeVisitedNodes`). A module with entries of `ext` (`extMods`) but no keys for them
(`extTrees`: an extension registered twice, or a writer that did not key it) is selected whole, with its `extMods`
digest. -/
def treeSelectionDigest (idx : TreeQueryIndex) (ext : Name) (kind : TreeKind)
    (modules : Array (Name × ImportReadDigests)) (fixed : Array UInt64) : Digest :=
  let sel := readClosureDigest <| modules.filterMap fun (m, d) =>
    match d.extTrees.find? (·.ext == ext) with
    | some x => (m, ·) <$> treeModuleSelection idx kind x.entries
    | none => d.extMods.find? (·.1 == ext) |>.map fun (_, md) =>
      (m, if md == unvouchedDigest then md else (({} : Enc).u8 0xff |>.digest md).finish)
  match kind with
  | .symbols => sel
  | .strict | .unify =>
    if sel == unvouchedDigest then sel else
    let words (e : Enc) (ws : Array UInt64) : Enc := e.array ws Enc.u64
    let rows := treeVisitedNodes idx ext modules (fixed.foldl (·.insert ·) {})
    (({} : Enc).digest sel |>.array rows fun e (k, q, ns) =>
      words (e.u8 k) q |>.array ns fun e (h, c, k) => e.u64 h |>.u8 c |>.u64 k).finish

/-- `acc` followed by the JSON string of `ws`, each word as 16 lowercase hex digits, most significant first. -/
def hexWordsJsonInto (acc : String) (ws : Array UInt64) : String :=
  (ws.foldl (init := acc.push '"') hex16).push '"'

/-- The words of `s`, 16 lowercase hex digits each (`hexWordsJsonInto`), or `none`. -/
def hexWords? (s : String) : Option (Array UInt64) := do
  let bs := s.toUTF8
  guard (bs.size % 16 == 0)
  let digit (b : UInt8) : Option UInt64 :=
    if '0'.toUInt8 ≤ b && b ≤ '9'.toUInt8 then some (b - '0'.toUInt8).toUInt64
    else if 'a'.toUInt8 ≤ b && b ≤ 'f'.toUInt8 then some (b - 'a'.toUInt8 + 10).toUInt64
    else none
  let word (start : Nat) : Option UInt64 :=
    bs.foldlM (start := start) (stop := start + 16) (init := 0) fun v b => (v <<< 4 ||| ·) <$> digit b
  (Array.range (bs.size / 16)).mapM fun k => word (16 * k)

/-- An entry as the usage data writes it: `[[bucket, tree], path, names, digest]`, the first three as hex words. -/
def treeEntryJsonInto (acc : String) (e : TreeEntry) : String :=
  let acc := hexWordsJsonInto (acc.push '[') #[e.bucket, e.tree]
  let acc := hexWordsJsonInto (acc.push ',') e.path
  let acc := hexWordsJsonInto (acc.push ',') e.names
  (digestJsonInto (acc.push ',') e.digest).push ']'

/-- A module's entries of one extension: `[extension, kind, entries]`. -/
def treeExportJsonInto (acc : String) (x : TreeExport) : String :=
  let acc := (nameJsonInto (acc.push '[') x.ext).push ','
  let acc := (acc ++ toString x.kind.toNat).push ','
  (arrayJsonInto acc x.entries treeEntryJsonInto).push ']'

/-- Reads `treeEntryJsonInto`'s output. -/
def TreeEntry.ofJson? (j : Json) : Except String TreeEntry := do
  let #[b, p, n, d] ← j.getArr? | throw s!"expected an index entry, got {j.compress}"
  let words (v : Json) : Except String (Array UInt64) := do
    match hexWords? (← v.getStr?) with
    | some ws => return ws
    | none => throw s!"expected hex words, got {v.compress}"
  let #[bucket, tree] ← words b | throw s!"expected a bucket and a trie, got {b.compress}"
  return { bucket, tree, path := ← words p, names := ← words n, digest := ← fromJson? d }

/-- `treeEntryJsonInto` as a JSON value. -/
def TreeEntry.toJson (e : TreeEntry) : Json :=
  let words (ws : Array UInt64) : Json := .str (ws.foldl (init := "") hex16)
  .arr #[words #[e.bucket, e.tree], words e.path, words e.names, Lean.toJson e.digest]

/-- The queries as the `.usage` records them: a table of the key codes the queries hold (`keys`, sorted, as hex
words), each query as the indices of its codes in it, and the names and symbols as hex words. -/
def treeQueriesJsonInto (acc : String) (q : TreeQueries) : String :=
  let codes : Std.HashSet UInt64 := q.liberal.foldl (·.insert ·) {}
  let codes := (q.strict ++ q.unify ++ q.strictIn.flatten).foldl (fun s p => p.foldl (·.insert ·) s) codes
  let keys := codes.toArray.qsort (· < ·)
  let index : Std.HashMap UInt64 Nat := keys.zipIdx.foldl (fun m (k, i) => m.insert k i) {}
  let code (acc : String) (c : UInt64) : String := acc ++ toString (index.getD c 0)
  let path (acc : String) (p : Array UInt64) : String := arrayJsonInto acc p code
  let acc := hexWordsJsonInto (acc ++ "{\"keys\":") keys
  let acc := arrayJsonInto (acc ++ ",\"liberal\":") q.liberal code
  let acc := hexWordsJsonInto (acc ++ ",\"names\":") q.names
  let acc := arrayJsonInto (acc ++ ",\"strict\":") q.strict path
  let acc := arrayJsonInto (acc ++ ",\"strictIn\":") q.strictIn fun acc qs => arrayJsonInto acc qs path
  let acc := hexWordsJsonInto (acc ++ ",\"symbols\":") q.symbols
  (arrayJsonInto (acc ++ ",\"unify\":") q.unify path).push '}'

/-- Reads `treeQueriesJsonInto`'s output. -/
def TreeQueries.ofJson? (j : Json) : Except String TreeQueries := do
  let words (field : String) : Except String (Array UInt64) := do
    match hexWords? (← j.getObjValAs? String field) with
    | some ws => return ws
    | none => throw s!"expected hex words in {field}"
  let keys ← words "keys"
  let code (v : Json) : Except String UInt64 := do
    match keys[← v.getNat?]? with
    | some c => return c
    | none => throw s!"key index out of range: {v.compress}"
  let path (v : Json) : Except String (Array UInt64) := do (← v.getArr?).mapM code
  return {
    liberal := ← (← j.getObjValAs? (Array Json) "liberal").mapM code
    names := ← words "names"
    strict := ← (← j.getObjValAs? (Array Json) "strict").mapM path
    strictIn := ← (← j.getObjValAs? (Array Json) "strictIn").mapM fun v => do (← v.getArr?).mapM path
    symbols := ← words "symbols"
    unify := ← (← j.getObjValAs? (Array Json) "unify").mapM path }

end Lean.ModuleUsage
