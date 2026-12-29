#!/usr/bin/env python3
#
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
#
"""Fail when the tests that did not run differ from the tests listed in `tests/disabled-tests.txt`.

  check_not_run_tests.py RESULTS LIST [--required REQUIRED] [--exact]
  check_not_run_tests.py --self-test

RESULTS is ctest's JUnit file (`--output-junit`). LIST has one test per line: the ctest name, then its reason; `#`
starts a comment line. `tests/CMakeLists.txt` disables each listed test, so a listed test that ran means the list is not
applied. A test that did not run and is not listed (another DISABLED property, a SKIP_RETURN_CODE, a missing fixture)
fails the check, so no test stops running without a change to LIST that a reviewer sees. REQUIRED has the same form and
names tests that must run. With `--exact` (a job that selects every test), each listed test must also be in RESULTS as
not run, and each required test must be in RESULTS, so a required test cannot leave the job by losing its registration.
"""
import sys
import xml.etree.ElementTree as ET

NOT_RUN = {"notrun", "disabled"}
STATUSES = NOT_RUN | {"run", "fail"}


def read_list(path):
    listed = {}
    with open(path, encoding="utf-8") as f:
        for n, line in enumerate(f, 1):
            line = line.rstrip("\n")
            if not line.strip() or line.startswith("#"):
                continue
            # CMake splits a list element at `;` and does not split inside `[...]`; `^[^# \t]` skips an indented line
            if any(c in line for c in ";[]"):
                raise SystemExit(f"{path}:{n}: CMake misreads ';', '[' and ']', so a line cannot contain one")
            if line[0].isspace():
                raise SystemExit(f"{path}:{n}: a line starts with the test name, not with white space")
            name, _, reason = line.partition(" ")
            if not reason.strip():
                raise SystemExit(f"{path}:{n}: {name} has no reason")
            if name in listed:
                raise SystemExit(f"{path}:{n}: {name} is listed twice")
            listed[name] = reason.strip()
    return listed


def parse_results(root, path):
    status = {}
    for case in root.iter("testcase"):
        name, s = case.get("name"), case.get("status")
        if not name or s not in STATUSES:
            raise SystemExit(f"UNKNOWN: {path} has a test row with name {name!r} and status {s!r}, which ctest never writes")
        if name in status:
            raise SystemExit(f"UNKNOWN: {path} names {name} twice")
        status[name] = s
    if not status:
        raise SystemExit(f"UNKNOWN: {path} names no test, so nothing can be compared")
    return status


def read_results(path):
    try:
        root = ET.parse(path).getroot()
    except (OSError, ET.ParseError) as e:
        raise SystemExit(f"UNKNOWN: cannot read the test results {path}: {e}")
    return parse_results(root, path)


def check(status, listed, exact, required=None):
    """The problems, one line each, and the report lines."""
    required = required or {}
    not_run = {name for name, s in status.items() if s in NOT_RUN}
    problems, report = [], []
    for name in sorted(not_run - listed.keys()):
        problems.append(f"{name} did not run ({status[name]}) and is not listed")
    for name in sorted(listed.keys() & status.keys() - not_run):
        problems.append(f"{name} is listed but ran ({status[name]})")
    for name in sorted(listed.keys() & required.keys()):
        problems.append(f"{name} is both listed and required")
    absent = sorted(listed.keys() - status.keys())
    if exact:
        problems += [f"{name} is listed but is not in the results" for name in absent]
        problems += [f"{name} is required but is not in the results" for name in sorted(required.keys() - status.keys())]
    for name in sorted(listed.keys() & not_run):
        report.append(f"not run, as listed: {name}: {listed[name]}")
    for name in sorted(required.keys() & status.keys()):
        report.append(f"required: {name}: {status[name]}")
    if absent and not exact:
        report.append(f"{len(absent)} listed tests are not in this job's selection")
    report.append(f"{len(status)} tests in the results, {len(not_run)} not run, {len(listed)} listed, "
                  f"{len(required)} required")
    return problems, report


def self_test():
    listed, required = {"a": "reason a", "b": "reason b"}, {"r": "reason r"}
    cases = [
        ({"a": "disabled", "b": "notrun", "c": "run", "r": "run"}, True, 0),
        ({"a": "disabled", "b": "disabled", "c": "fail", "r": "run"}, True, 0),
        ({"a": "disabled", "c": "run"}, False, 0),  # b and r filtered out of this job
        ({"a": "disabled", "c": "run", "r": "run"}, True, 1),  # b missing from a job that selects every test
        ({"a": "disabled", "b": "disabled", "c": "run"}, True, 1),  # r missing from a job that selects every test
        ({"a": "disabled", "b": "disabled", "r": "disabled"}, True, 1),  # r disabled and not listed
        ({"a": "disabled", "b": "run", "c": "run", "r": "run"}, True, 1),  # the list is not applied to b
        ({"a": "disabled", "b": "disabled", "c": "notrun", "r": "run"}, True, 1),  # c skipped and not listed
        ({"a": "disabled", "b": "disabled", "c": "disabled"}, False, 1),  # c disabled and not listed
    ]
    for status, exact, want in cases:
        problems, _ = check(status, listed, exact, required)
        assert len(problems) == want, (status, exact, problems)
    problems, _ = check({"a": "disabled", "b": "disabled"}, listed, True, {"a": "reason"})
    assert problems == ["a is both listed and required"], problems
    bad = ['<testcase/>', '<testcase name="x"/>', '<testcase name="x" status="skipped"/>',
           '<testcase name="x" status="run"/><testcase name="x" status="disabled"/>', '']
    for rows in bad:
        try:
            parse_results(ET.fromstring(f"<testsuite>{rows}</testsuite>"), "self-test")
        except SystemExit as e:
            assert str(e).startswith("UNKNOWN:"), (rows, e)
        else:
            raise AssertionError(f"accepted {rows!r}")
    print(f"self-test: {len(cases) + 1 + len(bad)} cases pass")


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    exact = "--exact" in argv
    args = [a for a in argv if a != "--exact"]
    required = {}
    if "--required" in args:
        i = args.index("--required")
        if i + 1 >= len(args):
            raise SystemExit(__doc__)
        required = read_list(args[i + 1])
        del args[i:i + 2]
    if len(args) != 2:
        raise SystemExit(__doc__)
    listed = read_list(args[1])
    status = read_results(args[0])
    problems, report = check(status, listed, exact, required)
    print("\n".join(report))
    for p in problems:
        print(f"::error::{p}")
    if problems:
        raise SystemExit(f"the tests that did not run differ from {args[1]}: {len(problems)} problems")


if __name__ == "__main__":
    main(sys.argv[1:])
