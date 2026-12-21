# The tested toolchain of `lake usage-imports`

The toolchain that a green build Job made from this branch, with `lake usage-imports` tested in it. A later green
toolchain replaces this record.

- Implements: INTERFACE.md Revision 11 (`.usage` version 22).
- Commit built: `b9090b86eac31d5419829d21409c29ef2d9da589` (sjawhar/lean4 `linux-2221/usage-imports`).
- Toolchain archive (the build Job's stage 1, `tar` of `build/release/stage1`, zstd):
  - `gs://theorem-build-io/out/linux/release-integration/b9090b86eac31d5419829d21409c29ef2d9da589/toolchains/usage-imports-main-2gkds-mxtvm.tar.zst`,
    generation `1797859867741802`, 1,040,183,674 bytes;
  - the same bytes under `in/`, which build Jobs can read:
    `gs://theorem-build-io/in/linux/release-integration/b9090b86eac31d5419829d21409c29ef2d9da589/toolchain-b9090b86eac3-c46306fcc891.tar.zst`,
    generation `1797860430605562`.
  - SHA-256: `c46306fcc8913c8af5642859e9fa7ab8f74048848cc15b8a2d98e8e3b1fab657`.
- `lean --githash`: `b9090b86eac31d5419829d21409c29ef2d9da589`.
- `lake --version`: `Lake version 5.0.0-src+b9090b8 (Lean version 4.36.0)`.
- Job: `usage-imports-main-2gkds` in `builds-linux`, 2026-12-21T13:21:55Z to 13:39:11Z: build exit 0 (release preset,
  `-DWFAIL=ON`), githash checked, toolchain uploaded, Lake tests `usageImports`, `usageBookkeeping` and
  `usageCutoffFacts` exit 0. Result archive:
  `gs://theorem-build-io/out/linux/release-integration/b9090b86eac31d5419829d21409c29ef2d9da589/build/usage-imports-main-2gkds-mxtvm.tar.zst`.
- Execution image:
  `us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/lbp-gates@sha256:4b4df1a1537ae6f81b4ad664dfe7fbdbc6540f0464a93b0c0f217cc05a96f175`.

Notes:

- The review's fixes (review-usage-imports.md), each red first against the toolchain before it:
  - P1-1, a body read of an import's deprecation entry: Job `usage-imports-archivetests-9cmnj` (Revision 10's toolchain
    proposes removing `T.Deprecated`); the recorder's `importBookkeeping`, `usageBookkeeping`: Job
    `usage-imports-archivetests-rfd44` (no such field before). The `readModules` rows of the `usageBookkeeping` fixture
    are the same with and without the tag (that Job's log against `usage-imports-main-58jxq`'s): 4 rows, digests equal.
  - P2/P3, malformed evidence: Job `usage-imports-archivetests-zm95x` (`analyze: "true"` accepted).
  - P1-2, an observed header: Job `usage-imports-archivetests-pwmbn` (proposes removing `T.A`'s import of `T.X`).
  - P1-3, the order of instance providers: Job `usage-imports-archivetests-748bg` (proposes removing `T.PickA` and
    `T.PickB`).
- Revision 10 (an incomplete record reads its whole closure): red Job `usage-imports-archivetests-562zl`.
- Revision 9 fixed the failure ImportCone reproduced on Revision 8 (Job `lc-import-r8-inputs-rvznw`): the root
  namespace `[]` in a scope's namespace position; red Job `usage-imports-archivetests-xblqj`.

Replaces the toolchain of `d6e941b6a127` (Revision 9; Job `usage-imports-main-5r56l`, SHA-256
`6e7425b7125c196dc13b44a61f2e870eefb327d57481300e2ead612edba565fd`).
