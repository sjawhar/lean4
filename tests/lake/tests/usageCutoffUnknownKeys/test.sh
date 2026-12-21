#!/usr/bin/env bash
# A usage-cutoff record of this format version that holds a key this Lake does not read (a kind of read that a newer
# writer added without a new version) is unknown, as a record of another version is: the module compiles, with no
# warning. Each case rewrites one record with the extra key, then changes an import in a way that the module does not
# read, which keeps the module while its records are known:
#   usage     UKB's `.usage`, with UKB's key pointed at the new bytes (`usage`: the first 128 bits of their SHA-256)
#   usekey    UKB's `.usekey`, at its top level
#   importer  UKB's `.usekey`, in its `importer` object (the fields of the `.usage` that importers read)
#   exported  UKP's `.usage`, in its `exported` object (the view of a `module` file for importers that load only its
#             exported level), with UKP's key pointed at the new bytes
#   view      UKS's `.usekey`, in its `importer` object, which UKN's check reads as the view of its module-system import:
#             UKN is not a module, so it loads UKS's private part
#   viewE     UKS's `.usekey`, in its `importerE` object, which UKP's check reads: UKP is a module that imports UKS at
#             its exported level
# Control: the same rewrites with no extra key keep UKB, UKN and UKP, each by a decision of the cutoff (its trace
# changed).
source ../common.sh
./clean.sh
copy_to_work lakefile.toml
unset LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
LIB=.lake/build/lib/lean/Test
EXTRA='"readFutureKind":[],'
EXTRA_RE='"readFutureKind":\[\],'  # EXTRA as a `sed` pattern

rewrite_usage() {  # rewrite_usage MOD SED: MOD's `.usage` rewritten by SED, and MOD's key pointed at the new bytes
  usepack_part $LIB/$1.usepack u | sed -e "$2" > $1.usage.tmp
  local d
  d=$(sha256sum $1.usage.tmp | cut -c1-32)
  usepack_part $LIB/$1.usepack k | sed -e "s/\"usage\":\"[0-9a-f]*\"/\"usage\":\"$d\"/" > $1.usekey.tmp
  test_cmd usepack_set $LIB/$1.usepack u $1.usage.tmp
  test_cmd usepack_set $LIB/$1.usepack k $1.usekey.tmp
  test_cmd_out "\"usage\":\"$d\"" usepack_part $LIB/$1.usepack k
}
rewrite_key() {  # rewrite_key MOD SED: MOD's `.usekey` rewritten by SED
  usepack_part $LIB/$1.usepack k | sed -e "$2" > $1.usekey.tmp
  test_cmd usepack_set $LIB/$1.usepack k $1.usekey.tmp
}
n=0
edit_uka() {  # a change to UKA that neither UKB nor UKN reads
  n=$((n + 1))
  printf 'def uka := 1\ndef ukaUnused := %s\n' "$n" > Test/UKA.lean
}
edit_ukm() {  # a change to UKM's `.olean` that UKP does not read: the body of an exposed definition
  n=$((n + 1))
  printf 'module\npublic def ukm : Nat := 1\n@[expose] public def ukmUnused : Nat := %s\n' "$n" > Test/UKM.lean
}
compiled() {  # compiled CHANGED MOD: the last build compiled MOD, and CHANGED, the import the case changed
  match_text "Built $1" produced.out
  match_text "Built $2" produced.out
  no_match_text "Replayed $2" produced.out
}

mkdir -p Test
edit_uka
edit_ukm
printf 'import Test.UKA\ndef ukb := uka + 1\n' > Test/UKB.lean
printf 'module\npublic def uks : Nat := 1\n' > Test/UKS.lean
printf 'import Test.UKS\nimport Test.UKA\ndef ukn := uks + uka\n' > Test/UKN.lean
printf 'module\npublic import Test.UKS\npublic import Test.UKM\npublic def ukp : Nat := uks + ukm\n' > Test/UKP.lean
test_run build Test.UKB Test.UKN Test.UKP
test_cmd usepack_has $LIB/UKB.usepack k
test_cmd usepack_has $LIB/UKS.usepack k
test_cmd usepack_has $LIB/UKP.usepack k
test_cmd_out '"importerE":{' usepack_part $LIB/UKS.usepack k
test_cmd_out '"exported":{' usepack_part $LIB/UKP.usepack u

# control
rewrite_usage UKB 's/^{/{/'
rewrite_key UKB 's/^{/{/'
rewrite_usage UKP 's/"exported":{/"exported":{/'
rewrite_key UKS 's/^{/{/'
edit_uka
edit_ukm
LAKE_USAGE_CUTOFF_TRACE=1 test_not_out "warning" build -v Test.UKB Test.UKN Test.UKP
match_text "Built Test.UKA" produced.out
match_text "Built Test.UKM" produced.out
for m in UKB UKN UKP; do
  match_text "Replayed Test.$m" produced.out
  match_text "usage cutoff: decision Test.$m: upToDate" produced.out
done

# case usage
rewrite_usage UKB "s/^{/{$EXTRA/"
test_cmd_out "{$EXTRA" usepack_part $LIB/UKB.usepack u
edit_uka
test_not_out "warning" build -v Test.UKB
compiled Test.UKA Test.UKB

# case usekey
rewrite_key UKB "s/^{/{$EXTRA/"
test_cmd_out "{$EXTRA" usepack_part $LIB/UKB.usepack k
edit_uka
test_not_out "warning" build -v Test.UKB
compiled Test.UKA Test.UKB

# case importer
rewrite_key UKB "s/\"importer\":{/\"importer\":{$EXTRA/"
test_cmd_out "\"importer\":{$EXTRA" usepack_part $LIB/UKB.usepack k
edit_uka
test_not_out "warning" build -v Test.UKB
compiled Test.UKA Test.UKB

# case exported
rewrite_usage UKP "s/\"exported\":{/\"exported\":{$EXTRA/"
test_cmd_out "\"exported\":{$EXTRA" usepack_part $LIB/UKP.usepack u
edit_ukm
test_not_out "warning" build -v Test.UKP
compiled Test.UKM Test.UKP

# case view
rewrite_key UKS "s/\"importer\":{/\"importer\":{$EXTRA/"
test_cmd_out "\"importer\":{$EXTRA" usepack_part $LIB/UKS.usepack k
edit_uka
test_not_out "warning" build -v Test.UKN
compiled Test.UKA Test.UKN

# case viewE
rewrite_key UKS "s/\"importer\":{$EXTRA_RE/\"importer\":{/; s/\"importerE\":{/\"importerE\":{$EXTRA/"
test_cmd_out "\"importerE\":{$EXTRA" usepack_part $LIB/UKS.usepack k
no_match_text "\"importer\":{$EXTRA" UKS.usekey.tmp
edit_ukm
test_not_out "warning" build -v Test.UKP
compiled Test.UKM Test.UKP
