import pathlib
import re
import sys


name, status, log_path, *seed = sys.argv[1:]
status = int(status)
text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", pathlib.Path(log_path).read_text())
sync_wait_message = "`Task.get` called from a `(sync := true)` task"
panic = "PANIC" in text or sync_wait_message in text
cycle = "build cycle detected:" in text
cycle_keys = set()
cycle_lists = set()
for block in text.split("build cycle detected:")[1:]:
    named = []
    for line in block.splitlines():
        if not line.strip():
            continue
        if not line.startswith("  "):
            break
        cycle_keys.add(line.strip())
        named.append(line.strip())
    cycle_lists.add(tuple(named))
keys = sorted(cycle_keys)
errors = []


def require(condition, message):
    if not condition:
        errors.append(message)


def occurrences(pattern):
    return re.findall(pattern, text)


def counts(expected):
    got = [(key, int(made), int(joined)) for key, made, joined in
           occurrences(r"counts (\S+) reservations=(\d+) joins=(\d+)")]
    require(sorted(got) == sorted(expected), f"counts: expected {expected}, got {got}")


base = name.split("-", 1)[0]
held = "storeOnceLatch/heldTarget" if name.endswith("-target") else "@storeOnceLatch:held"
other = "storeOnceLatch/otherTarget" if name.endswith("-target") else "@storeOnceLatch:other"
creations = occurrences(r"\bcreation ([01]) token=(creator-\d+)")
if name in {"rawTaskJoin-byHand", "handedOffJoin", "rawEscapedWait", "awaitedInBody"}:
    outcome = "timeout" if status == 124 else "panic" if panic else "cycle" if cycle else "success" if status == 0 else "error"
    print(f"case {name}: pending keys={','.join(keys) or '-'} outcome={outcome} status={status}")
    sys.exit(0)

started_cycles = {
    "snapshotThroughMap": ["@storeOnceStarted:k", "@storeOnceStarted:y"],
    "snapshotThroughPureMap": ["@storeOnceStarted:k", "@storeOnceStarted:y"],
    "snapshotThroughZip": ["@storeOnceStarted:k", "@storeOnceStarted:y"],
    "snapshotThroughCollection": ["@storeOnceStarted:a", "@storeOnceStarted:k"],
    "snapshotForwarded": ["@storeOnceStarted:a", "@storeOnceStarted:l"],
    "snapshotRegistered": ["@storeOnceStarted:a", "storeOnceStarted/k"],
    "siblingAwaitingJoin": ["@storeOnceStarted:a", "@storeOnceStarted:k"],
    "rawTaskJoin-inside": ["@storeOnceStarted:a", "@storeOnceStarted:k"],
    "rawTaskJoin-after": ["@storeOnceStarted:a", "@storeOnceStarted:k"],
    "rawTaskJoin-afterJobM": ["@storeOnceStarted:a", "@storeOnceStarted:k"],
    "boundWorkJoin": ["@storeOnceStarted:a", "@storeOnceStarted:k"],
}
started_made = {
    "snapshotThroughMap": ["y"],
    "snapshotThroughPureMap": ["y"],
    "snapshotThroughZip": ["y"],
    "snapshotThroughCollection": ["a"],
    "snapshotForwarded": ["a", "l"],
    "snapshotRegistered": ["a"],
    "siblingAwaitingJoin": ["a"],
    "siblingEndedJoin": ["a"],
}
made = re.findall(r"^creation ([a-z][a-z0-9]*)$", text, re.MULTILINE)
attempts = re.findall(r"^creation k attempt=(\d+)$", text, re.MULTILINE)

edge_cycles = {
    "publicationCycle": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "sameRecordEdgeRevival": ["@storeOnceEdges:a", "@storeOnceEdges:k", "@storeOnceEdges:x"],
    "snapshotThroughBind": ["@storeOnceEdges:k", "@storeOnceEdges:y"],
    "handedOnByBind": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "handedOnByZip": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "handedOnByCollection": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "handedOnTwice": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "laterHold": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "laterHoldChain": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "laterHoldChain-three": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "innerCombineHold": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "handedOnAcrossKeys-storedFirst": ["@storeOnceEdges:a", "@storeOnceEdges:l"],
    "handedOnAcrossKeys-joinFirst": ["@storeOnceEdges:a", "@storeOnceEdges:l"],
    "handedOnAcrossKeys-joinDuringCreation": ["@storeOnceEdges:a", "@storeOnceEdges:l"],
    "handedOnAcrossKeys-joinDuringCreation-chain": ["@storeOnceEdges:a", "@storeOnceEdges:l"],
    "handedOnAcrossKeys-joinDuringCreation-chainRevived": ["@storeOnceEdges:a", "@storeOnceEdges:l"],
    "handedOnAcrossKeys-holdWhileRunning": ["@storeOnceEdges:a", "@storeOnceEdges:k", "@storeOnceEdges:l"],
    "handedOnAcrossKeys-holdWhileRunning-joiningKey": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "handedOnAcrossKeys-outerKey": ["@storeOnceEdges:a", "@storeOnceEdges:o"],
    "handedOnAcrossKeys-holderChain": ["@storeOnceEdges:a", "@storeOnceEdges:l", "@storeOnceEdges:p"],
    "handedOnAcrossKeys-zipHolder": ["@storeOnceEdges:a", "@storeOnceEdges:l"],
    "handedOnAcrossKeys-chainCycle": ["@storeOnceEdges:a", "@storeOnceEdges:l"],
    "handedOnAcrossKeys-secondHolder": ["@storeOnceEdges:a", "@storeOnceEdges:l2"],
    "handedOnAcrossKeys-storeHitHolder": ["@storeOnceEdges:b", "@storeOnceEdges:l"],
    "holderFailurePrecedence": ["@storeOnceEdges:b", "@storeOnceEdges:l"],
    "tokenlessJob": ["@storeOnceEdges:k", "@storeOnceEdges:x", "@storeOnceEdges:z"],
    "forwardedJoinedJob": ["@storeOnceEdges:a", "@storeOnceEdges:x"],
    "leaseOwnerCreationEdge": ["@storeOnceEdges:a", "@storeOnceEdges:k"],
    "rawWorkEdge": ["@storeOnceEdges:k", "@storeOnceEdges:w", "@storeOnceEdges:z"],
}
# A set of keys cannot tell a hold chain from the stack order, so these cases also fix each error's list.
edge_named = {
    "handedOnAcrossKeys-holdWhileRunning-joiningKey":
        ["@storeOnceEdges:a", "@storeOnceEdges:k", "@storeOnceEdges:a"],
    "handedOnAcrossKeys-outerKey": ["@storeOnceEdges:a", "@storeOnceEdges:o", "@storeOnceEdges:a"],
    "handedOnAcrossKeys-holderChain":
        ["@storeOnceEdges:a", "@storeOnceEdges:l", "@storeOnceEdges:p", "@storeOnceEdges:a"],
}
edge_made = {
    "publicationCycle": ["a", "k"],
    "sameRecordEdgeRevival": ["a", "k", "x"],
    "concurrentPublicRevival": ["k"],
    "snapshotThroughBind": ["k", "x", "y"],
    "handedOnByBind": ["a", "k"],
    "handedOnByZip": ["a", "k"],
    "handedOnByCollection": ["a", "k"],
    "handedOnTwice": ["a", "k"],
    "laterHold": ["a", "k"],
    "laterHoldChain": ["a", "k"],
    "laterHoldChain-three": ["a", "k"],
    "innerCombineHold": ["a", "k"],
    "handedOnAcrossKeys-storedFirst": ["a", "k", "l"],
    "handedOnAcrossKeys-joinFirst": ["a", "k", "l"],
    "handedOnAcrossKeys-joinDuringCreation": ["a", "k", "l"],
    "handedOnAcrossKeys-joinDuringCreation-chain": ["a", "k", "l"],
    "handedOnAcrossKeys-joinDuringCreation-chainRevived": ["a", "k", "l"],
    "handedOnAcrossKeys-holdWhileRunning": ["a", "k", "l"],
    "handedOnAcrossKeys-holdWhileRunning-joiningKey": ["a", "k", "l"],
    "handedOnAcrossKeys-outerKey": ["a", "k", "l", "o"],
    "handedOnAcrossKeys-holderChain": ["a", "k", "l", "p", "q"],
    "handedOnAcrossKeys-zipHolder": ["a", "k", "l"],
    "handedOnAcrossKeys-chainCycle": ["a", "k", "l"],
    "handedOnAcrossKeys-secondHolder": ["a", "k", "l", "l2"],
    "handedOnAcrossKeys-fetchesEndedKey": ["a", "k", "l"],
    "handedOnAcrossKeys-fetchesEndedChain": ["a", "k", "l"],
    "handedOnAcrossKeys-storeHitHolder": ["b", "k", "l"],
    "holderFailurePrecedence": ["b", "k", "l"],
    "tokenlessJob": ["k", "x", "z"],
    "forwardedJoinedJob": ["a", "x"],
    "rawWorkEdge": ["k", "l", "w", "z"],
    "snapshotFinished": ["k", "l", "m", "w"],
    "snapshotFinishedHeld": ["k", "l", "m", "w"],
    "snapshotUnfinished": ["l", "m", "w"],
    "snapshotUnfinishedReordered": ["l", "m", "w"],
    "snapshotHeldDetached": ["l", "m", "w"],
    "detachedEdgeEnds": ["a", "k", "x"],
    "fallbackSnapshot": ["a", "k", "x"],
    "leaseOwnerCreationEdge": ["a", "k"],
    "internalRunnerEndedJoin-async": ["a", "k"],
    "internalRunnerEndedJoin-mapM": ["a", "k"],
    "internalRunnerEndedJoin-bindM": ["a", "k"],
    "internalRunnerEndedJoin-sync": ["a", "k"],
    "internalRunnerEndedJoin-ensureJob": ["a", "k"],
    "internalRunnerEndedJoin-runFetchM": ["a", "k"],
    "internalRunnerEndedJoin-runJobM": ["a", "k"],
    "internalRunnerEndedJoin-runSpawnM": ["a", "k"],
    "noJoinWaitCycle": ["a", "k"],
    "outerEndedKey": ["a", "b", "c"],
}

if name == "cycleAfterCreation":
    require(status != 0, "cycle build unexpectedly succeeded")
    require("build cycle detected:" in text, "missing cycle error")
    require(keys == ["@storeOnceLatch:k", "@storeOnceLatch:m", "@storeOnceLatch:x"],
            f"wrong cycle keys: {keys}")
    require(sorted(occurrences(r"cycle creation ([kmx])")) == ["k", "m", "x"],
            "cycle did not create each key once")
elif name == "forwardedHit":
    require(status != 0, "forwarded-hit cycle build unexpectedly succeeded")
    require("build cycle detected:" in text, "missing forwarded-hit cycle error")
    require(keys == ["storeOnceAlias/k", "storeOnceAlias/m", "storeOnceAlias/w"],
            f"wrong forwarded-hit cycle keys: {keys}")
    require(sorted(occurrences(r"\balias creation ([klmw])\b")) == ["k", "l", "m", "w"],
            "forwarded-hit keys did not each create once")
    require(occurrences(r"alias K returns L unchanged") == ["alias K returns L unchanged"],
            "K did not return L's unchanged job")
    require(occurrences(r"alias W hits K") == ["alias W hits K"],
            "W did not hit the forwarded K key")
elif name == "rejectedInnerRollback":
    require(status == 0, f"build exited {status}")
    require(sorted(made) == ["a", "k", "m"], f"wrong rollback creation events: {made}")
    require(cycle and keys == ["@storeOnceEdges:a", "@storeOnceEdges:k"],
            f"wrong intended/secondary rollback cycle keys: {keys}")
    require(text.count("build cycle detected:") == 1,
            "expected exactly one intended cycle and no second false cycle")
    require("C ended" in text and "B ended" in text,
            "C or B did not finish before the rollback observation")
    require("A hit K before inner publication" in text,
            "A did not record its edge to K before B returned C")
    require("B callback returns ended C" in text and "intended inner rejection observed" in text,
            "B did not reject C with the intended cycle")
    require("no live record @storeOnceEdges:k" in text,
            "K's work did not end before A's later fetch")
    require("A fetched M after rejected inner" in text,
            "A's later fetch of M did not succeed")
    require("rejected inner rollback clean while X gated" in text,
            "rollback was not verified while M's holder remained unfinished")
    require(f"{name}: success" in text, "rollback case did not finish")
elif name in edge_made:
    require(sorted(made) == edge_made[name], f"wrong edge creation events: {made}")
    if name in edge_cycles:
        require(status != 0, "edge cycle build unexpectedly succeeded")
        require(cycle, "missing edge cycle error")
        require(keys == edge_cycles[name], f"wrong edge cycle keys: {keys}")
        if name in edge_named:
            require(cycle_lists == {tuple(edge_named[name])},
                    f"wrong edge cycle order: {sorted(cycle_lists)}")
    else:
        require(status == 0, f"build exited {status}")
        require(not cycle, "unexpected edge cycle error")
        if name != "noJoinWaitCycle":
            require(f"{name}: success" in text, "edge-lifetime case did not finish")
    joined = {
        "snapshotThroughBind": "y",
        "handedOnByBind": "a",
        "handedOnByZip": "a",
        "handedOnByCollection": "a",
        "handedOnTwice": "a",
        "laterHold": "a",
        "laterHoldChain": "a",
        "laterHoldChain-three": "a",
        "innerCombineHold": "a",
        "handedOnAcrossKeys-chainCycle": "a",
        "handedOnAcrossKeys-storedFirst": "a",
        "handedOnAcrossKeys-outerKey": "a",
        "handedOnAcrossKeys-holderChain": "a",
        "handedOnAcrossKeys-joinFirst": "a",
        "handedOnAcrossKeys-zipHolder": "a",
        "handedOnAcrossKeys-secondHolder": "a",
        "handedOnAcrossKeys-fetchesEndedKey": "a",
        "handedOnAcrossKeys-fetchesEndedChain": "a",
        "handedOnAcrossKeys-storeHitHolder": "l",
        "tokenlessJob": "x",
        "forwardedJoinedJob": "a",
        "snapshotFinished": "w",
        "snapshotFinishedHeld": "w",
        "snapshotUnfinished": "w",
        "snapshotUnfinishedReordered": "w",
        "snapshotHeldDetached": "w",
        "detachedEdgeEnds": "a",
        "fallbackSnapshot": "a",
        "leaseOwnerCreationEdge": "a",
        "internalRunnerEndedJoin-async": "a",
        "internalRunnerEndedJoin-mapM": "a",
        "internalRunnerEndedJoin-bindM": "a",
        "internalRunnerEndedJoin-sync": "a",
        "internalRunnerEndedJoin-ensureJob": "a",
        "internalRunnerEndedJoin-runFetchM": "a",
        "internalRunnerEndedJoin-runJobM": "a",
        "internalRunnerEndedJoin-runSpawnM": "a",
        "outerEndedKey": "c",
    }.get(name)
    if joined:
        require(f"counts @storeOnceEdges:{joined} reservations=1 joins=1" in text,
                f"missing accepted join of {joined}")
    ended = {
        "sameRecordEdgeRevival": ["E"],
        "snapshotFinished": ["J"],
        "snapshotFinishedHeld": ["J"],
        "handedOnByBind": ["C"],
        "handedOnByZip": ["C"],
        "handedOnByCollection": ["C"],
        "handedOnTwice": ["C", "M"],
        "laterHold": ["C"],
        "laterHoldChain": ["C", "M"],
        "laterHoldChain-three": ["C", "N", "M"],
        "innerCombineHold": ["C"],
        "handedOnAcrossKeys-joinDuringCreation": ["C"],
        "handedOnAcrossKeys-joinDuringCreation-chain": ["D"],
        "handedOnAcrossKeys-joinDuringCreation-chainRevived": ["D", "R"],
        "handedOnAcrossKeys-chainCycle": ["M"],
        "handedOnAcrossKeys-storedFirst": ["C"],
        "handedOnAcrossKeys-outerKey": ["C"],
        "handedOnAcrossKeys-holderChain": ["C"],
        "handedOnAcrossKeys-joinFirst": ["C"],
        "handedOnAcrossKeys-zipHolder": ["C"],
        "handedOnAcrossKeys-secondHolder": ["C"],
        "handedOnAcrossKeys-fetchesEndedKey": ["C"],
        "handedOnAcrossKeys-fetchesEndedChain": ["M"],
        "handedOnAcrossKeys-storeHitHolder": ["E"],
        "tokenlessJob": ["C"],
        "detachedEdgeEnds": ["E"],
        "fallbackSnapshot": ["T"],
        "leaseOwnerCreationEdge": ["T"],
        "internalRunnerEndedJoin-async": ["J"],
        "internalRunnerEndedJoin-mapM": ["J"],
        "internalRunnerEndedJoin-bindM": ["J"],
        "internalRunnerEndedJoin-sync": ["J"],
        "internalRunnerEndedJoin-ensureJob": ["J"],
        "internalRunnerEndedJoin-runFetchM": ["J"],
        "internalRunnerEndedJoin-runJobM": ["J"],
        "internalRunnerEndedJoin-runSpawnM": ["J"],
    }.get(name, [])
    for label in ended:
        require(f"{label} ended" in text, f"missing finished task: {label}")
    if name == "publicationCycle":
        require("counts @storeOnceEdges:k reservations=1 joins=1" in text,
                "JA did not join K before K published JA")
        require("K publishes JA intact" in text, "K did not reach its publication")
    if name == "sameRecordEdgeRevival":
        require("E hit X reservations=1 joins=0" in text, "E did not hit X's stored job")
        require("A awaits U" in text, "A did not fetch K's unrelated U")
        require("counts @storeOnceEdges:a reservations=1 joins=1" in text,
                "XJ did not join A while E was dead")
        require("U revives E through mapM" in text, "U did not attempt E's revival")
    if name == "concurrentPublicRevival":
        require(len(occurrences(r"no live record @storeOnceEdges:k")) == 2,
                "K did not finish before revival and retire again after both leases ended")
        require("R1 saw live K" in text, "R1 did not see revived K")
        require("R2 saw live K" in text, "R2 did not see revived K")
        require("R2 entered action before K revival" not in text,
                "R2 entered action before R1 published K's revival")
    if name == "holderFailurePrecedence":
        require("E hit B" in text, "E did not hit stored BJ before L held E")
        require("counts @storeOnceEdges:l reservations=1 joins=1" in text,
                "BJ did not join reserved L before L made E.mapM")
        require("holder cycle observed while E gated" in text,
                "holder cycle error was not observed while E remained gated")
        require("E later failure observed separately" in text,
                "E's own later failure was not observed separately after release")
        require("E distinct later failure" not in text,
                "E's later failure leaked into the build output")
    if name == "noJoinWaitCycle":
        require("A hit stored K reservations=1 joins=0" in text,
                "A did not hit stored K with zero joins")
        require("K hit stored A reservations=1 joins=0" in text,
                "K did not hit stored A with zero joins")
        require("W awaits A" in text, "third waiter W did not await A")
        require("OK finished" in text, "unrelated job OK did not finish")
        require("forced no-join wait cycle established: A=(1,0) K=(1,0) OK=finished" in text,
                "forced no-join wait cycle schedule was not established")
        require("watchdog: confirmed permitted no-join wait cycle" in text,
                "watchdog did not confirm permitted hang before terminating subprocess")
    no_live = {
        "outerEndedKey": "a",
        "handedOnAcrossKeys-storedFirst": "k",
        "handedOnAcrossKeys-joinFirst": "k",
        "handedOnAcrossKeys-zipHolder": "k",
        "handedOnAcrossKeys-secondHolder": "k",
        "handedOnAcrossKeys-fetchesEndedKey": "k",
        "handedOnAcrossKeys-fetchesEndedChain": "k",
        "handedOnAcrossKeys-chainCycle": "k",
        "handedOnAcrossKeys-outerKey": "k",
        "handedOnAcrossKeys-holderChain": "k",
        "handedOnAcrossKeys-joinDuringCreation": "k",
        "handedOnAcrossKeys-joinDuringCreation-chain": "k",
        "handedOnAcrossKeys-joinDuringCreation-chainRevived": "k",
        "handedOnAcrossKeys-storeHitHolder": "k",
    }.get(name)
    if no_live:
        require(f"no live record @storeOnceEdges:{no_live}" in text,
                f"missing finished record of {no_live}")
    if name == "handedOnAcrossKeys-joinFirst":
        require("counts @storeOnceEdges:l reservations=1 joins=1" in text,
                "L's creation did not see A's join before it held C")
    if name == "handedOnAcrossKeys-secondHolder":
        require("counts @storeOnceEdges:l2 reservations=1 joins=1" in text,
                "L2's creation did not see A's join before it held C")
        published = text.find("L2 published gated job before second hold")
        rejected = text.find("L2 delayed hold rejected at once")
        require(published >= 0 and rejected > published,
                "L2's second hold was not rejected after publishing its gated job")
    if name in {"snapshotFinished", "snapshotFinishedHeld", "snapshotUnfinished",
                "snapshotUnfinishedReordered", "snapshotHeldDetached"}:
        state = "finished" if name in {"snapshotFinished", "snapshotFinishedHeld"} else "unfinished"
        require(f"snapshot hit {state} J" in text, "wrong snapshot job completion state")
    if name == "snapshotUnfinishedReordered":
        require("D hit M during W's join" in text, "D's hit of M did not run during W's join")
    if name == "rawWorkEdge":
        require("J hit Z reservations=1 joins=0" in text, "raw work did not hit Z's stored job")
    if name == "leaseOwnerCreationEdge":
        returned = text.find("A returns K's job")
        t_ended = text.find("T ended")
        require(0 <= returned < t_ended, "A did not return K's job before T ended")
elif base in {"forwardedStarted", "startedWorkEdge"} or name in started_cycles:
    expected = started_cycles.get(name)
    if expected is None:
        expected = ["k", "w", "z"] if base == "startedWorkEdge" else ["a", "k"]
        expected = [f"@storeOnceStarted:{key}" for key in expected]
    require(status != 0, "started-work cycle build unexpectedly succeeded")
    require(cycle, "missing started-work cycle error")
    require(keys == expected, f"wrong started-work cycle keys: {keys}")
    want_attempts = ["1", "2"] if name in {"forwardedStarted-failedJob", "forwardedStarted-failedMap"} else ["1"]
    require(attempts == want_attempts, f"K attempts: expected {want_attempts}, got {attempts}")
    if base == "forwardedStarted":
        require(sorted(made) == ["a", "l"], f"wrong forwarded creation events: {made}")
    elif base == "startedWorkEdge":
        require(sorted(made) == ["l", "w", "z"], f"wrong started-edge creation events: {made}")
        require("J hit Z reservations=1 joins=0" in text, "J did not hit Z's already-created job")
    elif name in {"rawTaskJoin-inside", "rawTaskJoin-after", "rawTaskJoin-afterJobM", "boundWorkJoin"}:
        require(made.count("a") == 1 and set(made) <= {"a", "l"} and made.count("l") <= 1,
                f"wrong raw/bound creation events: {made}")
        require("counts @storeOnceStarted:a reservations=1 joins=1" in text,
                "the initial A join was not accepted")
        if name == "boundWorkJoin":
            require(occurrences(r"bound state (\w+)") == ["waiting"],
                    "bound job did not leave its callback while waiting on A")
        if name in {"rawTaskJoin-after", "rawTaskJoin-afterJobM"}:
            require("public toFn returned" in text, "closing fetch preceded the public runner's return")
            require("no live record @storeOnceStarted:k" in text,
                    "closing fetch preceded the end of K's record")
    else:
        require(sorted(made) == started_made[name], f"wrong creation events: {made}")
        subject = "y" if started_made[name] == ["y"] else "a"
        require(f"counts @storeOnceStarted:{subject} reservations=1 joins=1" in text,
                "the initial snapshot/sibling join was not accepted")
elif name == "crossBuildRetainedJob":
    require(status == 0, f"build exited {status}")
    require("build1 registered recId=1" in text and "probe-alive=true" in text,
            "Build 1 did not verify live registry cell and pending probe before return")
    require("observation-a: retention-probe pass" in text,
            "observation (a) retention probe did not pass")
    require(any(int(n) >= 1 for n in occurrences(r"build1 end queue length=(\d+)")),
            "Build 1 did not end with an entry in its log")
    require("build2 start queue length=0" in text,
            "Build 2's log did not start empty")
    require(len(occurrences(r"build1 registry slots=(\d+)")) == 1 and
            len(occurrences(r"build2 registry slots=(\d+)")) == 1,
            "a build did not report its registry's slots")
    require("build2 X recId=1" in text and "build2 X->A joinId=0" in text,
            "Build 2 did not establish colliding RecId 1 / JoinId 0")
    require("no live record @storeOnceCross:x" in text,
            "Build 2 X did not finish before L held J1")
    require("build2 liveJoins=0 foreign-closure=clean" in text,
            "Build 2 did not verify liveJoins=0 and clean foreign closure")
    require("build2 A fetched X cleanly" in text,
            "Build 2 A's later fetch of X did not succeed cleanly")
    require("observation-b: build2-no-foreign-activation pass" in text,
            "observation (b) Build 2 foreign isolation did not pass")
    require("observation-b-control: current-build cycle detected" in text,
            "observation (b) all-current-build cycle control did not detect cycle")
    require(cycle and keys == ["@storeOnceCross:c1", "@storeOnceCross:c2"],
            f"expected cycle only from Build 3 control [c1, c2], got cycle={cycle} keys={keys}")
    require("crossBuildRetainedJob: success" in text,
            "crossBuildRetainedJob did not finish")
else:
    require(status == 0, f"build exited {status}")
    require(not cycle, "unexpected cycle error")
    if base == "oneCreation":
        require(creations == [("0", "creator-1")], f"wrong creations: {creations}")
        require(sorted(occurrences(r"request ([012]) token=(creator-\d+)")) ==
                [("0", "creator-1"), ("1", "creator-1"), ("2", "creator-1")],
                "three requests did not receive the creator's token")
        counts([(held, 1, 2)])
    elif base == "failShared":
        require(creations == [("0", "creator-1"), ("0", "creator-2")],
                f"failure/retry creations: {creations}")
        require(sorted(occurrences(r"failure ([012]) log-ok position=(\d+)")) ==
                [("0", "2"), ("1", "3"), ("2", "4")],
                "a failed fetch lost its own earlier log or the creation's error position")
        require(occurrences(r"retry token=(creator-\d+)") == ["creator-2"],
                "later request did not run a fresh creation")
        counts([(held, 1, 2), (held, 2, 2)])
    elif base == "differentKeys":
        require(sorted(key for key, _ in creations) == ["0", "1"],
                f"different keys did not each create once: {creations}")
        require("different keys completed" in text, "different-key jobs did not finish")
        counts([(held, 1, 0), (other, 1, 0)])
    elif base == "joinReturns":
        require(creations == [("0", "creator-1")], f"wrong creations: {creations}")
        require(sorted(occurrences(r"request ([01]) token=(creator-\d+)")) ==
                [("0", "creator-1"), ("1", "creator-1")], "wrong joined token")
        require("join fetch returned before job ended" in text, "join waited for the job")
        counts([(held, 1, 1)])
    elif base == "syncBoundary":
        overlap = name == "syncBoundary-overlap"
        require(creations == [("0", "creator-1")], f"wrong sync creations: {creations}")
        require(occurrences(r"sync request token=(creator-\d+)") == ["creator-1"],
                "sync request did not receive the creator's token")
        require("sync verdict=success" in text, "sync verdict differs from no-overlap success")
        require(panic == overlap, "wrong runtime panic boundary")
        if overlap:
            require(sync_wait_message in text,
                    "missing sync-task wait panic")
        counts([(held, 1, 1 if overlap else 0)])
    elif base in {"replacedElabArts", "replacedMetaDeps"}:
        variant = {"replacedElabArts-input": "elab-input",
                   "replacedElabArts-importInfo": "elab-importInfo",
                   "replacedMetaDeps": "meta"}[name]
        facet = "input" if variant == "elab-input" else "importInfo"
        key = f"storeOnceLatchModule/+T:{facet}"
        require(len(seed) == 2 and int(seed[0]) == 0, "plain seed build failed")
        if len(seed) == 2:
            require("PANIC" not in pathlib.Path(seed[1]).read_text(), "plain seed build panicked")
        require(occurrences(r"held creation (\S+)") == [key], "held key created more than once")
        require("export fetch returned; callbacks attached" in text, "missing callback attachment")
        require(f"replacement {variant} completed" in text, "replacement jobs did not finish")
        counts([(key, 1, 1)])
    elif base == "aliasedJobForced":
        require(sorted(occurrences(r"\balias creation ([klmw])\b")) == ["k", "l", "m", "w"],
                "aliased keys did not each create once")
        require(occurrences(r"alias K returns L unchanged") == ["alias K returns L unchanged"],
                "K did not return L's unchanged job")
        require(occurrences(r"alias W hits L") == ["alias W hits L"],
                "W did not hit L's own key")
        require("aliasedJobForced: success" in text, "aliased-job build did not finish")
        counts([("storeOnceAlias/l", 1, 0), ("storeOnceAlias/m", 1, 0),
                ("storeOnceAlias/k", 1, 0), ("storeOnceAlias/w", 1, 1)])
    elif name == "siblingEndedJoin":
        require(f"{name}: success" in text, "finished-work case did not finish")
        require(attempts == ["1"], "K did not create once")
        require(sorted(made) == started_made[name], f"wrong finished-work creation events: {made}")
        require("J ended before closing fetch" in text, "J did not end before A fetched K")
        require("counts @storeOnceStarted:a reservations=1 joins=1" in text, "missing sibling join")
    elif name == "fallbackEnds":
        require(f"{name}: success" in text, "fallback-end case did not finish")
        require(attempts == ["1"], "K did not create once")
        require(made == ["a"], f"wrong fallback-end creation events: {made}")
        require("counts @storeOnceStarted:a reservations=1 joins=1" in text, "missing T's join of A")
        require("public toFn returned" in text, "T's public run did not return")
        require("T ended" in text, "R ran before T finished")
        require("no live record @storeOnceStarted:a" in text, "R ran before A's first life ended")
        require("R fetched K" in text, "R did not fetch K after reviving A's record")
        require(not cycle, f"false cycle error after A revived: {keys}")
    else:
        require(False, f"unknown case: {name}")

if name != "syncBoundary-overlap":
    require(not panic, "unexpected runtime panic")
verdict = "timeout" if status == 124 or (seed and int(seed[0]) == 124) else "fail" if errors else "pass"
print(f"case {name}: {verdict} keys={','.join(keys) or '-'}")
for message in errors:
    print(f"  {message}")
sys.exit(0 if verdict == "pass" else 1)
