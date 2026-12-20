/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Setup
public import Lean.Data.NameMap
public import Init.While
public import Init.Data.Array.Basic
public import Init.Data.Option.Basic
public import Init.System.IO
public import Lake.Config.Glob
import Lean.Data.Json.Printer

/-! # The rules of a module's setup (`Lake.UsagePlan`)

The rules by which Lake's build decides what goes into a module's `setup.json` (`ModuleSetup`): which library owns a
module, which artifacts of each import the module gets, the setup's fields that do not depend on where artifacts are,
whether the usage cutoff can apply to the module, and how the setup is written.

The build calls these functions on its own values (`Lake.Build.Module`, `Lake.Config.Module`, `Lake.Config.Workspace`).
They take no workspace and wait on nothing themselves, so a tool that plans a build from records can call the same rules
on its records and get the setup the build would write.
-/

open System (FilePath)
open Lean

namespace Lake.UsagePlan

/-! ## Which library owns a module -/

/--
Whether a library whose roots are `roots` and whose globs are `globs` makes the module `mod` buildable: a glob matches
it, or it is under a root that a glob matches. `LeanLibConfig.isBuildableModule` is this rule on a library's
configuration.
-/
@[inline] public def isBuildable (roots : Array Name) (globs : Array Glob) (mod : Name) : Bool :=
  globs.any (fun glob => glob.matches mod) ||
  roots.any (fun root => root.isPrefixOf mod && globs.any (·.matches root))

/--
The library that owns the module `mod` among a package's declarations `decls`, in declaration order: the last
declaration that is a library (`lib?`) whose configuration makes `mod` buildable (`buildable`, which is
`LeanLibConfig.isBuildableModule` in the build), given to `mk`. A later library takes a module from an earlier one.
-/
@[inline] public def ownerOf? (decls : Array δ) (lib? : δ → Option κ) (buildable : κ → Bool) (mk : κ → ρ) :
    Option ρ :=
  decls.findSomeRev? fun d =>
    match lib? d with
    | some l => if buildable l then some (mk l) else none
    | none => none

/--
The providers of a module: for each package, in workspace order, the library of it that owns the module (`owner?`,
`ownerOf?` on the package's declarations). The build's direct-import setup takes them all (`Workspace.findModules`);
`Workspace.findModule?` takes the first.
-/
@[inline] public def providersOf (pkgs : Array π) (owner? : π → Option μ) : Array μ :=
  pkgs.filterMap owner?

/-! ## Which artifacts of each import a module gets

A slot is what a module's setup holds for one module it imports, directly or through other imports
(`ModuleSetup.importArts`). The build's slot is an `ImportArtifacts`; its kinds are the legacy `.olean` of a module
that is not a module-system file, the public artifacts of a module-system file, and those plus its `.olean.private`.
-/

/--
The slot of the direct import `imp` added to `slots`, where `slot` gives the imported module's slot at the private
level (`true`) or not: a non-module importer (`nonModule`) and an `import all` take the private level, and another
import takes the public one unless the module already has a slot, so that a later plain `import` does not demote an
`import all`.
-/
@[inline] public def addDirectSlot (nonModule : Bool) (imp : Import) (slots : NameMap β) (slot : Bool → β) :
    NameMap β :=
  if nonModule || imp.importAll then
    slots.insert imp.module (slot true)
  else if slots.contains imp.module then
    slots
  else
    slots.insert imp.module (slot false)

/--
What the slot walk (`walkSlots`) reads of the modules it reaches (`α`), of their import mentions (`ε`), and of the
slots it makes (`β`).
-/
public structure SlotWalk (m : Type → Type) (α ε β : Type) where
  /-- The module's name, the key of its slot. -/
  name : α → Name
  /-- The module's import mentions, in the order of its header. -/
  imports : α → m (Array ε)
  /-- The workspace module that a mention resolves to; an import from outside the workspace has none, and no slot. -/
  target : ε → Option α
  /-- Whether the mention is an `import all`. -/
  importAll : ε → Bool
  /-- Whether the mention is a `public` import. -/
  isExported : ε → Bool
  /-- Whether the mention is a `meta import`. -/
  isMeta : ε → Bool
  /-- The module's slot, at the private level (`true`) or not. -/
  slot : α → Bool → m β
  /-- Whether the slot is a module-system file's (it holds a `.olean.server`). -/
  isModuleSlot : β → Bool
  /-- Whether the slot is at the private level (it holds a `.olean.private`). -/
  isAllSlot : β → Bool

/--
A module the slot walk has queued: whether it is reached at the private level (through `import all`s, or from a
non-module importer) and whether it is reached through a `meta import` or from an importer at the `.server` level.
-/
public structure SlotQueued (α : Type) where
  mod : α
  importAll : Bool
  needsMeta : Bool

/--
The slots of a module's whole import closure: `direct` (the slots of its direct imports, by `addDirectSlot`) with the
slot of each module that its direct imports `directImports` reach through their own imports.

A non-module importer (`nonModule`) reaches every import at the private level. Otherwise `import all` and `meta import`
widen what is reached: an import is followed when it is public, when it is reached at the private level, or when it is
reached through a `meta import`, and both widenings pass on to the imports of the module reached. An importer at the
`.server` level (`atServer`) reaches its direct imports' imports as through a `meta import`, as the language server
loads their IR.

A module is walked again only when a module-system file's slot must widen: the first time it is reached at the
private level, or the first time through a `meta import`. A slot is never narrowed: one at the private level stays
there.

The walk calls `w.imports` on each direct import first, from the last to the first, then on each module after it
takes the module's slot (`w.slot`); in the build, these wait for the module's header and its export information. It is
inlined, so that each caller's walk calls its own functions directly.
-/
@[inline] public def walkSlots [Monad m] (w : SlotWalk m α ε β) (nonModule atServer : Bool)
    (directImports : Array ε) (direct : NameMap β) : m (NameMap β) := do
  let enqueue (importAll needsMeta : Bool) (imps : Array ε) (q : Array (SlotQueued α)) : Array (SlotQueued α) :=
    imps.foldr (init := q) fun imp q =>
      if let some mod := w.target imp then
        let reachable := importAll || w.isExported imp
        let importAll := nonModule || (importAll && w.importAll imp)
        let needsMeta := needsMeta || (reachable && w.isMeta imp)
        if reachable || needsMeta then q.push {mod, importAll, needsMeta} else q
      else q
  let mut q ← directImports.foldrM (init := #[]) fun imp q => do
    let some mod := w.target imp | return q
    return enqueue (strictOr nonModule (w.importAll imp)) (atServer || w.isMeta imp) (← w.imports mod) q
  let mut slots := direct
  -- The two widenings are tracked apart: a module reached at the private level is not thereby reached through a
  -- `meta import`, or a later `meta import` of it would not pass the meta requirement on to its imports.
  let mut allVisited : NameSet := {}
  let mut metaVisited : NameSet := {}
  while true do
    let some {mod, importAll, needsMeta} := q.back? | break
    q := q.pop
    let name := w.name mod
    let doAll := importAll && !allVisited.contains name
    let doMeta := needsMeta && !metaVisited.contains name
    let existing? := slots.find? name
    -- A module with a slot is taken again only to widen a module-system file's slot.
    if let some slot := existing? then
      unless w.isModuleSlot slot && (doAll || doMeta) do continue
    if importAll then allVisited := allVisited.insert name
    if needsMeta then metaVisited := metaVisited.insert name
    -- The widest level reached so far, never below the slot's.
    let wantAll := allVisited.contains name || existing?.any w.isAllSlot
    slots := slots.insert name (← w.slot mod wantAll)
    q := enqueue importAll needsMeta (← w.imports mod) q
  return slots

/-! ## The rest of the setup -/

/-- A module's options in its setup: the module's own (`Module.leanOptions`), overridden by `overrides`. -/
@[inline] public def setupOptions (modOptions overrides : LeanOptions) : LeanOptions :=
  modOptions ++ overrides

/--
The fields of a module's setup that do not depend on where artifacts are: its name, whether its header makes it a
module-system file, its package's identifier, no imports in place of its header's, and its options. The build adds the
slots and the shared libraries.
-/
@[inline] public def staticSetup (name : Name) (isModule : Bool) (package? : Option PkgId) (options : LeanOptions) :
    ModuleSetup :=
  {name, package?, isModule, imports? := none, options}

/--
Whether the usage cutoff can apply to a module: the module is neither a module-system file (`isModule`) nor part of a
`precompileModules` library (`shouldPrecompile`). The build also needs the cutoff to be on (`Module.usageIndexApplies`).
-/
@[inline] public def usageEligible (isModule shouldPrecompile : Bool) : Bool :=
  !isModule && !shouldPrecompile

/-- Writes the setup to `path` as `lean --setup` reads it. -/
public def writeSetupFile (setup : ModuleSetup) (path : FilePath) : IO Unit :=
  IO.FS.writeFile path (toJson setup).pretty

end Lake.UsagePlan
