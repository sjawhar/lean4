# Store retention (plan task 4.14), sourced by `test.sh` after its other rows, whose variables it uses: one timeline of
# simulated days (`usage-gc --now`) on the shared store (a bucket of its own, `gc-usage`, and the collector identity
# `gc` with the production bindings) and on a local store (a copy of W1's), each holding W1's four entries and a
# manifest of N's, A's and B's written on day 0 (C is referenced through its index alone). The rows, in timeline order:
#   day 1, 9    a blob nothing references is marked, then deleted (its bytes freed); C's blobs, referenced only through
#               its entry, are never marked;
#   day 20, 31  entries evicted from their 16-entry indexes stay referenced while the manifest that names them is
#               younger than 30 days; on day 31 the manifest is deleted and their blobs, 31 days old, are marked;
#   day 31-39   a reader that took an evicted entry restores every part; its blobs stay 7 days after their mark (day
#               37), not 7 days after they were written, and go after (day 39);
#   day 40, 48  during a collection held between its reads and its changes (`--hold`), a writer reuses an evicted
#               entry's marked blobs and a blob gets a metadata-only update: both are kept by the deletion's
#               preconditions, and the writer's next keep restores every part;
#   and a collection that lists no blob prints `UNKNOWN`.

day=86400
T=$(date +%s)
python3 - "$work/policy.json" <<'EOF'
import json, sys
p = json.load(open(sys.argv[1]))
t = p["tokens"]
for b in ("gc-usage", "gcperm"):
    t["writer-token"]["read"].append(b + "/")
    t["writer-token"]["write"] += [b + "/usage/v1/cas/", b + "/usage/v1/idx/", b + "/usage/v1/manifests/"]
    t["reader-token"]["read"].append(b + "/")
# the collector: it reads and lists the store, deletes under cas/ and manifests/, and writes marks only
gc = {"name": "gc", "read": [], "write": [], "delete": []}
wide = {"name": "gcwide", "read": [], "write": [], "delete": []}
for b in ("gc-usage", "gcperm"):
    for ident in (gc, wide):
        ident["read"].append(b + "/")
        ident["write"].append(b + "/usage/v1/gc/unreferenced/")
        ident["delete"] += [b + "/usage/v1/cas/", b + "/usage/v1/manifests/", b + "/usage/v1/gc/unreferenced/"]
    # the control's collector may also write under cas/: a binding wider than production's
    wide["write"].append(b + "/usage/v1/cas/")
t["gc-token"] = gc
t["gcwide-token"] = wide
json.dump(p, open(sys.argv[1], "w"))
EOF
echo gc-token > "$work/gc.token"
echo gcwide-token > "$work/gcwide.token"
gcurl=http://127.0.0.1:$port/gc-usage/usage/v1
sed "s|/lake-usage\"|/gc-usage\"|" "$work/config.toml" > "$work/config-gc.toml"
init_control "$gcurl"

# The shared store: W1's entries and their manifest, by the writer; the local store: a copy of W1's, and the manifest.
who=("${as_writer[@]}")
w1_cache usage-record "${entry_args[@]}" --store "$gcurl" --json > "$work/gc.rows" 2> "$work/gc-record.err" ||
  fail "gc: recording W1's entries: $(cat "$work/gc-record.err")"
grep -v '"module":"Demo.C"' "$work/gc.rows" > "$work/gc-nab.rows"
python3 sstool.py manifest g1 lake "$work/gc-nab.rows" > "$work/gc-manifest.json"
w1_cache usage-manifest --commit g1 --builder lake --file "$work/gc-manifest.json" --store "$gcurl" \
  > "$work/gc-manifest.out" 2>&1 || fail "gc: the manifest: $(cat "$work/gc-manifest.out")"
mkdir -p "$work/gc-lc"
cp -r "$work/w1.cache/usage" "$work/gc-lc/usage"
lstore=$work/gc-lc/usage/v1
mkdir -p "$lstore/manifests/g1"
cp "$work/gc-manifest.json" "$lstore/manifests/g1/lake.json"
field() { python3 sstool.py row "$work/gc.rows" "$1" "$2" ${3:+"$3"}; }
for m in N A B C; do
  eval "${m}_entry=\$(field Demo.$m entry) ${m}_id=\$(field Demo.$m identity) ${m}_olean=\$(field Demo.$m part olean)"
done
[ -n "$C_olean" ] && [ -n "$B_olean" ] || fail "gc: UNKNOWN: no row of C or B in $work/gc.rows"

gc_rows() {
  local kind=$1 root store_arg hold pid rc
  local -a gc_env fetch_env
  case $kind in
    shared)
      root=$bucket/gc-usage/usage/v1; store_arg=$gcurl
      gc_env=(env LAKE_CONFIG="$work/config.toml" "LAKE_CACHE_TOKEN_CMD=cat $work/gc.token")
      fetch_env=(env LAKE_CONFIG="$work/config.toml" "LAKE_CACHE_TOKEN_CMD=cat $work/reader.token") ;;
    local)
      root=$lstore; store_arg=$lstore; gc_env=(env); fetch_env=(env) ;;
  esac
  # gc NAME DAY [ARGS]: a collection on day DAY, its output in `work/gc-<kind>-NAME.out`
  gc() {
    (cd "$work" && "${gc_env[@]}" LAKE_CACHE_DIR="$work/gc-run.cache" "$LAKE" cache usage-gc --store "$store_arg" \
      --now $((T + $2 * day)) "${@:3}") > "$work/gc-$kind-$1.out" 2>&1
  }
  out() { cat "$work/gc-$kind-$1.out"; }
  # plant TEXT: a blob of TEXT in cas/, which nothing references; prints its name
  plant() { printf '%s' "$1" > "$work/plant"; local h; h=$(sha256sum < "$work/plant" | cut -c1-64)
    mv "$work/plant" "$root/cas/$h"; echo "$h"; }
  marked() { [ -e "$root/gc/unreferenced/$1" ]; }
  present() { [ -e "$root/cas/$1" ]; }
  # evict ID: 16 newer entries push every name out of the index of ID, as writers do (`addToIndex`)
  evict() { python3 -c 'import hashlib, json, sys
json.dump([hashlib.sha256(("evictor %d %s" % (i, sys.argv[2])).encode()).hexdigest() for i in range(16)],
          open(sys.argv[1], "w"), separators=(",", ":"))' "$root/idx/$1" "$1"; }

  local u v
  u=$(plant "gc $kind: unreferenced U")
  gc day1 1 || fail "gc $kind day 1: $(out day1)"
  if marked "$u"; then ok "gc $kind day 1: an unreferenced blob is marked"
  else fail "gc $kind day 1: the unreferenced blob is not marked: $(out day1)"; fi
  if marked "$C_olean"; then fail "gc $kind entry-blob: C's .olean, referenced through its entry, was marked"
  else ok "gc $kind entry-blob: C's .olean, referenced only through its entry, is not marked"; fi
  gc day9 9 || fail "gc $kind day 9: $(out day9)"
  if ! present "$u" && grep -qE 'deleted [1-9][0-9]* \([1-9][0-9]* bytes freed\)' "$work/gc-$kind-day9.out"; then
    ok "gc $kind deletion: a blob unreferenced for more than 7 days goes, and the bytes freed are printed"
  else fail "gc $kind deletion: $(out day9)"; fi
  if present "$C_olean" && present "$C_entry"; then ok "gc $kind entry-blob: C's entry and its .olean stay"
  else fail "gc $kind entry-blob: C's entry or its .olean is gone"; fi

  # N and B leave their indexes; the day-0 manifest still names them
  evict "$N_id"
  evict "$B_id"
  gc day20 20 || fail "gc $kind day 20: $(out day20)"
  if marked "$N_olean" || marked "$B_olean"; then fail "gc $kind manifest: a blob a young manifest names was marked"
  else ok "gc $kind manifest: blobs a manifest younger than 30 days names stay referenced"; fi
  gc day31 31 || fail "gc $kind day 31: $(out day31)"
  if [ ! -e "$root/manifests/g1/lake.json" ] && grep -q '1 manifests older than 30 days deleted' \
      "$work/gc-$kind-day31.out"; then ok "gc $kind manifest: a manifest older than 30 days is deleted"
  else fail "gc $kind manifest: the day-0 manifest on day 31: $(out day31)"; fi
  if marked "$B_olean" && present "$B_olean"; then ok "gc $kind evicted: B's blobs are marked on day 31, not deleted"
  else fail "gc $kind evicted: B's .olean on day 31: marked $(marked "$B_olean" && echo yes || echo no), present \
$(present "$B_olean" && echo yes || echo no)"; fi
  # a reader that took B's entry before its eviction resumes: every part restores
  rm -rf "$work/gc-fetch-$kind"
  if (cd "$work" && "${fetch_env[@]}" LAKE_CACHE_DIR="$work/gc-fetch-$kind.cache" "$LAKE" cache usage-fetch \
      --entry "$B_entry" --into "$work/gc-fetch-$kind" --store "$store_arg") > "$work/gc-$kind-fetch.out" 2>&1; then
    ok "gc $kind evicted: a paused reader of B's entry restores every part"
  else fail "gc $kind evicted: the paused reader: $(cat "$work/gc-$kind-fetch.out")"; fi
  gc day37 37 || fail "gc $kind day 37: $(out day37)"
  if present "$B_olean"; then ok "gc $kind evicted: 6 days after its mark, B's .olean stays"
  else fail "gc $kind evicted: B's .olean went 6 days after its mark"; fi
  gc day39 39 || fail "gc $kind day 39: $(out day39)"
  if present "$B_olean"; then fail "gc $kind evicted: B's .olean stays 8 days after its mark"
  else ok "gc $kind evicted: 8 days after its mark, B's .olean goes"; fi

  # A leaves its index; V is planted; both are marked on day 40
  rm "$root/idx/$A_id"
  v=$(plant "gc $kind: unreferenced V")
  gc day40 40 || fail "gc $kind day 40: $(out day40)"
  marked "$A_olean" && marked "$v" || fail "gc $kind day 40: A's .olean or V is not marked: $(out day40)"
  # day 48, held between its reads and its changes: a writer reuses A's blobs, and V gets a metadata-only update
  hold=$work/gc-$kind.hold
  rm -f "$hold" "$hold.waiting"
  gc day48 48 --hold "$hold" &
  pid=$!
  for _ in $(seq 1200); do [ -e "$hold.waiting" ] && break; sleep 0.1; done
  [ -e "$hold.waiting" ] || fail "gc $kind day 48: UNKNOWN: the collection never reached its hold"
  case $kind in
    shared)
      (cd "$work/w1" && "${as_writer[@]}" LAKE_CACHE_DIR="$work/w1.cache" "$LAKE" cache usage-record \
        --entry "$A_entry" --store "$gcurl") > "$work/gc-shared-reuse.out" 2>&1 ||
        fail "gc shared reuse: the writer: $(cat "$work/gc-shared-reuse.out")"
      code=$(curl -s -o /dev/null -w '%{http_code}' -X PATCH -H "Authorization: Bearer writer-token" "$gcurl/cas/$v")
      [ "$code" = 200 ] || fail "gc shared metadata-only: PATCH of V got HTTP $code" ;;
    local)
      tree "$work/gc-writer"
      (cd "$work/gc-writer" && env LAKE_CACHE_DIR="$work/gc-lc" LAKE_ARTIFACT_CACHE=false \
        LAKE_USAGE_DECISIONS="$work/gc-writer.dec" "$LAKE" build -v) > "$work/gc-local-reuse.out" 2>&1 ||
        fail "gc local reuse: the writer's build: $(tail -20 "$work/gc-local-reuse.out")"
      usage_compiled "$work/gc-writer.dec" Demo.A no-entry || fail "gc local reuse: the writer did not compile A"
      touch "$root/cas/$v" ;;
  esac
  touch "$hold"
  rc=0
  wait $pid || rc=$?
  [ $rc = 0 ] || fail "gc $kind day 48: exit $rc: $(out day48)"
  if present "$A_olean"; then ok "gc $kind reuse: a blob a writer reused mid-collection stays"
  else fail "gc $kind reuse: A's .olean, reused mid-collection, was deleted: $(out day48)"; fi
  if present "$v"; then ok "gc $kind metadata-only: a blob updated mid-collection stays"
  else fail "gc $kind metadata-only: V, updated mid-collection, was deleted: $(out day48)"; fi
  # the writer's next keep restores every part
  tree "$work/gc-keep-$kind"
  case $kind in
    shared)
      (cd "$work/gc-keep-$kind" && env LAKE_CONFIG="$work/config-gc.toml" LAKE_REMOTE_CACHE=shared \
        "LAKE_CACHE_TOKEN_CMD=cat $work/reader.token" LAKE_CACHE_DIR="$work/gc-keep-$kind.cache" \
        LAKE_ARTIFACT_CACHE=false LAKE_USAGE_DECISIONS="$work/gc-keep-$kind.dec" "$LAKE" build -v) \
        > "$work/gc-keep-$kind.out" 2>&1 || fail "gc shared keep: the build failed" ;;
    local)
      (cd "$work/gc-keep-$kind" && env LAKE_CACHE_DIR="$work/gc-lc" LAKE_ARTIFACT_CACHE=false \
        LAKE_USAGE_DECISIONS="$work/gc-keep-$kind.dec" "$LAKE" build -v) > "$work/gc-keep-$kind.out" 2>&1 ||
        fail "gc local keep: the build failed" ;;
  esac
  if usage_kept "$work/gc-keep-$kind.dec" Demo.A; then ok "gc $kind reuse: the writer's next keep restores every part"
  else fail "gc $kind reuse: A is not kept after the collection"; fi
}

gc_rows shared
gc_rows local
# A build's daily collection of the local store that stops (an index names a blob that is no entry) says so in one
# line, and the build goes on. Control: the same build with that index removed prints no such line.
bad=$(printf 'not an entry' | sha256sum | cut -c1-64)
printf 'not an entry' > "$lstore/cas/$bad"
printf '["%s"]' "$bad" > "$lstore/idx/$(printf 'bad identity' | sha256sum | cut -c1-64)"
daily() {
  rm -f "$lstore/gc/last-run"
  tree "$work/gc-daily-$1"
  (cd "$work/gc-daily-$1" && env LAKE_CACHE_DIR="$work/gc-lc" LAKE_ARTIFACT_CACHE=false "$LAKE" build) \
    > "$work/gc-daily-$1.out" 2>&1
}
if daily bad && [ "$(grep -c 'daily collection of the usage store .* stopped: entry' "$work/gc-daily-bad.out")" = 1 ]
then ok "a daily collection stopped by an unreadable entry says so in one line, and the build goes on"
else fail "the daily collection stopped: $(grep -i 'collection' "$work/gc-daily-bad.out" || echo '(no line)')"; fi
rm "$lstore/idx/$(printf 'bad identity' | sha256sum | cut -c1-64)"
if daily good && ! grep -q 'daily collection' "$work/gc-daily-good.out"; then
  ok "control: the same build with the index removed prints no such line"
else fail "control of the daily line: $(grep -i 'collection' "$work/gc-daily-good.out")"; fi
rc=0
(cd "$work" && "$LAKE" cache usage-gc --store "$work/gc-empty/usage/v1") > "$work/gc-empty.out" 2>&1 || rc=$?
if [ $rc = 2 ] && grep -q '^UNKNOWN: ' "$work/gc-empty.out"; then ok "a collection that lists no blob prints UNKNOWN"
else fail "a collection of an empty store: exit $rc: $(cat "$work/gc-empty.out")"; fi

# The tests' clock (`--now`) and pause (`--hold`) are refused against a store that is not on a loopback host, so no
# collection of a real store runs ahead of the clock (control: every row above uses them on the fake, at 127.0.0.1).
for opt in "--now $((T + 9 * day))" "--hold $work/never"; do
  rc=0
  (cd "$work" && "$LAKE" cache usage-gc --store https://storage.example/bucket/usage/v1 $opt) > "$work/gc-real.out" 2>&1 ||
    rc=$?
  if [ $rc != 0 ] && grep -q 'are for tests' "$work/gc-real.out"; then ok "usage-gc ${opt%% *} against a real store is refused"
  else fail "usage-gc ${opt%% *} against a real store: exit $rc: $(cat "$work/gc-real.out")"; fi
done

# The collector's permission rows (`gc_permissions.sh`, which also runs against a staging bucket), through the fake with
# the production bindings; control: a collector whose binding lets it write under cas/ fails them.
perm() {
  env STORE_URL="http://127.0.0.1:$port/gcperm/usage/v1" GC_TOKEN_CMD="cat $work/$1.token" \
    WRITER_TOKEN_CMD="cat $work/writer.token" LAKE="$LAKE" NOW="$T" TMPDIR="$work" bash gc_permissions.sh \
    > "$work/gcperm-$1.out" 2>&1
}
if perm gc; then ok "gc permissions: $(grep -c '^PASS' "$work/gcperm-gc.out") rows pass with the production bindings"
else fail "gc permissions: $(grep -E '^FAIL' "$work/gcperm-gc.out")"; fi
if ! perm gcwide && grep -q "^FAIL: the collector's write of cas/" "$work/gcperm-gcwide.out"; then
  ok "gc permissions control: a collector that may write cas/ fails the rows"
else fail "gc permissions control: $(cat "$work/gcperm-gcwide.out")"; fi
