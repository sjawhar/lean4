/-
Copyright (c) 2022 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Gabriel Ebner
-/
module

prelude
public import Lean.Attributes

open Lean
namespace Lake

public structure OrderedTagAttribute where
  attr : AttributeImpl
  ext  : PersistentEnvExtension Name Name (Array Name)
  deriving Inhabited

public def registerOrderedTagAttribute (name : Name) (descr : String)
    (validate : Name → AttrM Unit := fun _ => pure ()) (ref : Name := by exact decl_name%) : IO OrderedTagAttribute := do
  -- Lake registers these while it loads as a plugin into a `lean` compile, where its own registration would get the
  -- strict policy (`ToolchainMark`); the toolchain's own-state helper builds the import callback, which ignores the
  -- imported entries, so the import records nothing.
  let ext ← registerLocalStateExtension (name := ref) (fun s n => s.push n) id #[]
  let attrImpl : AttributeImpl := {
    ref   := ref
    name  := name
    descr := descr
    add   := fun decl stx kind => do
      Attribute.Builtin.ensureNoArgs stx
      unless kind == AttributeKind.global do throwAttrMustBeGlobal name kind
      let env ← getEnv
      unless (env.getModuleIdxFor? decl).isNone do throwAttrDeclInImportedModule name decl
      validate decl
      modifyEnv fun env => ext.addEntry env decl
  }
  registerBuiltinAttribute attrImpl
  return { attr := attrImpl, ext }

public def OrderedTagAttribute.hasTag (attr : OrderedTagAttribute) (env : Environment) (decl : Name) : Bool :=
  match env.getModuleIdxFor? decl with
  -- In tagging order (see `exportEntriesFn`), so not sorted for a binary search
  | some modIdx => !(attr.ext.findModuleEntries env modIdx decl id).isEmpty
  | none        => (attr.ext.getState env).contains decl

/-- Get all tagged declaration names, both those imported and those in the current module. -/
public def OrderedTagAttribute.getAllEntries (attr : OrderedTagAttribute) (env : Environment) : Array Name :=
  let s := attr.ext.toEnvExtension.getState env
  s.importedEntries.flatMap id ++ s.state
