# The tested toolchain of `lake usage-imports`

The toolchain that a green build Job made from this branch, with `lake usage-imports` tested in it. A later green
toolchain replaces this record.

- Implements: INTERFACE.md Revision 8.
- Commit: `76a7cb2e95a7316d80d9d1f3facc8db1394f3e0a` (sjawhar/lean4 `linux-2221/usage-imports`).
- Toolchain archive (the Job's stage 1, `tar` of `build/release/stage1`, zstd):
  - `gs://theorem-build-io/out/linux/release-integration/76a7cb2e95a7316d80d9d1f3facc8db1394f3e0a/toolchains/usage-imports-main-n7lvk-w4q94.tar.zst`,
    generation `1797848566680185`, 1,039,475,014 bytes;
  - the same bytes under `in/`, which build Jobs can read:
    `gs://theorem-build-io/in/linux/release-integration/76a7cb2e95a7316d80d9d1f3facc8db1394f3e0a/toolchain-76a7cb2e95a7-778a4e988bbe.tar.zst`,
    generation `1797848706391159`.
  - SHA-256: `778a4e988bbe0ccf42a285cc8e440d7c07fc5886176284ce1f315c60e333b290`.
- `lean --githash`: `76a7cb2e95a7316d80d9d1f3facc8db1394f3e0a`.
- `lake --version`: `Lake version 5.0.0-src+76a7cb2 (Lean version 4.36.0)`.
- Job: `usage-imports-main-n7lvk` in `builds-linux` (pod `usage-imports-main-n7lvk-w4q94`), 2026-12-21T10:12:16Z to
  10:22:52Z: build exit 0 (release preset, `-DWFAIL=ON`), githash checked, toolchain uploaded, Lake test
  `tests/lake/tests/usageImports` exit 0. Result archive:
  `gs://theorem-build-io/out/linux/release-integration/76a7cb2e95a7316d80d9d1f3facc8db1394f3e0a/build/usage-imports-main-n7lvk-w4q94.tar.zst`.
- Execution image:
  `us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/lbp-gates@sha256:4b4df1a1537ae6f81b4ad664dfe7fbdbc6540f0464a93b0c0f217cc05a96f175`.

Replaces the toolchain of `7d58590a58f7` (Revision 7; Job `usage-imports-main-skh7r`, SHA-256
`f72c043e4ed3c7df2551694e8dead41e1a54347238a927d20ee79748add23d34`).
