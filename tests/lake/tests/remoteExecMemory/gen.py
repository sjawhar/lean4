#!/usr/bin/env python3
"""gen.py DIR N: writes in DIR a package of N independent modules `Mx.M0` to `Mx.M<N-1>`, each `def m<i> := <i>`
(as ../remoteExec/measure-lend.sh writes them), with a lakefile whose library `Mx` builds them all (`globs`).

There is no root module that imports the others, so every module of a package of N1 < N2 modules is one of the N2
package's, byte for byte, and has the same service action: a build of the N2 package fills the fake's action cache for
both.
"""
import os, sys


def main():
    if len(sys.argv) != 3:
        sys.stderr.write(f"usage: {sys.argv[0]} DIR N\n")
        return 2
    root, n = sys.argv[1], int(sys.argv[2])
    os.makedirs(os.path.join(root, "Mx"), exist_ok=True)
    with open(os.path.join(root, "lakefile.toml"), "w") as f:
        f.write('name = "mx"\n\n[[lean_lib]]\nname = "Mx"\nglobs = ["Mx.+"]\n')
    for i in range(n):
        with open(os.path.join(root, "Mx", f"M{i}.lean"), "w") as f:
            f.write(f"def m{i} := {i}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
