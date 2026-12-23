# The gate head's four hot sites: remedies, savings and verification cost (LINUX-3839)

For [the architect's request](dispatch://LINUX-3839/comment/b19fa256-bc0a-4d73-9978-ef1acee61498). Read-only analysis; no code was changed.

**Outcome.** Two runtime changes, each a few lines in `Reservations.lean`, take about 1.25 s of the 2.17 s of extra CPU per P1 no-change build. A third set, in `Fetch.lean` and `Reservations.lean`, takes about 0.25 to 0.3 s more. None of the three changes the model or its runs. The largest change rests on a correction: **the registry's insert does copy its shard's map in the build.** The single-threaded test of 21533475 could not show that copy, and the build's own profile does (section 1.1).

| Site | Remedy | CPU saved per build | Wall saved [inference] | Store change | Model change | Reruns | Time |
|---|---|---|---|---|---|---|---|
| 1. Token registry (1,120 ms) | `registryShards` 64 → 16,384, so that each copy is of a small map | ≈1,030 ms | ≈0.41 s | R 66-67 (one constant) | none | step 12's (2), (3), (6), (7) and the P1 loop; no default tier, family, 26306 or calibration 2 | ≈15 min of code; Jobs shared with 2 and 3 |
| 2. Log push (250 ms) | build the `.finish` entry before the log's take, not between take and put | ≈220 ms | ≈0.09 s | R 719-725 | none | as 1 | ≈40 min of code and an objdump check; Jobs shared |
| 3. Reserve, publish, `fetchOrReserve` (1,050 ms) | 3a: write the store by get and set under the table lock; one state write per reserve; read publish's restore copy only when a join counts. 3b (optional): one key find in `reserveM` and `completeM`, and `works` merged into the table's records | 3a ≈250–300 ms; 3b ≈80–100 ms more | 3a ≈0.10–0.12 s; 3b ≈0.03–0.04 s | 3a: F 164-175, R 568-573, R 814-841. 3b: RT 315-425, 535-554 | 3a none. 3b: no new step, but `ReservationTable.lean` is model code | 3a as 1. 3b also needs the default tier, family, 26306 and `storeOnceNames` | 3a ≈0.5–1 day; 3b ≈1 day more plus model Jobs |
| 4. Together | 1 + 2 | ≈1,250 ms; 920 ms left over the base | gap ≈0.37 s (CPU left ÷ 2.5) | | | one arm and one measuring loop | ≈1.5 h of Jobs |
| | 1 + 2 + 3a | ≈1,520 ms; ≈650 ms left | gap ≈0.26 s | | | | |

Against the 0.46 s noise bound: 1 + 2 leave about 0.29 to 0.49 s, depending on whether the gap starts from the profile's 0.79 s or the timed set's 0.99 s. Adding 3a leaves 0.18 to 0.38 s, under the bound on both starting points [inference]. Section 4 gives the arithmetic.

## Sources and conventions

- **Code** at `2d381de6` in `/legion/scratch/tmp/impl-3839/gate-runtime/repo` (branch `gate-A`, clean working copy):
  - R = `src/lake/Lake/Build/Reservations.lean`, RT = `ReservationTable.lean`, F = `Fetch.lean`, M = `Job/Monad.lean`, B = `Job/Basic.lean`;
  - the runtime: `src/include/lean/lean.h`, `src/runtime/io.cpp`, `src/runtime/object.cpp`, `src/Init/System/ST.lean`, all in the same tree.
  - The profiled arm `A'` = `b42f0aff` has the same R, RT, F and M: `git diff --stat b42f0aff 2d381de6` on those four files is empty.
- **Profile:** run `gm-20261223t060441z-prof`, with 5 sampled builds per arm and 10 ms per build per sample.
  - `split-sites.txt` rows (HotPath's split, `hotpath/gate-p1/sessions/gm-20261223t060441z-prof/split-sites.txt`) are cited as "split N".
  - My splits of the same raw samples are in `sitecost/profile-splits.txt`, sections A to F, cited as "PS" with the section and the file's line numbers (for example "PS A:5-14"). The scripts are `sitecost/fetch-split.py`, `yield-split.py` and `callsite-split.py`. The last reuses `gate-sites.py`'s `Lib` and `full_frames` against `A'`'s `libLake_shared.so` (`fe26f404`).
- **Counters:** [d705b55c](dispatch://LINUX-3839/comment/d705b55c-26dd-4ce3-9e8e-4086fc377aea).
- **Pod micro-tests** (pod timings: gVisor, 2.5 CPUs shared with other roles, toolchain Lean 4.36.0 `507b0038`):
  - the sources are in `sitecost/microtests/`, and the outputs are in `sitecost/microtests/results.txt`;
  - the binaries are in `/legion/scratch/tmp/sitecost-regtest.W7l5v4/`.
  - `507b0038`'s `lean_is_exclusive` is the same as the fork's (`lean.h` 776-782 in both trees).
- **Wall** = CPU ÷ 2.5, as the brief asks; every wall figure is [inference]. As a check, the profile's own ratio is 0.79 s of wall for 2.17 s of CPU (0.36 s per CPU-second, 3c53d958), close to 1 ÷ 2.5.
- **Lookups:** the request's "about 20 lookups" does not match the counters. They give 364,396 lookups per no-change build at `A'` (d705b55c), and the profile puts about 50 ms of CPU on them (split 70-72).

---

## 1. Token registry: 1,120 ms

### 1.1 The insert copies the shard's bucket array in the build

[39a1682b](dispatch://LINUX-3839/comment/39a1682b-4238-4293-bcdb-4183bfd7b70f) confirmed "no copy" from 21533475's test. That test cannot see the copy, and the build's profile shows it.

- **The runtime never updates a thread-shared object in place.**
  - `lean_is_exclusive` is true only for a single-threaded object with count 1 (`lean.h` 776-782). An object marked multi-threaded has a negative count (631-633).
  - `lean_ensure_exclusive_array` copies any array that is not exclusive (1142-1145). Each element is incremented and the old array decremented (`object.cpp` 2964-2987).
  - `DPHashMap.lean` 27 and RT 340-342 already design around this rule: "A map shared between threads is never updated in place".
- **The registry's shards are thread-shared in a build.**
  - Each build makes its registry in `StoreReservations.new` (R 409-412), and the build context holds it (`Run.lean` 516, `Context.lean` 372).
  - `Job.async` captures that context in its task's closure (M 213-221). `alloc_task` marks the closure multi-threaded (`object.cpp` 1345-1346), and the marking follows refs to their values (`object.cpp` 795-797).
  - Every later `put` into a multi-threaded ref marks the new value (`io.cpp` 1594-1601).
  - So `register`'s `modify (·.insert id cell)` (R 414-416) gets a shared map. The insert copies the shard's whole bucket array, and the `put` then walks the copy to mark it.
- **The build's profile shows both steps** (PS A:5-14):
  - of `Raw₀.insert`'s 610 ms, 200 ms are in `lean_copy_expand_array_nonlinear` and 220 ms in `lean_dec_ref_cold` under it, freeing the old array;
  - of `register`'s own 410 ms, 210 ms are in `lean_st_ref_put`, plus memcpy and allocation under it (the mark's work list).
  - A lookup costs ≈0.14 µs in the build (≈50 ms for 364,396). A register costs ≈7.2 µs (1,060 ms for 147,881), 50 times as much, because each register copies the array.
- **The pod micro-test reproduces it** (`microtests/RegTest.lean`; results.txt):

  | Shards, state | µs per register (147,881) | Total |
  |---|---|---|
  | 64, single-threaded (as 21533475's test) | 0.18–0.19 | 26–27 ms |
  | 64, marked by a task, as in a build | 9.1–11.5 (earlier runs 8.6–8.9) | 1,264–1,698 ms |
  | 1 shard, marked, 5,000 / 10,000 / 20,000 registers | 35.6 / 64.2 / 131.3 | doubles with the shard's size |

  With the shards marked, 200 of 200 traced inserts saw a shared map. Single-threaded, only the first insert into each shard did (64 of them, into the shared constant `{}`).
- **Why 21533475's test missed it:** `regtest/RegTest.lean` 26-46 makes its shards and inserts on the main thread, and no task ever captures them. Its maps stayed single-threaded and were updated in place.

### 1.2 Remedy: 16,384 shards

Change `registryShards` (R 67) from 64 to 16,384, and its docstring (R 66) to give the reason: each insert copies its shard's map.

- **Pod timings with the shards marked** (results.txt):

  | Option | µs per register | Lookup µs |
  |---|---|---|
  | 1,024 shards | 2.26 (earlier 0.98) | 0.48 |
  | 4,096 shards | 0.55–0.65 | 0.33–0.44 |
  | 16,384 shards | 0.22–0.28, total 33–41 ms | 0.25–0.37 |
  | `Lean.PersistentHashMap`, 64 shards | 1.40–1.53 | 0.61–0.70 |
  | `Lean.PersistentHashMap`, 16,384 shards | 1.06–1.12 | 0.79–0.87 |

- **Making 16,384 shards** takes 0.8–1.1 ms per build (pod) and about 2 MB [inference].
- **Saving.** The registers' 1,060 ms (610 + 410 + 40, split 67-69) falls to about 30–40 ms. The lookups' ≈50 ms stays. That is **≈1,030 ms CPU, ≈0.41 s wall** [inference].
- **Scaling.** The copy grows with registers per shard. With N registers over S shards, the total copy work grows like N²/S [inference from the one-shard rows]. So the old and gate heads' registry cost grows with the square of a build's task count. That bears on the gate-warm cell's 4× time (0249088c) [inference]; the gate-warm counters give N.

### 1.3 The architect's question: can the token carry its cell?

**Not "not at all", and it would not remove the registers.** Three paths look a cell up by id:

- the hold walk up through `holders`: `countsLoop` (R 91-101, lookup at R 96) and `markLoop` (R 446-451);
- the table's token reader `token` (R 468-472), which every check gets (R 589, R 968, F 193);
- `innerIds` → `ownCells` (R 442, R 459).

Holders are ids by design, "so that cells form no reference cycle, which reference counting would never free" (R 48-51). The table keys tokens by id (RT 330-334, 348). Every cell that holds or is held must be findable by id when a join comes. In a no-change build that is at least the cells behind the 101,752 holds through `withToken` (d705b55c) and every cell they hold. A direct cell would remove lookups, ≈50 ms, but not the ≈1,060 ms of registers.

To keep R 42-43 and B 177-181 ("a job kept past its build keeps none of them, and a later build, whose registry lacks the id, takes no tracking from it"), a direct cell reference would need all four of these:

1. **A build identity in each cell,** compared by pointer at each place where a registry miss filters today: `ownCells`/`ownIds` (R 421-426), `token` (R 469), `release` (R 890-892). Without it, an earlier build's cell in a kept job would be held, walked and marked by this build.
2. **An indirection that the build clears at its end.** A token holding the cell keeps the cell alive after the build, and through `inputs` (R 52) and `inner` (R 53) the cells below it. To keep "keeps none of them", the token would point to a slot that the build empties at its end. Emptying every slot needs a list of the slots, which is a registry again.
3. **An opaque one-word field.** `WorkToken` (B 176-185) is declared before `TaskCell`, and R imports `Job.Basic` (R 10). So `.task` would hold an opaque pointer cast back in R, as `OpaqueJobTask` does (B 286-290), or `TaskCell` would move into B as a mutual type with `WorkToken`.
4. **The id for the table.** B 178-179 rules out pointer identity because "a closed token term could be shared". A cell made at run time (R 854) is never a closed term, so the pointer is safe for the cell. The table still keys tokens by id.

**I do not recommend it:** it saves about 50 ms for a type and lifetime change. The copy is the cost, and 1.2 removes it.

### 1.4 What it changes, risk and time

- **Store:** R 66-67 only. What the registry holds, who registers and who can find a cell are unchanged. So are the process-unique ids (R 354-358) and the per-build registry (R 409-412) that carry the ownership rule.
- **Model:** none. The model imports only `Lake.Build.ReservationTable` (Test.lean 5; plan line 249: "it imports only `Init`, `Std` and `Lean.Data.PersistentHashMap`"). There are no c-model steps, controls or new mutation rows, since behaviour does not change.
- **Reruns.** By the plan's rule, "rerun only the items whose input files' Git blob ids changed" (plan line 363). R changes, so these run again:
  - step 12's (2), the four store directories at `L22_N=10`;
  - (3), the mutation matrix: `git apply --check` of every row, and a port of any row whose context holds R 66-67 (none known [inference]);
  - (6), the counted P1 reading (3e22be50);
  - (7), the CI read;
  - the measuring loop: counters, `pod-nochange` ×10, profile, and `pod-edit` and gate-warm as ruled.

  The model test's inputs (Test.lean, RT) do not change, so the default tier, the family, 26306 and calibration 2 do not run again for this. Calibration 2 has not run yet (ruling 9 of c76b3a04).
- **Risk to properties 0–6:** none [inference]. The registry is runtime-only bookkeeping that no property reads directly, and its contents are unchanged.
- **Time:**
  - about 15 minutes of code;
  - Jobs, from today's runs at the gate head: arm build ≈7 min (`probe-r23.4`, 04:05:37 → 04:12:08), counters session ≈17 min (04:13:23 → 04:30:40), `pod-nochange` ×10 ≈50 min (04:30:43 → posted 05:21), profile ≈14 min (06:04:41 → 06:18:26), which comes to ≈1.5 h;
  - step 12's small case is a 7–10 min Job (plan line 363). The full check's (2), (3) and (7) take their usual time, which I did not measure.
  - All of this is shared with sites 2 and 3.

---

## 2. Log push: 250 ms, 230 of it `sched_yield`

### 2.1 What the window holds

The settle builds its queued entry **inside** the log's take/put. R 724 writes `self.log.modify (.finish work.id (keptEdges edges) :: ·)`, so the entry is part of the function that `modify` applies between `lean_st_ref_take` and `lean_st_ref_put` (ST.lean 202-204).

- **`A'`'s compiled act** (PS F:109-117) runs, in order:
  - the log's take at `0x93624a`;
  - `keptEdges`' filter over the record's whole edge list (`List.filterMapTR.go`) at `0x93625c`;
  - two allocations at `0x936281` and `0x9362a3`;
  - the put at `0x9362cc`, which also marks the new entry for sharing (`io.cpp` 1594-1601).

  Every other thread that pushes to the log meanwhile spins and, after 32 tries, yields (`io.cpp` 1541-1545, 1574-1583).
- **Holds build their links before the take** (R 856, R 928 → R 800). Their window holds only the entry's allocation:

  | Push | Pushes per build | `sched_yield` |
  |---|---|---|
  | holds (`withToken` 101,752 + `resolveInner` 67,782, d705b55c) | 169,534 | 10 ms (PS B:35) |
  | settles | 48,386 | 230 ms (PS B:33) |

- **A descheduled holder:** the edit build's longest single log-ref hold was 22.7 ms (d705b55c). That length fits a pusher descheduled inside the window [inference].

### 2.2 Remedy (2a): build the entry before the take

At R 722-724, bind `let entry := StorePending.finish work.id (keptEdges edges)` first, then `self.log.modify (entry :: ·)`. Check the result with `objdump` of `settleFast`'s act: between the log's take and put there must be no call but the cons cell's allocation, as in `holdAdmitted`'s act.

- **The order of applies is unchanged.** It is still one log and one take/put per push; `applyLog` reverses the list to push order (R 646-647).
- **Saving:** the settle's window shrinks to the hold's. Holds show 10 ms of yield for 3.5 times as many pushes, so the log-ref row should fall from 250 ms to about 10–30 ms: **≈220 ms CPU, ≈0.09 s wall** [inference]. The entry's own work, `keptEdges` 60 + allocation 30 (split 64-65), stays but leaves the window.
- **Verification:** the counters' log-ref time (100 ms per no-change build, d705b55c) and the profile's `sched_yield` row (PS B) show the effect.

### 2.3 The other candidates, and what each costs

What the runtime offers (`ST.lean` 186-222, `io.cpp` 1547-1636):

- `get`: exchange out, increment, exchange back;
- `take` and `put`: the slot is empty between them;
- `swap`: load plus a compare-exchange loop on the value it loaded;
- `modify` and `modifyGet`: `take` then `put`;
- `ptrEq`;
- `Std.Mutex`: a `BaseMutex` around a ref (`Mutex.lean` 119-142).

There is no compare-and-set with an expected value and no fetch-and-add. So no push can cons onto one ref without a window.

- **(2b) A swap-linked log, with no window.**
  - The push swaps the log's head to a new node, then sets that node's own `older` ref to the previous head. One total order is kept, the order of the swaps.
  - `swap` marks the node before its compare-exchange (`io.cpp` 1614-1616) and never empties the slot, so no thread waits while a node is built or marked.
  - `applyLog` walks `older` from the head after the drain. Every admitted push sets its `older` before it leaves (R 630-631), so the chain is complete then.
  - **Cost:** an `IO.Ref` cannot hold the structure that contains it (the kernel rejects `structure Node where older : IO.Ref (Option Node)`; my compile of `LogTest.lean`'s first form). So the node needs an opaque pointer and `unsafeCast` behind `implemented_by`, as B 286-290 does.
  - **Pod test** (`LogTest.lean`, results.txt): no gain in a tight loop. At 4 tasks, `modify` is 278–302 ns per push and swap is 313–558 ns. At 16 tasks, `modify` is 390–449 ns and swap 421–494 ns. Both keep each task's order.
  - So its only gain is that a descheduled pusher stalls nobody [inference]. Take it only if 2a's counters still show long log-ref holds. It would add store rows: `older` set after the leave, and an apply in reverse order.
- **Batching a task's entries into one push:** not possible.
  - Each admitted operation pushes at most one entry: the settle at R 724, the hold at R 800.
  - An entry kept back past its operation's leave would escape the closer's drain and apply (R 662-665; design contracts (a) and (c)).
  - Batches would need a second place that every closer reads, in push order. That needs a sequence number from a ref as contended as the log [inference].
- **A `Std.Mutex` in place of the ref:** a lock and unlock per push (0.7–1.0 µs in 21533475's table; 0.35 µs in its binary rerun today, pod timings), plus futex calls when contended. No gain over 2a [inference].

### 2.4 What it changes, risk and time (2a)

- **Store:** R 719-725 (`settleFast`).
- **Model:** none. The push is part of one model step: "a record end's claim with its queued finish and its leave" ([6e5d2710](dispatch://LINUX-3839/comment/6e5d2710-d3a0-43f2-9cdd-55243dfa13c1) item 1). Where the entry is built inside that step does not change it.
- **Mutation rows:** port the rows whose context holds R 719-725. The design names the settle rows `g09`, `g07`, `work-25` and `g20` (design item 8, step 4(3)), plus the gate's rows on `settleFast`. 2a needs no new row: the log's contents and order are unchanged.
- **Reruns:** as site 1.
- **Risk to properties 0–6:** none [inference]. The act still takes no lock and waits on nothing (contract (a)). The entry and the push order are the same.
- **Time:** about 30 minutes of code and 10 minutes for the objdump check. Jobs are shared.

---

## 3. Reserve and publish (680 ms held) and `fetchOrReserve` outside the lock (370 ms)

### 3.1 The base's work in a new place

The base (`route-lake-r23.2`; its fetch path read at `59ca9d0c`, `Util/Store.lean` `fetchOrCreateSequential`) did, per key, one store find before `create` and one store insert after it. Both are inlined into `recFetch` in the base's profile (PS E:95-101). At the head:

- the find is F 158: 60 ms of `DPHashMap` get (split 51);
- the insert is R 838, under the lock: 90 ms of `DPHashMap` insert (split 85) and 40 ms of the put that marks it (PS D:77).

`recFetch` fell by 140 ms (split 27; base recFetch = 80 ms own code, 40 ms yield, 40 ms put, PS E:98-101). So about 190 ms of site 3's rows (60 + 90 + 40) is the base's work moved, not new work.

### 3.2 Map operations per reserve (F 164-175, a `.reserved` key), under the table lock

| # | Line | Operation | Needed? |
|---|---|---|---|
| 1 | F 165 | `store.get`, `get? key`: a second store find, under the lock | yes: "The store is read under the same lock, so a stale snapshot cannot cause a second creation" (RT 534) |
| 2 | F 166 → R 570 | `onTable`: state `get` | one per section |
| 3 | RT 537 → 383-385 | `reservation? key`: key find 1 | yes |
| 4 | RT 538-539 → 375-376 | `setNextRecord`: new `CellTable` 1 | could merge |
| 5 | RT 540 → 417-419 | `addRecord`: `RecordCells.new` (3 refs), `records.insert` (TreeMap): new `CellTable` 2 | the insert is needed |
| 6 | RT 541 → 390-392 | `live? key`: key find 2 | no (same key) |
| 7 | RT 541 → 393-395 → 357-361 | `setLive`: `keyCells`, key find 3; for a new key, `KeyCells.new` (4 refs), `keys.insert` (PersistentHashMap), new `CellTable` 3 | the insert is needed |
| 8 | RT 542 → 386-388 → 357-358 | `setReservation`: key find 4 | no |
| 9 | R 572 | `onTable`'s `set {s with table}`: new state 1, swap and mark, old one freed | one per section |
| 10 | F 171 | `{fresh with id}`: `StoreWork` copied | small |
| 11 | F 172 | `modify fun s => {s with works := s.works.insert id work}`: TreeMap insert, new state 2 (take, put and mark) | the insert duplicates 5 (see 3b) |
| 12 | F 173 → R 568-573 → RT 357-358 | `onTable (keyCells key)`: state get, key find 5, new state 3 | no |
| 13 | F 173-174 | `counts.modify`: ref take and put; only `reservationCounts` reads it (F 253-262), and only tests call that (`storeOnceLatch/*/lakefile.lean`) | could fold into 9 |
| 14 | R 677 | `locked`'s end: state get for `reopenDue` | yes |

So each reserve makes 5 finds of one key, 2 TreeMap inserts keyed by one record id (`works` and `records`), 3 new states and 3 new `CellTable`s. One find, one TreeMap insert, one new state and one new `CellTable` would do. 3a removes two of the new states, one find and the `counts` round trip; 3b removes the rest.

- `onTable`'s 180 ms (170 of it in reserve, split 93) are 80 ms in `lean_dec_ref_cold`, freeing replaced states and tables, and 70 ms in marking under `lean_st_ref_swap` (PS D:70, 74, 76, 83).
- The reserve row's other items are TreeMap insert 110, `PersistentHashMap` insert 50, find 30 and the locked lambda 30 (split 93-97).

### 3.3 Map operations per publish (R 814-841, no join counting)

| Line | Operation | Needed? |
|---|---|---|
| R 817 | `ownIds`: registry lookups, outside the lock | yes |
| R 820-822 | `onTable (record? work.id)`: records find 1, `RecordCells.read` (3 ref gets, a new record), new state and swap | **only with a join.** `original` is used only to restore after a cycle (R 827-835), and a search runs only when `liveJoins ≠ 0` (R 824-826) |
| R 823 → RT 552-554 | `onTable (completeM …)`: records finds 2 and 3 (`key?`, `setJob`); `releaseM` key finds 1 and 2 (RT 545-546, 383-389); new state and swap | the writes, yes. The new state is not: for a reserved key `completeM` sets only cells (RT 386-389, 422-423), so the table object comes back unchanged |
| R 836-839 | `job?.set`, `state.modify`, `store.modify (·.insert key job)`, `creating.set` | the store insert is the base's work (3.1) |
| R 677 | `locked`'s end: state get | yes |

### 3.4 `fetchOrReserve` outside the lock: 370 ms

- 300 ms in its own frame (split 50): 150 ms at the return address after its `lean_st_ref_get` at `0x9b8b81` (PS C:39, 54).
  - The argument passed there is the function's sixth parameter, `store : IO.Ref BuildStore`, saved at `0x48(%rsp)` in the prologue (PS C:61-65). This is F 158's `store.get`.
  - 140 ms of it is `sched_yield` (PS B:34, D:73). The base spent 40 ms the same way in `recFetch` (PS B:31).
  - The slot is empty while publish inserts into the store with `modify`: take, insert and mark, then put (R 838; PS D:77).
- The promise's resolve: 30 ms, part of it waiting on a mutex inside `lean_io_promise_resolve` (PS C:40, 55; D:84, 86, 90). `leavePublished` and its `chainTask`: 10 + 10 ms (PS C:41, 56; D:80).
- The store find: 60 ms (split 51), the base's work. The rest is own code and freeing (PS D:75, 79).

I could not establish why the head waits 140 ms at F 158 where the base waited 40 ms [inference: the head's extra CPU load deschedules the inserting thread inside its window more often].

### 3.5 Remedies

**3a, in `Fetch.lean` and `Reservations.lean` only (recommended):**

1. **Write the store by `get` and `set` under the table lock** (R 838): `store.set ((← store.get).insert key job)`.
   - R 838 is the only writer of the build store (grep of `src/lake/Lake`: the other `store` instances in `Util/StoreInsts.lean` 29-32 serve `fetchOrCreateSequential`, which `FetchM`'s own instance (F 247-250) replaces). It already runs under the table lock (R 819), so two writers cannot race.
   - `set` is a swap: it marks the new map, then does a load and compare-exchange (`io.cpp` 1613-1621). The slot is never empty, so F 158's readers stop waiting on the insert.
   - **Saving:** ≈100–140 ms of F 158's 150 [inference].
2. **One state write per reserve.** Give rows 2–13 of 3.2 one state get and one `set`: run `reserveM`, put the `works` entry and update `counts` on the key's cells inside one state update (F 166-174).
   - This saves two new states with their marks and frees, one key find (row 12) and one ref take and put (row 13) [inference].
3. **Publish:** read `original` (R 821) only in the branch where `liveJoins ≠ 0` (R 824). Let `onTable` skip its `set` when the table object it gets back is the one it passed, by a pointer test behind `implemented_by`, as `UsageCutoff.lean` 1348-1352 does.
   - This saves one records find, `RecordCells.read` (20 ms, split 88) and two new states per publish in a no-join build [inference].
4. (Optional) **Make the promise only when a request joins.** The first `.mustJoin` makes it under the lock (F 176-183), and publish or failure takes it under the lock (R 819-841, F 240-242).
   - Requests join only while the reservation exists, and both of those sections end it (RT 552-554, 561-562), so no joiner can come after. A no-join build then makes no promise.
   - **Saving:** ≈30–40 ms (resolve 30, PS C:40) [inference].
   - It touches the join and failure paths, properties 2 and 4, so it needs its own store rows. I would leave it out of the first round.

**Saving of 3a (1 to 3):** ≈250–300 ms CPU, ≈0.10–0.12 s wall [inference].

**3b, in `ReservationTable.lean` (optional):**

- `reserveM`'s four key finds become one, through a `TableStore` method that returns the key's cells once (RT 535-543 with 357-361, 383-395).
- `completeM`'s two records finds and two key finds become one each (RT 552-554, 545-546, 410-425).
- `works` (R 317) merges into the table's record cells (RT 315-324, 347), so each reserve makes one TreeMap insert, not two. `works` gets one insert per reserve, about 114,517 per no-change build [inference: half of the 229,034 reserve-and-publish lock acquisitions, d705b55c]. It is read only by checks, joins and `install` (R 328-331, 506-507, 608).
- **Saving:** ≈80–100 ms CPU, ≈0.03–0.04 s wall [inference].

**Not avoidable without changing the design:**

- the second store find under the lock (row 1);
- the record's cells and `StoreWork` refs (RT 322-324; R 200-205);
- the owner's edge (F 222 → R 980-988);
- the creation's context copy (F 225);
- the `records` and `keys` inserts;
- the store's find and insert themselves (3.1).

### 3.6 What it changes, risk and time

- **Store:**
  - 3a: F 164-175 (reserve), R 568-573 (`onTable`), R 814-841 (`publishJob`); optionally R 161-165, R 207-211 and F 160-245 for the promise.
  - 3b: RT 315-425 and 535-554, plus R 317 and the readers of `works`.
- **Model:**
  - 3a: none. The model does not import R or F.
  - 3b: no new step, state or control, since the transitions' results are unchanged [inference]. But RT is model code, and property 5 compares the `Table` and `CellTable` instances.
- **Mutation rows:**
  - Port the rows on reserve and publish found by `git apply --check`.
  - Add one new row for 3a.1: a store write moved outside the table lock. A store case where two creations race must kill it as a property 1 failure [inference].
  - With 3a.4, add rows for a joiner whose promise is missing or never resolved.
- **Reruns:**
  - 3a: as site 1.
  - 3b also needs step 12's (1): the small case, a 7–10 min Job (plan line 363), the default tier, the hold family, the 26306 both-ways comparison, `storeOnceNames` and the model's API and differential checks. Calibration 2 has not run (ruling 9), so it runs once at the final code either way.
- **Risk to properties 0–6:**
  - 3a.1 and 3a.2 bear on property 1, one creation per key. The store's writers stay serialized by the table lock, and reserve stays one locked check-and-insert, so property 1 keeps its argument (RT 534, 548-549) [inference].
  - 3a.3 bears on property 3: the restore path is unchanged wherever a search can run.
  - 3a.4 bears on properties 2 and 4.
  - 3b bears on property 5, which its differential check covers.
- **Time** [inference]:
  - 3a.1–3a.3: half a day to a day, with the store row and cases.
  - 3b: about a day more, plus the model Jobs.

---

## 4. Together

CPU per build from the profile (split 2-18), in ms. "After" is [inference].

| Row | Base | Head | After 1 + 2 | After 1 + 2 + 3a |
|---|---|---|---|---|
| token registry | 0 | 1,120 | ≈90 | ≈90 |
| log ref | 0 | 250 | ≈30 | ≈30 |
| reserve, held | 0 | 470 | 470 | ≈370 |
| publish, held | 0 | 210 | 210 | ≈160 |
| `fetchOrReserve` outside the lock | 0 | 370 | 370 | ≈250 |
| queued entries, fast paths, gate, lock (split 4-5, 8, 10-11, 15-16) | 0 | 340 | 340 | 340 |
| bindM/mapM, syscall leaf, lock wait, else (split 2, 6, 12, 17) | 16,510 | 15,920 | 15,920 | 15,920 |
| **all samples** | **16,510** | **18,680 (+2,170)** | **≈17,430 (+920)** | **≈17,160 (+650)** |

**Expected wall gap against the 0.46 s noise bound** [inference]:

| | CPU left over base | Left ÷ 2.5 | Profile's 0.79 s gap − saving ÷ 2.5 | Timed set's 0.99 s gap (7169d33a) − saving ÷ 2.5 |
|---|---|---|---|---|
| 1 + 2 | ≈920 ms | ≈0.37 s | ≈0.29 s | ≈0.49 s: about at the bound |
| 1 + 2 + 3a | ≈650 ms | ≈0.26 s | ≈0.18 s | ≈0.38 s |
| 1 + 2 + 3a + 3b | ≈560 ms | ≈0.22 s | ≈0.15 s | ≈0.35 s |

So 1 + 2 pass on the profile's figures but sit at the bound on the timed set's. With 3a, the estimate is under the bound on every basis, by about 0.08 s at the least.

**One arm for all three:**

- one arm build and one measuring loop: counters, `pod-nochange` ×10 and profile, ≈1.5 h of Jobs;
- then `pod-edit` (≈45 min, 05:19:23 → 06:04:38 today) and the gate-warm pair as ruled;
- step 12's (2), (3), (6) and (7) at the final head.

None of 1, 2 or 3a runs the model again.

---

## What I could not do, and what is uncertain

- **Not compiled:** no Lake change was built, since this is read-only and the pod runs no lake build. Every saving is an inference from the profile's rows and the pod tests.
- **Pod timings:** the micro-tests ran on upstream `507b0038`'s runtime, not the fork's. Its `lean_is_exclusive` is the same (`lean.h` 776-782 in both trees). Upstream's `io.cpp` is not in the toolchain's tree, so I could not check whether the fork's spin backoff (`io.cpp` 1534-1545) was in the test.
- **2a's effect on the yields is inferred** from the holds' rows. The pod test does not reproduce the build's descheduling, and the counters will confirm or refute it.
- **The cause of F 158's extra wait over the base is not established.** 3a.1 removes the window either way.
- **3a's split between items** is an estimate: the profile does not separate the three new states per reserve from the map work they carry.
- **The gate-warm link** is inferred from the cost's growth with the square of the task count.
- **Files written here:**
  - `report.md`, `profile-splits.txt`, the three split scripts and `microtests/`;
  - `plan-current.md` and `spec-current.md` are the plan and spec as read today with `dispatch doc-read`. The plan line numbers above refer to `plan-current.md`.
