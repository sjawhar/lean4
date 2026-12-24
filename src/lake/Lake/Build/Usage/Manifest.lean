/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Usage.Contracts

/-!
# A build's manifest (`manifests/<commit>/<builder>.json`)

What one build of one commit made of each module: the compile identity, the entry it recorded or kept, whether it kept
it, and the digest of every output part. The clean audit (`lake usage audit clean`) compares a clean build's manifest
with each cutoff build's, module by module; `lake cache usage-manifest` uploads one.
-/

open Lean System

namespace Lake.Usage

public def manifestVersion : Nat := 1

/-- One module of a manifest. A kept module names the entry it kept. -/
public structure ManifestModule where
  identity : Sha256
  entry : Option Sha256
  kept : Bool
  /-- Each of `outputParts` with its digest, or `none` if the build did not make it. -/
  parts : Array (String × Option Sha256)

public def ManifestModule.part? (m : ManifestModule) (part : String) : Option Sha256 :=
  m.parts.findSome? fun (p, d?) => if p == part then d? else none

/-- The module as a build that recorded or kept the entry `e`, named `name`, writes it. -/
public def ManifestModule.ofEntry (e : Entry) (name : EntryName) (kept : Bool) : ManifestModule :=
  {identity := e.identity, entry := some name, kept, parts := e.outputs}

public def ManifestModule.toJson (m : ManifestModule) : Json :=
  Json.mkObj [("identity", Lean.toJson m.identity), ("entry", optJson m.entry), ("kept", Lean.toJson m.kept),
    ("parts", Json.mkObj <| outputParts.toList.map fun p => (p, optJson (m.part? p)))]

public def ManifestModule.fromJson? (what : String) (j : Json) : Except String ManifestModule := do
  exactKeys what j #["entry", "identity", "kept", "parts"]
  let ps ← j.getObjVal? "parts"
  exactKeys s!"{what} parts" ps outputParts
  let m : ManifestModule := {
    identity := ← j.getObjValAs? Sha256 "identity"
    entry := ← optField j "entry"
    kept := ← j.getObjValAs? Bool "kept"
    parts := ← outputParts.mapM fun p => return (p, ← optField ps p) }
  if m.kept && m.entry.isNone then throw s!"{what}: kept, but names no entry"
  return m

/-- `{"v":1,"commit":…,"builder":…,"modules":{name:{"identity","entry","kept","parts"}}}`, canonical JSON. -/
public structure Manifest where
  commit : String
  builder : String
  modules : NameMap ManifestModule := {}

public def Manifest.toJson (m : Manifest) : Json :=
  Json.mkObj [("v", Lean.toJson manifestVersion), ("commit", Lean.toJson m.commit),
    ("builder", Lean.toJson m.builder),
    ("modules", Json.mkObj <| m.modules.foldl (init := []) fun acc n mm => (n.toString, mm.toJson) :: acc)]

public def Manifest.fromJson? (j : Json) : Except String Manifest := do
  checkVersion "manifest" j manifestVersion
  exactKeys "manifest" j #["builder", "commit", "modules", "v"]
  let mods ← (← j.getObjVal? "modules").getObj?
  let modules ← mods.foldlM (init := {}) fun (acc : NameMap ManifestModule) k v => do
    let n := k.toName
    if n.isAnonymous then throw s!"manifest: bad module name {k.quote}"
    return acc.insert n (← ManifestModule.fromJson? s!"manifest module {k}" v)
  return {commit := ← j.getObjValAs? String "commit", builder := ← j.getObjValAs? String "builder", modules}

public def Manifest.bytes (m : Manifest) : ByteArray := (canonicalJson m.toJson).toUTF8

public def Manifest.ofBytes? (bytes : ByteArray) : Except String Manifest := do
  let some text := String.fromUTF8? bytes | throw "manifest: not UTF-8"
  Manifest.fromJson? (← Json.parse text)

end Lake.Usage
