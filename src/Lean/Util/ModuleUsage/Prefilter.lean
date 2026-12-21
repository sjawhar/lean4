/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.ModuleUsage.Basic
import Std.Data.HashMap
public section

/-!
The compact record of a module's `.usage` that the usage index's pre-filter reads: Lean writes it with the module's
part of its usage key (`writeUsekeyPart`), and Lake keeps and reads it (`doc/dev/usekey-part.md`).
-/

namespace Lean.ModuleUsage

/--
What the usage index's pre-filter reads of a cached compile's `.usage`: `noskip`, the names of the `digested` modules,
`used`, the names of `extra` and `specLookups`, each as the `.usage` has it, in its order. The usage index keeps it for
each compile it records in a compact file (`PrefilterUsage.encode`), so that a lookup decodes it instead of parsing
the whole `.usage`.
-/
structure PrefilterUsage where
  noskip : Bool
  digested : Array Name
  used : Array (Name × Array (Name × Digest))
  extra : Array Name
  specLookups : Array (Digest × Digest)

namespace PrefilterUsage

/-- The first bytes of a compact usage record (`encode`): `LKUP` and its format version, 2. `decode?` also reads
format 1, which has no header (`Header`). -/
def magic : ByteArray := "LKUP\x02".toUTF8

/-- The hash of the names of a record's `digested` modules, in its order (`Header`). -/
def digestedHash (ns : Array Name) : UInt64 := ns.foldl (init := 7) fun h n => mixHash h (hash n)

/-- The hash of a used module's name and of its constants' names, in the record's order (`Header`). -/
def usedKey (m : Name) (cs : Array (Name × Digest)) : UInt64 × UInt64 :=
  (hash m, cs.foldl (init := 11) fun h (c, _) => mixHash h (hash c))

/-- `digestsHash` of a used module's constants, one constant further: its digest, or `none` if the module does not
have the constant. -/
@[inline] def mixDigest (h : UInt64) : Option Digest → UInt64
  | some d => mixHash (mixHash h d.hi) d.lo
  | none => mixHash h 0x9e3779b97f4a7c15

/-- Where `digestsHash` starts. -/
def digestsSeed : UInt64 := 13

/-- The hash of the digests a record holds for a used module's constants, in its order (`Header`). -/
def digestsHash (cs : Array (Name × Digest)) : UInt64 :=
  cs.foldl (init := digestsSeed) fun h (_, d) => mixDigest h (some d)

/--
The header of a compact record of format 2 (`encode`): `noskip`, the hash of the `digested` names (`digestedHash`), and
per used module the hash of its name and constant names (`usedKey`) and of the constants' digests (`digestsHash`). A
lookup compares it with what its pre-filter found current for earlier candidates before it reads anything else of the
candidate. Equal values hash equal, so a header that differs from them shows a record the pre-filter would reject.
-/
structure Header where
  noskip : Bool
  digested : UInt64
  used : Array (UInt64 × UInt64 × UInt64)

@[inline] private def putU64 (b : ByteArray) (v : UInt64) : ByteArray :=
  b.push v.toUInt8 |>.push (v >>> 8).toUInt8 |>.push (v >>> 16).toUInt8 |>.push (v >>> 24).toUInt8
    |>.push (v >>> 32).toUInt8 |>.push (v >>> 40).toUInt8 |>.push (v >>> 48).toUInt8 |>.push (v >>> 56).toUInt8

@[inline] private def putNat (b : ByteArray) (n : Nat) : ByteArray := putU64 b n.toUInt64

@[inline] private def putDigest (b : ByteArray) (d : Digest) : ByteArray := putU64 (putU64 b d.hi) d.lo

/-- The names of a record, each once, a name's prefix before it: `ids` maps a name to its index from 1 (0 is the
anonymous name), and `table` holds, per name in index order, its prefix's index, then `0` and a string component's
length and UTF-8 bytes, or `1` and a number component. -/
private structure NameTable where
  table : ByteArray := .empty
  count : Nat := 0
  ids : Std.HashMap Name Nat := {}

/-- `n`'s index in `s`, adding it and its prefixes, or `none` if a number component does not fit 64 bits. -/
private partial def NameTable.intern (s : NameTable) : Name → Option (Nat × NameTable)
  | .anonymous => some (0, s)
  | n@(.str p c) => do
    if let some i := s.ids[n]? then return (i, s)
    let (pi, s) ← s.intern p
    let bytes := c.toUTF8
    let i := s.count + 1
    return (i, { table := (putNat (putNat s.table pi |>.push 0) bytes.size).append bytes, count := i,
                 ids := s.ids.insert n i })
  | n@(.num p k) => do
    if let some i := s.ids[n]? then return (i, s)
    guard (k < 2 ^ 64)
    let (pi, s) ← s.intern p
    let i := s.count + 1
    return (i, { table := putNat (putNat s.table pi |>.push 1) k, count := i, ids := s.ids.insert n i })

/--
The compact record of `u`, a `.usage` whose bytes have the digest `usage` (`Digest.ofBytes`), which `decode?` reads
back: `magic`, `usage`, `noskip`, the header's other fields (`Header`: the `digested` hash, then a count and per used
module its three hashes), the name table, then `digested`, `used`, `extra` and `specLookups`, each a count and its
elements, names by their index. Every number is 64 bits, least significant byte first. `none` if a name has a number
component that does not fit 64 bits.
-/
def encode (u : PrefilterUsage) (usage : Digest) : Option ByteArray := do
  let mut s : NameTable := {}
  for n in u.digested do s := (← s.intern n).2
  for (m, cs) in u.used do
    s := (← s.intern m).2
    for (c, _) in cs do s := (← s.intern c).2
  for n in u.extra do s := (← s.intern n).2
  let id (n : Name) : Nat := s.ids.getD n 0
  let mut b := putDigest magic usage |>.push (if u.noskip then 1 else 0)
  b := putNat (putU64 b (digestedHash u.digested)) u.used.size
  for (m, cs) in u.used do
    let (moduleHash, namesHash) := usedKey m cs
    b := putU64 (putU64 (putU64 b moduleHash) namesHash) (digestsHash cs)
  b := putNat b s.count |>.append s.table
  b := putNat b u.digested.size
  for n in u.digested do b := putNat b (id n)
  b := putNat b u.used.size
  for (m, cs) in u.used do
    b := putNat (putNat b (id m)) cs.size
    for (c, d) in cs do b := putDigest (putNat b (id c)) d
  b := putNat b u.extra.size
  for n in u.extra do b := putNat b (id n)
  b := putNat b u.specLookups.size
  for (k, d) in u.specLookups do b := putDigest (putDigest b k) d
  return b

private abbrev Dec := ReaderT ByteArray (StateT Nat (Except Unit))

@[inline] private def byte : Dec UInt8 := do
  let bs ← read
  let i ← get
  if h : i < bs.size then set (i + 1); return bs[i] else throw ()

private def u64 : Dec UInt64 := do
  let bs ← read
  let i ← get
  unless i + 8 ≤ bs.size do throw ()
  set (i + 8)
  let b (k : Nat) : UInt64 := (bs.get! (i + k)).toUInt64
  return b 0 ||| b 1 <<< 8 ||| b 2 <<< 16 ||| b 3 <<< 24 ||| b 4 <<< 32 ||| b 5 <<< 40 ||| b 6 <<< 48 |||
    b 7 <<< 56

@[inline] private def nat : Dec Nat := (·.toNat) <$> u64

@[inline] private def digest : Dec Digest := return ⟨← u64, ← u64⟩

/-- A count of elements each at least `width` bytes long, which the rest of the record can hold. -/
private def count (width : Nat) : Dec Nat := do
  let n ← nat
  unless n * width ≤ (← read).size - (← get) do throw ()
  return n

/-- A record's first fields: whether it has a header (format 2, `magic`; format 1 has none), the digest of the
`.usage` it was made from, and `noskip`. -/
private def start : Dec (Bool × Digest × Bool) := do
  for i in [0:magic.size - 1] do
    unless (← byte) == magic.get! i do throw ()
  let version ← byte
  let v2 := version == magic.get! (magic.size - 1)
  unless v2 || version == 1 do throw ()
  let usage ← digest
  let noskip ← match ← byte with
    | 0 => pure false
    | 1 => pure true
    | _ => throw ()
  return (v2, usage, noskip)

/-- The header's fields after `noskip` (`Header`). -/
private def header (noskip : Bool) : Dec Header := do
  let digested ← u64
  let mut used : Array (UInt64 × UInt64 × UInt64) := #[]
  for _ in [0:← count 24] do used := used.push (← u64, ← u64, ← u64)
  return { noskip, digested, used }

/-- Whether `bytes` start with `magic`, as a record of the current format does. -/
def isCurrent (bytes : ByteArray) : Bool :=
  decide (magic.size ≤ bytes.size) && (List.range magic.size).all fun i => bytes.get! i == magic.get! i

private def decoder : Dec (Digest × PrefilterUsage) := do
  let (v2, usage, noskip) ← start
  if v2 then
    discard u64
    let n ← count 24
    set ((← get) + 24 * n)
  let mut names : Array Name := #[.anonymous]
  for _ in [0:← count 10] do
    let p ← nat
    let some parent := names[p]? | throw ()
    match ← byte with
    | 0 =>
      let len ← count 1
      let i ← get
      let some c := String.fromUTF8? ((← read).extract i (i + len)) | throw ()
      set (i + len)
      names := names.push (.str parent c)
    | 1 => names := names.push (.num parent (← nat))
    | _ => throw ()
  let name : Dec Name := do
    let some n := names[← nat]? | throw ()
    return n
  let mut digested := #[]
  for _ in [0:← count 8] do digested := digested.push (← name)
  let mut used := #[]
  for _ in [0:← count 16] do
    let m ← name
    let mut cs := #[]
    for _ in [0:← count 24] do cs := cs.push ((← name), (← digest))
    used := used.push (m, cs)
  let mut extra := #[]
  for _ in [0:← count 8] do extra := extra.push (← name)
  let mut specLookups := #[]
  for _ in [0:← count 32] do specLookups := specLookups.push ((← digest), (← digest))
  unless (← get) == (← read).size do throw ()
  return (usage, { noskip, digested, used, extra, specLookups })

/-- The record `encode` wrote into `bytes`, with the digest of the `.usage` it was made from, or `none` if `bytes` are
not one. -/
def decode? (bytes : ByteArray) : Option (Digest × PrefilterUsage) :=
  match (decoder.run bytes).run' 0 with
  | .ok r => some r
  | .error _ => none

/-- The header (`Header`) of the record of format 2 at `file`, read without the rest of the file; `none` for a record
of format 1, or a file that cannot be read or does not start with a whole header. -/
def readHeader? (file : System.FilePath) : BaseIO (Option Header) := do
  let read : IO (Option Header) := do
    let h ← IO.FS.Handle.mk file .read
    let fixed ← h.read (magic.size + 16 + 1 + 16).toUSize
    let lead : Dec Nat := do
      let (v2, _, _) ← start
      unless v2 do throw ()
      discard u64
      nat
    let .ok n := (lead.run fixed).run' 0 | return none
    unless fixed.size + 24 * n ≤ (← file.metadata).byteSize.toNat do return none
    let whole : Dec Header := do
      let (_, _, noskip) ← start
      header noskip
    let .ok hdr := (whole.run (fixed ++ (← h.read (24 * n).toUSize))).run' 0 | return none
    return some hdr
  match ← read.toBaseIO with
  | .ok header? => return header?
  | .error _ => return none

end PrefilterUsage

end Lean.ModuleUsage
