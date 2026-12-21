#!/usr/bin/env bash
# A usage-cutoff record of this format version that holds a key this Lake does not read (a kind of read that a newer
# writer added without a new version) is unknown, as a record of another version is: the module compiles, with no
# warning. Each case rewrites one record with the extra key, then changes UKA in a way that the module does not read,
# which keeps the module while its records are known:
#   usage     UKB's `.usage`, with UKB's key pointed at the new bytes (`usage`: the first 128 bits of their SHA-256)
#   usekey    UKB's `.usekey`, at its top level
#   importer  UKB's `.usekey`, in its `importer` object (the fields of the `.usage` that importers read)
#   view      UKS's `.usage`, which UKN's check reads as the view of its module-system import
# Control: the same rewrites with no extra key keep UKB and UKN.
source ../common.sh
./clean.sh
copy_to_work lakefile.toml
unset LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
LIB=.lake/build/lib/lean/Test
EXTRA='"readFutureKind":[],'

rewrite_usage() {  # rewrite_usage EXTRA: UKB's `.usage` with EXTRA after its `{`, and its key pointed at the new bytes
  usepack_part $LIB/UKB.usepack u | sed -e "s/^{/{$1/" > UKB.usage.tmp
  local d
  d=$(sha256sum UKB.usage.tmp | cut -c1-32)
  usepack_part $LIB/UKB.usepack k | sed -e "s/\"usage\":\"[0-9a-f]*\"/\"usage\":\"$d\"/" > UKB.usekey.tmp
  test_cmd usepack_set $LIB/UKB.usepack u UKB.usage.tmp
  test_cmd usepack_set $LIB/UKB.usepack k UKB.usekey.tmp
  test_cmd_out "\"usage\":\"$d\"" usepack_part $LIB/UKB.usepack k
}
rewrite_key() {  # rewrite_key SED: UKB's `.usekey` rewritten by SED
  usepack_part $LIB/UKB.usepack k | sed -e "$1" > UKB.usekey.tmp
  test_cmd usepack_set $LIB/UKB.usepack k UKB.usekey.tmp
}
rewrite_view() {  # rewrite_view EXTRA: UKS's `.usage` with EXTRA after its `{`
  usepack_part $LIB/UKS.usepack u | sed -e "s/^{/{$1/" > UKS.usage.tmp
  test_cmd usepack_set $LIB/UKS.usepack u UKS.usage.tmp
}
n=0
edit_uka() {  # a change to UKA that neither UKB nor UKN reads
  n=$((n + 1))
  printf 'def uka := 1\ndef ukaUnused := %s\n' "$n" > Test/UKA.lean
}
compiled() {  # the last build compiled MOD, and UKA, which it changed
  match_text "Built Test.UKA" produced.out
  match_text "Built $1" produced.out
  no_match_text "Replayed $1" produced.out
}

mkdir -p Test
edit_uka
printf 'import Test.UKA\ndef ukb := uka + 1\n' > Test/UKB.lean
printf 'module\npublic def uks : Nat := 1\n' > Test/UKS.lean
printf 'import Test.UKS\nimport Test.UKA\ndef ukn := uks + uka\n' > Test/UKN.lean
test_run build Test.UKB Test.UKN
test_cmd usepack_has $LIB/UKB.usepack k
test_cmd usepack_has $LIB/UKS.usepack u

# control
rewrite_usage ''
rewrite_key 's/^{/{/'
rewrite_view ''
edit_uka
test_not_out "warning" build -v Test.UKB Test.UKN
match_text "Built Test.UKA" produced.out
match_text "Replayed Test.UKB" produced.out
match_text "Replayed Test.UKN" produced.out

# case usage
rewrite_usage "$EXTRA"
test_cmd_out "{$EXTRA" usepack_part $LIB/UKB.usepack u
edit_uka
test_not_out "warning" build -v Test.UKB
compiled Test.UKB

# case usekey
rewrite_key "s/^{/{$EXTRA/"
test_cmd_out "{$EXTRA" usepack_part $LIB/UKB.usepack k
edit_uka
test_not_out "warning" build -v Test.UKB
compiled Test.UKB

# case importer
rewrite_key "s/\"importer\":{/\"importer\":{$EXTRA/"
test_cmd_out "\"importer\":{$EXTRA" usepack_part $LIB/UKB.usepack k
edit_uka
test_not_out "warning" build -v Test.UKB
compiled Test.UKB

# case view
rewrite_view "$EXTRA"
test_cmd_out "{$EXTRA" usepack_part $LIB/UKS.usepack u
edit_uka
test_not_out "warning" build -v Test.UKN
compiled Test.UKN
