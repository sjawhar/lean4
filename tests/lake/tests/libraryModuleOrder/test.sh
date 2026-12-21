#!/usr/bin/env bash
source ../common.sh

./clean.sh

#---
# A library's modules are taken in module-name order, not in the order a directory lists its entries (LINUX-2693).
# `L`'s shared library depends on `P`'s and `Q`'s in the order `L`'s modules reach them, and `R` loads `L`'s, so the
# order of `P` and `Q` in `R`'s setup follows `L`'s module order. A directory lists its entries in an order its
# filesystem chooses: a hash order on ext4, which differs between filesystems. The test picks two directory names that
# this filesystem lists in the reverse of their name order, puts the module that imports `P` under the first name and
# the one that imports `Q` under the second, and requires `P` before `Q`: by name, not by listing.
#---

copy_to_work lakefile.lean
# two directory names, `a` < `b`, that a directory here lists as `b` before `a`
pick=$(python3 - <<'EOF'
import os, tempfile
names = [(f'X{i}', f'Y{i}') for i in range(64)]
d = tempfile.mkdtemp(dir='.')
try:
    for a, b in names:
        for order in ((a, b), (b, a)):
            t = os.path.join(d, f'{order[0]}-{order[1]}')
            os.makedirs(t)
            for n in order:
                os.makedirs(os.path.join(t, n))
            if [n for n in os.listdir(t) if n in (a, b)] == [b, a]:
                print(order[0], order[1], a, b)
                raise SystemExit(0)
finally:
    import shutil
    shutil.rmtree(d)
print('none')
EOF
)
echo "picked: $pick"
if [ "$pick" = none ]; then
  echo "UNKNOWN: no two names were listed in the reverse of their name order here; the name order is still checked"
  first=X0; second=Y0; a=X0; b=Y0
else
  read -r first second a b <<< "$pick"
fi
printf 'def p := 1\n' > P.lean
printf 'def q := 1\n' > Q.lean
printf 'import L.W\ndef r := w\n' > R.lean
mkdir L
printf 'def w := 1\n' > L/W.lean
# the same creation order as the pick, so that L lists them as it did
mkdir "L/$first" "L/$second"
printf 'import P\ndef m := p\n' > "L/$a/M.lean"
printf 'import Q\ndef n := q\n' > "L/$b/N.lean"
echo "the directory lists L as $(python3 -c 'import os; print(os.listdir("L"))')"

test_run build R
python3 - .lake/build/ir/R.setup.json > loads.txt <<'EOF'
import json, os, sys
s = json.load(open(sys.argv[1]))
names = []
for p in s.get('plugins', []) + s.get('dynlibs', []):
    # a plugin is an object with its path
    b = os.path.basename(p['path'] if isinstance(p, dict) else p).split('.')[0]
    b = b[3:] if b.startswith('lib') else b
    # a library's file name starts with its package's name
    names.append(b[len('test_'):] if b.startswith('test_') else b)
print(' '.join(names))
EOF
echo "R loads: $(cat loads.txt)"
# R loads P and Q through L, or the check below shows nothing
test_cmd grep -qw P loads.txt
test_cmd grep -qw Q loads.txt
# by name: the module under `a` (which imports P) before the one under `b` (which imports Q)
test_cmd_out 'P Q L' cat loads.txt

cd ..
rm -rf work produced.out
