# The tested toolchain of `lake usage-imports`

The toolchain that a green build Job made from this branch, with `lake usage-imports` tested in it. A later green
toolchain replaces this record.

- Implements: INTERFACE.md Revision 13 (`.usage` version 22).
- Commit built: `4664b001e017a671a4dd717240e1efabcf8264b8` (sjawhar/lean4 `linux-2221/usage-imports`).
- Toolchain archive (the build Job's stage 1, `tar` of `build/release/stage1`, zstd):
  - `gs://theorem-build-io/out/linux/release-integration/4664b001e017a671a4dd717240e1efabcf8264b8/toolchains/usage-imports-main-l7bc8-xmlgj.tar.zst`,
    generation `1797869060749289`, 1,040,812,215 bytes;
  - the same bytes under `in/`, which build Jobs can read:
    `gs://theorem-build-io/in/linux/release-integration/4664b001e017a671a4dd717240e1efabcf8264b8/toolchain-4664b001e017-8c905ffcc4f2.tar.zst`,
    generation `1797869700886418`.
  - SHA-256: `8c905ffcc4f2185d26b9b6914f196d9404862c5be2f0cb90b40ca0eedb574011`.
- `lean --githash`: `4664b001e017a671a4dd717240e1efabcf8264b8`.
- `lake --version`: `Lake version 5.0.0-src+4664b00 (Lean version 4.36.0)`.
- Job: `usage-imports-main-l7bc8` in `builds-linux`, 2026-12-21T15:54:50Z to 16:14:17Z: build exit 0 (release preset,
  `-DWFAIL=ON`), githash checked, toolchain uploaded; Lake tests `usageImports`, `usageBookkeeping`,
  `usageCutoffFacts` and `importBookkeepingCensus` exit 0; ctest `elab/importModulesDescribed.lean` and
  `elab/sealedDataCensus.lean` passed. Result archive:
  `gs://theorem-build-io/out/linux/release-integration/4664b001e017a671a4dd717240e1efabcf8264b8/build/usage-imports-main-l7bc8-xmlgj.tar.zst`.
- Execution image:
  `us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/lbp-gates@sha256:4b4df1a1537ae6f81b4ad664dfe7fbdbc6540f0464a93b0c0f217cc05a96f175`.

Red first, each test against the toolchain before its fix:

- Revision 13, the order check's attribution: `usage-imports-archivetests-7mkmq` (`T.PickSide` frozen with
  `T.Pick2Consumer`); `namespacesExt` order-free: `usage-imports-archivetests-jrdhv` (`T.NsUse` frozen); both against
  the toolchain of `cff804a3c5f1`.
- Revision 12, the review's round 2: incomplete readers `usage-imports-archivetests-bpgvw` (input A) and
  `usage-imports-archivetests-gs7wd` (input B); header observations outside the manifest or the closure
  `usage-imports-archivetests-ct26c` and `usage-imports-archivetests-v5wcw`; the census of import bookkeeping
  `usage-imports-archivetests-5rjn7` ("Lean.noteUsageImportBookkeepingNative is not private"); against the toolchain
  of `8cd3e83d2352`.
- Revision 11 and before: as the previous records of this file give them (`git log -p -- ARTIFACT.md`).

`importModulesCore` is as at the base (`git diff 59bd785f9649 -- src/Lean/Environment.lean` only adds lines);
`Lean.importModulesDescribed` beside it discovers the closure of `Lean` in the same order
(`tests/elab/importModulesDescribed.lean`).

Replaces the toolchain of `b9090b86eac3` (Revision 11; Job `usage-imports-main-2gkds`, SHA-256
`c46306fcc8913c8af5642859e9fa7ab8f74048848cc15b8a2d98e8e3b1fab657`).
