# `lake usage-imports`: an import minimizer from usage-cutoff records

Revision 35, 2026-12-24.

Changes:

- Revision 35 (SpeedLead's review of 2f12418a916a, findings 1 to 3 and the sampling probe): every build `verify` runs,
  the generation of a source and the scope's traces included, is in the environment it forces, and the trace cache is
  version 3, keyed by the toolchain too (step 2, 14). Every module of the build graph is compiled again in every
  build and its outputs compared, so a module that reads an edited source outside its imports shows the edit, and a
  module a cut takes out of what the builds reach is `missing` and blames that cut (steps 2, 7, 8). A difference
  between two builds of the same sources, of any module or file, at any `when`, makes every proposal `invalid`: such a
  module may depend on any edit through reads no trace records (steps 5, 7, 10). The restored-build passes are gone:
  there is one restored build, and rounds record no `pass`. The record is version 3: rows carry no `cone`, differences
  no `modules`; it adds `edits` (the whole edit set, each patch's row, file and digests), `inputs.own` and
  `inputs.created`, `compiled` (the modules each build compiled) and `restored`. `apply` refuses any `determinism`
  entry, an edit set that is not whole or not bound to its files (by the row's name), and a file added to the
  workspace since `verify` read it (section `apply`).
- Revision 34 (SpeedLead's deep gate on a81c899a33e5, findings 1 to 3): rule (a), the exception of an output whose
  round value a build of the original sources gave, is gone: every difference outside the cone is compared (step 7),
  and rounds record nothing `excepted`. The record is version 2 and names its revision; each row with a patch carries
  its `proposal`. `apply` writes a patch only when it is exactly the row's verified proposals' operations, and takes
  only a record this toolchain's `verify` made: its version, revision and githash, and the environment this toolchain
  forces (section `apply`).
- Revision 33 (SpeedLead's deep gate on 0215808987be, findings 1 to 3): `verify`'s verdicts hold for builds under the
  environment it forces, which the record writes (`environment.build`); a module whose elaboration reads a variable
  `verify` sets is outside the guarantee (Limits). `apply` writes a patch only on a row with a `verified` proposal,
  and refuses any other by the row's name, writing nothing (section `apply`).
- Revision 32 (SpeedLead's deep gate on 6afd112e, F6, A1, S-4, S-5): Revision 31's compile again on the round's
  sources is gone: a kind that differs between two compiles may carry an edit's change too, and no rule on one
  output's values can tell the two apart. Noise is removed instead: `verify` builds with `LEAN_BACKTRACE=0`, as the
  only noise of the whole run hfpkm was Linux.Model.Draft.ExecReceipt85's panic backtrace (step 2). Rule (a) stays,
  stated for what it shows: the round's bytes are bytes the original sources gave (step 7, Limits). The record's
  `excepted` and `determinism` are documented as written.
- Revision 31 (SpeedLead's deep gate on 4802c118, F5): Revision 30's log exception, and Revision 27's exception of
  outputs already seen to differ, rested on "no import of it changed": false, since a precompiled library's shared
  library carries an edit to importers outside the import cone. A round now excepts an out-of-cone difference only
  when it is not the edit's: a seen-to-differ output whose round value a build of the original sources gave it, or a
  kind that differs between the round's compile and a compile again on its own sources, recorded as a difference
  between two builds of the same sources with the module (step 7). The round cap's reason names every proposal an
  earlier pass verified and none has decided since (step 13).
- Revision 30 (SpeedLead's deep gate on 87f55b58): a round's repeat makes invalid every proposal of the run whose
  cone holds what differs, those still queued too, which leave the queue; the group falls back to `invalid` only when
  the exits differ or nothing is newly invalid, and then in the replacements' phase only its replacements (step 7).
  A missing module blames a removal of it, or of an importer of it that is not built either (step 8). The round cap
  names a later pass for replacements too (step 13). `apply` refuses a cone without its row's module and a `modules`
  entry that is not a name (section `apply`). A round excepts the message log of a module outside its cone when the
  log is its only difference (step 7: the whole run hfpkm split on Linux.Model.Draft.ExecReceipt85's log, which Lake
  compiles again once a round and which is not the same from one compile to the next); each round's record in brief
  goes to the progress log as it ends.
- Revision 29 (SpeedLead's deep and quality gates on fd3e1129, with the lead's cone guard): a round whose two builds
  differ makes invalid every edited proposal whose cone holds what differs, the verified ones too, and a verified one
  so made invalid ends the pass as the restored build's log rule does (step 7); one transition withdraws a verified
  set and starts a new pass, or at the pass limit leaves the rest `unverified` (step 10). The record gives each row
  with a patch its `cone` and each difference the `modules` it stands for; `apply` refuses a row without its cone, a
  difference that stands for no module of the graph, and a difference in a written row's cone, at any `when`
  (section `apply`). The `when` set is closed (`baseline`, `round <n>`, `restored`, `restored 2`, `restored 3`).
  The round cap names a later pass that did not build a proposal again (step 13).
- Revision 28 (the whole run's verify, Job `usage-imports-f0imports-nlk7v` order 2, verified no proposal): a
  root-package library's static and shared libraries, with the files Lake writes beside them (`.hash`, `.rsp`), belong
  to the modules Lake links into them, and are not compared in a round that edits one of them, as those modules'
  objects are not (step 4; they differed in every round, and split 8,027 candidates down to the round cap); and a
  module that a build exiting 0 did not build blames first the candidates that removed an import that is it or imports
  it, which took it out of the build (step 8; 18 modules each reached from CI's roots only through an umbrella's import
  that a proposal removed).
- Revision 27 (SpeedLead's quality review and final gate on 1664ecc4: B1, B2, S1 to S7, and item 4 of the 56k
  section): Revision 26's rule no longer certifies a part of a group: when it makes a verified proposal invalid, the
  others verified with it go back to the rounds without it, a new pass, and the restored build runs again after them,
  so a patch comes only from a round that built exactly the verified proposals; at most 3 passes, after which the
  others are `unverified`, as no build showed them to fail (SpeedLead's ruling: `invalid` is a shown failure) (steps
  10, 11; rounds record their `pass`). The restored comparison excepts each output
  already seen to differ by its kind, not every output of its module, and a trace differs as `log` only when both
  snapshots read its message log; a missing trace, or one that is not such JSON, differs as `trace`, which refuses
  the run (steps 4, 10). A round's comparison with the baseline excepts the outputs, already seen to differ, of a
  module outside its cone, and records them (`excepted`, step 7). The order check pins the culprits of every place
  where a reader's order differs in one round, not only of the first (section The rule, step 5). Under `--roots`, the
  importers outside the closure come from one pass over each graph. `--coverage` exits 0, and builds no proposal.
  From the deep gate on 1664ecc4: a `--scope +M` seeds the build graph (N7, step 14), and the planted module keeps
  `dropped` under the log rule (N8, step 12). Not taken, S8 (bit sets over 64-bit words): Lean core has no unboxed
  array of words (`ByteArray` has no word access, and `Array UInt64` boxes each word), so it needs a new runtime
  primitive, which would end the cutoff runs' identical Lean core; it is revisited only if a profile of `analyze` at
  56k shows the bit-set operations as its cost. `analyze` skips the removal loop of a module whose `Prop` and order
  pins are the last round's, and keeps that round's finals: the same report (the deep gate's exact speed-up; the
  variable `USAGE_IMPORTS_TEST_NO_MEMO`, for tests only, turns it off).
- Revision 26 (the whole run on CI's roots, Job `usage-imports-f0imports-nlk7v`, refused for one module): a module
  whose restored build differs from the baseline only in its message log (its trace's `log`; its `.olean`, `.ilean`
  and `.c` the same) makes each proposal whose cone holds it `invalid`, and the other proposals keep their verdicts;
  any other file that differs still refuses the run (step 10).
- Revision 25 (SpeedLead's gates on 932e1358: quality Q1 to Q3 and its smaller findings, deep N1 to N5, final):
  `verify --roots` resolves the roots by the lookup `lake build +M` uses (a module no glob reaches, an executable's
  root) and decides its build plan once; a CI graph whose two keys name one module is refused, and every module a
  graph holds whose header the workspace read is checked against it, its importers made from the checked imports
  (step 17); the sources a round may edit are decided once, before any round: a dependency's checkout is named as
  such, reasons give the path in the workspace, `--plant` is checked once, and the scope's summary counts only what
  the scope does not cover (step 6); `--coverage` names apart the proposals no round may edit (step 15); `analyze`
  gives a stage's total only when it counts how far it is (section `analyze`, Progress).
- Revision 24 (SpeedLead's deep review of e00e9703, M1 and m1 to m6; LINUX-2221's lead): a proposal whose source is
  generated (its path in the workspace has a `.lake` component, as LakeGen's `.lake/gen`) is `unverified`, never
  edited, in every mode (step 6); under `--roots`, no library counts as an importer outside the closure, a graph whose
  imports of a module of the closure are not its header's is refused, and the roots are built by the names `verify`
  read, escaped (step 17); `analyze` names each stage as it begins and, every minute, how far it is (section
  `analyze`, Progress).
- Revision 23 (ReviewRoots R1, R2): a root that no `--roots-graph` holds is refused, and a proposal whose module no
  graph holds is `unverified`, so a graph that is not CI's graph of the roots can no longer verify on nothing; under
  `--roots`, only the generated sources in the roots' closure are generated, and the roots are checked before any
  generator runs (step 17).
- Revision 22 (LINUX-2221's lead, after the whole-F0 run stopped on 3,835 modules no CI build compiles): `verify
  --roots FILE --roots-graph GRAPH ...` takes CI's required builds as the root: every build is the closure of the
  roots' `+module` specs, never the package's other declared targets; an importer outside that closure is not built
  and is listed; and a proposal is verified only when every importer CI's graphs name of its module is in the closure
  (step 17).
- Revision 21 (LINUX-2221's lead, after a producer Job ended in an OOM with nothing sealed): `verify` reports each
  stage as it begins and the run's memory (its own resident set and peak, and its largest descendant's resident set)
  at each stage and every `--progress-seconds` (default 60), on its standard error and in `--log`; it writes its
  record at each stage, marked `incomplete` with the stage, so that a run killed in any way leaves one (step 16). On
  SIGTERM it stops the build that runs, puts the sources back and ends with exit 2 and a record marked `incomplete`
  that names the stage and the signal; any other error that ends a run (a compile the OOM killer ended fails the
  build) does the same. Each record names the log by its SHA-256 and its count of lines (`run`). `verify`'s own
  record and log are neither inputs nor compared, and `apply` refuses an `incomplete` record.
- Revision 20 (VerifyRedTeam's r19 replay, usage-imports-verify-r19-replay39.json, case 20): every path `verify`
  compares, reads back or writes in its output, and every target of `apply`, has one canonical form, its real path
  (step 3). A path dependency with `srcDir = ".."` was refused before any edit, as Lake named its source
  `dep/../D/Edit.lean` and the walk `D/Edit.lean`. `verify --max-rounds N` bounds a run: the proposals no round
  decided by then are `unverified`, never dropped (step 13). `verify` reports each build on its standard error as it
  ends (section Output), so that a long run shows its rounds, their times and their cones. `apply` writes through
  temporary files no other file has the name of, never through a link, keeps each target's mode and owner, and keeps a
  journal from which a run after an interrupted apply puts the tree back (VerifyRedTeam's cases 74, 75, 76 and 70).
  New section: Threat model. `verify --scope TARGET` (repeated) builds and compares only the closure of the given
  targets, and leaves `unverified` every proposal whose module has a dependent outside it (step 14); without
  `--scope`, nothing changes. A module whose source a target generates gets its source from a build of the targets
  its library needs, no longer from a build of every target of the root package. Under `--scope`, each opaque target
  outside the scope (custom target, external library, custom facet) is traced once (`LAKE_FETCH_TRACE`), and is a
  dependent only of the edited modules its build fetched; an untraced one stays a dependent of every edited module.
- Revision 19 (VerifyRedTeam's r18 findings: usage-imports-verify-r18-probes.json, -env.json, -hardlink.json and
  -breadth.json): `verify` runs each build under a python3 supervisor that kills whatever the build leaves running,
  and refuses the run when anything was left or when it cannot contain the build; it reads every file once more after
  its last snapshot, and refuses the run when one changed; it reads back every source it edits, after writing it and
  after every build, and certifies what the files hold; it refuses a source a proposal edits that has another name;
  it records the environment of every compile (Lake writes it when `LAKE_COMPILE_ENV_DIR` is set) and refuses a
  compile whose environment differs from the baseline's, naming the variable (new field `compileEnvironment`); and it
  reads by its log only a trace Lake writes for its own targets, every other file by its bytes. `apply` checks every
  recorded input, writes all patches or none (temporary files, renames, the originals put back on a failure), reads
  every target back, and prints the digest of the recorded environment.
- Revision 18 (VerifyRedTeam, usage-imports-verify-redteam.md): `verify` builds every target the root package
  declares and every custom facet, and compares every file of the workspace, read in full after every build, instead
  of seven output kinds of the graph's modules with a size and time shortcut. It builds each side twice: a module whose
  files differ between two builds of the same sources makes every proposal whose cone holds it `invalid`. A report
  with two rows of one module is refused. Each verified row carries the patch `verify` built, and `apply`, a new
  subcommand, writes exactly those patches. The verification records the environment and the workspace's input files.
  The roots of executables are in the build graph. A round that nothing names a candidate for (a file no module
  owns, such as an executable, differs) splits its group of candidates in halves down to the one that changes it,
  instead of dropping every candidate of the round; rounds record the group they tried (`tried`) and whether they
  split it (`split`).
- Revision 17 (the order red team, usage-imports-order-redteam.md, and review-usage-imports-r4.md): the proposals'
  soundness comes from `verify`, a new subcommand. It builds the tree with and without the proposals and compares every
  output byte for byte; `analyze`'s rule only predicts which edits it accepts. A plain removal (`remove`) keeps every
  module left in every closure in its discovery order (section The rule, steps 2 and 5); the per-key order check,
  Revision 16's `orderedClasses` and its instance marks are gone, since every keyed reorder is a reorder of the
  closure. A replacement (`replace`, which replaces Revision 16's `add`) is proposed where it shrinks the module's
  closure, without the order rule; `verify` judges it after the plain removals. The tool changes nothing in Lean's
  core: two toolchains whose core carried the tool's recorders compiled F0 differently from the base's (ARTIFACT.md),
  since user modules reuse core's compiled specializations by name. So `.usage` is the base's, version 21, and the
  tool takes from it what it reads: the import discovery order is the tool's own (`discoveryOrder`), checked against
  Lean's by the Lake test `usageImports`; the reads an import itself makes are told apart by extension, as Revision 6
  did, with `verify` catching a body read of the same entry; and a module that gives a non-local attribute to a
  declaration of a module a reader read stays in the reader's reach (review-usage-imports-r4.md R4-1), from the giver's
  own `indirect` list (read sets' `provides.attributes`). Revisions 11 to 16's core changes (`.usage` 22's
  `importBookkeeping`, the import-bookkeeping modules and token, `importModulesDescribed`, Revision 16's instance
  marks) are gone with it.
- Revision 16: the order check of an instance read covered only the classes whose global instances reached the
  compile's code in their order (`.usage` `instanceOrderReads`, read sets' `orderedClasses`). Revision 17 removes them.
  A whole-state read of `namespacesExt` keeps the order check, which Revision 13 had waived
  (review-usage-imports-r3.md R3-1).
- Revision 15: no file or rule changes; section Limits names what a module can do with the import-bookkeeping token.
- Revision 14: no file or rule changes. The readers that record a read as import bookkeeping moved out of Lean's core
  modules into `Lean.Compiler.ImportBookkeeping` and `Lean.Elab.ImportBookkeeping`, gated by a private token, so that
  the core modules keep their imports and their compiled code; on F0, the toolchain of Revision 13 compiled 7 of 29,900
  outputs differently from Revision 10's, whose Lean core is the base's (Job `usage-imports-f0outputs-xg6r6`).
- Revision 13: a reorder the order check refuses freezes only the analyzed modules whose edit moves the providers that
  changed places, not every edited module of the reader's closure; the scoped and whole-state reads of
  `namespacesExt` are exempt, as its imported state does not depend on the order of its providers. On F0, Revision 12's
  rule left 3 findings in 8702 analyzed modules, 5590 of them frozen by the order check (Job
  `usage-imports-f0imports-9xkkk`).
- Revision 12 (the review's round 2, review-usage-imports-r2.md): a module whose record is incomplete may have
  observed any header and any order in its closure, so it and every analyzed module of its closure are `unchanged`
  (R2-1; it replaces Revision 10's reading of the whole closure, and `why` `incomplete` is gone). A header
  observation of a module outside the reader's closure is refused (R2-3). The recorder's import-only readers are
  private, so only the import's own bookkeeping can list a read in `importBookkeeping` (R2-2). Lean core keeps
  `importModulesCore` as it was; the order check runs `Lean.importModulesDescribed`, beside it.
- Revision 11 (the cross-family review, review-usage-imports.md): `.usage` version 22 lists the reads only an import
  itself made (`importBookkeeping`), and only those leave `reads`, so a body read of an import's deprecation entry or
  package keeps the import (P1-1). Read sets carry the `headers` a compile read; an analyzed module whose header a
  module of the manifest read keeps every import (P1-2). The order of the providers of every instance, scoped-entry
  and whole-state read must be the same before and after the edit, by Lean's own import discovery; an edit that
  changes one is refused (P1-3). Rows carry `unchanged`, and `why` can be `unchanged`. Every field present must have
  its type, a read-sets row of a module outside the manifest is refused, and every error names its module (P2, P3).
- Revision 10: an incomplete record (`complete: false`: `noskip`, unsealed or unrecorded reads) no longer makes
  `analyze` invalid: its module counts as reading its whole closure, and its row says why (`incomplete`, and `why`
  `incomplete` on each kept import). F0 has 7 such compiles in 9313, which made the whole run invalid.
- Revision 9: every name of a read-sets file is an index into its `names` table. The table may hold `[]`, the root
  namespace, which a read set may name only in the namespace position of a scope pair: a compile at the root namespace
  reads `namespacesExt` there (ImportCone's replay of Revision 8, Job lc-import-r8-inputs-rvznw: the scope read of
  `UsageImportsFixture.«Notation.only»`; F0's records too), and Revision 8 refused it. In any other position, module
  names included, `[]` is bad evidence (exit 2). F0's read sets were 1.4 GB with the names spelled out.
- Revision 8: a manifest entry's `exports` names imports that must stay in the module's reach (an umbrella's
  re-exports) without pinning their direct edges; a kept row's `why` can be `exported`.
- Revision 7: strict `analyze` (exit 1) also prints each finding on standard error, one per line.
- Revision 6: `reads` leaves out two reads of each direct import that go with the import itself (its deprecation
  entry, its package); with them, every direct import counted as read and nothing was removable.
- Revision 5: a chunk row's optional `verdict` (the gate's usage verdict and its spec) lets a module whose earlier
  records the gate kept after an upstream import cut be analyzed: its read set says `verdict: "keep"`, and `analyze`
  then accepts a current closure that is a subset, by name, of the recorded one. Read sets carry the recorded closure
  by name (`names`, `closure`), no longer by count and digest. Section Limits.
- Revision 4: a manifest entry's `keep` pins imports, each with a reason; the report lists them under `pinned`.
- Revision 3: `analyze --report-only`, which exits 0 for findings as for clean, and writes the same report.
- Revision 2: `project` binds each module to its compile's `DIGESTS` file (`digests`, a path), or to the two digest
  strings; `moduleDigest` is optional. The read-sets file is the compact per-chunk bindings file, and the analysis
  manifest carries no digests. The manifest's `imports` are the effective imports of `lean --deps-json`, `Init`
  entries included, as `{module, all, public, meta}` objects, with `isModule` per module; `prelude` is gone. `Init`
  entries are never proposed for removal or addition. An analyzed module-system file gets an `unsupported` row and
  makes the report `invalid`. Reach is Lean's for a legacy importer (section Reach). An incomplete record is projected
  and marked, and `analyze` refuses it where its reads decide anything. Rows have a `status`.
- Revision 1: the first interface.

`lake usage-imports` proposes, for each module of a given population, the imports it can drop and the imports that
replace them, from the `.usage` and `.resolved` records that Lean writes when the usage cutoff is on, and then checks
each proposal by building. It has three steps:

- `lake usage-imports project --manifest <chunk.json> [--out <readsets.json>]` turns the records of one chunk of modules
  into a read-sets file: per module, the compact set of what it read and the digests that bind it to its compile. Its
  output depends only on that chunk's records and manifest, so a build caches it per chunk.
- `lake usage-imports analyze --manifest <manifest.json> --readsets <readsets.json> [--readsets <file> ...]
  [--out <report.json>] [--report-only]` runs one analysis over all read sets and the header graph, and writes the
  report: the proposals.
- `lake usage-imports verify --manifest <manifest.json> --report <report.json> --out <verify.json>
  [--plant <module>] [--max-rounds <n>] [--scope <target> ...] [--log <file>] [--progress-seconds <n>]
  [--roots <roots.txt> --roots-graph <graph.json> ...] [<target> ...]` builds the Lake workspace it runs in
  with and without the report's proposals, compares every output, and writes which proposals hold, with the digests
  of every module it built. With `--coverage <coverage.json>` in place of `--out`, it builds nothing and writes, for
  each library of the root package taken as the scope, what a scoped run could verify (step 15).

`project` and `analyze` read records only: they read no `.olean` of the analyzed tree and run no build. Their
proposals are candidates; `verify` is the check that a proposal changes nothing the build produces but the edited
modules' headers (section `verify`).

Without `--out`, `project` and `analyze` write to standard output; `verify` needs it, as its builds write there.

Every name in every file is a JSON array of its components, root first, each a string or a number
(`Lean.ModuleUsage.nameToJson`, `Lake.SidecarName`): `["MachCSL", "Foo", "Bar"]`. Never a dotted or `«»`-escaped
string. Every path is used as given (relative paths resolve against the working directory).

## Exit codes

| Command | 0 | 1 | 2 |
|---|---|---|---|
| `project` | every module of the chunk projected | (never) | missing, invalid or stale evidence, or a bad manifest or argument |
| `analyze` | every analyzed module is clean | findings: some module has a removal or a replacement | missing, invalid, stale or incomplete evidence, an analyzed module-system file, or a bad manifest or argument |
| `analyze --report-only` | clean, or findings | (never) | as `analyze` |
| `verify` | every proposal verified, or (`--coverage`) the coverage written | some proposal dropped (a file differed, or a build failed), or left `unverified` by `--max-rounds`, `--scope`, `--roots` or a generated source | a bad manifest, report or argument; two rows of one module; a source a proposal edits with another name; a module of the report that the workspace does not build; a failed build without the proposals; a build that leaves a process running, or no process containment; an edited source that does not read back as written; a compile environment that differs from the baseline's; a proposal made `invalid` by a build that does not repeat; a restored build that differs; a file that changed after the last snapshot; a planted difference not seen (`--plant`), or a planted module with a dependent outside the scope or the roots' closure; a `--scope` spec that names no target or module; a malformed roots file or graph, a `--roots-graph` that is not CI's graph of this tree, or `--roots` without a graph or with `--scope`, targets or `--coverage`; a run that did not end (SIGTERM, or any error: a record marked `incomplete`, step 16) |
| `apply` | every verified patch written | (never) | a verification with errors, or `incomplete`; a recorded input that changed; a file that is not the source `verify` edited, or that cannot be written; a patch that does not give the source `verify` built; a target that does not read back as the source `verify` certified |

Any error of the command itself (an unreadable file, a malformed manifest, an unknown option) also exits 2, never 1.
`--report-only` changes only the exit status: it is the same analysis, and it writes the same report, byte for byte,
whose `status` says clean, findings or invalid. A build that discards the outputs of an action that exits 1 runs it to
keep the proposed edits; enforcement runs `analyze` without it.

Every error row is also printed on standard error. When strict `analyze` exits 1, it then prints each finding on
standard error, one per line, after the errors, so that a build that discards the report still shows them:

```
usage-imports analyze: MachCSL.Foo: remove import MachCSL.Spare
usage-imports analyze: MachCSL.Foo: replace: remove import MachCSL.Umbrella
usage-imports analyze: MachCSL.Foo: replace: add import MachCSL.Bar (in place of [MachCSL.Umbrella])
```

These lines name modules in Lean's string form, for a reader; the report is the machine-readable record. With
`--report-only` they are not printed.

## `project`

### Input: the chunk manifest

```json
{"version": 1,
 "modules": [
  {"name": ["MachCSL", "Foo"],
   "usage": "buck-out/.../MachCSL/Foo.usage",
   "resolved": "buck-out/.../MachCSL/Foo.resolved",
   "digests": "buck-out/.../MachCSL/Foo.digests.json",
   "verdict": {"result": "buck-out/.../MachCSL/Foo.verdict", "spec": "buck-out/.../MachCSL/Foo.spec.json"}}]}
```

- `usage`, `resolved`: the module's records, as Lean wrote them beside its `.olean` (`--usage`). Where a Lake pack
  (`.usepack`) is beside them, it is read as Lake reads it (`Lake.UsagePack.readSidecar`).
- `digests`: the path of the compile's `DIGESTS` JSON object (machcsl-riscv `rules/lean/tools/lean_usage_messages.py`),
  whose `usage` and `resolved` entries are the digests of the two records, as its `file_digest` writes them: the
  SHA-256 of the file's bytes in 64 lowercase hex digits, a colon, and its size in bytes in decimal. `project` hashes
  the bytes it reads the same way and refuses a mismatch, so the records it projects are the ones that compile wrote.
  In place of `digests`, a row may give the two strings itself, as `usageDigest` and `resolvedDigest`; a row gives one
  form or the other.
- `moduleDigest` (optional, for callers that have it, such as a Lake tree): the `.usage` field `moduleDigest`,
  `Lean.ModuleUsage.moduleDigestOf own` (src/Lean/Util/ModuleUsage.lean:263, written at :1650), the digest of the
  payload that `setLocalDigests` (:849) stores in the `.olean`, which an importer reads back as
  `State.importedModuleDigest?` (:268). Given, it must match.
- `verdict` (optional): the usage verdict that machcsl-riscv's gate wrote for this module in this build (#5063,
  tools/usage_cutoff/UsageVerdict.lean `usage_verdict verdict SPEC OUT`, declared by rules/lean/usage_cutoff.bzl
  `declare_usage_decision`): `result` is its OUT, one line, `keep` or `compile: <reason>`, and `spec` its SPEC, the JSON
  object the rule wrote for it. The line carries no digest: the gate's own inputs bind it to this build (the verdict
  checks the records' identity against the module's identity file of this build, its header, and the current
  projection and digests of each module of its closure, before it writes `keep`). So `project` reads the spec too, and
  takes a `keep` only for this module and these records: the spec's `module` (Lean's string form, `«»` escapes
  read as the gate reads them) must be the row's `name`, and its `entry` must give the `usage` and `resolved` digests
  that bind the row's records, and, when the row names a `DIGESTS` file, that file's own digest under `digests`.
  A `compile` line certifies nothing, as no `verdict` does.

### What `project` refuses (exit 2, with an `errors` row per module)

- no `.usage` (the module was compiled with the cutoff off), no `.resolved`, or no `DIGESTS` with both entries;
- a `verdict` whose line is neither `keep` nor `compile: <reason>`, or a `keep` whose spec names another module or
  other records (another `usage`, `resolved` or `digests` digest in its `entry`): a verdict for other inputs;
- a record whose bytes do not have the digest that `DIGESTS` (or the row) gives, or a `.usage` whose `moduleDigest` is
  not the given one: a stale record;
- a `.usage` that does not parse as Lake parses it (`Lake.UsageSidecar.parse?`), or whose `version` is not this
  toolchain's `Lean.ModuleUsage.usageVersion` (21, the base's: the tool changes no record format);
- a `.resolved` whose bytes do not have the digest the `.usage` records (`resolvedDigest`), or that does not decode.

An incomplete record is projected, marked (`complete`). `analyze` keeps its module, and every analyzed module of its
closure, `unchanged` (the rule, step 3): the record may miss any read, a header or an order among them.

### Output: the read-sets file

The read-sets file is the compact bindings file of its chunk: for each module, the digests that bind its read set to
the records of its compile, and the read set itself. `analyze` takes the bindings from it and needs no `DIGESTS`.

```json
{"version": 1,
 "names": [[], ["Batteries", "Data", "List"], ["Inhabited"], ["Lean", "Meta", "simpExtension"],
           ["Lean", "Parser", "parserExtension"], ["MachCSL"], ["MachCSL", "Bar"], ["MachCSL", "Baz"]],
 "modules": [
  {"name": ["MachCSL", "Foo"],
   "usageDigest": "<sha256>:<size>", "resolvedDigest": "<sha256>:<size>",
   "moduleDigest": "0123456789abcdef0123456789abcdef",
   "complete": true, "incomplete": null, "verdict": null, "readAll": false,
   "imports": [6],
   "closure": [1, 6, 7],
   "reads": [1, 6],
   "headers": [],
   "states": [4],
   "scopes": [[3, 5]],
   "classes": [2],
   "provides": {"states": [], "scopes": [[3, 0]], "classes": [], "attributes": [6],
                "attributesToolchain": false}}],
 "errors": []}
```

- `usageDigest`, `resolvedDigest`: the digests of the records projected; `moduleDigest`: the `.usage`'s.
- `complete`: false, with the reason in `incomplete`, when the record may miss a read: `noskip` set,
  `sealedReadsComplete` false, or a `sealedReads` entry (reads past the seal, which no record covers).
- `imports`: the direct imports whose `.olean` carried digests and that are not `module` files, as the compile saw
  them (the `.usage`'s `importedClosures`).
- `names`: every name that the file's read sets hold, once each, sorted; each component array of a module, an
  extension, a namespace or a class. Every name-valued field below holds indices into `names`, ascending, and
  `scopes` pairs of them. `[]` is the root namespace (`Name.anonymous`): the only position that takes it is the
  namespace of a `scopes` pair, read or provided (src/Lean/Namespace.lean:61-62 records a read of the namespace a
  compile looks up or registers, the root one included; src/Lean/Util/ModuleUsage.lean:796-797 keys a provided
  `namespacesExt` entry by its namespace). `analyze` refuses `[]` in every other position: a module, an extension or a
  class.
- `closure`: the recorded closure: the imported modules whose `.olean` carried digests when the module compiled (the
  `.usage`'s `digested`).
- `verdict`: `"keep"` when the row's `verdict` certified a keep of these records in this build (above), else `null`.
- `reads`: the modules the compile read by name: `used`, `found`, `readDecls`, `readModules`, `readHeaders`, `extra`,
  and every module of the `.resolved` groups (names whose defining module the compile looked up). A `readModules` row
  of `Lean.deprecatedModuleExt` or of `modPkgExt` is left out: each direct import's own deprecation entry and package
  are read by the import itself (the header's deprecation check, src/Lean/Elab/Import.lean:92; the C and LLVM
  emitters' per-import initializer names, src/Lean/Compiler/LCNF/EmitC.lean:1014, :1059,
  src/Lean/Compiler/IR/EmitLLVM.lean:1375), and the record cannot tell those reads from a read of the same entry by the
  compile's own code. Such a read is a need the filter misses, and `verify` refuses the drop (the Lake test
  `usageImports`, `T.UseDeprecated`).
- `headers`: the imported modules whose header (their imports, `EnvironmentHeader.moduleData`) the compile read
  (`readHeaders`).
- `readAll`: the compile read every module (`foundAll`, or `resolvedAll`).
- `states`, `scopes`, `classes`: keyed reads of the whole state of an extension (`readStates`), of one namespace's
  scoped entries (`readScopes`), and of one class's instances (`readInstances`). `analyze` resolves each to the modules
  of the closure that provide entries for that key.
- `provides`: the keys this module provides entries for (its own `extMods`, `extScopes`, `extInsts`); and
  `attributes`, the modules that declare the imported declarations to which it gives a non-local attribute (its
  `.usage`'s `indirect`, each placed by its own `found` and `used`), with `attributesToolchain` true when one of those
  declarations has no module there, as a toolchain module's declaration has not.

## `analyze`

### Input: the manifest

```json
{"version": 1,
 "modules": [
  {"name": ["MachCSL", "Foo"], "kind": "module", "isModule": false, "analyze": true,
   "imports": [
    {"module": ["Init"], "all": false, "public": true, "meta": false},
    {"module": ["Init"], "all": false, "public": true, "meta": true},
    {"module": ["MachCSL", "Bar"], "all": false, "public": true, "meta": false},
    {"module": ["Std", "Data", "HashMap"], "all": false, "public": true, "meta": false},
    {"module": ["MachCSL", "Draft"], "all": false, "public": true, "meta": false}],
   "keep": [{"module": ["MachCSL", "Draft"], "reason": "an umbrella that gathers proofs"}],
   "exports": [["MachCSL", "Bar"]]},
  {"name": ["Std", "Data", "HashMap"], "kind": "toolchain"}]}
```

- One `module` entry per non-toolchain module of the import closure of the analyzed population, analyzed or not:
  `isModule` and the effective imports exactly as `lean --deps-json` gives them, implicit `Init` entries included, each
  `{module, all, public, meta}` as Buck's `LeanModule` keeps it. A name may appear in more than one entry. `analyze:
  true` selects the repo-owned population; the other entries give the graph and the reads of downstream consumers.
- Every module that imports an analyzed module should be in the manifest: its reads constrain the analyzed module.
  One the manifest leaves out is not protected by the analysis, and `verify`, which builds it, drops what breaks it.
- `keep` (optional): imports the module must keep, each `{module, reason}`, as Shake's `shake: keep`: a generated
  module whose imports are the theorems CI selects, or an umbrella that gathers proofs. `analyze` never proposes
  removing or replacing a kept import, and the module's other imports are still analyzed. A kept import is reach as
  any other: for the module's other imports, and for its downstream consumers. A `keep` naming a module that is not
  among the module's effective imports is bad evidence (exit 2).
- `exports` (optional): imports whose modules the module re-exports, as an umbrella does: each must stay in the
  module's reach, but not as a direct import. `analyze` puts them in the module's `Need` (section The rule), so a
  direct edge to an exported module is proposed for removal when another kept import reaches it, and kept otherwise.
  `keep` stays for edges that must stay as they are. A name of `exports` that is not among the module's effective
  imports is bad evidence (exit 2). `exports` is in the analysis manifest, not the chunk manifest, since only the
  analysis manifest holds the effective imports it is checked against.
- `toolchain` entries are optional and hold a name only. A toolchain module has no `.usage` and no read set; `analyze`
  reads its imports from its `.olean` in the sysroot of the Lake it runs under (`<sysroot>/lib/lean`). An import that
  is neither in the manifest nor in that sysroot is bad evidence (exit 2).
- Every `module` entry needs exactly one read set, from any of the `--readsets` files. The analysis manifest carries no
  digests: each read set brings its binding.

### Reach

Every module whose imports `analyze` may change is a legacy file (`isModule: false`), and so is every module that
imports one: a module-system file cannot import a legacy one (src/Lean/Environment.lean:3140-3144). A legacy file's
compile imports at the private level (src/Lean/Elab/Import.lean:150-156), and at that level Lean loads every module
that any import reaches, through every kind of import of every module on the way, `public` or not, `meta` or not,
`all` or not (src/Lean/Environment.lean:3146-3147; `importAll` is true for every import at :3207, so `needsData` is
true at :3205). So the reach of a legacy module is the transitive closure of the import entries, whatever their flags,
module-system dependencies included: a module-system dependency's private `import` re-exports to a legacy importer as
its `public import` does.

### What `analyze` refuses (exit 2)

- a field present with the wrong type, in the manifest (`kind`, `isModule`, `analyze`, `imports` and each import's
  `module`, `all`, `public`, `meta`, `keep` and each pin's `module` and `reason`, `exports`) or in a read-sets file
  (`names`, `errors`, each row's bindings, `complete`, `incomplete`, `verdict`, `readAll`, `attributesToolchain` and
  each index list); an index that is not a natural number below the size of `names`, a scope that is not a pair of
  indices: an error row of the module whose entry or row it is, or of no module where the file itself is malformed;
- a `module` entry with no read set, or two; a read set of a module the manifest does not list, or of a toolchain
  module; a read-sets file with any `errors` row;
- a read set whose `imports` are not all among the manifest's imports of that module;
- for a legacy module, a recorded closure (`closure`, by name) that is not the set of the `module` entries the
  manifest's graph puts in its closure: the record was made against another header graph. With `verdict: "keep"`, the
  current closure may be smaller than the recorded one, never larger: every module of the current closure must be in
  the recorded closure, by name. That is the case of a module the gate kept after an upstream import cut shrank its
  closure. The subset is checked here, by names, from the read set; the verdict is what makes a smaller closure
  admissible at all (it certified the keep for this build's inputs), so a smaller closure without it is refused. A
  count is never taken as evidence of a subset;
- a read or a header observation (`headers`) outside the module's closure; an import that resolves nowhere; an import
  cycle; a `keep` or an `exports` name that is not an import of its module;
- an analyzed module-system file (`isModule: true`): its row has status `unsupported` (`lake shake` covers module
  files), and the report is `invalid`.

On any refusal but the last, `modules` is empty.

### The rule

The rule predicts which edits `verify` accepts; it is not the argument that they are safe (section `verify`).

For each module `N` whose reads decide anything, `Need(N)` is the set of modules that must stay in its reach:

- every module it read by name (`reads`), or every module of its reach if `readAll` or if its record is incomplete
  (`complete: false`);
- every module its manifest entry exports (`exports`);
- for each keyed read (`states`, `scopes`, `classes`), every module of its reach that provides entries for that key;
- every module of its reach that gives a non-local attribute (the `attribute` command,
  src/Lean/Elab/Declaration.lean:336-340) to a declaration of a module it read, or of a toolchain module (the giver's
  `provides.attributes`): a lookup of the declaration by name, such as `Meta.getInstancePriority?`
  (src/Lean/Meta/Instances.lean:377-380), reads what the giver gives it, and the record shows only the declaring
  module (review-usage-imports-r4.md R4-1; the Lake test `usageImports`, `T.PriorityUse` and `T.PriorityOne`);
- every toolchain module of its reach: a toolchain `.olean` carries no digests, so the records cannot show what a
  compile read of it (`State.hasEntries`), and every one counts as read. Such a read is satisfied by any remaining
  import whose reach includes the module.

The analysis makes two plans over the whole graph. The first holds the plain removals (`remove`): each keeps every
module that stays in every closure in the order in which Lean discovers it. The second holds the replacements
(`replace`), made over the graph that the first leaves, without the order rule.

Plain removals, decided jointly, downstream before upstream:

1. Modules are visited in reverse topological order of the header graph (every importer before its imports).
2. At an analyzed module `M` that is not `unchanged`, `Req(M)` is `Need(M)` plus what its consumers, all already
   decided, rely on reaching through `M` (`Prop(M)`, step 4). `Init` entries are kept as given and never proposed for
   removal or addition, and so are the imports the manifest's `keep` pins and the edges the order check pinned (step
   5). The other imports are tried from the last to the first, each against the imports still kept: one is dropped
   when the imports left still reach every member of `Req(M)`, and when `M`'s discovery order of the modules left in
   its closure is its order before the drop with the modules that left deleted. The discovery order is Lean's for a
   legacy file, computed by the tool from the headers of the graph (`Lake.UsageImports.discoveryOrder`): at the private
   level Lean visits every import of every module, a module after its imports, which it visits in header order, each
   module once (`importModulesCore`'s `go`, src/Lean/Environment.lean:3202-3254); the Lake test `usageImports` checks
   it against `Lean.importModules` for Lean's closure and some of the fixture's. An import kept for the order is
   listed with `why` `order`.
3. A module that is not analyzed keeps its imports, and so does an analyzed module that is `unchanged`: one whose
   header a module of the manifest read (its `headers`: changing its imports would change what that module read);
   one whose record is incomplete, and every analyzed module in the closure of a module whose record is incomplete
   (such a record may miss any read, so the module's closure, its headers and its discovery order stay as they are).
4. Each member of `Req(M)` that is not itself one of `M`'s final imports is reached through one of them, `a`. When
   `a`'s reach can change (`a` is analyzed, or an analyzed module is in its closure), the member is added to `Prop(a)`,
   so that `a`, decided later, keeps it in reach (a legacy re-export). Among several such `a`, one whose reach cannot
   change is preferred (a toolchain module, or one with no analyzed module in its closure), then header order.
5. The order check. For every legacy module `N` of the manifest that the plan changes, or whose closure holds a
   module the plan changes, `N`'s discovery order in the edited graph must be its order in the original graph with
   the modules that left `N`'s closure deleted. Where it is not, take the first place where the two differ and the two
   modules there: every dropped import, of `N` or of a changed module of `N`'s closure, that is one of them or reaches
   one of them is pinned (or, when none is, every such dropped import), and put back in the plan the following checks
   read; then `N`'s order is checked again in that plan, until it holds, so that one check pins the culprits of every
   place where `N`'s order differs, one after another. When some import was pinned, the plan is made again from
   step 1. A pinned import is listed with `why` `order` and, as `consumer`, the `N` it was pinned for.

One plan visits each module once: `Prop` flows only from importers to their imports, so a module's `Req` is complete
when it is visited, and no decision is revisited. An order can change only through a dropped import whose reach holds
one of the two modules that changed places, so the order check pins at least one more import before each repeat, and
the repeats end. Every module's `Need` holds in the final graph: by induction from consumers to imports, each member
of `Req` is an import or is in the `Req` of the import that carries it. A removal is therefore never judged on its
own: two imports that each carry a needed module are not both dropped without the module staying in reach. Before it
reports, `analyze` checks every `Need` again in the graph of the plain removals.

Replacements, once the plain removals hold: the same visit, over the graph the plain removals leave, with the closure
of each module taken in that graph. At an analyzed module `M` that is not `unchanged`, the candidate import set is the
fixed imports (`Init` entries and the `keep` pins) and the smallest-reach set covering the rest of `Req(M)`: the
members of `Req(M)` that neither another member nor a fixed import reaches. Where that set's closure is strictly
smaller than `M`'s closure after its plain removals, it is `M`'s replacement: the imports it drops (`replace.remove`)
and the ones it adds (`replace.add`, each with the dropped imports through which `M` reached it); `M` then takes it
as its final imports in this plan. Otherwise `M` keeps the imports its plain removals leave. `Prop` flows as in step
4, from each module's final imports in this plan. There is no order check: the added imports go after the module's
remaining imports, in name order (as `replace.add` lists them), and what that moves is for `verify` to judge. Since
each carrier is chosen by its closure in the graph of the plain removals, a carrier whose replacement `verify` drops
still reaches what its consumers rely on. Before it reports, `analyze` checks every `Need` again in the graph with
every replacement.

### Progress

`analyze` writes a line to its standard error as each stage of the analysis begins: `usage-imports analyze: stage
NAME (TOTAL to do) at MS ms` for a stage that counts how far it is (the closures, the record checks, the providers,
the needs, each round's removals and order check, the closures after the removals, the replacements, the closures
after them), `usage-imports analyze: stage NAME at MS ms` for the others (reading the inputs, the manifest, the
toolchain headers, the read sets, the frozen modules, the rows, done). Each round of the order check ends with `round R:
the order check pinned K imports`. Every minute, a dedicated thread writes `usage-imports analyze: in STAGE: K of
TOTAL; rss B bytes, peak B bytes at MS ms`, or `in STAGE: running; ...` for a stage that does not count, so that a run
of hours shows where it is.

### Output: the report

```json
{"version": 1, "status": "findings", "analyzed": 2,
 "modules": [
  {"name": ["MachCSL", "Foo"], "status": "findings",
   "remove": [["MachCSL", "Spare"]],
   "replace": {"remove": [["MachCSL", "Umbrella"]],
               "add": [{"import": ["MachCSL", "Bar"], "replaces": [["MachCSL", "Umbrella"]]}]},
   "keep": [{"import": ["Std", "Data", "HashMap"], "carries": ["Std", "Data", "HashMap"],
             "why": "unrecorded", "consumer": null},
            {"import": ["MachCSL", "Umbrella"], "carries": ["MachCSL", "Umbrella"],
             "why": "order", "consumer": ["MachCSL", "Foo"]}],
   "pinned": [{"import": ["MachCSL", "Draft"], "reason": "an umbrella that gathers proofs"}], "incomplete": null,
   "unchanged": null},
  {"name": ["MachCSL", "Baz"], "status": "clean", "remove": [], "replace": null, "keep": [
    {"import": ["MachCSL", "Foo"], "carries": ["MachCSL", "Foo"], "why": "unchanged", "consumer": null}],
   "pinned": [], "incomplete": null, "unchanged": "its header is read by MachCSL.Qux"}],
 "errors": []}
```

- `status`: `clean` (no removal or replacement anywhere), `findings`, or `invalid` (any `errors` row).
- `analyzed`: the number of analyzed modules; `modules` has one row each, in manifest order, with its own `status`
  (`clean`, `findings` or `unsupported`).
- `remove`: the plain removals. `replace`: `null`, or the replacement, applied on top of the plain removals:
  `replace.remove`, the further imports it drops, and `replace.add`, each added import with the imports of
  `replace.remove` (`replaces`) through which the module reached it. Every list holds legacy
  `import` lines by module name; `Init` is never listed.
- `pinned[]`: each import the manifest's `keep` pins, with its reason, apart from the imports kept for what is read
  through them (`keep`).
- `incomplete`: why the module's record may miss a read (`noskip` set, `sealedReadsComplete` false, or reads past the
  seal), or `null`. The module is then `unchanged`.
- `unchanged`: why none of the module's imports may change (step 3), or `null`.
- `keep[]`: each import the plain removals keep, with `carries`, one module of `Req` that it carries, and `why`:
  `read` (the module read it), `exported` (the manifest's `exports` names it), `consumer` (the downstream module
  `consumer` reads it through this import), `unrecorded` (a toolchain module), `unchanged` (the module is
  `unchanged`), or `order` (dropping it would change the discovery order of `consumer`, the module itself or a module
  that reaches it; `carries` is then the import itself).
- `errors[]`: `{"module": name or null, "reason": text}`.

## `verify`

`verify` runs in the root directory of the Lake workspace that builds the analyzed modules, after `analyze`, with the
same manifest and the report `analyze` wrote. It decides which proposals hold, by building. The report must have one
row per module: a second row's edit of the same source would replace the first's, and neither would be what a build
verified (exit 2, naming the module, before anything is written).

### What it does

1. The build graph. `verify` reads, before any edit, the header of every module the workspace builds: every module a
   `lean_lib` of a package of the workspace lists, the root of every `lean_exe` of the root package (no build of the
   root package builds a dependency's executable, whose source a fetched dependency may not even hold), every module
   of the manifest, and every local module those import, transitively, as Lake finds it (`Workspace.findModule?`; a
   library builds the local imports of its roots, though it does not list them). A module whose source does not
   exist yet is generated by a target its library needs: `verify` builds those targets once (with their names
   escaped, as `lake build` reads them) and reads the graph again; a source still missing refuses the run (exit 2).
   The cone of an edit is the module it edits (or `--plant` names) and every module of this graph whose closure holds
   it, whichever library's or executable's root reaches it.
2. What a build builds. Every build `verify` runs (the generation of a source, step 1, the traces of the scope's opaque
   dependents, step 14, and the baseline's, the rounds' and the restored build) runs in the environment it forces:
   `LAKE_USAGE_CUTOFF=false` and `LAKE_ARTIFACT_CACHE=false`, so that every module whose inputs changed is compiled
   again and nothing is restored from a cache; `LEAN_BACKTRACE=0`, so that a panic's message carries no backtrace (its
   absolute addresses differ from one process to the next, and a log with them would differ between two builds of the
   same sources, as Linux.Model.Draft.ExecReceipt85's did, the whole run hfpkm); and `LAKE_COMPILE_ENV_DIR`, the run's
   directory, to which Lake writes the environment of each compile it runs (`env -0` under the compile's settings).
   The caller's values of those variables count for none of these builds. The baseline's, the rounds' and the
   restored build are each one `lake build` of: the targets given; every target the root package declares
   (`@/<name>`: its libraries, executables, external libraries, custom targets, input files and directories); each
   buildable custom facet the workspace declares (one that is not Lake's own, `initFacetConfigs`), for every module of
   the build graph (a module facet), for the root package (a package facet), or for every root target of its kind;
   and the modules of the build graph that no other module of it imports. Before each, `verify` deletes the build
   outputs, the output hashes and the trace of every module of the build graph, so every module of the graph is
   compiled again in every build: a module whose compile reads an edited source outside its imports (a read no trace
   records) compiles again under the edit, and its outputs are compared as any other's. Each build runs under a
   supervisor (`python3`, Linux): it makes itself the child subreaper of every process the build starts
   (`prctl(PR_SET_CHILD_SUBREAPER)`), so a process that leaves the build's session is still its descendant, and when
   `lake build` exits it kills every process the build left. A build that left one is refused (exit 2, naming each),
   since it could change the workspace after `verify` reads it; so is a build that cannot be contained (no `python3`,
   or the `prctl` fails).
3. The snapshot. Every path `verify` compares, reads back or writes in its output has one canonical form: its real
   path (`realpath(3)`: absolute, with every symbolic link, `.` and `..` resolved), or, for a path that does not exist
   yet (an output before its first build), the real path of its parent with its last component added (`..` drops the
   parent's last component; a component that does not exist is no link). The real path, not a lexical normalization:
   `a/link/..` lexically is `a`, but on disk it is the parent of the link's target, and a source reached through a
   symbolically linked directory is a file the walk (which follows no link) names by its real path only. Lake's names
   of the sources and outputs, the workspace's root, the edited sources (which must be inside the root, or the run is
   refused), the read-back, the patches' files and `apply`'s targets all take this form; the check for a source's
   other names compares device and inode. After each build, `verify` reads every file under the workspace's root
   directory but in `.git` and
   `.jj` directories, in full (no size or modification-time shortcut), and records its digest: the SHA-256 of its
   bytes in 64 lowercase hex digits, a colon, and its size in bytes in decimal. `sha256sum` processes read the files in
   parallel, one per hardware thread up to 32; when `sha256sum` does not run, Lake's own SHA-256 reads them, one at a
   time (2 GiB took 8.2 s that way, against 0.41 s in four `sha256sum` processes, on a 32-CPU build node). A trace
   Lake writes for its own targets (each module's `.trace`, the `.trace` beside each file of a module, and the `.trace`
   beside each executable and library of the root package), when it is JSON with a `log` field, counts by that field,
   the messages of the build that wrote it, not by the hashes and times beside them. Every other file, a target's own
   `.trace` among them, counts by its bytes.
4. The comparison of two snapshots. Every file of either is compared by its digest, and must be present in both or in
   neither, except: the edited modules' sources; each package's `source.stamps` and `outputs.stamps`, and the
   workspace's `.lake/module-times.tsv` (`Lake.ModuleTimes`), which hold times; the `.hash` file Lake writes beside a
   module's file; and the files of a module of the build graph, which are compared by their kind:
   - an edited module's `.olean`, `.ilean` and `.c`, which carry its header, are compared with the header masked: its
     `.olean`, both read and saved again with an empty `imports` (`Lean.readModuleData`, `Lean.saveModuleData`),
     compared byte for byte; its `.ilean`, compared as JSON without `directImports`; and its `.c`, compared without the
     `// Imports:` line and without the declarations of its imports' initializers and the calls to them
     (`lean_object* initialize_…(uint8_t builtin);`, and `res = initialize_…(builtin);` with the two lines that follow
     it);
   - an edited module's `.c.o.export`, `.c.o.noexport`, `.bc`, `.bc.o` and shared library, which Lake builds from its
     `.c`, are not compared: its `.c` is; nor is the static, static-export or shared library of a root-package library,
     or a file Lake writes beside it (its `.hash`, its link's response file `.rsp`), which Lake links from the objects
     of the library's modules and of the root package's modules they import, when the edit changed one of those
     modules (the build of the original sources compares them);
   - `.ir.trace`, `.setup.json`, `.irsetup.json` and `.ltar`, Lake's bookkeeping of a module's build, which follows
     from the files compared, are never compared;
   - every other file of a module (`.olean.private`, `.olean.server`, `.ir`, `.ir.sig`, the trace's `log`, the usage
     records, and those of a module the edit did not change) byte for byte.

   A module whose `.olean` the second build lacks differs (`missing`). A trace differs as `log` only when both snapshots
   read it as JSON with a `log` field, so that its messages alone differ; a trace missing from either, or not such JSON
   in either, differs as `trace`. Every other file of the workspace (an executable, a custom target's output, a file a
   compile wrote) is compared byte for byte.
5. The baseline, built twice. Before any build, a source a proposal edits must have one name: one that has more than
   one link, or the same device and inode as another source of the build graph, refuses the run (exit 2), since a
   checkout has a file for each name and edits that one file merges would certify a tree nobody gets. The original
   sources are built, and a failing build is invalid (exit 2), as is a module of the report that the workspace does
   not have, or whose `.olean` this build did not build. Each compile's environment is recorded (`compileEnvironment`),
   and every module of the build graph must have one; a compile in any later build whose environment differs from the
   same module's in this one refuses the run (exit 2), naming the variable. Then the sources are built again, and the
   two snapshots are compared, no header masked. What differs is not a function of the sources, and such a module may
   read an edited file, or anything else, through reads that no trace records, so no comparison can tell an edit's
   effect on it from its noise: every proposal is `invalid` when a module or a file differs, or when the second build
   fails, and no round is built.
6. The edits. A proposal whose source is not the repository's is `unverified`, never edited, and `--plant` refuses such
   a module: a source whose path in the workspace has a `.lake` component (a target's output, as `.lake/gen`: "its
   source .lake/gen/G.lean is generated"), or a dependency's checkout under `.lake/packages`; no commit holds an edit
   there (the record's `inputs` leave out `.lake`), and a generator writes the import back. The scope's and the
   roots' summaries count only what they do not cover. In a round, each edited module's source is changed in place:
   each import command that names a removed
   module is overwritten with spaces, so that every other byte of the file keeps its line and its column; each added
   import is written after the header's last import command, on that command's line. Every source `verify` writes is
   read back at once, and every edited source is checked in the snapshot after each build (the originals after a build
   of the original sources): one that is not what `verify` wrote refuses the run (exit 2), so what is certified is what
   the files held when they were built.
7. Rounds by groups. Each phase (step 9) keeps the candidates verified together so far and a queue of groups still
   to try, at first one group of every candidate of the phase. A round writes the sources of the verified candidates
   and of the queue's first group, and builds them twice. When the two builds' exits or snapshots differ, what differs
   is not a function of the sources (step 5): every proposal of the run is `invalid`, the ones verified so far, the
   group's and those still queued, and the rounds end. Otherwise the first build is compared with the baseline (step
   4, the round's edited modules masked). Every module of the build graph compiled again in the round (step 2), in the
   round's cone or not: a module outside the cone (no edited source in its closure by imports) can see the edit,
   through a precompiled library's shared library in its trace (Lake puts a library's whole shared library in the
   trace of each importer of any of its modules) or a source it reads. So every difference outside the cone is
   compared as any other (step 8). An output that is not a function of the sources is not excepted: no rule on one
   output's values can tell its noise from an edit's change to it. It is removed from the builds (a panic's backtrace,
   by `LEAN_BACKTRACE=0`, step 2) or fixed in the module.
8. The verdict of a round. A round passes when its build exits 0 and nothing differs: its group joins the verified
   candidates. Otherwise, of the modules of the build graph that differ, those none of whose closure differs are
   blamed on the group: such a module, when it is a candidate of the group, drops its own proposal; else every
   candidate of the group in its closure (by the build graph) drops its proposal; and the group is tried again without
   them. A module that a build exiting 0 did not build at all (`missing`) was taken out of what the build reaches: it
   blames first the candidates of the group one of whose removed imports is the module, or imports it and is itself
   not built in that round ("M is no longer built: an import R removes is M or imports it"), as a root package's
   umbrella that was the only path from the targets to M; a removed import still built took nothing out of the build.
   When nothing names a candidate of the group (a file no module owns differs, such as an executable or a custom
   target's output, or a module outside the build graph, or the build failed with nothing that differs), the group is
   split in halves, each tried on its own in turn, down to a single candidate, which is then dropped. So one proposal
   that changes an executable costs about log2 of the group's size rounds, and the others in its group verify. Each
   round that does not pass drops, invalidates or splits, and groups only shrink, so the rounds end.
9. Plain removals first. The first phase tries each row's `remove`. When its queue is empty, the second phase tries,
   on top of the plain removals verified, each `replace` of a row whose plain removals were not dropped or invalid; a
   failing replacement is dropped, its module keeps its plain removals, and only replacements are blamed in these
   rounds (the plain removals passed without them). So a failing replacement never costs a plain removal its
   verification.
10. The restored build. After the rounds, the original sources are restored and built again, and every file must have
    its baseline digest: what differs is not a function of the sources (step 5), and every proposal is `invalid`
    ("the outputs of M differ between two builds of the same sources (the restored build: log)"), but one decided
    already (one `unverified`, the planted module dropped for its plant, step 12); an output or a file already
    recorded as seen to differ is recorded once. A failing build is an error: invalid (exit 2). Then every file is
    read once more: one that differs from the restored snapshot was changed by no build `verify` ran, and refuses the
    run (exit 2, "the workspace changed outside the build"). The environment variable
    `USAGE_IMPORTS_TEST_BEFORE_FINAL_READ`, for tests only, names a command (`sh -c`) that runs just before that read.
    The sources are restored on every exit, error or not.
11. The patches. The verified rows hold together: the sources of the last round that passed are what was built and
    compared, and that round built exactly the verified proposals. For each verified row, `verify` derives the edit
    again from the original source and the row (step 6) and checks that it gives those bytes (an error otherwise), and
    the row carries it as its `patch`, with its `proposal`; the record's `edits` lists each patch again, by its row,
    file and digests. A pull request of the cut applies exactly these patches, all of them (`apply`); another form of
    the cut (the import lines deleted, a subset of the patches) is not what `verify` built.
12. `--plant <module>`, the planted-difference control: the module's source, in every round that edits it (it is
    edited in the first round, with or without a plain removal of its own), also gets a declaration after its last
    line, `theorem usageImportsPlanted : True := trivial`. Its proposal must be dropped in that round for a difference
    in its own outputs; if it is not, the comparison could not see a difference it had to see: invalid (exit 2). The
    plant changes what the round blames, so a run with `--plant` is a control run of its own, not a verification. A
    planted module dropped for its plant stays `dropped` when a later difference makes every proposal `invalid`.
13. `--max-rounds <n>` (at least 1) bounds a run: before each round, when `n` rounds have run, every candidate still
    in the queue is `unverified`, with the reason "the round cap (--max-rounds n) was reached before a round decided
    it", and so is every replacement not yet tried (in the plain removals' phase, every row's replacement). An
    `unverified` proposal is never dropped and carries no patch; the proposals verified so far keep their patches. The
    restored build and the final read run as without the cap. Without it, the rounds end as step 8 says.
14. `--scope <target>` (repeated, each a `lake build` target spec: `+Mod`, `@pkg`, `@pkg/target`, `@/target`,
    `pkg/target` or `target`, with an optional `:facet`; the positional targets join the scope) narrows a run to the
    closure of the given targets, and never silently: what it cannot see is `unverified`.
    - The scope's targets are those given, and, to a fixed point, the targets in the `needs` of each library or
      executable in the scope and of the library of each module in the scope (Lake builds them before those
      modules); a package given whole (`@pkg`) brings every target it declares. Its modules are those of its
      libraries, the roots of its executables, the modules given, and every local module they import; each module
      given (`+M`) seeds the build graph as `lake build +M` finds it (a module no glob reaches), and one the graph
      lacks refuses the run. The build graph and every build of the run are the scope's: its specs, the custom facets
      of its targets and of the packages given whole, the custom module facets of its modules, and its tops. The
      scope's own targets and facets are all built and compared, as without a scope.
    - A dependent of an edited module is outside the scope when it is not in the closure of the given targets plus
      their facets: any module of the workspace's whole local graph (as without a scope) that imports the edited
      module, directly or not, and is not in the scope; any `lean_lib` outside the scope one of whose modules is the
      edited module or imports it; any `lean_exe` outside the scope whose root is or imports it; and, because Lake
      cannot see what their builds read, every custom target and every `extern_lib` outside the scope, every
      custom facet of a library, executable, external library or custom target outside the scope and every custom
      package facet of a package not given whole (the opaque dependents) — each a dependent of every edited module
      that its trace holds. An `input_file` or `input_dir` reads files, not a module's outputs, and is no dependent.
    - The trace of an opaque dependent: before the baseline, `verify` builds it once, alone (`lake build <spec>`, in
      the environment it forces, step 2, the spec's names escaped as `Name.toString` writes them, so that Lake reads
      them back exactly), with `LAKE_FETCH_TRACE` naming a file, to which Lake appends every module one of whose
      facets the build fetches, but for the facets of its source (`input`, `lean`, `header`, `imports`,
      `transImports`, `precompileImports`), one per line, as the JSON array of the components of its name: a name
      with a component such as `altr-juart` or `2nd` reads back as itself. A fetch of a module's outputs fetches its
      imports' in turn, so the trace holds every module whose outputs the build read. The dependent counts for an
      edited module only when its trace holds it. A build that fails, or a trace with a line that is not a JSON value
      or a name that is not a nonempty array of components, leaves it untraced, and fail-closed: a dependent of every
      edited module, its reason saying "(untraced: <why>)". Traces are cached in
      `.lake/usage-imports/fetch-trace/<commit>-<digest>-<toolchain>.v3.json` (version 3, `{"version": 3, "traces":
      {spec: {"modules": [names]} or {"error": why}}}`; a file of another version is not read, as version 2's traces
      ran in the caller's environment), by the workspace's git commit, the first 16 characters of the digest of the
      root package's configuration file and the first 12 of the toolchain's commit, only in a checkout whose tracked
      files match its commit; the verification lists each trace (`scope.traces`).
    - A proposal whose module has any dependent outside the scope, or whose module is not in the scope, is
      `unverified`, never verified: it is not edited, it carries no patch, and `apply` never writes it. Its reason
      names the first dependent and the count ("the module U.Out, outside the scope, depends on it (2 dependents
      outside the scope)"). Only a proposal every dependent of which lies inside the scope can be verified.
    - The verification names the scope (`scope`, section Output). A `--plant` module with a dependent outside the
      scope is refused (exit 2).
    - An executable in the scope that links an edited module is built and compared like any target: its binary
      links the module's object code, which a removed import changes, so the proposal is dropped, not verified (the
      Lake test `usageImportsVerify`, case scope-exe-inside).
    - Without `--scope`, the build graph and the builds are the whole root package's, as steps 1 and 2 say.
15. `--coverage <coverage.json>` (in place of `--out`) builds nothing but, as step 1 says, the targets that generate
    a missing source, and edits nothing. It reads the build graph of the whole workspace and the report, and writes
    one row per library of the root package taken as the scope (`@/<lib>`), and one more for the `--scope` specs
    (with the targets given) when there are any: `scope` (the specs), `modules` (the scope's), `targets`, `cone` (the
    modules of the scope whose closure holds a proposal inside it), `inside` (the proposals whose module the scope
    holds), `blocked` (how many of those have a dependent outside the scope of each kind: `module`, `lean_lib`,
    `lean_exe`, step 14), `opaqueOutside` (the opaque dependents outside the scope, which a scoped run traces; this mode
    traces none), `verifiable` (the proposals inside with no module, library or executable dependent outside: what a
    scoped run verifies at most, if every trace clears them and every build passes), and
    `verifiableIfLibByImportOnly` (the same, but counting a library outside the scope only through a module of it
    that imports the edited module, not by holding it: a hypothetical rule, which `verify` does not apply). The file
    also gives `modules` (of the whole graph) and `edited`, and names apart, in `notEditable`, the edited modules
    whose source no round may edit (step 6), which no row counts. It prints one line per row, and exits 0.
16. Progress and the record of a run. Each stage begins with a line, `stage <name> at <ms> ms`, and a memory line;
    a memory line also comes every `--progress-seconds <n>` (at least 1, default 60). The stages are, in order:
    `graph`; `generated sources` (when a source is missing, step 1); `traces` (with `--scope`); `inputs`;
    `baseline build 1`, `baseline snapshot 1`, `baseline build 2`, `baseline snapshot 2`; for each round `n`,
    `round n build 1`, `round n snapshot 1`, `round n build 2`, `round n snapshot 2`; `restored build`, `restored
    snapshot`, `final read`; and `done` once the verification is written. A memory line,
    `memory in <stage> at <ms> ms: rss <bytes> bytes, peak <bytes> bytes; largest child <pid> <name> rss <bytes>
    bytes of <k> descendants` (or `no child`), gives `verify`'s resident set and peak resident set and its largest
    descendant's resident set, from `/proc` (Linux; elsewhere `unknown`). Every line goes to the standard error and,
    with `--log <file>`, to that file too (created, or emptied, at the start).
    - With `--out`, `verify` writes the record at each stage, marked `incomplete` with the reason "the run was in
      stage <name> when this record was written": a run that is killed, even by SIGKILL, leaves the record of the
      stage it was in. Each record is written whole to `<out>.partial` and renamed over `<out>`.
    - SIGTERM: the build that runs is stopped (its supervisor kills its process and everything the build started,
      step 2), the line `SIGTERM in stage <name> at <ms> ms: stopping the build, then putting the sources back` and a
      record marked `incomplete` are written at once, and the run ends at the end of that build, or at the next stage
      when no build runs: the sources are put back, and `verify` exits 2. A build that `verify` starts without the
      supervisor (`generated sources`, `traces`) is stopped as `lake`; the compiles it started are not contained.
    - Any error that ends a run, SIGTERM included, gives the end line `end: incomplete in stage <name> at <ms> ms:
      <the error>` and a record marked `incomplete` with that error (section Output), exit 2. A compile the kernel's
      OOM killer ends fails the build, so a run ends `incomplete` in that build's stage (the Lake test
      `usageImportsVerify`, case killed-compile). A run that ends gives `end: <status> in stage done at <ms> ms`, then
      its verification.
    - The record seals the log: `run.log` names it by its SHA-256 and its count of lines when the record was written,
      the last time after the end line. `verify`'s record, its `.partial` copy and its log are neither inputs (`apply`
      does not check them) nor compared, wherever they are.
17. `--roots <roots.txt>` with `--roots-graph <graph.json>` (one or more) makes CI's required builds the root of the
    run, in place of every target the root package declares.
    - The roots file has one `+module` spec per line (`lake build`'s, the name as `Name.toString` writes it; blank
      lines aside), each a module of the workspace by the lookup `lake build +M` uses (a module no glob reaches, or an
      executable's root, is one), each once. Anything else (a line without `+`, a facet, a name that is no module of
      the workspace, a name twice, no root at all) is refused (exit 2) before any build. Each graph is CI's import
      graph, `{"schema": "lean-closure-graph/2", "modules": {module: [import, ...]}}` (machcsl's CI inventory); another
      schema, a name that does not read back, or two keys that name one module (`T.Top` and `T.«Top»`) is refused,
      and so is a root that no graph holds (the graphs are then not CI's graphs of these roots, and their importers
      would check nothing). `--roots` excludes `--scope`, target arguments and `--coverage`, and needs at least one
      `--roots-graph`, which needs `--roots`.
    - Generated sources (step 1): only a missing source in the roots' closure is generated, by a build of the targets
      its library needs, and the graph is read again, until no module of the closure is missing (a generated
      source's imports can bring more modules into it); a missing source that is still missing after that build is
      refused. A missing source outside the closure is never generated: its imports are unknown, and it counts as
      an importer outside the closure of every edited module in it (`unread`).
    - The closure of the roots is the roots, every local module they import, and the targets in the `needs` of
      their libraries (as step 14 resolves a scope). Every build of the run (the baseline, its repeat, each round's
      two, the restored build) builds the roots' specs, each written again from the name `verify` read, escaped as
      Lake reads it back (`+T.«altr-juart»` for a line `+T.altr-juart`), the custom module facets of the cone's
      modules, the custom facets of the closure's `needs` targets and of its packages, and the cone's tops in the
      closure (step 2): a target the package declares that no root reaches is never built, so its failure does not
      stop the run.
    - Each graph must be CI's graph of this tree: for every module a graph holds whose header the workspace read (the
      closure's and every other), its imports there, among the workspace's modules, must be its header's; else the
      run is refused (exit 2): "the `--roots-graph` G is not CI's graph of this tree: M imports {…} there, and {…} in
      its header". Its importers, which the fail-closed rule below walks, are made from those checked imports.
    - Coverage: every importer of an edited module inside the closure is built and compared, as step 2 says.
    - The boundary: an importer outside the closure (a module of the workspace's local graph, an executable whose
      root imports the edited one, a generated module never generated) is not built, and the record lists it under
      `roots.outside`, by kind and count, with the first; no library is listed, since a root is a module, never a
      library build, and a library's modules that import the edited one are listed themselves; the opaque targets
      outside the closure (custom targets, external libraries, custom facets) are counted once, by kind
      (`roots.opaqueOutside`), and not traced. Neither makes a proposal `unverified`: they are what CI does not
      build.
    - Fail-closed: a proposal is `unverified`, never verified, when its module is outside the closure ("the roots'
      closure does not hold M"), when no graph holds its module ("no CI graph holds M, so the importers CI builds of
      it are unknown"), or when a graph names an importer of its module, directly or not, that the closure lacks
      ("the CI importer N (graph) is outside the roots' closure (k CI importers outside it)").
    - The record (`roots`, section Output) names the roots file and each graph by path and digest, and gives the
      number of specs, the closure's size, its `needs` targets, and the boundary.

The build graph gives the cone and the blame: an importer of an edited module that the manifest leaves out, or that
only another library's or an executable's root reaches, is built and compared all the same (the Lake tests
`usageImports`, `V.Use` and `T.HeaderConsumer`, and `usageImportsVerify`, one workspace per attack of
usage-imports-verify-redteam.md).

While it runs, `verify` writes one line to its standard error (and to `--log`) as each build ends, so that a long run
shows how far it is, besides the stage and memory lines of step 16:

```
usage-imports verify: stage baseline build 1 at 1200 ms
usage-imports verify: memory in baseline build 1 at 1210 ms: rss 412000000 bytes, peak 412000000 bytes; no child
usage-imports verify: memory in baseline build 1 at 61210 ms: rss 415000000 bytes, peak 415000000 bytes; largest child 4242 lean rss 2100000000 bytes of 37 descendants
usage-imports verify: baseline build 1: exit 0 in 1650000 ms, 9313 modules compiled; snapshot of 30214 files in 52000 ms; cone 8702 modules, 934 edited
usage-imports verify: baseline build 2: exit 0 in 1610000 ms, 9313 modules compiled; snapshot of 30214 files in 51000 ms
usage-imports verify: round 1 (removals): 934 tried, 934 edited, cone 8702 modules: builds exit 0/0 in 1600000/1590000 ms, 9313/9313 modules compiled; snapshots in 52000/51000 ms
usage-imports verify: round 1: 12 dropped
usage-imports verify: round 1 record: {"build":0,"compiled":[9313,9313],"differ":12,"differFirst":[...],"dropped":12,...,"split":false,"tried":934}
usage-imports verify: restored build: exit 0 in 1620000 ms, 9313 modules compiled
usage-imports verify: end: dropped in stage done at 8100000 ms
```

A round's verdict is `passed`, `<n> invalid, as its two builds differ`, or `<n> dropped`, with `, the group split in
halves` when nothing named a candidate (step 8). Then `round <n> record: <json>` gives the round in brief, so that a
run can be diagnosed while it runs: its `kind`, the sizes of its group (`tried`) and edits (`edited`), its two exits
(`build`, `repeat`), and the count and first 20 entries of what differed between its two builds (`nondeterministic`,
`nondeterministicFirst`), of what differed from the baseline with how many candidates each blamed (`differ`,
`differFirst`, modules then files), made `invalid` and dropped (`invalidFirst`, `droppedFirst`), whether it split
(`split`), and its builds' milliseconds and modules compiled (`ms`, `compiled`). The verification is written
at the end; before it, the record of step 16.

### Output: the verification

```json
{"version": 3, "revision": 35, "status": "dropped",
 "githash": "<the githash of the toolchain verify ran under>",
 "source": {"dir": "/src/machcsl-riscv", "commit": "<40 hex digits, or null>", "dirty": false},
 "toolchain": {"githash": "<as githash>", "sysroot": "<the sysroot>",
               "files": [{"path": "<sysroot>/bin/lean", "digest": "<sha256>:<size>"}]},
 "environment": {"inherited": [{"name": "HOME", "digest": "<sha256>:<size>"}],
                 "lake": [{"name": "LEAN_PATH", "value": "<as Lake sets it>"}],
                 "build": [{"name": "LAKE_USAGE_CUTOFF", "value": "false"},
                           {"name": "LAKE_ARTIFACT_CACHE", "value": "false"},
                           {"name": "LAKE_COMPILE_ENV_DIR", "value": "<a directory of the run>"},
                           {"name": "LEAN_BACKTRACE", "value": "0"}]},
 "inputs": {"manifest": {"path": "manifest.json", "digest": "<sha256>:<size>"},
            "report": {"path": "report.json", "digest": "<sha256>:<size>"},
            "files": [{"path": "MachCSL/Foo.lean", "digest": "<sha256>:<size>"}],
            "own": ["verify.json", "verify.json.partial"], "created": []},
 "targets": [], "specs": ["@/MachCSL", "+MachCSL.Top"],
 "baseline": {"build": 0, "repeat": 0, "ms": {"build": [1650000, 1210000], "snapshot": [52000, 51000]},
              "compiled": [9313, 9313], "files": 30214, "tree": "<sha256>:<size>", "modules": [
   {"name": ["MachCSL", "Foo"], "outputs": {"olean": "<sha256>:<size>", "ilean": "<sha256>:<size>",
                                            "c": "<sha256>:<size>", "log": "<sha256>:<size>"}}]},
 "rounds": [
  {"kind": "removals", "edited": [["MachCSL", "Foo"], ["MachCSL", "Qux"]],
   "tried": [["MachCSL", "Foo"], ["MachCSL", "Qux"]], "build": 0, "repeat": 0, "nondeterministic": [], "invalid": [],
   "built": [{"name": ["MachCSL", "Foo"], "outputs": {"olean": "<sha256>:<size>", "ilean": "<sha256>:<size>",
                                                      "c": "<sha256>:<size>", "log": "<sha256>:<size>"}}],
   "differ": [{"name": ["MachCSL", "Qux"], "outputs": ["olean"], "blamed": [["MachCSL", "Qux"]]}],
   "dropped": [["MachCSL", "Qux"]], "split": false,
   "ms": {"build": [1190000, 1200000], "snapshot": [51000, 52000]}, "compiled": [9313, 9313]},
  {"kind": "removals", "edited": [["MachCSL", "Foo"]], "tried": [["MachCSL", "Foo"]], "build": 0,
   "repeat": 0, "nondeterministic": [], "invalid": [], "built": [], "differ": [], "dropped": [], "split": false,
   "ms": {"build": [1180000, 1190000], "snapshot": [51000, 51000]}, "compiled": [9313, 9313]}],
 "restored": {"build": 0, "ms": 1200000, "compiled": 9313},
 "rows": [
  {"name": ["MachCSL", "Foo"], "remove": "verified", "replace": "none", "reason": null,
   "patch": {"file": "MachCSL/Foo.lean", "before": "<sha256>:<size>", "after": "<sha256>:<size>",
             "remove": [["MachCSL", "Spare"]], "add": [],
             "lines": [{"line": 3, "before": "import MachCSL.Spare", "after": "                    "}]},
   "proposal": {"remove": [["MachCSL", "Spare"]], "replace": null}},
  {"name": ["MachCSL", "Qux"], "remove": "dropped", "replace": "none",
   "reason": "round 1: the outputs of MachCSL.Qux differ (olean)", "patch": null}],
 "edits": [{"name": ["MachCSL", "Foo"], "file": "MachCSL/Foo.lean", "before": "<sha256>:<size>",
            "after": "<sha256>:<size>"}],
 "determinism": {"build": 0, "differ": []},
 "plant": null,
 "errors": []}
```

- `status`: `verified` (exit 0), `dropped` (exit 1: some proposal dropped), `unverified` (exit 1: none dropped, and
  some left `unverified` by `--max-rounds`, `--scope`, `--roots`, or a source no round may edit), or `invalid` (exit 2:
  an error, or a row with an `invalid` proposal). A record of a run that has not ended, or that an error or SIGTERM
  ended (step 16), is `{"version": 3, "status": "incomplete", "reason": <why>, "rows": [], "errors": [{"module": null,
  "reason": <why>}], "run": ...}` (exit 2 at its end), and `apply` refuses it.
- `run`: `elapsedMs`, `stage` (the stage it was in; `done` in a verification), `signal` (`SIGTERM`, or `null`),
  `peakRssBytes` (`verify`'s peak resident set) and `peakChildRssBytes` and `peakChild` (the largest resident set a
  descendant was seen with, and its name), as of the memory lines so far; and `log`: `null` without `--log`, else
  `{"path", "sha256", "lines"}`, the log when the record was written.
- `scope`: `null` without `--scope`; else `specs` (the specs given, the positional targets included), `modules`
  (how many modules the scope holds), `targets` (each `{"package", "target"}`, sorted), `packages` (given whole), and
  `outside`, one entry per edited module the scope leaves `unverified`: `name`, `count` (its dependents outside the
  scope; 0 for a module the scope does not hold), `first` (the first dependent: `kind`, and `module`, or `package` and
  `target`, with `facet` for a facet, and `untraced` with why for an opaque dependent without a trace; or `null`), and
  `kinds` (the count by kind: `module`, `lean_lib`, `lean_exe`, `extern_lib`, `target`, `facet`); and `traces`, one
  entry per opaque dependent: `kind`, `package`, `target` and `facet` as in `first`, `spec`, `modules` (how many
  modules its trace holds, or `null` when it has no trace), `error` (why, or `null`) and `cached`. Every name here is
  the JSON array of its components, as everywhere in these files.
- `roots`: `null` without `--roots` (and `scope` is `null` with it); else `file` and `digest` (the roots file as
  given, `<sha256>:<size>`), `specs` (how many), `closure` (how many local modules the closure holds), `targets` (how
  many `needs` targets it holds), `graphs` (each `{"file", "digest", "modules"}`), `outside` (one entry per edited
  module with an importer outside the closure, a CI importer outside it, no graph holding it, or itself outside it:
  `name`, `inClosure`, `inGraphs` (whether a graph holds it), `count` and `kinds` of its importers outside the closure
  (`module`, `lean_exe`), `unread` (the generated modules outside the closure, whose imports are unknown,
  that it counts), `first`, `ci` (how many importers the graphs name that the closure lacks) and `ciFirst`
  (`{"module", "graph"}`, or `null`)), and `opaqueOutside` (the opaque targets outside the closure, counted by kind).
- `githash`: `Lean.githash` of the toolchain `verify` runs under, which built everything it compares.
- `source`: the workspace's root directory (its real path), its git `HEAD` commit (`null` outside a git repository),
  and whether its tracked files differed from that commit when `verify` began (`git diff HEAD`). A pull request of a
  cut cites the Job that ran `verify` with this commit, the patches of `rows[]`, and the per-module digests of
  `rounds[].built`.
- `toolchain`: the githash, the sysroot, and the digest of each of its binaries that builds what `verify` compares:
  `bin/lean`, the running `lake`, and every `libleanshared` file of `lib/lean`.
- `environment`: what the builds ran in. `inherited`: every variable of `verify`'s environment (from
  `/proc/self/environ`, or `env -0`), sorted by name, with the digest of its value, so no secret is written;
  `lake`: the variables Lake sets for the processes it starts (`Workspace.augmentedEnvVars`); `build`: those `verify`
  sets for its builds.
- `compileEnvironment`: the environment of the baseline's compiles (step 5): each variable and the digest of its value,
  with the number of compiles that had it.
- `inputs`: the manifest and the report, each by its path as given and its digest; `files`, every file of the
  workspace outside `.git`, `.jj` and `.lake` directories when `verify` began (tracked or not; not `verify`'s own
  record and log), by its path in the workspace, with its digest; `own`, `verify`'s record, its partial copy and its
  log, by their paths in the workspace, when they are in it; and `created`, each file outside those directories that
  the final read found and `files` lacks (one `verify`'s builds wrote there), by its path.
- `targets`: the targets given; `specs`: every target spec of the builds (step 2).
- `baseline`: the exit codes of the baseline's two builds (`build`, `repeat`), the milliseconds of each build and of
  each snapshot after it (`ms`: `{"build": [..], "snapshot": [..]}`), how many modules each build compiled
  (`compiled`: one compile environment each, step 2), the number of files of its snapshot and the digest of its listing
  (each path and digest, sorted, one per line), and every module of the cone with the digests of its files by kind
  (those step 4 compares).
- `rounds[]`, in order: `kind` (`removals` or `replacements`), `edited` (the modules whose source the round changed),
  `tried` (the group the round added to the candidates verified before it), `build` and `repeat` (the exit codes of
  its two builds), `nondeterministic` (what differed between its two builds: `{"name", "outputs"}` for a module,
  `{"path"}` for another file) and `invalid` (the candidates that made invalid), `built` (every module of the cone with
  the digests of its files after the round's first build), `differ` (each module that differs from the baseline, its
  kinds that differ, `missing` for an `.olean` the build did not write, and the candidates it blamed; or each other
  file, by `path`, and the candidates it blamed), `dropped`, `split` (whether the group was split in halves), and `ms`
  and `compiled` (as the baseline's).
- `restored`: the restored build's exit code (`build`), its milliseconds (`ms`) and how many modules it compiled
  (`compiled`).
- `rows[]`: one per row of the report, in its order: `remove` and `replace` are each `verified`, `dropped`, `invalid`,
  `unverified` or `none` (no such proposal); `reason` gives the first reason, or `null`; `patch` is `null` unless a
  proposal of the row is verified, and then gives the file (relative to `source.dir`), the digests of its source before
  and after the edit, the imports blanked (`remove`) and added (`add`), and each line the edit changed, before and
  after. A row with a patch has `proposal`, the row's proposals as the report gives them: `remove`, the plain
  removal's imports, and `replace`, `null` or the replacement's `remove` and `add`. The patch's `remove` is the plain
  removal's imports when `remove` is `verified`, then the replacement's when `replace` is; its `add`, the
  replacement's when `replace` is.
- `edits`: the edit set `apply` writes whole: one entry per row with a patch, with its `name`, its patch's `file`, and
  that file's digests `before` and `after` the edit.
- `determinism`: `build`, the first nonzero exit of a build that repeated another (0 when every repeat held), and
  `differ`, each module (`name`, `outputs`) or other file (`path`) that differed between two builds of the same
  sources, with `when`, one of exactly: `baseline`, `round <n>` (`n` the round's number) and `restored`. A round's
  repeat lists every output that differed between its two builds; the baseline lists what differed between its two;
  the restored build lists only the outputs and files not listed before. Each entry makes every proposal `invalid`
  (steps 5, 7, 10).
- `plant`: `null`, or `{"module": name, "detected": bool, "outputs": [kinds]}`.
- `errors[]`: `{"module": name or null, "reason": text}`.

## `apply`

`lake usage-imports apply --verification <verify.json>` writes the patch of every verified row of the verification,
and nothing else, all or none. First, every recorded input (`inputs.files`, joined with `source.dir`) must have its
recorded digest, and every file of the workspace outside `.git`, `.jj` and `.lake` directories must be one of
`inputs.files`, `inputs.created` or `inputs.own`: a file added since (a new importer of an edited module, a file a
compile reads) is a tree no build of `verify` compared. Each patch must check: its file must have the patch's `before`
digest, the edit, derived again from that source and the patch's `remove` and `add` (`verify`, step 6), must give its
`after` digest, and the file must be writable. Then a `python3` writer, for each target, creates a temporary file in
the target's directory under a name
no file has (`O_CREAT|O_EXCL|O_NOFOLLOW`: it neither replaces an existing file nor follows a link), writes the new
bytes, gives it the target's mode and, where the user may, its owner, and syncs it. Before the first rename it writes
a journal, `<verify.json>.journal` (exclusive create, synced): each target's original bytes, mode, owner and temporary
file. Then it renames each temporary file over its target, syncs the directories and removes the journal. A failed
rename puts every original back at once. An apply stopped between its renames (killed, a crash) leaves the journal:
the next `apply` of that verification puts every target back to its original bytes, mode and owner, removes the
temporary files, removes the journal, says how many files it put back, and exits 2 without applying; the run after
applies. Last, every target is read back and must hold its `after` bytes; if one does not, every original is put
back. It refuses (exit 2, naming the file and leaving the tree as it was) a verification this toolchain's `verify`
did not make: whose `version` is not 3, whose `revision` is not 35, whose `githash` or `toolchain.githash` is not this
toolchain's, or whose `environment.build` is not exactly the environment this toolchain forces (step 2, its
`LAKE_COMPILE_ENV_DIR` the run's own): a record of another toolchain certifies what that toolchain saw, so verify
again. It refuses a verification whose `errors` is not empty, and one with any `determinism.differ` entry (a module or
a file not a function of the sources may depend on any edit, step 5). It refuses, by the row's name, an edit set that
is not whole or not bound to its files: a row with a `verified` proposal but no patch; an entry of `edits` without a
row whose patch it is, or a patch without its entry; a patch whose `file`, `before` or `after` is not its entry's;
a patch whose file is not a source of the row's module (a path that does not end with the module's components and
`.lean`); a patch on a row none of whose proposals is `verified`; and a patch that is not exactly the operations of
the row's verified proposals (a verdict changed, absent or malformed, a `proposal` absent or changed). It reads these
and computes none. And it refuses a recorded input that changed, a file added to the workspace, a file that is not
the source `verify` edited (a patch applied already, a source edited since, or another form of the cut), an edit that
does not give the source `verify` built, a file it cannot write, a temporary file or a rename that fails, a target
that does not read back, and two patches of one file (by real path).
It prints a line per file written, then the digest of the recorded environment (`environment` and
`compileEnvironment`) for a caller to compare with its own, and exits 0.

## Threat model

Trusted: the workspace's build configuration (its lakefile, its targets and facets, the environment it is built in,
`LD_PRELOAD` and every other configured variable), the toolchain, and the user's own commands. `verify` guards against
wrong proposals from the tool itself, against nondeterminism, and against accidental differences of environment or
input between its builds. It does not defend against a build configuration written to defeat it: such a
configuration can make any build give any output, and no comparison of outputs can see through it. VerifyRedTeam's
cases of that kind are out of scope, and `verify` has no code for them:

- 57: a library preloaded into the build (`LD_PRELOAD`) whose constructor starts a process with `CLONE_PARENT`, so
  that it is no child of the supervisor and can change the workspace after `verify` reads it.
- 64: targets that compile the original bytes of an edited source and write the edit back before the snapshot, so
  that what `verify` reads back is the edit it wrote while the build compiled another source.
- 60: a variable set by hand in a user's own `lake env lean`, outside any build `verify` runs.
- 52: a nested child subreaper that outlives its parent; `verify` already refuses the build, as the process is left
  running when the build ends.

## Limits

`verify` is the check: after the builds of an edit it accepts, no file of the workspace differs from the baseline's
but the edited modules' sources and the parts of their files that carry their headers. What it does not cover:

- What no target of the root package builds: a built-in facet that no target builds by default (a library's static
  or shared library, a module's object file when no executable or library needs it), and targets of other packages.
  A symbolic link in the workspace is neither followed nor compared.
- Modules the workspace does not build (no library or executable lists them or reaches them through imports), and
  packages outside the workspace: a downstream repository that imports an edited module is not built.
- The edits it built are its patches, applied together (`apply`): a pull request that deletes the import lines moves
  every later position in the file, which its declaration ranges and `.ilean` record, and a subset of the patches is
  a tree no build compared.
- One toolchain, one machine, one Job, one environment. `verify` records the environment's variables (by digest),
  each compile's environment and the workspace's files it ran with, and certifies the builds in them; `apply` checks
  the recorded files but cannot know the environment of a later build. A compile that depends on a variable or a file
  outside the workspace can differ elsewhere. The cut's own full build in CI catches a failure there; a silent
  difference there is not covered. Elaboration close to a heartbeat limit is not a function of the source alone:
  heartbeat counts follow heap layout (LINUX-4034), so a compile near its limit inside `first` or `try` can take
  another branch on another machine or toolchain.
- Files outside the workspace's root directory. A build's writes there are not snapshotted or compared, so a proposal
  that changes only such a file is still verified (VerifyRedTeam's case 27); reads from there are the previous limit.
- A writer `verify` did not start (another process running at the same time) that changes the workspace between two
  of `verify`'s reads. The final read (step 10) refuses a change after the last snapshot, and a change between two
  snapshots shows as a difference, but what such a writer does inside a build is not contained.
- Nondeterminism that two builds of the same sources do not show: each side is built twice, so what differs between
  them is seen, and what happens to agree twice is not. A module whose outputs agree by chance in every build of a run
  passes (VerifyRedTeam's case 09: 11 runs found it `invalid` and the twelfth verified it; over 8 cold builds its
  outputs took one value 6 times and another 2 times). What is seen makes every proposal of the run `invalid`.
- A message log that is not a function of the sources (a time, a counter, a panic's backtrace when `LEAN_BACKTRACE`
  is not 0) differs between two compiles, and every module compiles in every build, so it makes every proposal of
  the run `invalid` or drops the round's group: the module must be fixed or the noise removed from the builds.
- Its verdicts hold for builds under the environment it forces (`environment.build`: `LAKE_USAGE_CUTOFF=false`,
  `LAKE_ARTIFACT_CACHE=false`, `LAKE_COMPILE_ENV_DIR`, `LEAN_BACKTRACE=0`). A module whose elaboration reads one of
  those variables (`IO.getEnv`, `System.getEnv`, with that name or a name computed at run time) can give in an
  ordinary build a log or output that no build of `verify` gave: it is outside the guarantee.
- A file no module owns that differs from the baseline (an executable, a custom target's output) names no candidate:
  its round is split in halves down to the single candidate that changes it (step 8), which costs about log2 of the
  group's size extra rounds per such candidate, two builds each.
- Cost. Every build compiles every module of the build graph (step 2): the baseline's two, each round's two and the
  restored build each cost a build of the whole graph, so a run of `r` rounds costs `2r + 3` such builds. The record
  gives each build's milliseconds and the modules it compiled (`baseline`, `rounds[]`, `restored`). The records
  `analyze` reads exist only from a build with the cutoff on, and `verify` builds with it off, as a build with the
  cutoff on may skip relinking an executable or re-running a target over a module whose interface did not change, and
  compare a stale output as unchanged. The artifact cache stays off for every build (`LAKE_ARTIFACT_CACHE=false`): a
  build that restored a module from a cache would compile nothing, and the repeat builds of step 5 and step 7 would
  compare a restore with itself.
- An edited module's `.olean` is compared by saving both again with empty imports: two files whose objects are equal
  but shared differently would compare unequal, which drops a proposal that held and never accepts one that did not.

What makes `analyze` propose less than it could, or propose what `verify` then drops:

- An incomplete record keeps its module and every analyzed module of its closure `unchanged`.
- Toolchain modules carry no usage digests (`State.hasEntries`), so no record shows what a compile read of them: every
  toolchain module of a closure counts as read. An import that is the only path to a toolchain module is kept, or is
  replaced by an import of that toolchain module.
- Whole-state reads. Every compile records a read of the whole state of some extensions (the parser, macros, the
  attribute table and others, read when imports load): every module that provides entries for one of them is needed
  by every module that reaches it. Such modules are kept wherever they are reached.
- A module that gives a non-local attribute through the `attribute` command (its `indirect`, which the cutoff itself
  relies on to rebuild an importer when such a module changes) is kept for every reader that read a module whose
  declaration it marks, whichever declaration the reader looked up; one that marks a toolchain module's declaration is
  kept for every reader that reaches it. A metaprogram that adds entries for an imported declaration another way is
  not seen as a giver, by `analyze` or by the cutoff.
- A read of an import's own deprecation entry or package by the compile's code is taken for the import's bookkeeping
  (section `project`, `reads`), and `verify` drops the proposal that loses it.
- A read that depends on the header, the import order or the module count and that no recorder names (an
  enumeration of the imported modules, a module index, a native initializer's side effect; usage-imports-order-redteam.md)
  is not predicted: a plain removal keeps every order, and `verify` sees what the rest changes.
- Specialization-cache lookups (`specLookups`) are not needs: a removed provider makes the compiler specialize
  locally, which changes code, and `verify` drops such a proposal.
- A module outside the manifest that imports an analyzed module cannot be protected by the analysis: its reads are
  not in it. `verify` builds it (section `verify`, the build graph) and drops a proposal that changes it.
- Reach for analyzed modules is Lean's for a legacy importer (section Reach); a module-system file is not analyzed.
