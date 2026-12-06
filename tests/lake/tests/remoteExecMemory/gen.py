#!/usr/bin/env python3
"""gen.py DIR N [--chain --decls D]: writes in DIR a package of N modules `Mx.M0` to `Mx.M<N-1>`, with a lakefile
whose library `Mx` builds them all (`globs`).

Without `--chain`, the modules are independent, each `def m<i> := <i>` (as ../remoteExec/measure-lend.sh writes them).
With `--chain --decls D`, `Mx.M<i>` imports `Mx.M<i-1>` (for i > 0) and declares D constants `m<i>_<j>`, each defined
as `m<i-1>_<j>`, its predecessor's constant of the same j: every module uses all D constants of its predecessor, and
its import closure is every module before it. The constants are `noncomputable`, so that Lean compiles no code for
them: each is a kernel constant of its module's usage records, and the package's outputs stay small.

There is no root module that imports the others, and a module's text depends on its index (and D) alone, so every
module of a package of N1 < N2 modules is one of the N2 package's, byte for byte, with the same imports, and has the
same service action: a build of the N2 package fills the fake's action cache for both.
"""
import argparse, os, sys


def module_text(i, chain, decls):
    """The text of module `Mx.M<i>`."""
    if not chain:
        return f"def m{i} := {i}\n"
    lines = [f"import Mx.M{i - 1}"] if i > 0 else []
    for j in range(decls):
        lines.append(f"noncomputable def m{i}_{j} : Nat := " + (f"m{i - 1}_{j}" if i > 0 else f"{j}"))
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(prog=sys.argv[0])
    parser.add_argument("dir")
    parser.add_argument("n", type=int)
    parser.add_argument("--chain", action="store_true", help="each module imports its predecessor")
    parser.add_argument("--decls", type=int, help="constants per module of a chain (D)")
    args = parser.parse_args()
    if args.chain != (args.decls is not None):
        parser.error("--chain and --decls go together")
    if args.chain and args.decls < 1:
        parser.error("--decls must be at least 1")
    os.makedirs(os.path.join(args.dir, "Mx"), exist_ok=True)
    with open(os.path.join(args.dir, "lakefile.toml"), "w") as f:
        f.write('name = "mx"\n\n[[lean_lib]]\nname = "Mx"\nglobs = ["Mx.+"]\n')
    for i in range(args.n):
        with open(os.path.join(args.dir, "Mx", f"M{i}.lean"), "w") as f:
            f.write(module_text(i, args.chain, args.decls))
    return 0


if __name__ == "__main__":
    sys.exit(main())
