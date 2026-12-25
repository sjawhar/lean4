#!/usr/bin/env python3
"""Run the shell suite's worker and CAS behind Lake's reclient tool boundary."""

import json
import os
from pathlib import Path
import signal
import shlex
import sys
import tempfile
import time


def settings(directory):
    here = Path(__file__).resolve().parent
    tools = directory / "reclient"
    tools.mkdir(exist_ok=True)
    for name in ("bootstrap", "rewrapper", "remotetool"):
        path = tools / name
        try:
            path.symlink_to(here / "fake_reclient.py")
        except FileExistsError:
            if path.resolve() != here / "fake_reclient.py":
                raise
    launcher = os.environ.get("LAKE_REMOTE_EXEC_LAUNCHER")
    if not launcher:
        launcher = str(Path(os.environ["FIXTURE"]) / "w/tools/lean_messages.py")
    launcher = Path(launcher).resolve(strict=True)
    return {
        "LAKE_REMOTE_EXEC_RECLIENT_DIR": str(tools),
        "LAKE_REMOTE_EXEC_LAUNCHER": str(launcher),
        "LAKE_REMOTE_EXEC_TOOLCHAIN": os.environ.get("LAKE_REMOTE_EXEC_TOOLCHAIN", "sha256:" + "0" * 63 + "1"),
        "LAKE_REMOTE_EXEC_FALLBACK": os.environ.get("LAKE_REMOTE_EXEC_FALLBACK", "fail"),
    }


def flags_and_command(args):
    flags = {}
    for i, arg in enumerate(args):
        if arg == "--":
            return flags, args[i + 1:]
        name, _, value = arg.removeprefix("--").partition("=")
        flags[name] = value
    return flags, []


def worker_path(path):
    parts = path.split("/")
    if path == "w":
        return ""
    if parts[0] != "w" or any(part in ("", ".", "..") for part in parts):
        raise ValueError(f"invalid worker path {path!r}")
    return "/".join(parts[1:])


def request(flags, argv, file_digest):
    root = Path(flags["exec_root"])
    inputs = []
    staged = {}
    physical = Path(flags["input_list_paths"]).read_text().splitlines()
    physical += flags["inputs"].split(",") if flags["inputs"] else []
    for path in physical:
        rel = worker_path(path)
        src = root / path
        if src.is_dir():
            if any(src.iterdir()):
                raise ValueError(f"fixture does not accept recursive physical input {src}")
        else:
            inputs.append({"rel": rel, "path": str(src)})
            if file_digest is not None:
                if path in staged:
                    raise ValueError(f"duplicate physical input {path}")
                staged[path] = {"digest": file_digest(src), "mode": src.stat().st_mode & 0o7777}
    for line in Path(flags["virtual_inputs_list_paths"]).read_text().splitlines():
        entry = dict(pair.split("=", 1) for pair in line.split(","))
        inputs.append({"rel": worker_path(entry["path"]), "digest": entry["digest"],
                       "executable": entry.get("executable") == "true"})
    return {
        "argv": argv,
        "inputs": inputs,
        "env": {name: os.environ[name] for name in flags["env_var_allowlist"].split(",") if name},
        "outputs": [worker_path(path) for path in flags["output_files"].split(",") if path],
        "platform": dict(part.split("=", 1) for part in flags["platform"].split(",")),
        "timeoutSecs": int(flags["exec_timeout"].removesuffix("s")),
        "target": flags["command_id"],
        "mnemonic": ("LeanModule" if argv[1:2] == ["tools/lean_messages.py"] else
                     "LakeHash" if flags["command_id"].endswith(":hashes") else "Other"),
        "workingDirectory": "",
        "skipCacheLookup": flags["remote_accept_cache"] == "false",
    }, {"root": str(root), "inputs": staged}


def action_log(path, status, completion, result, message=""):
    lines = ["result: {", f"\tstatus: {status}", f"\texit_code: {result.get('exitCode', 0)}",
             f"\tmsg: {json.dumps(message)}", "}", "remote_metadata: {"]
    if result.get("action"):
        lines.append(f'\taction_digest: {json.dumps(result["action"])}')
    for kind in ("stdout", "stderr"):
        if result.get(kind + "Digest"):
            lines.append(f'\t{kind}_digest: {json.dumps(result[kind + "Digest"])}')
    for output in result.get("outputs") or []:
        key = json.dumps(output["rel"])
        lines += ["\toutput_file_digests: {", f"\t\tkey: {key}",
                  f'\t\tvalue: {json.dumps(output["digest"])}', "\t}",
                  "\toutput_file_is_executable: {", f"\t\tkey: {key}",
                  f'\t\tvalue: {str(output["executable"]).lower()}', "\t}"]
    Path(path).write_text("\n".join(lines + ["}", f"completion_status: {completion}", ""]))


def emit_streams(worker, result):
    for kind, stream in (("stdout", sys.stdout), ("stderr", sys.stderr)):
        text = result.get(kind, "")
        if text:
            with tempfile.NamedTemporaryFile(dir=worker.CAS) as tmp:
                tmp.write(text.encode())
                tmp.flush()
                worker.put(tmp.name)
            stream.write(text)


def grpc_code(code):
    return {
        "UNAVAILABLE": "Unavailable", "NOT_FOUND": "NotFound", "INVALID": "InvalidArgument",
        "TIMEOUT": "DeadlineExceeded",
        "UNAUTHENTICATED": "Unauthenticated", "PERMISSION_DENIED": "PermissionDenied",
        "OOM": "ResourceExhausted", "DISK_LIMIT": "ResourceExhausted",
    }.get(code, "Internal")


def rewrapper(worker, flags, argv):
    p, staging = request(flags, argv, worker.file_digest if worker.LOG else None)
    probe = argv[1:] == ["--githash"]
    path = flags["action_log"]
    try:
        if probe:
            reply = worker.hello({})
            if not reply["reachable"]:
                raise worker.Err("UNAVAILABLE", reply["reason"])
        else:
            worker.append(worker.LOG, {"method": "run", "params": p, "staging": staging,
                                       "t": time.time(), "pid": os.getpid()})
        result = worker.run(p)
        # The downloader is a different process. Publish the deliberately
        # misidentified bytes under the bad address for this integrity fault.
        for wrong, real in worker._wrong_output_digests.items():
            bad_blob, good_blob = worker.blob_path(wrong), worker.blob_path(real)
            try:
                os.link(good_blob, bad_blob)
            except FileExistsError:
                if not os.path.samefile(good_blob, bad_blob):
                    raise
        if not probe:
            worker.append(worker.LOG, {"answer": "run", "target": p["target"], "result": result,
                                       "t": time.time(), "pid": os.getpid()})
        if probe:
            if os.environ.get("FAKE_UNVERIFIED") == "1" or os.environ.get("FAKE_OMIT_VERIFIED") == "1":
                result["stdout"] = ""
            elif githash := reply.get("toolchainGithash"):
                result["stdout"] = githash + "\n"
            if os.environ.get("FAKE_REFUSE_REVISION") == "1":
                result["exitCode"] = 1
            worker.append(worker.LOG, {"answer": "probe", "revision": result["stdout"].strip(),
                                       "exitCode": result["exitCode"], "reachable": True})
            result.pop("stdoutDigest", None)
        emit_streams(worker, result)
        if not isinstance(result["exitCode"], int):
            action_log(path, "SUCCESS", "STATUS_REMOTE_EXECUTION", dict(result, exitCode="invalid"))
            return 0
        if result["cached"]:
            status, completion = "CACHE_HIT", "STATUS_CACHE_HIT"
        elif result["exitCode"]:
            status, completion = "NON_ZERO_EXIT", "STATUS_NON_ZERO_EXIT"
        else:
            status, completion = "SUCCESS", "STATUS_REMOTE_EXECUTION"
        action_log(path, status, completion, result)
        return int(bool(result["exitCode"]))
    except worker.Err as err:
        error = err.error
        if not probe:
            worker.append(worker.LOG, {"answer": "run", "target": p["target"], "error": error,
                                       "t": time.time(), "pid": os.getpid()})
        else:
            worker.append(worker.LOG, {"answer": "probe", "reachable": False, "error": error})
        if error["code"] == "TIMEOUT":
            emit_streams(worker, error)
            action_log(path, "TIMEOUT", "STATUS_TIMEOUT", error, error["message"])
        else:
            message = f"rpc error: code = {grpc_code(error['code'])} desc = {error['message']}"
            if missing := error.get("missing"):
                message += " NOT_FOUND " + " ".join(missing)
            action_log(path, "REMOTE_ERROR", "STATUS_REMOTE_FAILURE", error, message)
        return 1


def main():
    name = Path(sys.argv[0]).name
    if name == "fake_reclient.py":
        env = settings(Path(sys.argv[1]).resolve())
        if sys.argv[2:] == ["--shell"]:
            print("\n".join(f"export {name}={shlex.quote(value)}" for name, value in env.items()))
        else:
            print(json.dumps(env))
        return 0
    flags, argv = flags_and_command(sys.argv[1:])
    if name == "bootstrap":
        return 0
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    sys.dont_write_bytecode = True
    for key in ("LD_PRELOAD", "COMPILE_GATE", "COMPILE_GATE_AT", "COMPILE_GATE_WRITE"):
        os.environ.pop(key, None)
    import fake_lean_remote as worker

    Path(worker.CAS).mkdir(parents=True, exist_ok=True)
    # The worker consumes exactly the staged request it receives.
    worker.apply_declaration = lambda p: p
    signal.signal(signal.SIGTERM, lambda *_: worker._gone.set())
    if name == "rewrapper":
        return rewrapper(worker, flags, argv)
    if name != "remotetool" or flags.get("operation") != "download_blob":
        raise ValueError(f"unhandled fixture invocation {sys.argv}")
    params = {"files": [{"path": flags["path"], "digest": flags["digest"]}]}
    worker.append(worker.LOG, {"method": "materialize", "params": params, "t": time.time(), "pid": os.getpid()})
    worker.wait_at_barrier("download", "waiting", "release", flags["digest"])
    if worker.WRONG_OUTPUT_TARGET:
        wrong = flags["digest"]
        real = f"{int(wrong[0], 16) ^ 1:x}" + wrong[1:]
        bad_blob, good_blob = Path(worker.blob_path(wrong)), Path(worker.blob_path(real))
        if bad_blob.is_file() and good_blob.is_file() and os.path.samefile(bad_blob, good_blob):
            Path(flags["path"]).write_bytes(good_blob.read_bytes())
            return 0
    if flags["digest"] == os.environ.get("FAKE_SHORT_DOWNLOAD"):
        with open(worker.blob_path(flags["digest"]), "rb") as blob:
            byte = blob.read(1)
        if not byte:
            raise ValueError("short-download control needs a nonempty CAS blob")
        Path(flags["path"]).write_bytes(byte)
        worker.append(worker.LOG, {"answer": "short-download", "digest": flags["digest"], "bytes": len(byte)})
        return 0
    key = flags["digest"]
    def receipt(**result):
        worker.append(worker.LOG, {"answer": "download", "digest": key, **result})

    try:
        fail_key = os.environ.get("FAKE_DOWNLOAD_TIMEOUT_DIGEST")
        if fail_key == key:
            raise worker.Err("TIMEOUT", "fixture withheld the requested blob until its deadline")
        if os.environ.get("FAKE_DOWN_AT_DOWNLOAD_DIGEST") == key:
            down = Path(os.environ["FAKE_DOWN_FILE"])
            try:
                Path(str(down) + ".tripped").touch(exist_ok=False)
            except FileExistsError:
                pass
            else:
                down.touch()
        if key in os.environ.get("FAKE_DOWNLOAD_UNCHECKED_DIGESTS", "").split():
            data = Path(worker.blob_path(key)).read_bytes()
            Path(flags["path"]).write_bytes(data)
            receipt(result={"written": 1})
        else:
            receipt(result=worker.materialize(params))
    except worker.Err as err:
        receipt(error=err.error)
        print(f"rpc error: code = {grpc_code(err.error['code'])} desc = {err.error['message']}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
