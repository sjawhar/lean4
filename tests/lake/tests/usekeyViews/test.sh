#!/usr/bin/env bash
source ../common.sh
./clean.sh

# `.usekey` version 28 (`doc/dev/usekey.md`): a module's key holds the heads of its importer views and names its views
# record by its digest, which the module's pack holds as its record `w` (`doc/dev/usepack.md`); a decision reads a view
# from that record, and takes it only if it has the head the key records (`BoundView.full?`). The package: T.C and T.A
# (no imports), T.B (imports T.A and T.C, uses `a`, `ax`, `ay` and `c`). After a build from nothing:
#   - each pack holds its views record, and its key is of version 28 and names that record by its digest and sizes;
#   - control: an edit of T.A that T.B does not use: T.A compiles and T.B is kept, its decision having read the views of
#     T.A and T.C, each once though it asked for them more often (`ContentHashes.wholeViews`);
#   - planted: the same kind of edit after T.C's key's private head was given another `table` digest, its views record
#     unchanged: T.B's decision finds no view of T.C, for that reason, and T.B compiles.
unset LAKE_USAGE_CUTOFF LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
mkdir -p work/T
cd work
printf 'name = "t"\n\n[[lean_lib]]\nname = "T"\n' > lakefile.toml
printf 'def c : Nat := 2\n' > T/C.lean
printf 'def a : Nat := 1\ndef ax : Nat := 2\ndef ay : Nat := 4\n' > T/A.lean
printf 'import T.A\nimport T.C\ndef b : Nat := a + ax + ay + c\n' > T/B.lean
build() {   # build LABEL: a build of T.B with the usage cutoff and its decisions logged, to LABEL.out
  local rc=0
  LAKE_USAGE_CUTOFF=true LAKE_USAGE_CUTOFF_TRACE=1 $LAKE build -v T.B > "$1.out" 2>&1 || rc=$?
  cat "$1.out"
  test_exp "$rc" = 0
}
build s0
OUT=.lake/build/lib/lean/T
for m in A B C; do
  test_cmd usepack_has "$OUT/$m.usepack" w
  usepack_part "$OUT/$m.usepack" k > "$m.key"
  usepack_part "$OUT/$m.usepack" w > "$m.views"
  test_cmd_eq "ok" python3 - "$m.key" "$m.views" <<'PY'
import hashlib, json, sys
key, views = json.load(open(sys.argv[1])), open(sys.argv[2], 'rb').read()
v = key['views']
assert key['version'] == 28, key['version']
assert v['digest'] == hashlib.sha256(views).hexdigest()[:32], (v, len(views))
assert v['importer'] + (v['importerE'] or 0) == len(views), (v, len(views))
assert set(key['importer']) == {'closure', 'importedClosures', 'imports', 'moduleDigest', 'table'}, key['importer']
private = json.loads(views[:v['importer']])
assert all(private[k] == key['importer'][k] for k in ('closure', 'imports', 'moduleDigest', 'table')), private
print('ok')
PY
done

# control
printf 'def a2 : Nat := 3\n' >> T/A.lean
build s1
match_pat 'Built T\.A\b' s1.out
no_match_pat 'Built T\.B\b' s1.out
no_match_text 'no view' s1.out
# T.B's decision read each importee's view once, and asked for views more often than it read them
test_cmd_eq "ok" python3 - s1.out <<'PY'
import re, sys
m = re.search(r'importee views of T\.B: (\d+) asked, (\d+) read, (\d+) importees', open(sys.argv[1]).read())
assert m, 'no count of the importee views of T.B'
asked, read, importees = map(int, m.groups())
print(f'asked {asked} read {read} importees {importees}', file=sys.stderr)
assert read <= importees and asked > read, (asked, read, importees)
print('ok')
PY

# damaged views: a decision takes a module's views only with the digest the pack's header records for them and the
# digest and size the key records. (i) one byte of T.C's views flipped in place, the pack's header as it was; (ii)
# T.C's views with one byte more, the pack's header naming them (so only the key's size and digest refuse them). Each
# time T.B's decision finds no view of T.C, and T.B compiles.
rm -f C.good && cp "$OUT/C.usepack" C.good
python3 - "$OUT/C.usepack" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, 'rb').read())
nl = b.index(b'\n')
fields = dict(f.split('=', 1) for f in b[:nl].decode().split()[2:])
k = int(fields['k'].split(':')[0])
assert ':' in fields['w'], fields
i = nl + 1 + k + 10
b[i] ^= 1
open(p + '.tmp', 'wb').write(b)
PY
mv "$OUT/C.usepack.tmp" "$OUT/C.usepack"
printf 'def a3 : Nat := 5\n' >> T/A.lean
build d1
match_text 'T.C: no view' d1.out
match_text 'no views record with the digest its key names' d1.out
match_pat 'Built T\.B\b' d1.out
rm -f "$OUT/C.usepack" && cp C.good "$OUT/C.usepack"
usepack_part "$OUT/C.usepack" w > C.wider
printf ' ' >> C.wider
test_cmd usepack_set "$OUT/C.usepack" w C.wider
printf 'def a4 : Nat := 6\n' >> T/A.lean
build d2
match_text 'T.C: no view' d2.out
match_text 'no views record with the digest its key names' d2.out
match_pat 'Built T\.B\b' d2.out
rm -f "$OUT/C.usepack" && cp C.good "$OUT/C.usepack"

# planted: T.C's key with another `table` in its private head; the views record, and so the key's digest of it, as before
python3 - C.key C.planted <<'PY'
import json, sys
b = open(sys.argv[1], 'rb').read()
key = json.loads(b)
t = key['importer']['table']
other = ('0' if t[0] != '0' else '1') + t[1:]
assert b.count(t.encode()) >= 1
i = b.index(b'"table":"' + t.encode(), b.index(b'"importer":'))
open(sys.argv[2], 'wb').write(b[:i] + b'"table":"' + other.encode() + b[i + 9 + len(t):])
PY
test_cmd usepack_set "$OUT/C.usepack" k C.planted
printf 'def a5 : Nat := 7\n' >> T/A.lean
build s2
match_pat 'Built T\.A\b' s2.out
match_text 'T.C: no view' s2.out
match_text 'does not have the head its key records' s2.out
match_pat 'Built T\.B\b' s2.out
