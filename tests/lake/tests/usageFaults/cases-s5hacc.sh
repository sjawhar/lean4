#!/usr/bin/env bash
# S5h's acceptance cases (S5hAccept; run by `harness.sh` through `s5hacc/test.sh`, beside `cases-s5h.sh`, whose helpers
# they use): reads that S5h's `sig` must not hide, and a twin that tells whether S5h's sealed-access control isolates
# the sealed reader.
s5hacc_cases="sa_print sa_eval sa_eval_fn sa_absent sa_class sa_priv_twin2 sa_qtrace_field"

# A proof-only edit upstream, read by `#print`, which prints the proof: B compiles (the proof is no statement).
sa_print_s0() { SG_B='#print tA' SG_C='theorem tC : True := trivial' sg_files "$sg_thm"; }
sa_print_s1() { sg_a 'theorem tA : 2 + 2 = 4 := by decide'; }
sa_print_check() { uf_expect T.B compile question '^const T\.tA (exact|value)( |$)'; }
sa_print_obs=T.B

# A body edit upstream, run by `#eval`: the declaration `#eval` elaborates names `myK` (S5h moved such names from
# `semantic` to `sig`), and the interpreter runs `myK`'s code: B compiles and prints 4.
sa_eval_s0() { SG_B='#eval myK' SG_C='theorem tC : True := trivial' sg_files "$sg_def0"; }
sa_eval_s1() { sg_a "$sg_def1"; }
sa_eval_check() { uf_expect T.B compile; }
sa_eval_obs=T.B

# The same for a function: B runs `fn 1`, A's body of `fn` changes.
sa_eval_fn_s0() { SG_B='#eval fn 1' SG_C='theorem tC : True := trivial' sg_files 'def fn (n : Nat) : Nat := n + 3'; }
sa_eval_fn_s1() { sg_a 'def fn (n : Nat) : Nat := n + 4'; }
sa_eval_fn_check() { uf_expect T.B compile; }
sa_eval_fn_obs=T.B

# A name absent from the closure, asked for its statement through the public `findConstSig?`: A declares it in state
# 1, so the absent answer changes and K compiles on the name's statement, and logs `true`.
sa_absent_s0() {
  sg_k_files $'run_cmd do\n  logInfo m!"{((← getEnv).findConstSig? `T.newC).isSome}"'
}
sa_absent_s1() { sg_a "$sg_def0" 'def newC : Nat := 1'; }
sa_absent_check() { uf_expect T.K compile question '^const T\.newC sig( |$)'; }
sa_absent_obs=T.K

# A structure becomes a class with the same fields: the class extension gains an own entry for `S`, which `isClass`
# reads through `sig` (Class.lean:82): K compiles on the statement of `S`, and logs `true`.
sa_class_k=$'run_cmd do\n  logInfo m!"{isClass (← getEnv) `T.S}"'
sa_class_s0() { uf_lib; sg_a 'structure S where' '  x : Nat'; sg_k "$sa_class_k"; uf_w T.lean 'import T.K'; }
sa_class_s1() { sg_a 'class S where' '  x : Nat'; }
sa_class_check() { uf_expect T.K compile question '^const T\.S sig( |$)'; }
sa_class_obs=T.K

# Twin of `sg_priv` that changes only the reader `K` runs by a name built at run time: the public `findAsync?`, which
# records the read whole (`exact`) and is no sealed reader. K must compile on `myK`'s whole read, not as sealed: if K
# came out `uncacheable:sealed` here, the seal in `sg_priv` would come from the skeleton (`evalConst`, the
# `AsyncConstantInfo` it takes apart), not from `findAsyncSig?`.
sa_priv_twin2_k='def T.findAsyncName : Name := `Lean ++ `Environment ++ `findAsync?
run_cmd do
  let f ← unsafe evalConst (Environment → Name → Bool → Option AsyncConstantInfo) T.findAsyncName
  match f (← getEnv) `T.myK false with
  | some c => logInfo m!"{c.toConstantInfo.value!}"
  | none => logInfo "none"'
sa_priv_twin2_s0() { sg_k_files "$sa_priv_twin2_k"; }
sa_priv_twin2_s1() { sg_a "$sg_def1"; }
sa_priv_twin2_check() { uf_expect T.K compile question '^const T\.myK (exact|semantic|value)( |$)'; }
sa_priv_twin2_obs=T.K

# Fail-closed (Global constraints, with the parent's ruling: an unknown field of a known kind is `store-unreadable`):
# B's stored trace gets field tag 9 on its first `const T.tA` question, the question table's SHA-256 written again, and
# the trace's entry and index rewritten to the planted blob (the store checks each blob's SHA-256). J joins, so B is
# decided: B compiles on `store-unreadable`, and the build log names `unknown field 9`.
sa_qtrace_field_s0() {
  jr_package; uf_w T/A.lean 'namespace T' "$sg_thm" 'end T'; jr_x ''
  printf 'import T.X\ntheorem tB : 2 + 2 = 4 := T.tA\ndef b0 : Nat := x0\n' > T/B.lean; jr_c
}
sa_qtrace_field_s1() { sa_plant_field T.B T.tA 9 && jr_join 'def jPlain : Nat := 1'; }
sa_qtrace_field_check() {
  uf_expect T.B compile store-unreadable
  if grep -qF 'unknown field 9' "$UF_OUT.1.log"; then echo "LOG ok: build 1 names unknown field 9"
  else uf_fail "build 1's log does not name unknown field 9"; grep -E 'T\.B|store-unreadable' "$UF_OUT.1.log" || true; fi
}

# sa_plant_field MODULE NAME TAG: every entry of MODULE in the local store names, in place of its trace, the trace with
# field tag TAG on its first `const NAME` question (`qtraceplant.lean`); the entry blob and the index line move to the
# new SHA-256s.
sa_plant_field() {
  python3 - "$UF_STORE" "$1" "$2" "$3" "$uf_here/qtraceplant.lean" <<'EOF'
import hashlib, json, os, subprocess, sys
store, module, name, tag, tool = sys.argv[1:6]
sys.path.insert(0, os.path.dirname(tool))
import uftool
found, blobs = uftool.entries_of(store, module)
cas = os.path.join(store, "cas")
def put(data):
    h = hashlib.sha256(data).hexdigest()
    with open(os.path.join(cas, h), "wb") as f:
        f.write(data)
    return h
idx = os.path.join(store, "idx")
moved = 0
for entry_name, e in found:
    trace = e["trace"]
    src = blobs.get(trace)
    if src is None:
        print(f"UNKNOWN: entry {entry_name} names trace {trace}, which is no blob"); sys.exit(1)
    out = src + ".planted"
    r = subprocess.run(["lean", "--run", tool, src, out, name, tag], capture_output=True, text=True)
    print(r.stdout + r.stderr, end="")
    if r.returncode != 0:
        sys.exit(1)
    with open(out, "rb") as f:
        new_trace = put(f.read())
    os.remove(out)
    with open(blobs[entry_name], "rb") as f:
        raw = f.read()
    if raw.count(trace.encode()) != 1:
        print(f"UNKNOWN: entry {entry_name} names trace {trace} {raw.count(trace.encode())} times"); sys.exit(1)
    new_entry = put(raw.replace(trace.encode(), new_trace.encode()))
    for f in os.listdir(idx):
        p = os.path.join(idx, f)
        with open(p, "rb") as fh:
            text = fh.read()
        if entry_name.encode() in text:
            with open(p, "wb") as fh:
                fh.write(text.replace(entry_name.encode(), new_entry.encode()))
            moved += 1
    print(f"entry {entry_name} -> {new_entry}, trace {trace} -> {new_trace}")
if moved == 0:
    print(f"UNKNOWN: no index names an entry of {module}"); sys.exit(1)
EOF
}
