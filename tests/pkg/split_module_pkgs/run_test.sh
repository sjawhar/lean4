# Split modules of package `client` (see there): `Client.Use` calls non-public helpers of a split
# module of package `dep`, which `leanir` names as `dep`'s C file defines them, and `Client.InitOrder`
# has initializers that native initialization must run in declaration order. The executable runs both.
./clean.sh
LEAN_ABORT_ON_PANIC=1 lake build client
grep -Eq 'lp_dep_[A-Za-z0-9_]*helperD\(' .lake/build/ir/Client/Use.c
grep -q 'dep_helper_e(' .lake/build/ir/Client/Use.c
grep -q 'lean_nat_log2(' .lake/build/ir/Client/Use.c
capture ./.lake/build/bin/client
printf '3\n[1, 2]\n' > "$CAPTURED.out.expected"
check_out_file
./clean.sh
