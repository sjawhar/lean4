/-
Copyright (c) 2021 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mario Carneiro, Mac Malone
-/
module

prelude
public import Lean.Util.Path
import Init.Data.Array.QSort.Basic
import Init.Data.ToString.Name
import Lean.Data.Name

open Lean (Name)
open System (FilePath)

namespace Lake

/-- A specification of a set of module names. -/
public inductive Glob
  /-- Selects just the specified module name. -/
  | one : Name → Glob
  /-- Selects all submodules of the specified module, but not the module itself. -/
  | submodules : Name → Glob
  /-- Selects the specified module and all submodules. -/
  | andSubmodules : Name → Glob
deriving Inhabited, Repr, DecidableEq

public instance : Coe Name Glob := ⟨Glob.one⟩
public instance : Coe Glob (Array Glob) := ⟨Array.singleton⟩

/-- A name glob which matches all names with the prefix, including itself. -/
scoped macro:max n:name noWs ".*" : term =>
  ``(Glob.andSubmodules $(⟨Lean.mkNode `Lean.Parser.Term.quotedName #[n]⟩))

/-- A name glob which matches all names with the prefix, but not the prefix itself. -/
scoped macro:max n:name noWs ".+" : term =>
  ``(Glob.submodules $(⟨Lean.mkNode `Lean.Parser.Term.quotedName #[n]⟩))

namespace Glob

public protected def toString : Glob → String
| .one n => n.toString
| .submodules n => n.toString ++ ".+"
| .andSubmodules n => n.toString ++ ".*"

public instance : ToString Glob := ⟨Glob.toString⟩

public def «matches» (m : Name) : (self : Glob) → Bool
| one n => n == m
| submodules n => n.isPrefixOf m && n != m
| andSubmodules n => n.isPrefixOf m

/--
The submodules of `n` in `dir` (not `n` itself), in the order of their name components, so that a module comes before
its own submodules. `Lean.forEachModuleInDir` gives them in the order the filesystem lists each directory. That order
changes with the filesystem (on ext4, with the directory hash seed of each volume) and with the order in which the files
were made. A library's globs give its roots, and the library's modules are walked from the roots in their order (each
module after its local imports). That walk is the object order of the library's static and shared libraries.
-/
public def submodulesIn (dir : FilePath) (n : Name) : IO (Array Name) := do
  let mods ← IO.mkRef (#[] : Array Name)
  Lean.forEachModuleInDir (Lean.modToFilePath dir n "") fun mod => mods.modify (·.push (n ++ mod))
  let keyed := (← mods.get).map fun mod => (mod.components, mod)
  return keyed.qsort (fun a b => a.1.lex b.1 Name.lt) |>.map Prod.snd

/--
Call `f` on each module that the glob selects in `dir`: the submodules in the order of their name components
(`submodulesIn`), after the module itself for `andSubmodules`. A `one` glob gives its module as it is written, so a list
of `one` globs (such as a library's `roots`) keeps the order it is written in.
-/
@[inline] public nonrec def forEachModuleIn [Monad m] [MonadLiftT IO m]
(dir : FilePath) (f : Name → m PUnit) : (self : Glob) → m PUnit
| one n => f n
| submodules n => do (← submodulesIn dir n).forM f
| andSubmodules n => do f n; (← submodulesIn dir n).forM f
