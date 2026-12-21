# The tested toolchain of `lake usage-imports`

The toolchain that a green build Job made from this branch, with `lake usage-imports` tested in it. A later green
toolchain replaces this record.

- Implements: INTERFACE.md Revision 15 (`.usage` version 22; Revision 15 changes only the text of section Limits).
- Commit built: `6c26b168cc93942be99eb889e05e8cd3df86446a` (sjawhar/lean4 `linux-2221/usage-imports`).
- Toolchain archive (the build Job's stage 1, `tar` of `build/release/stage1`, zstd):
  - `gs://theorem-build-io/out/linux/release-integration/6c26b168cc93942be99eb889e05e8cd3df86446a/toolchains/usage-imports-main-89ch5-vbltm.tar.zst`,
    generation `1797880001760646`, 1,041,024,749 bytes;
  - the same bytes under `in/`, which build Jobs can read:
    `gs://theorem-build-io/in/linux/release-integration/6c26b168cc93942be99eb889e05e8cd3df86446a/toolchain-6c26b168cc93-35f512303d8e.tar.zst`,
    generation `1797880212386625`.
  - SHA-256: `35f512303d8e536dc9e4fa0aae86502ea5608717d5d021064cada6a2f5ae0dee`.
- `lean --githash`: `6c26b168cc93942be99eb889e05e8cd3df86446a`.
- `lake --version`: `Lake version 5.0.0-src+6c26b16 (Lean version 4.36.0)`.
- Job: `usage-imports-main-89ch5` in `builds-linux`, 2026-12-21T18:57:00Z to 19:16:17Z: build exit 0 (release preset,
  `-DWFAIL=ON`), githash checked, toolchain uploaded; Lake tests `usageImports`, `usageBookkeeping`,
  `usageCutoffFacts` and `importBookkeepingCensus` exit 0; ctest `elab/importModulesDescribed.lean` and
  `elab/sealedDataCensus.lean` passed. Result archive:
  `gs://theorem-build-io/out/linux/release-integration/6c26b168cc93942be99eb889e05e8cd3df86446a/build/usage-imports-main-89ch5-vbltm.tar.zst`.
- Execution image:
  `us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/lbp-gates@sha256:4b4df1a1537ae6f81b4ad664dfe7fbdbc6540f0464a93b0c0f217cc05a96f175`.

Red first, each test against the toolchain before its fix:

- Revision 14, the census of the import-bookkeeping token: `usage-imports-archivetests-7jdb8` ("no declaration
  Lean.ImportBookkeepingToken.mk"), against the toolchain of `4664b001e017`.
- Revision 13, the order check's attribution: `usage-imports-archivetests-7mkmq` (`T.PickSide` frozen with
  `T.Pick2Consumer`); `namespacesExt` order-free: `usage-imports-archivetests-jrdhv` (`T.NsUse` frozen); both against
  the toolchain of `cff804a3c5f1`.
- Revision 12, the review's round 2: incomplete readers `usage-imports-archivetests-bpgvw` (input A) and
  `usage-imports-archivetests-gs7wd` (input B); header observations outside the manifest or the closure
  `usage-imports-archivetests-ct26c` and `usage-imports-archivetests-v5wcw`; against the toolchain of `8cd3e83d2352`.
- Revision 11 and before: as the previous records of this file give them (`git log -p -- ARTIFACT.md`).

Lean core: `importModulesCore` is as at the base, and every core module keeps its imports in their order; the emitters
and `Lean.Elab.Import` add, after them, the module of the readers that record import bookkeeping and an `import all` of
the code-free `Lean.ImportBookkeepingToken`. `Lean.importModulesDescribed` discovers the closure of `Lean` in
`importModulesCore`'s order (`tests/elab/importModulesDescribed.lean`). A workspace module that does `import all
Lean.ImportBookkeepingToken` can have its own reads listed as import bookkeeping, which `lake usage-imports` then does not
count as needs, though the cutoff still counts them as reads; the Lake test `importBookkeepingCensus` watches the
toolchain's own holders of the token (INTERFACE.md, Limits).

On F0 (machcsl-riscv `a821da127635137a16be9ac01ae25998cdc8475f`, 9313 modules built from nothing with the usage cutoff
on), this toolchain and Revision 10's, whose Lean core is the base's, compile all 29,900 outputs byte for byte the same
(9313 `.c`, 9313 `.ilean`, 9314 `.olean`, 490 each of `.ir`, `.ir.sig`, `.olean.private` and `.olean.server`, each
toolchain's githash masked): Job `usage-imports-f0outputs-plh6r`, result archive
`gs://theorem-build-io/out/linux/release-integration/f0probe/6c26b168cc93942be99eb889e05e8cd3df86446a/build/usage-imports-f0outputs-plh6r-65g2x.tar.zst`.
Its control, Revision 10's toolchain against itself, is identical too (Job `usage-imports-f0outputs-bh48z`).
On the same tree, each of the seven builds of F0's edit sequence rebuilds the same set of modules on this toolchain as on
Revision 10's (cold 9313; warm after 07 2220; h07 and f07 2 each; warm after 12 405; h12 and f12 25 each): Job
`usage-imports-regress-slice-fwsc4`, run directory `regress/runs/slice-6c26b168cc93.uVY40a`.

Replaces the toolchain of `4664b001e017` (Revision 13; Job `usage-imports-main-l7bc8`, SHA-256
`8c905ffcc4f2185d26b9b6914f196d9404862c5be2f0cb90b40ca0eedb574011`).
