# The imported module whose IR the interpreter runs, compiled by the `lean` under test with `--usage`, so that its
# `.olean` carries the digests a `.usage` `used` row needs.
rm -rf moduleUsageInterpHits.lean.dir
mkdir moduleUsageInterpHits.lean.dir
printf '@[noinline] def helper (n : Nat) : Nat := n + 5\ndef outer (n : Nat) : Nat := helper n * 2\n' \
  > moduleUsageInterpHits.lean.dir/InterpProducer.lean
lean --root=moduleUsageInterpHits.lean.dir moduleUsageInterpHits.lean.dir/InterpProducer.lean \
  -o moduleUsageInterpHits.lean.dir/InterpProducer.olean \
  --usage=moduleUsageInterpHits.lean.dir/InterpProducer.usage \
  || fail "failed to compile InterpProducer"
export LEAN_PATH="$PWD/moduleUsageInterpHits.lean.dir"
