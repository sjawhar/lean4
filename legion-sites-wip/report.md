# Sites 1 and 2 built, and the build store's writers for 3a (LINUX-3839)

For [the architect's acceptance](dispatch://LINUX-3839/comment/6b71c808-f5b3-46a5-8adb-958c606a3877) and [its narrowing of site 1](dispatch://LINUX-3839/comment/3b2f8513-5b1a-4b58-8ccb-b03003613b44).

**Outcome.**
- **The patch is ready.** `sites.patch` (SHA-256 `c9f95e9f2422d397fbb2f74043bdfe0abf93968de92a07b6f6efe1932adf3e42`) changes one file, `Reservations.lean`: +8/−3, against `2d381de6`. It is committed locally as `5ebc759b0d` on branch `sites` in `sites/repo`. It applies cleanly to `gate-runtime/repo` at `2d381de6` (`git apply --check`).
- **Site 1:** the registry's shards hold `ReservationTable.PersistentMap`, and there are still 64 shards. In the pod, its cost per register grows 1.4× from N to 10 N. `Std.HashMap`'s grows 22× at the shard's end.
- **Site 2:** the `.finish` entry is built before the log's take.
- **3a.1 (store written by get and set) is not safe as proposed.** In a tree with LINUX-2856's resident member, `Build.dropKeys` writes the build's store during the build without the table lock.
- No Lake was built in the pod. The compile Job and the objdump check on its `libLake_shared.so` are still to run.

Citations: R = `src/lake/Lake/Build/Reservations.lean`, F = `Fetch.lean`, at `2d381de6` unless a line says `sites`. "r25" = the r25 port's head `f437b80d` (`origin/legion/LINUX-2856.r25-port`, fetched today). Every timing is a pod timing: gVisor, 2.5 CPUs shared with other roles, Lean 4.36.0 `507b0038`.

---

## 1. Registry: `PersistentMap` behind each of the 64 shard mutexes

### 1.1 Micro-test

Source: `microtests/RegTest3.lean`; output: `microtest-results.txt` (the final runs, and the earlier runs given in brackets).

- **Setup.** Each run makes 64 shards, as R 66-74 and 409-416 do, and a task captures them before the timed registers. So each shard's map is shared, as in a build.
- **The options:**
  - "PersistentMap" is a copy of `ReservationTable.PersistentMap` (RT 105-134), the type the patch uses;
  - `Lean.PersistentHashMap` is the same trie without the wrapper;
  - `Std.HashMap` is today's map.
- **The columns:** "Last 20,000" times only the last 20,000 registers, after the shards were filled in place before being shared. It is the cost at the shard's final size.

| N | Map, 64 shards, shared | µs per register | Total ms | Lookup µs | Making the shards, ms | Last 20,000, µs per register |
|---|---|---|---|---|---|---|
| 147,881 | PersistentMap | 1.45–1.46 | 215–216 | 0.67–0.68 | 0.04–0.06 | 1.88 |
| 147,881 | `Lean.PersistentHashMap` | 1.41 [1.33–1.47] | 209 [197–218] | 0.74 [0.62–0.64] | 0.03 | — |
| 147,881 | `Std.HashMap` | 8.92–9.91 [9.20–10.10] | 1,320–1,465 [1,360–1,493] | 0.47–0.49 | 0.03–0.05 | 14.3 [16.6] |
| 1,478,810 | PersistentMap | 2.00–2.11 | 2,956–3,122 | 0.86–0.92 | 0.03–0.05 | 2.41 |
| 1,478,810 | `Lean.PersistentHashMap` | 2.19 [2.29–2.48] | 3,241 [3,393–3,671] | 0.88 [0.90–1.18] | 0.04 | [3.09] |
| 1,478,810 | `Std.HashMap` | not run in full (see below) | — | 0.50 [0.42–0.82] | 0.03–0.04 | 319.8 [333.8, 333.8] |

- **From N to 10 N:**
  - PersistentMap's cost per register rises 1.4× (1.45 → 2.0–2.1 µs), and 1.3× at the shard's end (1.88 → 2.41). An insert copies one path of the trie, which gets one level deeper.
  - `Std.HashMap`'s cost at the shard's end rises 22× (14.3 → 319.8 µs). Each insert copies the shard's whole bucket array.
- **Why `Std.HashMap` was not run in full at 10 N:** its average cost would be about half the end cost, so the run would take ≈160 µs × 1,478,810 ≈ 240 s [inference], over the pod's 3-minute limit. At N, that half-end estimate (7.1 µs) is a little under the measured average (8.9–9.9 µs).

### 1.2 The decision rule (3b2f8513)

The rule: "Bring me more shards only if the persistent map's lookups cost more than the registers save." At N, per build:

| | Per operation | Operations per build | Per build |
|---|---|---|---|
| Lookups, extra cost of PersistentMap (0.67–0.68 vs 0.47–0.49 µs) | +0.18–0.21 µs | 364,396 lookups (d705b55c) | +66–77 ms |
| Registers saved (8.92–9.91 vs 1.45–1.46 µs) | −7.5–8.5 µs | 147,881 registers | −1,100–1,250 ms |

The registers save about 15 times what the lookups add, so **PersistentMap with 64 shards; no more shards.**

### 1.3 The change (`sites`, R 69-74)

```lean
/--
This build's `.task` cells by id. A shard's map is shared between threads, so an insert copies it
instead of updating it in place; a `PersistentMap` insert copies one path, a cost that does not grow
with the shard.
-/
public abbrev TaskRegistry := Array (Std.Mutex (ReservationTable.PersistentMap Nat TaskCell))
```

- **Nothing else changes.** `PersistentMap` already gives `[id]?` (RT 132-134), `insert` (RT 117-118) and `{}` (RT 112). So `TaskRegistry.lookup` (R 72-74), `register` (R 414-416), `StoreReservations.new` (R 409-412), `countsLoop` and `token` are unchanged.
- **Unchanged too:** what the registry holds, who registers and who finds a cell. `registryShards` stays 64 (R 67).
- `R` already imports `Lake.Build.ReservationTable` publicly (R 9), and it imports `Lean.Data.PersistentHashMap` (RT 15).
- **Elaboration check:** `microtests/RegistryTypeCheck.lean` builds the same `TaskRegistry`, `lookup`, `new` and `register` text against RT compiled from `sites` with `507b0038`'s `lean`. Its run printed "hits 1000 of 1000 registered, lookup of an unregistered id: false".
- **Departure from brief-2:** the reason went on `TaskRegistry`'s docstring (R 69), where the map type is, not on `registryShards`' (R 66). R 66 still says why there are shards, and that stays true.

**Expected saving [inference].**

- The build's registers cost ≈7.2 µs today (1,060 ms for 147,881; sitecost PS A:5-7), against 8.9–9.9 µs for `Std.HashMap` in the pod.
- At the same ratio, PersistentMap's 1.45 µs gives ≈1.1 µs in the build, ≈165 ms. The lookups add 20–77 ms.
- So site 1 saves **≈820–875 ms CPU, ≈0.33–0.35 s wall at 2.5 CPUs.** That is about 160 ms less than the 16,384-shard estimate in sitecost's report (≈1,030 ms).

### 1.4 The gate-warm cell's N

Not yet available: the gate-warm pair (`hotpath/gate/run-gate-2-gatehead.log`) was still copying its arm when I looked.

---

## 2. Log push (2a)

### 2.1 The change (`sites`, R 725-729)

```lean
      let edges ← work.edges.swap []
      work.life.modify (· + 1)
      let entry := StorePending.finish work.id (keptEdges edges)
      self.log.modify (entry :: ·)
```

**Pre-check of the compiled order:** `microtests/HoistTest.lean` mirrors `settleFast` inside an `admitted`-like wrapper and was compiled to C by `507b0038`'s `lean -c`.
- The old form calls `l_keptEdges` after `lean_st_ref_take(log)`.
- The new form calls `l_keptEdges` and allocates the entry before the take. Only the cons cell is allocated between take and put.

### 2.2 The objdump check: `check-log-window.sh`

SHA-256 `ec02a6d7a1ccad594321cbada57fbcd33cfbacbce570bac5fb150d253de04017`.

```
MAX_ALLOCS=1 sites/check-log-window.sh <arm>/lib/libLake_shared.so
```

- **What it does:** for every function whose symbol contains `_StoreReservations_settleFast___lam__`, it lists each call between a `lean_st_ref_take` and the next `lean_st_ref_put`, by address. The lambda's number differs between arms: it is `lam__1` in `hotpath/gate/gatehead/dis-settleFast-lam1.txt`.
- **PASS** when every window holds only allocation calls, at most `MAX_ALLOCS` each (default 1, the cons cell). Exit 0 on PASS, 1 on FAIL.
- **Tests** (`check-log-window-tests.txt`):
  - `A'`'s library (`b42f0aff`, `fe26f404`): **FAIL**, with `keptEdges`' `List.filterMapTR.go` at `0x93625c` and two allocations inside the log's window. This is the defect 2a fixes.
  - `A'`'s `holdAdmitted` act with `MAX_ALLOCS=2`: PASS. Its entry and cons are the only allocations.
  - `HoistTest`'s new form, linked into a shared library: PASS, one allocation. Its old form: FAIL.
  - A symbol that does not exist: FAIL, "no symbol containing …".

Run it on the compile Job's `libLake_shared.so` when the build exists.

---

## 3. Every writer of the build store (read-only; 3a not implemented)

"The store" is a build's `IO.Ref BuildStore`. `RecBuildT.run'` (F 70-72) makes it, from `Workspace.startBuild` (`Run.lean` 551 at `2d381de6`, 906 at r25). The fetch monad passes it to every fetch (F 91-114).

### 3.1 Gate head `2d381de6` (all of `src/lake/Lake`)

| File:line | Function | Operation | Table lock? | Reached during a build? |
|---|---|---|---|---|
| R 838 | `StoreReservations.publishJob` | `store.modify (·.insert key job)` | **yes**, inside `self.locked` (R 819-841) | yes, at each creation's publish (F 230) |
| `Util/StoreInsts.lean` 29-32 | `MonadDStore` for `StateRefT' ω (DPHashMap κ β) m` | `store k a := modify (·.insert k a)` | no | **no** [inference]: see below |
| F 70-72 (via `Run.lean` 551) | `RecBuildT.run'` | makes the ref with `{}` | — | before the build's first fetch |

- **Why the `StoreInsts` instance is not reached:** only `fetchOrCreateSequential` uses it (`Util/Store.lean` 52-59), through the low-priority instance (`Util/Store.lean` 70-72). Both `fetchOrCreate` sites, `Index.lean` 35 and 48, are in `FetchM`, where `instMonadFetchOrCreate1OfFetchM` (F 247-250) resolves them to `fetchOrReserve`. No other caller of `store`, `fetchOrCreateSequential` or `recFetchMemoize` is in `src/lake/Lake` (grep). The `A'` profile's frames show `recBuildWithIndex` → `fetchOrReserve`.
- **Readers only:** F 158, F 165, F 276 (`getBuildStoreSnapshot`), `Module.lean` 1738.
- **There is no resident member at this head:** no `Lake/CLI/Resident/`.
- **So at the gate head, the store has one writer during a build, and it holds the table lock.**

### 3.2 r25 port head `f437b80d` (LINUX-2856's line; no store member, so no table)

| File:line | Function | Operation | Lock held | Reached during a build? |
|---|---|---|---|---|
| `Build/Index.lean` 57 | `fetchOrCreateHooked` (46-60), memoized facet keys | `store.modify (·.insert key job)` | none (no table at r25) | yes, at each facet key's creation |
| `Build/Index.lean` 68 → `Util/Store.lean` 47-55 → `Util/StoreInsts.lean` 29-32 | `recBuildWithIndex`'s package targets → `fetchOrCreate` → `store key val` | `modify (·.insert k a)` | none | yes, at each package target's creation |
| `CLI/Resident/Keep.lean` 1315-1321 (`modifyGet` at 1317) | **`Build.dropKeys`** | `b.storeRef.modifyGet`: erases kept keys (`eraseStartJobs`, 1306-1311) in one atomic update | `b.walkLock` (Keep 1016), **not the table's** | **yes**, see below |
| `CLI/Resident/Keep.lean` 1800 | `Reuse.begin` (1633-1806) | `storeRef.set storeNow`: the kept store less the dirty units' keys | none | **no**: `buildStartHook` calls it in `Workspace.startBuild` (`Run.lean` 905), before `Job.async build` (906), so before the build's first fetch |
| `CLI/Resident/Keep.lean` 1453, 1711, 2668, 3025, 3039 | `stopBackground`, `begin`, `Reuse.check`, `Reuse.endBuild` | `r.keptRef.set …` | none | **not a build's store**: `keptRef` is the resident's kept store [inference]. `checkKey` (2576-2595) runs check fetches with it as the store, but its fetch function `checkFetch` (2551-2568) only reads `k.store` |

**When `dropKeys` runs during a build:**
- from `Build.drainIn` (1366-1374), through `dropUnits` (1348) and `dropUnreached` (1360);
- `drainIn` runs under `b.walkLock` from two places:
  - the store hook's `hit` (`Reuse.hookFor`, 1557-1563), at a fetch's store hit of a kept key that the build has not reached;
  - the process timer's `Reuse.drain` (1498-1501): "During a build it is the build's own drain". This one can come at any moment of the build.

**Readers only:** Keep 1179, 1564, 1924, 2708 (`b.storeRef.get`); `Server.lean` 969 (the observer, for status).

### 3.3 A tree with both members

LINUX-3839's hook branch `origin/legion/LINUX-3839.hook-r24` (`f6121bbd`) carries the store member with the resident member on #36's r24 head. Its writers during a build:

- `Reservations.lean` 705: `publishJob`'s `store.modify`, under the table lock.
  - The hook's `fetchOrCreateHooked` (`Index.lean` 49-64) sends a miss to `fetchOrCreate`, which is `fetchOrReserve` there (F 245).
- `Keep.lean` 1316: `Build.dropKeys`' `storeRef.modifyGet`, **without the table lock**.
- `Keep.lean` 1790: `storeRef.set` at the build's start.

**So 3a.1 as proposed would lose a drop.** The sequence:

1. publish reads the store, getting S;
2. `dropKeys` replaces S with S less D, in one atomic update;
3. publish sets S plus the job.

The kept keys D come back into the build's store, although the drain recorded them as dropped (`b.dropped`, Keep 1320). Today's `store.modify` at publish cannot interleave this way: it is one take and put, and `dropKeys`' `modifyGet` is too.

**Options for the architect** (none taken):

- (a) `dropKeys` takes the table lock around its `modifyGet`, through `ctx.storeReservations.locked`. The `hit` hook already gets the build's `BuildContext`; the timer's `Reuse.drain` would need it on `Build`.
  - The lock order would be `walkLock` → table lock. No table-locked section calls a store hook [inference: no hook call in R or F at `2d381de6`].
  - This is a change in LINUX-2856's member (`Keep.lean`), or in the hook branch.
- (b) publish keeps its atomic `store.modify`, and 3a goes in without 3a.1.
- (c) 3a.1 waits.

Under (a), the mutation row for 3a.1 is a store write moved out of the table lock: publish's, or `dropKeys`'. It needs a store case where a drain's drop and a publish interleave, so the dropped key must stay dropped. Not written.

**What 3a.1 is worth:** ≈100–140 ms of the ≈250–300 ms that 3a was estimated to save (sitecost report 3.5). Section 4 shows that it bears on the bar.

---

## 4. The estimate with site 1 as built [inference]

CPU over the base at `A'` is +2,170 ms (sitecost report 4). The bound is 0.46 s.

| Landed | Saving | CPU left | Left ÷ 2.5 | Profile's 0.79 s gap | Timed set's 0.99 s gap |
|---|---|---|---|---|---|
| 1 (PersistentMap) + 2 | ≈1,070 ms | ≈1,100 ms | ≈0.44 s | ≈0.36 s | ≈0.56 s |
| + 3a without 3a.1 | ≈1,220 ms | ≈950 ms | ≈0.38 s | ≈0.30 s | ≈0.50 s |
| + 3a with 3a.1 | ≈1,340 ms | ≈830 ms | ≈0.33 s | ≈0.25 s | ≈0.45 s |

With the persistent map, site 1 saves ≈160 ms less than the 16,384-shard estimate. So on the timed set's basis, only 1 + 2 + all of 3a comes under the bound, and only just. The timed sets decide, as the architect said.

---

## Files (`/legion/scratch/tmp/impl-3839/sites/`)

- `repo/`: clone of `gate-runtime/repo`, branch `sites` = `2d381de6` + `5ebc759b0d` (local commit only);
- `sites.patch`: SHA-256 `c9f95e9f2422d397fbb2f74043bdfe0abf93968de92a07b6f6efe1932adf3e42`;
- `check-log-window.sh` and `check-log-window-tests.txt`;
- `microtest-results.txt` and `microtests/` (`RegTest3.lean`, `HoistTest.lean`, `RegistryTypeCheck.lean`);
- the binaries, RT's olean and `libhoist2.so` are in `/legion/scratch/tmp/sitecost-regtest.W7l5v4/`.

## Not done, and not sure

- **No Lake built** (pod rule). The patch is checked only by `git apply --check`, the elaboration check of the registry's operations against RT, and the hoisting pre-check, all with the upstream `507b0038` toolchain, not the fork's.
- **The objdump check on the real arm** waits for the compile Job.
- **Mutation rows** whose context holds R 66-70 or 719-725 must pass `git apply --check` at the new head. I did not read the current matrix.
- **3a is not implemented.** The writer list stops it as proposed (3.3).
- **The gate-warm N** is not yet available (1.4).

---

## State at 07:46Z (pod replacement at 08:11:56Z; work continues on the new pod)

**Done**
- `sites` branch in `sites/repo` (local commits; Main pushes):
  - `5ebc759b0d` sites 1 and 2 (`sites.patch`, SHA-256 `c9f95e9f2422d397fbb2f74043bdfe0abf93968de92a07b6f6efe1932adf3e42`). Passed run `…071003z-3eec74` (A + holds-repro + sites-12 on f71b2c7c): compiled; storeOnce, storeOnceCycle, storeOnceLatch, storeOnceConfigTrace, storeOnceHolds, storeOnceScale at N=1 with no failure (Main's report).
  - `9c7c3f0f48` 3a without 3a.1 (3a.2 one state get and set per reserve, F 164-183; 3a.3 publish reads `original` only while a join counts and `onTable` keeps an unchanged table, `sameTable`/`keepTable` R 571-594, publish R 841-866). `sites-3a.patch` (cumulative against 2d381de6), SHA-256 `b2994a181f9d3afc7def4aac92203f7b25c9d97d56be88e67af4f32b130d6e0c`; applies after f71b2c7c + gate-A-wip1 (`2a080b9b…`) + holds-repro (`c37efd1b…`), and the result equals branch `sites` in Reservations.lean, Fetch.lean and Job/Monad.lean. Elaboration and behaviour check of the reserve/publish shape against RT with the 507b0038 toolchain (`microtests/ReserveCheck.lean`): "second request: join; publish: none; after publish: stored; made 1 joined 0; works 1; reservation after publish none" and "table kept after a cell-only completeM: true; table replaced after reserving a new key: true".
  - WIP commit (this one): `tests/lake/tests/storeOnceWindow/` (case for row (i), written, never run) and `legion-sites-wip/` (patches, reports, micro-tests; remove before any merge).
- Mutation rows (files in `sites/rows/` and `legion-sites-wip/rows/`):
  - "store written outside the table lock": `store-write-outside-lock.patch`, SHA-256 `ded5a0b108f3ee356e3c0a17558ec83b286930984f45198b28288973627350c6`, base: branch `sites` (9c7c3f0f); `git apply --check` OK. The insert moves after `self.locked` returns.
  - "publishJob's write split into a get and a set": `store-write-split-get-set.patch`, SHA-256 `7d861fadac0d08fcec961cf75ce3037a9e4f632fc030a81a8041c2140fa458d0`, base: hook branch f6121bbd (`Reservations.lean` 687, 705); `git apply --check` OK on f6121bbd. The get is at the start of publish's section, so `self.liveJoins.get` (hook branch line 691) lies between the get and the set.

**Not done / next step**
1. Row (i) case `storeOnceWindow`: written, not compiled or run. Main runs it at `sites` (all 20 trials must pass) and at `sites` + row (i) (killed, about 1/2 per trial). The deciding step: when T's `dbgSleep` hold on the store's slot ends, C's `store.modify` (outside the lock, mutant) and O's F 165 `store.get` (under the lock) race for the slot; C reaches the lock before O only if the mutex wakes waiters in order (assumed). Per trial about 0.9 s of waits in `run` plus Lake's start; timeout 60 s per trial; 20 trials ≈ 20 × (0.9 s + start) [inference].
2. Row (ii) case on the hook branch: not started (no clone yet). Plan, deterministic for the row as written: store key E; creation C of K waits on a gate; a task T holds `res.liveJoins`'s slot (`modify` with `dbgSleep`, about 600 ms); C publishes and, in the mutant, has read the store before it blocks at `liveJoins.get` (hook branch line 691) inside the lock; W (as evictBeforeReturn: `store.modify (·.erase E)`) erases E while C waits; T ends; C's set puts E back. The case fails when E is in the store after C's publication. The correct code waits at `liveJoins.get` before its atomic `store.modify`, so E stays erased whatever the timing. Since the kill does not depend on a race, 1 trial suffices; an env var can repeat it. Write it as a `storeOnceHook` case in a clone of f6121bbd on branch `hook-case`.
3. Report each case's wall time and timeout once Main's Jobs have run them; the architect is told the row (i) kill is per-trial probabilistic.
