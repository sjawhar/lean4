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
public structure UsageSidecar extends ModuleUsage.OwnReadDigests where
  noskip : Bool
  moduleDigest : ModuleUsage.Digest
  /-- A digest of the module's import closure (`Lean.ModuleUsage.closureDigest`), which only the `.usage` records: no
  `.olean` carries it, so an `.olean` does not record other modules' tables. -/
  closure : ModuleUsage.Digest
  /-- The closure's parts (LINUX-4034): the digest of its modules' order alone, and, apart from the order, one digest
  per table part (`Lean.ModuleUsage.tableParts`), so that a decision can tell which changed. -/
  closureParts : ModuleUsage.Digest × Array ModuleUsage.Digest
  /-- Each direct import's closure parts as the compile computed them (`closureParts`), so that a decision can tell
  whether an import's order or which of its tables changed. -/
  importedClosureParts : NameMap (ModuleUsage.Digest × Array ModuleUsage.Digest)
  /-- The imported modules whose `.olean` carried digests when Lean compiled the module, each with the digest of the
  names it provided to the resolver then (`Lean.ModuleUsage.digestedModules`), sorted by `Name.quickLt`. -/
  digested : Array (Name × ModuleUsage.Digest)
  /-- Each direct import's `closure` as the compile computed it from the `.olean` files it imported
  (`Lean.ModuleUsage.importClosures`). -/
  importedClosures : NameMap ModuleUsage.Digest
  /-- Each `extra` module's `moduleDigest` as the compile imported it. -/
  importedDigests : NameMap ModuleUsage.Digest
  own : NameMap ModuleUsage.Digest
  /-- The parts of each own constant (`Lean.ModuleUsage.constParts`: statement, unfolding status), for those that have
  them (LINUX-4034). -/
  ownParts : NameMap ModuleUsage.Digest
  used : Array (Name × Array (Name × ModuleUsage.Digest))
  /-- The parts of each used constant as the compile saw it, in `used`'s order; zero for one without parts. -/
  usedParts : Array (Array ModuleUsage.Digest)
  /-- The imported constants whose body a body-read recorder saw the compile read, by module (today the kernel's
  delta unfolds, as the `.bodyreads` sidecar lists them). -/
  usedBodyReads : Array (Name × Array Name)
  /-- The body-read recorders that were on for the compile (`kernel`; none when its records may miss reads). -/
  usedBodyRecorders : Array String
  extra : Array Name
  /-- The digest of the bytes of the module's `.resolved` sidecar (`Lean.ModuleUsage.encodeResolved`), which records
  every name whose defining module the compile looked up, used or referred to, grouped by the module the resolver
  mapped it to, each with the kinds under which that module provided it (`readResolvedSidecar`). -/
  resolvedDigest : ModuleUsage.Digest
  /-- Whether the compile read the resolver's whole map (`Lean.allResolved`). -/
  resolvedAll : Bool
  /-- The readers past the seal that the compile named (`Lean.ModuleUsage.sealedReadsOf`): a module with any is never
  kept, nor is any importer of it (`UsageDecide.decide`). -/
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
  /-- The usage writer's self-check misses (`Lean.ModuleUsage.TreeUncovered`); each extension so listed is a whole
  read (`readStates`). -/
  uncovered : Array ModuleUsage.TreeUncovered
  /-- Each indexed extension the module read whole, with why (`Lean.ModuleUsage.WholeCause`). -/
  treeWhole : Array (Name × ModuleUsage.WholeCause)
  /-- Why each extra module was used (`[module, kind, declaration]`: kind `machinery`, `declaration`, `indirect` or
  `compiler-code`; the declaration anonymous unless the use was for one declaration's data). -/
  extraUses : Array (Name × String × Name)
  /-- The construct that made each whole read (`[read, module, construct]`: read `resolved-all` or `header`, the module
  of a header read, the syntax kind of the elaborating command or term). -/
  wholeConstructs : Array (String × Option Name × Name)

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

/-- The parts of each own constant by name, from the names of `own` in file order and the parts in the same order
(`ownParts`); a zero part (a compiler-only name) and a missing one are left out. -/
def partsMap (names : Array Name) (parts : Array ModuleUsage.Digest) : NameMap ModuleUsage.Digest :=
  names.zip parts |>.foldl (init := {}) fun m (n, p) => if p.hi == 0 && p.lo == 0 then m else m.insert n p

/-- Parses the fields of a `.usage` that Lake checks from its JSON tree (`UsageSidecar.parse?` reads the bytes). -/
public def UsageSidecar.ofJson? (j : Json) : Except String UsageSidecar := do
    let own ← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "own"
    let ownParts ← j.getObjValAs? (Array ModuleUsage.Digest) "ownParts"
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
      uncovered := ← (← j.getObjValAs? (Array Json) "uncovered").mapM ModuleUsage.TreeUncovered.ofJson?
      treeWhole := ← (← j.getObjValAs? (Array Json) "treeWhole").mapM ModuleUsage.treeWholeOfJson?
      extraUses := ← (← j.getObjValAs? (Array Json) "extraUses").mapM fun r => do
        let #[m, k, d] ← r.getArr? | throw s!"expected an extra use, got {r.compress}"
        return ((← fromJson? (α := SidecarName) m).name, ← k.getStr?, (← fromJson? (α := SidecarName) d).name)
      wholeConstructs := ← (← j.getObjValAs? (Array Json) "wholeConstructs").mapM fun r => do
        let #[w, m, k] ← r.getArr? | throw s!"expected a whole read's construct, got {r.compress}"
        let m? ← match m with
          | .null => pure none
          | m => some <$> (·.name) <$> fromJson? (α := SidecarName) m
        return (← w.getStr?, m?, (← fromJson? (α := SidecarName) k).name)
      noskip := ← j.getObjValAs? Bool "noskip"
      moduleDigest := ← j.getObjValAs? ModuleUsage.Digest "moduleDigest"
      closure := ← j.getObjValAs? ModuleUsage.Digest "closure"
      closureParts := ← j.getObjValAs? (ModuleUsage.Digest × Array ModuleUsage.Digest) "closureParts"
      importedClosureParts := ← (← j.getObjValAs? (Array Json) "importedClosureParts").foldlM (init := {}) fun m r => do
        let #[n, o, t] ← r.getArr? | throw s!"expected an import's closure parts, got {r.compress}"
        return m.insert (← fromJson? (α := SidecarName) n).name (← fromJson? o, ← fromJson? t)
      digested := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "digested").map fun (n, d) => (n.name, d)
      importedClosures := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "importedClosures").foldl
        (init := {}) fun m (n, d) => m.insert n.name d
      importedDigests := (← j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "importedDigests").foldl
        (init := {}) fun m (n, d) => m.insert n.name d
      own := own.foldl (init := {}) fun m (n, d) => m.insert n.name d
      ownParts := partsMap (own.map (·.1.name)) ownParts
      used := used.map fun (m, cs) => (m.name, cs.map fun (c, d) => (c.name, d))
      usedParts := ← j.getObjValAs? (Array (Array ModuleUsage.Digest)) "usedParts"
      usedBodyReads := (← j.getObjValAs? (Array (SidecarName × Array SidecarName)) "usedBodyReads").map
        fun (m, cs) => (m.name, cs.map (·.name))
      usedBodyRecorders := ← j.getObjValAs? (Array String) "usedBodyRecorders"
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

public instance : FromJson UsageSidecar := ⟨UsageSidecar.ofJson?⟩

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

/-- An `importedClosureParts` row: module, order digest, table-part digests. -/
def closurePartsRow? (b : ByteArray) (i : Nat) :
    Option ((Name × ModuleUsage.Digest × Array ModuleUsage.Digest) × Nat) := do
  guard (byteAt b i == 91)
  let (m, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (o, i) ← digest? b (i + 1)
  guard (byteAt b i == 44)
  let (t, i) ← arr? digest? b (i + 1)
  guard (byteAt b i == 93)
  return ((m, o, t), i + 1)

/-- An `extraUses` row: module, kind, declaration. -/
def extraUse? (b : ByteArray) (i : Nat) : Option ((Name × String × Name) × Nat) := do
  guard (byteAt b i == 91)
  let (m, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (k, i) ← str? b (i + 1)
  guard (byteAt b i == 44)
  let (d, i) ← name? b (i + 1)
  guard (byteAt b i == 93)
  return ((m, k, d), i + 1)

/-- A `wholeConstructs` row: read, module or null, construct. -/
def wholeConstruct? (b : ByteArray) (i : Nat) : Option ((String × Option Name × Name) × Nat) := do
  guard (byteAt b i == 91)
  let (w, i) ← str? b (i + 1)
  guard (byteAt b i == 44)
  let (m?, i) ← match lit? b (i + 1) "null".toUTF8 with
    | some i => pure (none, i)
    | none => (fun (m, i) => (some m, i)) <$> name? b (i + 1)
  guard (byteAt b i == 44)
  let (k, i) ← name? b (i + 1)
  guard (byteAt b i == 93)
  return ((w, m?, k), i + 1)

/-- A `treeWhole` row (`ModuleUsage.treeWholeJsonInto`): extension, cause. -/
def treeWhole? (b : ByteArray) (i : Nat) : Option ((Name × ModuleUsage.WholeCause) × Nat) := do
  guard (byteAt b i == 91)
  let (ext, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (cause, i) ← str? b (i + 1)
  guard (byteAt b i == 93)
  return ((ext, ← ModuleUsage.WholeCause.ofName? cause), i + 1)

/-- An `uncovered` row (`ModuleUsage.treeUncoveredJsonInto`): rule, module, extension, trie. -/
def treeUncovered? (b : ByteArray) (i : Nat) : Option (ModuleUsage.TreeUncovered × Nat) := do
  guard (byteAt b i == 91)
  let (rule, i) ← str? b (i + 1)
  guard (byteAt b i == 44)
  let (module, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (ext, i) ← name? b (i + 1)
  guard (byteAt b i == 44)
  let (trie, i) ← nat? b (i + 1)
  guard (byteAt b i == 93)
  return ({ rule, module, ext, trie := trie.toUInt64 }, i + 1)

/--
The sidecar of `b` if `b` is in the layout `writeUsage` writes (the module docstring above), `some none` if it is but
has another format version than `ModuleUsage.usageVersion`, and `none` if it is not. Where it returns `some`, `b` is
valid UTF-8 and JSON, and `parseUsageSidecar.parse` returns the same value: it reads the same fields, each under the
rule of its `FromJson` instance, and each string as `Json.parse` does one without an escape.
-/
def decode? (b : ByteArray) : Option (Option UsageSidecar) := do
  let i ← lit? b 0 "{\"closure\":".toUTF8
  let (closure, i) ← digest? b i
  let i ← lit? b i ",\"closureParts\":".toUTF8
  let (closureParts, i) ← pair? digest? (arr? digest?) b i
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
  let i ← lit? b i ",\"extraUses\":".toUTF8
  let (extraUses, i) ← arr? extraUse? b i
  let i ← lit? b i ",\"found\":".toUTF8
  let (found, i) ← arr? twoNameDigest? b i
  let i ← lit? b i ",\"foundAll\":".toUTF8
  let (foundAll, i) ← nullableDigest? b i
  let i ← lit? b i ",\"headerDigest\":".toUTF8
  let (headerDigest, i) ← digest? b i
  let i ← lit? b i ",\"importedClosureParts\":".toUTF8
  let (partRows, i) ← arr? closurePartsRow? b i
  let importedClosureParts : NameMap (ModuleUsage.Digest × Array ModuleUsage.Digest) :=
    partRows.foldl (init := {}) fun m (n, o, t) => m.insert n (o, t)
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
  let (ownRows, i) ← arr? nameDigest? b i
  let own : NameMap ModuleUsage.Digest := ownRows.foldl (init := {}) fun m (n, d) => m.insert n d
  let i ← lit? b i ",\"ownParts\":".toUTF8
  let (ownPartRows, i) ← arr? digest? b i
  let ownParts := partsMap (ownRows.map (·.1)) ownPartRows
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
  let i ← lit? b i ",\"treeWhole\":".toUTF8
  let (treeWhole, i) ← arr? treeWhole? b i
  let i ← lit? b i ",\"uncovered\":".toUTF8
  let (uncovered, i) ← arr? treeUncovered? b i
  let i ← lit? b i ",\"used\":".toUTF8
  let (used, i) ← arr? (pair? name? (arr? nameDigest?)) b i
  let i ← lit? b i ",\"usedBodyReads\":".toUTF8
  let (usedBodyReads, i) ← arr? (pair? name? (arr? name?)) b i
  let i ← lit? b i ",\"usedBodyRecorders\":".toUTF8
  let (usedBodyRecorders, i) ← arr? str? b i
  let i ← lit? b i ",\"usedParts\":".toUTF8
  let (usedParts, i) ← arr? (arr? digest?) b i
  let i ← lit? b i ",\"version\":".toUTF8
  let (version, i) ← nat? b i
  let i ← lit? b i ",\"wholeConstructs\":".toUTF8
  let (wholeConstructs, i) ← arr? wholeConstruct? b i
  guard (byteAt b i == 125 && i + 1 == b.size)
  -- only a text in the layout reads as another version's: a text cut short or broken past `version` is not one
  if version != ModuleUsage.usageVersion then return none
  return some {
    extDecls, extInsts, extMods, extScopes, ownTheorems, headerDigest, found, foundAll
    readDecls, readHeaders, readInstances, readModules, readScopes, readStates, uncovered, treeWhole
    noskip, moduleDigest, closure, closureParts, importedClosureParts, digested, importedClosures, importedDigests, own
    ownParts, used, usedParts, usedBodyReads, usedBodyRecorders
    extra := extra.map (·.1), extraUses, wholeConstructs
    resolvedDigest, resolvedAll, sealedReads, sealedReadsComplete, providesDigest, provides, indirect, specKeys, specLookups
  }

/-- The position just past the first `pat` in `b` at or after `i`, or none. -/
partial def findAfter (b pat : ByteArray) (i : Nat := 0) : Option Nat :=
  if i + pat.size > b.size then none
  else if matchFrom i 0 then some (i + pat.size)
  else findAfter b pat (i + 1)
where
  matchFrom (i k : Nat) : Bool := k ≥ pat.size || (byteAt b (i + k) == byteAt pat k && matchFrom i (k + 1))

/-- The self-check misses (`uncovered`) of the `.usage` bytes `b`, read without the rest of the record, or none if the
bytes hold no such field. -/
public def uncovered? (b : ByteArray) : Option (Array ModuleUsage.TreeUncovered) := do
  let i ← findAfter b ",\"uncovered\":".toUTF8
  return (← arr? treeUncovered? b i).1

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
  /-- The parts of each own constant (`UsageSidecar.ownParts`), empty if its record gives none (LINUX-4034). -/
  ownParts : NameMap ModuleUsage.Digest := {}
  providesDigest : ModuleUsage.Digest
  provides : Array Name × Array Name
  indirect : Array Name
  /-- `Lean.ModuleUsage.providedIds provides`, computed when a dependent's `UsageDecide.resolvedChanges?` first
  asks about the module, at most once per parse: every importer shares the parse the build's sidecar cache keeps. -/
  providedIds : Thunk (Array (ModuleUsage.Digest × UInt8))
  /-- `Lean.ModuleUsage.resolvedId` of each name of `indirect`, computed once per parse as `providedIds` is. -/
  indirectIds : Thunk (Array ModuleUsage.Digest)
  /-- The low 32 bits of the `Name.hash` of each kernel constant of `provides`, in its order, computed once per parse as
  `providedIds` is: scalars, so that `UsageDecide.kernelDuplicate?` scans them without following a pointer each. -/
  kernelLows : Thunk (Array UInt32)
  specKeys : Array (ModuleUsage.Digest × Name)
  /-- The readers past the seal that the module's compile named (`UsageSidecar.sealedReads`): an importer of a module
  with any compiles (`UsageDecide.decide`). -/
  sealedReads : Array Name
  /-- Whether `sealedReads` lists every read (`UsageSidecar.sealedReadsComplete`). -/
  sealedReadsComplete : Bool
  /-- The module's closure parts (`UsageSidecar.closureParts`), if its record gives them (LINUX-4034). -/
  closureParts? : Option (ModuleUsage.Digest × Array ModuleUsage.Digest) := none
  deriving TypeName

/-- Reads the fields an importer checks, from a `.usekey`'s `importer` or from a module-system file's `.usage`, which
holds them under the same names and in the same form. Its names share their prefixes (`intern`): the build keeps the
parse (`BuildContext.sidecarCache`), and the names of a module have long prefixes in common. -/
public def UsageImport.ofJson? (j : Json) : Except String UsageImport := do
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
      closureParts? := (j.getObjValAs? (ModuleUsage.Digest × Array ModuleUsage.Digest) "closureParts").toOption
      ownParts := ((j.getObjValAs? (Array (SidecarName × ModuleUsage.Digest)) "ownParts").toOption.getD #[]).foldl
        (init := {}) fun m (n, d) => m.insert n.name d
      providedIds := .mk fun _ => ModuleUsage.providedIds provides
      indirectIds := .mk fun _ => indirect.map ModuleUsage.resolvedId
      kernelLows := .mk fun _ => provides.1.map (·.hash.toUInt32)
    }

public instance : FromJson UsageImport := ⟨UsageImport.ofJson?⟩

/-- The `importer` object of the module's `.usekey` (`UsekeySidecar.importer`): `u`'s fields that `UsageImport`
reads, in the form the `.usage` holds them. -/
public def UsageSidecar.importerJson (u : UsageSidecar) : Json :=
  let names (ns : Array Name) := Json.arr (ns.map ModuleUsage.nameToJson)
  Json.mkObj [
    ("closure", toJson u.closure),
    ("closureParts", toJson u.closureParts),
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
    ("ownParts", Json.arr <| u.ownParts.foldl (init := #[]) fun (a : Array Json) n d =>
      a.push (Json.arr #[ModuleUsage.nameToJson n, toJson d])),
    ("ownTheorems", nameDigestJson u.ownTheorems),
    ("provides", Json.arr #[names u.provides.1, names u.provides.2]),
    ("providesDigest", toJson u.providesDigest),
    ("sealedReads", names u.sealedReads),
    ("sealedReadsComplete", toJson u.sealedReadsComplete),
    ("specKeys", Json.arr (u.specKeys.map fun (d, n) => Json.arr #[toJson d, ModuleUsage.nameToJson n]))]

/-- The format version of Lake's `.usekey` sidecar; Lake reads a key of any other version as absent. 25 has the fields
of 24 (over `.usage` version 21, with `sealedReads` and `sealedReadsComplete` in the importer view,
`UsageSidecar.importerJson`) and layer 1's `log` (`UsekeySidecar.log`). 31 (LINUX-4034) is over `.usage` version 31 and
adds `closureParts` and `ownParts` to the importer view. 32 (LINUX-4034) adds `directClosureParts`
(`UsekeySidecar.directClosureParts?`). No other toolchain writes 25, 31 or 32. -/
def usekeyVersion : Nat := 32

/--
The digest of the messages of a compile's log (`Lake.Log`, in JSON): its entries at level `info` and above, the ones a
Lake cache entry keeps of it (`Cache.writeOutputs`), so that a trace and a cache entry of one compile give one digest.
A `.usekey` records the one of the compile that wrote it (`UsekeySidecar.log`), so that a check never pairs one
compile's usage records with another compile's messages, which a keep replays (`Module.usageVerdict`).
-/
public def logDigest (log : Log) : ModuleUsage.Digest :=
  ModuleUsage.Digest.ofBytes (toJson (log.filter (·.level ≥ .info))).compress.toUTF8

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
  /-- The closure parts of the direct imports that are workspace modules (`UsageDecide.Facts.directModules`), as the
  compile imported them (`UsageSidecar.importedClosureParts`), folded part by part (`UsageDecide.foldClosureParts`), or
  `none` if one has none: a decision tells from the key which part of a changed closure changed
  (`UsageDecide.closureCause`), without reading the `.usage` (LINUX-4034). -/
  directClosureParts? : Option (ModuleUsage.Digest × Array ModuleUsage.Digest) := none
  /-- For each workspace `extra` module of the `.usage`: the `contentHash` of its `.olean` and its
  `moduleDigest`. -/
  extra : NameMap (ModuleUsage.Digest × ModuleUsage.Digest)
  /-- What importers read of the `.usage` the key was written from (`UsageSidecar.importerJson`), so that an importer
  reads the key alone: `olean` binds these fields to the module's `.olean` as `usage` binds the `.usage`. -/
  importer : UsageImport
  /-- The input hash of the compile that wrote the key (`input`), if it records one (`Module.writeUsekey`). -/
  input? : Option Hash := none
  /-- `logDigest` of the log of the compile that wrote the key (`log`): the messages its trace replays. -/
  log : ModuleUsage.Digest
  deriving TypeName

instance : FromJson UsekeySidecar where
  fromJson? j := do
    return {
      localHash := ← j.getObjValAs? Hash "local"
      usage := ← j.getObjValAs? ModuleUsage.Digest "usage"
      olean := ← j.getObjValAs? ModuleUsage.Digest "olean"
      modsys := ← j.getObjValAs? ModuleUsage.Digest "modsys"
      closure := ← j.getObjValAs? ModuleUsage.Digest "closure"
      directClosureParts? :=
        (j.getObjValAs? (ModuleUsage.Digest × Array ModuleUsage.Digest) "directClosureParts").toOption
      extra := ← nameDigestPairs (← j.getObjVal? "extra")
      importer := ← j.getObjValAs? UsageImport "importer"
      input? := (j.getObjValAs? Hash "input").toOption
      log := ← j.getObjValAs? ModuleUsage.Digest "log"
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
public def UsageSidecar.parse? (bytes : ByteArray) : Except String (Option UsageSidecar) :=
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

/-- Reads and parses the usage-cutoff sidecar at `path` from its bytes, as `readUsageSidecar` does but without the
build's parse cache (`BuildContext.sidecarCache`): for a reader whose facts must not share the lazy decision's parses
(`Module.eagerFacts`). The bytes, their digest check (`expected?`) and the pack's validation are those of
`readSidecarBytes?`. -/
def readUsageSidecarFresh (α : Type) [FromJson α] (version : Nat) (path : FilePath)
    (expected? : Option ModuleUsage.Digest := none) : JobM (Option α) := do
  let some (bytes, _, _) ← readSidecarBytes? path expected? | return none
  parseUsageSidecar α version path bytes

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

/-- For the eager run's control `poison-cache` (`Lake.EagerMode.poisonCache`): replaces the build's parse of the
`.usekey` at `path` with the same key recording another `.olean` digest, leaving the file and the stamp recorded with
the parse as they are, so that a reader that reuses the build's parse reads a key the file does not hold. -/
def poisonUsekeyParse (path : FilePath) : JobM Unit := do
  let some key ← readUsageSidecar UsekeySidecar usekeyVersion path | return
  let other : ModuleUsage.Digest := if key.olean == ⟨1, 1⟩ then ⟨2, 2⟩ else ⟨1, 1⟩
  (← getBuildContext).sidecarCache.get (hash path) |>.atomically do
    if let some (stamp?, digest, _) := (← getThe (PHashMap FilePath SidecarEntry)).find? path then
      modifyThe (PHashMap FilePath SidecarEntry) (·.insert path (stamp?, digest, Dynamic.mk {key with olean := other}))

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

def parseUsageBytes (path : FilePath) (bytes : ByteArray) (digest : ModuleUsage.Digest) :
    JobM (Option (UsageSidecar × ModuleUsage.Digest)) := do
  match UsageSidecar.parse? bytes with
  | .ok (some usage) => return some (usage, digest)
  | .ok none => return none
  | .error e =>
    logWarning s!"{path}: {e}"
    return none

/--
Reads a module's own `.usage` as `readUsageSidecar` does, but parses it on every read and keeps no parse: only the
module's own checks read all of it, and its importers read its `.usekey` instead (`importUsage?`). Returns it with
the digest of its bytes.
-/
def readOwnUsage (path : FilePath) (expected? : Option ModuleUsage.Digest := none) :
    JobM (Option (UsageSidecar × ModuleUsage.Digest)) := do
  let some (bytes, digest, _) ← readSidecarBytes? path expected? | return none
  parseUsageBytes path bytes digest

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

/-- One import of a module's header, in header order, as the usage cutoff's seal walk reads it
(`UsageDecide.sealBreach?`). -/
public structure UsageDecide.Edge where
  module : Name
  /-- `import all` (`some true`): the seal walk follows these edges. `none` if the caller does not know the flag, as the
  gate's input today gives none; the walk then follows the edge too, so it fails closed, and its reason says so. -/
  importAll : Option Bool
  /-- A module the build compiles (Lake: `findModule?`). -/
  workspace : Bool
  deriving Inhabited, BEq, Repr

/-- The edge of a header import as Lake reads it. -/
public def UsageDecide.Edge.ofModuleImport (i : ModuleImport) : UsageDecide.Edge :=
  {module := i.module, importAll := some i.importAll, workspace := i.module?.isSome}

/-- The imports of `edges` that are workspace modules, sorted by `Name.quickLt`, each once
(`UsageDecide.Facts.directModules`). -/
public def UsageDecide.directModulesOf (edges : Array UsageDecide.Edge) : Array Name :=
  edges.filter (·.workspace) |>.map (·.module) |>.qsort Name.quickLt |>.eraseReps

/-- The closure parts (`UsageSidecar.closureParts`: order digest, table-part digests) of the modules `mods`, folded
part by part, each with the module's name: the order digests into one, and each table part's digests into one, so that
two folds over the same modules differ in a part exactly when some module's digest of that part differs (LINUX-4034).
Lake's `.usekey` records the fold over `UsageDecide.Facts.directModules` as the compile imported them
(`UsekeySidecar.directClosureParts?`), and `UsageDecide.closureCause` compares it with the fold over their current
records. `none` if a module has no parts, or table parts other than `ModuleUsage.tableParts`'s. -/
public def UsageDecide.foldClosureParts (mods : Array Name)
    (parts : Name → Option (ModuleUsage.Digest × Array ModuleUsage.Digest)) :
    Option (ModuleUsage.Digest × Array ModuleUsage.Digest) := Id.run do
  let n := ModuleUsage.tableParts.size
  let mut order := ({} : ModuleUsage.Enc).nat mods.size
  let mut tables : Array ModuleUsage.Enc := Array.replicate n (({} : ModuleUsage.Enc).nat mods.size)
  for mm in mods do
    let some (o, ts) := parts mm | return none
    unless ts.size == n do return none
    order := order.name mm |>.digest o
    for k in [0:n] do
      tables := tables.modify k (·.name mm |>.digest ts[k]!)
  return some (order.finish, tables.map (·.finish))

/-- What a module's import data gives its importers, constant for the build (`BuildContext.usageFacts`): its
artifacts at the private level (`ModuleMetaExportInfo.allArts`), its imports that are workspace modules, the names of
the others, its header's imports as edges (`UsageDecide.Edge`), and whether its name is a workspace module
(`findModule?`). -/
public structure ModuleCell where
  allArts : ImportArtifacts
  children : Array Module
  outside : Array Name
  edges : Array UsageDecide.Edge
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
the hashes it read. Returns how many modules it took.
-/
def bindArts (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) : JobM Nat := do
  let bound ← hashes.arts.get
  let snap ← usageFactsSnapshot
  let mut cands := #[]
  for (m, arts) in importArts do
    unless arts.isModuleSystem do continue
    if bound.contains m then continue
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
(`contentHash`). A module's hashes come from one earlier read of the build whose files all have their stamps now
(`bindArts`), or else from `contentHash` of each file; such a read, if each of its stamps stood for its bytes, is
published for later decisions (`publishFacts`).
-/
public def modsysHash (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) :
    JobM ModuleUsage.Digest := do
  let artsTaken ← bindArts hashes importArts
  let bound ← hashes.arts.get
  let mut e : ModuleUsage.Enc := {}
  let mut read := #[]
  for (m, arts) in importArts do
    if arts.isModuleSystem then
      let paths := arts.toArrays.flatten
      e := e.name m |>.nat paths.size
      if let some f := bound[m]? then
        for d in f.digests do
          e := e.digest d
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
  let mut arts := #[]
  for (m, paths, stamps, digests) in read do
    let some stamps := stamps.mapM id | continue
    arts := arts.push ((m, paths.size), ({ paths, stamps, digests, observed := ← ModuleUsage.ObservedAt.new } : ArtsFact))
  publishFacts { artsTaken, artsRead := read.size, arts }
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

/-- `readImportSidecars?` from the sidecars' bytes, without the build's parse cache (`readUsageSidecarFresh`). -/
def readImportSidecarsFresh? (olean : FilePath) (modsys : Bool) :
    JobM (Option (Option ModuleUsage.Digest × UsageImport)) := do
  if modsys then
    return (← readUsageSidecarFresh UsageImport ModuleUsage.usageVersion (olean.withExtension "usage")).map (none, ·)
  let some key ← readUsageSidecarFresh UsekeySidecar usekeyVersion (olean.withExtension "usekey") | return none
  return some (some key.olean, key.importer)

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
  freezeUsageView usageFile (← readImportSidecars? olean arts.isModuleSystem)

/-- The `.olean` of importee `m` in `importArts` and what a read of its sidecars found (`readImportSidecars?`), or
`none` if `importArts` has no `.olean` for it: what the binding of `m` takes (`readImportUsage?`). With the stamp of
the sidecar the read stands for. -/
def readImportSidecarsOf? (importArts : NameMap ImportArtifacts) (m : Name) :
    JobM (Option (FilePath × Option (Option ModuleUsage.Digest × UsageImport)) ×
      Option ModuleUsage.FileStamp) := do
  let some arts := importArts.find? m | return (none, none)
  let some olean := arts.olean? | return (none, none)
  let (read?, stamp?) ← readImportSidecarsStamped? olean arts.isModuleSystem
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
    unless f.olean == olean && f.modsys == arts.isModuleSystem do continue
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
with its log and error, which the step that binds the module replays (`importUsage?`). A module is bound from one of
two sources: the build's earlier read of it whose files all have their stamps now (`bindFacts`), whose binding is what
`readImportUsage?` computes from the same bytes, with no log; or a read of its sidecars once per decision
(`readImportSidecarsOf?`, `ContentHashes.sidecarReads`), many in parallel (`parallelRuns`). A read of the second kind
that logged nothing, threw nothing and stood for its bytes is published for later decisions (`ImportFact`,
`publishFacts`). A binding freezes the importee's view (`freezeUsageView`) as `readImportUsage?` does, unless the
build's snapshot shows the view exists.
-/
def readImports (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (mods : Array Name) : JobM Unit := do
  let reads := hashes.imports
  let known ← reads.get
  let mods := mods.filter (!known.contains ·)
  if mods.isEmpty then return
  let sidecars ← hashes.sidecarReads.get
  let had ← hashes.facts.get
  let (snap, taken) ← bindFacts hashes importArts (mods.filter fun m => !had.contains m && !sidecars.contains m)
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
  if slow.isEmpty then
    publishFacts { frozen, taken }
    return
  let runs ← parallelRuns slow fun m => do
    let (read, stamp?, fresh) ← match sidecars[m]? with
      | some (read, stamp?) => pure (read, stamp?, false)
      | none => match facts[m]? with
        | some f => pure (((#[], .ok (some (f.olean, f.read?))) : SidecarRead), some f.stamp, false)
        | none => do
          let r ← loggedRun (readImportSidecarsOf? importArts m)
          pure ((r.1, r.2.map (·.1)), r.2.toOption.bind (·.2), true)
    let (b, olean?) ← readImportUsage? hashes read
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
    let .ok (_, _, olean?, (#[], .ok (some (olean, read?))), some stamp) := r.2 | continue
    let modsys := (importArts.find? m).any (·.isModuleSystem)
    let sidecar := olean.withExtension (if modsys then "usage" else "usekey")
    imports := imports.push (m, ← ImportFact.make olean modsys sidecar stamp read? olean?)
  publishFacts { imports, frozen, taken, read }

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
    let keyed? := if arts.isModuleSystem then none else some keyed.size
    entries := entries.push { name := m, arts, cell?, findable, keyed? }
    if !arts.isModuleSystem then keyed := keyed.push m else modsys := modsys.push m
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
    if arts.isModuleSystem then continue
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
      unless (importArts.find? m).any (·.isModuleSystem) do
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
    if arts.isModuleSystem then return false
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
The first workspace module of the closure (`importArts`; module-system files aside, which `modsysHash` pins) whose
`.usage` importers do not trust (`importUsage?`): one without a usage key that binds its `.usage` to its current
`.olean`. The closure's modules are read in parallel and walked from the decision's view (`boundKeyed`).
-/
def untrustedClosureModule? (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) :
    JobM (Option Name) := do
  let (view, bound) ← boundKeyed hashes importArts
  for e in view.entries do
    if e.keyed?.isNone then continue
    unless e.findable do continue
    if (← bound.usage? hashes importArts e).isNone then return some e.name
  return none

/--
The closure state `Module.writeUsekey` must find unchanged after the compile: the `modsysHash` of the closure
(`modsysBefore`), and whether any workspace module of the closure is untrusted — without a key binding its
`.usage` to its `.olean` (`untrustedClosureModule?`). A compile reads these at its start; `writeUsekey` writes a key
only when they still hold, because another workspace can change a shared dependency while the module compiles. With
`decision?`, the module's decision before the compile (`Module.skipOrBuild`), the `modsysHash` is taken from the
files it read, which were read earlier, so the comparison is stricter. The untrusted module is read now: a dependency's
key can change between the decision and the compile. Counted in `BuildContext.usageCutoffInFlight` while it runs
(`countedInFlight`).
-/
public def usekeyBefore (importArts : NameMap ImportArtifacts) (decision? : Option ContentHashes := none) :
    JobM (ModuleUsage.Digest × Option Name) := countedInFlight do
  let hashes ← ContentHashes.new
  return (← modsysHash (decision?.getD hashes) importArts, ← untrustedClosureModule? hashes importArts)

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

/-- A filter of the hashes of `claims` (`UsageDecide.kernelDuplicate?`): the bit `h &&& mask` of its bytes is set for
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

/-- Whether module `k`, bound to `imp`, declares a kernel constant that another module claims
(`UsageDecide.kernelDuplicate?`): the claim filter (`claimFilter`) tests the low bits of each constant's hash
(`UsageImport.kernelLows`), and only a constant it may hold is looked up. -/
def declaresClaimed (filter : ByteArray × UInt64) (claims : Std.HashMap UInt64 (Array Name)) (k : Name)
    (imp : UsageImport) : Bool := Id.run do
  let lows := imp.kernelLows.get
  for i in [0:lows.size] do
    if claimFilterMayHave filter lows[i]!.toUInt64 then
      if let some n := imp.provides.1[i]? then
        if claims[n.hash]?.any (·.any (· != k)) then return true
  return false

/--
The kernel constants, as name hashes, of each `module` file of `mods`, modules of the closure (`importArts`), in the
order of `mods` (`UsageDecide.Facts.modsysKernel`): those of the private part of its `.olean` (`readKernelProvides`),
or `none` for one without a private part, or whose parts cannot be read or no longer have the bytes the decision hashed
(`hashes`), and for every one with a Lean other than the one Lake was built with, whose data layout the reads assume.
They are kept per build and module state (`BuildContext.kernelProviders`), so that a later check does not read them
again; the modules no check of the build read yet are read in parallel, and their logs replayed in the order of `mods`.
-/
def modsysKernels (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) (mods : Array Name) :
    JobM (Array (Option (Array UInt64))) := do
  unless (← getLeanInstall).githash == Lean.githash do return mods.map fun _ => none
  let kp := (← getBuildContext).kernelProviders
  let providers ← kp.atomically get
  -- the digest of a `module` file's state, from its `.olean` parts' hashes
  let partsDigest (hash : FilePath → JobM ModuleUsage.Digest) (parts : Array FilePath) : JobM ModuleUsage.Digest := do
    let mut e : ModuleUsage.Enc := {}
    for p in parts do
      e := e.digest (← hash p)
    return e.finish
  let read (x : Option (Name × ModuleUsage.Digest × Array FilePath)) : JobM (Option (Array UInt64)) := do
    let some (m, d, parts) := x | return none
    if let some hs := providers.modsys.find? (m, d) then return some hs
    if let some hs ← kp.atomically (return (← get).modsys.find? (m, d)) then return some hs
    let some (hs, _) ← readKernelProvides (readModuleDataParts parts) | return none
    -- the read opens the parts again: another workspace's build may have replaced them since the check hashed them
    unless (← partsDigest stampedDigest parts) == d do return none
    kp.atomically (modify fun s => { s with modsys := s.modsys.insert (m, d) hs })
    return some hs
  let mut todo := Array.mkEmpty mods.size
  for m in mods do
    match importArts.find? m with
    | some arts =>
      if arts.oleanPrivate?.isSome then
        let parts := arts.oleanParts false
        todo := todo.push (some (m, ← partsDigest (contentHash hashes) parts, parts))
      else
        todo := todo.push none
    | none => todo := todo.push none
  (← parallelRuns todo read).mapM replayRun

/--
Each toolchain module that a fresh compile of the module imports, with its kernel constants as name hashes and the
modules its `.olean` imports (`UsageDecide.Facts.toolchainKernel`): those that its direct imports (`presetup`) and the
workspace modules of its closure (their `ModuleInput.imports`, from the module's cell when the build has one) name
outside the workspace, and
their imports (`ModuleData.imports`), transitively, as a non-`module` file imports every module its imports reach. Lean
finds such a module's `.olean` in the workspace's library directories (`getLeanPath`, which Lake passes as
`LEAN_PATH`) and then its own (`Lean.initSearchPath`), and reads its parts as an import does
(`Lean.readModuleDataPartsOfFile`). `none` if one cannot be found or read, or with a Lean other than the one Lake was
built with, whose data layout the reads assume. A toolchain module's constants and imports are kept per build
(`BuildContext.kernelProviders`), so a walk over modules a check of the build read before reads and logs nothing.
-/
def toolchainKernel (presetup : ModulePreSetup) (hashes : ContentHashes) (importArts : NameMap ImportArtifacts) :
    JobM (Option (Array (Name × Array UInt64 × Array Name))) := do
  unless (← getLeanInstall).githash == Lean.githash do return none
  let outside (r : Array Name) (i : ModuleImport) := if i.module?.isNone then r.push i.module else r
  let (view, _) ← boundKeyed hashes importArts
  let snap ← getBuildStoreSnapshot
  let mut todo := presetup.directImports.foldl outside #[]
  for e in view.entries do
    let imports? ← match e.cell? with
      | some c => pure (if c.findable then some c.outside else none)
      | none => do
        let some mod ← findModule? e.name | pure none
        pure (some ((← (← fetchFrom snap mod.input).await).imports.foldl outside #[]))
    if let some imports := imports? then todo := todo ++ imports
  let kp := (← getBuildContext).kernelProviders
  let mut providers ← kp.atomically get
  let searchPath := (← getLeanPath) ++ [← getLeanLibDir]
  let mut seen : NameSet := {}
  let mut reached := #[]
  while h : 0 < todo.size do
    let m := todo.back
    todo := todo.pop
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
        kp.atomically (modify fun s => { s with toolchain := s.toolchain.insert m read? })
        pure read?
    let some (hs, imports) := read? | return none
    reached := reached.push (m, hs, imports)
    todo := todo ++ imports
  return some reached

/--
The module's `.resolved` record at the sidecar path `file` (Lean writes it next to its `.usage`,
`Lean.ModuleUsage.encodeResolved`; Lake packs it, `Lake.UsagePack`), if
its bytes have the digest the `.usage` records (`UsageSidecar.resolvedDigest`, `Lean.ModuleUsage.Digest.ofBytes`) and
decode (`Lean.ModuleUsage.ResolvedTable.decode?`): `none` if it is missing, has other bytes, does not decode or is in a
pack that cannot be read as one. Fails if a file exists but cannot be read. Only a check that needs the recorded names
reads it (`UsageDecide.resolvedChanges?`).
-/
def readResolvedSidecar (usage : UsageSidecar) (file : FilePath) : IO (Option ModuleUsage.ResolvedTable) := do
  match (← UsagePack.readSidecar file) with
  | .found bytes digest _ =>
    if digest != usage.resolvedDigest then return none
    return (ModuleUsage.ResolvedTable.decode? bytes).toOption
  | _ => return none

/--
The `.usage` files this process's compiles wrote a key for, as `Module.writeUsekey` parsed them, with the digest of
their bytes, by their artifact hash (`Artifact.hash`): the usage index's compact record of one is made from here
(`takeCompactUsage?`), not from a second parse. An entry is removed when it is taken, and all are dropped once
`maxParsedUsages` wait, so that compiles whose outputs no index takes cannot keep their records for the whole build.
-/
builtin_initialize parsedUsages : Std.Mutex (Std.HashMap Hash (UsageSidecar × ModuleUsage.Digest)) ←
  Std.Mutex.new {}

/-- How many entries `parsedUsages` holds at most. -/
def maxParsedUsages : Nat := 64

/-- `none`, for `Module.writeUsekey`, after logging why `mod` gets no key under `LAKE_USAGE_CUTOFF_TRACE` with verbose
output, in the form of the decision lines (`usage cutoff: key M: none: REASON`): a module without a key compiles
whenever it is stale, so a refusal nobody sees turns the cutoff off for it and every module above it. -/
def refuseUsekey (mod : Module) (why : String) : JobM (Option ByteArray) := do
  if ← logsUsageCutoffRecords then logVerbose s!"usage cutoff: key {mod.name}: none: {why}"
  return none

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
(`queueRemoteAlias`). With `usageArt?`, the artifact hash of the `.usage`, it keeps the `.usage` it read for the usage
index when it makes the key (`parsedUsages`), so that the index does not parse it again (`Module.indexUsage`).
The `.usage` is read at `usageFile`, where the compile wrote it (`Module.buildLean`: in the compile's own directory,
before its outputs are published); `usageBytes?` supplies instead the exact bytes already checked against the
service's digest. The key requires matching source stamps from before the source was hashed and after the compile
(`sourceKeyMetadata?`), even if the old bytes were restored. The key records `logDigest` of `log`, the compile's log as
its trace will record it, read last, after anything this function logs (`UsekeySidecar.log`).
Counted in `BuildContext.usageCutoffInFlight` while it runs (`countedInFlight`).
-/
public def Module.writeUsekey (mod : Module) (presetup : ModulePreSetup)
    (importArts : NameMap ImportArtifacts) (modsysBefore : ModuleUsage.Digest) (untrustedBefore? : Option Name)
    (usageFile : FilePath) (log : JobM Log)
    (oleanDigest? : Option ModuleUsage.Digest := none) (inputHash? : Option Hash := none)
    (usageArt? : Option Hash := none) (usageBytes? : Option ByteArray := none) :
    JobM (Option ByteArray) := countedInFlight do
  let some stamp := presetup.srcStamp?
    | refuseUsekey mod "its source has no identity stamp from before it was hashed"
  let some mdata ← sourceKeyMetadata? presetup.srcFile
    | refuseUsekey mod "its source is not a regular file"
  unless sourceStampIdentity mdata == stamp do
    return ← refuseUsekey mod "its source's identity changed while it compiled"
  let read := match usageBytes? with
    | some bytes => parseUsageBytes usageFile bytes (ModuleUsage.Digest.ofBytes bytes)
    | none => readOwnUsage usageFile
  let some (usage, usageDigest) ← read
    | refuseUsekey mod "its .usage cannot be read"
  unless usage.coversClosure importArts do
    return ← refuseUsekey mod "a workspace module of its closure had no digests when it compiled"
  let hashes ← ContentHashes.new
  let modsys ← modsysHash hashes importArts
  unless modsys == modsysBefore do
    return ← refuseUsekey mod "a module-system file of its closure changed while it compiled"
  -- No key if the compile read an untrusted closure module (without a key binding its fields to its `.olean`):
  -- `untrustedBefore?` is that check as the compile started, rechecked here, since another workspace can give that
  -- dependency an ordinary key while this module compiles.
  if let some m := untrustedBefore? then
    return ← refuseUsekey mod s!"{m}, of its closure, had no usage key when it started to compile"
  if let some m ← untrustedClosureModule? hashes importArts then
    return ← refuseUsekey mod s!"{m}, of its closure, has no usage key that binds its records to its .olean"
  let some closure ← closureHash hashes presetup importArts (importedClosures? := some usage.importedClosures)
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
  let directs := UsageDecide.directModulesOf (presetup.directImports.map UsageDecide.Edge.ofModuleImport)
  let fields := fields ++
    ((UsageDecide.foldClosureParts directs usage.importedClosureParts.find?).map
      fun p => ("directClosureParts", toJson p)).toList
  let fields := fields ++ [("log", toJson (logDigest (← log)))]
  let key := Json.mkObj <| fields ++ (inputHash?.map fun h => ("input", toJson h.hex)).toList
  if let some art := usageArt? then
    -- a few entries at most: `Module.indexUsage` takes each one after the module's build, unless the build fails or
    -- does not cache; an entry no build takes is dropped at the next insert past `maxParsedUsages`
    parsedUsages.atomically <| modify fun m =>
      (if m.size ≥ maxParsedUsages then {} else m).insert art (usage, usageDigest)
  return some key.compress.toUTF8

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
The compact record (`PrefilterUsage.encode`) of the `.usage` record at the sidecar path `path` (`Lake.UsagePack`), a
cached compile's that a usage index entry names, or `none` if it cannot be read or parsed, or has another format
version (it is then never read in its place).
-/
public def compactUsage? (path : FilePath) : BaseIO (Option ByteArray) := do
  let .ok (some bytes) ← (UsagePack.readSidecarBytes? path).toBaseIO | return none
  let .ok (some usage) := UsageSidecar.parse? bytes | return none
  return usage.toPrefilter.encode (ModuleUsage.Digest.ofBytes bytes)

/-- `compactUsage?` of the `.usage` with artifact hash `art` that `Module.writeUsekey` parsed in this process
(`parsedUsages`), which it removes, if there is one; `none` otherwise. -/
public def takeCompactUsage? (art : Hash) : BaseIO (Option (Option ByteArray)) := do
  let parsed? ← parsedUsages.atomically (modifyGet fun m => (m[art]?, m.erase art))
  return parsed?.map fun (usage, digest) => usage.toPrefilter.encode digest

/--
The compact record at `compactFile` (`compactUsage?`) if it decodes and was made from a `.usage` with the digest
`usage`, the one the compile's key records: the only record any reader takes. With `current`, only a record of the
current format (`PrefilterUsage.isCurrent`). `none` otherwise.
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
Reads what the usage index's pre-filter (`usagePrefilter`) reads of a cached compile's `.usage`: from the compile's
compact record at `compactFile` (`compactUsage?`), if it decodes and was made from a `.usage` with the digest `usage`,
the one the compile's key records (`readCompactUsage?`); else from the `.usage` at `usageFile`, without checking its
digest. Both give the same values while the cached `.usage` has the bytes its key names; the check that decides
(`Module.usageVerdict`) reads it by that digest. `none` if neither can be read, or the `.usage` cannot be parsed or
has another format version.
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
