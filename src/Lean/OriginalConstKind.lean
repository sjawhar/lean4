/-
Copyright (c) 2026 Lean FRO. All Rights Reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sebastian Ullrich
-/
module

prelude
public import Lean.Environment
import Lean.EnvExtension

namespace Lean

-- No public mutating interface as this is an implementation detail of `addDecl` and separated only
-- to avoid an import cycle.
builtin_initialize privateConstKindsExt : MapDeclarationExtension ConstantKind ←
  -- Use `sync` so we can add entries from anywhere without restrictions
  mkMapDeclarationExtension (asyncMode := .sync)

/--
Tags each deferred declaration of a split module (see below). The tag reaches every `.olean` part,
so an importer that loaded only the `.olean`, where the declaration is a placeholder axiom, can
tell it from a real axiom; see `Lean.CollectAxioms.collect`.
-/
builtin_initialize splitPlaceholderExt : TagDeclarationExtension ←
  -- `sync` as for `privateConstKindsExt`, so the public file can tag from anywhere
  mkTagDeclarationExtension (asyncMode := .sync)

/--
Returns the kind of the declaration as originally declared instead of as exported. `Lean.addDecl`
and asynchronous theorem headers preserve it for exported stand-ins, including private theorems
exported under `privateInPublic`. It may be inaccurate if those entry points were circumvented.
Returns `none` if the declaration was not found.
-/
public def getOriginalConstKind? (env : Environment) (declName : Name) : Option ConstantKind := do
  -- Use `local` as for asynchronous decls from the current module, `findAsync?` below will yield
  -- the same result but potentially earlier (after `addConstAsync` instead of `addDecl`)
  privateConstKindsExt.find? (asyncMode := .local) env declName <|>
    (env.setExporting false |>.findAsync? declName).map (·.kind)

/--
Checks whether the declaration was originally declared as a definition; see also
`Lean.getOriginalConstKind?`. Returns `false` if the declaration was not found.
-/
public def wasOriginallyDefn (env : Environment) (declName : Name) : Bool :=
  getOriginalConstKind? env declName |>.map (· matches .defn) |>.getD false

/--
Checks whether the declaration was originally declared as a theorem; see also
`Lean.getOriginalConstKind?`. Returns `false` if the declaration was not found.
-/
public def wasOriginallyTheorem (env : Environment) (declName : Name) : Bool :=
  getOriginalConstKind? env declName |>.map (· matches .thm) |>.getD false

/-!
# Split modules

A module `M` may be split into a public file `M.lean` and a private file `M.private.lean`. In the
public file, `def` and `theorem` may omit their value, which is then added as an axiom. The private
file is elaborated as a continuation of the public file and must supply all omitted values; doing so
replaces each placeholder axiom with the actual declaration. Importers that only need the exported
`.olean` part therefore do not have to wait for the private file.
-/

public section

/-- Progress of a deferred declaration of a split module. -/
inductive DeferredDeclState where
  /-- Not yet supplied by the private file. -/
  | pending
  /-- The private file started supplying the declaration; the placeholder has been removed. -/
  | erased
  /-- The private file supplied the declaration. -/
  | filled
  deriving Inhabited, BEq

/-- A declaration in the public file of a split module whose value the private file must supply. -/
structure DeferredDecl where
  /-- Kind of the declaration to be supplied: `.defn`, `.opaque`, or `.thm`. -/
  kind : ConstantKind
  levelParams : List Name
  type : Expr
  state : DeferredDeclState := .pending
  deriving Inhabited

/-- Elaboration state of a split module. -/
structure SplitModuleState where
  /-- Whether elaboration has reached the private file. -/
  inPrivateFile : Bool := false
  deferred : NameMap DeferredDecl := {}
  /-- Deferred declaration names in declaration order. -/
  order : Array Name := #[]
  /--
  The environment at the end of the public file, once elaboration has reached the private file. Its
  exported view defines the `.olean` of the split module.
  -/
  publicEnv? : Option Environment := none
  deriving Inhabited

builtin_initialize splitModuleExt : EnvExtension SplitModuleState ←
  registerEnvExtension (pure {})

namespace SplitModule

/-- Returns whether elaboration has reached the private file of a split module. -/
def isInPrivateFile (env : Environment) : Bool :=
  splitModuleExt.getState env |>.inPrivateFile

/-- Marks the end of the public file of a split module. -/
def startPrivateFile (env : Environment) : Environment :=
  splitModuleExt.modifyState env ({ · with inPrivateFile := true, publicEnv? := some env })

/-- Returns the environment at the end of the public file if elaboration has reached the private file. -/
def getPublicEnv? (env : Environment) : Option Environment :=
  splitModuleExt.getState env |>.publicEnv?

/-- Registers a declaration of the public file whose value the private file must supply. -/
def registerDeferredDecl (env : Environment) (declName : Name) (decl : DeferredDecl) :
    Environment :=
  let env := splitPlaceholderExt.tag env declName
  splitModuleExt.modifyState env fun s => { s with
    deferred := s.deferred.insert declName decl
    order := s.order.push declName }

/--
Whether `declName` is a declaration of a split module's public file whose value its private file
supplies. Where only the `.olean` is loaded, `declName` is a placeholder axiom even though the
declaration has a value, so axiom collection must not report it as an axiom.
-/
def isPlaceholder (env : Environment) (declName : Name) : Bool :=
  splitPlaceholderExt.isTagged env declName

/--
Every declaration this environment can meet as a placeholder axiom: the deferred declarations of
the current module and of each imported module. The set is empty unless a split module is involved,
which lets a walk over many constants pay for `isPlaceholder` only where split modules exist.
-/
def placeholders (env : Environment) : NameSet := Id.run do
  let mut s := splitPlaceholderExt.getState (asyncMode := .sync) env
  for i in [0 : env.allImportedModuleNames.size] do
    let entries : Array Name := splitPlaceholderExt.getModuleEntries env (i : ModuleIdx)
    for n in entries do
      s := s.insert n
  return s

/-- Returns the deferred declaration `declName`, if any. -/
def findDeferredDecl? (env : Environment) (declName : Name) : Option DeferredDecl :=
  splitModuleExt.getState env |>.deferred.find? declName

/--
Returns the deferred declaration `declName` if the private file is supplying or has supplied it.
-/
def findSupplied? (env : Environment) (declName : Name) : Option DeferredDecl := do
  let decl ← findDeferredDecl? env declName
  guard (decl.state != .pending)
  return decl

/-- Updates the state of the deferred declaration `declName`. -/
def setDeferredDeclState (env : Environment) (declName : Name) (state : DeferredDeclState) :
    Environment :=
  splitModuleExt.modifyState env fun s => { s with
    deferred := s.deferred.modify declName ({ · with state }) }

/--
If `declName` is a pending deferred declaration and elaboration has reached the private file,
removes its placeholder and returns it. The caller is then responsible for adding the declaration.
-/
def startFilling? (env : Environment) (declName : Name) : Option (DeferredDecl × Environment) := do
  guard (isInPrivateFile env)
  let decl ← findDeferredDecl? env declName
  guard (decl.state == .pending)
  let env := env.eraseLocalConst declName
  return (decl, setDeferredDeclState env declName .erased)

/--
Returns the deferred declarations that the private file did not supply with a `def` or `theorem`,
in order: those it never named, and those whose placeholder it removed for a declaration of another
form, such as an `axiom` or an `inductive`, which never marks them `.filled`.
-/
def unfilledDecls (env : Environment) : Array Name :=
  let s := splitModuleExt.getState env
  s.order.filter fun n => s.deferred.find? n |>.any (·.state != .filled)

end SplitModule

end
