# The tested toolchain of `lake usage-imports`

The toolchain that a green build Job made from this branch, with `lake usage-imports` tested in it. A later green
toolchain replaces this record.

- Implements: INTERFACE.md Revision 7.
- Commit: `7d58590a58f7109b878eedeab8237b9e39786623` (sjawhar/lean4 `linux-2221/usage-imports`).
- Toolchain archive (the Job's stage 1, `tar` of `build/release/stage1`, zstd):
  - `gs://theorem-build-io/out/linux/release-integration/7d58590a58f7109b878eedeab8237b9e39786623/toolchains/usage-imports-main-skh7r-pff5p.tar.zst`,
    generation `1797846582750322`, 1,039,788,917 bytes;
  - the same bytes under `in/`, which build Jobs can read:
    `gs://theorem-build-io/in/linux/release-integration/7d58590a58f7109b878eedeab8237b9e39786623/toolchain-7d58590a58f7-f72c043e4ed3.tar.zst`,
    generation `1797846861095835`.
  - SHA-256: `f72c043e4ed3c7df2551694e8dead41e1a54347238a927d20ee79748add23d34`.
- `lean --githash`: `7d58590a58f7109b878eedeab8237b9e39786623`.
- `lake --version`: `Lake version 5.0.0-src+7d58590 (Lean version 4.36.0)`.
- Job: `usage-imports-main-skh7r` in `builds-linux` (pod `usage-imports-main-skh7r-pff5p`), 2026-12-21T09:39:25Z to
  09:49:47Z: build exit 0 (release preset, `-DWFAIL=ON`), githash checked, toolchain uploaded, Lake test
  `tests/lake/tests/usageImports` exit 0. Result archive:
  `gs://theorem-build-io/out/linux/release-integration/7d58590a58f7109b878eedeab8237b9e39786623/build/usage-imports-main-skh7r-pff5p.tar.zst`.
- Execution image:
  `us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/lbp-gates@sha256:4b4df1a1537ae6f81b4ad664dfe7fbdbc6540f0464a93b0c0f217cc05a96f175`.
