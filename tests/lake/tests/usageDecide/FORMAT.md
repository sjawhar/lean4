# The shared table's row format: the module-file change

The rows of `cases.json` changed with the module-file cutoff in `decide` (LINUX-2693). Each runner of the table
(`run.py` here, machcsl's `parity.py` on the gate's side) must read the changes below. A row still fails on an unknown
or a missing field.

## Fields

- **`expect[i].site`**, new, in every expectation: `null`, or the refusal site of a `compile` as `decide` returns it
  (`RefusalSite`): `{"rule": R, "check": C, "module": M, "artifact": A}`. `rule` is a string; the other three are a
  string or `null`, and `module` is a dotted name. A runner compares the four with the site of its decision for that
  module. `null` means "do not compare", and a `keep` always has `null`. Lake's decision records
  (`LAKE_USAGE_DECISIONS`) write the site's module as a name component array; `run.py` takes the site of the module's
  last `attempt` record whose candidate is `{"kind": "trace"}`.
- **`dependency`**, new, in every row: `null`, or `{"name": N, "lib": L}`. The row then has a second package in the
  directory `N/` beside the root's `lakefile.toml`. Its `lakefile.toml` is `name = "N"` with one `[[lean_lib]]`,
  `name = "L"`, `globs = ["L.+"]`. The root's `lakefile.toml` adds `[[require]]` with `name = "N"` and `path = "N"`.
  The row's `base` and `edits` hold that package's files under `N/`, for example `dep/Dep/D.lean` for the module
  `Dep.D`. Its modules are workspace modules (Lake builds them), not toolchain modules.
- **`modules`**, changed: the files that are `module` files after the last edit. In `modfile_flat_changed`,
  `Fix/M.lean` is a plain file in `base` and a `module` file after the edit.
- The modsys reason is now "a part of a `module` file of its closure that its key pins changed" (it was "a module-system
  file of its closure changed").

## The new facts, and where a reader gets them

`.usekey` is format 27 and `.usage` is format 23. "The decided module" is the module the expectation names.

| Fact | Meaning | Where it comes from |
|---|---|---|
| `isModule` | The decided module is a `module` file. | Its header starts with `module`; its path is in `modules`. |
| `ClosureModule.level` | The level at which the decided module loads each module of its closure: `plain`, `exported` or `private`. | `plain` for a file that is not a `module` file. For a `module` file: `private` if the decided module loads its private part (an `import all` of it, or the decided module is not a `module` file), else `exported`. Lake: `ImportView.of` (the `.olean.private` is among the import artifacts). |
| `recordedFlat` | The last compile checked its closure row by row. | The decided module's `.usekey`, field `"flat"`. |
| `view m` | The current record of `m` at its `level`. | `m`'s `.usekey`. `plain` and `private`: `"importer"`; `exported`: `"importerE"`. The view counts only if the files have the hashes the key records: `"olean"` for `plain` and `exported`; `"olean"`, `"server"` (`.olean.server`) and `"private"` (`.olean.private`) for `private`. |
| `viewE m` | The exported view of the `module` file `m`, for the reads that a compile that loaded `m` with `import all` made in its public scope. | `m`'s `.usekey`, field `"importerE"`, if `m`'s `.olean` has the hash of `"olean"`; else none. |

The caller's `modsys` check reads the decided module's `.usekey` fields `"pins"` (`[[name, whole], ...]`) and
`"modsys"`: for each pin, the name, `whole`, and the hashes of the module's import artifacts, all of them if `whole`,
else only its IR row (`.ir.sig`, `.ir`, as the setup passes them).

The new rules read these `.usage` fields: `closureFlat`, rows `[name, isExported, importAll, hasData, irPhases, hasIR,
imports, table]`; `usedE`, `foundE`, `readDeclsE`, `readModulesE`, `readHeadersE` and `digestedE`; and, in each
importer view, `"imports"` and `"table"`.

The caller's `modsysKernel m` reads the kernel constants of `m` at its `level`: the `.olean` alone for `exported`, and
the `.olean`, `.olean.server` and `.olean.private` for `private` (`ImportArtifacts.oleanParts false`; the constant
names of the last part, `readKernelProvides`). Both levels hash the parts they read before the read and after it, and
answer none when a part is missing or unreadable or its bytes changed. An older instruction required `.olean.private`
for every `module` file. A caller that still refuses a `module` file without one makes every `module` file loaded at
the exported level refuse at `kernel-unread`.

## Controls

The four new controls (`control_flip_flat`, `control_swap_levels`, `control_flip_module`, `control_drop_views_e`) damage
one fact in Lake's replay or eager reader. They are not rows, and the gate's runner needs nothing for them.

## The closure cause (LINUX-4034)

- **`expect[i].site`**, changed: a site may also have `cause` and `tables`, both together, each a string or `null`
  (`RefusalSite.cause?`, `RefusalSite.tables?`). A runner compares them with its decision's site where the row has them.
  `closure_order` and `closure_tables` use them: a `closure-changed` site whose cause is `closure-order` (the closure's
  order changed and no table part did) or `closure-tables` (a table part changed, named in `tables`).
- `.usage` format 35 has no `importedClosureParts`. The key's `directClosureParts` (`recordedClosureParts`) is
  `UsageDecide.directClosureParts` over the direct imports' own records as the compile imported them, the same function
  `closureCause` runs over their current records. A caller that writes its own key makes it the same way, after its
  closure check has bound each direct import's record to the closure the compile imported.

## The default set (LINUX-4034)

- **`defaultOff`**, new, in every row: `null`, or the names of usage keys (`Lean.ModuleUsage.UsageKey.name`) that the
  row adds to the release's default set of keys read whole, `decide`'s `Facts.defaultOff`
  (`UsageKey.releaseDefaultOff` with them added). A runner gives the decision that set: `run.py` sets
  `LAKE_USAGE_KEYS_DEFAULT_OFF_TEST` to the names, comma-separated, which `Lake.usageKeysDefaultOff` reads, and leaves
  it unset for `null`. The `default_off_{simp,grind,inst}` rows use it: `Fix.N` is kept with the key applied, and
  compiled with the key in the default set, its site's cause `default-off`. `default_off_partial_body` names `simp`
  only, and the release's own default set stays: a `used-body` change compiles `Fix.N` with a reason that names
  `bodies` in the default set.
