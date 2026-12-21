# The tested toolchain of `lake usage-imports`

The toolchain that a green build Job made from this branch, with `lake usage-imports` tested in it. A later green
toolchain replaces this record.

- Implements: INTERFACE.md Revision 9.
- Commit built: `d6e941b6a127b2cfdb47b4a2788a66bfcbc25f0c` (sjawhar/lean4 `linux-2221/usage-imports`). The commits after
  it up to `904d6a21e1db8b6659508cc7ede999cb05f2df6e` change only `tests/lake/tests/usageImports`.
- Toolchain archive (the build Job's stage 1, `tar` of `build/release/stage1`, zstd):
  - `gs://theorem-build-io/out/linux/release-integration/d6e941b6a127b2cfdb47b4a2788a66bfcbc25f0c/toolchains/usage-imports-main-5r56l-lf2p7.tar.zst`,
    generation `1797852315432092`, 1,039,744,407 bytes;
  - the same bytes under `in/`, which build Jobs can read:
    `gs://theorem-build-io/in/linux/release-integration/d6e941b6a127b2cfdb47b4a2788a66bfcbc25f0c/toolchain-d6e941b6a127-6e7425b7125c.tar.zst`,
    generation `1797852369092029`.
  - SHA-256: `6e7425b7125c196dc13b44a61f2e870eefb327d57481300e2ead612edba565fd`.
- `lean --githash`: `d6e941b6a127b2cfdb47b4a2788a66bfcbc25f0c`.
- `lake --version`: `Lake version 5.0.0-src+d6e941b (Lean version 4.36.0)`.
- Build Job: `usage-imports-main-5r56l` in `builds-linux`, 2026-12-21T11:15:15Z to 11:25:19Z: build exit 0 (release
  preset, `-DWFAIL=ON`), githash checked, toolchain uploaded. Result archive:
  `gs://theorem-build-io/out/linux/release-integration/d6e941b6a127b2cfdb47b4a2788a66bfcbc25f0c/build/usage-imports-main-5r56l-lf2p7.tar.zst`.
  Its own run of the test failed at the new root-scope check: the dotted modules of that test revision opened no
  section at the root namespace, so they read no root scope (a test defect, fixed in `904d6a21e1db`).
- Test Job: `usage-imports-archivetests-jfggj`, the tests of `904d6a21e1db` against this toolchain (archive
  `head`, githash checked), 2026-12-21T11:28:45Z to 11:29:09Z: Lake test `tests/lake/tests/usageImports` exit 0. Result
  archive:
  `gs://theorem-build-io/out/linux/release-integration/904d6a21e1db8b6659508cc7ede999cb05f2df6e/build/usage-imports-archivetests-jfggj-dlrdh.tar.zst`.
- Execution image (both Jobs):
  `us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/lbp-gates@sha256:4b4df1a1537ae6f81b4ad664dfe7fbdbc6540f0464a93b0c0f217cc05a96f175`.

Notes:

- Revision 9 fixes the failure ImportCone reproduced on Revision 8 (Job `lc-import-r8-inputs-rvznw`, log
  `gs://theorem-build-io/out/linux/lean-build-job/lc-import-r8-inputs-rvznw/build.log`): `analyze` refused the read set
  of `UsageImportsFixture.«Notation.only»`, whose scope read of namespacesExt is at the root namespace `[]`. The test's
  dotted modules `T.«Notation.only»` and `T.«Inst.only»` read the same scope; against Revision 8's toolchain the test
  fails there with the same error (Job `usage-imports-archivetests-xblqj`).

Replaces the toolchain of `76a7cb2e95a7` (Revision 8; Job `usage-imports-main-n7lvk`, SHA-256
`778a4e988bbe0ccf42a285cc8e440d7c07fc5886176284ce1f315c60e333b290`).
