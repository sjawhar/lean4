"""Rewrites cbe6bc3f..23789097 with one added paragraph per commit message, before the trailers; trees unchanged."""
import os, subprocess, sys
repo = '/legion/scratch/tmp/impl-3839/sites/full-repo'
def git(*a, env=None, inp=None):
    return subprocess.run(['git', '-C', repo, *a], check=True, text=True, capture_output=True, env=env, input=inp).stdout.strip()
add = dict(l.rstrip('\n').split('\t', 1) for l in open('add.txt') if l.strip())
parent = git('rev-parse', 'cbe6bc3f038edd3e25bb1aa5a30f8be1a35a28e6')
out = []
for c in git('rev-list', '--reverse', 'cbe6bc3f..23789097').split():
    msg = git('log', '-1', '--format=%B', c)
    body, sep, trailers = msg.rpartition('\n\nOmp-Session:')
    assert sep and c in add, c
    new_msg = f"{body}\n\n{add[c]}\n\nOmp-Session:{trailers}\n"
    an, ae, ad, cn, ce = git('log', '-1', '--format=%an%x00%ae%x00%aD%x00%cn%x00%ce', c).split('\0')
    env = dict(os.environ, GIT_AUTHOR_NAME=an, GIT_AUTHOR_EMAIL=ae, GIT_AUTHOR_DATE=ad, GIT_COMMITTER_NAME=cn, GIT_COMMITTER_EMAIL=ce)
    tree = git('rev-parse', f'{c}^{{tree}}')
    new = git('commit-tree', tree, '-p', parent, env=env, inp=new_msg)
    assert git('rev-parse', f'{new}^{{tree}}') == tree
    out.append((c, new, tree)); parent = new
for c, n, t in out: print(c[:12], '->', n, 'tree', t[:12])
print('HEAD', parent)
