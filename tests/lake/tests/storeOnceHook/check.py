import json
import os
import pathlib
import re
import sys


name, status, log_path = sys.argv[1:]
status = int(status)
text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", pathlib.Path(log_path).read_text())
lines = text.splitlines()
cycle_keys = set()
for i, line in enumerate(lines):
    if "build cycle detected:" in line:
        for follow in lines[i + 1:]:
            match = re.fullmatch(
                r"\s+(@storeOnceHook(?:Cross)?:\w+|storeOnceHook(?:Cross)?/\w+)\s*", follow)
            if not match:
                break
            cycle_keys.add(match.group(1))
cycle = "build cycle detected:" in text
keys = sorted(cycle_keys)
errors = []


def require(condition, message):
    if not condition:
        errors.append(message)


def found(pattern):
    return re.findall(pattern, text, re.MULTILINE)


def events(event):
    return len(list(pathlib.Path(os.environ["STORE_ONCE_GATE_DIR"]).glob(f"event-{event}-*")))


def counts(expected):
    got = [(key, int(made), int(joined)) for key, made, joined in
           found(r"counts (\S+) reservations=(\d+) joins=(\d+)")]
    require(sorted(got) == sorted(expected), f"counts: expected {expected}, got {got}")


def hooks(key, hits, misses, evictions=0):
    for event, expected in [("hit", hits), ("miss", misses), ("evicted", evictions)]:
        got = events(f"hook-{event}")
        require(got == expected, f"{event} {key}: expected {expected}, got {got}")


require("PANIC" not in text, "unexpected runtime panic")
require(status != 124, "build reached its 120 s timeout")
require("timed out:" not in text, "fixture latch timed out")
held = "storeOnceHook/heldTarget" if name == "targetMiss" else "@storeOnceHook:held"
creations = sorted(found(r"\bcreation held token=(creator-\d+)"))
if name.startswith("hookHitCycle-") or name == "sameTaskNewer":
    require(status != 0, "cycle build unexpectedly succeeded")
    require(bool(cycle), "missing cycle error")
    expected = {"@storeOnceHook:k", "@storeOnceHook:m",
                "@storeOnceHook:w" if name == "sameTaskNewer" else "@storeOnceHook:x"}
    require(set(keys) == expected, f"wrong cycle keys: {keys}")
    if name == "sameTaskNewer":
        require(events("creation-k") == 2, "K did not create twice")
        require(events("k-returns-l") == 2, "K did not return L unchanged twice")
        require(events("w-source-store") == 1, "W did not fetch live K")
        hooks("@storeOnceHook:k", 2, 2, 1)
    else:
        require(events("creation-k") == 1, "K did not create once")
        require(events("creation-m") == 1, "M did not create once")
        require(events("creation-x") == 1, "X did not create once")
        hooks("@storeOnceHook:x", 1 if name.endswith("-set") else 0,
              1 if name.endswith("-set") else 0)
elif name == "residentCrossBuildRetainedJob":
    require(status == 0, f"build exited {status}")
    require(bool(cycle), "missing current-build cycle control error")
    expected = {"@storeOnceHookCross:cycK", "@storeOnceHookCross:cycM", "@storeOnceHookCross:cycX"}
    require(set(keys) == expected, f"wrong cycle control keys: {keys}")
    for line in [
        "kept token isNone=true",
        "kept sameTask=true",
        "form mapM: ok",
        "form bindM: ok",
        "form combine: ok",
        "form snapshot: ok",
        "kept2 token isNone=true",
        "kept2 sameTask=true",
        "residentCrossBuildRetainedJob: success",
    ]:
        require(line in text, f"missing expected line: {line}")
    wlog = pathlib.Path(os.environ["STORE_ONCE_GATE_DIR"]) / "watch.jsonl"
    wrows = [json.loads(line) for line in wlog.read_text().splitlines()] if wlog.exists() else []
    builds = [row for row in wrows if row.get("kind") == "build"]
    require(len(builds) == 2, f"expected 2 resident build records, got {len(builds)}")
    if len(builds) == 2:
        require(builds[0].get("watch") == "first" and builds[0].get("storeAtStart") == 0,
                f"Build 1 watch record mismatch: {builds[0].get('watch')}, storeAtStart={builds[0].get('storeAtStart')}")
        require(builds[1].get("watch") == "on" and builds[1].get("storeAtStart", 0) >= 1,
                f"Build 2 did not reuse kept store: watch={builds[1].get('watch')}, storeAtStart={builds[1].get('storeAtStart')}")
        reused = [m.get("module") for m in builds[1].get("modules", [])
                  if m.get("outcome") == "reused" and m.get("keysRun") == 0]
        require("CrossMod" in reused, f"Build 2 did not reuse CrossMod: {builds[1].get('modules')}")
else:
    require(status == 0, f"build exited {status}")
    require(not cycle, "unexpected cycle error")
    if name in {"hitDrains", "evictBeforeReturn", "oneCreation", "targetMiss"}:
        drained = name == "hitDrains"
        require(creations == (["creator-1", "creator-2"] if drained else ["creator-1"]),
                f"wrong creations: {creations}")
        n = 2 if name == "evictBeforeReturn" else 3
        token = "creator-2" if drained else "creator-1"
        require(sorted(found(r"request ([012]) token=(creator-\d+)")) ==
                [(str(i), token) for i in range(n)], "requests did not share the creator token")
        counts([(held, 2 if drained else 1, n - 1)])
        hooks(held, 1 if drained else 0, 0 if name == "oneCreation" else 1,
              1 if drained else 0)
        if name == "evictBeforeReturn":
            require(set(found(r"job evicted (\S+)")) == {held}, "job did not evict its stored key")
    elif name == "checkFetchEndedJoin":
        for event in ["check-started", "rerun-c", "creation-c", "joining-started", "rerun-f",
                      "creation-k", "k-counts-1-1", "f-joined-k", "f-returned", "joining-ended",
                      "k-fetched-c", "check-completed"]:
            require(events(event) == 1, f"expected one {event}, got {events(event)}")
        for failure in sorted(pathlib.Path(os.environ["STORE_ONCE_GATE_DIR"]).glob("failed-*")):
            require(False, f"{failure.name}: {failure.read_text()}")
        for event in ["k-fetch-failed", "k-cycle"]:
            require(events(event) == 0, f"unexpected {event}")
        log = pathlib.Path(os.environ["STORE_ONCE_GATE_DIR"]) / "check.jsonl"
        rows = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        steps = [row.get("step") for row in rows if row.get("kind") == "check"]
        require(steps == ["start", "end"], f"background check did not finish: {steps}")
        require("checkFetchEndedJoin: check returned" in text, "missing completed check")
    elif name in {"evictedHit", "aliasedEvictedHit"}:
        require(events("creation-k") == 2, "K did not create twice")
        hooks("@storeOnceHook:k", 1, 2, 1)
        require(f"{name}: success" in text, "eviction build did not finish")
        if name == "evictedHit":
            require(found(r"X fetched K source=(\w+)") == ["snapshot"],
                    "X did not fetch K0 through the snapshot")
            counts([("@storeOnceHook:k", 2, 0), ("@storeOnceHook:x", 1, 1)])
        else:
            require(found(r"K returns L unchanged attempt=(\d+)") == ["1", "2"],
                    "K did not return L unchanged twice")
            require(found(r"W fetched K source=(\w+)") == ["snapshot"],
                    "W did not fetch the retained snapshot")
            require(found(r"creation l\b") == ["creation l"], "L did not create once")
            require(found(r"creation m\b") == ["creation m"], "M did not create once")
            require(found(r"creation w\b") == ["creation w"], "W did not create once")
            counts([("@storeOnceHook:k", 2, 0), ("@storeOnceHook:l", 1, 0),
                    ("@storeOnceHook:m", 1, 0), ("@storeOnceHook:w", 1, 1)])
    elif name == "dropDuringPublish":
        require(events("creation-dropped") == 1, "dropped did not create once")
        require(events("creation-publishing") == 1, "publishing did not create once")
        require(events("w-erased") == 1, "W did not take dropped out of the store")
        require(found(r"dropDuringPublish: dropped present=(\w+)") == ["false"],
                "the publication's store write put back the key that W took out while it waited")
    else:
        require(False, f"unknown case: {name}")

verdict = "fail" if errors else "pass"
print(f"case {name}: {verdict} keys={','.join(keys) or '-'}")
for message in errors:
    print(f"  {message}")
sys.exit(verdict != "pass")
