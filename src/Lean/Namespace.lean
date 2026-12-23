/-
Copyright (c) 2019 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module

prelude
public import Lean.EnvExtension
import all Lean.Environment  -- for the raw state reader of `registerNamespace` and `isNamespace`

namespace Lean

/--
Map from namespace name to (max) visibility of (any) defining module. Namespaces do not have
visibility of their own. We use this information to avoid redeclaring namespaces that would always
be provided by an import anyway.
-/
abbrev State := SMap Name Environment.Visibility

/--
Environment extension for tracking all `namespace` declared by users.
-/
builtin_initialize namespacesExt : PersistentEnvExtension Name Name State ←
  -- The exporter reads only SMap.map₂, which addImportedFn leaves empty. The import callback is pure: besides its
  -- entries it reads only each effective import's `isExported`, which the headers of the importer's closure decide
  -- (`importModulesCore`): `false` for every import of a non-`module` file (the `private` level starts from
  -- `isExported := false` and only conjoins), and for a `module` file the usage cutoff checks every header of its
  -- closure against the compile's record (`Lake.UsageSidecar.flatClosureMismatch?`), so nothing an import can change
  -- without failing that check reaches it.
  registerPersistentEnvExtensionWithPolicy (exportStateImports := false)
    (usagePolicy := { namespaceKeyed := true, pureImport := some true }) (entryKey? := some id) {
    mkInitial       := pure {}
    addImportedFn   := fun as => do
      let env := (← read).env
      /-
      We compute a `HashMap` and then convert to `SMap` to improve Lean startup time.
      Note: we have used `perf` to profile Lean startup cost when processing a file containing just `import Lean`.
      6.18% of the runtime is here. It was 9.31% before the `HashMap` optimization.
      -/
      let capacity := as.foldl (init := 0) fun r e => r + e.size
      let mut map : Std.HashMap Name Environment.Visibility := Std.HashMap.emptyWithCapacity capacity
      for mod in env.header.modules, modEntries in as do
        let vis := if mod.isExported then .public else .private
        for e in modEntries do
          map := map.alter e fun
            | some .public => some .public
            | _            => some vis
      return SMap.fromHashMap map |>.switch
    -- local entries are not from private imports, so mark public
    addEntryFn      := fun s n => s.insert n .public
    exportEntriesFn s :=
      let entries := s.map₂.toArray.map (·.1)
      entries.qsort (·.quickLt)
    -- Namespaces from local helper constants can be disregarded in other environment branches. We
    -- do *not* want `getNamespaces` to have to wait on all prior branches.
    asyncMode       := .local
  }

namespace Environment

/-- Records a read of namespace `n` alone, rather than of the whole imported state. -/
def noteNamespaceRead (env : Environment) (n : Name) : Environment :=
  if usageReadsEnabled () then noteUsageScope namespacesExt.name n env else env

/-- Register a new namespace in the environment. -/
@[noinline]
public def registerNamespace (env : Environment) (n : Name) : Environment :=
  let env := noteNamespaceRead env n
  -- Can only skip registering imported namespaces for public imports
  if namespacesExt.getStateRaw env |>.find? n |>.any (· == .public) then env else
    namespacesExt.addEntry env n

/-- Return `true` if `n` is the name of a namespace in `env`. -/
@[noinline]
public def isNamespace (env : Environment) (n : Name) : Bool :=
  namespacesExt.getStateRaw (noteNamespaceRead env n) |>.contains n

/-- Returns an iterator over all namespaces in `env`. -/
public def getNamespaces (env : Environment) :=
  namespacesExt.getState env |>.iter.map (·.1)
