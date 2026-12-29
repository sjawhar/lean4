#!/usr/bin/python3 -I
"""mkfixtures.py DIR: writes the store-race fixtures (plain TOML Lake projects) under DIR.

diamond    one library, Base <- M1..M10 <- Top, and a program importing Top
twolibs    libraries Shared, A and B (A and B import Shared's modules), a program importing A and B
precompile one library with precompileModules = true, Base <- M1..M6 <- Top
needsdyn   libraries L1 and L2 that both name `+S.Core:dynlib` in `needs`, library S
"""
import os, sys

root = sys.argv[1]


def mod(path, imports, body_name):
    lines = [f"import {i}" for i in imports]
    lines += [
        "",
        f"def {body_name} (n : Nat) : Nat := (List.range (n + 40)).foldl (· + ·) 0",
        f"theorem {body_name}_ok : {body_name} 0 = {body_name} 0 := rfl",
        f"def {body_name}_tbl : List Nat := (List.range 200).map {body_name}",
        "",
    ]
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write("\n".join(lines))


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


# diamond
d = os.path.join(root, "diamond")
mod(f"{d}/D/Base.lean", [], "base")
mids = [f"D.M{i}" for i in range(1, 11)]
for i in range(1, 11):
    mod(f"{d}/D/M{i}.lean", ["D.Base"], f"m{i}")
mod(f"{d}/D/Top.lean", mids, "top")
mod(f"{d}/Main.lean", ["D.Top"], "mainAux")
with open(f"{d}/Main.lean", "a") as f:
    f.write("def main : IO Unit := IO.println (top 1)\n")
write(f"{d}/lakefile.toml", """name = "diamond"
defaultTargets = ["D"]

[[lean_lib]]
name = "D"
globs = ["D.*"]
defaultFacets = ["leanArts", "shared"]
""")

# twolibs
t = os.path.join(root, "twolibs")
mod(f"{t}/Shared/Core.lean", [], "core")
mod(f"{t}/Shared/Util.lean", ["Shared.Core"], "util")
mod(f"{t}/A/X.lean", ["Shared.Util"], "ax")
mod(f"{t}/A/Y.lean", ["Shared.Core", "A.X"], "ay")
mod(f"{t}/B/X.lean", ["Shared.Util"], "bx")
mod(f"{t}/B/Y.lean", ["Shared.Core", "B.X"], "by_")
mod(f"{t}/Main.lean", ["A.Y", "B.Y"], "mainAux")
with open(f"{t}/Main.lean", "a") as f:
    f.write("def main : IO Unit := IO.println (ay 1 + by_ 1)\n")
write(f"{t}/lakefile.toml", """name = "twolibs"
defaultTargets = ["Shared", "A", "B"]

[[lean_lib]]
name = "Shared"
globs = ["Shared.*"]
defaultFacets = ["leanArts", "static", "shared"]

[[lean_lib]]
name = "A"
globs = ["A.*"]
defaultFacets = ["leanArts", "static", "shared"]

[[lean_lib]]
name = "B"
globs = ["B.*"]
defaultFacets = ["leanArts", "static", "shared"]
""")

# precompile
p = os.path.join(root, "precompile")
mod(f"{p}/P/Base.lean", [], "pbase")
pm = [f"P.M{i}" for i in range(1, 7)]
for i in range(1, 7):
    mod(f"{p}/P/M{i}.lean", ["P.Base"], f"pm{i}")
mod(f"{p}/P/Top.lean", pm, "ptop")
write(f"{p}/lakefile.toml", """name = "precompile"
defaultTargets = ["P"]

[[lean_lib]]
name = "P"
globs = ["P.*"]
precompileModules = true
""")

# needsdyn
n = os.path.join(root, "needsdyn")
mod(f"{n}/S/Core.lean", [], "score")
mod(f"{n}/L1/A.lean", [], "l1a")
mod(f"{n}/L2/A.lean", [], "l2a")
write(f"{n}/lakefile.toml", """name = "needsdyn"
defaultTargets = ["L1", "L2"]
[[lean_lib]]
name = "S"
globs = ["S.*"]

[[lean_lib]]
name = "L1"
globs = ["L1.*"]
needs = ["+S.Core:dynlib"]

[[lean_lib]]
name = "L2"
globs = ["L2.*"]
needs = ["+S.Core:dynlib"]
""")
# each library's root module imports its modules (TOML `roots` defaults to the library's name)
for proj, libs in {"diamond": ["D"], "twolibs": ["Shared", "A", "B"], "precompile": ["P"],
                   "needsdyn": ["S", "L1", "L2"]}.items():
    for lib in libs:
        d0 = os.path.join(root, proj, lib)
        mods = sorted(f"{lib}.{f[:-5]}" for f in os.listdir(d0) if f.endswith(".lean"))
        write(os.path.join(root, proj, f"{lib}.lean"), "".join(f"import {m}\n" for m in mods))

print("fixtures in", root)
