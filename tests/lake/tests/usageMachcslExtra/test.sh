#!/usr/bin/env bash
# The `extra` list of a `.usage` keeps the element shape machcsl-riscv's merge-queue gate reads (LINUX-4034): the gate's
# `module_name` (rules/lean/tools/lean_usage_messages.py:87-95) raises on any element that is not `[name, isMeta]`, and
# a raise fails the gate's compile. `lean_usage_messages.py` here is that file, byte for byte, from
# theorem-labs/machcsl-riscv at 5c78204af566532ef19e9ff605dfc13999d759af (sha256
# 05b798f62c8f3e9ba7fa4ceb0fe012b9bd26fffab0ecf56866eb4b42723d2e52, checked below). B uses A's tactic macro, so its
# `.usage` lists A in `extra`, and the reason in the new field `extraUses`; every `extra` element must pass
# `module_name`. The control: an element of another shape (an `extraUses` row put in `extra`) makes it raise.
set -u
cd "$(dirname "$0")"
source ../common.sh
./clean.sh
fixture=$PWD/lean_usage_messages.py
want=05b798f62c8f3e9ba7fa4ceb0fe012b9bd26fffab0ecf56866eb4b42723d2e52
got=$(sha256sum "$fixture" | cut -d' ' -f1)
if [ "$got" != "$want" ]; then echo "FAILURE: the fixture's digest is $got, not $want"; exit 1; fi
mkdir -p work && cd work
export LAKE_USAGE_CUTOFF=1
LAKE=${LAKE:-lake}
mkdir -p T
printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
printf 'syntax "myTac" : tactic\nmacro_rules | `(tactic| myTac) => `(tactic| rfl)\n' > T/A.lean
printf 'import T.A\ntheorem b : 1 = 1 := by myTac\n' > T/B.lean
"$LAKE" build > build.out 2>&1 || { echo "FAILURE: the build failed"; cat build.out; exit 1; }
# B's `.usage`: the `u` part of its pack (`usepack_part`, ../common.sh), or a loose file of a Lake before packs
pack=$(find .lake -name B.usepack | head -n 1)
usage=$PWD/B.usage.json
if [ -n "$pack" ]; then
  usepack_part "$pack" u > "$usage" || { echo "FAILURE: B's pack holds no usage part"; exit 1; }
else
  loose=$(find .lake -name B.usage | head -n 1)
  [ -n "$loose" ] || { echo "FAILURE: no B.usepack and no B.usage"; exit 1; }
  cp "$loose" "$usage"
fi
# -B: importing the fixture would otherwise write its bytecode beside it, into the source tree
python3 -B - "$fixture" "$usage" <<'EOF'
import importlib.util, json, sys, types
fixture, usage = sys.argv[1], sys.argv[2]
# the gate's tool imports its sibling `lean_messages`, which `module_name` does not use
sys.modules["lean_messages"] = types.SimpleNamespace(file_digest=None, outputs=None, publish=None)
spec = importlib.util.spec_from_file_location("lean_usage_messages", fixture)
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
record = json.load(open(usage))
extra, uses = record["extra"], record.get("extraUses")
if not any(tool.module_name(e) == ["T", "A"] for e in extra):
    print(f"FAILURE: B's extra list {extra} does not name T.A"); sys.exit(1)
if not isinstance(uses, list) or not any(u[0] == ["T", "A"] for u in uses):
    print(f"FAILURE: B's extraUses {uses} does not name T.A"); sys.exit(1)
for e in extra:
    tool.module_name(e)
print(f"CASE gate_reads_extra: PASS ({len(extra)} elements; extraUses {uses})")
try:
    tool.module_name(uses[0])
except tool.RecordError as err:
    print(f"CASE gate_control: PASS (an extraUses row in extra raises: {err})")
else:
    print("CASE gate_control: FAIL (an element of another shape passed)"); sys.exit(1)
EOF
