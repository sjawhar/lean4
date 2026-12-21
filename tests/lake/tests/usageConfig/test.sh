#!/usr/bin/env bash
source ../common.sh

./clean.sh
# the commands below run `$LAKE` in `sh -c`
export LAKE

#---
# `lake usage-config`: the config record of the usage cutoff's planner (LINUX-2693; the re-plan's item 1.2). It loads
# the workspace read-only, so each case compares a snapshot of the whole workspace before and after it; a normal load
# is the control that the snapshot sees a write. The record's values are checked against the fixture and against
# Lake's own setup for a module (`lake setup-file`).
#---

copy_to_work lakefile.lean dep check.py
mkdir ws
mv lakefile.lean dep ws/
mkdir -p ws/A ws/dep/src
printf 'def foo := 1\n' > ws/A/Foo.lean
printf 'def shadow := 1\n' > ws/A/Shadow.lean
printf 'def c := 1\n' > ws/C.lean
printf 'def d := 1\n' > ws/dep/src/D.lean
S=$(mktemp -d)
trap 'rm -rf "$S"' EXIT
snap() { python3 check.py snapshot ws > "$S/$1"; }

echo "# TEST: without a manifest, a workspace that requires a package is refused, and nothing is written"
snap a0
test_err 'read-only load does not create one' -d ws usage-config
snap a1
test_cmd diff "$S/a0" "$S/a1"

echo "# TEST: control: a normal load writes, and the snapshot sees it"
test_run -d ws resolve-deps
snap b0
test_cmd_fails diff "$S/a1" "$S/b0"
test_exp -f ws/lake-manifest.json

echo "# TEST: a read-only load imports an up-to-date configuration and writes nothing"
snap c0
test_cmd sh -c '"$LAKE" -d ws usage-config > rec.json'
snap c1
test_cmd diff "$S/c0" "$S/c1"
test_cmd python3 check.py record rec.json

echo "# TEST: with no saved configuration, it elaborates in memory and writes nothing"
rm -rf ws/.lake ws/dep/.lake
snap d0
test_cmd sh -c '"$LAKE" -d ws usage-config > rec2.json'
snap d1
test_cmd diff "$S/d0" "$S/d1"
test_cmd diff rec.json rec2.json

echo "# TEST: an edited configuration is elaborated again, not read from the out-of-date olean, and nothing is written"
test_run -d ws resolve-deps
sed -i 's/"B"/"B2"/' ws/lakefile.lean
snap e0
test_cmd sh -c '"$LAKE" -d ws usage-config > rec3.json'
snap e1
test_cmd diff "$S/e0" "$S/e1"
test_cmd_out '"weak.lib":"B2"' cat rec3.json
sed -i 's/"B2"/"B"/' ws/lakefile.lean

echo "# TEST: -K options are recorded"
test_cmd sh -c '"$LAKE" -d ws -K foo=bar usage-config > rec4.json'
test_cmd_out '"lakeOptions":{"foo":"bar"}' cat rec4.json

echo "# TEST: a missing package is refused, and nothing is written"
mv ws/dep dep.gone
snap f0
test_fails -d ws usage-config
snap f1
test_cmd diff "$S/f0" "$S/f1"
mv dep.gone ws/dep

echo "# TEST: the owner's server options are Lake's setup options for the module"
test_cmd sh -c '"$LAKE" -d ws usage-config > rec.json'
for m in A.Shadow A.Foo; do
  f="$(echo "$m" | tr . /).lean"
  test_cmd sh -c "cd ws && \"\$LAKE\" setup-file $f > ../setup-$m.json"
  test_cmd python3 check.py parity rec.json "$m" "setup-$m.json"
done
# control: the parity check fails on another module's setup
test_cmd_fails python3 check.py parity rec.json A.Shadow setup-A.Foo.json

cd ..
rm -rf work produced.out
