# Why seven of F0's records are `noskip`

F0 is machcsl-riscv `a821da127635137a16be9ac01ae25998cdc8475f`, built in full with the usage cutoff on. Of its 9313
compiles, 7 write a `.usage` with `noskip` set. `lake usage-imports` takes such a record as incomplete: it keeps the
module's imports, and those of every analyzed module of its closure, as they are.

## The cause

All 7 have the same cause. Each compile runs one or more instance searches that use up `synthInstance.maxHeartbeats`.
The elaborator catches the failure and goes on, so the compile still exits 0. `noskip` is set when the compile's
heartbeats ran out (`Core.heartbeatExhausted`, one of the four conditions of `noskip`,
src/Lean/Util/ModuleUsage.lean:1651-1652 at the base). That this is the condition that fires here is an inference from
the heartbeat reports below; ImportCone's instrumentation of the four conditions reads it directly.

These searches do not end. Each one fails at the default budget of 20000 (20,000,000 heartbeats), at 40000, and at
400000, at the same site, each time just past its budget. A larger budget does not complete them. Each goal is a
coercion that the elaborator tries and for which there is no instance:

| Site | Declaration | Searches that ran out | Goal that ran out | Heartbeats used at 20000 / 40000 / 400000 |
|---|---|---|---|---|
| Linux/UnitTest/Ctx/SoftirqInit.lean:550 | SqiLock | 1 | `CoeT (SwaitEntry → IProp GF) x (BitVec 64)` | 20,002,068 / 40,000,016 / 400,001,294 |
| Linux/UnitTest/Ctx/IrqwProtDefs.lean:133 | iwCplOk | 1 | `CoeT (Linux.Swq.SwaitEntry → IProp GF) x (BitVec 64)` | 20,000,004 / 40,002,101 / 400,001,193 |
| Linux/Model/LockKit/LockKitInline.lean:199 | lkk_inline_spin | 1 | `CoeT (?m = ?m ∨ ?m) ⋯ (BitVec 4)` | 20,001,798 / 40,000,964 / 400,000,105 |
| Linux/Model/TimekeepingCommon.lean:712 | tkRoWords | 3 | `CoeT (List (BitVec 8)) x (BitVec 64)` | 20,001,279 / 40,000,904 / 400,001,812 |
| Linux/kernel/time/timer_list/SysrqTimerListShow/Spec.lean:169 | stlsTdOk | 1 | `CoeT Bytes e (BitVec 64)`, inside the overloaded `le64` | 20,000,522 / 40,000,120 / 400,002,515 |
| Linux/Model/Draft/MapleRcuWrNode.lean:52 | MtWrNodeIf | 3 | `CoeT Bytes B PAddr` | 20,001,052 / 40,002,284 / 400,001,396 |
| Linux/Model/Draft/MapleRcuWrNode.lean:179 | MtWrNodeT | 3 | `CoeT Bytes B PAddr` | 20,001,411 / 40,001,250 / 400,000,947 |
| Linux/Model/Draft/MapleWrCtx.lean:76 | MtWrCtx | 3 | `CoeT Bytes B PAddr` | 20,001,592 / 40,000,815 / 400,002,673 |
| Linux/Model/Draft/MapleWrCtx.lean:369 | MtDeadAccess | 2 | `CoeT Bytes B PAddr` | 20,000,672 / 40,000,789 / 400,000,068 |

The fix is in machcsl-riscv, and it is merged: pull request #5456, "Fix seven incomplete Lean import-usage records",
merged into `main` on 2026-12-22T03:33:06Z as `f5fc0b776e3f4b96332ec38e6cad7672011e439a` (head
`02cc01689095b43356720333e4b51c867d398f4a`). ImportCone reports that on machcsl-riscv `main` after it, none of the
seven records is `noskip`, so they no longer keep their closures' 6,676 analyzed modules `unchanged`; this branch has
not measured that. F0 (`a821da12`) stays the fixed tree of this branch's gate and fixtures, with the seven records as
above. The recorder's rule is not changed: a record whose compile ran out of heartbeats may have missed a read, so it
is incomplete.

## How it was measured

- Job `usage-imports-f0imports-jb7tl` in `builds-linux`, run directory `check/runs/f0imports-6b42872835dc.eiuVBo`, on
  the unmodified F0 tree with the toolchain of `6b42872835dc`, whose `noskip` rule is the base's. It built F0 from
  nothing with the cutoff on (9313 modules, 0 errors). Then it compiled each of the 7 modules
  again as Lake does (`lean --setup`), with `LEAN_HEARTBEAT_REPORT=1` and `synthInstance.maxHeartbeats` at the
  default, at 40000 and at 400000. For each run it kept the heartbeat report (every site that ran out, with heartbeats
  used and the limit), the record and the exit code. Last, it compiled each module with `trace.profiler` (threshold
  500 ms), `trace.Elab.step` and `trace.Meta.synthInstance` set at each site. The goals in the table come from those
  traces.
- The traces of MapleRcuWrNode and MapleWrCtx reach the 50 MB output cap before their second site. Job
  `usage-imports-f0imports-4mtrf` (run directory `check/runs/f0imports-6c26b168cc93.Sgzgx6`, toolchain of
  `6c26b168cc93`) traced only lines 179 and 369. Its heartbeat reports repeat jb7tl's figures exactly. Its two traced
  compiles exit 1 only because the trace reached the 50 MB cap and closed the pipe. Neither printed an error.
- The result archive of jb7tl is
  `gs://theorem-build-io/out/linux/release-integration/f0probe/6b42872835dc506ec76c8826841a67126070a5d9/build/usage-imports-f0imports-jb7tl-stj2t.tar.zst`,
  generation `1797902324154099`. Each module's trace, heartbeat reports and source are also single objects under
  `gs://theorem-build-io/out/linux/usage-imports-noskip/jb7tl/<module>/` (`slow.txt`, `hbdefault.hbreport`,
  `hb40000.hbreport`, `hb400000.hbreport`, `source.lean`). `gcloud storage ls -a` lists their generations.
- An earlier probe (Job `usage-imports-f0imports-25wgx`, run directory `check/runs/f0imports-4664b001e017.0eNgT7`)
  compiled the 7 with and without `synthInstance.maxHeartbeats=40000`. Every compile exited 0 and every record stayed
  `noskip`. The `.olean` of SoftirqInit and LockKitInline differed between the two budgets; every `.c` and `.ilean`
  was the same.
