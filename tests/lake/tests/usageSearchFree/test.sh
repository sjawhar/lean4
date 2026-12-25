#!/usr/bin/env bash
# PC17: every reuse route requires `searchFree` of the question trace stored with the outputs it would reuse, never the
# current setup's `importArtsComplete` or COMPILE.json's: a result whose compile could have loaded an import through the
# search path is reused by no route.
#   flagless   the shipped `lean`, run on Lake's own setup of `T.K` with `importArtsComplete` taken out (a compile that
#              does not forbid the search path, as plain `lean` is) and with `T.K`'s compile identity, which the flag is
#              no part of, writes a trace without `searchFree`. Put on all three routes (the build directory's saved
#              trace, Lake's artifact cache mapping of `T.K`'s input, `qts`, and the only store entry of that identity),
#              it is reused by none: each route says why, and `T.K` compiles with `binding` naming `searchFree`, while
#              the setup and COMPILE.json say the flag is on. This is the row that catches a route that reads the flag
#              from the current setup instead of the stored trace (mutant `linux-2693/s1-mutant-setup-flag`).
#   prechange  genuine outputs of the toolchain before PC17 (`prechange.tar.zst`, README.md): a two-module workspace's
#              `.lake` and Lake cache, its traces version 1 without `searchFree`, unpacked and built again with this
#              toolchain: no route reuses them (Lake's key and its cache's input hash hold another toolchain, the
#              store's entries another compile identity, their traces another version), and both modules compile,
#              which every later toolchain must also give
source ../common.sh

./clean.sh
mkdir -p work
W=$PWD/work
export LAKE_CACHE_DIR="$W/cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
TC=$(lean --print-prefix)
mkdir -p "$W/ws/T"
printf 'name = "ws"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > "$W/ws/lakefile.toml"
printf 'def T.k : Nat := 2 + 3\ntheorem T.kk : T.k = 5 := rfl\n' > "$W/ws/T/K.lean"
OUT=$W/ws/.lake/build/lib/lean/T/K
STORE=$(usage_store "$W/ws")
fails=0
fail() { echo "FAILURE: $*"; fails=$((fails + 1)); }

# build NAME: `lake build -v T.K` in `ws`, its output in NAME.log and its decisions in NAME.dec; sets `rc`
build() {
  rc=0
  (cd "$W/ws" && LAKE_USAGE_DECISIONS="$W/$1.dec" "$LAKE" build -v T.K) > "$W/$1.log" 2>&1 || rc=$?
  cat "$W/$1.log"
}

echo "# ROW flagless"
build base
test_exp $rc = 0
ID=$(usage_decision "$W/base.dec" T.K identity)
test_exp -n "$ID"
test_exp -f "$OUT.qtrace"
"$LAKE" usage dump "$OUT.qtrace" > "$W/base.dump" 2>&1 || true
grep -qx 'searchFree true' "$W/base.dump" || fail "flagless: UNKNOWN: Lake's own compile has no searchFree"
python3 - "$W/ws/.lake/build/ir/T/K.setup.json" "$W/flagless.setup.json" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1]))
assert s.get("importArtsComplete") is True, "Lake's setup of T.K does not set importArtsComplete"
s["importArtsComplete"] = False
json.dump(s, open(sys.argv[2], "w"))
EOF
mkdir -p "$W/fl"
# from `ws`, with the environment that decides the runtime digest as Lake gives it (the toolchain's library directory)
(cd "$W/ws" && LD_LIBRARY_PATH="$TC/lib/lean" LEAN_PATH="$W/ws/.lake/build/lib/lean" lean \
  --setup "$W/flagless.setup.json" ./T/K.lean -o "$W/fl/K.olean" -i "$W/fl/K.ilean" -c "$W/fl/K.c" \
  --qtrace="$W/fl/K.qtrace" --qcontrib="$W/fl/K.qcontrib" --qtrace-identity="$ID") > "$W/fl.log" 2>&1 ||
  fail "flagless: the compile without importArtsComplete failed: $(head -n 5 "$W/fl.log")"
"$LAKE" usage dump "$W/fl/K.qtrace" > "$W/fl.dump" 2>&1
if grep -qx 'searchFree false' "$W/fl.dump" && grep -qx "identity $ID" "$W/fl.dump"; then
  echo "EXPECT ok: flagless: the compile wrote a trace without searchFree, of T.K's identity"
else fail "flagless: its trace is not one without searchFree of T.K's identity: $(head -n 6 "$W/fl.dump")"; fi
# the trace, on every route: beside the outputs, in the cache mapping of T.K's input, and as the only entry of its
# identity (the entry Lake wrote, with the flagless trace). The output `.qtrace` is a cached artifact, which Lake makes
# read-only and may hard-link to its cache entry, so the planted trace replaces the file instead of writing into it.
rm -f "$OUT.qtrace"
cp "$W/fl/K.qtrace" "$OUT.qtrace"
python3 - "$STORE" "$W/cache" "$ID" "$W/fl/K.qtrace" <<'EOF' || fail "flagless: placing the trace failed"
import hashlib, json, os, sys
store, cache, ident, qtrace = sys.argv[1:5]
data = open(qtrace, "rb").read()
sha = hashlib.sha256(data).hexdigest()
open(os.path.join(store, "cas", sha), "wb").write(data)
idx = os.path.join(store, "idx", ident)
names = json.load(open(idx))
assert names, f"no entry of {ident}"
entry = json.loads(open(os.path.join(store, "cas", names[0])).read())
old = entry["trace"]
entry["trace"] = sha
text = json.dumps(entry, sort_keys=True, separators=(",", ":"))
name = hashlib.sha256(text.encode()).hexdigest()
open(os.path.join(store, "cas", name), "w").write(text)
open(idx, "w").write(json.dumps([name], separators=(",", ":")))
def swap(j):
    if isinstance(j, dict):
        return {k: (sha if k == "qts" and v == old else swap(v)) for k, v in j.items()}
    if isinstance(j, list):
        return [swap(v) for v in j]
    return j
n = 0
for root, _, files in os.walk(os.path.join(cache, "outputs")):
    for f in files:
        p = os.path.join(root, f)
        j = json.load(open(p))
        s = swap(j)
        if s != j:
            json.dump(s, open(p, "w"))
            n += 1
assert n >= 1, "no cache mapping names T.K's trace"
print(f"the flagless trace {sha[:16]} is the store's only entry of {ident[:16]} and in {n} cache mappings")
EOF
build flagless
test_exp $rc = 0
grep -q 'T.K: its outputs are not reused by their saved trace: .*has no searchFree' "$W/flagless.log" &&
  echo "EXPECT ok: flagless: the saved trace refuses it" || fail "flagless: the saved-trace route did not refuse it"
grep -q "T.K: the outputs Lake's cache holds for its input are not reused: .*has no searchFree" "$W/flagless.log" &&
  echo "EXPECT ok: flagless: Lake's cache refuses it" || fail "flagless: the artifact-cache route did not refuse it"
if [ "$(usage_decision "$W/flagless.dec" T.K rule)" = binding ] &&
    grep -q 'Compiling T.K: binding: .*has no searchFree' "$W/flagless.log"; then
  echo "EXPECT ok: flagless: the decision refuses it with binding, naming searchFree, and T.K compiles"
else fail "flagless: the decision did not refuse it with binding naming searchFree: $(usage_decision_show "$W/flagless.dec" T.K)"; fi
if grep -qE '^(Replayed|Kept|Fetched) T\.K' "$W/flagless.log"; then fail "flagless: T.K was reused"; fi
"$LAKE" usage dump "$OUT.qtrace" > "$W/after.dump" 2>&1 || true
grep -qx 'searchFree true' "$W/after.dump" && echo "EXPECT ok: flagless: T.K's new trace has searchFree" ||
  fail "flagless: T.K's new trace has no searchFree"

echo "# ROW prechange"
P=$W/pre
mkdir -p "$P"
zstd -dc prechange.tar.zst | tar -C "$P" -xf -
test_exp -d "$P/ws/.lake/build" && test_exp -d "$P/cache/usage/v1/idx"
printf 'name = "ws"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > "$P/ws/lakefile.toml"
mkdir -p "$P/ws/T"
printf 'def T.k : Nat := 2 + 3\ntheorem T.kk : T.k = 5 := rfl\n' > "$P/ws/T/K.lean"
printf 'import T.K\ndef T.k2 : Nat := T.k + 1\n' > "$P/ws/T/K2.lean"
# the bundle's traces are pre-change ones: version 1, which this toolchain's reader refuses
"$LAKE" usage dump "$P/ws/.lake/build/lib/lean/T/K.qtrace" > "$W/pre-dump.log" 2>&1 || true
grep -q 'version 1' "$W/pre-dump.log" && echo "EXPECT ok: prechange: the bundle's traces are version 1" ||
  fail "prechange: UNKNOWN: the bundle's trace is not a version 1 one: $(head -n 2 "$W/pre-dump.log")"
rc=0
(cd "$P/ws" && LAKE_CACHE_DIR="$P/cache" LAKE_USAGE_DECISIONS="$W/pre.dec" "$LAKE" build -v) > "$W/pre.log" 2>&1 || rc=$?
cat "$W/pre.log"
test_exp $rc = 0
for m in T.K T.K2; do
  if grep -qE "^(Replayed|Kept|Fetched) $m\$" "$W/pre.log" || [ "$(usage_decision "$W/pre.dec" $m verdict)" = keep ]; then
    fail "prechange: $m was reused from pre-change outputs"
  elif [ "$(usage_decision "$W/pre.dec" $m verdict)" = compile ]; then
    echo "EXPECT ok: prechange: $m compiles ($(usage_decision "$W/pre.dec" $m rule))"
  else fail "prechange: $m has no decision: $(usage_decision_show "$W/pre.dec" $m)"; fi
done

if [ $fails -gt 0 ]; then echo "FAILURE: $fails checks failed"; exit 1; fi
echo "no route reuses a result whose stored trace has no searchFree"
