/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Job.Monad
public import Lake.Build.Infos
public import Lean.Util.ModuleUsage.Basic
public import Std.Data.HashSet
import Lean.Util.ModuleUsage
import Lake.Config.Monad
import Lake.Build.UsagePack

/-!
# Usage cutoff

The checks by which Lake skips compiling a module whose trace is stale but whose used declarations kept their
meaning (`Module.usageVerdict`), and the `.usekey` Lake writes
after a compile (`Module.writeUsekey`), which binds the `.usage` Lean wrote (`Lean.ModuleUsage.writeUsage`) to the
module's `.olean` and inputs.
-/

open System Lean

namespace Lake

/-- The parts of a module's `.usage` sidecar (written by Lean next to its `.olean`) that Lake checks. -/
structure UsageSidecar extends ModuleUsage.OwnReadDigests where
  noskip : Bool
  moduleDigest : ModuleUsage.Digest
  /-- A digest of the module's import closure (`Lean.ModuleUsage.closureDigest`), which only the `.usage` records: no
  `.olean` carries it, so an `.olean` does not record other modules' tables. -/
  closure : ModuleUsage.Digest
  /-- The imported modules whose `.olean` carried digests when Lean compiled the module, each with the digest of the
  names it provided to the resolver then (`Lean.ModuleUsage.digestedModules`), sorted by `Name.quickLt`. -/
  digested : Array (Name × ModuleUsage.Digest)
  /-- Each direct import's `closure` as the compile computed it from the `.olean` files it imported
  (`Lean.ModuleUsage.importClosures`). -/
  importedClosures : NameMap ModuleUsage.Digest
  /-- Each `extra` module's `moduleDigest` as the compile imported it. -/
  importedDigests : NameMap ModuleUsage.Digest
  own : NameMap ModuleUsage.Digest
  used : Array (Name × Array (Name × ModuleUsage.Digest))
  extra : Array Name
  /-- The digest of the bytes of the module's `.resolved` sidecar (`Lean.ModuleUsage.encodeResolved`), which records
  every name whose defining module the compile looked up, used or referred to, grouped by the module the resolver
  mapped it to, each with the kinds under which that module provided it (`readResolvedSidecar`). -/
  resolvedDigest : ModuleUsage.Digest
  /-- Whether the compile read the resolver's whole map (`Lean.allResolved`). -/
  resolvedAll : Bool
  /-- The readers past the seal that the compile named (`Lean.ModuleUsage.sealedReadsOf`): a module with any is never
  kept, nor is any importer of it (`Module.usageVerdictCore`). -/
  sealedReads : Array Name
  /-- Whether `sealedReads` is complete: false if the compile reused commands of an `--incr-load` snapshot or recorded
  no imported reads, so that the raw sets may miss a read. An importer of such a module is compiled. -/
  sealedReadsComplete : Bool
  /-- The digest of the names the module provides to the resolver and of `indirect`
  (`Lean.ModuleUsage.providesDigestOf`). -/
  providesDigest : ModuleUsage.Digest
  /-- The module's kernel constants and compiled names, each sorted (`Lean.ModuleUsage.ownProvides`). -/
  provides : Array Name × Array Name
  /-- The imported declarations the module gives a non-local attribute, sorted (`Lean.ModuleUsage.ownIndirect`). -/
  indirect : Array Name
  /-- The specialization-cache keys the module created, each with the specialization of its last entry for the
  key (`Lean.ModuleUsage.specKeysOf`). -/
  specKeys : Array (ModuleUsage.Digest × Name)
  /-- For each key the module looked up in the specialization cache, the digest of its providers in the closure
  (`Lean.ModuleUsage.specProviders`). -/
  specLookups : Array (ModuleUsage.Digest × ModuleUsage.Digest)
  found : Array (Name × Name × ModuleUsage.Digest)
  foundAll : Option ModuleUsage.Digest
  readDecls : Array (Name × Name × Name × ModuleUsage.Digest)
  readModules : Array (Name × Name × ModuleUsage.Digest)
  readScopes : Array (Name × Name × ModuleUsage.Digest)
  readStates : Array (Name × ModuleUsage.Digest)
  readInstances : Array (Name × ModuleUsage.Digest)
  readHeaders : Array (Name × ModuleUsage.Digest)

/--
A name in a usage sidecar, as `Lean.ModuleUsage.nameToJson` writes it: the JSON array of its
components, root first, each a string or a number. Unlike `toJson Name`, this round-trips
macro-scoped names.
-/
structure SidecarName where
  name : Name

instance : FromJson SidecarName where
  fromJson? j := do
    let n ← (← j.getArr?).foldlM (init := Name.anonymous) fun p c => do
      match c with
      | .str s => return Name.mkStr p s
      | .num _ => return Name.mkNum p (← fromJson? c)
      | _ => throw s!"expected a name component, got {c.compress}"
    return ⟨n⟩

/-- The names of one sidecar parse (`intern`), keyed by themselves. -/
abbrev NameIntern := StateM (Std.HashMap Name Name)

/-- The name of this parse that equals `n`: made from `n`'s components on top of the parse's name for `n`'s prefix the
first time, so equal names and the prefixes they share are one object each. -/
partial def intern : Name → NameIntern Name
  | .anonymous => return .anonymous
  | n@(.str p s) => do
    if let some m := (← get)[n]? then return m
    let m := Name.mkStr (← intern p) s
    modify (·.insert m m)
    return m
  | n@(.num p k) => do
    if let some m := (← get)[n]? then return m
    let m := Name.mkNum (← intern p) k
    modify (·.insert m m)
    return m

/-- Reads a JSON array of `[name, digest, digest]` triples into a map. -/
def nameDigestPairs (j : Json) : Except String (NameMap (ModuleUsage.Digest × ModuleUsage.Digest)) := do
  (← j.getArr?).foldlM (init := {}) fun m e => do
    let #[n, a, b] ← e.getArr? | throw s!"expected a triple, got {e.compress}"
    return m.insert (← fromJson? (α := SidecarName) n).name (← fromJson? a, ← fromJson? b)

/-- Reads a JSON array of names. -/
def namesOfJson (j : Json) : Except String (Array Name) :=
  return (← fromJson? (α := Array SidecarName) j).map (·.name)

/-- Reads a module's `provides`: a JSON pair of name arrays. -/
def providesOfJson (j : Json) : Except String (Array Name × Array Name) := do
  let #[k, e] ← j.getArr? | throw s!"expected a pair of name arrays, got {j.compress}"
  return (← namesOfJson k, ← namesOfJson e)

/-- Flat rows keep all key names before the final digest in v15/v17. -/
def twoNameDigestRows (j : Json) : Except String (Array (Name × Name × ModuleUsage.Digest)) := do
  (← j.getArr?).mapM fun row => do
    let #[a, b, d] ← row.getArr? | throw s!"expected two names and a digest, got {row.compress}"
    return ((← fromJson? (α := SidecarName) a).name,
      (← fromJson? (α := SidecarName) b).name, ← fromJson? d)

def threeNameDigestRows (j : Json) : Except String (Array (Name × Name × Name × ModuleUsage.Digest)) := do
  (← j.getArr?).mapM fun row => do
    let #[a, b, c, d] ← row.getArr? | throw s!"expected three names and a digest, got {row.compress}"
    return ((← fromJson? (α := SidecarName) a).name, (← fromJson? (α := SidecarName) b).name,
      (← fromJson? (α := SidecarName) c).name, ← fromJson? d)

def nameDigestRows (j : Json) : Except String (Array (Name × ModuleUsage.Digest)) :=
  return (← fromJson? (α := Array (SidecarName × ModuleUsage.Digest)) j).map fun (n, d) => (n.name, d)

def readDigestsOfJson (j : Json) : Except String ModuleUsage.OwnReadDigests := do
  let extDecls ← twoNameDigestRows (← j.getObjVal? "extDecls")
  let extInsts ← nameDigestRows (← j.getObjVal? "extInsts")
  let extMods ← nameDigestRows (← j.getObjVal? "extMods")
  let extScopes ← twoNameDigestRows (← j.getObjVal? "extScopes")
  let ownTheorems ← nameDigestRows (← j.getObjVal? "ownTheorems")
  let headerDigest ← j.getObjValAs? ModuleUsage.Digest "headerDigest"
  return { extDecls, extInsts, extMods, extScopes, ownTheorems, headerDigest }

def internReadDigests (d : ModuleUsage.OwnReadDigests) : NameIntern ModuleUsage.OwnReadDigests := do
  return {
    headerDigest := d.headerDigest
    extDecls := ← d.extDecls.mapM fun (e, n, d) => return (← intern e, ← intern n, d)
    extInsts := ← d.extInsts.mapM fun (n, d) => return (← intern n, d)
    extMods := ← d.extMods.mapM fun (e, d) => return (← intern e, d)
    extScopes := ← d.extScopes.mapM fun (e, n, d) => return (← intern e, ← intern n, d)
    ownTheorems := ← d.ownTheorems.mapM fun (n, d) => return (← intern n, d)
  }

def twoNameDigestJson (rows : Array (Name × Name × ModuleUsage.Digest)) : Json :=
  .arr <| rows.map fun (a, b, d) => .arr #[ModuleUsage.nameToJson a, ModuleUsage.nameToJson b, toJson d]

def nameDigestJson (rows : Array (Name × ModuleUsage.Digest)) : Json :=
  .arr <| rows.map fun (n, d) => .arr #[ModuleUsage.nameToJson n, toJson d]

instance : FromJson UsageSidecar where
  fromJson? j := do
    let own ← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "own"
    let used ← j.getObjValAs? (Array (SidecarName × Array (SidecarName × ModuleUsage.Digest))) "used"
    let extra ← j.getObjValAs? (Array (SidecarName × Bool)) "extra"
    let specKeys ← j.getObjValAs? (Array (ModuleUsage.Digest × SidecarName)) "specKeys"
    return {
      toOwnReadDigests := ← readDigestsOfJson j
      found := ← twoNameDigestRows (← j.getObjVal? "found")
      foundAll := ← j.getObjValAs? (Option ModuleUsage.Digest) "foundAll"
      readDecls := ← threeNameDigestRows (← j.getObjVal? "readDecls")
      readHeaders := ← nameDigestRows (← j.getObjVal? "readHeaders")
      readModules := ← twoNameDigestRows (← j.getObjVal? "readModules")
      readScopes := ← twoNameDigestRows (← j.getObjVal? "readScopes")
      readStates := ← nameDigestRows (← j.getObjVal? "readStates")
      readInstances := ← nameDigestRows (← j.getObjVal? "readInstances")
      noskip := ← j.getObjValAs? Bool "noskip"
      moduleDigest := ← j.getObjValAs? ModuleUsage.Digest "moduleDigest"
      closure := ← j.getObjValAs? ModuleUsage.Digest "closure"
      digested := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "digested").map fun (n, d) => (n.name, d)
      importedClosures := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "importedClosures").foldl
        (init := {}) fun m (n, d) => m.insert n.name d
      importedDigests := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "importedDigests").foldl
        (init := {}) fun m (n, d) => m.insert n.name d
      own := own.foldl (init := {}) fun m (n, d) => m.insert n.name d
      used := used.map fun (m, cs) => (m.name, cs.map fun (c, d) => (c.name, d))
      extra := extra.map (·.1.name)
      resolvedDigest := ← j.getObjValAs? ModuleUsage.Digest "resolvedDigest"
      resolvedAll := ← j.getObjValAs? Bool "resolvedAll"
      sealedReads := ← namesOfJson (← j.getObjVal? "sealedReads")
      sealedReadsComplete := ← j.getObjValAs? Bool "sealedReadsComplete"
      providesDigest := ← j.getObjValAs? ModuleUsage.Digest "providesDigest"
      provides := ← providesOfJson (← j.getObjVal? "provides")
      indirect := ← namesOfJson (← j.getObjVal? "indirect")
      specKeys := specKeys.map fun (d, n) => (d, n.name)
      specLookups := ← j.getObjValAs? (Array (ModuleUsage.Digest × ModuleUsage.Digest)) "specLookups"
    }

/-!
A reader of the bytes `Lean.ModuleUsage.writeUsage` writes: the JSON text of the fields in its order (keys sorted), with
no whitespace, each name a JSON array of its components (`nameJsonInto`), each number as `toString` writes it, and each
string without an escape. It reads them without the JSON tree of `Json.parse`; `UsageSidecar.parse?` reads every other
text with `Json.parse`.
-/
namespace UsageLayout

/-- The byte of `b` at `i`, or `0` past its end: no byte the layout reads as such is `0`. -/
@[inline] def byteAt (b : ByteArray) (i : Nat) : UInt8 := if h : i < b.size then b[i] else 0

/-- The position after the bytes of `lit` at `i` in `b`, if `b` holds them there. -/
def lit? (b : ByteArray) (i : Nat) (lit : ByteArray) : Option Nat :=
  go 0
where
  go (k : Nat) : Option Nat :=
    if h : k < lit.size then
      if byteAt b (i + k) == lit[k] then go (k + 1) else none
    else some (i + lit.size)
  termination_by lit.size - k

/-- The position of the `"` that ends the string whose contents start at `j`, if none of its bytes is a `\` or a
control character: `Json.parse` reads an escape and refuses a control character, so this reader leaves both to it. -/
def strEnd (b : ByteArray) (j : Nat) : Option Nat :=
  if h : j < b.size then
    let c := b[j]
    if c == 34 then some j else if c == 92 || c < 32 then none else strEnd b (j + 1)
  else none
termination_by b.size - j

/-- A string at `i` (`"`, its UTF-8 bytes, `"`) and the position after it. -/
@[inline] def str? (b : ByteArray) (i : Nat) : Option (String × Nat) := do
  guard (byteAt b i == 34)
  let e ← strEnd b (i + 1)
  return (← String.fromUTF8? (b.extract (i + 1) e), e + 1)

@[inline] def isDigit (c : UInt8) : Bool := 48 ≤ c && c ≤ 57

/-- The decimal digits from `j` on, read into `acc`, and the position after them. -/
def digits (b : ByteArray) (j acc : Nat) : Nat × Nat :=
  if h : j < b.size then
    if isDigit b[j] then digits b (j + 1) (10 * acc + (b[j] - 48).toNat) else (acc, j)
  else (acc, j)
termination_by b.size - j

/-- A natural number at `i` as `toString` writes one (no sign, no leading zero) and the position after it. -/
@[inline] def nat? (b : ByteArray) (i : Nat) : Option (Nat × Nat) :=
  let c := byteAt b i
  if c == 48 then if isDigit (byteAt b (i + 1)) then none else some (0, i + 1)
  else if isDigit c then some (digits b i 0) else none

/-- 16 lowercase hex digits from `i` on, most significant first (`Digest.ofHex?`). -/
def hex16 (b : ByteArray) (i : Nat) : Option UInt64 := go 0 0
where
  go (k : Nat) (v : UInt64) : Option UInt64 :=
    if k < 16 then
      let c := byteAt b (i + k)
      if 48 ≤ c && c ≤ 57 then go (k + 1) (v <<< 4 ||| (c - 48).toUInt64)
      else if 97 ≤ c && c ≤ 102 then go (k + 1) (v <<< 4 ||| (c - 87).toUInt64)
      else none
    else some v
  termination_by 16 - k

/-- A digest at `i` (`"`, 32 lowercase hex digits, `"`: `toJson`, `Digest.ofHex?`) and the position after it. -/
@[inline] def digest? (b : ByteArray) (i : Nat) : Option (ModuleUsage.Digest × Nat) := do
  guard (byteAt b i == 34 && byteAt b (i + 33) == 34)
  return (⟨← hex16 b (i + 1), ← hex16 b (i + 17)⟩, i + 34)

/-- `true` or `false` at `i` and the position after it. -/
@[inline] def bool? (b : ByteArray) (i : Nat) : Option (Bool × Nat) :=
  match lit? b i "true".toUTF8 with
  | some j => some (true, j)
  | none => (false, ·) <$> lit? b i "false".toUTF8

/-- The components of a name from `j` on, each a string or a number, added to `n`, up to the `]` that ends them, and
the position after it. -/
partial def comps (b : ByteArray) (j : Nat) (n : Name) : Option (Name × Nat) := do
  let (n, k) ← if byteAt b j == 34 then (fun (s, k) => (Name.mkStr n s, k)) <$> str? b j
    else (fun (v, k) => (Name.mkNum n v, k)) <$> nat? b j
  match byteAt b k with
  | 44 => comps b (k + 1) n
  | 93 => some (n, k + 1)
  | _ => none

/-- A name at `i` as `nameJsonInto` writes it (`[`, its components root first, `]`) and the position after it. -/
def name? (b : ByteArray) (i : Nat) : Option (Name × Nat) :=
  if byteAt b i != 91 then none
  else if byteAt b (i + 1) == 93 then some (.anonymous, i + 2)
  else comps b (i + 1) .anonymous

/-- The elements of an array from `j` on, each read by `elem`, added to `acc`, up to the `]` that ends them, and the
position after it. -/
@[specialize] partial def elems (elem : ByteArray → Nat → Option (α × Nat)) (b : ByteArray) (j : Nat)
    (acc : Array α) : Option (Array α × Nat) := do
  let (a, k) ← elem b j
  match byteAt b k with
  | 44 => elems elem b (k + 1) (acc.push a)
  | 93 => some (acc.push a, k + 1)
  | _ => none

/-- An array at `i` whose elements `elem` reads, and the position after it. -/
@[inline] def arr? (elem : ByteArray → Nat → Option (α × Nat)) (b : ByteArray) (i : Nat) :
    Option (Array α × Nat) :=
  if byteAt b i != 91 then none
  else if byteAt b (i + 1) == 93 then some (#[], i + 2)
  else elems elem b (i + 1) #[]

/-- A pair at `i` (`[`, its first element, `,`, its second, `]`) and the position after it. -/
@[inline] def pair? (fa : ByteArray → Nat → Option (α × Nat)) (fb : ByteArray → Nat → Option (β × Nat))
    (b : ByteArray) (i : Nat) : Option ((α × β) × Nat) := do
  guard (byteAt b i == 91)
  let (x, j) ← fa b (i + 1)
  guard (byteAt b j == 44)
  let (y, k) ← fb b (j + 1)
  guard (byteAt b k == 93)
  return ((x, y), k + 1)

/-- A name with a digest, as `writeUsage` writes the elements of most of its lists. -/
def nameDigest? : ByteArray → Nat → Option ((Name × ModuleUsage.Digest) × Nat) := pair? name? digest?

/-- A map of the pairs at `i`, each inserted in its order (`FromJson UsageSidecar`), and the position after them. -/
@[inline] def nameMap? (b : ByteArray) (i : Nat) : Option (NameMap ModuleUsage.Digest × Nat) := do
  let (ps, j) ← arr? nameDigest? b i
  return (ps.foldl (init := {}) fun m (n, d) => m.insert n d, j)

def twoNameDigest? (b : ByteArray) (i : Nat) :
    Option ((Name × Name × ModuleUsage.Digest) × Nat) := do
  guard (byteAt b i == 91)
  let (a, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (c, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (d, i) ← digest? b (i + 1)
  guard (byteAt b i == 93)
  return ((a, c, d), i + 1)

def threeNameDigest? (b : ByteArray) (i : Nat) :
    Option ((Name × Name × Name × ModuleUsage.Digest) × Nat) := do
  guard (byteAt b i == 91)
  let (a, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (c, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (e, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (d, i) ← digest? b (i + 1)
  guard (byteAt b i == 93)
  return ((a, c, e, d), i + 1)

def nullableDigest? (b : ByteArray) (i : Nat) : Option (Option ModuleUsage.Digest × Nat) :=
  match lit? b i "null".toUTF8 with
  | some i => some (none, i)
  | none => (fun (d, i) => (some d, i)) <$> digest? b i

/--
The sidecar of `b` if `b` is in the layout `writeUsage` writes (the module docstring above), `some none` if it is but
has another format version than `ModuleUsage.usageVersion`, and `none` if it is not. Where it returns `some`, `b` is
valid UTF-8 and JSON, and `parseUsageSidecar.parse` returns the same value: it reads the same fields, each under the
rule of its `FromJson` instance, and each string as `Json.parse` does one without an escape.
-/
def decode? (b : ByteArray) : Option (Option UsageSidecar) := do
  let i ← lit? b 0 "{\"closure\":".toUTF8
  let (closure, i) ← digest? b i
  let i ← lit? b i ",\"digested\":".toUTF8
  let (digested, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"extDecls\":".toUTF8
  let (extDecls, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"extInsts\":".toUTF8
  let (extInsts, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"extMods\":".toUTF8
  let (extMods, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"extScopes\":".toUTF8
  let (extScopes, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"extra\":".toUTF8
  let (extra, i) ← arr? (pair? name? bool?) b i
  let i ← lit? b i ",\"found\":".toUTF8
  let (found, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"foundAll\":".toUTF8
  let (foundAll, i) ← nullableDigest? b i
  let i ← lit? b i ",\"headerDigest\":".toUTF8
  let (headerDigest, i) ← digest? b i
  let i ← lit? b i ",\"importedClosures\":".toUTF8
  let (importedClosures, i) ← nameMap? b i
  let i ← lit? b i ",\"importedDigests\":".toUTF8
  let (importedDigests, i) ← nameMap? b i
  let i ← lit? b i ",\"indirect\":".toUTF8
  let (indirect, i) ← arr? name? b i
  let i ← lit? b i ",\"moduleDigest\":".toUTF8
  let (moduleDigest, i) ← digest? b i
  let i ← lit? b i ",\"noskip\":".toUTF8
  let (noskip, i) ← bool? b i
  let i ← lit? b i ",\"own\":".toUTF8
  let (own, i) ← nameMap? b i
  let i ← lit? b i ",\"ownTheorems\":".toUTF8
  let (ownTheorems, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"provides\":".toUTF8
  let (provides, i) ← pair? (arr? name?) (arr? name?) b i
  let i ← lit? b i ",\"providesDigest\":".toUTF8
  let (providesDigest, i) ← digest? b i
  let i ← lit? b i ",\"readDecls\":".toUTF8
  let (readDecls, i) ← arr? threeNameDigest? b i
  let i ← lit? b i ",\"readHeaders\":".toUTF8
  let (readHeaders, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"readInstances\":".toUTF8
  let (readInstances, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"readModules\":".toUTF8
  let (readModules, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"readScopes\":".toUTF8
  let (readScopes, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"readStates\":".toUTF8
  let (readStates, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"resolvedAll\":".toUTF8
  let (resolvedAll, i) ← bool? b i
  let i ← lit? b i ",\"resolvedDigest\":".toUTF8
  let (resolvedDigest, i) ← digest? b i
  let i ← lit? b i ",\"sealedReads\":".toUTF8
  let (sealedReads, i) ← arr? name? b i
  let i ← lit? b i ",\"sealedReadsComplete\":".toUTF8
  let (sealedReadsComplete, i) ← bool? b i
  let i ← lit? b i ",\"specKeys\":".toUTF8
  let (specKeys, i) ← arr? (pair? digest? name?) b i
  let i ← lit? b i ",\"specLookups\":".toUTF8
  let (specLookups, i) ← arr? (pair? digest? digest?) b i
  let i ← lit? b i ",\"used\":".toUTF8
  let (used, i) ← arr? (pair? name? (arr? nameDigest?)) b i
  let i ← lit? b i ",\"version\":".toUTF8
  let (version, i) ← nat? b i
  guard (byteAt b i == 125 && i + 1 == b.size)
  if version != ModuleUsage.usageVersion then return none
  return some {
    extDecls, extInsts, extMods, extScopes, ownTheorems, headerDigest, found, foundAll
    readDecls, readHeaders, readInstances, readModules, readScopes, readStates
    noskip, moduleDigest, closure, digested, importedClosures, importedDigests, own, used
    extra := extra.map (·.1)
    resolvedDigest, resolvedAll, sealedReads, sealedReadsComplete, providesDigest, provides, indirect, specKeys, specLookups
  }

/-! The readers below accept exactly what the readers above accept, without making the values: `decodeForKey?` reads
past the lists only a module's own checks read. A string is checked by one check of all of `b`
(`ByteArray.validateUTF8`): every byte outside a string is ASCII, so `b` is valid UTF-8 exactly when the contents of
each of its strings are. -/

/-- The position after the components of a name from `j` on, up to the `]` that ends them (`comps`). -/
partial def skipComps (b : ByteArray) (j : Nat) : Option Nat := do
  let k ← if byteAt b j == 34 then (· + 1) <$> strEnd b (j + 1) else (·.2) <$> nat? b j
  match byteAt b k with
  | 44 => skipComps b (k + 1)
  | 93 => some (k + 1)
  | _ => none

/-- The position after a name at `i` (`name?`). -/
def skipName (b : ByteArray) (i : Nat) : Option Nat :=
  if byteAt b i != 91 then none
  else if byteAt b (i + 1) == 93 then some (i + 2)
  else skipComps b (i + 1)

/-- The position after a digest at `i` (`digest?`). -/
@[inline] def skipDigest (b : ByteArray) (i : Nat) : Option Nat := (·.2) <$> digest? b i

/-- The position after the elements of an array from `j` on, each skipped by `elem`, up to the `]` that ends them
(`elems`). -/
@[specialize] partial def skipElems (elem : ByteArray → Nat → Option Nat) (b : ByteArray) (j : Nat) : Option Nat := do
  let k ← elem b j
  match byteAt b k with
  | 44 => skipElems elem b (k + 1)
  | 93 => some (k + 1)
  | _ => none

/-- The position after an array at `i` whose elements `elem` skips (`arr?`). -/
@[inline] def skipArr (elem : ByteArray → Nat → Option Nat) (b : ByteArray) (i : Nat) : Option Nat :=
  if byteAt b i != 91 then none
  else if byteAt b (i + 1) == 93 then some (i + 2)
  else skipElems elem b (i + 1)

/-- The position after a row at `i` of `names` names and a digest (`nameDigest?`, `twoNameDigest?`,
`threeNameDigest?`: `[`, the names, the digest, `,` between them, `]`). -/
def skipRow (names : Nat) (b : ByteArray) (i : Nat) : Option Nat := do
  guard (byteAt b i == 91)
  let mut j := i + 1
  for _ in [0:names] do
    j ← skipName b j
    guard (byteAt b j == 44)
    j := j + 1
  j ← skipDigest b j
  guard (byteAt b j == 93)
  return j + 1

/--
`decode? b` without the lists only the module's own checks read (`found`, `foundAll` and the `read…` lists), which it
leaves empty: what `Module.writeUsekey` reads of a `.usage` (its importer fields, its closures and digests) and what the
usage index's pre-filter reads (`UsageSidecar.toPrefilter`). It returns `some` exactly where `decode?` does, with the
same value in every other field.
-/
def decodeForKey? (b : ByteArray) : Option (Option UsageSidecar) := do
  guard (ByteArray.validateUTF8 b)
  let i ← lit? b 0 "{\"closure\":".toUTF8
  let (closure, i) ← digest? b i
  let i ← lit? b i ",\"digested\":".toUTF8
  let (digested, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"extDecls\":".toUTF8
  let (extDecls, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"extInsts\":".toUTF8
  let (extInsts, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"extMods\":".toUTF8
  let (extMods, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"extScopes\":".toUTF8
  let (extScopes, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"extra\":".toUTF8
  let (extra, i) ← arr? (pair? name? bool?) b i
  let i ← lit? b i ",\"found\":".toUTF8
  let i ← skipArr (skipRow 2) b i
  let i ← lit? b i ",\"foundAll\":".toUTF8
  let (_, i) ← nullableDigest? b i
  let i ← lit? b i ",\"headerDigest\":".toUTF8
  let (headerDigest, i) ← digest? b i
  let i ← lit? b i ",\"importedClosures\":".toUTF8
  let (importedClosures, i) ← nameMap? b i
  let i ← lit? b i ",\"importedDigests\":".toUTF8
  let (importedDigests, i) ← nameMap? b i
  let i ← lit? b i ",\"indirect\":".toUTF8
  let (indirect, i) ← arr? name? b i
  let i ← lit? b i ",\"moduleDigest\":".toUTF8
  let (moduleDigest, i) ← digest? b i
  let i ← lit? b i ",\"noskip\":".toUTF8
  let (noskip, i) ← bool? b i
  let i ← lit? b i ",\"own\":".toUTF8
  let (own, i) ← nameMap? b i
  let i ← lit? b i ",\"ownTheorems\":".toUTF8
  let (ownTheorems, i) ← arr? nameDigest? b i
  let i ← lit? b i ",\"provides\":".toUTF8
  let (provides, i) ← pair? (arr? name?) (arr? name?) b i
  let i ← lit? b i ",\"providesDigest\":".toUTF8
  let (providesDigest, i) ← digest? b i
  let i ← lit? b i ",\"readDecls\":".toUTF8
  let i ← skipArr (skipRow 3) b i
  let i ← lit? b i ",\"readHeaders\":".toUTF8
  let i ← skipArr (skipRow 1) b i
  let i ← lit? b i ",\"readInstances\":".toUTF8
  let i ← skipArr (skipRow 1) b i
  let i ← lit? b i ",\"readModules\":".toUTF8
  let i ← skipArr (skipRow 2) b i
  let i ← lit? b i ",\"readScopes\":".toUTF8
  let i ← skipArr (skipRow 2) b i
  let i ← lit? b i ",\"readStates\":".toUTF8
  let i ← skipArr (skipRow 1) b i
  let i ← lit? b i ",\"resolvedAll\":".toUTF8
  let (resolvedAll, i) ← bool? b i
  let i ← lit? b i ",\"resolvedDigest\":".toUTF8
  let (resolvedDigest, i) ← digest? b i
  let i ← lit? b i ",\"sealedReads\":".toUTF8
  let (sealedReads, i) ← arr? name? b i
  let i ← lit? b i ",\"sealedReadsComplete\":".toUTF8
  let (sealedReadsComplete, i) ← bool? b i
  let i ← lit? b i ",\"specKeys\":".toUTF8
  let (specKeys, i) ← arr? (pair? digest? name?) b i
  let i ← lit? b i ",\"specLookups\":".toUTF8
  let (specLookups, i) ← arr? (pair? digest? digest?) b i
  let i ← lit? b i ",\"used\":".toUTF8
  let (used, i) ← arr? (pair? name? (arr? nameDigest?)) b i
  let i ← lit? b i ",\"version\":".toUTF8
  let (version, i) ← nat? b i
  guard (byteAt b i == 125 && i + 1 == b.size)
  if version != ModuleUsage.usageVersion then return none
  return some {
    extDecls, extInsts, extMods, extScopes, ownTheorems, headerDigest
    found := #[], foundAll := none, readDecls := #[], readHeaders := #[], readInstances := #[], readModules := #[]
    readScopes := #[], readStates := #[]
    noskip, moduleDigest, closure, digested, importedClosures, importedDigests, own, used
    extra := extra.map (·.1)
    resolvedDigest, resolvedAll, sealedReads, sealedReadsComplete, providesDigest, provides, indirect, specKeys, specLookups
  }

/-- The size in bytes of each member of the object `b` (its key and value), in their order, for the step times'
counts of what a module's `.usage` holds (`noteStepCounts`); a string with an escape makes them approximate. -/
def memberSizes (b : ByteArray) : List Nat := Id.run do
  let mut sizes := #[]
  let mut depth := 0
  let mut inStr := false
  let mut start := 1
  for i in [0:b.size] do
    let c := byteAt b i
    if inStr then
      if c == 34 then inStr := false
    else if c == 34 then inStr := true
    else if c == 91 || c == 123 then depth := depth + 1
    else if c == 93 || c == 125 then
      depth := depth - 1
      if depth == 0 then sizes := sizes.push (i - start)
    else if c == 44 && depth == 1 then
      sizes := sizes.push (i - start)
      start := i + 1
  return sizes.toList

end UsageLayout

/-- The parts of a module's `.usage` that its importers' checks read (`importUsage?`), which its `.usekey` carries
(`UsekeySidecar.importer`): a `UsageSidecar` without the lists only the module's own checks read. -/
public structure UsageImport extends ModuleUsage.OwnReadDigests where
  moduleDigest : ModuleUsage.Digest
  closure : ModuleUsage.Digest
  /-- Each direct import's `closure` as the module's compile computed it (`UsageSidecar.importedClosures`):
  `closureEdgesCurrent` compares them with the imports' current ones. -/
  importedClosures : Array (Name × ModuleUsage.Digest)
  own : NameMap ModuleUsage.Digest
  providesDigest : ModuleUsage.Digest
  provides : Array Name × Array Name
  indirect : Array Name
  /-- `Lean.ModuleUsage.providedIds provides`, computed when a dependent's `UsageSidecar.resolvedUnchanged` first
  asks about the module, at most once per parse: every importer shares the parse the build's sidecar cache keeps. -/
  providedIds : Thunk (Array (ModuleUsage.Digest × UInt8))
  /-- `Lean.ModuleUsage.resolvedId` of each name of `indirect`, computed once per parse as `providedIds` is. -/
  indirectIds : Thunk (Array ModuleUsage.Digest)
  /-- The low 32 bits of the `Name.hash` of each kernel constant of `provides`, in its order, computed once per parse as
  `providedIds` is: scalars, so that `UsageSidecar.kernelDisjoint` scans them without following a pointer each. -/
  kernelLows : Thunk (Array UInt32)
  specKeys : Array (ModuleUsage.Digest × Name)
  /-- The readers past the seal that the module's compile named (`UsageSidecar.sealedReads`): an importer of a module
  with any compiles (`Module.usageVerdictCore`). -/
  sealedReads : Array Name
  /-- Whether `sealedReads` lists every read (`UsageSidecar.sealedReadsComplete`). -/
  sealedReadsComplete : Bool
  deriving TypeName

/-- Reads the fields an importer checks, from a `.usekey`'s `importer` or from a module-system file's `.usage`, which
holds them under the same names and in the same form. Its names share their prefixes (`intern`): the build keeps the
parse (`BuildContext.sidecarCache`), and the names of a module have long prefixes in common. -/
instance : FromJson UsageImport where
  fromJson? j := do
    let own ← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "own"
    let specKeys ← j.getObjValAs? (Array (ModuleUsage.Digest × SidecarName)) "specKeys"
    let (kernel, exported) ← providesOfJson (← j.getObjVal? "provides")
    let extensions ← readDigestsOfJson j
    let indirect ← namesOfJson (← j.getObjVal? "indirect")
    let moduleDigest ← j.getObjValAs? ModuleUsage.Digest "moduleDigest"
    let closure ← j.getObjValAs? ModuleUsage.Digest "closure"
    let importedClosures ← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "importedClosures"
    let providesDigest ← j.getObjValAs? ModuleUsage.Digest "providesDigest"
    let sealedReads ← namesOfJson (← j.getObjVal? "sealedReads")
    let sealedReadsComplete ← j.getObjValAs? Bool "sealedReadsComplete"
    let interned : NameIntern _ := do
      let extensions ← internReadDigests extensions
      let kernel ← kernel.mapM intern
      let exported ← exported.mapM intern
      let own ← own.foldlM (init := ({} : NameMap ModuleUsage.Digest)) fun m (n, d) =>
        return m.insert (← intern n.name) d
      let indirect ← indirect.mapM intern
      let specKeys ← specKeys.mapM fun (d, n) => return (d, ← intern n.name)
      let importedClosures ← importedClosures.mapM fun (n, d) => return (← intern n.name, d)
      return ((kernel, exported), own, indirect, specKeys, importedClosures, extensions)
    let (provides, own, indirect, specKeys, importedClosures, extensions) := interned.run' {}
    return {
      toOwnReadDigests := extensions
      moduleDigest, closure, importedClosures, own, providesDigest, provides, indirect, specKeys, sealedReads
      sealedReadsComplete
      providedIds := .mk fun _ => ModuleUsage.providedIds provides
      indirectIds := .mk fun _ => indirect.map ModuleUsage.resolvedId
      kernelLows := .mk fun _ => provides.1.map (·.hash.toUInt32)
    }

/-- The `importer` object of the module's `.usekey` (`UsekeySidecar.importer`): `u`'s fields that `UsageImport`
reads, in the form the `.usage` holds them. -/
def UsageSidecar.importerJson (u : UsageSidecar) : Json :=
  let names (ns : Array Name) := Json.arr (ns.map ModuleUsage.nameToJson)
  Json.mkObj [
    ("closure", toJson u.closure),
    ("extDecls", twoNameDigestJson u.extDecls),
    ("extInsts", nameDigestJson u.extInsts),
    ("extMods", nameDigestJson u.extMods),
    ("extScopes", twoNameDigestJson u.extScopes),
    ("headerDigest", toJson u.headerDigest),
    ("importedClosures", Json.arr <| u.importedClosures.foldl (init := #[]) fun (a : Array Json) n d =>
      a.push (Json.arr #[ModuleUsage.nameToJson n, toJson d])),
    ("indirect", names u.indirect),
    ("moduleDigest", toJson u.moduleDigest),
    ("own", Json.arr <| u.own.foldl (init := #[]) fun (a : Array Json) n d =>
      a.push (Json.arr #[ModuleUsage.nameToJson n, toJson d])),
    ("ownTheorems", nameDigestJson u.ownTheorems),
    ("provides", Json.arr #[names u.provides.1, names u.provides.2]),
    ("providesDigest", toJson u.providesDigest),
    ("sealedReads", names u.sealedReads),
    ("sealedReadsComplete", toJson u.sealedReadsComplete),
    ("specKeys", Json.arr (u.specKeys.map fun (d, n) => Json.arr #[toJson d, ModuleUsage.nameToJson n]))]

/-- The format version of Lake's `.usekey` sidecar; Lake reads a key of any other version as absent. 24 has the fields
of 17, over `.usage` version 21, which adds `sealedReads` and `sealedReadsComplete`, and its importer view
(`UsageSidecar.importerJson`) carries those two fields. No other toolchain writes 24. -/
def usekeyVersion : Nat := 24

/-- A module's `.usekey` sidecar: what Lake saw of the module's build when Lean wrote its `.usage`, and the parts of
that `.usage` its importers read. -/
structure UsekeySidecar where
  localHash : Hash
  /-- The digest of the bytes of the module's `.usage` (`ModuleUsage.Digest.ofBytes`) the key was written from: the
  module's own check takes the key first and accepts only that `.usage`. -/
  usage : ModuleUsage.Digest
  /-- The `contentHash` of the module's own `.olean` when the key was written. -/
  olean : ModuleUsage.Digest
  /-- `modsysHash` of the module's import closure. -/
  modsys : ModuleUsage.Digest
  /-- `closureHash` of the module's direct imports. -/
  closure : ModuleUsage.Digest
  /-- For each workspace `extra` module of the `.usage`: the `contentHash` of its `.olean` and its
  `moduleDigest`. -/
  extra : NameMap (ModuleUsage.Digest × ModuleUsage.Digest)
  /-- What importers read of the `.usage` the key was written from (`UsageSidecar.importerJson`), so that an importer
  reads the key alone: `olean` binds these fields to the module's `.olean` as `usage` binds the `.usage`. -/
  importer : UsageImport
  /-- The input hash of the compile that wrote the key (`input`), if it records one (`Module.writeUsekey`). -/
  input? : Option Hash := none
  deriving TypeName

instance : FromJson UsekeySidecar where
  fromJson? j := do
    return {
      localHash := ← j.getObjValAs? Hash "local"
      usage := ← j.getObjValAs? ModuleUsage.Digest "usage"
      olean := ← j.getObjValAs? ModuleUsage.Digest "olean"
      modsys := ← j.getObjValAs? ModuleUsage.Digest "modsys"
      closure := ← j.getObjValAs? ModuleUsage.Digest "closure"
      extra := ← nameDigestPairs (← j.getObjVal? "extra")
      importer := ← j.getObjValAs? UsageImport "importer"
      input? := (j.getObjValAs? Hash "input").toOption
    }

/-- The closure of direct import `m` that the key's compile imported (`UsageImport.importedClosures`, sorted by
`Name.quickLt` as Lean writes it). -/
def UsekeySidecar.importedClosure? (key : UsekeySidecar) (m : Name) : Option ModuleUsage.Digest :=
  (key.importer.importedClosures.binSearch (m, ⟨0, 0⟩) (Name.quickLt ·.1 ·.1)).map (·.2)

/--
The bytes of the usage-cutoff record that the sidecar path `path` names (`Lake.UsagePack.readSidecar`: from the
module's pack, or from the file of the layout before packs) with their digest and the stamp of the file they were
read from, if it stands for them (a `.usekey` in a pack: `UsagePack.readPrefixStamped`'s stamp of the pack's path;
otherwise `Lean.ModuleUsage.readFileStamped`'s of the file read), or `none` if it does not exist or its bytes do not
have the digest `expected?` (the `.usage` a `.usekey` was written from). A pack that cannot be read as one
(`UsagePack.Read.invalid`, which a pack larger than `UsagePack.maxWhole` is too) gives `none`, with a warning, so that
the module builds normally. Fails if a file exists but cannot be read for another reason.
-/
def readSidecarBytes? (path : FilePath) (expected? : Option ModuleUsage.Digest) :
    JobM (Option (ByteArray × ModuleUsage.Digest × Option ModuleUsage.FileStamp)) := do
  match (← UsagePack.readSidecar path |>.toBaseIO) with
  | .ok (.found bytes digest stamp?) =>
    return if expected?.any (· != digest) then none else some (bytes, digest, stamp?)
  | .ok .absent =>
    return none
  | .ok (.invalid pack reason) =>
    logWarning s!"{pack}: not a usage-cutoff pack this Lake can read ({reason}); reading its records as absent"
    return none
  | .error e =>
    error s!"{path}: read failed: {e}"

/-- An entry of `BuildContext.sidecarCache`. -/
abbrev SidecarEntry := Option ModuleUsage.FileStamp × ModuleUsage.Digest × Dynamic

/-- The build's parse of the sidecar at `path`, with the digest of the contents it was parsed from and the current
stamp of the file it is read from (`UsagePack.sidecarStamp`), if that stamp is the one recorded with it
(`BuildContext.sidecarCache`). -/
def stampedSidecar? (path : FilePath) :
    JobM (Option (ModuleUsage.Digest × Dynamic × ModuleUsage.FileStamp)) := do
  let some stamp ← UsagePack.sidecarStamp path | return none
  let shard := (← getBuildContext).sidecarCache.get (hash path)
  let some (some recorded, digest, value) ← shard.atomically (return (← get).find? path) | return none
  return if recorded == stamp then some (digest, value, stamp) else none

/-- Parses the bytes of the usage-cutoff sidecar at `path`: `none` if it has another format version than `version`
(`Lean.ModuleUsage.usageVersion` for a `.usage`, `usekeyVersion` for a `.usekey`; another toolchain wrote it), or,
with a warning, if it is not valid, so that the module builds normally. -/
def parseUsageSidecar (α : Type) [FromJson α] (version : Nat) (path : FilePath) (bytes : ByteArray) :
    JobM (Option α) := do
  match parse with
  | .ok value => return value
  | .error e =>
    logWarning s!"{path}: {e}"
    return none
where
  parse : Except String (Option α) := do
    let some contents := String.fromUTF8? bytes | throw "not UTF-8"
    let j ← Json.parse contents
    let v ← j.getObjValAs? Nat "version"
    if v != version then return none
    some <$> fromJson? (α := α) j

/-- What `parseUsageSidecar.parse` reads from the bytes of a `.usage`, read without the JSON tree where the bytes are
in the layout `Lean.ModuleUsage.writeUsage` writes (`UsageLayout.decode?`). -/
def UsageSidecar.parse? (bytes : ByteArray) : Except String (Option UsageSidecar) :=
  match UsageLayout.decode? bytes with
  | some r => .ok r
  | none => parseUsageSidecar.parse UsageSidecar ModuleUsage.usageVersion bytes

/--
Reads a usage-cutoff sidecar, as `readUsageSidecar` does, with the stamp of the file its value stands for: the file's
current stamp when the build's parse is reused, else the stamp of the read if it stands for the bytes
(`Lean.ModuleUsage.readFileStamped`). No stamp if the file does not exist or the read's stamp does not stand.
-/
def readUsageSidecarStamped (α : Type) [FromJson α] [TypeName α] (version : Nat) (path : FilePath)
    (expected? : Option ModuleUsage.Digest := none) : JobM (Option α × Option ModuleUsage.FileStamp) := do
  if let some (digest, cached, stamp) ← stampedSidecar? path then
    if expected?.any (· != digest) then return (none, none)
    let some value := cached.get? α | error s!"{path}: cached sidecar has the wrong type"
    return (some value, some stamp)
  let some (bytes, digest, stamp?) ← readSidecarBytes? path expected? | return (none, none)
  (← getBuildContext).sidecarCache.get (hash path) |>.atomically do
    let entries ← getThe (PHashMap FilePath SidecarEntry)
    if let some (_, parsedFrom, cached) := entries.find? path then
      if parsedFrom == digest then
        let some value := cached.get? α | error s!"{path}: cached sidecar has the wrong type"
        modifyThe (PHashMap FilePath SidecarEntry) (·.insert path (stamp?, digest, cached))
        return (some value, stamp?)
    let some value ← parseUsageSidecar α version path bytes | return (none, stamp?)
    modifyThe (PHashMap FilePath SidecarEntry) (·.insert path (stamp?, digest, Dynamic.mk value))
    return (some value, stamp?)

/--
Reads a usage-cutoff sidecar. Returns `none` if it does not exist, has another format version
(`parseUsageSidecar`), or its bytes do not have the digest `expected?` (the `.usage` a `.usekey` was written
from). If it exists but is not valid, logs a warning and returns `none`, so the module builds normally. Reuses
the build's parse of the same contents (`BuildContext.sidecarCache`), without reading the file while its stamp is the
one recorded with that parse.
-/
def readUsageSidecar (α : Type) [FromJson α] [TypeName α] (version : Nat) (path : FilePath)
    (expected? : Option ModuleUsage.Digest := none) : JobM (Option α) :=
  return (← readUsageSidecarStamped α version path expected?).1

/--
The input hash of the compile that wrote the `.usekey` at `path` (its `input`, which `Module.writeUsekey` records), if
it exists, has this format version and records one. Reads it as `readUsageSidecar` does, so a key that the cutoff's
check read is not parsed again.
-/
public def usekeyInputHash? (path : FilePath) : JobM (Option Hash) :=
  return (← readUsageSidecar UsekeySidecar usekeyVersion path).bind (·.input?)

/--
The local-input hash and the input hash (`input`, if it records one) of the compile that wrote the `.usekey` at
`path`, if it exists and has this format version, read as `readUsageSidecar` does.
-/
public def usekeyIdentity? (path : FilePath) : JobM (Option (Hash × Option Hash)) :=
  return (← readUsageSidecar UsekeySidecar usekeyVersion path).map fun key => (key.localHash, key.input?)

/-- Parses the bytes of a module's own `.usage` (`UsageSidecar.parse?`). With `forKey`, for `Module.writeUsekey`
only, the lists only the module's own checks read are left empty where the bytes are in Lean's layout
(`UsageLayout.decodeForKey?`); the value is kept by nothing those checks read. -/
def parseUsageBytes (path : FilePath) (bytes : ByteArray) (digest : ModuleUsage.Digest) (forKey := false) :
    JobM (Option (UsageSidecar × ModuleUsage.Digest)) := do
  if forKey then
    if let some r := UsageLayout.decodeForKey? bytes then
      return r.map (·, digest)
  match UsageSidecar.parse? bytes with
  | .ok (some usage) => return some (usage, digest)
  | .ok none => return none
  | .error e =>
    logWarning s!"{path}: {e}"
    return none

/--
Reads a module's own `.usage` as `readUsageSidecar` does, but parses it on every read and keeps no parse: only the
module's own checks read all of it, and its importers read its `.usekey` instead (`importUsage?`). Returns it with
the digest of its bytes. `forKey` is `parseUsageBytes`'s.
-/
def readOwnUsage (path : FilePath) (expected? : Option ModuleUsage.Digest := none) (forKey := false) :
    JobM (Option (UsageSidecar × ModuleUsage.Digest)) := do
  let some (bytes, digest, _) ← readSidecarBytes? path expected? | return none
  parseUsageBytes path bytes digest forKey

/-- A run of a `JobM` action on its own: the entries it logged, and its value or the position in those entries of the
error it threw. -/
public abbrev LoggedRun (β : Type) := Array LogEntry × Except Nat β

/-- Logs the entries of the run `r` and returns its value or throws its error, as running the action again would. -/
def replayRun (r : LoggedRun β) : JobM β := do
  let pos ← getLogPos
  for e in r.1 do logEntry e
  match r.2 with
  | .ok b => return b
  | .error i => throw (⟨pos.val + i⟩ : Log.Pos)

/-- A read of an importee that binds it (`readImportUsage?`), with what it logged. -/
public abbrev ImportRead := LoggedRun (Option (FilePath × UsageImport))

/-- A read of an importee's sidecars (`readImportSidecars?`) with its `.olean`, and what it logged: the binding of the
importee (`readImportUsage?`) takes it, so that a decision reads each importee's sidecars once. -/
public abbrev SidecarRead := LoggedRun (Option (FilePath × Option (Option ModuleUsage.Digest × UsageImport)))

/-- A file with its recorded stamp and its pack, kept for the build's stamp sweeps (`observedSince`). -/
public structure ObservedFile where
  path : FilePath
  stamp : ModuleUsage.FileStamp
  /-- The pack of the record named by `path`, or `none` for a non-record path. -/
  pack? : Option FilePath
  deriving Inhabited

/-- A file and its stamp, with its pack computed once from `path` alone, without file access
(`UsagePack.recordPack?`). -/
public def ObservedFile.ofPath (path : FilePath) (stamp : ModuleUsage.FileStamp) : ObservedFile :=
  {path, stamp, pack? := UsagePack.recordPack? path}

/--
What a decision's read of an importee found (`readImports`), kept for the build's later decisions
(`BuildContext.usageFacts`): the importer-side sidecar read (`readImportSidecars?`) of the importee whose `.olean` is
`olean` (a `module` file if `modsys`), from the bytes of `sidecar` (its `.usekey`, or a `module` file's `.usage`) under
`stamp`, and, if that read went on to hash the `.olean` (`readImportUsage?`), the `.olean`'s stamp and hash. Made only
from reads that logged nothing, threw nothing and stood for their bytes (settled stamps), so a later read of the same
files under the same stamps computes the same values and logs nothing. A decision takes it only if each of its files
has its stamp now (`bindFacts`). What every decision that takes it derives from these fields is computed once, when the
record is made (`ImportFact.make`): its files with their stamps and their packs, its binding and its `.usage` path.
-/
public structure ImportFact where
  olean : FilePath
  modsys : Bool
  sidecar : FilePath
  stamp : ModuleUsage.FileStamp
  read? : Option (Option ModuleUsage.Digest × UsageImport)
  olean? : Option (ModuleUsage.FileStamp × ModuleUsage.Digest)
  /-- When a check of this build last saw every file of the record with the recorded stamp (`observedSince`). -/
  observed : ModuleUsage.ObservedAt
  /-- The files of the record with the stamps it was read under: `sidecar`, and the `.olean` if `olean?` is some. -/
  files : Array ObservedFile
  /-- The binding that `readImportUsage?` computes from `read?` (`ImportFact.bindingOf`). -/
  binding : Option (Option (FilePath × UsageImport))
  /-- The importee's `.usage` (`olean` with the extension `usage`), whose view a binding freezes. -/
  usageFile : FilePath
  deriving TypeName

/-- The hashes of a `module` file's artifacts (`paths`, its `ImportArtifacts.toArrays` flattened, its `.olean` first)
that a decision's `modsysHash` read, each with the stamp it was read under and its pack (`files`), kept for the
build's later decisions as `ImportFact`s are. -/
public structure ArtsFact where
  paths : Array FilePath
  stamps : Array ModuleUsage.FileStamp
  digests : Array ModuleUsage.Digest
  files : Array ObservedFile := paths.zipWith ObservedFile.ofPath stamps
  /-- As `ImportFact.observed`. -/
  observed : ModuleUsage.ObservedAt
  deriving TypeName

/-- What a module's import data gives its importers, constant for the build (`BuildContext.usageFacts`): its
artifacts at the private level (`ModuleMetaExportInfo.allArts`), its imports that are workspace modules, the names of
the others, and whether its name is a workspace module (`findModule?`). -/
public structure ModuleCell where
  allArts : ImportArtifacts
  children : Array Module
  outside : Array Name
  findable : Bool
  deriving TypeName

/-- A module of a decision's closure (`importArts`), as every closure-wide check of the decision walks it
(`ClosureView`): its artifacts, its cell (`ModuleCell`) if the build had one when the view was made, whether it is a
workspace module (`findModule?`: its cell's answer, else `findModule?`'s), and, if it is not a `module` file, its
position among those (`ClosureView.keyed`). -/
public structure ClosureEntry where
  name : Name
  arts : ImportArtifacts
  cell? : Option ModuleCell
  findable : Bool
  keyed? : Option Nat

/-- A decision's closure (`importArts`) in its order, as every closure-wide check of the decision walks it: its
modules (`entries`), the names of those that are not `module` files (`keyed`: `importUsage?` reads their fields from
their `.usekey`) and the names of the others (`modsys`). The closure, the build's cells and `findModule?` do not
change during a build, so a decision makes it once (`ContentHashes.view`). -/
public structure ClosureView where
  entries : Array ClosureEntry
  keyed : Array Name
  modsys : Array Name

/-- A decision's bindings (`ContentHashes.imports`) of the keyed modules of its view (`ClosureView.keyed`), in order
(`boundKeyed`): a check reads them only through `KeyedBindings.usage?` and `KeyedBindings.now`. -/
public structure KeyedBindings where
  bound : Array (Option ImportRead)

/-- What a decision keeps of its closure (`ContentHashes.view`): the closure it describes (`importArts`, by identity),
its view, and the bindings of the view's `keyed` modules, once they were all bound (`boundKeyed`). -/
public structure ViewCache where
  importArts : NameMap ImportArtifacts
  view : ClosureView
  bound? : Option KeyedBindings := none

/--
What one module's decision before its build has read: its same-tree check (`Module.usageVerdict` of its own
outputs) and the check of each cached compile the usage index offers (`Module.restoreFromUsageIndex?`), so that the
decision reads each file once and every `importUsage?` binding in it, in every candidate's check, is to the same
bytes, also in the checks' parallel tasks (`parallelRuns`), which share it. Another module's decision, and
`Module.writeUsekey` after the module's own compile, never reuse it: another workspace's build can rebuild a shared
dependency between two decisions. Across decisions, a file's hash is reused only while its stamp shows its bytes
unchanged (`BuildContext.fileDigests`), and a closure module's records only while each of their files has the stamp
they were read under (`BuildContext.usageFacts`, `bindFacts`). What a build keeps across modules, its views of
importees (`UsageView`), is frozen at their first read and may be stale: only the usage index's pre-filter reads them
(`usagePrefilter`), and it only rejects, so a stale view can cost a miss but never a restore, since the check that
accepts reads the files again.

The file hashes are split into 256 shards by the path's hash (`Shards`): the tasks hash about every file of the
closure, and one mutex for all of them is contended. A shard is persistent, because the tasks share it:
an insert into a hash map that other threads can reach copies the whole map.
-/
public structure ContentHashes where
  /-- Each file's hash, with the stamp it was read under if that stood for the bytes. -/
  shards : Shards 256 (PHashMap FilePath (ModuleUsage.Digest × Option ModuleUsage.FileStamp))
  /-- The read of each importee that binds it (`importUsage?`). -/
  imports : IO.Ref (Std.HashMap Name ImportRead)
  /-- The read of each importee's sidecars that its binding takes (`readImports`), with the stamp of the sidecar its
  value stands for. -/
  sidecarReads : IO.Ref (Std.HashMap Name (SidecarRead × Option ModuleUsage.FileStamp))
  /-- The importees the decision took from the build's earlier reads (`bindFacts`), for their bindings. -/
  facts : IO.Ref (Std.HashMap Name ImportFact)
  /-- The `module` files whose artifact hashes the decision took from the build's earlier reads (`bindArts`). -/
  arts : IO.Ref (Std.HashMap Name ArtsFact)
  /-- The hash of each file the decision took from those reads: an importee's `.olean`, a `module` file's artifacts.
  `ContentHashes.find?` prefers it. A path can also be in `shards` when two parallel passes of one decision raced to
  bind it; both digests then stood for the same bytes, and later readers take this one. -/
  taken : IO.Ref (Std.HashMap FilePath ModuleUsage.Digest)
  /-- The decision's `closureHash` with no `importedClosures?`, once computed: it folds bound reads, so it is the same
  for every check of the decision, which the usage index's pre-filter uses (`usagePrefilter`). -/
  closure : IO.Ref (Option (Option ModuleUsage.Digest))
  /-- A direct import whose closure the decision found changed, with its bound closure (`changedDirectImport?`): the
  pre-filter rejects a candidate whose key records another closure for it (`usagePrefilter`). -/
  changedImport : IO.Ref (Option (Name × Option ModuleUsage.Digest))
  /-- The decision's view of its closure and its bindings of the view's modules (`ViewCache`), once made
  (`ContentHashes.closureView`, `boundKeyed`). -/
  view : IO.Ref (Option ViewCache)
  /-- The decision's start (`Lean.ModuleUsage.monoNow`): it takes a record only after each of its files was seen with
  the recorded stamp after this (`observedSince`). -/
  t0 : UInt64

/-- An empty `ContentHashes`, for one decision. -/
public def ContentHashes.new : BaseIO ContentHashes :=
  return {
    shards := ← Shards.new 256 {}
    imports := ← IO.mkRef {}
    sidecarReads := ← IO.mkRef {}
    facts := ← IO.mkRef {}
    arts := ← IO.mkRef {}
    taken := ← IO.mkRef {}
    closure := ← IO.mkRef none
    changedImport := ← IO.mkRef none
    view := ← IO.mkRef none
    t0 := ← ModuleUsage.monoNow
  }

/-- The hash the decision took or recorded for `file`, if any, with the stamp it was read under if the decision read
it (`ContentHashes.shards`) and that stood for the bytes. -/
def ContentHashes.findStamped? (hashes : ContentHashes) (file : FilePath) :
    BaseIO (Option (ModuleUsage.Digest × Option ModuleUsage.FileStamp)) := do
  if let some d := (← hashes.taken.get)[file]? then return some (d, none)
  (hashes.shards.get (Hashable.hash file)).atomically (return (← get).find? file)

/-- The hash the decision took or recorded for `file`, if any. -/
public def ContentHashes.find? (hashes : ContentHashes) (file : FilePath) : BaseIO (Option ModuleUsage.Digest) :=
  return (← hashes.findStamped? file).map (·.1)

/--
Records `hash` for `file`, read under `stamp?`, unless the decision took or recorded a hash for it first, and returns
the one it holds. A path has one shard, and the first insert under that shard's mutex wins, so every task of the
decision gets one hash for each path.
-/
public def ContentHashes.record (hashes : ContentHashes) (file : FilePath) (hash : ModuleUsage.Digest)
    (stamp? : Option ModuleUsage.FileStamp) : BaseIO (ModuleUsage.Digest × Option ModuleUsage.FileStamp) := do
  if let some d := (← hashes.taken.get)[file]? then return (d, none)
  (hashes.shards.get (Hashable.hash file)).atomically <| modifyGet fun all => match all.find? file with
    | some first => (first, all)
    | none => ((hash, stamp?), all.insert file (hash, stamp?))

/-- Appends a record of `file`'s digest under `stamp` to the workspace's stamped digest log (`DigestLogState`), one
`write` per record; after a failure to open it, the build appends nothing more. -/
def appendDigestLog (log : DigestLogState) (file : FilePath) (stamp : ModuleUsage.FileStamp)
    (digest : ModuleUsage.Digest) : BaseIO Unit := do
  let some path := log.file? | return
  -- after the read, which can write the log again (`loadDigestLog`)
  discard <| IO.wait log.loaded
  log.handle.atomically do
    let h? ← match (← get) with
      | some h? => pure h?
      | none =>
        let h? := (← (IO.FS.Handle.mk path .append).toBaseIO).toOption
        set (some h?)
        pure h?
    let some h := h? | return
    if (← (do h.write (DigestLog.encode file stamp digest); h.flush : IO Unit).toBaseIO) matches .error _ then
      set (some (none : Option IO.FS.Handle))

/--
The hash of `file`'s current bytes (`Lean.ModuleUsage.fileDigest`, 128 bits), never read from a
`.hash` file: an `.olean` rewritten behind Lake's back (e.g., by `lean -o`) keeps its old `.hash`,
and a usage-cutoff decision must see the new bytes. Taken from an earlier decision of the build, or from the
workspace's stamped digest log that earlier Lake processes wrote (`BuildContext.digestLog`), only if the file's stamp
(`Lean.ModuleUsage.fileStamp`) is the one recorded when those bytes were read (`BuildContext.fileDigests`). A hash
computed here under a settled stamp goes to the build's memo, and to the log only if the stamp's file system sets
status-change times itself (`Lean.ModuleUsage.stampsFine`, with a nonzero nanosecond field): on others (NFS, FUSE such
as sshfs, which copies the modification time) a stamp can stay while the bytes change, or look older than the server's
file, across processes.
-/
def stampedDigestStamped (file : FilePath) : JobM (ModuleUsage.Digest × Option ModuleUsage.FileStamp) := do
  let ctx ← getBuildContext
  let memo := ctx.fileDigests.get (Hashable.hash file)
  if let some stamp ← ModuleUsage.fileStamp file then
    if let some (recorded, hash) ← memo.atomically (return (← get).find? file) then
      if recorded == stamp then return (hash, some stamp)
    if let some (recorded, hash) := ctx.digestLog.loaded.get[file]? then
      if recorded == stamp then
        memo.atomically (modify (·.insert file (stamp, hash)))
        return (hash, some stamp)
  let (hash, stamp?) ← ModuleUsage.fileDigestStamped file
  if let some stamp := stamp? then
    memo.atomically (modify (·.insert file (stamp, hash)))
    if ctx.digestLog.file?.isSome && stamp.ctimeNsec != 0 then
      if (← ModuleUsage.stampsFine file) then appendDigestLog ctx.digestLog file stamp hash
  return (hash, stamp?)

@[inherit_doc stampedDigestStamped]
def stampedDigest (file : FilePath) : JobM ModuleUsage.Digest :=
  return (← stampedDigestStamped file).1

/--
The hash of `file`'s bytes (`stampedDigest`) for one decision (`hashes`): the one the decision took from the build's
earlier reads (`ContentHashes.taken`), else the first one a task of the decision records (`ContentHashes.record`),
with the stamp it was read under if that stood for the bytes.
-/
def contentHashStamped (hashes : ContentHashes) (file : FilePath) :
    JobM (ModuleUsage.Digest × Option ModuleUsage.FileStamp) := do
  if let some r ← hashes.findStamped? file then return r
  let (hash, stamp?) ← stampedDigestStamped file
  hashes.record file hash stamp?

@[inherit_doc contentHashStamped]
def contentHash (hashes : ContentHashes) (file : FilePath) : JobM ModuleUsage.Digest :=
  return (← contentHashStamped hashes file).1

/-- The fewest elements `parallelRuns` gives a task. -/
def minRunsPerTask : Nat := 64

/--
Runs `x`, a usage-cutoff check, key write or closure read before a compile (`usekeyBefore`), counted in
`BuildContext.usageCutoffInFlight`. The count goes down on every exit path: a return, an error, or the end of a
cancelled job's run.
-/
@[inline] def countedInFlight (x : JobM α) : JobM α := do
  let inFlight := (← getBuildContext).usageCutoffInFlight
  inFlight.modify (· + 1)
  try x finally inFlight.modify (· - 1)

/--
The file that `LAKE_STEP_TIMES` names, opened for appending when the process starts; `none` when the variable is not
set or the file cannot be opened. `timedStep` appends a line to it for each step of a module's job that it times, for
measurements of what each step costs (the usage cutoff's steps among them).
-/
builtin_initialize stepTimesHandle : Option IO.FS.Handle ← do
  let some path := (← IO.getEnv "LAKE_STEP_TIMES").filter (!·.isEmpty) | return none
  try return some (← IO.FS.Handle.mk path .append) catch _ => return none

builtin_initialize stepTimesLock : Std.Mutex Unit ← Std.Mutex.new ()

/-- Whether `LAKE_STEP_TIMES` is on (`stepTimesHandle`). -/
public def stepTimesOn : Bool := stepTimesHandle.isSome

/-- The clock `timedStep` reads (`IO.monoNanosNow`) with `LAKE_STEP_TIMES` set, else `0` without reading it: the start
of a step that `noteStepSince` times. -/
public def stepClock : BaseIO Nat := if stepTimesHandle.isSome then IO.monoNanosNow else pure 0

/-- Appends `line` to the `LAKE_STEP_TIMES` file, if there is one, as one write under `stepTimesLock`. -/
def writeStepLine (line : String) : BaseIO Unit := do
  let some h := stepTimesHandle | return
  discard <| (stepTimesLock.atomically (m := IO) do h.putStr line; h.flush).toBaseIO

/--
Runs `x`, the step `step` of module `mod`'s job. With `LAKE_STEP_TIMES` set (`stepTimesHandle`), appends the line
`MODULE STEP START_NS WALL_NS CPU_NS`: when the step started (`IO.monoNanosNow`), how long it took, and the CPU time of
the thread that ran it (`IO.threadCpuNanosNow`), which leaves out the tasks it waited for. A step that throws writes no
line.
-/
public def timedStep (mod : Name) (step : String) (x : JobM α) : JobM α := do
  unless stepTimesHandle.isSome do return ← x
  let w0 ← IO.monoNanosNow
  let c0 ← IO.threadCpuNanosNow
  let a ← x
  let w1 ← IO.monoNanosNow
  let c1 ← IO.threadCpuNanosNow
  writeStepLine s!"{mod} {step} {w0} {w1 - w0} {c1 - c0}\n"
  return a

/-- With `LAKE_STEP_TIMES` set, appends the line `MODULE STEP = N` (`timedStep`): a count that goes with module `mod`'s
steps, such as the size of its closure. `n` is computed only then. -/
public def noteStepCount (mod : Name) (step : String) (n : Unit → Nat) : BaseIO Unit := do
  unless stepTimesHandle.isSome do return
  writeStepLine s!"{mod} {step} = {n ()}\n"

/-- With `LAKE_STEP_TIMES` set, appends the line `timedStep` writes for the step `step` of module `mod`'s job that
started at `start` (`stepClock`) and ends now, with no CPU time: for a step that is not one action, such as a loop. -/
public def noteStepSince (mod : Name) (step : String) (start : Nat) : BaseIO Unit := do
  unless stepTimesHandle.isSome do return
  writeStepLine s!"{mod} {step} {start} {(← IO.monoNanosNow) - start} 0\n"

/-- With `LAKE_STEP_TIMES` set, appends the line `- STEP START_NS WALL_NS 0 COUNT...` (`timedStep`) of a step of no one
module's job that started at `start` (`stepClock`) and ends now, with counts of what it did. -/
public def noteStepCounts (step : String) (start : Nat) (counts : List Nat) : BaseIO Unit := do
  unless stepTimesHandle.isSome do return
  writeStepLine s!"- {step} {start} {(← IO.monoNanosNow) - start} 0 {" ".intercalate (counts.map toString)}\n"

/--
How many tasks one usage-cutoff check, key write or closure read before a compile may spawn for its reads:
`LAKE_USAGE_CUTOFF_READ_TASKS` if set (`Lake.Env.usageCutoffReadTasks?`), else twice the hardware threads shared by
those that run now (`BuildContext.usageCutoffInFlight`). At least 1, so that a slice is never empty and the count of
slices is never a division by zero.
-/
def usageCutoffReadTasks : JobM Nat := do
  if let some n := (← getLakeEnv).usageCutoffReadTasks? then return max 1 n
  let threads := 2 * max 1 (System.Platform.Internal.getHardwareConcurrency ()).toNat
  return max 1 (threads / max 1 (← (← getBuildContext).usageCutoffInFlight.get))

/-- Runs `x` on its own: the entries it logged, and its value or the position in those entries of the error it threw
(`LoggedRun`), which `replayRun` logs and returns or throws. -/
def loggedRun (x : JobM β) : JobM (LoggedRun β) :=
  JobM.ofFn fun fetch pkg? stack store ctx s => do
    return .ok (match ← x.toFn fetch pkg? stack store ctx {} with
      | .ok b s' => (s'.log.entries, .ok b)
      | .error e s' => (s'.log.entries, .error e.val)) s

/--
Runs `f` on each element of `xs` on its own (`LoggedRun`), so that the caller replays the runs it needs, in order
(`replayRun`). Up to `usageCutoffReadTasks` tasks take slices of `xs`; with one, the runs are serial.

A check alone in a build, or one of a few, is on the build's critical path, and its reads in tasks use idle cores. A
round of a large workspace runs hundreds of checks at once, each its own job, so the reads already use every core,
and a check's own tasks only add traffic on the Lean runtime's task manager and on Lake's build-wide maps. Measured on
the Linux tree on 96 cores: a round that checks 13,000 modules takes 100-125 s of wall time with serial reads against
125-143 s with a task per 64 modules, and a round that rebuilds 1-3 modules 23-31 s serial against 13-17 s.
-/
def parallelRuns (xs : Array α) (f : α → JobM β) : JobM (Array (LoggedRun β)) := do
  let tasks ← usageCutoffReadTasks
  JobM.ofFn fun fetch pkg? stack store ctx s => do
    let run (x : α) : BaseIO (LoggedRun β) := do
      return match ← (f x).toFn fetch pkg? stack store ctx {} with
        | .ok b s' => (s'.log.entries, .ok b)
        | .error e s' => (s'.log.entries, .error e.val)
    let size := max minRunsPerTask ((xs.size + tasks - 1) / tasks)
    if xs.size ≤ size then
      return .ok (← xs.mapM run) s
    let chunks ← (Array.range ((xs.size + size - 1) / size)).mapM fun i => BaseIO.asTask do
      (xs.extract (i * size) ((i + 1) * size)).mapM run
    let mut runs := Array.mkEmpty xs.size
    for chunk in chunks do
      runs := runs ++ (← IO.wait chunk)
    return .ok runs s

/--
`f` of each element of `xs`, in order, for reads that log nothing and throw nothing: in up to `usageCutoffReadTasks`
tasks that take slices of `xs`, as `parallelRuns` slices, but with no `JobM` run per element.
-/
def parallelMap (xs : Array α) (f : α → BaseIO β) : JobM (Array β) := do
  let tasks ← usageCutoffReadTasks
  let size := max minRunsPerTask ((xs.size + tasks - 1) / tasks)
  if xs.size ≤ size then return ← xs.mapM fun x => f x
  let chunks ← (Array.range ((xs.size + size - 1) / size)).mapM fun i => BaseIO.asTask do
    (xs.extract (i * size) ((i + 1) * size)).mapM f
  let mut out := Array.mkEmpty xs.size
  for chunk in chunks do
    out := out ++ (← IO.wait chunk)
  return out

/-- Whether the checks log which closure records they took: with `LAKE_USAGE_CUTOFF_TRACE`
(`Lake.Env.logUsageCutoffRecords`) and `-v` only, for the usage-cutoff tests, which match these lines. -/
public def logsUsageCutoffRecords : JobM Bool :=
  return (← getLakeEnv).logUsageCutoffRecords && (← getIsVerbose)

/-- The build's reads of closures (`BuildContext.usageFacts`) as they are now: a pass of a decision takes one snapshot
and looks its records up in it without a lock. -/
public def usageFactsSnapshot [Monad m] [MonadBuild m] [MonadLiftT BaseIO m] : m UsageFacts := do
  let ctx ← getBuildContext
  let s ← (ctx.usageFacts.atomically get : BaseIO UsageFacts)
  return s

@[inline] def UsageFacts.importFact? (s : UsageFacts) (m : Name) : Option ImportFact :=
  (s.imports.find? m).bind (·.get? ImportFact)

@[inline] def UsageFacts.artsFact? (s : UsageFacts) (m : Name) (paths : Nat) : Option ArtsFact :=
  (s.arts.find? (m, paths)).bind (·.get? ArtsFact)

@[inline] public def UsageFacts.cell? (s : UsageFacts) (m : Name) : Option ModuleCell :=
  (s.cells.find? m).bind (·.get? ModuleCell)

/--
A closure module's binding as this build's first read of it gave it (`BuildContext.usageMemo`): the `.olean` it binds
and whether the module is a `module` file, the read of its sidecars (`readImportSidecars?`), the `.olean`'s hash if
the binding hashed it, and the binding (`readImportUsage?`). Made only from a read that logged nothing and threw
nothing, so that a check that takes it logs what the read logged: nothing.
-/
public structure MemoBinding where
  olean : FilePath
  modsys : Bool
  read? : Option (Option ModuleUsage.Digest × UsageImport)
  oleanHash? : Option ModuleUsage.Digest
  binding : Option (FilePath × UsageImport)
  deriving TypeName

/-- A `module` file's artifact hashes (`modsysHash`) as this build's first read of them gave them
(`BuildContext.usageMemo`), with the paths they are of. -/
public structure MemoArts where
  paths : Array FilePath
  digests : Array ModuleUsage.Digest
  deriving TypeName

/--
The verdict on the closure of a module (its imports, transitively; `BuildContext.usageMemo`) that this build made in
its memo's generation `generation`, from bindings the memo held: whether a module of it inside the root package's
directory (`memoInWorkspace?`) that is not a `module` file has no binding (`untrusted`, `untrustedClosureModule?`),
and the modules of it outside that directory (`outside`), which each check binds itself.
-/
public structure ClosureVerdict where
  generation : Nat
  untrusted : Bool
  outside : Array Name
  deriving TypeName

/-- `LAKE_USAGE_CUTOFF_MEMO=0` turns the build's memo of closure modules inside the workspace off
(`BuildContext.usageMemo`): each check then reads every closure module as before the memo. -/
builtin_initialize usageMemoOff : Bool ← return (← IO.getEnv "LAKE_USAGE_CUTOFF_MEMO") == some "0"

/-- Whether the build's memo of closure modules inside the workspace is on (`usageMemoOff`). -/
@[inline] def usageMemoOn : Bool := !usageMemoOff

/--
A planted defect for the test of the memo's boundary (`tests/lake/tests/usageCutoffMemo`), never set in a real build:
with `LAKE_USAGE_MEMO_PLANT` naming a directory, each binding and artifact hashes that the memo keeps
(`keepMemoBinding`, `keepMemoArts`) also keep a copy of the files they were read from (`DIR/<module>/`), the first time
only, and every read of those files, in this build and in every later one with the same setting, reads the copies in
their place (`plantedArts`): a memo kept across builds. The test's check of the next build must fail on this Lake.
-/
builtin_initialize usageMemoPlant : Option FilePath ←
  return ((← IO.getEnv "LAKE_USAGE_MEMO_PLANT").filter (!·.isEmpty)).map FilePath.mk

/-- The files beside a module's `.olean` that a binding of it reads (`readImportSidecarsOf?`). -/
def plantedRecordExts : Array String := #["usepack", "usekey", "usage", "resolved"]

/-- Under the planted defect (`usageMemoPlant`), `importArts` with each artifact of each module of `mods` (all of
them, with `mods` empty) that has a copy replaced by the copy. -/
def plantedArts (importArts : NameMap ImportArtifacts) (mods : Array Name := #[]) :
    BaseIO (NameMap ImportArtifacts) := do
  let some dir := usageMemoPlant | return importArts
  let mods := if mods.isEmpty then importArts.toArray.map (·.1) else mods
  let mut arts := importArts
  for m in mods do
    let some a := arts.find? m | continue
    let toArrays ← a.toArrays.mapM (·.mapM fun p => do
      let copy := dir / m.toString / (p.fileName.getD "")
      return if (← copy.pathExists) then copy else p)
    arts := arts.insert m (.ofArrays toArrays)
  return arts

/-- Under the planted defect (`usageMemoPlant`), copies each of `files`, module `m`'s, into `DIR/<module>/`, unless a
copy of it is there. -/
def plantCopy (m : Name) (files : Array FilePath) : IO Unit := do
  let some dir := usageMemoPlant | return
  let into := dir / m.toString
  IO.FS.createDirAll into
  for file in files do
    let copy := into / (file.fileName.getD "")
    if (← file.pathExists) && !(← copy.pathExists) then
      IO.FS.writeBinFile copy (← IO.FS.readBinFile file)

/-- The build's memo (`BuildContext.usageMemo`) as it is now. -/
def usageMemoSnapshot : JobM UsageBindingMemo := do
  (← getBuildContext).usageMemo.atomically get

/--
Whether workspace module `m` is of a package whose directory and whose `.olean` directory (`Package.leanLibDir`) lie
under the root package's directory (`BuildContext.usageMemo`); `.lake/packages` is under it. `false` for a name that is
no workspace module, and for a package elsewhere, such as a path dependency outside the root: each check binds its
modules itself. Each package is judged once per build, from the real paths of the directories.
-/
def memoInWorkspace? (m : Name) : JobM Bool := do
  let some mod ← findModule? m | return false
  let key := mod.pkg.keyName
  let ctx ← getBuildContext
  if let some inside := (← ctx.usageMemo.atomically get).packages.find? key then return inside
  let ws ← getWorkspace
  let under (root dir : FilePath) : BaseIO (Option Bool) := do
    let .ok root ← (IO.FS.realPath root).toBaseIO | return none
    let .ok dir ← (IO.FS.realPath dir).toBaseIO | return none
    let root := root.toString
    let dir := dir.toString
    return some (dir == root || dir.startsWith (root.push System.FilePath.pathSeparator))
  -- a directory that cannot be resolved yet is judged again at the next binding
  let some pkgInside ← under ws.root.dir mod.pkg.dir | return false
  let some libInside ← under ws.root.dir mod.pkg.leanLibDir | return false
  let inside := pkgInside && libInside
  ctx.usageMemo.atomically (modify fun s => {s with packages := s.packages.insert key inside})
  return inside

/--
Drops module `m`'s entries from the build's memo (`BuildContext.usageMemo`), and every closure verdict if it had any:
called around each write of the module's outputs or records by this Lake (its own job: a compile, the build
service's outputs, a kept accept, a restore from the cache or an archive; a promotion), so that no check of the rest
of the build takes what was read before. A read that began before the drop is not kept (`UsageBindingMemo.writes`).
-/
public def dropUsageMemo (m : Name) : JobM Unit := do
  unless usageMemoOn do return
  let dropped ← (← getBuildContext).usageMemo.atomically do
    let s ← get
    let had := s.bindings.contains m || s.arts.contains m
    set {s with
      writes := s.writes.insert m (s.writes.findD m 0 + 1)
      bindings := s.bindings.erase m
      arts := s.arts.erase m
      verdicts := if had then {} else s.verdicts
      generation := if had then s.generation + 1 else s.generation}
    return had
  if dropped && (← logsUsageCutoffRecords) then logVerbose s!"usage cutoff: memo drop {m}"

/-- Runs `x`, which writes module `m`'s outputs or records, with `m`'s entries dropped from the build's memo before
and after it, also when it throws (`dropUsageMemo`). -/
public def withUsageMemoDropped (m : Name) (x : JobM α) : JobM α := do
  dropUsageMemo m
  tryFinally x (dropUsageMemo m)

/-- Keeps `b` as module `m`'s binding for the rest of the build (`BuildContext.usageMemo`), if `m` is inside the
root package's directory (`memoInWorkspace?`) and this Lake wrote none of its outputs or records since `before`, the
memo as it was when the read began. -/
def keepMemoBinding (before : UsageBindingMemo) (m : Name) (b : MemoBinding) : JobM Unit := do
  unless ← memoInWorkspace? m do return
  let kept ← (← getBuildContext).usageMemo.atomically do
    let s ← get
    unless s.writes.findD m 0 == before.writes.findD m 0 do return false
    set {s with bindings := s.bindings.insert m (Dynamic.mk b)}
    return true
  unless kept do return
  discard <| (plantCopy m (#[b.olean] ++ plantedRecordExts.map b.olean.withExtension)).toBaseIO
  if ← logsUsageCutoffRecords then logVerbose s!"usage cutoff: memo bind {m}"

/-- Keeps the artifact hashes `a` of each `module` file `m` of `arts` for the rest of the build
(`BuildContext.usageMemo`), as `keepMemoBinding` keeps a binding: if `m` is inside the root package's directory and
this Lake wrote none of its outputs or records since `before`. -/
def keepMemoArts (before : UsageBindingMemo) (arts : Array (Name × MemoArts)) : JobM Unit := do
  let mut inside := #[]
  for (m, a) in arts do
    if ← memoInWorkspace? m then inside := inside.push (m, a)
  if inside.isEmpty then return
  let kept ← (← getBuildContext).usageMemo.atomically do
    let mut s ← get
    let mut kept := #[]
    for (m, a) in inside do
      unless s.writes.findD m 0 == before.writes.findD m 0 do continue
      s := {s with arts := s.arts.insert m (Dynamic.mk a)}
      kept := kept.push (m, a)
    set s
    return kept
  for (m, a) in kept do
    discard <| (plantCopy m a.paths).toBaseIO
  if ← logsUsageCutoffRecords then
    for (m, _) in kept do logVerbose s!"usage cutoff: memo arts {m}"

/-- What a pass read that the build's later passes may take (`publishFacts`), and how many records it took from
earlier reads or read again. -/
public structure FactBatch where
  imports : Array (Name × ImportFact) := #[]
  arts : Array ((Name × Nat) × ArtsFact) := #[]
  cells : Array (Name × ModuleCell) := #[]
  frozen : Array FilePath := #[]
  taken : Nat := 0
  read : Nat := 0
  artsTaken : Nat := 0
  artsRead : Nat := 0

/-- Adds `b` to the build's reads (`BuildContext.usageFacts`) in one update: a record replaces the one it has for the
same module, whatever file state each describes, since a decision takes a record only after it checked each file's
stamp. -/
public def publishFacts [Monad m] [MonadBuild m] [MonadLiftT BaseIO m] (b : FactBatch) : m Unit := do
  if b.imports.isEmpty && b.arts.isEmpty && b.cells.isEmpty && b.frozen.isEmpty &&
      b.taken + b.read + b.artsTaken + b.artsRead == 0 then
    return
  let ctx ← getBuildContext
  (ctx.usageFacts.atomically <| modify fun s => { s with
    imports := b.imports.foldl (fun m (k, v) => m.insert k (Dynamic.mk v)) s.imports
    arts := b.arts.foldl (fun m (k, v) => m.insert k (Dynamic.mk v)) s.arts
    cells := b.cells.foldl (fun m (k, v) => m.insert k (Dynamic.mk v)) s.cells
    frozen := b.frozen.foldl (fun m p => m.insert p ()) s.frozen
    taken := s.taken + b.taken, read := s.read + b.read
    artsTaken := s.artsTaken + b.artsTaken, artsRead := s.artsRead + b.artsRead
  } : BaseIO Unit)

/-- Whether the file has its recorded stamp now, comparing every field (`Lean.ModuleUsage.FileStamp`'s `BEq`).
A record's path stands for its pack while the pack has a stamp (`UsagePack.stampVia`). -/
def stampIs (file : ObservedFile) : BaseIO Bool := do
  match ← (UsagePack.stampVia file.path file.pack?).toBaseIO with
  | .ok (some s) => return s == file.stamp
  | _ => return false

/--
Whether each file of `files`, a record's files with the stamps it was read under, was seen with its stamp after `t0`,
the start of the decision that asks (`ContentHashes.t0`). Either a check of this build saw them all in one sweep and
then raised `observed` to a reading it took before that sweep, and that reading is later than `t0`
(`Lean.ModuleUsage.ObservedAt.after`: acquire order, strictly greater); or the caller sees them all now, after which
`observed` is raised to `t`, a reading the caller took before its first stat (`ObservedAt.raise`: release order, after
the whole sweep matched). A reading of another process or an earlier build is never in `observed`, which only this
build's checks make and raise.
-/
public def observedSince (observed : ModuleUsage.ObservedAt) (files : Array ObservedFile)
    (t0 t : UInt64) : BaseIO Bool := do
  if ← observed.after t0 then return true
  for file in files do
    unless ← stampIs file do return false
  observed.raise t
  return true

/--
Takes the artifact hashes of each `module` file of the closure (`importArts`) that the decision has not hashed from the
build's earlier reads (`ArtsFact`): one read of the same paths each of whose files was seen with the recorded stamp
after the decision started (`observedSince`). The decision then holds those hashes (`ContentHashes.arts`,
`ContentHashes.taken`) for every later `contentHash` of them. A module of which the decision hashed a file already keeps
the hashes it read, and one that `skip` names is left alone. Returns how many modules it took.
-/
def bindArts (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (skip : Name → Bool := fun _ => false) :
    JobM Nat := do
  let bound ← hashes.arts.get
  let snap ← usageFactsSnapshot
  let mut cands := #[]
  for (m, arts) in importArts do
    unless arts.oleanServer?.isSome do continue
    if bound.contains m || skip m then continue
    let paths := arts.toArrays.flatten
    let some f := snap.artsFact? m paths.size | continue
    unless f.paths == paths do continue
    if ← paths.anyM fun p => return (← hashes.findStamped? p).isSome then continue
    cands := cands.push (m, f)
  if cands.isEmpty then return 0
  -- before the first stat of the pass
  let t ← ModuleUsage.monoNow
  let ok ← parallelMap cands fun (_, f) => observedSince f.observed f.files hashes.t0 t
  let mut taken := #[]
  let mut took := #[]
  for c in cands, b in ok do
    if b then
      took := took.push c
      for p in c.2.paths, d in c.2.digests do
        taken := taken.push (p, d)
  if took.isEmpty then return 0
  if ← logsUsageCutoffRecords then
    for (m, _) in took do logVerbose s!"usage cutoff: fact arts taken {m}"
  hashes.arts.modify fun all => took.foldl (fun a (m, f) => a.insert m f) all
  hashes.taken.modify fun all => taken.foldl (fun a (p, d) => a.insert p d) all
  return took.size

/--
A hash of every artifact of every module-system module in an import closure, with its name.
Module-system files carry no meaning digests (Lean writes them at the private level only), so a
non-module importer's digest chain cannot see through one; its skip requires these bytes unchanged
(`contentHash`). A module's hashes come from the build's memo (`MemoArts`, `BuildContext.usageMemo`), for a module
under the root package's directory that this build hashed since this Lake last wrote its outputs; or from one earlier
read of the build whose files all have their stamps now (`bindArts`); or else from `contentHash` of each file. A read
of the last kind, if each of its stamps stood for its bytes, is published for later decisions (`publishFacts`), and
the hashes of the last two kinds are kept in the memo (`keepMemoArts`). The decision holds the hashes it took from the
memo (`ContentHashes.taken`), so that a key it writes names the bytes it checked.
-/
public def modsysHash (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) :
    JobM ModuleUsage.Digest := do
  let start ← stepClock
  -- the planted defect of the memo's test reads kept copies of some modules (`usageMemoPlant`)
  let importArts ← plantedArts importArts
  -- the memo as it is before this pass reads anything: hashes are kept only if no write came after this
  let memo ← if usageMemoOn then usageMemoSnapshot else pure {}
  let mut fromMemo : Std.HashMap Name MemoArts := {}
  unless memo.arts.isEmpty do
    let bound ← hashes.arts.get
    for (m, arts) in importArts do
      unless arts.oleanServer?.isSome do continue
      if bound.contains m then continue
      let some a := (memo.arts.find? m).bind (·.get? MemoArts) | continue
      unless a.paths == arts.toArrays.flatten do continue
      -- as for a fact (`bindArts`): a decision that hashed a file of the module itself keeps those hashes
      if ← a.paths.anyM fun p => return (← hashes.findStamped? p).isSome then continue
      fromMemo := fromMemo.insert m a
    unless fromMemo.isEmpty do
      hashes.taken.modify fun all => fromMemo.fold (init := all) fun t _ a => Id.run do
        let mut t := t
        for p in a.paths, d in a.digests do
          t := t.insert p d
        return t
  let artsTaken ← bindArts hashes importArts (skip := fromMemo.contains)
  let bound ← hashes.arts.get
  let mut e : ModuleUsage.Enc := {}
  let mut read := #[]
  let mut toKeep : Array (Name × MemoArts) := #[]
  for (m, arts) in importArts do
    if arts.oleanServer?.isSome then
      let paths := arts.toArrays.flatten
      e := e.name m |>.nat paths.size
      if let some a := fromMemo[m]? then
        for d in a.digests do
          e := e.digest d
      else if let some f := bound[m]? then
        for d in f.digests do
          e := e.digest d
        if usageMemoOn then toKeep := toKeep.push (m, {paths, digests := f.digests})
      else
        -- a module this decision hashed already gives the same hashes again, and was published then
        let fresh := (← paths.anyM fun p => return (← hashes.findStamped? p).isSome) == false
        let mut stamps := #[]
        let mut digests := #[]
        for path in paths do
          let (d, s?) ← contentHashStamped hashes path
          e := e.digest d
          digests := digests.push d
          stamps := stamps.push s?
        if fresh then read := read.push (m, paths, stamps, digests)
        if usageMemoOn then toKeep := toKeep.push (m, {paths, digests})
  let mut arts := #[]
  for (m, paths, stamps, digests) in read do
    let some stamps := stamps.mapM id | continue
    arts := arts.push ((m, paths.size), ({ paths, stamps, digests, observed := ← ModuleUsage.ObservedAt.new } : ArtsFact))
  publishFacts { artsTaken, artsRead := read.size, arts }
  unless toKeep.isEmpty do keepMemoArts memo toKeep
  if stepTimesOn then
    let mut modsysCount := 0
    for (_, a) in importArts do
      if a.oleanServer?.isSome then modsysCount := modsysCount + 1
    noteStepCounts "modsysHash" start [importArts.size, modsysCount, artsTaken, read.size, fromMemo.size]
  return e.finish

/--
Reads the sidecars of the importee whose `.olean` is `olean` as `importUsage?` does, without hashing the `.olean`:
for a module-system file (`modsys`), its `.usage`; otherwise its `.usekey` alone, whose `importer` holds the fields an
importer reads (`UsekeySidecar.importer`), with the `olean` hash the key records. `none` if there is no such sidecar of
this format version. With the stamp of the sidecar the value stands for (`readUsageSidecarStamped`).
-/
def readImportSidecarsStamped? (olean : FilePath) (modsys : Bool) :
    JobM (Option (Option ModuleUsage.Digest × UsageImport) × Option ModuleUsage.FileStamp) := do
  if modsys then
    let (usage?, stamp?) ← readUsageSidecarStamped UsageImport ModuleUsage.usageVersion (olean.withExtension "usage")
    return (usage?.map (none, ·), stamp?)
  let (key?, stamp?) ← readUsageSidecarStamped UsekeySidecar usekeyVersion (olean.withExtension "usekey")
  let some key := key? | return (none, stamp?)
  return (some (some key.olean, key.importer), stamp?)

@[inherit_doc readImportSidecarsStamped?]
def readImportSidecars? (olean : FilePath) (modsys : Bool) :
    JobM (Option (Option ModuleUsage.Digest × UsageImport)) :=
  return (← readImportSidecarsStamped? olean modsys).1

/--
What a build first read of an imported module's sidecars (`readImportSidecars?`), kept in `BuildContext.usageViews`
under the module's `.usage`. Every importer-side read fills it, if it is empty: `importUsage?`, in any
module's check or `Module.writeUsekey`, and the usage index's pre-filter (`usagePrefilter`). A module's reads of its
own sidecars do not. In a build no other process writes to, an importee's view is what every check of the build reads
of it, since a module is checked after its whole closure is done, and built at most once per build.
-/
structure UsageView where
  read? : Option (Option ModuleUsage.Digest × UsageImport)
  deriving TypeName

/--
The build's view of the importee whose `.usage` is `usageFile` (`UsageView`), made `read?` if it has none: returns
it, and whether it was made now. A view is never replaced.
-/
def freezeUsageView (usageFile : FilePath) (read? : Option (Option ModuleUsage.Digest × UsageImport)) :
    JobM (Option (Option ModuleUsage.Digest × UsageImport) × Bool) := do
  ((← getBuildContext).usageViews.get (hash usageFile)).atomically do
    if let some view := (← getThe (Lean.PHashMap FilePath Dynamic)).find? usageFile then
      let some view := view.get? UsageView | error s!"{usageFile}: cached usage view has the wrong type"
      return (view.read?, false)
    modifyThe (Lean.PHashMap FilePath Dynamic) (·.insert usageFile (Dynamic.mk (UsageView.mk read?)))
    return (read?, true)

/--
The build's view of importee `m` (`UsageView`), read now if the build has none, and whether it was read now. `none`
if `m` has no `.olean` in `importArts`.
-/
public def usageView? (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option (Option ModuleUsage.Digest × UsageImport) × Bool) := do
  let some arts := importArts.find? m | return (none, false)
  let some olean := arts.olean? | return (none, false)
  let usageFile := olean.withExtension "usage"
  let frozen? ← ((← getBuildContext).usageViews.get (hash usageFile)).atomically do
    return (← getThe (Lean.PHashMap FilePath Dynamic)).find? usageFile
  if let some view := frozen? then
    let some view := view.get? UsageView | error s!"{usageFile}: cached usage view has the wrong type"
    return (view.read?, false)
  freezeUsageView usageFile (← readImportSidecars? olean arts.oleanServer?.isSome)

/-- The `.olean` of importee `m` in `importArts` and what a read of its sidecars found (`readImportSidecars?`), or
`none` if `importArts` has no `.olean` for it: what the binding of `m` takes (`readImportUsage?`). With the stamp of
the sidecar the read stands for. -/
def readImportSidecarsOf? (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option (FilePath × Option (Option ModuleUsage.Digest × UsageImport)) ×
      Option ModuleUsage.FileStamp) := do
  let some arts := importArts.find? m | return (none, none)
  let some olean := arts.olean? | return (none, none)
  let (read?, stamp?) ← readImportSidecarsStamped? olean arts.oleanServer?.isSome
  return (some (olean, read?), stamp?)

/--
The `.olean` of an importee and what its importers read of its `.usage` (`UsageImport`), from `read`, the decision's
read of its sidecars (`readImportSidecarsOf?`, whose log this replays), or `none` if nothing shows that those fields
describe that `.olean`. Unless the importee is a module-system file, they come from its `.usekey` alone
(`UsekeySidecar.importer`, copied from the `.usage` the key was written from), and only if the key records the
`.olean`'s current bytes (`UsekeySidecar.olean`, `contentHash`). The key is one file, read once per decision, so the
check sees one state of the module or none even while another workspace rebuilds it. An `.olean`
rewritten behind Lake's back (e.g., by `lean -o` of other contents, which leaves the old sidecars and `.hash`) is not
checked against the old key either, and a `.usage` beside the key is never read: one from another compile changes
nothing. A module-system file's `.usage` is read instead, its bytes pinned by `modsysHash`. The build's view of the
importee (`UsageView`) is what this binding takes, if the build had none.

With the `.olean`'s hash and stamp, if the binding hashed it and the stamp stood for the bytes.
-/
def readImportUsage? (hashes : ContentHashes) (read : SidecarRead) :
    JobM (Option (FilePath × UsageImport) × Option (ModuleUsage.FileStamp × ModuleUsage.Digest)) := do
  let some (olean, read?) ← replayRun read | return (none, none)
  discard <| freezeUsageView (olean.withExtension "usage") read?
  let some (keyOlean?, imp) := read? | return (none, none)
  if let some keyOlean := keyOlean? then
    let (hash, stamp?) ← contentHashStamped hashes olean
    let olean? := stamp?.map (·, hash)
    unless keyOlean == hash do return (none, olean?)
    return (some (olean, imp), olean?)
  return (some (olean, imp), none)

/-- The binding that `readImportUsage?` computes from the read `read?` of the importee whose `.olean` is `olean`, with
the `.olean`'s stamp and hash `olean?` if that read hashed it, or `none` if the binding needs that hash and `olean?`
does not hold it. -/
def ImportFact.bindingOf (olean : FilePath) (read? : Option (Option ModuleUsage.Digest × UsageImport))
    (olean? : Option (ModuleUsage.FileStamp × ModuleUsage.Digest)) : Option (Option (FilePath × UsageImport)) :=
  match read? with
  | none => some none
  | some (none, imp) => some (some (olean, imp))
  | some (some keyOlean, imp) => olean?.map fun (_, d) => if keyOlean == d then some (olean, imp) else none

/-- A new record (`ImportFact`) of the read `read?` of the importee whose `.olean` is `olean` from the bytes of
`sidecar` under `stamp`, with what every decision that takes it derives from those (`ImportFact.bindingOf`, the files
with their stamps and their packs, the `.usage` path), and an observation reading of 0
(`observedSince`). -/
public def ImportFact.make (olean : FilePath) (modsys : Bool) (sidecar : FilePath) (stamp : ModuleUsage.FileStamp)
    (read? : Option (Option ModuleUsage.Digest × UsageImport))
    (olean? : Option (ModuleUsage.FileStamp × ModuleUsage.Digest)) : BaseIO ImportFact :=
  return {
    olean, modsys, sidecar, stamp, read?, olean?
    observed := ← ModuleUsage.ObservedAt.new
    files := match olean? with
      | some (s, _) => #[.ofPath sidecar stamp, .ofPath olean s]
      | none => #[.ofPath sidecar stamp]
    binding := ImportFact.bindingOf olean read? olean?
    usageFile := olean.withExtension "usage"
  }

/--
Takes from the build's earlier reads (`BuildContext.usageFacts`) the record (`ImportFact`) of each module of `mods`,
which the decision has not read: one of the importee's `.olean` and kind in `importArts`, each of whose files was seen
with the recorded stamp after the decision started (`observedSince`: in a stat of this pass, or of another check of the
build that came after the decision's start), and whose `.olean` the decision has not hashed. A taken record serves the
binding of its module in the decision (`ContentHashes.facts`), and its `.olean` hash every `contentHash` of that file
(`ContentHashes.taken`). The stamps are read in parallel (`parallelMap`). Returns the snapshot it looked in and how
many records it took.
-/
def bindFacts (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (mods : Array Name) :
    JobM (UsageFacts × Nat) := do
  let snap ← usageFactsSnapshot
  let mut cands := #[]
  for m in mods do
    let some arts := importArts.find? m | continue
    let some olean := arts.olean? | continue
    let some f := snap.importFact? m | continue
    unless f.olean == olean && f.modsys == arts.oleanServer?.isSome do continue
    if f.olean?.isSome then
      if (← hashes.findStamped? olean).isSome then continue
    cands := cands.push (m, f)
  if cands.isEmpty then return (snap, 0)
  -- before the first stat of the pass
  let t ← ModuleUsage.monoNow
  let ok ← parallelMap cands fun (_, f) => observedSince f.observed f.files hashes.t0 t
  let mut took := #[]
  let mut taken := #[]
  for c in cands, b in ok do
    if b then
      took := took.push c
      if let some (_, d) := c.2.olean? then taken := taken.push (c.2.olean, d)
  unless took.isEmpty do
    if ← logsUsageCutoffRecords then
      for (m, _) in took do logVerbose s!"usage cutoff: fact import taken {m}"
    hashes.facts.modify fun all => took.foldl (fun a (m, f) => a.insert m f) all
    hashes.taken.modify fun all => taken.foldl (fun a (p, d) => a.insert p d) all
  return (snap, took.size)

/--
Binds (`readImportUsage?`) each module of `mods` that the decision has not bound so yet (`ContentHashes.imports`), each
with its log and error, which the step that binds the module replays (`importUsage?`). A module inside the workspace
that this build read already, since this Lake last wrote its outputs or records, is bound as that read bound it
(`BuildContext.usageMemo`), with no log, and its `.olean` hash is the one that read took (`ContentHashes.taken`), so
that a key or index entry the decision writes names exactly the bindings it checked. Any other module is bound from
one of two sources: the build's earlier read of it whose files all have their stamps now (`bindFacts`), whose binding
is what `readImportUsage?` computes from the same bytes, with no log; or a read of its sidecars once per decision
(`readImportSidecarsOf?`, `ContentHashes.sidecarReads`), many in parallel (`parallelRuns`). A read of the second kind
that logged nothing, threw nothing and stood for its bytes is published for later decisions (`ImportFact`,
`publishFacts`). A binding of either kind that logged nothing and threw nothing, of a module inside the workspace, is
kept in the memo (`keepMemoBinding`). A binding freezes the importee's view (`freezeUsageView`) as
`readImportUsage?` does, unless the build's snapshot shows the view exists.
-/
def readImports (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (mods : Array Name) : JobM Unit := do
  let start ← stepClock
  let reads := hashes.imports
  let known ← reads.get
  let mods := mods.filter (!known.contains ·)
  if mods.isEmpty then return
  -- the planted defect of the memo's test reads kept copies of some modules (`usageMemoPlant`)
  let importArts ← plantedArts importArts mods
  -- the memo as it is before this pass reads anything: a read is kept only if no write came after this
  let memo ← if usageMemoOn then usageMemoSnapshot else pure {}
  let mut memoed : Array (Name × MemoBinding) := #[]
  let mut unmemoed : Array Name := #[]
  for m in mods do
    if let some b := (memo.bindings.find? m).bind (·.get? MemoBinding) then
      if (importArts.find? m).any fun a => a.olean? == some b.olean && a.oleanServer?.isSome == b.modsys then
        -- as for a fact (`bindFacts`): a decision that hashed the `.olean` itself keeps that hash
        unless b.oleanHash?.isSome && (← hashes.findStamped? b.olean).isSome do
          memoed := memoed.push (m, b)
          continue
    unmemoed := unmemoed.push m
  unless memoed.isEmpty do
    reads.modify fun all => memoed.foldl (fun a (m, b) => a.insert m (#[], .ok b.binding)) all
    hashes.taken.modify fun all => memoed.foldl (init := all) fun a (_, b) =>
      match b.oleanHash? with
      | some d => a.insert b.olean d
      | none => a
    if ← logsUsageCutoffRecords then
      for (m, _) in memoed do logVerbose s!"usage cutoff: memo taken {m}"
  let mods := unmemoed
  if mods.isEmpty then
    if stepTimesOn then noteStepCounts "readImports" start [memoed.size, 0, 0, 0, 0]
    return
  let sidecars ← hashes.sidecarReads.get
  let had ← hashes.facts.get
  let (snap, taken) ← bindFacts hashes importArts (mods.filter fun m => !had.contains m && !sidecars.contains m)
  let afterFacts ← stepClock
  let facts ← hashes.facts.get
  let mut fast : Array (Name × ImportRead) := #[]
  let mut slow : Array Name := #[]
  let mut frozen : Array FilePath := #[]
  for m in mods do
    let some (f, b) := facts[m]?.bind fun f => (f, ·) <$> f.binding
      | slow := slow.push m
    let usageFile := f.usageFile
    if snap.frozen.contains usageFile then
      fast := fast.push (m, (#[], .ok b))
      continue
    let r ← loggedRun do
      discard <| freezeUsageView usageFile f.read?
      return b
    if r.1.isEmpty && r.2 matches .ok _ then frozen := frozen.push usageFile
    fast := fast.push (m, r)
  unless fast.isEmpty do
    reads.modify fun all => fast.foldl (fun a (m, r) => a.insert m r) all
  if usageMemoOn then
    for (m, r) in fast do
      let (#[], .ok b) := r | continue
      let some f := facts[m]? | continue
      keepMemoBinding memo m
        {olean := f.olean, modsys := f.modsys, read? := f.read?, oleanHash? := f.olean?.map (·.2), binding := b}
  let afterFast ← stepClock
  if slow.isEmpty then
    publishFacts { frozen, taken }
    if stepTimesOn then
      noteStepCounts "readImports" start [memoed.size + mods.size, taken, fast.size, 0, 0]
      noteStepCounts "readImports.facts" start [afterFacts - start]
      noteStepCounts "readImports.fast" afterFacts [afterFast - afterFacts]
    return
  let sidecarNs ← IO.mkRef 0
  let bindNs ← IO.mkRef 0
  let runs ← parallelRuns slow fun m => do
    let readStart ← stepClock
    let (read, stamp?, fresh) ← match sidecars[m]? with
      | some (read, stamp?) => pure (read, stamp?, false)
      | none => match facts[m]? with
        | some f => pure (((#[], .ok (some (f.olean, f.read?))) : SidecarRead), some f.stamp, false)
        | none => do
          let r ← loggedRun (readImportSidecarsOf? importArts m)
          pure ((r.1, r.2.map (·.1)), r.2.toOption.bind (·.2), true)
    let bindStart ← stepClock
    let (b, olean?) ← readImportUsage? hashes read
    if stepTimesOn then
      let bindEnd ← IO.monoNanosNow
      sidecarNs.modify (· + (bindStart - readStart))
      bindNs.modify (· + (bindEnd - bindStart))
    return (if fresh then some (read, stamp?) else none, b, olean?, read, stamp?)
  reads.modify fun reads => Id.run do
    let mut reads := reads
    for m in slow, r in runs do
      reads := reads.insert m (r.1, r.2.map (·.2.1))
    return reads
  hashes.sidecarReads.modify fun all => Id.run do
    let mut all := all
    for m in slow, r in runs do
      if let .ok (some read, _) := r.2 then all := all.insert m read
    return all
  let mut imports : Array (Name × ImportFact) := #[]
  let mut read := 0
  for m in slow, r in runs do
    if r.2 matches .ok (some _, _) then read := read + 1
    unless r.1.isEmpty do continue
    let .ok (_, b, olean?, (#[], .ok (some (olean, read?))), stamp?) := r.2 | continue
    let modsys := (importArts.find? m).any (·.oleanServer?.isSome)
    if usageMemoOn then
      -- the `.olean` hash the binding compared, as this decision recorded it, if the binding hashed it
      let oleanHash? ← if read?.any (·.1.isSome) then hashes.find? olean else pure none
      keepMemoBinding memo m {olean, modsys, read?, oleanHash?, binding := b}
    let some stamp := stamp? | continue
    let sidecar := olean.withExtension (if modsys then "usage" else "usekey")
    imports := imports.push (m, ← ImportFact.make olean modsys sidecar stamp read? olean?)
  publishFacts { imports, frozen, taken, read }
  if stepTimesOn then
    noteStepCounts "readImports" start [memoed.size + mods.size, taken, fast.size, slow.size, read]
    noteStepCounts "readImports.facts" start [afterFacts - start]
    noteStepCounts "readImports.fast" afterFacts [afterFast - afterFacts]
    noteStepCounts "readImports.slow" afterFast [(← IO.monoNanosNow) - afterFast, ← sidecarNs.get, ← bindNs.get]

/--
`readImportUsage?` of `m`, read once per decision (`readImports`, `ContentHashes.imports`). Logs what that read logged
the first time the decision binds `m`, and throws its error each time.
-/
def importUsage? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option (FilePath × UsageImport)) := do
  let reads := hashes.imports
  unless (← reads.get).contains m do readImports hashes importArts #[m]
  let some r := (← reads.get)[m]? | return none
  if !r.1.isEmpty && (r.2 matches .ok _) then
    reads.modify (·.insert m (#[], r.2))
  replayRun r

unsafe def sameClosureUnsafe (a b : NameMap ImportArtifacts) : Bool := ptrEq a b

/-- Whether `a` and `b` are one map object: a decision's view describes the closure it was made from, and is made again
for any other. Opaque: compiled code compares the pointers (`sameClosureUnsafe`), and nothing may be proved of it. -/
@[implemented_by sameClosureUnsafe] opaque sameClosure (a b : NameMap ImportArtifacts) : Bool

/-- The decision's view of its closure `importArts` (`ClosureView`): made from `importArts` and the build's cells
(`UsageFacts.cell?`, else `findModule?`) the first time a check of the decision asks, then kept
(`ContentHashes.view`). -/
def ContentHashes.closureView (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) : JobM ClosureView := do
  if let some c ← hashes.view.get then
    if sameClosure c.importArts importArts then return c.view
  let snap ← usageFactsSnapshot
  let mut entries := Array.emptyWithCapacity importArts.size
  let mut keyed := #[]
  let mut modsys := #[]
  for (m, arts) in importArts do
    let cell? := snap.cell? m
    let findable ← match cell? with
      | some c => pure c.findable
      | none => do pure (← findModule? m).isSome
    let keyed? := if arts.oleanServer?.isSome then none else some keyed.size
    entries := entries.push { name := m, arts, cell?, findable, keyed? }
    if arts.oleanServer?.isNone then keyed := keyed.push m else modsys := modsys.push m
  let view := { entries, keyed, modsys }
  hashes.view.set (some { importArts, view })
  return view

/--
The view of `importArts` with the decision's binding of each of its keyed modules (`ClosureView.keyed`, in order,
`ContentHashes.imports`): after `readImports` of them all, the first time a check of the decision asks, then kept
(`ContentHashes.view`). It holds what a snapshot of `ContentHashes.imports` taken then holds; a check takes a binding
through `KeyedBindings.usage?` or `KeyedBindings.now`, which go to the decision's map for one with a log, as a snapshot
of its own would.
-/
def boundKeyed (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) : JobM (ClosureView × KeyedBindings) := do
  let view ← hashes.closureView importArts
  if let some c ← hashes.view.get then
    if let some b := c.bound? then return (view, b)
  readImports hashes importArts view.keyed
  let reads ← hashes.imports.get
  let b : KeyedBindings := { bound := view.keyed.map (reads[·]?) }
  -- the closure view just made or checked is this closure's: `closureView` keeps only the last one it made
  hashes.view.modify (·.map fun c => { c with bound? := some b })
  return (view, b)

/-- The binding of the view's entry `e` in `b` (`none` for a `module` file, which `b` does not hold). -/
@[inline] def KeyedBindings.get? (b : KeyedBindings) (e : ClosureEntry) : Option ImportRead :=
  match e.keyed? with
  | some k => b.bound[k]?.join
  | none => none

/-- `importUsage?` of the view's entry `e`, from its binding in `b` when that binding logged nothing
and threw nothing: `importUsage?` then only returns it, and an entry with no log is never replaced. Otherwise
`importUsage?` itself, which replays the binding's log the first time a step of the decision meets it. -/
@[inline] def KeyedBindings.usage? (b : KeyedBindings) (hashes : ContentHashes) (importArts : NameMap ImportArtifacts)
    (e : ClosureEntry) : JobM (Option (FilePath × UsageImport)) := do
  if let some (log, .ok r) := b.get? e then
    if log.isEmpty then return r
  importUsage? hashes importArts e.name

/-- The binding of the view's entry `e` that a snapshot of `ContentHashes.imports` taken now holds (none:
`(#[], .ok none)`): its binding in `b`, unless that holds a log, which a step may have replayed and dropped since
(`importUsage?`). -/
def KeyedBindings.now (b : KeyedBindings) (hashes : ContentHashes) (e : ClosureEntry) : BaseIO ImportRead := do
  if let some r := b.get? e then
    if r.1.isEmpty then return r
  return (← hashes.imports.get)[e.name]?.getD (#[], .ok none)

/--
`Lean.ModuleUsage.specProviders` of the specialization-cache keys a module looked up (`lookups`, the first components
of `UsageSidecar.specLookups`) over the keys (`UsageImport.specKeys`) of its closure's non-module workspace modules,
which `specKeys? m` gives, or `none` if it gives none for one.
-/
def specProvidersIn (lookups : Array ModuleUsage.Digest) (importArts : NameMap ImportArtifacts)
    (specKeys? : Name → JobM (Option (Array (ModuleUsage.Digest × Name)))) :
    JobM (Option (Array (ModuleUsage.Digest × ModuleUsage.Digest))) := do
  let mut modules : Array (Name × Array (ModuleUsage.Digest × Name)) := #[]
  for (m, arts) in importArts do
    if arts.oleanServer?.isSome then continue
    let some keys ← specKeys? m | return none
    modules := modules.push (m, keys)
  return some (ModuleUsage.specProviders lookups modules)

/--
Whether every key the module looked up in the specialization cache (`UsageSidecar.specLookups`) has the same
providers in its closure as when Lean compiled it: the closure's non-module workspace modules that map the key, each
with the specialization it maps the key to, digested by the function Lean used (`Lean.ModuleUsage.specProviders`).
Each closure module's keys come from its binding (`boundKeyed`, `importUsage?`), which binds them to
the module's current `.olean` in this check's `hashes`. An import that starts providing a key the module missed, stops
providing one it hit, or maps it elsewhere changes which specialization a fresh compile uses, so the module rebuilds. A
module-system module's keys are pinned by `modsysHash`, a toolchain module's by the Lean githash.
-/
def UsageSidecar.specProvidersUnchanged (usage : UsageSidecar) (hashes : ContentHashes)
    (importArts : NameMap ImportArtifacts) : JobM Bool := do
  if usage.specLookups.isEmpty then return true
  let (view, bound) ← boundKeyed hashes importArts
  let mut modules : Array (Name × Array (ModuleUsage.Digest × Name)) := #[]
  for e in view.entries do
    if e.keyed?.isNone then continue
    let some (_, imp) ← bound.usage? hashes importArts e | return false
    modules := modules.push (e.name, imp.specKeys)
  return ModuleUsage.specProviders (usage.specLookups.map (·.1)) modules == usage.specLookups

/-- The direct workspace imports of the module, sorted by `Name.quickLt`, each once. -/
def directModules (presetup : ModulePreSetup) : Array Name :=
  presetup.directImports.filterMap (·.module?) |>.map (·.name) |>.qsort Name.quickLt |>.eraseReps

/--
The direct workspace imports of a module that is not a `module` file (`ModulePreSetup.isModule`), through which the
build's cells reach every workspace module of its closure as `mkModuleSetup` gives it with the usage cutoff on
(`fetchNonModuleImportArts`): the `roots?` of `untrustedClosureModule?` for that closure. `none` for a `module` file,
whose closure follows the kinds of its imports.
-/
public def memoRoots? (presetup : ModulePreSetup) : Option (Array Module) :=
  if presetup.isModule then none else some (presetup.directImports.filterMap (·.module?))

/--
The digest `closureHash` folds from the recorded `closure` digest of each direct workspace import, which
`closure? m` gives, with its name, or `none` if it gives none for one.
-/
def foldClosureHash (presetup : ModulePreSetup) (closure? : Name → JobM (Option ModuleUsage.Digest)) :
    JobM (Option ModuleUsage.Digest) := do
  let mods := directModules presetup
  let mut e := ({} : ModuleUsage.Enc).nat mods.size
  for m in mods do
    let some closure ← closure? m | return none
    e := e.name m |>.digest closure
  return some e.finish

/--
A digest of the recorded `closure` digest of each direct workspace import, with its name, or `none`
if `importUsage?` accepts nothing for one, or, given `importedClosures?` (`UsageSidecar.importedClosures`), if one's
`closure` is not the one the compile imported. A module's closure is its direct imports plus their closures; a direct
toolchain import is pinned by the source text and the Lean githash (local trace). A module is replayed only if this
digest is unchanged and every edge of its closure is current (`closureEdgesCurrent`), so every workspace module's
recorded closure digest is its current closure, and this digest covers the importer's whole closure. Without
`importedClosures?` it is computed once per decision (`ContentHashes.closure`). The direct imports are read in
parallel (`readImports`).
-/
def closureHash (hashes : ContentHashes) (presetup : ModulePreSetup)
    (importArts : NameMap ImportArtifacts)
    (importedClosures? : Option (NameMap ModuleUsage.Digest) := none) :
    JobM (Option ModuleUsage.Digest) := do
  let memo? := if importedClosures?.isNone then some hashes.closure else none
  if let some memo := memo? then
    if let some closure ← memo.get then return closure
  readImports hashes importArts (directModules presetup)
  let closure ← foldClosureHash presetup fun m => do
    let some (_, imp) ← importUsage? hashes importArts m | return none
    -- Lean records no closure for a `module` file it imports, whose bytes `modsysHash` pins (`modsysBefore`)
    if let some imported := importedClosures? then
      unless (importArts.find? m).any (·.oleanServer?.isSome) do
        unless imported.find? m == some imp.closure do return none
    return some imp.closure
  if let some memo := memo? then memo.set (some closure)
  return closure

/--
A direct workspace import whose closure now is not the one the module's compile imported, as the module's key records
it (`UsekeySidecar.importer`, `UsageImport.importedClosures`), with its current closure (`none` if `importUsage?`
accepts nothing for it), looked for only among the imports whose `.usekey` changed after `usekeyFile`, the
module's own; `none` if each of those has the closure the compile imported. The key's `closure` folds the imported
closures (`Module.writeUsekey`), so such an import shows that the closure `closureHash` folds now is not
the key's: the verdict that reads every direct import would compile too. A root module that imports every module of a
workspace finds it among the few imports a round rebuilt, where `closureHash` reads every direct import. The
imports' stamps are read in parallel (`parallelRuns`); an import whose `.usekey` cannot be stamped is read.
-/
def changedDirectImport? (hashes : ContentHashes) (presetup : ModulePreSetup) (importArts : NameMap ImportArtifacts)
    (key : UsekeySidecar) (usekeyFile : FilePath) : JobM (Option (Name × Option ModuleUsage.Digest)) := do
  let some own ← UsagePack.sidecarStamp usekeyFile | return none
  let mods := directModules presetup
  let runs ← parallelRuns mods fun m => do
    let some arts := importArts.find? m | return false
    -- a `module` file has no `.usekey`, and the compile records no closure for it (`closureHash`)
    if arts.oleanServer?.isSome then return false
    let some olean := arts.olean? | return false
    let some s ← UsagePack.usekeyStamp (olean.withExtension "usekey") | return true
    return s.mtimeSec > own.mtimeSec || (s.mtimeSec == own.mtimeSec && s.mtimeNsec > own.mtimeNsec)
  for m in mods, r in runs do
    unless (← replayRun r) do continue
    let current := (← importUsage? hashes importArts m).map (·.2.closure)
    let recorded := key.importedClosure? m
    if current.isNone || current != recorded then
      return some (m, current)
  return none

/-- Whether `m`, a module of a closure, is a workspace module (`findModule?`): its cell's answer in `snap`
(`ModuleCell.findable`), which a build computes once per module, or else `findModule?`. -/
def closureFindable (snap : UsageFacts) (m : Name) : JobM Bool := do
  if let some c := snap.cell? m then return c.findable
  return (← findModule? m).isSome

/--
The binding of closure module `m` in the decision (`importUsage?`, reading it if the decision has not), with whether
the build's memo holds it (`BuildContext.usageMemo`), or `none` if that read logged anything or threw: a check that
takes a binding without walking the closure meets no log, so such a module is left to the walk
(`untrustedClosureModule?`), which replays it.
-/
def quietBinding? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option (Option (FilePath × UsageImport) × Bool)) := do
  -- a module the walk would not meet is bound by none of its checks
  let some arts := importArts.find? m | return none
  readImports hashes importArts #[m]
  let some (log, r) := (← hashes.imports.get)[m]? | return none
  unless log.isEmpty do return none
  let .ok b := r | return none
  let kept := ((← usageMemoSnapshot).bindings.find? m).bind (·.get? MemoBinding)
    |>.any (some ·.olean == arts.olean?)
  return some (b, kept)

/--
The verdict on the closure of `root` (`ClosureVerdict`), a module of the decision's closure `importArts`, as the build's
memo has it for its current generation (`BuildContext.usageMemo`), or else made now: from the cells of the modules it
reaches (`ModuleCell`: their imports that are workspace modules, whether each is a `module` file and findable), each
verdict from those of its imports, and the binding of each import inside the root package's directory
(`memoInWorkspace?`) that is not a `module` file and is findable, from the memo or read now in the decision
(`quietBinding?`). The modules outside that directory are listed, not bound: each check binds them itself. A verdict
made from bindings the memo holds, and from verdicts so made, is kept for the generation, so that each module's
verdict is made once per generation; one that took a binding the memo does not hold (a read that raced a write) holds
for this decision only. `none` if a module the closure reaches has no cell, or a binding logged or threw.
-/
def closureVerdict? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (snap : UsageFacts)
    (root : Module) : JobM (Option ClosureVerdict) := do
  let memo ← usageMemoSnapshot
  let generation := memo.generation
  -- each verdict with whether it was made from what the memo holds
  let known (made : Std.HashMap Name (ClosureVerdict × Bool)) (m : Name) : Option (ClosureVerdict × Bool) := Id.run do
    if let some v := made[m]? then return some v
    let some v := (memo.verdicts.find? m).bind (·.get? ClosureVerdict) | return none
    return if v.generation == generation then some (v, true) else none
  let mut made : Std.HashMap Name (ClosureVerdict × Bool) := {}
  if let some (v, _) := known made root.name then return some v
  let some rootCell := snap.cell? root.name | return none
  -- a walk of the modules without a verdict, each after its imports
  let mut stack : Array (Module × Array Module × Nat) := #[(root, rootCell.children, 0)]
  let mut onStack : Std.HashSet Name := ({} : Std.HashSet Name).insert root.name
  while h : 0 < stack.size do
    let (mod, children, i) := stack[stack.size - 1]'(by omega)
    if h' : i < children.size then
      stack := stack.set! (stack.size - 1) (mod, children, i + 1)
      let child := children[i]
      if (known made child.name).isSome || onStack.contains child.name then continue
      let some cell := snap.cell? child.name | return none
      stack := stack.push (child, cell.children, 0)
      onStack := onStack.insert child.name
      continue
    stack := stack.pop
    onStack := onStack.erase mod.name
    let mut untrusted := false
    let mut backed := true
    let mut outside : Array Name := #[]
    for child in children do
      let some (v, vBacked) := known made child.name | return none
      untrusted := untrusted || v.untrusted
      backed := backed && vBacked
      outside := v.outside.foldl (fun o m => if o.contains m then o else o.push m) outside
      if ← memoInWorkspace? child.name then
        if untrusted then continue
        let some cell := snap.cell? child.name | return none
        unless cell.allArts.oleanServer?.isNone && cell.findable do continue
        let some (binding, kept) ← quietBinding? hashes importArts child.name | return none
        backed := backed && kept
        if binding.isNone then untrusted := true
      else if !outside.contains child.name then
        outside := outside.push child.name
    let v : ClosureVerdict := {generation, untrusted, outside}
    made := made.insert mod.name (v, backed)
    if backed then
      (← getBuildContext).usageMemo.atomically <| modify fun s =>
        if s.generation == generation then {s with verdicts := s.verdicts.insert mod.name (Dynamic.mk v)} else s
  return made[root.name]?.map (·.1)

/--
`untrustedClosureModule?` from the build's memo (`BuildContext.usageMemo`), for a non-`module` module whose direct
workspace imports are `roots`, so that its closure (`importArts`) is exactly the modules they reach: `some none` if no
module of it is untrusted, from each root's binding and closure verdict (`closureVerdict?`), and the binding in the
decision of each module outside the workspace; `none` if they show an untrusted module, or cannot tell, and the walk
must find the first one.
-/
def untrustedClosureFromMemo? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (roots : Array Module) :
    JobM (Option (Option Name)) := do
  let snap ← usageFactsSnapshot
  let mut outside : Array Name := #[]
  for root in roots do
    let some cell := snap.cell? root.name | return none
    unless importArts.contains root.name do return none
    if ← memoInWorkspace? root.name then
      if cell.allArts.oleanServer?.isNone && cell.findable then
        let some (binding, _) ← quietBinding? hashes importArts root.name | return none
        if binding.isNone then return none
    else if !outside.contains root.name then
      outside := outside.push root.name
    let some v ← closureVerdict? hashes importArts snap root | return none
    if v.untrusted then return none
    outside := v.outside.foldl (fun o m => if o.contains m then o else o.push m) outside
  for m in outside do
    let some arts := importArts.find? m | return none
    unless arts.oleanServer?.isNone && (← closureFindable snap m) do continue
    let some (binding, _) ← quietBinding? hashes importArts m | return none
    if binding.isNone then return none
  return some none

/--
The first workspace module of the closure (`importArts`; module-system files aside, which `modsysHash` pins) whose
`.usage` importers do not trust (`importUsage?`): one without a usage key that binds its `.usage` to its current
`.olean`. With `roots?`, the direct workspace imports of a non-`module` module whose closure `importArts` is, the
build's memo may show that there is none (`untrustedClosureFromMemo?`) without a walk of the closure. Otherwise, or if
there is one, the closure's modules are read in parallel and walked from the decision's view (`boundKeyed`).
-/
def untrustedClosureModule? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts)
    (roots? : Option (Array Module) := none) : JobM (Option Name) := do
  if usageMemoOn then
    if let some roots := roots? then
      if let some none ← untrustedClosureFromMemo? hashes importArts roots then return none
  let (view, bound) ← boundKeyed hashes importArts
  for e in view.entries do
    if e.keyed?.isNone then continue
    unless e.findable do continue
    if (← bound.usage? hashes importArts e).isNone then return some e.name
  return none

/--
The closure state `Module.writeUsekey` must find unchanged after the compile: the `modsysHash` of the closure
(`modsysBefore`), and whether any workspace module of the closure is untrusted — without a key binding its
`.usage` to its `.olean` (`untrustedClosureModule?`, from the build's memo with `roots?`). A compile reads these at its
start; `writeUsekey` writes a key only when they still hold, because another workspace can change a shared dependency
while the module compiles. With `decision?`, the module's decision before the compile (`Module.skipOrBuild`), the
`modsysHash` is taken from the files it read, which were read earlier, so the comparison is stricter. The untrusted
module is read now: a dependency's key can change between the decision and the compile. Counted in
`BuildContext.usageCutoffInFlight` while it runs (`countedInFlight`). `who`, the module whose compile it is, names the
steps it times (`timedStep`).
-/
public def usekeyBefore (importArts : NameMap ImportArtifacts) (decision? : Option ContentHashes := none)
    (who : Name := .anonymous) (roots? : Option (Array Module) := none) :
    JobM (ModuleUsage.Digest × Option Name) := countedInFlight do
  let hashes ← ContentHashes.new
  let modsys ← timedStep who "ub.modsys" <| modsysHash (decision?.getD hashes) importArts
  return (modsys, ← timedStep who "ub.untrusted" <| untrustedClosureModule? hashes importArts roots?)

/--
Whether every edge of the closure is current: for every module `x` of the closure that is not a module-system file
(`ClosureView.keyed`) and every direct import `y` of `x` recorded with a closure (`UsageImport.importedClosures`),
`y`'s current `closure`, read through `importUsage?`, is the one `x`'s compile imported. `closureHash`
reads only the direct imports' records of their closures, and such a record names the closures its compile read:
another workspace can rewrite a shared dependency after this build compiled an intermediate module, which then
still records the dependency's old closure. With every edge current, every recorded closure describes the current
files. A module-system file imports only module-system files, whose bytes `modsysHash` pins, so no edge into a keyed
module starts at one. An `x` whose `y` is a toolchain module or a module-system file, or has no digests, records no
closure for it, or one pinned as above: only `y`s of the closure are compared, and one `importUsage?` accepts nothing
for fails the check. The closure's modules are bound in two passes, its keyed modules
(`boundKeyed`) and then its module-system files (`readImports`), each in parallel; a binding's log is replayed when
the walk first meets the module, as before.
-/
def closureEdgesCurrent (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) : JobM Bool := do
  let (view, bound) ← boundKeyed hashes importArts
  readImports hashes importArts view.modsys
  let reads ← hashes.imports.get
  for e in view.entries do
    if e.keyed?.isNone then continue
    let some (_, imp) ← bound.usage? hashes importArts e | return false
    for (y, recorded) in imp.importedClosures do
      -- an importee bound to an `.olean` is one of the closure
      if let some (log, .ok (some (_, cur))) := reads[y]? then
        if log.isEmpty then
          unless cur.closure == recorded do return false
          continue
      unless importArts.contains y do continue
      let some (_, cur) ← importUsage? hashes importArts y | return false
      unless cur.closure == recorded do return false
  return true

/--
Whether every workspace module of the closure (`importArts`) carried digests when Lean compiled the
module (`UsageSidecar.digested`). A `.usage` records only imported constants that have digests:
without this, a module compiled against an `.olean` without digests (built with the cutoff off, or
rewritten by `lean -o` without `--usage`, which leaves the old sidecars beside it) would be replayed
without checking what it uses from that module. A toolchain module is pinned by the Lean githash in
the local trace instead.
-/
def UsageSidecar.coversClosure (usage : UsageSidecar) (importArts : NameMap ImportArtifacts) : Bool :=
  Id.run do
    -- both in `Name.quickLt` order: one walk of `digested`
    let ds := usage.digested
    let mut i := 0
    for (m, _) in importArts do
      while h : i < ds.size do
        if Name.quickLt ds[i].1 m then i := i + 1 else break
      unless ds[i]?.any (·.1 == m) do return false
    return true

/-- A copy of the module name `n` that shares no object with it, for a name read from a compacted region that is freed
later. A module name has only string components (`modToFilePath`). -/
def copyName : Name → Name
  | .str p s => .str (copyName p) s.toSlice.copy
  | .num p k => .num (copyName p) k
  | .anonymous => .anonymous

/-- Frees `regions`, then returns `a`, which must not refer into them. Taking `a` makes callers compute it first. -/
@[noinline] def freeRegionsThen (regions : Array CompactedRegion) (a : α) : IO α := do
  for r in regions do unsafe CompactedRegion.free r
  return a

/--
The kernel constant names of the module whose `.olean` parts `load` reads, as name hashes (`Name.hash` of
`ModuleData.constNames` of the last part, the private level), and its direct imports, or `none`, with a warning, if
the parts cannot be read.
-/
def readKernelProvides (load : IO (Array (Lean.ModuleData × CompactedRegion))) :
    JobM (Option (Array UInt64 × Array Name)) := do
  match (← go.toBaseIO) with
  | .ok r => return some r
  | .error e =>
    logWarning s!"usage cutoff: {e}"
    return none
where
  go : IO (Array UInt64 × Array Name) := do
    let parts ← load
    -- built by `push` into new arrays: `Array.map` of an empty array returns that array, which is in a region
    let names := parts.back?.elim #[] (·.1.constNames)
    let hashes := names.foldl (·.push ·.hash) (Array.mkEmpty names.size)
    let imports := (parts[0]?.elim #[] (·.1.imports)).foldl (·.push <| copyName ·.module) #[]
    freeRegionsThen (parts.map (·.2)) (hashes, imports)

/-- A filter of the hashes of `claims` (`UsageSidecar.kernelDisjoint`): the bit `h &&& mask` of its bytes is set for
each claimed hash `h`, at least 32 bits per claim and at most `2 ^ 32` bits, so that most constants that are not claimed
are told apart by one bit instead of a lookup, and the low 32 bits of a hash (`UsageImport.kernelLows`) select the same
bit as the whole hash. -/
def claimFilter (claims : Std.HashMap UInt64 (Array Name)) : ByteArray × UInt64 := Id.run do
  let bits := min (2 ^ 32) (max 512 (32 * claims.size).nextPowerOfTwo)
  let mut b := ByteArray.emptyWithCapacity (bits / 8)
  for _ in [0:bits / 8] do
    b := b.push 0
  let mask := (bits - 1).toUInt64
  for (h, _) in claims do
    let i := ((h &&& mask) >>> 3).toNat
    b := b.set! i (b.get! i ||| ((1 : UInt8) <<< (h &&& 7).toUInt8))
  return (b, mask)

/-- Whether the claim filter `f` (`claimFilter`) may hold hash `h`: `false` only if no claim has it. -/
@[inline] def claimFilterMayHave (f : ByteArray × UInt64) (h : UInt64) : Bool :=
  f.1.get! ((h &&& f.2) >>> 3).toNat &&& ((1 : UInt8) <<< (h &&& 7).toUInt8) != 0

/-- Whether module `k`, bound to `imp`, declares a kernel constant that another module claims (`kernelDisjoint`'s
`clash`): the claim filter (`claimFilter`) tests the low bits of each constant's hash (`UsageImport.kernelLows`), and
only a constant it may hold is looked up. -/
def declaresClaimed (filter : ByteArray × UInt64) (claims : Std.HashMap UInt64 (Array Name)) (k : Name)
    (imp : UsageImport) : Bool := Id.run do
  let lows := imp.kernelLows.get
  for i in [0:lows.size] do
    if claimFilterMayHave filter lows[i]!.toUInt64 then
      if let some n := imp.provides.1[i]? then
        if claims[n.hash]?.any (·.any (· != k)) then return true
  return false

/-- Whether toolchain module `t`'s walk is complete in `p` (`KernelProviders.complete`): it was read without a failure
and each of its imports is no workspace module (`findable`) and complete; `memo` holds the answers so far. -/
partial def toolchainCompleteIn (p : KernelProviders) (findable : NameSet) (memo : Std.HashMap Name Bool)
    (t : Name) : Bool × Std.HashMap Name Bool :=
  if p.complete.contains t then (true, memo) else
  match memo[t]? with
  | some b => (b, memo)
  | none =>
    match p.toolchain.find? t with
    | some (some (_, imports)) =>
      let (b, memo) := imports.foldl (init := (true, memo.insert t false)) fun (b, memo) i =>
        if !b then (b, memo)
        else if findable.contains i then (false, memo)
        else toolchainCompleteIn p findable memo i
      (b, memo.insert t b)
    | _ => (false, memo.insert t false)

/-- Marks complete (`KernelProviders.complete`) each module of `seen`, the toolchain modules a walk of
`UsageSidecar.kernelDisjoint` read without a failure, whose walk is complete (`toolchainCompleteIn`). -/
def markToolchainComplete (seen : NameSet) : JobM Unit := do
  let kp := (← getBuildContext).kernelProviders
  let p ← kp.atomically get
  let mut todo : Array Name := #[]
  for t in seen do
    unless p.complete.contains t do todo := todo.push t
  if todo.isEmpty then return
  let mut findable : NameSet := {}
  for t in todo do
    let some (some (_, imports)) := p.toolchain.find? t | continue
    for i in imports do
      if (← findModule? i).isSome then findable := findable.insert i
  let memo := todo.foldl (init := ({} : Std.HashMap Name Bool)) fun memo t =>
    (toolchainCompleteIn p findable memo t).2
  let done := todo.filter (memo[·]? == some true)
  unless done.isEmpty do
    kp.atomically (modify fun s => { s with complete := done.foldl (init := s.complete) (·.insert · ()) })

/--
Whether no closure module whose provides changed (`changed`, each with its `provides` as `importUsage?` binds them)
declares a kernel constant that another module of the compile declares too, unless the compile depended on that
module's copy (`used` lists the name under it, as `Lean.ModuleUsage.moduleUsed` lists every declarer of each duplicate
the import saw). For such a name a fresh compile fails at the import (`throwAlreadyImported`) or at the module's own
declaration, or keeps a copy the compile did not depend on (`subsumesInfo`). The other declarers are every other
workspace module of the closure (`importArts`), the compiled module itself (`UsageSidecar.provides`) and every
toolchain module a fresh compile imports: those its direct imports and the workspace modules' (their
`ModuleInput.imports`) name outside the workspace, and their imports (`ModuleData.imports`), transitively, as a
non-`module` file imports every module its imports reach. Lean finds such a module's `.olean` in the workspace's
library directories (`getLeanPath`, which Lake passes as `LEAN_PATH`) and then its own (`Lean.initSearchPath`), and
reads its parts as an import does (`Lean.readModuleDataPartsOfFile`). A non-`module` file's kernel constants come from
its `provides`, which its `.usekey` holds and binds to its `.olean` (`importUsage?`); a `module` file's and a
toolchain module's from
the private part of their `.olean`, pinned by `modsysHash` and by the Lean githash. A module that starts to declare a
name has changed provides unless it is a toolchain module, a `module` file or the compiled module, so every new
duplicate has a declarer this checks.

Names are compared by `Name.hash`, so a hash collision only rebuilds. The `.olean` reads assume the data layout of
the Lean that Lake was built with, so with another Lean, or if a read fails, the check fails. A `module` file's kernel
constants are kept per build and module state, a toolchain module's per build (`BuildContext.kernelProviders`), so a
later check does not read them again. The check reads those maps once, takes their mutex again for each module they
lack, and, when no other duplicate decided it, once more at the end, to read the build's index of the toolchain
modules' kernel constants by hash (`KernelProviders.toolchainIndex`), in which it looks up each claimed constant: every
check of the build takes the mutex, and a module's entry only ever holds what some read of it gave. A closure module's
outside imports come from its cell (`ModuleCell.outside`) when the build has one. The walk is skipped when every
toolchain module it starts from is complete (`KernelProviders.complete`, `markToolchainComplete`): such a walk reads
nothing, logs nothing and fails nowhere, so it can decide only through a claimed constant in the index, and the walk
runs if one is there. The workspace modules' reads' logs and errors are replayed in closure order before any duplicate
decides the check, as a serial check meets them.
-/
def UsageSidecar.kernelDisjoint (usage : UsageSidecar) (presetup : ModulePreSetup) (hashes : ContentHashes)
    (importArts : NameMap ImportArtifacts) (changed : Array (Name × UsageImport)) :
    JobM Bool := do
  unless (← getLeanInstall).githash == Lean.githash do return false
  -- each kernel constant a changed module declares whose other copies the compile did not depend on, as its hash,
  -- with the changed modules that declare it, and whether the compiled module declares one of them itself
  let mut claims : Std.HashMap UInt64 (Array Name) := {}
  let mut clashes := false
  for (m, imp) in changed do
    let declared := (usage.used.binSearch (m, #[]) (Name.quickLt ·.1 ·.1)).elim #[] (·.2)
    for n in imp.provides.1 do
      if (declared.binSearch (n, default) (Name.quickLt ·.1 ·.1)).isSome then continue
      if usage.provides.1.binSearchContains n Name.quickLt then clashes := true
      claims := claims.alter n.hash fun ms? => some ((ms?.getD #[]).push m)
  -- whether module `k` declaring the constant with hash `h` duplicates a claimed constant: most constants of the
  -- closure and the toolchain are claimed by none, which the filter tells without a lookup
  let filter := claimFilter claims
  let clash (k : Name) (h : UInt64) : Bool := claimFilterMayHave filter h && claims[h]?.any (·.any (· != k))
  let outside (r : Array Name) (i : ModuleImport) := if i.module?.isNone then r.push i.module else r
  let kp := (← getBuildContext).kernelProviders
  let providers ← kp.atomically get
  let (view, known) ← boundKeyed hashes importArts
  let snap ← getBuildStoreSnapshot
  -- the digest of a `module` file's state, from its `.olean` parts' hashes
  let partsDigest (hash : FilePath → JobM ModuleUsage.Digest) (parts : Array FilePath) : JobM ModuleUsage.Digest := do
    let mut e : ModuleUsage.Enc := {}
    for p in parts do
      e := e.digest (← hash p)
    return e.finish
  -- whether a `module` file's kernel constants duplicate a claimed one, or `none` if they cannot be read or the parts no
  -- longer have the bytes the check hashed
  let modsysClash (x : Name × ModuleUsage.Digest × Array FilePath) : JobM (Option Bool) := do
    let (m, d, parts) := x
    let cached ← match providers.modsys.find? (m, d) with
      | some hs => pure (some hs)
      | none => kp.atomically (return (← get).modsys.find? (m, d))
    let hs ← match cached with
      | some hs => pure hs
      | none =>
        let some (hs, _) ← readKernelProvides (readModuleDataParts parts) | return none
        -- the read opens the parts again: another workspace's build may have replaced them since the check hashed them
        unless (← partsDigest stampedDigest parts) == d do return none
        kp.atomically (modify fun s => { s with modsys := s.modsys.insert (m, d) hs })
        pure hs
    return some (hs.any (clash m))
  -- Each workspace module of the closure, in order: the toolchain modules it imports, from its cell if the build has
  -- one; whether its kernel constants duplicate a claimed one, or, for a `module` file, the digest of its state and its
  -- `.olean` parts, whose constants are read next. A module without a binding, or a `module` file without its
  -- private part, fails the check.
  let mut toolchain := presetup.directImports.foldl outside #[]
  let mut modsys := #[]
  for e in view.entries do
    let imports? ← match e.cell? with
      | some c => pure (if c.findable then some c.outside else none)
      | none => do
        let some mod ← findModule? e.name | pure none
        pure (some ((← (← fetchFrom snap mod.input).await).imports.foldl outside #[]))
    let some imports := imports? | continue
    match e.keyed? with
    | none =>
      if e.arts.oleanPrivate?.isNone then return false
      let parts := e.arts.oleanParts false
      modsys := modsys.push (e.name, ← partsDigest (contentHash hashes) parts, parts)
    | some _ =>
      let some (_, imp) ← replayRun (← known.now hashes e) | return false
      clashes := clashes || declaresClaimed filter claims e.name imp
    toolchain := toolchain ++ imports
  for r in ← parallelRuns modsys modsysClash do
    let some c ← replayRun r | return false
    clashes := clashes || c
  -- A walk from toolchain modules that are all `complete` reads nothing, logs nothing and fails nowhere, and its modules
  -- are all in the index: it decides only through the index, and only if a claimed constant is there.
  if toolchain.all providers.complete.contains then
    if clashes then return false
    let index := (← kp.atomically get).toolchainIndex
    unless claims.toArray.any fun (h, _) => (index.find? h).any (!·.isEmpty) do return true
  let searchPath := (← getLeanPath) ++ [← getLeanLibDir]
  let mut seen : NameSet := {}
  let mut providers := providers
  while h : 0 < toolchain.size do
    let m := toolchain.back
    toolchain := toolchain.pop
    if seen.contains m || importArts.contains m then continue
    seen := seen.insert m
    let mut cached := providers.toolchain.find? m
    if cached.isNone then
      providers ← kp.atomically get
      cached := providers.toolchain.find? m
    let read? ← match cached with
      | some read? => pure read?
      | none =>
        let read? ← match ← Lean.SearchPath.findWithExt searchPath "olean" m with
          | some olean => readKernelProvides (readModuleDataPartsOfFile olean)
          | none => pure none
        kp.atomically (modify fun s => { s with
          toolchain := s.toolchain.insert m read?
          toolchainIndex := (read?.elim #[] (·.1)).foldl (init := s.toolchainIndex) fun ix h =>
            ix.insert h (((ix.find? h).getD #[]).push m) })
        pure read?
    let some (_, imports) := read? | return false
    toolchain := toolchain ++ imports
  markToolchainComplete seen
  -- A toolchain module the walk read declares a claimed constant: every claimer is a module of the closure, which the
  -- walk skips, so any such declarer clashes. The walk's modules are all in the index, with their kernel constants.
  unless clashes do
    let index := (← kp.atomically get).toolchainIndex
    for (h, _) in claims do
      if (index.find? h).any (·.any seen.contains) then
        clashes := true
        break
  return !clashes

/--
The module's `.resolved` record at the sidecar path `file` (Lean writes it next to its `.usage`,
`Lean.ModuleUsage.encodeResolved`; Lake packs it, `Lake.UsagePack`), if
its bytes have the digest the `.usage` records (`UsageSidecar.resolvedDigest`, `Lean.ModuleUsage.Digest.ofBytes`) and
decode (`Lean.ModuleUsage.ResolvedTable.decode?`): `none` if it is missing, has other bytes, does not decode or is in a
pack that cannot be read as one. Fails if a file exists but cannot be read. Only a check that needs the recorded names
reads it (`UsageSidecar.resolvedUnchanged`).
-/
def readResolvedSidecar (usage : UsageSidecar) (file : FilePath) : IO (Option ModuleUsage.ResolvedTable) := do
  match (← UsagePack.readSidecar file) with
  | .found bytes digest _ =>
    if digest != usage.resolvedDigest then return none
    return (ModuleUsage.ResolvedTable.decode? bytes).toOption
  | _ => return none

/--
Whether every name whose defining module the compile looked up, used or referred to (the module's `.resolved` sidecar
at `resolvedFile?`, `readResolvedSidecar`; a check that needs it fails without one) still resolves to the same module,
with the same kinds, as when Lean compiled it, no closure module gained a kernel constant another declares
(`UsageSidecar.kernelDisjoint`), and no closure module that changed gives one of those names a non-local attribute.
Each workspace module of the closure whose provides digest (`UsageImport.providesDigest`, which `importUsage?` binds
to its current `.olean`) differs from the one the compile imported (`UsageSidecar.digested`) must still provide each
name the resolver
mapped to it with the recorded kinds, and none of the other names (`Lean.ModuleUsage.ResolvedTable.providerUnchanged`),
and none of those names may be in its `indirect`: a fresh compile that records an extra module use of such a name
(`Lean.recordExtraModUseFromDecl`, which looks the name up first) also records that module. A module the compile
recorded as an extra use is not asked: its `.olean` is pinned (`UsekeySidecar.extra`), so its provides digest is
unchanged. A module whose provides digest is unchanged is not asked about any name, and the sidecar is read only once
one is not. If the compile read the resolver's whole map (`UsageSidecar.resolvedAll`), no such module may exist.

This decides without restating how the resolver ranks providers (`Environment.getModuleIdxFor?`), which differs
between toolchains. It relies on one property, which every such resolver has: for a resolver that picks a winner
among a name's providers (each a module with a kind, kernel constant or compiled name) by a fixed priority of the
provider alone, here import order (pinned by `closureHash`) and kind, dropping a non-winner cannot change the winner.
The resolvers: first provider in import order, kernel constants of a module before its compiled names (this
branch's `getModuleIdxFor?`, whose `const2ModIdx` `finalizeImport` fills first provider first); compiled names first
for code-generator-shaped names, then import order (`isCodegenName` and `getModuleIdxFor?` at 434ce3c398); and the
lowest module index among kernel and compiled providers (`getModuleIdxFor?` at 4693098fec). A gained provider, a lost
winner or a winner that changed kinds fails the check. A non-winner may still provide a name as a kernel constant
alone if the compile depended on its copy (`used` lists the name under it, as `moduleUsed` lists each kernel
declarer, and `Module.usageVerdict` checks that copy's digest): the module provided the name then as a kernel
constant, possibly also as a compiled name, and keeping or dropping a non-winner's provider cannot change the winner.
A module-system module's provides are pinned by `modsysHash`, a toolchain module's by the Lean githash.
-/
def UsageSidecar.resolvedUnchanged (usage : UsageSidecar) (presetup : ModulePreSetup)
    (resolvedFile? : Option FilePath) (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) : JobM Bool := do
  let (view, bound) ← boundKeyed hashes importArts
  let mut changed := #[]
  let mut table? : Option ModuleUsage.ResolvedTable := none
  -- `digested` is in `Name.quickLt` order, as the closure is: one walk of it
  let ds := usage.digested
  let mut i := 0
  for e in view.entries do
    if e.keyed?.isNone then continue
    unless e.findable do continue
    let m := e.name
    while h : i < ds.size do
      if Name.quickLt ds[i].1 m then i := i + 1 else break
    let some (_, recorded) := ds[i]?.filter (·.1 == m) | return false
    let some (_, imp) ← bound.usage? hashes importArts e | return false
    if imp.providesDigest == recorded then continue
    if usage.resolvedAll then return false
    if table?.isNone then
      table? ← match resolvedFile? with
        | some resolvedFile => readResolvedSidecar usage resolvedFile
        | none => pure none
    let some table := table? | return false
    let declared := (usage.used.binSearch (m, #[]) (Name.quickLt ·.1 ·.1)).elim #[] (·.2.map (·.1))
    unless table.providerUnchanged m imp.providedIds.get declared do return false
    if imp.indirectIds.get.any table.entries.contains then return false
    changed := changed.push (m, imp)
  if changed.isEmpty then return true
  usage.kernelDisjoint presetup hashes importArts changed

/--
What `Module.writeUsekey` made of a compile of this process whose outputs the usage index records next
(`Module.indexUsage`): the hash of the key's bytes (`Hash.ofByteArray`), the name of the compile's usage-index entry
(`usageIndexName` of those bytes: the hash of the key without its `input`), and the `.usage` as it parsed it for the
key (`parseUsageBytes` with `forKey`: what the pre-filter reads is there), with the digest of its bytes (the key's
`usage`). The index takes them instead of reading and parsing the key and the `.usage` again, once it has checked
that the key in the module's pack has that hash.
-/
structure KeptKey where
  keyHash : Hash
  indexName : Hash
  usageDigest : ModuleUsage.Digest
  usage : UsageSidecar

/--
The keys this process's compiles made (`KeptKey`), by module: an entry is removed when the usage index takes its
compact record (`compactUsageToWrite?`), and all are dropped once `maxKeptKeys` wait, so that compiles whose outputs no
index takes cannot keep their records for the whole build.
-/
builtin_initialize keptKeys : Std.Mutex (Std.HashMap Name KeptKey) ← Std.Mutex.new {}

/-- How many entries `keptKeys` holds at most. -/
def maxKeptKeys : Nat := 64

/-- The name of the usage-index entry (`usageIndexName`) of module `m`'s compile in this process, if
`Module.writeUsekey` made its key and the key's bytes have the hash `keyHash` (`KeptKey`). -/
public def keptIndexName? (m : Name) (keyHash : Hash) : BaseIO (Option Hash) := do
  let k? ← keptKeys.atomically (return (← get)[m]?)
  return k?.bind fun k => if k.keyHash == keyHash then some k.indexName else none

/-- `none`, for `Module.writeUsekey`, after logging why `mod` gets no key under `LAKE_USAGE_CUTOFF_TRACE` with verbose
output, in the form of the decision lines (`usage cutoff: key M: none: REASON`): a module without a key compiles
whenever it is stale, so a refusal nobody sees turns the cutoff off for it and every module above it. -/
def refuseUsekey (mod : Module) (why : String) : JobM (Option ByteArray) := do
  if ← logsUsageCutoffRecords then logVerbose s!"usage cutoff: key {mod.name}: none: {why}"
  return none

/-- `LAKE_USAGE_FORKEY_CHECK=1`: `Module.writeUsekey` also parses each `.usage` it was given whole
(`UsageSidecar.parse?`) and counts, in the step times (`noteStepCounts`, step `usage.forKey`), whether what it reads of
the key-only parse (`UsageLayout.decodeForKey?`) is the same and whether it differs, and, as the check's control, how
many key-only parses have a row of `used` and how many of those the check tells from the same parse without its last
row. -/
builtin_initialize checkForKey : Bool ← return (← IO.getEnv "LAKE_USAGE_FORKEY_CHECK") == some "1"

/-- Whether `b` holds the bytes of `pat` from `k` on. -/
def bytesAt (b pat : ByteArray) (k : Nat) : Bool := go 0
where
  go (i : Nat) : Bool :=
    if h : i < pat.size then UsageLayout.byteAt b (k + i) == pat[i] && go (i + 1) else true
  termination_by pat.size - i

/-- The last position in `b` from which it holds the bytes of `pat`, if there is one. -/
def lastBytes? (b pat : ByteArray) : Option Nat :=
  if pat.size > b.size then none else go (b.size - pat.size + 1)
where
  go : Nat → Option Nat
    | 0 => none
    | k + 1 => if bytesAt b pat k then some k else go k

/-- Whether the parts of `a` and `b` that `Module.writeUsekey` and the usage index's pre-filter read are the same
(`checkForKey`): the importer fields, the closures and digests, and what the pre-filter reads
(`UsageSidecar.toPrefilter`). -/
def sameForKey (a b : UsageSidecar) : Bool :=
  a.importerJson.compress == b.importerJson.compress &&
  a.noskip == b.noskip && a.used == b.used && a.specLookups == b.specLookups &&
  a.digested == b.digested && a.extra == b.extra &&
  a.importedClosures.toList == b.importedClosures.toList &&
  a.importedDigests.toList == b.importedDigests.toList

/--
Makes the module's `.usekey` from the `.usage` Lean just wrote, and returns its bytes, which the caller packs with the
`.usage` and the `.resolved` (`Lake.UsagePack`, `Module.packUsageRecords`): the digest of the `.usage` bytes, the
module's local trace hash, the hash of its `.olean`, the `modsysHash` of its closure, the `closureHash` of its direct
imports, for each workspace `extra` module, the hash of its `.olean` and its current `moduleDigest`, and the `.usage`
fields its importers read (`UsageSidecar.importerJson`). Each `.olean` hash is of its bytes (`contentHash`).

The key must describe what the compile read, and another workspace can rebuild a shared dependency while the module
compiles. So every direct import's `closure` and every `extra` module's `moduleDigest`, read now through
`importUsage?`, must be what the compile imported (`UsageSidecar.importedClosures`, which Lean computed from the
`.olean` files it loaded, and `importedDigests`, which it read from them), and the closure's module-system files must
have the bytes they had before the compile (`modsysBefore`).
Makes no key (`none`) if not, or if the `.usage` does not cover the closure (`UsageSidecar.coversClosure`) or is missing,
or if `importUsage?` accepts nothing for a direct import or a workspace `extra` module, so the module is never
skipped. A module compiled while a workspace module of its closure is untrusted — without a key binding its fields
to its `.olean` (`untrustedClosureModule?`, which covers the direct imports and the `extra` modules) — gets no key,
and it compiles the next time it is stale: the untrusted module's `.usage` need not describe the `.olean` the compile
read. That check is read twice: `untrustedBefore?` is its result as the compile started, and it is run again here.
Another workspace can rebuild that dependency while this module compiles, so a module untrusted when the compile read
it can have an ordinary key by the time the compile ends; the key is made only when neither the state the compile read
nor the state now has an untrusted closure module. The key also records `inputHash?`, the input hash of the compile,
so that a build that later keeps these outputs for another input can name the compile that made them
(`queueRemoteAlias`). With `keepParsed`, it keeps what the usage index reads of the compile, the key's hash and entry
name and the `.usage` it parsed (`KeptKey`), so that the index does not read and parse them again (`Module.indexUsage`).
`usageBytes?` supplies the exact bytes already checked against the service's digest. The key
requires matching source stamps from before the source was hashed and after the compile
(`sourceKeyMetadata?`), even if the old bytes were restored.
With `roots?` (`memoRoots?`), the check for an untrusted closure module may come from the build's memo
(`untrustedClosureModule?`). Counted in `BuildContext.usageCutoffInFlight` while it runs (`countedInFlight`).
-/
public def Module.writeUsekey (mod : Module) (presetup : ModulePreSetup)
    (importArts : NameMap ImportArtifacts) (modsysBefore : ModuleUsage.Digest) (untrustedBefore? : Option Name)
    (oleanDigest? : Option ModuleUsage.Digest := none) (inputHash? : Option Hash := none)
    (keepParsed := false) (usageBytes? : Option ByteArray := none) (roots? : Option (Array Module) := none) :
    JobM (Option ByteArray) := countedInFlight do
  let some stamp := presetup.srcStamp?
    | refuseUsekey mod "its source has no identity stamp from before it was hashed"
  let some mdata ← sourceKeyMetadata? presetup.srcFile
    | refuseUsekey mod "its source is not a regular file"
  unless sourceStampIdentity mdata == stamp do
    return ← refuseUsekey mod "its source's identity changed while it compiled"
  let read := match usageBytes? with
    | some bytes => parseUsageBytes mod.usageFile bytes (ModuleUsage.Digest.ofBytes bytes) (forKey := true)
    | none => readOwnUsage mod.usageFile (forKey := true)
  if stepTimesOn then
    if let some bytes := usageBytes? then
      noteStepCounts "usage.fields" (← stepClock) (UsageLayout.memberSizes bytes)
  let some (usage, usageDigest) ← timedStep mod.name "wk.parse" read
    | refuseUsekey mod "its .usage cannot be read"
  if checkForKey then
    if let some bytes := usageBytes? then
      if let .ok (some full) := UsageSidecar.parse? bytes then
        let same := sameForKey full usage
        -- the control: the check must see a parse that lost one row of `used`
        let caught := !usage.used.isEmpty && !sameForKey full {usage with used := usage.used.pop}
        noteStepCounts "usage.forKey" (← stepClock)
          [if same then 1 else 0, if same then 0 else 1, if usage.used.isEmpty then 0 else 1, if caught then 1 else 0]
  unless usage.coversClosure importArts do
    return ← refuseUsekey mod "a workspace module of its closure had no digests when it compiled"
  let hashes ← ContentHashes.new
  let modsys ← timedStep mod.name "wk.modsys" <| modsysHash hashes importArts
  unless modsys == modsysBefore do
    return ← refuseUsekey mod "a module-system file of its closure changed while it compiled"
  -- No key if the compile read an untrusted closure module (without a key binding its fields to its `.olean`):
  -- `untrustedBefore?` is that check as the compile started, rechecked here, since another workspace can give that
  -- dependency an ordinary key while this module compiles.
  if let some m := untrustedBefore? then
    return ← refuseUsekey mod s!"{m}, of its closure, had no usage key when it started to compile"
  if let some m ← timedStep mod.name "wk.untrusted" <| untrustedClosureModule? hashes importArts roots? then
    return ← refuseUsekey mod s!"{m}, of its closure, has no usage key that binds its records to its .olean"
  let some closure ← timedStep mod.name "wk.closure" <|
      closureHash hashes presetup importArts (importedClosures? := some usage.importedClosures)
    | refuseUsekey mod "a direct import's closure is not the one it compiled against"
  let mut extra := #[]
  for m in usage.extra do
    if (← findModule? m).isNone then continue
    let some (olean, imp) ← importUsage? hashes importArts m
      | return ← refuseUsekey mod s!"{m}, a module it used beyond its closure, has no usage key"
    unless usage.importedDigests.find? m == some imp.moduleDigest do
      return ← refuseUsekey mod s!"{m}, a module it used beyond its closure, changed while it compiled"
    extra := extra.push <|
      Json.arr #[ModuleUsage.nameToJson m, toJson (← contentHash hashes olean), toJson imp.moduleDigest]
  let fields : List (String × Json) := [
    ("version", usekeyVersion),
    ("usage", toJson usageDigest),
    ("local", toJson presetup.localTrace.hash.hex),
    ("olean", toJson (← oleanDigest?.getDM (contentHash hashes mod.oleanFile))),
    ("modsys", toJson modsys),
    ("closure", toJson closure),
    ("extra", Json.arr extra),
    ("importer", usage.importerJson)
  ]
  let key := Json.mkObj <| fields ++ (inputHash?.map fun h => ("input", toJson h.hex)).toList
  let keyText := key.compress
  let bytes := keyText.toUTF8
  if keepParsed then
    let keyHash := Hash.ofByteArray bytes
    -- `usageIndexName` of `bytes`, the hash of the key without its `input`: the compressed key is its members in key
    -- order, so it is the key's text without the member `"input":"HEX"`, which never comes first
    let indexName := match inputHash? with
      | none => keyHash
      | some h =>
        let member := s!",\"input\":\"{h.hex}\"".toUTF8
        let without? := (lastBytes? bytes member).bind fun k =>
          String.fromUTF8? (bytes.extract 0 k ++ bytes.extract (k + member.size) bytes.size)
        match without? with
        | some text => Hash.ofString text
        | none => Hash.ofString (Json.mkObj fields).compress
    -- a few entries at most: `Module.indexUsage` takes each one after the module's build, unless the build fails or
    -- does not cache; an entry no build takes is dropped at the next insert past `maxKeptKeys`
    keptKeys.atomically <| modify fun m =>
      (if m.size ≥ maxKeptKeys then {} else m).insert mod.name {keyHash, indexName, usageDigest, usage}
  return some bytes

/-- What a stale module's usage records say about it (`Module.usageVerdict`). -/
public inductive UsageVerdict
  /-- Nothing the module used changed meaning, and every module of its closure has a trusted usage record: its
  compile is skipped. -/
  | upToDate
  /--
  Something the module used changed meaning, or its records cannot say that nothing did: it compiles.
  -/
  | compile (reason : String)

/-- The files a usage verdict (`Module.usageVerdict`) reads: a module's own, or a cached compile's. -/
public structure UsageFiles where
  usekey : FilePath
  usage : FilePath
  olean : FilePath
  resolved? : Option FilePath

/-- The module's own `.usekey`, `.usage`, `.resolved`, and `.olean`, in its build directory. -/
public def Module.usageFiles (mod : Module) : UsageFiles :=
  {usekey := mod.usekeyFile, usage := mod.usageFile, olean := mod.oleanFile, resolved? := some mod.resolvedFile}

/-- At most three of `names`, for a reason. -/
def sealedReadsText (names : Array Name) : String :=
  ", ".intercalate (names.extract 0 3 |>.map toString).toList ++ (if names.size > 3 then ", ..." else "")

/--
Why an importer of a workspace module may run code that read imported data past the seal, from `imp?`, the record of
that module which the importer's decision binds (`importUsage?`, which binds it to the module's selected `.olean`): the
record names a reader past the seal (`UsageImport.sealedReads`), does not list every read (`sealedReadsComplete`
false), or there is none (`importUsage?` accepts no record of the module: none, an unreadable one, one of another format
version, or one bound to another `.olean`), so nothing shows that it read none, and the importer fails closed. The answer
therefore has the binding's precision. A record marked `noskip` for a heartbeat exhaustion, or for digests it could not
compute, still lists every name the compile read. A pure function of its input, so that the decision's inputs stay
explicit.
-/
def sealedReadsReason? (imp? : Option UsageImport) : Option String :=
  let unshown := "so nothing shows that it read no imported data past the seal"
  match imp? with
  | none => some s!"has no current usage record, {unshown}"
  | some imp =>
    if !imp.sealedReads.isEmpty then some s!"read imported data past the seal ({sealedReadsText imp.sealedReads})"
    else if !imp.sealedReadsComplete then some s!"has a usage record that may miss a read, {unshown}"
    else none

/--
Decides a stale module from its usage records. `upToDate` if nothing the module used changed meaning since Lean
wrote its `.usage`: its `.usekey` (read first) was written from its current `.usage` (`UsekeySidecar.usage`) and
`.olean`, its `.usage` covers its closure (`importArts`, `UsageSidecar.coversClosure`), its local inputs are
unchanged, no module-system module in its closure changed (`modsysHash`), its closure is unchanged (`closureHash`,
with every edge of it current: `closureEdgesCurrent`), every constant it used from a workspace module has the same
digest in that module's `own` (which its key binds to its current `.olean`, `importUsage?`), every workspace `extra`
module has the same `.olean` hash and `moduleDigest`, every name whose defining module it looked up, used or
referred to resolves as before (`UsageSidecar.resolvedUnchanged`), every specialization-cache key it looked up has
the same providers (`UsageSidecar.specProvidersUnchanged`), and every workspace module of its closure has a usage key
that binds its records to its `.olean` (`untrustedClosureModule?`). Every `.olean` hash is of the file's bytes
(`contentHash`), never read from a `.hash`
file.

Recorded reads of kernel data and extension entries must also agree: by declaration, by module,
by namespace, over an extension's closure, or by instance class. Missing v15/v17 fields or unavailable provider
records cannot keep a module.
By-name observations and all-constant observations also compare the provider's exact, non-Merkle `ownTheorems`
rows beside semantic own: a theorem's kernel data with proof binder names, infos and metadata, and each declaration's
own-table entries but its compiled code, as importers load them. A by-name observation of a name the module's `used`
digests cover holds its exact row alone (`ModuleUsage.exactReadDigest`), which this check accepts beside the whole
row; the two never agree.
A header observation compares ordered direct imports and flags and the constant/extra-name array
order, independently of ordinary constant folds. A selected unvouched provider (including a
reference-bearing entry) cannot justify a cutoff keep; ordinary unchanged-trace/cache reuse remains.

Otherwise the module compiles, with the first reason found: the machinery it used while elaborating changed (an
`extra` module: its tactics, macros, elaborators, simp lemmas or instances), its closure changed, a name whose
defining module it looked up, used or referred to may resolve to another module now, a constant it used changed
meaning, the providers of a specialization-cache key it looked up changed, a module of its closure has no trusted
usage record, or its records cannot show these unchanged. The cheaper checks come first; `resolvedUnchanged` can tell
only for an unchanged closure.

The records are `files`: by default the module's own, in its build directory; the usage index's lookup
(`Module.restoreFromUsageIndex?`) decides a cached compile of the module the same way. Every file is read in
`hashes`, the module's decision (`ContentHashes`). With `roots?` (`memoRoots?`), the check for an untrusted closure
module may come from the build's memo (`untrustedClosureModule?`). Counted in `BuildContext.usageCutoffInFlight` while
it runs (`countedInFlight`).
-/
def Module.usageVerdictCore (mod : Module) (presetup : ModulePreSetup)
    (importArts : NameMap ImportArtifacts) (hashes : ContentHashes) (files : UsageFiles := mod.usageFiles)
    (roots? : Option (Array Module) := none) :
    JobM UsageVerdict := countedInFlight do
  -- Code of the closure can read imported data past the seal, which no usage record covers (`Module.sealBreach?`)
  if let some (m, s) := presetup.sealBreach? then
    return .compile
      s!"{m}, of its closure, can read imported data past the seal ({m} reaches {s} through `import all`)"
  let some key ← readUsageSidecar UsekeySidecar usekeyVersion files.usekey
    | return .compile "it has no usage key"
  -- The checks that need only the key come first: they all lead to `compile`, and a module whose closure changed (a
  -- library's root, which imports every module) then never parses its `.usage`.
  if key.localHash != presetup.localTrace.hash then return .compile "its local inputs changed"
  unless (← contentHash hashes files.olean) == key.olean do
    return .compile "its usage record describes another .olean"
  unless (← modsysHash hashes importArts) == key.modsys do
    return .compile "a module-system file of its closure changed"
  if let some changed ← changedDirectImport? hashes presetup importArts key files.usekey then
    hashes.changedImport.set (some changed)
    return .compile "its import closure changed, so a name it looked up, used or referred to may resolve elsewhere"
  let some closure ← closureHash hashes presetup importArts
    | return .compile "a direct import has no usage record that shows its closure"
  unless closure == key.closure do
    return .compile "its import closure changed, so a name it looked up, used or referred to may resolve elsewhere"
  let some (usage, _) ← readOwnUsage files.usage (expected? := key.usage)
    | return .compile "its usage record is missing or is not the one its key was written from"
  if usage.noskip then return .compile "its usage record may be incomplete"
  -- A compile that named a reader past the seal cannot be kept, nor any importer of it (`sealedReadsReason?`)
  unless usage.sealedReads.isEmpty do
    return .compile s!"its compile read imported data past the seal ({sealedReadsText usage.sealedReads})"
  unless usage.coversClosure importArts do
    return .compile "a module of its closure had no usage digests when it was compiled"
  for m in usage.extra do
    if (← findModule? m).isNone then continue
    let some (oleanHash, digest) := key.extra.find? m
      | return .compile s!"its usage key does not record {m}, whose machinery it used"
    let some (olean, imp) ← importUsage? hashes importArts m
      | return .compile s!"{m}, whose machinery it used, has no current usage record"
    unless (← contentHash hashes olean) == oleanHash && imp.moduleDigest == digest do
      return .compile s!"{m}, whose machinery it used, changed"
  unless (← closureEdgesCurrent hashes importArts) do
    return .compile "an import's closure changed after a module of its closure was compiled"
  unless (← usage.resolvedUnchanged presetup files.resolved? hashes importArts) do
    return .compile "a name it looked up, used or referred to may now resolve to another module"
  -- A module outside the workspace is a toolchain module, pinned by the Lean githash in `localTrace`.
  let ws ← getWorkspace
  let snap ← usageFactsSnapshot
  -- a module of the closure is a workspace module as its cell says; any other is one if the workspace finds it
  let inWorkspace (m : Name) : JobM Bool :=
    if importArts.contains m then closureFindable snap m else return (ws.findModule? m).isSome
  let readUsage? (m : Name) := importUsage? hashes importArts m
  -- the closure's workspace modules, each through the record this decision binds for it
  for (m, _) in importArts do
    unless ← inWorkspace m do continue
    if let some why := sealedReadsReason? ((← readUsage? m).map (·.2)) then
      return .compile s!"{m}, of its closure, {why}"
  for (m, n, recorded) in usage.found do
    unless ← inWorkspace m do continue
    let some (_, imp) ← readUsage? m
      | return .compile s!"{m}, whose declaration {n} it read by name, has no current usage record"
    let exact := (imp.ownTheorems.binSearch (n, ⟨0, 0⟩) ModuleUsage.nameDigestLt).map (·.2)
    let whole := (imp.own.find? n).map (ModuleUsage.kernelReadDigest · exact)
    unless (whole.any (·.vouchedEq recorded)) || (exact.map ModuleUsage.exactReadDigest).any (·.vouchedEq recorded) do
      return .compile s!"a declaration it read by name, {n}, changed"
  for (m, recorded) in usage.readHeaders do
    unless ← inWorkspace m do continue
    let some (_, imp) ← readUsage? m
      | return .compile s!"{m}, whose header it read, has no current usage record"
    unless imp.headerDigest.vouchedEq recorded do
      return .compile s!"the ordered header of {m} that it read changed"
  for (ext, m, n, recorded) in usage.readDecls do
    unless ← inWorkspace m do continue
    let some (_, imp) ← readUsage? m
      | return .compile s!"{m}, whose {ext} entry of {n} it read, has no current usage record"
    let current := (imp.extDecls.binSearch (ext, n, ⟨0, 0⟩) ModuleUsage.twoNameDigestLt).map (·.2.2)
      |>.getD ModuleUsage.absentEntryDigest
    unless current.vouchedEq recorded do
      return .compile s!"the {ext} entry of {n} that it read changed"
  for (ext, m, recorded) in usage.readModules do
    unless ← inWorkspace m do continue
    let some (_, imp) ← readUsage? m
      | return .compile s!"{m}, whose {ext} entries it read, has no current usage record"
    let current := (imp.extMods.find? (·.1 == ext)).map (·.2) |>.getD ModuleUsage.absentEntryDigest
    unless current.vouchedEq recorded do
      return .compile s!"the {ext} entries of {m} that it read changed"
  if usage.foundAll.isSome || !usage.readStates.isEmpty || !usage.readScopes.isEmpty ||
      !usage.readInstances.isEmpty then
    -- This facet is the same first-discovery, dependencies-before-importer order as Lean's
    -- importModulesCore, restricted to workspace modules. NameMap order is not import order.
    let ordered ← (← mod.transImports.fetch).await
    let mut current : Array (Name × UsageImport) := #[]
    let mut seen : NameSet := {}
    for dep in ordered do
      unless importArts.contains dep.name do continue
      unless ← inWorkspace dep.name do continue
      let some (_, imp) ← readUsage? dep.name
        | return .compile s!"{dep.name}, whose imported data it read, has no current usage record"
      current := current.push (dep.name, imp)
      seen := seen.insert dep.name
    for (m, _) in importArts do
      if (← inWorkspace m) && !seen.contains m then
        return .compile s!"the import order of {m}, whose imported data it read, is unavailable"
    let digest := ModuleUsage.readClosureDigest
    if let some recorded := usage.foundAll then
      unless (digest (current.map fun (m, imp) =>
          (m, ModuleUsage.kernelModuleReadDigest imp.moduleDigest imp.ownTheorems))).vouchedEq recorded do
        return .compile "it read every imported declaration, and a module of its closure changed"
    let stateRows := ModuleUsage.addKeyedRows current (·.extMods) id <|
      usage.readStates.foldl (fun rows (ext, _) => rows.insert ext #[]) {}
    for (ext, recorded) in usage.readStates do
      let now := digest (stateRows.getD ext #[])
      unless now.vouchedEq recorded do
        return .compile s!"the {ext} entries of its closure changed"
    let scopeRows := ModuleUsage.addKeyedRows current (·.extScopes) (fun (e, n, d) => ((e, n), d)) <|
      usage.readScopes.foldl (fun rows (ext, ns, _) => rows.insert (ext, ns) #[]) {}
    for (ext, ns, recorded) in usage.readScopes do
      unless (digest (scopeRows.getD (ext, ns) #[])).vouchedEq recorded do
        return .compile s!"the {ext} entries of namespace {ns} in its closure changed"
    let instRows := ModuleUsage.addKeyedRows current (·.extInsts) id <|
      usage.readInstances.foldl (fun rows (cls, _) => rows.insert cls #[]) {}
    for (cls, recorded) in usage.readInstances do
      let now := digest (instRows.getD cls #[])
      unless now.vouchedEq recorded do
        return .compile s!"the instances of {cls} in its closure changed"
  readImports hashes importArts <| ← usage.used.filterMapM fun (m, _) => do
    return if ← inWorkspace m then some m else none
  for (m, consts) in usage.used do
    unless ← inWorkspace m do continue
    let some (_, imp) ← importUsage? hashes importArts m
      | return .compile s!"{m}, whose constants it used, has no current usage record"
    for (c, d) in consts do
      unless imp.own.find? c == some d do return .compile s!"a constant it used, {c}, changed meaning"
  unless (← usage.specProvidersUnchanged hashes importArts) do
    return .compile "a specialization-cache key it looked up has other providers"
  if let some m ← untrustedClosureModule? hashes importArts roots? then
    return .compile s!"{m}, of its closure, has no usage key that binds its records to its .olean"
  return .upToDate

/-- Checks all recorded imported reads and logs the verdict, including every compile reason,
under LAKE_USAGE_CUTOFF_TRACE with verbose output. -/
public def Module.usageVerdict (mod : Module) (presetup : ModulePreSetup)
    (importArts : NameMap ImportArtifacts) (hashes : ContentHashes) (files : UsageFiles := mod.usageFiles)
    (roots? : Option (Array Module) := none) :
    JobM UsageVerdict := do
  let verdict ← mod.usageVerdictCore presetup importArts hashes files roots?
  if ← logsUsageCutoffRecords then
    let result := match verdict with
      | .compile reason => s!"compile: {reason}"
      | .upToDate => "upToDate"
    logVerbose s!"usage cutoff: decision {mod.name}: {result}"
  return verdict

/--
What the usage index's pre-filter (`usagePrefilter`) reads of a cached compile's `.usage`: `noskip`, the names of
the `digested` modules, `used`, `extra` and `specLookups`, each as the `.usage` has it (`UsageSidecar`), in its order.
The usage index keeps it for each compile it records in a compact file (`PrefilterUsage.encode`), so that a lookup
decodes it instead of parsing the whole `.usage`, whose JSON costs the pre-filter most of its time.
-/
structure PrefilterUsage where
  noskip : Bool
  digested : Array Name
  used : Array (Name × Array (Name × ModuleUsage.Digest))
  extra : Array Name
  specLookups : Array (ModuleUsage.Digest × ModuleUsage.Digest)

/-- The parts of a `.usage` the usage index's pre-filter reads (`PrefilterUsage`). -/
def UsageSidecar.toPrefilter (u : UsageSidecar) : PrefilterUsage :=
  { noskip := u.noskip, digested := u.digested.map (·.1), used := u.used, extra := u.extra,
    specLookups := u.specLookups }

/-- `UsageSidecar.coversClosure`, from the names of the `digested` modules, in the `.usage`'s order. -/
def PrefilterUsage.coversClosure (usage : PrefilterUsage) (importArts : NameMap ImportArtifacts) : Bool :=
  Id.run do
    for (m, _) in importArts do
      unless (usage.digested.binSearch m Name.quickLt).isSome do return false
    return true

namespace PrefilterUsage

/-- The first bytes of a compact usage record (`encode`): `LKUP` and its format version, 2. `decode?` also reads
format 1, which has no header (`Header`). -/
def magic : ByteArray := "LKUP\x02".toUTF8

/-- The hash of the names of a record's `digested` modules, in its order (`Header`). -/
def digestedHash (ns : Array Name) : UInt64 := ns.foldl (init := 7) fun h n => mixHash h (hash n)

/-- The hash of a used module's name and of its constants' names, in the record's order (`Header`). -/
def usedKey (m : Name) (cs : Array (Name × ModuleUsage.Digest)) : UInt64 × UInt64 :=
  (hash m, cs.foldl (init := 11) fun h (c, _) => mixHash h (hash c))

/-- `digestsHash` of a used module's constants, one constant further: its digest, or `none` if the module does not
have the constant. -/
@[inline] def mixDigest (h : UInt64) : Option ModuleUsage.Digest → UInt64
  | some d => mixHash (mixHash h d.hi) d.lo
  | none => mixHash h 0x9e3779b97f4a7c15

/-- Where `digestsHash` starts. -/
def digestsSeed : UInt64 := 13

/-- The hash of the digests a record holds for a used module's constants, in its order (`Header`). -/
def digestsHash (cs : Array (Name × ModuleUsage.Digest)) : UInt64 :=
  cs.foldl (init := digestsSeed) fun h (_, d) => mixDigest h (some d)

/--
The header of a compact record of format 2 (`encode`): `noskip`, the hash of the `digested` names (`digestedHash`), and
per used module the hash of its name and constant names (`usedKey`) and of the constants' digests (`digestsHash`). A
lookup compares it with what its pre-filter found current for earlier candidates (`UsageMemo`, `headerRejects`)
before it reads anything else of the candidate. Equal values hash equal, so a header that differs from them shows a
record the pre-filter would reject.
-/
structure Header where
  noskip : Bool
  digested : UInt64
  used : Array (UInt64 × UInt64 × UInt64)

@[inline] def putU64 (b : ByteArray) (v : UInt64) : ByteArray :=
  b.push v.toUInt8 |>.push (v >>> 8).toUInt8 |>.push (v >>> 16).toUInt8 |>.push (v >>> 24).toUInt8
    |>.push (v >>> 32).toUInt8 |>.push (v >>> 40).toUInt8 |>.push (v >>> 48).toUInt8 |>.push (v >>> 56).toUInt8

@[inline] def putNat (b : ByteArray) (n : Nat) : ByteArray := putU64 b n.toUInt64

@[inline] def putDigest (b : ByteArray) (d : ModuleUsage.Digest) : ByteArray := putU64 (putU64 b d.hi) d.lo

/-- The names of a record, each once, a name's prefix before it: `ids` maps a name to its index from 1 (0 is the
anonymous name), and `table` holds, per name in index order, its prefix's index, then `0` and a string component's
length and UTF-8 bytes, or `1` and a number component. -/
structure NameTable where
  table : ByteArray := .empty
  count : Nat := 0
  ids : Std.HashMap Name Nat := {}

/-- `n`'s index in `s`, adding it and its prefixes, or `none` if a number component does not fit 64 bits. -/
partial def NameTable.intern (s : NameTable) : Name → Option (Nat × NameTable)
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
The compact record of `u`, a `.usage` whose bytes have the digest `usage` (`ModuleUsage.Digest.ofBytes`), which
`decode?` reads back: `magic`, `usage`, `noskip`, the header's other fields (`Header`: the `digested` hash, then a
count and per used module its three hashes), the name table (`NameTable`), then `digested`, `used`, `extra` and
`specLookups`, each a count and its elements, names by their index. Every number is 64 bits, least significant byte
first. `none` if a name has a number component that does not fit 64 bits.
-/
def encode (u : PrefilterUsage) (usage : ModuleUsage.Digest) : Option ByteArray := do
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

abbrev Dec := ReaderT ByteArray (StateT Nat (Except Unit))

@[inline] def byte : Dec UInt8 := do
  let bs ← read
  let i ← get
  if h : i < bs.size then set (i + 1); return bs[i] else throw ()

def u64 : Dec UInt64 := do
  let bs ← read
  let i ← get
  unless i + 8 ≤ bs.size do throw ()
  set (i + 8)
  let b (k : Nat) : UInt64 := (bs.get! (i + k)).toUInt64
  return b 0 ||| b 1 <<< 8 ||| b 2 <<< 16 ||| b 3 <<< 24 ||| b 4 <<< 32 ||| b 5 <<< 40 ||| b 6 <<< 48 |||
    b 7 <<< 56

@[inline] def nat : Dec Nat := (·.toNat) <$> u64

@[inline] def digest : Dec ModuleUsage.Digest := return ⟨← u64, ← u64⟩

/-- A count of elements each at least `width` bytes long, which the rest of the record can hold. -/
def count (width : Nat) : Dec Nat := do
  let n ← nat
  unless n * width ≤ (← read).size - (← get) do throw ()
  return n

/-- A record's first fields: whether it has a header (format 2, `magic`; format 1 has none), the digest of the
`.usage` it was made from, and `noskip`. -/
def start : Dec (Bool × ModuleUsage.Digest × Bool) := do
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
def header (noskip : Bool) : Dec Header := do
  let digested ← u64
  let mut used : Array (UInt64 × UInt64 × UInt64) := #[]
  for _ in [0:← count 24] do used := used.push (← u64, ← u64, ← u64)
  return { noskip, digested, used }

/-- Whether `bytes` start with `magic`, as a record of the current format does. -/
def isCurrent (bytes : ByteArray) : Bool :=
  decide (magic.size ≤ bytes.size) && (List.range magic.size).all fun i => bytes.get! i == magic.get! i

def decoder : Dec (ModuleUsage.Digest × PrefilterUsage) := do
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
def decode? (bytes : ByteArray) : Option (ModuleUsage.Digest × PrefilterUsage) :=
  match (decoder.run bytes).run' 0 with
  | .ok r => some r
  | .error _ => none

/-- The header (`Header`) of the record of format 2 at `file`, read without the rest of the file; `none` for a record
of format 1, or a file that cannot be read or does not start with a whole header. -/
def readHeader? (file : FilePath) : BaseIO (Option Header) := do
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

/--
The compact record at `compactFile` (`compactUsageToWrite?`) if it decodes and was made from a `.usage` with the
digest `usage`, the one the compile's key records: the only record any reader takes. With `current`, only a record of
the current format (`PrefilterUsage.isCurrent`). `none` otherwise.
-/
def readCompactUsage? (compactFile : FilePath) (usage : ModuleUsage.Digest) (current := false) :
    BaseIO (Option PrefilterUsage) := do
  let .ok bytes ← (IO.FS.readBinFile compactFile).toBaseIO | return none
  if current && !PrefilterUsage.isCurrent bytes then return none
  let some (from_, record) := PrefilterUsage.decode? bytes | return none
  return if from_ == usage then some record else none

/--
Whether the usage index has a compact record a reader takes (`readCompactUsage?`) at `compactFile` for the compile
whose `.usekey` is at `usekeyFile`, in the current format: one that decodes and was made from the `.usage` that key
names. An unusable one (e.g., a file a crash left empty after its rename, or one damaged since) is never read, and
one of format 1 has no header for a lookup to compare (`headerRejects`), so the index writes either again
(`Module.indexUsage`). Every compile and every hit asks, and a fresh compile has no record, so it answers that
before it reads the key, and it reads the key without the build's shared sidecar cache (`readUsageSidecar`), whose
insert under one mutex the question would otherwise add to each of them.
-/
public def hasCompactUsage (compactFile usekeyFile : FilePath) : BaseIO Bool := do
  unless (← compactFile.pathExists) do return false
  let .ok (some bytes) ← (UsagePack.readSidecarBytes? usekeyFile).toBaseIO | return false
  let .ok (some key) := parseUsageSidecar.parse UsekeySidecar usekeyVersion bytes | return false
  return (← readCompactUsage? compactFile key.usage (current := true)).isSome

/--
The compact record (`PrefilterUsage.encode`) of the `.usage` at the sidecar path `usageFile` (`Lake.UsagePack`) that
`Module.indexUsage` writes beside its usage index entry, or `none` when the index has a usable one at `compactFile` for
the compile whose `.usekey` is at `usekeyFile` (`hasCompactUsage`), or the `.usage` cannot be read or parsed, or has
another format version (the record is then never read in its place). With `kept?`, module `m` and the hash of that
key's bytes, the record is made from the `.usage` this process's compile of `m` parsed when it made that key
(`KeptKey`, which it removes), without reading the `.usage` again, if the key it made has that hash.
-/
public def compactUsageToWrite? (compactFile usekeyFile usageFile : FilePath)
    (kept? : Option (Name × Hash) := none) : BaseIO (Option ByteArray) := do
  if let some (m, keyHash) := kept? then
    if let some k ← keptKeys.atomically (modifyGet fun s => (s[m]?, s.erase m)) then
      if k.keyHash == keyHash then
        if (← hasCompactUsage compactFile usekeyFile) then return none
        return k.usage.toPrefilter.encode k.usageDigest
  let .ok (some bytes) ← (UsagePack.readSidecarBytes? usageFile).toBaseIO | return none
  let usage := ModuleUsage.Digest.ofBytes bytes
  if (← hasCompactUsage compactFile usekeyFile) then return none
  let some parsed := (UsageSidecar.parse? bytes).toOption.join | return none
  return parsed.toPrefilter.encode usage

/--
Reads what the usage index's pre-filter (`usagePrefilter`) reads of a cached compile's `.usage`: from the compile's
compact record at `compactFile` (`compactUsageToWrite?`), if it decodes and was made from a `.usage` with the digest
`usage`, the one the compile's key records (`readCompactUsage?`); else from the `.usage` at `usageFile`, without
checking its digest. Both give the same values while the cached `.usage` has the bytes its key names; the check that
decides (`Module.usageVerdict`) reads it by that digest. `none` if neither can be read, or the `.usage` cannot be parsed
or has another format version.
-/
def readCandidateUsage? (compactFile usageFile : FilePath) (usage : ModuleUsage.Digest) :
    BaseIO (Option PrefilterUsage) := do
  if let some record ← readCompactUsage? compactFile usage then return some record
  let .ok (some bytes) ← (UsagePack.readSidecarBytes? usageFile).toBaseIO | return none
  let .ok (some u) := UsageSidecar.parse? bytes | return none
  return some u.toPrefilter

/-- How far a cached compile got in the usage index's pre-filter (`usagePrefilter`). -/
public inductive UsagePrefilter
  /-- Rejected on its `.usekey`, before its `.usage` was read. -/
  | key
  /-- Rejected after its `.usage` was read. -/
  | usage
  /-- Passed, with the hash of the `.olean` its `.usekey` records (`UsekeySidecar.olean`). -/
  | passed (olean : ModuleUsage.Digest)

/--
What one usage-index lookup's pre-filter (`usagePrefilter`) found of the module's current imports, to which the
lookup compares later candidates' record headers (`PrefilterUsage.Header`, `headerRejects`): the hashes of the
records' `digested` names that do not cover the closure, and per hash of a used workspace module's name and constant
names (`PrefilterUsage.usedKey`), the hash of those constants' current digests (`PrefilterUsage.digestsHash`), for
the modules the pre-filter compared before it rejected or passed a candidate. It holds nothing for a module outside
the workspace or one `importee?` gives nothing for, so a header that names them is compared on its other modules
only.
-/
public structure UsageMemo where
  uncovered : Std.HashSet UInt64 := {}
  digests : Std.HashMap (UInt64 × UInt64) UInt64 := {}

/--
Whether the header of the compact record at `compactFile` (`PrefilterUsage.Header`) shows a record the pre-filter
(`usagePrefilter`) rejects, by `memo`, what it found current for earlier candidates: one with `noskip`, one whose
`digested` names do not cover the closure, or one that records other digests for a used module's constants. It only
rejects: `false` for a record of format 1, one whose header cannot be read, and one whose modules `memo` does not
hold; with an empty `memo` it reads nothing. A false header can cost a candidate, never pass one.
-/
public def headerRejects (compactFile : FilePath) (memo : UsageMemo) : BaseIO Bool := do
  if memo.uncovered.isEmpty && memo.digests.isEmpty then return false
  let some h ← PrefilterUsage.readHeader? compactFile | return false
  if h.noskip || memo.uncovered.contains h.digested then return true
  return h.used.any fun (m, names, digests) => (memo.digests[(m, names)]?).any (· != digests)

/--
The usage index's pre-filter of a cached compile of the module, whose `.usekey` and `.usage` are `usekeyFile` and
`usageFile` and whose compact record of that `.usage` is `compactFile` (`readCandidateUsage?`): whether it may pass
the cutoff's check (`Module.usageVerdict`) against the module's current imports (`importArts`). It only rejects, and
it binds no importee: it compares the importees as `importee? m` gives them (the module's own bindings,
`ContentHashes`, or else the build's views, `UsageView`), and hashes no `.olean`; the check, which every accept
passes, reads them again. It looks at the importees the check binds. In order: the key's local inputs; a direct import
whose closure the decision found changed (`ContentHashes.changedImport`), whose closure the candidate's key must
record; the key's `closure` against the fold of the direct imports' recorded closures, which is the decision's own
`closureHash` once its check computed it (`ContentHashes.closure`). A candidate rejected on either of
these two fails the check, which folds the same closures. Then the `.usage`, which must have no `noskip`,
cover the closure, and record for each constant it used from a workspace module the digest that module's `.usage`
records, for each workspace `extra` module the `moduleDigest` and, unless it is a module-system file (pinned by
`modsys`), the `.olean` hash its `.usekey` records, and for its specialization-cache lookups the providers in the
closure; last, the key's `modsys` against the closure's (`modsysHash`). That hash costs a stamp of every file of the
closure's module-system modules, most of the pre-filter's own time, and a module whose lookup finds no match computes
it for its compile anyway (`usekeyBefore`), into the same `hashes`: compared last, it costs a candidate rejected on
its `.usage` nothing. It notes in `memo` whether the `.usage`'s `digested` names cover the closure and the current
digests of each used workspace module's constants it compares (`UsageMemo`).
-/
public def usagePrefilter (presetup : ModulePreSetup) (importArts : NameMap ImportArtifacts) (hashes : ContentHashes)
    (importee? : Name → JobM (Option (Option ModuleUsage.Digest × UsageImport)))
    (usekeyFile usageFile compactFile : FilePath) (memo : IO.Ref UsageMemo) :
    JobM UsagePrefilter := do
  let some key ← readUsageSidecar UsekeySidecar usekeyVersion usekeyFile | return .key
  if key.localHash != presetup.localTrace.hash then return .key
  -- A direct import whose closure the decision found changed rejects a candidate that imported another closure of it,
  -- and the decision's own closure digest, if its check computed it, is the one the candidate's check compares
  if let some (m, current) ← hashes.changedImport.get then
    let recorded := key.importedClosure? m
    if current.isNone || current != recorded then return .key
  let closure ← match (← hashes.closure.get) with
    | some closure => pure closure
    | none => foldClosureHash presetup fun m => return (← importee? m).map (·.2.closure)
  unless closure == some key.closure do return .key
  let some usage ← readCandidateUsage? compactFile usageFile key.usage | return .usage
  if usage.noskip then return .usage
  unless usage.coversClosure importArts do
    memo.modify fun s => { s with uncovered := s.uncovered.insert (PrefilterUsage.digestedHash usage.digested) }
    return .usage
  -- A module outside the workspace is a toolchain module, pinned by the Lean githash in `localTrace`.
  for (m, consts) in usage.used do
    if (← findModule? m).isNone then continue
    let some (_, imp) ← importee? m | return .usage
    let (current, same) := consts.foldl (init := (PrefilterUsage.digestsSeed, true)) fun (h, same) (c, d) =>
      let d? := imp.own.find? c
      (PrefilterUsage.mixDigest h d?, same && d? == some d)
    memo.modify fun s => { s with digests := s.digests.insert (PrefilterUsage.usedKey m consts) current }
    unless same do return .usage
  for m in usage.extra do
    if (← findModule? m).isNone then continue
    let some (oleanHash, digest) := key.extra.find? m | return .usage
    let some (keyOlean?, imp) ← importee? m | return .usage
    unless imp.moduleDigest == digest && keyOlean?.all (· == oleanHash) do return .usage
  unless usage.specLookups.isEmpty do
    let providers ← specProvidersIn (usage.specLookups.map (·.1)) importArts
      fun m => return (← importee? m).map (·.2.specKeys)
    unless providers == some usage.specLookups do return .usage
  unless (← modsysHash hashes importArts) == key.modsys do return .usage
  return .passed key.olean
