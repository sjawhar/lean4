#!/usr/bin/env python3
"""gen.py DIR N [--fan]: writes in DIR a package of N modules `Mx.M0` to `Mx.M<N-1>`, with a lakefile whose library
`Mx` builds them all (`globs`).

Without `--fan`, the modules are independent, each `def m<i> := <i>` (as ../remoteExec/measure-lend.sh writes them).
With `--fan`, `Mx.M0` is `def m0 := 0` and every other module imports it and is `def m<i> := <i>`: all of them become
ready together when `Mx.M0` is built.

No module imports all the others, and a module's text depends on its index (and the layout) alone, so every
module of a package of N1 < N2 modules is one of the N2 package's, byte for byte, with the same imports, and has the
same service action: a build of the N2 package fills the fake's action cache for both.
"""
import argparse, os, sys


def module_text(i, fan):
    """The text of module `Mx.M<i>`."""
    if fan:
        return ("import Mx.M0\n" if i > 0 else "") + f"def m{i} := {i}\n"
    return f"def m{i} := {i}\n"


def main():
    parser = argparse.ArgumentParser(prog=sys.argv[0])
    parser.add_argument("dir")
    parser.add_argument("n", type=int)
    parser.add_argument("--fan", action="store_true", help="each module but the first imports the first")
    args = parser.parse_args()
    os.makedirs(os.path.join(args.dir, "Mx"), exist_ok=True)
    with open(os.path.join(args.dir, "lakefile.toml"), "w") as f:
        f.write('name = "mx"\n\n[[lean_lib]]\nname = "Mx"\nglobs = ["Mx.+"]\n')
    for i in range(args.n):
        with open(os.path.join(args.dir, "Mx", f"M{i}.lean"), "w") as f:
            f.write(module_text(i, args.fan))
    return 0


if __name__ == "__main__":
    sys.exit(main())
