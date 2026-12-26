# LINUX-3839 implementer recovery: pod replacement 2026-12-26

Round: `pod:9ff68477-f394-448d-9649-b0a47ef3e923`. No new qualification work may start during this round. No compiler, render, model invocation or integration is authorized by the current source-only decision.

## Current work and evidence

The completed [candidate-loop source review](dispatch://LINUX-3839/artifact/route-loop-independent-source-review-md) returned SOURCE PASS (inspection only) and artifact-bound PROPOSAL PASS. The [pinned proposal](dispatch://LINUX-3839/artifact/route-loop-qualification-proposal-md) and source were returned to the architect in [2eff2039](dispatch://LINUX-3839/comment/2eff2039-a6c8-492e-9472-8e92049705a1). The architect's earlier source assessment is [752b042a](dispatch://LINUX-3839/comment/752b042a-733a-4719-a019-c1df330555a2). A separate execution decision is still required; repaired-before-control ordering is enforced by the submitter, not the entry.

Corrected source root: `/legion/scratch/tmp/impl-3839/regcases/pcode/model/route-loop-source-v2.Cv5inR9E`.

- [Frozen source archive](dispatch://LINUX-3839/artifact/route-loop-source-v2-tar-zst):153577 bytes, SHA256 `8bea88e218ca1b18e3006976c0b67d4b4d7d5276450e9f30c6d1303f4e5b1ea7`.
- Full copied Test SHA256 `87e3ffa070f3297277cf25bb7aa7790d27c1fd4865784d231b01b610812abb25`.
- Patch04 `c8eedbca00ec207a6695bf192abb5f3d13f028f653674c8dc34d12fd93d15bed`; patch05 `6d20a6b2f8f481ca3cb6744eb68c7c2757d95c9dcfd32522bdafc9029e4fd9b6`.
- Exact candidate SHA256 `eab59d7cfaf6041d34c77a142894a4d62bd4db9ab97db96c30683d1b0b571195` and semantic prefix401882 bytes remain unchanged.
- [Source report](dispatch://LINUX-3839/artifact/route-loop-source-report-md), [combined overlay](dispatch://LINUX-3839/artifact/route-loop-overlay-patch), [source argument](dispatch://LINUX-3839/artifact/route-loop-source-argument-md), [Main byte checks](dispatch://LINUX-3839/artifact/route-loop-main-byte-review-txt) and [saved reference](dispatch://LINUX-3839/artifact/route-loop-reference-evidence-json) are attached.

The fixed-route v2 run is already accepted at its narrow scope, with corrected [report](dispatch://LINUX-3839/artifact/routequal-v2-result-md), [audit](dispatch://LINUX-3839/artifact/routequal-v2-evidence-audit-json) and [independent outcome review](dispatch://LINUX-3839/artifact/routequal-v2-independent-outcome-review-md). No rerun is needed. All five original full-size/full-length searches and final-head checks remain required.

## Repository preservation

The shared working copy was inherited, not changed for this source-only task: `@ f58a883813aef267c8263b2e10a6b3181d17cc70`, parent `48fd576cd056dbfaab2a6b38436a7559e48cd29a`. It contains only `pod-facts.txt`, `results.tsv`, `run.json`, `summary.txt` and `tests/storeOnceModel.1.log` above that parent. The issue PR bookmark is still `962f2b9574e95ec25ad0ef4ccc6fc2abb4454598`. Do not reset or merge inherited work into it.

The complete inherited working-copy history was pushed unchanged to `sjawhar/lean4` branch `legion/LINUX-3839.pod-recovery-20261226`. Empty historical commit `3ccefe1c58fe0f55d31ea7cd0256c844eed0ed7d` was pushed unchanged to `legion/LINUX-3839.pod-empty-20261226` through the wrapped Git command after jj refused its missing author/committer; no metadata was rewritten and no hook was bypassed.

Scratch code/scripts are copied, byte-and-mode checked, under `recovery-20261226/impl-3839/` on separate branch `legion/LINUX-3839.pod-sources-20261226`, based on issue head962f2b95. This is preservation, not production integration or execution approval. Restore files to `$TMPDIR/impl-3839` only if needed. Do not merge this branch into the issue PR. `sources.tsv` records every preserved source file's original mode and SHA256.

Three otherwise-unreferenced commits in the companion `theorem-labs/agent-infra` clone were preserved unchanged on branches `legion/LINUX-3839.pod-ai-e8dd-20261226` (`e8dd7f6d9e4c01f552721b889b299c563b9ae9aa`), `legion/LINUX-3839.pod-ai-09ad-20261226` (`09ad974ee88d156f088ed0b122f05228bc957117`) and `legion/LINUX-3839.pod-ai-0b17-20261226` (`0b1719ecee08869bf23e9ad6482f9829a4e94b87`). Existing fixedcost head78c35e59 is already on origin. No companion working-copy edits were found.

## Resume

1. Read Legion's current record and newest architect decision before acting. The current source review is not execution authority.
2. Read the issue's current approved spec/Verification and adopted plan. The local ledger says v457 with later architect decisions; pending v458 notes are not adopted authority.
3. Restore source/scripts from the recovery branch and raw evidence from Dispatch or the recovery archive linked with this handover. Recreate grants through the normal broker; no credentials are archived.
4. Reacquire the pinned external runner `0c48ff1c7e60b08a572eb72925b09e78d2f3e044` if a later execution decision calls for it. Existing route is l22-laketests manager, helper `gate-runtime/submit_rows.py`. No build-cache substitution or runner change is authorized.
5. Do not repeat completed reference or fixed-route runs. Any later candidate-loop qualification uses original holdReadMark through exact RouteFrontier.exploreLayered, repaired completion before designated control, with the proposal's unchanged semantic targets and resource/evidence boundaries.

All started subagents and qualification collectors have ended. No running model Job, subagent or service is claimed. Recovery transfers, if still running, must finish before ready_for_update.
