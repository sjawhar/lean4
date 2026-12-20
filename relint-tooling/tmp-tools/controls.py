#!/usr/bin/env python3
"""controls.py KIND ROOT: applies one negative control's mutation to the checkout ROOT (in place).
KIND removal: the usage writer writes `sealedReads` empty.
KIND digestdrop: the writer takes the intersection after the names with no usage digest are dropped (the old writer's
  handling of `used`, applied to the new field): only names whose module carries a digest for them stay.
KIND derivedoff: the shipped lists lose the IR-derived readers (names extending a reader, or continuing after `_at_`
  with one) and their symbols."""
import re, sys

kind, root = sys.argv[1], sys.argv[2]
MU = root + '/src/Lean/Util/ModuleUsage.lean'
CT = root + '/src/Lean/ConstTrie.lean'
CALL = '  let sealedReads := sealedReadsOf env nodes usedAll snapshot.found\n'


def sub(path, a, b):
    t = open(path).read()
    assert t.count(a) == 1, (path, t.count(a), a[:80])
    open(path, 'w').write(t.replace(a, b))


if kind == 'removal':
    sub(MU, CALL, '  -- MUTATION (removal control): the field is written empty\n  let sealedReads : Array Name := #[]\n')
elif kind == 'digestdrop':
    sub(MU, CALL, '''  -- MUTATION (digest-drop control): the intersection is taken after the names with no usage digest are dropped,
  -- as the writer drops them from `used`; a name of the module's own (no module index) stays
  let st := state env
  let hasDigest (n : Name) : Bool := match env.getModuleIdxFor? n with
    | some i => (st.findAt? i n).isSome
    | none => true
  let sealedReads := (sealedReadsOf env nodes usedAll snapshot.found).filter hasDigest
''')
elif kind == 'derivedoff':
    t = open(CT).read()
    i = t.index('public def sealedDataReaders : Array String := #[')
    j = t.index(']', t.index('#[', i))
    readers = re.findall(r'"([^"]+)"', t[i:j])
    comps = {r: r.split('.') for r in readers}

    def derived(d):
        dc = comps[d]
        for s in readers:
            if s == d:
                continue
            sc = comps[s]
            if dc[:len(sc)] == sc:
                return True
            for k, c in enumerate(dc):
                if c == '_at_' and dc[k + 1:k + 1 + len(sc)] == sc:
                    return True
        return False

    drop = {r for r in readers if derived(r)}
    assert drop, 'no derived reader in the list'
    keep = [r for r in readers if r not in drop]
    t = t[:i] + 'public def sealedDataReaders : Array String := #[\n  ' + ', '.join(f'"{r}"' for r in keep) + t[j:]
    # symbols: drop those whose stem is a dropped reader's mangled stem (the census's l_ prefix and mangling)
    def mangle_comp(s):
        out = ''
        for ch in s:
            o = ord(ch)
            if ch.isascii() and ch.isalnum():
                out += ch
            elif ch == '_':
                out += '__'
            elif o < 256:
                out += f'_x{o:02x}'
            else:
                out += f'_u{o:04x}'
        return out

    def mangle(d):
        return 'l_' + '_'.join(f'{c}_' if c.isdigit() else mangle_comp(c) for c in d.split('.'))

    stems = {mangle(d) for d in drop}
    k = t.index('public def sealedDataSymbols : Array String := #[')
    m = t.index(']', t.index('#[', k))
    syms = re.findall(r'"([^"]+)"', t[k:m])
    left = [s for s in syms if s not in stems and not (s.endswith('___boxed') and s[:-len('___boxed')] in stems)]
    t = t[:k] + 'public def sealedDataSymbols : Array String := #[\n  ' + ', '.join(f'"{s}"' for s in left) + t[m:]
    open(CT, 'w').write(t)
    print(f'dropped {len(drop)} readers, {len(syms) - len(left)} symbols: {sorted(drop)[:8]}')
else:
    sys.exit(f'unknown control {kind}')
