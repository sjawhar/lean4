#!/usr/bin/env python3
"""overlay.py: the compatibility overlay's checked rewrite of machcsl's own sources (README.md, "The compatibility
overlay").

The overlay's rewrite commit changes machcsl's own Lean sources at a few sites: each change replaces one line by one or
more lines. An older tree has those sites at other lines, or not at all, so the rewrite is applied by rule: a rule is a
replaced line of the commit's diff, and it applies to each line of the same file whose text, stripped of its indent,
is the replaced line. A rule applies only in its own file: the same text elsewhere can read another type. In each
file the commit changes, every other line that still reads a module name or a module's entries in a shape a site has
(`moduleNames[X]` with X not `….toNat`, `moduleNames.get…`, `getModuleEntries` without `moduleIdxs[`), outside
comments and strings, is a site the rules cannot place, unless KNOWN_UNCHANGED lists it with its reason. A tree with
such a site is left as it was, and its capture fails naming the site.

  overlay.py rules DIFF                 the rewrite rules of a rewrite commit's diff (`git diff --no-renames C^ C`)
  overlay.py rewrite TREE DIFF RECORD   rewrite TREE in place by the rules of DIFF and write RECORD (JSON)
  overlay.py selftest

Exit: 0; 1 when a site cannot be placed (TREE is then left as it was) or `selftest` fails; 2 when an input is refused.
"""
import json
import re
import shutil
import sys
import tempfile
from pathlib import Path

RECORD_FORMAT = 'compat-overlay-rewrite 1'
# Lines of the rewrite commit's files that read in a site's shape and stay as they are, keyed by file and stripped text.
KNOWN_UNCHANGED = {
    ('Linux/UnitTest/CallSpecAttr.lean', '| some i => (callSpecGlobalExt.getModuleEntries env i).foldl (·.insert ·) {}'):
        'i is the ModuleIdx handle getModuleIdx? returns, not a position',
}
NAMES_INDEX = re.compile(r'\bmoduleNames\s*\[([^\]]*)\]')
NAMES_GET = re.compile(r'\bmoduleNames\s*\.\s*get')
ENTRIES = re.compile(r'\bgetModuleEntries\b')


class Refusal(Exception):
    pass


def parse_rules(diff_text):
    """[{path, site, old, indent, new}] of a diff whose every change replaces one line of a Lean file by others."""
    rules, path, old_line, change = [], None, 0, None

    def close():
        if change is not None and not change['new']:
            raise Refusal(f'{change["site"]}: a line deleted, not replaced')

    for line in diff_text.splitlines():
        if line.startswith('diff --git '):
            close()
            change = None
            m = re.fullmatch(r'diff --git a/(\S+) b/(\S+)', line)
            if not m or m.group(1) != m.group(2):
                raise Refusal(f'not one path changed in place: {line}')
            path = m.group(1)
            if not path.endswith('.lean'):
                raise Refusal(f'{path}: the rewrite commit changes only Lean sources')
        elif path is None:
            continue
        elif line.startswith(('new file mode', 'deleted file mode', 'rename ', 'similarity index', 'copy ',
                              'old mode', 'new mode', 'Binary files', 'GIT binary patch', '--- /dev/null',
                              '+++ /dev/null')):
            raise Refusal(f'{path}: the rewrite commit only changes lines of existing files ({line})')
        elif line.startswith(('index ', '--- a/', '+++ b/')):
            continue
        elif line.startswith('@@'):
            close()
            change = None
            m = re.match(r'@@ -(\d+)(?:,\d+)? \+\d+(?:,\d+)? @@', line)
            if not m:
                raise Refusal(f'{path}: bad hunk header {line}')
            old_line = int(m.group(1))
        elif line.startswith('-'):
            if change is not None and not change['new']:
                raise Refusal(f'{change["site"]}: two old lines in one change')
            close()
            text = line[1:]
            indent = len(text) - len(text.lstrip(' '))
            if text[indent:indent + 1] == '\t' or not text.strip():
                raise Refusal(f'{path}:{old_line}: an old line must be indented by spaces and not be empty')
            change = {'path': path, 'site': f'{path}:{old_line}', 'old': text.strip(), 'indent': indent, 'new': []}
            rules.append(change)
            old_line += 1
        elif line.startswith('+'):
            if change is None:
                raise Refusal(f'{path}:{old_line}: a line inserted, not a replacement')
            text = line[1:]
            rel = len(text) - len(text.lstrip(' ')) - change['indent']
            if rel < 0:
                raise Refusal(f'{change["site"]}: a new line indented less than the line it replaces')
            change['new'].append(' ' * rel + text.strip(' '))
        elif line.startswith(' ') or line == '':
            close()
            change = None
            old_line += 1
        elif not line.startswith('\\'):
            raise Refusal(f'{path}: unexpected diff line {line!r}')
    close()
    if not rules:
        raise Refusal('the diff replaces no line')
    seen = set()
    for r in rules:
        if (r['path'], r['old']) in seen:
            raise Refusal(f'{r["site"]}: {r["path"]} replaces the same line twice')
        seen.add((r['path'], r['old']))
    return rules


def code_only(lines):
    """Each line without its Lean comments and the contents of its string literals (block comments nest)."""
    out, depth, in_str = [], 0, False
    for line in lines:
        buf, i, n = [], 0, len(line)
        while i < n:
            two = line[i:i + 2]
            if depth:
                depth, i = (depth + 1, i + 2) if two == '/-' else (depth - 1, i + 2) if two == '-/' else (depth, i + 1)
            elif in_str:
                in_str, i = (True, i + 2) if line[i] == '\\' else (False, i + 1) if line[i] == '"' else (True, i + 1)
            elif two == '--':
                break
            elif two == '/-':
                depth, i = 1, i + 2
            elif line[i] == '"':
                buf.append('""')
                in_str, i = True, i + 1
            else:
                buf.append(line[i])
                i += 1
        out.append(''.join(buf))
    return out


def site_shaped(code):
    """Whether a line of code reads a module name or a module's entries in a shape one of the sites has."""
    if any(not m.group(1).strip().endswith('.toNat') for m in NAMES_INDEX.finditer(code)):
        return True
    return bool(NAMES_GET.search(code)) or (bool(ENTRIES.search(code)) and 'moduleIdxs[' not in code)


def rewrite(tree, rules, known_unchanged):
    """Rewrite TREE by RULES; return the record. With a site unplaced, no file is written."""
    tree = Path(tree)
    if not (tree / 'lakefile.lean').is_file():
        raise Refusal(f'{tree} holds no lakefile.lean: not a machcsl-riscv tree')
    by_path = {}
    for r in rules:
        by_path.setdefault(r['path'], []).append(r)
    at = {r['site']: [] for r in rules}
    present, missing, unplaced, unchanged, writes = [], [], [], [], {}
    for path, file_rules in by_path.items():
        f = tree / path
        if not f.is_file():
            missing.append(path)
            continue
        present.append(path)
        try:
            lines = f.read_text(encoding='utf-8').splitlines(keepends=True)
        except UnicodeDecodeError as e:
            raise Refusal(f'{path}: not UTF-8 ({e})')
        code = code_only([l.rstrip('\r\n') for l in lines])
        by_old = {r['old']: r for r in file_rules}
        out = []
        for i, line in enumerate(lines):
            body = line.rstrip('\r\n')
            text = body.strip()
            rule = by_old.get(text) if code[i].strip() == text else None
            if rule is not None:
                at[rule['site']].append(f'{path}:{i + 1}')
                indent, end = body[:len(body) - len(body.lstrip())], line[len(body):]
                out.append('\n'.join(indent + n for n in rule['new']) + end)
                continue
            out.append(line)
            if site_shaped(code[i]):
                why = known_unchanged.get((path, text))
                if why is None:
                    unplaced.append({'at': f'{path}:{i + 1}', 'text': text})
                else:
                    unchanged.append({'at': f'{path}:{i + 1}', 'text': text, 'why': why})
        writes[f] = ''.join(out)
    sites, found = [], 'placed' if unplaced else 'rewritten'
    for r in rules:
        status = 'no-file' if r['path'] in missing else found if at[r['site']] else 'absent'
        sites.append({'site': r['site'], 'status': status, 'at': at[r['site']]} if at[r['site']] else
                     {'site': r['site'], 'status': status})
    placed = sum(len(v) for v in at.values())
    record = {'format': RECORD_FORMAT, 'status': 'unplaced' if unplaced else 'ok', 'rules': len(rules),
              'site_files': {'read': len(present), 'missing': sorted(missing)}, 'sites': sites,
              'placed': placed, 'rewritten': 0 if unplaced else placed, 'unplaced': unplaced, 'unchanged': unchanged}
    if not unplaced:
        for f, text in writes.items():
            f.write_text(text, encoding='utf-8')
    return record


def selftest():
    """Rewrites small trees by a diff shaped as the overlay's rewrite commit is, and checks each site status, the
    indentation, the file scope, the cannot-place failure and the refusals."""
    failures = []

    def check(what, ok):
        print(f'{"ok  " if ok else "FAIL"} {what}')
        if not ok:
            failures.append(what)

    diff = '\n'.join((
        'diff --git a/A/One.lean b/A/One.lean',
        'index 1111111..2222222 100644',
        '--- a/A/One.lean',
        '+++ b/A/One.lean',
        '@@ -10,4 +10,4 @@ def f (env : Environment) : Bool := Id.run do',
        '   let some idx := env.getModuleIdxFor? n | return false',
        '-  unless ok env.header.moduleNames[idx]! do return false',
        '+  unless ok env.header.moduleNames[idx.toNat]! do return false',
        '   return true',
        '@@ -20,3 +20,4 @@ def g (env : Environment) := Id.run do',
        '   for i in [0:env.allImportedModuleNames.size] do',
        '-    unless (a.getModuleEntries env i).isEmpty && (b.getModuleEntries env i).isEmpty do',
        '+    unless (a.getModuleEntries env (env.header.moduleIdxs[i]!)).isEmpty &&',
        '+        (b.getModuleEntries env (env.header.moduleIdxs[i]!)).isEmpty do',
        '       skip',
        'diff --git a/B/Two.lean b/B/Two.lean',
        'index 3333333..4444444 100644',
        '--- a/B/Two.lean',
        '+++ b/B/Two.lean',
        '@@ -5,3 +5,3 @@ def h := do',
        '   if let some i := env.getModuleIdxFor? n then',
        '-    let m := env.header.moduleNames[i]!',
        '+    let m := env.header.moduleNames[i.toNat]!',
        '   pure ()',
        'diff --git a/C/Three.lean b/C/Three.lean',
        'index 5555555..6666666 100644',
        '--- a/C/Three.lean',
        '+++ b/C/Three.lean',
        '@@ -1,2 +1,2 @@',
        '-  for n in e.getModuleEntries env i do push n',
        '+  for n in e.getModuleEntries env (env.header.moduleIdxs[i]!) do push n',
        '   done',
        ''))
    known = {('A/One.lean', '| some j => (e.getModuleEntries env j).size'): 'j is a handle'}
    work = Path(tempfile.mkdtemp(prefix='overlay-selftest.'))
    try:
        def tree(name, files):
            t = work / name
            (t / 'lakefile.lean').parent.mkdir(parents=True, exist_ok=True)
            (t / 'lakefile.lean').write_text('-- lakefile\n')
            for path, text in files.items():
                (t / path).parent.mkdir(parents=True, exist_ok=True)
                (t / path).write_text(text)
            return t

        def run(t):
            return rewrite(t, rules, known)

        rules = parse_rules(diff)
        check('rules: one per replaced line, at the line of the diff\'s old side',
              [(r['site'], r['old'], len(r['new'])) for r in rules] == [
                  ('A/One.lean:11', 'unless ok env.header.moduleNames[idx]! do return false', 1),
                  ('A/One.lean:21', 'unless (a.getModuleEntries env i).isEmpty && (b.getModuleEntries env i).isEmpty do',
                   2),
                  ('B/Two.lean:6', 'let m := env.header.moduleNames[i]!', 1),
                  ('C/Three.lean:1', 'for n in e.getModuleEntries env i do push n', 1)])

        # every site, at other lines and indents than the diff's; the same text in a file the diff does not touch
        one = ('-- header\n\ndef f (env : Environment) : Bool := Id.run do\n'
               '    unless ok env.header.moduleNames[idx]! do return false\n'
               '/- a comment: env.header.moduleNames[idx]! -/\n'
               '-- and here: (a.getModuleEntries env i)\n'
               '  let x := env.header.moduleNames[k.toNat]!\n'
               '  | some j => (e.getModuleEntries env j).size\n'
               '  for i in xs do\n'
               '      unless (a.getModuleEntries env i).isEmpty && (b.getModuleEntries env i).isEmpty do\n'
               '        skip\n')
        two = 'x\n  let m := env.header.moduleNames[i]!\n  let m := env.header.moduleNames[i]!\n'
        other = 'let m := env.header.moduleNames[i]!\n'
        t = tree('all', {'A/One.lean': one, 'B/Two.lean': two, 'Other.lean': other})
        rec = run(t)
        check('every site placed: status ok', rec['status'] == 'ok' and rec['unplaced'] == [])
        check('each rewritten line keeps its own indent; a new line keeps its indent relative to the first',
              (t / 'A/One.lean').read_text() == one.replace(
                  '    unless ok env.header.moduleNames[idx]! do', '    unless ok env.header.moduleNames[idx.toNat]! do'
              ).replace(
                  '      unless (a.getModuleEntries env i).isEmpty && (b.getModuleEntries env i).isEmpty do\n',
                  '      unless (a.getModuleEntries env (env.header.moduleIdxs[i]!)).isEmpty &&\n'
                  '          (b.getModuleEntries env (env.header.moduleIdxs[i]!)).isEmpty do\n'))
        check('every occurrence of a site\'s line in its file is rewritten and recorded',
              (t / 'B/Two.lean').read_text() == two.replace('[i]!', '[i.toNat]!')
              and [s['at'] for s in rec['sites'] if s['site'] == 'B/Two.lean:6'] == [['B/Two.lean:2', 'B/Two.lean:3']])
        check('the same line in a file the diff does not touch is left as it was',
              (t / 'Other.lean').read_text() == other)
        check('sites: rewritten, and no-file for a file the tree lacks',
              {s['site']: s['status'] for s in rec['sites']} == {
                  'A/One.lean:11': 'rewritten', 'A/One.lean:21': 'rewritten', 'B/Two.lean:6': 'rewritten',
                  'C/Three.lean:1': 'no-file'}
              and rec['rewritten'] == 4 and rec['site_files'] == {'read': 2, 'missing': ['C/Three.lean']})
        check('a known unchanged line is recorded with its reason, not as unplaced',
              rec['unchanged'] == [{'at': 'A/One.lean:8', 'text': '| some j => (e.getModuleEntries env j).size',
                                    'why': 'j is a handle'}])
        done = {p: (t / p).read_text() for p in ('A/One.lean', 'B/Two.lean')}
        again = run(t)
        check('a tree in the commit\'s form: no line rewritten, every site absent, status ok',
              again['status'] == 'ok' and again['rewritten'] == 0
              and {p: (t / p).read_text() for p in done} == done
              and {s['status'] for s in again['sites']} == {'absent', 'no-file'})

        # a site file without the site's line and without a candidate: the site is absent
        t = tree('absent', {'C/Three.lean': 'def nothing := 1\n'})
        rec = run(t)
        check('a site file without the site: absent, status ok',
              {s['site']: s['status'] for s in rec['sites']}['C/Three.lean:1'] == 'absent' and rec['status'] == 'ok')

        # a site in a shape no rule places: the whole tree is left as it was, the site named
        bad = 'def h := do\n  if let some i := env.getModuleIdxFor? n then\n    let m := (env.header.moduleNames[i]!)\n'
        three = '  for n in e.getModuleEntries env i do push n\n'
        t = tree('bad', {'B/Two.lean': bad, 'C/Three.lean': three})
        rec = run(t)
        check('a site the rules cannot place: status unplaced, named by file:line',
              rec['status'] == 'unplaced'
              and rec['unplaced'] == [{'at': 'B/Two.lean:3', 'text': 'let m := (env.header.moduleNames[i]!)'}])
        check('with a site unplaced no file is written: rewritten 0, the placed site recorded as placed',
              (t / 'B/Two.lean').read_text() == bad and (t / 'C/Three.lean').read_text() == three
              and rec['rewritten'] == 0 and rec['placed'] == 1
              and {s['site']: s['status'] for s in rec['sites']}['C/Three.lean:1'] == 'placed')
        t = tree('bad2', {'C/Three.lean': '  for n in e.getModuleEntries env i do\n    push n\n'})
        check('a getModuleEntries call in another shape is unplaced',
              [u['at'] for u in run(t)['unplaced']] == ['C/Three.lean:1'])
        t = tree('bad3', {'A/One.lean': '  unless ok (env.header.moduleNames.get! idx) do return false\n'})
        check('moduleNames read by get! is unplaced', [u['at'] for u in run(t)['unplaced']] == ['A/One.lean:1'])

        # refusals
        for what, d in (
                ('an added file', diff.replace('index 5555555..6666666 100644', 'new file mode 100644\nindex 0000000..6666666')
                 .replace('--- a/C/Three.lean', '--- /dev/null')),
                ('a pure insertion', diff.replace('-    let m := env.header.moduleNames[i]!\n', '')),
                ('two old lines in one change', diff.replace(
                    '-  unless ok env.header.moduleNames[idx]! do return false\n',
                    '-  unless ok env.header.moduleNames[idx]! do return false\n-  pure ()\n')),
                ('a rename', diff.replace('index 3333333..4444444 100644', 'similarity index 90%\nrename from B/Old.lean\n'
                                          'rename to B/Two.lean\nindex 3333333..4444444 100644')),
                ('a file other than Lean source', diff.replace('C/Three.lean', 'C/three.txt')),
                ('no change at all', '')):
            try:
                parse_rules(d)
                check(f'refuses a diff with {what}', False)
            except Refusal:
                check(f'refuses a diff with {what}', True)
        try:
            rewrite(work / 'nowhere', rules, known)
            check('refuses a TREE that holds no lakefile.lean', False)
        except Refusal:
            check('refuses a TREE that holds no lakefile.lean', True)
    finally:
        shutil.rmtree(work)
    print(f'selftest: {len(failures)} failed' if failures else 'selftest: all passed')
    return 1 if failures else 0


def main(argv):
    try:
        if argv[:1] == ['selftest']:
            return selftest()
        if argv[:1] == ['rules'] and len(argv) == 2:
            print(json.dumps(parse_rules(Path(argv[1]).read_text(encoding='utf-8')), indent=1))
            return 0
        if argv[:1] == ['rewrite'] and len(argv) == 4:
            tree, diff, out = argv[1:]
            record = rewrite(tree, parse_rules(Path(diff).read_text(encoding='utf-8')), KNOWN_UNCHANGED)
            Path(out).write_text(json.dumps(record, indent=1, sort_keys=True) + '\n')
            for s in record['sites']:
                print(f'site {s["site"]}: {s["status"]}{" at " + ", ".join(s["at"]) if "at" in s else ""}')
            for u in record['unplaced']:
                print(f'cannot place the site at {u["at"]}: {u["text"]}')
            print(f'{record["rewritten"]} line(s) rewritten in {record["site_files"]["read"]} file(s)' +
                  (f'; {len(record["unplaced"])} site(s) not placed, so the tree is left as it was'
                   if record['unplaced'] else ''))
            return 0 if record['status'] == 'ok' else 1
    except (Refusal, OSError) as e:
        print(f'overlay.py: {e}', file=sys.stderr)
        return 2
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
