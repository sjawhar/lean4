#!/usr/bin/env bash
# Copyright (c) 2026 Lean FRO. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
source ../common.sh

./clean.sh

# Upload claims under keeps (C4). A build with keeps publishes each kept module's outputs by input hash, as a
# compile's are, with the keep's store identity and control generation (`usageKeep`): to the write-back queue of the
# shared remote cache and to the local mapping, after it checked each part the store entry lists against the entry's
# SHA-256 (`Module.publishKept`). Rows:
# - publish: machine A builds `Keep` (A, B importing A, C importing B), changes A in a way B and C do not ask about, and
#   builds again: A compiles, B and C are kept, and the queue holds A's outputs with no keep and B's and C's with the
#   keep's store and generation; `lake cache push` uploads all three.
# - restore: machine B, an empty tree with the same sources and an empty cache, whose store has A's control (the same
#   store identity, as machines that share one store), restores every module from the remote cache and decides none.
# - restore-own-store: machine B2, the same with a store of its own (a fresh identity, made on first use): A restores,
#   and B and C, whose mappings a keep under A's store published, are stale and go to the decision.
# - disable: machine C, the same, with its store's cutoff disabled (which raises its control generation): A restores,
#   and B and C, whose mappings a keep published, are stale, go to the decision and compile (`cutoff-disabled`).
# - check: a keep one of whose parts changes between the restore and the publication (paused by `Interpose.c`)
#   publishes nothing for that module and says why.
# Controls (G4): a Lake that publishes a kept module without checking its parts fails the check row; one that publishes
# it without the generation fails the disable row; one that checks only the generation fails restore-own-store.

source ../remoteCache/lib.sh

KEEP_SERVICE=bearer
A_DIR="$WORK_DIR/keep-a"
A_CACHE="$WORK_DIR/keep-cache-a"
A_QUEUE="$A_CACHE/push.jsonl"

keep_files() {  # keep_files DIR STATE NAME: the package `NAME` in DIR, in state 0 or 1
  mkdir -p "$1/Keep"
  printf 'name = "%s"\ndefaultTargets = ["Keep"]\n[[lean_lib]]\nname = "Keep"\nglobs = ["Keep.+"]\n' "$3" > "$1/lakefile.toml"
  if [ "$2" = 0 ]; then
    printf 'module\npublic def Keep.a : Nat := 1\n' > "$1/Keep/A.lean"
  else
    printf 'module\npublic def Keep.a : Nat := 1\npublic def Keep.unrelated : Nat := 7\n' > "$1/Keep/A.lean"
  fi
  printf 'module\npublic import Keep.A\npublic def Keep.b : Nat := Keep.a + 1\n' > "$1/Keep/B.lean"
  printf 'module\npublic import Keep.B\npublic def Keep.c : Nat := Keep.b + 1\n' > "$1/Keep/C.lean"
}
on_a() {  # as machine A: its cache and store, the queue on, claims off (they would start a push that empties the queue)
  LAKE_CACHE_DIR="$A_CACHE" LAKE_ARTIFACT_CACHE=true LAKE_REMOTE_CACHE="$KEEP_SERVICE" \
    LAKE_CACHE_TOKEN_CMD="$TOKEN_CMD" LAKE_REMOTE_CACHE_QUEUE=true LAKE_REMOTE_CACHE_CLAIMS=false "$@"
}
decision() {  # decision FILE MODULE FIELD: a field of MODULE's last decision record (see `usage_decision`)
  usage_decision "$1" "$2" "$3" || echo "none"
}
expect_decision() {  # expect_decision FILE MODULE FIELD VALUE
  local got
  got=$(decision "$1" "$2" "$3")
  if [ "$got" = "$4" ]; then echo "EXPECT ok: $2 $3=$4"; else echo "FAILURE: $2 $3 is '$got', not '$4'"; exit 1; fi
}
expect_no_decision() {  # expect_no_decision FILE MODULE: the module went to no decision (restored)
  if [ -f "$1" ] && grep -q "\"module\":\"$2\"" "$1"; then
    echo "FAILURE: $2 went to the decision: $(grep "\"module\":\"$2\"" "$1" | tail -n 1)"; exit 1
  fi
  echo "EXPECT ok: $2 went to no decision"
}
queued() {  # queued QUEUE: the number of lines in a push queue (0 when it does not exist)
  if [ -f "$1" ]; then grep -c . "$1" || true; else echo 0; fi
}
queue_line() {  # queue_line QUEUE TARGET: the queue's last line for TARGET, or nothing
  [ -f "$1" ] && grep "\"target\":\"$2\"" "$1" | tail -n 1 || true
}
generation_of() {  # generation_of QUEUE TARGET: the keep generation of TARGET's last queue line, or `none`
  queue_line "$1" "$2" | "$PYTHON" -c '
import json, sys
line = sys.stdin.read().strip()
if not line: print("noline"); sys.exit()
g = json.loads(line).get("usageKeep")
print("none" if g is None else g["generation"])'
}

echo "# ROW publish"
keep_files "$A_DIR" 0 keep
on_a test_run --dir "$A_DIR" build
on_a test_run --dir "$A_DIR" cache push
keep_files "$A_DIR" 1 keep
rm -f "$WORK_DIR/a1.dec"
LAKE_USAGE_DECISIONS="$WORK_DIR/a1.dec" on_a test_run -v --dir "$A_DIR" build
expect_decision "$WORK_DIR/a1.dec" Keep.A verdict compile
expect_decision "$WORK_DIR/a1.dec" Keep.B verdict keep
expect_decision "$WORK_DIR/a1.dec" Keep.C verdict keep
G=$(decision "$WORK_DIR/a1.dec" Keep.B generation)
echo "the keep's control generation: $G"
test_cmd_eq none generation_of "$A_QUEUE" Keep.A
test_cmd_eq "$G" generation_of "$A_QUEUE" Keep.B
test_cmd_eq "$G" generation_of "$A_QUEUE" Keep.C
# The local mappings of the two keeps carry the generation too, and the compile's does not
test_cmd_eq 2 "$PYTHON" -c '
import json, os, sys
n = 0
for root, _, files in os.walk(sys.argv[1]):
    for f in files:
        if f.endswith(".json") and "usageKeep" in json.load(open(os.path.join(root, f))):
            n += 1
print(n)' "$A_CACHE/outputs"
on_a test_run --dir "$A_DIR" cache push
test_cmd_eq 0 queued "$A_QUEUE"

echo "# ROW restore"
# Machines that share one store: B's cache holds a copy of A's store (its identity and generation, and the blobs the
# restored traces name, which a restore reads to see that the compile loaded nothing through the search path).
share_store() { mkdir -p "$1"; rm -rf "$1/usage"; cp -r "$A_CACHE/usage" "$1/usage"; }
B_DIR="$WORK_DIR/keep-b"
keep_files "$B_DIR" 1 keep
share_store "$WORK_DIR/keep-cache-b"
rm -f "$WORK_DIR/b.dec"
LAKE_CACHE_DIR="$WORK_DIR/keep-cache-b" LAKE_ARTIFACT_CACHE=true LAKE_REMOTE_CACHE=ok \
  LAKE_USAGE_DECISIONS="$WORK_DIR/b.dec" test_not_out 'Built ' -v --dir "$B_DIR" build
for m in A B C; do
  expect_no_decision "$WORK_DIR/b.dec" Keep.$m
  for ext in olean ilean; do
    test_cmd cmp "$A_DIR/.lake/build/lib/lean/Keep/$m.$ext" "$B_DIR/.lake/build/lib/lean/Keep/$m.$ext"
  done
done

echo "# ROW restore-own-store"
# The same blobs and entries, but a store of its own: its control is created on first use, with a fresh identity at
# generation 0, the generation A's keeps carry. A restores (its mapping carries no keep); B and C, whose mappings a keep
# under A's store published, are stale and go to the decision, which keeps them from the copied entries.
B2_DIR="$WORK_DIR/keep-b2"
keep_files "$B2_DIR" 1 keep
share_store "$WORK_DIR/keep-cache-b2"
rm "$WORK_DIR/keep-cache-b2/usage/v1/ctl/cutoff"
rm -f "$WORK_DIR/b2.dec"
LAKE_CACHE_DIR="$WORK_DIR/keep-cache-b2" LAKE_ARTIFACT_CACHE=true LAKE_REMOTE_CACHE=ok \
  LAKE_USAGE_DECISIONS="$WORK_DIR/b2.dec" test_run -v --dir "$B2_DIR" build
expect_no_decision "$WORK_DIR/b2.dec" Keep.A
expect_decision "$WORK_DIR/b2.dec" Keep.B verdict keep
expect_decision "$WORK_DIR/b2.dec" Keep.C verdict keep
test_cmd_eq "true 0" "$PYTHON" -c '
import json, sys
a, b = (json.load(open(p)) for p in sys.argv[1:3])
print(str(a["store"] != b["store"]).lower(), b["generation"])' "$A_CACHE/usage/v1/ctl/cutoff" "$WORK_DIR/keep-cache-b2/usage/v1/ctl/cutoff"

echo "# ROW disable"
# A's store, its cutoff disabled since (one generation later, the same identity): A restores; B and C are stale.
C_DIR="$WORK_DIR/keep-c"
keep_files "$C_DIR" 1 keep
share_store "$WORK_DIR/keep-cache-c"
"$PYTHON" - "$WORK_DIR/keep-cache-c/usage/v1/ctl/cutoff" <<'EOF'
import json, sys
c = json.load(open(sys.argv[1]))
c.update(enabled=False, generation=c["generation"] + 1, reason="usageKeepPush")
open(sys.argv[1], "w").write(json.dumps(c, sort_keys=True, separators=(",", ":")))
EOF
rm -f "$WORK_DIR/c.dec"
LAKE_CACHE_DIR="$WORK_DIR/keep-cache-c" LAKE_ARTIFACT_CACHE=true LAKE_REMOTE_CACHE=ok \
  LAKE_USAGE_DECISIONS="$WORK_DIR/c.dec" test_run -v --dir "$C_DIR" build
expect_no_decision "$WORK_DIR/c.dec" Keep.A
expect_decision "$WORK_DIR/c.dec" Keep.B verdict compile
expect_decision "$WORK_DIR/c.dec" Keep.B rule cutoff-disabled
expect_decision "$WORK_DIR/c.dec" Keep.C verdict compile
expect_decision "$WORK_DIR/c.dec" Keep.C rule cutoff-disabled

echo "# ROW check"
P_DIR="$WORK_DIR/keep-p"
P_CACHE="$WORK_DIR/keep-cache-p"
P_QUEUE="$P_CACHE/push.jsonl"
on_p() {
  LAKE_CACHE_DIR="$P_CACHE" LAKE_ARTIFACT_CACHE=true LAKE_REMOTE_CACHE="$KEEP_SERVICE" \
    LAKE_CACHE_TOKEN_CMD="$TOKEN_CMD" LAKE_REMOTE_CACHE_QUEUE=true LAKE_REMOTE_CACHE_CLAIMS=false "$@"
}
# Another package name, so that machine A's uploads (another remote scope) restore nothing here
keep_files "$P_DIR" 0 keepplant
on_p test_run --dir "$P_DIR" build
keep_files "$P_DIR" 1 keepplant
test_cmd cc -shared -fPIC -o "$WORK_DIR/interpose.so" "$TEST_DIR/Interpose.c" -ldl
rm -f "$WORK_DIR/p-ready" "$WORK_DIR/p-release" "$WORK_DIR/p1.dec" "$P_QUEUE"
PROBE_PART=/lib/lean/Keep/B.ilean PROBE_READY="$WORK_DIR/p-ready" PROBE_RELEASE="$WORK_DIR/p-release" \
  LD_PRELOAD="$WORK_DIR/interpose.so" LAKE_USAGE_DECISIONS="$WORK_DIR/p1.dec" \
  on_p "$LAKE" -v --dir "$P_DIR" build > "$WORK_DIR/p1.log" 2>&1 &
build=$!
for _ in $(seq 1 1200); do [ -f "$WORK_DIR/p-ready" ] && break; sleep 0.1; done
if [ ! -f "$WORK_DIR/p-ready" ]; then
  kill "$build" 2> /dev/null || true
  echo "FAILURE: UNKNOWN: the keep of Keep.B never restored its .ilean (no pause)"; cat "$WORK_DIR/p1.log"; exit 1
fi
# The restored part changes before the keep is published (a byte the entry's SHA-256 does not cover)
chmod u+w "$P_DIR/.lake/build/lib/lean/Keep/B.ilean"
printf ' ' >> "$P_DIR/.lake/build/lib/lean/Keep/B.ilean"
touch "$WORK_DIR/p-release"
if ! wait "$build"; then echo "FAILURE: the build failed"; cat "$WORK_DIR/p1.log"; exit 1; fi
cat "$WORK_DIR/p1.log"
expect_decision "$WORK_DIR/p1.dec" Keep.B verdict keep
match_text 'Keep.B: kept; no cache mapping:' "$WORK_DIR/p1.log"
test_cmd_eq noline generation_of "$P_QUEUE" Keep.B
echo "the four rows hold"
