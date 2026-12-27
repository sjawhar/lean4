#!/usr/bin/env python3
import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import sys
import time


def jsonl(path):
    p = Path(path)
    return [json.loads(line) for line in p.read_text().splitlines() if line.strip()] if p.exists() else []


def digest(path):
    data = Path(path).read_bytes()
    return f"{hashlib.sha256(data).hexdigest()}/{len(data)}"


def answers(path, target):
    return [e for e in jsonl(path) if e.get("op") == "run-answer" and e.get("target") == target]


def output_path(tree, rel):
    top, _, tail = rel.split("/", 2)
    return Path(tree) / ".lake/build" / ("lib/lean" if top == "lib" else "ir") / tail


def verify_files(ops, tree, target):
    runs = answers(ops, target)
    assert len(runs) == 1, f"expected one {target} answer: {runs}"
    result = runs[0]["result"]
    assert result["exitCode"] == 0 and result["outputs"], result
    trace_path = Path(tree) / ".lake/build/lib/lean" / (target.replace(".", "/") + ".trace")
    record = json.loads(trace_path.read_text())["remote"]
    assert record["action"] == result["action"], (record, result)
    for out in result["outputs"]:
        p = output_path(tree, out["rel"])
        s = p.lstat()
        assert stat.S_ISREG(s.st_mode), f"not a regular output: {p}"
        assert digest(p) == out["digest"], f"wrong output bytes: {p}"
        assert stat.S_IMODE(s.st_mode) == (0o555 if out["executable"] else 0o444), f"wrong mode: {p}"
        ext = out["rel"].split(target.replace(".", "/") + ".", 1)[1]
        assert record["outputs"][ext] == {"digest": out["digest"], "executable": out["executable"]}, record
    return result


def fd_numbers(pid, path):
    entry = os.stat(path)
    found = []
    for fd in Path(f"/proc/{pid}/fd").iterdir():
        try:
            s = fd.stat()
        except FileNotFoundError:
            continue
        if (s.st_dev, s.st_ino) == (entry.st_dev, entry.st_ino):
            found.append(fd.name)
    return found


def lock_holders(lock):
    entry = os.stat(lock)
    held = []
    for line in Path("/proc/locks").read_text().splitlines():
        fields = line.split()
        if fields[1] == "->":
            continue
        major, minor, inode = fields[5].split(":")
        if (int(major, 16), int(minor, 16), int(inode)) == (
                os.major(entry.st_dev), os.minor(entry.st_dev), entry.st_ino):
            held.append({"pid": int(fields[4]), "line": line})
    return held


def wait_receipt(receipt, waiter, owner, lock, want):
    entry = os.stat(lock)
    held = lock_holders(lock)
    fds = fd_numbers(waiter, lock)
    observation = {"t": time.monotonic_ns(), "waiter": int(waiter), "owner": int(owner),
                   "lock": lock, "device": entry.st_dev, "inode": entry.st_ino,
                   "waiterFds": fds, "holders": held}
    Path(receipt).write_text(json.dumps(observation, indent=2) + "\n")
    assert int(owner) in [row["pid"] for row in held], f"owner no longer holds exclusion: {observation}"
    assert bool(fds) == (want == "open"), f"waiter descriptor must be {want}: {observation}"


def save_json(path, value):
    Path(path).write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def snapshot(path):
    path = Path(path)
    try:
        s = path.lstat()
    except FileNotFoundError:
        return {"path": str(path), "kind": "missing"}
    kind = "regular" if stat.S_ISREG(s.st_mode) else "symlink" if stat.S_ISLNK(s.st_mode) else "directory"
    value = {"path": str(path), "kind": kind, "device": s.st_dev, "inode": s.st_ino,
             "mode": stat.S_IMODE(s.st_mode), "size": s.st_size, "mtimeNs": s.st_mtime_ns}
    if kind == "regular":
        value["digest"] = digest(path)
    elif kind == "symlink":
        value["link"] = os.readlink(path)
    return value


def identity(value):
    return value.get("device"), value.get("inode")


def result_record(result, target):
    marker = target.replace(".", "/") + "."
    return {"action": result["action"], "outputs": {
        out["rel"].split(marker, 1)[1]: {"digest": out["digest"], "executable": out["executable"]}
        for out in result["outputs"]}}


def trace_path(tree, target):
    return Path(tree) / ".lake/build/lib/lean" / (target.replace(".", "/") + ".trace")


def check_result(tree, result, target):
    trace = json.loads(trace_path(tree, target).read_text())
    assert trace["remote"] == result_record(result, target), f"incomplete or wrong service record: {trace}"
    for out in result["outputs"]:
        observed = snapshot(output_path(tree, out["rel"]))
        assert observed["kind"] == "regular", f"wrong output kind: {observed}"
        assert observed["digest"] == out["digest"], f"wrong output bytes: {observed}"
        assert observed["mode"] == (0o555 if out["executable"] else 0o444), f"wrong output mode: {observed}"
    return trace


def context(case):
    return json.loads((Path(case) / "publication-context.json").read_text())


def selected(ctx):
    return next(out for out in ctx["outputs"] if out["ext"] == "olean")


def located(path):
    path = Path(path)
    return str(path.parent.resolve() / path.name)


def materializations(ops, tree, result):
    paths = {located(output_path(tree, out["rel"])): out for out in result["outputs"]}
    rows = [row for row in jsonl(ops) if row.get("op") == "materialized" and located(row["path"]) in paths]
    assert len(rows) == len(paths), f"missing or duplicate materialize operations in {ops}: {rows}"
    assert {located(row["path"]) for row in rows} == set(paths), f"wrong materialize paths: {rows}"
    for row in rows:
        out = paths[located(row["path"])]
        assert row["digest"] == out["digest"], f"operation accepted wrong bytes: {row}"
        assert row["mode"] == (0o555 if out["executable"] else 0o444), f"operation accepted wrong mode: {row}"
        assert row["bytes"] == (int(out["digest"].split("/")[1]) if row["result"] == "written" else 0), row
        assert row["result"] in ("written", "present"), row
    return rows


def prepare(case, cache, target, mapping_marker=None, owner_name="a"):
    case, cache = Path(case), Path(cache)
    runs = answers(case / f"{owner_name}.ops.jsonl", target)
    assert len(runs) == 1 and runs[0]["result"]["exitCode"] == 0, runs
    result = runs[0]["result"]
    trace = check_result(case / owner_name, result, target)
    matches = list((cache / "outputs").glob(f"*/{trace['depHash']}.json"))
    if mapping_marker:
        mapping = Path(Path(mapping_marker).read_text())
        assert mapping.name == f"{trace['depHash']}.json", (mapping, trace)
        assert not matches and not mapping.exists(), f"owner already published: {mapping}"
        data = trace["outputs"]
    else:
        assert len(matches) == 1, f"cannot select exact input mapping: {matches}"
        mapping = matches[0]
        original = mapping.read_bytes()
        (case / "mapping.before.json").write_bytes(original)
        held = json.loads(original)
        assert held["remote"] == result_record(result, target), held
        data = held["data"]
    outputs = []
    for out in result["outputs"]:
        ext = out["rel"].split(target.replace(".", "/") + ".", 1)[1]
        if ext.startswith("olean"):
            descr = data["o"][["olean", "olean.server", "olean.private"].index(ext)]
        else:
            descr = data[{"ilean": "i", "ir.sig": "rs", "ir": "r", "c": "c", "bc": "b"}[ext]]
        artifact = cache / "artifacts" / descr
        observed = snapshot(artifact)
        assert observed["kind"] == "regular" and observed["digest"] == out["digest"], observed
        assert observed["mode"] == (0o555 if out["executable"] else 0o444), observed
        owner = snapshot(output_path(case / owner_name, out["rel"]))
        assert identity(owner) == identity(observed), f"owner did not publish a cache hard link: {owner}, {observed}"
        outputs.append(dict(out, ext=ext, cache=str(artifact), owner=owner, cached=observed,
                            destination=str(output_path(case / "b", out["rel"]))))
    rows = materializations(case / f"{owner_name}.ops.jsonl", case / owner_name, result)
    assert all(row["result"] == "written" for row in rows), rows
    sentinel = case / "outside-sentinel"
    shutil.copyfile(next(out["cache"] for out in outputs if out["ext"] == "olean"), sentinel)
    os.chmod(sentinel, 0o444)
    ctx = {"target": target, "input": trace["depHash"], "mapping": str(mapping),
           "lock": str(cache / "locks" / mapping.parent.name / str(trace["depHash"])),
           "result": result, "record": result_record(result, target), "outputs": outputs,
           "sentinel": snapshot(sentinel),
           "mappingFiles": sorted(str(p) for p in (cache / "outputs").rglob("*.json"))}
    save_json(case / "publication-context.json", ctx)
    save_json(case / "owner-operations.json", rows)
    print(json.dumps({"input": ctx["input"], "action": result["action"], "mapping": str(mapping)}))


def corrupt_copy(source, destination, mode=0o444):
    data = bytearray(Path(source).read_bytes())
    assert data, f"selected corruptible payload is empty: {source}"
    data[0] ^= 1
    Path(destination).write_bytes(data)
    os.chmod(destination, mode)
    s = Path(source).stat()
    assert digest(destination) != digest(source) and Path(destination).stat().st_size == s.st_size
    os.utime(destination, ns=(s.st_atime_ns, s.st_mtime_ns))


def mutate(case, fault):
    case = Path(case)
    ctx = context(case)
    out = selected(ctx)
    artifact = Path(out["cache"])
    receipt = {"fault": fault, "t": time.monotonic_ns(), "before": snapshot(artifact),
               "destinationBefore": snapshot(out["destination"])}
    assert not (case / "waiter-result.go").exists(), "static mutation followed answer release"
    assert not answers(case / "b.ops.jsonl", ctx["target"]), "static mutation followed answer delivery"
    receipt["ordering"] = "after-initial-lookup/before-answer-delivery"
    if fault.startswith("record-"):
        cell = fault.removeprefix("record-")
        mapping = Path(ctx["mapping"])
        value = json.loads(mapping.read_text())
        record = value["remote"]
        metadata = record["outputs"]["olean"]
        peers = [v for k, v in record["outputs"].items() if k != "olean"]
        if cell == "missing":
            del record["outputs"]["olean"]
        elif cell == "renamed":
            record["outputs"]["bc" if "bc" not in record["outputs"] else "so"] = record["outputs"].pop("olean")
        elif cell == "extra":
            record["outputs"]["bc" if "bc" not in record["outputs"] else "so"] = copy.deepcopy(metadata)
        elif cell in ("digest", "size"):
            old_hash, old_size = metadata["digest"].split("/")
            if cell == "digest":
                other = next(v["digest"].split("/")[0] for v in peers if v["digest"].split("/")[0] != old_hash)
                metadata["digest"] = f"{other}/{old_size}"
            else:
                other = next(v["digest"].split("/")[1] for v in peers if v["digest"].split("/")[1] != old_size)
                metadata["digest"] = f"{old_hash}/{other}"
        elif cell == "executable":
            metadata["executable"] = not metadata["executable"]
        else:
            raise AssertionError(f"unknown record field: {cell}")
        assert value["data"] == json.loads((case / "mapping.before.json").read_text())["data"], value
        save_json(case / "mapping.altered.json", value)
        temp = mapping.with_suffix(".safety.tmp")
        save_json(temp, value)
        os.replace(temp, mapping)
        receipt["record"] = record
    else:
        if fault in ("mode0555", "mode0644", "link", "corrupt", "kind", "local", "both"):
            retained = case / "artifact.genuine"
            os.replace(artifact, retained)
            receipt["retained"] = snapshot(retained)
            if fault.startswith("mode"):
                shutil.copyfile(retained, artifact)
                os.chmod(artifact, int(fault.removeprefix("mode"), 8))
            elif fault == "link":
                sentinel = Path(ctx["sentinel"]["path"])
                assert snapshot(sentinel) == ctx["sentinel"], "sentinel changed before symlink fault"
                receipt["sentinel"] = snapshot(sentinel)
                artifact.symlink_to(sentinel)
            elif fault == "corrupt":
                temp = artifact.with_name(artifact.name + ".safety.tmp")
                corrupt_copy(retained, temp)
                os.replace(temp, artifact)
            elif fault == "kind":
                artifact.mkdir()
        if fault == "both":
            blob = case / "cas" / out["digest"].split("/")[0]
            receipt["serviceBefore"] = snapshot(blob)
            assert digest(blob) == out["digest"], f"wrong selected CAS blob: {blob}"
            os.replace(blob, case / "service-blob.genuine")
            receipt["serviceAfter"] = snapshot(blob)
        else:
            blob = case / "cas" / out["digest"].split("/")[0]
            receipt["serviceAfter"] = snapshot(blob)
            assert receipt["serviceAfter"]["digest"] == out["digest"], "local fault also lost the service blob"
    receipt["after"] = snapshot(artifact)
    receipt["destinationAfter"] = snapshot(out["destination"])
    receipt["completedAt"] = time.monotonic_ns()
    assert snapshot(out["owner"]["path"]) == out["owner"], "mutation changed the owner's genuine linked output"
    save_json(case / "mutation.json", receipt)
    print(f"{case.name}: retained mutation {fault}", flush=True)


def barrier_snapshot(case, policy, name="b", tree="b"):
    case = Path(case)
    ctx = context(case)
    runs = answers(case / f"{name}.ops.jsonl", ctx["target"])
    expected = 2 if policy == "wait" else 1
    assert len(runs) == expected and runs[-1]["result"]["exitCode"] == 0, runs
    result = runs[-1]["result"]
    assert result["outputs"] == ctx["result"]["outputs"], f"payload precondition changed: {result}"
    assert (result["action"] != ctx["result"]["action"]) == (policy == "action"), result
    requests = [r["params"] for r in jsonl(case / f"{name}.fake.log")
                if r.get("method") == "run" and r["params"].get("target") == ctx["target"]]
    assert len(requests) == expected, requests
    assert not [r for r in jsonl(case / f"{name}.ops.jsonl") if r.get("op") == "materialized"], "payload operation preceded barrier"
    observed = {out["ext"]: snapshot(output_path(case / tree, out["rel"])) for out in ctx["outputs"]}
    save_json(case / f"{name}-before-materialize.json", {"t": time.monotonic_ns(), "outputs": observed, "result": result})
    if policy in ("action", "record", "unpublished"):
        assert all(v["kind"] == "missing" for v in observed.values()), f"mismatched mapping seeded outputs: {observed}"
    out = selected(ctx)
    dest = observed["olean"]
    if policy in ("mode0555", "mode0644", "link", "kind", "local", "both"):
        assert dest["kind"] == "missing", f"invalid cache object exposed at consumer boundary: {dest}"
    elif policy == "wait":
        assert dest["kind"] == "regular" and dest["digest"] == out["digest"], f"valid seeded path not reached: {dest}"
        assert identity(dest) == identity(out["cached"]), f"selected output was copied instead of seeded: {dest}"
    if policy == "action":
        owners = jsonl(case / "a.fake.log.actions")
        waiters = jsonl(case / "b.fake.log.actions")
        assert len(owners) == len(waiters) == 1, (owners, waiters)
        assert owners[0]["platform"] != waiters[0]["platform"], (owners, waiters)
        assert {k: v for k, v in owners[0].items() if k != "platform"} == {
            k: v for k, v in waiters[0].items() if k != "platform"}, "different-action fixture changed another input"


def finish(case, policy, name="b", tree="b"):
    case = Path(case)
    ctx = context(case)
    runs = answers(case / f"{name}.ops.jsonl", ctx["target"])
    assert runs and all(r["result"]["exitCode"] == 0 for r in runs), runs
    result = runs[-1]["result"]
    assert result["outputs"] == ctx["result"]["outputs"], "consumer changed the promised output declarations"
    assert (result["action"] != ctx["result"]["action"]) == (policy == "action"), "consumer action precondition changed"
    if policy == "wait":
        assert len(runs) == 2, f"outage consumer did not retry its genuine action: {runs}"
    trace = check_result(case / tree, result, ctx["target"])
    assert trace["depHash"] == ctx["input"], f"late waiter did not use the owner's input key: {trace}"
    rows = materializations(case / f"{name}.ops.jsonl", case / tree, result)
    first = min(row["t"] for row in rows)
    assert runs[-1]["t"] < first, f"materialize preceded the genuine answer: {rows}"
    if policy != "recovery":
        observation = json.loads((case / f"{name}-before-materialize.json").read_text())
        assert all(row["t"] > observation["t"] for row in rows), rows
    chosen = next(row for row in rows if located(row["path"]) == located(output_path(case / tree, selected(ctx)["rel"])))
    if policy in ("action", "record", "unpublished"):
        assert all(row["result"] == "written" for row in rows), f"wrong mapping reused at operation time: {rows}"
    elif policy in ("mode0555", "mode0644", "link", "corrupt", "kind", "local"):
        assert chosen["result"] == "written", f"selected invalid artifact was accepted Present: {chosen}"
    elif policy == "wait":
        assert chosen["result"] == "present" and chosen["bytes"] == 0, f"valid seed was not verified Present: {chosen}"
        assert (chosen["device"], chosen["inode"]) == identity(selected(ctx)["cached"]), chosen
    mapping = Path(ctx["mapping"])
    held = json.loads(mapping.read_text())
    assert held["remote"] == result_record(result, ctx["target"]), f"wrong published complete record: {held}"
    save_json(case / f"{name}-mapping.after.json", held)
    assert snapshot(ctx["sentinel"]["path"]) == ctx["sentinel"], "outside sentinel was modified"
    assert all(snapshot(out["owner"]["path"]) == out["owner"] for out in ctx["outputs"]), "consumer changed the owner's genuine outputs"
    if policy == "corrupt":
        receipt = json.loads((case / "mutation.json").read_text())
        assert chosen["digest"] != receipt["after"]["digest"], "corrupt bytes became a successful output"
    save_json(case / f"{name}-operation-summary.json", {"policy": policy, "operations": rows,
              "writtenBytes": sum(row["bytes"] for row in rows),
              "finalOutputs": [snapshot(output_path(case / tree, out["rel"])) for out in result["outputs"]]})
    print(f"{case.name}: {policy}: independently checked {len(rows)} consumer operations", flush=True)


def failed_both(case):
    case = Path(case)
    ctx = context(case)
    errors = [r for r in jsonl(case / "b.ops.jsonl") if r.get("op") == "materialize-answer" and "error" in r]
    assert len(errors) == 1 and errors[0]["error"]["code"] == "NOT_FOUND", errors
    lines = [r for r in jsonl(case / "b.jsonl") if r.get("target") == ctx["target"]]
    assert len(lines) == 1 and (lines[0]["result"], lines[0]["code"]) == ("error", "materialize"), lines
    assert not trace_path(case / "b", ctx["target"]).exists(), "failed materialize wrote a successful trace"
    assert Path(ctx["mapping"]).read_bytes() == (case / "mapping.before.json").read_bytes(), "failed materialize replaced the existing mapping"
    assert snapshot(ctx["sentinel"]["path"]) == ctx["sentinel"], "outside sentinel was modified"
    assert not (case / "local-compiles").exists(), "NOT_FOUND incorrectly started a local compiler"
    save_json(case / "failure-evidence.json", {"errors": errors, "lines": lines,
              "localCompileCounter": snapshot(case / "local-compiles"),
              "partialOutputs": [snapshot(out["destination"]) for out in ctx["outputs"]]})


def outage_ready(case):
    case = Path(case)
    errors = [r for r in jsonl(case / "a.ops.jsonl") if r.get("op") == "materialize-answer"
              and r.get("error", {}).get("code") == "UNAVAILABLE"]
    requests = jsonl(case / "a.fake.log")
    mats = [r for r in requests if r.get("method") == "materialize"]
    down = [r for r in requests if r.get("answer") == "hello" and not r["reachable"]]
    return bool(errors and mats and any(r["t"] > mats[0]["t"] for r in down))


def source_edit(path, mode, receipt):
    path = Path(path)
    before = snapshot(path)
    old = path.read_bytes()
    new = old.replace(b":= 1", b":= 2")
    assert new != old and len(new) == len(old), "source edit must preserve size"
    s = path.stat()
    if mode == "replace":
        temp = path.with_suffix(".safety.tmp")
        temp.write_bytes(new)
        os.chmod(temp, stat.S_IMODE(s.st_mode))
        os.utime(temp, ns=(s.st_atime_ns, s.st_mtime_ns))
        os.replace(temp, path)
    else:
        path.write_bytes(new)
        os.utime(path, ns=(s.st_atime_ns, s.st_mtime_ns))
    after = snapshot(path)
    assert before["size"] == after["size"] and before["mtimeNs"] == after["mtimeNs"], (before, after)
    assert (identity(before) != identity(after)) == (mode == "replace"), (before, after)
    save_json(receipt, {"mode": mode, "t": time.monotonic_ns(), "before": before, "after": after})


def safety_command(command, args):
    if command == "prepare":
        prepare(*args)
    elif command == "mutate":
        mutate(*args)
    elif command == "barrier":
        barrier_snapshot(*args)
    elif command == "finish":
        finish(*args)
    elif command == "failed-both":
        failed_both(*args)
    elif command == "withheld":
        case = Path(args[0])
        ctx = context(case)
        assert (case / "waiter-result.ready").exists() and not (case / "waiter-result.go").exists()
        assert not answers(case / "b.ops.jsonl", ctx["target"]), "successful answer was already delivered"
        assert not [r for r in jsonl(case / "b.fake.log") if r.get("method") == "materialize"]
        observed = [snapshot(out["destination"]) for out in ctx["outputs"]]
        assert all(out["kind"] == "missing" for out in observed), observed
        save_json(case / "before-answer.json", {"t": time.monotonic_ns(),
                  "ordering": "after-initial-lookup/before-answer-delivery", "outputs": observed})
    elif command == "restore-blob":
        case = Path(args[0])
        out = selected(context(case))
        shutil.copyfile(case / "service-blob.genuine", case / "cas" / out["digest"].split("/")[0])
    elif command == "outage-ready":
        return 0 if outage_ready(*args) else 1
    elif command == "outage-release":
        case, pid, lock, phase = args
        case = Path(case)
        entry = os.stat(lock)
        if (case / "publication-context.json").exists():
            assert located(context(case)["lock"]) == located(lock), "outage and peer used different input locks"
        assert outage_ready(case), "outage wait was not reached"
        holders = lock_holders(lock)
        assert int(pid) not in [row["pid"] for row in holders], f"outage waiter still owns exclusion: {holders}"
        assert not trace_path(case / "a", "Rx.M").exists(), "outage waiter published success before recovery"
        save_json(case / f"outage-release-{phase}.json", {"t": time.monotonic_ns(), "pid": int(pid),
                  "lock": lock, "device": entry.st_dev, "inode": entry.st_ino,
                  "holders": holders, "openFds": fd_numbers(pid, lock),
                  "operations": jsonl(case / "a.ops.jsonl"),
                  "requests": jsonl(case / "a.fake.log")})
    elif command == "fallback":
        case = Path(args[0])
        lines = [r for r in jsonl(case / "a.jsonl") if r.get("target") == "Rx.M"]
        assert len(lines) == 1 and lines[0]["result"] == "local" and lines[0]["exitCode"] == 0, lines
        trace = json.loads(trace_path(case / "a", "Rx.M").read_text())
        assert trace.get("remote") is None and lines[0]["action"] is None and lines[0]["outputs"] is None, trace
        assert any(r.get("op") == "materialize-answer" and r.get("error", {}).get("code") == "UNAVAILABLE"
                   for r in jsonl(case / "a.ops.jsonl")), "fallback did not reach materialize failure"
        runs = answers(case / "a.ops.jsonl", "Rx.M")
        assert len(runs) == 1 and runs[0]["result"]["exitCode"] == 0, runs
        for out in runs[0]["result"]["outputs"]:
            assert snapshot(output_path(case / "a", out["rel"]))["kind"] == "regular", out
        save_json(case / "fallback-evidence.json", {"lines": lines, "trace": trace,
                  "operations": jsonl(case / "a.ops.jsonl")})
        assert snapshot(case / "a/.lake/build/lib/lean/Rx/M.olean")["kind"] == "regular"
    elif command == "restored":
        case = Path(args[0])
        ctx = context(case)
        assert not [r for r in jsonl(case / "c.fake.log") if r.get("method") in ("run", "materialize")], "fresh consumer did not restore"
        check_result(case / "independent", ctx["result"], ctx["target"])
    elif command == "source-edit":
        source_edit(*args)
    elif command == "source-failed":
        case = Path(args[0])
        ctx = context(case)
        assert not trace_path(case / "b", ctx["target"]).exists(), "raced input received a successful trace"
        assert not output_path(case / "b", selected(ctx)["rel"]).exists(), "raced input retained a successful output"
        assert Path(ctx["mapping"]).read_bytes() == (case / "mapping.before.json").read_bytes(), "raced input changed the owner's mapping"
        rows = jsonl(case / "raced-outputs.jsonl")
        assert not rows or isinstance(rows[0], str), rows
        assert not rows[1:], f"raced input exported a successful -o entry: {rows}"
        mappings = sorted(str(p) for p in Path(ctx["mapping"]).parent.parent.rglob("*.json"))
        assert mappings == ctx["mappingFiles"], f"raced input published a new mapping: {mappings}"
        assert all(snapshot(out["owner"]["path"]) == out["owner"] for out in ctx["outputs"]), "source refusal changed owner outputs"
    elif command == "source-recovered":
        case = Path(args[0])
        ctx = context(case)
        runs = answers(case / "recovery.ops.jsonl", ctx["target"])
        assert len(runs) == 1, runs
        trace = check_result(case / "b", runs[0]["result"], ctx["target"])
        assert trace["depHash"] != ctx["input"], "recovery reused the raced input key"
        mapping = Path(ctx["mapping"]).with_name(f"{trace['depHash']}.json")
        assert json.loads(mapping.read_text())["remote"] == result_record(runs[0]["result"], ctx["target"])
        save_json(case / "source-recovery.json", {"input": trace["depHash"], "mapping": str(mapping),
                  "operations": materializations(case / "recovery.ops.jsonl", case / "b", runs[0]["result"])})
    else:
        raise AssertionError(f"unknown safety command: {command}")
    return 0


def main():
    ap = argparse.ArgumentParser()
    safety = ["prepare", "mutate", "barrier", "finish", "failed-both", "restore-blob", "outage-ready",
              "outage-release", "withheld", "fallback", "restored", "source-edit", "source-failed", "source-recovered"]
    ap.add_argument("command", choices=["answered", "pair", "no-files", "fd", "no-materialize", "wait-receipt", "lock-unowned"] + safety)
    ap.add_argument("args", nargs="+")
    ns = ap.parse_args()
    a = ns.args
    if ns.command in safety:
        print(f"publication case={a[0]} check={ns.command} detail={' '.join(a[1:])}", file=sys.stderr, flush=True)
    if ns.command in safety:
        return safety_command(ns.command, a)
    if ns.command == "lock-unowned":
        pid, lock = a
        return 0 if int(pid) not in [row["pid"] for row in lock_holders(lock)] else 1
    if ns.command == "no-materialize":
        rows = [row for row in jsonl(a[0]) if row.get("method") == "materialize"]
        assert not rows, f"consumer materialized before exclusion ended: {rows}"
        return 0
    if ns.command == "wait-receipt":
        wait_receipt(*a)
        return 0
    if ns.command == "answered":
        rows = answers(a[0], a[1])
        return 0 if len(rows) == 1 and rows[0]["result"]["exitCode"] == 0 else 1
    if ns.command == "fd":
        pid, path, want = a
        entry = os.stat(path)
        n = 0
        for fd in Path(f"/proc/{pid}/fd").iterdir():
            try:
                s = fd.stat()
            except FileNotFoundError:
                continue
            n += (s.st_dev, s.st_ino) == (entry.st_dev, entry.st_ino)
        return 0 if (n == 0 if want == "closed" else n > 0) else 1
    if ns.command == "no-files":
        root, target, ops = a
        stem = Path(root) / ".lake/build/lib/lean" / target.replace(".", "/")
        assert not list(stem.parent.glob(stem.name + ".*")), f"late outputs for {target} in {root}"
        c = Path(root) / ".lake/build/ir" / (target.replace(".", "/") + ".c")
        assert not c.exists(), f"late C output: {c}"
        suffix = "/" + target.replace(".", "/") + "."
        assert not [e for e in jsonl(ops) if e.get("op") == "materialized" and suffix in e["path"]], \
            f"canceled or gated target materialized payload: {ops}"
        return 0
    left, right, cache, tree_a, tree_b, target = a
    ra = verify_files(left, tree_a, target)
    rb = verify_files(right, tree_b, target)
    assert ra["action"] == rb["action"] and ra["outputs"] == rb["outputs"], (ra, rb)
    ma, mb = [[e for e in jsonl(p) if e.get("op") == "materialized"] for p in (left, right)]
    outs = ra["outputs"]
    payload = sum(int(o["digest"].split("/")[1]) for o in outs)
    written = [e for e in ma + mb if e["result"] == "written"]
    present = [e for e in ma + mb if e["result"] == "present"]
    summary = {"outputs": len(outs), "payloadBytes": payload, "written": len(written),
               "present": len(present), "writtenBytes": sum(e["bytes"] for e in written),
               "operationsA": ma, "operationsB": mb}
    print(json.dumps(summary, sort_keys=True), flush=True)
    assert len(ma) == len(mb) == len(outs), "missing materialize operation evidence"
    assert len({e["pid"] for e in ma + mb}) == 2, "private bridges were not used"
    first = min(e["t"] for e in ma + mb)
    assert all(answers(p, target)[0]["t"] < first for p in (left, right)), "publication preceded both answers"
    assert len(written) == len(outs), f"duplicate eager payload: Written={len(written)}, expected {len(outs)}"
    assert len(present) == len(outs), f"waiter did not verify Present reuse: {len(present)}"
    assert sum(e["bytes"] for e in written) == payload, "more than one payload was written"
    assert all(e["result"] == "written" for e in ma) and all(e["result"] == "present" for e in mb), summary
    entries = {(p.stat().st_dev, p.stat().st_ino) for p in (Path(cache) / "artifacts").rglob("*") if p.is_file()}
    for out in outs:
        pa, pb = output_path(tree_a, out["rel"]), output_path(tree_b, out["rel"])
        sa, sb = pa.stat(), pb.stat()
        ident = (sa.st_dev, sa.st_ino)
        assert ident == (sb.st_dev, sb.st_ino) and ident in entries, f"private copy survived: {pa}, {pb}"
        wa = next(e for e in ma if Path(e["path"]).resolve() == pa.resolve())
        wb = next(e for e in mb if Path(e["path"]).resolve() == pb.resolve())
        assert ident == (wa["device"], wa["inode"]) == (wb["device"], wb["inode"]), "write-then-relink hid a copy"
    return 0


if __name__ == "__main__":
    sys.exit(main())
