# Closure join: read kinds, contribution checks, tests

For slice S3 of the question-traces plan. Each row: the read kind (the recorded question), what a module that joined or
left the closure contributes to it, the check against that contribution, and the tests that cover it. "Joined" =
workspace closure module not in the `.usage`'s `digested`; "left" = `digested` module not in the closure now. Code
references are to the parked branch `linux-4034/join-rule` (`src/lake/Lake/Build/UsageDecide.lean`): it was never
built or run.

Tests: `tests/lake/tests/usageCutoffClosureJoin/cases.sh` (harness of `usageCutoffCompiled`: each case is also built
from scratch and compared byte for byte, so a wrong keep fails even where the case's own check would not). Red run at
the test commit `52fe671e` (base `30ddfade`): `/work/jobtpl-fast/runs/inc-52fe671ed0e6.eOUkfg`.

| Read kind (question) | Contribution of a joined / left module | Check | Tests (K = must keep, C = must compile) |
| --- | --- | --- | --- |
| none (control) | a joined module nothing reads | all checks pass: keep, `keepCause` `closure-join` | K `jr_unrelated` (B and C, depth 2); off-arm C `jr_unrelated_off` |
| name resolution, misses included (`.resolved`, `none` group = own or missed) | joined: its provided names (kernel + compiled); left: its `.resolved` group | joined: `providerUnchanged J ids []` and no `indirect` name in the table, else `resolved-changed`/`joined`; left: any group of it, `resolved-changed`/`departed`; `resolvedAll` with any join or departure: `resolved-changed`/`not-keyed` | C `jr_ns_miss` (J declares `Bar.Foo.f`, which B asked for inside `namespace Bar` and missed) |
| namespace exists (`namespacesExt` `readScopes`) | rows of the namespaces it registers | non-module decided module: keep the read when a workspace row existed before (recorded digest is not the empty digest) and exists now; else `read-scopes`/`namespace-presence` (the toolchain's answer is not recorded) | K `jr_ns_keep` (J re-registers `Foo`, which B opened); C `jr_ns_miss` |
| by-provider rows (`found`, `used`, `readDecls`, `readHeaders`, `readModules`, `extra`, and their `E` forms) | left: the rows that name it | `kind` of a left module forced to `otherWorkspace` (a module deleted from the workspace answers `toolchain` and its rows would be skipped): `left-closure` | C `jr_depart_used` (left D's instance, through instance rows); K `jr_depart_keep`; off-arm C `jr_depart_keep_off` |
| index (`readTrees`: simp, simprocs, grind, instances by key; `readInstances`) | its entries in `extTrees`/`extInsts` | unchanged: the selection digest is recomputed over the current closure in relative order | C `jr_inst` (instance of higher priority), C `jr_simp` (simp lemma the query selects), K `jr_simp_other` (simp lemma no query selects) |
| scoped activation (`readScopes` of scoped extensions) | its scoped entries of the opened namespace | unchanged: digest over current rows | C `jr_scoped` |
| whole state (`readStates`, `foundAll`), parser and macros | any entry of the extension | unchanged: digest over current rows in relative order (coarse on purpose) | C `jr_macro` (joined macro rule), C `jr_reorder_macro` (two macro rules reordered) |
| map entry (`readDecls(E)` keys) | its `extDecls` keys | joined: a key `(ext, n)` the compile read: `read-decl-entry`/`map-entry` | none yet |
| specialization cache (`specLookups`) | its `specKeys` | providers recomputed (unchanged code); with a looked-up key provided twice: `closure-join`/`spec-order` (the provider digest lists providers by name, not import order) | none yet |
| cross-module compiler tables (csimp, foreign instances, reducibility, classes, passes, folders, hints, matchers, meta marks) | its `table`, unless it equals its derived-constants-only digest (`derivedOnlyTableDigest`) | ordered list of contributing workspace modules with `table`, recorded in the `.usekey` `join.tables` before and after the compile (kept only if equal), compared before the `.usage` is read: `closure-join`/`tables` | C `jr_csimp` (joined `@[csimp]`; B's C file differs on a wrong keep); K `jr_reorder` (a changed module, nothing joined: X reorders its imports, no table moves) |
| derived constants of another module's base (a table part) | its kernel constants | left out of the tables list; checked as names through `.resolved` | none yet |
| toolchain membership | the toolchain modules its header names | `.usekey` `join.roots`; differing roots: reach of both over the toolchain walk must be equal, else `closure-join`/`toolchain` | C `jr_tc_new` (`import Std.Data.HashMap`); K `jr_tc_same` (`import Init.Data.Nat.Basic`, already reached) |
| kernel duplicates | joined module's kernel constants | joined modules join `kernelDuplicate?`'s changed providers | none yet |
| sealed reads, untrusted modules | joined module's record | unchanged: both iterate the current closure | none yet |
| module-system closures (`flatClosure`) | any | today's gate, unchanged (no join) | existing `usageCutoffModules*` suites |

## Fallbacks to compile (rule / cause)

- `closure-join` / `unrecorded`: the key has no `join` record (written with the key off, or the record changed while the
  module compiled). It blocks only the tables and toolchain checks; the reads and the joined/left checks could still run.
- `closure-join` / `toolchain`, `closure-join` / `tables`, `closure-join` / `spec-order`.
- `read-scopes` / `namespace-presence`, `read-decl-entry` / `map-entry`, `resolved-changed` / `joined` / `departed` /
  `not-keyed`, `left-closure`; each site names the module whose contribution refused (`module`), so a replay can count
  them per module. A keep after a moved closure has `keepCause` `closure-join` and the attempt's `join`
  (`joined`, `departed` names).

## Known gaps (not done)

- A module missing from `digested` is taken as joined; a forged or truncated record that drops a row of a module that
  was in the closure would then skip `uncovered-closure`. Planned check, not written: a joined module that has a
  `.resolved` group or `used` rows was in the closure, so refuse `uncovered-closure`.
- `namespace-presence` would go with a per-read bit "a module without digests has this namespace" in the `.usage`.
- `spec-order` would go with providers listed in import order on both sides of `specProviders`.
- No case yet for `map-entry`, `spec-order`, derived constants, kernel duplicates, a joined module with a non-empty
  instance or hint table part, default instances, or unification hints apart from the `closure_tables` rows.
- Controls not run: the key off for `jr_unrelated`/`jr_depart_keep` exists as cases; the mutant (skip the instance or
  simp check, so `jr_inst`/`jr_simp` keep wrongly) was not written.
