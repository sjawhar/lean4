import Lake

/-!
LINUX-3839: the package that `test.sh` generates in `work/`, whose no-change builds it times. Its library `H` has `L`
layers of `W` modules; each module of layer `l > 0` imports `F` modules of layer `l - 1`, and the root `H` imports the
top layer, so the modules near the top sit over deep finished import closures. Only Lake's own module facets run: no
target here waits on another key's job or reads a build store snapshot, so the build makes no join.
-/

open Lake DSL

package storeOnceHolds

@[default_target]
lean_lib H
