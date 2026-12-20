# PortLean handoff: release integration v5 (ready; main Job release-integration-main-rwr92 green)

## 1. Head
6e9ff566ae7a5656a20f7d74a46552cc0192c69b, local branch linux-2693/release-integration-v5 (/work/lean4-relint; objects in
/work/lean4). Not pushed. It is v4 (bc9077f30e, pushed) plus three commits; diff stat against bc9077f30e: 10 files changed, 418 insertions(+), 1 deletion(-)
(was: 10 files, 416 insertions, 1 deletion at 57cde8b34f) (src/Lean/ConstTrie.lean 9; src/lake/Lake/Build Context 6, Infos 6, Module 49, Run 1,
UsageCutoff 4; tests 403).

## 2. Members, first parent from r25.1's first parent 76b53254ef
| Member | Commit on v5 | Source |
|---|---|---|
| r25 | 507b0038b9 (under 76b53254ef) | release |
| usage member bc412b2d + kernel body reads + compact aligned size (r25.1 without the input-path member) | 76b53254ef | r25.1's first parent |
| import-callback fix (exportedAxiomsExt pure at import) | merge 208dfb5db6 | f8e5508560 |
| ~~axiom backport~~ merged then reverted | e0788f3148, reverted by 87008b8dc8 | 3a71cace01 (machcsl speed regression) |
| ~~IR.sorryDepExt pureReplay~~ added then reverted | 2603673cdc, reverted by 3010dc6119 | |
| Lake server trace | merge d891517334 | c3fbe38a2c |
| remoteCachePush harness fix | merge 417fc8cd9d | 71b1e8959d as its r24 port 9f84fb46a3 |
| LINUX-2693 axiom-coverage tests (stored-entry path) | 7c0f454a68 | 393fd90089 |
| input-path member with fix A | merge c0afe81bb8 | b482a6b877 |
| usage cutoff notes (doc, another session) | 074eccf978 | |
| #24 service-mode cutoff | 55fd23935e | port of 48a92e6407 |
| #31 outputs stamp in service mode | 77ac9d866b | port of 24ea2c2edc |
| seal tests | 3781f44ca5 | c7059a4e54 |
| format bump: .usage 20, .usekey 21 | 35de654e21, reasons bc9077f30e | integration |
| tests: kept import by its record's digest; .resolved version 20 | eabadcc67e | integration |
| tests: remoteExecUsageKeep races by digest (race-used, race-key) | 46dc28b552 | integration |
| tests: race-path (import by path after a lost blob), no keep of a stale T.M | afbdfefd6a, 6d701e1313 | integration |
| (v4 head: format reasons) | bc9077f30e | integration |
| red test: usageCutoffSealedReader (+ r24ImportCallback copied as a control) | f0d5f4a131 | integration; CutoffModules' construction, /work/split/seal-wrapper-fix.md |
| fix: never keep a module whose closure can read imported data past the seal | 1649e73691 | integration; design accepted by LINUX-2693's architect |
| census allowlist with reasons | 6e9ff566ae | integration |

Backport removal: tests axiomsOnDemand, collectAxiomsLock, elab/printAxiomsModule, elab/spawnInheritFds and the
pkg/collectAxioms on-demand modules are gone; elab/collectAxiomsVisitOrder is back; Lean.exportedAxiomsExt is back in
the digested state imports (ModuleUsage.lean:72, elab/moduleUsageCensus).

## 3. Named tests expected to pass, with the cases that are red on a base

Lake suites (tests/lake/tests/<dir>/test.sh, 50 entries; /work/jobtpl-relint/v5-inputs.sh): usageCutoffSealedReader, r24ImportCallback, usageCutoff,
usageCutoffCompiled/s1-s8, usageCutoffCrossTree, usageCutoffDigestLog, usageCutoffEvalCompiles, usageCutoffFacts,
usageCutoffHashes, usageCutoffLocalTrace, usageCutoffObserved, usageCutoffOleanKeep, usageCutoffPack,
usageCutoffPackPaths, usageCutoffRawReads, usageCutoffReads, usageCutoffRefusals, usageCutoffRemote,
usageCutoffSharedDep, usageCutoffSidecarRestore, noopOutputs, orderedTagImported, remoteCachePush, inputPathTrace,
srcHash, remoteExec, remoteExecStamp, remoteExecStampSound, remoteExecUsage{Alias, Declared, Keep, Log, NoKeep,
Precompiled, Promoted, Records, RecordsCached, Source, SourceLocal}, moduleServerTrace and module (each with the cutoff
off and on).
CTests by name: c-cover's 62 plus v5's two (/work/jobtpl-relint/c-cover-selected-tests-v5.txt: tests/lake/tests/usageCutoffSealedReader/test.sh, elab/sealedDataCensus.lean), elab/sealedDataSeal, and the regex
set elab/moduleUsage*, elab/collectAxioms* (now including elab/collectAxiomsVisitOrder, back with the revert),
elab/handleInheritable, pkg/collectAxioms, pkg/rebuild. The backport's elab/printAxiomsModule and elab/spawnInheritFds
no longer exist.

| Case | Where | Red on | Evidence |
|---|---|---|---|
| rf_import_entry, rf_import_entries_raw, rf_replay_filter (and their `_control` cases green) | usageCutoffRefusals | r25.1 baf571ba (before the import-callback fix f8e5508560) | CutoffModules' red Jobs on the fix's base |
| rd_axioms_direct, rd_axioms_through (`_control` green) | usageCutoffReads | green with no join fix; red under the mutation that leaves a theorem's proof out of its digests (cd4b53ef57, release-integration-axioms on v1) | mutation table in the v1 report |
| placement | inputPathTrace | 8b810626e7 (the test over b9fee671, before fix A) | release-integration-main-2f2x7 |
| srcHash | srcHash | r25.1 baf571ba and b9fee671 (the input-path member before fix A) | srcHash control Jobs on r25.1 (2 of 2 failed) vs 76b53254ef (2 of 2 passed); release-integration-main-2f2x7 |
| sealedDataSeal; usageCutoff's `import all` reader case | elab/sealedDataSeal, usageCutoff | as in PortLean's evidence seal-tests-c7059a4e.tar.zst | c7059a4e54 |
| moduleUsageFormat; usagelayout version-15 case; usageCutoff's version-17 key case | elab/moduleUsageFormat, usageCutoffFacts, usageCutoff | e1711f1d28 (the bump's tests over 3781f44ca5, before the bump) | release-integration-axioms on e1711f1d28: all three failed |
| importer case | remoteExecUsageKeep | #24's by-path assertion fails on the integration | release-integration-main-lr4rp on 35de654e21 |
| race-used, race-key | remoteExecUsageKeep | #24's by-path assertions fail on the integration | release-integration-axioms-p4cpb (race-used) |
| race-path | remoteExecUsageKeep | new case; its first form (one dropped file, first run held) failed on afbdfefd6a | release-integration-axioms-n2nnj |
| direct, wrapped, inlined, chain, dependency (`SEAL-RESULT`; recording, unrelated and mangled are controls) | usageCutoffSealedReader | v4 bc9077f30e and the published r25.2 588e42c99a (GAP: N kept, printing state 0's count); and the fix with its verdict check removed (e3103d3a89) | release-integration-axioms-gcp2j (v4), release-integration-archivetests-f8pwt (r25.2), release-integration-axioms-ltrrb (removal) |
| check 1 (the list is complete) and check 2 (public callers are recording readers), each with a planted failure; check 1 also run without Lean.Util.ModuleUsage | elab/sealedDataCensus | the planted failures are reported in every run; check 1 reports Lean.Util.ModuleUsage when it is left out | release-integration-axioms-tx7rp |

## 4. Which tests need the cutoff on

- Set it inside the test (no outside setting): usageCutoff, usageCutoffCompiled s1-s8 and usageCutoffReads,
  usageCutoffRawReads, usageCutoffRefusals (usageCutoffCompiled/harness.sh runs both `LAKE_USAGE_CUTOFF=0` and `=1`),
  usageCutoffCrossTree, usageCutoffDigestLog, usageCutoffEvalCompiles, usageCutoffFacts, usageCutoffLocalTrace,
  usageCutoffOleanKeep, usageCutoffPack, usageCutoffRemote, usageCutoffSharedDep, usageCutoffSidecarRestore,
  noopOutputs, remoteCachePush, usageCutoffSealedReader and r24ImportCallback (each build names its setting), and
  every remoteExec* suite (their fixtures).
- Need `LAKE_USAGE_CUTOFF=true` from outside for their cutoff-on run: moduleServerTrace and module (run both ways).
- Run with no cutoff setting: usageCutoffHashes, usageCutoffObserved, usageCutoffPackPaths (Lean unit tests run with
  `lean`), inputPathTrace, srcHash, orderedTagImported, and every CTest.
- The Jobs unset `LAKE_USAGE_CUTOFF` before the tests, so each suite runs with only its own setting.

## 5. Jobs on this head (and the red-test runs), each request against its measured peak

| Job | Head | What | Request (mem / CPU) | Peak memory | CPU mean / p95 | Result |
|---|---|---|---|---|---|---|
| release-integration-main-rwr92 | 6e9ff566ae | main | 53Gi / 32 | 40.13 GiB | 10.24 / 30.39 | exit=0 |
| release-integration-axioms-tx7rp | 1649e73691 | axioms | 18Gi / 32 | 13.48 GiB | 17.70 / 32.06 | exit=1 |
| release-integration-axioms-ltrrb | e3103d3a89 | axioms | 18Gi / 32 | 13.32 GiB | 18.68 / 32.08 | exit=0 |
| release-integration-axioms-gcp2j | e5287322af | axioms | 18Gi / 32 | 13.38 GiB | 18.68 / 32.06 | exit=0 |
| release-integration-archivetests-f8pwt | e5287322af | archivetests | 12Gi / 4 | 5.19 GiB | 1.31 / 1.79 | exit=0 |

- release-integration-main-rwr92 (6e9ff566ae, the head), exit 0: build with -DWFAIL=ON, githash 6e9ff566ae, target
  [x86_64-pc-linux-gnu]; 50 of 50 Lake entries pass (usageCutoffSealedReader: every case NO GAP, `unrelated` KEPT,
  `mangled` REJECTED; r24ImportCallback NO GAP); 10 of 10 cases pass; 70 of 70 named CTests pass (c-cover's 62 plus
  usageCutoffSealedReader and sealedDataCensus, sealedDataSeal, and the regex set); full suite 3 of 4707 failed, the
  three network tests alone.
- release-integration-axioms-tx7rp (1649e73691, the fix before the census allowlist): every seal case NO GAP; its
  exit 1 is the census's first expected file, filled in at 6e9ff566ae after each of the 21 public callers was read.
- release-integration-axioms-ltrrb (e3103d3a89, the fix with the verdict check removed): the removal control; direct,
  wrapped, inlined, chain and dependency are GAP again.
- release-integration-axioms-gcp2j (e5287322af, v4 + red test) and release-integration-archivetests-f8pwt (the published
  r25.2 archive, SHA-256 788ab518…, githash 588e42c99a): the red runs; direct, wrapped, inlined and chain are GAP.
- The v4 handoff (Jobs on bc9077f30e and the battery evidence) is in ReleaseIntegration-handoff-v4.md.

## 6. The head's notes

- **v5: the seal breach** (LINUX-2693, design /work/split/seal-wrapper-fix.md, accepted by LINUX-2693's architect with five
  conditions, dispatch://LINUX-2693/comment/4dfad1f9-9e37-4c08-8307-2fa56babecb0). A workspace `module` K that
  `import all`s `Lean.Environment` (and `Lean.ConstTrie`) can expose a public function that reads an import's data past
  the seal (`moduleDataSealed`, `SealedData.get`, `entriesRaw`) with no record; an importer N that runs it at
  elaboration was kept after an edit to that data (GAP on r25.2 and v4). The fix:
  - `Lean.sealedDataModules` (ConstTrie.lean): `Lean.ConstTrie`, `Lean.Environment`, `Lean.Util.ModuleUsage`.
  - Lake marks a workspace module unsealed when its header reaches a listed module along `import all` edges
    (`Module.unsealedBy?`), and gives a module a breach when any module of its import closure, itself included, by
    any import kind and in any package, is unsealed (`Module.sealBreach?`, from headers, memoized per build, only with
    the cutoff on).
  - `Module.usageVerdictCore` compiles a module with a breach before any other check, so the same-tree keep, the
    usage-index restore and the service keep never keep it.
  - Toolchain modules are exempt: Lake does not build them, they are pinned by the Lean githash, and the census's
    check 2 keeps their public surface recording.
  - Census (tests/elab/sealedDataCensus.lean), over Init, Std, Lean, Lake: check 1, the list is complete (it fails
    when a module that unseals is missing; run without Lean.Util.ModuleUsage it reports that module); check 2, every
    public caller of an unsealing declaration is in `allowed` with its reason and file:line (21 found and reviewed, see
    the test). Planted failures for both. `Lean.ModuleUsage.writeUsage` is allowed on SIFT's condition, checked in the
    code: it returns `IO Unit` (ModuleUsage.lean:1532-1534) and its only outputs are the `.resolved`, `.bodyreads` and
    `.usage` files (:1587, :1637-1638), written after its snapshot of the recorded reads (:1536); reading such a file
    back at elaboration is outside the cutoff's guarantee, as `include_str` or reading an `.olean` directly is.
  - Controls: precision (`unrelated`: a module that `import all`s only Init.Data.String.Defs stays keepable, KEPT) and
    removal (without the verdict check, direct, wrapped, inlined, chain and dependency are GAP again, ltrrb).
  - A plain file cannot name the private readers by their mangled names (`mangled`: REJECTED).
- **machcsl-riscv survey** (main 72cb8cb0; toolchain r24; deps batteries 4453b52d, Qq 6d26f8bb, iris be8675ea; search
  with planted controls): machcsl's own files have no `import all` of a Lean.* or Lake.* module; the dependencies have
  three, all in Batteries (Lean/LawfulMonadLift.lean:9 Lean.CoreM, Lean/Meta/Simp.lean:9 Lean.Elab.Tactic.Simp,
  Tactic/Lint/Simp.lean:10 Lean.Meta.Tactic.Simp.SimpTheorems), none of them a sealed module, and nothing in the closure
  reads a sealed field. None of these packages is unsealed, so the fix costs them no keep.

- Axiom backport out: the backport merge e0788f3148 and the IR.sorryDepExt commit 2603673cdc are reverted
  (87008b8dc8, 3010dc6119) for machcsl's speed regression (in-build collectAxioms callers walking proofs on demand). The
  revert applied with no conflicts; the import-callback fix's `pureImport := some true` on `exportedAxiomsExt` is back
  (src/Lean/Util/CollectAxioms.lean:152), and so is `Lean.exportedAxiomsExt` in the digested state imports. LINUX-2693's
  two axiom-coverage tests stay and run on the stored-entry path.
- Kept-module checker: the usage member removed it (450af600d0e). #24's port drops its four extensions of it: (a)
  `mkKeptCheck` under `LAKE_USAGE_CUTOFF_KEEP=false`, (b) the kept lineage `keptFrom?`/`kf`, (c) checker accepts counted
  as `kept`, (d) the help and README text. #31's port drops `reviewKept`/`setAside` at its stamp call site and the
  `keptFrom?` checks in `unchangedOutputs?`, `stampOutputDescrs` and the replay. No code produces `keptFrom?` or `kf`; an
  old record carrying one has another toolchain's githash in its hashes and is never current, restored or kept.
  `LAKE_USAGE_CUTOFF_KEEP` gates only the cutoff's own keeps; a `kept` row means a usage-check keep or a usage-index
  restore.
- Test cases changed by the ports: remoteExecUsageKeep `checked` (checker part dropped, restore part ported),
  `accept-fallback` (rewritten as a usage keep during an outage), remoteExecUsageNoKeep `check-true`/`check-false`
  (checker half dropped, a used edit compiles in both modes), remoteExecStampSound `kept` (dropped: nothing can make such
  outputs), fixtures no longer unset `LAKE_KEPT_*`.
- Imports by their record's digest: a service request takes an import that has a service record by that record's
  digest, so a compile reads exactly the bytes Lake hashed. remoteExecUsageKeep's importer case now asserts the kept
  `B.olean` goes by digest (the file's SHA-256), and its races assert: `race-used` builds, T.M's request names D's old
  digest and its `.olean` equals a compile against the old D, the next build compiles T.M again and fails, and nothing
  keeps T.M; `race-key` fails T.M with no records and no keep, and the next build compiles it with a key.
- Imports by path: after a lost blob, the request is made again with the lost files by path (`remakeLost`,
  RemoteExec.lean:1583-1597; Module.lean:3199-3200). `race-path` covers it: every file of D's record is dropped, the
  retried run is held while D changes, T.M compiles, and Lake refuses its key because a module-system file of its
  closure changed while it compiled (UsageCutoff.lean:2068-2070). The fake gained `FAKE_DROP_ONCE` with several digests
  and `FAKE_INPUT_BARRIER_AFTER`.
- Formats: `.usage` and `.resolved` version 20, `.usekey` version 21, with the fields and records of r25.2's 15 and 17.
  Two reasons for their own numbers: the release's Lake members (#24, #31) change Lake files that the usage member also
  changes, and LINUX-2693's architect asks for the joined code's own numbers there; and they cost no compile, since the
  new toolchain's githash enters every module's hash. A record of another version reads as absent (tests:
  moduleUsageFormat, usagelayout's version-15 case, usageCutoff's version-17 key case).
- Battery (gate 4c), run on v3 at eabadcc67e, which still had the backport (its Lake parts: the collect-axioms lock in
  Build/Run.lean, Actions, Claim, Proc, CacheToken, CLI/Main, Util/RemoteExec), so it is not a run of this head: 21
  attacks, 0 INVALID, 0 DEFECT, one change from r18, a04b GAP to HOLDS, which the battery's owner accepted with the
  evidence recorded (r25 archive still GAP; each a04b target compiled with a usage reason; a01's T.A kept in all seven
  cutoff ways). PortLean's full battery run of this head is the reference.
- Build configuration: the Jobs pass `-DLEAN_PLATFORM_TARGET=x86_64-pc-linux-gnu`, the published r25 and r25.2
  toolchains' `System.Platform.target`; without it the Job image's gcc gives an empty target.
- Release-notes text, verbatim, as SIFT corrected it in r25.1's and r25.2's published notes (PortLean uses it
  unchanged):

  > Kernel body reads (0594a291). The kernel also writes each constant whose value it unfolds to a `.bodyreads` record next to the module's outputs. No Lake code reads it yet; it is the record for a later definition-body rule. A module whose kernel check unfolded an imported definition is already rebuilt when that definition's value changes, because the kernel's lookup of the definition is recorded as a by-name read. The record changes no check.
