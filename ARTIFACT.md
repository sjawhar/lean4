# The tested toolchain of `lake usage-imports`

The toolchain that a green build Job made from this branch, with `lake usage-imports` tested in it. A later green
toolchain replaces this record.

- Implements: INTERFACE.md Revision 35: Revision 23's `--scope`, `--coverage`, progress, records and `--roots`; the
  deep review's generated sources and `--roots` checks (24); the quality, deep and final gates on 932e1358 (25); a
  library's binary owned by its linked modules and a cut reach blamed on its cut (28); the deep and quality gates on
  fd3e1129 and 87f55b58 (29, 30: the replacement-phase fallback, a cut blamed only on a removal that took its module
  out), with each round's brief record in the progress log; the deep gates on 4802c118 and 6afd112e (31, 32: noise is
  removed from the builds, a panic's backtrace by `LEAN_BACKTRACE=0`, not excepted); the deep gate on 0215808987be
  (33: the guarantee's environment); the deep gate on a81c899a33e5 (34: every difference outside a round's cone is
  compared; `apply` writes a patch only when it is exactly its row's verified proposals, from a record this
  toolchain's `verify` made); SpeedLead's review of 2f12418a916a (35: every build, the generation of a source and the
  scope's traces included, in the forced environment; every module of the build graph compiled and compared in every
  build; any difference between two builds of the same sources makes every proposal `invalid`, and the restored-build
  passes of 26 to 30 are gone; `apply` takes only the whole edit set bound to its files, and no file added to the
  workspace; record version 3); and analyze's linear reach checks and discovery orders in module indices
  (`1e00bd15b149`, `33583b608b03`). `.usage` version 21, the base's.
- Commit built: `c28af4c2a9360c3d44c4c0865f45924bd0ac6062` (sjawhar/lean4 `linux-2221/usage-imports`).
- Lean core: as at the base, `59bd785f9649`; since `c7d620eb5173` only `src/lake/Lake/CLI`, ARTIFACT.md,
  INTERFACE.md and the Lake tests changed. The toolchain differs from the base's in Lake alone: `Lake.UsageSidecar`
  and its `parse?` are public; the CLI has `lake usage-imports`; `Lake.compileLeanModule` writes the environment of
  each compile to `LAKE_COMPILE_ENV_DIR` when that variable is set (`src/lake/Lake/Build/Actions.lean`); and
  `Lake.recBuildWithIndex` appends each module whose outputs a build fetches, as the JSON array of its name's
  components, to `LAKE_FETCH_TRACE` when that variable is set (`src/lake/Lake/Build/Index.lean`, `traceModuleFetch`).
- Toolchain archive (the build Job's stage 1, `tar` of `build/release/stage1`, zstd):
  `gs://theorem-build-io/out/linux/release-integration/c28af4c2a9360c3d44c4c0865f45924bd0ac6062/toolchains/usage-imports-main-vgjt7-sqv7f.tar.zst`,
  1,048,392,339 bytes, SHA-256 `2800d1dcff160573fba01d25702c10655ed91e04e63ae7192ef93907b01a48d0` (the Job's
  receipt); the same bytes under `in/`, which build Jobs can read, as `toolchain-c28af4c2a936-2800d1dcff16.tar.zst`,
  generation `1798135659970181`.
- `lean --githash`: `c28af4c2a9360c3d44c4c0865f45924bd0ac6062`.
- `lake --version`: `Lake version 5.0.0-src+c28af4c (Lean version 4.36.0)`.
- Job: `usage-imports-main-vgjt7` in `builds-linux`, 2026-12-24T17:34:50Z to 18:07:16Z: a clean build exit 0 (release
  preset, `-DWFAIL=ON`), githash checked, toolchain uploaded; Lake tests `usageImports` and `usageImportsVerify` (98
  cases) exit 0. Memory peak 17,998,602,240 bytes. Result archive
  `gs://theorem-build-io/out/linux/release-integration/c28af4c2a9360c3d44c4c0865f45924bd0ac6062/build/usage-imports-main-vgjt7-sqv7f.tar.zst`.
- Revision 35, red first (fast loop, server `12241618-e3502d`, runs `/work/jobtpl-fast/runs/srv-12241618-e3502d-N`):
  the new cases (`09da7cd33277`, run 1 as `5574972fc426`, whose fixture still read record version 2) on
  `2f12418a916a`'s code, `7d73c650296c`'s: `apply-ops` writes T.Edit's patch with T.Other's patch deleted (exit 0),
  `apply-new-file` takes the record after T/NewConsumer.lean is added, `apply-guard` names the old cone guard,
  `gen-env`'s generation sees `1 unset`, `scope-env` verifies T.Edit under a caller with `LEAN_BACKTRACE=1`, and
  `determinism-outside`, `sampling-noise` and `sampling-reader` verify T.Edit. On the fix's tree (`fbb80fddbe98`, the
  same as `c28af4c2a936`'s), `usageImportsVerify` passes whole, the eight with the existing cases that Revision 35
  changed (run 10, 98 cases), and so does `usageImports` (run 8, its tests as in run 10). Controls on `c073d9e36e99`
  (the fix's code; server `12241733-19175b`, runs
  `/work/jobtpl-fast/runs/srv-12241733-19175b-N`), each failing its case: `scratch/ui-r35-ctl-conemods`
  (`d69b6e810036`, each build compiles the cone's modules only; run 1: `sampling-reader` verifies T.Edit),
  `-anylocal` (`3007614344be`, a baseline difference makes only its own module's proposal invalid; run 2:
  `determinism-outside` builds a round), `-applydiffer` (`b0955f806f5e`, `apply` takes `determinism.differ` entries;
  run 3: `apply-guard`'s first entry applies), `-nobind` (`f4151eec20c5`, the patches not bound to `edits`; run 4:
  `apply-ops`' missing patch applies), `-nomember` (`69a58505eaf7`, the workspace's files not checked; run 5:
  `apply-new-file`'s new importer applies), `-noforce` (`8be22c2c4d3c`, the generation and the traces without the
  forced `LEAN_BACKTRACE` and compile directory; run 6: `gen-env` and `scope-env` fail).
- Revision 34, red first (fast loop, server `12241344-584055`, runs `/work/jobtpl-fast/runs/srv-12241344-584055-N`):
  the tests (`2c7b0346c602`, `b365dc02d964`) on `a81c899a33e5`'s code, `cf88bf597059`'s, with the record version
  check of that code (`scratch/ui-r34-red-oldversion`, `559514b54398`; run 6): `apply-ops` fails at its first plant
  (`apply` writes T.Edit's patch with its replacement `dropped`, exit 0), and `rv7-orig-coincide` and
  `restored-log-step` verify T.Edit and T.Other (rule (a) excepts the value the original sources gave). On
  `7d73c650296c`, those three and `restored-log`, `restored-olean-after-log`, `restored-log-limit` and
  `excepted-olean` pass (run 7). Controls, each failing its case: `scratch/ui-r34-ctl-noops` (`914b1b47e204`, the
  patch's operations not checked; run 8: `apply-ops`'s first plant writes), `-noident` (`3c186a0f5092`, version,
  revision and githashes not checked; run 9: the operation plants refused, the version plant writes), `-noenvcheck`
  (`59c3c9278706`, `environment.build` not checked; run 10: the operation and identity plants refused, the
  environment plant writes), `-seenexcept` (`9ef6c7e2cf56`, rule (a) back; run 11: `rv7-orig-coincide` verifies
  T.Edit). The server stopped before the two suites; the clean build ran them.
- Revision 33, red first (fast loop, server `12241227-14720f`, runs `/work/jobtpl-fast/runs/srv-12241227-14720f-N`):
  `apply-guard` at `6bf983d3574f` on `115d78e400f7`'s code (run 6): `apply` writes T.Edit's patch on its row made
  `unverified` (SpeedLead's capped-with-patch), exit 0. On `cf88bf597059`, `apply-guard`, `restored-log-cap` and
  `max-rounds` pass (run 5), as do `usageImports` (run 9) and `usageImportsVerify` (run 10). Controls, each failing
  `apply-guard`: `scratch/ui-r33-ctl-noverdict` (`93c1c20fedd2`, a patch written whatever its row's verdict; run 7:
  `apply` exits 0) and `-noenv` (`32e5cdd21c10`, the record's `environment.build` without `LEAN_BACKTRACE`; run 8).
  The forced environment was in the record already at `115d78e400f7` (`environment.build`, the same array the builds
  run with); `apply-guard` now pins it. The `origDigests` comment (finding 3) changes no behaviour, so no test or
  control can tell it.
- The census of readers of `LEAN_BACKTRACE` over the whole runs' roots (machcsl-riscv `83a956a2`, CI's 1,330 roots,
  a closure of 56,713 modules; Jobs `usage-imports-btcensus-nblmb`, `-btclass-qjpcx`, `-btdeps-jfmhg`,
  `-btgen-q6dx8`, `-btgen2-9l2kw`, each streaming the sources inside the Job): 0 readers.
  - The tree (`tree-machcsl-83a956a2-8eb9a6660ad6.tar.gz`): 91,458 `.lean` files, holding 56,220 of the closure's
    modules. `LEAN_BACKTRACE` in a `.lean` file: 0. `IO.getEnv`/`System.getEnv`: 16 calls; 14 name a literal, none
    `LEAN_BACKTRACE`; 2 name a value computed at run time, both in CI tools that are no module of the closure:
    `tools/axiom_olean_check.lean:107` (run by `#eval`; its `get v` is called with `AXIOM_OLEAN_LIB`,
    `AXIOM_OLEAN_CACHE`, `AXIOM_OLEAN_STATS`, `AXIOM_OLEAN_HASH`) and `tools/ci-gate/legacy_sorry_exceptions.lean:64`
    (run from `main`; its `path key` is called with `LEGACY_SORRY_REQUEST`, `LEGACY_SORRY_ALLOW`,
    `LEGACY_SORRY_RECEIPT`). A bare `getEnv` with an argument: 0. In 27,643 other files, `LEAN_BACKTRACE` once: a
    Python test that sets it for its own subprocess.
  - The dependencies at the manifest's revisions, fetched from GitHub in the Job: Qq `6d26f8bb` (28 `.lean`), batteries
    `4453b52d` (271) and iris-lean `be8675ea` (315): `LEAN_BACKTRACE` 0, `IO.getEnv` 2, both literal, in batteries'
    `scripts/`, no module of the closure. They hold 490 of the 493 closure modules the tree lacks.
  - The other 3 (`Linux.Model.Draft.ExecCtxInstJointWGen`, `Linux.UnitTest.Boot.KthRootBootGen`,
    `Linux.UnitTest.WitnessH.Gen.HValsLaws`) are generated in the build by `tools/unittest/gen_w2.py`,
    `gen_kthroot_boot.py` and `gen_hvals_laws.py`, whose text holds no `IO.` and no `LEAN_BACKTRACE` (its two `getEnv`
    are Lean's environment, with no argument): covered by their generators, not by the generated text.
- Revision 32, red first (fast loop, server `12240619-74a5db`, runs `/work/jobtpl-fast/runs/srv-12240619-74a5db-N`):
  the tests (`ea5a3774f693`, run 1 as `d36df6e66847`) on `bf9f63cb08cb`'s code: `rv7-noise-edit`, `rv7-noise-edit2`
  and `rv7-coincide` end `verified` (rule (b) excepts V.Z's log, which carries the edit's change), `rv7-step-olean`
  verifies T.Edit, `panic-outside` excepts V.Z's log and records it at `round 1` (its panic's backtrace differs from
  one compile to the next), and `so-noise` and `log-outside` verify; `rv7-orig-coincide` passes (rule (a)'s limit,
  pinned). On `115d78e400f7`, all fourteen of those and the related cases pass (run 6), and so do `usageImports`
  (run 9) and `usageImportsVerify` (run 10). Controls, each failing its case: `scratch/ui-r32-ctl-noback`
  (`8e65a9585571`, no `LEAN_BACKTRACE=0`; run 7: `panic-outside` drops T.Edit for V.Z's log), `-logexcept`
  (`378085cbf225`, an out-of-cone log excepted as rule (b) did; run 8: the three rv7 log cases verify T.Edit).
- The cause of Revision 32, from hfpkm's `verify.log` (Lake's output, Jobs `usage-imports-er85log-ktrdq` and
  `-mjgs9`): Linux.Model.Draft.ExecReceipt85's three compiles (baseline build 1, round 1's first build, the restored
  build) give logs of 206 lines that differ in 200, and are equal once each backtrace frame's absolute address
  (`[0x…]`) is masked: a panic at its line 133 (`Iris.ProofMode.Hyps.remove`, "variable not found", LINUX-2266),
  printed twice with a backtrace. `lean_panic_fn` prints no backtrace when `LEAN_BACKTRACE=0`
  (`src/runtime/object.cpp` 180-184).
- Revision 31, red first (fast loop, server `12240418-ac546a`, runs `/work/jobtpl-fast/runs/srv-12240418-ac546a-N`):
  `7e819267e9f5` on `da99ba2a05da`'s code (run 1): `so-log`, `so-src` and `so-warn` end `verified` (V.Z's log, which
  the edit changed through T's shared library, excepted), `seen-olean` verifies T.Edit (V.W's `.olean`, seen to differ
  in the baseline and changed by the edit, excepted), and `so-noise` and `log-outside` record no `round 1`
  difference. On `bf9f63cb08cb`, those six and `log-inside`, `olean-outside`, `round-repeat-queued`, `excepted-olean`,
  `restored-log` and `restored-log-cap` pass (run 5), and so do `usageImports` (run 9) and `usageImportsVerify` (run
  10). Without rule (a), the value a build of the original sources gave (the first cut, `bdce75b0d512`, run 2),
  `restored-log` and `excepted-olean` fail: a log that changes once and stays is the same in two compiles, so only
  the restored build's value shows it is not the edit's. Controls, each failing its case: `scratch/ui-r31-ctl-`
  `norecompile` (`ba97ad54b08d`, every kind of a module compiled again taken as noise; run 6: `so-log` and
  `seen-olean` verify), `-norecord` (`c0a2afff455d`, the noise not recorded; run 7: `so-noise` has no `round 1`
  entry), `-anyseen` (`290e4a9bdd5d`, a seen output excepted whatever its value; run 8: `seen-olean` verifies).
- Revision 30, red first (fast loop, server `12240113-4e8450`, runs `/work/jobtpl-fast/runs/srv-12240113-4e8450-N`):
  `dcb10a6880a6` on `87f55b58`'s code (run 2): `round-repeat-queued` makes T.Edit `invalid` (and verifies T.Other on
  a T.M that did not repeat), `cut-bystander` drops T.Z, `replace-fallback` makes T.Edit's plain removal `invalid`,
  and `apply-guard` takes an empty cone; `cf4851072af8` on `0f43e62f27f1` (run 12): no round record in the log;
  `bec55879a19d` on `805b6e900c04` (run 16): `log-outside` splits round 1 on T.Noisy's log. On `0f43e62f27f1`, the new
  cases pass (run 1), `usageImports` (run 9) and `usageImportsVerify` (run 10) pass, and its clean build
  `usage-imports-main-4wd6x` passes both suites; on `805b6e900c04`, `round-repeat-queued` and `round-repeat-verified`
  pass with the round log (run 14), and its clean build `usage-imports-main-w8xfv` passes both suites; on
  `da99ba2a05da`, `log-outside`, `log-inside`, `olean-outside`, `round-repeat-queued` and `restored-log` pass (run 15)
  and `usageImports` passes (run 20). Controls, each failing its case: `scratch/ui-r30-ctl-f1editednow`
  (`088019a66b6c`, a round's repeat names the edited proposals alone; run 3: T.Edit `invalid`), `-f4cut`
  (`8493702abc18`, every removal of an importer is blamed; run 4: T.Z dropped), `-f3plain` (`98067e8cbbb0`, the
  fallback takes the plain removal too; run 5), `-guardbaseline` (`bc169d34d2bd`; run 6) and `-guardr3`
  (`a461dea26b2f`; run 7), each skipping one `when`, and `-guardowncone` (`fabc8213e676`, a cone without its row;
  run 8): `apply` writes; `-lognone` (`cafe5153e4ca`, no log exception; run 17: `log-outside` splits),
  `-logincone` (`33ddfcb7112a`, the exception inside the cone too; run 18: `log-inside` keeps T.Edit), `-anykind`
  (`19b3f663a686`, every kind outside the cone excepted; run 19: `olean-outside` excepts the `.olean`).
- The cause of the log exception, from hfpkm's records (Job `usage-imports-f0imports-hfpkm`, toolchain `87f55b58`;
  read in Jobs `usage-imports-hfr2check-md2s6` and `usage-imports-er85check-lpq4c`): its rounds 2 and 3 differed from
  the baseline only in `Linux.Model.Draft.ExecReceipt85`'s log, outside every cone, blamed on no candidate, so each
  split until the round cap. Each round edits the umbrella module `MachCSLMeta` (machcsl's `precompileModules`
  library); the builds that relink `MachCSLMeta:shared` (baseline build 1, round 1's first build, the restored build)
  are exactly those that compile ExecReceipt85 again, and round 1's first build compiled 39,186 modules outside its
  cone, every one an importer of a module of the library `MachCSLMeta` (Lake's `Module.fetchImportLibs`,
  `src/lake/Lake/Build/Module.lean` 408-409, puts the library's whole shared library in each importer's trace). Its
  log is not the same from one compile to the next, and the other builds replay round 1's log, so no repeat saw it
  differ.
- The cause of Revision 28, from nlk7v order 2's record (Job `usage-imports-f0imports-nlk7v`, toolchain
  `c7d620eb5173`): 18 modules built in the baseline were not built in its rounds (`missing`), each with one importer in
  CI's graph, whose plain removal in the round's group removes it. Read from that run's `report.json` in Job
  `usage-imports-d1check-w7cgl` (D1-CHECK PASS, 18 of 18):

  | Importer (its `remove`, imports) | The modules its removal took out of the build |
  |---|---|
  | `MachCSL` (244) | `MachCSL.S.WpSctxAmoIpi`, `.WpPmpNoLockExt`, `.WpSmodeKpt`, `.WpSmodeMem2`, `.WpSmodeSatpU` |
  | `Linux.UnitTest.Early.Gen.Range.All` (36) | `…Range.Audit`, `.AuditCopy`, `.Early`, `.Late`, `.Layer834`, `.Layer835` |
  | `Firmware.Test.All` (9) | `Firmware.Test.FwFactsP2`, `Firmware.Test.TrylockFrame` |
  | `Linux.Model.Draft.ExecCtxInstAll` (72) | `Linux.Model.Draft.CpuhpDyingInstRw` |
  | `Linux.Boot.P7Link.Installed835` (4) | `Linux.Boot.P7Rows.Batch1` |
  | `Linux.drivers.clk.clk.ClkUnregister.Spec` (2) | `Linux.drivers.clk.clk.ClkPrepareUnlock.Spec` |
  | `Linux.kernel.sched.build_utility.OutOfLineWaitOnBitTimeout.SpecDraft` (2) | `…OutOfLineWaitOnBitTimeout.Spec` |
  | `Linux.mm.slub.DoKmemCacheCreate.ProofDraftNodeCall` (1) | `Linux.mm.slub.DoKmemCacheCreate.ProofDraftNodeStock` |

  Its `libmachcsl_MachCSLMeta.so` and `.hash` differed in every round, owned by no module (D2).
- Revisions 28 and 29, red first (fast loop, server `12232202-a0ff5e`, runs `/work/jobtpl-fast/runs/srv-12232202-a0ff5e-N`):
  `6d373584b65a` on `fd3e1129`'s code (run 6): `lib-binary` drops T.Edit for ".lake/build/lib/libp_T.so differs",
  and `cut-reach` drops T.Spare for its own `missing` outputs, then T.Edit; `832911dc795d` on `20957889d4b9` (run 13):
  `round-repeat-verified` keeps T.Edit `verified`, `apply-guard`'s record has no cone, and `restored-log-cap` says
  "before a round decided it". On `20957889d4b9`, both D cases pass (run 7), and its clean build
  `usage-imports-main-9ddr2` passes both suites; on `e6c85cc59dfd`, the new and related cases pass (run 14); on
  `87f55b585014`, `usageImports` (run 17) and `usageImportsVerify` (run 18) pass. Controls, each a scratch commit that
  breaks one mechanism, fail their case: `scratch/ui-r28-ctl-libbin` (`5be61d9195d9`, the library's binary compared in
  every round; run 8); `-r28-ctl-cutreach` (`461de29f2f4c`, a missing module blames by its closure; run 9);
  `-r29-ctl-m1group` (`3c4871aef590`, a round's repeat holds the group alone; run 15: T.Edit stays `verified`);
  `-r29-ctl-guardrestored` (`6219270459d2`, the guard reads only `restored` entries; run 16: `apply` writes the
  `round 3` record).
- Revision 27's evidence (red runs on server `12231902-caaca0`, the seven controls of `scratch/ui-r27-*`) is in the
  record of `ef7d1f1c779b`, which this replaces (Job `usage-imports-main-t8nst`, SHA-256
  `b708aef851bbb59e07f112c9a46a1ea8c27c42f4a733619b0906e0d6036de8cd`); `git log -p -- ARTIFACT.md` keeps it.
- Execution image:
  `us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/lbp-gates@sha256:4b4df1a1537ae6f81b4ad664dfe7fbdbc6540f0464a93b0c0f217cc05a96f175`.

What the Lake tests show on this toolchain. `usageImports`: the tool's import discovery order equals
`Lean.importModules`'s for Lean (2424 modules) and four fixture roots; `verify` verifies every drop the filter proposes
for the order red team's 23 readers and every proposal of the full fixture report, drops what the build refutes
(T.GateImports and T.UseDeprecated, whose builds fail; T.GateCount, whose `.olean` and `.c` differ; T.ReplUse's
replacement), sees a declaration planted in an edited module, and finds T.Stamp's compile not repeating, which makes
T.StampEdit's proposal `invalid`. `usageImportsVerify`, one workspace per attack of usage-imports-verify-redteam.md
and two more: an executable's root, a module the globs leave out, an importer reached only through the root, an
unbuilt consumer, a custom target, a module facet, a compile's messages, a file a compile writes, the environment
record, a random number (invalid), the patch and `apply`, outputs whose modification times a target resets (with
`sha256sum`, and with Lake's SHA-256 when `sha256sum` fails), two rows of one module (refused), and a round that an
executable's binary fails, split so that the other proposal verifies. Revision 19 adds the r18 red team's cases and
three more: `apply` with a read-only target writes nothing (32); a build that leaves a watcher (35) or a delayed
writer running is refused; a file changed after the last snapshot refuses the run; two names of one source (38) are
refused; a target that rewrites an edited source during the build, and one that writes the original back before
every compile, are refused; a compile whose environment a configuration plugin changes (34) is refused; `apply`
refuses a recorded input that changed (41); a target's own `.trace` file counts by its bytes (40); and a module whose
source a target generates is in the build graph. Revision 20 adds: a path dependency with `srcDir = ".."` (case 20)
and a source directory reached through a symbolic link are verified, the workspace named through a link (`lake -d`)
too; `verify` prints each build as it ends; `apply` leaves alone a file that has its temporary file's old name (74),
does not write through a link of that name (75), keeps a target's mode (76), and after being killed between its
renames puts the tree back, byte for byte, on the next run (70); and `--max-rounds 1` leaves the proposal no round
decided `unverified`. `--scope` adds: a module importer, a custom target and an executable outside the scope leave a
proposal `unverified`; the same targets in the scope are built and compared; a custom target outside the scope that
fetches no edited module is traced and clears it, one whose build fails stays a dependent; a trace names modules such
as `T.«altr-juart»` and `T.«2nd»` exactly; and a dependency's executable without a source does not stop `verify`.
`--coverage` builds nothing (every file of `.lake` keeps its digest) and gives, for libraries T, U and H, the counts
the rule and the hypothetical rule give. Revision 21 adds: `verify` stopped by SIGTERM in a round's build stops the
build (no compile of it is left), puts the edited source back, exits 2, and leaves a record marked `incomplete` that
names the stage (`round 1 build 1`) and the signal, sealed with its log; a compile killed by SIGKILL, as the OOM
killer kills, gives such a record naming `baseline build 1`; and `--log` with `--progress-seconds 1` gives each stage
line and a memory line each second, with the largest descendant's resident set, while the record and the log, in the
workspace, are never compared. A refused run leaves a record marked `incomplete`, which `apply` refuses. Revision 22
adds `--roots`: a declared library no root reaches, which fails to compile, is never compiled under `--roots` (a
compile marker shows it), and a run without `--roots` compiles it and stops in its first baseline build; an importer no
root reaches and no CI graph names is not built and is listed under `roots.outside` (a module and two libraries); an
importer the CI graph names and the roots' closure lacks leaves the proposal `unverified`, its reason naming it; and a
malformed roots file or graph, or `--roots` without a graph or with `--scope` or targets, is refused. Revision 23
adds: a root no CI graph holds is refused before any build, and a module no CI graph holds leaves its proposal
`unverified`; and a generator that no root reaches, which fails, is never built under `--roots` (an unknown root is
refused before it), the generated module listed as `unread` outside the closure. Revisions 24 to 26 add: a proposal
in a generated source stays `unverified` (`generated-edit`); a CI graph that is stale, inside or outside the closure,
or whose two keys name one module, is refused (`roots-graph-stale`, `roots-graph-stale-outside`,
`roots-graph-aliased`); a root no glob reaches and an executable's root are resolved as `lake build +M` resolves them
(`roots-glob-root`, `roots-exe-root`); escaped names and generators inside the closure (`roots-unescaped`,
`roots-gen-inside`, `roots-gen-missing`). Revisions 26 to 35 add: any difference between two builds of the same
sources makes every proposal `invalid`, in the baseline (`determinism`, `determinism-outside`, `so-noise`,
`seen-olean`, `rv7-noise-edit`, `rv7-step-olean`, `rv7-orig-coincide`, `sampling-noise`), a round's repeat
(`round-repeat-verified`, `round-repeat-queued`, `replace-fallback`, `rv7-coincide`) or the restored build
(`restored-log`, `restored-olean`, `restored-trace-missing`, `restored-trace-malformed`, `restored-log-plant`, where
the planted module stays `dropped`); a library's binary belongs to the modules linked into it (`lib-binary`); a module a
cut import leaves unbuilt blames that cut, and a removed import still built blames nothing (`cut-reach`,
`cut-bystander`); every module of the build graph is compiled in every build, so a module that reads an edited source
outside its imports drops the edit (`sampling-reader`); every difference outside a round's cone is compared, and one
no later round repeats splits the group and blames nothing (`log-outside`, `log-inside`, `olean-outside`, `so-log`,
`so-src`, `so-warn`); a panic's backtrace is kept out of the builds (`panic-outside`); every build, the generation of
a source and the scope's traces included, is in the forced environment (`gen-env`, `scope-env`); each round's brief
record is in the log as it ends (`round-repeat-queued`); and `apply` refuses any `determinism.differ` entry
(`apply-guard`), a patch that is not exactly its row's verified proposals, a record whose version, revision, githash
or build environment is not this toolchain's, and an edit set that is not whole or not bound to its files
(`apply-ops`), and a file added to the workspace since `verify` read it (`apply-new-file`).

Red first, each test against the toolchain before its change (fast-loop runs `/work/jobtpl-fast/runs/srv-12220753-128a66-N`):

- The 13 red-team cases (`425f17bf73bf`) fail against the toolchain of `3456a6ed9ee2` (Job
  `usage-imports-archivetests-6xtwv`, and the fast loop's seed run `main-425f17bf73bf`).
- The bisection case (`0e89a80427c0`) fails on `7a7439a6d460` (run 5: T.Other dropped for `.lake/build/bin/app`).
- The `sha256sum` fallback case (`7468a7620146`) fails on `742e5d39f630`, which never runs `sha256sum` (run 18).
- Revision 19 (runs `/work/jobtpl-fast/runs/srv-12220932-070356-N`): the seven r18 cases (`52657d425de3`) fail on the
  code of `97595b0dd749` (run 2); cases 40 and 41 (`e9a23a73b90c`) fail on it (run 3); the generated source case
  (`a4a48e7dcbb3`) fails on `687b49ad4130` (run 6). Green on `6d6354797ef1`: `usageImportsVerify` (run 7) and
  `usageImports` (run 8). The rewrite-before-compile case (`14995bdfc0fd`) passes on `15732643765f`'s code (run 17);
  it tests a mechanism that exists already, so its red run is the readback2 control below (run 19).
- Revision 20 (runs `/work/jobtpl-fast/runs/srv-12221039-8fc1d8-N`): cross-package and symlinked-srcdir
  (`655da9e95475`) fail on `15732643765f`'s code (run 1); progress (`d6f16e48fa5b`) fails on `68ec92bfb6db` (run 7),
  and symlinked-root passes there, as Lake resolves `-d` itself; the apply cases 74, 75, 76 and 70 (`82da7f033b51`)
  fail on `819a6ff1b83e`'s code (run 10); max-rounds (`c300fe183d2b`) fails on `2a8b5ad04956`'s (run 14). Green on
  `e36fedf86efb`: `usageImportsVerify` (run 15) and `usageImports` (run 16).
- `--scope` and its trace (runs `/work/jobtpl-fast/runs/srv-12221338-727f8a-N`): the five scope cases (`6c97888523bd`)
  fail on `e36fedf86efb`'s code (run 1) and pass on `3d4247a9b99b` (run 3); scope-trace-clear and scope-trace-failed
  (`9f695c750bf7`) fail on 3d42's code (run 7) and pass on `66464fc9283e` (run 11); scope-trace-escaped
  (`f21f78b36585`) fails on 66464's code with "1 traced, 0 of 2 unverified", both proposals falsely verified (runs 15,
  16), and passes on `81fb836e70d0` (run 18); dep-exe-missing (`e4994623eaa5`) fails on 81fb's code with "no source of
  [test]" (run 19). Green on `afc0e85a9bba`: `usageImportsVerify` (run 21) and `usageImports` (run 22).
- `--coverage` (runs `/work/jobtpl-fast/runs/srv-12221647-e7cb82-N`): the coverage case (`e286d3caa81d`) fails on
  `afc0e85a9bba`'s code, which has no such option (run 1), and passes on `76de6981c593` (run 2); green there:
  `usageImportsVerify` (run 3) and `usageImports` (run 4).
- Revision 21 (runs `/work/jobtpl-fast/runs/srv-12221911-ecb5ba-N`): sigterm, killed-compile and memory-progress
  (`cd0ab358ed2c`, folded into `9c5098cfee57`) fail on `e787756c74ba`'s code, which refuses `--log` (run 1). On
  `9c305e6bf983`, every case of `usageImportsVerify` but duplicate-rows, outside-writer and hardlink passes (run 4):
  those three asserted that a refused run writes no record, and now check that it is `incomplete` and that `apply`
  refuses it; with them, the three new cases pass on `815803776bb7` (run 6), whose code is 9c305's. `usageImports`
  passes (run 5).
- Revision 22 (runs `/work/jobtpl-fast/runs/srv-12222354-a8f6f5-N`): roots-other-target, roots-outside-importer,
  roots-graph-gap and roots-malformed (`137d985e08d1`, folded into `7dcef3c75ba1`) fail on `fd1515d6e609`'s code, which
  has no `--roots` (run 1); they pass on `6f64eca5633d` (run 3, but for a test's expected text, fixed) and on
  `54acd3a0d258` (run 9). Green on `6f64eca5633d`: `usageImportsVerify` (run 4) and `usageImports` (run 5).
- Revision 23 (runs `/work/jobtpl-fast/runs/srv-12230049-fffb33-N`): roots-graph-empty, roots-graph-lacks-edit
  (`9ac60ef8b880`) and roots-gen-outside (`6b376f75fb96`) fail on `54acd3a0d258`'s code (run 1: an empty graph and a
  graph without T.Edit verify, exit 0; the failing generator stops the run); they pass on `0ba5738e5337` (run 3), with
  the four roots cases and generated.

Each control breaks one mechanism on a scratch commit (not for merge) and must fail the cases that need it; each did:

| Control | Commit (on) | Breaks | Fails | Run |
|---|---|---|---|---|
| nosplit | `b420e4ffe116` (`65cd1c08bcf8`) | a group is never split | bisect | 8 |
| stat | `41b6fe31d496` (`65cd`), `edef4d3ef578` (`bef03576dddd`) | a digest kept while size and time match | mtime, mtime-nosha | 9, 22 |
| patch | `63695337e3c9` (`65cd`) | the patch's `after` is the original | patch | 10 |
| env | `e5e071bbb681` (`65cd`) | no inherited variable recorded | environment | 11 |
| dup | `e84c0b3e33dd` (`65cd`) | two rows of one module accepted | duplicate-rows | 12 |
| once | `a84d965ef5b7` (`65cd`) | no repeat build compared | determinism | 13 |
| targets | `2746933657c5` (`65cd`) | no root target, facet or executable root built | executable, custom-target, module-facet | 14 |
| files | `013c46353441` (`65cd`) | no file outside the modules', no log compared | file-output, diagnostics | 15 |
| alone | `3bd93db59ca0` (`65cd`) | each removal judged alone | `usageImports`, at T.Overlap | 16 |
| contain | `e2fcb077d325` (`6d6354797ef1`) | the supervisor reports nothing left | late-watcher, delayed-writer: exit 0 | 9 |
| final | `302643b4ee65` (`6d63`) | no final read | outside-writer: exit 0 | 10 |
| readback | `6297a4220828` (`6d63`) | no read-back of edited sources | source-rewrite: exit 2 through Lake's own "modified during the build" and the repeat, the message lost | 11 |
| readback2 | `4cb8b192c76e` (`6297a4220828` + `14995bdfc0fd`) | as readback | rewrite-before-compile: exit 0, a target writes the original back before every compile, so no build compiles the edit and only the read-back sees it | 19 |
| inode | `af054ea3dbb9` (`6d63`) | no check of a source's other names | hardlink: exit 2 through the read-back | 12 |
| combo | `d6151ea23911` (`af054ea3dbb9` + `6297a4220828` + `14995bdfc0fd`) | neither the read-back nor the inode check | hardlink and rewrite-before-compile: exit 0, both verified | 18 |
| env | `ea4732309346` (`6d63`) | no comparison of compile environments | dynamic-env: exit 1 | 13 |
| atomic | `5c9557bb9310` (`6d63`) | `apply` checks no target is writable | apply-readonly | 14 |
| input | `a5aea34a2e93` (`6d63`) | `apply` checks no recorded input | apply-input | 15 |
| trace | `0e1f78691b45` (`6d63`) | every `.trace` counts by its log | foreign-trace | 16 |
| lexical | `1eb8e6d4d946` (`68ec92bfb6db`) | paths normalized lexically, no real path | symlinked-srcdir, while cross-package passes | 3 |
| scope | `1d826ffa0308` (`3d4247a9b99b`) | no dependent outside the scope found | scope-importer, scope-target-outside, scope-exe-outside: each exits 0 | 4 |
| tracenone | `7beab45e2b4f` (`66464fc9283e`) | every trace ignored | scope-trace-clear: exit 1 for 0 | 12 |
| nosig | `996448af45fa` (`9c305e6bf983`) | the SIGTERM handler does nothing | sigterm: verify ends with exit 0 | 7 |
| noseal | `e1a33af51322` (`9c30`) | no record at the end of a run that fails | killed-compile: the record stays at "the run was in stage baseline build 1" | 8 |
| noexclude | `66bc7f17674d` (`9c30`) | `verify`'s own record and log compared | memory-progress: verify does not exit 0 | 9 |
| nosupterm | `6a357d75a5f8` (`9c30`) | the build's supervisor ends on SIGTERM and leaves the build | sigterm: the compile of T.Slow still runs | 10 |
| all | `33a510fb2f65` (`6f64eca5633d`) | `--roots` also builds every declared target | roots-other-target: the baseline build fails | 6 |
| noci | `5aae6ec2da6b` (`6f64`) | no check against the CI graphs | roots-graph-gap: verified, exit 0 | 7 |
| noboundary | `b3f1f42c9c69` (`6f64`) | the importers outside the roots' closure never listed | roots-outside-importer: `roots.outside` empty | 8 |
| noroothold | `124f5a808817` (`0ba5738e5337`) | no check that a CI graph holds the roots | roots-graph-empty: exit 1, not refused | 4 |
| noheld | `1b732e1920c1` (`0ba5`) | every edited module held by a CI graph | roots-graph-lacks-edit: verified, not exit 1 | 5 |
| genall | `185af8d18d32` (`0ba5`) | every missing source generated under `--roots` | roots-gen-outside: the generator's build fails, exit 2 | 6 |

The runs of the first nine rows are on the fast-loop server `12220753-128a66`, those of the next ten on
`12220932-070356`, that of lexical on `12221039-8fc1d8`, those of scope and tracenone on `12221338-727f8a`, those of
the next four on `12221911-ecb5ba`, those of all, noci and noboundary on `12222354-a8f6f5`, and those of the last three
on `12230049-fffb33` (`/work/jobtpl-fast/runs/srv-<server>-<run>`). The
lexical control is the test of the choice of the real path: lexical normalization verifies case 20 and fails the
symbolically linked source directory. The read-back and the inode check overlap on the hardlink case by
design: the inode check refuses it before any build, and the read-back sees B's edit in A's file; the combined control
shows that one of the two is needed, and rewrite-before-compile, which the read-back alone catches, shows the
read-back is.

Hashing: Lake's SHA-256 read 2 GiB in 8.2 s; `sha256sum` in 1.61 s, and in 0.41 s as four processes, on a 32-CPU node
(scratch commit `da8501124ddb`, run 17). Revision 18 runs it in parallel.

Revision 17 and before: as the previous records of this file give them (`git log -p -- ARTIFACT.md`).

Two earlier toolchains failed the gate, all 29,900 compiled outputs of unmodified F0 (machcsl-riscv
`a821da127635137a16be9ac01ae25998cdc8475f`, built from nothing with the usage cutoff on) byte-identical to those of
Revision 10's toolchain, whose Lean core is the base's; the control, Revision 10's toolchain against itself on the same
tree, is identical (Job `usage-imports-f0outputs-87hdw`). Both failed because their core changes renumbered compiled
specializations that F0's modules reuse by name:

- `6b42872835dc` (Revision 16, Job `usage-imports-f0outputs-fs6mp`): 21 outputs differed. The `.c` and `.olean` of
  `MachCSLMeta.IpmFast` and of iris's `Iris.ProofMode.SynthInstance`, which use instance synthesis's internals, changed
  size, with the fields Revision 16 added to `SynthInstance.Instance` and `Context`; 16 more `.olean` files changed
  bytes at the same size.
- `dbc7aa57f553` (Job `usage-imports-f0outputs-kzr87`): 4 outputs differed, the `.c` and `.olean` of
  `Linux.Model.Draft.ExecCtxInstMeta` and `Linux.Model.MirrorOfL`, in names alone: they call hash-map specializations
  first made in the private `Lean.ModuleUsage.readDigests`, numbered `spec__48` and `spec__15` in Revision 10's
  toolchain and `spec__47` and `spec__14` in this one, whose `ModuleUsage` added `namedProvidersOf` before
  `readDigests`.

So Revision 17 takes Lean's core back to the base. The gate then passes: on unmodified F0, Revision 10's toolchain and
the toolchain of `64af0ed47527` compile all 29,900 outputs byte for byte the same (9313 `.c`, 9313 `.ilean`, 9314
`.olean`, and 490 each of `.ir`, `.ir.sig`, `.olean.private` and `.olean.server`; 0 differ, 0 in one build only; both
cold builds exit 0 with 9313 modules built), Job `usage-imports-f0outputs-fj87b`, run directory
`check/runs/f0outputs-64af0ed47527.FdMbIP`. The gate ran on `64af0ed47527`'s toolchain and is not run again on this
one: their Lean core is the same, and F0 imports no Lake module. `git diff 64af0ed47527 97595b0dd749 --stat`:

```
 ARTIFACT.md                                  | 114 ++--
 F0-NOSKIP.md                                 |  61 ++
 INTERFACE.md                                 | 281 ++++++---
 src/lake/Lake/CLI/Help.lean                  |  19 +-
 src/lake/Lake/CLI/UsageImports.lean          | 817 +++++++++++++++++++++------
 tests/lake/tests/usageImports/fixture.py     |  78 ++-
 tests/lake/tests/usageImports/test.sh        |  68 ++-
 tests/lake/tests/usageImportsVerify/case.sh  | 348 ++++++++++++
 tests/lake/tests/usageImportsVerify/clean.sh |   1 +
 tests/lake/tests/usageImportsVerify/test.sh  |  29 +
 10 files changed, 1490 insertions(+), 326 deletions(-)
```

Replaces the toolchain of `b33f67356e97` (Revision 17; Job `usage-imports-main-kfr62`, SHA-256
`b2f81c79ff99ffcff065cbc3fe6f54bc2936c39f1b3b02107f5f013e9c77e7b0`).

## What a scoped run can verify on F0

`lake usage-imports verify --coverage` on F0 (machcsl-riscv a821da12), on this toolchain, built nothing after the
analysis (Job `usage-imports-f0imports-rw84l`, run directory `check/runs/f0imports-76de6981c593.ScmMXs`; cold build
1,749.7 s, project 195 s, analyze 65 s, coverage 99 s at 1.0 GB). The graph of the whole workspace holds 88,017
modules, and the report edits 998. The record: `coverage.json`,
`gs://theorem-build-io/out/linux/release-integration/f0probe/76de6981c593344541f191ec583767c3d879056d/build/usage-imports-f0imports-rw84l-7zl59/03/imports/coverage.json`,
generation `1797962046059923`, SHA-256 `a55e92edbca12ce784d2275ece49d4f5d9657ebdbfaf8c5d5fd688217ecb8916`, from the
report `…/02/imports/report.json`, generation `1797961945761885`, SHA-256
`a158f2239fa90cd2275a5b1286c037586d55ab6474ea4e71981128d2c31ee098`.

The only library scope under which anything is verifiable is `@/MachCSLMeta` (221 modules): its one proposal, with
the 8 opaque targets outside it still to trace. In every other library, and in `+ROOT` (9,053 modules, 997 proposals
inside), each proposal inside has both a module and a library dependent outside the scope: F0's umbrella modules
(`Draft`, with about 8,500 dependents outside the scope of each) import nearly everything. Counting a library only
through a module of it that imports the edited one frees nothing either. F0 is verified whole, or not at all. The
scoped run that showed this on `afc0e85a9bba`'s toolchain (Job `usage-imports-f0imports-wptgn`) left all 998
proposals `unverified`; its first baseline build of `+ROOT`, the cutoff off, took 1,462 s, and its second 2.6 s.

## The whole-F0 verify: its sizing, and why it stopped

`verify` of every target of the root package on F0 (Job `usage-imports-f0imports-48zhj`, the toolchain of
`76de6981c593`, `--max-rounds 2`, run directory `check/runs/f0imports-76de6981c593.rSY4yh`; result archive
`gs://theorem-build-io/out/linux/release-integration/f0probe/76de6981c593344541f191ec583767c3d879056d/build/usage-imports-f0imports-48zhj-96lgd.tar.zst`,
generation `1797981163122305`, SHA-256 `749f0120f983a8f942259fd790bd9ac451570e849854d37b7bf161943dbd2d03`) ran on a
default (on-demand) node with 88 CPUs, a 176Gi memory limit, a 400Gi scratch claim and a 24 h deadline. Its measured
peaks, the sizing of a whole-F0 Job:

- the largest process: 140,038,440 KiB resident (133.6 GiB; `/usr/bin/time` over `verify` and its descendants);
- the Job's cgroup `memory.peak`: 188,978,561,024 bytes, which is the 176Gi limit (page cache included); no compile
  was killed;
- `/scratch`: 124,547,641,344 bytes at its peak (the tree after the run 113,370,370,464 bytes, of which `.lake`
  111,311,661,276); before `verify`, after the cold build of F0, 36,753,436,672 bytes;
- time: cold build of F0 1,095 s, project 138 s, analyze 46 s, then `verify` 16,380 s, all of it the first baseline
  build (176,420 jobs, 213,359 s of user time).

That build failed: 3,835 modules of the root package outside F0's closure do not elaborate at a821da12, by errors in
their own sources, so `verify` refused the run (exit 2) before any round (F0-REMOVAL.md). One of them,
`Linux.mm.show_mem.SiMemAvailable.Proof`, took 15,243 s to fail.
