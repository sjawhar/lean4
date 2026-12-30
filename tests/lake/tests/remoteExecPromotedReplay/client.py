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
import contextlib, io, json, os, re, shutil, subprocess, sys, tempfile, time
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
    probe_self_test()
    print("client.py self-test: pass")
    return 0


def action_log_complete(path):
    """Whether Lake accepts the action log `path`: a SUCCESS or CACHE_HIT log must name its action
    (`Util/ReclientLog.lean:108`, which throws `incomplete rewrapper action log` otherwise). Returns the status too."""
    lines = [line.strip() for line in Path(path).read_text().splitlines()]
    status = next((line.split(":", 1)[1].strip() for line in lines if line.startswith("status:")), "")
    named = any(line.startswith("action_digest:") for line in lines)
    return (status not in ("SUCCESS", "CACHE_HIT") or named), status


def probe_self_test():
    """The toolchain probe: an answered hello writes a SUCCESS action log that names its action, and the worker's
    `hello` row and its answer row. Without the action digest Lake refuses the session with `incomplete rewrapper
    action log`, which failed every test of the stand-in, so the control here is that the same log without that
    field does not pass `action_log_complete`."""
    import fake_lean_remote as worker
    with tempfile.TemporaryDirectory() as d:
        for knob in [name for name in os.environ if name.startswith("FAKE_")]:
            if knob not in ("FAKE_CAS",): del os.environ[knob]
        worker.LOG = f"{d}/probe.log"
        log, argv = f"{d}/action.log", [sys.executable, "-c", "print('0123456789abcdef')"]
        p = {"target": "verify Lean toolchain", "argv": argv}
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = probe(worker, {"action_log": log}, argv, p)
        if rc != 0 or out.getvalue() != "0123456789abcdef":
            sys.exit(f"client.py self-test: an answered probe exited {rc} with the revision {out.getvalue()!r}")
        complete, status = action_log_complete(log)
        if status != "SUCCESS" or not complete:
            sys.exit(f"client.py self-test: an answered probe's action log is {status} and names no action: "
                     f"{Path(log).read_text()!r}")
        # The control: the same log without the action digest must not pass
        action_log(log, "SUCCESS", "STATUS_REMOTE_EXECUTION", {"exitCode": 0})
        if action_log_complete(log)[0]:
            sys.exit("client.py self-test: a SUCCESS action log with no action digest passed the check")
        rows = [json.loads(line) for line in Path(worker.LOG).read_text().splitlines() if line.strip()]
        kinds = [(r.get("method"), r.get("answer")) for r in rows]
        if kinds != [("hello", None), (None, "hello")]:
            sys.exit(f"client.py self-test: an answered probe wrote the rows {kinds}")
        if not (rows[1]["reachable"] and rows[1]["toolchainVerified"]
                and rows[1]["toolchainGithash"] == "0123456789abcdef"):
            sys.exit(f"client.py self-test: the probe's hello answer is {rows[1]}")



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


def answered(worker, method, error, result=None, *, target=None, mnemonic=None):
    """The answer row of a request, as the JSON loop's `respond` wrote it (`../remoteExec/fake_lean_remote.py`):
    every `materialize`, and a `run` only for the `LakeHash` requests whose answers the checks read. `error` is the
    error object of a failed answer, or None for the result of one that succeeded."""
    if method == "run" and mnemonic != "LakeHash": return
    row = {"answer": method, "t": time.time(), "pid": os.getpid()}
    if target is not None: row["target"] = target
    row.update({"error": error} if error is not None else {"result": result})
    worker.append(worker.LOG, row)


def local_githash(argv):
    """The Lean revision this Lake runs, which the removed client sent as the `hello` request's `leanGithash`: the
    output of the probe's own command (`lean --githash`)."""
    try:
        out = subprocess.run(argv, capture_output=True, text=True)
    except OSError:
        return ""
    return out.stdout.strip() if out.returncode == 0 else ""


def probe(worker, flags, argv, p):
    """Lake's toolchain probe (`lean --githash`, `Util/RemoteExec.lean` `RemoteExec.probe`) as the removed client's
    `hello`: the worker's `hello` gives the answer, so the knobs of a service that does not answer or runs another
    Lean (FAKE_DOWN_FILE, FAKE_UNREACHABLE, FAKE_UNREACHABLE_LATER, FAKE_UNVERIFIED_LATER, FAKE_HELLO_SEQUENCE,
    FAKE_UNVERIFIED, FAKE_OMIT_VERIFIED, FAKE_GITHASH, FAKE_HELLO_DELAY_S) reach Lake again, and the worker writes
    the `{"answer": "hello", …}` row that the checks read.

    Lake reads the probe's `stdout` as the service's revision and takes it as verified only when the action also
    exited 0, so an answer that reports a revision it did not verify exits nonzero: a revision other than this
    Lake's is a mismatch, and this Lake's own, unverified, is a refusal (`helloVerdict`)."""
    log = flags["action_log"]
    githash = local_githash(argv)
    worker.append(worker.LOG, {"method": "hello", "params": {"target": p["target"], "argv": argv,
                                                             "leanGithash": githash},
                               "t": time.time(), "pid": os.getpid()})
    answer = worker.hello({"leanGithash": githash})
    # CONTROL PLANT remoteExecLazyHandHash: replay a module run from the reader of a held output with a hand hash.
    if worker.control_plant("remoteExecLazyHandHash") and Path(worker.LOG).name == "rr-show.requests":
        worker.append(worker.LOG, {"method": "run", "params": {"mnemonic": "LeanModule", "target": "T.A"},
                                   "t": time.time()})
    # CONTROL PLANT remoteExec: report a dead service as reachable after the Rx.A outage.
    if (not answer["reachable"] and os.environ.get("FAKE_DOWN_AT_TARGET") == "Rx.A"
            and worker.control_plant("remoteExec")):
        answer = {"reachable": True, "toolchainGithash": githash, "toolchainVerified": True}
    if not answer["reachable"]:
        action_log(log, "REMOTE_ERROR", "STATUS_REMOTE_FAILURE", {"exitCode": 0},
                   "rpc error: code = Unavailable desc = " + (answer.get("reason") or "the service did not answer"))
        return 1
    # The log of an answered probe names the action, which Lake requires of a SUCCESS or CACHE_HIT log
    # (`Util/ReclientLog.lean:108`); the probe is no action of a module, so it gets no action-cache entry and no
    # line in the fake's action log, and its digest names the request alone
    action = worker.bytes_digest(json.dumps(p, sort_keys=True).encode())
    sys.stdout.write(answer.get("toolchainGithash") or "")
    if answer.get("toolchainVerified") is True:
        action_log(log, "SUCCESS", "STATUS_REMOTE_EXECUTION", {"exitCode": 0, "action": action})
        return 0
    action_log(log, "NON_ZERO_EXIT", "STATUS_NON_ZERO_EXIT", {"exitCode": 1, "action": action})
    return 1


def rewrapper(worker, flags, argv):
    p, log = request(flags, argv), flags["action_log"]
    # The toolchain probe is the first call of Lake's session, as `hello` was the first request of the removed
    # client's: its row is a `hello`, so that a test sees whether Lake reached the service at all
    if "mnemonic" not in p: return probe(worker, flags, argv, p)
    # CONTROL PLANT remoteExecRestore: send the restored A.olean to B by digest.
    if p["target"] == "T.B" and worker.control_plant("remoteExecRestore"):
        for item in p["inputs"]:
            if item["rel"].endswith("/T/A.olean") and item.get("path"):
                item["digest"] = worker.put(item["path"])
                item["executable"] = worker.executable(item)
                del item["path"]
    # CONTROL PLANT remoteExecLazyFromTraceTimeout: discard the caller's action deadline override.
    if worker.control_plant("remoteExecLazyFromTraceTimeout"):
        p["timeoutSecs"] = worker.DEFAULT_TIMEOUT_S
    worker.append(worker.LOG, {"method": "run", "params": p, "t": time.time()})
    try:
        result = worker.run(p, skips_cache(flags))
        # An action the service killed for its memory or its disk answers the exit code -1 (contract C5.1). An
        # action log carries the process's exit status, a byte, so the removed client reported that action as
        # `Lean exited with code 255`; keep that reading. A result the test made malformed (FAKE_MALFORMED_TARGET)
        # can hold anything here, and it must reach the log as it is, not end this process.
        exit_code = result.get("exitCode")
        if isinstance(exit_code, int) and exit_code < 0: result = dict(result, exitCode=exit_code & 0xFF)
    except worker.Err as err:
        answered(worker, "run", err.error, target=p["target"], mnemonic=p["mnemonic"])
        if err.error["code"] == "TIMEOUT":
            # An action that ran past its deadline answers DeadlineExceeded, which the SDK turns into a timeout
            # result with exit code 142 and no message (remote-apis-sdks go/pkg/rexec/rexec.go:497,
            # command.NewTimeoutResult), logged with the status TIMEOUT that Lake reads
            # (Util/RemoteExec.lean:126). Its remote metadata keeps the digests the action had.
            action_log(log, "TIMEOUT", "STATUS_TIMEOUT", dict(err.error, exitCode=142))
            return 142
        code = {"UNAVAILABLE": "Unavailable", "INVALID": "InvalidArgument"}.get(err.error["code"], "Internal")
        lost = " NOT_FOUND " + " ".join(err.error["missing"]) if err.error.get("missing") else ""
        action_log(log, "REMOTE_ERROR", "STATUS_REMOTE_FAILURE", err.error,
                   f"rpc error: code = {code} desc = {err.error['message']}{lost}")
        return 1
    answered(worker, "run", None, result, target=p["target"], mnemonic=p["mnemonic"])
    for kind, stream in (("stdout", sys.stdout), ("stderr", sys.stderr)):
        if result.get(kind):
            stream.write(result[kind])
            with tempfile.NamedTemporaryFile(dir=worker.CAS) as blob:
                blob.write(result[kind].encode()); blob.flush(); worker.put(blob.name)
    # The name of each output blob, so that `remotetool` knows which file a download is: Lake downloads to
    # `<dir>/.<root>-<serial>/blob` (Util/Reclient.lean `Reclient.download`), never to the output's own name
    for out in result.get("outputs") or []:
        worker.append(worker.CAS + "/output-names.jsonl", {"hash": out["digest"].split("/")[0], "rel": out["rel"]})
    # A result the action cache served keeps the completion status STATUS_CACHE_HIT whatever the action exited:
    # reclient logs the command's own status (`NON_ZERO_EXIT`) beside the completion status that says where the
    # result came from, and Lake reads only the second for `cached` (`Util/ReclientLog.lean:111`).
    if result["exitCode"]:
        action_log(log, "NON_ZERO_EXIT", "STATUS_CACHE_HIT" if result["cached"] else "STATUS_NON_ZERO_EXIT", result)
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
    FAKE_DOWN_AT_MATERIALIZE, FAKE_MATERIALIZE_FAIL `CODE:SUFFIX`, FAKE_MATERIALIZE_FAIL_ONCE,
    FAKE_MATERIALIZE_SLEEP_MS, FAKE_MATERIALIZE_DELAY_MS `SUFFIX:MS` and FAKE_LOSE_AFTER_WRITE.
    The fetch counts as a `materialize` in flight while it runs, as the JSON loop's did, and the answer gets the row
    that `respond` wrote for it."""
    rel = output_name(worker, flags["digest"])
    fetched = fetched_path(flags, rel)
    names = [name for name in (rel, fetched) if name]
    # CONTROL PLANT remoteExecLazyCrossPkg: a root reader runs the dependency module it should only fetch.
    if (worker.control_plant("remoteExecLazyCrossPkg") and Path(worker.LOG or "").name == "env-show.requests"
            and rel and rel.endswith("/D/X.olean")):
        worker.append(worker.LOG, {"method": "run", "params": {"mnemonic": "LeanModule", "target": "D.X"},
                                   "t": time.time()})
    worker.append(worker.LOG, {"method": "materialize", "pid": os.getpid(), "params": {"files": [
        {"path": fetched, "digest": flags["digest"], "rel": rel}]}, "t": time.time()})
    # CONTROL PLANT remoteExecLazyReaderReplay: log a forbidden compile request during a reader's fetch of T.B.
    if (worker.control_plant("remoteExecLazyReaderReplay") and fetched and Path(fetched).name == "B.olean"
            and Path(worker.LOG or "").name == "up-noimport-env-l1-read.requests"):
        worker.append(worker.LOG, {"method": "run", "params": {"target": "T.B", "mnemonic": "LeanModule"},
                                   "t": time.time()})
    code, _, suffix = (os.environ.get("FAKE_MATERIALIZE_FAIL") or "").partition(":")
    try:
        trip_at = os.environ.get("FAKE_DOWN_AT_MATERIALIZE")
        if worker.DOWN_FILE and trip_at and any(name.endswith(trip_at) for name in names):
            worker.trip_down()
        worker.check_down()
        # CONTROL PLANT remoteExecLazyPlainReaders: lose the readable sibling's held .ilean during serve.
        if (worker.control_plant("remoteExecLazyPlainReaders")
                and Path(worker.LOG or "").name == "r7-serve-service-fetch-skips-trace-serve.requests"
                and rel and rel.endswith("/T/A.ilean")):
            raise worker.Err("NOT_FOUND", "fake: the held T.A .ilean was not served", [flags["digest"]])
        if suffix and any(name.endswith(suffix) for name in names) and (
                os.environ.get("FAKE_MATERIALIZE_FAIL_ONCE") != "1" or worker.once("mfailed", suffix.replace("/", "%2F"))):
            # A service that no longer holds the blob names it, as the JSON path's `materialize` did, so that a check
            # of the lost digest sees it in the answer
            raise worker.Err(code, f"fake: a materialize of *{suffix} answers {code}",
                             [flags["digest"]] if code in ("UNAVAILABLE", "NOT_FOUND") else ())
        with worker.in_flight("materialize"):
            if worker.MATERIALIZE_SLEEP: time.sleep(worker.MATERIALIZE_SLEEP)
            delay_suffix, _, delay_ms = (os.environ.get("FAKE_MATERIALIZE_DELAY_MS") or "").partition(":")
            if delay_suffix and any(name.endswith(delay_suffix) for name in names):
                # CONTROL PLANT remoteExecLazyTwoProc: accept only one reader's download of the same held blob.
                if (worker.control_plant("remoteExecLazyTwoProc")
                        and Path(worker.LOG or "").name in ("tx-env.requests", "ty-env.requests")
                        and not worker.once("control-two-proc", flags["digest"].split("/")[0])):
                    raise worker.Err("INVALID", "fake: duplicate download of the held blob")
                time.sleep(int(delay_ms) / 1000)
                # CONTROL PLANT remoteExecLazySharedFetch: start a second download while the delayed fetch is in flight.
                if worker.control_plant("remoteExecLazySharedFetch"):
                    worker.append(worker.LOG, {"method": "materialize", "params": {"files": [
                        {"path": fetched, "digest": flags["digest"], "rel": rel}]}, "t": time.time()})
            blob = Path(worker.blob_path(flags["digest"]))
            # CONTROL PLANT remoteExecLazyLostSetup: serve the lost olean from the eager seed instead of reporting loss.
            if (worker.control_plant("remoteExecLazyLostSetup") and Path(worker.LOG or "").name == "s1-setup.requests"
                    and rel and rel.endswith("/T/A.olean") and not blob.exists()):
                blob = Path(worker.LOG).parent / "s1-seed/.lake/build/lib/lean/T/A.olean"
            shutil.copyfile(blob, flags["path"])
            # CONTROL PLANT remoteExecLazyCacheEntry: return empty bytes for the fallback fetch of T.B's .olean.
            if (worker.control_plant("remoteExecLazyCacheEntry") and fetched and Path(fetched).name == "B.olean"
                    and Path(worker.LOG or "").name == "unread-seq-1-false-present-1.requests"):
                Path(flags["path"]).write_bytes(b"")
            # CONTROL PLANT remoteExecLazyCutoff: fetch the held .ilean along with T.A's .olean.
            if worker.control_plant("remoteExecLazyCutoff") and fetched and fetched.endswith("/T/A.olean"):
                ilean = rel.removesuffix(".olean") + ".ilean"
                for row in reversed(Path(worker.CAS, "output-names.jsonl").read_text().splitlines()):
                    output = json.loads(row)
                    if output["rel"] == ilean:
                        shutil.copyfile(worker.blob_path(output["hash"]), Path(fetched).with_suffix(".ilean"))
                        break
        if os.environ.get("FAKE_LOSE_AFTER_WRITE"):
            raise worker.Err("UNAVAILABLE", "fake: the connection ended after the files were written")
    except FileNotFoundError:
        answered(worker, "materialize", {"code": "NOT_FOUND", "message": "blob not in the CAS",
                                         "missing": [flags["digest"]]})
        # CONTROL PLANT remoteExecLazyBatch: ask again for the blob the service said it lost.
        if worker.control_plant("remoteExecLazyBatch"):
            worker.append(worker.LOG, {"method": "materialize", "params": {"files": [
                {"path": fetched, "digest": flags["digest"], "rel": rel}]}, "t": time.time()})
        print(f"rpc error: code = NotFound desc = {flags['digest']}", file=sys.stderr)
        return 1
    except worker.Err as err:
        answered(worker, "materialize", err.error)
        code = {"UNAVAILABLE": "Unavailable", "NOT_FOUND": "NotFound", "INVALID": "InvalidArgument"}.get(
            err.error["code"], "Internal")
        # CONTROL PLANT remoteExecLazyRefetchLost: report a lost blob to Lake as a service outage.
        if code == "NotFound" and worker.control_plant("remoteExecLazyRefetchLost"):
            code = "Unavailable"
        print(f"rpc error: code = {code} desc = {err.error['message']}", file=sys.stderr)
        return 1
    answered(worker, "materialize", None,
             {"written": 1, "present": 0, "bytes": int(flags["digest"].split("/")[1])})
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
