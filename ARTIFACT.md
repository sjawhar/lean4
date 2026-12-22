# The tested toolchain of `lake usage-imports`

The toolchain that a green build Job made from this branch, with `lake usage-imports` tested in it. A later green
toolchain replaces this record.

- Implements: INTERFACE.md Revision 17 (`.usage` version 21, the base's).
- Commit built: `b33f67356e97cd2c33d1e907f7a80b1623adcc68` (sjawhar/lean4 `linux-2221/usage-imports`).
- Lean core: as at the base, `59bd785f9649`. `git diff 59bd785f9649 b33f67356e97 -- src/Lean src/Init src/Std
  src/library src/runtime src/include src/util src/kernel tests/elab` is empty. The toolchain differs from the base's
  in Lake alone: `Lake.UsageSidecar` and its `parse?` are public, and the CLI has `lake usage-imports`.
- Toolchain archive (the build Job's stage 1, `tar` of `build/release/stage1`, zstd):
  - `gs://theorem-build-io/out/linux/release-integration/b33f67356e97cd2c33d1e907f7a80b1623adcc68/toolchains/usage-imports-main-kfr62-lxw66.tar.zst`,
    generation `1797915116643040`, 1,042,279,493 bytes;
  - the same bytes under `in/`, which build Jobs can read:
    `gs://theorem-build-io/in/linux/release-integration/b33f67356e97cd2c33d1e907f7a80b1623adcc68/toolchain-b33f67356e97-b2f81c79ff99.tar.zst`,
    generation `1797915671592913`.
  - SHA-256: `b2f81c79ff99ffcff065cbc3fe6f54bc2936c39f1b3b02107f5f013e9c77e7b0`.
- `lean --githash`: `b33f67356e97cd2c33d1e907f7a80b1623adcc68`.
- `lake --version`: `Lake version 5.0.0-src+b33f673 (Lean version 4.36.0)`.
- Job: `usage-imports-main-kfr62` in `builds-linux`, 2026-12-22T04:41:00Z to 04:59:40Z: build exit 0 (release preset,
  `-DWFAIL=ON`), githash checked, toolchain uploaded; Lake tests `usageImports` and `usageCutoffFacts` exit 0. Result
  archive:
  `gs://theorem-build-io/out/linux/release-integration/b33f67356e97cd2c33d1e907f7a80b1623adcc68/build/usage-imports-main-kfr62-lxw66.tar.zst`.
- Execution image:
  `us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/lbp-gates@sha256:4b4df1a1537ae6f81b4ad664dfe7fbdbc6540f0464a93b0c0f217cc05a96f175`.

What the Lake test `usageImports` shows on this toolchain: the tool's import discovery order equals
`Lean.importModules`'s for Lean (2424 modules) and four fixture roots; for the red team's 23 readers
(usage-imports-order-redteam.md) the filter keeps the import whose drop reverses two providers, and `verify` verifies
every drop it proposes; `verify` verifies every proposal of the full fixture report (2 rounds), and drops what the
filter proposes but the build refutes (T.GateImports and T.UseDeprecated, whose builds fail; T.GateCount, whose
`.olean` and `.c` differ; T.ReplUse's replacement); a declaration planted in an edited module is seen; a build that does
not repeat (T.Stamp) makes the run invalid.

Red first, each test against the toolchain before its change, and the controls:

- `verify`'s `source` and `toolchain` (`bb491aa38bbb`): the tests fail against the toolchain of `64af0ed47527`, with no
  `source` in the output (Job `usage-imports-archivetests-mcbht`).
- The tool's discovery order, attribute givers and the deprecation case (`ba8a1e971537`): the tests fail against the
  toolchain of `dbc7aa57f553`, which has no `discoveryOrder` (Job `usage-imports-archivetests-bjqgx`).
- The removal control: scratch commit `45e76fbc6f70`, which judges each removal alone, fails `usageImports` at the
  overlapping cut, T.Overlap (Job `usage-imports-main-2rkcb`).
- Revision 16 and before: as the previous records of this file give them (`git log -p -- ARTIFACT.md`).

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
one: their Lean core is the same, and F0 imports no Lake module. `git diff 64af0ed47527 b33f67356e97 --stat`:

```
 F0-NOSKIP.md                             | 61 ++++++++++++++++++++++++++++++++
 INTERFACE.md                             |  8 +++++
 src/lake/Lake/CLI/UsageImports.lean      | 19 ++++++++++
 tests/lake/tests/usageImports/fixture.py |  6 ++++
 tests/lake/tests/usageImports/test.sh    | 10 +++---
 5 files changed, 99 insertions(+), 5 deletions(-)
```

Replaces the toolchain of `6c26b168cc93` (Revision 15; Job `usage-imports-main-89ch5`, SHA-256
`35f512303d8e536dc9e4fa0aae86502ea5608717d5d021064cada6a2f5ae0dee`).
