#!/usr/bin/env bash
# Measurement only (never merged): the time of the end-of-compile sweep and of loadedObjects' scan (SWEEPCALL lines,
# LEAN_SWEEP_PROFILE) in recording compiles of a module importing Lean (A) and one importing Lean and Lake (B), five
# times each; and the read record's runtime rows (dlopen, mapping, dlsearch) and the .qtrace's runtime flag, printed as
# SHA-256 digests for comparison with another commit's run.
source ../common.sh
rm -rf work
mkdir -p work
cd work
printf 'import Lean\ndef x := 1\n' > A.lean
printf 'import Lean\nimport Lake\ndef y := 2\n' > B.lean
for f in A B; do
  for i in 1 2 3 4 5; do
    s=$(date +%s%N)
    LEAN_SWEEP_PROFILE=1 lean "$f.lean" -o "$f.olean" -i "$f.ilean" --reads="$f.reads.json" --qtrace="$f.qtrace" \
      --qtrace-identity="$(printf '%064d' 0)" --qcontrib="$f.qcontrib" --qtimes="$f.qtimes" 2> "$f.$i.err" ||
      { cat "$f.$i.err"; exit 1; }
    e=$(date +%s%N)
    echo "$f $i: compile $(( (e - s) / 1000000 )) ms; $(grep -h '^SWEEP' "$f.$i.err" | tr '\n' ' ')"
  done
  python3 - "$f.reads.json" <<'EOF'
import hashlib, json, sys
j = json.load(open(sys.argv[1]))
rows = [r for r in j.get("reads", []) if len(r) > 1 and r[1] in ("dlopen", "mapping", "dlsearch")]
blob = json.dumps(rows, sort_keys=True).encode()
print(f"{sys.argv[1]}: {len(rows)} runtime rows, sha256 {hashlib.sha256(blob).hexdigest()}")
for r in rows[:5]: print("  ", r[:4])
EOF
done
