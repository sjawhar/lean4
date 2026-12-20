#!/usr/bin/env python3
"""Compares what the split build's `leanir` wrote with what unsplit `lean` wrote (`run_test.sh`).

Usage: compare.py c SPLIT.c UNSPLIT.c
       compare.py data SPLIT.dump UNSPLIT.dump
       compare.py subset SPLIT.axioms UNSPLIT.axioms

Prints the differences after the normalisation below and exits 1 if there are any.

Normalisation of C files, which changes nothing a C compiler or linker sees:
* The file is cut into its top-level items: a declaration line, or a definition with its body (the
  `extern "C"` guard around the whole file is not an item). Every item except the module
  initialization functions (`initialize_...(uint8_t builtin)`) is sorted: `emitC` writes a prototype
  of every function before any definition (`emitFnDecls`), so their order is not observable. The
  bodies of the module initialization functions, which run the module's initializers and initialize
  its constants in order, are compared line by line.
* Within one item, the local variables and parameters (`v_<name>_<n>_`) are renumbered in the order
  of their first occurrence: they are local to the function, and `<n>` is a counter of the compiler
  that depends on how many declarations it compiled before. String and character literals are left as they are:
  they are program data.

The data dumps (`IrDump.lean`) hold each extension's distinct entries, sorted, and are compared
without normalisation.

The axiom entries (`subset`) of the split build must each be the unsplit build's entry for that
declaration: a split module stores no entry that it cannot know (a deferred theorem's in the public
run, or one that depends on a deferred theorem it could not see), and importers compute those, but
an entry it stores must not differ. Prints the number of entries compared on the last line.
"""
import difflib
import re
import sys

GUARD = ['#ifdef __cplusplus', 'extern "C" {', '}', '#endif']
STRING = re.compile(r'"(?:\\.|[^"\\])*"')
LITERAL = re.compile(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'')
VAR = re.compile(r'\bv_([A-Za-z0-9_]*?)_(\d+)_\b')


def c_items(text):
    lines = text.splitlines()
    # the `extern "C"` guard: three lines after the includes, three at the end
    for i in range(len(lines) - 2):
        if lines[i:i + 3] == [GUARD[0], GUARD[1], GUARD[3]]:
            del lines[i:i + 3]
            break
    for i in range(len(lines) - 3, -1, -1):
        if lines[i:i + 3] == [GUARD[0], GUARD[2], GUARD[3]]:
            del lines[i:i + 3]
            break
    items, cur, depth = [], [], 0
    for line in lines:
        if depth == 0 and cur and line.strip() and not line.startswith(('}', ' ', '\t')):
            items.append(cur)
            cur = []
        cur.append(line)
        code = STRING.sub('""', line)
        depth += code.count('{') - code.count('}')
    if cur:
        items.append(cur)
    return items


def renumber(item):
    seen = {}

    def sub(m):
        key = (m.group(1), m.group(2))
        if key not in seen:
            seen[key] = len(seen)
        return f'v_{m.group(1)}_#{seen[key]}_'

    def line_sub(line):
        # string and character literals are program data, left as they are
        out, pos = [], 0
        for lit in LITERAL.finditer(line):
            out.append(VAR.sub(sub, line[pos:lit.start()]))
            out.append(lit.group(0))
            pos = lit.end()
        out.append(VAR.sub(sub, line[pos:]))
        return ''.join(out)
    return [line_sub(line) for line in item]


def normalise_c(text):
    inits, rest = [], []
    for item in c_items(text):
        head = item[0]
        is_init = 'initialize_' in head and '(uint8_t builtin)' in head and head.rstrip().endswith('{')
        (inits if is_init else rest).append('\n'.join(renumber(item)))
    return sorted(rest) + inits


def blocks(text):
    out, name = {}, None
    for line in text.splitlines():
        if line.startswith('ext '):
            name = line.split()[1]
            out[name] = [line]
        elif name is not None:
            out[name].append(line)
    return out


def main():
    mode, split_path, unsplit_path = sys.argv[1:4]
    split_text = open(split_path, errors='replace').read()
    unsplit_text = open(unsplit_path, errors='replace').read()
    if mode == 'subset':
        unsplit = set(unsplit_text.splitlines())
        stored = [l for l in split_text.splitlines() if l]
        diff = [f'stored by the split build, not by the unsplit build: {l}' for l in stored if l not in unsplit]
        print('\n'.join(diff[:200]))
        print(f'compared {len(stored)} axiom entries')
        return 1 if diff else 0
    if mode == 'c':
        a, b = normalise_c(split_text), normalise_c(unsplit_text)
        diff = list(difflib.unified_diff('\n'.join(b).splitlines(), '\n'.join(a).splitlines(),
                                         'unsplit', 'split', lineterm='', n=2))
    else:
        sa, sb = blocks(split_text), blocks(unsplit_text)
        diff = []
        for name in sorted(set(sa) | set(sb)):
            a = sa.get(name, [f'ext {name} (absent)'])
            b = sb.get(name, [f'ext {name} (absent)'])
            diff += difflib.unified_diff(b, a, f'unsplit {name}', f'split {name}', lineterm='', n=1)
    if diff:
        print('\n'.join(diff[:200]))
        if len(diff) > 200:
            print(f'... {len(diff) - 200} more diff lines')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
