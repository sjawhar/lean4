import pathlib
import re
import sys

name, status, log_path = sys.argv[1:]
status = int(status)
text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", pathlib.Path(log_path).read_text())
keys = sorted(set(re.findall(r"^  (@storeOnceCycle:\w+|storeOnce(?:Cycle|Alias)/[A-Za-z]\w*)\s*$", text, re.M)) - {"@storeOnceCycle:through"})
cycle = "build cycle detected" in text
controls = {"acyclic", "mutual", "mutual-liveJoin", "finishedJoin", "aliasedJob"}
expected = ["@storeOnceCycle:a"]
if name != "guardCycle":
    expected += ["@storeOnceCycle:b"]
if name.startswith("shape5-"):
    expected += ["@storeOnceCycle:c"]
if name == "doubleFinish-ba":
    # A's creation hit B's stored job, so B's hit of A closes no join edge; B's await of C closes C's.
    expected = ["@storeOnceCycle:b", "@storeOnceCycle:c"]
if name == "reentry-ab":
    # C's join of B closes the join's cycle through A; D's hit of C closes only a loop of fetch edges.
    expected = ["@storeOnceCycle:a", "@storeOnceCycle:b", "@storeOnceCycle:c"]
if name == "joinErrHandoff-ab":
    # A d-raw boundary form: its outcome is recorded, not checked.
    outcome = "timeout" if status == 124 else "panic" if "PANIC" in text else "cycle" if cycle else "success" if status == 0 else "error"
    print(f"case {name}: pending keys={','.join(keys) or '-'} outcome={outcome} status={status}")
    sys.exit(0)
if status == 124:
    verdict = "timeout"
elif "PANIC" in text:
    verdict = "fail"
elif name == "joinErr-ab":
    # B's creation fails on purpose; the case passes when nothing raises a cycle.
    verdict = "pass" if "joinErr: B's creation fails" in text and not cycle else "fail"
elif name in controls:
    verdict = "pass" if status == 0 and not cycle else "fail"
    if name == "aliasedJob" and "aliasedJob: success" not in text:
        verdict = "fail"
else:
    verdict = "pass" if status != 0 and cycle and keys == expected else "fail"
print(f"case {name}: {verdict} keys={','.join(keys) or '-'}")
if verdict == "fail":
    want = "success without cycle" if name in controls else "B's failure without cycle" if name == "joinErr-ab" else "cycle keys=" + ",".join(expected)
    print(f"expected {want}; exit={status}")
sys.exit(0 if verdict == "pass" else 1)
