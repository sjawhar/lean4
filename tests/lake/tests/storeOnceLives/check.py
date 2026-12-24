import pathlib
import re
import sys

name, status, log_path = sys.argv[1:]
status = int(status)
text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", pathlib.Path(log_path).read_text())
panic = "PANIC" in text
cycle = "build cycle detected:" in text
cycle_lists = set()
for block in text.split("build cycle detected:")[1:]:
    named = []
    for line in block.splitlines():
        if not line.strip():
            continue
        if not line.startswith("  "):
            break
        named.append(line.strip())
    cycle_lists.add(tuple(named))
errors = []


def require(condition, message):
    if not condition:
        errors.append(message)


def key(k):
    return f"@storeOnceLives:{k}"


def before(first, second):
    i, j = text.find(first), text.find(second)
    return 0 <= i < j


made = sorted(re.findall(r"^creation (\w+)$", text, re.MULTILINE))
# The name is the cycle's whole list: a set of keys cannot tell whether the owner's key is on it.
expected_cycle = {
    "revivedOwnerName": (key("markB"), key("markB")),
}.get(name)
expected_made = {
    "reviveBeforeJoin": ["relA", "relB", "relC"],
    "reviveAfterJoin": ["relA", "relB", "relC"],
    "revivedOwnerName": ["markA", "markB"],
    "holderAcrossLives": ["holdA", "holdG", "holdH", "holdK"],
}.get(name)

if expected_made is None:
    require(False, f"unknown case: {name}")
else:
    require(made == expected_made, f"wrong creation events: {made}")
    if expected_cycle is None:
        require(status == 0, f"build exited {status}")
        require(not cycle, f"unexpected cycle error: {sorted(cycle_lists)}")
        require(f"{name}: success" in text, "case did not finish")
    else:
        require(status != 0, "cycle build unexpectedly succeeded")
        require(cycle_lists == {expected_cycle}, f"wrong cycle names: {sorted(cycle_lists)}")

if name in {"reviveBeforeJoin", "reviveAfterJoin"}:
    require("C2 ended" in text, "C2 did not end before the revival")
    require(f"no live record {key('relA')}" in text, "relA's life did not end before the revival")
    require("E entered relA live=1" in text, "E did not revive relA")
    joined = f"counts {key('relC')} reservations=1 joins=1"
    require(joined in text, "B1's join of relC was not accepted")
    if name == "reviveBeforeJoin":
        require(before("E entered relA", joined), "B1 joined relC before E revived relA")
    else:
        require(before(joined, "E entered relA"), "E revived relA before B1 joined relC")
        require("C hit relA" in text, "relC's creation did not hit relA after the revival")
elif name == "revivedOwnerName":
    require(f"counts {key('markB')} reservations=1 joins=1" in text, "M did not join markB")
    require("M ended" in text and "K1C hit markA" in text and "K1C ended" in text,
            "M or K1C did not run before the lives ended")
    require(f"no live record {key('markA')}" in text, "markA's life did not end")
    require(f"no live record {key('markB')}" in text, "markB's life did not end")
    require(before("E0 entered markA live=1", "L1 entered markB live=1"),
            "E0 did not revive markA before L1 revived markB")
elif name == "holderAcrossLives":
    require(f"counts {key('holdA')} reservations=1 joins=1" in text, "t did not join holdA")
    require("H ended" in text, "h did not end")
    require(f"no live record {key('holdH')}" in text, "holdH's life did not end")
    require(before("E entered holdH live=1", "AJ hit holdH"), "E did not revive holdH before AJ's hit")

require(not panic, "unexpected runtime panic")
verdict = "timeout" if status == 124 else "fail" if errors else "pass"
print(f"case {name}: {verdict} cycles={sorted(cycle_lists) or '-'}")
for message in errors:
    print(f"  {message}")
sys.exit(0 if verdict == "pass" else 1)
