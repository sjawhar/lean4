#!/usr/bin/env python3
"""Lake's reclient tools (`bootstrap`, `rewrapper`, `remotetool`) in front of the worker of
`../remoteExec/fake_lean_remote.py`: this Lake starts these three programs and reads no LAKE_REMOTE_EXEC_CLIENT.

  client.py --install DIR   puts the three programs in DIR (links to this file) and the launcher beside them
  client.py --self-test     checks the request that a `rewrapper` call becomes and the row that a download logs

The worker's log (FAKE_LOG) takes a `run` row for each action, with the `mnemonic` that Lake's request held, a `hello`
row for Lake's toolchain probe, and a `materialize` row for each download, whose `path` is the file that Lake renames
the download onto.

SERVICE_SKEW: a file. While it exists, every action runs with `PROMOTED_REPLAY_SIDE=service`, a variable that Lake does
not send: a worker on which the same action gives other bytes.
"""
import json, os, re, shutil, sys, tempfile, time
from pathlib import Path


def flags_and_command(args):
    end = args.index("--") if "--" in args else len(args)
    return dict(a.removeprefix("--").partition("=")[::2] for a in args[:end]), args[end + 1:]


def worker_path(path):
    if path == "w": return ""
    if not path.startswith("w/"): raise ValueError(f"not a path of the action's root: {path!r}")
    return path[2:]


def names(flags, key):
    return [p for p in flags.get(key, "").split(",") if p]


def virtual_input(line):
    """A row of `--virtual_inputs_list_paths` as the request takes it. Reproxy makes the file executable only when the row
    has a `filemode` (octal) with the owner's execute bit (reclient `internal/pkg/reproxy/action.go`), so a row without
    one, as Lake writes them, is a file that is not executable."""
    entry = dict(pair.split("=", 1) for pair in line.split(","))
    mode = int(entry.get("filemode", "0"), 8)
    return {"rel": worker_path(entry["path"]), "digest": entry["digest"], "executable": mode & 0o100 != 0}


# The `mnemonic` of a request by the suffix of its target, which `rewrapper` carries as `--command_id`. Lake sends a
# `mnemonic` to the service (`Build/Module.lean` `LeanModule`, `Build/RemoteExec.lean` `NativeKind.mnemonic`), but
# reproxy has no flag for it, so Lake's reclient route sends only the target. Each kind of action names its target
# after its kind, so the suffix gives the mnemonic back: a module's target is its name, with no `:`
# (`Build/Module.lean:4146`), and a native action's ends with its facet (`NativeAction.target`,
# `Build/RemoteExec.lean:955-957`). `LakeHash` for a `<module>:hashes` target is the pre-cutover contract, not a
# guess: `heldHashRequest` sent `("mnemonic", "LakeHash")` beside that target at `7cea6b308e^`
# `Build/RemoteExec.lean:2215`, and lost the field, not the target, in the cutover.
MNEMONICS = {"hashes": "LakeHash", "c.o.export": "CCompile", "c.o.noexport": "CCompile",
             "dynlib": "LinkShared", "shared": "LinkSharedLibrary"}


def mnemonic(target, argv):
    """The request's `mnemonic`, or None for the toolchain probe, which is no action of a module (`RemoteExec.probe`
    sends the target `verify Lean toolchain`)."""
    if argv[1:] == ["--githash"]: return None
    _, sep, suffix = target.rpartition(":")
    if not sep: return "LeanModule"
    if suffix not in MNEMONICS: raise ValueError(f"no mnemonic for the target {target!r}")
    return MNEMONICS[suffix]


def request(flags, argv):
    root, inputs = Path(flags["exec_root"]), []
    for path in Path(flags["input_list_paths"]).read_text().splitlines() + names(flags, "inputs"):
        if not (root / path).is_dir(): inputs.append({"rel": worker_path(path), "path": str(root / path)})
    for line in Path(flags["virtual_inputs_list_paths"]).read_text().splitlines():
        inputs.append(virtual_input(line))
    env = {name: os.environ[name] for name in names(flags, "env_var_allowlist")}
    if os.path.exists(os.environ.get("SERVICE_SKEW", "")): env["PROMOTED_REPLAY_SIDE"] = "service"
    target = flags["command_id"]
    p = {"argv": argv, "env": env, "inputs": inputs, "target": target,
         "outputs": [worker_path(p) for p in names(flags, "output_files")],
         "platform": dict(part.split("=", 1) for part in names(flags, "platform")),
         "timeoutSecs": int(flags["exec_timeout"].removesuffix("s")), "workingDirectory": ""}
    kind = mnemonic(target, argv)
    if kind is not None: p["mnemonic"] = kind
    # Lake adds `skipCacheLookup` only when it is true, and reproxy takes it as `--remote_accept_cache=false`. That
    # flag also carries the session's LAKE_REMOTE_EXEC_SKIP_CACHE (`Util/RemoteExec.lean:211`), which these tests unset.
    if skips_cache(flags): p["skipCacheLookup"] = True
    return p


def skips_cache(flags):
    return flags["remote_accept_cache"] == "false"


def self_test():
    with tempfile.TemporaryDirectory() as d:
        Path(d, "physical").write_text("")
        Path(d, "virtual").write_text("path=w/lib/a.so,digest=ab/3\npath=w/b,digest=cd/4,filemode=0755\n"
                                      "path=w/c,digest=ef/5,filemode=0644\n")
        flags = {"exec_root": d, "input_list_paths": f"{d}/physical", "virtual_inputs_list_paths": f"{d}/virtual",
                 "command_id": "T", "exec_timeout": "60s", "remote_accept_cache": "true"}
        got = request(flags, ["lean"])
        cached = request(dict(flags, command_id="T.A:hashes", remote_accept_cache="false"), ["lean"])
    want = [{"rel": "lib/a.so", "digest": "ab/3", "executable": False},
            {"rel": "b", "digest": "cd/4", "executable": True}, {"rel": "c", "digest": "ef/5", "executable": False}]
    if got["inputs"] != want: sys.exit(f"client.py self-test: the virtual inputs became {got['inputs']}, want {want}")
    if (got.get("mnemonic"), got.get("skipCacheLookup")) != ("LeanModule", None):
        sys.exit(f"client.py self-test: a module request became {got}")
    if (cached.get("mnemonic"), cached.get("skipCacheLookup")) != ("LakeHash", True):
        sys.exit(f"client.py self-test: a hash request past the cache became {cached}")
    for target, kind in (("T.A", "LeanModule"), ("T.A:hashes", "LakeHash"), ("T.A:c.o.export", "CCompile"),
                         ("T.A:c.o.noexport", "CCompile"), ("T.A:dynlib", "LinkShared"), ("p/L:shared",
                                                                                          "LinkSharedLibrary")):
        if mnemonic(target, ["lean"]) != kind:
            sys.exit(f"client.py self-test: {target} became {mnemonic(target, ['lean'])}, want {kind}")
    if mnemonic("verify Lean toolchain", ["lean", "--githash"]) is not None:
        sys.exit("client.py self-test: the toolchain probe took a mnemonic")
    try:
        mnemonic("T.A:nosuchfacet", ["lean"])
    except ValueError:
        pass
    else:
        sys.exit("client.py self-test: an unknown target suffix took a mnemonic")
    download_self_test()
    print("client.py self-test: pass")
    return 0


def download_self_test():
    """The `materialize` rows of two downloads, a module's `.olean` and a native object, as the checks of the tests read
    them: each names the file that Lake renames the download onto, and restore_check.py's `untouched` and `no-native`
    fail on them. Before the rows named that file, both checks passed on any fetch."""
    remote_exec = Path(__file__).resolve().parents[1] / "remoteExec"
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(remote_exec))
    with tempfile.TemporaryDirectory() as d:
        for knob in [name for name in os.environ if name.startswith("FAKE_")]: del os.environ[knob]
        os.environ.update(FAKE_CAS=f"{d}/cas", FAKE_LOG=f"{d}/olean.log")
        import fake_lean_remote as worker, lazy_check, restore_check
        os.makedirs(worker.CAS)
        tree, build = Path(d, "tree"), Path(d, "tree/.lake/build")
        for log, rel, scratch in (("olean.log", "lib/p/T/A.olean", "lib/lean/T/.r-0"),
                                  ("native.log", "ir/p/T/A.c.o.export", "ir/T/.r-1")):
            blob = Path(d, rel.replace("/", "_"))
            blob.write_text(rel)
            worker.put(str(blob))
            digest = worker.file_digest(str(blob))
            worker.append(worker.CAS + "/output-names.jsonl", {"hash": digest.split("/")[0], "rel": rel})
            (build / scratch).mkdir(parents=True)
            worker.LOG = f"{d}/{log}"
            if download(worker, {"digest": digest, "path": str(build / scratch / "blob")}):
                sys.exit(f"client.py self-test: the download of {rel} failed")
        fetched = [lazy_check.build_relative(f["path"]) for log in ("olean.log", "native.log")
                   for f in lazy_check.materializations(f"{d}/{log}")]
        if fetched != ["lib/lean/T/A.olean", "ir/T/A.c.o.export"]:
            sys.exit(f"client.py self-test: the downloads name {fetched}")
        restore_check.untouched(f"{d}/olean.log", tree, ["T.B"])
        restore_check.no_native(f"{d}/olean.log")
        for check, args in ((restore_check.untouched, (f"{d}/olean.log", tree, ["T.A"])),
                            (restore_check.no_native, (f"{d}/native.log",))):
            try:
                check(*args)
            except AssertionError:
                continue
            sys.exit(f"client.py self-test: {check.__name__} passed on a fetch of the file it guards")
        if fetched_path({"path": f"{build}/lib/lean/T/.r-2/blob"}, None) is not None:
            sys.exit("client.py self-test: a download of a blob that no action named got a name")
        try:
            fetched_path({"path": f"{build}/lib/lean/T/A.olean"}, "lib/p/T/A.olean")
        except ValueError:
            pass
        else:
            sys.exit("client.py self-test: a download to a path other than Lake's scratch file got a name")


def action_log(path, status, completion, result, message=""):
    lines = ["result: {", f"\tstatus: {status}", f"\texit_code: {result.get('exitCode', 0)}",
             f"\tmsg: {json.dumps(message)}", "}", "remote_metadata: {"]
    for key in ("action", "stdoutDigest", "stderrDigest"):
        if result.get(key):
            name = {"action": "action_digest", "stdoutDigest": "stdout_digest", "stderrDigest": "stderr_digest"}[key]
            lines.append(f"\t{name}: {json.dumps(result[key])}")
    for out in result.get("outputs") or []:
        for kind, value in (("digests", json.dumps(out["digest"])), ("is_executable", str(out["executable"]).lower())):
            lines += [f"\toutput_file_{kind}: {{", f"\t\tkey: {json.dumps(out['rel'])}", f"\t\tvalue: {value}", "\t}"]
    Path(path).write_text("\n".join(lines + ["}", f"completion_status: {completion}", ""]))


def rewrapper(worker, flags, argv):
    p, log = request(flags, argv), flags["action_log"]
    if "mnemonic" in p:
        worker.append(worker.LOG, {"method": "run", "params": p, "t": time.time()})
    else:
        # The toolchain probe is the first call of Lake's session, as `hello` was the first request of the removed
        # client's: its row is a `hello`, so that a test sees whether Lake reached the service at all
        worker.append(worker.LOG, {"method": "hello", "params": {"target": p["target"], "argv": argv},
                                   "t": time.time(), "pid": os.getpid()})
    try:
        result = worker.run(p, skips_cache(flags))
    except worker.Err as err:
        code = {"UNAVAILABLE": "Unavailable", "INVALID": "InvalidArgument"}.get(err.error["code"], "Internal")
        lost = " NOT_FOUND " + " ".join(err.error["missing"]) if err.error.get("missing") else ""
        action_log(log, "REMOTE_ERROR", "STATUS_REMOTE_FAILURE", err.error,
                   f"rpc error: code = {code} desc = {err.error['message']}{lost}")
        return 1
    for kind, stream in (("stdout", sys.stdout), ("stderr", sys.stderr)):
        if result.get(kind):
            stream.write(result[kind])
            with tempfile.NamedTemporaryFile(dir=worker.CAS) as blob:
                blob.write(result[kind].encode()); blob.flush(); worker.put(blob.name)
    # The name of each output blob, so that `remotetool` knows which file a download is: Lake downloads to
    # `<dir>/.<root>-<serial>/blob` (Util/Reclient.lean `Reclient.download`), never to the output's own name
    for out in result.get("outputs") or []:
        worker.append(worker.CAS + "/output-names.jsonl", {"hash": out["digest"].split("/")[0], "rel": out["rel"]})
    if result["exitCode"]: action_log(log, "NON_ZERO_EXIT", "STATUS_NON_ZERO_EXIT", result)
    elif result["cached"]: action_log(log, "CACHE_HIT", "STATUS_CACHE_HIT", result)
    else: action_log(log, "SUCCESS", "STATUS_REMOTE_EXECUTION", result)
    return int(bool(result["exitCode"]))


def output_name(worker, digest):
    """The output name that the last action result gave the blob `digest`, or None."""
    names, h = Path(worker.CAS) / "output-names.jsonl", digest.split("/")[0]
    rows = [json.loads(line) for line in names.read_text().splitlines()] if names.exists() else []
    return next((r["rel"] for r in reversed(rows) if r["hash"] == h), None)


def fetched_path(flags, rel):
    """The file that Lake renames this download onto, or None when no action result named the blob.
    `Reclient.download` (Util/Reclient.lean:165-195) downloads to `<dir>/.<root>-<serial>/blob` and renames it onto
    `<dir>/<name>`, the output's own name, which is the last element of its `rel` in the action's input root.
    `remotetool` gets only the scratch path, which names no output, so the `materialize` row takes the file it becomes
    from `rel`, as the removed client's request named it."""
    path = Path(flags["path"])
    if path.name != "blob" or not re.fullmatch(r"\..+-[0-9]+", path.parent.name):
        raise ValueError(f"not the scratch file of a download of Lake's: {path}")
    return str(path.parent.parent / Path(rel).name) if rel else None


def download(worker, flags):
    """`remotetool --operation=download_blob`, with the worker's knobs of a `materialize` applied by the fetched
    file's name (its `rel` in the action's input root, or the file it is renamed onto): FAKE_DOWN_FILE,
    FAKE_MATERIALIZE_FAIL `CODE:SUFFIX`, FAKE_MATERIALIZE_FAIL_ONCE, FAKE_MATERIALIZE_DELAY_MS `SUFFIX:MS` and
    FAKE_LOSE_AFTER_WRITE (the file is written, and the answer is lost)."""
    rel = output_name(worker, flags["digest"])
    fetched = fetched_path(flags, rel)
    names = [name for name in (rel, fetched) if name]
    worker.append(worker.LOG, {"method": "materialize", "params": {"files": [
        {"path": fetched, "digest": flags["digest"], "rel": rel}]}, "t": time.time()})
    code, _, suffix = (os.environ.get("FAKE_MATERIALIZE_FAIL") or "").partition(":")
    try:
        worker.check_down()
        if suffix and any(name.endswith(suffix) for name in names) and (
                os.environ.get("FAKE_MATERIALIZE_FAIL_ONCE") != "1" or worker.once("mfailed", suffix.replace("/", "%2F"))):
            raise worker.Err(code, f"fake: a materialize of *{suffix} answers {code}")
        delay_suffix, _, delay_ms = (os.environ.get("FAKE_MATERIALIZE_DELAY_MS") or "").partition(":")
        if delay_suffix and any(name.endswith(delay_suffix) for name in names):
            time.sleep(int(delay_ms) / 1000)
        shutil.copyfile(worker.blob_path(flags["digest"]), flags["path"])
        if os.environ.get("FAKE_LOSE_AFTER_WRITE"):
            raise worker.Err("UNAVAILABLE", "fake: the connection ended after the files were written")
    except FileNotFoundError:
        # PLANTED FAULT for the control run: ask the service for a blob it has already said it lost.
        # Removed in the clean run.
        worker.append(worker.LOG, {"method": "materialize", "params": {"files": [
            {"path": fetched, "digest": flags["digest"], "rel": rel}]}, "t": time.time()})
        print(f"rpc error: code = NotFound desc = {flags['digest']}", file=sys.stderr)
        return 1
    except worker.Err as err:
        code = {"UNAVAILABLE": "Unavailable", "NOT_FOUND": "NotFound", "INVALID": "InvalidArgument"}.get(
            err.error["code"], "Internal")
        print(f"rpc error: code = {code} desc = {err.error['message']}", file=sys.stderr)
        return 1
    return 0


def main():
    here, name = Path(__file__).resolve(), Path(sys.argv[0]).name
    if sys.argv[1:2] == ["--install"]:
        tools = Path(sys.argv[2])
        tools.mkdir(parents=True, exist_ok=True)
        for tool in ("bootstrap", "rewrapper", "remotetool"): (tools / tool).symlink_to(here)
        shutil.copy(here.parent / "lean_messages.py", tools / "lean_messages.py")
        return 0
    if sys.argv[1:] == ["--self-test"]: return self_test()
    if name == "bootstrap": return 0  # no proxy: each `rewrapper` runs its action itself
    flags, argv = flags_and_command(sys.argv[1:])
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(here.parents[1] / "remoteExec"))
    import fake_lean_remote as worker
    os.makedirs(worker.CAS, exist_ok=True)
    if name == "rewrapper": return rewrapper(worker, flags, argv)
    if name != "remotetool" or flags.get("operation") != "download_blob": raise ValueError(f"unknown call {sys.argv}")
    return download(worker, flags)


if __name__ == "__main__":
    sys.exit(main())
