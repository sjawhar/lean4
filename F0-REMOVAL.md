# The import cuts `lake usage-imports` proposes on F0, checked by `verify`

The analysis of F0 and `lake usage-imports verify` on its proposals, in two runs. The scoped run (Job `usage-imports-f0imports-l26lh`, `--scope @/MachCSLMeta`) built the scope's targets twice with and twice without the proposals it could verify, compared every file of the workspace, and kept those that change no file but the edited modules' headers; every proposal with a dependent outside the scope is `unverified`. The whole-F0 run (Job `usage-imports-f0imports-48zhj`, below) stopped in its first baseline build. INTERFACE.md gives the files; ARTIFACT.md the toolchain.

- machcsl-riscv input: `a821da127635137a16be9ac01ae25998cdc8475f` (LINUX-3499's F0, unmodified: the closure of `Linux.UnitTest.Early.Audit439.ProofsP1.HubT1.T14.VectorNullA`).
- Toolchain: toolchain of 76de6981c593 (ARTIFACT.md, Job usage-imports-main-v5b9h).
- Job: `usage-imports-f0imports-l26lh` in `builds-linux`; its result archive: `gs://theorem-build-io/out/linux/release-integration/f0probe/76de6981c593344541f191ec583767c3d879056d/build/usage-imports-f0imports-l26lh-ftht4.tar.zst`, generation `1797965183561114`, SHA-256 `3786b171621f1b8d79ce8702617ea312da7776aa22415e92d2d5199a405a698e` (the files below are under `imports/`; `imports/verify.json` has SHA-256 `7a414253c8fb778d52e829d34c48b4f961f04b4fa1f9b289c24261aab0edf71b`).
- The analysis (`imports/report.json`): status findings analyzed 8702 rows 8702 findings 998 plain-removal rows 934 removals 2248 replacement rows 121 (dropping 325, adding 248) errors 0. frozen: incomplete record 6676, not frozen 2026.
- `verify` (`imports/verify.json`): status `unverified`; source `{'commit': '03e7716abe0f4ab5a1a80034ac42e0734ece98bc', 'dir': '/scratch/wU/tree', 'dirty': False}`; 1 rounds; baseline 214692 files; repeat builds: first nonzero exit 0, 0 files or modules that differed between two builds of the same sources; errors [].

## The whole-F0 run: stopped in the first baseline build

Job `usage-imports-f0imports-48zhj` (toolchain of 76de6981c593, 88 CPUs, 176Gi, `--max-rounds 2`, no `--scope`) ran `verify` on the same report: 8,702 rows analyzed, 998 modules edited (934 with plain removals, 2,248 imports; 121 with a replacement). Its result archive: `gs://theorem-build-io/out/linux/release-integration/f0probe/76de6981c593344541f191ec583767c3d879056d/build/usage-imports-f0imports-48zhj-96lgd.tar.zst`, generation `1797981163122305`, 21,965,427 bytes, SHA-256 `749f0120f983a8f942259fd790bd9ac451570e849854d37b7bf161943dbd2d03`.

- `verify` exited 2 after 16,380 s (18:39:24Z to 23:12:25Z) with `the build without the proposals fails (exit 1)`: the first baseline build (`lake build` of every target the root package declares, 176,420 jobs, the usage cutoff off) failed. No round ran, and no proposal was decided: 0 verified, 0 dropped, 0 invalid; all 998 edited modules' proposals are undecided. This toolchain predates Revision 21, so it wrote no record; Revision 21's `verify` would leave one marked `incomplete`, stage `baseline build 1`.
- It is not evidence that differs or is malformed, and not a fault of `verify`: 3,835 modules of the root package fail to elaborate at a821da12, each with error lines in its own source (`imports/verify.log`); none was killed by a signal (no `exited with signal`, `Killed` or out-of-memory line in the log). Among their error lines, 9,476 say `decide` proved the proposition false (as `KA.si_mem_available + 7900636#64 = 18446744071570494144#64`: kernel address constants that do not match the proofs), 3,158 are kernel application type mismatches and 641 elaboration type mismatches; others include `Unknown identifier Fdt.unflattenImage`. By prefix: `Linux.kernel.sched` 249 modules, `Linux.drivers.base` 232, `Linux.arch.riscv` 192, `Linux.kernel.time` 147, `Linux.drivers.of` 144. None is in F0's closure, whose 9,313 modules the cold build built with 0 errors.
- The run's long pole was one of those modules: `Linux.mm.show_mem.SiMemAvailable.Proof` failed after 15,243 s; the next slowest job took 1,055 s.
- Peaks: the largest process 140,038,440 KiB resident (`/usr/bin/time`'s maximum over `verify` and its descendants; which process is not recorded); the Job's cgroup `memory.peak` 188,978,561,024 bytes, the 176Gi limit, page cache included; `/scratch` 124,547,641,344 bytes at its peak; the tree after the run 113,370,370,464 bytes, of which `.lake` 111,311,661,276.

So `verify` of every target of the root package cannot pass on a821da12: its baseline does not build. [INFERENCE] These modules are ones machcsl's own CI does not build at this commit, or build from inputs (such as the address constants) that a Lake build of this tree does not regenerate; this was not checked.

## Verdicts

| Plain removals | Replacement | Modules |
|---|---|---|
| none | none | 7704 |
| none | unverified | 64 |
| unverified | none | 876 |
| unverified | unverified | 57 |
| verified | none | 1 |

Verified: 6 import lines removed by plain removals, and 0 more dropped by replacements.

## Rounds

| Round | Kind | Modules edited | Tried | Build exits | Invalid | Modules or files that differ | Dropped | Split | Builds (s) | Snapshots (s) |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | removals | 1 | 1 | 0, 0 | 0 | 0 | 0 | False | 1, 1 | 3, 3 |

Hashing against building (the baseline and every round): snapshots 13 s, builds 110 s, so hashing is 12.5% of the builds' time; the baseline: builds [106657, 1220] ms, snapshots [3160, 3309] ms.

## Proposals `verify` dropped, found invalid, or left unverified

- `Firmware.Hsm.SpecIpiList`: the scope does not hold Firmware.Hsm.SpecIpiList, so no build of the scope builds it
- `Firmware.Model.Draft.SbiIpiDevListLock`: the scope does not hold Firmware.Model.Draft.SbiIpiDevListLock, so no build of the scope builds it
- `Firmware.Model.Draft.SbiConsoleRtLock`: the scope does not hold Firmware.Model.Draft.SbiConsoleRtLock, so no build of the scope builds it
- `Firmware.Model.Draft.SbiHandoffRecords`: the scope does not hold Firmware.Model.Draft.SbiHandoffRecords, so no build of the scope builds it
- `Firmware.Model.Draft.SbiHsmHandoff`: the scope does not hold Firmware.Model.Draft.SbiHsmHandoff, so no build of the scope builds it
- `Firmware.Model.Draft.SbiInterface`: the scope does not hold Firmware.Model.Draft.SbiInterface, so no build of the scope builds it
- `Firmware.Model.Draft.HsmHandoffSync`: the scope does not hold Firmware.Model.Draft.HsmHandoffSync, so no build of the scope builds it
- `Firmware.Model.Draft.FdtWrite`: the scope does not hold Firmware.Model.Draft.FdtWrite, so no build of the scope builds it
- `Firmware.Model.Draft.SbiRwLock`: the scope does not hold Firmware.Model.Draft.SbiRwLock, so no build of the scope builds it
- `Firmware.Model.Draft.HsmStartWaiver`: the scope does not hold Firmware.Model.Draft.HsmStartWaiver, so no build of the scope builds it
- `Firmware.Model.Draft.TlbScratchMem`: the scope does not hold Firmware.Model.Draft.TlbScratchMem, so no build of the scope builds it
- `Firmware.Model.Draft.SbiHeapFootprint`: the scope does not hold Firmware.Model.Draft.SbiHeapFootprint, so no build of the scope builds it
- `Firmware.Model.Draft.HsmStart`: the scope does not hold Firmware.Model.Draft.HsmStart, so no build of the scope builds it
- `Firmware.Model.Draft.FwBaseCommon`: the scope does not hold Firmware.Model.Draft.FwBaseCommon, so no build of the scope builds it
- `Firmware.lib.sbi.sbi_tlb.CommonTlbRtDraft`: the scope does not hold Firmware.lib.sbi.sbi_tlb.CommonTlbRtDraft, so no build of the scope builds it
- `Firmware.lib.sbi.sbi_hsm.CommonHsmSecondStartR`: the scope does not hold Firmware.lib.sbi.sbi_hsm.CommonHsmSecondStartR, so no build of the scope builds it
- `Firmware.lib.sbi.riscv_atomic.AtomicCmpxchg.Spec`: the scope does not hold Firmware.lib.sbi.riscv_atomic.AtomicCmpxchg.Spec, so no build of the scope builds it
- `MachCSL.S.KptWinLike`: the scope does not hold MachCSL.S.KptWinLike, so no build of the scope builds it
- `MachCSL.S.KptMprv`: the scope does not hold MachCSL.S.KptMprv, so no build of the scope builds it
- `MachCSL.S.WpSctxLrScLoopOwnAdd`: the scope does not hold MachCSL.S.WpSctxLrScLoopOwnAdd, so no build of the scope builds it
- `MachCSL.Draft.KptLiveXlatePlat`: the scope does not hold MachCSL.Draft.KptLiveXlatePlat, so no build of the scope builds it
- `MachCSL.Draft.WpSctxPlatBootTextIrq`: the scope does not hold MachCSL.Draft.WpSctxPlatBootTextIrq, so no build of the scope builds it
- `MachCSL.Draft.WpSctxPlatLiftCsr`: the scope does not hold MachCSL.Draft.WpSctxPlatLiftCsr, so no build of the scope builds it
- `MachCSL.Draft.WpSctxPlatCsr`: the scope does not hold MachCSL.Draft.WpSctxPlatCsr, so no build of the scope builds it
- `MachCSL.Draft.WpSctxPlatStepLk`: the scope does not hold MachCSL.Draft.WpSctxPlatStepLk, so no build of the scope builds it
- `MachCSL.Draft.PlatformRulesFenceAcq`: the scope does not hold MachCSL.Draft.PlatformRulesFenceAcq, so no build of the scope builds it
- `MachCSL.Draft.WpSctxPlatDivu`: the scope does not hold MachCSL.Draft.WpSctxPlatDivu, so no build of the scope builds it
- `MachCSL.Draft.WpSctxPlatAmo`: the scope does not hold MachCSL.Draft.WpSctxPlatAmo, so no build of the scope builds it
- `MachCSL.Draft.CellAmoKFacts`: the scope does not hold MachCSL.Draft.CellAmoKFacts, so no build of the scope builds it
- `MachCSL.Draft.BareTierR`: the scope does not hold MachCSL.Draft.BareTierR, so no build of the scope builds it
- `MachCSL.Draft.PlatformRulesShm`: the scope does not hold MachCSL.Draft.PlatformRulesShm, so no build of the scope builds it
- `MachCSL.Draft.WpSctxPlatBootText`: the scope does not hold MachCSL.Draft.WpSctxPlatBootText, so no build of the scope builds it
- `MachCSL.Draft.WpSctxPlatOver`: the scope does not hold MachCSL.Draft.WpSctxPlatOver, so no build of the scope builds it
- `MachCSL.Draft.BareLoadFs`: the scope does not hold MachCSL.Draft.BareLoadFs, so no build of the scope builds it
- `MachCSL.Draft.KptLiveAsidChange`: the scope does not hold MachCSL.Draft.KptLiveAsidChange, so no build of the scope builds it
- `MachCSL.Draft.DecodeInvariance`: the scope does not hold MachCSL.Draft.DecodeInvariance, so no build of the scope builds it
- `MachCSL.Draft.EcallPlatform`: the scope does not hold MachCSL.Draft.EcallPlatform, so no build of the scope builds it
- `MachCSL.Draft.KptLikeSv39MprvFit`: the scope does not hold MachCSL.Draft.KptLikeSv39MprvFit, so no build of the scope builds it
- `MachCSL.Draft.WpSctxPlatTextW`: the scope does not hold MachCSL.Draft.WpSctxPlatTextW, so no build of the scope builds it
- `MachCSL.Draft.WpSctxPlatAmoOwn`: the scope does not hold MachCSL.Draft.WpSctxPlatAmoOwn, so no build of the scope builds it
- and 957 more (`imports/verify.json`, `rows`).

## One verified removal

Module `MachCSLMeta`; the report row:

```json
{
 "unchanged": null,
 "status": "findings",
 "replace": null,
 "remove": [
  [
   "MachCSLMeta",
   "CheapEqns"
  ],
  [
   "MachCSLMeta",
   "FirstFast"
  ],
  [
   "MachCSLMeta",
   "OmegaMax"
  ],
  [
   "MachCSLMeta",
   "RealizeEqns"
  ],
  [
   "MachCSLMeta",
   "HmieFast"
  ],
  [
   "MachCSLMeta",
   "SymSimp"
  ]
 ],
 "pinned": [],
 "name": [
  "MachCSLMeta"
 ],
 "keep": [
  {
   "why": "order",
   "import": [
    "MachCSLMeta",
    "SimpAttr"
   ],
   "consumer": [
    "MachCSLMeta"
   ],
   "carries": [
    "MachCSLMeta",
    "SimpAttr"
   ]
  },
  {
   "why": "read",
   "import": [
    "MachCSLMeta",
    "Swp"
   ],
   "consumer": null,
   "carries": [
    "MachCSLMeta",
    "Swp"
   ]
  },
  {
   "why": "order",
   "import": [
    "MachCSLMeta",
    "StepOpts"
   ],
   "consumer": [
    "MachCSLMeta"
   ],
   "carries": [
    "MachCSLMeta",
    "StepOpts"
   ]
  },
  {
   "why": "read",
   "import": [
    "MachCSLMeta",
    "FrameFilter"
   ],
   "consumer": null,
   "carries": [
    "MachCSLMeta",
    "FrameFilter"
   ]
  },
  {
   "why": "read",
   "import": [
    "MachCSLMeta",
    "IpmFast"
   ],
   "consumer": null,
   "carries": [
    "MachCSLMeta",
    "IpmFast"
   ]
  },
  {
   "why": "read",
   "import": [
    "MachCSLMeta",
    "KApply"
   ],
   "consumer": null,
   "carries": [
    "MachCSLMeta",
    "KApply"
   ]
  },
  {
   "why": "read",
   "import": [
    "MachCSLMeta",
    "CodeK"
   ],
   "consumer": null,
   "carries": [
    "MachCSLMeta",
    "CodeK"
   ]
  },
  {
   "why": "order",
   "import": [
    "MachCSLMeta",
    "KAddr"
   ],
   "consumer": [
    "MachCSLMeta"
   ],
   "carries": [
    "MachCSLMeta",
    "KAddr"
   ]
  },
  {
   "why": "order",
   "import": [
    "MachCSLMeta",
    "RegChain"
   ],
   "consumer": [
    "MachCSLMeta"
   ],
   "carries": [
    "MachCSLMeta",
    "RegChain"
   ]
  },
  {
   "why": "order",
   "import": [
    "MachCSLMeta",
    "RegRead"
   ],
   "consumer": [
    "MachCSLMeta"
   ],
   "carries": [
    "MachCSLMeta",
    "RegRead"
   ]
  },
  {
   "why": "read",
   "import": [
    "MachCSLMeta",
    "StepPrims"
   ],
   "consumer": null,
   "carries": [
    "MachCSLMeta",
    "StepPrims"
   ]
  }
 ],
 "incomplete": null
}
```

The patch `verify` built, which `lake usage-imports apply` writes:

```json
{
 "add": [],
 "after": "872e9265c94ec58b1daa4a19bf4c0cc6e5313d91fe505a8792f3bb750fb1ab24:906",
 "before": "74b3f2ba128ed52010a40546497cb60045bafe3390b256065fc14ac2074b93f6:906",
 "file": "MachCSLMeta.lean",
 "lines": [
  {
   "after": "                            ",
   "before": "import MachCSLMeta.CheapEqns",
   "line": 15
  },
  {
   "after": "                            ",
   "before": "import MachCSLMeta.FirstFast",
   "line": 16
  },
  {
   "after": "                           ",
   "before": "import MachCSLMeta.OmegaMax",
   "line": 18
  },
  {
   "after": "                              ",
   "before": "import MachCSLMeta.RealizeEqns",
   "line": 19
  },
  {
   "after": "                           ",
   "before": "import MachCSLMeta.HmieFast",
   "line": 21
  },
  {
   "after": "                          ",
   "before": "import MachCSLMeta.SymSimp",
   "line": 23
  }
 ],
 "remove": [
  [
   "MachCSLMeta",
   "CheapEqns"
  ],
  [
   "MachCSLMeta",
   "FirstFast"
  ],
  [
   "MachCSLMeta",
   "OmegaMax"
  ],
  [
   "MachCSLMeta",
   "RealizeEqns"
  ],
  [
   "MachCSLMeta",
   "HmieFast"
  ],
  [
   "MachCSLMeta",
   "SymSimp"
  ]
 ]
}
```

Its outputs after the round that verified it (`rounds[].built`), which a pull request of the cut cites with this Job:

```json
{
 "name": [
  "MachCSLMeta"
 ],
 "outputs": {
  "c": "bfe9aabfe321c82fcb54e193d5f49cff1616d3661f8878469387358a532687d6:3586",
  "c.o.export": "6ef69addded9c88c89a50cd5a510bf7685edadf241ca23b0cf2e07b88f8216d0:4824",
  "ilean": "3bb218eaa90d26fdd3ab925b51dc038c77baec821b6bb262373f3ab69dc1ffe6:543",
  "log": "8fc127668b0128d3aa507f07c551c9b544ded2f11f55247ec2c8b4eb522e1fd2:688",
  "olean": "e018fc88c1cadc53adf5610069c3106b3bfad7b3bd45f931bcfd2a792d456ea2:2464"
 }
}
```

## The planted-difference control

`verify --plant MachCSLMeta` on that module's row alone (`imports/plant-verify.json`): status `dropped`, the planted declaration seen in its outputs ['olean', 'ilean'].
