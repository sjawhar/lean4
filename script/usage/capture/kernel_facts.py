#!/usr/bin/env python3
"""kernel_facts.py: the KernelFacts package of a machcsl-riscv commit, made without the build service, and its key
(README.md, "KernelFacts without the build service").

A capture Job cannot run machcsl's `gen_KernelFacts` online: it builds `//tools/ut:kernel_lean_sources` with Buck2 on the
build service, which a build Job's account may not reach. machcsl's lakefile.lean takes the same sources offline from a
package, `.kernel-facts/{SHA256.json,src/}`, when MACHCSL_KERNEL_FACTS_OFFLINE=1 (tools/ut/verify_offline_kernel_facts.py
installs it into .lake/kernel-gen after checking every file against SHA256.json). The producer Job makes that package by
running the actions of `kernel_lean_sources` and of the targets it reads, as tools/ut/BUCK declares them, in the image
of their execution platform (//platforms:ut), from the commit's own scripts: the kernel build
(tools/ut/build_kernel_action.sh), the initramfs records (`kernel_initramfs`) and the dump (`kernel_dump`). It then runs
`kernel_dump_provenance`'s checks and the commit's own offline installer on the package, and compares the vmlinux it
built with the reference image the commit pins (tools/linux/image-*/SHA256 of `kernel_build`'s image revision).

A package is keyed by the commit's kernel-input digest: its own tools/ut/materialize_kernel_lean.py's input_trace(), the
digest machcsl uses to decide whether .lake/kernel-gen is current, so one package serves every commit with the same
inputs.

  kernel_facts.py names TREE        the paths input_trace() reads, one a line (TREE needs only tools/ut's two programs)
  kernel_facts.py subset DEST MODE  extract from the tar stream on stdin into DEST: MODE `programs`, the two programs;
                                    `inputs`, every path `names DEST` lists, rules/**/*.bzl and the Buck configurations
  kernel_facts.py digest TREE       the kernel-input digest of TREE; exit 3 with UNKNOWN when input_trace() gives none
  kernel_facts.py pin TREE          the kernel source pin and the pyelftools wheel of TREE's tools/ut/BUCK, as JSON
  kernel_facts.py produce INPUTS    the producer Job's work (INPUTS: its inputs.json), outputs under /scratch/out
"""
import ast
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request

PROGRAMS = ('tools/ut/kernel_facts_inputs.py', 'tools/ut/materialize_kernel_lean.py')
KERNEL_BUCK = 'tools/ut/BUCK'
BUCKET = 'theorem-build-io'
# The environments of the actions: kernel_build's own (tools/ut/kernel_graph.bzl), and for a genrule the PATH and locale
# of the //platforms:ut image (tools/ut/Dockerfile's ENV) under the variables the genrule declares
RE_PATH = '/theorem/llvm-bin:/usr/local/bin:/usr/bin:/bin'
IMAGE_ENV = {'PATH': '/theorem/llvm-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
             'LC_ALL': 'C.UTF-8'}


class Failure(Exception):
    pass


def tree_modules(tree):
    """The tree's own kernel_facts_inputs and materialize_kernel_lean, imported from its tools/ut."""
    code = ('import json, sys; sys.path.insert(0, sys.argv[1]); import kernel_facts_inputs as k, '
            'materialize_kernel_lean as m; print(json.dumps({"repository": list(k.REPOSITORY_INPUTS), '
            '"online": list(m.ONLINE_INPUTS), "boundaries": sorted(k.package_boundaries(k.CHECKOUT_INPUTS)), '
            '"settings": list(k.BUCK_SETTINGS)}))')
    out = isolated([sys.executable, '-IB', '-c', code, str(Path(tree) / 'tools/ut')])
    return json.loads(out)


def isolated(argv):
    """ARGV's standard output, run with an empty HOME and no inherited variables but PATH (input_trace() reads HOME's
    Buck files and refuses a run that sets BUCK2_TEST_EXTRA_EXTERNAL_CONFIG)."""
    with tempfile.TemporaryDirectory(prefix='kernel-facts-home-') as home:
        env = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'), 'HOME': home, 'LC_ALL': 'C'}
        run = subprocess.run(argv, env=env, capture_output=True, text=True)
    if run.returncode:
        raise Failure(f'{argv[0]} exited {run.returncode}: {run.stderr.strip()[-2000:]}')
    return run.stdout


def names(tree):
    mods = tree_modules(tree)
    return sorted(set(mods['repository']) | set(mods['online']) | set(mods['boundaries']) | set(mods['settings']))


def config_member(name):
    """Whether input_trace() reads NAME as a Buck configuration or a rules file (buck_configs(), rules/**/*.bzl)."""
    return (name in ('.buckconfig', '.buckconfig.local') or name.startswith('.buckconfig.d/')
            or (name.startswith('rules/') and name.endswith('.bzl')))


def subset(dest, mode):
    dest = Path(dest)
    # input_trace() hashes each file's mode: extract as `tar -x` does for a user other than root, under the umask
    umask = os.umask(0)
    os.umask(umask)
    wanted = set(PROGRAMS) if mode == 'programs' else set(names(dest))
    found = 0
    with tarfile.open(fileobj=sys.stdin.buffer, mode='r|') as tar:
        for member in tar:
            name = member.name.removeprefix('./')
            if not (name in wanted or (mode == 'inputs' and config_member(name))):
                continue
            if not (member.isfile() or member.issym()):
                continue
            target = dest / name
            target.parent.mkdir(parents=True, exist_ok=True)
            if member.issym():
                if target.is_symlink() or target.exists():
                    target.unlink()
                target.symlink_to(member.linkname)
            else:
                with tar.extractfile(member) as src, open(target, 'wb') as dst:
                    shutil.copyfileobj(src, dst)
                target.chmod(member.mode & 0o777 & ~umask)
            found += 1
    if mode == 'programs' and not all((dest / p).is_file() for p in PROGRAMS):
        raise Failure(f'UNKNOWN: the archive holds no {" and ".join(PROGRAMS)}: no KernelFacts digest')
    print(f'{found} paths', file=sys.stderr)


def digest(tree):
    code = ('import sys; sys.path.insert(0, sys.argv[1]); import materialize_kernel_lean as m; '
            't = m.input_trace(); print(t if t else "")')
    out = isolated([sys.executable, '-IB', '-c', code, str(Path(tree) / 'tools/ut')]).strip()
    if not re.fullmatch(r'[0-9a-f]{64}', out):
        raise Failure(f'UNKNOWN: {tree}: input_trace() gives no digest ({out or "none"}): its KernelFacts inputs are '
                      'not tracked')
    return out


# tools/ut/BUCK is Starlark: its calls are read with Python's parser and an evaluator of the literals they use
def evaluate(node, scope):
    if isinstance(node, ast.Constant) and isinstance(node.value, (str, int)):
        return node.value
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
        return evaluate(node.left, scope) + evaluate(node.right, scope)
    if isinstance(node, ast.List):
        return [evaluate(e, scope) for e in node.elts]
    if isinstance(node, ast.Dict):
        return {evaluate(k, scope): evaluate(v, scope) for k, v in zip(node.keys, node.values)}
    if isinstance(node, ast.Name) and node.id in scope:
        return scope[node.id]
    raise Failure(f'{KERNEL_BUCK}:{getattr(node, "lineno", "?")}: not a literal this reader evaluates')


def buck_calls(tree):
    """{(rule, name): {keyword: value}} of TREE's tools/ut/BUCK top-level calls whose arguments are literals."""
    body = ast.parse((Path(tree) / KERNEL_BUCK).read_text(), KERNEL_BUCK).body
    scope, calls = {}, {}
    for stmt in body:
        if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
            try:
                scope[stmt.targets[0].id] = evaluate(stmt.value, scope)
            except Failure:
                pass
        if isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Call) and isinstance(stmt.value.func, ast.Name):
            kw = {}
            for k in stmt.value.keywords:
                try:
                    kw[k.arg] = evaluate(k.value, scope)
                except Failure:
                    pass
            if 'name' in kw:
                calls[(stmt.value.func.id, kw['name'])] = kw
    return calls


def call(calls, rule, name, *keys):
    kw = calls.get((rule, name))
    if kw is None:
        raise Failure(f'{KERNEL_BUCK} has no {rule}(name = "{name}") this reader can evaluate')
    missing = [k for k in keys if k not in kw]
    if missing:
        raise Failure(f'{KERNEL_BUCK}: {rule}(name = "{name}") has no literal {", ".join(missing)}')
    return kw


def local(label):
    if not label.startswith(':'):
        raise Failure(f'{KERNEL_BUCK}: {label} is not a target of the package')
    return label[1:].split('[')[0]


def pin(tree):
    """What the producer reads from tools/ut/BUCK, checked against the shape this reader replicates."""
    calls = buck_calls(tree)
    lean = call(calls, 'kernel_lean_sources', 'kernel_lean_sources', 'dump', 'records')
    dump = call(calls, 'genrule', local(lean['dump']), 'srcs', 'cmd', 'env')
    records = call(calls, 'genrule', local(lean['records']), 'srcs', 'cmd')
    kernel = call(calls, 'kernel_build', local(dump['srcs']['vmlinux']), 'script', 'archive', 'config', 'revision',
                  'image_revision', 'initramfs')
    source = call(calls, 'pinned_kernel_source', local(kernel['archive']), 'revision', 'generation', 'sha256', 'size')
    config = call(calls, 'kernel_config', local(kernel['config']), 'path')
    wheel = call(calls, 'http_file', local(dump['srcs']['pyelftools.whl']), 'urls', 'sha256', 'out')
    provenance = call(calls, 'genrule', 'kernel_dump_provenance', 'srcs', 'cmd')
    programs = {}
    for label in (records['srcs']['program'], dump['srcs']['program'], provenance['srcs']['program'],
                  provenance['srcs']['proof']):
        programs[local(label)] = call(calls, 'checkout_tree', local(label), 'pattern')['pattern']
    if local(kernel['revision']) != local(kernel['archive']) or local(dump['srcs']['revision']) != local(kernel['archive']):
        raise Failure(f'{KERNEL_BUCK}: the kernel build and the dump read other source pins than the archive\'s')
    return {
        'kernel_source': {k: source[k] for k in ('revision', 'generation', 'sha256', 'size')},
        'kernel_build': {'script': f'tools/ut/{kernel["script"]}', 'config': config['path'],
                         'image_revision': kernel['image_revision'], 'initramfs': kernel['initramfs']},
        'kernel_initramfs': {'program': local(records['srcs']['program']), 'cmd': records['cmd']},
        'kernel_dump': {'script': f'tools/ut/{dump["srcs"]["script"]}', 'program': local(dump['srcs']['program']),
                        'cmd': dump['cmd'], 'env': dump['env']},
        'kernel_dump_provenance': {'program': local(provenance['srcs']['program']),
                                   'records_program': local(provenance['srcs']['records_program']),
                                   'proof': local(provenance['srcs']['proof']), 'cmd': provenance['cmd'],
                                   'env': provenance.get('env', {})},
        'programs': programs,
        'wheel': {'urls': wheel['urls'], 'sha256': wheel['sha256'], 'out': wheel['out']},
    }


# ---- the producer Job

def token():
    request = urllib.request.Request(
        'http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token',
        headers={'Metadata-Flavor': 'Google'})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)['access_token']


def gcs_get(obj, generation, dest):
    url = (f'https://storage.googleapis.com/storage/v1/b/{BUCKET}/o/{urllib.parse.quote(obj, safe="")}'
           f'?alt=media&generation={generation}')
    request = urllib.request.Request(url, headers={'Authorization': 'Bearer ' + token()})
    digest = hashlib.sha256()
    with urllib.request.urlopen(request, timeout=300) as response, open(dest, 'wb') as out:
        while chunk := response.read(1 << 20):
            digest.update(chunk)
            out.write(chunk)
    return digest.hexdigest()


def gcs_put(path, obj):
    url = (f'https://storage.googleapis.com/upload/storage/v1/b/{BUCKET}/o?uploadType=media'
           f'&name={urllib.parse.quote(obj, safe="")}')
    with open(path, 'rb') as f:
        data = f.read()
    request = urllib.request.Request(url, data=data, method='POST',
                                     headers={'Authorization': 'Bearer ' + token(),
                                              'Content-Type': 'application/octet-stream'})
    with urllib.request.urlopen(request, timeout=600) as response:
        response.read()


def sha256(path):
    with open(path, 'rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def stamp(log, text):
    line = f'{subprocess.run(["date", "-u", "+%FT%TZ"], capture_output=True, text=True).stdout.strip()} {text}'
    print(line, flush=True)
    with open(log, 'a') as f:
        f.write(line + '\n')


def checkout_tree(tree, pattern, dest):
    """A `checkout_tree` of TREE's regular files whose path PATTERN matches whole (rules/file_tree.bzl)."""
    selected = re.compile(pattern)
    count = 0
    for root, dirs, files in os.walk(tree):
        dirs[:] = [d for d in dirs if not (root == str(tree) and d in ('.git', '.lake'))]
        for name in files:
            path = Path(root) / name
            rel = path.relative_to(tree).as_posix()
            if path.is_symlink() or not path.is_file() or not selected.fullmatch(rel):
                continue
            (dest / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, dest / rel)
            count += 1
    if not count:
        raise Failure(f'UNKNOWN: the pattern {pattern} selects no file of {tree}')
    return count


def action(argv, env, log, cwd):
    """Run one action with only ENV (Buck's declared environment of the action, PATH included)."""
    full = {'HOME': os.environ['HOME'], 'TMPDIR': os.environ['TMPDIR'], **env}
    with open(log, 'a') as out:
        run = subprocess.run(argv, env=full, cwd=cwd, stdout=out, stderr=subprocess.STDOUT)
    if run.returncode:
        raise Failure(f'{argv[:3]} exited {run.returncode} (log {log})')


def genrule(cmd, srcs, out, env, log, work):
    """A genrule's cmd in bash, with SRCDIR holding SRCS (name -> path, linked) and OUT its output path."""
    srcdir = work / 'srcs'
    srcdir.mkdir()
    for name, path in srcs.items():
        (srcdir / name).symlink_to(path)
    action(['/bin/bash', '-ec', cmd], {**IMAGE_ENV, **env, 'SRCDIR': str(srcdir), 'OUT': str(out)}, log, work)


def produce(inputs_path):
    inputs = json.load(open(inputs_path))
    S = Path('/scratch')
    out, inp, work = S / 'out', S / 'in', S / 'work'
    for d in (out, inp, work):
        d.mkdir(parents=True, exist_ok=True)
    log = out / 'timeline.txt'
    alog = out / 'actions.log'
    manifest = {'commit': inputs['commit'], 'digest': inputs['digest'], 'status': 'failed'}
    try:
        stamp(log, 'start')
        src = inp / 'source.tar.zst'
        gcs_get(inputs['source']['object'], inputs['source']['generation'], src)
        if os.path.getsize(src) != int(inputs['source']['size']):
            raise Failure(f'the source archive has {os.path.getsize(src)} bytes, not {inputs["source"]["size"]}')
        tree = S / 'tree'
        tree.mkdir()
        subprocess.run(f'zstd -dc -q {src} | tar -x -C {tree}', shell=True, check=True)
        src.unlink()
        stamp(log, 'source extracted')
        # the package is keyed by the full tree's digest, which must be the one the submitter read from its subset
        got = digest(tree)
        if got != inputs['digest']:
            raise Failure(f'the tree\'s kernel-input digest is {got}, not {inputs["digest"]}')
        p = pin(tree)
        if p != inputs['pin']:
            raise Failure('the tree\'s tools/ut/BUCK reads another pin than the submitter\'s')
        ks = p['kernel_source']
        archive = inp / 'linux-verified.tar.gz'
        if gcs_get(inputs['kernel_source']['object'], inputs['kernel_source']['generation'], archive) != ks['sha256'] \
                or os.path.getsize(archive) != int(ks['size']):
            raise Failure('the kernel source archive is not the bytes tools/ut/BUCK pins')
        wheel = inp / p['wheel']['out']
        if gcs_get(inputs['wheel']['object'], inputs['wheel']['generation'], wheel) != p['wheel']['sha256']:
            raise Failure('the pyelftools wheel is not the bytes tools/ut/BUCK pins')
        revision = inp / 'revision'
        revision.write_text('rev ' + ks['revision'] + '\n')
        stamp(log, 'inputs checked')

        # kernel_build (tools/ut/kernel_graph.bzl, _kernel_build_impl): the initramfs inputs as a copied directory
        kb = p['kernel_build']
        initramfs = work / 'initramfs_inputs'
        for rel in kb['initramfs']:
            (initramfs / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(tree / rel, initramfs / rel)
        built = work / 'linux-0439'
        action(['/bin/bash', str(tree / kb['script']), str(archive), str(tree / kb['config']), str(revision),
                str(tree / kb['image_revision']), str(initramfs), str(built)],
               {'LC_ALL': 'C', 'PATH': RE_PATH, 'TZ': 'UTC'}, alog, work)
        vmlinux, config = built / 'vmlinux', built / '.config'
        manifest['vmlinux_sha256'] = sha256(vmlinux)
        stamp(log, f'kernel built: vmlinux {manifest["vmlinux_sha256"]}')

        programs = {}
        for name, pattern in p['programs'].items():
            programs[name] = work / 'programs' / name
            programs[name].mkdir(parents=True)
            checkout_tree(tree, pattern, programs[name])

        ki = p['kernel_initramfs']
        records = work / 'InitramfsRecs.lean'
        (work / 'initramfs-action').mkdir()
        genrule(ki['cmd'], {'program': programs[ki['program']], 'vmlinux': vmlinux, 'pyelftools.whl': wheel},
                records, {}, alog, work / 'initramfs-action')
        kd = p['kernel_dump']
        dump = work / 'kernel-dump'
        (work / 'dump-action').mkdir()
        genrule(kd['cmd'], {'script': tree / kd['script'], 'program': programs[kd['program']], 'vmlinux': vmlinux,
                            'config': config, 'revision': revision, 'pyelftools.whl': wheel},
                dump, kd['env'], alog, work / 'dump-action')
        stamp(log, 'records and dump written')

        # kernel_lean_sources: KernelData.lean and Data/ of the dump, and the records
        package = work / '.kernel-facts'
        srcs = package / 'src'
        (srcs / 'Linux/Image').mkdir(parents=True)
        (srcs / 'Linux/Model').mkdir(parents=True)
        shutil.copy2(dump / 'Linux/Image/KernelData.lean', srcs / 'Linux/Image/KernelData.lean')
        shutil.copytree(dump / 'Linux/Image/Data', srcs / 'Linux/Image/Data')
        shutil.copy2(records, srcs / 'Linux/Model/InitramfsRecs.lean')

        kp = p['kernel_dump_provenance']
        (work / 'provenance-action').mkdir()
        genrule(kp['cmd'], {'dump': dump, 'sources': srcs, 'vmlinux': vmlinux,
                            'records_program': programs[kp['records_program']], 'proof': programs[kp['proof']],
                            'program': programs[kp['program']], 'pyelftools.whl': wheel},
                work / 'kernel-dump.log', kp['env'], alog, work / 'provenance-action')
        manifest['provenance'] = 'ok'
        stamp(log, 'kernel_dump_provenance checks passed')

        pins = {}
        for path in sorted(srcs.rglob('*')):
            if path.is_file():
                pins[path.relative_to(srcs).as_posix()] = sha256(path)
        (package / 'SHA256.json').write_text(json.dumps(pins, indent=1, sort_keys=True) + '\n')
        manifest['files'] = len(pins)
        # the commit's own offline installer accepts the package: its pin check, then its install into .lake/kernel-gen
        shutil.copytree(package, tree / '.kernel-facts')
        action([sys.executable, '-IB', str(tree / 'tools/ut/verify_offline_kernel_facts.py')],
               {'PATH': '/usr/bin:/bin', 'LC_ALL': 'C'}, alog, tree)
        manifest['offline_install'] = 'ok'
        tar_path = out / 'kernel-facts.tar'
        with tarfile.open(tar_path, 'w', format=tarfile.PAX_FORMAT) as tar:
            for path in [package, *sorted(package.rglob('*'))]:
                info = tar.gettarinfo(str(path), arcname=path.relative_to(work).as_posix())
                info.uid = info.gid = 0
                info.uname = info.gname = ''
                info.mtime = 0
                info.mode = 0o755 if path.is_dir() else 0o644
                if path.is_file():
                    with open(path, 'rb') as f:
                        tar.addfile(info, f)
                else:
                    tar.addfile(info)
        manifest['package_sha256'] = sha256(tar_path)

        # the reference image the kernel build names (its image revision's directory) pins a vmlinux digest
        ref = tree / Path(kb['image_revision']).parent / 'SHA256'
        listed = dict(reversed(line.split()) for line in ref.read_text().splitlines() if line.strip())
        manifest['reference'] = {'file': ref.relative_to(tree).as_posix(), 'vmlinux_sha256': listed.get('vmlinux')}
        manifest['vmlinux_matches_reference'] = listed.get('vmlinux') == manifest['vmlinux_sha256']
        stamp(log, f'package {manifest["package_sha256"]} ({len(pins)} files); vmlinux matches the reference: '
                   f'{manifest["vmlinux_matches_reference"]}')
        manifest['status'] = 'ok'
    except Exception as e:  # every failure goes into the manifest, which is uploaded with the log
        manifest['error'] = str(e)
        stamp(log, f'failed: {e}')
    json.dump(manifest, open(out / 'manifest.json', 'w'), indent=1, sort_keys=True)
    failed = False
    for path in sorted(out.iterdir()):
        try:
            gcs_put(path, f'{inputs["output_prefix"]}/{path.name}')
        except (OSError, urllib.error.URLError) as e:
            print(f'upload of {path} failed: {e}', flush=True)
            failed = True
    return 0 if manifest['status'] == 'ok' and not failed else 1


def main(argv):
    try:
        if len(argv) == 2 and argv[0] == 'names':
            print('\n'.join(names(argv[1])))
        elif len(argv) == 3 and argv[0] == 'subset' and argv[2] in ('programs', 'inputs'):
            subset(argv[1], argv[2])
        elif len(argv) == 2 and argv[0] == 'digest':
            print(digest(argv[1]))
        elif len(argv) == 2 and argv[0] == 'pin':
            print(json.dumps(pin(argv[1]), indent=1, sort_keys=True))
        elif len(argv) == 2 and argv[0] == 'produce':
            return produce(argv[1])
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except Failure as e:
        print(f'kernel_facts.py: {e}', file=sys.stderr)
        return 3 if str(e).startswith('UNKNOWN') else 2
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
