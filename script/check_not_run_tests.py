#!/usr/bin/env python3
"""Fail when the tests that did not run differ from the tests listed in `tests/disabled-tests.txt`.

  check_not_run_tests.py RESULTS LIST [--exact]
  check_not_run_tests.py --self-test

RESULTS is ctest's JUnit file (`--output-junit`). LIST has one test per line: the ctest name, then its reason; `#`
starts a comment line. `tests/CMakeLists.txt` disables each listed test, so a listed test that ran means the list is not
applied. A test that did not run and is not listed (another DISABLED property, a SKIP_RETURN_CODE, a missing fixture)
fails the check, so no test stops running without a change to LIST that a reviewer sees. With `--exact` (a job that
selects every test), each listed test must also be in RESULTS as not run.
"""
import sys
import xml.etree.ElementTree as ET

NOT_RUN = {"notrun", "disabled"}


def read_list(path):
    listed = {}
    with open(path, encoding="utf-8") as f:
        for n, line in enumerate(f, 1):
            line = line.rstrip("\n")
            if not line.strip() or line.startswith("#"):
                continue
            name, _, reason = line.partition(" ")
            if ";" in line:
                raise SystemExit(f"{path}:{n}: CMake splits a line at ';', so a line cannot contain one")
            if not reason.strip():
                raise SystemExit(f"{path}:{n}: {name} has no reason")
            if name in listed:
                raise SystemExit(f"{path}:{n}: {name} is listed twice")
            listed[name] = reason.strip()
    return listed


def read_results(path):
    try:
        root = ET.parse(path).getroot()
    except (OSError, ET.ParseError) as e:
        raise SystemExit(f"UNKNOWN: cannot read the test results {path}: {e}")
    status = {}
    for case in root.iter("testcase"):
        status[case.get("name")] = case.get("status")
    if not status:
        raise SystemExit(f"UNKNOWN: {path} names no test, so nothing can be compared")
    return status


def check(status, listed, exact):
    """The problems, one line each, and the report lines."""
    not_run = {name for name, s in status.items() if s in NOT_RUN}
    problems, report = [], []
    for name in sorted(not_run - listed.keys()):
        problems.append(f"{name} did not run ({status[name]}) and is not listed")
    for name in sorted(listed.keys() & status.keys() - not_run):
        problems.append(f"{name} is listed but ran ({status[name]})")
    absent = sorted(listed.keys() - status.keys())
    if exact:
        problems += [f"{name} is listed but is not in the results" for name in absent]
    for name in sorted(listed.keys() & not_run):
        report.append(f"not run, as listed: {name}: {listed[name]}")
    if absent and not exact:
        report.append(f"{len(absent)} listed tests are not in this job's selection")
    report.append(f"{len(status)} tests in the results, {len(not_run)} not run, {len(listed)} listed")
    return problems, report


def self_test():
    listed = {"a": "reason a", "b": "reason b"}
    cases = [
        ({"a": "disabled", "b": "notrun", "c": "run"}, True, 0),
        ({"a": "disabled", "b": "disabled", "c": "fail"}, True, 0),
        ({"a": "disabled", "c": "run"}, False, 0),  # b filtered out of this job
        ({"a": "disabled", "c": "run"}, True, 1),  # b missing from a job that selects every test
        ({"a": "disabled", "b": "run", "c": "run"}, True, 1),  # the list is not applied to b
        ({"a": "disabled", "b": "disabled", "c": "notrun"}, True, 1),  # c skipped and not listed
        ({"a": "disabled", "b": "disabled", "c": "disabled"}, False, 1),  # c disabled and not listed
    ]
    for status, exact, want in cases:
        problems, _ = check(status, listed, exact)
        assert len(problems) == want, (status, exact, problems)
    print(f"self-test: {len(cases)} cases pass")


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    exact = "--exact" in argv
    args = [a for a in argv if a != "--exact"]
    if len(args) != 2:
        raise SystemExit(__doc__)
    listed = read_list(args[1])
    status = read_results(args[0])
    problems, report = check(status, listed, exact)
    print("\n".join(report))
    for p in problems:
        print(f"::error::{p}")
    if problems:
        raise SystemExit(f"the tests that did not run differ from {args[1]}: {len(problems)} problems")


if __name__ == "__main__":
    main(sys.argv[1:])
