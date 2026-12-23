# The closure join (`closure-join`): design notes

Base: `30ddfade` (finer-keys line, PR sjawhar/lean4#51). Switch: the finer usage key `closure-join` (on by default;
`LAKE_USAGE_KEYS_OFF=closure-join` gives today's closure gate).

## What the closure gate does today

`UsageDecide.decide`, for a composed closure (not `flatClosure`): the fold of the direct imports' recorded `closure`
digests (`Facts.recordedClosure`, `currentClosure`, the shortcut `closureChangedFast`) and every edge of the closure
(`edgesCurrent`) must be unchanged, or the module compiles at `closure-changed` / `closure-edge` before any read is
asked. A closure digest (`ModuleUsage.closureOf`) covers every module of the closure in import order, each with its
cross-module compiler-table digest, so a module that joins or leaves the closure changes it, whatever it holds.

Later checks also refuse a joined module on their own: `uncoveredModule?` (a closure module with no `digested` row)
and `resolvedChanges?` (no recorded provides digest). A departed module that was deleted from the workspace answers
`kind = toolchain`, so the rows that name it are skipped: today the gate is what catches it.

## The general form (this change)

Under `closure-join`, the closure digests are only the fast path: unchanged digests and current edges skip the
contribution checks below. When the closure changed (modules joined, left, or changed), nothing compiles at the gate;
the decision intersects what changed, per module, with the module's recorded questions. Every read below is already
answered over the current closure's records, in relative order (rows are added only for modules that have them,
`addKeyedRows`, `treeSelectionCore`), so a joined or changed module counts only where it has an entry a question can
see. Joined = workspace closure modules not in the `.usage`'s `digested` (a key is written only when every closure
module had digests, so such a module was not in the closure); departed = `digested` modules not in the closure now.

| Question (read kind) | Check against the contributions | Records today | Recorder addition |
| --- | --- | --- | --- |
| const(n) by provider: `found`, `foundE`, `used`, `usedE`, `readDecls(E)`, `readHeaders(E)`, `readModules(E)`, `extra` | a row names its provider; a joined module provides none of them; a departed provider refuses (`left-closure`), also when it was deleted (its `kind` is overridden to `otherWorkspace`) | suffice | none |
| name resolution, misses included (`.resolved`: every `noteResolved` name, grouped by the module that provided it, `none` for the module itself or no module) | joined J: `providerUnchanged J (providedIds J) []`, so a name J provides (kernel or extra kinds) that the compile resolved anywhere, or looked up and missed, compiles; J then joins `kernelDuplicate?` as a changed module. Departed D: a `.resolved` group of D compiles. `resolvedAll` compiles (`resolved-changed`, cause `not-keyed`) | suffice | none |
| namespace (`namespacesExt` `readScopes`: "is ns a namespace?") | the answer is (a toolchain module has ns) or (a workspace module has ns): when a workspace module had a row before and has one now, the answer was and is `true`, so the read is kept; otherwise it compiles (cause `namespace-presence`). Non-module decided modules only (a module file's `registerNamespace` reads visibility) | suffice for the common case (a joined module re-registering a workspace namespace) | a per-read bit "a module without digests has ns" would remove `namespace-presence`; not added |
| index(table, key): `readTrees` (simp, simprocs, grind, instances by key), `readInstances` | recomputed over the current closure: a joined/changed module's entries count only if a recorded query selects or visits them | suffice | none |
| map(ext, name): `readDecls(E)` | rows per provider (above); also a joined module's `extDecls` keys `(ext, n)` against the read keys `(ext, n)`: a hit compiles (cause `map-entry`) | suffice | none |
| opaque(table): `readStates`, `foundAll`, `readScopes` of scoped extensions | digest over the current rows in relative order: a joined module with an entry changes it | suffice | none |
| parser, notation, macros | read as whole extension states (`readStates` of the parser and macro tables): a joined module with any entry compiles there (coarse on purpose) | suffice | none |
| specialization cache (`specLookups`) | providers recomputed over the current closure; their digest lists providers by name, not import order, so a looked-up key with two or more providers compiles (cause `spec-order`) | suffice except order | providers in import order would remove `spec-order`; not added |
| cross-module compiler tables (csimp, foreign instances, reducibility, classes, passes, folders, unification hints, matchers, meta marks): read by the compiler with no record | the ordered list of workspace closure modules (import order) whose `table` differs from its derived-constants-only digest, each with its `table`; recorded by Lake in the `.usekey` (`join.tables`) at compile time, race-guarded by the same value before the compile; differs: compile (cause `tables`) | `table` per module record | `.usekey` `join.tables` (Lake) |
| derived constants of another module's base (a table part) | found by name: a joined/changed module whose table holds only these is left out of the list above; its names go through the `.resolved` check | suffice | none |
| toolchain membership (modules without digests; their entries are in no workspace row) | the toolchain roots (`Facts.toolchainRoots`) recorded in the `.usekey` (`join.roots`); differ: the reach of both root sets over the toolchain walk (`toolchainKernel`) must be equal, else compile (cause `toolchain`) | none | `.usekey` `join.roots` (Lake) |
| kernel duplicates | joined modules are changed providers (`kernelDuplicate?`) | suffice | none |
| sealed reads, untrusted modules | iterate the current closure (joined modules included) | suffice | none |

## Fallbacks to compile

- `closure-join` / `toolchain`: the toolchain modules of the closure changed.
- `closure-join` / `tables`: a compiler-table contribution (other than derived constants) changed, joined or left, or
  its relative order changed.
- `closure-join` / `spec-order`: a looked-up specialization key has two or more providers.
- `closure-join` / `unrecorded`: the key has no `join` record (written with the switch off, by the build service, or
  with a closure that changed while it compiled).
- `read-scopes` / `namespace-presence`: a namespace read whose workspace rows appeared or vanished.
- `read-decl-entry` / `map-entry`: a joined module has an entry of a declaration-keyed extension under a name read.
- `resolved-changed`: a name a joined module provides was resolved or missed; `resolvedAll` with a join or departure;
  a departed module provided a resolved name.
- `left-closure`: a row names a departed module.
- Module-system closures (`flatClosure`, and the module-file rows of a composed one): today's gate (`closure-changed`,
  `closure-edge`), unchanged.

## Keys and records

- `.usekey`: optional `join` object `{"tables": DIGEST, "roots": [NAME...]}`, written only with the switch on, and
  only when the value taken before the compile is the one after it.
- `.usekey` `closure`, with the switch on: the fold of the closures the compile imported (Lean's `importedClosures`),
  not of the records read after it: a direct import kept by the join keeps its record, whose `closure` then names the
  closure of its last compile.
- Decision records, version 6: an attempt's `keepCause` (`closure-join` for a keep made after the closure changed,
  else null); the rule `closure-join` with causes `toolchain`, `tables`, `spec-order`, `unrecorded`; causes
  `namespace-presence` (rule `read-scopes`) and `map-entry` (rule `read-decl-entry`).
