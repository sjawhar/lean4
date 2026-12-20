# PortLean handoff: release integration v4 (ready; main Job release-integration-main-gz8kw green)

## 1. Head
bc9077f30e7c792d2d58bc6ca52ed8d16482fe29, local branch linux-2693/release-integration-v4 (/work/lean4-relint; objects in
/work/lean4). Not pushed.

## 2. Members, first parent from r25.1's first parent 76b53254ef
| Member | Commit on v4 | Source |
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

Backport removal: tests axiomsOnDemand, collectAxiomsLock, elab/printAxiomsModule, elab/spawnInheritFds and the
pkg/collectAxioms on-demand modules are gone; elab/collectAxiomsVisitOrder is back; Lean.exportedAxiomsExt is back in
the digested state imports (ModuleUsage.lean:72, elab/moduleUsageCensus).

## 3. Named tests expected to pass, with the cases that are red on a base

Lake suites (tests/lake/tests/<dir>/test.sh, 48 entries; /work/jobtpl-relint/v4-inputs.sh): usageCutoff,
usageCutoffCompiled/s1-s8, usageCutoffCrossTree, usageCutoffDigestLog, usageCutoffEvalCompiles, usageCutoffFacts,
usageCutoffHashes, usageCutoffLocalTrace, usageCutoffObserved, usageCutoffOleanKeep, usageCutoffPack,
usageCutoffPackPaths, usageCutoffRawReads, usageCutoffReads, usageCutoffRefusals, usageCutoffRemote,
usageCutoffSharedDep, usageCutoffSidecarRestore, noopOutputs, orderedTagImported, remoteCachePush, inputPathTrace,
srcHash, remoteExec, remoteExecStamp, remoteExecStampSound, remoteExecUsage{Alias, Declared, Keep, Log, NoKeep,
Precompiled, Promoted, Records, RecordsCached, Source, SourceLocal}, moduleServerTrace and module (each with the cutoff
off and on).
CTests by name: c-cover's 62 (/work/jobtpl-relint/c-cover-selected-tests.txt), elab/sealedDataSeal, and the regex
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

## 4. Which tests need the cutoff on

- Set it inside the test (no outside setting): usageCutoff, usageCutoffCompiled s1-s8 and usageCutoffReads,
  usageCutoffRawReads, usageCutoffRefusals (usageCutoffCompiled/harness.sh runs both `LAKE_USAGE_CUTOFF=0` and `=1`),
  usageCutoffCrossTree, usageCutoffDigestLog, usageCutoffEvalCompiles, usageCutoffFacts, usageCutoffLocalTrace,
  usageCutoffOleanKeep, usageCutoffPack, usageCutoffRemote, usageCutoffSharedDep, usageCutoffSidecarRestore,
  noopOutputs, remoteCachePush, and every remoteExec* suite (their fixtures).
- Need `LAKE_USAGE_CUTOFF=true` from outside for their cutoff-on run: moduleServerTrace and module (run both ways).
- Run with no cutoff setting: usageCutoffHashes, usageCutoffObserved, usageCutoffPackPaths (Lean unit tests run with
  `lean`), inputPathTrace, srcHash, orderedTagImported, and every CTest.
- The Jobs unset `LAKE_USAGE_CUTOFF` before the tests, so each suite runs with only its own setting.

## 5. Jobs on this head (and the battery evidence), each request against its measured peak

| Job | Head | What | Request (mem / CPU) | Peak memory | CPU mean / p95 | Result |
|---|---|---|---|---|---|---|
| release-integration-main-gz8kw | bc9077f30e | main | 53Gi / 32 | 40.98 GiB | 10.65 / 31.15 | exit=0 |
| release-integration-axioms-cwt28 | 180445b0d8 | axioms | 18Gi / 32 | 13.31 GiB | 9.48 / 32.01 | exit=1 |
| release-integration-battery-fz4lp | eabadcc67e | battery | 21Gi / 32 | 16.07 GiB | 9.43 / 31.95 | exit=1 |
| release-integration-battery-j5j2b | eabadcc67e | battery | 21Gi / 32 | 13.50 GiB | 18.08 / 32.07 | exit=0 |
| release-integration-archivebattery-s9p7r | 507b0038b9 | archivebattery | 21Gi / 32 | 8.88 GiB | 1.46 / 2.02 | exit=0 |
| release-integration-probe-cs794 | eabadcc67e | probe | 18Gi / 32 | 4.50 GiB | 1.29 / 1.32 | exit=0 |

- release-integration-main-gz8kw (bc9077f30e, the head): build with -DWFAIL=ON, githash bc9077f30e, platform target
  [x86_64-pc-linux-gnu]; 48 of 48 Lake entries pass; 10 of 10 cases pass (rf_import_entry, rf_import_entries_raw,
  rf_replay_filter, rd_axioms_direct, rd_axioms_through and their controls); 68 of 68 named CTests pass; full suite 3
  of 4704 failed, the three network tests alone (elab/async_tcp_server_client.lean, elab/async_udp_sockets.lean,
  elab/uv_udp_truncated_datagram.lean). Exit 0. Records: gs://theorem-build-io/out/linux/release-integration/
  bc9077f30e7c792d2d58bc6ca52ed8d16482fe29/ (build/, toolchains/).
- release-integration-axioms-cwt28 (180445b0d8: the head's code, docstrings and one test string apart): build,
  remoteExecUsageKeep (with race-path), the four axiom-coverage cases on the stored-entry path, and 6 of 6 CTests
  (moduleUsageCensus, moduleUsageFormat, moduleUsageResolved, collectAxioms, collectAxiomsVisitOrder,
  pkg/collectAxioms) pass. Its exit 1 is only the six rf_* cases reading MISSING: they live in usageCutoffRefusals, which
  this quick check did not run; gz8kw runs it.
- The battery Jobs ran on eabadcc67e, which still had the backport (see the head's notes). fz4lp's exit 1 is the gate's
  literal rule failing on a04b GAP to HOLDS alone (0 INVALID, 0 DEFECT), which the battery's owner accepted. The probe
  and the r25 archive battery requested 32 CPUs and used about 2 (p95); later Jobs of those kinds need far fewer.

## 6. The head's notes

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
