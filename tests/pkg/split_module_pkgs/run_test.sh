# A split module of package `client` whose `meta` code calls non-public helpers of a split module of
# package `dep` (`Client.Use`, see there): `leanir` names them as `dep`'s C file defines them, with the
# package prefix, the `@[export]` name and the `@[extern]` name, which linking the executable checks.
./clean.sh
LEAN_ABORT_ON_PANIC=1 lake build client
grep -Eq 'lp_dep_[A-Za-z0-9_]*helperD\(' .lake/build/ir/Client/Use.c
grep -q 'dep_helper_e(' .lake/build/ir/Client/Use.c
grep -q 'lean_nat_log2(' .lake/build/ir/Client/Use.c
capture ./.lake/build/bin/client
check_out_contains "7"
./clean.sh
