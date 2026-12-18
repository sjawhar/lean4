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
if status == 124:
    verdict = "timeout"
elif "PANIC" in text:
    verdict = "fail"
elif name in controls:
    verdict = "pass" if status == 0 and not cycle else "fail"
    if name == "aliasedJob" and "aliasedJob: success" not in text:
        verdict = "fail"
else:
    verdict = "pass" if status != 0 and cycle and keys == expected else "fail"
print(f"case {name}: {verdict} keys={','.join(keys) or '-'}")
if verdict == "fail":
    print(f"expected {'success without cycle' if name in controls else 'cycle keys=' + ','.join(expected)}; exit={status}")
sys.exit(0 if verdict == "pass" else 1)
