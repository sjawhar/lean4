# Resident-hook reservation tests

LINUX-3839 exercises memoized package facets through the resident hook's build-index path. `targetMiss` instead uses a configured target to check its existing miss-hook path.

`test.sh` runs each build with `LEAN_ABORT_ON_PANIC=1` and a 120-second timeout. Any `PANIC` line, fixture timeout, wrong token, wrong reservation count or unexpected cycle fails the case. File gates and event files stay under the ignored `work/` directory. Event files carry creation and hook counts, since a failed job drops its buffered stdout. Polling uses 10 ms intervals and a 60-second bound; joins are established by `reservationCounts`, not elapsed time.

| Case | Expected behavior |
| --- | --- |
| `hitDrains` | After a seed creation, the first hit evicts the facet and releases two requests. One miss waits for both joins; all three requests receive the new creator's token. |
| `evictBeforeReturn` | The created job evicts its own stored key while a joiner is being released. Both requests receive the creator's token, with no second creation. This is no negative control: the lakefile cannot force the joiner's resume to follow eviction. |
| `hookHitCycle-unset` | An early hit with no hook records its fetched key, so a three-key build cycle is rejected. |
| `hookHitCycle-set` | The same cycle is rejected after a hit hook keeps the stored job. |
| `evictedHit` | A retained snapshot returns K's first attempt's unfinished job while K's second attempt joins X. The snapshot hit reaches only the returned job's body and inputs, so the build has no cycle error. |
| `aliasedEvictedHit` | Two K attempts return L's unfinished job unchanged. W reads the retained snapshot, then waits for M's continuation to join W. J's token reaches L's body, which fetched nothing on M's stack, so the build has no cycle error. |
| `sameTaskNewer` | W reads the live store after the second K attempt stores L's job. The hit names key K, which is on M's continuation's stack, so M's join of W reports a cycle naming K, M and W. |
| `targetMiss` | Three overlapping requests create one configured target, run one miss hook and accept two joins. |
| `oneCreation` | With the hook unset, three overlapping facet requests make one reservation and accept two joins. |
| `checkFetchEndedJoin` | In `runner/`, the resident background check reruns a kept facet. Through `checkFetch`'s frozen stack, a task fetches a non-memoized facet, joins a memoized key and returns. A sibling keeps the task's record live; `IO.hasFinished` confirms the joining task ended before the key's job fetches a frozen-stack key. The check finishes, the key is created once, and no cycle is reported. |
| `residentCrossBuildRetainedJob` | In `crossbuild/`, two actual resident builds in one process (`Reuse` and its kept store) retain `CrossMod:input` from Build 1 (`token?` cleared to `none`, `sameTask` preserved) and reuse it in Build 2 across `mapM`, `bindM`, `zipWith`+`mapM` (`.combine`), and a `fetchFrom` snapshot hit under a live join, with no Build 1 token activation or traversal, while a separate current-build cycle control in Build 2 still reports `build cycle detected`. |
| `dropDuringPublish` | A task holds the live-join counter's slot, which stops the publication of `publishing` inside its section of the table's lock, at its read of the counter, which comes before its store write. Meanwhile W takes the stored `dropped` out of the store with one update, as `Build.dropKeys` does. After the publication, `dropped` must still be absent: a publication that writes the store with one update keeps W's change, while one that read the store before the counter and writes that read afterwards puts `dropped` back. The ordering does not depend on a race, so one trial decides. |

Set `STORE_ONCE_CASES` to space- or comma-separated case names to select cases. `hookHitCycle` selects both hook variants. Unknown names and empty selections fail before a build starts.
