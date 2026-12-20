# Split modules of package `client` (see there) that use a split module of package `dep`, whose private
# file defines the helpers: `Client.Use` sees only `dep`'s exported code and calls its wrappers,
# `Client.UseAll` (`import all`) inlines them and calls the helpers, which `leanir` names as `dep`'s C
# file defines them, and `Client.InitOrder` has initializers that native initialization must run in
# declaration order. `Client.Inl` also inlines code that matches on a private inductive type of
# `Dep.Helper`'s private file, and `Client.Values` has a deferred value read from a private value that
# native initialization must initialize first, and a deferred value read from a named initialized value
# whose initializer reads a private value. `Client.InitRec`'s first initializer needs a recursive pair
# of functions and must still run before its second. The executable runs them.
./clean.sh
LEAN_ABORT_ON_PANIC=1 lake build client
grep -q 'lp_dep_wrapD(' .lake/build/ir/Client/Use.c
if grep -Eq 'helperD|dep_helper_e|log2' .lake/build/ir/Client/Use.c; then
  fail "Client.Use calls a private helper of Dep.Helper"
fi
grep -Eq 'lp_dep_[A-Za-z0-9_]*helperD\(' .lake/build/ir/Client/UseAll.c
grep -q 'dep_helper_e(' .lake/build/ir/Client/UseAll.c
grep -q 'lean_nat_log2(' .lake/build/ir/Client/UseAll.c
grep -q 'dep_helper_e(' .lake/build/ir/Client/Inl.c
grep -q 'lean_nat_log2(' .lake/build/ir/Client/Inl.c
capture ./.lake/build/bin/client
printf '3\n4\n5\n12\n11\n100\n99\n50\n49\n[1, 2]\n[1, 3]\n' > "$CAPTURED.out.expected"
check_out_file
./clean.sh
