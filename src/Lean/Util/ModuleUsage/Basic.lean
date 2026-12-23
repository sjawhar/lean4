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
import Init.While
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

set_option genSizeOf false in
/-- The finer usage keys (LINUX-4034), each of which records some reads by key beside the whole form the release before
it recorded. A key named in Lake's `LAKE_USAGE_KEYS_OFF` (`UsageKey.parseList`), and in the gate's equivalent, is decided
by that whole form alone, as before the key. -/
inductive UsageKey where
  /-- Simp sets and simprocs read by the queries of each trie (Key 2). -/
  | simp
  /-- Grind theorems read by the symbols found (Key 2). -/
  | grind
  /-- Instances read by the unification queries (Key 2). -/
  | inst
  /-- One module's constant names (`open private`, Key 1). -/
  | modnames
  /-- A module's importers. -/
  | importers
  /-- A namespace's constants. -/
  | nsconsts
  /-- An extra module used for one declaration's data. -/
  | extradecl
  /-- Definition bodies (Key 4). -/
  | bodies
  /-- Closure and table digests by key. -/
  | tables

/-- Every finer usage key, in order. -/
def UsageKey.all : Array UsageKey :=
  #[.simp, .grind, .inst, .modnames, .importers, .nsconsts, .extradecl, .bodies, .tables]

/-- The name of a key, as `LAKE_USAGE_KEYS_OFF` and a `.usage`'s `uncovered` rows write it. -/
def UsageKey.name : UsageKey → String
  | .simp => "simp" | .grind => "grind" | .inst => "inst" | .modnames => "modnames" | .importers => "importers"
  | .nsconsts => "nsconsts" | .extradecl => "extradecl" | .bodies => "bodies" | .tables => "tables"

scoped instance : BEq UsageKey := ⟨fun a b => a.name == b.name⟩

/-- The key named `n`, if any. -/
def UsageKey.ofName? (n : String) : Option UsageKey :=
  UsageKey.all.find? (·.name == n)

/-- The keys a comma-separated list names (spaces around a name ignored; the empty list names none), each once, or the
error that names the first name it does not know. The one parser of `LAKE_USAGE_KEYS_OFF`, for Lake and the gate. -/
def UsageKey.parseList (s : String) : Except String (Array UsageKey) := do
  -- per name: its characters, and whether whitespace followed them (kept only if more characters come, so that
  -- whitespace around a name is dropped and whitespace inside one makes it unknown)
  let (parts, last, _) := s.foldl (init := ((#[] : Array String), "", false)) fun (ps, cur, ws) c =>
    if c == ',' then (ps.push cur, "", false)
    else if c.isWhitespace then (ps, cur, !cur.isEmpty)
    else (ps, (if ws then cur.push ' ' else cur).push c, false)
  (parts.push last).foldlM (init := #[]) fun ks n =>
    if n.isEmpty then .ok ks else
    match UsageKey.ofName? n with
    | some k => .ok (if ks.contains k then ks else ks.push k)
    | none => .error s!"unknown usage key '{n}' (known: {", ".intercalate (UsageKey.all.map (·.name)).toList})"

/-- The finer usage key an indexed extension of this kind belongs to: simp sets and simprocs `simp`, instances `inst`,
grind `grind`. -/
def TreeKind.key : TreeKind → UsageKey
  | .strict => .simp | .unify => .inst | .symbols => .grind

/-- The keys a release reads whole by default, beside those `LAKE_USAGE_KEYS_OFF` names: every key whose code the release
does not hold, so that a key named here first decides nothing until its code lands, and a key whose code lands leaves
this list in the same change (tests/elab/usageKeysDefault.lean). Lake's decision reads whole the union of the two
(`Lake.UsageDecide.Facts.defaultOff`, to which a test can add keys). -/
def UsageKey.releaseDefaultOff : Array UsageKey :=
  #[.modnames, .importers, .nsconsts, .extradecl, .bodies, .tables]

/-- The read sites the finer keys record, as `<site rule>.<lookup>`: each a lookup of an indexed extension whose read a
key records, and each with a probe command `hbprobe.site.<site>` and its twin in tests/elab/heartbeatReportProbe.lean,
which tests/elab/heartbeatReportProbeCheck.lean holds to this list (LINUX-4034's c-heartbeats: recording adds no
heartbeat). -/
def recordedReadSites : Array String := #[
  -- simp: the queries of the simp set's tries, the names rewriting asks about (a local definition's among them, in
  -- `isLetDeclToUnfold`), the names erasing asks about (a declaration's equation list in `eraseCore`, the converse
  -- orientation in `addSimpTheorem`'s `eraseIfExists`), rewriting itself (its queries and the entries they return), the
  -- by-key reads of the set, and the running set's whole read and keyed retrieval (LINUX-4034's seal)
  "simp.getMatchWithExtra", "simp.getMatchLiberal", "simp.erased", "simp.toUnfold", "simp.isLetDeclToUnfold",
  "simp.isLemma", "simp.eraseCore", "simp.eraseIfExists", "simp.rewrite", "simp.tactic", "simp.contextWhole",
  "simp.getMatchingSimpTheorems",
  -- simprocs: the queries of their tries (their by-key read is the simp tactic's, `simp.tactic`)
  "simprocs.getMatchWithExtra",
  -- instances: a class's lookup, its unification query and the entries it returns, by synthesis and by the reader for
  -- code outside synthesis
  "inst.getInstances", "inst.getGlobalInstancesByKey",
  -- grind: each theorem of a grind set its E-matching activates, noted for the writer's own check (in memory only)
  "grind.activate"]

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
  /-- Each own declaration's exact digest for by-name observation: a theorem's whole kernel data, with the
  declaration's own-table entries (`digestedOwnTables`, but not its compiled code: `compiledCodeTables`) when it has
  any, exactly as importers load them. Named for its first use. -/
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

/-- A by-name observation of a declaration retains its semantic interface and, when it has one, its exact row
(`ImportReadDigests.ownTheorems`): a theorem's kernel data and the declaration's own-table entries but its compiled
code. -/
def kernelReadDigest (semantic : Digest) (theorem? : Option Digest) : Digest :=
  theorem?.elim semantic fun exact =>
    if exact == unvouchedDigest then unvouchedDigest else
      (({} : Enc).digest semantic |>.digest exact).finish

/-- A by-name observation of a declaration whose semantic digest a `used` digest already covers: its exact row
alone. Tagged, so that it never equals a `kernelReadDigest`, and a reader that does not know which of the two a row
holds may accept either. -/
def exactReadDigest (exact : Digest) : Digest :=
  if exact == unvouchedDigest then unvouchedDigest else
    (({} : Enc).str "exact" |>.digest exact).finish

/-- All-constant observations include the exact rows (`ImportReadDigests.ownTheorems`) without changing
moduleDigest. -/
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
is left out, and an identifier's raw text is the bytes `Substring.Raw.beq` compares.

This is one of the cutoff's two stated exceptions to "a kept module elaborates as a fresh compile would" (the other is
the compiled-code tables, `ModuleUsage.compiledCodeTables`): anything a module derives from source positions inside
imported values (such as `getPos?` of syntax in an imported declaration's `mdata`, or a value copied with that syntax)
may be the positions of the compile it was kept from. Positions move whenever lines move, and no kernel check depends
on them. The test `rf_pos_only` keeps a module across such a change, and `rf_pos_content` rebuilds it when the same
value's content changes. -/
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

/-- Reads a name as `nameToJson` writes it. -/
def nameOfJson? (j : Json) : Except String Name :=
  (do (← j.getArr?).foldlM (init := Name.anonymous) fun p c => do
    match c with
    | .str s => return Name.mkStr p s
    | .num _ => return Name.mkNum p (← fromJson? c)
    | _ => throw s!"expected a name component, got {c.compress}")

/-! ## Why a read is whole (LINUX-4034)

The finer usage keys record some reads by key beside the whole form the release before them recorded. A read that a
module's record keeps whole names why, so that a decision can tell a whole read kept on purpose from a missed key. -/

set_option genSizeOf false in
/-- Why a reader's record keeps a read whole instead of keyed (`.usage` field `treeWhole`; Lake's refusal sites). -/
inductive WholeCause where
  /-- No finer key covers the read: the extension, the class or the scope is read as the release before the keys read
  it. Every whole read is so until a key covers it. -/
  | notKeyed
  /-- A public getter read it (`getSimpTheorems`, `SimpExtension.getTheorems`, `getSimprocs`, `getEMatchTheorems`,
  any getter but the tactics' by-key ones): a reader that lists the set or hands its state on, such as `exact?`,
  `apply?` and `rw?` through `LazyDiscrTree`, `SpecDB`, grind's `NormSym` or lint. A whole read wins over the same
  module's keyed reads. -/
  | publicGetter
  /-- Default instances, a separate map read whole. -/
  | defaultInstances
  /-- The recorder passed one of its bounds (queries, frames), so the record misses queries. -/
  | bound
  /-- A library registered a grind propagator or solver, or wrote a builtin table after the seal, so code outside the
  toolchain can see a keyed state. -/
  | libraryCallback
  /-- The writer's self-check found an entry a retrieval returned that the rule does not select (`uncovered`). -/
  | selfCheckMiss
  /-- The keyed state was read outside a recorded retrieval: a walk of `lemmaNames`, `toUnfold` or `erased`, or a
  `getUnify`/`getMatch` on it that names no tree (machcsl's `SymSimp`, `FrameFilter`). -/
  | outsideRetrieval
  /-- The module-file pin: a reader that is no module file, or that `import all`s a module-system file, reads that
  file's entries whole. -/
  | moduleFilePin
  /-- The read's key is switched off by the caller (`LAKE_USAGE_KEYS_OFF`, the gate's setting) and is not in the
  release's default set; a decision's cause, never a record's. -/
  | keyOff
  /-- The read's key is in the release's default set (`UsageKey.releaseDefaultOff`); a decision's cause, never a
  record's. -/
  | defaultOff

/-- The stable name of a cause, as the `.usage` and the decision records write it. -/
def WholeCause.name : WholeCause → String
  | .notKeyed => "not-keyed" | .publicGetter => "public-getter" | .defaultInstances => "default-instances"
  | .bound => "recorder-bound" | .libraryCallback => "library-callback"
  | .selfCheckMiss => "self-check-miss" | .outsideRetrieval => "outside-retrieval" | .moduleFilePin => "module-file-pin"
  | .keyOff => "key-off" | .defaultOff => "default-off"

/-- Every cause, in order. -/
def WholeCause.all : Array WholeCause :=
  #[.notKeyed, .publicGetter, .defaultInstances, .bound, .libraryCallback, .selfCheckMiss,
    .outsideRetrieval, .moduleFilePin, .keyOff, .defaultOff]

/-- The cause named `n`, if any. -/
def WholeCause.ofName? (n : String) : Option WholeCause :=
  WholeCause.all.find? (·.name == n)

/-- The cause of a whole read of `ext` in a record whose `treeWhole` rows are `rows`: the row's, else `notKeyed`. -/
def WholeCause.of (rows : Array (Name × WholeCause)) (ext : Name) : WholeCause :=
  (rows.find? (·.1 == ext)).map (·.2) |>.getD .notKeyed

/-- A `treeWhole` row as the `.usage` records it: `[extension, cause]` (`WholeCause.name`). -/
def treeWholeJsonInto (acc : String) (r : Name × WholeCause) : String :=
  ((nameJsonInto (acc.push '[') r.1).push ',' ++ (Json.str r.2.name).compress).push ']'

/-- Reads `treeWholeJsonInto`'s output. -/
def treeWholeOfJson? (j : Json) : Except String (Name × WholeCause) := do
  let #[e, c] ← j.getArr? | throw s!"expected a whole read row, got {j.compress}"
  let some cause := WholeCause.ofName? (← c.getStr?) | throw s!"unknown whole-read cause {c.compress}"
  return (← nameOfJson? e, cause)

/-! ## Index keys (LINUX-4034, Key 2 of LINUX-2693's finer keys)

A reader of an indexed extension records the queries it made instead of a read of the whole index (`TreeQueries`): the
key codes the retrieval itself computed, in preorder (`src/library/usage_digest.cpp`, `lean_usage_tree_root`), each
with the tree it ran on, an extension's trie. Each exported entry carries the codes of its key path and its trie
(`TreeEntry`). `treeSelected` decides with the index's own matching whether a recorded query of the entry's own tree
could have returned it, and the usage writer and Lake both digest the entries it selects (`treeSelectionDigest`): an
entry change outside that set cannot change any answer the reader got. A query that stopped at a node, the root
included, shows no key past it, so it selects every entry of its tree below that node, and none of another tree. -/

set_option genSizeOf false in
set_option genInjectivity false in
/-- The queries a reader made of one trie of an indexed extension, as its `.usage` records them, each array sorted and
without repeats. -/
structure TreeQuerySet where
  ext : Name
  /-- The trie (`TreeEntry.tree`): a simp set's or simproc set's `pre` trie is `0`, its `post` trie `1`; the instance
  table is `0`. -/
  trie : UInt64
  /-- Strict queries (`DiscrTree.getMatch` and every prefix `getMatchWithExtra` tries): the key codes in preorder,
  root first; `treeUnknown` for a position the retrieval never reached, as it stopped before it, `treeTruncated` for
  the rest of a query cut at the recorder's bounds. -/
  strict : Array (Array UInt64) := #[]
  /-- Unification queries (`DiscrTree.getUnify`), coded as `strict`; a query `*` matches any entry subtree. -/
  unify : Array (Array UInt64) := #[]
  /-- Root buckets read whole: `getMatchLiberal` (simp with `index := false`) and `getMatchWithExtra`'s look-ups of
  the roots of shorter applications. -/
  buckets : Array UInt64 := #[]

scoped instance : Inhabited TreeQuerySet := ⟨{ ext := .anonymous, trie := 0 }⟩
scoped instance : BEq TreeQuerySet := ⟨fun a b =>
  a.ext == b.ext && a.trie == b.trie && a.strict == b.strict && a.unify == b.unify && a.buckets == b.buckets⟩

set_option genSizeOf false in
set_option genInjectivity false in
/-- The queries a reader made of the indexed extensions it read by key, as its `.usage` records them. -/
structure TreeQueries where
  /-- Per trie of an extension read by key, sorted by extension (`Name.quickLt`), then trie. -/
  trees : Array TreeQuerySet := #[]
  /-- The hashes of the names a reader asked an index about, closed over the entries that share them. -/
  names : Array UInt64 := #[]
  /-- The hashes of the grind symbols a reader found. -/
  symbols : Array UInt64 := #[]

scoped instance : Inhabited TreeQueries := ⟨{}⟩
scoped instance : BEq TreeQueries := ⟨fun a b => a.trees == b.trees && a.names == b.names && a.symbols == b.symbols⟩

set_option genSizeOf false in
set_option genInjectivity false in
/-- A reader's record of one trie of an indexed extension it read by key (`.usage` field `readTrees`): the digest a whole
read of the extension records (`readStates`' digest of the closure's rows), which Lake compares when the extension's
key is switched off or the whole state is unchanged, the digest of the trie's entries its queries select
(`treeSelectionDigest`), and the visited nodes the toolchain's own entries fix (`treeCoreFixed`), which that digest
leaves out; then what names a change of that digest (LINUX-4034, `treeReadParts`), which Lake reads only once the
digest differs: the digest of the selected entries alone, and each module's part of the selected entries and of the
visited nodes (`treePartsHex`, raw hex words). -/
structure TreeRead where
  ext : Name
  kind : TreeKind
  trie : UInt64
  whole : Digest
  selection : Digest
  fixed : Array UInt64
  selected : Digest
  selParts : String
  visitParts : String

scoped instance : Inhabited TreeRead :=
  ⟨{ ext := .anonymous, kind := .strict, trie := 0, whole := default, selection := default, fixed := #[]
     selected := default, selParts := "", visitParts := "" }⟩
scoped instance : BEq TreeRead := ⟨fun a b => a.ext == b.ext && a.kind == b.kind && a.trie == b.trie &&
  a.whole == b.whole && a.selection == b.selection && a.fixed == b.fixed && a.selected == b.selected &&
  a.selParts == b.selParts && a.visitParts == b.visitParts⟩

set_option genSizeOf false in
set_option genInjectivity false in
/-- A miss of the usage writer's self-check (`treeUncovered`, `.usage` field `uncovered`): a retrieval returned an entry
of `module`, on trie `trie` of `ext`, that the rule of the key `rule` (`TreeKind.key`) does not select for the recorded
queries. The writer records `ext` whole. -/
structure TreeUncovered where
  rule : String
  module : Name
  ext : Name
  trie : UInt64

scoped instance : Inhabited TreeUncovered := ⟨{ rule := "", module := .anonymous, ext := .anonymous, trie := 0 }⟩
scoped instance : BEq TreeUncovered :=
  ⟨fun a b => a.rule == b.rule && a.module == b.module && a.ext == b.ext && a.trie == b.trie⟩

set_option genSizeOf false in
set_option genInjectivity false in
/-- The queries of one trie, indexed by root. -/
structure TrieQueryIndex where
  strictByRoot : Std.HashMap UInt64 (Array (Array UInt64)) := {}
  unifyByRoot : Std.HashMap UInt64 (Array (Array UInt64)) := {}
  /-- Whether a unification query had root `*`, which returns every entry of the trie. -/
  unifyAll : Bool := false
  buckets : Std.HashSet UInt64 := {}
  /-- Whether any query or root-bucket read was made of the trie: each returns the trie's entries whose path is `*`. -/
  any : Bool := false

set_option genSizeOf false in
set_option genInjectivity false in
/-- The queries of one extension read by key, per trie, with the names and symbols. -/
structure TreeQueryIndex where
  tries : Std.HashMap UInt64 TrieQueryIndex := {}
  names : Std.HashSet UInt64 := {}
  symbols : Std.HashSet UInt64 := {}

/-- Queries indexed by their root code. -/
def treeByRoot (qs : Array (Array UInt64)) : Std.HashMap UInt64 (Array (Array UInt64)) :=
  qs.foldl (init := {}) fun m p =>
    if h : 0 < p.size then m.alter p[0] fun o => some ((o.getD #[]).push p) else m

/-- The index of the queries of one trie. -/
def TrieQueryIndex.ofSet (s : TreeQuerySet) : TrieQueryIndex := Id.run do
  let mut unifyByRoot : Std.HashMap UInt64 (Array (Array UInt64)) := {}
  let mut unifyAll := false
  for p in s.unify do
    if h : 0 < p.size then
      if p[0] == treeStar then unifyAll := true
      else unifyByRoot := unifyByRoot.alter p[0] fun o => some ((o.getD #[]).push p)
  return {
    strictByRoot := treeByRoot s.strict, unifyByRoot, unifyAll
    buckets := s.buckets.foldl (·.insert ·) {}
    any := !s.strict.isEmpty || !s.unify.isEmpty || !s.buckets.isEmpty }

/-- The index of the queries `q` made of the tries of extension `ext`, with the names and symbols. -/
def TreeQueries.indexFor (q : TreeQueries) (ext : Name) : TreeQueryIndex :=
  { tries := q.trees.foldl (init := {}) fun m s => if s.ext == ext then m.insert s.trie (TrieQueryIndex.ofSet s) else m
    names := q.names.foldl (·.insert ·) {}
    symbols := q.symbols.foldl (·.insert ·) {} }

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

/-- Whether the test switch of layer `layer` of a keyed read's decision is set, which takes that layer out in the
writer and in Lake's decision alike (LINUX-4034's removal controls, tests/lake/tests/usageCutoffRemovalControls): `0`
the selection rule (`LEAN_USAGE_TREE_RULE_OFF_TEST=1`: `treeSelectedByQueries` selects nothing), `1` the shape digest
(`LEAN_USAGE_TREE_SHAPE_OFF_TEST=1`: `treeSelectionDigest` holds no visited nodes), `2` the writer's own check
(`LEAN_USAGE_TREE_SELF_CHECK_OFF_TEST=1`: `treeSelfCheck` finds no miss). Read once at startup
(`src/library/usage_digest.cpp`). -/
@[extern "lean_usage_tree_layer_off_test"]
opaque treeLayerOffTest (layer : UInt8) : Bool

/-- Whether a recorded query of the reader could have returned entry `e` of an extension of kind `kind`. A tree entry is
tested only against the queries of its own trie (`TreeEntry.tree`), each under its retrieval's matching: a query ran on
one trie of one extension, and saw no other's entries. -/
def treeSelectedByQueries (idx : TreeQueryIndex) (kind : TreeKind) (e : TreeEntry) : Bool :=
  if e.bucket == treeNoBucket || treeLayerOffTest 0 then false else
  match kind with
  | .strict | .unify =>
    match idx.tries[e.tree]? with
    | none => false
    | some t =>
      (e.bucket == treeStar && t.any) || t.unifyAll || t.buckets.contains e.bucket ||
        (t.strictByRoot.getD e.bucket #[]).any (treeMatchStrict e.path ·) ||
        (t.unifyByRoot.getD e.bucket #[]).any (treeMatchUnify e.path ·)
  -- Grind processes every theorem filed under a symbol it found (`activateTheoremsCore`: it checks, copies and
  -- reinserts the ones with symbols left), so a theorem is selected once its first symbol, its bucket, was found.
  | .symbols => idx.symbols.contains e.bucket

/-- Whether entry `e` is in the reader's selection: a recorded query could have returned it, or the reader asked about
one of its names. -/
def treeSelected (idx : TreeQueryIndex) (kind : TreeKind) (e : TreeEntry) : Bool :=
  e.names.any idx.names.contains || treeSelectedByQueries idx kind e

/-- Whether entry `e` belongs to the row of trie `trie` (`readTrees`): grind's theorems all belong to trie `0`, which has
no other. -/
@[inline] def treeEntryIn (kind : TreeKind) (trie : UInt64) (e : TreeEntry) : Bool :=
  match kind with
  | .symbols => trie == 0
  | .strict | .unify => e.tree == trie

/-- The digest of the selected entries of trie `trie` of one module's `entries`, in their order, or `none` if none is
selected: `unvouchedDigest` if one of them is unvouched. -/
def treeModuleSelection (idx : TreeQueryIndex) (kind : TreeKind) (trie : UInt64) (entries : Array TreeEntry) :
    Option Digest :=
  let ds := entries.filterMap fun e =>
    if treeEntryIn kind trie e && treeSelected idx kind e then some e.digest else none
  if ds.isEmpty then none
  else if ds.contains unvouchedDigest then some unvouchedDigest
  else some (({} : Enc).array ds Enc.digest).finish

/-- The lexicographic order of key-code arrays, which sorts `TreeQuerySet.strict` and `unify`. -/
def treeQueryLt (a b : Array UInt64) : Bool := Id.run do
  for i in [0:min a.size b.size] do
    if a[i]! != b[i]! then return a[i]! < b[i]!
  return a.size < b.size

/-- What the usage writer records of trie `trie` of the indexed extension `ext` from the recorder's rows `rows` of that
trie's tree (`Lean.usageTreeQueries`, each `[tree, kind, words...]`): its queries (kinds `0` strict and `1` unification,
each sorted), its root-bucket reads (kind `2`, sorted, each once), and the hashes of the names of the entries its
retrievals returned (kind `3`, sorted, each once), which the writer's self-check reads (`treeUncovered`). -/
def TreeQuerySet.ofRecorded (ext : Name) (trie : UInt64) (rows : Array (Array UInt64)) :
    TreeQuerySet × Array UInt64 := Id.run do
  let mut s : TreeQuerySet := { ext, trie }
  let mut returned : Array UInt64 := #[]
  for q in rows do
    let kind : UInt64 := q[1]?.getD 0xff
    if kind == 0 then s := { s with strict := s.strict.push (q.extract 2) }
    else if kind == 1 then s := { s with unify := s.unify.push (q.extract 2) }
    else if kind == 2 then
      if let some c := q[2]? then s := { s with buckets := s.buckets.push c }
    else if kind == 3 then
      if let some n := q[2]? then returned := returned.push n
  return ({ s with
    strict := s.strict.qsort treeQueryLt, unify := s.unify.qsort treeQueryLt
    buckets := s.buckets.qsort (· < ·) |>.eraseReps }, returned.qsort (· < ·) |>.eraseReps)

/-- One step of the hash `treeVisitedNodes` names a key path's prefix by. -/
@[inline] private def treePrefixMix (h k : UInt64) : UInt64 :=
  let h := (h ^^^ k) * 0x100000001b3
  h ^^^ (h >>> 29)

/-- The recorded queries of its own trie with its root that entry `e` is walked against, with their row kind: `0`
strict, `1` unification. -/
def TreeQueryIndex.queriesFor (idx : TreeQueryIndex) (e : TreeEntry) : Array (UInt8 × Array (Array UInt64)) :=
  match idx.tries[e.tree]? with
  | none => #[]
  | some t => #[(0, t.strictByRoot.getD e.bucket #[]), (1, t.unifyByRoot.getD e.bucket #[])]

/-- The bits of a module's part of a `readTrees` digest that the record keeps (`treeReadParts`): enough to tell which
module's part changed, which the verdict does not rest on. -/
def treePartMask : UInt64 := 0xffffffffffff

/-- A total order of entries by their content (LINUX-4034): bucket, key path, trie, names, then digest. Entries it does
not order are equal in every field, so that no order the visited nodes are built in rests on where an entry sits in the
closure. -/
def treeEntryLt (a b : TreeEntry) : Bool :=
  if a.bucket != b.bucket then a.bucket < b.bucket
  else if a.path != b.path then treeQueryLt a.path b.path
  else if a.tree != b.tree then a.tree < b.tree
  else if a.names != b.names then treeQueryLt a.names b.names
  else if a.digest.hi != b.digest.hi then a.digest.hi < b.digest.hi
  else a.digest.lo < b.digest.lo

/-- `treeVisitedNodes`' rows and, if `parts`, each module's part of them (`treeReadParts`): for each module of
`modules` whose entries add a step to a walk, by its position in `modules`, the low bits (`treePartMask`) of a sum
that does not depend on the order of the steps, over each step its entries add: the query (with its row kind), the
node and the followed child. Neither, under the shape digest's test switch (`treeLayerOffTest 1`). -/
@[inline] private def treeVisitedCore (parts : Bool) (idx : TreeQueryIndex) (ext : Name) (trie : UInt64)
    (modules : Array (Name × ImportReadDigests)) (fixed : Std.HashSet UInt64) :
    Array (UInt8 × Array UInt64 × Array (UInt64 × UInt8 × UInt64)) × Array (Nat × UInt64) := Id.run do
  if treeLayerOffTest 1 then return (#[], #[])
  let some t := idx.tries[trie]? | return (#[], #[])
  -- the closure's entries of the trie under a queried root, grouped by root: a query meets only its root's entries, and
  -- a row does not depend on the order in which they are met; with `parts`, each entry's module (`own`)
  let mut es : Array TreeEntry := #[]
  let mut own : Array Nat := #[]
  for h : m in [0:modules.size] do
    let some x := modules[m].2.extTrees.find? (·.ext == ext) | continue
    for e in x.entries do
      if e.tree != trie || e.bucket == treeNoBucket || e.bucket == treeStar then continue
      if t.strictByRoot.contains e.bucket || t.unifyByRoot.contains e.bucket then
        es := es.push e
        if parts then own := own.push m
  -- the entries in their content order (`treeEntryLt`), by their positions in `es`
  let ord := (Array.range es.size).qsort fun a b => treeEntryLt es[a]! es[b]!
  let mut rows := #[]
  -- per module, by its position in `modules`: the sum of its steps
  let mut sums : Std.HashMap Nat UInt64 := {}
  let mut i := 0
  while h : i < ord.size do
    let b := es[ord[i]]!.bucket
    let mut j := i
    while h : j < ord.size do
      if es[ord[j]]!.bucket != b then break
      j := j + 1
    for (kind, qs) in #[((0 : UInt8), t.strictByRoot.getD b #[]), (1, t.unifyByRoot.getD b #[])] do
      for q in (qs.qsort treeQueryLt).eraseReps do
        let qh : UInt64 := if parts then q.foldl treePrefixMix (treePrefixMix 0x9e3779b97f4a7c15 kind.toUInt64) else 0
        -- per visited node: a followed child key seen, whether another one was seen, and whether an entry ends there,
        -- none of which rests on the order the walk meets the entries in
        let mut nodes : Std.HashMap UInt64 (Option UInt64 × Bool × Bool) := {}
        for k in [i:j] do
          let o := ord[k]!
          let e := es[o]!
          let n := treeVisited (kind == 1) e.path q
          let mut h : UInt64 := treePrefixMix 0xcbf29ce484222325 e.tree
          let mut sum : UInt64 := 0
          let mut stepped := false
          for len in [1:n + 1] do
            h := treePrefixMix h e.path[len - 1]!
            -- the walk stopped here at a child it did not take: the entry adds nothing to this query's walk
            if len == n && n < e.path.size then break
            if fixed.contains h then continue
            let child := e.path[len]?
            nodes := nodes.alter h fun v? =>
              let (c, more, ends) := v?.getD (none, false, false)
              match child with
              | none => some (c, more, true)
              | some ck => some (some (c.getD ck), more || c.any (· != ck), ends)
            if parts then
              sum := sum + treePrefixMix (treePrefixMix qh h) (child.getD treeUnknown)
              stepped := true
          if parts && stepped then
            sums := sums.alter own[o]! fun v => some (v.getD 0 + sum)
        -- A query whose visited nodes are all fixed has no row: the first project entry under a root the toolchain
        -- fills changes nothing.
        unless nodes.isEmpty do
          let ns := nodes.toArray.map fun (h, (c, more, ends)) =>
            match c with
            | none => (h, (0 : UInt8), (0 : UInt64))
            | some k => if more || ends then (h, 2, 0) else (h, 1, k)
          rows := rows.push (kind, q,
            ns.qsort fun a b => a.1 < b.1 || (a.1 == b.1 && (a.2.1 < b.2.1 || (a.2.1 == b.2.1 && a.2.2 < b.2.2))))
    i := j
  return (rows.qsort fun (k₁, q₁, _) (k₂, q₂, _) => k₁ < k₂ || (k₁ == k₂ && treeQueryLt q₁ q₂),
    (sums.toArray.qsort (·.1 < ·.1)).map fun (m, s) => (m, treePrefixMix s 0 &&& treePartMask))

/-- The trie nodes the reader's queries of trie `trie` visit, which decide the work each retrieval does and so the
heartbeats it counts, at the scope of spec v4 (LINUX-4034): only the children the query's matching follows. Per query,
each visited node: a prefix of a closure entry's path under the query's root that the walk reaches (`treeVisited`),
named by a hash of the trie and the prefix, with the children the walk follows there, the query's computed key, the
`*` child, and every child at or past the query's stop point (where the query shows no key): `(0, 0)` for a leaf (no
followed child), `(1, k)` for a node whose only followed child key in the closure is `k` and where no entry ends,
`(2, 0)` for one with more, or with a followed child and an entry that ends there, as `treeCoreFixed` counts them; each
from the closure's entries alone, whatever the order the walk meets them in. An entry under a
child the walk does not take changes no row: a new simp lemma under `Eq`'s node with another constant than the one a
query took leaves the query's rows as they were. A node in `fixed`, whose shape the toolchain's own entries fix
(`treeCoreFixed`), is left out. Sorted by query, then by node. -/
def treeVisitedNodes (idx : TreeQueryIndex) (ext : Name) (trie : UInt64) (modules : Array (Name × ImportReadDigests))
    (fixed : Std.HashSet UInt64) : Array (UInt8 × Array UInt64 × Array (UInt64 × UInt8 × UInt64)) :=
  (treeVisitedCore false idx ext trie modules fixed).1

/-- The nodes the reader's queries of trie `trie` visit whose shape the toolchain's own entries `entries` fix: nodes
with two followed child keys or more, or with a followed child and an entry that ends there, among the toolchain's
entries alone (`treeVisitedNodes`' scope). The toolchain is the same for as long as a module can be kept, and an import
can only add children and entries to such a node, so it stays a `.node` with children, and a retrieval does the same
work there whatever an import adds or removes (a child it then visits is a node of its own, which counts unless fixed
too). Named as `treeVisitedNodes` names them; sorted.

The same nodes as walking every query along every entry of its bucket (`treeVisited`), found by walking each query
once over a trie of the entries' key paths: per query, the work is the nodes it visits, not the entries of its bucket
times their depth (a reader's thousands of simp queries met tens of thousands of toolchain entries). -/
def treeCoreFixed (idx : TreeQueryIndex) (trie : UInt64) (entries : Array TreeEntry) : Array UInt64 := Id.run do
  let some t := idx.tries[trie]? | return #[]
  -- the entries of queried buckets as a trie of their key paths: node `i`'s children `kids[i]` (code, node), whether an
  -- entry ends at it (`ends[i]`), and its name (`hash[i]`, `treeVisitedNodes`' prefix hash); a bucket's roots are its
  -- entries' distinct first codes
  let mut kids : Array (Array (UInt64 × Nat)) := #[]
  let mut ends : Array Bool := #[]
  let mut hash : Array UInt64 := #[]
  let mut rootOf : Std.HashMap (UInt64 × UInt64) Nat := {}
  let mut roots : Std.HashMap UInt64 (Array Nat) := {}
  let h0 := treePrefixMix 0xcbf29ce484222325 trie
  for e in entries do
    if e.tree != trie || e.bucket == treeNoBucket || e.bucket == treeStar then continue
    unless t.strictByRoot.contains e.bucket || t.unifyByRoot.contains e.bucket do continue
    let some p0 := e.path[0]? | continue
    let mut node := kids.size
    if let some r := rootOf[(e.bucket, p0)]? then
      node := r
    else
      kids := kids.push #[]; ends := ends.push false; hash := hash.push (treePrefixMix h0 p0)
      rootOf := rootOf.insert (e.bucket, p0) node
      roots := roots.alter e.bucket fun o => some ((o.getD #[]).push node)
    for i in [1:e.path.size] do
      let k := e.path[i]!
      match kids[node]!.find? (·.1 == k) with
      | some (_, c) => node := c
      | none =>
        let c := kids.size
        kids := (kids.modify node (·.push (k, c))).push #[]
        ends := ends.push false
        hash := hash.push (treePrefixMix hash[node]! k)
        node := c
    ends := ends.set! node true
  -- per visited node: up to two distinct followed child keys seen, and whether an entry ends there
  let mut nodes : Std.HashMap UInt64 (Array UInt64 × Bool) := {}
  -- the nodes whose whole subtree some query visits to the end (a position it does not show), the same for all
  let mut full : Array Bool := Array.replicate kids.size false
  for (b, rs) in roots do
    let qs := ((t.strictByRoot.getD b #[]).map (false, ·)) ++ ((t.unifyByRoot.getD b #[]).map (true, ·))
    for (unify, q) in qs do
      -- `visit n j`: at node `n` with the query at position `j`; `skip n need j`: consuming an entry subterm of which
      -- `need` codes remain, then `visit` at `j` (a query `*` under unification); `whole n`: every path below `n`.
      -- A task is (mode: 0 visit, 1 skip, 2 whole; node; query position; codes still to skip).
      let mut todo : Array (UInt8 × Nat × Nat × Nat) := rs.map (0, ·, 1, 0)
      while h : 0 < todo.size do
        let (mode, n, j, need) := todo[todo.size - 1]
        todo := todo.pop
        if mode == 2 then
          if full[n]! then continue
          full := full.set! n true
        if ends[n]! then
          nodes := nodes.alter hash[n]! fun o => let (cs, _) := o.getD (#[], false); some (cs, true)
        for (c, ch) in kids[n]! do
          -- the next task below `c`, if the walk takes `c`
          let next? : Option (UInt8 × Nat × Nat × Nat) :=
            if mode == 2 then some (2, ch, 0, 0)
            else if mode == 1 then
              if c == treeTruncated then some (2, ch, 0, 0)
              else
                let a := if c == treeUnknown then 0 else treeArity c
                if a == 0xff then some (2, ch, 0, 0)
                else
                  let need' := need - 1 + a.toNat
                  if need' == 0 then some (0, ch, j, 0) else some (1, ch, j, need')
            else if c == treeStar then
              match treeSkip q j with
              | some j' => some (0, ch, j', 0)
              | none => some (2, ch, 0, 0)
            else match q[j]? with
              | none => some (2, ch, 0, 0)
              | some qc =>
                if qc == treeUnknown || qc == treeTruncated then some (2, ch, 0, 0)
                else if unify && qc == treeStar then
                  if c == treeTruncated then some (2, ch, 0, 0)
                  else
                    let a := if c == treeUnknown then 0 else treeArity c
                    if a == 0xff then some (2, ch, 0, 0)
                    else if a == 0 then some (0, ch, j + 1, 0) else some (1, ch, j + 1, a.toNat)
                else if c == qc then some (0, ch, j + 1, 0)
                else none
          if let some task := next? then
            nodes := nodes.alter hash[n]! fun o =>
              let (cs, en) := o.getD (#[], false)
              some (if cs.contains c || cs.size ≥ 2 then cs else cs.push c, en)
            todo := todo.push task
  return (nodes.toArray.filterMap fun (h, (cs, ends)) =>
    if cs.size ≥ 2 || (cs.size ≥ 1 && ends) then some h else none).qsort (· < ·)

set_option genSizeOf false in
set_option genInjectivity false in
/-- A `readTrees` digest and its parts (`treeReadParts`): the digest itself (`treeSelectionDigest`), the digest of the
selected entries alone (`selected`), and per module, by its position in the closure's modules, the low bits
(`treePartMask`) of its part of the selected entries (`selParts`: the digest of its selected entries) and of the visited
nodes (`visitParts`, `treeVisitedCore`), each sorted by position; and the position of the first module whose selected
entries' digest is unvouched (`unvouched?`), which makes the digest unvouched. -/
structure TreeReadParts where
  selection : Digest
  selected : Digest
  selParts : Array (Nat × UInt64) := #[]
  visitParts : Array (Nat × UInt64) := #[]
  unvouched? : Option Nat := none

@[inline] private def treeSelectionCore (parts : Bool) (idx : TreeQueryIndex) (ext : Name) (kind : TreeKind)
    (trie : UInt64) (modules : Array (Name × ImportReadDigests)) (fixed : Array UInt64) : TreeReadParts := Id.run do
  let mut pairs : Array (Name × Digest) := #[]
  let mut selParts : Array (Nat × UInt64) := #[]
  let mut unvouched? : Option Nat := none
  for h : m in [0:modules.size] do
    let (n, d) := modules[m]
    let part? := match d.extTrees.find? (·.ext == ext) with
      | some x => treeModuleSelection idx kind trie x.entries
      | none => d.extMods.find? (·.1 == ext) |>.map fun (_, md) =>
        if md == unvouchedDigest then md else (({} : Enc).u8 0xff |>.digest md).finish
    if let some p := part? then
      pairs := pairs.push (n, p)
      if parts then
        selParts := selParts.push (m, p.lo &&& treePartMask)
        if p == unvouchedDigest && unvouched?.isNone then unvouched? := some m
  let sel := readClosureDigest pairs
  match kind with
  | .symbols => return { selection := sel, selected := sel, selParts, unvouched? }
  | .strict | .unify =>
    if sel == unvouchedDigest then return { selection := sel, selected := sel, selParts, unvouched? }
    let words (e : Enc) (ws : Array UInt64) : Enc := e.array ws Enc.u64
    let (rows, visitParts) := treeVisitedCore parts idx ext trie modules (fixed.foldl (·.insert ·) {})
    let selection := (({} : Enc).digest sel |>.array rows fun e (k, q, ns) =>
      words (e.u8 k) q |>.array ns fun e (h, c, k) => e.u64 h |>.u8 c |>.u64 k).finish
    return { selection, selected := sel, selParts, visitParts, unvouched? }

/-- What a reader records of trie `trie` of the indexed extension `ext`, of kind `kind`, which it read by key
(`readTrees`), and Lake computes again: over the closure's modules in import order (`modules`, each with its usage
digests), each module with a selected entry of that trie and the digest of its selected entries
(`readClosureDigest`), followed, for tree kinds, by the nodes its queries of the trie visit outside `fixed`
(`treeVisitedNodes`). A module with entries of `ext` (`extMods`) but no keys for them (`extTrees`: an extension
registered twice, or a writer that did not key it) is selected whole, with its `extMods` digest. -/
def treeSelectionDigest (idx : TreeQueryIndex) (ext : Name) (kind : TreeKind) (trie : UInt64)
    (modules : Array (Name × ImportReadDigests)) (fixed : Array UInt64) : Digest :=
  (treeSelectionCore false idx ext kind trie modules fixed).selection

/-- `treeSelectionDigest` with its parts (`TreeReadParts`), which name what changed when it differs (LINUX-4034): the
writer records them, and Lake computes them again only once the digest differs. -/
def treeReadParts (idx : TreeQueryIndex) (ext : Name) (kind : TreeKind) (trie : UInt64)
    (modules : Array (Name × ImportReadDigests)) (fixed : Array UInt64) : TreeReadParts :=
  treeSelectionCore true idx ext kind trie modules fixed

/-- The first position at which two lists of parts (`TreeReadParts.selParts`, each sorted by position) differ: a
position with a part in one list only, or with two different parts. -/
def treePartsFirstChange (was now : Array (Nat × UInt64)) : Option Nat := Id.run do
  let mut i := 0
  let mut j := 0
  while i < was.size || j < now.size do
    match was[i]?, now[j]? with
    | some (p, a), some (q, b) =>
      if p < q then return some p
      if q < p then return some q
      if a != b then return some p
      i := i + 1
      j := j + 1
    | some (p, _), none => return some p
    | none, some (q, _) => return some q
    | none, none => return none
  return none

/-- Where a recorded query stopped: the position of its first code the retrieval did not compute (`treeUnknown`) or
that the recorder cut (`treeTruncated`), else its length. -/
def treeQueryStop (q : Array UInt64) : Nat :=
  (q.findIdx? fun c => c == treeUnknown || c == treeTruncated).getD q.size

/-- The first query of `s` that selects an entry of `entries` under `treeSelectedByQueries`' matching, by its number in
`s` (its strict queries, then its unification queries, then its root-bucket reads), with its stop point
(`treeQueryStop`; `1` for a root-bucket read, which stops past the root); `none` if none does, as for an entry selected
by its names alone, or for grind's theorems, which its symbols select. -/
def treeQuerySelecting (s : TreeQuerySet) (kind : TreeKind) (entries : Array TreeEntry) :
    Option (Nat × Nat) := Id.run do
  if treeLayerOffTest 0 || (match kind with | .symbols => true | _ => false) then return none
  let es := entries.filter fun e => e.tree == s.trie && e.bucket != treeNoBucket
  if es.isEmpty then return none
  -- an entry with root `*` is returned by every query of its trie
  let star := es.any (·.bucket == treeStar)
  for h : i in [0:s.strict.size] do
    let q := s.strict[i]
    if star || es.any (fun e => q[0]? == some e.bucket && treeMatchStrict e.path q) then
      return some (i, treeQueryStop q)
  for h : j in [0:s.unify.size] do
    let q := s.unify[j]
    if star || q[0]? == some treeStar || es.any (fun e => q[0]? == some e.bucket && treeMatchUnify e.path q) then
      return some (s.strict.size + j, treeQueryStop q)
  for h : k in [0:s.buckets.size] do
    let b := s.buckets[k]
    if star || es.any (·.bucket == b) then
      return some (s.strict.size + s.unify.size + k, 1)
  return none

/-- The first strict or unification query of `s`, numbered as `treeQuerySelecting` numbers them, whose walk
(`treeVisitedCore`) adds a step over an entry of `entries` outside `fixed`, with its stop point; `none` if none does. -/
def treeQueryVisiting (s : TreeQuerySet) (entries : Array TreeEntry) (fixed : Array UInt64) :
    Option (Nat × Nat) := Id.run do
  if treeLayerOffTest 1 then return none
  let fixed : Std.HashSet UInt64 := fixed.foldl (·.insert ·) {}
  let es := entries.filter fun e => e.tree == s.trie && e.bucket != treeNoBucket && e.bucket != treeStar
  let visits (unify : Bool) (q : Array UInt64) : Bool := es.any fun e => Id.run do
    unless q[0]? == some e.bucket do return false
    let n := treeVisited unify e.path q
    let mut h : UInt64 := treePrefixMix 0xcbf29ce484222325 e.tree
    for len in [1:n + 1] do
      h := treePrefixMix h e.path[len - 1]!
      if len == n && n < e.path.size then return false
      unless fixed.contains h do return true
    return false
  for h : i in [0:s.strict.size] do
    if visits false s.strict[i] then return some (i, treeQueryStop s.strict[i])
  for h : j in [0:s.unify.size] do
    if visits true s.unify[j] then return some (s.strict.size + j, treeQueryStop s.unify[j])
  return none

/-- The usage writer's self-check of the rule `rule` (the writer passes `treeSelectedByQueries`) against what retrieval
returned: the modules of `modules`, the closure's, that hold an entry of trie `trie` of `ext` named by a hash in
`returned` (`Lean.noteTreeReturned`), for each such name of which the recorded queries select no closure entry of the
trie. A returned entry the rule does not select means the record missed a query: the writer then records the extension
whole and lists the miss (`uncovered`). Sorted, each module once. -/
def treeUncovered (rule : TreeQueryIndex → TreeKind → TreeEntry → Bool) (idx : TreeQueryIndex) (ext : Name)
    (kind : TreeKind) (trie : UInt64) (modules : Array (Name × ImportReadDigests)) (returned : Array UInt64) :
    Array Name := Id.run do
  if returned.isEmpty then return #[]
  let want : Std.HashSet UInt64 := returned.foldl (·.insert ·) {}
  -- per returned name: the modules whose entries of the trie have it, and whether one such entry is selected
  let mut seen : Std.HashMap UInt64 (Array Name × Bool) := {}
  for (m, d) in modules do
    let some x := d.extTrees.find? (·.ext == ext) | continue
    for e in x.entries do
      unless treeEntryIn kind trie e do continue
      for n in e.names do
        if want.contains n then
          let sel := rule idx kind e
          seen := seen.alter n fun o =>
            let (ms, s) := o.getD (#[], false)
            some (if ms.contains m then ms else ms.push m, s || sel)
  let ms := seen.fold (init := #[]) fun acc _ (ms, sel) => if sel then acc else acc ++ ms
  return ms.qsort Name.quickLt |>.eraseReps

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

/-- Whether `s` is hex words as `hexWordsJsonInto` writes them (16 lowercase hex digits each), without decoding them. -/
def isHexWords (s : String) : Bool :=
  s.utf8ByteSize % 16 == 0 && s.all fun c => ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f')

/-- Parts (`TreeReadParts.selParts`, sorted by position) as the record keeps them (`TreeRead.selParts`), as hex words:
per part a word whose high 16 bits are the number of positions since the previous part's (the part's own position for
the first) and whose low 48 bits are the part; a gap of `0xffff` positions or more is written first as words of
`0xffff` alone, each a skip of `0xffff` positions. -/
def treePartsHex (ps : Array (Nat × UInt64)) : String := Id.run do
  let mut out := ""
  let mut next := 0
  for (m, d) in ps do
    let gap := m - next
    for _ in [0:gap / 0xffff] do
      out := hex16 out ((0xffff : UInt64) <<< 48)
    out := hex16 out (((gap % 0xffff).toUInt64 <<< 48) ||| (d &&& treePartMask))
    next := m + 1
  return out

/-- Reads `treePartsHex`'s output, or `none`. -/
def treePartsOfHex (s : String) : Option (Array (Nat × UInt64)) := do
  let ws ← hexWords? s
  let mut out := #[]
  let mut next := 0
  for w in ws do
    let g := (w >>> 48).toNat
    if g == 0xffff then
      next := next + 0xffff
    else
      out := out.push (next + g, w &&& treePartMask)
      next := next + g + 1
  return out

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
words), the names and symbols as hex words, and per trie `[extension, trie, strict, unify, buckets]`, each query and
bucket as the indices of its codes in `keys`. -/
def treeQueriesJsonInto (acc : String) (q : TreeQueries) : String :=
  let codes : Std.HashSet UInt64 := q.trees.foldl (init := {}) fun s t =>
    let s := t.buckets.foldl (·.insert ·) s
    (t.strict ++ t.unify).foldl (fun s p => p.foldl (·.insert ·) s) s
  let keys := codes.toArray.qsort (· < ·)
  let index : Std.HashMap UInt64 Nat := keys.zipIdx.foldl (fun m (k, i) => m.insert k i) {}
  let code (acc : String) (c : UInt64) : String := acc ++ toString (index.getD c 0)
  let path (acc : String) (p : Array UInt64) : String := arrayJsonInto acc p code
  let acc := hexWordsJsonInto (acc ++ "{\"keys\":") keys
  let acc := hexWordsJsonInto (acc ++ ",\"names\":") q.names
  let acc := hexWordsJsonInto (acc ++ ",\"symbols\":") q.symbols
  (arrayJsonInto (acc ++ ",\"trees\":") q.trees fun acc t =>
    let acc := (nameJsonInto (acc.push '[') t.ext).push ','
    let acc := (acc ++ toString t.trie).push ','
    let acc := (arrayJsonInto acc t.strict path).push ','
    let acc := (arrayJsonInto acc t.unify path).push ','
    (arrayJsonInto acc t.buckets code).push ']').push '}'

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
    names := ← words "names"
    symbols := ← words "symbols"
    trees := ← (← j.getObjValAs? (Array Json) "trees").mapM fun t => do
      let #[e, k, s, u, b] ← t.getArr? | throw s!"expected a trie's queries, got {t.compress}"
      return { ext := ← nameOfJson? e, trie := (← k.getNat?).toUInt64, strict := ← (← s.getArr?).mapM path
               unify := ← (← u.getArr?).mapM path, buckets := ← (← b.getArr?).mapM code } }

/-- A `readTrees` row as the `.usage` records it: `[extension, kind, trie, whole, selection, fixed, selected, selParts,
visitParts]`. -/
def treeReadJsonInto (acc : String) (r : TreeRead) : String :=
  let acc := (nameJsonInto (acc.push '[') r.ext).push ','
  let acc := (acc ++ toString r.kind.toNat).push ','
  let acc := (acc ++ toString r.trie).push ','
  let acc := (digestJsonInto acc r.whole).push ','
  let acc := (digestJsonInto acc r.selection).push ','
  let acc := (hexWordsJsonInto acc r.fixed).push ','
  let acc := (digestJsonInto acc r.selected).push ','
  let acc := ((acc.push '"' ++ r.selParts).push '"').push ','
  ((acc.push '"' ++ r.visitParts).push '"').push ']'

/-- Reads `treeReadJsonInto`'s output. -/
def TreeRead.ofJson? (j : Json) : Except String TreeRead := do
  let #[e, k, t, w, s, f, sd, sp, vp] ← j.getArr? | throw s!"expected an index read, got {j.compress}"
  let some kind := TreeKind.ofNat? (← k.getNat?) | throw s!"unknown index kind {k.compress}"
  let some fixed := hexWords? (← f.getStr?) | throw s!"expected hex words, got {f.compress}"
  let parts (v : Json) : Except String String := do
    let s ← v.getStr?
    unless isHexWords s do throw s!"expected hex words, got {v.compress}"
    return s
  return { ext := ← nameOfJson? e, kind, trie := (← t.getNat?).toUInt64, whole := ← fromJson? w
           selection := ← fromJson? s, fixed, selected := ← fromJson? sd, selParts := ← parts sp
           visitParts := ← parts vp }

/-- An `uncovered` row as the `.usage` records it: `[rule, module, extension, trie]`. -/
def treeUncoveredJsonInto (acc : String) (u : TreeUncovered) : String :=
  let acc := (acc.push '[' ++ (Json.str u.rule).compress).push ','
  let acc := (nameJsonInto acc u.module).push ','
  let acc := (nameJsonInto acc u.ext).push ','
  (acc ++ toString u.trie).push ']'

/-- Reads `treeUncoveredJsonInto`'s output. -/
def TreeUncovered.ofJson? (j : Json) : Except String TreeUncovered := do
  let #[r, m, e, t] ← j.getArr? | throw s!"expected an uncovered read, got {j.compress}"
  return { rule := ← r.getStr?, module := ← nameOfJson? m, ext := ← nameOfJson? e, trie := (← t.getNat?).toUInt64 }

/-- The number of self-check misses per rule, sorted by rule (the terminal decision record's `uncovered`). -/
def uncoveredCounts (us : Array TreeUncovered) : Array (String × Nat) :=
  (us.map (·.rule)).qsort (· < ·) |>.foldl (init := #[]) fun acc r =>
    match acc.back? with
    | some (r', n) => if r' == r then acc.pop.push (r, n + 1) else acc.push (r, 1)
    | none => acc.push (r, 1)

end Lean.ModuleUsage
