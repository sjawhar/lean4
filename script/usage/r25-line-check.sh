#!/usr/bin/env bash
# Checks that a head of this fork carries the Lake members that a route-lake release ships (LINUX-2693 plan Task 4.9,
# run again by Task 4.15 against the then-newest release).
#
# The member list comes from the release's notes, never from tags: the `route-lake-r25.*` tags on theorem-labs/lean4
# all point at the cut, so a tag's ancestry proves nothing. Each member line of the notes names the member commit and
# its base:
#   - LINUX-2404: port <commit> of #24 <original> (base <base>), merged as <sha>
#   - LINUX-2371: <commit> on <branch> (test <sha>, then the fix ...; base <base>), merged as <sha>
#
# The check:
#   1. each member commit is an ancestor of the head, or a commit of the head's history since the cut has the same
#      patch (`git patch-id --stable` of the member's diff from its base);
#   2. each test that a member's diff from its base touches (a directory of tests/lake/tests with a `test.sh`) exists
#      at the head, or is listed in the retired file with the reason the head's design no longer has it;
#   3. each of those tests at the head passes, by the verdicts given with --results (the `summary.txt` of fast-loop
#      runs, lines `lake:<dir with / as _> exit=N expect=pass verdict=ok`) or by running it with --build. A failing
#      test names each member that touched it.
#
# Usage:
#   r25-line-check.sh [--head REV] [--notes FILE | --release TAG] [--retired FILE] [--no-tests]
#                     [--results SUMMARY]... [--build DIR] [--list-tests]
#
#   --head REV        the head to check (default HEAD)
#   --notes FILE      the release notes as text; otherwise they are read with `gh api` from theorem-labs/lean4: the
#                     release TAG, or else the newest `route-lake-r25.N` release (highest N)
#   --retired FILE    member tests that the head's design retired, one per line, `<dir> <reason>` (default
#                     script/usage/r25-line-retired.txt at the head)
#   --no-tests        check members and test presence only (steps 1 and 2)
#   --results FILE    a fast-loop `summary.txt` with the verdicts of the member tests (repeatable)
#   --build DIR       run each member test at the head with DIR/bin first on PATH, as ctest does
#                     (`LAKE=lake ./test.sh` in the test's directory); the work tree must be the head's
#   --list-tests      print the member tests present at the head as fast-loop names (`lake/<dir>`) and exit
#
# Exit 0 when every check passes, 1 when a check fails (each failure names its member), 2 when the check could not
# be made (no member line in the notes, a member commit missing from this clone, a test with no verdict).
set -euo pipefail
exec python3 - "$@" <<'PY'
import argparse, json, os, re, subprocess, sys
from pathlib import Path

REPO = 'theorem-labs/lean4'
TESTS = 'tests/lake/tests'
SHA = r'[0-9a-f]{40}'


def git(*args, check=True):
    r = subprocess.run(['git', *args], capture_output=True, text=True)
    if check and r.returncode != 0:
        raise SystemExit(f'r25-line-check: git {" ".join(args)} failed: {r.stderr.strip()}')
    return r


def has_path(rev, path):
    return git('cat-file', '-e', f'{rev}:{path}', check=False).returncode == 0


def gh_json(endpoint):
    r = subprocess.run(['gh', 'api', '--paginate', endpoint], capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f'UNKNOWN: cannot read {endpoint} with gh api: {r.stderr.strip()}')
    # --paginate concatenates the pages' arrays
    return json.loads('[' + r.stdout.replace('][', '],[') + ']')


def read_notes(args):
    if args.notes:
        return args.notes, Path(args.notes).read_text()
    if args.release:
        rel = gh_json(f'repos/{REPO}/releases/tags/{args.release}')[0]
        return rel['tag_name'], rel['body']
    releases = [r for page in gh_json(f'repos/{REPO}/releases?per_page=100') for r in page]
    r25 = [(int(m.group(1)), r) for r in releases if (m := re.fullmatch(r'route-lake-r25\.(\d+)', r['tag_name']))]
    if not r25:
        raise SystemExit(f'UNKNOWN: {REPO} has no route-lake-r25.N release ({len(releases)} releases read)')
    rel = max(r25, key=lambda nr: nr[0])[1]
    return rel['tag_name'], rel['body']


def parse_members(notes):
    """The member lines of the notes, in order: (commit, base, label)."""
    defects = re.findall(r'defect (\d+)', notes.split('\n\n')[0])
    members = []
    for line in notes.splitlines():
        m = re.match(rf'^- ([A-Z]+-\d+): (?:port ({SHA}) of #(\d+) {SHA}|({SHA}) on (\S+))', line)
        if not m:
            continue
        base = re.search(rf'base ({SHA})\)', line)
        if not base:
            raise SystemExit(f'UNKNOWN: a member line names no base: {line}')
        issue, port, pr, commit, branch = m.groups()
        if port:
            members.append((port, base.group(1), f'#{pr} ({issue}, port {port[:12]})'))
        else:
            label = f'{issue} {commit[:12]} on {branch}'
            members.append((commit, base.group(1), label))
    # The summary names a defect that the one member without a pull request fixes
    plain = [i for i, (_, _, label) in enumerate(members) if not label.startswith('#')]
    if len(defects) == 1 and len(plain) == 1:
        c, b, label = members[plain[0]]
        members[plain[0]] = (c, b, f'defect {defects[0]} ({label})')
    return members


def slices(rev, d):
    """The slice tests `d/<name>/test.sh` of the test directory `d` at `rev` (a test that runs as several slices)."""
    out = git('ls-tree', '--name-only', f'{rev}:{TESTS}/{d}', check=False).stdout.split()
    return sorted(f'{d}/{s}' for s in out if has_path(rev, f'{TESTS}/{d}/{s}/test.sh'))


def test_dirs(rev, files):
    """The tests (directories of tests/lake/tests with a test.sh at `rev`) that `files` lie in. A file of a directory
    that has no test.sh of its own but slices (`sN/test.sh`) belongs to every slice."""
    dirs = set()
    for f in files:
        if not f.startswith(TESTS + '/'):
            continue
        parts = Path(f).relative_to(TESTS).parts[:-1]
        found = None
        for n in range(len(parts), 0, -1):
            d = '/'.join(parts[:n])
            if has_path(rev, f'{TESTS}/{d}/test.sh'):
                found = [d]
                break
        if not found and parts:
            found = slices(rev, parts[0])
        dirs.update(found or [])
    return dirs


def patch_id(diff):
    r = subprocess.run(['git', 'patch-id', '--stable'], input=diff, capture_output=True, text=True, check=True)
    return r.stdout.split()[0] if r.stdout.strip() else None


def equivalent(head, cut, commit, base, cache):
    want = patch_id(git('diff', base, commit).stdout)
    if want is None:
        return None
    if 'ids' not in cache:
        cache['ids'] = {}
        for c in git('rev-list', f'{cut}..{head}').stdout.split():
            pid = patch_id(git('diff', f'{c}^1', c, check=False).stdout)
            if pid:
                cache['ids'].setdefault(pid, c)
    return cache['ids'].get(want)


def read_results(files):
    verdicts = {}
    for f in files:
        for line in Path(f).read_text().splitlines():
            m = re.match(r'^lake:(\S+) exit=(-?\d+) expect=(\S+) verdict=(\S+)', line)
            if m:
                verdicts[m.group(1)] = m.group(2) == '0'
    return verdicts


def main():
    ap = argparse.ArgumentParser(prog='r25-line-check.sh')
    ap.add_argument('--head', default='HEAD')
    src = ap.add_mutually_exclusive_group()
    src.add_argument('--notes')
    src.add_argument('--release')
    ap.add_argument('--retired')
    ap.add_argument('--no-tests', action='store_true')
    ap.add_argument('--results', action='append', default=[])
    ap.add_argument('--build')
    ap.add_argument('--list-tests', action='store_true')
    args = ap.parse_args()

    head = git('rev-parse', '--verify', f'{args.head}^{{commit}}').stdout.strip()
    source, notes = read_notes(args)
    members = parse_members(notes)
    if not members:
        print(f'UNKNOWN: no member line in the notes of {source}: nothing was checked')
        return 2
    cut = re.search(rf'cut ({SHA})', notes)
    cut = cut.group(1) if cut else members[0][1]
    missing = [x for c, b, _ in members for x in (c, b) if git('cat-file', '-e', f'{x}^{{commit}}', check=False).returncode]
    if missing:
        print(f'UNKNOWN: commits of {source} missing from this clone (fetch them first): {" ".join(sorted(set(missing)))}')
        return 2
    if not args.list_tests:
        print(f'release {source}: {len(members)} members on cut {cut[:12]}; head {head[:12]}')

    failures, unknown = [], []
    cache = {}
    touched = {}  # test dir -> labels of the members that touched it
    for commit, base, label in members:
        if not args.list_tests:
            if git('merge-base', '--is-ancestor', commit, head, check=False).returncode == 0:
                print(f'  ok      {label}: {commit[:12]} is an ancestor of the head')
            elif (eq := equivalent(head, cut, commit, base, cache)):
                print(f'  ok      {label}: {eq[:12]} at the head has the same patch as {commit[:12]}')
            else:
                print(f'  FAIL    {label}: {commit[:12]} is not in the head, and no commit since the cut has its patch')
                failures.append(label)
        files = git('diff', '--name-only', base, commit, '--', 'tests/lake').stdout.split()
        for d in test_dirs(commit, files):
            touched.setdefault(d, []).append(label)

    retired_file = args.retired
    retired = {}
    text = Path(retired_file).read_text() if retired_file else (
        git('show', f'{head}:script/usage/r25-line-retired.txt', check=False).stdout)
    for line in text.splitlines():
        if line.strip() and not line.startswith('#'):
            d, _, why = line.partition(' ')
            retired[d] = why.strip()

    present = sorted(d for d in touched if has_path(head, f'{TESTS}/{d}/test.sh'))
    if args.list_tests:
        print(' '.join(f'lake/{d}' for d in present))
        return 0
    for d in sorted(touched):
        if d in present:
            if d in retired:
                print(f'  FAIL    retired test {d} is still at the head; remove its line from the retired file')
                failures.append(f'retired file: {d}')
        elif d in retired and retired[d]:
            print(f'  retired {d} ({", ".join(touched[d])}): {retired[d]}')
        else:
            print(f'  FAIL    test {d} of {", ".join(touched[d])} is missing at the head and not in the retired file')
            failures.extend(touched[d])
    for d in sorted(set(retired) - set(touched)):
        print(f'  FAIL    retired file names {d}, which no member touched')
        failures.append(f'retired file: {d}')
    print(f'member tests at the head: {len(present)}; retired: {len(touched) - len(present)}')

    if args.no_tests:
        print('tests: not run (--no-tests)')
    elif args.results or args.build:
        verdicts = read_results(args.results)
        for d in present:
            key = d.replace('/', '_')
            if args.build:
                env = dict(os.environ, LAKE='lake', PATH=f'{Path(args.build).resolve()}/bin:{os.environ["PATH"]}')
                ok = subprocess.run(['./test.sh'], cwd=f'{TESTS}/{d}', env=env).returncode == 0
            elif key in verdicts:
                ok = verdicts[key]
            else:
                print(f'  UNKNOWN test {d} ({", ".join(touched[d])}): no verdict in the results')
                unknown.append(d)
                continue
            if ok:
                print(f'  pass    {d}')
            else:
                print(f'  FAIL    test {d} fails at the head; added or changed by {", ".join(touched[d])}')
                failures.extend(touched[d])
    else:
        print('UNKNOWN: tests not run: give --results, --build or --no-tests')
        unknown.append('tests')

    if failures:
        names = list(dict.fromkeys(failures))
        print(f'FAIL: {len(names)} member(s) or entries fail: {"; ".join(names)}')
        return 1
    if unknown:
        print(f'UNKNOWN: {len(unknown)} test(s) without a verdict')
        return 2
    if args.no_tests:
        print('OK (tests not run): every member is in the head, and every member test is present or retired')
    else:
        print('OK: every member is in the head, and every member test is present or retired and passes')
    return 0


sys.exit(main())
PY
